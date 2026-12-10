-- 0015: الحضور والانصراف، الإجازات، السلف، الحوافز والخصومات اليدوية (تعديل الرواتب)
-- التأمينات مش متضمنة
-- يعتمد على 0001 إلى 0014
begin;

-- ========== صلاحيات وإعدادات وحسابات ==========
insert into erp_permissions (code, module, description) values
  ('attendance.record', 'payroll', 'تسجيل الحضور والانصراف وطلبات الإجازة')
on conflict (code) do nothing;
insert into erp_role_permissions (role_id, permission_code)
select r.id, 'attendance.record' from erp_roles r
where r.code in ('owner', 'waiter_sales', 'warehouse', 'purchasing')
on conflict do nothing;

insert into erp_settings (key, value) values
  ('attendance.rules', '{"work_start":"10:00","grace_minutes":10,"work_hours":8,"weekly_off_isodow":5,"month_days":30,"absence_enabled":false}')
on conflict (key) do nothing;

insert into erp_accounts (code, name, account_type) values
  ('1400', 'سلف الموظفين', 'asset')
on conflict (code) do nothing;

create or replace function erp_rules()
returns jsonb
language sql stable security definer set search_path = public as $$
  select value from erp_settings where key = 'attendance.rules';
$$;

-- ========== الحضور والانصراف ==========
create table if not exists erp_attendance (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references erp_employees(id),
  branch_id uuid not null references erp_branches(id),
  work_date date not null,
  check_in timestamptz not null,
  check_out timestamptz,
  minutes_late int not null default 0 check (minutes_late >= 0),
  unique (employee_id, work_date)
);

alter table erp_attendance enable row level security;
create policy erp_attendance_read on erp_attendance for select to authenticated
  using (erp_has_permission('attendance.record', branch_id)
      or erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_attendance from authenticated, anon;

create or replace function erp_attendance_check_in(p_employee uuid, p_at timestamptz default now())
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  e erp_employees%rowtype;
  v_rules jsonb := erp_rules();
  v_local timestamp := p_at at time zone 'Africa/Cairo';
  v_late int;
  v_id uuid;
begin
  select * into e from erp_employees where id = p_employee and is_active;
  if not found then
    raise exception 'employee not found or inactive';
  end if;
  if not erp_has_permission('attendance.record', e.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if exists (select 1 from erp_attendance where employee_id = p_employee and work_date = v_local::date) then
    raise exception 'already checked in for this date';
  end if;
  v_late := greatest(0, floor(extract(epoch from (v_local::time - (v_rules->>'work_start')::time)) / 60)::int
                        - (v_rules->>'grace_minutes')::int);
  insert into erp_attendance (employee_id, branch_id, work_date, check_in, minutes_late)
  values (p_employee, e.branch_id, v_local::date, p_at, v_late)
  returning id into v_id;
  return v_id;
end $$;

create or replace function erp_attendance_check_out(p_employee uuid, p_at timestamptz default now())
returns void
language plpgsql security definer set search_path = public as $$
declare
  a erp_attendance%rowtype;
begin
  select * into a from erp_attendance
  where employee_id = p_employee and work_date = (p_at at time zone 'Africa/Cairo')::date;
  if not found then
    raise exception 'no check-in for this date';
  end if;
  if not erp_has_permission('attendance.record', a.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if a.check_out is not null then
    raise exception 'already checked out';
  end if;
  if p_at <= a.check_in then
    raise exception 'check-out must be after check-in';
  end if;
  update erp_attendance set check_out = p_at where id = a.id;
end $$;

-- ========== الإجازات ==========
create table if not exists erp_leave_requests (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references erp_employees(id),
  branch_id uuid not null references erp_branches(id),
  leave_type text not null check (leave_type in ('paid', 'unpaid')),
  from_date date not null,
  to_date date not null,
  reason text,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_by uuid references erp_profiles(id),
  decided_by uuid references erp_profiles(id),
  decided_at timestamptz,
  created_at timestamptz not null default now(),
  check (to_date >= from_date)
);

alter table erp_leave_requests enable row level security;
create policy erp_leave_read on erp_leave_requests for select to authenticated
  using (erp_has_permission('attendance.record', branch_id)
      or erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_leave_requests from authenticated, anon;

create or replace function erp_leave_request(
  p_employee uuid, p_type text, p_from date, p_to date, p_reason text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  e erp_employees%rowtype;
  v_id uuid;
begin
  select * into e from erp_employees where id = p_employee and is_active;
  if not found then
    raise exception 'employee not found or inactive';
  end if;
  if not erp_has_permission('attendance.record', e.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  insert into erp_leave_requests (employee_id, branch_id, leave_type, from_date, to_date, reason, created_by)
  values (p_employee, e.branch_id, p_type, p_from, p_to, p_reason, auth.uid())
  returning id into v_id;
  return v_id;
end $$;

create or replace function erp_leave_decide(p_leave uuid, p_approve boolean)
returns void
language plpgsql security definer set search_path = public as $$
declare
  l erp_leave_requests%rowtype;
begin
  select * into l from erp_leave_requests where id = p_leave for update;
  if not found then
    raise exception 'leave request not found';
  end if;
  if not erp_has_permission('payroll.manage', l.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if l.status <> 'pending' then
    raise exception 'leave request already %', l.status;
  end if;
  update erp_leave_requests
  set status = case when p_approve then 'approved' else 'rejected' end,
      decided_by = auth.uid(), decided_at = now()
  where id = p_leave;
end $$;

-- ========== السلف ==========
create table if not exists erp_advances (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references erp_employees(id),
  branch_id uuid not null references erp_branches(id),
  amount numeric(14,2) not null check (amount > 0),
  installment numeric(14,2) not null check (installment > 0),
  remaining numeric(14,2) not null check (remaining >= 0),
  status text not null default 'open' check (status in ('open', 'settled')),
  journal_entry_id uuid,
  issued_on date not null default current_date,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now(),
  check (installment <= amount)
);

create table if not exists erp_advance_deductions (
  id bigint generated always as identity primary key,
  advance_id uuid not null references erp_advances(id),
  payroll_line_id uuid not null references erp_payroll_lines(id),
  amount numeric(14,2) not null check (amount > 0),
  created_at timestamptz not null default now()
);

alter table erp_advances enable row level security;
create policy erp_advances_read on erp_advances for select to authenticated
  using (erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_advances from authenticated, anon;

alter table erp_advance_deductions enable row level security;
create policy erp_advance_deductions_read on erp_advance_deductions for select to authenticated
  using (exists (select 1 from erp_advances a where a.id = advance_id
                 and erp_has_permission('payroll.view', a.branch_id)));
revoke insert, update, delete on erp_advance_deductions from authenticated, anon;

-- صرف سلفة لموظف: بتتسدد بقسط شهري من المرتب
create or replace function erp_advance_issue(
  p_employee uuid, p_amount numeric, p_installment numeric, p_method text
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  e erp_employees%rowtype;
  v_cash_code text;
  v_adv uuid;
  v_entry uuid;
begin
  select * into e from erp_employees where id = p_employee and is_active;
  if not found then
    raise exception 'employee not found or inactive';
  end if;
  if not erp_has_permission('payroll.manage', e.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'amount must be positive';
  end if;
  if p_installment is null or p_installment <= 0 or p_installment > p_amount then
    raise exception 'installment must be positive and not more than the amount';
  end if;
  if p_method not in ('cash', 'bank') then
    raise exception 'invalid payment method';
  end if;
  v_cash_code := erp_payment_account_code(p_method);

  insert into erp_advances (employee_id, branch_id, amount, installment, remaining, created_by)
  values (p_employee, e.branch_id, p_amount, p_installment, p_amount, auth.uid())
  returning id into v_adv;

  v_entry := erp_journal_insert(current_date, 'سلفة لموظف', 'advance', v_adv::text,
    jsonb_build_array(
      jsonb_build_object('account_code', '1400', 'debit', p_amount, 'branch_id', e.branch_id,
                         'party_id', p_employee::text),
      jsonb_build_object('account_code', v_cash_code, 'credit', p_amount, 'branch_id', e.branch_id)));

  update erp_advances set journal_entry_id = v_entry where id = v_adv;
  return v_adv;
end $$;

-- ========== الحوافز والخصومات اليدوية لشهر ==========
create table if not exists erp_payroll_adjustments (
  id bigint generated always as identity primary key,
  employee_id uuid not null references erp_employees(id),
  branch_id uuid not null references erp_branches(id),
  period_month date not null,
  kind text not null check (kind in ('incentive', 'deduction')),
  amount numeric(14,2) not null check (amount > 0),
  reason text not null,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now()
);

alter table erp_payroll_adjustments enable row level security;
create policy erp_payroll_adjustments_read on erp_payroll_adjustments for select to authenticated
  using (erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_payroll_adjustments from authenticated, anon;

create or replace function erp_payroll_adjustment_add(
  p_employee uuid, p_period date, p_kind text, p_amount numeric, p_reason text
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  e erp_employees%rowtype;
  v_period date := date_trunc('month', p_period)::date;
  v_id bigint;
begin
  select * into e from erp_employees where id = p_employee;
  if not found then
    raise exception 'employee not found';
  end if;
  if not erp_has_permission('payroll.manage', e.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if exists (select 1 from erp_payroll_runs where branch_id = e.branch_id
             and period_month = v_period and status = 'approved') then
    raise exception 'payroll already approved for this period';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'amount must be positive';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'reason required';
  end if;
  insert into erp_payroll_adjustments (employee_id, branch_id, period_month, kind, amount, reason, created_by)
  values (p_employee, e.branch_id, v_period, p_kind, p_amount, trim(p_reason), auth.uid())
  returning id into v_id;
  return v_id;
end $$;

-- ========== المرتب: أعمدة إضافية وتعديل الاعتماد ==========
alter table erp_payroll_lines
  add column if not exists incentive_amount numeric(14,2) not null default 0,
  add column if not exists absence_deduction numeric(14,2) not null default 0,
  add column if not exists late_deduction numeric(14,2) not null default 0,
  add column if not exists advance_deduction numeric(14,2) not null default 0;

-- البدل الثابت بس (الخصومات اليدوية بقت من erp_payroll_adjustments)
drop function if exists erp_payroll_line_set(uuid, numeric, numeric);
create or replace function erp_payroll_line_set(p_line uuid, p_allowances numeric)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_l erp_payroll_lines%rowtype;
  v_status text;
begin
  select * into v_l from erp_payroll_lines where id = p_line for update;
  if not found then
    raise exception 'line not found';
  end if;
  if not erp_has_permission('payroll.manage', v_l.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  select status into v_status from erp_payroll_runs where id = v_l.run_id;
  if v_status <> 'draft' then
    raise exception 'payroll run is %', v_status;
  end if;
  if coalesce(p_allowances, 0) < 0 then
    raise exception 'allowances must be zero or more';
  end if;
  update erp_payroll_lines set allowances = coalesce(p_allowances, 0) where id = p_line;
end $$;

create or replace function erp_payroll_approve(p_run uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  r erp_payroll_runs%rowtype;
  l record;
  v_rules jsonb := erp_rules();
  v_off int := (v_rules->>'weekly_off_isodow')::int;
  v_month_days numeric := (v_rules->>'month_days')::numeric;
  v_hours numeric := (v_rules->>'work_hours')::numeric;
  v_absence_on boolean := coalesce((v_rules->>'absence_enabled')::boolean, false);
  v_end date;
  v_incentive numeric;
  v_manual numeric;
  v_daily numeric;
  v_hourly numeric;
  v_absent int;
  v_unpaid int;
  v_late_min int;
  v_absence_ded numeric;
  v_late_ded numeric;
  v_adv_ded numeric;
  v_short numeric;
  v_gross numeric;
  v_net numeric;
  v_lines jsonb := '[]'::jsonb;
  v_entry uuid;
  v_adv record;
  v_take numeric;
begin
  select * into r from erp_payroll_runs where id = p_run for update;
  if not found then
    raise exception 'run not found';
  end if;
  if not erp_has_permission('payroll.manage', r.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if r.status <> 'draft' then
    raise exception 'payroll run is already %', r.status;
  end if;
  v_end := least((r.period_month + interval '1 month' - interval '1 day')::date, current_date);

  for l in
    select pl.id, pl.employee_id, pl.base_salary, pl.allowances, e.profile_id
    from erp_payroll_lines pl
    join erp_employees e on e.id = pl.employee_id
    where pl.run_id = p_run
  loop
    -- حوافز وخصومات يدوية للشهر
    select coalesce(sum(amount) filter (where kind = 'incentive'), 0),
           coalesce(sum(amount) filter (where kind = 'deduction'), 0)
    into v_incentive, v_manual
    from erp_payroll_adjustments
    where employee_id = l.employee_id and period_month = r.period_month;

    v_daily := round(l.base_salary / v_month_days, 2);
    v_hourly := v_daily / v_hours;

    -- غياب وإجازات بدون أجر (أيام الشغل بس، بعد استبعاد يوم الإجازة الأسبوعية)
    select
      count(distinct d.dt) filter (where att.id is null and lp.id is null and lu.id is null),
      count(distinct d.dt) filter (where att.id is null and lp.id is null and lu.id is not null)
    into v_absent, v_unpaid
    from generate_series(r.period_month::timestamp, v_end::timestamp, interval '1 day') as d(dt)
    left join erp_attendance att on att.employee_id = l.employee_id and att.work_date = d.dt::date
    left join erp_leave_requests lp on lp.employee_id = l.employee_id and lp.status = 'approved'
         and lp.leave_type = 'paid' and d.dt::date between lp.from_date and lp.to_date
    left join erp_leave_requests lu on lu.employee_id = l.employee_id and lu.status = 'approved'
         and lu.leave_type = 'unpaid' and d.dt::date between lu.from_date and lu.to_date
    where extract(isodow from d.dt) <> v_off;

    v_absence_ded := round(coalesce(v_unpaid, 0) * v_daily
                     + case when v_absence_on then coalesce(v_absent, 0) * v_daily else 0 end, 2);

    -- تأخير بالدقيقة
    select coalesce(sum(minutes_late), 0) into v_late_min
    from erp_attendance
    where employee_id = l.employee_id and work_date between r.period_month and v_end;
    v_late_ded := round(v_late_min * v_hourly / 60, 2);

    -- أقساط السلف
    v_adv_ded := 0;
    for v_adv in
      select id, installment, remaining from erp_advances
      where employee_id = l.employee_id and status = 'open' for update
    loop
      v_take := least(v_adv.installment, v_adv.remaining);
      v_adv_ded := v_adv_ded + v_take;
      update erp_advances
      set remaining = remaining - v_take,
          status = case when remaining - v_take <= 0 then 'settled' else 'open' end
      where id = v_adv.id;
      insert into erp_advance_deductions (advance_id, payroll_line_id, amount)
      values (v_adv.id, l.id, v_take);
    end loop;

    -- عجز الكاشير المقرر خصمه
    v_short := 0;
    if l.profile_id is not null then
      select coalesce(sum(amount), 0) into v_short
      from erp_shortage_cases
      where cashier_id = l.profile_id and status = 'payroll_deduction';
    end if;

    v_gross := l.base_salary + l.allowances + v_incentive;
    v_net := v_gross - v_manual - v_absence_ded - v_late_ded - v_adv_ded - v_short;
    if v_net < 0 then
      raise exception 'net salary is negative for employee % (deductions exceed gross %)', l.employee_id, v_gross;
    end if;

    update erp_payroll_lines
    set gross = v_gross, incentive_amount = v_incentive, other_deductions = v_manual,
        absence_deduction = v_absence_ded, late_deduction = v_late_ded,
        advance_deduction = v_adv_ded, shortage_deduction = v_short, net = v_net
    where id = l.id;

    if v_short > 0 then
      update erp_shortage_cases
      set status = 'payroll_collected', payroll_line_id = l.id
      where cashier_id = l.profile_id and status = 'payroll_deduction';
    end if;

    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '6200', 'debit', v_gross,
                                                               'branch_id', r.branch_id, 'memo', 'مرتب'));
    if v_manual + v_absence_ded + v_late_ded > 0 then
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '2500',
                           'credit', v_manual + v_absence_ded + v_late_ded,
                           'branch_id', r.branch_id, 'party_id', l.employee_id::text, 'memo', 'استقطاعات'));
    end if;
    if v_adv_ded > 0 then
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '1400', 'credit', v_adv_ded,
                           'branch_id', r.branch_id, 'party_id', l.employee_id::text, 'memo', 'قسط سلفة'));
    end if;
    if v_short > 0 then
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '1300', 'credit', v_short,
                           'branch_id', r.branch_id, 'party_id', l.profile_id::text, 'memo', 'خصم عجز خزنة'));
    end if;
    if v_net > 0 then
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '2400', 'credit', v_net,
                           'branch_id', r.branch_id, 'party_id', l.employee_id::text));
    end if;
  end loop;

  v_entry := erp_journal_insert(current_date, 'مرتبات ' || to_char(r.period_month, 'YYYY-MM'),
                                'payroll', p_run::text, v_lines);

  update erp_payroll_runs
  set status = 'approved', journal_entry_id = v_entry, approved_by = auth.uid(), approved_at = now()
  where id = p_run;

  return v_entry;
end $$;

commit;
