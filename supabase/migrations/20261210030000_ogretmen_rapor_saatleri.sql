-- Öğretmen raporu: (send_hour-1):15 ara rapor, send_hour:15 gün sonu raporu (varsayılan 21:15 ve 22:15 TSİ).
-- Her öğretmen kendi mentörlüğündeki öğrencileri; Süper Admin tüm öğrencileri görür.
create or replace function public.telegram_teacher_report(p_final boolean default false, p_test boolean default false)
returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  s        public.telegram_settings;
  d        date := public.today_tr();
  d_txt    text := to_char(public.today_tr(), 'DD.MM.YYYY');
  v_kind   text := case when p_final then 'report2' else 'report1' end;
  t        record;
  r        record;
  v_goal   int;
  v_n      int;
  v_met    int;
  v_rev    int;
  missing  text[];
  low      text[];
  mid      text[];
  v_msg    text;
  v_sent   int := 0;
begin
  if coalesce(public.telegram_token(), '') = '' then return 'Bot anahtarı yok.'; end if;
  select * into s from public.telegram_settings where id = 1;
  if not coalesce(s.teacher_summary, true) and not p_test then return 'Öğretmen özeti kapalı.'; end if;

  for t in
    select distinct l.chat_id, p.username, coalesce(p.is_super_admin, false) as sa
    from public.telegram_links l
    join public.profiles p on p.username = l.username and p.role = 'teacher'
    where l.role = 'teacher' and l.active
  loop
    if not p_test and exists (select 1 from public.telegram_send_log g
                              where g.sent_on = d and g.chat_id = t.chat_id and g.kind = v_kind and g.username = '') then
      continue;
    end if;
    v_n := 0; v_met := 0; v_rev := 0; missing := '{}'; low := '{}'; mid := '{}';
    for r in
      select p.username, coalesce(p.full_name, p.username) as full_name, coalesce(p.branch, '-') as branch,
             coalesce(p.track, 'LGS') as track, public.student_total_today(p.username) as total
      from public.profiles p
      where p.role = 'student'
        and (t.sa or lower(coalesce(p.mentor_username, '')) = lower(t.username))
      order by p.branch, p.full_name
    loop
      v_n := v_n + 1;
      v_goal := case when r.track = 'YKS' then s.yks_goal else s.lgs_goal end;
      v_rev := v_rev + coalesce(array_length(public.student_due_reviews(r.username), 1), 0);
      if r.total >= v_goal then
        v_met := v_met + 1;
      elsif r.total = 0 then
        missing := missing || format('%s (%s)', r.full_name, r.branch);
      elsif r.total < v_goal / 2.0 then
        low := low || format('%s (%s): %s/%s', r.full_name, r.branch, r.total, v_goal);
      else
        mid := mid || format('%s: %s/%s', r.full_name, r.total, v_goal);
      end if;
    end loop;
    if v_n = 0 then continue; end if;

    v_msg := format(E'%s %s — %s%s\nÖğrenci: %s • ✅ Hedefi tutturan: %s (%%%s)\n\n⏱️ Kayıt girmeyen (%s):\n%s\n\n⚠️ Hedefin yarısının altında (%s):\n%s%s\n\n🔁 Bugün yanlış tekrarı bekleyen: %s konu%s',
      case when p_final then '🌙' else '📊' end,
      case when p_final then 'Gün Sonu Raporu' else 'Ara Rapor' end,
      d_txt, case when p_test then ' (TEST)' else '' end,
      v_n, v_met, round(100.0 * v_met / v_n),
      coalesce(array_length(missing, 1), 0),
      case when coalesce(array_length(missing, 1), 0) = 0 then 'Yok 🎉' else '• ' || array_to_string(missing[1:40], E'\n• ') end,
      coalesce(array_length(low, 1), 0),
      case when coalesce(array_length(low, 1), 0) = 0 then 'Yok' else '• ' || array_to_string(low[1:40], E'\n• ') end,
      case when coalesce(array_length(mid, 1), 0) = 0 then ''
           else format(E'\n\n📈 Yolda (hedefin yarısını geçti, %s):\n• %s', array_length(mid, 1), array_to_string(mid[1:40], E'\n• ')) end,
      v_rev,
      case when p_final then '' else format(E'\n\nÖğrencilere ilk hatırlatma 21:00''de gitti; son hatırlatma ve veli uyarısı %s:00''te.', lpad(s.send_hour::text, 2, '0')) end);

    perform public.telegram_send(t.chat_id, v_msg);
    if not p_test then
      insert into public.telegram_send_log (sent_on, chat_id, kind, username)
      values (d, t.chat_id, v_kind, '') on conflict do nothing;
    end if;
    v_sent := v_sent + 1;
  end loop;
  return format('%s öğretmen raporu gönderildi.', v_sent);
end $$;
revoke all on function public.telegram_teacher_report(boolean, boolean) from public, anon, authenticated;

-- 22:00 çalışmasındaki eski tek özet yerine 21:15 ve 22:15 raporları gelir.
do $$
declare v_src text;
begin
  v_src := pg_get_functiondef('public.telegram_daily_run(boolean)'::regprocedure);
  if position('if s.teacher_summary or p_test then' in v_src) > 0 then
    v_src := replace(v_src, 'if s.teacher_summary or p_test then', 'if p_test then');
    execute v_src;
  end if;
end $$;

create or replace function public.telegram_apply_schedule_hour(p_hour int)
returns void
language plpgsql volatile security definer set search_path = public, cron as $$
begin
  perform cron.schedule('telegram-aksam-bildirimi', format('0 %s * * *', (p_hour - 3 + 24) % 24), 'select public.telegram_daily_run(false);');
  perform cron.schedule('telegram-ilk-hatirlatma', format('0 %s * * *', (p_hour - 1 - 3 + 24) % 24), 'select public.telegram_first_reminder();');
  perform cron.schedule('telegram-ogretmen-ara-rapor', format('15 %s * * *', (p_hour - 1 - 3 + 24) % 24), 'select public.telegram_teacher_report(false);');
  perform cron.schedule('telegram-ogretmen-gun-sonu', format('15 %s * * *', (p_hour - 3 + 24) % 24), 'select public.telegram_teacher_report(true);');
end $$;

select public.telegram_apply_schedule();
