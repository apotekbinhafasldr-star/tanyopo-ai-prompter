-- Rollback untuk 20261128220000_prompter_approval_guard_v2.sql. Idempoten (aman diulang). Tidak menyentuh data baris.
-- DEFAULT AMAN = ROLLBACK DENGAN PENGUNCIAN. Melepas trigger, fungsi, indeks, dan kebijakan DELETE, dan SEKALIGUS mencabut INSERT/UPDATE/DELETE
-- dari authenticated dan anon (serta TRUNCATE/TRIGGER/REFERENCES). Tanpa trigger, hak tulis authenticated akan membuka kembali celah
-- manipulasi approval (status, context, decided_by), jadi tulis ditutup: SELECT tetap jalan (halaman dibaca), service_role tidak terpengaruh.
-- Kolom guard_version DIPERTAHANKAN (tanpa kehilangan data; nilainya tak dapat dipalsukan karena authenticated tidak bisa menulis).
-- DAMPAK: selama terkunci, pengajuan/keputusan/pembatalan approval dari aplikasi gagal (fail-closed, aplikasi menampilkan pesan terkunci);
--         launch menolak approval tanpa guard_version = 2.
-- PROSEDUR PEMULIHAN AMAN: (1) PILIHAN UTAMA: terapkan ulang 20261128220000_prompter_approval_guard_v2.sql (idempoten; memasang trigger LALU
--   membuka tulis authenticated; baris tidak berubah). (2) DARURAT, hanya dengan keputusan pemilik sistem sadar akan kerentanan:
--   ...down-reopen-grants.sql (mengembalikan hak tepat seperti sebelum migrasi, TANPA pagar). Tidak pernah otomatis.
-- Baris yang sudah memuat context.guard atau guard_version tetap sah dibaca. Kebijakan SELECT/INSERT/UPDATE lama tidak diubah.
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

drop trigger if exists prompter_approvals_guard_insert_trg on public.prompter_approvals;
drop trigger if exists prompter_approvals_guard_update_trg on public.prompter_approvals;
drop trigger if exists prompter_approvals_guard_delete_trg on public.prompter_approvals;

drop function if exists public.prompter_approvals_guard_insert();
drop function if exists public.prompter_approvals_guard_update();
drop function if exists public.prompter_approvals_guard_delete();
drop function if exists public.prompter_approval_destination_snapshot(jsonb, jsonb);
drop function if exists public.prompter_copy_fingerprint_v2(jsonb);

drop index if exists public.prompter_approvals_one_active_launch;
drop policy if exists "Pengaju mencabut approval PENDING sendiri" on public.prompter_approvals;

revoke insert, update, delete, truncate, trigger, references on table public.prompter_approvals from public, anon, authenticated;

commit;
