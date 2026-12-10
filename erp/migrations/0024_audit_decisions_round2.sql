-- 0024: تطبيق قرارات المالك على البنود المفتوحة من الأوديت (erp/audit-2026-12.md)
-- يعتمد على 0001 إلى 0023
--  1c) تحويل الدرج للخزنة: الكاشير بيطلب، والمالك بيعتمد
--  2a) الرصيد الافتتاحي للدرج: أول وردية بتتحول من الخزنة للدرج
--  3a) تقرير أرصدة الخزنة بيشمل 1001
--  H5) الوضع الحالي مطابق (المالك والمخزن بس) فمفيش تغيير
--  H6b) تحصيل العميل لازم رقم إيصال
--  M1 ) الوضع الحالي مطابق (الاستقطاعات على 2500) فمفيش تغيير
--  M2b) الاعتماد قبل نهاية الشهر لازم سبب مكتوب
--  M6a) دور الكاشير منفصل عن الويتر
--  M8b) العكس اليدوي لازم سبب، ويتسجل في سجل التدقيق
--  M10a) قفل صف العميل وقت البيع الآجل
begin;

-- ========== 1c: صلاحية اعتماد تحويل الدرج ==========
insert into erp_permissions (code, module, description) values
  ('drawer.approve', 'accounting', 'اعتماد تحويل الدرج للخزنة')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, 'drawer.approve' from erp_roles r where r.code = 'owner'
on conflict do nothing;

-- ========== 1c: طلبات تحويل الدرج ==========
drop function if exists erp_drawer_to_safe(uuid, numeric, text);

create table if not exists erp_drawer_transfers (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  amount numeric(14,2) not null check (amount > 0),
  note text,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  requested_by uuid references erp_profiles(id),
  requested_at timestamptz not null default now(),
  decided_by uuid references erp_profiles(id),
  decided_at timestamptz,
  journal_entry_id uuid
);

alter table erp_drawer_transfers enable row level security;
create policy erp_drawer_transfers_read on erp_drawer_transfers for select to authenticated
  using (erp_has_permission('drawer.approve', branch_id) or erp_has_permission('sales.create', branch_id));
revoke insert, update, delete on erp_drawer_transfers from authenticated, anon;

-- الكاشير بيطلب التحويل (لازم وردية مفتوحة)، والمالك بيتبلغ
create or replace function erp_drawer_request(p_branch uuid, p_amount numeric, p_note text default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  if not erp_has_permission('sales.create', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'amount must be positive';
  end if;
  if not exists (select 1 from erp_shifts where branch_id = p_branch and closed_at is null) then
    raise exception 'no open shift for this branch';
  end if;

  insert into erp_drawer_transfers (branch_id, amount, note, requested_by)
  values (p_branch, p_amount, nullif(trim(p_note), ''), auth.uid())
  returning id into v_id;

  perform erp_notify_permission('drawer.approve', p_branch, 'drawer_transfer',
    'طلب تحويل من الدرج للخزنة',
    'مبلغ ' || p_amount::text || ' ج.م، محتاج اعتمادك',
    'drawer_transfer', v_id::text);

  return v_id;
end $$;

-- المالك بيعتمد أو يرفض. الاعتماد بيقيّد التحويل (من الدرج للخزنة) ولازم وردية مفتوحة
create or replace function erp_drawer_decide(p_transfer uuid, p_approve boolean)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  t erp_drawer_transfers%rowtype;
  v_entry uuid := null;
begin
  select * into t from erp_drawer_transfers where id = p_transfer for update;
  if not found then
    raise exception 'transfer not found';
  end if;
  if not erp_has_permission('drawer.approve', t.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if t.status <> 'pending' then
    raise exception 'transfer already %', t.status;
  end if;

  if p_approve then
    if not exists (select 1 from erp_shifts where branch_id = t.branch_id and closed_at is null) then
      raise exception 'no open shift for this branch';
    end if;
    v_entry := erp_journal_insert(current_date, coalesce(t.note, 'تحويل من درج الكاشير للخزنة'),
      'drawer_transfer', t.id::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '1000', 'debit', t.amount, 'branch_id', t.branch_id),
        jsonb_build_object('account_code', '1001', 'credit', t.amount, 'branch_id', t.branch_id)));
  end if;

  update erp_drawer_transfers
  set status = case when p_approve then 'approved' else 'rejected' end,
      decided_by = auth.uid(), decided_at = now(), journal_entry_id = v_entry
  where id = p_transfer;

  update erp_notifications set read_at = now()
  where ref_type = 'drawer_transfer' and ref_id = p_transfer::text and read_at is null;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, after_data)
  values (auth.uid(), t.branch_id, 'drawer_transfer_decided', 'erp_drawer_transfers', p_transfer::text,
          jsonb_build_object('approve', p_approve, 'amount', t.amount, 'journal_entry_id', v_entry));

  return v_entry;
end $$;

-- ========== 2a: فتح الوردية، والرصيد الافتتاحي لأول وردية بيتحول من الخزنة للدرج ==========
create or replace function erp_shift_open(p_branch uuid, p_opening_cash numeric default 0)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
  v_last numeric;
  v_open numeric;
begin
  if not erp_has_permission('sales.create', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  select closing_cash into v_last
  from erp_shifts
  where branch_id = p_branch and closed_at is not null
  order by closed_at desc
  limit 1;

  if v_last is not null then
    -- C1: الرصيد من آخر إقفال
    if p_opening_cash is not null and round(p_opening_cash, 2) <> round(v_last, 2) then
      raise exception 'opening cash must equal last closing cash (%)', v_last;
    end if;
    v_open := v_last;
  else
    v_open := coalesce(p_opening_cash, 0);
    if v_open < 0 then
      raise exception 'opening cash must be zero or more';
    end if;
    if v_open > 0 then
      -- القيد بيتسجل قبل وقت فتح الوردية، عشان ما يدخلش في حركة الوردية (الرصيد الافتتاحي متحسب بالفعل)
      perform erp_journal_insert(current_date, 'رصيد افتتاحي للدرج (تحويل من الخزنة)', 'shift_float', p_branch::text,
        jsonb_build_array(
          jsonb_build_object('account_code', '1001', 'debit', v_open, 'branch_id', p_branch),
          jsonb_build_object('account_code', '1000', 'credit', v_open, 'branch_id', p_branch)));
    end if;
  end if;

  insert into erp_shifts (branch_id, opened_by, opening_cash, opened_at)
  values (p_branch, auth.uid(), v_open, clock_timestamp())
  returning id into v_id;
  return v_id;
end $$;

-- ========== 3a: تقرير أرصدة الخزنة يشمل درج الكاشير ==========
create or replace view erp_cash_bank_balances with (security_invoker = true) as
  select
    l.branch_id,
    a.code,
    a.name,
    sum(l.debit - l.credit) as balance
  from erp_journal_lines l
  join erp_accounts a on a.id = l.account_id
  where a.code in ('1000', '1001', '1010') and l.branch_id is not null
  group by l.branch_id, a.code, a.name;

-- ========== M6a: فصل الكاشير عن الويتر ==========
insert into erp_roles (code, name) values ('cashier', 'كاشير')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, m.perm from erp_roles r
join (values ('sales.create'), ('customers.manage')) as m(perm) on true
where r.code = 'cashier'
on conflict do nothing;

-- الويتر ما يفوترش: الفوترة (sales.create) بقت للكاشير بس
delete from erp_role_permissions rp
using erp_roles r
where rp.role_id = r.id and r.code = 'waiter_sales' and rp.permission_code = 'sales.create';

-- ========== H6b: التحصيل من العميل لازم رقم إيصال ==========
create or replace function erp_customer_collect(
  p_customer uuid,
  p_branch uuid,
  p_amount numeric,
  p_method text,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_cash_code text;
begin
  if not erp_has_permission('sales.create', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'amount must be positive';
  end if;
  if p_note is null or length(trim(p_note)) = 0 then
    raise exception 'receipt number required';
  end if;
  if not exists (select 1 from erp_customers where id = p_customer) then
    raise exception 'customer not found';
  end if;

  v_cash_code := erp_payment_account_code(p_method);
  if v_cash_code is null then
    raise exception 'invalid payment method';
  end if;

  return erp_journal_insert(current_date, 'تحصيل من عميل - إيصال ' || trim(p_note), 'customer_collection', p_customer::text,
    jsonb_build_array(
      jsonb_build_object('account_code', v_cash_code, 'debit', p_amount, 'branch_id', p_branch),
      jsonb_build_object('account_code', '1200', 'credit', p_amount, 'branch_id', p_branch,
                         'party_id', p_customer::text, 'memo', trim(p_note))
    ));
end $$;

-- ========== M8b: العكس اليدوي بسبب مكتوب وبيتسجل في سجل التدقيق ==========
create or replace function erp_reverse_journal(p_entry uuid, p_reason text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_new uuid;
  v_source text;
begin
  if not erp_has_any_branch_permission('accounting.post') then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_reason is null or length(trim(p_reason)) < 5 then
    raise exception 'reason required (at least 5 characters)';
  end if;

  select source_type into v_source from erp_journal_entries where id = p_entry;
  v_new := erp_reverse_journal_internal(p_entry, trim(p_reason));

  insert into erp_audit_log (actor_id, action, entity, entity_id, after_data)
  values (auth.uid(), 'journal_reversed_manual', 'erp_journal_entries', p_entry::text,
          jsonb_build_object('reason', trim(p_reason), 'reversal_entry', v_new, 'source_type', v_source));

  return v_new;
end $$;

-- ========== M10a: قفل صف العميل وقت البيع الآجل ==========
-- النسخة الأساسية (من 0023) بقت erp_sale_create_core، والغلاف بيقفل صف العميل قبل ما يحسب الحد
alter function erp_sale_create(uuid, uuid, uuid, uuid, jsonb, jsonb, text) rename to erp_sale_create_core;
revoke execute on function erp_sale_create_core(uuid, uuid, uuid, uuid, jsonb, jsonb, text)
  from public, anon, authenticated;

create or replace function erp_sale_create(
  p_branch uuid,
  p_shift uuid,
  p_location uuid,
  p_customer uuid,
  p_lines jsonb,
  p_payments jsonb,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
begin
  if p_customer is not null and exists (
    select 1 from jsonb_array_elements(p_payments) as x(value) where x.value->>'method' = 'credit'
  ) then
    perform 1 from erp_customers where id = p_customer for update;
  end if;
  return erp_sale_create_core(p_branch, p_shift, p_location, p_customer, p_lines, p_payments, p_note);
end $$;

revoke execute on function erp_sale_create(uuid, uuid, uuid, uuid, jsonb, jsonb, text) from public, anon;
grant execute on function erp_sale_create(uuid, uuid, uuid, uuid, jsonb, jsonb, text) to authenticated;

-- ========== M2b: الاعتماد قبل نهاية الشهر لازم سبب ==========
-- النسخة الأساسية (من 0023) بقت erp_payroll_approve_core، والغلاف بيتحقق من السبب ويسجله
alter function erp_payroll_approve(uuid) rename to erp_payroll_approve_core;
revoke execute on function erp_payroll_approve_core(uuid) from public, anon, authenticated;

create or replace function erp_payroll_approve(p_run uuid, p_reason text default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  r erp_payroll_runs%rowtype;
  v_entry uuid;
  v_early boolean;
begin
  select * into r from erp_payroll_runs where id = p_run;
  if not found then
    raise exception 'run not found';
  end if;

  v_early := (r.period_month + interval '1 month' - interval '1 day')::date > current_date;
  if v_early and (p_reason is null or length(trim(p_reason)) = 0) then
    raise exception 'approval before month end requires a reason';
  end if;

  v_entry := erp_payroll_approve_core(p_run);

  if v_early then
    insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, after_data)
    values (auth.uid(), r.branch_id, 'payroll_early_approval', 'erp_payroll_runs', p_run::text,
            jsonb_build_object('reason', trim(p_reason), 'period_month', r.period_month));
  end if;

  return v_entry;
end $$;

revoke execute on function erp_payroll_approve(uuid, text) from public, anon;
grant execute on function erp_payroll_approve(uuid, text) to authenticated;

commit;
