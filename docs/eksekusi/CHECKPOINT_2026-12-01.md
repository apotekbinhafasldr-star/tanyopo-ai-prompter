# CHECKPOINT FINAL 1 Desember 2026 (lanjutkan 2 Desember tanpa audit ulang)

Repo `apotekbinhafasldr-star/tanyopo-ai-prompter`. Production `umkmpro-ai` (`wjjyqovhmwenbcvbnkgx`, database BERSAMA), PostgreSQL 17.6.
Production LOCKED, payment live OFF, aktivasi iklan OFF. Main `29aa2d1`. PR #212 Draft HEAD `79498960318fcbd76f284d97f401783afec54c3c`, CI 23/23.
Cabang sesi (paket ini): `ccr-031abc4f-ge57o5`. Tidak ada perubahan production pada 1 Desember.

## Hasil pemeriksaan production (read-only, Founder, 1 Des) - JANGAN DIULANG tanpa alasan teknis
| Cek | Hasil |
|---|---|
| Backup | fisik 30 Nov 23:30:46 WIB, 7 harian, PITR OFF |
| PRECHECK 1 (L1) | 0 BERHENTI; Q0 KOSONG, Q1 9906c59078d506fbf4a77db6fefc6a8a, Q2 81e107c90c7fbeece752ff332373e1c7, Q5 01d89f9ae9daa0151171d57718374e2d, Q6 9d67a198d57993c59a8de1ff8aaa7159; 3 bucket cadangan cocok sidik Phase 1, 0 objek |
| PRECHECK 2 | PG 17.6; postgres bukan anggota supabase_storage_admin (bukan penghalang, lihat 2B); FK/trigger cocok dgn "Guard v2 & manual metrics belum terpasang"; advisory lock cocok |
| PRECHECK 2B | supautils privileged_role=supabase_privileged_role; policy_grants postgres -> storage.objects & storage.buckets; postgres UPDATE buckets=true; manual_ad_metrics TIDAK ADA; trigger approvals TIDAK ADA; ledger 176 baris, terakhir 20261103170000 |
| PRECHECK 2C | 4/4 LANJUT (jejak manual=0, approvals/master milik postgres, UPDATE approvals, ledger terbaca) |
| Billing | tagihan 24 Nov US$45.20 belum dibayar (dibayar Founder 2 Des sebelum langkah tulis pertama); tanpa banner restricted |

## Keputusan yang sudah ada
- URUTAN = 1: L1 -> POSTCHECK -> Opsi A -> migrasi guard atomik -> merge #212 -> deploy terkontrol.
- P2 #212 (sementara, ChatGPT/Founder): lock tabel approval lintas tenant diterima (<=10 tenant, lock_timeout 3s teruji); draft dengan approval REJECTED tidak dapat dihapus; approval yatim diterima KONDISIONAL (bukti di bawah).
- Opsi A = 6 tabel (master_campaigns, channel_campaigns, marketing_metrics, attributions, conversions, optimization_recommendations); prompter_approvals TIDAK termasuk. Paket = versi baru (rekonstruksi), skrip G0-G10 lama hilang.

## L1: jalur yang DIREKOMENDASIKAN = L1-B (policy lewat SQL + flag bucket lewat Dashboard)
Verifikasi dokumentasi resmi Supabase (search_docs 1 Des):
- Policy storage.objects lewat SQL: DIDUKUNG (Storage Quickstart "Add security rules" tab SQL; Storage Access Control).
- Membuat bucket lewat SQL `insert into storage.buckets`: DIDUKUNG (Storage Quickstart "Create a bucket" tab SQL).
- MENGUBAH bucket (public) lewat `UPDATE storage.buckets`: TIDAK terdokumentasi eksplisit; jalur resmi = Dashboard atau API updateBucket. Halaman "The Storage Schema" meminta catatan storage diperlakukan read-only. Hak UPDATE (2B S4) bukan bukti dukungan.
Maka migrasi L1 asli (yang mengubah flag bucket lewat SQL) DIPECAH:
| # | Langkah | Berkas | md5 | Frasa | STOP |
|---|---|---|---|---|---|
| L1-B0 | Prasyarat | tagihan lunas, jam sepi | - | - | banner tagihan masih ada |
| L1-B1g | Gladi policy (ROLLBACK) | supabase/tools/storage-bucket-l1/l1b/DRYRUN_POLICY_ONLY.sql | 3207bc67d9d63ae761af65821f05c6bf | APPROVE L1-DRYRUN-ROLLBACK | error; hasil bukan `lama=1; baru=0; publik_cadangan=3` |
| L1-B1 | Terapkan policy | supabase/tools/storage-bucket-l1/l1b/APPLY_POLICY_ONLY.sql | 058388972c220d05389ff3b8f22119ed | APPROVE L1-APPLY | error (tidak ada perubahan) |
| L1-B2 | Dashboard: Storage > bucket creative-assets, brand-assets, generated-content > Edit > matikan "Public bucket" (satu per satu; JANGAN ubah batas/mime; JANGAN sentuh bucket lain) | - | - | APPROVE L1-BUCKET-PRIVATE | ada bucket lain tersentuh |
| L1-B3 | POSTCHECK L1 | supabase/tools/storage-bucket-l1/POSTCHECK_PROD_20261201.sql | 84988463c8c3337b5dba96fe58ad56f3 | - | GAGAL -> rollback sesuai bagian yang gagal |
| L1-B3U | P10 uji unggah ke bucket cadangan (akun QA) | - | - | - | unggahan DITERIMA |
| L1-BR1 | Rollback policy | supabase/tools/storage-bucket-l1/l1b/ROLLBACK_POLICY_ONLY.sql | 2d12853a69aa4c807c9ecf72855fe871 | APPROVE L1-ROLLBACK | - |
| L1-BR2 | Rollback flag bucket: Dashboard, nyalakan lagi "Public bucket" pada 3 bucket (nilai PRECHECK Q2: public=true) | - | - | APPROVE L1-BUCKET-ROLLBACK | - |
Catatan: rollback dua bagian TIDAK atomik bersama; setiap bagian dicatat waktu dan hasilnya, lalu POSTCHECK diulang. Policy baru menutup TULIS tenant ke bucket cadangan walau flag public belum diubah; bucket cadangan kosong (Q4=0), jadi urutan B1 lalu B2 tidak membuka celah baru.
Bukti: docs/l1b/SANDBOX_LOG.txt (PG 17.12, stub storage + blok Phase 1 asli): gladi -> keadaan semula; apply 0/4; apply kedua idempoten; rollback policy mengembalikan FOR ALL dan tidak menyentuh flag; objek di bucket cadangan -> BERHENTI. Jalur L1 asli (DRYRUN.sql/migrasi/.down.sql) tetap ada sebagai cadangan bila Founder memilihnya.

## Opsi A, guard atomik, merge, deploy
Lihat docs/eksekusi/PAKET_EKSEKUSI_2026-12-02.md langkah 4a-8 (md5 lengkap di sana). Opsi A: 149/149 SANDBOX PG17 (docs/opsi-a/SANDBOX_LOG.txt). Guard: md5 156776d685becbb593d2583db431bda1, POSTCHECK supabase/tools/atomic-delete-draft/POSTCHECK.sql (72bc548df35426dcac0171e28e860950), isi fungsi md5 e9c2395eea54e54ee6d422c55485eea1.

## Approval yatim: bukti kondisional (SANDBOX PG17 + CODE)
docs/opsi-a/SANDBOX_LOG_NOCHANNEL_APPROVAL.txt, skrip supabase/tests/opsi-a/nochannel-approval.sh (21/21 PASS):
- Tanpa Guard v2 penghapusan balik = 0 baris -> PENDING yatim (sudah terjadi hari ini, bukan akibat Opsi A).
- Campaign TANPA channel: Owner bisa menandai yatim APPROVED, tetapi transisi master (eq status AWAITING_APPROVAL) = 0 baris; campaign tetap DRAFT. Launch bekerja per channel campaign (launch-actions.ts:363-376): tanpa channel = tidak ada yang bisa diluncurkan.
- Balapan terburuk (yatim lama disetujui setelah pengajuan ulang): master bisa menjadi SCHEDULED atas approval lama (C3). Launch META tetap DITOLAK (approval terbaru PENDING, meta-launch-preflight.ts:47). Seluruh launch saat ini juga DITOLAK oleh gerbang statis: BUDGET_WRITE_ENABLED_PLATFORMS = [] (lib/campaigns/external-budget-guard.ts:49).
- KESIMPULAN: tidak ada approval/peluncuran tidak sah selama allowlist platform kosong (iklan OFF). SYARAT sebelum mengaktifkan platform apa pun: Approval Guard v2 terpasang ATAU monitoring M1-M4 = 0 dan yatim dibersihkan (persetujuan terpisah).
- Monitoring harian read-only: supabase/tools/monitoring/APPROVAL_YATIM_HARIAN.sql (83a1d5ce456da1977e09112652097d1c), diuji mendeteksi M1 dan M4.

## Lanjutan 2 Desember (urutan)
1. Founder bayar tagihan US$45.20; pastikan banner hilang.
2. `APPROVE L1-DRYRUN-ROLLBACK` -> L1-B1g; lanjut L1-B1, L1-B2, L1-B3, P10 (masing-masing frasa sendiri).
3. Opsi A 4a-4d. 4. Guard 5-6. 5. Merge #212. 6. Deploy + smoke test (docs/eksekusi/SMOKE_TEST_ANDROID_360.md).
7. Monitoring approval harian mulai setelah deploy.
