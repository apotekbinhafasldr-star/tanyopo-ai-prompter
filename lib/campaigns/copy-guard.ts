import { createHash } from "node:crypto";
import { evaluateCampaignQuality, formatBlockingIssuesMessage, scanRawProposalCopy } from "@/lib/ai/campaign-quality-gate";
import { CampaignProposalSchema, findActiveCopyProblems, findCopyLengthViolations } from "@/schemas/ai/campaign-proposal";

/**
 * ONE validator for the ad copy that is submitted for approval AND launched (FIX-195-LAUNCH-GUARD). Submit
 * (features/campaigns/actions.ts) and launch (features/campaigns/launch-actions.ts) both call
 * `evaluateCopyGuard`; there is no second copy of any rule, so the two can never decide differently.
 *
 * Levels:
 *  - FULL:    the proposal parses against the schema and the FULL Quality Gate (active copy) found nothing blocking.
 *  - REDUCED: the proposal does not parse (legacy shape), so the full gate did NOT run. Required copy, length limits
 *             and every blocking text rule on the active copy strings passed. This is NOT a Quality Gate pass.
 *  - REJECT:  refused; `message` is Indonesian and says how to recover.
 *
 * Pure apart from the injected `loadContext` (product name and facts, read-only), which is called only when the
 * FULL gate needs it.
 */

export type CopyGuardAction = "SUBMIT" | "LAUNCH";

export interface CopyGuardContext {
  productName: string | null;
  knownFacts: string | null;
}

export type CopyGuardResult =
  | { ok: true; level: "FULL" | "REDUCED"; message: null }
  | { ok: false; level: "REJECT"; reason: "INCOMPLETE" | "TOO_LONG" | "BLOCKED" | "CONTEXT_UNREADABLE"; message: string };

const RECOVERY = 'Lengkapi lewat editor di bagian Konten Iklan atau buat ulang strategi dengan tombol "Buat Ulang dengan AI"';

function reject(reason: "INCOMPLETE" | "TOO_LONG" | "BLOCKED" | "CONTEXT_UNREADABLE", message: string): CopyGuardResult {
  return { ok: false, level: "REJECT", reason, message };
}

export async function evaluateCopyGuard(
  rawProposal: unknown,
  options: { action: CopyGuardAction; loadContext: () => Promise<CopyGuardContext | null> },
): Promise<CopyGuardResult> {
  const launch = options.action === "LAUNCH";
  const lead = launch ? "Peluncuran dibatalkan" : "Campaign belum bisa diajukan";
  const tail = launch ? "Tidak ada yang dikirim ke platform." : "Tidak ada pengajuan yang dibuat.";
  const then = launch ? "lalu ajukan ulang untuk persetujuan" : "lalu ajukan lagi";

  const problems = findActiveCopyProblems(rawProposal);
  if (problems.length > 0) {
    return reject("INCOMPLETE", `${lead}: teks iklan belum lengkap (${problems.join("; ")}). ${RECOVERY}, ${then}. ${tail}`);
  }

  const parsed = CampaignProposalSchema.safeParse(rawProposal);
  if (parsed.success) {
    const context = await options.loadContext();
    if (!context) {
      return reject(
        "CONTEXT_UNREADABLE",
        launch
          ? "Gagal membaca data produk untuk pemeriksaan kualitas. Peluncuran dibatalkan, coba lagi."
          : "Gagal membaca data produk untuk pemeriksaan kualitas. Pengajuan tidak dibuat, coba lagi.",
      );
    }
    const blocking = formatBlockingIssuesMessage(
      evaluateCampaignQuality(parsed.data, { productName: context.productName, knownFacts: context.knownFacts, copyScope: "active" }),
    );
    return blocking ? reject("BLOCKED", launch ? `Peluncuran dibatalkan. ${blocking}` : blocking) : { ok: true, level: "FULL", message: null };
  }

  // Reduced check: the full gate does not run for a proposal the schema does not accept.
  const lengthViolations = findCopyLengthViolations(rawProposal);
  if (lengthViolations.length > 0) {
    return reject(
      "TOO_LONG",
      `${lead}: teks iklan melebihi batas panjang (${lengthViolations.join(", ")}). Persingkat teks lewat editor di bagian Konten Iklan atau buat ulang strategi dengan "Buat Ulang dengan AI", ${then}.`,
    );
  }
  const blocking = formatBlockingIssuesMessage({ issues: scanRawProposalCopy(rawProposal) });
  if (blocking) return reject("BLOCKED", launch ? `Peluncuran dibatalkan. ${blocking}` : blocking);
  return { ok: true, level: "REDUCED", message: null };
}

/** Shown when a launch is asked for a proposal that only passed the reduced check (full Quality Gate never ran). */
export const REDUCED_LAUNCH_MESSAGE =
  'Peluncuran dibatalkan: strategi campaign ini berformat lama, sehingga Quality Gate penuh tidak bisa dijalankan dan copy-nya tidak bisa dinyatakan lolos. Buat ulang strategi dengan tombol "Buat Ulang dengan AI", lalu ajukan ulang untuk persetujuan. Tidak ada yang dikirim ke platform.';

// ---------------------------------------------------------------------------
// Copy fingerprint: the copy the Owner approved is the copy that is launched.
// ---------------------------------------------------------------------------

export const COPY_SNAPSHOT_KEY = "copy_snapshot";

/**
 * Snapshot v2 (Approval Guard v2). The hash is computed AND verified authoritatively by the database
 * (public.prompter_copy_fingerprint_v2, supabase/migrations/20261128220000_prompter_approval_guard_v2.sql);
 * this module must produce the identical value. Golden vectors are pinned in BOTH test suites
 * (tests/unit/lib/copy-fingerprint-v2.test.ts and supabase/tests/approval-guard/tests.sql).
 *
 * Canonical form (unambiguous): for headline, primary_text, cta in this order, `<UTF-8 byte length>:<text>`, concatenated with
 * nothing in between, then SHA-256 as lowercase hex. A boundary cannot be shifted by the content of a field:
 * ("ab","c","d") -> "2:ab1:c1:d" differs from ("a","bc","d") -> "1:a2:bc1:d".
 */
export interface CopySnapshot {
  version: 2;
  algorithm: "sha256-netstring";
  hash: string;
}

/** SQL `btrim` removes only U+0020, so "blank" here means only spaces (NOT String.trim): both sides must agree on null. */
const isBlank = (s: string): boolean => /^ *$/.test(s);

/** Exact strings (no trimming, no normalisation): any edit of headline, primary_text or cta changes the hash. Null when incomplete. */
export function copyFingerprintV2(rawProposal: unknown): string | null {
  if (rawProposal === null || typeof rawProposal !== "object" || Array.isArray(rawProposal)) return null;
  const p = rawProposal as Record<string, unknown>;
  const { headline, primary_text: primaryText, cta } = p;
  if (typeof headline !== "string" || typeof primaryText !== "string" || typeof cta !== "string") return null;
  if (isBlank(headline) || isBlank(primaryText) || isBlank(cta)) return null;
  const canonical = [headline, primaryText, cta].map((s) => `${Buffer.byteLength(s, "utf8")}:${s}`).join("");
  return createHash("sha256").update(canonical, "utf8").digest("hex");
}

export function buildCopySnapshot(rawProposal: unknown): CopySnapshot | null {
  const hash = copyFingerprintV2(rawProposal);
  return hash ? { version: 2, algorithm: "sha256-netstring", hash } : null;
}

export const COPY_SNAPSHOT_UNVERIFIED_MESSAGE =
  "Persetujuan ini belum diverifikasi database (migrasi Approval Guard v2 belum diterapkan saat diajukan). Kembalikan ke Draft, ajukan dan setujui ulang setelah migrasi diterapkan. Tidak ada yang dikirim ke platform.";

/** The launch could not even read the database proof (guard_version): the Approval Guard v2 migration is not applied (or approvals are locked). */
export const APPROVAL_GUARD_NOT_ACTIVE_MESSAGE =
  "Pemeriksaan keamanan persetujuan belum aktif di database (migrasi Approval Guard v2 belum diterapkan). Peluncuran dibatalkan; tidak ada yang dikirim ke platform. Hubungi admin untuk menerapkan migrasi, lalu coba lagi.";

export const COPY_CHANGED_MESSAGE =
  "Peluncuran dibatalkan: copy iklan berbeda dari yang disetujui Owner. Ajukan ulang campaign (Kembalikan ke Draft bila perlu) agar Owner menyetujui copy yang sekarang. Tidak ada yang dikirim ke platform.";

/**
 * Shown for an approval whose copy snapshot is absent or is not version 2 (every approval made before Approval Guard v2). Such an
 * approval is never upgraded or trusted: the copy it covers was never recorded in a form the database verified.
 */
export const COPY_SNAPSHOT_LEGACY_MESSAGE =
  'Peluncuran dibatalkan: persetujuan ini dibuat sebelum copy dicatat dengan snapshot copy versi 2 yang diverifikasi database, sehingga copy yang disetujui Owner tidak dapat dibuktikan. Persetujuan lama tidak diubah otomatis. Buka halaman campaign: pilih "Kembalikan ke Draft" (jika sudah Terjadwal) atau "Batalkan pengajuan" (jika menunggu persetujuan), tinjau copy-nya, lalu ajukan dan setujui ulang. Tidak ada yang dikirim ke platform.';

/**
 * Compares the approval's recorded copy fingerprint with the proposal that would be launched. Fail closed: only a version 2
 * snapshot whose hash equals the current copy passes. Missing or older snapshots, a malformed one, or an incomplete current copy are refused.
 */
/**
 * The DB proof: approvals.guard_version is written ONLY by the approvals guard trigger (the column does not exist before the migration, the trigger
 * overwrites any client value and the UPDATE trigger forbids changing it). A JSON stamp inside context proves nothing on its own because a client
 * could write it before the trigger existed. Anything other than the number 2 (NULL, missing, a string) is refused.
 */
export function checkApprovalGuardVersion(guardVersion: unknown): { ok: true } | { ok: false; message: string } {
  return guardVersion === 2 ? { ok: true } : { ok: false, message: COPY_SNAPSHOT_UNVERIFIED_MESSAGE };
}

export function checkApprovalCopySnapshot(approvalContext: unknown, rawProposal: unknown): { ok: true } | { ok: false; message: string } {
  const raw =
    approvalContext !== null && typeof approvalContext === "object" && !Array.isArray(approvalContext)
      ? (approvalContext as Record<string, unknown>)[COPY_SNAPSHOT_KEY]
      : undefined;
  if (raw === null || raw === undefined || typeof raw !== "object" || Array.isArray(raw)) return { ok: false, message: COPY_SNAPSHOT_LEGACY_MESSAGE };
  const snap = raw as Record<string, unknown>;
  if (snap.version !== 2 || snap.algorithm !== "sha256-netstring") return { ok: false, message: COPY_SNAPSHOT_LEGACY_MESSAGE };
  // The DB stamp: only the approvals guard trigger writes source = "db" (it rebuilds the whole context on INSERT and the context is
  // immutable afterwards). A v2-shaped snapshot without it was written while the migration was not applied (or by a client): not trusted.
  if (snap.source !== "db") return { ok: false, message: COPY_SNAPSHOT_UNVERIFIED_MESSAGE };
  const current = copyFingerprintV2(rawProposal);
  if (typeof snap.hash !== "string" || current === null || snap.hash !== current) return { ok: false, message: COPY_CHANGED_MESSAGE };
  return { ok: true };
}
