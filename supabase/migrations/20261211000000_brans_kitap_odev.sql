-- =====================================================================
-- BRANŞ ÖĞRETMENLERİ • KAYNAK KİTAPLAR • KİTAPTAN ÖDEV TAKİP PLANI
-- =====================================================================

-- 1) Öğretmene branş (ders) ve sorumlu şubeler
alter table public.profiles
  add column if not exists subjects      text[] not null default '{}',
  add column if not exists teach_branches text[] not null default '{}';

create or replace function public.my_subjects() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce((select subjects from public.profiles where auth_id = auth.uid() limit 1), '{}')
$$;

-- Öğretmen bu dersi verebilir mi? (Süper Admin her ders)
create or replace function public.can_teach_subject(p_subject text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_super_admin() or (public.is_teacher() and p_subject = any(public.my_subjects()))
$$;

-- Öğrenci bu hedef kitleye dahil mi? (kademe + şube + tek öğrenci)
create or replace function public.student_in_audience(p_username text, p_track text, p_branch text, p_student text)
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles p
    where p.username = p_username and p.role = 'student'
      and coalesce(p.track, 'LGS') = p_track
      and (coalesce(p_branch, '') = '' or p.branch = p_branch)
      and (coalesce(p_student, '') = '' or p.username = p_student))
$$;

-- 2) Kaynak kitaplar
create table if not exists public.books (
  id               uuid primary key default gen_random_uuid(),
  title            text not null,
  publisher        text not null default '',
  subject          text not null,
  track            text not null check (track in ('LGS', 'YKS')),
  branch           text not null default '',
  student_username text not null default '',
  total_units      int  not null default 0,
  unit_label       text not null default 'Test',
  created_by       text,
  created_at       timestamptz not null default now()
);
alter table public.books enable row level security;
create policy books_select on public.books for select to authenticated
  using (public.is_teacher() or public.student_in_audience(public.my_username(), track, branch, student_username));
create policy books_insert on public.books for insert to authenticated with check (public.can_teach_subject(subject));
create policy books_update on public.books for update to authenticated using (public.can_teach_subject(subject)) with check (public.can_teach_subject(subject));
create policy books_delete on public.books for delete to authenticated using (public.can_teach_subject(subject));
revoke all on table public.books from anon, public;
grant select, insert, update, delete on table public.books to authenticated;
grant all on table public.books to service_role;

-- 3) Kitaptan ödevler
create table if not exists public.book_homeworks (
  id               uuid primary key default gen_random_uuid(),
  book_id          uuid references public.books(id) on delete cascade,
  subject          text not null,
  title            text not null,
  track            text not null check (track in ('LGS', 'YKS')),
  branch           text not null default '',
  student_username text not null default '',
  due_date         date,
  note             text not null default '',
  assignment_id    uuid references public.assignments(id) on delete set null,
  created_by       text,
  created_at       timestamptz not null default now()
);
create index if not exists book_homeworks_due_idx on public.book_homeworks (due_date);
alter table public.book_homeworks enable row level security;
create policy hw_select on public.book_homeworks for select to authenticated
  using (public.is_teacher() or public.student_in_audience(public.my_username(), track, branch, student_username));
create policy hw_insert on public.book_homeworks for insert to authenticated with check (public.can_teach_subject(subject));
create policy hw_update on public.book_homeworks for update to authenticated using (public.can_teach_subject(subject)) with check (public.can_teach_subject(subject));
create policy hw_delete on public.book_homeworks for delete to authenticated using (public.can_teach_subject(subject));
revoke all on table public.book_homeworks from anon, public;
grant select, insert, update, delete on table public.book_homeworks to authenticated;
grant all on table public.book_homeworks to service_role;

-- 4) Öğrencinin "yaptım" işareti
create table if not exists public.homework_status (
  homework_id      uuid not null references public.book_homeworks(id) on delete cascade,
  student_username text not null,
  done             boolean not null default true,
  done_at          timestamptz not null default now(),
  primary key (homework_id, student_username)
);
alter table public.homework_status enable row level security;
create policy hws_select on public.homework_status for select to authenticated
  using (student_username = public.my_username() or public.is_teacher());
create policy hws_insert on public.homework_status for insert to authenticated
  with check (student_username = public.my_username() and public.my_role() = 'student');
create policy hws_update on public.homework_status for update to authenticated
  using (student_username = public.my_username()) with check (student_username = public.my_username());
revoke all on table public.homework_status from anon, public;
grant select, insert, update on table public.homework_status to authenticated;
grant all on table public.homework_status to service_role;

-- 5) Telegram: yeni ödev → ilgili öğrencilere
create or replace function public.trg_book_homework_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare lk record; v_book text;
begin
  if coalesce(public.telegram_token(), '') = '' then return new; end if;
  select title into v_book from public.books where id = new.book_id;
  for lk in
    select distinct l.chat_id
    from public.telegram_links l
    where l.role = 'student' and l.active
      and public.student_in_audience(l.username, new.track, new.branch, new.student_username)
  loop
    perform public.telegram_send(lk.chat_id,
      format(E'📋 Yeni ödev (%s): %s%s%s%s\n\nYapınca uygulamada "Ödev Planı" sekmesinden işaretle.',
        new.subject, new.title,
        case when v_book is not null then E'\n📗 ' || v_book else '' end,
        case when new.due_date is not null then E'\n⏰ Son gün: ' || to_char(new.due_date, 'DD.MM.YYYY') else '' end,
        case when new.note <> '' then E'\n📝 ' || new.note else '' end));
  end loop;
  return new;
exception when others then
  return new;
end $$;
create or replace trigger trg_book_homework_notify
  after insert on public.book_homeworks
  for each row execute function public.trg_book_homework_notify();

-- 6) Her gün 18:30 TSİ: yarın son günü olan ödevler (öğrenciye), geciken ödevler (veren öğretmene)
create or replace function public.telegram_homework_run() returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  d   date := public.today_tr();
  r   record;
  lk  record;
  v_sent int := 0;
  v_list text[];
begin
  if coalesce(public.telegram_token(), '') = '' then return 'Bot anahtarı yok.'; end if;

  -- Öğrenciye: yarın teslim, henüz işaretlenmemiş
  for r in
    select p.username, split_part(coalesce(p.full_name, p.username), ' ', 1) as first_name,
           array_agg(format('%s: %s', h.subject, h.title) order by h.subject) as items
    from public.profiles p
    join public.book_homeworks h on public.student_in_audience(p.username, h.track, h.branch, h.student_username)
    where p.role = 'student' and h.due_date = d + 1
      and not exists (select 1 from public.homework_status s where s.homework_id = h.id and s.student_username = p.username and s.done)
    group by p.username, p.full_name
  loop
    for lk in select l.chat_id from public.telegram_links l
              where l.username = r.username and l.role = 'student' and l.active
                and not exists (select 1 from public.telegram_send_log g where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'hw_due' and g.username = r.username)
    loop
      perform public.telegram_send(lk.chat_id,
        format(E'📋 Merhaba %s! Yarın son günü olan ödevlerin:\n• %s\n\nBitirdiklerini uygulamada işaretlemeyi unutma ✅',
          r.first_name, array_to_string(r.items, E'\n• ')));
      insert into public.telegram_send_log (sent_on, chat_id, kind, username) values (d, lk.chat_id, 'hw_due', r.username) on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;

  -- Öğretmene: verdiği ödevlerden süresi geçip yapılmayanlar
  for r in
    select h.created_by as teacher, array_agg(format('%s (%s): %s öğrenci', h.title, h.subject, x.missing) order by h.due_date) as items
    from public.book_homeworks h
    cross join lateral (
      select count(*) as missing from public.profiles p
      where p.role = 'student' and public.student_in_audience(p.username, h.track, h.branch, h.student_username)
        and not exists (select 1 from public.homework_status s where s.homework_id = h.id and s.student_username = p.username and s.done)
    ) x
    where h.due_date < d and h.due_date >= d - 7 and x.missing > 0 and coalesce(h.created_by, '') <> ''
    group by h.created_by
  loop
    for lk in select l.chat_id from public.telegram_links l
              where l.role = 'teacher' and l.active and lower(l.username) = lower(r.teacher)
                and not exists (select 1 from public.telegram_send_log g where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'hw_overdue' and g.username = '')
    loop
      perform public.telegram_send(lk.chat_id,
        format(E'📋 Geciken ödevler (son 7 gün):\n• %s\n\nAyrıntı: uygulamada Ödev Planı sekmesi.', array_to_string(r.items[1:20], E'\n• ')));
      insert into public.telegram_send_log (sent_on, chat_id, kind, username) values (d, lk.chat_id, 'hw_overdue', '') on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;
  return format('%s ödev mesajı gönderildi.', v_sent);
end $$;
revoke all on function public.telegram_homework_run() from public, anon, authenticated;

select cron.schedule('telegram-odev-takip', '30 15 * * *', 'select public.telegram_homework_run();');

-- 7) Haftalık yedeğe kitap ve ödev tablolarını da ekle
do $do$
declare v_src text;
begin
  v_src := pg_get_functiondef('public.make_backup(text)'::regprocedure);
  if position('book_homeworks' in v_src) = 0 then
    v_src := replace(v_src, $q$'app_settings',$q$,
      $q$'books', coalesce((select jsonb_agg(to_jsonb(b)) from public.books b), '[]'::jsonb),
    'book_homeworks', coalesce((select jsonb_agg(to_jsonb(h)) from public.book_homeworks h), '[]'::jsonb),
    'homework_status', coalesce((select jsonb_agg(to_jsonb(s)) from public.homework_status s), '[]'::jsonb),
    'app_settings',$q$);
    execute v_src;
  end if;
end $do$;

notify pgrst, 'reload schema';
