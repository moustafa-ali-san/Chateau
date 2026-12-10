-- 0023: تطبيق البنود المقررة من مراجعة الأوديت (erp/audit-2026-12.md)
-- يعتمد على 0001 إلى 0022
-- C1: الرصيد الافتتاحي للوردية بيتجاب من آخر إقفال
-- C2: درج الكاشير حساب منفصل (1001)، والوردية بتقارن عليه بس، والتحويل للخزنة عملية منفصلة
-- H2: السحب من موقع الصنف (prep_location_id) داخل الفرع
-- H4: الخصم للمدير بس (صلاحية sales.discount)
-- M3: خصم الإجازة بدون أجر بالأيام التقويمية
begin;

-- ========== H4: صلاحية الخصم (للمدير بس) ==========
insert into erp_permissions (code, module, description) values
  ('sales.discount', 'sales', 'منح خصم على الفاتورة (المدير بس)')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, 'sales.discount' from erp_roles r where r.code = 'owner'
on conflict do nothing;

-- ========== C2: حساب درج الكاشير ==========
insert into erp_accounts (code, name, account_type) values
  ('1001', 'درج الكاشير (نقدية الوردية)', 'asset')
on conflict (code) do nothing;

-- ========== C2: تحويل من الدرج للخزنة (عملية منفصلة، والوردية لازم تكون مفتوحة) ==========
create or replace function erp_drawer_to_safe(p_branch uuid, p_amount numeric, p_note text default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_entry uuid;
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

  v_entry := erp_journal_insert(current_date, coalesce(nullif(trim(p_note), ''), 'تحويل من درج الكاشير للخزنة'),
    'drawer_transfer', p_branch::text,
    jsonb_build_array(
      jsonb_build_object('account_code', '1000', 'debit', p_amount, 'branch_id', p_branch),
      jsonb_build_object('account_code', '1001', 'credit', p_amount, 'branch_id', p_branch)));
  return v_entry;
end $$;

-- ========== C1: فتح الوردية، والرصيد الافتتاحي من آخر إقفال ==========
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
    if p_opening_cash is not null and round(p_opening_cash, 2) <> round(v_last, 2) then
      raise exception 'opening cash must equal last closing cash (%)', v_last;
    end if;
    v_open := v_last;
  else
    v_open := coalesce(p_opening_cash, 0);
  end if;

  insert into erp_shifts (branch_id, opened_by, opening_cash, opened_at)
  values (p_branch, auth.uid(), v_open, clock_timestamp())
  returning id into v_id;
  return v_id;
end $$;

-- ========== C2: قفل الوردية، المقارنة على حساب الدرج (1001) ==========
create or replace function erp_shift_close(p_shift uuid, p_closing_cash numeric)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_s erp_shifts%rowtype;
  v_now timestamptz := clock_timestamp();
  v_movement numeric;
  v_expected numeric;
  v_diff numeric;
  v_entry uuid := null;
  v_case uuid := null;
begin
  select * into v_s from erp_shifts where id = p_shift for update;
  if not found then
    raise exception 'shift not found';
  end if;
  if v_s.closed_at is not null then
    raise exception 'shift already closed';
  end if;
  if not erp_has_permission('sales.create', v_s.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_closing_cash is null or p_closing_cash < 0 then
    raise exception 'closing cash must be zero or more';
  end if;

  -- حركة الدرج (1001) داخل نافذة الوردية بس
  select coalesce(sum(l.debit - l.credit), 0) into v_movement
  from erp_journal_lines l
  join erp_journal_entries e on e.id = l.entry_id
  join erp_accounts a on a.id = l.account_id
  where a.code = '1001'
    and l.branch_id = v_s.branch_id
    and e.posted_at >= v_s.opened_at
    and e.posted_at <= v_now;

  v_expected := v_s.opening_cash + v_movement;
  v_diff := p_closing_cash - v_expected;

  if v_diff > 0 then
    v_entry := erp_journal_insert(current_date, 'فرق جرد الوردية (زيادة)', 'shift_close', p_shift::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '1001', 'debit', v_diff, 'branch_id', v_s.branch_id),
        jsonb_build_object('account_code', '4100', 'credit', v_diff, 'branch_id', v_s.branch_id)));
  elsif v_diff < 0 then
    v_entry := erp_journal_insert(current_date, 'عجز جرد الوردية (على الكاشير)', 'shift_close', p_shift::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '1300', 'debit', -v_diff, 'branch_id', v_s.branch_id,
                           'party_id', v_s.opened_by::text, 'memo', 'عجز وردية'),
        jsonb_build_object('account_code', '1001', 'credit', -v_diff, 'branch_id', v_s.branch_id)));

    insert into erp_shortage_cases (shift_id, branch_id, cashier_id, amount, journal_entry_id)
    values (p_shift, v_s.branch_id, v_s.opened_by, -v_diff, v_entry)
    returning id into v_case;

    perform erp_notify_permission('shortage.resolve', v_s.branch_id, 'shortage',
      'عجز في الخزنة',
      'عجز ' || (-v_diff)::text || ' ج.م في الوردية، محتاج قرارك (تحصيل من الكاشير، خصم من المرتب، أو إعدام)',
      'shortage_case', v_case::text);
  end if;

  update erp_shifts
  set closed_by = auth.uid(), closed_at = v_now, closing_cash = p_closing_cash
  where id = p_shift;

  return jsonb_build_object(
    'expected_cash', v_expected,
    'closing_cash', p_closing_cash,
    'difference', v_diff,
    'difference_entry', v_entry,
    'shortage_case_id', v_case
  );
end $$;

-- ========== H4 + H2 + C2: فاتورة البيع ==========
-- H4: الخصم بيحتاج sales.discount
-- H2: كل صنف بيتسحب من prep_location_id بتاعه (لو موجود) داخل نفس الفرع، وإلا من موقع البيع
-- C2: النقدية بتتسجل على درج الكاشير 1001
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
declare
  v_sale uuid := gen_random_uuid();
  v_no bigint;
  v_l jsonb;
  v_pay jsonb;
  v_product erp_products%rowtype;
  v_line_id bigint;
  v_qty numeric;
  v_price numeric;
  v_disc numeric;
  v_base numeric;
  v_tax numeric;
  v_lot uuid;
  v_stock_loc uuid;
  v_stock_branch uuid;
  v_subtotal numeric := 0;
  v_tax_total numeric := 0;
  v_total numeric;
  v_cogs numeric := 0;
  v_pay_total numeric := 0;
  v_cash numeric := 0;
  v_bank numeric := 0;
  v_credit numeric := 0;
  v_amt numeric;
  v_method text;
  v_jl jsonb := '[]'::jsonb;
  v_loc_branch uuid;
  v_limit numeric;
  v_enabled boolean;
begin
  if not erp_has_permission('sales.create', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  select branch_id into v_loc_branch from erp_locations where id = p_location and is_active;
  if v_loc_branch is distinct from p_branch then
    raise exception 'location does not belong to branch';
  end if;

  if not exists (
    select 1 from erp_shifts where id = p_shift and branch_id = p_branch and closed_at is null
  ) then
    raise exception 'shift is not open for this branch';
  end if;

  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'no lines';
  end if;
  if jsonb_typeof(p_payments) <> 'array' or jsonb_array_length(p_payments) = 0 then
    raise exception 'no payments';
  end if;

  insert into erp_sale_numbers (branch_id, last_no) values (p_branch, 0) on conflict do nothing;
  update erp_sale_numbers set last_no = last_no + 1
  where branch_id = p_branch
  returning last_no into v_no;

  insert into erp_sales (id, branch_id, location_id, shift_id, sale_no, customer_id,
                         subtotal, tax_total, total, created_by)
  values (v_sale, p_branch, p_location, p_shift, v_no, p_customer, 0, 0, 0, auth.uid());

  for v_l in select value from jsonb_array_elements(p_lines) as x(value) loop
    select * into v_product
    from erp_products
    where id = (v_l->>'product_id')::uuid and is_active;
    if not found then
      raise exception 'product not found or inactive';
    end if;

    v_qty := (v_l->>'qty')::numeric;
    if v_qty <= 0 then
      raise exception 'qty must be positive';
    end if;

    v_price := v_product.sale_price;
    v_disc := coalesce((v_l->>'discount')::numeric, 0);
    if v_disc > 0 and not erp_has_permission('sales.discount', p_branch) then
      raise exception 'discount requires manager permission' using errcode = '42501';
    end if;

    v_base := v_qty * v_price - v_disc;
    if v_base < 0 then
      raise exception 'discount exceeds line amount';
    end if;
    v_lot := nullif(v_l->>'lot_id', '')::uuid;

    insert into erp_sale_lines
      (sale_id, product_id, lot_id, qty, unit_price, discount, line_base, line_total, unit_cost)
    values
      (v_sale, v_product.id, v_lot, v_qty, v_price, v_disc, v_base, v_base, v_product.avg_cost)
    returning id into v_line_id;

    if v_product.track_stock then
      v_stock_loc := coalesce(v_product.prep_location_id, p_location);
      if v_stock_loc is distinct from p_location then
        select branch_id into v_stock_branch from erp_locations where id = v_stock_loc and is_active;
        if v_stock_branch is distinct from p_branch then
          raise exception 'product stock location does not belong to branch';
        end if;
      end if;
      perform erp_consume_stock(v_stock_loc, v_product.id, v_lot, v_qty, v_sale::text, p_note);
      v_cogs := v_cogs + round(v_qty * v_product.avg_cost, 2);
    end if;

    v_tax := erp_snapshot_line_taxes(v_line_id, v_product.id, v_base);

    update erp_sale_lines
    set line_tax = v_tax, line_total = v_base + v_tax
    where id = v_line_id;

    v_subtotal := v_subtotal + v_base;
    v_tax_total := v_tax_total + v_tax;
  end loop;

  v_total := v_subtotal + v_tax_total;

  for v_pay in select value from jsonb_array_elements(p_payments) as x(value) loop
    v_method := v_pay->>'method';
    v_amt := (v_pay->>'amount')::numeric;

    insert into erp_payments (sale_id, method, amount) values (v_sale, v_method, v_amt);

    v_pay_total := v_pay_total + v_amt;
    if v_method = 'cash' then
      v_cash := v_cash + v_amt;
    elsif v_method = 'credit' then
      v_credit := v_credit + v_amt;
    else
      v_bank := v_bank + v_amt;
    end if;
  end loop;

  if round(v_pay_total, 2) <> round(v_total, 2) then
    raise exception 'payments % do not match total %', v_pay_total, v_total;
  end if;

  if v_credit > 0 then
    if p_customer is null then
      raise exception 'credit sale requires a customer';
    end if;

    select credit_enabled, credit_limit into v_enabled, v_limit
    from erp_customers where id = p_customer and is_active;

    if not coalesce(v_enabled, false) then
      raise exception 'credit is not enabled for this customer';
    end if;
    if erp_customer_balance(p_customer) + v_credit > v_limit then
      raise exception 'credit limit exceeded (limit %, balance %, requested %)',
        v_limit, erp_customer_balance(p_customer), v_credit;
    end if;
  end if;

  update erp_sales
  set subtotal = v_subtotal, tax_total = v_tax_total, total = v_total
  where id = v_sale;

  -- C2: النقدية على درج الكاشير (1001)، والبنك على 1010
  if v_cash > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '1001', 'debit', v_cash, 'branch_id', p_branch));
  end if;
  if v_bank > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '1010', 'debit', v_bank, 'branch_id', p_branch));
  end if;
  if v_credit > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '1200', 'debit', v_credit,
                                      'branch_id', p_branch, 'party_id', p_customer::text, 'memo', 'بيع بالآجل'));
  end if;
  if v_subtotal > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '4000', 'credit', v_subtotal, 'branch_id', p_branch));
  end if;
  if v_tax_total > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '2100', 'credit', v_tax_total, 'branch_id', p_branch));
  end if;
  perform erp_journal_insert(current_date, 'فاتورة بيع #' || v_no, 'sale', v_sale::text, v_jl);

  if v_cogs > 0 then
    perform erp_journal_insert(current_date, 'تكلفة بضاعة مباعة #' || v_no, 'sale', v_sale::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '5000', 'debit', v_cogs, 'branch_id', p_branch),
        jsonb_build_object('account_code', '1100', 'credit', v_cogs, 'branch_id', p_branch)
      ));
  end if;

  if p_customer is not null then
    perform erp_loyalty_earn(p_customer, v_total, v_sale);
  end if;

  return v_sale;
end $$;

-- ========== M3: خصم الإجازة بدون أجر بالأيام التقويمية ==========
-- الغياب (بدون إجازة) بيستبعد أيام الإجازة الأسبوعية، لكن الإجازة بدون أجر بتتحسب كل أيامها التقويمية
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

    -- غياب: يوم شغل من غير حضور ولا إجازة (مدفوعة أو بدون أجر)
    select count(distinct d.dt) into v_absent
    from generate_series(r.period_month::timestamp, v_end::timestamp, interval '1 day') as d(dt)
    left join erp_attendance att on att.employee_id = l.employee_id and att.work_date = d.dt::date
    left join erp_leave_requests lp on lp.employee_id = l.employee_id and lp.status = 'approved'
         and lp.leave_type = 'paid' and d.dt::date between lp.from_date and lp.to_date
    left join erp_leave_requests lu on lu.employee_id = l.employee_id and lu.status = 'approved'
         and lu.leave_type = 'unpaid' and d.dt::date between lu.from_date and lu.to_date
    where extract(isodow from d.dt) <> v_off
      and att.id is null and lp.id is null and lu.id is null;

    -- إجازة بدون أجر: كل يوم تقويمي (M3)
    select count(distinct d.dt) into v_unpaid
    from generate_series(r.period_month::timestamp, v_end::timestamp, interval '1 day') as d(dt)
    join erp_leave_requests lu on lu.employee_id = l.employee_id and lu.status = 'approved'
         and lu.leave_type = 'unpaid' and d.dt::date between lu.from_date and lu.to_date;

    v_absence_ded := round(coalesce(v_unpaid, 0) * v_daily
                     + case when v_absence_on then coalesce(v_absent, 0) * v_daily else 0 end, 2);

    select coalesce(sum(minutes_late), 0) into v_late_min
    from erp_attendance
    where employee_id = l.employee_id and work_date between r.period_month and v_end;
    v_late_ded := round(v_late_min * v_hourly / 60, 2);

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

commit;
