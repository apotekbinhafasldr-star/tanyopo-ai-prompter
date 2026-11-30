import "server-only";

import { createAdminClient } from "@/lib/supabase/admin";
import { isDbPermissionDenied } from "@/lib/campaigns/campaign-roles";

/**
 * Server-side "Hapus Draft" delete (Package B). The DB-level mitigation (REVOKE DELETE from anon/authenticated on
 * prompter_master_campaigns and the tables that hang off it) makes a DELETE through the user's session client fail with
 * 42501. This module is the ONLY door that still deletes a draft: one conditional DELETE through the service-role client.
 *
 * Contract (the caller, deleteCampaignAction, has ALREADY verified session, Owner role, tenant ownership, DRAFT status and
 * the absence of business history; this module never decides who the caller is):
 *  - `tenantId` MUST come from the server session, never from user input. An empty tenant or campaign id is refused
 *    before any query (a missing filter must never become an unscoped DELETE).
 *  - ONE statement, atomic in the database: id + tenant_id + status = 'DRAFT'. A concurrent submit (DRAFT ->
 *    AWAITING_APPROVAL) makes it match zero rows; it is reported, never hidden. The master row has no external campaign id
 *    column: "no launched channel" is checked by the caller on the channel rows, and a campaign that was ever approved is
 *    refused there too (a launch needs an approval and moves the master row away from DRAFT first).
 *  - Exactly one deleted row is "deleted"; anything else is a distinct, honest outcome. No retry, no fallback to the
 *    session client (that would only reproduce the permission error or, before the REVOKE, bypass this path).
 *  - Cascades (channel rows, recommendations, metrics) are performed by the database foreign keys; conversions and
 *    attributions are ON DELETE SET NULL and are refused by the caller when present. This module touches no other table,
 *    never calls an ad platform, and never touches finance, ledger, invoice or payment tables.
 */
export type DraftDeleteOutcome =
  | { kind: "deleted" }
  | { kind: "zero_rows" }
  | { kind: "permission_denied" }
  | { kind: "fk_violation" }
  | { kind: "invalid" }
  | { kind: "error" };

export type DraftCampaignDeleter = (args: { tenantId: string; campaignId: string }) => Promise<DraftDeleteOutcome>;

/** Returns null when the service-role key is not configured: the caller must refuse (fail closed), not fall back. */
export function getDraftCampaignDeleter(): DraftCampaignDeleter | null {
  const admin = createAdminClient();
  if (!admin) return null;
  return async ({ tenantId, campaignId }) => {
    if (typeof tenantId !== "string" || tenantId.length === 0 || typeof campaignId !== "string" || campaignId.length === 0) {
      return { kind: "invalid" };
    }
    try {
      const { data, error } = await admin
        .from("prompter_master_campaigns")
        .delete()
        .eq("id", campaignId)
        .eq("tenant_id", tenantId)
        .eq("status", "DRAFT")
        .select("id");
      if (error) {
        if (isDbPermissionDenied(error)) return { kind: "permission_denied" };
        if (error.code === "23503" || /foreign key/i.test(error.message ?? "")) return { kind: "fk_violation" };
        return { kind: "error" };
      }
      if (!Array.isArray(data) || data.length === 0) return { kind: "zero_rows" };
      // More than one row cannot happen (the id is the primary key); if it ever did, never report a clean success.
      if (data.length !== 1) return { kind: "error" };
      return { kind: "deleted" };
    } catch {
      return { kind: "error" };
    }
  };
}
