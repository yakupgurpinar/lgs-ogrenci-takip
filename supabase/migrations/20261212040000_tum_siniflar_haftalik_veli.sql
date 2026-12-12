-- =========================================================
-- 5.–12. sınıf desteği + haftalık veli raporu
-- Kademeler: ORTA (5–7), LGS (8), LISE (9–11), YKS (12 ve mezun)
-- =========================================================
alter table public.profiles       drop constraint if exists profiles_track_check;
alter table public.profiles       add  constraint profiles_track_check       check (track in ('ORTA', 'LGS', 'LISE', 'YKS'));
alter table public.assignments    drop constraint if exists assignments_track_check;
alter table public.assignments    add  constraint assignments_track_check    check (track in ('ORTA', 'LGS', 'LISE', 'YKS'));
alter table public.books          drop constraint if exists books_track_check;
alter table public.books          add  constraint books_track_check          check (track in ('ORTA', 'LGS', 'LISE', 'YKS'));
alter table public.book_homeworks drop constraint if exists book_homeworks_track_check;
alter table public.book_homeworks add  constraint book_homeworks_track_check check (track in ('ORTA', 'LGS', 'LISE', 'YKS'));
alter table public.hw_templates   drop constraint if exists hw_templates_track_check;
alter table public.hw_templates   add  constraint hw_templates_track_check   check (track in ('ORTA', 'LGS', 'LISE', 'YKS'));

-- Sınıf düzeyi (5–12; 13 = mezun) ve kitapların sınıf düzeyi
alter table public.profiles add column if not exists grade smallint check (grade is null or grade between 5 and 13);
alter table public.books    add column if not exists grade smallint check (grade is null or grade between 5 and 13);

-- Mevcut öğrencilerin sınıf düzeyini şube adından doldur
update public.profiles set grade = case
    when branch ~* 'mezun' then 13
    when substring(branch from '(\d{1,2})') ~ '^\d+$' and substring(branch from '(\d{1,2})')::int between 5 and 12 then substring(branch from '(\d{1,2})')::int
    when track = 'YKS' then 12
    when track = 'LGS' then 8
    else null end
where role = 'student' and grade is null;

-- Günlük soru hedefleri (Telegram hatırlatmaları için)
alter table public.telegram_settings add column if not exists orta_goal int not null default 100;
alter table public.telegram_settings add column if not exists lise_goal int not null default 180;
do $$
declare f text; def text;
begin
  foreach f in array array['telegram_daily_run', 'telegram_first_reminder', 'telegram_teacher_report'] loop
    def := pg_get_functiondef(('public.' || f)::regproc);
    def := replace(def, 'case when r.track = ''YKS'' then s.yks_goal else s.lgs_goal end',
                        'case r.track when ''YKS'' then s.yks_goal when ''LISE'' then s.lise_goal when ''ORTA'' then s.orta_goal else s.lgs_goal end');
    execute def;
  end loop;
end $$;

-- =========================================================
-- Haftalık veli raporu (her pazar 20:00 TSİ, Telegram)
-- =========================================================
create or replace function public.telegram_weekly_parent_report()
returns text language plpgsql security definer set search_path = public as $$
declare
  d   date := public.today_tr();
  d0  date := public.today_tr() - 6;
  s   public.telegram_settings;
  r   record;
  lk  record;
  v_goal int;
  v_sent int := 0;
  v_msg text;
begin
  if coalesce(public.telegram_token(), '') = '' then return 'Bot anahtarı yok.'; end if;
  select * into s from public.telegram_settings where id = 1;
  if s.id is null or not coalesce(s.parent_alerts, true) then return 'Veli bildirimleri kapalı.'; end if;

  for r in
    select p.username, coalesce(p.full_name, p.username) as full_name, coalesce(p.track, 'LGS') as track,
           coalesce((select sum(v.value::numeric) from public.daily_logs l, jsonb_each_text(l.counts) v
                      where l.student_username = p.username and l.log_date::date between d0 and d and v.value ~ '^\d+(\.\d+)?$'), 0)::int as total,
           (select count(distinct l.log_date) from public.daily_logs l where l.student_username = p.username and l.log_date::date between d0 and d) as active_days,
           (select json_agg(x) from (
              select l.log_date, (select coalesce(sum(v.value::numeric), 0) from jsonb_each_text(l.counts) v where v.value ~ '^\d+(\.\d+)?$') as n
              from public.daily_logs l where l.student_username = p.username and l.log_date::date between d0 and d) x) as days,
           (select count(*) from public.book_homeworks h where public.student_in_audience(p.username, h.track, h.branch, h.student_username) and h.due_date between d0 and d) as hw_due,
           (select count(*) from public.book_homeworks h join public.homework_status st on st.homework_id = h.id and st.student_username = p.username
             where public.student_in_audience(p.username, h.track, h.branch, h.student_username) and h.due_date between d0 and d
               and (st.teacher_status = 'complete' or (st.teacher_status is null and st.done))) as hw_done,
           (select count(*) from public.book_homeworks h join public.homework_status st on st.homework_id = h.id and st.student_username = p.username
             where public.student_in_audience(p.username, h.track, h.branch, h.student_username) and h.due_date between d0 and d
               and st.teacher_status in ('partial', 'missing')) as hw_bad,
           (select count(*) from public.book_homeworks h where public.student_in_audience(p.username, h.track, h.branch, h.student_username) and h.due_date between d + 1 and d + 7) as hw_next,
           (select e.exam_name || ': ' || round(e.net_total, 2) || ' net' from public.exam_results e
             where e.student_username = p.username and e.exam_date::date between d0 and d order by e.exam_date desc limit 1) as last_exam
    from public.profiles p
    where p.role = 'student'
      and exists (select 1 from public.telegram_links l where l.username = p.username and l.role = 'parent' and l.active)
  loop
    v_goal := case r.track when 'YKS' then s.yks_goal when 'LISE' then s.lise_goal when 'ORTA' then s.orta_goal else s.lgs_goal end;
    v_msg := format(E'📊 Haftalık Rapor — %s\n(%s – %s)\n\n📝 Toplam soru: %s (günlük ort. %s)\n📅 Kayıt girilen gün: %s/7\n🎯 Günlük hedef (%s) tutturulan gün: %s/7\n📋 Bu haftaki ödevler: %s/%s tamam%s\n🔜 Önümüzdeki 7 gün: %s ödev%s\n\n%s',
      r.full_name, to_char(d0, 'DD.MM'), to_char(d, 'DD.MM'),
      r.total, round(r.total / 7.0), r.active_days,
      v_goal, (select count(*) from json_array_elements(coalesce(r.days, '[]'::json)) x where (x->>'n')::numeric >= v_goal),
      r.hw_done, r.hw_due, case when r.hw_bad > 0 then format(' (⚠️ %s eksik/yapılmadı)', r.hw_bad) else '' end,
      r.hw_next,
      case when r.last_exam is not null then E'\n🧪 Son deneme: ' || r.last_exam else '' end,
      case
        when r.active_days >= 6 and (r.hw_due = 0 or r.hw_done = r.hw_due) then '👏 Harika bir hafta! Emeğini takdir etmeniz motivasyonunu artıracaktır.'
        when r.active_days <= 3 then 'Bu hafta kayıt girilen gün az. Akşamları kısa bir "bugün kaydını girdin mi?" hatırlatması faydalı olur.'
        when r.hw_bad > 0 or r.hw_done < r.hw_due then 'Tamamlanmamış ödevler var; uygulamadan birlikte kontrol edebilirsiniz.'
        else 'İyi gidiyor; düzenini koruması için desteğiniz önemli.' end);
    for lk in select l.chat_id from public.telegram_links l
              where l.username = r.username and l.role = 'parent' and l.active
                and not exists (select 1 from public.telegram_send_log g where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'weekly_parent' and g.username = r.username)
    loop
      perform public.telegram_send(lk.chat_id, v_msg);
      insert into public.telegram_send_log (sent_on, chat_id, kind, username) values (d, lk.chat_id, 'weekly_parent', r.username) on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;
  return format('%s haftalık veli raporu gönderildi.', v_sent);
end $$;
revoke execute on function public.telegram_weekly_parent_report() from public, anon, authenticated;

select cron.unschedule('telegram-haftalik-veli') where exists (select 1 from cron.job where jobname = 'telegram-haftalik-veli');
select cron.schedule('telegram-haftalik-veli', '0 17 * * 0', 'select public.telegram_weekly_parent_report();');  -- Pazar 20:00 TSİ
