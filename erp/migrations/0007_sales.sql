-- 0007: نقاط البيع (الورديات، الفواتير، الأصناف، الضرايب المركبة snapshot، الدفع، الإلغاء)
-- يعتمد على 0001 إلى 0006

begin;

-- ========== الورديات (شيفت الكاشير) ==========

create table if not exists erp_shifts (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  opened_by uuid references erp_profiles(id),
  opened_at timestamptz not null default now(),
  opening_cash numeric(14,2) not null default 0 check (opening_cash >= 0),
  closed_by uuid references erp_profiles(id),
  closed_at timestamptz,
  closing_cash numeric(14,2),
  check (closed_at is null or closing_cash is not null)
);

-- وردية مفتوحة واحدة بس لكل فرع
create unique index if not exists erp_one_open_shift_per_branch
  on erp_shifts (branch_id) where closed_at is null;

-- ========== ترقيم الفواتير لكل فرع (من غير فجوات) ==========

create table if not exists erp_sale_numbers (
  branch_id uuid primary key references erp_branches(id),
  last_no bigint not null default 0
);

-- ========== الفواتير ==========

create table if not exists erp_sales (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  location_id uuid not null references erp_locations(id),
  shift_id uuid not null references erp_shifts(id),
  sale_no bigint not null,
  customer_id uuid references erp_customers(id),
  subtotal numeric(14,2) not null,
  tax_total numeric(14,2) not null,
  total numeric(14,2) not null,
  status text not null default 'paid' check (status in ('paid', 'void')),
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now(),
  voided_by uuid references erp_profiles(id),
  voided_at timestamptz,
  void_reason text,
  unique (branch_id, sale_no)
);

create table if not exists erp_sale_lines (
  id bigint generated always as identity primary key,
  sale_id uuid not null references erp_sales(id) on delete cascade,
  product_id uuid not null references erp_products(id),
  lot_id uuid references erp_lots(id),
  qty numeric(14,3) not null check (qty > 0),
  unit_price numeric(14,2) not null check (unit_price >= 0),
  discount numeric(14,2) not null default 0 check (discount >= 0),
  line_base numeric(14,2) not null,
  line_tax numeric(14,2) not null default 0,
  line_total numeric(14,2) not null,
  unit_cost numeric(14,4) not null default 0
);

-- snapshot للضرايب وقت البيع: الفواتير القديمة مش بتتأثر لما النسب تتغير
create table if not exists erp_sale_line_taxes (
  id bigint generated always as identity primary key,
  sale_line_id bigint not null references erp_sale_lines(id) on delete cascade,
  tax_rate_id uuid references erp_tax_rates(id),
  tax_code text not null,
  tax_name text not null,
  rate numeric(6,3) not null,
  is_compound boolean not null,
  calc_order int not null,
  base_amount numeric(14,2) not null,
  tax_amount numeric(14,2) not null
);

create table if not exists erp_payments (
  id bigint generated always as identity primary key,
  sale_id uuid not null references erp_sales(id) on delete cascade,
  method text not null check (method in ('cash', 'card', 'transfer', 'other')),
  amount numeric(14,2) not null check (amount > 0)
);

-- ========== الدوال ==========

-- فتح وردية
create or replace function erp_shift_open(p_branch uuid, p_opening_cash numeric default 0)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  if not erp_has_permission('sales.create', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  insert into erp_shifts (branch_id, opened_by, opening_cash)
  values (p_branch, auth.uid(), coalesce(p_opening_cash, 0))
  returning id into v_id;

  return v_id;
end $$;

-- قفل وردية: بيحسب الكاش المتوقع والفرق
create or replace function erp_shift_close(p_shift uuid, p_closing_cash numeric)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_s erp_shifts%rowtype;
  v_cash_sales numeric;
  v_expected numeric;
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

  select coalesce(sum(p.amount), 0) into v_cash_sales
  from erp_payments p
  join erp_sales s on s.id = p.sale_id
  where s.shift_id = p_shift and s.status = 'paid' and p.method = 'cash';

  v_expected := v_s.opening_cash + v_cash_sales;

  update erp_shifts
  set closed_by = auth.uid(), closed_at = now(), closing_cash = p_closing_cash
  where id = p_shift;

  return jsonb_build_object(
    'expected_cash', v_expected,
    'closing_cash', p_closing_cash,
    'difference', p_closing_cash - v_expected
  );
end $$;

-- خصم من موقع: الأصناف اللي بتتتبع دفعات بتتسحب FIFO (الأقرب انتهاءً أولاً)، لو مفيش دفعة محددة
create or replace function erp_consume_stock(
  p_location uuid,
  p_product uuid,
  p_lot uuid,
  p_qty numeric,
  p_ref_id text,
  p_note text
) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_track_lot boolean;
  v_remaining numeric := p_qty;
  v_row record;
  v_take numeric;
begin
  select track_lot into v_track_lot from erp_products where id = p_product;
  if v_track_lot is null then
    raise exception 'product not found';
  end if;

  if p_lot is not null or not v_track_lot then
    perform erp_post_movement(p_location, p_product, p_lot, -p_qty, 'sale', 'sale', p_ref_id, p_note);
    return;
  end if;

  for v_row in
    select b.lot_id, b.qty
    from erp_stock_balances b
    join erp_lots l on l.id = b.lot_id
    where b.location_id = p_location
      and b.product_id = p_product
      and b.qty > 0
    order by l.expires_on asc nulls last, l.received_on asc
  loop
    exit when v_remaining <= 0;
    v_take := least(v_row.qty, v_remaining);
    perform erp_post_movement(p_location, p_product, v_row.lot_id, -v_take, 'sale', 'sale', p_ref_id, p_note);
    v_remaining := v_remaining - v_take;
  end loop;

  if v_remaining > 0 then
    raise exception 'insufficient stock for product %: missing %', p_product, v_remaining;
  end if;
end $$;

revoke execute on function erp_consume_stock(uuid, uuid, uuid, numeric, text, text)
  from public, anon, authenticated;

-- حساب الضرايب على سطر واحد (الضريبة المركبة = على الأساسي + الضرايب الأقل في calc_order)
create or replace function erp_snapshot_line_taxes(p_line bigint, p_product uuid, p_base numeric)
returns numeric
language plpgsql security definer set search_path = public as $$
declare
  r record;
  v_prior numeric;
  v_amount numeric;
  v_total numeric := 0;
begin
  for r in
    select t.id, t.code, t.name, t.rate, t.is_compound, t.calc_order
    from erp_product_taxes pt
    join erp_active_tax_rates t on t.id = pt.tax_rate_id
    where pt.product_id = p_product
    order by t.calc_order, t.code
  loop
    select coalesce(sum(tax_amount), 0) into v_prior
    from erp_sale_line_taxes
    where sale_line_id = p_line and calc_order < r.calc_order;

    v_amount := round((p_base + case when r.is_compound then v_prior else 0 end) * r.rate / 100, 2);

    insert into erp_sale_line_taxes
      (sale_line_id, tax_rate_id, tax_code, tax_name, rate, is_compound, calc_order, base_amount, tax_amount)
    values
      (p_line, r.id, r.code, r.name, r.rate, r.is_compound, r.calc_order, p_base, v_amount);

    v_total := v_total + v_amount;
  end loop;

  return v_total;
end $$;

revoke execute on function erp_snapshot_line_taxes(bigint, uuid, numeric)
  from public, anon, authenticated;

-- إنشاء فاتورة بيع كاملة في transaction واحدة
--  p_lines    = [{"product_id": "...", "qty": 2, "discount": 0, "lot_id": null}]
--  p_payments = [{"method": "cash", "amount": 300}, {"method": "card", "amount": 100}]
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
  v_amt numeric;
  v_jl jsonb := '[]'::jsonb;
  v_loc_branch uuid;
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

  -- رقم الفاتورة
  insert into erp_sale_numbers (branch_id, last_no) values (p_branch, 0) on conflict do nothing;
  update erp_sale_numbers set last_no = last_no + 1
  where branch_id = p_branch
  returning last_no into v_no;

  insert into erp_sales (id, branch_id, location_id, shift_id, sale_no, customer_id,
                         subtotal, tax_total, total, created_by)
  values (v_sale, p_branch, p_location, p_shift, v_no, p_customer, 0, 0, 0, auth.uid());

  -- الأصناف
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

  -- الدفع لازم يساوي الإجمالي بالظبط
  for v_pay in select value from jsonb_array_elements(p_payments) as x(value) loop
    v_amt := (v_pay->>'amount')::numeric;
    insert into erp_payments (sale_id, method, amount)
    values (v_sale, v_pay->>'method', v_amt);

    v_pay_total := v_pay_total + v_amt;
    if v_pay->>'method' = 'cash' then
      v_cash := v_cash + v_amt;
    else
      v_bank := v_bank + v_amt;
    end if;
  end loop;

  if round(v_pay_total, 2) <> round(v_total, 2) then
    raise exception 'payments % do not match total %', v_pay_total, v_total;
  end if;

  update erp_sales
  set subtotal = v_subtotal, tax_total = v_tax_total, total = v_total
  where id = v_sale;

  -- القيد: الخزنة/البنك مدين، الإيراد والضرايب دائن، وتكلفة البضاعة مدين والمخزون دائن
  if v_cash > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '1000', 'debit', v_cash, 'branch_id', p_branch));
  end if;
  if v_bank > 0 then
    v_jl := v_jl || jsonb_build_array(jsonb_build_object('account_code', '1010', 'debit', v_bank, 'branch_id', p_branch));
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

-- إلغاء فاتورة: البضاعة بترجع للمخزن، القيود بتتعكس، والنقاط بتتسحب
create or replace function erp_sale_void(p_sale uuid, p_reason text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_s erp_sales%rowtype;
  m record;
  e record;
  v_points int;
begin
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'reason required';
  end if;

  select * into v_s from erp_sales where id = p_sale for update;
  if not found then
    raise exception 'sale not found';
  end if;
  if v_s.status <> 'paid' then
    raise exception 'sale is %', v_s.status;
  end if;
  if not erp_has_permission('sales.void', v_s.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  for m in
    select product_id, lot_id, qty
    from erp_stock_movements
    where ref_type = 'sale' and ref_id = p_sale::text and movement_type = 'sale'
  loop
    perform erp_post_movement(v_s.location_id, m.product_id, m.lot_id, -m.qty,
      'void_return', 'sale', p_sale::text, p_reason);
  end loop;

  for e in
    select id from erp_journal_entries
    where source_type = 'sale' and source_id = p_sale::text and reversal_of is null
  loop
    perform erp_reverse_journal_internal(e.id, p_reason);
  end loop;

  select coalesce(sum(points), 0) into v_points
  from erp_loyalty_points
  where ref_id = p_sale::text and reason = 'sale';
  if v_points > 0 then
    insert into erp_loyalty_points (customer_id, points, reason, ref_id)
    select customer_id, -v_points, 'void', p_sale::text
    from erp_sales where id = p_sale and customer_id is not null;
  end if;

  update erp_sales
  set status = 'void', voided_by = auth.uid(), voided_at = now(), void_reason = p_reason
  where id = p_sale;
end $$;

-- ========== RLS ==========

create or replace function erp_sale_branch(p_sale uuid)
returns uuid
language sql stable security definer set search_path = public as $$
  select branch_id from erp_sales where id = p_sale;
$$;

alter table erp_shifts enable row level security;
create policy erp_shifts_read on erp_shifts for select to authenticated
  using (erp_has_permission('sales.create', branch_id)
      or erp_has_permission('reports.view', branch_id));
revoke insert, update, delete on erp_shifts from authenticated, anon;

alter table erp_sale_numbers enable row level security;
revoke all on erp_sale_numbers from authenticated, anon;

alter table erp_sales enable row level security;
create policy erp_sales_read on erp_sales for select to authenticated
  using (erp_has_permission('sales.create', branch_id)
      or erp_has_permission('reports.view', branch_id));
revoke insert, update, delete on erp_sales from authenticated, anon;

alter table erp_sale_lines enable row level security;
create policy erp_sale_lines_read on erp_sale_lines for select to authenticated
  using (erp_has_permission('sales.create', erp_sale_branch(sale_id))
      or erp_has_permission('reports.view', erp_sale_branch(sale_id)));
revoke insert, update, delete on erp_sale_lines from authenticated, anon;

alter table erp_sale_line_taxes enable row level security;
create policy erp_sale_line_taxes_read on erp_sale_line_taxes for select to authenticated
  using (exists (
    select 1 from erp_sale_lines sl
    where sl.id = erp_sale_line_taxes.sale_line_id
      and (erp_has_permission('sales.create', erp_sale_branch(sl.sale_id))
        or erp_has_permission('reports.view', erp_sale_branch(sl.sale_id)))
  ));
revoke insert, update, delete on erp_sale_line_taxes from authenticated, anon;

alter table erp_payments enable row level security;
create policy erp_payments_read on erp_payments for select to authenticated
  using (erp_has_permission('sales.create', erp_sale_branch(sale_id))
      or erp_has_permission('reports.view', erp_sale_branch(sale_id)));
revoke insert, update, delete on erp_payments from authenticated, anon;

commit;
