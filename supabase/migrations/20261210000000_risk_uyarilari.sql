-- =====================================================================
-- ANLIK RİSK UYARILARI (Telegram → mentör öğretmen)
--  • Deneme neti aynı türde (LGS / TYT / AYT) 2 deneme üst üste düşerse: deneme kaydedilir kaydedilmez
--  • Öğrenci 3 (ve 7) gündür hiç soru kaydı girmediyse: her gün 12:00 TSİ kontrol
-- Mentörün Telegram bağlantısı yoksa Süper Admin'e gider.
-- =====================================================================
alter table public.telegram_settings
  add column if not exists risk_alerts boolean not null default true;

create or replace function public.exam_kind(p_details jsonb)
returns text
language sql immutable set search_path = public as $$
  select case
    when exists (select 1 from jsonb_object_keys(case when jsonb_typeof(p_details) = 'object' then p_details else '{}'::jsonb end) k where k like 'AYT%') then 'AYT'
    when exists (select 1 from jsonb_object_keys(case when jsonb_typeof(p_details) = 'object' then p_details else '{}'::jsonb end) k where k like 'TYT%') then 'TYT'
    else 'LGS'
  end
$$;

create or replace function public.telegram_notify_mentor(p_username text, p_kind text, p_text text)
returns int
language plpgsql volatile security definer set search_path = public as $$
declare
  v_mentor text;
  v_has_mentor_link boolean;
  lk record;
  n int := 0;
  d date := public.today_tr();
  s public.telegram_settings;
begin
  if coalesce(public.telegram_token(), '') = '' then return 0; end if;
  select * into s from public.telegram_settings where id = 1;
  if s.id is null or not coalesce(s.risk_alerts, true) then return 0; end if;

  select lower(coalesce(mentor_username, '')) into v_mentor from public.profiles where username = p_username;
  select exists (select 1 from public.telegram_links l where l.role = 'teacher' and l.active and lower(l.username) = v_mentor)
    into v_has_mentor_link;

  for lk in
    select distinct l.chat_id
    from public.telegram_links l
    join public.profiles t on t.username = l.username
    where l.role = 'teacher' and l.active
      and ((v_has_mentor_link and lower(t.username) = v_mentor)
           or (not v_has_mentor_link and coalesce(t.is_super_admin, false)))
      and not exists (
        select 1 from public.telegram_send_log g
        where g.sent_on = d and g.chat_id = l.chat_id and g.kind = p_kind and g.username = p_username)
  loop
    perform public.telegram_send(lk.chat_id, p_text);
    insert into public.telegram_send_log (sent_on, chat_id, kind, username)
    values (d, lk.chat_id, p_kind, p_username) on conflict do nothing;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.telegram_notify_mentor(text, text, text) from public, anon, authenticated;

-- Deneme kaydedilince: aynı türdeki son 3 denemede sürekli düşüş var mı?
create or replace function public.trg_exam_drop_alert()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_kind text := public.exam_kind(new.subject_details);
  ids   text[];
  nets  numeric[];
  names text[];
  v_name text;
begin
  select array_agg(id order by exam_date desc, created_at desc),
         array_agg(net_total order by exam_date desc, created_at desc),
         array_agg(exam_name order by exam_date desc, created_at desc)
    into ids, nets, names
  from (
    select id, net_total, exam_date, created_at, exam_name
    from public.exam_results
    where student_username = new.student_username
      and public.exam_kind(subject_details) = v_kind
    order by exam_date desc, created_at desc
    limit 3
  ) x;

  if coalesce(array_length(nets, 1), 0) = 3
     and ids[1] = new.id
     and nets[1] < nets[2] and nets[2] < nets[3]
     and (nets[3] - nets[1]) >= 2 then
    select coalesce(full_name, new.student_username) into v_name from public.profiles where username = new.student_username;
    perform public.telegram_notify_mentor(
      new.student_username, 'risk_exam',
      format(E'🚨 Risk uyarısı: %s\n\n%s neti 2 denemedir üst üste düşüyor:\n%s → %s → %s net (toplam -%s)\n\nSon deneme: %s\nUygulamada öğrencinin "Konu Bazlı Eksikler" listesine bakabilirsiniz.',
        coalesce(v_name, new.student_username), v_kind,
        round(nets[3], 2), round(nets[2], 2), round(nets[1], 2), round(nets[3] - nets[1], 2),
        coalesce(names[1], '-')));
  end if;
  return new;
exception when others then
  return new; -- uyarı hatası deneme kaydını asla engellemesin
end $$;

create or replace trigger trg_exam_drop_alert
  after insert or update of net_total on public.exam_results
  for each row execute function public.trg_exam_drop_alert();

-- Günlük kontrol: 3 ya da 7 gündür kayıt girmeyenler
create or replace function public.telegram_risk_run()
returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  d date := public.today_tr();
  r record;
  v_sent int := 0;
begin
  for r in
    select p.username, coalesce(p.full_name, p.username) as full_name, coalesce(p.branch, '-') as branch,
           (select max(l.log_date::date)
              from public.daily_logs l
             where l.student_username = p.username
               and exists (select 1 from jsonb_each_text(case when jsonb_typeof(l.counts) = 'object' then l.counts else '{}'::jsonb end) e
                           where e.value ~ '^\d+(\.\d+)?$' and e.value::numeric > 0)) as last_day
    from public.profiles p
    where p.role = 'student'
  loop
    if r.last_day is not null and (d - r.last_day) in (3, 7) then
      v_sent := v_sent + public.telegram_notify_mentor(
        r.username, 'risk_inactive',
        format(E'⚠️ %s (%s) %s gündür soru kaydı girmedi.\nSon kayıt: %s\n\nKısa bir mesaj ya da veli ile iletişim iyi gelebilir.',
          r.full_name, r.branch, d - r.last_day, to_char(r.last_day, 'DD.MM.YYYY')));
    end if;
  end loop;
  return format('%s risk mesajı gönderildi.', v_sent);
end $$;
revoke all on function public.telegram_risk_run() from public, anon, authenticated;

select cron.schedule('telegram-risk-kontrol', '0 9 * * *', 'select public.telegram_risk_run();');
