-- DBH2-TENANTS-GUARD v1, tahap ENFORCE (LINOE). BERKAS TAHAP, BUKAN MIGRASI: sengaja di luar supabase/migrations agar tidak ikut diterapkan
-- otomatis. BELUM DITERAPKAN ke database mana pun. Penerapan butuh persetujuan Founder terpisah (APPROVE DBH2-TENANTS-GUARD-ENFORCE-APPLY),
-- HANYA setelah (1) tahap OBSERVE terpasang dan log 'TENANTS_GUARD_OBSERVE' diamati 3-7 hari tanpa penulis sah yang tak dikenal, dan
-- (2) pemilik UMKMpro/PUBLOE mengonfirmasi bahwa klien mereka tidak menulis kolom kelas 2 (paket, status_langganan, trial_berakhir_pada,
-- langganan_berakhir_pada, telat_bayar_sejak, saldo_dompet_referral, kode_referral_platform, direferensikan_oleh, id, created_at).
-- Isi: hanya mengganti badan fungsi guard (CREATE OR REPLACE) dari OBSERVE ke ENFORCE; trigger, ACL, policy, kolom, dan data tidak disentuh.
-- Badan fungsi IDENTIK dengan migrasi OBSERVE kecuali satu konstanta (diuji statis). Idempoten (aman diulang).
-- Setelah apply: jalankan verify_readonly.sql (V1-V6); V2 harus true. Kembali ke OBSERVE: rollback/..down-to-observe.sql (< 1 menit).
begin;

set local lock_timeout = '3s';
set local statement_timeout = '30s';

do $$
begin
  if to_regclass('public.tenants') is null then raise exception 'E0 public.tenants tidak ada'; end if;
  if (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'tenants') <> 33
  then raise exception 'E1 jumlah kolom tenants <> 33: klasifikasi harus ditinjau ulang sebelum ENFORCE'; end if;
  if not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = 'fn_guard_tenants_protected_cols'
                   and p.prosrc like '%TENANT_PROTECTED_COLUMN%')
  then raise exception 'E2 tahap OBSERVE belum terpasang: terapkan migrasi OBSERVE lebih dahulu'; end if;
  if not exists (select 1 from pg_trigger t where t.tgrelid = 'public.tenants'::regclass and t.tgname = 'trg_aa_guard_tenants_protected'
                   and t.tgenabled = 'A' and t.tgfoid = 'public.fn_guard_tenants_protected_cols()'::regprocedure)
  then raise exception 'E3 trigger guard tidak terpasang/aktif pada tenants'; end if;
  if exists (select 1 from pg_trigger where tgrelid = 'public.tenants'::regclass and not tgisinternal
             and tgname not in ('trg_proses_komisi_referral', 'trg_aa_guard_tenants_protected'))
  then raise exception 'E4 ada trigger lain pada tenants (urutan/efek harus ditinjau)'; end if;
end $$;

create or replace function public.fn_guard_tenants_protected_cols()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_enforce constant boolean := true;    -- false = OBSERVE (hanya WARNING di log), true = ENFORCE
  v_cols text[] := '{}';
begin
  -- Pola sama dengan fn_block_client_subscription_update (produksi): hanya peran klien PostgREST yang dibatasi.
  -- service_role, postgres, dan fungsi SECURITY DEFINER milik postgres (current_user = postgres) tidak terganggu.
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;
  if new.id                      is distinct from old.id                      then v_cols := array_append(v_cols, 'id'); end if;
  if new.created_at              is distinct from old.created_at              then v_cols := array_append(v_cols, 'created_at'); end if;
  if new.paket                   is distinct from old.paket                   then v_cols := array_append(v_cols, 'paket'); end if;
  if new.status_langganan        is distinct from old.status_langganan        then v_cols := array_append(v_cols, 'status_langganan'); end if;
  if new.trial_berakhir_pada     is distinct from old.trial_berakhir_pada     then v_cols := array_append(v_cols, 'trial_berakhir_pada'); end if;
  if new.langganan_berakhir_pada is distinct from old.langganan_berakhir_pada then v_cols := array_append(v_cols, 'langganan_berakhir_pada'); end if;
  if new.telat_bayar_sejak       is distinct from old.telat_bayar_sejak       then v_cols := array_append(v_cols, 'telat_bayar_sejak'); end if;
  if new.saldo_dompet_referral   is distinct from old.saldo_dompet_referral   then v_cols := array_append(v_cols, 'saldo_dompet_referral'); end if;
  if new.kode_referral_platform  is distinct from old.kode_referral_platform  then v_cols := array_append(v_cols, 'kode_referral_platform'); end if;
  if new.direferensikan_oleh     is distinct from old.direferensikan_oleh     then v_cols := array_append(v_cols, 'direferensikan_oleh'); end if;
  if cardinality(v_cols) = 0 then
    return new;                                   -- tulis ulang nilai sama (no-op) atau kolom kelas 1/3 saja: lolos
  end if;
  if v_enforce then
    raise exception 'TENANT_PROTECTED_COLUMN'
      using errcode = '42501', detail = 'kolom: ' || array_to_string(v_cols, ','),
            hint = 'Kolom paket, langganan, dan referral hanya dapat diubah oleh server tepercaya.';
  end if;
  raise warning 'TENANTS_GUARD_OBSERVE role=% tenant=% cols=%', current_user, old.id, array_to_string(v_cols, ',');
  return new;
end $$;

revoke all on function public.fn_guard_tenants_protected_cols() from public, anon, authenticated;

do $$
begin
  if not exists (select 1 from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace
                   and prosrc like '%v_enforce constant boolean := true;%')
  then raise exception 'V2 mode ENFORCE tidak terpasang'; end if;
  if not exists (select 1 from pg_trigger where tgrelid = 'public.tenants'::regclass and tgname = 'trg_aa_guard_tenants_protected' and tgenabled = 'A')
  then raise exception 'V1 trigger guard tidak aktif'; end if;
  if has_function_privilege('authenticated', 'public.fn_guard_tenants_protected_cols()', 'execute')
     or has_function_privilege('anon', 'public.fn_guard_tenants_protected_cols()', 'execute')
  then raise exception 'V3 EXECUTE fungsi guard masih terbuka untuk anon/authenticated'; end if;
end $$;

commit;
