-- =====================================================================
-- LGS & YKS Takip Sistemi — TELEGRAM OTOMATİK BİLDİRİMLERİ
-- ---------------------------------------------------------------------
-- • Her akşam (varsayılan 21:00 TSİ) kayıt girmeyen / hedefin yarısının altında
--   kalan öğrencinin velisine ve öğrencinin kendisine kişisel mesaj,
--   öğretmen(ler)e akşam özeti gönderir.
-- • Veli / öğrenci / öğretmen uygulamadaki "Telegram'a bağlan" düğmesiyle
--   kendisi katılır (tek kullanımlık, 24 saat geçerli bağlantı kodu).
-- • Bot anahtarı Supabase Vault'ta "telegram_bot_token" adıyla durur; bu
--   dosyada ya da uygulamada hiçbir anahtar yoktur.
-- =====================================================================

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

-- ---------------------------------------------------------------------
-- TABLOLAR
-- ---------------------------------------------------------------------
create table if not exists public.telegram_settings (
  id              int primary key default 1 check (id = 1),
  bot_username    text not null default '',
  send_hour       int  not null default 21 check (send_hour between 0 and 23),
  parent_alerts   boolean not null default true,
  student_alerts  boolean not null default true,
  teacher_summary boolean not null default true,
  lgs_goal        int not null default 80,
  yks_goal        int not null default 150,
  updated_at      timestamptz not null default now()
);
insert into public.telegram_settings (id) values (1) on conflict (id) do nothing;

create table if not exists public.telegram_links (
  chat_id    bigint not null,
  username   text   not null,   -- veli/öğrenci için öğrencinin, öğretmen için kendi kullanıcı adı
  role       text   not null check (role in ('parent', 'student', 'teacher')),
  chat_name  text,
  linked_at  timestamptz not null default now(),
  active     boolean not null default true,
  primary key (chat_id, username, role)
);

create table if not exists public.telegram_link_codes (
  code       text primary key,
  username   text not null,
  role       text not null check (role in ('parent', 'student', 'teacher')),
  created_at timestamptz not null default now(),
  used_at    timestamptz
);

create table if not exists public.telegram_send_log (
  id         bigint generated always as identity primary key,
  sent_on    date   not null,
  chat_id    bigint not null,
  kind       text   not null,          -- alert | summary
  username   text   not null default '',
  created_at timestamptz not null default now(),
  unique (sent_on, chat_id, kind, username)
);

-- ---------------------------------------------------------------------
-- ERİŞİM (RLS)
-- ---------------------------------------------------------------------
alter table public.telegram_settings   enable row level security;
alter table public.telegram_links      enable row level security;
alter table public.telegram_link_codes enable row level security;
alter table public.telegram_send_log   enable row level security;

grant select, update on table public.telegram_settings to authenticated;
grant select, update on table public.telegram_links to authenticated;
grant select on table public.telegram_send_log to authenticated;
grant select, insert, update, delete on table
  public.telegram_settings, public.telegram_links, public.telegram_link_codes, public.telegram_send_log
  to service_role;

create policy tg_settings_select on public.telegram_settings
  for select to authenticated using (true);
create policy tg_settings_update on public.telegram_settings
  for update to authenticated using (public.is_super_admin()) with check (public.is_super_admin());

-- Bağlantıyı yalnızca sahibi (öğrenci hesabı = öğrenci/veli) ve öğretmenler görür; sahibi kapatabilir
create policy tg_links_select on public.telegram_links
  for select to authenticated using (username = public.my_username() or public.is_teacher());
create policy tg_links_update on public.telegram_links
  for update to authenticated
  using (username = public.my_username() or public.is_super_admin())
  with check (username = public.my_username() or public.is_super_admin());

create policy tg_log_select on public.telegram_send_log
  for select to authenticated using (public.is_super_admin());
-- telegram_link_codes: politika yok → yalnızca fonksiyonlar ve sunucu erişir

-- ---------------------------------------------------------------------
-- GİZLİ BİLGİLER (Vault)
-- ---------------------------------------------------------------------
-- Telegram'ın bize gönderdiği isteklerin gerçekten Telegram'dan geldiğini
-- doğrulamak için rastgele bir paylaşılan sır (yalnızca bir kez üretilir).
do $$
begin
  if not exists (select 1 from vault.secrets where name = 'telegram_webhook_secret') then
    perform vault.create_secret(
      replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''),
      'telegram_webhook_secret',
      'Telegram webhook doğrulama sırrı (otomatik üretildi)'
    );
  end if;
end $$;

create or replace function public.telegram_token() returns text
language sql stable security definer set search_path = public, vault as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'telegram_bot_token' limit 1
$$;

create or replace function public.telegram_webhook_secret() returns text
language sql stable security definer set search_path = public, vault as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'telegram_webhook_secret' limit 1
$$;

-- ---------------------------------------------------------------------
-- BAĞLANTI KODU (uygulamadaki "Telegram'a bağlan" düğmesi)
-- ---------------------------------------------------------------------
create or replace function public.create_telegram_link_code(p_role text)
returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  v_me   text := public.my_username();
  v_role text := public.my_role();
  v_code text;
begin
  if v_me is null then
    raise exception 'Önce giriş yapmalısınız.';
  end if;
  if v_role = 'teacher' then
    p_role := 'teacher';
  elsif p_role not in ('parent', 'student') then
    p_role := 'parent';
  end if;
  v_code := substr(replace(gen_random_uuid()::text, '-', ''), 1, 20);
  insert into public.telegram_link_codes (code, username, role) values (v_code, v_me, p_role);
  return v_code;
end $$;

-- ---------------------------------------------------------------------
-- MESAJ GÖNDERME & GECE GÖREVİ
-- ---------------------------------------------------------------------
create or replace function public.telegram_send(p_chat_id bigint, p_text text)
returns bigint
language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_token text := public.telegram_token();
begin
  if coalesce(v_token, '') = '' then
    return null;
  end if;
  return net.http_post(
    url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    body    := jsonb_build_object('chat_id', p_chat_id, 'text', left(p_text, 4000), 'disable_web_page_preview', true),
    headers := '{"Content-Type": "application/json"}'::jsonb
  );
end $$;

-- Bir öğrencinin bugünkü (TSİ) toplam soru sayısı
create or replace function public.student_total_today(p_username text)
returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when v.value ~ '^[0-9]+(\.[0-9]+)?$' then v.value::numeric else 0 end), 0)::int
  from public.daily_logs l
  cross join lateral jsonb_each_text(coalesce(l.counts, '{}'::jsonb)) v
  where l.student_username = p_username
    and l.log_date::text = to_char(public.today_tr(), 'YYYY-MM-DD')
$$;

-- p_test = true → yalnızca öğretmen özetini gönderir (veli/öğrenciye mesaj gitmez, tekrar engeli uygulanmaz)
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

  -- Öğretmen akşam özeti
  if s.teacher_summary or p_test then
    v_msg := format(E'📊 %s Akşam Özeti%s\nÖğrenci sayısı: %s\n✅ Hedefi tutturan: %s\n\n⏱️ Kayıt girmeyen (%s):\n%s\n\n⚠️ Hedefin yarısının altında (%s):\n%s',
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
      end);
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

-- Uygulamadan "Şimdi test özeti gönder" (yalnızca Süper Admin)
create or replace function public.telegram_send_test_summary()
returns text
language plpgsql volatile security definer set search_path = public as $$
begin
  if not public.is_super_admin() then
    raise exception 'Bu işlem yalnızca Süper Admin içindir.';
  end if;
  return public.telegram_daily_run(true);
end $$;

-- ---------------------------------------------------------------------
-- ZAMANLAMA (TSİ = UTC+3, yaz saati uygulaması yok)
-- ---------------------------------------------------------------------
create or replace function public.telegram_apply_schedule()
returns text
language plpgsql volatile security definer set search_path = public, cron as $$
declare
  v_hour int;
  v_utc  int;
begin
  select send_hour into v_hour from public.telegram_settings where id = 1;
  v_utc := (coalesce(v_hour, 21) - 3 + 24) % 24;
  perform cron.schedule('telegram-aksam-bildirimi', format('0 %s * * *', v_utc), 'select public.telegram_daily_run(false);');
  return format('Her gün %s:00 (TSİ) için zamanlandı.', lpad(coalesce(v_hour, 21)::text, 2, '0'));
end $$;

create or replace function public.trg_telegram_settings_changed()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.updated_at := now();
  if tg_op = 'UPDATE' and new.send_hour is distinct from old.send_hour then
    perform public.telegram_apply_schedule_hour(new.send_hour);
  end if;
  return new;
end $$;

create or replace function public.telegram_apply_schedule_hour(p_hour int)
returns void
language plpgsql volatile security definer set search_path = public, cron as $$
begin
  perform cron.schedule('telegram-aksam-bildirimi', format('0 %s * * *', (p_hour - 3 + 24) % 24), 'select public.telegram_daily_run(false);');
end $$;

create trigger trg_telegram_settings_changed
  before update on public.telegram_settings
  for each row execute function public.trg_telegram_settings_changed();

select public.telegram_apply_schedule();

-- ---------------------------------------------------------------------
-- FONKSİYON İZİNLERİ
-- ---------------------------------------------------------------------
revoke execute on function
  public.telegram_token(), public.telegram_webhook_secret(), public.telegram_send(bigint, text),
  public.telegram_daily_run(boolean), public.telegram_apply_schedule(), public.telegram_apply_schedule_hour(int),
  public.trg_telegram_settings_changed(), public.student_total_today(text)
  from public, anon, authenticated;
grant execute on function public.telegram_token(), public.telegram_webhook_secret(), public.student_total_today(text)
  to service_role;
revoke execute on function public.create_telegram_link_code(text), public.telegram_send_test_summary() from public, anon;
grant execute on function public.create_telegram_link_code(text), public.telegram_send_test_summary() to authenticated;

notify pgrst, 'reload schema';
