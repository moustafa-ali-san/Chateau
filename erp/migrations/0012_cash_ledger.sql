-- 0012: ربط الخزنة بالدفاتر بنافذة زمنية واضحة للوردية
-- 1) رصيد افتتاحي مرة واحدة لكل فرع عند بداية التشغيل
-- 2) الوردية بتتحدد بوقت فتح وقفل (opened_at .. closed_at) مش بترتيب القيود
-- 3) قفل الوردية بيحسب المتوقع = الافتتاحي + حركة النقدية داخل نافذة الوردية
--    الزيادة => إيرادات أخرى (4100)
--    العجز => ذمم على الكاشير (1300) اللي فتح الوردية، مش على المحل
-- يعتمد على 0001 إلى 0011
begin;

-- وقت حقيقي للقيود والورديات (مش بداية المعاملة)، عشان الترتيب الزمني يبقى دقيق
alter table erp_journal_entries alter column posted_at set default clock_timestamp();
alter table erp_shifts alter column opened_at set default clock_timestamp();

-- حساب ذمم الكاشير (عجز الخزنة)
insert into erp_accounts (code, name, account_type) values
  ('1300', 'عجز نقدية على الموظفين', 'asset')
on conflict (code) do nothing;

-- ========== رصيد افتتاحي (مرة واحدة لكل فرع) ==========
create or replace function erp_opening_balance(
  p_branch uuid,
  p_cash numeric,
  p_bank numeric,
  p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_lines jsonb := '[]'::jsonb;
begin
  if not erp_has_permission('accounting.post', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if coalesce(p_cash, 0) < 0 or coalesce(p_bank, 0) < 0 then
    raise exception 'amounts must be zero or more';
  end if;
  if coalesce(p_cash, 0) + coalesce(p_bank, 0) <= 0 then
    raise exception 'opening balance must be positive';
  end if;
  if exists (
    select 1 from erp_journal_lines l join erp_journal_entries e on e.id = l.entry_id
    where e.source_type = 'opening_balance' and l.branch_id = p_branch
  ) then
    raise exception 'opening balance already posted for this branch';
  end if;
  if coalesce(p_cash, 0) > 0 then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '1000', 'debit', p_cash, 'branch_id', p_branch));
  end if;
  if coalesce(p_bank, 0) > 0 then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_code', '1010', 'debit', p_bank, 'branch_id', p_branch));
  end if;
  v_lines := v_lines || jsonb_build_array(jsonb_build_object(
    'account_code', '3000', 'credit', coalesce(p_cash, 0) + coalesce(p_bank, 0), 'branch_id', p_branch, 'memo', p_note));
  return erp_journal_insert(current_date, coalesce(p_note, 'رصيد افتتاحي'), 'opening_balance', p_branch::text, v_lines);
end $$;

-- ========== فتح الوردية: بيسجل وقت الفتح، من غير قيد ==========
create or replace function erp_shift_open(p_branch uuid, p_opening_cash numeric default 0)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  if not erp_has_permission('sales.create', p_branch) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  insert into erp_shifts (branch_id, opened_by, opening_cash, opened_at)
  values (p_branch, auth.uid(), coalesce(p_opening_cash, 0), clock_timestamp())
  returning id into v_id;
  return v_id;
end $$;

-- ========== قفل الوردية: مقارنة الدرج بالدفاتر داخل نافذة الوردية ==========
create or replace function erp_shift_close(p_shift uuid, p_closing_cash numeric)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_s erp_shifts%rowtype;
  v_now timestamptz := clock_timestamp();
  v_movement numeric;
  v_expected numeric;
  v_diff numeric;
  v_entry uuid := null;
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
  if p_closing_cash is null or p_closing_cash < 0 then
    raise exception 'closing cash must be zero or more';
  end if;

  -- حركة النقدية داخل نافذة الوردية فقط: من وقت الفتح لحد الآن
  select coalesce(sum(l.debit - l.credit), 0) into v_movement
  from erp_journal_lines l
  join erp_journal_entries e on e.id = l.entry_id
  join erp_accounts a on a.id = l.account_id
  where a.code = '1000'
    and l.branch_id = v_s.branch_id
    and e.posted_at >= v_s.opened_at
    and e.posted_at <= v_now;

  v_expected := v_s.opening_cash + v_movement;
  v_diff := p_closing_cash - v_expected;

  if v_diff > 0 then
    v_entry := erp_journal_insert(current_date, 'فرق جرد الوردية (زيادة)', 'shift_close', p_shift::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '1000', 'debit', v_diff, 'branch_id', v_s.branch_id),
        jsonb_build_object('account_code', '4100', 'credit', v_diff, 'branch_id', v_s.branch_id)));
  elsif v_diff < 0 then
    v_entry := erp_journal_insert(current_date, 'عجز جرد الوردية (على الكاشير)', 'shift_close', p_shift::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '1300', 'debit', -v_diff, 'branch_id', v_s.branch_id,
                           'party_id', v_s.opened_by::text, 'memo', 'عجز وردية'),
        jsonb_build_object('account_code', '1000', 'credit', -v_diff, 'branch_id', v_s.branch_id)));
  end if;

  update erp_shifts
  set closed_by = auth.uid(), closed_at = v_now, closing_cash = p_closing_cash
  where id = p_shift;

  return jsonb_build_object(
    'expected_cash', v_expected,
    'closing_cash', p_closing_cash,
    'difference', v_diff,
    'difference_entry', v_entry
  );
end $$;

commit;
