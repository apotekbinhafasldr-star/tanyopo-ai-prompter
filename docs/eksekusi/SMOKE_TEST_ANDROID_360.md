# Smoke test dan QA Android lebar 360 px (LINOE, setelah tiap fase rilis 2 Desember)

Dipakai setelah langkah L1, Opsi A, migrasi guard atomik, dan deploy (lihat `PAKET_EKSEKUSI_2026-12-02.md`). Rute dan teks diturunkan dari
kode (`app/`, `features/`, `lib/`); bila teks layar berbeda, catat apa adanya di kolom bukti.

## Aturan
- HP Android, Chrome, lebar layar 360 px (atau DevTools "Dimensions: 360 x 800"). Tidak boleh ada gulir horizontal di halaman mana pun.
- HANYA akun pengujian yang SUDAH ada (Owner QA dan Marketing QA dari tenant QA yang sama). Jangan daftar akun baru, jangan memakai
  email nyata pihak lain, jangan memicu email reset password ke alamat nyata.
- Jangan menghubungkan akun iklan nyata, jangan meluncurkan campaign, jangan membayar. Semua data uji diberi nama berawalan `QA-`.
- Hapus Draft: DILARANG dipakai pada fase "sebelum guard" kecuali langkah S10 di bawah (satu draft `QA-` milik tenant QA).
- Bukti: tangkapan layar (nama berkas) atau kutipan pesan persis. Hasil: `OK` / `GAGAL` / `TIDAK DIUJI` (beri alasan).
- Satu GAGAL pada butir bertanda (STOP) = hentikan, laporkan ke Founder, jangan lanjut ke langkah rilis berikutnya.

Fase yang dicatat di kepala lembar: `F1 setelah L1` / `F2 setelah Opsi A (sebelum guard)` / `F3 setelah guard + deploy #212`.

| # | Langkah | Harapan | Hasil | Bukti |
|---|---|---|---|---|
| S1 | Buka `/login` di 360 px, masuk dengan Owner QA | Form muat penuh tanpa gulir horizontal; masuk berhasil, diarahkan ke `/dashboard` (bukan `/akses-undangan`) | | |
| S2 | Gerbang undangan: masuk dengan akun QA yang SUDAH ada tetapi TIDAK ada di daftar undangan (bila tersedia; bila tidak ada, TIDAK DIUJI) | Diarahkan ke `/akses-undangan` "Peluncuran terbatas" ("...hanya dapat dipakai oleh pengguna yang diundang..."), tombol Keluar berfungsi; tidak bisa membuka `/dashboard` lewat URL (STOP bila bisa) | | |
| S3 | `/dashboard` | Kartu dan tombol "Buat campaign" (`/promote`) terbaca, tidak terpotong; navigasi bawah/samping bisa dibuka | | |
| S4 | `/products` lalu buka satu produk `QA-` (`/products/[id]`) | Daftar dan detail tampil; tidak ada data tenant lain | | |
| S5 | Unggah foto JPG/PNG kecil (< 1 MB) ke produk `QA-` (bucket `product-media`) | Unggahan berhasil dan foto tampil di galeri produk (STOP bila gagal setelah L1) | | |
| S6 | Hapus foto uji tadi (tombol "Hapus media") | Foto hilang dari galeri; tidak ada error | | |
| S7 | Unggahan ke bucket cadangan ditolak (P10 L1): dari halaman yang memakai `creative-assets`/`brand-assets`/`generated-content` (bila UI tidak menyediakan, uji lewat langkah P10 paket L1 dengan akun QA) | Unggahan DITOLAK (tidak tersimpan); `product-media` tetap bisa (S5). STOP bila unggahan ke bucket cadangan DITERIMA | | |
| S8 | `/promote`: buat draft campaign `QA-Draft-1` untuk produk `QA-` sampai tersimpan sebagai Draft (jangan ajukan dulu) | Draft muncul di `/campaigns` dengan status Draft; halaman `/campaigns/[id]` terbaca di 360 px | | |
| S9 | Di `/campaigns/[id]` draft `QA-Draft-1`, tekan "Setujui & Siapkan Campaign" (ajukan) sebagai Marketing QA | Status menjadi Menunggu Persetujuan; muncul di `/approvals`. Bila muncul pesan batas paket ("...approval PENDING yang gagal belum dapat ditarik otomatis..."), catat persis: itu temuan approval yatim (lihat paket, bukan akibat Opsi A) | | |
| S10 | Owner QA buka `/approvals`, tekan Tolak lalu "Konfirmasi Tolak" pada pengajuan `QA-Draft-1` | Approval Ditolak, campaign kembali Draft. Jangan tekan Setujui pada campaign yang punya akun iklan terhubung | | |
| S11 | Hapus Draft (Owner QA) pada `QA-Draft-1` (tombol "Hapus Draft") — F2 (setelah Opsi A, sebelum guard) | Gagal aman: pesan "Penghapusan campaign sementara tidak tersedia. Campaign tidak dihapus dan datanya tetap aman..." atau, pada build #212, "Fungsi penghapusan atomik belum terpasang di database ini, jadi Hapus Draft belum dapat dipakai. Tidak ada yang dihapus..."; draft MASIH ada di `/campaigns` (STOP bila hilang) | | |
| S12 | Hapus Draft pada `QA-Draft-1` — F3 (setelah migrasi guard + deploy #212) | Sukses; draft hilang dari `/campaigns`; riwayat/audit penghapusan tercatat (bila halaman riwayat tersedia). Draft tenant lain tidak terpengaruh | | |
| S13 | Marketing QA mencoba Hapus Draft | Tombol tidak tampil atau ditolak (Hapus Draft khusus Owner) | | |
| S14 | Kill-switch AI demo: buka `/demo` (keluar dulu atau jendela penyamaran), jalankan aksi "buat blueprint/konten" | Hasil contoh/simulasi, bukan panggilan AI langsung (`DEMO_AI_ENABLED` tidak `true`); tidak ada error. STOP bila terlihat hasil AI langsung baru | | |
| S15 | Payment live OFF: buka `/billing` | Tidak ada checkout pembayaran live yang bisa dijalankan; status paket tampil. Jangan menekan bayar. STOP bila halaman pembayaran live (bukan sandbox/tidak tersedia) terbuka | | |
| S16 | Tidak ada iklan aktif: `/campaigns` (filter semua) | Tidak ada campaign berstatus Aktif/ACTIVE untuk tenant QA; tidak ada yang berubah ke Aktif selama uji | | |
| S17 | `/connections` | Status koneksi tampil; tidak ada akun iklan nyata yang terhubung oleh uji ini | | |
| S18 | `/analytics`, `/content`, `/settings` sekilas | Halaman muat, tanpa gulir horizontal, tanpa error 500 | | |
| S19 | Keluar (logout) lalu buka `/dashboard` lewat URL | Diarahkan ke `/login` | | |
| S20 | Masuk sebagai Marketing QA, buka `/approvals` | Bisa melihat; tombol Setujui/Tolak tidak berlaku untuk Marketing ("Hanya Owner yang dapat memutuskan approval.") | | |

## Ringkasan per fase
| Fase | Tanggal/jam | Penguji | Butir GAGAL | Keputusan (LANJUT/STOP) |
|---|---|---|---|---|
| F1 setelah L1 | | | | |
| F2 setelah Opsi A | | | | |
| F3 setelah guard + deploy | | | | |
