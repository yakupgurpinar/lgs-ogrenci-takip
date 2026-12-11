-- Süper Admin başka öğretmenleri admin yapabilir; sistemde en az bir Süper Admin kalmalı.
create or replace function public.guard_super_admin_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.is_super_admin, false) and new.role <> 'teacher' then
    raise exception 'Yalnızca öğretmen hesapları admin yapılabilir.';
  end if;
  if tg_op = 'UPDATE' and coalesce(old.is_super_admin, false) and not coalesce(new.is_super_admin, false) then
    if old.auth_id is not null and old.auth_id = auth.uid() then
      raise exception 'Kendi admin yetkinizi kaldıramazsınız.';
    end if;
    if not exists (select 1 from public.profiles where is_super_admin and role = 'teacher' and username <> old.username) then
      raise exception 'Sistemde en az bir Süper Admin kalmalıdır.';
    end if;
  end if;
  return new;
end $$;

create or replace trigger trg_guard_super_admin
  before insert or update of is_super_admin, role on public.profiles
  for each row execute function public.guard_super_admin_change();
