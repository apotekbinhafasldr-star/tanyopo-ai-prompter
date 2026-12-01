# Paket eksekusi 2 Desember 2026 (LINOE, production umkmpro-ai `wjjyqovhmwenbcvbnkgx`)

Setiap langkah tulis butuh frasa persetujuan Founder sendiri. Satu langkah, satu hasil, baru lanjut. Semua SQL lewat
SQL Editor: https://supabase.com/dashboard/project/wjjyqovhmwenbcvbnkgx/sql/new (pastikan nama project umkmpro-ai).
URUTAN = 1: L1 -> POSTCHECK -> Opsi A -> migrasi guard atomik -> merge #212 -> deploy terkontrol.

## Baseline (PRECHECK 1 Desember, dipin)
| Kunci | Nilai |
|---|---|
| Q0 md5_daftar | KOSONG |
| Q1 sidik product-media | 9906c59078d506fbf4a77db6fefc6a8a |
| Q2 md5 batas+mime 4 bucket | 81e107c90c7fbeece752ff332373e1c7 |
| Q5 ACL storage | 01d89f9ae9daa0151171d57718374e2d |
| Q6 policy lain (18) | 9d67a198d57993c59a8de1ff8aaa7159 |
| PG | 17.6 |
| Hak policy storage | supautils policy_grants postgres -> storage.objects, storage.buckets (2B S2); UPDATE buckets true (S4) |
| Guard #212 prasyarat | 2C: C1 jejak manual=0, approvals/master milik postgres, UPDATE approvals, ledger terbaca |
| Ledger | 176 baris, terakhir 20261103170000; 20261018160000, 20261126100000, 20261128220000, 20261130180000 tidak tercatat |

## Langkah
| # | Langkah | Berkas | md5 | Frasa | STOP bila |
|---|---|---|---|---|---|
| 0 | Prasyarat | - | - | - | Tagihan belum lunas / banner restricted; bukan jam sepi |
| 1 | Gladi L1 (rollback) | supabase/tools/storage-bucket-l1/DRYRUN.sql (cabang sesi 4a7d4ed) | fc754f8bce7940b1827c11cd4777c9b3 | APPROVE L1-DRYRUN-ROLLBACK | error apa pun; hasil akhir bukan `lama=1; baru=0; publik_cadangan=3` |
| 2 | Terapkan L1 | supabase/migrations/20261126100000_prompter_storage_bucket_l1.sql (main 29aa2d1) | 0865a3b51e31dd94861c9db2be8b2d06 | APPROVE L1-APPLY | error apa pun (tidak ada perubahan) |
| 3 | POSTCHECK L1 | supabase/tools/storage-bucket-l1/POSTCHECK_PROD_20261201.sql | 84988463c8c3337b5dba96fe58ad56f3 | - (read-only) | ada GAGAL di P1-P9/P11 -> langkah 3R |
| 3R | Rollback L1 | supabase/rollback/20261126100000_prompter_storage_bucket_l1.down.sql | 066046a6cb22eafcffa858f4f7d85ac1 | APPROVE L1-ROLLBACK | - |
| 3U | P10 uji manual | unggah file uji ke bucket cadangan dengan akun QA tetap | - | - | unggahan DITERIMA |
| 4 | Opsi A (6 tabel) | BELUM ADA DI REPO (skrip G0-G10 sesi 30 Nov tidak tersimpan) | - | APPROVE OPSI-A | daftar 6 tabel belum dikonfirmasi |
| 5 | Migrasi guard atomik | supabase/migrations/20261130180000_prompter_atomic_delete_draft_campaign.sql (#212 HEAD 7949896) | 156776d685becbb593d2583db431bda1 | APPROVE GUARD-ATOMIK-APPLY | error apa pun (begin/commit, tidak ada perubahan) |
| 6 | POSTCHECK guard | supabase/tools/atomic-delete-draft/POSTCHECK.sql | 72bc548df35426dcac0171e28e860950 | - (read-only) | ada GAGAL -> 6R |
| 6R | Rollback guard | supabase/rollback/20261130180000_prompter_atomic_delete_draft_campaign.down.sql | 63e54252bdb1284e5688bd4b88c6ef34 | APPROVE GUARD-ATOMIK-ROLLBACK | - |
| 7 | Merge #212 | PR #212 ready-for-review -> squash | - | APPROVE MERGE-212 | CI tidak 23/23, HEAD berubah tanpa review delta |
| 8 | Deploy terkontrol | Netlify | - | APPROVE DEPLOY | kredit Netlify tidak cukup; SUPABASE_SECRET_KEY tidak ada; smoke test gagal |

## Catatan
- L1: DROP/CREATE POLICY mengunci storage.objects (database bersama) selama transaksi (milidetik); lock_timeout 3s, statement_timeout 10s.
- Rollback lewat restore backup TIDAK dipakai (PITR OFF; restore memundurkan semua produk).
- Penerapan manual lewat SQL Editor tidak menulis ledger; catat waktu dan md5 di laporan.
- Guard atomik: LOCK TABLE prompter_approvals SHARE ROW EXCLUSIVE selama transaksi hapus (biasanya milidetik, terburuk ~3 detik untuk tulis approval semua tenant LINOE).
- Bukti uji: L1 = CI storage-bucket-l1-sql (PG17) + gladi SANDBOX; guard = 225/0 PG17.12 lokal + CI pg-concurrency (PG16); POSTCHECK guard diuji SANDBOX PG16.
