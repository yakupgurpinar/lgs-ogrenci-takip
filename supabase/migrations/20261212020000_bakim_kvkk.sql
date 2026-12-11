-- =========================================================
-- Bakım & KVKK: onay kayıtları, sistem durumu, yedek provası,
-- fotoğraf temizliği zamanlaması, yedeğe yeni tablolar
-- =========================================================

-- 1) KVKK aydınlatma / açık rıza kayıtları
create table if not exists public.consents (
  username    text not null,                       -- öğrenci kullanıcı adı (veli de öğrenci hesabıyla girer)
  role        text not null check (role in ('student', 'parent')),
  version     text not null,
  photo_ok    boolean not null default false,      -- ödev fotoğrafı açık rızası
  notify_ok   boolean not null default false,      -- Telegram bildirimleri / yurt dışı altyapı açık rızası
  accepted_at timestamptz not null default now(),
  primary key (username, role, version)
);
alter table public.consents enable row level security;
create policy consents_select on public.consents for select to authenticated using (username = public.my_username() or public.is_teacher());
create policy consents_insert on public.consents for insert to authenticated with check (username = public.my_username() and public.my_role() = 'student');
create policy consents_update on public.consents for update to authenticated using (username = public.my_username()) with check (username = public.my_username());
grant select, insert, update on public.consents to authenticated;

-- 2) Yedeğe yeni tablolar
create or replace function public.make_backup(p_kind text default 'auto')
returns bigint language plpgsql security definer set search_path = public as $$
declare
  v_id bigint;
  v_payload jsonb;
begin
  if auth.uid() is not null and not public.is_super_admin() then raise exception 'Yalnızca Süper Admin'; end if;
  v_payload := jsonb_build_object(
    'profiles',          coalesce((select jsonb_agg(to_jsonb(p) - 'auth_id') from public.profiles p), '[]'::jsonb),
    'branches',          coalesce((select jsonb_agg(to_jsonb(b)) from public.branches b), '[]'::jsonb),
    'daily_logs',        coalesce((select jsonb_agg(to_jsonb(l)) from public.daily_logs l), '[]'::jsonb),
    'exam_results',      coalesce((select jsonb_agg(to_jsonb(e)) from public.exam_results e), '[]'::jsonb),
    'student_coaching',  coalesce((select jsonb_agg(to_jsonb(c)) from public.student_coaching c), '[]'::jsonb),
    'assignments',       coalesce((select jsonb_agg(to_jsonb(a)) from public.assignments a), '[]'::jsonb),
    'assignment_submissions', coalesce((select jsonb_agg(to_jsonb(s)) from public.assignment_submissions s), '[]'::jsonb),
    'help_requests',     coalesce((select jsonb_agg(to_jsonb(h)) from public.help_requests h), '[]'::jsonb),
    'books',             coalesce((select jsonb_agg(to_jsonb(b)) from public.books b), '[]'::jsonb),
    'book_homeworks',    coalesce((select jsonb_agg(to_jsonb(h)) from public.book_homeworks h), '[]'::jsonb),
    'homework_status',   coalesce((select jsonb_agg(to_jsonb(s)) from public.homework_status s), '[]'::jsonb),
    'hw_templates',      coalesce((select jsonb_agg(to_jsonb(t)) from public.hw_templates t), '[]'::jsonb),
    'class_teachers',    coalesce((select jsonb_agg(to_jsonb(c)) from public.class_teachers c), '[]'::jsonb),
    'consents',          coalesce((select jsonb_agg(to_jsonb(c)) from public.consents c), '[]'::jsonb),
    'app_settings',      coalesce((select jsonb_agg(to_jsonb(x)) from public.app_settings x), '[]'::jsonb));
  insert into public.backups (kind, counts, payload)
  values (p_kind,
          jsonb_build_object(
            'öğrenci', (select count(*) from public.profiles where role = 'student'),
            'günlük kayıt', jsonb_array_length(v_payload->'daily_logs'),
            'deneme', jsonb_array_length(v_payload->'exam_results'),
            'kitap ödevi', jsonb_array_length(v_payload->'book_homeworks'),
            'ödev durumu', jsonb_array_length(v_payload->'homework_status')),
          v_payload)
  returning id into v_id;
  update public.backups set payload = '{}'::jsonb
   where payload <> '{}'::jsonb
     and id not in (select id from public.backups order by created_at desc limit 8);
  return v_id;
end $$;

-- 3) Yedek geri yükleme PROVASI: canlı veriye dokunmadan, yedekteki her tablonun
--    bugünkü tablo yapısına sorunsuz okunabildiğini doğrular.
create or replace function public.backup_restore_test(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_payload jsonb;
  v_created timestamptz;
  k text;
  n_b bigint; n_l bigint;
  res jsonb := '[]'::jsonb;
  all_ok boolean := true;
  err text;
begin
  if not public.is_super_admin() then raise exception 'Yalnızca Süper Admin'; end if;
  select payload, created_at into v_payload, v_created from public.backups where id = p_id;
  if v_payload is null then raise exception 'Yedek bulunamadı.'; end if;
  if v_payload = '{}'::jsonb then
    return jsonb_build_object('ok', false, 'created_at', v_created, 'message', 'Bu eski yedeğin içeriği arşivlenmiş (yalnızca son 8 yedek tam saklanır).', 'tables', '[]'::jsonb);
  end if;
  for k in select jsonb_object_keys(v_payload) order by 1 loop
    err := null; n_b := null; n_l := null;
    if to_regclass('public.' || quote_ident(k)) is null then
      err := 'Tablo artık yok';
    else
      begin
        execute format('select count(*) from jsonb_populate_recordset(null::public.%I, $1)', k) into n_b using coalesce(v_payload->k, '[]'::jsonb);
        execute format('select count(*) from public.%I', k) into n_l;
      exception when others then err := sqlerrm;
      end;
    end if;
    if err is not null then all_ok := false; end if;
    res := res || jsonb_build_array(jsonb_build_object('table', k, 'backup', n_b, 'live', n_l, 'ok', err is null, 'error', err));
  end loop;
  return jsonb_build_object('ok', all_ok, 'created_at', v_created, 'tables', res);
end $$;
revoke execute on function public.backup_restore_test(bigint) from public, anon;

-- 4) Sistem durumu (Süper Admin): gece işleri, bot anahtarı var mı, Telegram hataları, son yedek
create or replace function public.admin_system_status()
returns jsonb language plpgsql security definer set search_path = public, cron, extensions as $$
declare
  v_jobs jsonb; v_err int := 0; v_sent int := 0; v_last_backup timestamptz; v_photos int;
begin
  if not public.is_super_admin() then raise exception 'Yalnızca Süper Admin'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'job', j.jobname, 'schedule', j.schedule, 'active', j.active,
           'last_start', d.start_time, 'last_end', d.end_time, 'status', d.status,
           'message', left(coalesce(d.return_message, ''), 160),
           'fails_7d', (select count(*) from cron.job_run_details x where x.jobid = j.jobid and x.status = 'failed' and x.start_time > now() - interval '7 days'))
         order by j.jobname), '[]'::jsonb)
    into v_jobs
  from cron.job j
  left join lateral (select * from cron.job_run_details r where r.jobid = j.jobid order by r.start_time desc limit 1) d on true;
  begin
    select count(*) filter (where status_code >= 400 or error_msg is not null), count(*) into v_err, v_sent
    from net._http_response where created > now() - interval '24 hours';
  exception when others then v_err := null; v_sent := null;
  end;
  select max(created_at) into v_last_backup from public.backups;
  select count(*) into v_photos from public.homework_status where photo_path is not null;
  return jsonb_build_object(
    'jobs', v_jobs,
    'bot_token_set', coalesce(public.telegram_token(), '') <> '',
    'http_24h', v_sent, 'http_errors_24h', v_err,
    'last_backup', v_last_backup,
    'photos', v_photos,
    'now', now());
end $$;
revoke execute on function public.admin_system_status() from public, anon;

-- 5) 60 günden eski ödev fotoğraflarını her gece sil (edge function "photo-cleanup")
select cron.unschedule('odev-foto-temizligi') where exists (select 1 from cron.job where jobname = 'odev-foto-temizligi');
select cron.schedule('odev-foto-temizligi', '20 0 * * *',
  $c$select net.http_post(url := 'https://ttrindzvjrwmypjttlyg.supabase.co/functions/v1/photo-cleanup',
                          body := '{}'::jsonb, headers := '{"Content-Type": "application/json"}'::jsonb);$c$);  -- 03:20 TSİ

-- RPC erişimi (fonksiyon içinde Süper Admin kontrolü yapılır)
grant execute on function public.admin_system_status() to authenticated;
grant execute on function public.backup_restore_test(bigint) to authenticated;
