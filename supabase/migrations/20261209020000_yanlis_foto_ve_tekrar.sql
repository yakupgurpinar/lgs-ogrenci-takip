-- =====================================================================
-- YANLIŞ SORU DEFTERİ: FOTOĞRAF DEPOSU + TELEGRAM TEKRAR HATIRLATMASI
-- =====================================================================

-- 1) Gizli fotoğraf deposu (öğrenci klasörü = kullanıcı adı)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('mistake-photos', 'mistake-photos', false, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Öğrenci (ve aynı hesapla giren veli) yalnızca kendi klasörünü görür/yükler/siler;
-- mentör öğretmen ve süper admin öğrencinin fotoğraflarını görebilir ve silebilir.
create policy "mistake_photos_select" on storage.objects for select to authenticated
  using (bucket_id = 'mistake-photos'
         and ((storage.foldername(name))[1] = public.my_username()
              or public.can_manage_student((storage.foldername(name))[1])));

create policy "mistake_photos_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'mistake-photos'
              and (storage.foldername(name))[1] = public.my_username()
              and public.my_role() = 'student');

create policy "mistake_photos_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'mistake-photos'
         and ((storage.foldername(name))[1] = public.my_username()
              or public.can_manage_student((storage.foldername(name))[1])));

-- 2) Ayar: tekrar hatırlatmaları açık/kapalı
alter table public.telegram_settings
  add column if not exists review_alerts boolean not null default true;

-- 3) Bugün tekrar zamanı gelen yanlışlar (1. / 7. / 21. gün)
create or replace function public.student_due_reviews(p_username text)
returns text[]
language sql stable security definer set search_path = public as $$
  with items as (
    select e,
           case when coalesce(e->>'addedAt', '') ~ '^\d{4}-\d{2}-\d{2}$' then (e->>'addedAt')::date end as added,
           case
             when not coalesce((e->>'d1')::boolean, false)  then 1
             when not coalesce((e->>'d7')::boolean, false)  then 7
             when not coalesce((e->>'d21')::boolean, false) then 21
           end as stage
    from public.student_coaching c,
         jsonb_array_elements(case when jsonb_typeof(c.mistake_reviews) = 'array' then c.mistake_reviews else '[]'::jsonb end) e
    where c.student_username = p_username
  )
  select coalesce(array_agg(format('%s – %s (%s. gün tekrarı)', e->>'subject', e->>'topic', stage) order by added), '{}')
  from items
  where stage is not null and added is not null and added + stage <= public.today_tr()
$$;
revoke all on function public.student_due_reviews(text) from public, anon, authenticated;

-- 4) Akşam çalışması: tekrar hatırlatmaları eklendi
create or replace function public.telegram_daily_run(p_test boolean default false)
returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  s          public.telegram_settings;
  d          date := public.today_tr();
  d_txt      text := to_char(public.today_tr(), 'DD.MM.YYYY');
  r          record;
  lk         record;
  v_goal     int;
  v_first    text;
  v_msg      text;
  v_sent     int := 0;
  v_students int := 0;
  v_met      int := 0;
  missing    text[] := '{}';
  low        text[] := '{}';
  v_due      text[];
  v_rev_stu  int := 0;
  v_rev_tot  int := 0;
begin
  if coalesce(public.telegram_token(), '') = '' then
    return 'Bot anahtarı (telegram_bot_token) Vault''ta bulunamadı.';
  end if;
  select * into s from public.telegram_settings where id = 1;

  for r in
    select p.username, coalesce(p.full_name, p.username) as full_name, coalesce(p.branch, '-') as branch,
           coalesce(p.track, 'LGS') as track, public.student_total_today(p.username) as total
    from public.profiles p
    where p.role = 'student'
    order by p.branch, p.full_name
  loop
    v_students := v_students + 1;
    v_goal := case when r.track = 'YKS' then s.yks_goal else s.lgs_goal end;
    if r.total >= v_goal then
      v_met := v_met + 1;
      continue;
    end if;
    if r.total = 0 then
      missing := missing || format('%s (%s)', r.full_name, r.branch);
    elsif r.total < v_goal / 2.0 then
      low := low || format('%s (%s): %s/%s', r.full_name, r.branch, r.total, v_goal);
    else
      continue;   -- hedefin yarısını geçmiş: uyarı yok
    end if;

    if p_test then
      continue;
    end if;

    v_first := split_part(r.full_name, ' ', 1);
    for lk in
      select l.chat_id, l.role
      from public.telegram_links l
      where l.username = r.username and l.active
        and ((l.role = 'parent' and s.parent_alerts) or (l.role = 'student' and s.student_alerts))
        and not exists (
          select 1 from public.telegram_send_log g
          where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'alert' and g.username = r.username
        )
    loop
      if lk.role = 'parent' then
        v_msg := case when r.total = 0
          then format(E'📚 Sayın Veli,\n\n%s bugün (%s) henüz soru kaydı girmedi.\nGünlük hedefi: %s soru.\n\nKısa bir hatırlatma yapmanız yeterli olacaktır. İyi akşamlar dileriz.\n— Yakup Gürpınar', r.full_name, d_txt, v_goal)
          else format(E'📚 Sayın Veli,\n\n%s bugün (%s) %s soru çözdü; günlük hedefin (%s) yarısının altında kaldı.\n\nDesteğiniz için teşekkürler. İyi akşamlar dileriz.\n— Yakup Gürpınar', r.full_name, d_txt, r.total, v_goal)
        end;
      else
        v_msg := case when r.total = 0
          then format(E'⏰ Merhaba %s!\n\nBugünkü soru kaydını henüz girmedin. Hedefin %s soru.\nHâlâ vaktin var — küçük bir adım bile seriyi korur 💪', v_first, v_goal)
          else format(E'⏰ Merhaba %s!\n\nBugün %s soru girdin, hedefin %s. Biraz daha gayretle hedefe yaklaşabilirsin 💪', v_first, r.total, v_goal)
        end;
      end if;
      perform public.telegram_send(lk.chat_id, v_msg);
      insert into public.telegram_send_log (sent_on, chat_id, kind, username)
      values (d, lk.chat_id, 'alert', r.username)
      on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;

  -- Yanlış defteri tekrar hatırlatması (1. / 7. / 21. gün) — öğrenciye
  for r in
    select p.username, coalesce(p.full_name, p.username) as full_name
    from public.profiles p
    where p.role = 'student'
  loop
    v_due := public.student_due_reviews(r.username);
    if coalesce(array_length(v_due, 1), 0) = 0 then
      continue;
    end if;
    v_rev_stu := v_rev_stu + 1;
    v_rev_tot := v_rev_tot + array_length(v_due, 1);
    if p_test or not (s.review_alerts and s.student_alerts) then
      continue;
    end if;
    v_first := split_part(r.full_name, ' ', 1);
    for lk in
      select l.chat_id
      from public.telegram_links l
      where l.username = r.username and l.active and l.role = 'student'
        and not exists (
          select 1 from public.telegram_send_log g
          where g.sent_on = d and g.chat_id = l.chat_id and g.kind = 'review' and g.username = r.username
        )
    loop
      v_msg := format(E'🔁 Merhaba %s!\n\nBugün tekrar zamanı gelen %s yanlışın var:\n• %s%s\n\nÇözünce uygulamada "Hedef, Tekrar & Check-in" sekmesinden işaretlemeyi unutma ✅',
        v_first, array_length(v_due, 1),
        array_to_string(v_due[1:8], E'\n• '),
        case when array_length(v_due, 1) > 8 then format(E'\n… ve %s tane daha', array_length(v_due, 1) - 8) else '' end);
      perform public.telegram_send(lk.chat_id, v_msg);
      insert into public.telegram_send_log (sent_on, chat_id, kind, username)
      values (d, lk.chat_id, 'review', r.username)
      on conflict do nothing;
      v_sent := v_sent + 1;
    end loop;
  end loop;

  -- Öğretmen akşam özeti
  if s.teacher_summary or p_test then
    v_msg := format(E'📊 %s Akşam Özeti%s\nÖğrenci sayısı: %s\n✅ Hedefi tutturan: %s\n\n⏱️ Kayıt girmeyen (%s):\n%s\n\n⚠️ Hedefin yarısının altında (%s):\n%s\n\n🔁 Bugün yanlış tekrarı bekleyen: %s öğrencide %s konu',
      d_txt,
      case when p_test then ' (TEST)' else '' end,
      v_students, v_met,
      coalesce(array_length(missing, 1), 0),
      case when coalesce(array_length(missing, 1), 0) = 0 then 'Yok 🎉'
           else '• ' || array_to_string(missing[1:40], E'\n• ')
                || case when array_length(missing, 1) > 40 then format(E'\n… ve %s öğrenci daha', array_length(missing, 1) - 40) else '' end
      end,
      coalesce(array_length(low, 1), 0),
      case when coalesce(array_length(low, 1), 0) = 0 then 'Yok'
           else '• ' || array_to_string(low[1:40], E'\n• ')
                || case when array_length(low, 1) > 40 then format(E'\n… ve %s öğrenci daha', array_length(low, 1) - 40) else '' end
      end,
      v_rev_stu, v_rev_tot);
    for lk in
      select distinct l.chat_id from public.telegram_links l where l.role = 'teacher' and l.active
    loop
      if p_test or not exists (
        select 1 from public.telegram_send_log g
        where g.sent_on = d and g.chat_id = lk.chat_id and g.kind = 'summary' and g.username = ''
      ) then
        perform public.telegram_send(lk.chat_id, v_msg);
        if not p_test then
          insert into public.telegram_send_log (sent_on, chat_id, kind, username)
          values (d, lk.chat_id, 'summary', '') on conflict do nothing;
        end if;
        v_sent := v_sent + 1;
      end if;
    end loop;
  end if;

  return format('%s mesaj gönderildi (%s öğrenci, %s kayıt girmeyen, %s hedefin yarısının altında).',
                v_sent, v_students, coalesce(array_length(missing, 1), 0), coalesce(array_length(low, 1), 0));
end $$;

revoke all on function public.telegram_daily_run(boolean) from public, anon, authenticated;
