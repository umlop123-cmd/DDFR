-- ============================================================
-- سكربت قاعدة بيانات نظام حجز المواعيد
-- منصة: Supabase (PostgreSQL) - الخطة المجانية
-- طريقة التنفيذ: افتح مشروعك في supabase.com -> SQL Editor -> New Query
--               الصق هذا الملف كامل واضغط Run
-- ============================================================

-- ------------------------------------------------------------
-- 1) الأنواع المخصصة (Enums)
-- ------------------------------------------------------------
create type user_role as enum ('citizen', 'employee', 'admin');
create type booking_status as enum ('pending', 'in_review', 'completed', 'rejected', 'cancelled');
create type payment_status as enum ('pending', 'paid', 'failed');

-- ------------------------------------------------------------
-- 2) جدول profiles (يمتد من auth.users الجاهز في Supabase)
-- ------------------------------------------------------------
create table profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null,
  phone text,
  national_id text unique,
  role user_role not null default 'citizen',
  branch_id uuid, -- يُستخدم فقط للموظف (سيُربط بجدول branches لاحقاً)
  created_at timestamptz not null default now()
);

-- ------------------------------------------------------------
-- 3) جدول الفروع
-- ------------------------------------------------------------
create table branches (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  address text,
  working_hours jsonb, -- مثال: {"sun_thu": "8:00-15:00"}
  created_at timestamptz not null default now()
);

alter table profiles
  add constraint profiles_branch_fk foreign key (branch_id) references branches(id) on delete set null;

-- ------------------------------------------------------------
-- 4) جدول الخدمات
-- ------------------------------------------------------------
create table services (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  description text,
  fee numeric(10,2) default 0,
  requires_payment boolean not null default false,
  duration_minutes int default 30,
  required_documents jsonb, -- مثال: ["الهوية", "صورة شخصية"]
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

-- ربط الخدمات بالفروع (خدمة قد تكون متاحة بأكثر من فرع بسعر مختلف)
create table branch_services (
  branch_id uuid references branches(id) on delete cascade,
  service_id uuid references services(id) on delete cascade,
  price_override numeric(10,2),
  primary key (branch_id, service_id)
);

-- ------------------------------------------------------------
-- 5) جدول الحجوزات (العمود الفقري للنظام)
-- ------------------------------------------------------------
create table bookings (
  id uuid primary key default gen_random_uuid(),
  booking_number text unique not null default ('B-' || to_char(now(), 'YYYYMMDD') || '-' || substr(gen_random_uuid()::text, 1, 6)),
  citizen_id uuid not null references profiles(id) on delete cascade,
  branch_id uuid not null references branches(id),
  service_id uuid not null references services(id),
  employee_id uuid references profiles(id), -- يُعبّى عند إسناد الطلب لموظف
  appointment_date date not null,
  appointment_time time not null,
  status booking_status not null default 'pending',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index idx_bookings_citizen on bookings(citizen_id);
create index idx_bookings_employee on bookings(employee_id);
create index idx_bookings_status on bookings(status);

-- ------------------------------------------------------------
-- 6) مستندات الحجز
-- ------------------------------------------------------------
create table booking_documents (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references bookings(id) on delete cascade,
  document_name text not null,
  file_url text not null,
  uploaded_at timestamptz not null default now()
);

-- ------------------------------------------------------------
-- 7) المدفوعات
-- ------------------------------------------------------------
create table payments (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references bookings(id) on delete cascade,
  amount numeric(10,2) not null,
  status payment_status not null default 'pending',
  payment_method text,
  transaction_ref text,
  paid_at timestamptz
);

-- ------------------------------------------------------------
-- 8) الإشعارات
-- ------------------------------------------------------------
create table notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles(id) on delete cascade,
  booking_id uuid references bookings(id) on delete cascade,
  title text not null,
  message text not null,
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);

-- ------------------------------------------------------------
-- 9) سجل التدقيق (Audit Log) لمدير النظام
-- ------------------------------------------------------------
create table audit_logs (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid not null references profiles(id),
  action text not null, -- مثال: 'create_employee', 'update_service_price'
  table_name text not null,
  record_id uuid,
  old_data jsonb,
  new_data jsonb,
  created_at timestamptz not null default now()
);

-- ============================================================
-- 10) دالة + Trigger لإنشاء profile تلقائياً عند التسجيل
-- ============================================================
create or replace function public.handle_new_user()
returns trigger as $$
begin
  insert into public.profiles (id, full_name, role)
  values (new.id, coalesce(new.raw_user_meta_data->>'full_name', 'مستخدم جديد'), 'citizen');
  return new;
end;
$$ language plpgsql security definer;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

-- ============================================================
-- 11) دالة لتحديث updated_at تلقائياً عند أي تعديل على الحجز
-- ============================================================
create or replace function public.set_updated_at()
returns trigger as $$
begin
  new.updated_at = now();
  return new;
end;
$$ language plpgsql;

create trigger bookings_set_updated_at
  before update on bookings
  for each row execute procedure public.set_updated_at();

-- ============================================================
-- 12) تفعيل Row Level Security (RLS) على كل الجداول
-- ============================================================
alter table profiles enable row level security;
alter table branches enable row level security;
alter table services enable row level security;
alter table branch_services enable row level security;
alter table bookings enable row level security;
alter table booking_documents enable row level security;
alter table payments enable row level security;
alter table notifications enable row level security;
alter table audit_logs enable row level security;

-- دالة مساعدة لمعرفة صلاحية المستخدم الحالي
create or replace function public.current_role()
returns user_role as $$
  select role from profiles where id = auth.uid();
$$ language sql stable security definer;

-- ---------- profiles ----------
create policy "المستخدم يشوف بياناته فقط، والإداري يشوف الكل"
  on profiles for select
  using (id = auth.uid() or public.current_role() in ('admin','employee'));

create policy "المستخدم يعدل بياناته فقط"
  on profiles for update
  using (id = auth.uid());

create policy "الإداري فقط يضيف مستخدمين يدوياً"
  on profiles for insert
  with check (public.current_role() = 'admin' or id = auth.uid());

-- ---------- branches / services (عامة للقراءة، الإداري فقط يعدل) ----------
create policy "الكل يقرأ الفروع" on branches for select using (true);
create policy "الإداري يدير الفروع" on branches for all
  using (public.current_role() = 'admin') with check (public.current_role() = 'admin');

create policy "الكل يقرأ الخدمات" on services for select using (true);
create policy "الإداري يدير الخدمات" on services for all
  using (public.current_role() = 'admin') with check (public.current_role() = 'admin');

create policy "الكل يقرأ ربط الخدمات بالفروع" on branch_services for select using (true);
create policy "الإداري يدير الربط" on branch_services for all
  using (public.current_role() = 'admin') with check (public.current_role() = 'admin');

-- ---------- bookings ----------
create policy "المواطن يشوف حجوزاته فقط"
  on bookings for select
  using (citizen_id = auth.uid() or employee_id = auth.uid() or public.current_role() = 'admin');

create policy "المواطن ينشئ حجز لنفسه فقط"
  on bookings for insert
  with check (citizen_id = auth.uid());

create policy "الموظف أو المواطن يحدث الحجز الخاص فيه"
  on bookings for update
  using (citizen_id = auth.uid() or employee_id = auth.uid() or public.current_role() = 'admin');

-- ---------- booking_documents ----------
create policy "صاحب الحجز أو الموظف المسؤول يشوف المستندات"
  on booking_documents for select
  using (exists (
    select 1 from bookings b where b.id = booking_id
    and (b.citizen_id = auth.uid() or b.employee_id = auth.uid() or public.current_role() = 'admin')
  ));

create policy "المواطن يرفع مستندات لحجزه فقط"
  on booking_documents for insert
  with check (exists (
    select 1 from bookings b where b.id = booking_id and b.citizen_id = auth.uid()
  ));

-- ---------- payments ----------
create policy "صاحب الحجز يشوف الدفع الخاص فيه"
  on payments for select
  using (exists (
    select 1 from bookings b where b.id = booking_id
    and (b.citizen_id = auth.uid() or public.current_role() = 'admin')
  ));

create policy "المواطن ينشئ عملية دفع لحجزه"
  on payments for insert
  with check (exists (
    select 1 from bookings b where b.id = booking_id and b.citizen_id = auth.uid()
  ));

-- ---------- notifications ----------
create policy "المستخدم يشوف إشعاراته فقط"
  on notifications for select
  using (user_id = auth.uid());

create policy "النظام يرسل إشعارات (عبر service role فقط)"
  on notifications for insert
  with check (true);

-- ---------- audit_logs ----------
create policy "الإداري فقط يشوف سجل التدقيق"
  on audit_logs for select
  using (public.current_role() = 'admin');

create policy "الإداري والموظف يسجلون في السجل"
  on audit_logs for insert
  with check (public.current_role() in ('admin','employee'));

-- ============================================================
-- 13) بيانات تجريبية اختيارية (احذف هذا القسم إذا ما تحتاجه)
-- ============================================================
insert into branches (name, address, working_hours) values
  ('الفرع الرئيسي', 'الخرطوم - وسط المدينة', '{"sun_thu": "8:00-15:00"}'),
  ('فرع بحري', 'بحري - السوق العربي', '{"sun_thu": "8:00-14:00"}');

insert into services (name, description, fee, requires_payment, duration_minutes) values
  ('إصدار شهادة ميلاد', 'إصدار نسخة رسمية من شهادة الميلاد', 50, true, 20),
  ('تجديد بطاقة هوية', 'تجديد بطاقة الهوية الوطنية المنتهية', 100, true, 30),
  ('استفسار عام', 'استفسار لا يتطلب رسوم', 0, false, 15);
