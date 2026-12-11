-- Sınav tarihleri / deneme sayaçları ve öğrenci ekleme yalnızca Süper Admin
alter policy app_settings_insert on public.app_settings with check (public.is_super_admin());
alter policy app_settings_update on public.app_settings using (public.is_super_admin()) with check (public.is_super_admin());
alter policy profiles_insert on public.profiles with check (public.is_super_admin());
