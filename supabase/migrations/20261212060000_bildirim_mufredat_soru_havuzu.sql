-- =====================================================================
-- Aşama 4: Telefon bildirimi (Web Push), müfredat takibi, soru havuzu
-- =====================================================================

-- ---------- 1) Web Push ----------
-- Her cihaz, telegram_links tablosunda çok küçük (negatif) bir "sanal sohbet no" ile
-- yer alır. Böylece mevcut tüm Telegram bildirimleri hiçbir değişiklik olmadan
-- telefona da bildirim olarak gider: telegram_send() bu numarayı görünce
-- mesajı push kuyruğuna yazar.
create sequence if not exists public.push_chat_seq start 1;

create table if not exists public.push_devices (
  chat_id     bigint primary key,
  endpoint    text not null unique,
  p256dh      text not null,
  auth        text not null,
  user_agent  text not null default '',
  created_at  timestamptz not null default now(),
  last_ok_at  timestamptz,
  fail_count  int not null default 0
);
alter table public.push_devices enable row level security;   -- yalnızca sunucu erişir

create table if not exists public.push_outbox (
  id          bigserial primary key,
  chat_id     bigint not null,
  title       text not null,
  body        text not null default '',
  created_at  timestamptz not null default now(),
  claimed_at  timestamptz,
  sent_at     timestamptz,
  error       text
);
create index if not exists push_outbox_pending on public.push_outbox (created_at) where sent_at is null;
alter table public.push_outbox enable row level security;

create table if not exists public.push_vapid (
  id          int primary key default 1 check (id = 1),
  public_key  text not null,
  private_key text not null,
  created_at  timestamptz not null default now()
);
alter table public.push_vapid enable row level security;

-- Sunucu içi gizli anahtar (değeri kimse görmeden Vault'ta üretilir)
do $$
begin
  if not exists (select 1 from vault.secrets where name = 'push_internal_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'push_internal_secret', 'push-send iç çağrı anahtarı');
  end if;
end $$;

create or replace function public.push_internal_secret()
returns text language sql stable security definer set search_path = public as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'push_internal_secret' limit 1
$$;
revoke all on function public.push_internal_secret() from public, anon, authenticated;

create or replace function public.is_push_chat(p bigint)
returns boolean language sql immutable as $$ select p <= -8000000000000000000 $$;

-- Kuyruktaki işleri push-send fonksiyonuna haber ver
create or replace function public.push_kick()
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform net.http_post(
    url     := 'https://ttrindzvjrwmypjttlyg.supabase.co/functions/v1/push-send',
    body    := jsonb_build_object('action', 'flush'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', public.push_internal_secret())
  );
end $$;
revoke all on function public.push_kick() from public, anon, authenticated;

create or replace function public.trg_push_outbox_kick()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform public.push_kick();
  return null;
exception when others then return null;
end $$;
drop trigger if exists push_outbox_kick on public.push_outbox;
create trigger push_outbox_kick after insert on public.push_outbox
  for each statement execute function public.trg_push_outbox_kick();

-- telegram_send: sanal numaralar push kuyruğuna gider
create or replace function public.telegram_send(p_chat_id bigint, p_text text)
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare
  v_token text;
  v_first text;
  v_rest  text;
begin
  if public.is_push_chat(p_chat_id) then
    v_first := split_part(coalesce(p_text, ''), E'\n', 1);
    v_rest  := btrim(substr(coalesce(p_text, ''), length(v_first) + 1), E'\n ');
    insert into public.push_outbox (chat_id, title, body)
    values (p_chat_id, left(coalesce(nullif(v_first, ''), 'Öğrenci Takip'), 120), left(v_rest, 1500));
    return null;
  end if;
  v_token := public.telegram_token();
  if coalesce(v_token, '') = '' then
    return null;
  end if;
  return net.http_post(
    url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    body    := jsonb_build_object('chat_id', p_chat_id, 'text', left(p_text, 4000), 'disable_web_page_preview', true),
    headers := '{"Content-Type": "application/json"}'::jsonb
  );
end $$;

-- Uygulamanın çağırdığı kayıt / silme
create or replace function public.push_register(p_endpoint text, p_p256dh text, p_auth text, p_role text, p_ua text default '')
returns text language plpgsql security definer set search_path = public as $$
declare
  v_user text := public.my_username();
  v_my   text := public.my_role();
  v_chat bigint;
begin
  if v_user is null then raise exception 'Oturum yok.'; end if;
  if not ((v_my = 'teacher' and p_role = 'teacher') or (v_my = 'student' and p_role in ('student', 'parent'))) then
    raise exception 'Geçersiz rol.';
  end if;
  if coalesce(p_endpoint, '') !~ '^https://' or length(p_endpoint) > 1000 or coalesce(p_p256dh, '') = '' or coalesce(p_auth, '') = '' then
    raise exception 'Geçersiz abonelik.';
  end if;
  select chat_id into v_chat from public.push_devices where endpoint = p_endpoint;
  if v_chat is null then
    v_chat := -8000000000000000000 - nextval('public.push_chat_seq');
    insert into public.push_devices (chat_id, endpoint, p256dh, auth, user_agent)
    values (v_chat, p_endpoint, p_p256dh, p_auth, left(coalesce(p_ua, ''), 200));
  else
    update public.push_devices set p256dh = p_p256dh, auth = p_auth, fail_count = 0, user_agent = left(coalesce(p_ua, ''), 200) where chat_id = v_chat;
  end if;
  insert into public.telegram_links (chat_id, username, role, chat_name, active, linked_at)
  values (v_chat, v_user, p_role, '📱 Telefon bildirimi', true, now())
  on conflict (chat_id, username, role) do update set active = true, linked_at = now(), chat_name = excluded.chat_name;
  return 'ok';
end $$;

create or replace function public.push_unregister(p_endpoint text, p_role text)
returns text language plpgsql security definer set search_path = public as $$
declare v_chat bigint;
begin
  select chat_id into v_chat from public.push_devices where endpoint = p_endpoint;
  if v_chat is null then return 'yok'; end if;
  update public.telegram_links set active = false
   where chat_id = v_chat and username = public.my_username() and role = p_role;
  return 'ok';
end $$;

create or replace function public.push_test()
returns text language plpgsql security definer set search_path = public as $$
declare lk record; n int := 0;
begin
  for lk in select l.chat_id from public.telegram_links l
            where l.active and l.username = public.my_username() and public.is_push_chat(l.chat_id) loop
    perform public.telegram_send(lk.chat_id, E'🔔 Deneme bildirimi\nBu cihazda bildirimler açık. Ödev, mesaj ve hatırlatmalar buraya da gelecek.');
    n := n + 1;
  end loop;
  return n::text;
end $$;

-- Sunucunun (push-send) kullandığı kuyruk fonksiyonları
create or replace function public.push_claim(p_limit int default 200)
returns table (id bigint, chat_id bigint, title text, body text, endpoint text, p256dh text, auth text)
language sql security definer set search_path = public as $$
  with c as (
    update public.push_outbox o set claimed_at = now()
     where o.id in (select x.id from public.push_outbox x
                     where x.sent_at is null and (x.claimed_at is null or x.claimed_at < now() - interval '5 minutes')
                     order by x.id limit p_limit for update skip locked)
    returning o.id, o.chat_id, o.title, o.body
  )
  select c.id, c.chat_id, c.title, c.body, d.endpoint, d.p256dh, d.auth
    from c left join public.push_devices d on d.chat_id = c.chat_id
$$;
create or replace function public.push_done(p_id bigint, p_ok boolean, p_gone boolean, p_error text)
returns void language plpgsql security definer set search_path = public as $$
declare v_chat bigint;
begin
  update public.push_outbox set sent_at = now(), error = case when p_ok then null else left(p_error, 300) end
   where id = p_id returning chat_id into v_chat;
  if p_ok then
    update public.push_devices set last_ok_at = now(), fail_count = 0 where chat_id = v_chat;
  elsif p_gone then
    update public.telegram_links set active = false where chat_id = v_chat;
    update public.push_devices set fail_count = fail_count + 100 where chat_id = v_chat;
  else
    update public.push_devices set fail_count = fail_count + 1 where chat_id = v_chat;
  end if;
end $$;
revoke all on function public.push_claim(int) from public, anon, authenticated;
revoke all on function public.push_done(bigint, boolean, boolean, text) from public, anon, authenticated;
grant execute on function public.push_register(text, text, text, text, text) to authenticated;
grant execute on function public.push_unregister(text, text) to authenticated;
grant execute on function public.push_test() to authenticated;

-- Kalan işler için yedek tetik (2 dakikada bir, yalnızca bekleyen iş varsa)
create or replace function public.push_cron_flush()
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.push_outbox where sent_at is null) then
    perform public.push_kick();
  end if;
  delete from public.push_outbox where sent_at < now() - interval '14 days';
end $$;
select cron.unschedule(jobid) from cron.job where jobname = 'push-flush';
select cron.schedule('push-flush', '*/2 * * * *', 'select public.push_cron_flush()');

-- ---------- 2) Müfredat takibi ----------
create table if not exists public.curriculum_progress (
  id               uuid primary key default gen_random_uuid(),
  branch           text not null,
  subject          text not null,
  topic            text not null,
  covered_on       date not null default public.today_tr(),
  teacher_username text not null default '',
  note             text not null default '',
  created_at       timestamptz not null default now(),
  unique (branch, subject, topic)
);
alter table public.curriculum_progress enable row level security;
drop policy if exists cur_select on public.curriculum_progress;
create policy cur_select on public.curriculum_progress for select to authenticated using (
  public.is_teacher() or branch = (select p.branch from public.profiles p where p.auth_id = auth.uid() limit 1));
drop policy if exists cur_write on public.curriculum_progress;
create policy cur_write on public.curriculum_progress for insert to authenticated with check (public.can_teach_in(subject, branch));
drop policy if exists cur_update on public.curriculum_progress;
create policy cur_update on public.curriculum_progress for update to authenticated using (public.can_teach_in(subject, branch)) with check (public.can_teach_in(subject, branch));
drop policy if exists cur_delete on public.curriculum_progress;
create policy cur_delete on public.curriculum_progress for delete to authenticated using (public.can_teach_in(subject, branch));
grant select, insert, update, delete on public.curriculum_progress to authenticated;

-- ---------- 3) Soru havuzu (benzer soru önerisi) ----------
create table if not exists public.practice_items (
  id          uuid primary key default gen_random_uuid(),
  track       text not null check (track in ('ORTA', 'LGS', 'LISE', 'YKS')),
  grade       smallint,
  subject     text not null,
  topic       text not null,
  title       text not null default '',
  body        text not null,
  choices     text not null default '',
  answer      text not null default '',
  solution    text not null default '',
  level       smallint not null default 2 check (level between 1 and 3),
  created_by  text not null default '',
  created_at  timestamptz not null default now()
);
create index if not exists practice_items_topic on public.practice_items (track, subject, topic);
alter table public.practice_items enable row level security;
drop policy if exists pi_select on public.practice_items;
create policy pi_select on public.practice_items for select to authenticated using (
  public.is_teacher() or track = (select coalesce(p.track, 'LGS') from public.profiles p where p.auth_id = auth.uid() limit 1));
drop policy if exists pi_insert on public.practice_items;
create policy pi_insert on public.practice_items for insert to authenticated with check (
  public.can_teach_subject(subject) and lower(created_by) = lower(public.my_username()));
drop policy if exists pi_update on public.practice_items;
create policy pi_update on public.practice_items for update to authenticated using (
  public.is_super_admin() or lower(created_by) = lower(public.my_username()));
drop policy if exists pi_delete on public.practice_items;
create policy pi_delete on public.practice_items for delete to authenticated using (
  public.is_super_admin() or lower(created_by) = lower(public.my_username()));
grant select, insert, update, delete on public.practice_items to authenticated;

-- Öğrencinin çözdüğü önerilen sorular
create table if not exists public.practice_attempts (
  item_id          uuid not null references public.practice_items(id) on delete cascade,
  student_username text not null,
  correct          boolean,
  created_at       timestamptz not null default now(),
  primary key (item_id, student_username)
);
alter table public.practice_attempts enable row level security;
drop policy if exists pa_select on public.practice_attempts;
create policy pa_select on public.practice_attempts for select to authenticated using (
  student_username = public.my_username() or public.is_teacher());
drop policy if exists pa_insert on public.practice_attempts;
create policy pa_insert on public.practice_attempts for insert to authenticated with check (
  student_username = public.my_username() and public.my_role() = 'student');
drop policy if exists pa_update on public.practice_attempts;
create policy pa_update on public.practice_attempts for update to authenticated using (student_username = public.my_username());
grant select, insert, update on public.practice_attempts to authenticated;

do $$ begin
  begin alter publication supabase_realtime add table public.curriculum_progress; exception when others then null; end;
  begin alter publication supabase_realtime add table public.practice_items; exception when others then null; end;
end $$;

-- Sunucu (service_role) erişimi
grant select, insert, update on public.push_vapid to service_role;
grant execute on function public.push_claim(int), public.push_done(bigint, boolean, boolean, text), public.push_internal_secret() to service_role;
