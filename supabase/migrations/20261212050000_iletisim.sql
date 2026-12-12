-- =========================================================
-- İletişim: duyurular, veli/öğrenci–öğretmen mesajları, görüşme randevuları
-- =========================================================

-- ---------- Duyurular ----------
create table if not exists public.announcements (
  id         uuid primary key default gen_random_uuid(),
  created_by text not null default public.my_username(),
  title      text not null check (char_length(title) between 1 and 120),
  body       text not null default '' check (char_length(body) <= 2000),
  track      text not null default '' check (track in ('', 'ORTA', 'LGS', 'LISE', 'YKS')),
  branch     text not null default '',
  audience   text not null default 'all' check (audience in ('all', 'student', 'parent', 'teacher')),
  pinned     boolean not null default false,
  expires_on date,
  created_at timestamptz not null default now()
);
create index if not exists announcements_created_idx on public.announcements (created_at desc);
alter table public.announcements enable row level security;

create table if not exists public.announcement_reads (
  announcement_id uuid not null references public.announcements(id) on delete cascade,
  username text not null,
  role     text not null check (role in ('student', 'parent', 'teacher')),
  read_at  timestamptz not null default now(),
  primary key (announcement_id, username, role)
);
alter table public.announcement_reads enable row level security;

-- Öğretmen hangi şubeye duyuru yapabilir: ders verdiği ya da mentörü olduğu öğrencinin şubesi
create or replace function public.can_announce_branch(p_branch text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_super_admin() or (public.is_teacher() and coalesce(p_branch, '') <> '' and (
    exists (select 1 from public.class_teachers c where c.branch = p_branch and lower(c.teacher_username) = lower(public.my_username()))
    or exists (select 1 from public.profiles s where s.role = 'student' and s.branch = p_branch and lower(coalesce(s.mentor_username, '')) = lower(public.my_username()))))
$$;

create policy ann_select on public.announcements for select to authenticated using (
  public.is_teacher() or (audience <> 'teacher' and exists (
    select 1 from public.profiles p where p.username = public.my_username() and p.role = 'student'
      and (announcements.track = '' or coalesce(p.track, 'LGS') = announcements.track)
      and (announcements.branch = '' or p.branch = announcements.branch))));
create policy ann_insert on public.announcements for insert to authenticated with check (
  public.is_teacher() and lower(created_by) = lower(public.my_username())
  and (public.is_super_admin() or (audience <> 'teacher' and public.can_announce_branch(branch))));
create policy ann_update on public.announcements for update to authenticated
  using (lower(created_by) = lower(public.my_username()) or public.is_super_admin())
  with check (public.is_super_admin() or (audience <> 'teacher' and public.can_announce_branch(branch)));
create policy ann_delete on public.announcements for delete to authenticated
  using (lower(created_by) = lower(public.my_username()) or public.is_super_admin());

create policy annr_select on public.announcement_reads for select to authenticated using (username = public.my_username() or public.is_teacher());
create policy annr_insert on public.announcement_reads for insert to authenticated with check (username = public.my_username());

grant select, insert, update, delete on public.announcements to authenticated;
grant select, insert on public.announcement_reads to authenticated;

-- Duyuru Telegram'a da gider
create or replace function public.trg_announcement_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare lk record; v_from text; v_msg text;
begin
  if coalesce(public.telegram_token(), '') = '' then return new; end if;
  select coalesce(full_name, username) into v_from from public.profiles where lower(username) = lower(new.created_by) limit 1;
  v_msg := format(E'📣 Duyuru: %s\n\n%s\n\n— %s', new.title, left(new.body, 3000), coalesce(v_from, new.created_by));
  for lk in
    select distinct l.chat_id from public.telegram_links l
    left join public.profiles p on p.username = l.username and p.role = 'student'
    where l.active and (
      (new.audience = 'teacher' and l.role = 'teacher')
      or (new.audience <> 'teacher' and p.username is not null
          and (new.audience = 'all' and l.role in ('student', 'parent') or l.role = new.audience)
          and (new.track = '' or coalesce(p.track, 'LGS') = new.track)
          and (new.branch = '' or p.branch = new.branch)))
  loop
    perform public.telegram_send(lk.chat_id, v_msg);
  end loop;
  return new;
end $$;
create or replace trigger trg_announcement_notify after insert on public.announcements
  for each row execute function public.trg_announcement_notify();

-- ---------- Mesajlar (aile ↔ öğretmen) ----------
create table if not exists public.messages (
  id               uuid primary key default gen_random_uuid(),
  student_username text not null,
  teacher_username text not null,
  sender_role      text not null check (sender_role in ('parent', 'student', 'teacher')),
  body             text not null check (char_length(body) between 1 and 2000),
  created_at       timestamptz not null default now(),
  read_at          timestamptz
);
create index if not exists messages_thread_idx on public.messages (student_username, teacher_username, created_at);
alter table public.messages enable row level security;

-- Aile, öğrencinin mentörüyle, şubesinin ders öğretmenleriyle ve Süper Admin ile yazışabilir
create or replace function public.can_message(p_student text, p_teacher text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles s where s.username = p_student and s.role = 'student' and (
      lower(coalesce(s.mentor_username, '')) = lower(p_teacher)
      or exists (select 1 from public.class_teachers c where c.branch = s.branch and lower(c.teacher_username) = lower(p_teacher))
      or exists (select 1 from public.profiles t where lower(t.username) = lower(p_teacher) and t.role = 'teacher' and coalesce(t.is_super_admin, false))))
$$;

create policy msg_select on public.messages for select to authenticated using (
  student_username = public.my_username() or lower(teacher_username) = lower(public.my_username()) or public.is_super_admin());
create policy msg_insert on public.messages for insert to authenticated with check (
  (public.my_role() = 'student' and student_username = public.my_username() and sender_role in ('parent', 'student') and public.can_message(student_username, teacher_username))
  or (public.is_teacher() and lower(teacher_username) = lower(public.my_username()) and sender_role = 'teacher' and public.can_message(student_username, teacher_username)));
create policy msg_update on public.messages for update to authenticated
  using (student_username = public.my_username() or lower(teacher_username) = lower(public.my_username()))
  with check (student_username = public.my_username() or lower(teacher_username) = lower(public.my_username()));
grant select, insert, update on public.messages to authenticated;

-- Güncellemede yalnızca okundu bilgisi değişebilir
create or replace function public.protect_message()
returns trigger language plpgsql as $$
begin
  new.id := old.id; new.student_username := old.student_username; new.teacher_username := old.teacher_username;
  new.sender_role := old.sender_role; new.body := old.body; new.created_at := old.created_at;
  return new;
end $$;
create or replace trigger trg_protect_message before update on public.messages
  for each row execute function public.protect_message();

create or replace function public.trg_message_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare lk record; v_stu text; v_tch text;
begin
  if coalesce(public.telegram_token(), '') = '' then return new; end if;
  select coalesce(full_name, username) into v_stu from public.profiles where username = new.student_username;
  select coalesce(full_name, username) into v_tch from public.profiles where lower(username) = lower(new.teacher_username) limit 1;
  if new.sender_role = 'teacher' then
    for lk in select l.chat_id from public.telegram_links l where l.active and l.username = new.student_username and l.role in ('parent', 'student') loop
      perform public.telegram_send(lk.chat_id, format(E'💬 %s öğretmeninden mesaj (%s):\n\n%s\n\nYanıtlamak için uygulamada İletişim › Mesajlar.', v_tch, v_stu, left(new.body, 3000)));
    end loop;
  else
    for lk in select l.chat_id from public.telegram_links l where l.active and l.role = 'teacher' and lower(l.username) = lower(new.teacher_username) loop
      perform public.telegram_send(lk.chat_id, format(E'💬 %s %s mesaj:\n\n%s\n\nYanıtlamak için uygulamada İletişim › Mesajlar.', v_stu, case new.sender_role when 'parent' then 'velisinden' else 'öğrencisinden' end, left(new.body, 3000)));
    end loop;
  end if;
  return new;
end $$;
create or replace trigger trg_message_notify after insert on public.messages
  for each row execute function public.trg_message_notify();

-- ---------- Görüşme randevuları ----------
create table if not exists public.meeting_slots (
  id               uuid primary key default gen_random_uuid(),
  teacher_username text not null default public.my_username(),
  starts_at        timestamptz not null,
  duration_min     int not null default 20 check (duration_min between 5 and 120),
  place            text not null default 'Okul' check (char_length(place) <= 80),
  status           text not null default 'open' check (status in ('open', 'booked', 'done', 'cancelled')),
  student_username text,
  family_note      text not null default '' check (char_length(family_note) <= 500),
  booked_at        timestamptz,
  created_at       timestamptz not null default now()
);
create index if not exists meeting_slots_time_idx on public.meeting_slots (starts_at);
alter table public.meeting_slots enable row level security;
create policy ms_select on public.meeting_slots for select to authenticated using (
  public.is_teacher() or student_username = public.my_username()
  or (status = 'open' and starts_at > now() and public.my_role() = 'student' and public.can_message(public.my_username(), teacher_username)));
create policy ms_insert on public.meeting_slots for insert to authenticated with check (public.is_teacher() and lower(teacher_username) = lower(public.my_username()));
create policy ms_update on public.meeting_slots for update to authenticated
  using (public.is_teacher() and (lower(teacher_username) = lower(public.my_username()) or public.is_super_admin()))
  with check (public.is_teacher() and (lower(teacher_username) = lower(public.my_username()) or public.is_super_admin()));
create policy ms_delete on public.meeting_slots for delete to authenticated
  using (public.is_teacher() and (lower(teacher_username) = lower(public.my_username()) or public.is_super_admin()));
grant select, insert, update, delete on public.meeting_slots to authenticated;

create or replace function public.book_meeting(p_slot uuid, p_note text default '')
returns text language plpgsql security definer set search_path = public as $$
declare s public.meeting_slots; v_stu text; lk record;
begin
  if public.my_role() <> 'student' then raise exception 'Randevuyu öğrenci/veli hesabı alabilir.'; end if;
  select * into s from public.meeting_slots where id = p_slot for update;
  if s.id is null or s.status <> 'open' or s.starts_at <= now() then raise exception 'Bu saat artık uygun değil.'; end if;
  if not public.can_message(public.my_username(), s.teacher_username) then raise exception 'Bu öğretmenden randevu alamazsınız.'; end if;
  if exists (select 1 from public.meeting_slots x where x.teacher_username = s.teacher_username and x.student_username = public.my_username() and x.status = 'booked' and x.starts_at > now()) then
    raise exception 'Bu öğretmenle zaten bekleyen bir randevunuz var.';
  end if;
  update public.meeting_slots set status = 'booked', student_username = public.my_username(), family_note = left(coalesce(p_note, ''), 500), booked_at = now() where id = p_slot;
  select coalesce(full_name, username) into v_stu from public.profiles where username = public.my_username();
  if coalesce(public.telegram_token(), '') <> '' then
    for lk in select l.chat_id from public.telegram_links l where l.active and l.role = 'teacher' and lower(l.username) = lower(s.teacher_username) loop
      perform public.telegram_send(lk.chat_id, format(E'📅 Yeni görüşme randevusu: %s\n%s • %s dk • %s%s', v_stu,
        to_char(s.starts_at at time zone 'Europe/Istanbul', 'DD.MM.YYYY HH24:MI'), s.duration_min, s.place,
        case when coalesce(p_note, '') <> '' then E'\nNot: ' || left(p_note, 500) else '' end));
    end loop;
  end if;
  return 'ok';
end $$;

create or replace function public.cancel_meeting(p_slot uuid)
returns text language plpgsql security definer set search_path = public as $$
declare s public.meeting_slots; v_stu text; lk record;
begin
  select * into s from public.meeting_slots where id = p_slot for update;
  if s.id is null or s.student_username is distinct from public.my_username() or s.status <> 'booked' then raise exception 'Randevu bulunamadı.'; end if;
  if s.starts_at <= now() then raise exception 'Geçmiş randevu iptal edilemez.'; end if;
  update public.meeting_slots set status = 'open', student_username = null, family_note = '', booked_at = null where id = p_slot;
  select coalesce(full_name, username) into v_stu from public.profiles where username = public.my_username();
  if coalesce(public.telegram_token(), '') <> '' then
    for lk in select l.chat_id from public.telegram_links l where l.active and l.role = 'teacher' and lower(l.username) = lower(s.teacher_username) loop
      perform public.telegram_send(lk.chat_id, format(E'📅 Randevu iptal edildi: %s (%s)', v_stu, to_char(s.starts_at at time zone 'Europe/Istanbul', 'DD.MM.YYYY HH24:MI')));
    end loop;
  end if;
  return 'ok';
end $$;
grant execute on function public.book_meeting(uuid, text) to authenticated;
grant execute on function public.cancel_meeting(uuid) to authenticated;

-- Sabah hatırlatması: bugünkü görüşmeler (08:00 TSİ)
create or replace function public.telegram_meeting_reminders()
returns text language plpgsql security definer set search_path = public as $$
declare r record; lk record; n int := 0; d date := public.today_tr();
begin
  if coalesce(public.telegram_token(), '') = '' then return 'Bot anahtarı yok.'; end if;
  for r in select m.*, coalesce(p.full_name, p.username) as stu_name, coalesce(t.full_name, t.username) as tch_name
           from public.meeting_slots m
           left join public.profiles p on p.username = m.student_username
           left join public.profiles t on lower(t.username) = lower(m.teacher_username)
           where m.status = 'booked' and (m.starts_at at time zone 'Europe/Istanbul')::date = d
  loop
    for lk in select l.chat_id, l.role from public.telegram_links l where l.active and (
                (l.role = 'teacher' and lower(l.username) = lower(r.teacher_username)) or (l.role in ('parent', 'student') and l.username = r.student_username)) loop
      perform public.telegram_send(lk.chat_id, format(E'📅 Bugün görüşme: %s – %s\nSaat %s • %s dk • %s',
        r.tch_name, r.stu_name, to_char(r.starts_at at time zone 'Europe/Istanbul', 'HH24:MI'), r.duration_min, r.place));
      n := n + 1;
    end loop;
  end loop;
  return format('%s randevu hatırlatması gönderildi.', n);
end $$;
revoke execute on function public.telegram_meeting_reminders() from public, anon, authenticated;
select cron.unschedule('telegram-gorusme-hatirlatma') where exists (select 1 from cron.job where jobname = 'telegram-gorusme-hatirlatma');
select cron.schedule('telegram-gorusme-hatirlatma', '0 5 * * *', 'select public.telegram_meeting_reminders();');

do $$ declare t text; begin
  foreach t in array array['announcements', 'messages', 'meeting_slots'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
