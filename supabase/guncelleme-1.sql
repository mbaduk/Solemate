-- SOLEMATE güncelleme 1: giriş ekranında "bu e-posta kayıtlı mı?" kontrolü
-- Supabase > SQL Editor > New query: yapıştır, RUN. (Birden fazla kez çalıştırılabilir.)
-- Sonuç: 'yok' (kayıt yok), 'onaysiz' (kayıt var, e-posta onaylanmamış), 'var' (kayıtlı ve onaylı)
create or replace function public.eposta_durumu(p_email text) returns text
language sql stable security definer set search_path = public, auth as $$
  select case
    when u.id is null then 'yok'
    when u.email_confirmed_at is null then 'onaysiz'
    else 'var'
  end
  from (select 1) x
  left join auth.users u on lower(u.email) = lower(trim(p_email))
  limit 1
$$;
grant execute on function public.eposta_durumu(text) to anon, authenticated;
