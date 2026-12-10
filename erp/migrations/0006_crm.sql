-- 0006: العملاء والعضويات وبرنامج الولاء، وجدول الإعدادات العامة
-- يعتمد على 0001

begin;

-- ========== الإعدادات العامة (key/value) ==========

create table if not exists erp_settings (
  key text primary key,
  value jsonb not null,
  updated_by uuid references erp_profiles(id),
  updated_at timestamptz not null default now()
);

-- قاعدة الولاء: نقطة لكل كذا جنيه (قابلة للتغيير من الأدمن)
insert into erp_settings (key, value) values
  ('loyalty.earn', '{"amount_per_point": 10}')
on conflict (key) do nothing;

-- ========== العملاء ==========

create table if not exists erp_customers (
  id uuid primary key default gen_random_uuid(),
  full_name text not null,
  phone text,
  email text,
  notes text,
  is_active boolean not null default true,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now()
);

create unique index if not exists erp_customers_phone_unique
  on erp_customers (phone) where phone is not null;

-- ========== خطط العضوية ==========

create table if not exists erp_membership_plans (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  price numeric(14,2) not null check (price >= 0),
  duration_days int not null check (duration_days > 0),
  is_active boolean not null default true
);

-- ========== العضويات ==========

create table if not exists erp_memberships (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references erp_customers(id),
  plan_id uuid not null references erp_membership_plans(id),
  starts_on date not null default current_date,
  ends_on date not null,
  status text not null default 'active' check (status in ('active', 'cancelled')),
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now(),
  check (ends_on > starts_on)
);

-- ========== نقاط الولاء (ledger) ==========

create table if not exists erp_loyalty_points (
  id bigint generated always as identity primary key,
  customer_id uuid not null references erp_customers(id),
  points int not null check (points <> 0),
  reason text not null check (reason in ('sale', 'void', 'manual', 'adjustment')),
  ref_id text,
  created_by uuid references erp_profiles(id),
  created_at timestamptz not null default now()
);

create index if not exists erp_loyalty_points_customer on erp_loyalty_points (customer_id);

-- ========== الدوال ==========

create or replace function erp_membership_create(
  p_customer uuid,
  p_plan uuid,
  p_starts_on date default current_date
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_days int;
  v_id uuid;
begin
  if not erp_has_any_branch_permission('customers.manage') then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  select duration_days into v_days from erp_membership_plans where id = p_plan and is_active;
  if v_days is null then
    raise exception 'plan not found or inactive';
  end if;
  if not exists (select 1 from erp_customers where id = p_customer and is_active) then
    raise exception 'customer not found or inactive';
  end if;

  insert into erp_memberships (customer_id, plan_id, starts_on, ends_on, created_by)
  values (p_customer, p_plan, p_starts_on, p_starts_on + v_days, auth.uid())
  returning id into v_id;

  return v_id;
end $$;

-- نقاط الولاء على الفاتورة (بيتنادى من دالة البيع)
create or replace function erp_loyalty_earn(p_customer uuid, p_amount numeric, p_sale uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_per numeric;
  v_points int;
begin
  select (value->>'amount_per_point')::numeric into v_per
  from erp_settings where key = 'loyalty.earn';

  v_per := coalesce(nullif(v_per, 0), 10);
  v_points := floor(p_amount / v_per);

  if v_points > 0 then
    insert into erp_loyalty_points (customer_id, points, reason, ref_id)
    values (p_customer, v_points, 'sale', p_sale::text);
  end if;
end $$;

revoke execute on function erp_loyalty_earn(uuid, numeric, uuid)
  from public, anon, authenticated;

-- رصيد النقاط لكل عميل
create or replace view erp_customer_points_balance with (security_invoker = true) as
  select customer_id, sum(points) as points
  from erp_loyalty_points
  group by customer_id;

-- ========== RLS ==========

alter table erp_customers enable row level security;
create policy erp_customers_read on erp_customers for select to authenticated
  using (erp_has_any_branch_permission('customers.manage')
      or erp_has_any_branch_permission('sales.create'));
create policy erp_customers_write on erp_customers for all to authenticated
  using (erp_has_any_branch_permission('customers.manage'))
  with check (erp_has_any_branch_permission('customers.manage'));

alter table erp_membership_plans enable row level security;
create policy erp_plans_read on erp_membership_plans for select to authenticated using (true);
create policy erp_plans_write on erp_membership_plans for all to authenticated
  using (erp_has_any_branch_permission('settings.manage'))
  with check (erp_has_any_branch_permission('settings.manage'));

alter table erp_memberships enable row level security;
create policy erp_memberships_read on erp_memberships for select to authenticated
  using (erp_has_any_branch_permission('customers.manage')
      or erp_has_any_branch_permission('sales.create'));
revoke insert, update, delete on erp_memberships from authenticated, anon;

alter table erp_loyalty_points enable row level security;
create policy erp_points_read on erp_loyalty_points for select to authenticated
  using (erp_has_any_branch_permission('customers.manage')
      or erp_has_any_branch_permission('sales.create'));
revoke insert, update, delete on erp_loyalty_points from authenticated, anon;

alter table erp_settings enable row level security;
create policy erp_settings_read on erp_settings for select to authenticated using (true);
create policy erp_settings_write on erp_settings for update to authenticated
  using (erp_has_any_branch_permission('settings.manage'))
  with check (erp_has_any_branch_permission('settings.manage'));

commit;
