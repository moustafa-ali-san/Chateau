-- 0001: الفروع والمستخدمين والأدوار والصلاحيات وسجل التدقيق
-- شغّل الملف كامل في Supabase SQL Editor (أو ضيفه في supabase/migrations)

begin;

-- ========== الجداول ==========

create table if not exists erp_branches (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  address text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists erp_profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null,
  phone text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists erp_roles (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null
);

create table if not exists erp_permissions (
  code text primary key,
  module text not null,
  description text
);

create table if not exists erp_role_permissions (
  role_id uuid not null references erp_roles(id) on delete cascade,
  permission_code text not null references erp_permissions(code) on delete cascade,
  primary key (role_id, permission_code)
);

-- branch_id = null يعني الدور على كل الفروع
create table if not exists erp_user_roles (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references erp_profiles(id) on delete cascade,
  role_id uuid not null references erp_roles(id) on delete cascade,
  branch_id uuid references erp_branches(id) on delete cascade,
  created_at timestamptz not null default now()
);

create unique index if not exists erp_user_roles_unique
  on erp_user_roles (user_id, role_id, coalesce(branch_id, '00000000-0000-0000-0000-000000000000'));

create table if not exists erp_audit_log (
  id bigint generated always as identity primary key,
  actor_id uuid references erp_profiles(id),
  branch_id uuid references erp_branches(id),
  action text not null,
  entity text not null,
  entity_id text not null,
  before_data jsonb,
  after_data jsonb,
  created_at timestamptz not null default now()
);

-- ========== الدوال ==========

create or replace function erp_has_permission(p_code text, p_branch uuid default null)
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from erp_user_roles ur
    join erp_role_permissions rp on rp.role_id = ur.role_id
    join erp_profiles pr on pr.id = ur.user_id
    where ur.user_id = auth.uid()
      and pr.is_active
      and rp.permission_code = p_code
      and (ur.branch_id is null or ur.branch_id = p_branch)
  );
$$;

-- ========== البيانات المبدئية ==========

insert into erp_permissions (code, module, description) values
  ('branches.manage',   'branches',   'إدارة الفروع'),
  ('users.manage',      'users',      'إدارة المستخدمين والأدوار'),
  ('tax.manage',        'tax',        'إدارة الضرايب وربطها بالمنتجات'),
  ('settings.manage',   'settings',   'الإعدادات العامة'),
  ('audit.view',        'audit',      'عرض سجل التدقيق'),
  ('inventory.view',    'inventory',  'عرض المخزون'),
  ('inventory.adjust',  'inventory',  'تسوية المخزون وإدارة المنتجات'),
  ('inventory.transfer','inventory',  'تحويل بين الفروع'),
  ('purchasing.manage', 'purchasing', 'أوامر الشراء والاستلام'),
  ('sales.create',      'sales',      'إنشاء الطلبات والفواتير'),
  ('sales.void',        'sales',      'إلغاء فاتورة'),
  ('customers.manage',  'crm',        'إدارة العملاء والعضويات'),
  ('accounting.view',   'accounting', 'عرض الحسابات'),
  ('accounting.post',   'accounting', 'ترحيل القيود'),
  ('reports.view',      'reports',    'عرض التقارير')
on conflict (code) do nothing;

insert into erp_roles (code, name) values
  ('owner',        'مالك المكان'),
  ('purchasing',   'المشتريات'),
  ('warehouse',    'المخازن'),
  ('waiter_sales', 'الويتر أو البياع'),
  ('accountant',   'المحاسب')
on conflict (code) do nothing;

with m(role_code, perm) as (values
  ('owner','branches.manage'), ('owner','users.manage'), ('owner','tax.manage'),
  ('owner','settings.manage'), ('owner','audit.view'), ('owner','inventory.view'),
  ('owner','inventory.adjust'), ('owner','inventory.transfer'), ('owner','purchasing.manage'),
  ('owner','sales.create'), ('owner','sales.void'), ('owner','customers.manage'),
  ('owner','accounting.view'), ('owner','accounting.post'), ('owner','reports.view'),
  ('purchasing','purchasing.manage'), ('purchasing','inventory.view'),
  ('warehouse','inventory.view'), ('warehouse','inventory.adjust'), ('warehouse','inventory.transfer'),
  ('waiter_sales','sales.create'), ('waiter_sales','customers.manage'),
  ('accountant','accounting.view'), ('accountant','accounting.post'), ('accountant','reports.view')
)
insert into erp_role_permissions (role_id, permission_code)
select r.id, m.perm
from m join erp_roles r on r.code = m.role_code
on conflict do nothing;

-- ========== RLS ==========

alter table erp_branches enable row level security;
create policy erp_branches_read on erp_branches for select to authenticated
  using (exists (
    select 1 from erp_user_roles ur
    where ur.user_id = auth.uid()
      and (ur.branch_id is null or ur.branch_id = erp_branches.id)
  ));
create policy erp_branches_write on erp_branches for all to authenticated
  using (erp_has_permission('branches.manage'))
  with check (erp_has_permission('branches.manage'));

alter table erp_profiles enable row level security;
create policy erp_profiles_read on erp_profiles for select to authenticated
  using (id = auth.uid() or erp_has_permission('users.manage'));
create policy erp_profiles_write on erp_profiles for all to authenticated
  using (erp_has_permission('users.manage'))
  with check (erp_has_permission('users.manage'));

alter table erp_user_roles enable row level security;
create policy erp_user_roles_read on erp_user_roles for select to authenticated
  using (user_id = auth.uid() or erp_has_permission('users.manage'));
create policy erp_user_roles_write on erp_user_roles for all to authenticated
  using (erp_has_permission('users.manage'))
  with check (erp_has_permission('users.manage'));

-- الأدوار والصلاحيات: قراءة للكل، والتعديل بالـmigrations بس
alter table erp_roles enable row level security;
create policy erp_roles_read on erp_roles for select to authenticated using (true);

alter table erp_permissions enable row level security;
create policy erp_permissions_read on erp_permissions for select to authenticated using (true);

alter table erp_role_permissions enable row level security;
create policy erp_role_permissions_read on erp_role_permissions for select to authenticated using (true);

-- سجل التدقيق: append-only
alter table erp_audit_log enable row level security;
create policy erp_audit_read on erp_audit_log for select to authenticated
  using (erp_has_permission('audit.view'));
create policy erp_audit_insert on erp_audit_log for insert to authenticated
  with check (actor_id = auth.uid());
revoke update, delete on erp_audit_log from authenticated, anon;

commit;

-- ========== أول مالك (تشغيل مرة واحدة بعد إنشاء حسابه في Supabase Auth) ==========
-- استبدل <USER_ID> بالـuuid من auth.users، واسم المالك، وأضف الفرع الأول:
--
-- insert into erp_profiles (id, full_name) values ('<USER_ID>', 'اسم المالك');
-- insert into erp_branches (code, name) values ('MAIN', 'الفرع الرئيسي');
-- insert into erp_user_roles (user_id, role_id)
--   select '<USER_ID>', id from erp_roles where code = 'owner';
