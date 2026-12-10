-- 0010: امتداد الـCRM (ملف العميل، إيجاد أو إنشاء العميل بسرعة من الكاشير، ملخص العميل، أعياد الميلاد، العضويات النشطة)
-- يعتمد على 0001 إلى 0009

begin;

-- ========== حقول إضافية للعميل ==========

alter table erp_customers
  add column if not exists birth_date date,
  add column if not exists tags text[] not null default '{}';

-- ========== إيجاد أو إنشاء عميل (من الكاشير بسرعة) ==========
-- لو الموبايل موجود بيرجّع نفس العميل، ولو مش موجود بينشئه

create or replace function erp_customer_find_or_create(
  p_full_name text,
  p_phone text
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  if not (erp_has_any_branch_permission('sales.create') or erp_has_any_branch_permission('customers.manage')) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  if p_phone is not null and length(trim(p_phone)) > 0 then
    select id into v_id from erp_customers where phone = trim(p_phone);
    if v_id is not null then
      return v_id;
    end if;
  end if;

  if p_full_name is null or length(trim(p_full_name)) = 0 then
    raise exception 'customer name required';
  end if;

  insert into erp_customers (full_name, phone, created_by)
  values (trim(p_full_name), nullif(trim(coalesce(p_phone, '')), ''), auth.uid())
  returning id into v_id;

  return v_id;
end $$;

-- ========== ملخص العميل (360) ==========

create or replace view erp_customer_summary with (security_invoker = true) as
  select
    c.id as customer_id,
    c.full_name,
    c.phone,
    c.tags,
    c.birth_date,
    coalesce(p.points, 0) as points_balance,
    coalesce(s.visits, 0) as visits,
    coalesce(s.total_spent, 0) as total_spent,
    s.last_visit,
    m.ends_on as membership_ends_on
  from erp_customers c
  left join erp_customer_points_balance p on p.customer_id = c.id
  left join (
    select customer_id,
           count(*) as visits,
           sum(total) as total_spent,
           max(created_at) as last_visit
    from erp_sales
    where status = 'paid' and customer_id is not null
    group by customer_id
  ) s on s.customer_id = c.id
  left join lateral (
    select mm.ends_on
    from erp_memberships mm
    where mm.customer_id = c.id
      and mm.status = 'active'
      and mm.ends_on >= current_date
    order by mm.ends_on desc
    limit 1
  ) m on true
  where c.is_active;

-- أعياد ميلاد الشهر الحالي (للعروض والتواصل)
create or replace view erp_birthdays_this_month with (security_invoker = true) as
  select id as customer_id, full_name, phone, birth_date
  from erp_customers
  where is_active
    and birth_date is not null
    and extract(month from birth_date) = extract(month from current_date);

-- العضويات النشطة حالياً
create or replace view erp_active_memberships with (security_invoker = true) as
  select
    m.id as membership_id,
    m.customer_id,
    c.full_name,
    p.name as plan_name,
    m.starts_on,
    m.ends_on
  from erp_memberships m
  join erp_customers c on c.id = m.customer_id
  join erp_membership_plans p on p.id = m.plan_id
  where m.status = 'active'
    and m.ends_on >= current_date;

commit;
