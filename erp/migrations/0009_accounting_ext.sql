-- 0009: امتداد المحاسبة (مصروفات، تحويل بين الخزنة والبنك، تحصيل من العملاء، تقارير الربح والخسارة والأرصدة)
-- يعتمد على 0001 إلى 0008

begin;

-- ========== حسابات إضافية ==========

insert into erp_accounts (code, name, account_type) values
  ('1200', 'ذمم العملاء', 'asset'),
  ('4100', 'إيرادات أخرى', 'revenue'),
  ('6100', 'إيجار', 'expense'),
  ('6200', 'رواتب وأجور', 'expense'),
  ('6300', 'كهرباء ومياه وإنترنت', 'expense'),
  ('6400', 'صيانة وإصلاحات', 'expense'),
  ('6500', 'تسويق وإعلان', 'expense'),
  ('6600', 'مصروفات متنوعة', 'expense')
on conflict (code) do nothing;

-- ========== دوال مساعدة ==========

-- تحويل طريقة الدفع لكود الحساب (الخزنة أو البنك)
create or replace function erp_payment_account_code(p_method text)
returns text
language sql immutable as $$
  select case p_method when 'cash' then '1000' when 'bank' then '1010' else null end;
$$;

-- ========== المصروفات ==========

-- مصروف من الخزنة أو البنك على حساب مصروف (إيجار، رواتب، كهرباء... إلخ)
create or replace function erp_expense_post(
  p_branch uuid,
  p_expense_code text,
  p_amount numeric,
  p_method text,
  p_date date default current_date,
  p_description text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_type text;
  v_cash_code text;
begin
  if not erp_has_permission('accounting.post', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'amount must be positive';
  end if;

  select account_type into v_type from erp_accounts where code = p_expense_code and is_active;
  if v_type is distinct from 'expense' then
    raise exception 'account % is not an expense account', p_expense_code;
  end if;

  v_cash_code := erp_payment_account_code(p_method);
  if v_cash_code is null then
    raise exception 'invalid payment method';
  end if;

  return erp_journal_insert(p_date, coalesce(p_description, 'مصروف'), 'expense', null,
    jsonb_build_array(
      jsonb_build_object('account_code', p_expense_code, 'debit', p_amount, 'branch_id', p_branch, 'memo', p_description),
      jsonb_build_object('account_code', v_cash_code, 'credit', p_amount, 'branch_id', p_branch, 'memo', p_description)
    ));
end $$;

-- ========== تحويل بين الخزنة والبنك ==========

create or replace function erp_cash_transfer(
  p_branch uuid,
  p_from_method text,
  p_to_method text,
  p_amount numeric,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_from text;
  v_to text;
begin
  if not erp_has_permission('accounting.post', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'amount must be positive';
  end if;

  v_from := erp_payment_account_code(p_from_method);
  v_to := erp_payment_account_code(p_to_method);
  if v_from is null or v_to is null or v_from = v_to then
    raise exception 'invalid transfer accounts';
  end if;

  return erp_journal_insert(current_date, coalesce(p_note, 'تحويل بين الخزنة والبنك'), 'cash_transfer', null,
    jsonb_build_array(
      jsonb_build_object('account_code', v_to, 'debit', p_amount, 'branch_id', p_branch, 'memo', p_note),
      jsonb_build_object('account_code', v_from, 'credit', p_amount, 'branch_id', p_branch, 'memo', p_note)
    ));
end $$;

-- ========== تحصيل من عميل (لو باع بالآجل) ==========
-- بيقلل ذمة العميل (1200) ويدخل الخزنة أو البنك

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
  if not exists (select 1 from erp_customers where id = p_customer) then
    raise exception 'customer not found';
  end if;

  v_cash_code := erp_payment_account_code(p_method);
  if v_cash_code is null then
    raise exception 'invalid payment method';
  end if;

  return erp_journal_insert(current_date, 'تحصيل من عميل', 'customer_collection', p_customer::text,
    jsonb_build_array(
      jsonb_build_object('account_code', v_cash_code, 'debit', p_amount, 'branch_id', p_branch),
      jsonb_build_object('account_code', '1200', 'credit', p_amount, 'branch_id', p_branch,
                         'party_id', p_customer::text, 'memo', p_note)
    ));
end $$;

-- ========== التقارير ==========

-- الربح والخسارة لكل فرع وشهر
create or replace view erp_branch_monthly_pnl with (security_invoker = true) as
  select
    l.branch_id,
    date_trunc('month', e.entry_date)::date as month,
    coalesce(sum(case when a.account_type = 'revenue' then l.credit - l.debit end), 0) as revenue,
    coalesce(sum(case when a.code = '5000' then l.debit - l.credit end), 0) as cogs,
    coalesce(sum(case when a.account_type = 'expense' and a.code <> '5000' then l.debit - l.credit end), 0) as expenses,
    coalesce(sum(case when a.account_type = 'revenue' then l.credit - l.debit end), 0)
      - coalesce(sum(case when a.account_type = 'expense' then l.debit - l.credit end), 0) as net_profit
  from erp_journal_lines l
  join erp_journal_entries e on e.id = l.entry_id
  join erp_accounts a on a.id = l.account_id
  where l.branch_id is not null
  group by l.branch_id, date_trunc('month', e.entry_date)::date;

-- أرصدة الخزنة والبنك لكل فرع
create or replace view erp_cash_bank_balances with (security_invoker = true) as
  select
    l.branch_id,
    a.code,
    a.name,
    sum(l.debit - l.credit) as balance
  from erp_journal_lines l
  join erp_accounts a on a.id = l.account_id
  where a.code in ('1000', '1010') and l.branch_id is not null
  group by l.branch_id, a.code, a.name;

-- ذمم العملاء (المستحق علينا لهم)
create or replace view erp_customer_receivables with (security_invoker = true) as
  select
    c.id as customer_id,
    c.full_name,
    coalesce(sum(l.debit - l.credit), 0) as balance
  from erp_customers c
  left join erp_journal_lines l
    on l.party_id = c.id::text
   and l.account_id = (select id from erp_accounts where code = '1200')
  group by c.id, c.full_name;

commit;
