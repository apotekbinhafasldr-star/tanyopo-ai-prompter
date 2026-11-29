-- DBH2-TENANTS-GUARD v1, tahap OBSERVE (LINOE). BELUM DITERAPKAN ke database mana pun: penerapan butuh persetujuan Founder terpisah
-- (APPROVE DBH2-TENANTS-GUARD-OBSERVE-APPLY). Migrasi ini TIDAK dijalankan oleh PR yang memuatnya.
--
-- Masalah (REAL, preflight baca-saja produksi 29 Nov 2026; desain G-READINESS bagian 19): public.tenants dipakai bersama LINOE, UMKMpro dan PUBLOE.
-- Policy "Owner bisa edit data usaha sendiri" mengizinkan UPDATE baris tenant sendiri tanpa batas kolom, authenticated memegang UPDATE tabel penuh,
-- dan tidak ada trigger penghalang. Setiap pelanggan LINOE otomatis owner tenant sendiri, sehingga lewat PostgREST (PATCH /tenants?id=eq.<sendiri>)
-- ia dapat mengubah paket, status_langganan, telat_bayar_sejak, langganan_berakhir_pada, saldo_dompet_referral, dan memicu komisi referral tanpa bayar.
-- Kuota/biaya AI LINOE TIDAK membaca tenants (terbukti); kerugian nyata ada pada produk lain dan dompet referral.
--
-- Isi: SATU fungsi trigger dan SATU trigger BEFORE UPDATE pada public.tenants. Tidak ada perubahan kolom, hak (ACL), policy, atau data.
--   Hanya peran klien PostgREST (current_user in ('anon','authenticated')) yang dibatasi. service_role (cron/Edge Function: midtrans-webhook,
--   cek-status-langganan-harian), postgres (SQL Editor/migrasi), dan fungsi SECURITY DEFINER milik postgres (fn_proses_komisi_referral, handle_new_user)
--   TIDAK terpengaruh. Pola sama dengan trigger produksi fn_block_client_subscription_update.
--   10 kolom dilindungi (kelas 2): id, created_at, paket, status_langganan, trial_berakhir_pada, langganan_berakhir_pada, telat_bayar_sejak,
--   saldo_dompet_referral, kode_referral_platform, direferensikan_oleh. 23 kolom lain (kelas 1 dan 3) tetap boleh ditulis owner. Menulis ulang
--   baris penuh dengan nilai kelas 2 yang sama (no-op) lolos, jadi klien UMKMpro/PUBLOE yang mengirim semua kolom tidak patah.
--
-- OBSERVE BUKAN PENUTUPAN S-1: selama mode OBSERVE semua jalur eksploit tetap terbuka (hanya tercatat di log). Celah S-1 baru tertutup setelah ENFORCE diterapkan.
--   Batas yang diketahui (diuji sebagai K1-K6 di supabase/tests/tenants-guard/t_review.sql): role anak/anggota anon-authenticated, SET ROLE ke role istimewa oleh session user,
--   RPC SECURITY DEFINER yang menulis tenants dari argumen klien, INSERT bila kelak ada policy INSERT, pembulatan timestamp klien, hak TRIGGER bawaan.
-- MODE: berkas ini memasang mode OBSERVE (v_enforce = false): pelanggaran HANYA dicatat sebagai WARNING 'TENANTS_GUARD_OBSERVE role=.. tenant=.. cols=..'
--   di log Postgres (nama kolom dan id tenant, tanpa nilai), tulis tetap lolos. Mode ENFORCE (tolak 42501 TENANT_PROTECTED_COLUMN) HANYA lewat berkas
--   tahap terpisah supabase/staged/20261129160000_tenants_protected_columns_guard/enforce.sql, sengaja DI LUAR supabase/migrations agar tidak ikut
--   diterapkan otomatis (db push / daftar migrasi tertunda). ENFORCE hanya setelah observasi bersih dan konfirmasi pemilik UMKMpro/PUBLOE.
--   Menjalankan ulang berkas ini saat fungsi sudah ENFORCE DITOLAK (G5): tidak ada penurunan diam-diam. Kembali ke OBSERVE: berkas
--   supabase/rollback/20261129160000_tenants_protected_columns_guard.down-to-observe.sql.
--
-- Prasyarat (precheck, bila gagal seluruh transaksi batal tanpa efek):
--   G0 tabel ada; G1 10 kolom terlindungi ada; G2 jumlah kolom tenants tepat 33 (klasifikasi 33 kolom harus ditinjau ulang bila bergeser);
--   G3 tidak ada trigger lain pada tenants selain trg_proses_komisi_referral (trigger bernama sama milik pihak lain tidak ditimpa); G4 nama fungsi tidak dipakai objek lain; G5 tidak menurunkan ENFORCE.
-- Kunci: CREATE TRIGGER mengambil SHARE ROW EXCLUSIVE sesaat (12 baris); lock_timeout 3s; jalankan di jam sepi, ulangi bila timeout.
-- Tidak menyentuh: data, ACL, policy, kolom, handle_new_user, fn_proses_komisi_referral, fn_current_*, modul UMKMpro/PUBLOE/MITAPENG.
-- Rollback: supabase/rollback/20261129160000_tenants_protected_columns_guard.down.sql (hapus penuh) atau .down-to-observe.sql (kembali OBSERVE).
begin;

set local lock_timeout = '3s';
set local statement_timeout = '30s';

do $$
begin
  if to_regclass('public.tenants') is null then raise exception 'G0 public.tenants tidak ada'; end if;
  if (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'tenants'
        and column_name in ('id', 'created_at', 'paket', 'status_langganan', 'trial_berakhir_pada', 'langganan_berakhir_pada',
                            'telat_bayar_sejak', 'saldo_dompet_referral', 'kode_referral_platform', 'direferensikan_oleh')) <> 10
  then raise exception 'G1 10 kolom terlindungi tidak lengkap (skema bergeser)'; end if;
  if (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'tenants') <> 33
  then raise exception 'G2 jumlah kolom tenants <> 33: klasifikasi 33 kolom harus ditinjau ulang sebelum apply'; end if;
  if exists (select 1 from pg_trigger where tgrelid = 'public.tenants'::regclass and not tgisinternal
             and tgname not in ('trg_proses_komisi_referral', 'trg_aa_guard_tenants_protected'))
  then raise exception 'G3 ada trigger lain pada tenants (urutan/efek harus ditinjau)'; end if;
  if exists (select 1 from pg_trigger t join pg_proc p on p.oid = t.tgfoid
              where t.tgrelid = 'public.tenants'::regclass and t.tgname = 'trg_aa_guard_tenants_protected'
                and not (p.pronamespace = 'public'::regnamespace and p.proname = 'fn_guard_tenants_protected_cols' and p.prosrc like '%TENANT_PROTECTED_COLUMN%'))
  then raise exception 'G3 trigger bernama trg_aa_guard_tenants_protected sudah ada dan bukan milik migrasi ini (tidak ditimpa)'; end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = 'fn_guard_tenants_protected_cols'
               and p.prosrc not like '%TENANT_PROTECTED_COLUMN%')
  then raise exception 'G4 nama fungsi guard sudah dipakai objek lain'; end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = 'fn_guard_tenants_protected_cols'
               and p.prosrc like '%v_enforce constant boolean := true;%')
  then raise exception 'G5 guard sudah ENFORCE: migrasi OBSERVE ditolak (tidak menurunkan diam-diam); gunakan down-to-observe bila memang perlu'; end if;
end $$;

create or replace function public.fn_guard_tenants_protected_cols()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_enforce constant boolean := false;   -- false = OBSERVE (hanya WARNING di log), true = ENFORCE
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

drop trigger if exists trg_aa_guard_tenants_protected on public.tenants;
create trigger trg_aa_guard_tenants_protected
  before update on public.tenants
  for each row execute function public.fn_guard_tenants_protected_cols();
alter table public.tenants enable always trigger trg_aa_guard_tenants_protected;

do $$
begin
  if not exists (select 1 from pg_trigger where tgrelid = 'public.tenants'::regclass and tgname = 'trg_aa_guard_tenants_protected' and tgenabled = 'A')
  then raise exception 'V1 trigger guard tidak aktif'; end if;
  if not exists (select 1 from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace
                   and prosrc like '%v_enforce constant boolean := false;%')
  then raise exception 'V2 mode OBSERVE tidak terpasang'; end if;
  if has_function_privilege('authenticated', 'public.fn_guard_tenants_protected_cols()', 'execute')
     or has_function_privilege('anon', 'public.fn_guard_tenants_protected_cols()', 'execute')
  then raise exception 'V3 EXECUTE fungsi guard masih terbuka untuk anon/authenticated'; end if;
end $$;

commit;
