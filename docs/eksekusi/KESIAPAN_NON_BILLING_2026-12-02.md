# Kesiapan non-billing soft launch (2 Desember 2026)

Izin: `APPROVE NON-BILLING-READINESS-ONLY`. Hanya baca: Netlify (API baca), HTTP GET publik ke situs, repo. Tidak ada build, deploy,
perubahan env/secret, migrasi, atau SQL production. Lanjutan dari CHECKPOINT_2026-12-01.md (tidak mengulang audit).

## 1. Netlify (dibaca 2 Des lewat API Netlify, baca-saja)
| Fakta | Nilai | Bukti |
|---|---|---|
| Situs pelanggan (tanpa SSO) | `tanyopo-ai-prompter` -> https://tanyopo-ai-prompter.netlify.app | get-projects: requiresSSOTeamLogin=false |
| Situs uji | `linoe-otp-test-2026` (SSO untuk semua deploy) -> bukan situs pelanggan | requiresSSOTeamLogin=all |
| Situs lain di tim | `linoe-video` (SSO non-production) | tidak terkait rilis ini |
| Deploy produksi aktif | `6afdb9021cf3544b91f3e9f8`, commit `d674ed5` (dipublikasi 18 Nov 2026), context production, state ready | get-deploy-for-site |
| Auto-publish | **locked = true** (merge ke main TIDAK otomatis tayang) | get-deploy-for-site |
| Selisih kode | main `29aa2d1` lebih maju **32 commit** dari yang tayang | `git log d674ed5..29aa2d1` |
| Runtime | Next.js plugin `@netlify/plugin-nextjs@5.16.8`, Node 24, region us-east-1, build ~38 dtk | deploy summary |
| Fungsi terjadwal | `payment-alert-notify` (*/5), `payment-pending-sweep` (*/10) | function_schedules |
| Secret scan deploy | 0 temuan | deploy_validations_report |
| Tim | personal `siloptuha96`, plan `nf_team_dev`; sisa kredit TIDAK terbaca lewat API (UNKNOWN) | get-team |

Cek HTTP publik (GET, 2 Des): `/api/health` 200 `{"status":"ok"}`, `/api/ready` 200 `{"status":"ok"}`, `/login`, `/register`, `/privacy`,
`/terms`, `/data-deletion` semua 200. `/register` terbuka untuk publik (gerbang undangan #208 belum tayang).

### Yang BELUM tayang di produksi (ada di main, tidak di d674ed5) dan relevan untuk soft launch
- #208 gerbang undangan (env `LINOE_INVITE_ONLY`, `LINOE_INVITE_EMAILS`; default mati).
- #211 kill-switch AI demo (`DEMO_AI_ENABLED`, default mati = AI demo publik mati).
- #205 otorisasi role server-side; #195/#202/#199 Quality Gate dan validasi; #141 SEC-01/SEC-02 pembatas login/daftar.
- #198/#200/#201/#196/#197/#206 perbaikan UI Android 360px.

### Kode main tanpa migrasi yang belum diterapkan (analisis CODE)
Migrasi di repo yang tidak tercatat di ledger produksi: 20261111130000 (doku alert), 20261126100000 (L1), 20261127100000 dan
20261127110000 (consent), 20261128220000 (Approval Guard v2). Kode main memanggil RPC consent hanya lewat jalur yang gagal-tertutup
tanpa memblokir: `lib/consent/signup-legal.ts:35-70` mengembalikan `false` bila RPC tidak ada (daftar tetap jalan, catatan
penerimaan legal di DB TIDAK tersimpan), `features/consent/consent-section.tsx:15` menampilkan gagal. Launch membaca `guard_version`
dan berhenti bila kolom tidak ada (launch juga terkunci gerbang S1). Kesimpulan: main dapat tayang tanpa migrasi itu, dengan
satu celah kepatuhan: bukti penerimaan Syarat saat daftar tidak tercatat di DB sampai migrasi consent diterapkan (keputusan Founder).

## 2. Paket deploy (tanpa menjalankan)
Urutan tetap URUTAN = 1. Deploy terkontrol = Founder membuka kunci/menerbitkan deploy di situs `tanyopo-ai-prompter`, bukan di situs uji.
Env yang harus diputuskan SEBELUM deploy (perubahan env = persetujuan terpisah; hanya nama, tanpa nilai di chat):
| Env | Untuk soft launch | Catatan |
|---|---|---|
| `LINOE_INVITE_ONLY` | `true` (disarankan) | tanpa ini `/register` terbuka |
| `LINOE_INVITE_EMAILS` | daftar email 10 tenant + akun QA | dikelola Founder |
| `DEMO_AI_ENABLED` | kosong (AI demo mati) | default aman |
| `SUPABASE_SECRET_KEY` | wajib ada | dipakai Hapus Draft atomik (#212) |
| `PAYMENT_LIVE_ENABLED` | kosong | G2 |
| `PAYMENT_PROVIDER_ENV` | kosong atau `sandbox` | G2 |
| `ADMIN_CENTER_ENABLED` | kosong | dilaporkan `true` per 13 Nov, belum dikonfirmasi diperbaiki (G11) |
| `CONSENT_ENFORCEMENT_ENABLED`, `CONSENT_UI_ENABLED` | kosong sampai migrasi consent diterapkan | menyalakan tanpa migrasi = gagal |
| `MEDIA_UPLOAD_HARDENING_ENABLED` | kosong (default) | |
STOP deploy bila: kredit/menit build Netlify habis; env di atas tidak sesuai; deploy menunjuk ke situs uji; smoke test gagal
(`docs/eksekusi/SMOKE_TEST_ANDROID_360.md`). Rollback deploy: Netlify > Deploys > deploy `6afdb9021cf3544b91f3e9f8` (d674ed5) > Publish deploy.

## 3. Meta dan TikTok Developer (BUKAN jalur kritis 4 Des)
Aturan soft launch G13: tenant tidak diminta menghubungkan akun iklan; gerbang S1 (`BUDGET_WRITE_ENABLED_PLATFORMS = []`) menolak semua
launch. Review aplikasi Meta/TikTok tidak menghalangi soft launch, tetapi lama prosesnya di luar kendali, jadi boleh dimulai paralel.

### Meta (developers.facebook.com, Chrome Android)
| # | Langkah Founder | Materi | Status |
|---|---|---|---|
| M1 | Business Verification PT Tanyopo Future Technology (business.facebook.com > Security Center) | NIB/akta foto atau PDF | BELUM (EXTERNAL) |
| M2 | App LINOE: isi Privacy Policy URL `https://tanyopo-ai-prompter.netlify.app/privacy`, Terms `/terms`, Data Deletion Instructions URL `/data-deletion`, ikon, kategori | URL sudah 200 (2 Des) | siap diisi |
| M3 | App Review > Advanced Access `ads_management`, `ads_read` (+ `business_management`, `pages_show_list` sesuai scope kode) | screencast + penjelasan penggunaan | BELUM |
| M4 | Akun iklan uji + Halaman uji (bukan milik pelanggan) | - | BELUM |
Screencast (rekam layar HP, tanpa data pelanggan): login LINOE > Connections > hubungkan Meta (akun uji) > buat campaign draft >
ajukan > persetujuan Owner > tampilkan bahwa objek dibuat PAUSED. Catatan: langkah "objek PAUSED" butuh gerbang S1 dibuka sementara
untuk akun uji = persetujuan eksplisit terpisah; tanpa itu rekam sampai persetujuan Owner dan jelaskan alurnya.
Domain: bila domain kustom belum ada, URL Netlify dipakai; menggantinya nanti berarti memperbarui isian app.

### TikTok (developers.tiktok.com)
| # | Langkah Founder | Status |
|---|---|---|
| T1 | Putuskan prioritas: Open API v2 (posting konten, disarankan) atau Marketing API (iklan) | KEPUTUSAN |
| T2 | Buat app: Login Kit + Content Posting API; ikon 1024x1024, kategori, deskripsi, URL privasi/terms, redirect URI https | BELUM (EXTERNAL) |
| T3 | Verifikasi domain/URL prefiks (file verifikasi sudah ada di `public/`) | sebagian siap |
| T4 | Sandbox: tambahkan pengguna uji (tanpa review) | belum dicoba |
| T5 | App review: video demo (maks 5, <=50 MB, rekam layar HP) + penjelasan scope `user.info.basic`, `video.upload`, `video.publish` | BELUM |
Integrasi TikTok di kode = CODE READY + UNIT, belum terpasang ke UI (docs/TIKTOK_INTEGRATION.md). Jangan janjikan fitur TikTok ke tenant.

## 4. Operasional soft launch gratis (maks 10 tenant)
| Gate | Status 2 Des | Bukti / tindakan |
|---|---|---|
| G1 gerbang S1 | PASS (CODE) | konstanta kosong |
| G2 payment live OFF | CODE PASS; env UNKNOWN | Founder lihat env (bagian 2) |
| G3 S1 migrasi | DIKONFIRMASI: ledger produksi memuat 20260915051359 (PRECHECK 2B L4, 1 Des) | - |
| G4 email ke non-tim | UNKNOWN | uji daftar 1x (C5) setelah deploy |
| G5 batas biaya AI di penyedia | UNKNOWN | Founder pasang (C1) |
| G6 kontak eskalasi | sementara sudah diisi (#181) | tinjau |
| G7 uptime monitor | UNKNOWN | UptimeRobot ke `/api/health` (gratis) |
| G8 backup | ada 7 backup harian, PITR OFF (1 Des) | - |
| G9 PSE | KEPUTUSAN Founder | - |
| G10 tanggal berlaku legal | `LEGAL.effectiveDate` masih kosong di main | diisi setelah teks final tayang |
| G11 admin center OFF | UNKNOWN di env | bagian 2 |
| G12 smoke test produksi | BELUM | setelah deploy |
| G13 tanpa koneksi akun iklan | aturan | - |
| G16 error tracker | tidak ada | terima untuk 10 tenant |
Monitoring approval harian: `supabase/tools/monitoring/APPROVAL_YATIM_HARIAN.sql`.
