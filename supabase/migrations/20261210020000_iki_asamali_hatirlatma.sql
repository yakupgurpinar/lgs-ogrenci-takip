-- =====================================================================
-- İKİ AŞAMALI AKŞAM HATIRLATMASI
--   send_hour - 1 (varsayılan 21:00) → öğrenciye ilk hatırlatma (kayıt yok / hedefin altında)
--   send_hour     (varsayılan 22:00) → öğrenciye son hatırlatma + veli uyarısı + tekrar + öğretmen özeti
-- =====================================================================

create or replace function public.telegram_first_reminder()
returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  s       public.telegram_settings;
  d       date := public.today_tr();
  r       record;
  lk      record;
  v_goal  int;
  v_first text;
  v_msg   text;
  v_sent  int := 0;
begin
  if coalesce(public.telegram_token(), '') = '' then
    return 'Bot anahtarı yok.';
  end if;
  select * into s from public.telegram_settings where id = 1;
  if not coalesce(s.student_alerts, true) then
    return 'Öğrenci hatırlatmaları kapalı.';
  end if;

  for r in
    select p.username, coalesce(p.full_name, p.username) as full_name, coalesce(p.track, 'LGS') as track,
           public.student_total_today(p.username) as total
    from public.profiles p
    where p.role = 'student'
  loop
    v_goal := case when r.track = 'YKS' then s.yks_goal else s.lgs_goal end;
    if r.total >= v_goal then
      continue;
    end if;
    v_first := split_part(r.full_name, ' ', 1);
    v_msg := case when r.total = 0
      then format(E'⏰ Merhaba %s!\n\nBugünkü soru kaydını henüz girmedin (hedefin %s soru).\n\n✍️ Hızlıca buraya yazabilirsin: mat 40 fen 30 par 25\nya da uygulamadan girebilirsin. Saat %s:00''te son hatırlatma gelecek.', v_first, v_goal, lpad(s.send_hour::text, 2, '0'))
      else format(E'⏰ Merhaba %s!\n\nBugün %s soru girdin, hedefin %s — %s soru kaldı 💪\n\n✍️ Eklemek için buraya yaz: mat 20 fen 15', v_first, r.total, v_goal, v_goal - r.total)
    end;
    for lk in
      select l.chat_id
      from public.telegram_links l
      where l.username = r.username and l.active and l.role = 'student'
        and not exists (
          select 1 from public.telegram_send_log g
          where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'remind1' and g.username = r.username)
    loop
      perform public.telegram_send(lk.chat_id, v_msg);
      insert into public.telegram_send_log (sent_on, chat_id, kind, username)
      values (d, lk.chat_id, 'remind1', r.username) on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;
  return format('%s ilk hatırlatma gönderildi.', v_sent);
end $$;
revoke all on function public.telegram_first_reminder() from public, anon, authenticated;

-- Zamanlama: send_hour = son gönderim; ilk hatırlatma 1 saat önce (TSİ = UTC+3)
create or replace function public.telegram_apply_schedule_hour(p_hour int)
returns void
language plpgsql volatile security definer set search_path = public, cron as $$
begin
  perform cron.schedule('telegram-aksam-bildirimi', format('0 %s * * *', (p_hour - 3 + 24) % 24), 'select public.telegram_daily_run(false);');
  perform cron.schedule('telegram-ilk-hatirlatma', format('0 %s * * *', (p_hour - 1 - 3 + 24) % 24), 'select public.telegram_first_reminder();');
end $$;

create or replace function public.telegram_apply_schedule()
returns text
language plpgsql volatile security definer set search_path = public, cron as $$
declare
  v_hour int;
begin
  select coalesce(send_hour, 22) into v_hour from public.telegram_settings where id = 1;
  perform public.telegram_apply_schedule_hour(v_hour);
  return format('İlk hatırlatma %s:00, son hatırlatma ve özetler %s:00 (TSİ).',
                lpad(((v_hour + 23) % 24)::text, 2, '0'), lpad(v_hour::text, 2, '0'));
end $$;

-- 21:00 ilk hatırlatma, 22:00 son hatırlatma + veli + öğretmen özeti
update public.telegram_settings set send_hour = 22 where id = 1;
select public.telegram_apply_schedule();
