-- Rollback penuh untuk 20261129160000_tenants_protected_columns_guard.sql. Idempoten (aman diulang). Tidak menyentuh data, ACL, policy, atau kolom.
-- Melepas HANYA trigger trg_aa_guard_tenants_protected dan fungsi fn_guard_tenants_protected_cols milik migrasi ini (diperiksa lewat penanda
-- TENANT_PROTECTED_COLUMN dan pemilik fungsi trigger); objek bernama sama milik pihak lain TIDAK dihapus, rollback gagal dan batal seluruhnya.
-- TIDAK ADA GRANT/REVOKE: rollback ini tidak membuka hak apa pun yang tidak ada sebelum migrasi. Konsekuensi: perlindungan kolom hilang dan
-- keadaan kembali seperti sebelum migrasi (celah S-1 terbuka kembali, lihat G-READINESS bagian 19). Bila yang dibutuhkan hanya berhenti menolak klien,
-- pakai ...down-to-observe.sql (guard tetap terpasang dan hanya mencatat). Pemulihan: terapkan ulang migrasi (idempoten).
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

do $$
begin
  if to_regclass('public.tenants') is not null and exists (
       select 1 from pg_trigger t join pg_proc p on p.oid = t.tgfoid
        where t.tgrelid = 'public.tenants'::regclass and t.tgname = 'trg_aa_guard_tenants_protected'
          and not (p.pronamespace = 'public'::regnamespace and p.proname = 'fn_guard_tenants_protected_cols' and p.prosrc like '%TENANT_PROTECTED_COLUMN%'))
  then raise exception 'D1 trigger trg_aa_guard_tenants_protected bukan milik migrasi ini: tidak dihapus'; end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = 'fn_guard_tenants_protected_cols'
               and p.prosrc not like '%TENANT_PROTECTED_COLUMN%')
  then raise exception 'D2 fungsi fn_guard_tenants_protected_cols bukan milik migrasi ini: tidak dihapus'; end if;
end $$;

drop trigger if exists trg_aa_guard_tenants_protected on public.tenants;
drop function if exists public.fn_guard_tenants_protected_cols();

do $$
begin
  if to_regprocedure('public.fn_guard_tenants_protected_cols()') is not null
     or (to_regclass('public.tenants') is not null and exists (select 1 from pg_trigger where tgrelid = 'public.tenants'::regclass and tgname = 'trg_aa_guard_tenants_protected'))
  then raise exception 'R1 objek guard masih ada setelah rollback'; end if;
end $$;

commit;
