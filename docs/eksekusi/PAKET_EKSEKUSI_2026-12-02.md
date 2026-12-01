# Paket eksekusi 2 Desember 2026 (LINOE, production umkmpro-ai `wjjyqovhmwenbcvbnkgx`)

Setiap langkah tulis butuh frasa persetujuan Founder sendiri. Satu langkah, satu hasil, baru lanjut. Semua SQL lewat
SQL Editor: https://supabase.com/dashboard/project/wjjyqovhmwenbcvbnkgx/sql/new (pastikan nama project umkmpro-ai).
URUTAN = 1: L1 -> POSTCHECK -> Opsi A (4a-4d) -> migrasi guard atomik -> merge #212 -> deploy terkontrol. Satu langkah gagal = STOP, tidak lanjut ke langkah berikutnya.

> REVISI 1 Des malam: langkah 1-3R (L1) DIGANTI jalur L1-B (policy lewat SQL + flag bucket lewat Dashboard, rollback dua bagian). Lihat docs/eksekusi/CHECKPOINT_2026-12-01.md. Baris 1-3R di bawah tetap sebagai jalur cadangan.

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
| 4a | PRECHECK Opsi A (read-only) | supabase/tools/opsi-a/PRECHECK.sql | 90b0edf9b9fd5861e102e73328013334 | - (read-only) | Z bukan LANJUT; ada BERHENTI (K0 PG<17, K1 tabel/RLS/pemilik, K2 PUBLIC, K4 REFERENCES kolom, A via PUBLIC/keanggotaan); Z = SUDAH-DITERAPKAN -> lewati 4b/4c, langsung 4d. CATAT F1-F7 dan RB |
| 4b | Gladi Opsi A (rollback) | supabase/tools/opsi-a/DRYRUN.sql | 8113a53e3268d7df461610c26f3208b7 | APPROVE OPSI-A-DRYRUN-ROLLBACK | error apa pun; SELECT akhir bukan 6 baris `SEMULA`; baris F1 berbeda dari F1 PRECHECK |
| 4c | Terapkan Opsi A | supabase/tools/opsi-a/APPLY.sql | 8c03a9a1e56f6f54d9fa2f46e5dfd6eb | APPROVE OPSI-A-APPLY | error apa pun (begin/commit, guard+asersi, tidak ada perubahan); SELECT akhir bukan 6 baris `TERCABUT` |
| 4d | POSTCHECK Opsi A | supabase/tools/opsi-a/POSTCHECK.sql (isi ISI_FASE=SETELAH-APPLY, ISI_F1..F7 dari 4a) | bd408189d6ba85f459daa3d6ef742fe8 | - (read-only) | Z bukan PASS (GAGAL/UNKNOWN) -> STOP, laporkan; GAGAL P1-P4/P6/P7 -> 4R |
| 4R | Rollback Opsi A | supabase/tools/opsi-a/ROLLBACK.sql (isi ISI_RB dan ISI_F1 dari 4a), lalu POSTCHECK dengan ISI_FASE=SETELAH-ROLLBACK | ea19cc8713e9531442ee33cacf2be5fb | APPROVE OPSI-A-ROLLBACK | error apa pun (tidak ada perubahan); POSTCHECK SETELAH-ROLLBACK bukan PASS |
| 5 | Migrasi guard atomik | supabase/migrations/20261130180000_prompter_atomic_delete_draft_campaign.sql (#212 HEAD 7949896) | 156776d685becbb593d2583db431bda1 | APPROVE GUARD-ATOMIK-APPLY | error apa pun (begin/commit, tidak ada perubahan) |
| 6 | POSTCHECK guard | supabase/tools/atomic-delete-draft/POSTCHECK.sql | 72bc548df35426dcac0171e28e860950 | - (read-only) | ada GAGAL -> 6R |
| 6R | Rollback guard | supabase/rollback/20261130180000_prompter_atomic_delete_draft_campaign.down.sql | 63e54252bdb1284e5688bd4b88c6ef34 | APPROVE GUARD-ATOMIK-ROLLBACK | - |
| 7 | Merge #212 | PR #212 ready-for-review -> squash | - | APPROVE MERGE-212 | CI tidak 23/23, HEAD berubah tanpa review delta |
| 8 | Deploy terkontrol | Netlify | - | APPROVE DEPLOY | kredit Netlify tidak cukup; SUPABASE_SECRET_KEY tidak ada; smoke test gagal |

## Catatan
- Opsi A = paket VERSI BARU (rekonstruksi 1 Des 2026). Skrip G0-G10 sesi 30 Nov HILANG; fingerprint lama (v3.1 34e19fa7..., final
  19d2f9b9..., ACL awal f8af5835..., ACL akhir 77bd2a20..., finance 7826566b...) TIDAK dapat dibandingkan: rumusnya tidak diketahui.
  Paket ini memakai sidik OA2 (F1..F7, RB) yang rumusnya tertulis di kepala PRECHECK.sql. Uji: supabase/tests/opsi-a/run-local.sh,
  log docs/opsi-a/SANDBOX_LOG.txt (SANDBOX PG 17.12, 149 PASS / 0 FAIL). Bukti REAL belum ada.
- Opsi A mencabut DELETE, TRUNCATE, TRIGGER, REFERENCES, MAINTAIN dari anon dan authenticated pada enam tabel
  (prompter_attributions, prompter_channel_campaigns, prompter_conversions, prompter_marketing_metrics, prompter_master_campaigns,
  prompter_optimization_recommendations). prompter_approvals, SELECT/INSERT/UPDATE, service_role, RLS dan tabel lain tidak disentuh.
  PUBLIC tidak dicabut: bila PRECHECK K2 menunjukkan PUBLIC memegang privilege sasaran, APPLY menolak (keputusan terpisah).
- Efek Opsi A yang diterima: Hapus Draft jalur lama (DELETE klien sesi) gagal aman dengan pesan "Penghapusan campaign sementara tidak
  tersedia..." (42501). Hapus Draft DILARANG dipakai selama transisi; jalur sah = fungsi guard atomik #212 lewat service_role (langkah 5-8).
  Juga: services/attribution.ts:44 menghapus atribusi lama tanpa memeriksa error. Pemanggil sesi (features/analytics/actions.ts:59) selalu
  untuk konversi BARU (tidak ada baris lama), jadi DELETE 42501 diabaikan dan INSERT tetap jalan; pemanggil UMKMpro (services/umkmpro.ts:208)
  memakai klien admin (service_role, tidak terdampak). Tidak ada dampak fungsional yang ditemukan (CODE + SANDBOX).
- TEMUAN approval yatim (bukan akibat Opsi A): production belum punya Approval Guard v2 (20261128220000 tidak tercatat), sehingga
  prompter_approvals TIDAK punya policy DELETE. Penghapusan balik approval PENDING saat fn_reserve_active_campaign_slot gagal
  (features/campaigns/actions.ts:809-825) selalu 0 baris -> approval PENDING yatim tertinggal pada campaign DRAFT, sebelum maupun
  sesudah Opsi A (SANDBOX: 0 baris dihapus, 1 PENDING tertinggal). Kode sudah fail-closed (pesan "belum dapat ditarik otomatis").
  Tanpa Guard v2 juga tidak ada unique index, jadi pengajuan ulang menambah PENDING kedua. Dengan Guard v2: pengaju sendiri menghapus = 1 baris.
- REVOKE tidak mengambil kunci relasi pada tabel (SANDBOX); hanya baris katalog pg_class. lock_timeout 3s tetap berlaku bila sesi lain
  sedang GRANT/ALTER pada tabel yang sama.
- L1 (langkah 2/3R): L1 mengubah flag bucket DI DALAM transaksi SQL yang sama dengan policy (`update storage.buckets set public = false`
  di antara `begin;` dan `commit;` pada migrasi 20261126100000). Rollback .down.sql juga satu transaksi: menghapus empat policy L1,
  mengembalikan policy FOR ALL Phase 1, DAN mengembalikan flag `public = true` pada tiga bucket cadangan, tetapi HANYA bucket yang
  sidiknya cocok Phase 1 (file_size_limit + allowed_mime_types, tanpa owner); bucket yang tidak cocok TIDAK disentuh (NOTICE) dan bucket
  yang tidak ada dilewati. JANGAN mengubah flag bucket (public, batas, mime) lewat Dashboard selama paket ini: perubahan Dashboard tidak
  ikut transaksi dan tidak ikut terbatalkan oleh .down.sql (atau bisa membuat .down.sql melewati bucket itu). Bila terjadi perubahan
  Dashboard terpisah, wajib dicatat (waktu, bucket, nilai lama/baru), dibalik manual ke nilai PRECHECK Q2, lalu POSTCHECK L1 diulang.
- L1: DROP/CREATE POLICY mengunci storage.objects (database bersama) selama transaksi (milidetik); lock_timeout 3s, statement_timeout 10s.
- Rollback lewat restore backup TIDAK dipakai (PITR OFF; restore memundurkan semua produk).
- Penerapan manual lewat SQL Editor tidak menulis ledger; catat waktu dan md5 di laporan.
- Guard atomik: LOCK TABLE prompter_approvals SHARE ROW EXCLUSIVE selama transaksi hapus (biasanya milidetik, terburuk ~3 detik untuk tulis approval semua tenant LINOE).
- Bukti uji: L1 = CI storage-bucket-l1-sql (PG17) + gladi SANDBOX; guard = 225/0 PG17.12 lokal + CI pg-concurrency (PG16); POSTCHECK guard diuji SANDBOX PG16.
