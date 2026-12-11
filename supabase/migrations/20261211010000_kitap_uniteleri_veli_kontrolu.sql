-- =====================================================================
-- KİTAP ÜNİTELERİ • VELİ KONTROLÜ • ÖDEV ÖNCESİ GECE HATIRLATMASI (öğrenci + veli)
-- =====================================================================
alter table public.books          add column if not exists units jsonb not null default '[]'::jsonb;
alter table public.book_homeworks add column if not exists unit  text  not null default '';
alter table public.homework_status
  add column if not exists parent_checked    boolean not null default false,
  add column if not exists parent_checked_at timestamptz;

-- Her akşam 20:30 TSİ: yarın kontrol edilecek ödevler → öğrenciye ve veliye;
-- geciken ödevler → ödevi veren öğretmene.
create or replace function public.telegram_homework_run() returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  d   date := public.today_tr();
  r   record;
  lk  record;
  v_sent int := 0;
  v_msg text;
begin
  if coalesce(public.telegram_token(), '') = '' then return 'Bot anahtarı yok.'; end if;

  for r in
    select p.username,
           coalesce(p.full_name, p.username) as full_name,
           split_part(coalesce(p.full_name, p.username), ' ', 1) as first_name,
           array_agg(format('%s: %s%s%s', h.subject,
                            coalesce((select b.title || ' • ' from public.books b where b.id = h.book_id), ''),
                            h.title,
                            case when coalesce(s.done, false) then ' ✅' else ' ⬜' end) order by h.subject) as items,
           count(*) filter (where not coalesce(s.done, false)) as open_n,
           count(*) as total_n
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
        v_msg := format(E'📋 Merhaba %s! Yarın kontrol edilecek ödevlerin:\n• %s\n\n%s ödev henüz işaretlenmemiş. Bitirdiklerini uygulamada "Ödev" sekmesinden işaretle ✅',
                        r.first_name, array_to_string(r.items, E'\n• '), r.open_n);
      else
        v_msg := format(E'👪 Sayın Veli,\n\n%s için yarın öğretmen kontrolü yapılacak ödevler:\n• %s\n\n(✅ öğrenci yaptı olarak işaretledi, ⬜ henüz işaretlemedi)\n\nBu akşam birlikte kontrol edip uygulamada "Veli olarak kontrol ettim" düğmesine basmanız öğretmene de bilgi verir. Teşekkürler.',
                        r.full_name, array_to_string(r.items, E'\n• '));
      end if;
      perform public.telegram_send(lk.chat_id, v_msg);
      insert into public.telegram_send_log (sent_on, chat_id, kind, username) values (d, lk.chat_id, 'hw_eve', r.username) on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;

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

-- 18:30 yerine 20:30 TSİ (17:30 UTC)
select cron.schedule('telegram-odev-takip', '30 17 * * *', 'select public.telegram_homework_run();');

notify pgrst, 'reload schema';
