-- =========================================================
-- Sınıf bazında ders öğretmeni ataması
-- Her (şube, ders) çifti için ayrı öğretmen. Bir ders tüm kademelere tek öğretmene bağlanmaz.
-- =========================================================
create table if not exists public.class_teachers (
  branch           text not null,
  subject          text not null,
  teacher_username text not null,
  created_at       timestamptz not null default now(),
  primary key (branch, subject)
);
create index if not exists class_teachers_teacher_idx on public.class_teachers (lower(teacher_username));
alter table public.class_teachers enable row level security;
create policy ct_select on public.class_teachers for select to authenticated using (true);
create policy ct_insert on public.class_teachers for insert to authenticated with check (public.is_super_admin());
create policy ct_update on public.class_teachers for update to authenticated using (public.is_super_admin()) with check (public.is_super_admin());
create policy ct_delete on public.class_teachers for delete to authenticated using (public.is_super_admin());
grant select, insert, update, delete on public.class_teachers to authenticated;

-- Eski "ders × şube" kayıtlarını yeni tabloya taşı (yalnızca açıkça şube seçilmiş olanlar)
insert into public.class_teachers (branch, subject, teacher_username)
select b, s, p.username
from public.profiles p, unnest(coalesce(p.teach_branches, '{}')) b, unnest(coalesce(p.subjects, '{}')) s
where p.role = 'teacher'
on conflict (branch, subject) do nothing;

-- Öğretmenin dersleri artık sınıf atamalarından gelir
create or replace function public.my_subjects()
returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct subject), '{}') from public.class_teachers
  where lower(teacher_username) = lower(coalesce(public.my_username(), '#'))
$$;

create or replace function public.can_teach_in(p_subject text, p_branch text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_super_admin() or (public.is_teacher() and exists (
    select 1 from public.class_teachers c
    where c.subject = p_subject and c.branch = coalesce(p_branch, '')
      and lower(c.teacher_username) = lower(coalesce(public.my_username(), '#'))))
$$;

-- Ödev hedefi: kişiye özel → öğrencinin şubesi; şubeye → o şube; tüm kademe → yalnızca Süper Admin
create or replace function public.can_teach_hw(p_subject text, p_branch text, p_student text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_super_admin() or case
    when coalesce(p_student, '') <> '' then public.can_teach_in(p_subject, (select branch from public.profiles where username = p_student))
    when coalesce(p_branch, '') <> '' then public.can_teach_in(p_subject, p_branch)
    else false end
$$;

alter policy hw_insert on public.book_homeworks with check (public.can_teach_hw(subject, branch, student_username));
alter policy hw_update on public.book_homeworks
  using (public.can_teach_hw(subject, branch, student_username) or (created_by = public.my_username() and public.can_teach_subject(subject)))
  with check (public.can_teach_hw(subject, branch, student_username) or (created_by = public.my_username() and public.can_teach_subject(subject)));
alter policy hw_delete on public.book_homeworks
  using (public.can_teach_hw(subject, branch, student_username) or (created_by = public.my_username() and public.can_teach_subject(subject)));

alter policy hwt_insert on public.hw_templates
  with check (public.can_teach_in(subject, branch) and (created_by = public.my_username() or public.is_super_admin()));
alter policy hwt_update on public.hw_templates
  using (public.can_teach_in(subject, branch) and (created_by = public.my_username() or public.is_super_admin()))
  with check (public.can_teach_in(subject, branch));

-- Kontrol: Süper Admin, mentör ya da öğrencinin şubesinde o dersin öğretmeni
create or replace function public.can_check_homework(p_homework uuid, p_student text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_super_admin()
      or public.can_manage_student(p_student)
      or exists (select 1 from public.book_homeworks h
                 where h.id = p_homework
                   and public.can_teach_in(h.subject, (select branch from public.profiles where username = p_student)))
$$;

-- profiles.subjects / teach_branches özet olarak otomatik güncellenir (eski ekranlar için)
create or replace function public.sync_teacher_summary()
returns trigger language plpgsql security definer set search_path = public as $$
declare u text;
begin
  for u in select distinct x from unnest(array[
      case when tg_op <> 'INSERT' then old.teacher_username end,
      case when tg_op <> 'DELETE' then new.teacher_username end]) x where x is not null
  loop
    update public.profiles p set
      subjects = coalesce((select array_agg(distinct subject order by subject) from public.class_teachers where lower(teacher_username) = lower(u)), '{}'),
      teach_branches = coalesce((select array_agg(distinct branch order by branch) from public.class_teachers where lower(teacher_username) = lower(u)), '{}')
    where lower(p.username) = lower(u) and p.role = 'teacher';
  end loop;
  return null;
end $$;

create or replace trigger trg_sync_teacher_summary
  after insert or update or delete on public.class_teachers
  for each row execute function public.sync_teacher_summary();

-- Taşınamayan (şubesiz) eski ders kayıtlarını temizle: artık atama sınıf bazında yapılır
update public.profiles p set
  subjects = coalesce((select array_agg(distinct subject order by subject) from public.class_teachers where lower(teacher_username) = lower(p.username)), '{}'),
  teach_branches = coalesce((select array_agg(distinct branch order by branch) from public.class_teachers where lower(teacher_username) = lower(p.username)), '{}')
where p.role = 'teacher';

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'class_teachers') then
    alter publication supabase_realtime add table public.class_teachers;
  end if;
end $$;
