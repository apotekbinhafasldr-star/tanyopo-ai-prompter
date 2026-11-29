-- Suite ENFORCE: guard installed with v_enforce = true. Negative (N*), positive (P*/E*/S*), RLS (R*), INSERT/DELETE unchanged (I*), drift (D*).
-- Every protected column is exercised one by one; every unprotected column is exercised one by one. SYNTHETIC data, THROW-AWAY database.
\ir helpers.sql
create function tg_hash() returns text language sql volatile as $f$ select md5(to_jsonb(t)::text) from public.tenants t where id = 'a0000000-0000-4000-8000-00000000000a' $f$;
create function tg_t_invoker() returns void language sql as $f$ update public.tenants set paket = 'pro' where id = public.fn_current_tenant_id() $f$;
create function tg_t_definer() returns void language sql security definer set search_path = public as $f$ update public.tenants set paket = 'plus' where id = 'a0000000-0000-4000-8000-00000000000a' $f$;
create function tg_replica(p text) returns text language plpgsql as $f$ begin perform set_config('session_replication_role', 'replica', true); return as_owner(p); end $f$;
select chk('P00 enforce: the guard is in ENFORCE mode and the trigger is ENABLE ALWAYS', (select prosrc ~ 'v_enforce constant boolean := true;' from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace)
  and exists (select 1 from pg_trigger where tgrelid = 'public.tenants'::regclass and tgname = 'trg_aa_guard_tenants_protected' and tgenabled = 'A'));
update public.tenants set telat_bayar_sejak = now() - interval '5 days' where id = :'A';

select tg_hash() as h0 \gset
select chk('N01 owner changes paket: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set paket = ''pro'' where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: paket' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N02 owner changes status_langganan: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set status_langganan = ''aktif'' where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: status_langganan' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N03 owner changes saldo_dompet_referral: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set saldo_dompet_referral = 999999 where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: saldo_dompet_referral' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N04 owner changes trial_berakhir_pada: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set trial_berakhir_pada = now() + interval ''1 year'' where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: trial_berakhir_pada' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N05 owner changes langganan_berakhir_pada: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set langganan_berakhir_pada = now() + interval ''1 year'' where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: langganan_berakhir_pada' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N06 owner changes telat_bayar_sejak: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set telat_bayar_sejak = null where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: telat_bayar_sejak' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N07 owner changes kode_referral_platform: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set kode_referral_platform = ''VANITY'' where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: kode_referral_platform' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N08 owner changes direferensikan_oleh: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set direferensikan_oleh = ''d0000000-0000-4000-8000-00000000000d'' where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: direferensikan_oleh' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N09 owner changes created_at: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set created_at = now() - interval ''10 years'' where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: created_at' and tg_hash() = :'h0');
select tg_hash() as h0 \gset
select chk('N10 owner changes id: refused 42501 TENANT_PROTECTED_COLUMN, detail names the column, row unchanged',
  as_owner('update public.tenants set id = gen_random_uuid() where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: id' and tg_hash() = :'h0');

select chk('N11 mixed update (nama_usaha + paket) is refused as a whole: nothing partial', as_owner('update public.tenants set nama_usaha = ''Z'', paket = ''pro'' where id = fn_current_tenant_id()') like '42501:%' and tcol('nama_usaha') = 'A' and tcol('paket') = 'basic');
select chk('N12 INVOKER function written by another product that writes paket: refused', as_owner('select public.tg_t_invoker()') like '42501:TENANT_PROTECTED_COLUMN%' and tcol('paket') = 'basic');
select chk('N13 client cannot DISABLE the trigger', as_owner('alter table public.tenants disable trigger trg_aa_guard_tenants_protected') like '42501:%');
select chk('N14 client cannot DROP the trigger', as_owner('drop trigger trg_aa_guard_tenants_protected on public.tenants') like '42501:%');
select chk('N15 client cannot call the guard function directly', as_owner('select public.fn_guard_tenants_protected_cols()') like '42501:%');
select chk('N16 referred owner B self-activation is refused and mints NO commission (saldo A stays 0, log still pending)', as_ownerB('update public.tenants set status_langganan = ''aktif'' where id = fn_current_tenant_id()') like '42501:TENANT_PROTECTED_COLUMN%'
  and tcol('saldo_dompet_referral')::numeric = 0 and tcolB('status_langganan') = 'trial' and tlog() = 'menunggu_upgrade');
select chk('N17 client cannot leave the guard out through session_replication_role (SET refused)', as_owner('set session_replication_role = replica') like '42501:%');
select chk('N18 ENABLE ALWAYS: even in replica mode the guard still refuses the client', tg_replica('update public.tenants set paket = ''pro'' where id = fn_current_tenant_id()') like '42501:TENANT_PROTECTED_COLUMN%' and tcol('paket') = 'basic');
select chk('N19 client cannot change the function body (CREATE OR REPLACE refused)', as_owner('create or replace function public.fn_guard_tenants_protected_cols() returns trigger language plpgsql as $x$ begin return new; end $x$') like '42501:%');
select chk('N20 a statement without WHERE (RLS limits it to tenant A) cannot sneak a protected change', as_owner('update public.tenants set paket = ''pro''') like '42501:TENANT_PROTECTED_COLUMN%' and tcol('paket') = 'basic');
select chk('N21 two protected columns in one write: the detail lists both', as_owner('update public.tenants set paket = ''pro'', saldo_dompet_referral = 1 where id = fn_current_tenant_id()') = '42501:TENANT_PROTECTED_COLUMN|kolom: paket,saldo_dompet_referral');
select chk('N22 the guard function is not executable by anon or authenticated', not has_function_privilege('anon', 'public.fn_guard_tenants_protected_cols()', 'execute') and not has_function_privilege('authenticated', 'public.fn_guard_tenants_protected_cols()', 'execute'));

select chk('E01 owner changes nama_usaha', as_owner('update public.tenants set nama_usaha = ''A2'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('nama_usaha') = 'A2');
select chk('E02 UMKMpro profile pattern: five columns at once (alamat, email, jenis_usaha, nama_usaha, no_whatsapp)', as_owner('update public.tenants set alamat = ''jl'', email = ''o@example.invalid'', jenis_usaha = ''klinik'', nama_usaha = ''A3'', no_whatsapp = ''62811'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('E03 UMKMpro pattern: logo_url', as_owner('update public.tenants set logo_url = ''https://x.invalid/l.png'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('E04 UMKMpro pattern: toko_online_aktif', as_owner('update public.tenants set toko_online_aktif = true where id = fn_current_tenant_id()') = 'OK:1');
select chk('E05 UMKMpro pattern: migration_status (class 3, must not be blocked)', as_owner('update public.tenants set migration_status = ''migrating'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('migration_status') = 'migrating');
select chk('E06 markup, discount cap and points settings (class 3)', as_owner('update public.tenants set markup_default_persen = 30, batas_diskon_persen_staf = 10, poin_per_belanja = 5000, nilai_tukar_poin = 200 where id = fn_current_tenant_id()') = 'OK:1');
select chk('E07 a client that rewrites the FULL row with the SAME protected values is not broken (no-op)', as_owner('update public.tenants set id = id, created_at = created_at, paket = paket, status_langganan = status_langganan, trial_berakhir_pada = trial_berakhir_pada, langganan_berakhir_pada = langganan_berakhir_pada, telat_bayar_sejak = telat_bayar_sejak, saldo_dompet_referral = saldo_dompet_referral, kode_referral_platform = kode_referral_platform, direferensikan_oleh = direferensikan_oleh, nama_usaha = ''A4'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('nama_usaha') = 'A4');
select chk('E08 a literal protected value equal to the stored one passes (paket = ''basic'')', as_owner('update public.tenants set paket = ''basic'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('E09 NULL to NULL passes (langganan_berakhir_pada = NULL while NULL)', as_owner('update public.tenants set langganan_berakhir_pada = null where id = fn_current_tenant_id()') = 'OK:1');
select chk('E10 a client that sends the row back as it read it passes', as_owner('update public.tenants t set nama_usaha = r.nama_usaha, paket = r.paket, status_langganan = r.status_langganan, saldo_dompet_referral = r.saldo_dompet_referral, telat_bayar_sejak = r.telat_bayar_sejak from (select * from public.tenants where id = fn_current_tenant_id()) r where t.id = r.id') = 'OK:1');

select chk('P-nama_usaha owner changes nama_usaha (class 1/3): allowed', as_owner('update public.tenants set nama_usaha = ''x'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-jenis_usaha owner changes jenis_usaha (class 1/3): allowed', as_owner('update public.tenants set jenis_usaha = ''klinik'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-skala_omzet owner changes skala_omzet (class 1/3): allowed', as_owner('update public.tenants set skala_omzet = ''kecil'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-bentuk_badan_usaha owner changes bentuk_badan_usaha (class 1/3): allowed', as_owner('update public.tenants set bentuk_badan_usaha = ''cv'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-alamat owner changes alamat (class 1/3): allowed', as_owner('update public.tenants set alamat = ''jl contoh'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-no_whatsapp owner changes no_whatsapp (class 1/3): allowed', as_owner('update public.tenants set no_whatsapp = ''62812000'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-logo_url owner changes logo_url (class 1/3): allowed', as_owner('update public.tenants set logo_url = ''https://x.invalid/l.png'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-toko_online_aktif owner changes toko_online_aktif (class 1/3): allowed', as_owner('update public.tenants set toko_online_aktif = true where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-wajib_approval_stok owner changes wajib_approval_stok (class 1/3): allowed', as_owner('update public.tenants set wajib_approval_stok = true where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-batas_diskon_persen_staf owner changes batas_diskon_persen_staf (class 1/3): allowed', as_owner('update public.tenants set batas_diskon_persen_staf = 15 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-poin_per_belanja owner changes poin_per_belanja (class 1/3): allowed', as_owner('update public.tenants set poin_per_belanja = 5000 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-nilai_tukar_poin owner changes nilai_tukar_poin (class 1/3): allowed', as_owner('update public.tenants set nilai_tukar_poin = 50 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-markup_default_persen owner changes markup_default_persen (class 1/3): allowed', as_owner('update public.tenants set markup_default_persen = 25 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-markup_per_kategori owner changes markup_per_kategori (class 1/3): allowed', as_owner('update public.tenants set markup_per_kategori = ''{"a":1}''::jsonb where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-lokasi_lat owner changes lokasi_lat (class 1/3): allowed', as_owner('update public.tenants set lokasi_lat = -6.2 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-lokasi_lng owner changes lokasi_lng (class 1/3): allowed', as_owner('update public.tenants set lokasi_lng = 106.8 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-radius_absen_meter owner changes radius_absen_meter (class 1/3): allowed', as_owner('update public.tenants set radius_absen_meter = 200 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-bpjs_aktif owner changes bpjs_aktif (class 1/3): allowed', as_owner('update public.tenants set bpjs_aktif = true where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-email owner changes email (class 1/3): allowed', as_owner('update public.tenants set email = ''a@example.invalid'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-migration_status owner changes migration_status (class 1/3): allowed', as_owner('update public.tenants set migration_status = ''migrating'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-garansi_servis_hari owner changes garansi_servis_hari (class 1/3): allowed', as_owner('update public.tenants set garansi_servis_hari = 7 where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-qris_image_url owner changes qris_image_url (class 1/3): allowed', as_owner('update public.tenants set qris_image_url = ''https://x.invalid/q.png'' where id = fn_current_tenant_id()') = 'OK:1');
select chk('P-info_transfer_bank owner changes info_transfer_bank (class 1/3): allowed', as_owner('update public.tenants set info_transfer_bank = ''BANK 000'' where id = fn_current_tenant_id()') = 'OK:1');

select tg_reset_fixture();
select chk('D01 classification is complete: the 10 protected + 23 free columns are exactly the 33 columns of public.tenants',
  (select array_agg(column_name::text order by column_name) from information_schema.columns where table_schema = 'public' and table_name = 'tenants')
  = (select array_agg(c order by c) from unnest(array['nama_usaha','jenis_usaha','skala_omzet','bentuk_badan_usaha','alamat','no_whatsapp','logo_url','toko_online_aktif','wajib_approval_stok','batas_diskon_persen_staf','poin_per_belanja','nilai_tukar_poin','markup_default_persen','markup_per_kategori','lokasi_lat','lokasi_lng','radius_absen_meter','bpjs_aktif','email','migration_status','garansi_servis_hari','qris_image_url','info_transfer_bank','id','created_at','paket','status_langganan','trial_berakhir_pada','langganan_berakhir_pada','telat_bayar_sejak','saldo_dompet_referral','kode_referral_platform','direferensikan_oleh']) c));
select chk('D02 the protected set compared by the function equals the 10 protected columns of the map',
  (select count(*) from unnest(array['id','created_at','paket','status_langganan','trial_berakhir_pada','langganan_berakhir_pada','telat_bayar_sejak','saldo_dompet_referral','kode_referral_platform','direferensikan_oleh']) c where (select prosrc from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace) like '%new.' || c || ' %') = 10);

select chk('S01 service_role writes status_langganan and telat_bayar_sejak (cek-status-langganan-harian pattern)', as_srv('update public.tenants set status_langganan = ''telat_bayar'', telat_bayar_sejak = now() where id = ''a0000000-0000-4000-8000-00000000000a''') = 'OK:1' and tcol('status_langganan') = 'telat_bayar');
select chk('S02 service_role sets nonaktif', as_srv('update public.tenants set status_langganan = ''nonaktif'' where id = ''a0000000-0000-4000-8000-00000000000a''') = 'OK:1');
select chk('S03 service_role activates a plan (midtrans-webhook pattern): paket, langganan_berakhir_pada, trial, saldo', as_srv('update public.tenants set status_langganan = ''aktif'', paket = ''pro'', langganan_berakhir_pada = now() + interval ''30 days'', trial_berakhir_pada = now(), telat_bayar_sejak = null, saldo_dompet_referral = 1 where id = ''a0000000-0000-4000-8000-00000000000a''') = 'OK:1' and tcol('paket') = 'pro');
select tg_reset_fixture();
update public.tenants set paket = 'plus', saldo_dompet_referral = 3 where id = :'A';
select chk('S04 the database owner role (SQL Editor, migrations) writes protected columns', tcol('paket') = 'plus' and tcol('saldo_dompet_referral')::numeric = 3);
select tg_reset_fixture();
select chk('S05 SECURITY DEFINER function owned by the owner role, called by authenticated, writes paket: allowed', as_owner('select public.tg_t_definer()') = 'OK:1' and tcol('paket') = 'plus');
select tg_reset_fixture();
select chk('S06 service_role activates referred tenant B: the production commission trigger still pays A 20000 and closes the log', as_srv('update public.tenants set status_langganan = ''aktif'' where id = ''b0000000-0000-4000-8000-00000000000b''') = 'OK:1'
  and tcol('saldo_dompet_referral')::numeric = 20000 and tlog() = 'cair');
select tg_reset_fixture();
select chk('S07 service_role INSERT and DELETE of a tenant stay possible', as_srv('insert into public.tenants(id, nama_usaha) values (''e0000000-0000-4000-8000-00000000000e'', ''E'')') = 'OK:1' and as_srv('delete from public.tenants where id = ''e0000000-0000-4000-8000-00000000000e''') = 'OK:1');

select chk('R01 owner of tenant B cannot touch tenant A (0 rows)', as_ownerB('update public.tenants set nama_usaha = ''hack'' where id = ''a0000000-0000-4000-8000-00000000000a''') = 'OK:0' and tcol('nama_usaha') = 'A');
select chk('R02 marketing user of tenant A cannot update tenants at all (0 rows)', as_role('authenticated', 'a3000000-0000-4000-8000-0000000000a3', 'update public.tenants set nama_usaha = ''hack'' where id = ''a0000000-0000-4000-8000-00000000000a''') = 'OK:0');
select chk('R03 anon updates 0 rows', as_role('anon', null, 'update public.tenants set nama_usaha = ''hack''') = 'OK:0');
select chk('R04 owner reads exactly its own tenant', as_owner('select 1 from public.tenants having count(*) = 1') = 'OK:1');
select chk('I01 authenticated INSERT into tenants is still refused by RLS (42501)', as_owner('insert into public.tenants(id, nama_usaha) values (gen_random_uuid(), ''x'')') like '42501:%');
select chk('I02 authenticated DELETE from tenants still deletes nothing (no DELETE policy)', as_owner('delete from public.tenants where id = fn_current_tenant_id()') = 'OK:0');
select tg_reset_fixture();
drop function tg_t_invoker(); drop function tg_t_definer(); drop function tg_replica(text); drop function tg_hash();
select case when ok then 'PASS ' else 'FAIL ' end || n from chk_r order by seq;
