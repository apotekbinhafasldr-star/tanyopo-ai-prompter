-- SYNTHETIC stand-ins so the tenants guard can be exercised on a THROW-AWAY database. Nothing real.
-- public.tenants is a model of the shared table (33 columns; types, defaults, CHECK, UNIQUE and FK as in the read-only production metadata of
-- 29 Nov 2026, G-READINESS section 19.3), with the production RLS policies, the production referral-commission trigger body (SECURITY DEFINER)
-- and the Supabase-style default privileges (anon, authenticated and service_role hold ALL on tables and EXECUTE on functions).
\set ON_ERROR_STOP on
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;
create schema if not exists auth;
create function auth.uid() returns uuid language sql stable as $$ select nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', '')::uuid $$;
grant usage on schema public, auth to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;

create table public.tenants (
 id uuid primary key default gen_random_uuid(),
 nama_usaha text not null,
 jenis_usaha text not null default 'apotek',
 skala_omzet text not null default 'mikro',
 bentuk_badan_usaha text not null default 'perorangan',
 alamat text,
 no_whatsapp text,
 created_at timestamptz not null default now(),
 logo_url text,
 toko_online_aktif boolean default false,
 wajib_approval_stok boolean default false,
 batas_diskon_persen_staf numeric(5,2) default 20,
 poin_per_belanja numeric(12,2) default 10000,
 nilai_tukar_poin numeric(12,2) default 100,
 status_langganan text not null default 'trial',
 paket text default 'basic',
 trial_berakhir_pada timestamptz default now() + interval '30 days',
 langganan_berakhir_pada timestamptz,
 markup_default_persen numeric not null default 20,
 markup_per_kategori jsonb not null default '{"herbal":60}',
 lokasi_lat numeric,
 lokasi_lng numeric,
 radius_absen_meter integer not null default 150,
 bpjs_aktif boolean not null default false,
 email text,
 migration_status text not null default 'completed',
 kode_referral_platform text unique,
 direferensikan_oleh uuid references public.tenants(id),
 saldo_dompet_referral numeric not null default 0,
 telat_bayar_sejak timestamptz,
 garansi_servis_hari integer not null default 3,
 qris_image_url text,
 info_transfer_bank text,
 constraint tenants_bentuk_badan_usaha_check check (bentuk_badan_usaha in ('perorangan','cv','pt')),
 constraint tenants_migration_status_check check (migration_status in ('not_started','migrating','partially_active','completed')),
 constraint tenants_paket_check check (paket in ('basic','plus','pro')),
 constraint tenants_skala_omzet_check check (skala_omzet in ('mikro','kecil','menengah','menengah_besar')),
 constraint tenants_status_langganan_check check (status_langganan in ('trial','aktif','telat_bayar','nonaktif'))
);
create table public.user_profiles (id uuid primary key, tenant_id uuid not null references public.tenants(id), nama text, role text not null);
create table public.referral_platform_log (id uuid primary key default gen_random_uuid(), tenant_pemberi_id uuid, tenant_penerima_id uuid,
  jumlah_komisi numeric default 20000, status text default 'menunggu_upgrade', created_at timestamptz default now(), cair_pada timestamptz);
create function public.fn_current_tenant_id() returns uuid language sql stable security definer set search_path = public as $$ select tenant_id from public.user_profiles where id = auth.uid() $$;
create function public.fn_current_role() returns text language sql stable security definer set search_path = public as $$ select role from public.user_profiles where id = auth.uid() $$;

alter table public.tenants enable row level security;
create policy "Lihat tenant sendiri" on public.tenants for select using (id = fn_current_tenant_id());
create policy "Owner bisa edit data usaha sendiri" on public.tenants for update to authenticated
  using (id = fn_current_tenant_id() and fn_current_role() = 'owner') with check (id = fn_current_tenant_id() and fn_current_role() = 'owner');
alter table public.user_profiles enable row level security;
create policy "Lihat profil dalam satu tenant" on public.user_profiles for select using (tenant_id = fn_current_tenant_id());
alter table public.referral_platform_log enable row level security;
create policy "ref lihat" on public.referral_platform_log for select to authenticated
  using (tenant_pemberi_id = fn_current_tenant_id() or tenant_penerima_id = fn_current_tenant_id());

-- the production referral commission trigger (copy of the function body read from production), SECURITY DEFINER owned by the owner role
create function public.fn_proses_komisi_referral() returns trigger language plpgsql security definer set search_path = public as $$
declare log_pending record;
begin
  if new.status_langganan = 'aktif' and old.status_langganan != 'aktif' and new.direferensikan_oleh is not null then
    select * into log_pending from referral_platform_log where tenant_penerima_id = new.id and status = 'menunggu_upgrade';
    if log_pending.id is not null then
      update tenants set saldo_dompet_referral = saldo_dompet_referral + log_pending.jumlah_komisi where id = log_pending.tenant_pemberi_id;
      update referral_platform_log set status = 'cair', cair_pada = now() where id = log_pending.id;
    end if;
  end if; return new;
end $$;
create trigger trg_proses_komisi_referral after update on public.tenants for each row execute function public.fn_proses_komisi_referral();

-- fixture: A (owner oa, marketing ma), B (owner ob, referred by A, pending referral log), D (other tenant, owner od)
insert into public.tenants(id, nama_usaha, kode_referral_platform, paket, status_langganan) values
 ('a0000000-0000-4000-8000-00000000000a', 'A', 'REFAAAAAA', 'basic', 'nonaktif'),
 ('b0000000-0000-4000-8000-00000000000b', 'B', 'REFBBBBBB', 'basic', 'trial'),
 ('d0000000-0000-4000-8000-00000000000d', 'D', 'REFDDDDDD', 'pro', 'aktif');
update public.tenants set direferensikan_oleh = 'a0000000-0000-4000-8000-00000000000a' where id = 'b0000000-0000-4000-8000-00000000000b';
insert into public.user_profiles values
 ('a1000000-0000-4000-8000-0000000000a1', 'a0000000-0000-4000-8000-00000000000a', 'Owner A', 'owner'),
 ('a3000000-0000-4000-8000-0000000000a3', 'a0000000-0000-4000-8000-00000000000a', 'Marketing A', 'marketing'),
 ('b1000000-0000-4000-8000-0000000000b1', 'b0000000-0000-4000-8000-00000000000b', 'Owner B', 'owner'),
 ('d1000000-0000-4000-8000-0000000000d1', 'd0000000-0000-4000-8000-00000000000d', 'Owner D', 'owner');
insert into public.referral_platform_log(tenant_pemberi_id, tenant_penerima_id) values ('a0000000-0000-4000-8000-00000000000a', 'b0000000-0000-4000-8000-00000000000b');

-- the fixture reset (run by the database owner, replica mode so the commission trigger does not fire)
create function public.tg_reset_fixture() returns void language plpgsql as $$
begin
  perform set_config('session_replication_role', 'replica', true);
  update public.tenants set nama_usaha = 'A', paket = 'basic', status_langganan = 'nonaktif', saldo_dompet_referral = 0, telat_bayar_sejak = null,
         langganan_berakhir_pada = null, trial_berakhir_pada = '2030-01-01', kode_referral_platform = 'REFAAAAAA', direferensikan_oleh = null,
         jenis_usaha = 'apotek', alamat = null, no_whatsapp = null, logo_url = null, toko_online_aktif = false, email = null, migration_status = 'completed',
         markup_default_persen = 20, poin_per_belanja = 10000, batas_diskon_persen_staf = 20
   where id = 'a0000000-0000-4000-8000-00000000000a';
  update public.tenants set paket = 'basic', status_langganan = 'trial', saldo_dompet_referral = 0, telat_bayar_sejak = null,
         direferensikan_oleh = 'a0000000-0000-4000-8000-00000000000a' where id = 'b0000000-0000-4000-8000-00000000000b';
  update public.referral_platform_log set status = 'menunggu_upgrade', cair_pada = null;
  perform set_config('session_replication_role', 'origin', true);
end $$;
