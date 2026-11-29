/**
 * Maps the errors raised by the Approval Guard (supabase/migrations/20261128220000_prompter_approval_guard_v2.sql) and by the unique
 * index on active launch approvals to honest Indonesian messages. Pure. Returns null for any other error so the caller keeps its own
 * generic message. The database raises short codes (`approval_*`) as the exception MESSAGE; PostgREST passes them through unchanged.
 */
export interface GuardErrorLike {
  code?: string | null;
  message?: string | null;
}

const NOT_CONSUMED = "Persetujuan ini TIDAK dikonsumsi.";

const BY_CODE: ReadonlyArray<readonly [string, string]> = [
  ["approval_role", "Peran akun ini tidak diizinkan mengajukan persetujuan."],
  ["approval_owner_only", "Hanya Owner yang dapat memutuskan approval."],
  ["approval_tenant_mismatch", "Data tenant tidak cocok dengan akun Anda. Muat ulang halaman dan coba lagi."],
  ["approval_campaign_not_found", "Campaign tidak ditemukan. Muat ulang halaman."],
  ["approval_campaign_status", "Campaign hanya dapat diajukan saat berstatus Draft. Muat ulang halaman dan periksa status campaign."],
  ["approval_resource_invalid", "Jenis sumber persetujuan tidak valid. Tidak ada pengajuan yang dibuat."],
  [
    "approval_copy_incomplete",
    'Teks iklan belum lengkap (judul, teks utama, dan CTA wajib terisi). Lengkapi di bagian Konten Iklan, lalu ajukan lagi. Tidak ada pengajuan yang dibuat.',
  ],
  [
    "approval_destination_invalid",
    "Tujuan iklan tidak dapat dicatat dengan aman. Periksa tujuan pembelian campaign, lalu ajukan lagi. Tidak ada pengajuan yang dibuat.",
  ],
  [
    "approval_campaign_changed",
    `Copy iklan atau status campaign berbeda dari yang diajukan, sehingga persetujuan ditolak oleh database. ${NOT_CONSUMED} Batalkan pengajuan, tinjau copy-nya, lalu ajukan ulang.`,
  ],
  ["approval_transition_invalid", "Perubahan status approval ini tidak diizinkan. Muat ulang halaman dan periksa status approval."],
  ["approval_immutable_column", "Data inti approval tidak dapat diubah. Tidak ada perubahan yang disimpan."],
  ["approval_delete_forbidden", "Approval yang sudah diputuskan tidak dapat dihapus."],
  ["approval_no_identity", "Sesi tidak dikenali. Masuk ulang lalu coba lagi."],
  ["approval_trusted_close_only", "Sesi server hanya boleh menutup approval, bukan menyetujuinya."],
  [
    "permission denied for table prompter_approvals",
    "Pengajuan dan keputusan persetujuan sedang dikunci sementara oleh admin (pemeliharaan keamanan). Tidak ada perubahan yang disimpan. Coba lagi nanti atau hubungi admin.",
  ],
];

export const ALREADY_SUBMITTED_MESSAGE = "Campaign ini sudah diajukan sebelumnya.";

export function describeApprovalGuardError(error: GuardErrorLike | null | undefined): string | null {
  if (!error) return null;
  const message = typeof error.message === "string" ? error.message : "";
  // The partial unique index (one active CAMPAIGN_LAUNCH approval per campaign) is the only unique constraint a submit can hit.
  if (error.code === "23505" || message.includes("prompter_approvals_one_active_launch")) return ALREADY_SUBMITTED_MESSAGE;
  for (const [code, text] of BY_CODE) if (message.includes(code)) return text;
  return null;
}
