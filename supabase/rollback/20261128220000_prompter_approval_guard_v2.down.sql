-- Rollback untuk 20261128220000_prompter_approval_guard_v2.sql. Idempoten (aman diulang). Tidak menyentuh data baris.
-- DEFAULT AMAN: melepas trigger, fungsi, indeks, dan kebijakan DELETE, TETAPI TIDAK mengembalikan hak yang dicabut migrasi
-- (TRUNCATE/TRIGGER/REFERENCES dari anon+authenticated; INSERT/UPDATE/DELETE dari anon). Pola sama dengan #190: pencabutan hak adalah
-- pengurangan permukaan serangan yang tidak boleh dibuka lagi oleh rollback. Keadaan hak persis sebelum migrasi (rentan: setiap pengguna
-- dapat TRUNCATE tabel approval) hanya tersedia lewat berkas terpisah ...down-reopen-grants.sql yang harus dipilih sadar.
-- TRADE-OFF: setelah rollback, pagar DB hilang dan approval baru TIDAK lagi distempel DB; kode aplikasi baru menolak launch approval tanpa
-- stempel (fail-closed), jadi launch baru berhenti sampai migrasi diterapkan ulang atau kode lama dipulihkan. Pencabutan hak tidak mengganggu aplikasi
-- (aplikasi tidak memakai TRUNCATE/TRIGGER/REFERENCES; anon tidak punya jalur tulis yang sah).
-- Baris yang sudah memuat kunci context.guard tetap sah dibaca (kunci tambahan tidak berbahaya).
-- PERHATIAN URUTAN: kode aplikasi baru hanya menerima snapshot v2 (fail-closed) dan TIDAK bergantung pada migrasi ini, jadi rollback
-- database tidak memerlukan rilis balik aplikasi. Setelah rollback, pagar INSERT/UPDATE/DELETE di basis data hilang (hanya pagar aplikasi).
-- Kebijakan SELECT/INSERT/UPDATE lama tidak diubah oleh migrasi sehingga tidak perlu dipulihkan.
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

commit;
