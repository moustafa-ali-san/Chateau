-- 0019: الـpipeline (مصادر الليدز، المراحل، الليدز، الفرص، مهام المتابعة، وسجل المراحل)
-- يعتمد على 0001 إلى 0018. كل الكتابة بالدوال (security definer) زي باقي المشروع.
-- الليد اللي يتأهل بيتحول لعميل عن طريق erp_customer_find_or_create (0010).
begin;

-- ========== الصلاحيات ==========
insert into erp_permissions (code, module, description) values
  ('pipeline.manage', 'crm', 'إدارة الليدز والفرص ومهام المتابعة')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, 'pipeline.manage' from erp_roles r where r.code in ('owner', 'waiter_sales')
on conflict do nothing;

-- ========== مصادر الليدز ==========
create table if not exists erp_lead_sources (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (length(trim(code)) > 0),
  name text not null check (length(trim(name)) > 0),
  is_active boolean not null default true
);

insert into erp_lead_sources (code, name) values
  ('instagram', 'إنستجرام'),
  ('referral', 'توصية'),
  ('walk_in', 'زيارة مباشرة'),
  ('whatsapp', 'واتساب'),
  ('other', 'أخرى')
on conflict (code) do nothing;

-- ========== مراحل الفرص (قابلة للتعديل بالترتيب) ==========
create table if not exists erp_pipeline_stages (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (length(trim(code)) > 0),
  name text not null check (length(trim(name)) > 0),
  sort_order int not null unique,
  outcome text not null default 'open' check (outcome in ('open', 'won', 'lost')),
  is_active boolean not null default true
);

insert into erp_pipeline_stages (code, name, sort_order, outcome) values
  ('new', 'جديد', 1, 'open'),
  ('contacted', 'تم التواصل', 2, 'open'),
  ('interested', 'مهتم', 3, 'open'),
  ('quoted', 'تم إرسال عرض سعر', 4, 'open'),
  ('won', 'تم البيع', 5, 'won'),
  ('lost', 'خسارة', 6, 'lost')
on conflict (code) do nothing;

-- ========== الليدز ==========
create table if not exists erp_leads (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  full_name text not null check (length(trim(full_name)) > 0),
  phone text,
  source_id uuid references erp_lead_sources(id),
  owner_id uuid references erp_profiles(id),
  status text not null default 'open' check (status in ('open', 'converted', 'discarded')),
  customer_id uuid references erp_customers(id),
  notes text,
  discard_reason text,
  converted_at timestamptz,
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  unique (id, branch_id),
  check (status <> 'converted' or customer_id is not null),
  check (status <> 'discarded' or discard_reason is not null)
);

create index if not exists erp_leads_branch_status on erp_leads (branch_id, status);
create index if not exists erp_leads_owner on erp_leads (owner_id);
create index if not exists erp_leads_customer on erp_leads (customer_id);
create index if not exists erp_leads_source on erp_leads (source_id);
create index if not exists erp_leads_phone on erp_leads (branch_id, phone) where phone is not null;

-- ========== الفرص (مرتبطة بليد أو عميل) ==========
create table if not exists erp_opportunities (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  lead_id uuid references erp_leads(id),
  customer_id uuid references erp_customers(id),
  stage_id uuid not null references erp_pipeline_stages(id),
  title text not null check (length(trim(title)) > 0),
  expected_value numeric(14,2) not null default 0 check (expected_value >= 0),
  expected_close_on date,
  owner_id uuid references erp_profiles(id),
  lost_reason text,
  closed_at timestamptz,
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  unique (id, branch_id),
  check (lead_id is not null or customer_id is not null)
);

create index if not exists erp_opportunities_branch_stage on erp_opportunities (branch_id, stage_id);
create index if not exists erp_opportunities_lead on erp_opportunities (lead_id);
create index if not exists erp_opportunities_customer on erp_opportunities (customer_id);
create index if not exists erp_opportunities_owner on erp_opportunities (owner_id);

-- ========== سجل تغيير المراحل (append-only) ==========
create table if not exists erp_opportunity_stage_history (
  id bigint generated always as identity primary key,
  opportunity_id uuid not null references erp_opportunities(id),
  from_stage_id uuid references erp_pipeline_stages(id),
  to_stage_id uuid not null references erp_pipeline_stages(id),
  changed_by uuid references erp_profiles(id) default auth.uid(),
  changed_at timestamptz not null default now(),
  note text
);

create index if not exists erp_opp_history_opp on erp_opportunity_stage_history (opportunity_id);

-- ========== مهام المتابعة ==========
create table if not exists erp_follow_up_tasks (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  opportunity_id uuid references erp_opportunities(id) on delete restrict,
  lead_id uuid references erp_leads(id) on delete restrict,
  customer_id uuid references erp_customers(id),
  assignee_id uuid references erp_profiles(id),
  title text not null check (length(trim(title)) > 0),
  due_at timestamptz not null,
  status text not null default 'open' check (status in ('open', 'done', 'cancelled')),
  completed_at timestamptz,
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  check (opportunity_id is not null or lead_id is not null or customer_id is not null),
  check ((status = 'done') = (completed_at is not null))
);

create index if not exists erp_follow_up_tasks_due on erp_follow_up_tasks (branch_id, status, due_at);
create index if not exists erp_follow_up_tasks_assignee on erp_follow_up_tasks (assignee_id, status, due_at);
create index if not exists erp_follow_up_tasks_opp on erp_follow_up_tasks (opportunity_id);
create index if not exists erp_follow_up_tasks_lead on erp_follow_up_tasks (lead_id);

-- ========== الدوال: الليدز ==========

create or replace function erp_lead_create(
  p_branch uuid,
  p_full_name text,
  p_phone text default null,
  p_source uuid default null,
  p_owner uuid default null,
  p_notes text default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid;
begin
  if not erp_has_permission('pipeline.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_source is not null and not exists (select 1 from erp_lead_sources where id = p_source and is_active) then
    raise exception 'lead source not found or inactive';
  end if;
  if p_owner is not null and not exists (select 1 from erp_profiles where id = p_owner and is_active) then
    raise exception 'owner not found or inactive';
  end if;

  insert into erp_leads (branch_id, full_name, phone, source_id, owner_id, notes, created_by)
  values (p_branch, trim(p_full_name), nullif(trim(coalesce(p_phone, '')), ''),
          p_source, coalesce(p_owner, auth.uid()), p_notes, auth.uid())
  returning id into v_id;

  return v_id;
end $$;

create or replace function erp_lead_discard(p_lead uuid, p_reason text)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_lead erp_leads%rowtype;
begin
  select * into v_lead from erp_leads where id = p_lead for update;
  if not found then
    raise exception 'lead not found';
  end if;
  if not erp_has_permission('pipeline.manage', v_lead.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_lead.status <> 'open' then
    raise exception 'lead is %', v_lead.status;
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'discard reason required';
  end if;

  update erp_leads set status = 'discarded', discard_reason = trim(p_reason) where id = p_lead;

  update erp_follow_up_tasks set status = 'cancelled'
  where lead_id = p_lead and status = 'open';
end $$;

-- تحويل الليد لعميل (بيستخدم العميل الموجود لو الموبايل متسجل، وبيرفض لو متعطّل)
create or replace function erp_lead_convert(p_lead uuid)
returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_lead erp_leads%rowtype;
  v_customer uuid;
begin
  select * into v_lead from erp_leads where id = p_lead for update;
  if not found then
    raise exception 'lead not found';
  end if;
  if not erp_has_permission('pipeline.manage', v_lead.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_lead.status <> 'open' then
    raise exception 'lead is %', v_lead.status;
  end if;

  if v_lead.phone is not null and exists (
    select 1 from erp_customers where phone = v_lead.phone and not is_active
  ) then
    raise exception 'customer with this phone is inactive';
  end if;

  v_customer := erp_customer_find_or_create(v_lead.full_name, v_lead.phone);

  update erp_leads
  set status = 'converted', customer_id = v_customer, converted_at = now()
  where id = p_lead;

  update erp_opportunities set customer_id = v_customer
  where lead_id = p_lead and customer_id is null;

  update erp_follow_up_tasks set customer_id = v_customer
  where lead_id = p_lead and customer_id is null;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, after_data)
  values (auth.uid(), v_lead.branch_id, 'convert', 'lead', p_lead::text,
          jsonb_build_object('customer_id', v_customer));

  return v_customer;
end $$;

-- ========== الدوال: الفرص ==========

-- الفرع بيتمرر صراحة ولازم يطابق فرع الليد لو فيه ليد.
-- الفرصة بتبدأ بأول مرحلة مفتوحة.
create or replace function erp_opportunity_create(
  p_branch uuid,
  p_lead uuid,
  p_customer uuid,
  p_title text,
  p_expected_value numeric default 0,
  p_expected_close_on date default null,
  p_owner uuid default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_stage uuid;
  v_id uuid;
begin
  if not erp_has_permission('pipeline.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  if p_lead is null and p_customer is null then
    raise exception 'lead or customer required';
  end if;
  if p_lead is not null and not exists (
    select 1 from erp_leads where id = p_lead and branch_id = p_branch and status = 'open'
  ) then
    raise exception 'lead not found, not open, or in another branch';
  end if;
  if p_customer is not null and not exists (
    select 1 from erp_customers where id = p_customer and is_active
  ) then
    raise exception 'customer not found or inactive';
  end if;
  if p_owner is not null and not exists (select 1 from erp_profiles where id = p_owner and is_active) then
    raise exception 'owner not found or inactive';
  end if;

  select id into v_stage from erp_pipeline_stages
  where is_active and outcome = 'open' order by sort_order limit 1;

  insert into erp_opportunities (branch_id, lead_id, customer_id, stage_id, title,
                                 expected_value, expected_close_on, owner_id)
  values (p_branch, p_lead, p_customer, v_stage, trim(p_title),
          coalesce(p_expected_value, 0), p_expected_close_on, coalesce(p_owner, auth.uid()))
  returning id into v_id;

  insert into erp_opportunity_stage_history (opportunity_id, to_stage_id)
  values (v_id, v_stage);

  return v_id;
end $$;

-- نقل الفرصة لمرحلة. النقل لـ won لازم يكون ليها عميل، والخسارة لازم سبب
create or replace function erp_opportunity_move(
  p_opportunity uuid,
  p_stage uuid,
  p_lost_reason text default null,
  p_note text default null
) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_opp erp_opportunities%rowtype;
  v_outcome text;
begin
  select * into v_opp from erp_opportunities where id = p_opportunity for update;
  if not found then
    raise exception 'opportunity not found';
  end if;
  if not erp_has_permission('pipeline.manage', v_opp.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_opp.closed_at is not null then
    raise exception 'opportunity is closed';
  end if;

  select outcome into v_outcome from erp_pipeline_stages where id = p_stage and is_active;
  if v_outcome is null then
    raise exception 'stage not found or inactive';
  end if;
  if v_outcome = 'won' and v_opp.customer_id is null then
    raise exception 'opportunity needs a customer before winning (convert the lead first)';
  end if;
  if v_outcome = 'lost' and length(trim(coalesce(p_lost_reason, ''))) = 0 then
    raise exception 'lost reason required';
  end if;

  update erp_opportunities
  set stage_id = p_stage,
      lost_reason = case when v_outcome = 'lost' then trim(p_lost_reason) else lost_reason end,
      closed_at = case when v_outcome in ('won', 'lost') then now() else null end
  where id = p_opportunity;

  insert into erp_opportunity_stage_history (opportunity_id, from_stage_id, to_stage_id, note)
  values (p_opportunity, v_opp.stage_id, p_stage, coalesce(p_note, p_lost_reason));

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), v_opp.branch_id, 'stage_move', 'opportunity', p_opportunity::text,
          jsonb_build_object('stage_id', v_opp.stage_id),
          jsonb_build_object('stage_id', p_stage, 'outcome', v_outcome));
end $$;

-- ========== الدوال: مهام المتابعة ==========

-- الفرع بييجي من الأب (فرصة أو ليد)، مش من المستدعي
create or replace function erp_follow_up_create(
  p_opportunity uuid,
  p_lead uuid,
  p_customer uuid,
  p_title text,
  p_due_at timestamptz,
  p_assignee uuid default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_branch uuid;
  v_id uuid;
begin
  if p_opportunity is not null then
    select branch_id into v_branch from erp_opportunities where id = p_opportunity and closed_at is null;
  elsif p_lead is not null then
    select branch_id into v_branch from erp_leads where id = p_lead and status = 'open';
  else
    raise exception 'opportunity or lead required';
  end if;
  if v_branch is null then
    raise exception 'parent not found or closed';
  end if;
  if not erp_has_permission('pipeline.manage', v_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_assignee is not null and not exists (select 1 from erp_profiles where id = p_assignee and is_active) then
    raise exception 'assignee not found or inactive';
  end if;

  insert into erp_follow_up_tasks (branch_id, opportunity_id, lead_id, customer_id, assignee_id, title, due_at)
  values (v_branch, p_opportunity, p_lead, p_customer, coalesce(p_assignee, auth.uid()), trim(p_title), p_due_at)
  returning id into v_id;

  return v_id;
end $$;

-- إنهاء أو إلغاء مهمة: المسؤول عنها أو أي حد عنده الصلاحية
create or replace function erp_follow_up_close(p_task uuid, p_status text)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_task erp_follow_up_tasks%rowtype;
begin
  if p_status not in ('done', 'cancelled') then
    raise exception 'invalid status';
  end if;

  select * into v_task from erp_follow_up_tasks where id = p_task for update;
  if not found then
    raise exception 'task not found';
  end if;
  if v_task.status <> 'open' then
    raise exception 'task is %', v_task.status;
  end if;
  if v_task.assignee_id is distinct from auth.uid()
     and not erp_has_permission('pipeline.manage', v_task.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  update erp_follow_up_tasks
  set status = p_status,
      completed_at = case when p_status = 'done' then now() else null end
  where id = p_task;
end $$;

-- ========== صلاحيات تنفيذ الدوال ==========
revoke execute on function erp_lead_create(uuid, text, text, uuid, uuid, text) from public, anon;
revoke execute on function erp_lead_discard(uuid, text) from public, anon;
revoke execute on function erp_lead_convert(uuid) from public, anon;
revoke execute on function erp_opportunity_create(uuid, uuid, uuid, text, numeric, date, uuid) from public, anon;
revoke execute on function erp_opportunity_move(uuid, uuid, text, text) from public, anon;
revoke execute on function erp_follow_up_create(uuid, uuid, uuid, text, timestamptz, uuid) from public, anon;
revoke execute on function erp_follow_up_close(uuid, text) from public, anon;

grant execute on function erp_lead_create(uuid, text, text, uuid, uuid, text) to authenticated;
grant execute on function erp_lead_discard(uuid, text) to authenticated;
grant execute on function erp_lead_convert(uuid) to authenticated;
grant execute on function erp_opportunity_create(uuid, uuid, uuid, text, numeric, date, uuid) to authenticated;
grant execute on function erp_opportunity_move(uuid, uuid, text, text) to authenticated;
grant execute on function erp_follow_up_create(uuid, uuid, uuid, text, timestamptz, uuid) to authenticated;
grant execute on function erp_follow_up_close(uuid, text) to authenticated;

-- ========== RLS ==========

alter table erp_lead_sources enable row level security;
drop policy if exists erp_lead_sources_read on erp_lead_sources;
create policy erp_lead_sources_read on erp_lead_sources for select to authenticated using (true);
drop policy if exists erp_lead_sources_write on erp_lead_sources;
create policy erp_lead_sources_write on erp_lead_sources for all to authenticated
  using (erp_has_any_branch_permission('settings.manage'))
  with check (erp_has_any_branch_permission('settings.manage'));

alter table erp_pipeline_stages enable row level security;
drop policy if exists erp_pipeline_stages_read on erp_pipeline_stages;
create policy erp_pipeline_stages_read on erp_pipeline_stages for select to authenticated using (true);
drop policy if exists erp_pipeline_stages_write on erp_pipeline_stages;
create policy erp_pipeline_stages_write on erp_pipeline_stages for all to authenticated
  using (erp_has_any_branch_permission('settings.manage'))
  with check (erp_has_any_branch_permission('settings.manage'));

alter table erp_leads enable row level security;
drop policy if exists erp_leads_read on erp_leads;
create policy erp_leads_read on erp_leads for select to authenticated
  using (erp_has_permission('pipeline.manage', branch_id));
revoke insert, update, delete on erp_leads from authenticated, anon;

alter table erp_opportunities enable row level security;
drop policy if exists erp_opportunities_read on erp_opportunities;
create policy erp_opportunities_read on erp_opportunities for select to authenticated
  using (erp_has_permission('pipeline.manage', branch_id));
revoke insert, update, delete on erp_opportunities from authenticated, anon;

alter table erp_opportunity_stage_history enable row level security;
drop policy if exists erp_opp_history_read on erp_opportunity_stage_history;
create policy erp_opp_history_read on erp_opportunity_stage_history for select to authenticated
  using (exists (
    select 1 from erp_opportunities o
    where o.id = erp_opportunity_stage_history.opportunity_id
      and erp_has_permission('pipeline.manage', o.branch_id)
  ));
revoke insert, update, delete on erp_opportunity_stage_history from authenticated, anon;

alter table erp_follow_up_tasks enable row level security;
drop policy if exists erp_follow_up_tasks_read on erp_follow_up_tasks;
create policy erp_follow_up_tasks_read on erp_follow_up_tasks for select to authenticated
  using (erp_has_permission('pipeline.manage', branch_id) or assignee_id = auth.uid());
revoke insert, update, delete on erp_follow_up_tasks from authenticated, anon;

commit;
