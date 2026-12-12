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
-- Yeni firma aç (açan kişi firma sahibi olur)
create or replace function public.create_firm(p_name text) returns public.firms
language plpgsql security definer set search_path = public as $$
declare f public.firms;
begin
  if auth.uid() is null then raise exception 'Giriş yapılmamış'; end if;
  if public.my_firm() is not null then raise exception 'Zaten bir firmaya kayıtlısınız'; end if;
  insert into public.firms(name, owner_id) values (trim(p_name), auth.uid()) returning * into f;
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

-- Yönetici özeti: bütün kullanıcılar ve firmaları (sadece yönetici)
create or replace function public.admin_overview()
returns table (
  email text, user_created_at timestamptz, last_sign_in_at timestamptz,
  firm_id uuid, firm_name text, join_code text, role text, data_updated_at timestamptz
)
language plpgsql stable security definer set search_path = public, auth as $$
begin
  if not public.is_admin() then raise exception 'Yetkisiz'; end if;
  return query
    select u.email::text, u.created_at, u.last_sign_in_at,
           f.id, f.name, f.join_code, m.role, d.updated_at
    from auth.users u
    left join public.members m on m.user_id = u.id
    left join public.firms f on f.id = m.firm_id
    left join public.firm_data d on d.firm_id = f.id
    order by f.name nulls last, m.role desc nulls last, u.created_at;
end $$;

revoke all on function public.admin_overview() from public, anon;
grant execute on function public.create_firm(text), public.join_firm(text), public.leave_firm(),
  public.new_join_code(), public.admin_overview(), public.my_firm(), public.is_admin(),
  public.is_firm_owner(uuid) to authenticated;

-- ---------- Kendinizi yönetici yapın ----------
-- Sitede kendi e-postanızla kayıt olduktan SONRA, aşağıdaki satırdaki e-postayı
-- kendi e-postanızla değiştirip sadece o satırı seçerek RUN'a basın:
-- insert into public.admins(user_id) select id from auth.users where email = 'SIZIN@EPOSTANIZ.com' on conflict do nothing;
