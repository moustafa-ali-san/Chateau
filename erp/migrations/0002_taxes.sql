-- 0002: الضرايب (متعددة، متغيرة، مركبة) والمنتجات وربطها بالضرايب والتطبيق الجماعي
-- يعتمد على 0001_branches_users.sql لازم يكون اتشغل قبله

begin;

-- ========== المنتجات (أساس بسيط، هيتوسع في مرحلة المخزون) ==========

create table if not exists erp_products (
  id uuid primary key default gen_random_uuid(),
  sku text unique,
  name text not null,
  category text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

-- ========== الضرايب ==========

create table if not exists erp_tax_rates (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  rate numeric(6,3) not null check (rate >= 0),
  is_compound boolean not null default false,  -- true: تتحسب على الأساسي + الضرايب الأقل في calc_order
  calc_order int not null default 1 check (calc_order > 0),
  is_active boolean not null default false,
  valid_from date not null default current_date,
  valid_to date,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now(),
  check (valid_to is null or valid_to >= valid_from)
);

-- الضرايب السارية دلوقتي
create or replace view erp_active_tax_rates with (security_invoker = true) as
  select * from erp_tax_rates
  where is_active
    and valid_from <= current_date
    and (valid_to is null or valid_to >= current_date);

-- ========== ربط الضرايب بالمنتجات ==========

create table if not exists erp_product_taxes (
  product_id uuid not null references erp_products(id) on delete cascade,
  tax_rate_id uuid not null references erp_tax_rates(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (product_id, tax_rate_id)
);

-- ========== الدالة: تطبيق أو فك ضريبة على منتجات (transaction واحدة) ==========

create or replace function erp_bulk_set_product_tax(
  p_tax_rate_id uuid,
  p_action text,
  p_product_ids uuid[] default null  -- null = كل المنتجات الفعالة
) returns integer
language plpgsql security definer set search_path = public as $$
declare
  v_ids uuid[];
  v_count integer;
begin
  if not erp_has_permission('tax.manage') then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_action not in ('attach', 'detach') then
    raise exception 'invalid action %', p_action;
  end if;
  if not exists (select 1 from erp_tax_rates where id = p_tax_rate_id) then
    raise exception 'tax not found';
  end if;

  select coalesce(array_agg(id), '{}') into v_ids
  from erp_products
  where is_active
    and (p_product_ids is null or id = any(p_product_ids));

  if p_action = 'attach' then
    insert into erp_product_taxes (product_id, tax_rate_id)
    select unnest(v_ids), p_tax_rate_id
    on conflict do nothing;
    get diagnostics v_count = row_count;
  else
    delete from erp_product_taxes
    where tax_rate_id = p_tax_rate_id and product_id = any(v_ids);
    get diagnostics v_count = row_count;
  end if;

  insert into erp_audit_log (actor_id, action, entity, entity_id, after_data)
  values (auth.uid(), 'bulk_tax_' || p_action, 'erp_tax_rates', p_tax_rate_id::text,
          jsonb_build_object('targeted', cardinality(v_ids), 'affected', v_count));

  return v_count;
end $$;

-- ========== سجل تدقيق تلقائي لأي تغيير على الضرايب ==========

create or replace function erp_audit_tax_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into erp_audit_log (actor_id, action, entity, entity_id, before_data, after_data)
  values (
    auth.uid(),
    tg_op,
    'erp_tax_rates',
    coalesce(new.id, old.id)::text,
    case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end,
    case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end
  );
  return coalesce(new, old);
end $$;

drop trigger if exists erp_tax_rates_audit on erp_tax_rates;
create trigger erp_tax_rates_audit
  after insert or update or delete on erp_tax_rates
  for each row execute function erp_audit_tax_change();

-- ========== RLS ==========

alter table erp_tax_rates enable row level security;
create policy erp_tax_read on erp_tax_rates for select to authenticated
  using (is_active or erp_has_permission('tax.manage'));
create policy erp_tax_write on erp_tax_rates for all to authenticated
  using (erp_has_permission('tax.manage'))
  with check (erp_has_permission('tax.manage'));

alter table erp_products enable row level security;
create policy erp_products_read on erp_products for select to authenticated using (true);
create policy erp_products_write on erp_products for all to authenticated
  using (erp_has_permission('inventory.adjust'))
  with check (erp_has_permission('inventory.adjust'));

-- ربط الضرايب بالمنتجات: بيتعدل بالدالة بس (مفيش سياسة insert/update/delete مباشرة)
alter table erp_product_taxes enable row level security;
create policy erp_product_taxes_read on erp_product_taxes for select to authenticated using (true);

commit;
