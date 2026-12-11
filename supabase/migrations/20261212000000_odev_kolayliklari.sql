-- =========================================================
-- Ödev kolaylıkları: şablonlar, fotoğraf + D/Y, hatırlatmalar
-- =========================================================

-- 6-7) Öğrencinin ödev fotoğrafı ve doğru/yanlış/boş sayısı
alter table public.homework_status add column if not exists photo_path text;
alter table public.homework_status add column if not exists correct_n  int check (correct_n is null or correct_n between 0 and 999);
alter table public.homework_status add column if not exists wrong_n    int check (wrong_n   is null or wrong_n   between 0 and 999);
alter table public.homework_status add column if not exists blank_n    int check (blank_n   is null or blank_n   between 0 and 999);

-- Öğretmen bu alanları değiştiremez; öğrenci de öğretmen alanlarını değiştiremez.
create or replace function public.protect_homework_status()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_teacher() then
    if tg_op = 'UPDATE' then
      new.done := old.done; new.done_at := old.done_at;
      new.parent_checked := old.parent_checked; new.parent_checked_at := old.parent_checked_at;
      new.photo_path := old.photo_path;
      new.correct_n := old.correct_n; new.wrong_n := old.wrong_n; new.blank_n := old.blank_n;
    else
      new.done := false; new.parent_checked := false; new.parent_checked_at := null;
      new.photo_path := null; new.correct_n := null; new.wrong_n := null; new.blank_n := null;
    end if;
  else
    if tg_op = 'UPDATE' then
      new.teacher_status := old.teacher_status; new.teacher_note := old.teacher_note;
      new.checked_by := old.checked_by; new.checked_at := old.checked_at;
    else
      new.teacher_status := null; new.teacher_note := ''; new.checked_by := null; new.checked_at := null;
    end if;
  end if;
  return new;
end $$;

-- Fotoğraf deposu (gizli). Yol: <öğrenci_kullanıcı_adı>/<ödev_id>_<zaman>.jpg
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('homework-photos', 'homework-photos', false, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

create policy hw_photos_select on storage.objects for select to authenticated
  using (bucket_id = 'homework-photos' and ((storage.foldername(name))[1] = public.my_username() or public.is_teacher()));
create policy hw_photos_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'homework-photos' and (storage.foldername(name))[1] = public.my_username() and public.my_role() = 'student');
create policy hw_photos_delete on storage.objects for delete to authenticated
  using (bucket_id = 'homework-photos' and ((storage.foldername(name))[1] = public.my_username() or public.is_super_admin()));

-- 1) Haftalık tekrarlanan ödev şablonları
create table if not exists public.hw_templates (
  id         uuid primary key default gen_random_uuid(),
  created_by text not null default public.my_username(),
  subject    text not null,
  book_id    uuid references public.books(id) on delete cascade,
  unit       text not null default '',
  title      text not null,
  track      text not null check (track in ('LGS', 'YKS')),
  branch     text not null default '',
  weekday    int  not null check (weekday between 1 and 7),   -- ISO: 1=Pzt … 7=Paz
  due_days   int  not null default 7 check (due_days between 1 and 30),
  note       text not null default '',
  active     boolean not null default true,
  last_run   date,
  created_at timestamptz not null default now()
);
alter table public.hw_templates enable row level security;
create policy hwt_select on public.hw_templates for select to authenticated using (public.is_teacher());
create policy hwt_insert on public.hw_templates for insert to authenticated
  with check (public.can_teach_subject(subject) and (created_by = public.my_username() or public.is_super_admin()));
create policy hwt_update on public.hw_templates for update to authenticated
  using (public.can_teach_subject(subject) and (created_by = public.my_username() or public.is_super_admin()))
  with check (public.can_teach_subject(subject));
create policy hwt_delete on public.hw_templates for delete to authenticated
  using (created_by = public.my_username() or public.is_super_admin());

create or replace function public.hw_templates_run()
returns text language plpgsql security definer set search_path = public as $$
declare
  d date := public.today_tr();
  t record;
  n int := 0;
begin
  for t in select * from public.hw_templates
           where active and weekday = extract(isodow from d)::int and last_run is distinct from d
  loop
    insert into public.book_homeworks (book_id, subject, title, unit, track, branch, due_date, note, created_by)
    values (t.book_id, t.subject, t.title || ' (' || to_char(d, 'DD.MM') || ')', t.unit, t.track, t.branch,
            d + t.due_days, t.note, t.created_by);
    update public.hw_templates set last_run = d where id = t.id;
    n := n + 1;
  end loop;
  return format('%s şablon ödevi oluşturuldu.', n);
end $$;
revoke execute on function public.hw_templates_run() from public, anon, authenticated;

select cron.unschedule('odev-sablonlari') where exists (select 1 from cron.job where jobname = 'odev-sablonlari');
select cron.schedule('odev-sablonlari', '5 3 * * *', 'select public.hw_templates_run();');  -- 06:05 TSİ

-- Hatırlatmalar: veliye 2 gün önce + gece önce, öğretmene kontrol bekleyenler, mentöre sürekli yapmayanlar
create or replace function public.telegram_homework_run()
returns text language plpgsql security definer set search_path = public as $$
declare
  d   date := public.today_tr();
  r   record;
  lk  record;
  v_sent int := 0;
  v_msg text;
begin
  if coalesce(public.telegram_token(), '') = '' then return 'Bot anahtarı yok.'; end if;

  -- (a) Yarın teslim: öğrenci + veli
  for r in
    select p.username,
           coalesce(p.full_name, p.username) as full_name,
           split_part(coalesce(p.full_name, p.username), ' ', 1) as first_name,
           array_agg(format('%s: %s%s%s', h.subject,
                            coalesce((select b.title || ' • ' from public.books b where b.id = h.book_id), ''),
                            h.title,
                            case when coalesce(s.done, false) then ' ✅' else ' ⬜' end) order by h.subject) as items,
           count(*) filter (where not coalesce(s.done, false)) as open_n
    from public.profiles p
    join public.book_homeworks h on public.student_in_audience(p.username, h.track, h.branch, h.student_username)
    left join public.homework_status s on s.homework_id = h.id and s.student_username = p.username
    where p.role = 'student' and h.due_date = d + 1
    group by p.username, p.full_name
  loop
    for lk in
      select l.chat_id, l.role from public.telegram_links l
      where l.username = r.username and l.active and l.role in ('student', 'parent')
        and not exists (select 1 from public.telegram_send_log g
                        where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'hw_eve' and g.username = r.username)
    loop
      if lk.role = 'student' then
        if r.open_n = 0 then continue; end if;
        v_msg := format(E'📋 Merhaba %s! Yarın kontrol edilecek ödevlerin:\n• %s\n\n%s ödev henüz işaretlenmemiş. Bitirdiklerini uygulamada "Ödev" sekmesinden fotoğrafıyla işaretle ✅',
                        r.first_name, array_to_string(r.items, E'\n• '), r.open_n);
      else
        v_msg := format(E'👪 Sayın Veli,\n\n%s için YARIN öğretmen kontrolü yapılacak ödevler:\n• %s\n\n(✅ öğrenci yaptı olarak işaretledi, ⬜ henüz işaretlemedi)\n\nBu akşam birlikte kontrol edip uygulamada "Veli olarak kontrol ettim" düğmesine basmanız öğretmene de bilgi verir. Teşekkürler.',
                        r.full_name, array_to_string(r.items, E'\n• '));
      end if;
      perform public.telegram_send(lk.chat_id, v_msg);
      insert into public.telegram_send_log (sent_on, chat_id, kind, username) values (d, lk.chat_id, 'hw_eve', r.username) on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;

  -- (b) 2 gün sonra teslim: veliye erken hatırlatma (yalnızca henüz yapılmamışlar)
  for r in
    select p.username, coalesce(p.full_name, p.username) as full_name,
           array_agg(format('%s: %s%s (teslim %s)', h.subject,
                            coalesce((select b.title || ' • ' from public.books b where b.id = h.book_id), ''),
                            h.title, to_char(h.due_date, 'DD.MM')) order by h.subject) as items
    from public.profiles p
    join public.book_homeworks h on public.student_in_audience(p.username, h.track, h.branch, h.student_username)
    left join public.homework_status s on s.homework_id = h.id and s.student_username = p.username
    where p.role = 'student' and h.due_date = d + 2 and not coalesce(s.done, false)
    group by p.username, p.full_name
  loop
    for lk in
      select l.chat_id from public.telegram_links l
      where l.username = r.username and l.active and l.role = 'parent'
        and not exists (select 1 from public.telegram_send_log g
                        where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'hw_early' and g.username = r.username)
    loop
      perform public.telegram_send(lk.chat_id, format(
        E'👪 Sayın Veli, ön hatırlatma:\n\n%s için 2 gün sonra teslim edilecek ve henüz yapılmamış ödevler:\n• %s\n\nÇalışmasını şimdiden planlamasına destek olabilirsiniz. Yaptığında uygulamada fotoğrafını görüp "Veli olarak kontrol ettim" ile onaylayabilirsiniz.',
        r.full_name, array_to_string(r.items, E'\n• ')));
      insert into public.telegram_send_log (sent_on, chat_id, kind, username) values (d, lk.chat_id, 'hw_early', r.username) on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;

  -- (c) Öğretmene: teslim tarihi gelmiş ama kontrol edilmemiş ödevler
  for r in
    select h.created_by as teacher,
           array_agg(format('%s • %s (%s): %s öğrenci', coalesce(nullif(h.branch, ''), h.track), h.title, h.subject, x.unchecked) order by h.due_date) as items,
           sum(x.unchecked) as total
    from public.book_homeworks h
    cross join lateral (
      select count(*) as unchecked from public.profiles p
      where p.role = 'student' and public.student_in_audience(p.username, h.track, h.branch, h.student_username)
        and not exists (select 1 from public.homework_status s where s.homework_id = h.id and s.student_username = p.username and s.teacher_status is not null)
    ) x
    where h.due_date <= d and h.due_date >= d - 14 and x.unchecked > 0 and coalesce(h.created_by, '') <> ''
    group by h.created_by
  loop
    for lk in select l.chat_id from public.telegram_links l
              where l.role = 'teacher' and l.active and lower(l.username) = lower(r.teacher)
                and not exists (select 1 from public.telegram_send_log g where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'hw_uncheck' and g.username = '')
    loop
      perform public.telegram_send(lk.chat_id,
        format(E'✅ Kontrol bekleyen ödevler (%s öğrenci kaydı):\n• %s\n\nUygulamada Ödev Planı › Kontrol Et › Sınıf listesi ile hızlıca işaretleyebilirsiniz.',
               r.total, array_to_string(r.items[1:20], E'\n• ')));
      insert into public.telegram_send_log (sent_on, chat_id, kind, username) values (d, lk.chat_id, 'hw_uncheck', '') on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;

  -- (d) Mentöre: son 2 ödevini üst üste yapmayan öğrenciler
  for r in
    with due as (
      select p.username, coalesce(p.full_name, p.username) as full_name, h.subject, h.title, h.due_date,
             (s.teacher_status = 'missing' or (s.teacher_status is null and not coalesce(s.done, false))) as failed,
             row_number() over (partition by p.username order by h.due_date desc, h.created_at desc) as rn
      from public.profiles p
      join public.book_homeworks h on public.student_in_audience(p.username, h.track, h.branch, h.student_username)
      left join public.homework_status s on s.homework_id = h.id and s.student_username = p.username
      where p.role = 'student' and h.due_date < d and h.due_date >= d - 30
    )
    select username, full_name, array_agg(subject || ' – ' || title order by due_date desc) as items
    from due where rn <= 3
    group by username, full_name
    having bool_and(failed) filter (where rn <= 2) and count(*) filter (where rn <= 2) = 2
       and max(due_date) filter (where rn = 1) = d - 1   -- yalnızca yeni oluşan durumda bir kez
  loop
    v_sent := v_sent + public.telegram_notify_mentor(r.username, 'hw_streak',
      format(E'⚠️ Ödev uyarısı: %s son ödevlerini üst üste yapmadı.\n• %s\n\nÖğrenci ve veliyle kısa bir görüşme iyi olabilir.',
             r.full_name, array_to_string(r.items[1:3], E'\n• ')));
  end loop;

  return format('%s ödev mesajı gönderildi.', v_sent);
end $$;

-- Erişim izni (RLS politikaları ayrıca uygulanır)
grant select, insert, update, delete on public.hw_templates to authenticated;
