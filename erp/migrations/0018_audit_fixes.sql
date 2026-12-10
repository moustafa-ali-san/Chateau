-- 0018: إصلاحات من مراجعة الأوديت (ملف مراجعة: erp/audit-2026-12.md)
-- يعتمد على 0001 إلى 0017
-- ملحوظة: البنود اللي محتاجة قرار أو الدوال الكبيرة اللي مش متراجعة كاملة مش متضمنة هنا (انظر ملف المراجعة).
begin;

-- ========== H3: الحضور والانصراف بالوقت الحقيقي للسيرفر ==========
-- أي حد يسجّل حضور نفسه أو غيره بيتسجل بوقت السيرفر. بس المدير (payroll.manage) يقدر يدخل وقت يدوي.

create or replace function erp_attendance_check_in(p_employee uuid, p_at timestamptz default now())
returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  e erp_employees%rowtype;
  v_rules jsonb := erp_rules();
  v_at timestamptz;
  v_local timestamp;
  v_late int;
  v_id uuid;
begin
  select * into e from erp_employees where id = p_employee and is_active;
  if not found then
    raise exception 'employee not found or inactive';
  end if;
  if not erp_has_permission('attendance.record', e.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  -- الوقت اليدوي للمدير بس
  v_at := case when erp_has_permission('payroll.manage', e.branch_id) then p_at else now() end;
  v_local := v_at at time zone 'Africa/Cairo';

  if exists (select 1 from erp_attendance where employee_id = p_employee and work_date = v_local::date) then
    raise exception 'already checked in for this date';
  end if;

  v_late := greatest(0, floor(extract(epoch from (v_local::time - (v_rules->>'work_start')::time)) / 60)::int
                        - (v_rules->>'grace_minutes')::int);
  insert into erp_attendance (employee_id, branch_id, work_date, check_in, minutes_late)
  values (p_employee, e.branch_id, v_local::date, v_at, v_late)
  returning id into v_id;
  return v_id;
end $$;

-- M4: الانصراف بيقفل آخر حضور مفتوح، حتى لو بعد نص الليل
create or replace function erp_attendance_check_out(p_employee uuid, p_at timestamptz default now())
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  a erp_attendance%rowtype;
  v_rules jsonb := erp_rules();
  v_work_min int := ((v_rules->>'work_hours')::numeric * 60)::int;
  v_worked int;
  v_at timestamptz;
begin
  select * into a from erp_attendance
  where employee_id = p_employee and check_out is null
  order by check_in desc limit 1
  for update;
  if not found then
    raise exception 'no open check-in for this employee';
  end if;
  if not erp_has_permission('attendance.record', a.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  v_at := case when erp_has_permission('payroll.manage', a.branch_id) then p_at else now() end;
  if v_at <= a.check_in then
    raise exception 'check-out must be after check-in';
  end if;

  v_worked := floor(extract(epoch from (v_at - a.check_in)) / 60)::int;
  update erp_attendance
  set check_out = v_at, overtime_minutes = greatest(0, v_worked - v_work_min)
  where id = a.id;
end $$;

-- ========== M5: قفل الطلب عشان ما يتضافش سطر بعد الإقفال ==========
create or replace function erp_order_add_line(p_order uuid, p_product uuid, p_qty numeric, p_note text default null)
returns bigint
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  o erp_table_orders%rowtype;
  v_id bigint;
begin
  select * into o from erp_table_orders where id = p_order for update;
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

create or replace function erp_order_send(p_order uuid)
returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  o erp_table_orders%rowtype;
  v_count int;
begin
  select * into o from erp_table_orders where id = p_order for update;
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

-- ========== H1: إلغاء الطلب عشان الطاولة ما تفضلش مقفولة ==========
-- لو فيه أصناف اتبعتت للمطبخ، لازم صلاحية الإلغاء (sales.void).
create or replace function erp_order_cancel(p_order uuid, p_reason text)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  o erp_table_orders%rowtype;
  v_sent boolean;
begin
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'reason required';
  end if;

  select * into o from erp_table_orders where id = p_order for update;
  if not found or o.status <> 'open' then
    raise exception 'order not found or not open';
  end if;

  select exists (select 1 from erp_table_order_lines where order_id = p_order and status in ('sent', 'served'))
  into v_sent;

  if v_sent then
    if not erp_has_permission('sales.void', o.branch_id) then
      raise exception 'order has items sent to kitchen: manager permission required' using errcode = '42501';
    end if;
  else
    if not erp_has_permission('orders.manage', o.branch_id) then
      raise exception 'not allowed' using errcode = '42501';
    end if;
  end if;

  update erp_table_order_lines
  set status = 'voided', voided_by = auth.uid(), voided_at = now(), void_reason = trim(p_reason)
  where order_id = p_order and status <> 'voided';

  update erp_table_orders set status = 'cancelled', closed_at = now() where id = p_order;

  insert into erp_audit_log (actor_id, action, entity, entity_id, before_data, after_data)
  values (auth.uid(), 'table_order_cancelled', 'erp_table_orders', p_order::text, null,
          jsonb_build_object('reason', trim(p_reason), 'had_sent_items', v_sent));
end $$;

-- ========== L4: نقاط الولاء 1 لكل 5 جنيه (الافتراضي بقى 5 كمان) ==========
create or replace function erp_loyalty_earn(p_customer uuid, p_amount numeric, p_sale uuid)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_per numeric;
  v_points int;
begin
  select (value->>'amount_per_point')::numeric into v_per
  from erp_settings where key = 'loyalty.earn';

  v_per := coalesce(nullif(v_per, 0), 5);
  v_points := floor(p_amount / v_per);

  if v_points > 0 then
    insert into erp_loyalty_points (customer_id, points, reason, ref_id)
    values (p_customer, v_points, 'sale', p_sale::text);
  end if;
end $$;

revoke execute on function erp_loyalty_earn(uuid, numeric, uuid) from public, anon, authenticated;

commit;
