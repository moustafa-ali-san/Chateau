-- 0020: عروض الأسعار وأوامر البيع والتحويل لفاتورة
-- يعتمد على 0001 إلى 0019. الفاتورة بتتعمل عن طريق erp_sale_create (0011) بدون ما نكررها.
-- قرارات:
--  - العرض مرتبط بعميل (لازم الليد يتحول لعميل الأول).
--  - سعر السطر بيتاخد من المنتج وقت إنشاء العرض (snapshot). وقت الفوترة لو السعر اتغير، الفوترة بترفض ولازم نعمل عرض جديد.
--  - الضرايب مش بتتحسب في العرض، بتتحسب وقت الفوترة. العرض بيعرض الإجمالي قبل الضريبة.
--  - الأمر بيتحول لفاتورة كاملة مرة واحدة (مفيش فوترة جزئية في النسخة دي).
--  - الإلغاء حالة مستقلة 'cancelled' عشان التقارير ما تخلطش مع رفض العميل.
begin;

-- ========== الصلاحيات ==========
insert into erp_permissions (code, module, description) values
  ('quotes.manage', 'sales', 'إنشاء عروض الأسعار وإرسالها وتحويلها لأوامر بيع')
on conflict (code) do nothing;

insert into erp_role_permissions (role_id, permission_code)
select r.id, 'quotes.manage' from erp_roles r where r.code in ('owner', 'waiter_sales')
on conflict do nothing;

-- ========== أرقام العروض والأوامر لكل فرع ==========
create table if not exists erp_quote_numbers (
  branch_id uuid primary key references erp_branches(id),
  last_no bigint not null default 0
);

create table if not exists erp_sales_order_numbers (
  branch_id uuid primary key references erp_branches(id),
  last_no bigint not null default 0
);

-- ========== عروض الأسعار ==========
create table if not exists erp_quotes (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  quote_no bigint not null,
  customer_id uuid not null references erp_customers(id),
  opportunity_id uuid references erp_opportunities(id),
  status text not null default 'draft'
    check (status in ('draft', 'sent', 'accepted', 'rejected', 'expired', 'cancelled')),
  valid_until date,
  subtotal numeric(14,2) not null default 0 check (subtotal >= 0),
  discount_total numeric(14,2) not null default 0 check (discount_total >= 0),
  notes text,
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  decided_at timestamptz,
  decision_reason text,
  converted_order_id uuid,
  unique (branch_id, quote_no),
  unique (id, branch_id),
  check (status <> 'rejected' or decision_reason is not null)
);

create index if not exists erp_quotes_branch_status on erp_quotes (branch_id, status);
create index if not exists erp_quotes_customer on erp_quotes (customer_id);
create index if not exists erp_quotes_opportunity on erp_quotes (opportunity_id);

create table if not exists erp_quote_lines (
  id bigint generated always as identity primary key,
  quote_id uuid not null references erp_quotes(id) on delete cascade,
  product_id uuid not null references erp_products(id),
  qty numeric(14,3) not null check (qty > 0),
  unit_price numeric(14,2) not null check (unit_price >= 0),
  discount numeric(14,2) not null default 0 check (discount >= 0),
  line_total numeric(14,2) not null check (line_total >= 0)
);

create index if not exists erp_quote_lines_quote on erp_quote_lines (quote_id);

-- ========== أوامر البيع ==========
create table if not exists erp_sales_orders (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references erp_branches(id),
  order_no bigint not null,
  customer_id uuid not null references erp_customers(id),
  quote_id uuid references erp_quotes(id),
  opportunity_id uuid references erp_opportunities(id),
  status text not null default 'confirmed' check (status in ('confirmed', 'invoiced', 'cancelled')),
  subtotal numeric(14,2) not null default 0 check (subtotal >= 0),
  discount_total numeric(14,2) not null default 0 check (discount_total >= 0),
  notes text,
  sale_id uuid references erp_sales(id),
  created_by uuid references erp_profiles(id) default auth.uid(),
  created_at timestamptz not null default now(),
  invoiced_at timestamptz,
  cancelled_at timestamptz,
  unique (branch_id, order_no),
  unique (id, branch_id),
  check (status <> 'invoiced' or sale_id is not null)
);

-- العرض ليه أمر واحد نشط بس (الأمر الملغي ما يمنعش إعادة التحويل)
create unique index if not exists erp_sales_orders_one_active_per_quote
  on erp_sales_orders (quote_id) where quote_id is not null and status <> 'cancelled';

-- الفاتورة ليها أمر واحد بس
create unique index if not exists erp_sales_orders_one_per_sale
  on erp_sales_orders (sale_id) where sale_id is not null;

create index if not exists erp_sales_orders_branch_status on erp_sales_orders (branch_id, status);
create index if not exists erp_sales_orders_customer on erp_sales_orders (customer_id);

alter table erp_quotes
  drop constraint if exists erp_quotes_converted_order_fk;
alter table erp_quotes
  add constraint erp_quotes_converted_order_fk
  foreign key (converted_order_id) references erp_sales_orders(id);

create table if not exists erp_sales_order_lines (
  id bigint generated always as identity primary key,
  order_id uuid not null references erp_sales_orders(id) on delete cascade,
  product_id uuid not null references erp_products(id),
  qty numeric(14,3) not null check (qty > 0),
  unit_price numeric(14,2) not null check (unit_price >= 0),
  discount numeric(14,2) not null default 0 check (discount >= 0),
  line_total numeric(14,2) not null check (line_total >= 0)
);

create index if not exists erp_sales_order_lines_order on erp_sales_order_lines (order_id);

-- ========== الدوال: العروض ==========

-- إنشاء عرض مسودة. p_lines = [{"product_id": "...", "qty": 2, "discount": 0}]
create or replace function erp_quote_create(
  p_branch uuid,
  p_customer uuid,
  p_opportunity uuid,
  p_valid_until date,
  p_lines jsonb,
  p_notes text default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid := gen_random_uuid();
  v_no bigint;
  v_l jsonb;
  v_product erp_products%rowtype;
  v_opp erp_opportunities%rowtype;
  v_qty numeric;
  v_disc numeric;
  v_base numeric;
  v_subtotal numeric := 0;
  v_disc_total numeric := 0;
  v_quoted uuid;
begin
  if not erp_has_permission('quotes.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from erp_customers where id = p_customer and is_active) then
    raise exception 'customer not found or inactive';
  end if;
  if p_valid_until is not null and p_valid_until < (now() at time zone 'Africa/Cairo')::date then
    raise exception 'valid_until is in the past';
  end if;
  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'no lines';
  end if;

  if p_opportunity is not null then
    select * into v_opp from erp_opportunities where id = p_opportunity for update;
    if not found or v_opp.branch_id <> p_branch or v_opp.closed_at is not null then
      raise exception 'opportunity not found, closed, or in another branch';
    end if;
    if v_opp.customer_id is not null and v_opp.customer_id <> p_customer then
      raise exception 'opportunity belongs to another customer';
    end if;
  end if;

  insert into erp_quote_numbers (branch_id, last_no) values (p_branch, 0) on conflict do nothing;
  update erp_quote_numbers set last_no = last_no + 1
  where branch_id = p_branch
  returning last_no into v_no;

  insert into erp_quotes (id, branch_id, quote_no, customer_id, opportunity_id, valid_until, notes, created_by)
  values (v_id, p_branch, v_no, p_customer, p_opportunity, p_valid_until, p_notes, auth.uid());

  for v_l in select value from jsonb_array_elements(p_lines) as x(value) loop
    select * into v_product from erp_products where id = (v_l->>'product_id')::uuid and is_active;
    if not found then
      raise exception 'product not found or inactive';
    end if;

    v_qty := (v_l->>'qty')::numeric;
    if v_qty is null or v_qty <= 0 then
      raise exception 'qty must be positive';
    end if;
    v_disc := coalesce((v_l->>'discount')::numeric, 0);
    v_base := round(v_qty * v_product.sale_price - v_disc, 2);
    if v_base < 0 then
      raise exception 'discount exceeds line amount';
    end if;

    insert into erp_quote_lines (quote_id, product_id, qty, unit_price, discount, line_total)
    values (v_id, v_product.id, v_qty, v_product.sale_price, v_disc, v_base);

    v_subtotal := v_subtotal + v_base;
    v_disc_total := v_disc_total + v_disc;
  end loop;

  update erp_quotes set subtotal = v_subtotal, discount_total = v_disc_total where id = v_id;

  -- لو مرتبط بفرصة: تتنقل لمرحلة "تم إرسال عرض سعر" بنفس دالة النقل (بتسجل التاريخ والـaudit)
  if p_opportunity is not null then
    select id into v_quoted from erp_pipeline_stages where code = 'quoted' and is_active;
    if v_quoted is not null and v_opp.stage_id <> v_quoted then
      perform erp_opportunity_move(p_opportunity, v_quoted, null, 'عرض سعر #' || v_no);
    end if;
  end if;

  return v_id;
end $$;

-- إرسال العرض للعميل (من مسودة لمرسل)
create or replace function erp_quote_send(p_quote uuid)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_q erp_quotes%rowtype;
begin
  select * into v_q from erp_quotes where id = p_quote for update;
  if not found then
    raise exception 'quote not found';
  end if;
  if not erp_has_permission('quotes.manage', v_q.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_q.status <> 'draft' then
    raise exception 'quote is %', v_q.status;
  end if;
  if v_q.valid_until is not null and v_q.valid_until < (now() at time zone 'Africa/Cairo')::date then
    raise exception 'quote validity date has passed';
  end if;

  update erp_quotes set status = 'sent', sent_at = now() where id = p_quote;
end $$;

-- قرار العميل: قبول أو رفض (الرفض لازم سبب)
create or replace function erp_quote_decide(p_quote uuid, p_accepted boolean, p_reason text default null)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_q erp_quotes%rowtype;
begin
  select * into v_q from erp_quotes where id = p_quote for update;
  if not found then
    raise exception 'quote not found';
  end if;
  if not erp_has_permission('quotes.manage', v_q.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_q.status <> 'sent' then
    raise exception 'quote is %', v_q.status;
  end if;
  if v_q.valid_until is not null and v_q.valid_until < (now() at time zone 'Africa/Cairo')::date then
    raise exception 'quote validity date has passed';
  end if;
  if not p_accepted and length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'reject reason required';
  end if;

  update erp_quotes
  set status = case when p_accepted then 'accepted' else 'rejected' end,
      decided_at = now(),
      decision_reason = case when p_accepted then null else trim(p_reason) end
  where id = p_quote;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), v_q.branch_id, case when p_accepted then 'quote_accepted' else 'quote_rejected' end,
          'quote', p_quote::text, jsonb_build_object('status', v_q.status),
          jsonb_build_object('status', case when p_accepted then 'accepted' else 'rejected' end));
end $$;

-- تحويل عرض مقبول لأمر بيع بدون إعادة إدخال
create or replace function erp_quote_to_order(p_quote uuid)
returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_q erp_quotes%rowtype;
  v_id uuid := gen_random_uuid();
  v_no bigint;
begin
  select * into v_q from erp_quotes where id = p_quote for update;
  if not found then
    raise exception 'quote not found';
  end if;
  if not erp_has_permission('quotes.manage', v_q.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_q.status <> 'accepted' then
    raise exception 'quote must be accepted first (currently %)', v_q.status;
  end if;
  if v_q.converted_order_id is not null then
    raise exception 'quote already converted';
  end if;

  insert into erp_sales_order_numbers (branch_id, last_no) values (v_q.branch_id, 0) on conflict do nothing;
  update erp_sales_order_numbers set last_no = last_no + 1
  where branch_id = v_q.branch_id
  returning last_no into v_no;

  insert into erp_sales_orders (id, branch_id, order_no, customer_id, quote_id, opportunity_id,
                                subtotal, discount_total, notes, created_by)
  values (v_id, v_q.branch_id, v_no, v_q.customer_id, p_quote, v_q.opportunity_id,
          v_q.subtotal, v_q.discount_total, v_q.notes, auth.uid());

  insert into erp_sales_order_lines (order_id, product_id, qty, unit_price, discount, line_total)
  select v_id, product_id, qty, unit_price, discount, line_total
  from erp_quote_lines where quote_id = p_quote;

  update erp_quotes set converted_order_id = v_id where id = p_quote;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, after_data)
  values (auth.uid(), v_q.branch_id, 'quote_to_order', 'quote', p_quote::text,
          jsonb_build_object('order_id', v_id, 'order_no', v_no));

  return v_id;
end $$;

-- إلغاء العرض: المسودة أو المرسل أو المقبول اللي لسه ما اتحولش لأمر
create or replace function erp_quote_cancel(p_quote uuid)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_q erp_quotes%rowtype;
begin
  select * into v_q from erp_quotes where id = p_quote for update;
  if not found then
    raise exception 'quote not found';
  end if;
  if not erp_has_permission('quotes.manage', v_q.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_q.status not in ('draft', 'sent', 'accepted') or v_q.converted_order_id is not null then
    raise exception 'quote is % and cannot be cancelled', v_q.status;
  end if;

  update erp_quotes set status = 'cancelled', decided_at = now() where id = p_quote;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), v_q.branch_id, 'quote_cancelled', 'quote', p_quote::text,
          jsonb_build_object('status', v_q.status), jsonb_build_object('status', 'cancelled'));
end $$;

-- تحويل العروض المفتوحة اللي انتهت صلاحيتها لـ expired (يدوي من الواجهة)
create or replace function erp_quotes_expire(p_branch uuid)
returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_count int;
begin
  if not erp_has_permission('quotes.manage', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  update erp_quotes set status = 'expired'
  where branch_id = p_branch and status in ('draft', 'sent')
    and valid_until is not null and valid_until < (now() at time zone 'Africa/Cairo')::date;
  get diagnostics v_count = row_count;

  return v_count;
end $$;

-- ========== الدوال: أوامر البيع ==========

-- تحويل الأمر لفاتورة عن طريق erp_sale_create (0011)
-- لو السعر أو الإجمالي اتغير عن وقت العرض، الفوترة بترفض (الـtransaction بتتراجع كلها)
create or replace function erp_order_to_sale(
  p_order uuid,
  p_shift uuid,
  p_location uuid,
  p_payments jsonb,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_o erp_sales_orders%rowtype;
  v_lines jsonb;
  v_sale uuid;
  v_sale_subtotal numeric;
begin
  select * into v_o from erp_sales_orders where id = p_order for update;
  if not found then
    raise exception 'order not found';
  end if;
  if not erp_has_permission('sales.create', v_o.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_o.status <> 'confirmed' then
    raise exception 'order is %', v_o.status;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'product_id', product_id, 'qty', qty, 'discount', discount
         ) order by id), '[]'::jsonb)
  into v_lines
  from erp_sales_order_lines where order_id = p_order;

  v_sale := erp_sale_create(v_o.branch_id, p_shift, p_location, v_o.customer_id,
                            v_lines, p_payments, coalesce(p_note, 'من أمر بيع #' || v_o.order_no));

  select subtotal into v_sale_subtotal from erp_sales where id = v_sale;
  if round(v_sale_subtotal, 2) <> round(v_o.subtotal, 2) then
    raise exception 'prices changed since the order was confirmed (order %, invoice %) - create a new quote',
      v_o.subtotal, v_sale_subtotal;
  end if;

  update erp_sales_orders
  set status = 'invoiced', sale_id = v_sale, invoiced_at = now()
  where id = p_order;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, after_data)
  values (auth.uid(), v_o.branch_id, 'order_invoiced', 'sales_order', p_order::text,
          jsonb_build_object('sale_id', v_sale));

  return v_sale;
end $$;

-- إلغاء أمر مؤكد لسه ما اتفوترش: العرض بيرجع يقدر يتحول تاني
create or replace function erp_order_cancel(p_order uuid)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_o erp_sales_orders%rowtype;
begin
  select * into v_o from erp_sales_orders where id = p_order for update;
  if not found then
    raise exception 'order not found';
  end if;
  if not erp_has_permission('quotes.manage', v_o.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if v_o.status <> 'confirmed' then
    raise exception 'order is % and cannot be cancelled', v_o.status;
  end if;

  update erp_sales_orders set status = 'cancelled', cancelled_at = now() where id = p_order;

  update erp_quotes set converted_order_id = null
  where converted_order_id = p_order;

  insert into erp_audit_log (actor_id, branch_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), v_o.branch_id, 'order_cancelled', 'sales_order', p_order::text,
          jsonb_build_object('status', v_o.status), jsonb_build_object('status', 'cancelled'));
end $$;

-- ========== صلاحيات تنفيذ الدوال ==========
revoke execute on function erp_quote_create(uuid, uuid, uuid, date, jsonb, text) from public, anon;
revoke execute on function erp_quote_send(uuid) from public, anon;
revoke execute on function erp_quote_decide(uuid, boolean, text) from public, anon;
revoke execute on function erp_quote_to_order(uuid) from public, anon;
revoke execute on function erp_quote_cancel(uuid) from public, anon;
revoke execute on function erp_quotes_expire(uuid) from public, anon;
revoke execute on function erp_order_to_sale(uuid, uuid, uuid, jsonb, text) from public, anon;
revoke execute on function erp_order_cancel(uuid) from public, anon;

grant execute on function erp_quote_create(uuid, uuid, uuid, date, jsonb, text) to authenticated;
grant execute on function erp_quote_send(uuid) to authenticated;
grant execute on function erp_quote_decide(uuid, boolean, text) to authenticated;
grant execute on function erp_quote_to_order(uuid) to authenticated;
grant execute on function erp_quote_cancel(uuid) to authenticated;
grant execute on function erp_quotes_expire(uuid) to authenticated;
grant execute on function erp_order_to_sale(uuid, uuid, uuid, jsonb, text) to authenticated;
grant execute on function erp_order_cancel(uuid) to authenticated;

-- ========== RLS ==========

alter table erp_quote_numbers enable row level security;
revoke all on erp_quote_numbers from authenticated, anon;

alter table erp_sales_order_numbers enable row level security;
revoke all on erp_sales_order_numbers from authenticated, anon;

alter table erp_quotes enable row level security;
drop policy if exists erp_quotes_read on erp_quotes;
create policy erp_quotes_read on erp_quotes for select to authenticated
  using (erp_has_permission('quotes.manage', branch_id) or erp_has_permission('sales.create', branch_id));
revoke insert, update, delete on erp_quotes from authenticated, anon;

alter table erp_quote_lines enable row level security;
drop policy if exists erp_quote_lines_read on erp_quote_lines;
create policy erp_quote_lines_read on erp_quote_lines for select to authenticated
  using (exists (
    select 1 from erp_quotes q
    where q.id = erp_quote_lines.quote_id
      and (erp_has_permission('quotes.manage', q.branch_id) or erp_has_permission('sales.create', q.branch_id))
  ));
revoke insert, update, delete on erp_quote_lines from authenticated, anon;

alter table erp_sales_orders enable row level security;
drop policy if exists erp_sales_orders_read on erp_sales_orders;
create policy erp_sales_orders_read on erp_sales_orders for select to authenticated
  using (erp_has_permission('quotes.manage', branch_id) or erp_has_permission('sales.create', branch_id));
revoke insert, update, delete on erp_sales_orders from authenticated, anon;

alter table erp_sales_order_lines enable row level security;
drop policy if exists erp_sales_order_lines_read on erp_sales_order_lines;
create policy erp_sales_order_lines_read on erp_sales_order_lines for select to authenticated
  using (exists (
    select 1 from erp_sales_orders o
    where o.id = erp_sales_order_lines.order_id
      and (erp_has_permission('quotes.manage', o.branch_id) or erp_has_permission('sales.create', o.branch_id))
  ));
revoke insert, update, delete on erp_sales_order_lines from authenticated, anon;

commit;
