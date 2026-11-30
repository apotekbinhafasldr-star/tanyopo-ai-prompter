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
    deletedCount: () => deleted,
    reset: () => {
      model.calls.length = 0;
      model.beforeCall = null;
      model.failWith = null;
      model.auditFails = false;
      model.rawAnswer = null;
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
      const mine = (t: string) => T(t).filter((r) => r.tenant_id === tenantId && r.master_campaign_id === id);
      if (mine("prompter_channel_campaigns").some((r) => r.external_campaign_id != null)) return answer("has_history", "launched_channel");
      if (mine("prompter_marketing_metrics").length) return answer("has_history", "metrics");
      if (mine("prompter_manual_ad_metrics").length) return answer("has_history", "manual_metrics");
      if (mine("prompter_conversions").length) return answer("has_history", "conversions");
      if (mine("prompter_attributions").length) return answer("has_history", "attributions");
      if (mine("prompter_optimization_recommendations").length) return answer("has_history", "recommendation");
      const approvals = T("prompter_approvals").filter((a) => a.tenant_id === tenantId && a.resource_type === "prompter_master_campaigns" && a.resource_id === id);
      if (approvals.some((a) => a.status === "APPROVED" || (a.status === "EXPIRED" && a.decided_at))) return answer("has_history", "approval_decided");
      // Same transaction: the audit row is part of the commit. If it cannot be written, NOTHING changes.
      if (model.auditFails) return { data: null, error: { code: "XX000", message: "audit insert failed inside fn_delete_draft_campaign_atomic; transaction rolled back" } };
      const pending = approvals.filter((a) => a.status === "PENDING");
      for (const a of pending) a.status = "EXPIRED";
      const keep = (t: string) => {
        const rows = T(t);
        for (let i = rows.length - 1; i >= 0; i--) if (rows[i].tenant_id === tenantId && rows[i].master_campaign_id === id) rows.splice(i, 1);
      };
      keep("prompter_channel_campaigns"); // FK ON DELETE CASCADE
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
