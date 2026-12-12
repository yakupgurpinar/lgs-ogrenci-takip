-- =====================================================================
-- Yoklama / etüt takibi
-- =====================================================================
create table if not exists public.attendance_sessions (
  id               uuid primary key default gen_random_uuid(),
  branch           text not null,
  kind             text not null default 'ders' check (kind in ('ders', 'etut')),
  subject          text not null default '',
  label            text not null default '',
  session_date     date not null default public.today_tr(),
  teacher_username text not null default '',
  created_at       timestamptz not null default now()
);
create index if not exists attendance_sessions_branch on public.attendance_sessions (branch, session_date desc);

create table if not exists public.attendance_marks (
  session_id       uuid not null references public.attendance_sessions(id) on delete cascade,
  student_username text not null,
  status           text not null default 'present' check (status in ('present', 'absent', 'late', 'excused')),
  note             text not null default '',
  updated_at       timestamptz not null default now(),
  primary key (session_id, student_username)
);
create index if not exists attendance_marks_student on public.attendance_marks (student_username);

alter table public.attendance_sessions enable row level security;
alter table public.attendance_marks enable row level security;

create or replace function public.can_take_attendance(p_branch text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.can_announce_branch(p_branch)
$$;

create or replace function public.attendance_session_branch(p_session uuid)
returns text language sql stable security definer set search_path = public as $$
  select branch from public.attendance_sessions where id = p_session
$$;

create policy att_s_select on public.attendance_sessions for select to authenticated using (
  public.is_teacher() or branch = (select p.branch from public.profiles p where p.auth_id = auth.uid() limit 1));
create policy att_s_insert on public.attendance_sessions for insert to authenticated with check (
  public.can_take_attendance(branch) and lower(teacher_username) = lower(public.my_username()));
create policy att_s_update on public.attendance_sessions for update to authenticated using (
  public.is_super_admin() or lower(teacher_username) = lower(public.my_username()))
  with check (public.can_take_attendance(branch));
create policy att_s_delete on public.attendance_sessions for delete to authenticated using (
  public.is_super_admin() or lower(teacher_username) = lower(public.my_username()));

create policy att_m_select on public.attendance_marks for select to authenticated using (
  public.is_teacher() or student_username = public.my_username());
create policy att_m_insert on public.attendance_marks for insert to authenticated with check (
  public.can_take_attendance(public.attendance_session_branch(session_id)));
create policy att_m_update on public.attendance_marks for update to authenticated using (
  public.can_take_attendance(public.attendance_session_branch(session_id)));
create policy att_m_delete on public.attendance_marks for delete to authenticated using (
  public.can_take_attendance(public.attendance_session_branch(session_id)));

grant select, insert, update, delete on public.attendance_sessions, public.attendance_marks to authenticated;

-- Veliye bildirim (gelmedi / geç kaldı)
create or replace function public.trg_attendance_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare s record; lk record; v_name text; v_what text;
begin
  if new.status not in ('absent', 'late') then return new; end if;
  if tg_op = 'UPDATE' and new.status is not distinct from old.status then return new; end if;
  select * into s from public.attendance_sessions where id = new.session_id;
  if s.id is null or s.session_date < public.today_tr() - 1 then return new; end if;
  select coalesce(full_name, new.student_username) into v_name from public.profiles where username = new.student_username;
  v_what := concat_ws(' • ', case s.kind when 'etut' then 'Etüt' else 'Ders' end, nullif(s.subject, ''), nullif(s.label, ''));
  for lk in select l.chat_id from public.telegram_links l
            where l.active and l.username = new.student_username and l.role = 'parent' loop
    perform public.telegram_send(lk.chat_id, format(E'📝 Yoklama bilgisi\nSayın Veli, %s %s tarihli %s yoklamasında %s.%s\n\nBilginiz yoksa öğretmenle uygulamadaki İletişim › Mesajlar bölümünden görüşebilirsiniz.',
      v_name, to_char(s.session_date, 'DD.MM.YYYY'), v_what,
      case new.status when 'absent' then '❌ derste değildi' else '⏱️ geç kaldı' end,
      case when new.note <> '' then E'\nNot: ' || new.note else '' end));
  end loop;
  return new;
exception when others then return new;
end $$;

create trigger attendance_marks_notify after insert or update of status on public.attendance_marks
  for each row execute function public.trg_attendance_notify();

do $$ begin
  begin alter publication supabase_realtime add table public.attendance_sessions; exception when others then null; end;
  begin alter publication supabase_realtime add table public.attendance_marks; exception when others then null; end;
end $$;

grant select, insert, update, delete on public.attendance_sessions, public.attendance_marks to service_role;
