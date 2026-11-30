import "server-only";

import { createAdminClient } from "@/lib/supabase/admin";
import { isDbPermissionDenied } from "@/lib/campaigns/campaign-roles";

/**
 * The ONLY door to delete a draft campaign after the REVOKE DELETE mitigation.
 *
 * The decision is made INSIDE the database by public.fn_delete_draft_campaign_atomic (one transaction: row lock, status,
 * business/financial history, delete, closing PENDING approvals and the "campaign.deleted" audit row). This module only
 * calls it through the service-role client and translates the answer. There is no fallback: no key, no function, an error
 * or an unknown answer all mean "NOT deleted".
 *
 * Callers must have verified session + Owner + tenant first; tenantId and actorUserId come from the server session, never
 * from request input. EXECUTE on the function is granted to service_role only.
 */
export const DELETE_DRAFT_RPC = "fn_delete_draft_campaign_atomic";

export type DraftHistoryDetail =
  | "launched_channel"
  | "metrics"
  | "manual_metrics"
  | "conversions"
  | "attributions"
  | "approval_decided"
  | "recommendation";

export type DraftDeleteOutcome =
  | { kind: "deleted"; pendingClosed: number }
  | { kind: "not_found" }
  | { kind: "not_draft" }
  | { kind: "has_history"; detail: DraftHistoryDetail | null }
  | { kind: "busy" }
  | { kind: "forbidden" }
  | { kind: "permission_denied" }
  | { kind: "rpc_missing" }
  | { kind: "invalid" }
  | { kind: "error" };

export type DraftCampaignDeleter = (args: { tenantId: string; campaignId: string; actorUserId: string }) => Promise<DraftDeleteOutcome>;

const HISTORY_DETAILS: readonly string[] = ["launched_channel", "metrics", "manual_metrics", "conversions", "attributions", "approval_decided", "recommendation"];

/** null when the service-role key is not configured (fail closed: the caller refuses, it never falls back to the session client). */
export function getDraftCampaignDeleter(): DraftCampaignDeleter | null {
  const admin = createAdminClient();
  if (!admin) return null;
  return async ({ tenantId, campaignId, actorUserId }) => {
    // An empty or non-string id must never reach the database.
    for (const v of [tenantId, campaignId, actorUserId]) {
      if (typeof v !== "string" || v.length === 0) return { kind: "invalid" };
    }
    try {
      const { data, error } = await admin.rpc(DELETE_DRAFT_RPC as never, {
        p_tenant_id: tenantId,
        p_campaign_id: campaignId,
        p_actor_user_id: actorUserId,
      } as never);
      if (error) {
        const e = error as { code?: string; message?: string };
        if (isDbPermissionDenied(e)) return { kind: "permission_denied" };
        // 42883 = undefined_function, PGRST202 = PostgREST schema cache has no such function: the migration is not applied here.
        if (e.code === "42883" || e.code === "PGRST202" || /could not find the function|function [^ ]+ does not exist/i.test(e.message ?? "")) return { kind: "rpc_missing" };
        return { kind: "error" };
      }
      const payload: unknown = data;
      const row = (Array.isArray(payload) ? (payload.length === 1 ? payload[0] : null) : payload) as { outcome?: unknown; detail?: unknown; pending_closed?: unknown } | null;
      if (!row || typeof row !== "object") return { kind: "error" };
      switch (row.outcome) {
        case "deleted": {
          const n = row.pending_closed;
          return { kind: "deleted", pendingClosed: typeof n === "number" && Number.isFinite(n) && n >= 0 ? n : 0 };
        }
        case "not_found":
          return { kind: "not_found" };
        case "not_draft":
          return { kind: "not_draft" };
        case "busy":
          return { kind: "busy" };
        case "forbidden":
          return { kind: "forbidden" };
        case "has_history":
          return { kind: "has_history", detail: typeof row.detail === "string" && HISTORY_DETAILS.includes(row.detail) ? (row.detail as DraftHistoryDetail) : null };
        default:
          // Unknown or missing outcome is never a success.
          return { kind: "error" };
      }
    } catch {
      return { kind: "error" };
    }
  };
}
