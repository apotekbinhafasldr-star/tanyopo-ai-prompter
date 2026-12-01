-- Rollback untuk 20261130180000_prompter_atomic_delete_draft_campaign.sql. Idempoten (aman diulang). Tidak menyentuh data baris.
-- Hanya melepas fungsi public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid). Tidak membuka hak apa pun.
-- DAMPAK: Hapus Draft di aplikasi memberi pesan "fungsi penghapusan atomik belum terpasang" (fail-closed, tidak ada yang terhapus).
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

drop function if exists public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid);

commit;
