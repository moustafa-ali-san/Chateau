-- 0003: المخزون (المنتجات، المواقع داخل الفروع، الدفعات، حركات المخزون، التحويل بين الفروع مع تأكيد الاستلام، قراءات الـhumidor)
-- يعتمد على 0001 و0002

begin;

-- ========== توسيع المنتجات ==========

alter table erp_products
  add column if not exists product_type text not null default 'accessory'
    check (product_type in ('cigar', 'accessory', 'beverage', 'food', 'service')),
  add column if not exists unit text not null default 'piece',
  add column if not exists barcode text unique,
  add column if not exists track_stock boolean not null default true,
  add column if not exists track_lot boolean not null default false;

alter table erp_products drop constraint if exists erp_products_service_no_stock;
alter table erp_products add constraint erp_products_service_no_stock
  check (product_type <> 'service' or track_stock = false);

-- تتبع الدفعات تلقائي: السيجار والإكسسوارات والمشروبات
create or replace function erp_products_enforce_lot_tracking()
returns trigger language plpgsql as $$
begin
  new.track_lot := new.product_type in ('cigar', 'accessory', 'beverage');
  return new;
end $$;

drop trigger if exists erp_products_lot_tracking on erp_products;
create trigger erp_products_lot_tracking
  before insert or update of product_type on erp_products
  for each row execute function erp_products_enforce_lot_tracking();

update erp_products set track_lot = product_type in ('cigar', 'accessory', 'beverage');

-- ========== المواقع داخل الفرع ==========

create table if not exists erp_locations (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id) on delete cascade,
  code text not null,
  name text not null,
  kind text not null check (kind in ('store', 'humidor', 'bar', 'kitchen', 'counter', 'transit', 'other')),
  target_humidity numeric(4,1) check (target_humidity between 0 and 100),
  target_temperature numeric(4,1),
  is_active boolean not null default true,
  unique (branch_id, code)
);

-- كل فرع ليه موقع "في الطريق" واحد، بيتسجل فيه البضاعة اللي اتبعتت ولسه ما اتأكدتش
create unique index if not exists erp_locations_one_transit
  on erp_locations (branch_id) where kind = 'transit';

create or replace function erp_create_transit_location()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into erp_locations (branch_id, code, name, kind)
  values (new.id, 'TRANSIT', 'في الطريق', 'transit')
  on conflict do nothing;
  return new;
end $$;

drop trigger if exists erp_branches_transit on erp_branches;
create trigger erp_branches_transit
  after insert on erp_branches
  for each row execute function erp_create_transit_location();

-- backfill للفروع الموجودة
insert into erp_locations (branch_id, code, name, kind)
select b.id, 'TRANSIT', 'في الطريق', 'transit'
from erp_branches b
on conflict do nothing;

-- ========== الدفعات ==========

create table if not exists erp_lots (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references erp_products(id) on delete cascade,
  lot_code text not null,
  received_on date not null default current_date,
  expires_on date,
  created_at timestamptz not null default now(),
  unique (product_id, lot_code),
  check (expires_on is null or expires_on >= received_on)
);

-- ========== حركات المخزون (ledger، append-only) ==========
-- الرصيد = مجموع الحركات. مفيش تعديل أو حذف مباشر.

create table if not exists erp_stock_movements (
  id bigint generated always as identity primary key,
  branch_id uuid not null references erp_branches(id),
  location_id uuid not null references erp_locations(id),
  product_id uuid not null references erp_products(id),
  lot_id uuid references erp_lots(id),
  qty numeric(14,3) not null check (qty <> 0),  -- موجب = داخل، سالب = خارج
  movement_type text not null check (movement_type in (
    'opening', 'receipt', 'sale', 'void_return', 'adjustment',
    'transfer_out', 'transfer_in',                 -- تحويل داخل نفس الفرع (فوري)
    'transfer_send', 'transfer_receive', 'transfer_cancel'  -- تحويل بين فروع (بتأكيد)
  )),
  ref_type text,
  ref_id text,
  note text,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now()
);

create index if not exists erp_stock_movements_loc_prod
  on erp_stock_movements (location_id, product_id, lot_id);

-- ========== التحويلات ==========

create table if not exists erp_stock_transfers (
  id uuid primary key default gen_random_uuid(),
  from_location_id uuid not null references erp_locations(id),
  to_location_id uuid not null references erp_locations(id),
  transit_location_id uuid references erp_locations(id),  -- null للتحويل داخل نفس الفرع
  status text not null default 'pending' check (status in ('pending', 'received', 'cancelled')),
  note text,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now(),
  received_by uuid references erp_profiles(id),
  received_at timestamptz,
  cancelled_by uuid references erp_profiles(id),
  cancelled_at timestamptz,
  cancel_reason text,
  check (from_location_id <> to_location_id)
);

create table if not exists erp_stock_transfer_lines (
  id bigint generated always as identity primary key,
  transfer_id uuid not null references erp_stock_transfers(id) on delete cascade,
  product_id uuid not null references erp_products(id),
  lot_id uuid references erp_lots(id),
  qty numeric(14,3) not null check (qty > 0)
);

-- ========== قراءات الـhumidor ==========

create table if not exists erp_humidor_readings (
  id bigint generated always as identity primary key,
  location_id uuid not null references erp_locations(id) on delete cascade,
  humidity numeric(4,1) not null check (humidity between 0 and 100),
  temperature numeric(4,1),
  recorded_by uuid references erp_profiles(id),
  recorded_at timestamptz not null default now()
);

-- ========== الدوال ==========

create or replace function erp_has_any_branch_permission(p_code text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from erp_user_roles ur
    join erp_role_permissions rp on rp.role_id = ur.role_id
    join erp_profiles pr on pr.id = ur.user_id
    where ur.user_id = auth.uid()
      and pr.is_active
      and rp.permission_code = p_code
  );
$$;

-- الدالة الوحيدة اللي بتكتب في الحركات. مش متاحة للعميل مباشرة.
create or replace function erp_post_movement(
  p_location uuid,
  p_product uuid,
  p_lot uuid,
  p_qty numeric,
  p_type text,
  p_ref_type text,
  p_ref_id text,
  p_note text
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_branch uuid;
  v_track boolean;
  v_track_lot boolean;
  v_available numeric;
  v_id bigint;
begin
  if p_qty = 0 then
    raise exception 'qty cannot be zero';
  end if;

  select branch_id into v_branch
  from erp_locations where id = p_location and is_active;
  if v_branch is null then
    raise exception 'location not found or inactive';
  end if;

  select track_stock, track_lot into v_track, v_track_lot
  from erp_products where id = p_product and is_active;
  if not found then
    raise exception 'product not found or inactive';
  end if;
  if not v_track then
    raise exception 'product does not track stock';
  end if;
  if v_track_lot and p_lot is null then
    raise exception 'lot required for this product';
  end if;
  if p_lot is not null and not exists (
    select 1 from erp_lots where id = p_lot and product_id = p_product
  ) then
    raise exception 'lot does not belong to product';
  end if;

  -- قفل على الموقع + المنتج + الدفعة: ما يحصلش سحب متزامن يخلي الرصيد سالب
  perform pg_advisory_xact_lock(
    hashtextextended(p_location::text || p_product::text || coalesce(p_lot::text, ''), 0)
  );

  if p_qty < 0 then
    select coalesce(sum(qty), 0) into v_available
    from erp_stock_movements
    where location_id = p_location
      and product_id = p_product
      and lot_id is not distinct from p_lot;

    if v_available + p_qty < 0 then
      raise exception 'insufficient stock: available %, requested %', v_available, -p_qty;
    end if;
  end if;

  insert into erp_stock_movements
    (branch_id, location_id, product_id, lot_id, qty, movement_type, ref_type, ref_id, note, created_by)
  values
    (v_branch, p_location, p_product, p_lot, p_qty, p_type, p_ref_type, p_ref_id, p_note, auth.uid())
  returning id into v_id;

  return v_id;
end $$;

revoke execute on function erp_post_movement(uuid, uuid, uuid, numeric, text, text, text, text)
  from public, anon, authenticated;

-- تسوية يدوية (جرد، تلف، فرق استلام). السبب إلزامي.
create or replace function erp_adjust_stock(
  p_location uuid,
  p_product uuid,
  p_lot uuid,
  p_qty numeric,
  p_reason text
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_branch uuid;
begin
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'reason required';
  end if;

  select branch_id into v_branch from erp_locations where id = p_location;
  if v_branch is null then
    raise exception 'location not found';
  end if;
  if not erp_has_permission('inventory.adjust', v_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  return erp_post_movement(p_location, p_product, p_lot, p_qty, 'adjustment', 'manual', null, p_reason);
end $$;

-- إنشاء تحويل.
--  - نفس الفرع: يتنفذ فوراً (status = received).
--  - فرع لفرع: البضاعة بتروح لموقع "في الطريق" للفرع المرسل، ولحد ما الفرع المستلم يأكد (status = pending).
-- p_lines = [{"product_id": "...", "lot_id": "..." | null, "qty": 2}, ...]
create or replace function erp_transfer_stock(
  p_from uuid,
  p_to uuid,
  p_lines jsonb,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_from_branch uuid;
  v_to_branch uuid;
  v_transit uuid;
  v_transfer uuid;
  v_status text;
  v_line jsonb;
  v_product uuid;
  v_lot uuid;
  v_qty numeric;
begin
  select branch_id into v_from_branch from erp_locations where id = p_from;
  select branch_id into v_to_branch from erp_locations where id = p_to;
  if v_from_branch is null or v_to_branch is null then
    raise exception 'location not found';
  end if;
  if p_from = p_to then
    raise exception 'source and destination are the same';
  end if;
  -- الفرع اللي بيبعت بس محتاج الصلاحية، والفرع المستلم بيأكد في erp_transfer_receive
  if not erp_has_permission('inventory.transfer', v_from_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'no lines';
  end if;

  if v_from_branch = v_to_branch then
    v_transit := null;
    v_status := 'received';
  else
    select id into v_transit from erp_locations
    where branch_id = v_from_branch and kind = 'transit' and is_active;
    if v_transit is null then
      raise exception 'transit location missing for branch';
    end if;
    v_status := 'pending';
  end if;

  insert into erp_stock_transfers
    (from_location_id, to_location_id, transit_location_id, status, note, created_by,
     received_by, received_at)
  values
    (p_from, p_to, v_transit, v_status, p_note, auth.uid(),
     case when v_status = 'received' then auth.uid() end,
     case when v_status = 'received' then now() end)
  returning id into v_transfer;

  for v_line in select value from jsonb_array_elements(p_lines) as x(value) loop
    v_product := (v_line->>'product_id')::uuid;
    v_lot := nullif(v_line->>'lot_id', '')::uuid;
    v_qty := (v_line->>'qty')::numeric;

    if v_qty <= 0 then
      raise exception 'qty must be positive';
    end if;

    insert into erp_stock_transfer_lines (transfer_id, product_id, lot_id, qty)
    values (v_transfer, v_product, v_lot, v_qty);

    if v_status = 'received' then
      perform erp_post_movement(p_from, v_product, v_lot, -v_qty,
        'transfer_out', 'transfer', v_transfer::text, p_note);
      perform erp_post_movement(p_to, v_product, v_lot, v_qty,
        'transfer_in', 'transfer', v_transfer::text, p_note);
    else
      perform erp_post_movement(p_from, v_product, v_lot, -v_qty,
        'transfer_send', 'transfer', v_transfer::text, p_note);
      perform erp_post_movement(v_transit, v_product, v_lot, v_qty,
        'transfer_send', 'transfer', v_transfer::text, p_note);
    end if;
  end loop;

  return v_transfer;
end $$;

-- تأكيد الاستلام من الفرع المستلم: البضاعة بتخرج من "في الطريق" وتدخل موقع الاستلام
create or replace function erp_transfer_receive(p_transfer uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_t erp_stock_transfers%rowtype;
  v_to_branch uuid;
  l record;
begin
  select * into v_t from erp_stock_transfers where id = p_transfer for update;
  if not found then
    raise exception 'transfer not found';
  end if;
  if v_t.status <> 'pending' then
    raise exception 'transfer is %', v_t.status;
  end if;

  select branch_id into v_to_branch from erp_locations where id = v_t.to_location_id;
  if not erp_has_permission('inventory.transfer', v_to_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  for l in
    select product_id, lot_id, qty from erp_stock_transfer_lines where transfer_id = p_transfer
  loop
    perform erp_post_movement(v_t.transit_location_id, l.product_id, l.lot_id, -l.qty,
      'transfer_receive', 'transfer', p_transfer::text, v_t.note);
    perform erp_post_movement(v_t.to_location_id, l.product_id, l.lot_id, l.qty,
      'transfer_receive', 'transfer', p_transfer::text, v_t.note);
  end loop;

  update erp_stock_transfers
  set status = 'received', received_by = auth.uid(), received_at = now()
  where id = p_transfer;
end $$;

-- إلغاء تحويل لسه ما اتأكدش: البضاعة بترجع لموقع الفرع المرسل
create or replace function erp_transfer_cancel(p_transfer uuid, p_reason text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_t erp_stock_transfers%rowtype;
  v_from_branch uuid;
  l record;
begin
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'reason required';
  end if;

  select * into v_t from erp_stock_transfers where id = p_transfer for update;
  if not found then
    raise exception 'transfer not found';
  end if;
  if v_t.status <> 'pending' then
    raise exception 'transfer is %', v_t.status;
  end if;

  select branch_id into v_from_branch from erp_locations where id = v_t.from_location_id;
  if not erp_has_permission('inventory.transfer', v_from_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  for l in
    select product_id, lot_id, qty from erp_stock_transfer_lines where transfer_id = p_transfer
  loop
    perform erp_post_movement(v_t.transit_location_id, l.product_id, l.lot_id, -l.qty,
      'transfer_cancel', 'transfer', p_transfer::text, p_reason);
    perform erp_post_movement(v_t.from_location_id, l.product_id, l.lot_id, l.qty,
      'transfer_cancel', 'transfer', p_transfer::text, p_reason);
  end loop;

  update erp_stock_transfers
  set status = 'cancelled', cancelled_by = auth.uid(), cancelled_at = now(), cancel_reason = p_reason
  where id = p_transfer;
end $$;

-- الرصيد الحالي لكل موقع ومنتج ودفعة
create or replace view erp_stock_balances with (security_invoker = true) as
  select branch_id, location_id, product_id, lot_id, sum(qty) as qty
  from erp_stock_movements
  group by branch_id, location_id, product_id, lot_id
  having sum(qty) <> 0;

-- ========== RLS ==========

alter table erp_locations enable row level security;
create policy erp_locations_read on erp_locations for select to authenticated
  using (exists (
    select 1 from erp_user_roles ur
    where ur.user_id = auth.uid()
      and (ur.branch_id is null or ur.branch_id = erp_locations.branch_id)
  ));
create policy erp_locations_write on erp_locations for all to authenticated
  using (erp_has_permission('settings.manage', branch_id))
  with check (erp_has_permission('settings.manage', branch_id));

drop policy if exists erp_products_write on erp_products;
create policy erp_products_write on erp_products for all to authenticated
  using (erp_has_any_branch_permission('inventory.adjust'))
  with check (erp_has_any_branch_permission('inventory.adjust'));

alter table erp_lots enable row level security;
create policy erp_lots_read on erp_lots for select to authenticated using (true);
create policy erp_lots_write on erp_lots for all to authenticated
  using (erp_has_any_branch_permission('inventory.adjust'))
  with check (erp_has_any_branch_permission('inventory.adjust'));

-- الحركات: قراءة حسب الفرع، والكتابة بالدوال بس
alter table erp_stock_movements enable row level security;
create policy erp_movements_read on erp_stock_movements for select to authenticated
  using (erp_has_permission('inventory.view', branch_id));
revoke insert, update, delete on erp_stock_movements from authenticated, anon;

alter table erp_stock_transfers enable row level security;
create policy erp_transfers_read on erp_stock_transfers for select to authenticated
  using (
    exists (select 1 from erp_locations l
            where l.id = erp_stock_transfers.from_location_id
              and erp_has_permission('inventory.view', l.branch_id))
    or exists (select 1 from erp_locations l
               where l.id = erp_stock_transfers.to_location_id
                 and erp_has_permission('inventory.view', l.branch_id))
  );
revoke insert, update, delete on erp_stock_transfers from authenticated, anon;

alter table erp_stock_transfer_lines enable row level security;
create policy erp_transfer_lines_read on erp_stock_transfer_lines for select to authenticated
  using (exists (
    select 1 from erp_stock_transfers t
    join erp_locations l on l.id = t.from_location_id
    where t.id = erp_stock_transfer_lines.transfer_id
      and erp_has_permission('inventory.view', l.branch_id)
  ));
revoke insert, update, delete on erp_stock_transfer_lines from authenticated, anon;

alter table erp_humidor_readings enable row level security;
create policy erp_humidor_read on erp_humidor_readings for select to authenticated
  using (exists (
    select 1 from erp_locations l
    where l.id = erp_humidor_readings.location_id
      and erp_has_permission('inventory.view', l.branch_id)
  ));
create policy erp_humidor_insert on erp_humidor_readings for insert to authenticated
  with check (
    recorded_by = auth.uid()
    and exists (
      select 1 from erp_locations l
      where l.id = erp_humidor_readings.location_id
        and l.kind = 'humidor'
        and erp_has_permission('inventory.adjust', l.branch_id)
    )
  );
revoke update, delete on erp_humidor_readings from authenticated, anon;

commit;
