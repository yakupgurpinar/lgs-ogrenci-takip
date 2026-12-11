-- =====================================================================
-- ÖĞRETMEN ÖDEV KONTROLÜ (tam / eksik / yapılmadı) • ÖĞRENCİ BİLGİSİNİ YALNIZCA SÜPER ADMIN GÜNCELLER
-- =====================================================================
alter table public.homework_status
  add column if not exists teacher_status text check (teacher_status in ('complete', 'partial', 'missing')),
  add column if not exists teacher_note   text not null default '',
  add column if not exists checked_by     text,
  add column if not exists checked_at     timestamptz;

-- Öğretmen (ödevin dersini veren / mentör / Süper Admin) kontrol satırı yazabilir
create or replace function public.can_check_homework(p_homework uuid, p_student text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_super_admin()
      or public.can_manage_student(p_student)
      or exists (select 1 from public.book_homeworks h where h.id = p_homework and public.can_teach_subject(h.subject))
$$;

create policy hws_teacher_insert on public.homework_status for insert to authenticated
  with check (public.is_teacher() and public.can_check_homework(homework_id, student_username));
create policy hws_teacher_update on public.homework_status for update to authenticated
  using (public.is_teacher() and public.can_check_homework(homework_id, student_username))
  with check (public.is_teacher() and public.can_check_homework(homework_id, student_username));

-- Öğrenci/veli öğretmen alanlarını; öğretmen öğrencinin "yaptım" ve veli alanlarını değiştiremez
create or replace function public.protect_homework_status() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.is_teacher() then
    if tg_op = 'UPDATE' then
      new.done := old.done; new.done_at := old.done_at;
      new.parent_checked := old.parent_checked; new.parent_checked_at := old.parent_checked_at;
    else
      new.done := false; new.parent_checked := false; new.parent_checked_at := null;
    end if;
  else
    if tg_op = 'UPDATE' then
      new.teacher_status := old.teacher_status; new.teacher_note := old.teacher_note;
      new.checked_by := old.checked_by; new.checked_at := old.checked_at;
    else
      new.teacher_status := null; new.teacher_note := ''; new.checked_by := null; new.checked_at := null;
    end if;
  end if;
  return new;
end $$;
create or replace trigger trg_protect_homework_status
  before insert or update on public.homework_status
  for each row execute function public.protect_homework_status();

-- Eksik / yapılmadı işaretlenince veliye Telegram bilgisi
create or replace function public.trg_homework_check_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare lk record; h record; v_name text;
begin
  if new.teacher_status is null or new.teacher_status = 'complete'
     or (tg_op = 'UPDATE' and new.teacher_status is not distinct from old.teacher_status) then
    return new;
  end if;
  if coalesce(public.telegram_token(), '') = '' then return new; end if;
  select hw.subject, hw.title, b.title as book into h
    from public.book_homeworks hw left join public.books b on b.id = hw.book_id where hw.id = new.homework_id;
  select coalesce(full_name, new.student_username) into v_name from public.profiles where username = new.student_username;
  for lk in select l.chat_id from public.telegram_links l
            where l.username = new.student_username and l.role = 'parent' and l.active loop
    perform public.telegram_send(lk.chat_id,
      format(E'👪 Sayın Veli,\n\n%s için öğretmen ödev kontrolü:\n%s • %s%s\nSonuç: %s%s',
        v_name, h.subject, coalesce(h.book || ' • ', ''), h.title,
        case new.teacher_status when 'partial' then '◐ Eksik yapılmış' else '✘ Yapılmamış' end,
        case when new.teacher_note <> '' then E'\nNot: ' || new.teacher_note else '' end));
  end loop;
  return new;
exception when others then
  return new;
end $$;
create or replace trigger trg_homework_check_notify
  after insert or update of teacher_status on public.homework_status
  for each row execute function public.trg_homework_check_notify();

-- Öğrenci bilgisini (ad, no, şube, kademe, mentör) yalnızca Süper Admin günceller
alter policy profiles_update on public.profiles
  using (public.is_super_admin())
  with check (public.is_super_admin());

notify pgrst, 'reload schema';
