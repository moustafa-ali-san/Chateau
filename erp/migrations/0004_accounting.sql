-- 0004: المحاسبة (دليل الحسابات، القيود المزدوجة، الترحيل، العكس)
-- يعتمد على 0001 و0003

begin;

-- ========== دليل الحسابات ==========

create table if not exists erp_accounts (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  account_type text not null check (account_type in ('asset', 'liability', 'equity', 'revenue', 'expense')),
  is_active boolean not null default true
);

insert into erp_accounts (code, name, account_type) values
  ('1000', 'الخزنة', 'asset'),
  ('1010', 'البنك', 'asset'),
  ('1100', 'المخزون', 'asset'),
  ('2000', 'الموردون', 'liability'),
  ('2100', 'ضرايب مستحقة', 'liability'),
  ('3000', 'رأس المال', 'equity'),
  ('4000', 'إيرادات المبيعات', 'revenue'),
  ('5000', 'تكلفة البضاعة المباعة', 'expense'),
  ('6000', 'مصروفات عامة', 'expense')
on conflict (code) do nothing;

-- ========== القيود ==========

create table if not exists erp_journal_entries (
  id uuid primary key default gen_random_uuid(),
  entry_date date not null default current_date,
  description text not null,
  source_type text not null,          -- sale, goods_receipt, supplier_payment, manual, reversal
  source_id text,
  reversal_of uuid references erp_journal_entries(id),
  posted_by uuid references erp_profiles(id),
  posted_at timestamptz not null default now()
);

create table if not exists erp_journal_lines (
  id bigint generated always as identity primary key,
  entry_id uuid not null references erp_journal_entries(id),
  account_id uuid not null references erp_accounts(id),
  branch_id uuid references erp_branches(id),
  party_id text,                      -- مثلاً id المورد (للتقارير)
  debit numeric(14,2) not null default 0 check (debit >= 0),
  credit numeric(14,2) not null default 0 check (credit >= 0),
  memo text,
  check ((debit = 0) <> (credit = 0))  -- سطر واحد بس: مدين أو دائن
);

create index if not exists erp_journal_lines_entry on erp_journal_lines (entry_id);
create index if not exists erp_journal_lines_party on erp_journal_lines (party_id, account_id);

-- القيد لازم يكون متوازن (مجموع المدين = مجموع الدائن) وقت الـcommit
create or replace function erp_check_entry_balanced()
returns trigger language plpgsql as $$
declare
  v_entry uuid;
  v_diff numeric;
begin
  v_entry := coalesce(new.entry_id, old.entry_id);
  select coalesce(sum(debit), 0) - coalesce(sum(credit), 0) into v_diff
  from erp_journal_lines where entry_id = v_entry;
  if v_diff <> 0 then
    raise exception 'journal entry % is not balanced (diff %)', v_entry, v_diff;
  end if;
  return null;
end $$;

drop trigger if exists erp_journal_balanced on erp_journal_lines;
create constraint trigger erp_journal_balanced
  after insert on erp_journal_lines
  deferrable initially deferred
  for each row execute function erp_check_entry_balanced();

-- ========== الدوال ==========

-- إدخال قيد (داخلي: بيتنادى من دوال تانية، مش متاح للعميل مباشرة)
-- p_lines = [{"account_code": "1100", "debit": 100, "credit": 0, "branch_id": "...", "party_id": "...", "memo": "..."}]
create or replace function erp_journal_insert(
  p_date date,
  p_description text,
  p_source_type text,
  p_source_id text,
  p_lines jsonb
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_entry uuid;
  v_account uuid;
  v_l jsonb;
begin
  insert into erp_journal_entries (entry_date, description, source_type, source_id, posted_by)
  values (p_date, p_description, p_source_type, p_source_id, auth.uid())
  returning id into v_entry;

  for v_l in select value from jsonb_array_elements(p_lines) as x(value) loop
    select id into v_account from erp_accounts
    where code = v_l->>'account_code' and is_active;
    if v_account is null then
      raise exception 'account % not found', v_l->>'account_code';
    end if;

    insert into erp_journal_lines (entry_id, account_id, branch_id, party_id, debit, credit, memo)
    values (
      v_entry,
      v_account,
      nullif(v_l->>'branch_id', '')::uuid,
      nullif(v_l->>'party_id', ''),
      coalesce((v_l->>'debit')::numeric, 0),
      coalesce((v_l->>'credit')::numeric, 0),
      v_l->>'memo'
    );
  end loop;

  return v_entry;
end $$;

revoke execute on function erp_journal_insert(date, text, text, text, jsonb)
  from public, anon, authenticated;

-- العكس (داخلي): قيد جديد بعكس المدين والدائن، ومش بيتعدل القيد الأصلي
create or replace function erp_reverse_journal_internal(p_entry uuid, p_reason text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_new uuid;
begin
  if not exists (select 1 from erp_journal_entries where id = p_entry) then
    raise exception 'entry not found';
  end if;
  if exists (select 1 from erp_journal_entries where reversal_of = p_entry) then
    raise exception 'entry already reversed';
  end if;

  insert into erp_journal_entries (entry_date, description, source_type, source_id, reversal_of, posted_by)
  values (current_date, 'عكس: ' || coalesce(p_reason, ''), 'reversal', p_entry::text, p_entry, auth.uid())
  returning id into v_new;

  insert into erp_journal_lines (entry_id, account_id, branch_id, party_id, debit, credit, memo)
  select v_new, account_id, branch_id, party_id, credit, debit, 'عكس'
  from erp_journal_lines where entry_id = p_entry;

  return v_new;
end $$;

revoke execute on function erp_reverse_journal_internal(uuid, text)
  from public, anon, authenticated;

-- عكس قيد من المستخدم (محتاج accounting.post)
create or replace function erp_reverse_journal(p_entry uuid, p_reason text)
returns uuid
language plpgsql security definer set search_path = public as $$
begin
  if not erp_has_any_branch_permission('accounting.post') then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  return erp_reverse_journal_internal(p_entry, p_reason);
end $$;

-- قيد يدوي من المستخدم (مصروفات عامة وغيرها)
create or replace function erp_post_journal(
  p_date date,
  p_description text,
  p_lines jsonb
) returns uuid
language plpgsql security definer set search_path = public as $$
begin
  if not erp_has_any_branch_permission('accounting.post') then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  return erp_journal_insert(p_date, p_description, 'manual', null, p_lines);
end $$;

-- ========== RLS ==========

alter table erp_accounts enable row level security;
create policy erp_accounts_read on erp_accounts for select to authenticated using (true);

alter table erp_journal_entries enable row level security;
create policy erp_entries_read on erp_journal_entries for select to authenticated
  using (erp_has_any_branch_permission('accounting.view'));

alter table erp_journal_lines enable row level security;
create policy erp_lines_read on erp_journal_lines for select to authenticated
  using (erp_has_any_branch_permission('accounting.view'));

-- القيود بتتكتب بالدوال بس، ومفيش تعديل أو حذف أبداً
revoke insert, update, delete on erp_journal_entries, erp_journal_lines from authenticated, anon;

commit;
