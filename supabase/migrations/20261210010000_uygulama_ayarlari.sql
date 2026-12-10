-- Uygulama geneli ayarlar (sınav tarihleri vb.) + haftalık plan / deneme öz-analizi sütunları
create table if not exists public.app_settings (
  key        text primary key,
  value      jsonb not null default '{}'::jsonb,
  updated_by text,
  updated_at timestamptz not null default now()
);
alter table public.app_settings enable row level security;
create policy app_settings_select on public.app_settings for select to authenticated using (true);
create policy app_settings_insert on public.app_settings for insert to authenticated with check (public.is_teacher());
create policy app_settings_update on public.app_settings for update to authenticated using (public.is_teacher()) with check (public.is_teacher());
revoke all on table public.app_settings from anon, public;
grant select, insert, update on table public.app_settings to authenticated;
grant all on table public.app_settings to service_role;

alter table public.student_coaching
  add column if not exists weekly_plan      jsonb,
  add column if not exists exam_reflections jsonb;
notify pgrst, 'reload schema';
