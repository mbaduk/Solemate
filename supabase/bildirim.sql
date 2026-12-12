-- SOLEMATE e-posta bildirimleri (Resend üzerinden)
-- Yeni kayıt, yeni firma, firmaya katılım ve paket yükseltme talebinde
-- mbaduk@mastaban.com.tr adresine e-posta gönderir.
--
-- Kurulum: Supabase > SQL Editor > New query: bu dosyanın tamamını yapıştırıp RUN.
-- Sonra Resend anahtarını ayrı bir sorguda kaydedin (en alttaki açıklamaya bakın).
-- Birden fazla kez çalıştırılabilir.

create extension if not exists pg_net;

-- Bildirim adresi (değiştirmek için bu satırı düzenleyip dosyayı tekrar çalıştırın)
create or replace function public.bildirim_adresi() returns text
language sql immutable as $$ select 'mbaduk@mastaban.com.tr'::text $$;

-- HTML kaçış
create or replace function public.h(t text) returns text
language sql immutable as $$
  select replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;')
$$;

-- E-posta gönder (anahtar yoksa ya da hata olursa sessizce geçer; kayıt işlemlerini asla durdurmaz)
create or replace function public.bildirim_gonder(p_konu text, p_html text) returns void
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  select decrypted_secret into k from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  if k is null or k = '' then return; end if;
  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || k),
    body := jsonb_build_object(
      'from', 'SOLEMATE <onboarding@resend.dev>',
      'to', jsonb_build_array(public.bildirim_adresi()),
      'subject', p_konu,
      'html', '<div style="font-family:Arial,sans-serif;font-size:15px;color:#111">' || p_html ||
              '<p style="color:#777;font-size:12px;margin-top:24px">SOLEMATE · solemate.tr</p></div>'
    )
  );
exception when others then
  raise warning 'SOLEMATE bildirimi gönderilemedi: %', sqlerrm;
end $$;
revoke all on function public.bildirim_gonder(text, text) from public, anon, authenticated;

-- 1) Yeni kayıt
create or replace function public.bildirim_yeni_kullanici() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.bildirim_gonder('SOLEMATE: yeni kayıt – ' || coalesce(new.email, ''),
    '<p><b>Yeni kullanıcı kayıt oldu.</b></p><p>E-posta: ' || public.h(new.email) || '</p>');
  return new;
end $$;
drop trigger if exists solemate_bildirim_kullanici on auth.users;
create trigger solemate_bildirim_kullanici after insert on auth.users
  for each row execute function public.bildirim_yeni_kullanici();

-- 2) Yeni firma ve 3) paket yükseltme talebi
create or replace function public.bildirim_firma() returns trigger
language plpgsql security definer set search_path = public as $$
declare sahip text;
begin
  select email into sahip from auth.users where id = new.owner_id;
  if tg_op = 'INSERT' then
    perform public.bildirim_gonder('SOLEMATE: yeni firma – ' || new.name,
      '<p><b>Yeni firma açıldı.</b></p><p>Firma: ' || public.h(new.name) || '<br>Sahibi: ' || public.h(sahip) ||
      '<br>Paket: ' || initcap(new.plan) ||
      case when new.requested_plan is not null then '<br><b>Kayıtta ' || initcap(new.requested_plan) || ' paketini seçti.</b>' else '' end || '</p>');
  elsif new.requested_plan is not null and new.requested_plan is distinct from old.requested_plan then
    perform public.bildirim_gonder('SOLEMATE: paket talebi – ' || new.name || ' → ' || initcap(new.requested_plan),
      '<p><b>Paket yükseltme talebi var.</b></p><p>Firma: ' || public.h(new.name) || '<br>Sahibi: ' || public.h(sahip) ||
      '<br>Mevcut paket: ' || initcap(new.plan) || '<br>İstenen paket: <b>' || initcap(new.requested_plan) || '</b></p>' ||
      '<p>Paketi değiştirmek için solemate.tr > Yönetim.</p>');
  end if;
  return new;
end $$;
drop trigger if exists solemate_bildirim_firma on public.firms;
create trigger solemate_bildirim_firma after insert or update of requested_plan on public.firms
  for each row execute function public.bildirim_firma();

-- 4) Firmaya katılım (davet koduyla)
create or replace function public.bildirim_katilim() returns trigger
language plpgsql security definer set search_path = public as $$
declare f text;
begin
  if new.role <> 'member' then return new; end if;
  select name into f from public.firms where id = new.firm_id;
  perform public.bildirim_gonder('SOLEMATE: ' || coalesce(new.email, '') || ' → ' || coalesce(f, ''),
    '<p><b>Bir kullanıcı firmaya katıldı.</b></p><p>Kullanıcı: ' || public.h(new.email) || '<br>Firma: ' || public.h(f) || '</p>');
  return new;
end $$;
drop trigger if exists solemate_bildirim_katilim on public.members;
create trigger solemate_bildirim_katilim after insert on public.members
  for each row execute function public.bildirim_katilim();

-- ---------- Resend anahtarını kaydetme (bir kez) ----------
-- Yeni bir sorguda, re_ ile başlayan anahtarınızı yazıp çalıştırın:
--   select vault.create_secret('re_ANAHTARINIZ', 'resend_api_key');
-- Anahtarı değiştirmek için:
--   select vault.update_secret((select id from vault.secrets where name = 'resend_api_key'), 're_YENI_ANAHTAR');
-- Deneme e-postası:
--   select public.bildirim_gonder('SOLEMATE deneme', '<p>Bildirimler çalışıyor.</p>');
