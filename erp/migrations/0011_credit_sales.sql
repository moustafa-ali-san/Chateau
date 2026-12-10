-- 0011: البيع بالآجل لكل عميل بحد أقصى، بيتحدد من قائمة التحكم (المدير بس)
-- يعتمد على 0001 إلى 0010. بيعدّل erp_sale_create (من 0007) عشان يقبل طريقة دفع "credit".

begin;

-- ========== صلاحية جديدة: إدارة الآجل (للمدير بس) ==========

insert into erp_permissions (code, module, description) values
  ('credit.manage', 'crm', 'تفعيل البيع بالآجل للعملاء وتحديد حدودهم')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, 'credit.manage' from erp_roles r where r.code = 'owner'
on conflict do nothing;

-- ========== حقول الآجل على العميل ==========

alter table erp_customers
  add column if not exists credit_enabled boolean not null default false,
  add column if not exists credit_limit numeric(14,2) not null default 0 check (credit_limit >= 0);

-- الكاشير والويتر ما يقدروش يغيروا حقول الآجل مباشرة. بس الدالة اللي تحت.
revoke insert, update on erp_customers from authenticated, anon;
grant insert (full_name, phone, email, notes, is_active, created_by, birth_date, tags) on erp_customers to authenticated;
grant update (full_name, phone, email, notes, is_active, birth_date, tags) on erp_customers to authenticated;

-- ========== طريقة الدفع: إضافة credit ==========

alter table erp_payments drop constraint if exists erp_payments_method_check;
alter table erp_payments add constraint erp_payments_method_check
  check (method in ('cash', 'card', 'transfer', 'other', 'credit'));

-- ========== رصيد العميل المستحق (ذمة) ==========

create or replace function erp_customer_balance(p_customer uuid)
returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(sum(l.debit - l.credit), 0)
  from erp_journal_lines l
  where l.party_id = p_customer::text
    and l.account_id = (select id from erp_accounts where code = '1200');
$$;

-- ========== تفعيل الآجل وتحديد الحد (المدير من قائمة التحكم) ==========

create or replace function erp_customer_set_credit(
  p_customer uuid,
  p_enabled boolean,
  p_limit numeric
) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_before erp_customers%rowtype;
begin
  if not erp_has_any_branch_permission('credit.manage') then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_limit is null or p_limit < 0 then
    raise exception 'limit must be zero or more';
  end if;

  select * into v_before from erp_customers where id = p_customer for update;
  if not found then
    raise exception 'customer not found';
  end if;

  update erp_customers
  set credit_enabled = p_enabled, credit_limit = p_limit
  where id = p_customer;

  insert into erp_audit_log (actor_id, action, entity, entity_id, before_data, after_data)
  values (
    auth.uid(),
    'credit_settings_changed',
    'erp_customers',
    p_customer::text,
    jsonb_build_object('credit_enabled', v_before.credit_enabled, 'credit_limit', v_before.credit_limit),
    jsonb_build_object('credit_enabled', p_enabled, 'credit_limit', p_limit)
  );
end $$;

-- ========== إنشاء فاتورة بيع (نسخة معدلة تدعم الآجل) ==========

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
      perform erp_consume_stock(p_location, v_product.id, v_lot, v_qty, v_sale::text, p_note);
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

  -- الآجل: لازم عميل مفعّل له الآجل، والمبلغ ما يعديش الحد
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

  if v_cash > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '1000', 'debit', v_cash, 'branch_id', p_branch));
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

commit;
