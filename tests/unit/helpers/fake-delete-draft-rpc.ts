import type { FakeDb, Row } from "./stateful-fake-db";

/**
 * UNIT/MOCK model of public.fn_delete_draft_campaign_atomic(p_tenant_id, p_campaign_id, p_actor_user_id), the CONTRACT the
 * server code depends on (Agen A's SQL is the real thing; its own SQL tests prove the SQL). The whole call runs synchronously on
 * the stateful tables, i.e. atomically, like one transaction: it either commits everything (delete + cascade + close PENDING
 * approvals + "campaign.deleted" audit row) or nothing.
 */
export const RPC_NAME = "fn_delete_draft_campaign_atomic";
export const RPC_ARGS = ["p_tenant_id", "p_campaign_id", "p_actor_user_id"] as const;

export interface RpcCall {
  fn: string;
  args: Record<string, unknown>;
}
export interface RpcResult {
  data: unknown;
  error: { code?: string; message: string } | null;
}
export interface DeleteDraftRpcModel {
  calls: RpcCall[];
  rpc: (fn: string, args: Record<string, unknown>) => Promise<RpcResult>;
  /** Runs right before the function body (a concurrent writer slipping in). */
  beforeCall: (() => void) | null;
  /** Makes the call fail with this Postgres-style error (nothing changes). */
  failWith: { code?: string; message: string } | null;
  /** Makes the function's own audit INSERT fail: the whole transaction rolls back. */
  auditFails: boolean;
  /** Replaces the answer entirely (contract-shape tests); nothing changes in the tables. */
  rawAnswer: { data: unknown; error: RpcResult["error"] } | null;
  /**
   * The function's schema verdict (B1). null = schema known; any string = the function answers schema_unknown with that
   * detail and changes nothing (e.g. "manual_metrics_drift", "history_fk_missing").
   */
  schemaUnknown: string | null;
  /** Number of calls whose outcome was 'deleted'. */
  deletedCount: () => number;
  reset: () => void;
}

export function createDeleteDraftRpcModel(getDb: () => FakeDb): DeleteDraftRpcModel {
  let deleted = 0;
  const model: DeleteDraftRpcModel = {
    calls: [],
    beforeCall: null,
    failWith: null,
    auditFails: false,
    rawAnswer: null,
    schemaUnknown: null,
    deletedCount: () => deleted,
    reset: () => {
      model.calls.length = 0;
      model.beforeCall = null;
      model.failWith = null;
      model.auditFails = false;
      model.rawAnswer = null;
      model.schemaUnknown = null;
      deleted = 0;
    },
    rpc: async (fn, args) => {
      model.calls.push({ fn, args: { ...args } });
      if (fn !== RPC_NAME) return { data: null, error: { code: "42883", message: `function public.${fn} does not exist` } };
      model.beforeCall?.();
      if (model.rawAnswer) return model.rawAnswer;
      if (model.failWith) return { data: null, error: model.failWith };
      const db = getDb();
      const T = (n: string): Row[] => (db.tables[n] ??= []);
      const answer = (outcome: string, detail: string | null = null, pending_closed = 0): RpcResult => ({ data: [{ outcome, detail, pending_closed }], error: null });
      const tenantId = args.p_tenant_id;
      const id = args.p_campaign_id;
      if (typeof tenantId !== "string" || typeof id !== "string" || typeof args.p_actor_user_id !== "string") {
        return { data: null, error: { code: "22023", message: "invalid argument" } };
      }
      const actor = T("user_profiles").find((u) => u.id === args.p_actor_user_id);
      // Same rule as the SQL function: the actor must be an Owner of THIS tenant (read from user_profiles), else nothing happens.
      if (T("user_profiles").length > 0 && !(actor && actor.tenant_id === tenantId && actor.role === "owner")) return answer("forbidden");
      const master = T("prompter_master_campaigns").find((r) => r.id === id && r.tenant_id === tenantId);
      if (!master) return answer("not_found");
      if (master.status !== "DRAFT") return answer("not_draft");
      // Same order as the SQL: schema verdict (after the locks), then history. Metrics/conversions/attributions match the master OR
      // one of its channels and are NOT tenant-filtered (the cascade/SET NULL would touch them anyway); approvals are tenant-scoped.
      if (model.schemaUnknown) return answer("schema_unknown", model.schemaUnknown);
      const channelIds = T("prompter_channel_campaigns").filter((r) => r.master_campaign_id === id).map((r) => r.id);
      const linked = (t: string) => T(t).filter((r) => r.master_campaign_id === id || (r.channel_campaign_id != null && channelIds.includes(r.channel_campaign_id)));
      if (T("prompter_channel_campaigns").some((r) => r.master_campaign_id === id && r.external_campaign_id != null)) return answer("has_history", "launched_channel");
      if (linked("prompter_marketing_metrics").length) return answer("has_history", "metrics");
      if (linked("prompter_manual_ad_metrics").length) return answer("has_history", "manual_metrics");
      if (linked("prompter_conversions").length) return answer("has_history", "conversions");
      if (linked("prompter_attributions").length) return answer("has_history", "attributions");
      const approvals = T("prompter_approvals").filter((a) => a.tenant_id === tenantId && a.resource_type === "prompter_master_campaigns" && a.resource_id === id);
      if (approvals.some((a) => a.status === "APPROVED" || a.status === "REJECTED" || a.decided_at != null || a.decided_by != null)) return answer("has_history", "approval_decided");
      if (T("prompter_approvals").some((a) => a.tenant_id === tenantId && a.resource_type === "prompter_channel_campaigns" && channelIds.includes(a.resource_id))) {
        return answer("has_history", "approval_channel");
      }
      const recs = T("prompter_optimization_recommendations").filter((r) => r.master_campaign_id === id);
      if (recs.some((r) => !(Array.isArray(r.recommendations) && r.recommendations.length === 0))) return answer("has_history", "recommendation");
      // Same transaction: the audit row is part of the commit. If it cannot be written, NOTHING changes.
      if (model.auditFails) return { data: null, error: { code: "XX000", message: "audit insert failed inside fn_delete_draft_campaign_atomic; transaction rolled back" } };
      const pending = approvals.filter((a) => a.status === "PENDING");
      for (const a of pending) a.status = "EXPIRED";
      const keep = (t: string) => {
        const rows = T(t);
        for (let i = rows.length - 1; i >= 0; i--) if (rows[i].tenant_id === tenantId && rows[i].master_campaign_id === id) rows.splice(i, 1);
      };
      keep("prompter_channel_campaigns"); // FK ON DELETE CASCADE
      keep("prompter_optimization_recommendations"); // the empty row, deleted explicitly by the function
      const masters = T("prompter_master_campaigns");
      masters.splice(masters.indexOf(master), 1);
      T("prompter_audit_logs").push({
        id: `audit-${T("prompter_audit_logs").length + 1}`,
        tenant_id: tenantId,
        actor_user_id: args.p_actor_user_id,
        action: "campaign.deleted",
        resource_type: "prompter_master_campaigns",
        resource_id: id,
        context: { via: RPC_NAME, pending_closed: pending.length, pending_approval_ids: pending.map((a) => a.id) },
      });
      deleted++;
      return answer("deleted", null, pending.length);
    },
  };
  return model;
}
