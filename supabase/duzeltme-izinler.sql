-- "permission denied for table ..." hatası için: tablo izinlerini ver.
-- Supabase > SQL Editor > New query: yapıştır, RUN.
grant usage on schema public to authenticated;
grant select, update on public.firms to authenticated;
grant select, delete on public.members to authenticated;
grant select, update on public.firm_data to authenticated;
grant select on public.admins to authenticated;
