-- 0013: حالات العجز + إشعارات للمدير + قرار المدير (تحصيل نقدي / خصم من المرتب / إعدام)
-- يعتمد على 0001 إلى 0012
begin;

insert into erp_permissions (code, module, description) values
  ('shortage.resolve', 'accounting', 'البت في عجز وزيادة الخزنة وتحصيله')
on conflict (code) do nothing;
insert into erp_role_permissions (role_id, permission_code)
select r.id, 'shortage.resolve' from erp_roles r where r.code = 'owner'
on conflict do nothing;

-- ========== الإشعارات ==========
create table if not exists erp_notifications (
  id bigint generated always as identity primary key,
  recipient_user_id uuid not null references erp_profiles(id),
  kind text not null,
  title text not null,
  body text,
  ref_type text,
  ref_id text,
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists erp_notifications_recipient
  on erp_notifications (recipient_user_id, read_at);

alter table erp_notifications enable row level security;
create policy erp_notifications_own on erp_notifications for select to authenticated
  using (recipient_user_id = auth.uid());
revoke insert, update, delete on erp_notifications from authenticated, anon;

-- إشعار لكل اللي عندهم صلاحية معينة في الفرع (أو في كل الفروع)
create or replace function erp_notify_permission(
  p_perm text, p_branch uuid, p_kind text, p_title text, p_body text, p_ref_type text, p_ref_id text
) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into erp_notifications (recipient_user_id, kind, title, body, ref_type, ref_id)
  select distinct ur.user_id, p_kind, p_title, p_body, p_ref_type, p_ref_id
  from erp_user_roles ur
  join erp_role_permissions rp on rp.role_id = ur.role_id
  where rp.permission_code = p_perm
    and (ur.branch_id is null or ur.branch_id = p_branch);
end $$;
revoke execute on function erp_notify_permission(text, uuid, text, text, text, text, text)
  from public, anon, authenticated;

create or replace function erp_notification_mark_read(p_id bigint)
returns void
language plpgsql security definer set search_path = public as $$
begin
  update erp_notifications set read_at = now()
  where id = p_id and recipient_user_id = auth.uid();
end $$;

-- ========== حالات العجز ==========
create table if not exists erp_shortage_cases (
  id uuid primary key default gen_random_uuid(),
  shift_id uuid not null unique references erp_shifts(id),
  branch_id uuid not null references erp_branches(id),
  cashier_id uuid not null references erp_profiles(id),
  amount numeric(14,2) not null check (amount > 0),
  status text not null default 'pending'
    check (status in ('pending', 'collected', 'payroll_deduction', 'waived')),
  journal_entry_id uuid,
  resolution_entry_id uuid,
  resolved_by uuid references erp_profiles(id),
  resolved_at timestamptz,
  resolution_note text,
  created_at timestamptz not null default now()
);

alter table erp_shortage_cases enable row level security;
create policy erp_shortage_read on erp_shortage_cases for select to authenticated
  using (erp_has_permission('shortage.resolve', branch_id)
      or erp_has_permission('accounting.view', branch_id));
revoke insert, update, delete on erp_shortage_cases from authenticated, anon;

-- ========== قفل الوردية: يسجّل العجز ويبعت إشعار للمدير ==========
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
  v_case uuid := null;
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

    insert into erp_shortage_cases (shift_id, branch_id, cashier_id, amount, journal_entry_id)
    values (p_shift, v_s.branch_id, v_s.opened_by, -v_diff, v_entry)
    returning id into v_case;

    perform erp_notify_permission('shortage.resolve', v_s.branch_id, 'shortage',
      'عجز في الخزنة',
      'عجز ' || (-v_diff)::text || ' ج.م في الوردية، محتاج قرارك (تحصيل من الكاشير، خصم من المرتب، أو إعدام)',
      'shortage_case', v_case::text);
  end if;

  update erp_shifts
  set closed_by = auth.uid(), closed_at = v_now, closing_cash = p_closing_cash
  where id = p_shift;

  return jsonb_build_object(
    'expected_cash', v_expected,
    'closing_cash', p_closing_cash,
    'difference', v_diff,
    'difference_entry', v_entry,
    'shortage_case_id', v_case
  );
end $$;

-- ========== قرار المدير على العجز ==========
-- collect_cash: الكاشير بيدفع نقدي ← الخزنة تزيد، والذمة تتقفل
-- payroll_deduction: هيتخصم من المرتب، والذمة تفضل مفتوحة لحد ما الرواتب تتقفل
-- waive: إعدام على مصروفات متنوعة (6600)
create or replace function erp_shortage_resolve(p_case uuid, p_action text, p_note text default null)
returns text
language plpgsql security definer set search_path = public as $$
declare
  c erp_shortage_cases%rowtype;
  v_entry uuid := null;
  v_status text;
begin
  select * into c from erp_shortage_cases where id = p_case for update;
  if not found then
    raise exception 'case not found';
  end if;
  if not erp_has_permission('shortage.resolve', c.branch_id) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if c.status <> 'pending' then
    raise exception 'case already %', c.status;
  end if;

  if p_action = 'collect_cash' then
    v_entry := erp_journal_insert(current_date, 'تحصيل عجز من الكاشير', 'shortage_collect', p_case::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '1000', 'debit', c.amount, 'branch_id', c.branch_id),
        jsonb_build_object('account_code', '1300', 'credit', c.amount, 'branch_id', c.branch_id,
                           'party_id', c.cashier_id::text)));
    v_status := 'collected';
  elsif p_action = 'waive' then
    v_entry := erp_journal_insert(current_date, 'إعدام عجز وردية', 'shortage_waive', p_case::text,
      jsonb_build_array(
        jsonb_build_object('account_code', '6600', 'debit', c.amount, 'branch_id', c.branch_id),
        jsonb_build_object('account_code', '1300', 'credit', c.amount, 'branch_id', c.branch_id,
                           'party_id', c.cashier_id::text)));
    v_status := 'waived';
  elsif p_action = 'payroll_deduction' then
    v_status := 'payroll_deduction';
  else
    raise exception 'invalid action %', p_action;
  end if;

  update erp_shortage_cases
  set status = v_status, resolved_by = auth.uid(), resolved_at = clock_timestamp(),
      resolution_note = p_note, resolution_entry_id = v_entry
  where id = p_case;

  update erp_notifications set read_at = now()
  where ref_type = 'shortage_case' and ref_id = p_case::text and read_at is null;

  insert into erp_audit_log (actor_id, action, entity, entity_id, after_data)
  values (auth.uid(), 'shortage_resolved', 'erp_shortage_cases', p_case::text,
          jsonb_build_object('action', p_action, 'amount', c.amount, 'status', v_status));

  return v_status;
end $$;

commit;
