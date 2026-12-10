-- 0016: الأوفر تايم (بيتعتمد من المدير)، رصيد الإجازات السنوي (بيحدده المدير)، تعديل قسط السلفة، وview لداش بورد الموظفين
-- يعتمد على 0001 إلى 0015
begin;

-- ========== إعدادات ==========
update erp_settings
set value = value || '{"overtime_multiplier": 1.5}'::jsonb
where key = 'attendance.rules' and not (value ? 'overtime_multiplier');

-- ========== الأوفر تايم على الحضور ==========
alter table erp_attendance
  add column if not exists overtime_minutes int not null default 0 check (overtime_minutes >= 0),
  add column if not exists overtime_decision text check (overtime_decision in ('approved', 'rejected')),
  add column if not exists overtime_approved_minutes int not null default 0 check (overtime_approved_minutes >= 0),
  add column if not exists overtime_payroll_line_id uuid references erp_payroll_lines(id);

-- الانصراف بيحسب الأوفر تايم (أي دقايق فوق عدد ساعات الشغل)
create or replace function erp_attendance_check_out(p_employee uuid, p_at timestamptz default now())
returns void
language plpgsql security definer set search_path = public as $$
declare
  a erp_attendance%rowtype;
  v_work_min int := ((erp_rules()->>'work_hours')::numeric * 60)::int;
  v_worked int;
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
  v_worked := floor(extract(epoch from (p_at - a.check_in)) / 60)::int;
  update erp_attendance
  set check_out = p_at, overtime_minutes = greatest(0, v_worked - v_work_min)
  where id = a.id;
end $$;

-- المدير بيعتمد الأوفر تايم (كله أو جزء منه، أو يرفضه)
create or replace function erp_overtime_decide(p_attendance uuid, p_approve boolean, p_minutes int default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  a erp_attendance%rowtype;
  v_min int;
begin
  select * into a from erp_attendance where id = p_attendance for update;
  if not found then
    raise exception 'attendance record not found';
  end if;
  if not erp_has_permission('payroll.manage', a.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if a.overtime_minutes <= 0 then
    raise exception 'no overtime on this record';
  end if;
  if a.overtime_decision is not null then
    raise exception 'overtime already decided';
  end if;
  if p_approve then
    v_min := coalesce(p_minutes, a.overtime_minutes);
    if v_min <= 0 or v_min > a.overtime_minutes then
      raise exception 'approved minutes must be between 1 and %', a.overtime_minutes;
    end if;
    update erp_attendance set overtime_decision = 'approved', overtime_approved_minutes = v_min
    where id = p_attendance;
  else
    update erp_attendance set overtime_decision = 'rejected', overtime_approved_minutes = 0
    where id = p_attendance;
  end if;
end $$;

-- ========== رصيد الإجازات السنوي ==========
create table if not exists erp_leave_entitlements (
  employee_id uuid not null references erp_employees(id),
  branch_id uuid not null references erp_branches(id),
  year int not null check (year between 2000 and 2100),
  days numeric(6,1) not null check (days >= 0),
  updated_by uuid references erp_profiles(id),
  updated_at timestamptz not null default now(),
  primary key (employee_id, year)
);

alter table erp_leave_entitlements enable row level security;
create policy erp_leave_entitlements_read on erp_leave_entitlements for select to authenticated
  using (erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_leave_entitlements from authenticated, anon;

-- المدير بيحدد رصيد الإجازات المدفوعة لموظف في سنة
create or replace function erp_leave_entitlement_set(p_employee uuid, p_year int, p_days numeric)
returns void
language plpgsql security definer set search_path = public as $$
declare
  e erp_employees%rowtype;
  v_old numeric;
begin
  select * into e from erp_employees where id = p_employee;
  if not found then
    raise exception 'employee not found';
  end if;
  if not erp_has_permission('payroll.manage', e.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_days is null or p_days < 0 then
    raise exception 'days must be zero or more';
  end if;
  select days into v_old from erp_leave_entitlements where employee_id = p_employee and year = p_year;
  insert into erp_leave_entitlements (employee_id, branch_id, year, days, updated_by, updated_at)
  values (p_employee, e.branch_id, p_year, p_days, auth.uid(), now())
  on conflict (employee_id, year)
  do update set days = excluded.days, updated_by = excluded.updated_by, updated_at = excluded.updated_at;
  insert into erp_audit_log (actor_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), 'leave_entitlement_changed', 'erp_employees', p_employee::text,
          jsonb_build_object('year', p_year, 'days', v_old),
          jsonb_build_object('year', p_year, 'days', p_days));
end $$;

-- الإجازة لازم تكون في سنة واحدة عشان الرصيد يتحسب صح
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
  if extract(year from p_from) <> extract(year from p_to) then
    raise exception 'leave must be within one calendar year';
  end if;
  insert into erp_leave_requests (employee_id, branch_id, leave_type, from_date, to_date, reason, created_by)
  values (p_employee, e.branch_id, p_type, p_from, p_to, p_reason, auth.uid())
  returning id into v_id;
  return v_id;
end $$;

-- الرصيد المتبقي للإجازات المدفوعة في سنة
create or replace function erp_leave_balance(p_employee uuid, p_year int)
returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((select days from erp_leave_entitlements where employee_id = p_employee and year = p_year), 0)
       - coalesce((
           select sum(least(l.to_date, make_date(p_year, 12, 31)) - greatest(l.from_date, make_date(p_year, 1, 1)) + 1)
           from erp_leave_requests l
           where l.employee_id = p_employee and l.status = 'approved' and l.leave_type = 'paid'
             and l.from_date <= make_date(p_year, 12, 31) and l.to_date >= make_date(p_year, 1, 1)
         ), 0);
$$;

-- قرار المدير على الإجازة: الإجازة المدفوعة بتتخصم من الرصيد وبتتمنع لو الرصيد مش كفاية
create or replace function erp_leave_decide(p_leave uuid, p_approve boolean)
returns void
language plpgsql security definer set search_path = public as $$
declare
  l erp_leave_requests%rowtype;
  v_year int;
  v_req int;
  v_bal numeric;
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
  if p_approve and l.leave_type = 'paid' then
    v_year := extract(year from l.from_date)::int;
    v_req := l.to_date - l.from_date + 1;
    v_bal := erp_leave_balance(l.employee_id, v_year);
    if v_req > v_bal then
      raise exception 'insufficient leave balance (balance %, requested %)', v_bal, v_req;
    end if;
  end if;
  update erp_leave_requests
  set status = case when p_approve then 'approved' else 'rejected' end,
      decided_by = auth.uid(), decided_at = now()
  where id = p_leave;
end $$;

-- ========== السلف: المدير بيعدّل القسط ==========
create or replace function erp_advance_set_installment(p_advance uuid, p_installment numeric)
returns void
language plpgsql security definer set search_path = public as $$
declare
  a erp_advances%rowtype;
begin
  select * into a from erp_advances where id = p_advance for update;
  if not found then
    raise exception 'advance not found';
  end if;
  if not erp_has_permission('payroll.manage', a.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if a.status <> 'open' then
    raise exception 'advance is settled';
  end if;
  if p_installment is null or p_installment <= 0 or p_installment > a.remaining then
    raise exception 'installment must be positive and not more than the remaining %', a.remaining;
  end if;
  update erp_advances set installment = p_installment where id = p_advance;
  insert into erp_audit_log (actor_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), 'advance_installment_changed', 'erp_advances', p_advance::text,
          jsonb_build_object('installment', a.installment),
          jsonb_build_object('installment', p_installment));
end $$;

-- ========== المرتب: الأوفر تايم المعتمد ==========
alter table erp_payroll_lines add column if not exists overtime_amount numeric(14,2) not null default 0;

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
  v_ot_mult numeric := coalesce((v_rules->>'overtime_multiplier')::numeric, 1.5);
  v_absence_on boolean := coalesce((v_rules->>'absence_enabled')::boolean, false);
  v_end date;
  v_incentive numeric;
  v_manual numeric;
  v_daily numeric;
  v_hourly numeric;
  v_absent int;
  v_unpaid int;
  v_late_min int;
  v_ot_min int;
  v_ot_amt numeric;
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
    select coalesce(sum(amount) filter (where kind = 'incentive'), 0),
           coalesce(sum(amount) filter (where kind = 'deduction'), 0)
    into v_incentive, v_manual
    from erp_payroll_adjustments
    where employee_id = l.employee_id and period_month = r.period_month;

    v_daily := round(l.base_salary / v_month_days, 2);
    v_hourly := v_daily / v_hours;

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

    select coalesce(sum(minutes_late), 0) into v_late_min
    from erp_attendance
    where employee_id = l.employee_id and work_date between r.period_month and v_end;
    v_late_ded := round(v_late_min * v_hourly / 60, 2);

    -- الأوفر تايم المعتمد وغير المدفوع (بيتدفع بمعامل الأوفر تايم)
    select coalesce(sum(overtime_approved_minutes), 0) into v_ot_min
    from erp_attendance
    where employee_id = l.employee_id and overtime_decision = 'approved'
      and overtime_payroll_line_id is null and work_date between r.period_month and v_end;
    v_ot_amt := round(v_ot_min / 60.0 * v_hourly * v_ot_mult, 2);
    update erp_attendance set overtime_payroll_line_id = l.id
    where employee_id = l.employee_id and overtime_decision = 'approved'
      and overtime_payroll_line_id is null and work_date between r.period_month and v_end;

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

    v_short := 0;
    if l.profile_id is not null then
      select coalesce(sum(amount), 0) into v_short
      from erp_shortage_cases
      where cashier_id = l.profile_id and status = 'payroll_deduction';
    end if;

    v_gross := l.base_salary + l.allowances + v_incentive + v_ot_amt;
    v_net := v_gross - v_manual - v_absence_ded - v_late_ded - v_adv_ded - v_short;
    if v_net < 0 then
      raise exception 'net salary is negative for employee % (deductions exceed gross %)', l.employee_id, v_gross;
    end if;

    update erp_payroll_lines
    set gross = v_gross, incentive_amount = v_incentive, overtime_amount = v_ot_amt,
        other_deductions = v_manual, absence_deduction = v_absence_ded, late_deduction = v_late_ded,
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

-- ========== داش بورد الموظفين (view للمدير) ==========
create or replace view erp_employee_dashboard with (security_invoker = true) as
select
  e.id as employee_id,
  e.branch_id,
  e.full_name,
  e.phone,
  e.base_salary,
  e.is_active,
  yr.y as year,
  coalesce(le.days, 0) as leave_entitlement,
  coalesce(erp_leave_balance(e.id, yr.y), 0) as leave_balance,
  coalesce(adv.open_count, 0) as open_advances,
  coalesce(adv.remaining_total, 0) as advances_remaining,
  coalesce(att.present_days, 0) as present_days_this_month,
  coalesce(att.late_minutes, 0) as late_minutes_this_month,
  coalesce(att.pending_overtime_minutes, 0) as pending_overtime_minutes
from erp_employees e
cross join lateral (select extract(year from current_date)::int as y) yr
left join erp_leave_entitlements le on le.employee_id = e.id and le.year = yr.y
left join lateral (
  select count(*) as open_count, sum(remaining) as remaining_total
  from erp_advances a where a.employee_id = e.id and a.status = 'open'
) adv on true
left join lateral (
  select count(*) as present_days,
         sum(a.minutes_late) as late_minutes,
         sum(case when a.overtime_decision is null then a.overtime_minutes else 0 end) as pending_overtime_minutes
  from erp_attendance a
  where a.employee_id = e.id and a.work_date >= date_trunc('month', current_date)::date
) att on true;

commit;
