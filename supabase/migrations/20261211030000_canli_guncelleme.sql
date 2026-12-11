do $$
declare t text;
begin
  foreach t in array array['homework_status', 'book_homeworks', 'help_requests', 'assignment_submissions'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
