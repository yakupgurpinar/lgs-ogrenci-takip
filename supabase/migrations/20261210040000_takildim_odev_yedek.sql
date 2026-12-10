-- =====================================================================
-- "TAKILDIM" KUTUSU • ÖDEV/TEST DAĞITIMI • HAFTALIK OTOMATİK YEDEK
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) TAKILDIM KUTUSU
-- ---------------------------------------------------------------------
create table if not exists public.help_requests (
  id                uuid primary key default gen_random_uuid(),
  student_username  text not null,
  subject           text not null default '',
  topic             text not null default '',
  note              text not null default '',
  photo_path        text,
  status            text not null default 'open' check (status in ('open', 'answered', 'closed')),
  answer_text       text,
  answer_photo_path text,
  answered_by       text,
  created_at        timestamptz not null default now(),
  answered_at       timestamptz
);
create index if not exists help_requests_student_idx on public.help_requests (student_username, created_at desc);
alter table public.help_requests enable row level security;

create policy help_select on public.help_requests for select to authenticated
  using (student_username = public.my_username() or public.can_manage_student(student_username));
create policy help_insert on public.help_requests for insert to authenticated
  with check (student_username = public.my_username() and public.my_role() = 'student' and status = 'open');
create policy help_update on public.help_requests for update to authenticated
  using (student_username = public.my_username() or public.can_manage_student(student_username))
  with check (student_username = public.my_username() or public.can_manage_student(student_username));
create policy help_delete on public.help_requests for delete to authenticated
  using (public.can_manage_student(student_username));

revoke all on table public.help_requests from anon, public;
grant select, insert, update, delete on table public.help_requests to authenticated;
grant all on table public.help_requests to service_role;

-- Öğrenci yalnızca kendi talebini kapatabilir; cevap alanlarını yalnızca öğretmen yazar.
create or replace function public.protect_help_columns() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_student(old.student_username) then
    new.student_username  := old.student_username;
    new.answer_text       := old.answer_text;
    new.answer_photo_path := old.answer_photo_path;
    new.answered_by       := old.answered_by;
    new.answered_at       := old.answered_at;
    new.created_at        := old.created_at;
    if new.status not in ('closed', old.status) then new.status := old.status; end if;
  end if;
  return new;
end $$;
create or replace trigger trg_protect_help_columns
  before update on public.help_requests
  for each row execute function public.protect_help_columns();

-- Öğretmen cevap fotoğrafını öğrencinin klasörüne yükleyebilsin
create policy "mistake_photos_insert_teacher" on storage.objects for insert to authenticated
  with check (bucket_id = 'mistake-photos'
              and public.is_teacher()
              and public.can_manage_student((storage.foldername(name))[1]));

-- Telegram: yeni soru → mentöre; cevap → öğrenciye
create or replace function public.trg_help_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_name text;
  lk record;
begin
  if coalesce(public.telegram_token(), '') = '' then return new; end if;
  select coalesce(full_name, new.student_username) into v_name from public.profiles where username = new.student_username;
  if tg_op = 'INSERT' then
    perform public.telegram_notify_mentor(new.student_username, 'help_' || new.id::text,
      format(E'🆘 Takıldım: %s\n%s%s\n\n"%s"\n\nCevaplamak için uygulamada Rehberlik › Takıldım Kutusu.',
        v_name, new.subject, case when new.topic <> '' then ' – ' || new.topic else '' end,
        left(coalesce(nullif(new.note, ''), '(fotoğraflı soru)'), 300)));
  elsif new.status = 'answered' and old.status is distinct from 'answered' then
    for lk in select l.chat_id from public.telegram_links l
              where l.username = new.student_username and l.role = 'student' and l.active loop
      perform public.telegram_send(lk.chat_id,
        format(E'✅ Öğretmenin sorunu cevapladı (%s%s):\n\n%s\n\nFotoğraf varsa uygulamada "Takıldım" bölümünde görebilirsin.',
          new.subject, case when new.topic <> '' then ' – ' || new.topic else '' end,
          left(coalesce(nullif(new.answer_text, ''), '(fotoğraflı cevap)'), 500)));
    end loop;
  end if;
  return new;
exception when others then
  return new;
end $$;
create or replace trigger trg_help_notify
  after insert or update of status on public.help_requests
  for each row execute function public.trg_help_notify();

-- ---------------------------------------------------------------------
-- 2) ÖDEV / TEST DAĞITIMI (cevap anahtarı öğrenciye gösterilmez)
-- ---------------------------------------------------------------------
create table if not exists public.assignments (
  id             uuid primary key default gen_random_uuid(),
  title          text not null,
  track          text not null check (track in ('LGS', 'YKS')),
  branch         text not null default '',
  subject        text not null default '',
  topic          text not null default '',
  question_count int  not null check (question_count between 1 and 200),
  answer_key     text not null,
  due_date       date,
  active         boolean not null default true,
  created_by     text,
  created_at     timestamptz not null default now()
);
alter table public.assignments enable row level security;

create table if not exists public.assignment_submissions (
  id               uuid primary key default gen_random_uuid(),
  assignment_id    uuid not null references public.assignments(id) on delete cascade,
  student_username text not null,
  answers          text not null,
  correct          int not null,
  wrong            int not null,
  blank            int not null,
  net              numeric not null,
  submitted_at     timestamptz not null default now(),
  unique (assignment_id, student_username)
);
alter table public.assignment_submissions enable row level security;

create or replace function public.assignment_visible_to_me(p_track text, p_branch text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_teacher() or exists (
    select 1 from public.profiles p
    where p.username = public.my_username() and p.role = 'student'
      and coalesce(p.track, 'LGS') = p_track
      and (coalesce(p_branch, '') = '' or p.branch = p_branch))
$$;

create policy asg_select on public.assignments for select to authenticated
  using (public.assignment_visible_to_me(track, branch));
create policy asg_insert on public.assignments for insert to authenticated with check (public.is_teacher());
create policy asg_update on public.assignments for update to authenticated using (public.is_teacher()) with check (public.is_teacher());
create policy asg_delete on public.assignments for delete to authenticated using (public.is_teacher());

revoke all on table public.assignments from anon, public, authenticated;
grant select (id, title, track, branch, subject, topic, question_count, due_date, active, created_by, created_at)
  on public.assignments to authenticated;
grant insert, update, delete on table public.assignments to authenticated;
grant all on table public.assignments to service_role;

create policy sub_select on public.assignment_submissions for select to authenticated
  using (student_username = public.my_username() or public.can_manage_student(student_username) or public.is_super_admin());
create policy sub_delete on public.assignment_submissions for delete to authenticated
  using (public.can_manage_student(student_username));
revoke all on table public.assignment_submissions from anon, public;
grant select, delete on table public.assignment_submissions to authenticated;
grant all on table public.assignment_submissions to service_role;

-- Öğretmen cevap anahtarını okur (düzenleme için)
create or replace function public.get_assignment_key(p_id uuid) returns text
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception 'Yetkisiz'; end if;
  return (select answer_key from public.assignments where id = p_id);
end $$;
revoke all on function public.get_assignment_key(uuid) from public, anon;
grant execute on function public.get_assignment_key(uuid) to authenticated;

-- Öğrenci cevaplarını gönderir; sunucu puanlar (anahtar ancak gönderimden sonra döner)
create or replace function public.submit_assignment(p_id uuid, p_answers text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  a public.assignments;
  v_user text := public.my_username();
  v_key text;
  v_ans text;
  i int;
  c int := 0; w int := 0; b int := 0;
  v_net numeric;
  ka text; aa text;
begin
  select * into a from public.assignments where id = p_id;
  if a.id is null or not a.active then raise exception 'Ödev bulunamadı ya da kapalı.'; end if;
  if public.my_role() <> 'student' or not public.assignment_visible_to_me(a.track, a.branch) then
    raise exception 'Bu ödev size atanmamış.';
  end if;
  if exists (select 1 from public.assignment_submissions s where s.assignment_id = p_id and s.student_username = v_user) then
    raise exception 'Bu ödevi zaten gönderdiniz.';
  end if;
  v_key := upper(regexp_replace(a.answer_key, '[^A-Za-z]', '', 'g'));
  v_ans := upper(rpad(coalesce(p_answers, ''), a.question_count, '-'));
  for i in 1..a.question_count loop
    ka := substr(v_key, i, 1);
    aa := substr(v_ans, i, 1);
    if aa not in ('A', 'B', 'C', 'D', 'E') then b := b + 1;
    elsif ka = '' or ka = 'X' then c := c + 1;            -- iptal edilen soru herkese doğru
    elsif aa = ka then c := c + 1;
    else w := w + 1;
    end if;
  end loop;
  v_net := round(c - w::numeric / case when a.track = 'YKS' then 4 else 3 end, 2);
  insert into public.assignment_submissions (assignment_id, student_username, answers, correct, wrong, blank, net)
  values (p_id, v_user, left(v_ans, a.question_count), c, w, b, v_net);
  return jsonb_build_object('correct', c, 'wrong', w, 'blank', b, 'net', v_net, 'key', v_key);
end $$;
revoke all on function public.submit_assignment(uuid, text) from public, anon;
grant execute on function public.submit_assignment(uuid, text) to authenticated;

-- Telegram: yeni ödev → ilgili öğrencilere
create or replace function public.trg_assignment_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare lk record;
begin
  if coalesce(public.telegram_token(), '') = '' or not new.active then return new; end if;
  for lk in
    select distinct l.chat_id
    from public.telegram_links l
    join public.profiles p on p.username = l.username and p.role = 'student'
    where l.role = 'student' and l.active
      and coalesce(p.track, 'LGS') = new.track
      and (new.branch = '' or p.branch = new.branch)
  loop
    perform public.telegram_send(lk.chat_id,
      format(E'📚 Yeni ödev: %s\n%s%s • %s soru%s\n\nCevaplarını uygulamada "Ödevlerim" bölümünden işaretle; puanın anında hesaplanır.',
        new.title, new.subject, case when new.topic <> '' then ' – ' || new.topic else '' end, new.question_count,
        case when new.due_date is not null then E'\nSon gün: ' || to_char(new.due_date, 'DD.MM.YYYY') else '' end));
  end loop;
  return new;
exception when others then
  return new;
end $$;
create or replace trigger trg_assignment_notify
  after insert on public.assignments
  for each row execute function public.trg_assignment_notify();

-- ---------------------------------------------------------------------
-- 3) HAFTALIK OTOMATİK YEDEK (son 8 yedek saklanır; yalnızca Süper Admin görür)
-- ---------------------------------------------------------------------
create table if not exists public.backups (
  id         bigserial primary key,
  created_at timestamptz not null default now(),
  kind       text not null default 'auto',
  counts     jsonb not null default '{}'::jsonb,
  payload    jsonb not null
);
alter table public.backups enable row level security;
create policy backups_select on public.backups for select to authenticated using (public.is_super_admin());
revoke all on table public.backups from anon, public, authenticated;
grant select on table public.backups to authenticated;
grant all on table public.backups to service_role;

create or replace function public.make_backup(p_kind text default 'auto') returns bigint
language plpgsql volatile security definer set search_path = public as $$
declare
  v_id bigint;
  v_payload jsonb;
begin
  -- Uygulamadan (oturumlu) yalnızca Süper Admin; zamanlanmış görev (oturumsuz) serbest
  if auth.uid() is not null and not public.is_super_admin() then raise exception 'Yalnızca Süper Admin'; end if;
  v_payload := jsonb_build_object(
    'profiles',          coalesce((select jsonb_agg(to_jsonb(p) - 'auth_id') from public.profiles p), '[]'::jsonb),
    'daily_logs',        coalesce((select jsonb_agg(to_jsonb(l)) from public.daily_logs l), '[]'::jsonb),
    'exam_results',      coalesce((select jsonb_agg(to_jsonb(e)) from public.exam_results e), '[]'::jsonb),
    'student_coaching',  coalesce((select jsonb_agg(to_jsonb(c)) from public.student_coaching c), '[]'::jsonb),
    'assignments',       coalesce((select jsonb_agg(to_jsonb(a)) from public.assignments a), '[]'::jsonb),
    'assignment_submissions', coalesce((select jsonb_agg(to_jsonb(s)) from public.assignment_submissions s), '[]'::jsonb),
    'help_requests',     coalesce((select jsonb_agg(to_jsonb(h)) from public.help_requests h), '[]'::jsonb),
    'app_settings',      coalesce((select jsonb_agg(to_jsonb(x)) from public.app_settings x), '[]'::jsonb));
  insert into public.backups (kind, counts, payload)
  values (p_kind,
          jsonb_build_object(
            'öğrenci', (select count(*) from public.profiles where role = 'student'),
            'günlük kayıt', jsonb_array_length(v_payload->'daily_logs'),
            'deneme', jsonb_array_length(v_payload->'exam_results'),
            'ödev', jsonb_array_length(v_payload->'assignments')),
          v_payload)
  returning id into v_id;
  -- Son 8 yedeğin dışındakilerin içeriğini boşalt (kayıt satırı küçük bir iz olarak kalır)
  update public.backups set payload = '{}'::jsonb
   where payload <> '{}'::jsonb
     and id not in (select id from public.backups order by created_at desc limit 8);
  return v_id;
end $$;
revoke all on function public.make_backup(text) from public, anon;
grant execute on function public.make_backup(text) to authenticated;

-- Her pazar 03:00 TSİ (pazar 00:00 UTC)
select cron.schedule('haftalik-yedek', '0 0 * * 0', $$select public.make_backup('auto');$$);

notify pgrst, 'reload schema';
