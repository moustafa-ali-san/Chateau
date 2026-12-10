-- 0008: التقارير (views فقط، كلها security_invoker عشان RLS يتطبق على البيانات الأصلية)
-- يعتمد على 0001 إلى 0007

begin;

-- ميزان المراجعة
create or replace view erp_trial_balance with (security_invoker = true) as
  select
    a.code,
    a.name,
    a.account_type,
    coalesce(sum(l.debit), 0) as debit,
    coalesce(sum(l.credit), 0) as credit,
    coalesce(sum(l.debit), 0) - coalesce(sum(l.credit), 0) as balance
  from erp_accounts a
  left join erp_journal_lines l on l.account_id = a.id
  group by a.id, a.code, a.name, a.account_type
  order by a.code;

-- المبيعات اليومية لكل فرع (بتوقيت القاهرة)
create or replace view erp_daily_sales with (security_invoker = true) as
  select
    branch_id,
    (created_at at time zone 'Africa/Cairo')::date as sale_date,
    count(*) as invoices,
    sum(subtotal) as subtotal,
    sum(tax_total) as tax_total,
    sum(total) as total
  from erp_sales
  where status = 'paid'
  group by branch_id, (created_at at time zone 'Africa/Cairo')::date;

-- قيمة المخزون لكل منتج في كل موقع (بمتوسط التكلفة)
create or replace view erp_inventory_valuation with (security_invoker = true) as
  select
    b.branch_id,
    b.location_id,
    b.product_id,
    p.name as product_name,
    sum(b.qty) as qty,
    p.avg_cost,
    sum(b.qty) * p.avg_cost as value
  from erp_stock_balances b
  join erp_products p on p.id = b.product_id
  group by b.branch_id, b.location_id, b.product_id, p.name, p.avg_cost;

-- دفعات قربت تنتهي (خلال 30 يوم) ولسه فيها رصيد
create or replace view erp_expiring_lots with (security_invoker = true) as
  select
    b.branch_id,
    b.location_id,
    p.name as product_name,
    l.lot_code,
    l.expires_on,
    b.qty
  from erp_stock_balances b
  join erp_lots l on l.id = b.lot_id
  join erp_products p on p.id = b.product_id
  where l.expires_on is not null
    and l.expires_on <= current_date + 30
    and b.qty > 0;

-- آخر قراءة لكل humidor ومدى قربها من المستهدف (فرق أكبر من 5 نقط = خارج النطاق)
create or replace view erp_humidor_status with (security_invoker = true) as
  select distinct on (r.location_id)
    l.branch_id,
    r.location_id,
    l.name as humidor_name,
    r.humidity,
    r.temperature,
    l.target_humidity,
    r.recorded_at,
    (l.target_humidity is not null and abs(r.humidity - l.target_humidity) > 5) as out_of_range
  from erp_humidor_readings r
  join erp_locations l on l.id = r.location_id
  order by r.location_id, r.recorded_at desc;

-- رصيد المورد (المستحق علينا)
create or replace view erp_supplier_balances with (security_invoker = true) as
  select
    s.id as supplier_id,
    s.name as supplier_name,
    coalesce(sum(l.credit - l.debit), 0) as balance
  from erp_suppliers s
  left join erp_journal_lines l
    on l.party_id = s.id::text
   and l.account_id = (select id from erp_accounts where code = '2000')
  group by s.id, s.name;

commit;
