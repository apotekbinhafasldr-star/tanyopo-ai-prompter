"use server";

import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";
import { createAdminClient } from "@/lib/supabase/admin";
import { requireSessionContext } from "@/services/session";
import {
  checkChannelCampaignState,
  isMirrorConfirmed,
  mirrorChannelCampaignStatus,
  transitionMasterCampaign,
} from "@/services/channel-campaigns";
import { evaluateApprovalDestination } from "@/services/destination-integrity";
import { ownHostsFromProcessEnv } from "@/lib/campaigns/purchase-destination";
import { describeApprovalGuardError } from "@/lib/campaigns/approval-guard-errors";
import { getConnector } from "@/lib/connectors/get-connector";
import { CHANNEL_TO_CONNECTOR } from "@/lib/connectors/channel-map";
import { decryptToken } from "@/lib/crypto/token-cipher";
import { formatSafeErrorSummary } from "@/lib/connectors/safe-error-log";
import { evaluateExternalBudgetWrite } from "@/lib/campaigns/external-budget-guard";
import { readEmergencyStopStrict } from "@/services/automation-settings";
import type { ConnectorPlatform, Database, OptimizationActionType } from "@/types/database";

export interface ApprovalActionState {
  error: string | null;
}

/**
 * Owner-only decision on a pending approval (RLS enforces this too — see
 * the Phase 2 migration's "Owner memutuskan approval" policy). Approving a
 * CAMPAIGN_LAUNCH moves the campaign to SCHEDULED — "ready, will actually
 * launch once a real channel connection exists (Phase 3+)" — never
 * ACTIVE, which this app only sets once an external platform confirms.
 */
export async function decideApprovalAction(
  approvalId: string,
  decision: "APPROVED" | "REJECTED",
  reason: string | null,
): Promise<ApprovalActionState> {
  const session = await requireSessionContext();

  if (session.role !== "owner") {
    return { error: "Hanya Owner yang dapat memutuskan approval." };
  }

  const supabase = await createClient();

  const { data: approval, error: approvalError } = await supabase
    .from("prompter_approvals")
    .select("id, approval_type, status, resource_type, resource_id, context")
    .eq("id", approvalId)
    .eq("tenant_id", session.tenantId)
    .single();

  if (approvalError || !approval) {
    return { error: "Approval tidak ditemukan." };
  }

  if (approval.status !== "PENDING") {
    return { error: "Approval ini sudah diputuskan sebelumnya." };
  }

  const isCampaignLaunch =
    approval.approval_type === "CAMPAIGN_LAUNCH" && approval.resource_type === "prompter_master_campaigns";
  const transition = decision === "APPROVED" ? "APPROVE" : "REJECT";

  // Read-only pre-flight BEFORE anything is written: if the channel rows do not
  // agree with this decision (e.g. a DRAFT row under an AWAITING_APPROVAL
  // master, or a selected channel with no row) the approval is NOT consumed, so
  // the owner can still cancel the submission and resubmit. Locked statuses
  // (FAILED/ACTIVE/PAUSED/COMPLETED) are acceptable and never touched.
  if (isCampaignLaunch) {
    const before = await checkChannelCampaignState(supabase, session.tenantId, approval.resource_id, transition, "before");
    if (!before.ok) {
      return {
        error: "Status channel campaign tidak dapat diperiksa. Tidak ada perubahan yang disimpan. Muat ulang halaman dan coba lagi.",
      };
    }
    if (!before.consistent) {
      return {
        error:
          "Status channel campaign tidak konsisten dengan pengajuan ini. Tidak ada perubahan yang disimpan. Batalkan pengajuan lalu ajukan ulang, atau hubungi admin.",
      };
    }
  }

  // Approving is only possible while the campaign's destination is exactly the one recorded in this
  // approval's snapshot. While a campaign is AWAITING_APPROVAL its proposal cannot be edited (every edit
  // is a conditional write on DRAFT), so this check cannot be overtaken by a concurrent destination edit.
  // Read only, before anything is written: the approval is not consumed on refusal.
  if (isCampaignLaunch && decision === "APPROVED") {
    const { data: master, error: masterError } = await supabase
      .from("prompter_master_campaigns")
      .select("product_id, ai_proposal")
      .eq("id", approval.resource_id)
      .eq("tenant_id", session.tenantId)
      .single();
    if (masterError || !master) {
      return { error: "Campaign tidak dapat diperiksa. Tidak ada perubahan yang disimpan. Muat ulang halaman dan coba lagi." };
    }
    const integrity = await evaluateApprovalDestination({
      supabase,
      tenantId: session.tenantId,
      productId: master.product_id,
      aiProposal: master.ai_proposal,
      approvalContext: approval.context,
      ownHosts: ownHostsFromProcessEnv(),
      requireLaunchable: false,
    });
    if (!integrity.ok) {
      return {
        error:
          integrity.reason === "read_failed"
            ? integrity.message
            : `${integrity.message} Persetujuan ini TIDAK dikonsumsi: batalkan pengajuan, perbaiki tujuan, lalu ajukan ulang.`,
      };
    }
  }

  // The decision is claimed ATOMICALLY: one UPDATE that only matches a still
  // PENDING approval of this tenant. Two concurrent decisions (double click,
  // two owners, a late reject after an approve) cannot both pass: the second
  // matches zero rows and nothing else is written.
  const { data: decidedRows, error: updateApprovalError } = await supabase
    .from("prompter_approvals")
    .update({
      status: decision,
      decided_by: session.userId,
      decided_at: new Date().toISOString(),
      reason,
    })
    .eq("id", approvalId)
    .eq("tenant_id", session.tenantId)
    .eq("status", "PENDING")
    .select("id");

  if (updateApprovalError) {
    // The write may or may not have been applied: never report success, and do
    // not touch the campaign. A refusal by the database guard (Approval Guard v2) is a definite "not applied" with a known reason.
    return {
      error:
        describeApprovalGuardError(updateApprovalError) ??
        "Gagal menyimpan keputusan. Muat ulang halaman dan periksa status approval sebelum mencoba lagi.",
    };
  }

  if (!Array.isArray(decidedRows) || decidedRows.length !== 1) {
    return { error: "Approval ini sudah diputuskan sebelumnya." };
  }

  if (isCampaignLaunch) {
    // Fail closed, three distinct outcomes, no retry, no rollback. The decision
    // is already recorded; nothing below may report success unless the master
    // AND the channels are confirmed.
    const masterOutcome = await transitionMasterCampaign(supabase, session.tenantId, approval.resource_id, transition);
    if (masterOutcome !== "moved") {
      revalidatePath(`/campaigns/${approval.resource_id}`);
      revalidatePath("/approvals");
      return {
        error:
          masterOutcome === "conflict"
            ? "Keputusan tersimpan, tetapi status campaign sudah berubah sehingga tidak diperbarui dan persetujuan BELUM selesai. Muat ulang halaman dan periksa status campaign. Jangan menyetujui ulang atau meluncurkan."
            : "Keputusan tersimpan, tetapi status campaign tidak dapat dipastikan karena kesalahan database dan persetujuan BELUM selesai. Muat ulang halaman dan periksa status campaign. Jangan menyetujui ulang atau meluncurkan.",
      };
    }

    const mirrored = await mirrorChannelCampaignStatus(supabase, session.tenantId, approval.resource_id, transition);
    if (!isMirrorConfirmed(mirrored)) {
      revalidatePath(`/campaigns/${approval.resource_id}`);
      revalidatePath("/approvals");
      return {
        error:
          "Status campaign sudah berubah, tetapi status channel tidak terkonfirmasi sinkron sehingga persetujuan BELUM selesai. Jangan menyetujui ulang atau meluncurkan. Hubungi admin untuk pemulihan manual.",
      };
    }

    await supabase.from("prompter_audit_logs").insert({
      tenant_id: session.tenantId,
      actor_user_id: session.userId,
      action: decision === "APPROVED" ? "campaign.approved" : "campaign.launch_rejected",
      resource_type: "prompter_master_campaigns",
      resource_id: approval.resource_id,
      context: reason ? { reason } : {},
    });

    revalidatePath(`/campaigns/${approval.resource_id}`);
    revalidatePath("/campaigns");
  }

  if (
    approval.approval_type === "AUTOPILOT_ACTION" &&
    approval.resource_type === "prompter_channel_campaigns" &&
    decision === "APPROVED"
  ) {
    const executionNote = await executeAutopilotAction(
      supabase,
      session.tenantId,
      session.userId,
      approval.resource_id,
      approval.context,
    );
    if (executionNote) {
      const combinedReason = reason ? `${reason} | ${executionNote}` : executionNote;
      await supabase.from("prompter_approvals").update({ reason: combinedReason }).eq("id", approvalId);
    }
    revalidatePath("/campaigns");
  }

  revalidatePath("/approvals");
  return { error: null };
}

type SupabaseServerClient = Awaited<ReturnType<typeof createClient>>;

/**
 * Executes one APPROVED AUTOPILOT_ACTION recommendation against the real
 * connected platform — the human approval this function is only ever
 * called from is the boundary the product spec requires ("Autopilot must
 * never bypass ... Approval policies"). Two more boundaries are checked
 * here, at execution time, not just when the recommendation was
 * generated: Emergency Stop (re-checked fresh — it could have been
 * activated after this approval was submitted) and that the platform
 * connector is actually configured and connected (never execute against
 * an unconfigured connector). Returns a short human-readable note on
 * anything other than clean success, which the caller appends to the
 * approval's `reason` so the outcome is visible in the Approval Center —
 * approving something never silently fails.
 */
async function executeAutopilotAction(
  supabase: SupabaseServerClient,
  tenantId: string,
  actorUserId: string,
  channelCampaignId: string,
  context: unknown,
): Promise<string | null> {
  const ctx = context as {
    action_type?: OptimizationActionType;
    suggested_daily_budget?: number | null;
  } | null;
  const actionType = ctx?.action_type;

  if (!actionType || actionType === "NO_ACTION") {
    return null;
  }

  const { data: automationSettings } = await supabase
    .from("prompter_automation_settings")
    .select("emergency_stop_active")
    .eq("tenant_id", tenantId)
    .maybeSingle();

  if (automationSettings?.emergency_stop_active) {
    await supabase.from("prompter_audit_logs").insert({
      tenant_id: tenantId,
      actor_user_id: actorUserId,
      action: "autopilot_action.blocked_emergency_stop",
      resource_type: "prompter_channel_campaigns",
      resource_id: channelCampaignId,
      context: { action_type: actionType },
    });
    return "Eksekusi dibatalkan: Emergency Stop aktif untuk tenant ini.";
  }

  const { data: channelCampaign } = await supabase
    .from("prompter_channel_campaigns")
    .select("id, channel, status, external_campaign_id")
    .eq("id", channelCampaignId)
    .eq("tenant_id", tenantId)
    .single();

  if (!channelCampaign || channelCampaign.status !== "ACTIVE" || !channelCampaign.external_campaign_id) {
    return "Eksekusi dibatalkan: channel campaign tidak lagi Aktif di platform.";
  }

  const connectorPlatform: ConnectorPlatform | undefined = CHANNEL_TO_CONNECTOR[channelCampaign.channel];
  if (!connectorPlatform) {
    return `Eksekusi dibatalkan: ${channelCampaign.channel} tidak punya connector.`;
  }

  // S1 External Budget Safety Gate. Budget changes only (PAUSE_CHANNEL lowers
  // risk and is unchanged). Runs before the connected account, credentials
  // and decryption are touched, and before updateBudget. Current external
  // budget, account currency and a recomputed Budget Guard are NOT VERIFIED
  // here, so the gate denies every platform.
  if (actionType === "INCREASE_BUDGET" || actionType === "DECREASE_BUDGET") {
    const emergencyStopActive = await readEmergencyStopStrict(supabase, tenantId);
    const gate = evaluateExternalBudgetWrite({
      operation: actionType,
      platform: connectorPlatform,
      emergencyStopActive,
      masterCurrency: null,
      accountCurrency: null,
      proposedDailyBudget: typeof ctx?.suggested_daily_budget === "number" ? ctx.suggested_daily_budget : null,
      currentExternalDailyBudget: null,
      otherPaidChannelsDailyTotal: null,
      masterDailyBudget: null,
      budgetGuard: { unavailable: true },
    });
    if (!gate.allowed) {
      await supabase.from("prompter_audit_logs").insert({
        tenant_id: tenantId,
        actor_user_id: actorUserId,
        action: "autopilot_action.blocked_budget_gate",
        resource_type: "prompter_channel_campaigns",
        resource_id: channelCampaignId,
        context: { platform: connectorPlatform, action_type: actionType, gate_code: gate.code },
      });
      return `Eksekusi dibatalkan: ${gate.message}`;
    }
  }

  const { data: connectedAccount } = await supabase
    .from("prompter_connected_accounts")
    .select("id, external_account_id, status")
    .eq("tenant_id", tenantId)
    .eq("platform", connectorPlatform)
    .maybeSingle();

  if (!connectedAccount || connectedAccount.status !== "CONNECTED") {
    return `Eksekusi dibatalkan: ${connectorPlatform} tidak terhubung.`;
  }

  const connector = getConnector(connectorPlatform);
  if (!connector || !connector.isConfigured()) {
    return `Eksekusi dibatalkan: connector ${connectorPlatform} belum dikonfigurasi.`;
  }

  const admin = createAdminClient();
  if (!admin) {
    return "Eksekusi dibatalkan: server belum dikonfigurasi (SUPABASE_SECRET_KEY kosong).";
  }

  const { data: credentials } = await admin
    .from("prompter_oauth_credentials")
    .select("encrypted_access_token")
    .eq("connected_account_id", connectedAccount.id)
    .eq("tenant_id", tenantId)
    .maybeSingle();

  if (!credentials) {
    return "Eksekusi dibatalkan: kredensial koneksi tidak ditemukan. Hubungkan ulang akun di halaman Connections; koneksi Anda tidak dihapus.";
  }

  let accessToken: string;
  try {
    accessToken = decryptToken(credentials.encrypted_access_token);
  } catch {
    return "Eksekusi dibatalkan: gagal membaca kredensial.";
  }

  try {
    if (actionType === "PAUSE_CHANNEL") {
      await connector.pauseCampaign(accessToken, connectedAccount.external_account_id, channelCampaign.external_campaign_id);
      // The platform call succeeded; LINOE's own record must now follow. The
      // write is tenant-scoped and must confirm exactly one row. If it does
      // not, the two sides disagree: say so (never "success"), leave a safe
      // audit row, and do NOT retry — nothing here calls the platform again.
      const recorded = await markChannelCampaignPaused(supabase, tenantId, channelCampaignId);
      if (!recorded) {
        await insertAuditBestEffort(supabase, {
          tenant_id: tenantId,
          actor_user_id: actorUserId,
          action: "autopilot_action.status_mismatch",
          resource_type: "prompter_channel_campaigns",
          resource_id: channelCampaignId,
          context: {
            platform: connectorPlatform,
            action_type: actionType,
            platform_paused: true,
            status_recorded: false,
          },
        });
        return "Channel sudah dijeda di platform, tetapi status di LINOE GAGAL diperbarui dan mungkin masih tampil Aktif. Periksa Ads Manager dan sesuaikan manual. Tidak ada percobaan ulang otomatis.";
      }
    } else if (
      (actionType === "INCREASE_BUDGET" || actionType === "DECREASE_BUDGET") &&
      typeof ctx?.suggested_daily_budget === "number"
    ) {
      await connector.updateBudget(
        accessToken,
        connectedAccount.external_account_id,
        channelCampaign.external_campaign_id,
        Math.round(ctx.suggested_daily_budget),
      );
    } else {
      return "Eksekusi dibatalkan: data tindakan tidak lengkap.";
    }

    await supabase.from("prompter_audit_logs").insert({
      tenant_id: tenantId,
      actor_user_id: actorUserId,
      action: "autopilot_action.executed",
      resource_type: "prompter_channel_campaigns",
      resource_id: channelCampaignId,
      context: { platform: connectorPlatform, action_type: actionType },
    });

    return null;
  } catch (err) {
    // Allowlisted summary only (error name, HTTP status, numeric code): a
    // provider message can echo request parameters, so it is never stored in
    // the audit log or in the approval's reason.
    const detail = formatSafeErrorSummary(err);

    await insertAuditBestEffort(supabase, {
      tenant_id: tenantId,
      actor_user_id: actorUserId,
      action: "autopilot_action.execution_failed",
      resource_type: "prompter_channel_campaigns",
      resource_id: channelCampaignId,
      context: { platform: connectorPlatform, action_type: actionType, error: detail },
    });

    return `Eksekusi gagal (${detail}). Hasil di platform tidak dipastikan; periksa Ads Manager. Tidak ada percobaan ulang otomatis.`;
  }
}

/**
 * Marks the channel PAUSED in LINOE after the platform confirmed the pause.
 * Scoped by id AND tenant, and only from ACTIVE; true only when the database
 * confirms that exactly one row changed.
 */
async function markChannelCampaignPaused(
  supabase: SupabaseServerClient,
  tenantId: string,
  channelCampaignId: string,
): Promise<boolean> {
  try {
    const { data, error } = await supabase
      .from("prompter_channel_campaigns")
      .update({ status: "PAUSED" })
      .eq("id", channelCampaignId)
      .eq("tenant_id", tenantId)
      .eq("status", "ACTIVE")
      .select("id");
    return !error && Array.isArray(data) && data.length === 1;
  } catch {
    return false;
  }
}

/** An audit write must never turn an already-decided outcome into a thrown error. */
async function insertAuditBestEffort(
  supabase: SupabaseServerClient,
  row: Database["public"]["Tables"]["prompter_audit_logs"]["Insert"],
): Promise<void> {
  try {
    await supabase.from("prompter_audit_logs").insert(row);
  } catch {
    // intentionally ignored
  }
}
