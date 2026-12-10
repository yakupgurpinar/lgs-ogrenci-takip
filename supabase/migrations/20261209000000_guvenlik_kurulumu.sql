-- =====================================================================
-- LGS & YKS Takip Sistemi — GÜVENLİK KURULUMU (Supabase Auth + RLS)
-- ---------------------------------------------------------------------
-- Supabase > SQL Editor'de TEK SEFERDE çalıştırın. Tekrar çalıştırmak güvenlidir.
--
-- Ne yapar?
--  1) Eksik sütunları ekler (önceki "veli notları" SQL'i de bunun içindedir).
--  2) Giriş için resolve_login() fonksiyonunu kurar. Öğrenci ve veli yalnızca
--     ÖĞRENCİ NUMARASI + ŞİFRE ile girer; arka plandaki e-posta adresi sistemin iç
--     kimliğidir, kimseye e-posta gönderilmez ve kimse e-posta yazmaz.
--  2b) "Şifremi unuttum" talepleri için password_requests tablosu (yalnızca Süper Admin görür).
--  3) Tüm tablolarda Satır Düzeyi Güvenlik (RLS) açar ve İZİNLERİ YENİDEN YAZAR:
--       • Giriş yapmamış (anon) kimse hiçbir veriyi okuyamaz / yazamaz.
--       • Öğrenci: yalnızca kendi kaydını yazar; günlük soruyu SADECE bugüne girer;
--                  sıralama için kendi kademesindeki arkadaşlarının soru/deneme
--                  toplamlarını okuyabilir; koçluk/veli notlarında yalnızca kendini görür.
--       • Veli: çocuğunun hesabıyla girer (öğrenciyle aynı yetkiler).
--       • Öğretmen: herkesi görür; soru/deneme kaydını yalnızca mentör öğrencilerine
--                   (Süper Admin herkese) yazar; koçluk notu yazabilir.
--       • Süper Admin: her şey.
--  4) Öğretmen alanlarının (özel not, görev, görüşme defteri) öğrenci tarafından
--     değiştirilmesini ve rol / süper admin yükseltmesini veritabanı düzeyinde engeller.
--
-- DİKKAT: Bu 5 tablodaki MEVCUT TÜM RLS POLİTİKALARI silinip yerine aşağıdakiler yazılır.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) SÜTUNLAR
-- ---------------------------------------------------------------------
alter table public.profiles
  add column if not exists full_name       text,
  add column if not exists student_no      text,
  add column if not exists branch          text,
  add column if not exists track           text,
  add column if not exists field_type      text,
  add column if not exists mentor_username text,
  add column if not exists is_super_admin  boolean default false,
  add column if not exists auth_id         uuid,
  add column if not exists login_email     text;

create unique index if not exists profiles_username_uq on public.profiles (username);
create unique index if not exists profiles_auth_id_uq  on public.profiles (auth_id) where auth_id is not null;

alter table public.student_coaching
  add column if not exists action_completed_at       text,
  add column if not exists note_read_at              text,
  add column if not exists student_feedback          text,
  add column if not exists parent_note_to_student    text,
  add column if not exists parent_note_to_student_at text,
  add column if not exists parent_note_to_teacher    text,
  add column if not exists parent_note_to_teacher_at text,
  add column if not exists parent_notes_history      jsonb,
  add column if not exists parent_note_read_at       text,
  add column if not exists parent_note_reaction      text,
  add column if not exists parent_note_reaction_at   text,
  add column if not exists target_goal_label         text,
  add column if not exists target_net                numeric,
  add column if not exists habit_contract            text,
  add column if not exists habit_days                jsonb,
  add column if not exists weekly_checkin            jsonb,
  add column if not exists mistake_reviews           jsonb,
  add column if not exists focus_minutes_today       integer,
  add column if not exists focus_date                text,
  add column if not exists coaching_meetings         jsonb;

-- Süper Admin profili (Yakup Gürpınar) her durumda var olsun
insert into public.profiles (username, role, full_name, is_super_admin)
values ('yakup', 'teacher', 'Yakup Gürpınar', true)
on conflict (username) do update set role = 'teacher', is_super_admin = true;

-- ---------------------------------------------------------------------
-- 2) YARDIMCI FONKSİYONLAR (RLS içinde kullanılır)
-- ---------------------------------------------------------------------
-- Not: security definer → profiles tablosunu RLS'e takılmadan okur (sonsuz döngüyü önler).
create or replace function public.is_end_user() returns boolean
language sql stable set search_path = public as $$
  select auth.uid() is not null and coalesce(auth.jwt() ->> 'role', '') <> 'service_role'
$$;

create or replace function public.my_username() returns text
language sql stable security definer set search_path = public as $$
  select username from public.profiles where auth_id = auth.uid() limit 1
$$;

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where auth_id = auth.uid() limit 1
$$;

create or replace function public.is_teacher() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where auth_id = auth.uid() and role = 'teacher')
$$;

create or replace function public.is_super_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where auth_id = auth.uid() and role = 'teacher' and coalesce(is_super_admin, false))
$$;

-- Öğretmen bu öğrencinin soru/deneme kaydını yazabilir mi? (Süper Admin veya mentörü)
create or replace function public.can_manage_student(p_username text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_super_admin() or exists (
    select 1 from public.profiles s
    where s.username = p_username and s.role = 'student'
      and lower(coalesce(s.mentor_username, '')) = lower(coalesce(public.my_username(), '#'))
      and public.is_teacher()
  )
$$;

-- Giriş yapan öğrenci ile verilen öğrenci aynı kademede mi? (sıralama için)
create or replace function public.same_track_as_me(p_username text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from public.profiles me
    join public.profiles them on coalesce(them.track, 'LGS') = coalesce(me.track, 'LGS')
    where me.auth_id = auth.uid() and me.role = 'student'
      and them.username = p_username and them.role = 'student'
  )
$$;

create or replace function public.today_tr() returns date
language sql stable set search_path = public as $$
  select (now() at time zone 'Europe/Istanbul')::date
$$;

-- ---------------------------------------------------------------------
-- 3) GİRİŞ: kullanıcı adı / öğrenci no → giriş e-postası
-- ---------------------------------------------------------------------
create or replace function public.resolve_login(p_key text, p_role text)
returns text
language sql stable security definer set search_path = public as $$
  select login_email
  from public.profiles
  where role = p_role
    and auth_id is not null
    and login_email is not null
    and (
      lower(username) = lower(trim(p_key))
      or (p_role = 'student' and coalesce(student_no, '') <> '' and student_no::text = trim(p_key))
    )
  limit 1
$$;
revoke all on function public.resolve_login(text, text) from public;
grant execute on function public.resolve_login(text, text) to anon, authenticated;

-- Supabase panelinden (Authentication > Add user) elle oluşturulan kullanıcıyı
-- e-postanın @ öncesi kısmı kullanıcı adıyla eşleşen profile otomatik bağlar.
create or replace function public.link_auth_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.profiles
     set auth_id = new.id, login_email = new.email
   where auth_id is null
     and (lower(login_email) = lower(new.email)
          or lower(username) = lower(split_part(new.email, '@', 1)));
  return new;
end $$;

drop trigger if exists on_auth_user_created_link on auth.users;
create trigger on_auth_user_created_link
  after insert on auth.users
  for each row execute function public.link_auth_user();

-- Daha önce oluşturulmuş auth kullanıcılarını da bağla
update public.profiles p
   set auth_id = u.id, login_email = u.email
  from auth.users u
 where p.auth_id is null
   and lower(p.username) = lower(split_part(u.email, '@', 1));

-- ---------------------------------------------------------------------
-- 3b) ŞİFRE TALEPLERİ (öğrenci/veli → Süper Admin)
-- ---------------------------------------------------------------------
create table if not exists public.password_requests (
  id               bigint generated always as identity primary key,
  student_no       text not null,
  student_username text,
  student_name     text,
  requester        text not null default 'Öğrenci',   -- 'Öğrenci' | 'Veli'
  note             text,
  status           text not null default 'pending',   -- pending | done | rejected
  created_at       timestamptz not null default now(),
  handled_at       timestamptz,
  handled_by       text
);

revoke all on table public.password_requests from anon;
grant select, update, delete on table public.password_requests to authenticated;

-- Giriş yapmadan çağrılabilir. Numara kayıtlı olsun olmasın her zaman 'ok' döner
-- (numara tahmini yapılamasın). Aynı öğrenci için 1 saatte 1 talep, sistem genelinde
-- 10 dakikada en fazla 30 talep kabul edilir.
create or replace function public.request_password_reset(p_student_no text, p_requester text, p_note text)
returns text
language plpgsql security definer set search_path = public as $$
declare
  v_username text;
  v_name     text;
begin
  select username, full_name into v_username, v_name
    from public.profiles
   where role = 'student' and coalesce(student_no, '') <> '' and student_no::text = trim(p_student_no)
   limit 1;
  if v_username is null then return 'ok'; end if;

  if exists (select 1 from public.password_requests
              where student_username = v_username and status = 'pending'
                and created_at > now() - interval '1 hour') then
    return 'ok';
  end if;
  if (select count(*) from public.password_requests where created_at > now() - interval '10 minutes') >= 30 then
    return 'ok';
  end if;

  insert into public.password_requests (student_no, student_username, student_name, requester, note)
  values (trim(p_student_no), v_username, v_name,
          case when p_requester = 'Veli' then 'Veli' else 'Öğrenci' end,
          left(coalesce(p_note, ''), 300));
  return 'ok';
end $$;
revoke all on function public.request_password_reset(text, text, text) from public;
grant execute on function public.request_password_reset(text, text, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 4) VERİTABANI DÜZEYİNDE SÜTUN KORUMASI
-- ---------------------------------------------------------------------
-- profiles: son kullanıcı auth_id / login_email değiştiremez;
-- Süper Admin olmayan kimse rol veya süper admin yetkisi veremez.
create or replace function public.protect_profile_columns() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.is_end_user() then
    if tg_op = 'INSERT' then
      new.auth_id := null;
      new.login_email := null;
      if not public.is_super_admin() then
        new.role := 'student';
        new.is_super_admin := false;
      end if;
    else
      new.auth_id := old.auth_id;
      new.login_email := old.login_email;
      new.username := old.username;
      if not public.is_super_admin() then
        new.role := old.role;
        new.is_super_admin := old.is_super_admin;
      end if;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_protect_profile_columns on public.profiles;
create trigger trg_protect_profile_columns
  before insert or update on public.profiles
  for each row execute function public.protect_profile_columns();

-- student_coaching: öğrenci/veli, öğretmenin yazdığı alanları değiştiremez.
create or replace function public.protect_coaching_columns() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.is_end_user() and not public.is_teacher() then
    if tg_op = 'UPDATE' then
      new.special_note      := old.special_note;
      new.action_task       := old.action_task;
      new.action_due_date   := old.action_due_date;
      new.note_updated_at   := old.note_updated_at;
      new.note_author       := old.note_author;
      new.coaching_meetings := old.coaching_meetings;
    else
      new.special_note      := '';
      new.action_task       := '';
      new.action_due_date   := '';
      new.note_updated_at   := '';
      new.note_author       := '';
      new.coaching_meetings := null;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_protect_coaching_columns on public.student_coaching;
create trigger trg_protect_coaching_columns
  before insert or update on public.student_coaching
  for each row execute function public.protect_coaching_columns();

-- ---------------------------------------------------------------------
-- 5) RLS: eski politikaları sil, yenilerini yaz
-- ---------------------------------------------------------------------
do $$
declare r record;
begin
  for r in
    select policyname, tablename from pg_policies
    where schemaname = 'public'
      and tablename in ('profiles', 'daily_logs', 'exam_results', 'student_coaching', 'branches', 'password_requests')
  loop
    execute format('drop policy if exists %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

alter table public.profiles         enable row level security;
alter table public.daily_logs       enable row level security;
alter table public.exam_results     enable row level security;
alter table public.student_coaching enable row level security;
alter table public.branches         enable row level security;
alter table public.password_requests enable row level security;

-- PROFILES -------------------------------------------------------------
create policy profiles_select on public.profiles
  for select to authenticated using (true);

create policy profiles_insert on public.profiles
  for insert to authenticated
  with check (public.is_super_admin() or (public.is_teacher() and role = 'student'));

create policy profiles_update on public.profiles
  for update to authenticated
  using (
    public.is_super_admin()
    or (public.is_teacher() and role = 'student'
        and lower(coalesce(mentor_username, '')) = lower(public.my_username()))
  )
  with check (public.is_super_admin() or (public.is_teacher() and role = 'student'));

create policy profiles_delete on public.profiles
  for delete to authenticated using (public.is_super_admin());

-- DAILY_LOGS -----------------------------------------------------------
create policy logs_select on public.daily_logs
  for select to authenticated
  using (
    student_username = public.my_username()
    or public.is_teacher()
    or public.same_track_as_me(student_username)
  );

-- Öğrenci: yalnızca kendi adına ve yalnızca BUGÜN (TSİ)
create policy logs_student_insert on public.daily_logs
  for insert to authenticated
  with check (
    public.my_role() = 'student'
    and student_username = public.my_username()
    and log_date::date = public.today_tr()
  );

create policy logs_student_update on public.daily_logs
  for update to authenticated
  using (
    public.my_role() = 'student'
    and student_username = public.my_username()
    and log_date::date = public.today_tr()
  )
  with check (
    student_username = public.my_username()
    and log_date::date = public.today_tr()
  );

-- Öğretmen: mentör öğrencileri (Süper Admin: herkes), her tarih
create policy logs_teacher_insert on public.daily_logs
  for insert to authenticated with check (public.can_manage_student(student_username));
create policy logs_teacher_update on public.daily_logs
  for update to authenticated
  using (public.can_manage_student(student_username))
  with check (public.can_manage_student(student_username));
create policy logs_teacher_delete on public.daily_logs
  for delete to authenticated using (public.can_manage_student(student_username));

-- EXAM_RESULTS ---------------------------------------------------------
create policy exams_select on public.exam_results
  for select to authenticated
  using (
    student_username = public.my_username()
    or public.is_teacher()
    or public.same_track_as_me(student_username)
  );
create policy exams_teacher_insert on public.exam_results
  for insert to authenticated with check (public.can_manage_student(student_username));
create policy exams_teacher_update on public.exam_results
  for update to authenticated
  using (public.can_manage_student(student_username))
  with check (public.can_manage_student(student_username));
create policy exams_teacher_delete on public.exam_results
  for delete to authenticated using (public.can_manage_student(student_username));

-- STUDENT_COACHING (özel notlar: yalnızca öğrencinin kendisi / velisi ve öğretmenler)
create policy coaching_select on public.student_coaching
  for select to authenticated
  using (student_username = public.my_username() or public.is_teacher());
create policy coaching_insert on public.student_coaching
  for insert to authenticated
  with check (student_username = public.my_username() or public.is_teacher());
create policy coaching_update on public.student_coaching
  for update to authenticated
  using (student_username = public.my_username() or public.is_teacher())
  with check (student_username = public.my_username() or public.is_teacher());
create policy coaching_delete on public.student_coaching
  for delete to authenticated using (public.is_super_admin());

-- BRANCHES -------------------------------------------------------------
create policy branches_select on public.branches
  for select to authenticated using (true);
create policy branches_insert on public.branches
  for insert to authenticated with check (public.is_teacher());
create policy branches_update on public.branches
  for update to authenticated using (public.is_teacher()) with check (public.is_teacher());
create policy branches_delete on public.branches
  for delete to authenticated using (public.is_super_admin());

-- PASSWORD_REQUESTS: yalnızca Süper Admin görür ve sonuçlandırır
-- (talep oluşturma yalnızca request_password_reset() fonksiyonuyla yapılır)
create policy pwreq_select on public.password_requests
  for select to authenticated using (public.is_super_admin());
create policy pwreq_update on public.password_requests
  for update to authenticated using (public.is_super_admin()) with check (public.is_super_admin());
create policy pwreq_delete on public.password_requests
  for delete to authenticated using (public.is_super_admin());

-- Süper Admin panelinde taleplerin anında görünmesi için (zaten ekliyse hata vermez):
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'password_requests') then
    execute 'alter publication supabase_realtime add table public.password_requests';
  end if;
end $$;

-- PostgREST'in yeni sütun ve fonksiyonları hemen görmesi için:
notify pgrst, 'reload schema';

-- =====================================================================
-- KURULUM SONRASI KONTROL (isteğe bağlı):
--   select username, role, is_super_admin, auth_id is not null as hesap_var from public.profiles order by role, username;
-- =====================================================================

-- ---------------------------------------------------------------------
-- 6) TABLO ERİŞİM İZİNLERİ & SIKILAŞTIRMA
-- ---------------------------------------------------------------------
grant select, insert, update, delete on table
  public.profiles, public.daily_logs, public.exam_results, public.student_coaching, public.branches
  to authenticated;
grant select, insert, update, delete on table
  public.profiles, public.daily_logs, public.exam_results, public.student_coaching, public.branches, public.password_requests
  to service_role;

grant execute on function
  public.my_username(), public.my_role(), public.is_teacher(), public.is_super_admin(),
  public.can_manage_student(text), public.same_track_as_me(text), public.today_tr(), public.is_end_user()
  to authenticated, service_role;

-- TRUNCATE RLS'i atlar: istemci rollerinden kaldır
revoke truncate on table
  public.profiles, public.daily_logs, public.exam_results, public.student_coaching, public.branches, public.password_requests
  from anon, authenticated;

-- Giriş yapmamış kullanıcılar yalnızca resolve_login ve request_password_reset'i çağırabilir
revoke execute on function
  public.my_username(), public.my_role(), public.is_teacher(), public.is_super_admin(),
  public.can_manage_student(text), public.same_track_as_me(text), public.today_tr(), public.is_end_user()
  from public, anon;
revoke execute on function
  public.link_auth_user(), public.protect_profile_columns(), public.protect_coaching_columns()
  from public, anon, authenticated;

notify pgrst, 'reload schema';
