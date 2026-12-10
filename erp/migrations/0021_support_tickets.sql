-- 0021: تذاكر الدعم والشكاوى مع SLA
-- يعتمد على 0001 إلى 0020. كل الكتابة بالدوال (security definer) زي باقي المشروع.
-- قرارات:
--  - التذكرة ممكن تتربط بعميل وبفاتورة (شكوى على طلب معين).
--  - الـSLA بيتحدد من التصنيف (وقت الرد ووقت الحل بالدقايق) حسب الأولوية.
--  - كل شخص يشتغل على التذاكر لازم عنده tickets.manage في فرع التذكرة (المسؤول نفسه كمان).
--  - سجل التذكرة append-only (erp_ticket_events)، والتعليقات الداخلية مش للعميل.
--  - إعادة الفتح ما بتعيدش حساب الـSLA: موعد الحل الأصلي بيفضل زي ما هو (قرار مقصود).
--  - waiting_customer بيحسب في الـSLA بدون إيقاف الساعة (قرار مقصود).
--  - الحالات: new, in_progress, waiting_customer, resolved, closed.
begin;

-- ========== الصلاحيات ==========
insert into erp_permissions (code, module, description) values
  ('tickets.manage', 'crm', 'إدارة تذاكر الدعم والشكاوى وSLA')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, 'tickets.manage' from erp_roles r where r.code in ('owner', 'waiter_sales')
on conflict do nothing;

-- ========== أرقام التذاكر لكل فرع ==========
create table if not exists erp_ticket_numbers (
  branch_id uuid primary key references erp_branches(id),
  last_no bigint not null default 0
);

alter table erp_ticket_numbers enable row level security;
revoke all on erp_ticket_numbers from authenticated, anon;

-- ========== تصنيفات التذاكر وSLA ==========
create table if not exists erp_ticket_categories (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (length(trim(code)) > 0),
  name text not null check (length(trim(name)) > 0),
  default_priority text not null default 'normal'
    check (default_priority in ('low', 'normal', 'high', 'urgent')),
  sla_response_minutes int not null check (sla_response_minutes > 0),
  sla_resolve_minutes int not null check (sla_resolve_minutes > 0),
  is_active boolean not null default true,
  check (sla_resolve_minutes >= sla_response_minutes)
);

insert into erp_ticket_categories (code, name, default_priority, sla_response_minutes, sla_resolve_minutes) values
  ('general',    'استفسار عام',     'normal', 240,  1440),
  ('product',    'شكوى منتج',       'high',   120,  720),
  ('service',    'شكوى خدمة',       'high',   60,   480),
  ('billing',    'فاتورة أو دفع',   'high',   60,   480),
  ('membership', 'عضوية ونقاط',     'normal', 240,  1440)
on conflict (code) do nothing;

-- ========== التذاكر ==========
create table if not exists erp_tickets (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  ticket_no bigint not null,
  customer_id uuid not null references erp_customers(id),
  sale_id uuid references erp_sales(id),
  kind text not null default 'support' check (kind in ('support', 'complaint')),
  category_id uuid not null references erp_ticket_categories(id),
  priority text not null check (priority in ('low', 'normal', 'high', 'urgent')),
  subject text not null check (length(trim(subject)) > 0),
  description text,
  status text not null default 'new'
    check (status in ('new', 'in_progress', 'waiting_customer', 'resolved', 'closed')),
  assignee_id uuid references erp_profiles(id),
  reopen_count int not null default 0 check (reopen_count >= 0),
  due_response_at timestamptz not null,
  due_resolve_at timestamptz not null,
  first_response_at timestamptz,
  resolved_at timestamptz,
  closed_at timestamptz,
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  unique (branch_id, ticket_no),
  unique (id, branch_id),
  check (due_resolve_at >= due_response_at),
  check ((status in ('resolved', 'closed')) = (resolved_at is not null)),
  check ((status = 'closed') = (closed_at is not null))
);

create index if not exists erp_tickets_branch_status on erp_tickets (branch_id, status);
create index if not exists erp_tickets_customer on erp_tickets (customer_id);
create index if not exists erp_tickets_sale on erp_tickets (sale_id);
create index if not exists erp_tickets_assignee_open on erp_tickets (assignee_id, status);
create index if not exists erp_tickets_due_resolve_open on erp_tickets (branch_id, due_resolve_at)
  where status in ('new', 'in_progress', 'waiting_customer');

-- ========== سجل أحداث التذكرة (append-only) ==========
create table if not exists erp_ticket_events (
  id bigint generated always as identity primary key,
  ticket_id uuid not null references erp_tickets(id),
  kind text not null check (kind in ('opened', 'comment', 'internal_note', 'status', 'assign', 'priority')),
  body text,
  from_value text,
  to_value text,
  actor_id uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now()
);

create index if not exists erp_ticket_events_ticket on erp_ticket_events (ticket_id, created_at);

-- ========== دوال مساعدة ==========

-- هل المستخدم (مش بالضرورة اللي داخل دلوقتي) نشط وعنده الصلاحية في الفرع
create or replace function erp_user_can(p_user uuid, p_code text, p_branch uuid)
returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1
    from erp_user_roles ur
    join erp_role_permissions rp on rp.role_id = ur.role_id
    join erp_profiles pr on pr.id = ur.user_id
    where ur.user_id = p_user
      and pr.is_active
      and rp.permission_code = p_code
      and (ur.branch_id is null or ur.branch_id = p_branch)
  );
$$;

revoke execute on function erp_user_can(uuid, text, uuid) from public, anon, authenticated;

-- ========== الدوال ==========

-- فتح تذكرة. الـSLA من التصنيف، والأولوية الافتراضية من التصنيف لو مبعوتتش
create or replace function erp_ticket_open(
  p_branch uuid,
  p_customer uuid,
  p_sale uuid,
  p_kind text,
  p_category uuid,
  p_priority text,
  p_subject text,
  p_description text default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_cat erp_ticket_categories%rowtype;
  v_priority text;
  v_id uuid := gen_random_uuid();
  v_no bigint;
  v_now timestamptz := now();
  v_resp_min int;
  v_res_min int;
begin
  if p_branch is null then
    raise exception 'branch required';
  end if;
  if not erp_has_permission('tickets.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from erp_branches where id = p_branch and is_active) then
    raise exception 'branch not found or inactive';
  end if;
  if p_kind not in ('support', 'complaint') then
    raise exception 'invalid kind';
  end if;
  if not exists (select 1 from erp_customers where id = p_customer and is_active) then
    raise exception 'customer not found or inactive';
  end if;
  if p_sale is not null and not exists (
    select 1 from erp_sales s where s.id = p_sale and s.branch_id = p_branch and s.customer_id = p_customer
  ) then
    raise exception 'sale not found, or it belongs to another customer or branch';
  end if;

  select * into v_cat from erp_ticket_categories where id = p_category and is_active;
  if not found then
    raise exception 'category not found or inactive';
  end if;

  v_priority := coalesce(p_priority, v_cat.default_priority);
  if v_priority not in ('low', 'normal', 'high', 'urgent') then
    raise exception 'invalid priority';
  end if;
  if length(trim(coalesce(p_subject, ''))) = 0 then
    raise exception 'subject required';
  end if;

  -- العاجل نص الـSLA، والمنخفض ضعفه. الـnormal والـhigh زي التصنيف
  v_resp_min := case v_priority
                  when 'urgent' then greatest(1, v_cat.sla_response_minutes / 2)
                  when 'low' then v_cat.sla_response_minutes * 2
                  else v_cat.sla_response_minutes end;
  v_res_min := case v_priority
                 when 'urgent' then greatest(1, v_cat.sla_resolve_minutes / 2)
                 when 'low' then v_cat.sla_resolve_minutes * 2
                 else v_cat.sla_resolve_minutes end;

  insert into erp_ticket_numbers (branch_id, last_no) values (p_branch, 0) on conflict do nothing;
  update erp_ticket_numbers set last_no = last_no + 1
  where branch_id = p_branch
  returning last_no into v_no;

  insert into erp_tickets (id, branch_id, ticket_no, customer_id, sale_id, kind, category_id, priority,
                           subject, description, due_response_at, due_resolve_at, created_by)
  values (v_id, p_branch, v_no, p_customer, p_sale, p_kind, v_cat.id, v_priority,
          trim(p_subject), nullif(trim(coalesce(p_description, '')), ''),
          v_now + make_interval(mins => v_resp_min),
          v_now + make_interval(mins => v_res_min),
          auth.uid());

  insert into erp_ticket_events (ticket_id, kind, body)
  values (v_id, 'opened', trim(p_subject));

  return v_id;
end $$;

-- تعليق أو ملاحظة داخلية. أول تعليق غير داخلي من موظف غير اللي فتح التذكرة بيسجل وقت الرد الأول
create or replace function erp_ticket_comment(p_ticket uuid, p_body text, p_internal boolean default false)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_t erp_tickets%rowtype;
  v_internal boolean := coalesce(p_internal, false);
begin
  select * into v_t from erp_tickets where id = p_ticket for update;
  if not found then
    raise exception 'ticket not found';
  end if;
  if not erp_has_permission('tickets.manage', v_t.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_t.status = 'closed' then
    raise exception 'ticket is closed';
  end if;
  if length(trim(coalesce(p_body, ''))) = 0 then
    raise exception 'empty comment';
  end if;

  insert into erp_ticket_events (ticket_id, kind, body)
  values (p_ticket, case when v_internal then 'internal_note' else 'comment' end, trim(p_body));

  if not v_internal and v_t.first_response_at is null and v_t.created_by is distinct from auth.uid() then
    update erp_tickets set first_response_at = now() where id = p_ticket;
  end if;
end $$;

-- تعيين مسؤول وتغيير الأولوية (القيم الـnull معناها بدون تغيير)
-- المسؤول لازم يكون نشط وعنده tickets.manage في فرع التذكرة
create or replace function erp_ticket_update(
  p_ticket uuid,
  p_assignee uuid default null,
  p_priority text default null
) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_t erp_tickets%rowtype;
begin
  select * into v_t from erp_tickets where id = p_ticket for update;
  if not found then
    raise exception 'ticket not found';
  end if;
  if not erp_has_permission('tickets.manage', v_t.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_t.status = 'closed' then
    raise exception 'ticket is closed';
  end if;

  if p_assignee is not null and p_assignee is distinct from v_t.assignee_id then
    if not erp_user_can(p_assignee, 'tickets.manage', v_t.branch_id) then
      raise exception 'assignee is not active or has no ticket permission in this branch';
    end if;
    update erp_tickets set assignee_id = p_assignee where id = p_ticket;
    insert into erp_ticket_events (ticket_id, kind, from_value, to_value)
    values (p_ticket, 'assign', v_t.assignee_id::text, p_assignee::text);
  end if;

  if p_priority is not null and p_priority <> v_t.priority then
    if p_priority not in ('low', 'normal', 'high', 'urgent') then
      raise exception 'invalid priority';
    end if;
    update erp_tickets set priority = p_priority where id = p_ticket;
    insert into erp_ticket_events (ticket_id, kind, from_value, to_value)
    values (p_ticket, 'priority', v_t.priority, p_priority);
  end if;
end $$;

-- تغيير الحالة. الانتقالات المسموحة:
--   new -> in_progress | resolved
--   in_progress -> waiting_customer | resolved
--   waiting_customer -> in_progress | resolved
--   resolved -> closed | in_progress (إعادة فتح، بتزود reopen_count)
-- الحل والإغلاق لازم ملاحظة
create or replace function erp_ticket_set_status(p_ticket uuid, p_status text, p_note text default null)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_t erp_tickets%rowtype;
  v_ok boolean;
  v_note text := nullif(trim(coalesce(p_note, '')), '');
begin
  select * into v_t from erp_tickets where id = p_ticket for update;
  if not found then
    raise exception 'ticket not found';
  end if;
  if not erp_has_permission('tickets.manage', v_t.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  v_ok := case
    when v_t.status = 'new' and p_status in ('in_progress', 'resolved') then true
    when v_t.status = 'in_progress' and p_status in ('waiting_customer', 'resolved') then true
    when v_t.status = 'waiting_customer' and p_status in ('in_progress', 'resolved') then true
    when v_t.status = 'resolved' and p_status in ('closed', 'in_progress') then true
    else false
  end;
  if not v_ok then
    raise exception 'invalid transition % -> %', v_t.status, p_status;
  end if;
  if p_status in ('resolved', 'closed') and v_note is null then
    raise exception 'note required to resolve or close';
  end if;

  update erp_tickets
  set status = p_status,
      resolved_at = case
        when p_status = 'resolved' then now()
        when p_status = 'in_progress' then null
        else resolved_at end,
      closed_at = case when p_status = 'closed' then now() else closed_at end,
      reopen_count = case when v_t.status = 'resolved' and p_status = 'in_progress'
                          then reopen_count + 1 else reopen_count end,
      first_response_at = coalesce(first_response_at,
                                   case when p_status = 'resolved' then now() end)
  where id = p_ticket;

  insert into erp_ticket_events (ticket_id, kind, body, from_value, to_value)
  values (p_ticket, 'status', v_note, v_t.status, p_status);

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), v_t.branch_id, 'ticket_status', 'ticket', p_ticket::text,
          jsonb_build_object('status', v_t.status), jsonb_build_object('status', p_status));
end $$;

-- ========== عرض SLA للتذاكر المفتوحة ==========
-- المتأخر بيتحسب بالوقت الفعلي للرد أو الحل (أو الوقت الحالي لو لسه)
create or replace view erp_tickets_sla with (security_invoker = true) as
  select
    t.id,
    t.branch_id,
    t.ticket_no,
    t.customer_id,
    t.status,
    t.priority,
    t.assignee_id,
    t.due_response_at,
    t.due_resolve_at,
    coalesce(t.first_response_at, now()) > t.due_response_at as response_breached,
    coalesce(t.resolved_at, now()) > t.due_resolve_at as resolve_breached
  from erp_tickets t
  where t.status in ('new', 'in_progress', 'waiting_customer');

revoke all on erp_tickets_sla from anon;

-- ========== صلاحيات تنفيذ الدوال ==========
revoke execute on function erp_ticket_open(uuid, uuid, uuid, text, uuid, text, text, text) from public, anon;
revoke execute on function erp_ticket_comment(uuid, text, boolean) from public, anon;
revoke execute on function erp_ticket_update(uuid, uuid, text) from public, anon;
revoke execute on function erp_ticket_set_status(uuid, text, text) from public, anon;

grant execute on function erp_ticket_open(uuid, uuid, uuid, text, uuid, text, text, text) to authenticated;
grant execute on function erp_ticket_comment(uuid, text, boolean) to authenticated;
grant execute on function erp_ticket_update(uuid, uuid, text) to authenticated;
grant execute on function erp_ticket_set_status(uuid, text, text) to authenticated;

-- ========== RLS ==========

alter table erp_ticket_categories enable row level security;
drop policy if exists erp_ticket_categories_read on erp_ticket_categories;
create policy erp_ticket_categories_read on erp_ticket_categories for select to authenticated using (true);
drop policy if exists erp_ticket_categories_write on erp_ticket_categories;
create policy erp_ticket_categories_write on erp_ticket_categories for all to authenticated
  using (erp_has_any_branch_permission('settings.manage'))
  with check (erp_has_any_branch_permission('settings.manage'));

alter table erp_tickets enable row level security;
drop policy if exists erp_tickets_read on erp_tickets;
create policy erp_tickets_read on erp_tickets for select to authenticated
  using (erp_has_permission('tickets.manage', branch_id));
revoke insert, update, delete on erp_tickets from authenticated, anon;

alter table erp_ticket_events enable row level security;
drop policy if exists erp_ticket_events_read on erp_ticket_events;
create policy erp_ticket_events_read on erp_ticket_events for select to authenticated
  using (exists (
    select 1 from erp_tickets t
    where t.id = erp_ticket_events.ticket_id
      and erp_has_permission('tickets.manage', t.branch_id)
  ));
revoke insert, update, delete on erp_ticket_events from authenticated, anon;

commit;
