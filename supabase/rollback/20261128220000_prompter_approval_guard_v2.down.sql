-- Rollback untuk 20261128220000_prompter_approval_guard_v2.sql. Idempoten (aman diulang). Tidak menyentuh data baris.
-- Mengembalikan hak ke keadaan produksi yang dibuktikan preflight (Q6: anon dan authenticated memegang semua hak tabel).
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
drop function if exists public.prompter_copy_fingerprint_v2(jsonb);

drop index if exists public.prompter_approvals_one_active_launch;
drop policy if exists "Pengaju mencabut approval PENDING sendiri" on public.prompter_approvals;

grant truncate, trigger, references on table public.prompter_approvals to anon, authenticated;
grant insert, update, delete on table public.prompter_approvals to anon;

commit;
