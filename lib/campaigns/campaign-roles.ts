/**
 * Who may CHANGE a campaign's strategy and copy (regenerate with AI, edit copy, pick a candidate, edit destination).
 * One source of truth for the server actions (features/campaigns/actions.ts); the same two roles are the ones the
 * RLS policy "Owner/marketing kelola campaign" lets write. The server checks this itself: it never relies on the UI
 * hiding a button or on RLS alone.
 */
export const CAMPAIGN_EDIT_ROLES = ["owner", "marketing"] as const;

export function canEditCampaign(role: string | null | undefined): boolean {
  return typeof role === "string" && (CAMPAIGN_EDIT_ROLES as readonly string[]).includes(role);
}

export const CAMPAIGN_EDIT_FORBIDDEN_MESSAGE = "Hanya Owner atau Marketing yang dapat mengubah strategi dan teks iklan campaign.";

export const CAMPAIGN_SUBMIT_FORBIDDEN_MESSAGE = "Hanya Owner atau Marketing yang dapat mengajukan campaign untuk persetujuan.";
export const CAMPAIGN_MEDIA_FORBIDDEN_MESSAGE = "Hanya Owner atau Marketing yang dapat memilih media campaign.";
export const CAMPAIGN_SCHEDULE_FORBIDDEN_MESSAGE = "Hanya Owner atau Marketing yang dapat mengatur jadwal channel campaign.";

/**
 * Who may DELETE a draft campaign: the Owner only. Deleting is irreversible (it cascades to the channel rows and
 * recommendations), so it is stricter than editing. RLS ("Owner/marketing kelola campaign") would also let
 * marketing delete; the server action is the stricter fence and must not rely on RLS.
 */
export const CAMPAIGN_DELETE_ROLES = ["owner"] as const;

export function canDeleteCampaign(role: string | null | undefined): boolean {
  return typeof role === "string" && (CAMPAIGN_DELETE_ROLES as readonly string[]).includes(role);
}

export const CAMPAIGN_DELETE_FORBIDDEN_MESSAGE = "Hanya Owner yang dapat menghapus draft campaign.";

/**
 * Temporary DB-level mitigation (soft launch): DELETE/TRUNCATE are revoked from the app roles on
 * prompter_master_campaigns, so the DELETE fails with Postgres 42501 "permission denied". That is an expected,
 * honest "feature switched off" state, not a generic failure.
 */
export const CAMPAIGN_DELETE_UNAVAILABLE_MESSAGE =
  "Penghapusan campaign sementara tidak tersedia. Campaign tidak dihapus dan datanya tetap aman. Hubungi admin bila perlu.";

/** The server delete path needs the service-role key; without it the delete is refused (never silently done another way). */
export const CAMPAIGN_DELETE_SERVER_UNCONFIGURED_MESSAGE =
  "Penghapusan campaign belum dikonfigurasi di server. Campaign tidak dihapus dan datanya tetap aman. Hubungi admin LINOE.";

export function isDbPermissionDenied(error: { code?: string | null; message?: string | null } | null | undefined): boolean {
  if (!error) return false;
  return error.code === "42501" || /permission denied/i.test(error.message ?? "");
}

/**
 * Honest, specific answers for a draft that may not be deleted because it has business history. The same reason codes are
 * returned by the database function fn_delete_draft_campaign_atomic (authoritative) and by the early, non-authoritative check
 * in deleteCampaignAction. Every message keeps the words "riwayat bisnis" and says that nothing was deleted.
 */
export const CAMPAIGN_DELETE_HISTORY_REASONS: Record<string, string> = {
  launched_channel: "salah satu channel-nya pernah diluncurkan ke platform iklan",
  metrics: "sudah ada data performa atau pengeluaran iklan dari platform",
  manual_metrics: "sudah ada metrik iklan yang dicatat manual (pengeluaran atau performa)",
  conversions: "sudah ada data konversi (penjualan atau prospek)",
  attributions: "sudah ada data atribusi konversi",
  approval_decided: "campaign ini pernah diajukan dan Owner sudah memutuskan persetujuannya (disetujui atau ditolak); keputusan itu harus tetap tercatat",
  approval_channel: "ada permintaan persetujuan untuk channel campaign ini (misalnya aksi autopilot); riwayat itu harus tetap tercatat",
  recommendation: "sudah ada rekomendasi optimasi AI yang tersimpan untuk campaign ini",
};

export function campaignDeleteHistoryMessage(detail: string | null | undefined): string {
  const reason = typeof detail === "string" ? CAMPAIGN_DELETE_HISTORY_REASONS[detail] : undefined;
  return reason
    ? `Campaign ini memiliki riwayat bisnis, sehingga tidak bisa dihapus: ${reason}. Tidak ada yang dihapus.`
    : "Campaign ini memiliki riwayat bisnis (konversi, atribusi, data performa/pengeluaran, keputusan persetujuan, rekomendasi, atau channel yang pernah diluncurkan), sehingga tidak bisa dihapus. Tidak ada yang dihapus.";
}

/**
 * The database function could not prove its history checks are complete (unexpected schema state, e.g. a history table or
 * foreign key missing, or the manual-metrics migration half-present). Fail closed; internal detail goes to the audit only.
 */
export const CAMPAIGN_DELETE_SCHEMA_UNKNOWN_MESSAGE =
  "Hapus Draft dinonaktifkan sementara: struktur database untuk memeriksa riwayat campaign tidak dapat dipastikan aman. Tidak ada yang dihapus dan data tetap aman. Hubungi admin LINOE.";
