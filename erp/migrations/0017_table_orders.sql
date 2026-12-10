-- 0017: الطاولات والطلبات والتوزيع على البار والمطبخ، ونقاط الولاء (1 نقطة لكل 5 جنيه)
-- يعتمد على 0001 إلى 0016. الفاتورة بتتعمل عن طريق erp_sale_create (0011)، والمخزون بيتسحب وقت الإقفال.
begin;

-- ========== الصلاحيات والأدوار ==========
insert into erp_permissions (code, module, description) values
  ('orders.manage', 'sales', 'فتح الطاولات وإضافة الطلبات ونقلها'),
  ('orders.station', 'sales', 'عرض الطلبات المرسلة للبار أو المطبخ وتجهيزها')
on conflict (code) do nothing;

insert into erp_roles (code, name) values ('station', 'شاشة تحضير (بار أو مطبخ)')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, m.perm from (values
  ('owner', 'orders.manage'),
  ('waiter_sales', 'orders.manage'),
  ('station', 'orders.station')
) as m(role_code, perm)
join erp_roles r on r.code = m.role_code
on conflict do nothing;

-- ========== مكان التحضير لكل صنف ==========
alter table erp_products add column if not exists prep_location_id uuid references erp_locations(id);

-- ========== الطاولات ==========
create table if not exists erp_tables (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  code text not null,
  name text not null,
  seats int not null check (seats > 0),
  is_active boolean not null default true,
  unique (branch_id, code)
);

-- ========== الطلب المفتوح على الطاولة ==========
create table if not exists erp_table_orders (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  table_id uuid not null references erp_tables(id),
  waiter_id uuid references erp_profiles(id),
  customer_id uuid references erp_customers(id),
  status text not null default 'open' check (status in ('open', 'closed', 'cancelled')),
  opened_at timestamptz not null default now(),
  closed_at timestamptz,
  sale_id uuid references erp_sales(id)
);
create unique index if not exists erp_one_open_order_per_table
  on erp_table_orders (table_id) where status = 'open';

-- ========== سطور الطلب ==========
create table if not exists erp_table_order_lines (
  id bigint generated always as identity primary key,
  order_id uuid not null references erp_table_orders(id) on delete cascade,
  product_id uuid not null references erp_products(id),
  qty numeric(14,3) not null check (qty > 0),
  note text,
  status text not null default 'new' check (status in ('new', 'sent', 'served', 'voided')),
  sent_at timestamptz,
  served_at timestamptz,
  voided_by uuid references erp_profiles(id),
  voided_at timestamptz,
  void_reason text,
  added_by uuid references erp_profiles(id),
  added_at timestamptz not null default now(),
  check (status <> 'voided' or void_reason is not null)
);
create index if not exists erp_table_order_lines_order on erp_table_order_lines (order_id);

-- ========== RLS ==========
alter table erp_tables enable row level security;
create policy erp_tables_read on erp_tables for select to authenticated
  using (erp_has_permission('orders.manage', branch_id)
      or erp_has_permission('orders.station', branch_id)
      or erp_has_permission('sales.create', branch_id));
revoke insert, update, delete on erp_tables from authenticated, anon;

alter table erp_table_orders enable row level security;
create policy erp_table_orders_read on erp_table_orders for select to authenticated
  using (erp_has_permission('orders.manage', branch_id)
      or erp_has_permission('orders.station', branch_id)
      or erp_has_permission('sales.create', branch_id));
revoke insert, update, delete on erp_table_orders from authenticated, anon;

alter table erp_table_order_lines enable row level security;
create policy erp_table_order_lines_read on erp_table_order_lines for select to authenticated
  using (exists (
    select 1 from erp_table_orders o
    where o.id = order_id
      and (erp_has_permission('orders.manage', o.branch_id)
        or erp_has_permission('orders.station', o.branch_id)
        or erp_has_permission('sales.create', o.branch_id))
  ));
revoke insert, update, delete on erp_table_order_lines from authenticated, anon;

-- Realtime: الشاشات بتتحدث فوراً لما يتبعت طلب (لو الـpublication موجودة)
do $$ begin
  alter publication supabase_realtime add table erp_table_order_lines;
exception when others then null;
end $$;

-- ========== الدوال ==========

-- فتح طلب على طاولة فاضية
create or replace function erp_table_open(p_table uuid, p_customer uuid default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  t erp_tables%rowtype;
  v_id uuid;
begin
  select * into t from erp_tables where id = p_table and is_active;
  if not found then
    raise exception 'table not found or inactive';
  end if;
  if not erp_has_permission('orders.manage', t.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if exists (select 1 from erp_table_orders where table_id = p_table and status = 'open') then
    raise exception 'table already has an open order';
  end if;

  insert into erp_table_orders (branch_id, table_id, waiter_id, customer_id)
  values (t.branch_id, p_table, auth.uid(), p_customer)
  returning id into v_id;
  return v_id;
end $$;

-- إضافة صنف للطلب (حالته new لحد ما يتبعت)
create or replace function erp_order_add_line(p_order uuid, p_product uuid, p_qty numeric, p_note text default null)
returns bigint
language plpgsql security definer set search_path = public as $$
declare
  o erp_table_orders%rowtype;
  v_id bigint;
begin
  select * into o from erp_table_orders where id = p_order;
  if not found or o.status <> 'open' then
    raise exception 'order not found or not open';
  end if;
  if not erp_has_permission('orders.manage', o.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from erp_products where id = p_product and is_active) then
    raise exception 'product not found or inactive';
  end if;
  if p_qty is null or p_qty <= 0 then
    raise exception 'qty must be positive';
  end if;

  insert into erp_table_order_lines (order_id, product_id, qty, note, added_by)
  values (p_order, p_product, p_qty, nullif(trim(p_note), ''), auth.uid())
  returning id into v_id;
  return v_id;
end $$;

-- إرسال السطور الجديدة للبار والمطبخ
create or replace function erp_order_send(p_order uuid)
returns int
language plpgsql security definer set search_path = public as $$
declare
  o erp_table_orders%rowtype;
  v_count int;
begin
  select * into o from erp_table_orders where id = p_order;
  if not found or o.status <> 'open' then
    raise exception 'order not found or not open';
  end if;
  if not erp_has_permission('orders.manage', o.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  update erp_table_order_lines set status = 'sent', sent_at = now()
  where order_id = p_order and status = 'new';
  get diagnostics v_count = row_count;
  return v_count;
end $$;

-- التجهيز: الشاشة بتعلّم الصنف إنه اتقدم، أو إنه جاهز للتسليم
create or replace function erp_line_mark_served(p_line bigint)
returns void
language plpgsql security definer set search_path = public as $$
declare
  l erp_table_order_lines%rowtype;
  o erp_table_orders%rowtype;
begin
  select * into l from erp_table_order_lines where id = p_line for update;
  if not found then
    raise exception 'line not found';
  end if;
  select * into o from erp_table_orders where id = l.order_id;
  if not erp_has_permission('orders.station', o.branch_id)
     and not erp_has_permission('orders.manage', o.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if l.status <> 'sent' then
    raise exception 'line is %', l.status;
  end if;

  update erp_table_order_lines set status = 'served', served_at = now() where id = p_line;
end $$;

-- إلغاء سطر: السطر اللي اتبعت للمطبخ بيحتاج صلاحية الإلغاء (المدير)
create or replace function erp_line_void(p_line bigint, p_reason text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  l erp_table_order_lines%rowtype;
  o erp_table_orders%rowtype;
begin
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'reason required';
  end if;
  select * into l from erp_table_order_lines where id = p_line for update;
  if not found then
    raise exception 'line not found';
  end if;
  select * into o from erp_table_orders where id = l.order_id;
  if o.status <> 'open' then
    raise exception 'order is %', o.status;
  end if;
  if l.status = 'voided' then
    raise exception 'line already voided';
  end if;

  if l.status = 'new' then
    if not erp_has_permission('orders.manage', o.branch_id) then
      raise exception 'not allowed' using errcode = '42501';
    end if;
  else
    if not erp_has_permission('sales.void', o.branch_id) then
      raise exception 'line already sent: manager permission required' using errcode = '42501';
    end if;
  end if;

  update erp_table_order_lines
  set status = 'voided', voided_by = auth.uid(), voided_at = now(), void_reason = trim(p_reason)
  where id = p_line;
end $$;

-- نقل الطلب لطاولة فاضية
create or replace function erp_order_transfer(p_order uuid, p_new_table uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  o erp_table_orders%rowtype;
  t erp_tables%rowtype;
begin
  select * into o from erp_table_orders where id = p_order for update;
  if not found or o.status <> 'open' then
    raise exception 'order not found or not open';
  end if;
  if not erp_has_permission('orders.manage', o.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  select * into t from erp_tables where id = p_new_table and is_active;
  if not found or t.branch_id <> o.branch_id then
    raise exception 'table not found in this branch';
  end if;
  if exists (select 1 from erp_table_orders where table_id = p_new_table and status = 'open') then
    raise exception 'target table is busy';
  end if;

  update erp_table_orders set table_id = p_new_table where id = p_order;
end $$;

-- إقفال الطاولة (الكاشير): الفاتورة بتتعمل من السطور غير الملغية عن طريق erp_sale_create
create or replace function erp_order_close(
  p_order uuid,
  p_shift uuid,
  p_location uuid,
  p_payments jsonb,
  p_customer uuid default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  o erp_table_orders%rowtype;
  v_lines jsonb;
  v_sale uuid;
begin
  select * into o from erp_table_orders where id = p_order for update;
  if not found or o.status <> 'open' then
    raise exception 'order not found or not open';
  end if;
  if not erp_has_permission('sales.create', o.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if exists (select 1 from erp_table_order_lines where order_id = p_order and status = 'new') then
    raise exception 'there are unsent lines: send the order first';
  end if;
  if not exists (select 1 from erp_table_order_lines where order_id = p_order and status in ('sent', 'served')) then
    raise exception 'order has no billable lines';
  end if;

  select jsonb_agg(jsonb_build_object('product_id', product_id, 'qty', qty, 'discount', 0))
  into v_lines
  from erp_table_order_lines
  where order_id = p_order and status in ('sent', 'served');

  v_sale := erp_sale_create(o.branch_id, p_shift, p_location, coalesce(p_customer, o.customer_id),
                            v_lines, p_payments, 'طاولة ' || (select code from erp_tables where id = o.table_id));

  update erp_table_orders
  set status = 'closed', closed_at = now(), sale_id = v_sale
  where id = p_order;

  return v_sale;
end $$;

-- ========== نقاط الولاء: 1 نقطة لكل 5 جنيه ==========
update erp_settings
set value = jsonb_set(value, '{amount_per_point}', '5'::jsonb), updated_at = now()
where key = 'loyalty.earn';

commit;
