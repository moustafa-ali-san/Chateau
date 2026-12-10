-- 0005: المشتريات (الموردين، أوامر الشراء، استلام البضاعة بالدفعات، متوسط التكلفة، دفع الموردين)
-- يعتمد على 0001 و0003 و0004

begin;

-- ========== المنتجات: سعر البيع ومتوسط التكلفة ==========

alter table erp_products
  add column if not exists sale_price numeric(14,2) not null default 0 check (sale_price >= 0),
  add column if not exists avg_cost numeric(14,4) not null default 0 check (avg_cost >= 0);

-- ========== الصلاحيات الجديدة ==========

insert into erp_permissions (code, module, description) values
  ('purchasing.approve', 'purchasing', 'اعتماد أوامر الشراء'),
  ('purchasing.receive', 'purchasing', 'استلام البضاعة من الموردين')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, p.code
from erp_roles r
join erp_permissions p on (
     (r.code = 'owner' and p.code in ('purchasing.approve', 'purchasing.receive'))
  or (r.code = 'purchasing' and p.code = 'purchasing.receive')
  or (r.code = 'warehouse' and p.code = 'purchasing.receive')
)
on conflict do nothing;

-- ========== الموردين ==========

create table if not exists erp_suppliers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  phone text,
  tax_number text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

-- ========== أوامر الشراء ==========

create table if not exists erp_purchase_orders (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  supplier_id uuid not null references erp_suppliers(id),
  status text not null default 'draft'
    check (status in ('draft', 'approved', 'partially_received', 'received', 'cancelled')),
  order_date date not null default current_date,
  note text,
  created_by uuid references erp_profiles(id),
  approved_by uuid references erp_profiles(id),
  approved_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists erp_purchase_order_lines (
  id bigint generated always as identity primary key,
  po_id uuid not null references erp_purchase_orders(id) on delete cascade,
  product_id uuid not null references erp_products(id),
  qty_ordered numeric(14,3) not null check (qty_ordered > 0),
  unit_cost numeric(14,4) not null check (unit_cost >= 0),
  qty_received numeric(14,3) not null default 0 check (qty_received >= 0),
  check (qty_received <= qty_ordered)
);

-- ========== إيصالات الاستلام ==========

create table if not exists erp_goods_receipts (
  id uuid primary key default gen_random_uuid(),
  po_id uuid references erp_purchase_orders(id),     -- null = استلام مباشر بدون أمر شراء
  branch_id uuid not null references erp_branches(id),
  location_id uuid not null references erp_locations(id),
  received_by uuid references erp_profiles(id),
  received_at timestamptz not null default now(),
  note text
);

create table if not exists erp_goods_receipt_lines (
  id bigint generated always as identity primary key,
  receipt_id uuid not null references erp_goods_receipts(id) on delete cascade,
  po_line_id bigint references erp_purchase_order_lines(id),
  product_id uuid not null references erp_products(id),
  qty numeric(14,3) not null check (qty > 0),
  unit_cost numeric(14,4) not null check (unit_cost >= 0),
  lot_code text,
  expires_on date
);

-- ========== الدوال ==========

-- متوسط التكلفة المرجح (على مستوى الشركة كلها)، بيتحسب قبل إضافة الكمية الجديدة
create or replace function erp_update_avg_cost(p_product uuid, p_qty numeric, p_cost numeric)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_onhand numeric;
  v_avg numeric;
begin
  select coalesce(sum(qty), 0) into v_onhand from erp_stock_movements where product_id = p_product;
  select avg_cost into v_avg from erp_products where id = p_product for update;
  v_onhand := greatest(v_onhand, 0);

  update erp_products
  set avg_cost = round((v_onhand * v_avg + p_qty * p_cost) / (v_onhand + p_qty), 4)
  where id = p_product;
end $$;

revoke execute on function erp_update_avg_cost(uuid, numeric, numeric)
  from public, anon, authenticated;

create or replace function erp_po_create(
  p_branch uuid,
  p_supplier uuid,
  p_lines jsonb,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_po uuid;
  v_l jsonb;
begin
  if not erp_has_permission('purchasing.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from erp_suppliers where id = p_supplier and is_active) then
    raise exception 'supplier not found or inactive';
  end if;
  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'no lines';
  end if;

  insert into erp_purchase_orders (branch_id, supplier_id, note, created_by)
  values (p_branch, p_supplier, p_note, auth.uid())
  returning id into v_po;

  for v_l in select value from jsonb_array_elements(p_lines) as x(value) loop
    insert into erp_purchase_order_lines (po_id, product_id, qty_ordered, unit_cost)
    values (v_po, (v_l->>'product_id')::uuid, (v_l->>'qty')::numeric, (v_l->>'unit_cost')::numeric);
  end loop;

  return v_po;
end $$;

create or replace function erp_po_approve(p_po uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_po erp_purchase_orders%rowtype;
begin
  select * into v_po from erp_purchase_orders where id = p_po for update;
  if not found then
    raise exception 'purchase order not found';
  end if;
  if not erp_has_permission('purchasing.approve', v_po.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_po.status <> 'draft' then
    raise exception 'purchase order is %', v_po.status;
  end if;

  update erp_purchase_orders
  set status = 'approved', approved_by = auth.uid(), approved_at = now()
  where id = p_po;
end $$;

-- استلام بضاعة: بيسجل الإيصال، ويضيف الدفعات، ويحسب متوسط التكلفة، ويرحّل القيد (مخزون / موردين)
-- p_lines = [{"product_id": "...", "qty": 10, "unit_cost": 25.5, "lot_code": "...", "expires_on": "2027-06-30", "po_line_id": 12}]
create or replace function erp_goods_receive(
  p_po uuid,
  p_location uuid,
  p_lines jsonb,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_branch uuid;
  v_po erp_purchase_orders%rowtype;
  v_receipt uuid;
  v_l jsonb;
  v_product uuid;
  v_qty numeric;
  v_cost numeric;
  v_lot_code text;
  v_expires date;
  v_po_line bigint;
  v_line_po uuid;
  v_ordered numeric;
  v_received numeric;
  v_track_lot boolean;
  v_lot uuid;
  v_total numeric := 0;
begin
  select branch_id into v_branch from erp_locations where id = p_location and is_active;
  if v_branch is null then
    raise exception 'location not found or inactive';
  end if;
  if not erp_has_permission('purchasing.receive', v_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  if p_po is not null then
    select * into v_po from erp_purchase_orders where id = p_po for update;
    if not found then
      raise exception 'purchase order not found';
    end if;
    if v_po.branch_id <> v_branch then
      raise exception 'purchase order belongs to another branch';
    end if;
    if v_po.status not in ('approved', 'partially_received') then
      raise exception 'purchase order is %', v_po.status;
    end if;
  end if;

  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'no lines';
  end if;

  insert into erp_goods_receipts (po_id, branch_id, location_id, received_by, note)
  values (p_po, v_branch, p_location, auth.uid(), p_note)
  returning id into v_receipt;

  for v_l in select value from jsonb_array_elements(p_lines) as x(value) loop
    v_product := (v_l->>'product_id')::uuid;
    v_qty := (v_l->>'qty')::numeric;
    v_cost := (v_l->>'unit_cost')::numeric;
    v_lot_code := nullif(trim(coalesce(v_l->>'lot_code', '')), '');
    v_expires := nullif(v_l->>'expires_on', '')::date;
    v_po_line := nullif(v_l->>'po_line_id', '')::bigint;

    if v_qty <= 0 then
      raise exception 'qty must be positive';
    end if;
    if v_cost < 0 then
      raise exception 'unit cost invalid';
    end if;

    if v_po_line is not null then
      if p_po is null then
        raise exception 'po line given without purchase order';
      end if;
      select l.po_id, l.qty_ordered, l.qty_received into v_line_po, v_ordered, v_received
      from erp_purchase_order_lines l where l.id = v_po_line;
      if v_line_po is distinct from p_po then
        raise exception 'line does not belong to purchase order';
      end if;
      if v_received + v_qty > v_ordered then
        raise exception 'over receiving on line %', v_po_line;
      end if;
      update erp_purchase_order_lines
      set qty_received = qty_received + v_qty
      where id = v_po_line;
    end if;

    select track_lot into v_track_lot from erp_products where id = v_product;
    if v_track_lot is null then
      raise exception 'product not found';
    end if;

    v_lot := null;
    if v_track_lot then
      if v_lot_code is null then
        raise exception 'lot code required for product %', v_product;
      end if;
      insert into erp_lots (product_id, lot_code, received_on, expires_on)
      values (v_product, v_lot_code, current_date, v_expires)
      on conflict (product_id, lot_code)
      do update set expires_on = coalesce(excluded.expires_on, erp_lots.expires_on)
      returning id into v_lot;
    end if;

    perform erp_update_avg_cost(v_product, v_qty, v_cost);

    insert into erp_goods_receipt_lines (receipt_id, po_line_id, product_id, qty, unit_cost, lot_code, expires_on)
    values (v_receipt, v_po_line, v_product, v_qty, v_cost, v_lot_code, v_expires);

    perform erp_post_movement(p_location, v_product, v_lot, v_qty,
      'receipt', 'goods_receipt', v_receipt::text, p_note);

    v_total := v_total + round(v_qty * v_cost, 2);
  end loop;

  if p_po is not null then
    update erp_purchase_orders
    set status = case when exists (
      select 1 from erp_purchase_order_lines l
      where l.po_id = p_po and l.qty_received < l.qty_ordered
    ) then 'partially_received' else 'received' end
    where id = p_po;
  end if;

  if v_total > 0 then
    perform erp_journal_insert(current_date, 'استلام بضاعة', 'goods_receipt', v_receipt::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '1100', 'debit', v_total, 'branch_id', v_branch),
        jsonb_build_object('account_code', '2000', 'credit', v_total, 'branch_id', v_branch,
                           'party_id', v_po.supplier_id::text)
      ));
  end if;

  return v_receipt;
end $$;

-- دفع لمورد (من الخزنة أو البنك)
create or replace function erp_supplier_payment(
  p_supplier uuid,
  p_branch uuid,
  p_amount numeric,
  p_method text,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_cash_code text;
begin
  if not erp_has_any_branch_permission('accounting.post') then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'amount must be positive';
  end if;
  if not exists (select 1 from erp_suppliers where id = p_supplier) then
    raise exception 'supplier not found';
  end if;
  if not exists (select 1 from erp_branches where id = p_branch) then
    raise exception 'branch not found';
  end if;

  v_cash_code := case p_method when 'cash' then '1000' when 'bank' then '1010' else null end;
  if v_cash_code is null then
    raise exception 'invalid payment method';
  end if;

  return erp_journal_insert(current_date, 'دفعة لمورد', 'supplier_payment', p_supplier::text,
    jsonb_build_array(
      jsonb_build_object('account_code', '2000', 'debit', p_amount, 'branch_id', p_branch,
                         'party_id', p_supplier::text, 'memo', p_note),
      jsonb_build_object('account_code', v_cash_code, 'credit', p_amount, 'branch_id', p_branch,
                         'memo', p_note)
    ));
end $$;

-- ========== RLS ==========

alter table erp_suppliers enable row level security;
create policy erp_suppliers_read on erp_suppliers for select to authenticated
  using (erp_has_any_branch_permission('purchasing.manage')
      or erp_has_any_branch_permission('purchasing.receive')
      or erp_has_any_branch_permission('accounting.view'));
create policy erp_suppliers_write on erp_suppliers for all to authenticated
  using (erp_has_any_branch_permission('purchasing.manage'))
  with check (erp_has_any_branch_permission('purchasing.manage'));

alter table erp_purchase_orders enable row level security;
create policy erp_po_read on erp_purchase_orders for select to authenticated
  using (erp_has_permission('purchasing.manage', branch_id)
      or erp_has_permission('purchasing.receive', branch_id)
      or erp_has_permission('accounting.view', branch_id));
revoke insert, update, delete on erp_purchase_orders from authenticated, anon;

alter table erp_purchase_order_lines enable row level security;
create policy erp_po_lines_read on erp_purchase_order_lines for select to authenticated
  using (exists (
    select 1 from erp_purchase_orders po
    where po.id = erp_purchase_order_lines.po_id
      and (erp_has_permission('purchasing.manage', po.branch_id)
        or erp_has_permission('purchasing.receive', po.branch_id)
        or erp_has_permission('accounting.view', po.branch_id))
  ));
revoke insert, update, delete on erp_purchase_order_lines from authenticated, anon;

alter table erp_goods_receipts enable row level security;
create policy erp_receipts_read on erp_goods_receipts for select to authenticated
  using (erp_has_permission('purchasing.receive', branch_id)
      or erp_has_permission('purchasing.manage', branch_id)
      or erp_has_permission('accounting.view', branch_id));
revoke insert, update, delete on erp_goods_receipts from authenticated, anon;

alter table erp_goods_receipt_lines enable row level security;
create policy erp_receipt_lines_read on erp_goods_receipt_lines for select to authenticated
  using (exists (
    select 1 from erp_goods_receipts r
    where r.id = erp_goods_receipt_lines.receipt_id
      and (erp_has_permission('purchasing.receive', r.branch_id)
        or erp_has_permission('purchasing.manage', r.branch_id)
        or erp_has_permission('accounting.view', r.branch_id))
  ));
revoke insert, update, delete on erp_goods_receipt_lines from authenticated, anon;

commit;
