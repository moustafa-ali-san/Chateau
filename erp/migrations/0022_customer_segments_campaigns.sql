-- 0022: تصنيف العملاء، تقييم الرضا (CSAT)، سجل التفاعلات اليدوي، والحملات بالواتساب اليدوي
-- يعتمد على 0001 إلى 0021 (خصوصاً erp_customer_summary في 0010 وtags وerp_tickets في 0021).
-- قرارات:
--  - الواتساب يدوي: الحملة بتطلع قائمة مستلمين بأرقام جاهزة، والموظف بيفتح روابط wa.me واحدة واحدة ويسجل الإرسال.
--  - الشريحة = وسم (tag) اختياري + حد أدنى للزيارات + "ما زارش من X يوم" (كلهم اختياريين).
--    العميل اللي ما عندوش زيارات بيتحسب تاريخ تسجيله بدل الزيارة الأخيرة.
--  - العميل اللي طلب ما يتواصلش معاه تسويقياً بيتستبعد، والاستبعاد بيتسجل في الـaudit.
--  - سجل التفاعلات append-only، ومنه التايم لاين في ملف العميل.
begin;

-- ========== الصلاحيات ==========
insert into erp_permissions (code, module, description) values
  ('campaigns.manage', 'crm', 'إدارة الشرائح والحملات التسويقية')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, 'campaigns.manage' from erp_roles r where r.code = 'owner'
on conflict do nothing;

-- ========== رقم الهاتف بصيغة مصرية دولية ==========
-- يقبل أرقام عربية وهندية، و+20، و0020، و01x، و1x (من غير الصفر، زي Excel)
-- يرجّع null لو الرقم مش موبايل مصري صالح
create or replace function erp_phone_intl_eg(p_phone text)
returns text
language plpgsql immutable as $$
declare
  v text;
begin
  v := regexp_replace(
         translate(coalesce(p_phone, ''), '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'),
         '[^0-9]', '', 'g');

  if v like '00%' then
    v := substr(v, 3);
  end if;
  if v ~ '^01[0125][0-9]{8}$' then
    v := '20' || substr(v, 2);
  elsif v ~ '^1[0125][0-9]{8}$' then
    v := '20' || v;
  end if;

  if v ~ '^201[0125][0-9]{8}$' then
    return v;
  end if;
  return null;
end $$;

-- ========== سجل التفاعلات (append-only) ==========
create table if not exists erp_customer_interactions (
  id bigint generated always as identity primary key,
  branch_id uuid not null references erp_branches(id),
  customer_id uuid not null references erp_customers(id),
  channel text not null check (channel in ('whatsapp', 'call', 'visit', 'email', 'other')),
  direction text not null check (direction in ('in', 'out')),
  body text check (body is null or length(body) <= 2000),
  occurred_at timestamptz not null default now(),
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now()
);

create index if not exists erp_customer_interactions_customer on erp_customer_interactions (customer_id, occurred_at);
create index if not exists erp_customer_interactions_branch on erp_customer_interactions (branch_id);

-- ========== تقييم الرضا ==========
create table if not exists erp_csat_responses (
  id bigint generated always as identity primary key,
  branch_id uuid not null references erp_branches(id),
  customer_id uuid not null references erp_customers(id),
  sale_id uuid references erp_sales(id),
  ticket_id uuid references erp_tickets(id),
  score int not null check (score between 1 and 5),
  comment text,
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  check (num_nonnulls(sale_id, ticket_id) = 1)
);

create index if not exists erp_csat_customer on erp_csat_responses (customer_id);

-- تقييم واحد لكل تذكرة وواحد لكل فاتورة
create unique index if not exists erp_csat_one_per_ticket on erp_csat_responses (ticket_id) where ticket_id is not null;
create unique index if not exists erp_csat_one_per_sale on erp_csat_responses (sale_id) where sale_id is not null;

-- ========== الشرائح ==========
create table if not exists erp_segments (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  code text not null check (length(trim(code)) > 0),
  name text not null check (length(trim(name)) > 0),
  tag text,
  min_visits int check (min_visits is null or min_visits >= 0),
  inactive_days int check (inactive_days is null or inactive_days > 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (branch_id, code),
  check (tag is not null or min_visits is not null or inactive_days is not null)
);

-- ========== استبعاد التسويق ==========
create table if not exists erp_marketing_optouts (
  customer_id uuid primary key references erp_customers(id),
  opted_out_at timestamptz not null default now(),
  set_by uuid references erp_profiles(id) default auth.uid()
);

-- ========== الحملات ==========
create table if not exists erp_campaigns (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  name text not null check (length(trim(name)) > 0),
  segment_id uuid not null references erp_segments(id),
  message text not null check (length(trim(message)) > 0),
  status text not null default 'draft' check (status in ('draft', 'ready', 'done', 'cancelled')),
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  closed_at timestamptz,
  check ((status in ('done', 'cancelled')) = (closed_at is not null))
);

create index if not exists erp_campaigns_segment on erp_campaigns (segment_id);

create table if not exists erp_campaign_recipients (
  campaign_id uuid not null references erp_campaigns(id) on delete cascade,
  customer_id uuid not null references erp_customers(id),
  wa_phone text not null,
  status text not null default 'pending' check (status in ('pending', 'sent', 'skipped')),
  sent_at timestamptz,
  primary key (campaign_id, customer_id),
  unique (campaign_id, wa_phone)
);

create index if not exists erp_campaign_recipients_customer on erp_campaign_recipients (customer_id);

-- ========== الدوال: التفاعلات والرضا ==========

create or replace function erp_interaction_log(
  p_branch uuid,
  p_customer uuid,
  p_channel text,
  p_direction text,
  p_body text default null,
  p_occurred_at timestamptz default now()
) returns bigint
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id bigint;
begin
  if not (erp_has_permission('customers.manage', p_branch)
          or erp_has_permission('sales.create', p_branch)
          or erp_has_permission('tickets.manage', p_branch)) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from erp_customers where id = p_customer) then
    raise exception 'customer not found';
  end if;

  insert into erp_customer_interactions (branch_id, customer_id, channel, direction, body, occurred_at)
  values (p_branch, p_customer, p_channel, p_direction, nullif(trim(coalesce(p_body, '')), ''), p_occurred_at)
  returning id into v_id;

  return v_id;
end $$;

-- تقييم الرضا بعد فاتورة مدفوعة أو تذكرة محلولة. الموظف اللي حل التذكرة ما يقدرش يقيّمها
create or replace function erp_csat_submit(
  p_branch uuid,
  p_customer uuid,
  p_sale uuid,
  p_ticket uuid,
  p_score int,
  p_comment text default null
) returns bigint
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id bigint;
begin
  if p_score is null or p_score < 1 or p_score > 5 then
    raise exception 'score must be between 1 and 5';
  end if;
  if num_nonnulls(p_sale, p_ticket) <> 1 then
    raise exception 'provide exactly one of sale or ticket';
  end if;

  if p_ticket is not null then
    if not erp_has_permission('tickets.manage', p_branch) then
      raise exception 'not allowed' using errcode = '42501';
    end if;
    if not exists (
      select 1 from erp_tickets t
      where t.id = p_ticket and t.branch_id = p_branch and t.customer_id = p_customer
        and t.status in ('resolved', 'closed')
        and t.assignee_id is distinct from auth.uid()
        and t.created_by is distinct from auth.uid()
    ) then
      raise exception 'ticket not found, not resolved, belongs to another customer, or was handled by you';
    end if;
  else
    if not erp_has_permission('sales.create', p_branch) then
      raise exception 'not allowed' using errcode = '42501';
    end if;
    if not exists (
      select 1 from erp_sales s
      where s.id = p_sale and s.branch_id = p_branch and s.customer_id = p_customer and s.status = 'paid'
    ) then
      raise exception 'sale not found, not paid, or belongs to another customer';
    end if;
  end if;

  begin
    insert into erp_csat_responses (branch_id, customer_id, sale_id, ticket_id, score, comment)
    values (p_branch, p_customer, p_sale, p_ticket, p_score, nullif(trim(coalesce(p_comment, '')), ''))
    returning id into v_id;
  exception when unique_violation then
    raise exception 'this sale or ticket already has a satisfaction response';
  end;

  return v_id;
end $$;

-- ========== الدوال: الشرائح والاستبعاد ==========

create or replace function erp_segment_create(
  p_branch uuid,
  p_code text,
  p_name text,
  p_tag text default null,
  p_min_visits int default null,
  p_inactive_days int default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid;
begin
  if not erp_has_permission('campaigns.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  insert into erp_segments (branch_id, code, name, tag, min_visits, inactive_days)
  values (p_branch, trim(p_code), trim(p_name), nullif(trim(coalesce(p_tag, '')), ''),
          p_min_visits, p_inactive_days)
  returning id into v_id;

  return v_id;
end $$;

-- أعضاء الشريحة: نشطين، عندهم رقم صالح، مش مستبعدين، ويطابقوا الشروط
create or replace function erp_segment_members(p_segment uuid)
returns table (customer_id uuid, full_name text, phone text, wa_phone text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  v_seg erp_segments%rowtype;
begin
  select * into v_seg from erp_segments where id = p_segment;
  if not found then
    raise exception 'segment not found';
  end if;
  if not erp_has_permission('campaigns.manage', v_seg.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  return query
  select s.customer_id, s.full_name, s.phone, erp_phone_intl_eg(s.phone)
  from erp_customer_summary s
  join erp_customers c on c.id = s.customer_id
  where c.is_active
    and erp_phone_intl_eg(s.phone) is not null
    and not exists (select 1 from erp_marketing_optouts o where o.customer_id = s.customer_id)
    and (v_seg.tag is null or v_seg.tag = any (s.tags))
    and (v_seg.min_visits is null or s.visits >= v_seg.min_visits)
    and (v_seg.inactive_days is null
         or coalesce(s.last_visit, c.created_at) < now() - make_interval(days => v_seg.inactive_days));
end $$;

-- استبعاد (true) أو رجوع (false) للعميل من الحملات
-- الاستبعاد متاح لأي حد يشتغل على العملاء، والرجوع للمدير بس
create or replace function erp_marketing_optout_set(p_branch uuid, p_customer uuid, p_opt_out boolean)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if p_opt_out then
    if not (erp_has_permission('customers.manage', p_branch) or erp_has_permission('campaigns.manage', p_branch)) then
      raise exception 'not allowed' using errcode = '42501';
    end if;
  elsif not erp_has_permission('campaigns.manage', p_branch) then
    raise exception 'only the campaigns manager can re-enable marketing' using errcode = '42501';
  end if;
  if not exists (select 1 from erp_customers where id = p_customer) then
    raise exception 'customer not found';
  end if;

  if p_opt_out then
    insert into erp_marketing_optouts (customer_id) values (p_customer) on conflict do nothing;
  else
    delete from erp_marketing_optouts where customer_id = p_customer;
  end if;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, after_data)
  values (auth.uid(), p_branch, case when p_opt_out then 'marketing_optout' else 'marketing_optin' end,
          'customer', p_customer::text, jsonb_build_object('opt_out', p_opt_out));
end $$;

-- ========== الدوال: الحملات ==========

create or replace function erp_campaign_create(
  p_branch uuid,
  p_segment uuid,
  p_name text,
  p_message text
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid;
begin
  if not erp_has_permission('campaigns.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from erp_segments where id = p_segment and branch_id = p_branch and is_active) then
    raise exception 'segment not found, inactive, or in another branch';
  end if;
  if length(trim(coalesce(p_message, ''))) = 0 then
    raise exception 'message required';
  end if;

  insert into erp_campaigns (branch_id, name, segment_id, message)
  values (p_branch, trim(p_name), p_segment, trim(p_message))
  returning id into v_id;

  return v_id;
end $$;

-- تجهيز قائمة المستلمين (من draft لـ ready). لقطة وقت التجهيز، ومفيش رقم يتكرر
create or replace function erp_campaign_prepare(p_campaign uuid)
returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_c erp_campaigns%rowtype;
  v_count int;
begin
  select * into v_c from erp_campaigns where id = p_campaign for update;
  if not found then
    raise exception 'campaign not found';
  end if;
  if not erp_has_permission('campaigns.manage', v_c.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_c.status <> 'draft' then
    raise exception 'campaign is %', v_c.status;
  end if;
  if not exists (select 1 from erp_segments where id = v_c.segment_id and is_active) then
    raise exception 'segment is inactive';
  end if;

  insert into erp_campaign_recipients (campaign_id, customer_id, wa_phone)
  select distinct on (m.wa_phone) p_campaign, m.customer_id, m.wa_phone
  from erp_segment_members(v_c.segment_id) m
  order by m.wa_phone, m.customer_id;

  get diagnostics v_count = row_count;
  if v_count = 0 then
    raise exception 'segment has no reachable customers';
  end if;

  update erp_campaigns set status = 'ready' where id = p_campaign;

  return v_count;
end $$;

-- تسجيل إن الرسالة اتبعتت يدوياً لعميل (وبيتسجل كتفاعل). العميل المستبعد أو المعطّل بيترفض
create or replace function erp_campaign_mark_sent(p_campaign uuid, p_customer uuid)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_c erp_campaigns%rowtype;
begin
  select * into v_c from erp_campaigns where id = p_campaign for update;
  if not found then
    raise exception 'campaign not found';
  end if;
  if not erp_has_permission('campaigns.manage', v_c.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_c.status <> 'ready' then
    raise exception 'campaign is %, not ready', v_c.status;
  end if;
  if exists (select 1 from erp_marketing_optouts where customer_id = p_customer)
     or not exists (select 1 from erp_customers where id = p_customer and is_active) then
    raise exception 'customer opted out or inactive';
  end if;

  update erp_campaign_recipients
  set status = 'sent', sent_at = now()
  where campaign_id = p_campaign and customer_id = p_customer and status = 'pending';

  if not found then
    raise exception 'recipient not pending';
  end if;

  insert into erp_customer_interactions (branch_id, customer_id, channel, direction, body)
  values (v_c.branch_id, p_customer, 'whatsapp', 'out', 'حملة: ' || v_c.name);
end $$;

-- إغلاق الحملة (ready -> done)، والباقي pending بيتحول skipped
create or replace function erp_campaign_close(p_campaign uuid)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_c erp_campaigns%rowtype;
begin
  select * into v_c from erp_campaigns where id = p_campaign for update;
  if not found then
    raise exception 'campaign not found';
  end if;
  if not erp_has_permission('campaigns.manage', v_c.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_c.status <> 'ready' then
    raise exception 'campaign is %, not ready', v_c.status;
  end if;

  update erp_campaign_recipients set status = 'skipped'
  where campaign_id = p_campaign and status = 'pending';

  update erp_campaigns set status = 'done', closed_at = now() where id = p_campaign;
end $$;

-- إلغاء الحملة قبل ما تتقفل (draft أو ready). المستلمين اللي لسه pending بيتحولوا skipped
create or replace function erp_campaign_cancel(p_campaign uuid)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_c erp_campaigns%rowtype;
begin
  select * into v_c from erp_campaigns where id = p_campaign for update;
  if not found then
    raise exception 'campaign not found';
  end if;
  if not erp_has_permission('campaigns.manage', v_c.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_c.status not in ('draft', 'ready') then
    raise exception 'campaign is %, cannot cancel', v_c.status;
  end if;

  update erp_campaign_recipients set status = 'skipped'
  where campaign_id = p_campaign and status = 'pending';

  update erp_campaigns set status = 'cancelled', closed_at = now() where id = p_campaign;
end $$;

-- ========== صلاحيات تنفيذ الدوال ==========
revoke execute on function erp_phone_intl_eg(text) from public, anon;
grant execute on function erp_phone_intl_eg(text) to authenticated;

revoke execute on function erp_interaction_log(uuid, uuid, text, text, text, timestamptz) from public, anon;
revoke execute on function erp_csat_submit(uuid, uuid, uuid, uuid, int, text) from public, anon;
revoke execute on function erp_segment_create(uuid, text, text, text, int, int) from public, anon;
revoke execute on function erp_segment_members(uuid) from public, anon;
revoke execute on function erp_marketing_optout_set(uuid, uuid, boolean) from public, anon;
revoke execute on function erp_campaign_create(uuid, uuid, text, text) from public, anon;
revoke execute on function erp_campaign_prepare(uuid) from public, anon;
revoke execute on function erp_campaign_mark_sent(uuid, uuid) from public, anon;
revoke execute on function erp_campaign_close(uuid) from public, anon;
revoke execute on function erp_campaign_cancel(uuid) from public, anon;

grant execute on function erp_interaction_log(uuid, uuid, text, text, text, timestamptz) to authenticated;
grant execute on function erp_csat_submit(uuid, uuid, uuid, uuid, int, text) to authenticated;
grant execute on function erp_segment_create(uuid, text, text, text, int, int) to authenticated;
grant execute on function erp_segment_members(uuid) to authenticated;
grant execute on function erp_marketing_optout_set(uuid, uuid, boolean) to authenticated;
grant execute on function erp_campaign_create(uuid, uuid, text, text) to authenticated;
grant execute on function erp_campaign_prepare(uuid) to authenticated;
grant execute on function erp_campaign_mark_sent(uuid, uuid) to authenticated;
grant execute on function erp_campaign_close(uuid) to authenticated;
grant execute on function erp_campaign_cancel(uuid) to authenticated;

-- ========== RLS ==========

alter table erp_customer_interactions enable row level security;
drop policy if exists erp_interactions_read on erp_customer_interactions;
create policy erp_interactions_read on erp_customer_interactions for select to authenticated
  using (erp_has_permission('customers.manage', branch_id)
      or erp_has_permission('sales.create', branch_id)
      or erp_has_permission('tickets.manage', branch_id));
revoke insert, update, delete on erp_customer_interactions from authenticated, anon;

alter table erp_csat_responses enable row level security;
drop policy if exists erp_csat_read on erp_csat_responses;
create policy erp_csat_read on erp_csat_responses for select to authenticated
  using (erp_has_permission('tickets.manage', branch_id) or erp_has_permission('reports.view', branch_id));
revoke insert, update, delete on erp_csat_responses from authenticated, anon;

alter table erp_segments enable row level security;
drop policy if exists erp_segments_read on erp_segments;
create policy erp_segments_read on erp_segments for select to authenticated
  using (erp_has_permission('campaigns.manage', branch_id));
revoke insert, update, delete on erp_segments from authenticated, anon;

alter table erp_marketing_optouts enable row level security;
drop policy if exists erp_optouts_read on erp_marketing_optouts;
create policy erp_optouts_read on erp_marketing_optouts for select to authenticated
  using (erp_has_any_branch_permission('campaigns.manage') or erp_has_any_branch_permission('customers.manage'));
revoke insert, update, delete on erp_marketing_optouts from authenticated, anon;

alter table erp_campaigns enable row level security;
drop policy if exists erp_campaigns_read on erp_campaigns;
create policy erp_campaigns_read on erp_campaigns for select to authenticated
  using (erp_has_permission('campaigns.manage', branch_id));
revoke insert, update, delete on erp_campaigns from authenticated, anon;

alter table erp_campaign_recipients enable row level security;
drop policy if exists erp_campaign_recipients_read on erp_campaign_recipients;
create policy erp_campaign_recipients_read on erp_campaign_recipients for select to authenticated
  using (exists (
    select 1 from erp_campaigns c
    where c.id = erp_campaign_recipients.campaign_id
      and erp_has_permission('campaigns.manage', c.branch_id)
  ));
revoke insert, update, delete on erp_campaign_recipients from authenticated, anon;

commit;
