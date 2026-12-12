-- SOLEMATE veritabanı kurulumu
-- Supabase > SQL Editor > New query: bu dosyanın tamamını yapıştırıp RUN'a basın.
-- Birden fazla kez çalıştırılabilir (mevcut verileri silmez).

create extension if not exists pgcrypto;

-- ---------- Tablolar ----------
create table if not exists public.firms (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (char_length(name) between 1 and 80),
  join_code  text not null unique default upper(substr(encode(gen_random_bytes(4), 'hex'), 1, 6)),
  owner_id   uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.members (
  firm_id   uuid not null references public.firms(id) on delete cascade,
  user_id   uuid not null references auth.users(id) on delete cascade,
  email     text,
  role      text not null default 'member' check (role in ('owner', 'member')),
  joined_at timestamptz not null default now(),
  primary key (firm_id, user_id)
);
-- Bir kullanıcı aynı anda tek firmada olur
create unique index if not exists members_one_firm on public.members(user_id);

create table if not exists public.firm_data (
  firm_id    uuid primary key references public.firms(id) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null
);

create table if not exists public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

-- Paketler: basic / plus / pro (firmaya bağlı; yükseltmede veriler yerinde kalır)
alter table public.firms add column if not exists plan text not null default 'basic';
alter table public.firms add column if not exists requested_plan text;
alter table public.firms add column if not exists requested_at timestamptz;
alter table public.firms drop constraint if exists firms_plan_check;
alter table public.firms add constraint firms_plan_check check (plan in ('basic', 'plus', 'pro'));
alter table public.firms drop constraint if exists firms_requested_plan_check;
alter table public.firms add constraint firms_requested_plan_check check (requested_plan is null or requested_plan in ('basic', 'plus', 'pro'));

-- ---------- Yardımcı fonksiyonlar ----------
create or replace function public.my_firm() returns uuid
language sql stable security definer set search_path = public as $$
  select firm_id from public.members where user_id = auth.uid() limit 1
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid())
$$;

create or replace function public.is_firm_owner(f uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.firms where id = f and owner_id = auth.uid())
$$;

-- ---------- Tablo izinleri (yeni Supabase projeleri bunları otomatik vermiyor) ----------
grant usage on schema public to authenticated;
grant select, update on public.firms to authenticated;
grant select, delete on public.members to authenticated;
grant select, update on public.firm_data to authenticated;
grant select on public.admins to authenticated;

-- ---------- Güvenlik kuralları (RLS) ----------
alter table public.firms     enable row level security;
alter table public.members   enable row level security;
alter table public.firm_data enable row level security;
alter table public.admins    enable row level security;

drop policy if exists firms_select on public.firms;
create policy firms_select on public.firms for select to authenticated
  using (id = public.my_firm() or public.is_admin());
drop policy if exists firms_update on public.firms;
create policy firms_update on public.firms for update to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

drop policy if exists members_select on public.members;
create policy members_select on public.members for select to authenticated
  using (firm_id = public.my_firm() or public.is_admin());
drop policy if exists members_delete on public.members;
create policy members_delete on public.members for delete to authenticated
  using (public.is_firm_owner(firm_id) and user_id <> auth.uid());

drop policy if exists data_select on public.firm_data;
create policy data_select on public.firm_data for select to authenticated
  using (firm_id = public.my_firm() or public.is_admin());
drop policy if exists data_update on public.firm_data;
create policy data_update on public.firm_data for update to authenticated
  using (firm_id = public.my_firm()) with check (firm_id = public.my_firm());

drop policy if exists admins_select on public.admins;
create policy admins_select on public.admins for select to authenticated
  using (user_id = auth.uid());

-- Kaydeden kişiyi ve zamanı otomatik yaz
create or replace function public.firm_data_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;
drop trigger if exists firm_data_stamp on public.firm_data;
create trigger firm_data_stamp before update on public.firm_data
  for each row execute function public.firm_data_stamp();

-- ---------- İşlemler ----------
-- Yeni firma aç (açan kişi firma sahibi olur). Şimdilik her firma Basic başlar;
-- daha üst bir paket seçildiyse yükseltme talebi olarak kaydedilir.
drop function if exists public.create_firm(text);
create or replace function public.create_firm(p_name text, p_plan text default 'basic') returns public.firms
language plpgsql security definer set search_path = public as $$
declare f public.firms;
begin
  if auth.uid() is null then raise exception 'Giriş yapılmamış'; end if;
  if public.my_firm() is not null then raise exception 'Zaten bir firmaya kayıtlısınız'; end if;
  insert into public.firms(name, owner_id, plan, requested_plan, requested_at)
    values (trim(p_name), auth.uid(), 'basic',
            case when p_plan in ('plus', 'pro') then p_plan end,
            case when p_plan in ('plus', 'pro') then now() end)
    returning * into f;
  insert into public.members(firm_id, user_id, email, role)
    values (f.id, auth.uid(), auth.jwt() ->> 'email', 'owner');
  insert into public.firm_data(firm_id) values (f.id);
  return f;
end $$;

-- Davet koduyla firmaya katıl
create or replace function public.join_firm(p_code text) returns public.firms
language plpgsql security definer set search_path = public as $$
declare f public.firms;
begin
  if auth.uid() is null then raise exception 'Giriş yapılmamış'; end if;
  if public.my_firm() is not null then raise exception 'Zaten bir firmaya kayıtlısınız'; end if;
  select * into f from public.firms where join_code = upper(trim(p_code));
  if f.id is null then raise exception 'Davet kodu bulunamadı'; end if;
  insert into public.members(firm_id, user_id, email, role)
    values (f.id, auth.uid(), auth.jwt() ->> 'email', 'member');
  return f;
end $$;

-- Firmadan ayrıl (firma sahibi ayrılamaz)
create or replace function public.leave_firm() returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.firms where owner_id = auth.uid()) then
    raise exception 'Firma sahibi firmadan ayrılamaz';
  end if;
  delete from public.members where user_id = auth.uid();
end $$;

-- Davet kodunu yenile (sadece firma sahibi)
create or replace function public.new_join_code() returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  c := upper(substr(encode(gen_random_bytes(4), 'hex'), 1, 6));
  update public.firms set join_code = c where owner_id = auth.uid();
  if not found then raise exception 'Sadece firma sahibi kodu yenileyebilir'; end if;
  return c;
end $$;

-- Paket yükseltme talebi (sadece firma sahibi)
create or replace function public.request_plan(p_plan text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_plan not in ('basic', 'plus', 'pro') then raise exception 'Geçersiz paket'; end if;
  update public.firms set requested_plan = p_plan, requested_at = now() where owner_id = auth.uid();
  if not found then raise exception 'Sadece firma sahibi paket değiştirebilir'; end if;
end $$;

-- Firmanın paketini değiştir (sadece yönetici). Veriler olduğu gibi kalır.
create or replace function public.admin_set_plan(p_firm uuid, p_plan text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yetkisiz'; end if;
  if p_plan not in ('basic', 'plus', 'pro') then raise exception 'Geçersiz paket'; end if;
  update public.firms set plan = p_plan, requested_plan = null, requested_at = null where id = p_firm;
end $$;

-- Yönetici özeti: bütün kullanıcılar ve firmaları (sadece yönetici)
drop function if exists public.admin_overview();
create or replace function public.admin_overview()
returns table (
  email text, user_created_at timestamptz, last_sign_in_at timestamptz,
  firm_id uuid, firm_name text, join_code text, role text, data_updated_at timestamptz,
  plan text, requested_plan text
)
language plpgsql stable security definer set search_path = public, auth as $$
begin
  if not public.is_admin() then raise exception 'Yetkisiz'; end if;
  return query
    select u.email::text, u.created_at, u.last_sign_in_at,
           f.id, f.name, f.join_code, m.role, d.updated_at, f.plan, f.requested_plan
    from auth.users u
    left join public.members m on m.user_id = u.id
    left join public.firms f on f.id = m.firm_id
    left join public.firm_data d on d.firm_id = f.id
    order by f.name nulls last, m.role desc nulls last, u.created_at;
end $$;

revoke all on function public.admin_overview() from public, anon;
revoke all on function public.admin_set_plan(uuid, text) from public, anon;
grant execute on function public.create_firm(text, text), public.join_firm(text), public.request_plan(text),
  public.admin_set_plan(uuid, text), public.leave_firm(),
  public.new_join_code(), public.admin_overview(), public.my_firm(), public.is_admin(),
  public.is_firm_owner(uuid) to authenticated;

-- Giriş ekranı için e-posta kontrolü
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

-- ---------- Kendinizi yönetici yapın ----------
-- Sitede kendi e-postanızla kayıt olduktan SONRA, aşağıdaki satırdaki e-postayı
-- kendi e-postanızla değiştirip sadece o satırı seçerek RUN'a basın:
-- insert into public.admins(user_id) select id from auth.users where email = 'SIZIN@EPOSTANIZ.com' on conflict do nothing;
