-- 0014: موديول الرواتب (v1)
-- الموظفين، المسيرات الشهرية لكل فرع، خصم عجز الخزنة من الكاشير، صرف الصافي
-- النسخة دي مش بتحسب تأمينات اجتماعية ولا ضرايب على المرتبات
-- يعتمد على 0001 إلى 0013
begin;

-- ========== صلاحيات ==========
insert into erp_permissions (code, module, description) values
  ('payroll.manage', 'payroll', 'إدارة الموظفين والمرتبات وصرفها'),
  ('payroll.view',   'payroll', 'عرض الموظفين والمرتبات')
on conflict (code) do nothing;
insert into erp_role_permissions (role_id, permission_code)
select r.id, p.code from erp_roles r
join (values ('owner','payroll.manage'), ('owner','payroll.view'), ('accountant','payroll.view')) as p(role_code, code)
  on p.role_code = r.code
on conflict do nothing;

-- ========== حسابات ==========
insert into erp_accounts (code, name, account_type) values
  ('2400', 'مرتبات مستحقة للموظفين', 'liability'),
  ('2500', 'استقطاعات مستحقة', 'liability')
on conflict (code) do nothing;

-- ========== الموظفين ==========
create table if not exists erp_employees (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  profile_id uuid unique references erp_profiles(id),
  full_name text not null,
  phone text,
  base_salary numeric(14,2) not null check (base_salary >= 0),
  is_active boolean not null default true,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now()
);

alter table erp_employees enable row level security;
create policy erp_employees_read on erp_employees for select to authenticated
  using (erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_employees from authenticated, anon;

create or replace function erp_employee_create(
  p_branch uuid, p_name text, p_phone text, p_base numeric, p_profile uuid default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  if not erp_has_permission('payroll.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_name is null or length(trim(p_name)) = 0 then
    raise exception 'name required';
  end if;
  if p_base is null or p_base < 0 then
    raise exception 'base salary must be zero or more';
  end if;
  insert into erp_employees (branch_id, profile_id, full_name, phone, base_salary, created_by)
  values (p_branch, p_profile, trim(p_name), nullif(trim(coalesce(p_phone, '')), ''), p_base, auth.uid())
  returning id into v_id;
  insert into erp_audit_log (actor_id, action, entity, entity_id, after_data)
  values (auth.uid(), 'employee_created', 'erp_employees', v_id::text,
          jsonb_build_object('branch_id', p_branch, 'base_salary', p_base));
  return v_id;
end $$;

create or replace function erp_employee_set_salary(p_employee uuid, p_base numeric)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_e erp_employees%rowtype;
begin
  select * into v_e from erp_employees where id = p_employee for update;
  if not found then
    raise exception 'employee not found';
  end if;
  if not erp_has_permission('payroll.manage', v_e.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_base is null or p_base < 0 then
    raise exception 'base salary must be zero or more';
  end if;
  update erp_employees set base_salary = p_base where id = p_employee;
  insert into erp_audit_log (actor_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), 'salary_changed', 'erp_employees', p_employee::text,
          jsonb_build_object('base_salary', v_e.base_salary),
          jsonb_build_object('base_salary', p_base));
end $$;

-- ========== المسيرات ==========
create table if not exists erp_payroll_runs (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  period_month date not null,
  status text not null default 'draft' check (status in ('draft', 'approved')),
  journal_entry_id uuid,
  created_by uuid references erp_profiles(id),
  approved_by uuid references erp_profiles(id),
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  unique (branch_id, period_month)
);

create table if not exists erp_payroll_lines (
  id uuid primary key default gen_random_uuid(),
  run_id uuid not null references erp_payroll_runs(id) on delete cascade,
  employee_id uuid not null references erp_employees(id),
  branch_id uuid not null references erp_branches(id),
  base_salary numeric(14,2) not null,
  allowances numeric(14,2) not null default 0 check (allowances >= 0),
  other_deductions numeric(14,2) not null default 0 check (other_deductions >= 0),
  shortage_deduction numeric(14,2) not null default 0,
  gross numeric(14,2) not null default 0,
  net numeric(14,2) not null default 0,
  paid_at timestamptz,
  paid_method text check (paid_method in ('cash', 'bank')),
  payment_entry_id uuid,
  unique (run_id, employee_id)
);

-- ربط حالات العجز بالمسير اللي اتخصم منه
alter table erp_shortage_cases add column if not exists payroll_line_id uuid references erp_payroll_lines(id);
alter table erp_shortage_cases drop constraint if exists erp_shortage_cases_status_check;
alter table erp_shortage_cases add constraint erp_shortage_cases_status_check
  check (status in ('pending', 'collected', 'payroll_deduction', 'payroll_collected', 'waived'));

alter table erp_payroll_runs enable row level security;
create policy erp_payroll_runs_read on erp_payroll_runs for select to authenticated
  using (erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_payroll_runs from authenticated, anon;

alter table erp_payroll_lines enable row level security;
create policy erp_payroll_lines_read on erp_payroll_lines for select to authenticated
  using (erp_has_permission('payroll.view', branch_id));
revoke insert, update, delete on erp_payroll_lines from authenticated, anon;

-- إنشاء مسير شهر لفرع: سطر لكل موظف نشط بالراتب الأساسي
create or replace function erp_payroll_run_create(p_branch uuid, p_period date)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_run uuid;
  v_period date := date_trunc('month', p_period)::date;
  v_count int;
begin
  if not erp_has_permission('payroll.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  insert into erp_payroll_runs (branch_id, period_month, created_by)
  values (p_branch, v_period, auth.uid())
  returning id into v_run;

  insert into erp_payroll_lines (run_id, employee_id, branch_id, base_salary)
  select v_run, e.id, e.branch_id, e.base_salary
  from erp_employees e
  where e.branch_id = p_branch and e.is_active;

  get diagnostics v_count = row_count;
  if v_count = 0 then
    raise exception 'no active employees in this branch';
  end if;
  return v_run;
end $$;

-- تعديل البدلات والاستقطاعات (والمسير لسه مسودة)
create or replace function erp_payroll_line_set(
  p_line uuid, p_allowances numeric, p_other_deductions numeric
) returns void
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
  if coalesce(p_allowances, 0) < 0 or coalesce(p_other_deductions, 0) < 0 then
    raise exception 'amounts must be zero or more';
  end if;
  update erp_payroll_lines
  set allowances = coalesce(p_allowances, 0), other_deductions = coalesce(p_other_deductions, 0)
  where id = p_line;
end $$;

-- اعتماد المسير: بيحسب عجز الكاشير، بيرحّل القيود، وبيقفل حالات العجز
create or replace function erp_payroll_approve(p_run uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  r erp_payroll_runs%rowtype;
  l record;
  v_short numeric;
  v_gross numeric;
  v_net numeric;
  v_lines jsonb := '[]'::jsonb;
  v_entry uuid;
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

  for l in
    select pl.id, pl.employee_id, pl.base_salary, pl.allowances, pl.other_deductions, e.profile_id
    from erp_payroll_lines pl
    join erp_employees e on e.id = pl.employee_id
    where pl.run_id = p_run
  loop
    v_short := 0;
    if l.profile_id is not null then
      select coalesce(sum(amount), 0) into v_short
      from erp_shortage_cases
      where cashier_id = l.profile_id and status = 'payroll_deduction';
    end if;
    v_gross := l.base_salary + l.allowances;
    v_net := v_gross - l.other_deductions - v_short;
    if v_net < 0 then
      raise exception 'net salary is negative for employee % (deduction % > available %)',
        l.employee_id, v_short, v_gross - l.other_deductions;
    end if;

    update erp_payroll_lines
    set gross = v_gross, shortage_deduction = v_short, net = v_net
    where id = l.id;

    if v_short > 0 then
      update erp_shortage_cases
      set status = 'payroll_collected', payroll_line_id = l.id
      where cashier_id = l.profile_id and status = 'payroll_deduction';
    end if;

    v_lines := v_lines
      || jsonb_build_array(jsonb_build_object('account_code', '6200', 'debit', v_gross,
                                              'branch_id', r.branch_id, 'memo', 'مرتب'))
      || jsonb_build_array(jsonb_build_object('account_code', '2400', 'credit', v_net,
                                              'branch_id', r.branch_id, 'party_id', l.employee_id::text));
    if v_short > 0 then
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '1300', 'credit', v_short,
                           'branch_id', r.branch_id, 'party_id', l.profile_id::text, 'memo', 'خصم عجز خزنة'));
    end if;
    if l.other_deductions > 0 then
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '2500', 'credit', l.other_deductions,
                                              'branch_id', r.branch_id, 'party_id', l.employee_id::text, 'memo', 'استقطاعات'));
    end if;
  end loop;

  v_entry := erp_journal_insert(current_date, 'مرتبات ' || to_char(r.period_month, 'YYYY-MM'),
                                'payroll', p_run::text, v_lines);

  update erp_payroll_runs
  set status = 'approved', journal_entry_id = v_entry, approved_by = auth.uid(), approved_at = now()
  where id = p_run;

  return v_entry;
end $$;

-- صرف صافي مرتب موظف (نقدي أو بنك)
create or replace function erp_payroll_pay_line(p_line uuid, p_method text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  l erp_payroll_lines%rowtype;
  r erp_payroll_runs%rowtype;
  v_cash_code text;
  v_entry uuid;
begin
  select * into l from erp_payroll_lines where id = p_line for update;
  if not found then
    raise exception 'line not found';
  end if;
  select * into r from erp_payroll_runs where id = l.run_id;
  if not erp_has_permission('payroll.manage', l.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if r.status <> 'approved' then
    raise exception 'payroll run must be approved first';
  end if;
  if l.paid_at is not null then
    raise exception 'already paid';
  end if;
  if l.net <= 0 then
    raise exception 'nothing to pay';
  end if;
  if p_method not in ('cash', 'bank') then
    raise exception 'invalid payment method';
  end if;
  v_cash_code := erp_payment_account_code(p_method);

  v_entry := erp_journal_insert(current_date, 'صرف مرتب ' || to_char(r.period_month, 'YYYY-MM'),
    'payroll_pay', p_line::text,
    jsonb_build_array(
      jsonb_build_object('account_code', '2400', 'debit', l.net, 'branch_id', l.branch_id,
                         'party_id', l.employee_id::text),
      jsonb_build_object('account_code', v_cash_code, 'credit', l.net, 'branch_id', l.branch_id)));

  update erp_payroll_lines
  set paid_at = now(), paid_method = p_method, payment_entry_id = v_entry
  where id = p_line;

  return v_entry;
end $$;

commit;
