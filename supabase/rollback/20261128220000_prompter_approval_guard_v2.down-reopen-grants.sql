-- OPT-IN, BERBAHAYA: mengembalikan hak tabel prompter_approvals ke keadaan sebelum migrasi (preflight Q6). Setelah ini setiap pengguna
-- terautentikasi dapat TRUNCATE/ubah struktur pemicu tabel approval dan anon memegang hak tulis (RLS tetap membatasi baris, TRUNCATE tidak).
-- Mengembalikan juga INSERT/UPDATE/DELETE authenticated yang dikunci rollback default (TANPA pagar trigger: manipulasi approval terbuka lagi). Jalankan HANYA bila pemilik sistem memutuskan sadar bahwa keadaan lama harus dipulihkan persis. Idempoten. Tidak menyentuh baris.
begin;
grant truncate, trigger, references on table public.prompter_approvals to anon, authenticated;
grant insert, update, delete on table public.prompter_approvals to anon;
grant select, insert, update, delete on table public.prompter_approvals to authenticated;
commit;
