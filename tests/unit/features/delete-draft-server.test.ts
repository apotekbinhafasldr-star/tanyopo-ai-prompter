import { beforeEach, describe, expect, it, vi } from "vitest";
import { readFileSync } from "node:fs";
import path from "node:path";
import { createFakeDb, type FakeDb, type Row } from "../helpers/stateful-fake-db";
import { createDeleteDraftRpcModel, RPC_ARGS, RPC_NAME } from "../helpers/fake-delete-draft-rpc";

/**
 * Package B: "Hapus Draft" through the SERVER path: session + Owner + tenant checks in the action, then ONE call to the atomic
 * database function public.fn_delete_draft_campaign_atomic(p_tenant_id, p_campaign_id, p_actor_user_id) through the service-role
 * client. The function is modelled by tests/unit/helpers/fake-delete-draft-rpc.ts (contract model; the SQL itself is proven by the
 * SQL tests in CI).
 *
 * The harness also models the DB-level mitigation (REVOKE DELETE from anon/authenticated): ANY delete issued through the SESSION
 * client fails with 42501, so a green test means the delete really went through the server path. Evidence class: UNIT/MOCK.
 */
const state = vi.hoisted(() => ({ role: "owner" as string, tenantId: "t1", adminAvailable: true }));
vi.mock("@/services/session", () => ({
  requireSessionContext: vi.fn(async () => ({ tenantId: state.tenantId, userId: "u1", role: state.role })),
}));
vi.mock("next/cache", () => ({ revalidatePath: vi.fn() }));
vi.mock("@/lib/crypto/token-cipher", () => ({ decryptToken: vi.fn() }));
vi.mock("@/lib/connectors/get-connector", () => ({ getConnector: vi.fn() }));
vi.mock("@/services/budget-guard", () => ({
  getOrCreateBudgetPolicy: vi.fn(async () => ({})),
  getMonthToDateSpend: vi.fn(async () => 0),
  checkBudgetGuard: vi.fn(() => ({ allowed: true, reason: null })),
}));
vi.mock("@/services/channel-performance", () => ({ getTenantChannelPerformance: vi.fn(async () => []) }));
vi.mock("@/lib/ai/prompts", () => ({ buildSystemPreamble: vi.fn(() => "system"), buildCampaignProposalPrompt: vi.fn(() => "prompt") }));
vi.mock("@/services/ai-jobs", () => ({ runAiJob: vi.fn() }));
vi.mock("@/services/channel-campaigns", async (importOriginal) => {
  const real = await importOriginal<typeof import("@/services/channel-campaigns")>();
  return { ...real, syncChannelCampaigns: vi.fn(async () => undefined) };
});

let db: FakeDb;
const fnRpc = createDeleteDraftRpcModel(() => db);
let hook: ((ctx: { table: string; op: string; db: FakeDb }) => void) | null = null;
/** Every statement the SERVER (admin) client issued: table + op + filters. */
let adminOps: { table: string; op: string }[] = [];
let sessionDeleteAttempts: string[] = [];
let sessionRpcCalls: string[] = [];

/** A chain that answers every method and resolves to the 42501 the REVOKE produces. */
function deniedDelete(table: string) {
  const result = { data: null, error: { code: "42501", message: `permission denied for table ${table}` } };
  const chain: Record<string, unknown> = {};
  const self = () => chain;
  for (const m of ["eq", "is", "in", "not", "select", "limit", "single", "maybeSingle", "order"]) chain[m] = self;
  chain.then = (resolve: (v: unknown) => unknown, reject?: (e: unknown) => unknown) => Promise.resolve(result).then(resolve, reject);
  return chain;
}

const adminFactory = vi.hoisted(() => ({ calls: 0 }));
vi.mock("@/lib/supabase/admin", () => ({
  createAdminClient: vi.fn(() => {
    adminFactory.calls++;
    if (!state.adminAvailable) return null;
    return {
      from: (t: string) => {
        const b = db.from(t) as Record<string, (...a: unknown[]) => unknown>;
        return new Proxy(b, {
          get(target, prop: string) {
            if (prop === "delete" || prop === "update" || prop === "insert" || prop === "upsert") {
              return (...a: unknown[]) => {
                adminOps.push({ table: t, op: prop });
                return target[prop](...a);
              };
            }
            return target[prop];
          },
        });
      },
      rpc: (fn: string, args: Record<string, unknown>) => {
        adminOps.push({ table: `rpc:${fn}`, op: "rpc" });
        return fnRpc.rpc(fn, args);
      },
    };
  }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: vi.fn(async () => ({
    rpc: async (fn: string) => {
      sessionRpcCalls.push(fn);
      return { data: null, error: { code: "42501", message: "permission denied for function" } };
    },
    from: (t: string) => {
      const b = db.from(t) as Record<string, (...a: unknown[]) => unknown>;
      return new Proxy(b, {
        get(target, prop: string) {
          if (prop === "delete") {
            return () => {
              sessionDeleteAttempts.push(t);
              return deniedDelete(t);
            };
          }
          return target[prop];
        },
      });
    },
  })),
}));

import { deleteCampaignAction } from "@/features/campaigns/actions";
import { getDraftCampaignDeleter } from "@/lib/campaigns/delete-draft-server";
import { createAdminClient } from "@/lib/supabase/admin";
import { CAMPAIGN_DELETE_SCHEMA_UNKNOWN_MESSAGE } from "@/lib/campaigns/campaign-roles";

const M = "m1";
const root = path.resolve(__dirname, "../../..");
const read = (f: string) => readFileSync(path.join(root, f), "utf-8");

function seed(over: { master?: Row; channels?: Row[]; approvals?: Row[]; extra?: Record<string, Row[]> } = {}): Record<string, Row[]> {
  return {
    prompter_master_campaigns: [
      { id: M, tenant_id: "t1", status: "DRAFT", product_id: "p1", name: "Kampanye", channels: ["FACEBOOK"], daily_budget: 100000, total_budget: null, currency: "IDR", ...over.master },
      { id: "m-other", tenant_id: "t1", status: "DRAFT", product_id: "p1", name: "Lain" },
      { id: "m-t2", tenant_id: "t2", status: "DRAFT", product_id: "p9", name: "Tenant lain" },
    ],
    prompter_channel_campaigns: over.channels ?? [
      { id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "DRAFT", external_campaign_id: null },
    ],
    prompter_approvals: over.approvals ?? [],
    prompter_audit_logs: [],
    prompter_marketing_metrics: [],
    prompter_manual_ad_metrics: [],
    prompter_conversions: [],
    prompter_attributions: [],
    prompter_optimization_recommendations: [],
    ...over.extra,
  };
}
function make(s: Record<string, Row[]>, opts: Parameters<typeof createFakeDb>[1] = {}) {
  db = createFakeDb(s, { beforeExec: (ctx) => hook?.(ctx), ...opts });
}
const masters = () => db.tables.prompter_master_campaigns.map((r) => r.id);
const writes = () => db.log.filter((l) => l.op !== "select");
const audits = () => db.tables.prompter_audit_logs.map((a) => a.action);

beforeEach(() => {
  state.role = "owner";
  state.tenantId = "t1";
  state.adminAvailable = true;
  hook = null;
  adminOps = [];
  sessionDeleteAttempts = [];
  sessionRpcCalls = [];
  fnRpc.reset();
  adminFactory.calls = 0;
  vi.mocked(createAdminClient).mockClear();
});

describe("harness control: the model of the REVOKE is real", () => {
  it("a delete through the SESSION client is refused 42501, so success below can only come from the server function", async () => {
    make(seed());
    const { createClient } = await import("@/lib/supabase/server");
    const s = await createClient();
    const r = await (s.from("prompter_master_campaigns").delete() as unknown as Promise<{ error: { code: string } }>);
    expect(r.error.code).toBe("42501");
    expect(masters()).toContain(M);
  });
});

const APPR = (id: string, status: string, extra: Row = {}) => ({
  id, tenant_id: "t1", approval_type: "CAMPAIGN_LAUNCH", resource_type: "prompter_master_campaigns", resource_id: M, status, ...extra,
});

describe("Owner deletes a DRAFT: ONE atomic function call through the server path, honest audit", () => {
  it("deletes exactly that campaign; the session client never deletes or calls the function; the admin client makes ONE rpc call and no table write", async () => {
    make(seed());
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(masters()).toEqual(["m-other", "m-t2"]);
    expect(sessionDeleteAttempts).toEqual([]);
    expect(sessionRpcCalls).toEqual([]);
    expect(adminOps).toEqual([{ table: `rpc:${RPC_NAME}`, op: "rpc" }]);
    expect(fnRpc.calls).toHaveLength(1);
    expect(db.log.filter((l) => l.op === "delete")).toHaveLength(0);
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.deleted"]);
    expect(db.tables.prompter_audit_logs[0]).toMatchObject({ tenant_id: "t1", actor_user_id: "u1", resource_id: M, context: { via: "server_admin_rpc" } });
  });

  it("the RPC receives exactly the contract arguments, with tenant and actor taken from the SESSION", async () => {
    make(seed());
    await deleteCampaignAction(M);
    expect(fnRpc.calls[0].fn).toBe("fn_delete_draft_campaign_atomic");
    expect(Object.keys(fnRpc.calls[0].args)).toEqual([...RPC_ARGS]);
    expect(fnRpc.calls[0].args).toEqual({ p_tenant_id: "t1", p_campaign_id: M, p_actor_user_id: "u1" });
  });

  it("tenant and actor are never taken from the input: an Owner of t2 with t1's id never reaches the function", async () => {
    make(seed());
    state.tenantId = "t2";
    expect((await deleteCampaignAction(M)).error).toBe("Campaign tidak ditemukan.");
    expect(fnRpc.calls).toEqual([]);
    expect(masters()).toContain(M);
  });

  it("the audit intent row is written BEFORE the function is called", async () => {
    make(seed());
    fnRpc.beforeCall = () => expect(audits()).toEqual(["campaign.delete_requested"]);
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(fnRpc.calls).toHaveLength(1);
  });

  it("PENDING approvals are closed by the function in the SAME transaction; the action issues no approval update and no success audit of its own", async () => {
    make(seed({ approvals: [APPR("a1", "PENDING")] }));
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
    expect(writes().map((l) => `${l.table}:${l.op}`)).toEqual(["prompter_audit_logs:insert"]);
    expect(db.tables.prompter_audit_logs[1]).toMatchObject({ action: "campaign.deleted", context: { pending_closed: 1, pending_approval_ids: ["a1"] } });
  });
});

describe("authorization comes first: the service-role client is not even created", () => {
  it.each(["marketing", "apoteker", "kasir", "admin_gudang", "hr", "viewer", "finance", ""])("role %j: refused, no read, no write, no admin client, no RPC", async (role) => {
    make(seed());
    state.role = role;
    const r = await deleteCampaignAction(M);
    expect(r.error).toBe("Hanya Owner yang dapat menghapus draft campaign.");
    expect(db.log).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
    expect(fnRpc.calls).toEqual([]);
    expect(masters()).toContain(M);
  });

  it("another tenant's campaign: not found, nothing written, no admin client", async () => {
    make(seed());
    const r = await deleteCampaignAction("m-t2");
    expect(r.error).toBe("Campaign tidak ditemukan.");
    expect(writes()).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
    expect(masters()).toContain("m-t2");
  });

  it("an unknown id and an empty id are 'not found' with no write and no admin client", async () => {
    for (const id of ["tidak-ada", ""]) {
      make(seed());
      expect((await deleteCampaignAction(id)).error, id).toBe("Campaign tidak ditemukan.");
      expect(writes()).toEqual([]);
    }
    expect(createAdminClient).not.toHaveBeenCalled();
  });

  it("a non-string id is refused without any database access", async () => {
    make(seed());
    expect((await deleteCampaignAction(undefined as unknown as string)).error).toBe("Campaign tidak ditemukan.");
    expect((await deleteCampaignAction({ $ne: null } as unknown as string)).error).toBe("Campaign tidak ditemukan.");
    expect(db.log).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
  });
});

describe("what must never be deleted (early UX refusal, before the admin client exists)", () => {
  it.each(["AWAITING_APPROVAL", "SCHEDULED", "ACTIVE", "PAUSED", "COMPLETED", "FAILED"])("status %s is refused with a clear message", async (status) => {
    make(seed({ master: { status } }));
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Hanya campaign berstatus Draft/);
    expect(writes()).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
    expect(masters()).toContain(M);
  });

  const HISTORY_CASES: [string, Parameters<typeof seed>[0], string][] = [
    ["a channel with an external_campaign_id (launched)", { channels: [{ id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "DRAFT", external_campaign_id: "ext-1" }] }, "launched_channel"],
    ["platform metrics (spend)", { extra: { prompter_marketing_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }, "metrics"],
    ["manual spend metrics", { extra: { prompter_manual_ad_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }, "manual_metrics"],
    ["conversions (revenue)", { extra: { prompter_conversions: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }, "conversions"],
    ["attributions", { extra: { prompter_attributions: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }, "attributions"],
    ["an APPROVED approval", { approvals: [APPR("a1", "APPROVED")] }, "approval_decided"],
    ["an approval that was approved and later expired", { approvals: [APPR("a1", "EXPIRED", { decided_at: "2026-10-02T00:00:00Z" })] }, "approval_decided"],
    ["a REJECTED approval (a decision is history too)", { approvals: [APPR("a1", "REJECTED", { decided_at: "2026-10-02T00:00:00Z" })] }, "approval_decided"],
    ["a REJECTED legacy approval without decided_at", { approvals: [APPR("a1", "REJECTED")] }, "approval_decided"],
    ["an approval on one of its channels (autopilot)", { approvals: [{ id: "a9", tenant_id: "t1", approval_type: "AUTOPILOT_ACTION", resource_type: "prompter_channel_campaigns", resource_id: "c1", status: "PENDING" }] }, "approval_channel"],
    ["a non-empty optimization recommendation", { extra: { prompter_optimization_recommendations: [{ id: "r1", tenant_id: "t1", master_campaign_id: M, recommendations: [{ action: "x" }] }] } }, "recommendation"],
  ];
  it.each(HISTORY_CASES)("%s: refused as business/financial history, nothing written, no admin client", async (_n, over) => {
    make(seed(over));
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/riwayat bisnis/);
    expect(writes()).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
    expect(masters()).toContain(M);
  });

  it.each(HISTORY_CASES)("the function ITSELF refuses %s even if the UX pre-check were skipped (atomic decision): nothing deleted", async (_n, over, detail) => {
    make(seed());
    // history appears after the pre-check and before the function runs
    fnRpc.beforeCall = () => {
      const o = seed(over);
      for (const t of ["prompter_channel_campaigns", "prompter_approvals", "prompter_marketing_metrics", "prompter_manual_ad_metrics", "prompter_conversions", "prompter_attributions", "prompter_optimization_recommendations"]) {
        db.tables[t] = o[t].map((r) => ({ ...r }));
      }
    };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/riwayat bisnis/);
    expect(masters()).toContain(M);
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: `has_history:${detail}` });
    expect(fnRpc.deletedCount()).toBe(0);
  });

  it.each([
    ["a REJECTED approval", { approvals: [APPR("a1", "REJECTED", { decided_at: "2026-10-02T00:00:00Z" })] }, /disetujui atau ditolak/],
    ["a non-empty recommendation", { extra: { prompter_optimization_recommendations: [{ id: "r1", tenant_id: "t1", master_campaign_id: M, recommendations: [{ action: "x" }] }] } }, /rekomendasi optimasi AI/],
    ["a launched channel", { channels: [{ id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "DRAFT", external_campaign_id: "ext-1" }] }, /pernah diluncurkan/],
  ] as [string, Parameters<typeof seed>[0], RegExp][])("%s: the message names the specific reason and says nothing was deleted (pre-check and function agree)", async (_n, over, re) => {
    make(seed(over));
    const early = await deleteCampaignAction(M);
    expect(early.error).toMatch(re);
    expect(early.error).toMatch(/Tidak ada yang dihapus/);
    make(seed());
    fnRpc.beforeCall = () => {
      const o = seed(over);
      for (const t of ["prompter_channel_campaigns", "prompter_approvals", "prompter_optimization_recommendations"]) db.tables[t] = o[t].map((r) => ({ ...r }));
    };
    const late = await deleteCampaignAction(M);
    expect(late.error).toBe(early.error);
    expect(masters()).toContain(M);
  });

  it("an empty recommendation row and a submission cancelled before any decision are NOT history: the draft is deleted", async () => {
    make(seed({
      approvals: [APPR("a1", "EXPIRED")],
      extra: { prompter_optimization_recommendations: [{ id: "r1", tenant_id: "t1", master_campaign_id: M, recommendations: [] }] },
    }));
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(masters()).not.toContain(M);
    expect(db.tables.prompter_optimization_recommendations).toHaveLength(0);
  });

  it("another campaign's history does not block this delete", async () => {
    make(seed({ extra: { prompter_conversions: [{ id: "y", tenant_id: "t1", master_campaign_id: "m-other" }] } }));
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(masters()).not.toContain(M);
  });

  it("a row of ANOTHER tenant that references this campaign is invisible to the pre-check but refused by the function (the delete would cascade into another tenant's data): fail closed", async () => {
    make(seed({ extra: { prompter_conversions: [{ id: "x", tenant_id: "t2", master_campaign_id: M }] } }));
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/riwayat bisnis/);
    expect(fnRpc.calls).toHaveLength(1);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "has_history:conversions" });
  });

  it("an unreadable history/finance pre-check refuses the delete (fail closed), for every table", async () => {
    for (const table of ["prompter_conversions", "prompter_attributions", "prompter_marketing_metrics", "prompter_manual_ad_metrics", "prompter_channel_campaigns", "prompter_approvals", "prompter_optimization_recommendations"]) {
      make(seed(), { failWhen: (c) => (c.table === table && c.op === "select" ? "boom" : null) });
      const r = await deleteCampaignAction(M);
      expect(r.error, table).toMatch(/tidak dapat diperiksa/);
      expect(masters(), table).toContain(M);
      expect(writes(), table).toEqual([]);
      expect(createAdminClient).not.toHaveBeenCalled();
    }
  });
});

describe("concurrency: the function decides atomically", () => {
  it("a submit that lands between the read and the function: not_draft, reported, audited delete_failed, campaign and approval untouched", async () => {
    make(seed({ approvals: [APPR("a1", "PENDING")] }));
    fnRpc.beforeCall = () => {
      db.tables.prompter_master_campaigns[0].status = "AWAITING_APPROVAL";
    };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/baru saja berubah status/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_master_campaigns[0].status).toBe("AWAITING_APPROVAL");
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "not_draft" });
  });

  it("two deletes at the same time: exactly one succeeds, the other is told the truth", async () => {
    make(seed());
    const [a, b] = await Promise.all([deleteCampaignAction(M), deleteCampaignAction(M)]);
    const ok = [a, b].filter((r) => r.error === null);
    const bad = [a, b].filter((r) => r.error !== null);
    expect(ok).toHaveLength(1);
    expect(bad).toHaveLength(1);
    expect(bad[0].error).toMatch(/tidak ditemukan|sudah dihapus|baru saja berubah/);
    expect(masters()).not.toContain(M);
    expect(fnRpc.deletedCount()).toBe(1);
    expect(db.tables.prompter_audit_logs.filter((x) => x.action === "campaign.deleted")).toHaveLength(1);
  });

  it("'busy' (lock or deadlock inside the function): nothing deleted, safe to retry, honest message, audited", async () => {
    make(seed({ approvals: [APPR("a1", "PENDING")] }));
    fnRpc.rawAnswer = { data: [{ outcome: "busy", detail: null, pending_closed: 0 }], error: null };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/sedang sibuk/);
    expect(r.error).toMatch(/Tidak ada yang dihapus/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "busy" });
  });
});

describe("the function re-checks the actor against the database (defence in depth)", () => {
  it("an actor that is not an Owner of the tenant in user_profiles gets 'forbidden': nothing deleted, honest message, audited", async () => {
    make(seed({ extra: { user_profiles: [{ id: "u1", tenant_id: "t1", role: "marketing" }] } }));
    const r = await deleteCampaignAction(M);
    expect(r.error).toBe("Hanya Owner yang dapat menghapus draft campaign.");
    expect(masters()).toContain(M);
    expect(fnRpc.deletedCount()).toBe(0);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "forbidden" });
  });

  it("an Owner of this tenant in user_profiles is allowed", async () => {
    make(seed({ extra: { user_profiles: [{ id: "u1", tenant_id: "t1", role: "owner" }] } }));
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(masters()).not.toContain(M);
  });

  it("an Owner of ANOTHER tenant is 'forbidden' for this tenant's campaign", async () => {
    make(seed({ extra: { user_profiles: [{ id: "u1", tenant_id: "t2", role: "owner" }] } }));
    expect((await deleteCampaignAction(M)).error).toBe("Hanya Owner yang dapat menghapus draft campaign.");
    expect(masters()).toContain(M);
  });
});

describe("B1: schema the function cannot vouch for (fail closed, honest, audited)", () => {
  it.each(["manual_metrics_drift", "manual_metrics_ledger_conflict", "manual_metrics_fk_missing", "history_table_missing", "history_fk_missing", "ledger_unreadable", "schema_error"])(
    "schema_unknown/%s: nothing deleted, one honest message without internal names, detail only in the audit",
    async (detail) => {
      make(seed({ approvals: [APPR("a1", "PENDING")] }));
      fnRpc.schemaUnknown = detail;
      const r = await deleteCampaignAction(M);
      expect(r.error).toBe(CAMPAIGN_DELETE_SCHEMA_UNKNOWN_MESSAGE);
      expect(r.error).not.toMatch(/manual_|ledger|_fk|schema_|drift|prompter_/);
      expect(masters()).toContain(M);
      expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
      expect(audits()).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
      expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: `schema_unknown:${detail}` });
      expect(fnRpc.deletedCount()).toBe(0);
    },
  );

  const missingManual = (c: { table: string; op: string }) =>
    c.table === "prompter_manual_ad_metrics" && c.op === "select" ? 'relation "public.prompter_manual_ad_metrics" does not exist' : null;

  it("manual-metrics table missing (production today): the pre-check does NOT refuse on its own; the function decides and, when it proves the migration is not installed, the draft is deleted", async () => {
    make(seed(), { failWhen: missingManual });
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(fnRpc.calls).toHaveLength(1);
    expect(masters()).not.toContain(M);
    expect(db.tables.prompter_audit_logs[0].context).toMatchObject({ manual_precheck: "unavailable" });
  });

  it("manual-metrics table missing AND the function cannot prove why (drift): refused, schema_unknown audited, nothing deleted", async () => {
    make(seed(), { failWhen: missingManual });
    fnRpc.schemaUnknown = "manual_metrics_drift";
    const r = await deleteCampaignAction(M);
    expect(r.error).toBe(CAMPAIGN_DELETE_SCHEMA_UNKNOWN_MESSAGE);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "schema_unknown:manual_metrics_drift" });
  });

  it("a manual-metrics read that fails for another reason is still 'unreadable' (refused before the function)", async () => {
    make(seed(), { failWhen: (c) => (c.table === "prompter_manual_ad_metrics" && c.op === "select" ? "boom" : null) });
    expect((await deleteCampaignAction(M)).error).toMatch(/tidak dapat diperiksa/);
    expect(fnRpc.calls).toEqual([]);
  });
});

describe("database failures are honest", () => {
  it("a function error: generic message, delete_failed audited, nothing deleted, PENDING approval stays", async () => {
    make(seed({ approvals: [APPR("a1", "PENDING")] }));
    fnRpc.failWith = { code: "40P01", message: "deadlock detected" };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Gagal menghapus campaign/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "delete_error" });
  });

  it("the function refused by the database (42501): 'temporarily unavailable', never a generic error, nothing deleted", async () => {
    make(seed());
    fnRpc.failWith = { code: "42501", message: "permission denied for function fn_delete_draft_campaign_atomic" };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Penghapusan campaign sementara tidak tersedia/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "delete_unavailable_permission_denied" });
  });

  it("the function is not installed (migration not applied): honest message, nothing deleted, NO fallback to a direct delete", async () => {
    make(seed());
    fnRpc.failWith = { code: "PGRST202", message: "Could not find the function public.fn_delete_draft_campaign_atomic(p_actor_user_id, p_campaign_id, p_tenant_id) in the schema cache" };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/belum terpasang/);
    expect(masters()).toContain(M);
    expect(adminOps).toEqual([{ table: `rpc:${RPC_NAME}`, op: "rpc" }]);
    expect(sessionDeleteAttempts).toEqual([]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "rpc_missing" });
  });

  it("the function's own 'campaign.deleted' audit insert fails: the transaction rolls back, nothing deleted or closed, the user is told it failed (no false success)", async () => {
    make(seed({ approvals: [APPR("a1", "PENDING")] }));
    fnRpc.auditFails = true;
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Gagal menghapus campaign/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_channel_campaigns).toHaveLength(1);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(audits()).not.toContain("campaign.deleted");
    expect(fnRpc.deletedCount()).toBe(0);
  });

  it("if the audit intent row cannot be written the function is never called", async () => {
    make(seed(), { failWhen: (c) => (c.table === "prompter_audit_logs" && c.op === "insert" ? "rls" : null) });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/audit penghapusan tidak dapat ditulis/);
    expect(masters()).toContain(M);
    expect(fnRpc.calls).toEqual([]);
  });

  it("if even the delete_failed audit cannot be written the answer says so", async () => {
    fnRpc.failWith = { code: "XX000", message: "boom" };
    let n = 0;
    make(seed(), { failWhen: (c) => (c.table === "prompter_audit_logs" && c.op === "insert" ? (++n >= 2 ? "rls" : null) : null) });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/audit kegagalan juga tidak dapat ditulis/);
    expect(masters()).toContain(M);
  });
});

describe("service role not configured: fail closed, no fallback, nothing written", () => {
  it("refuses with a clear message BEFORE the audit intent row; the session client does not try to delete or call the function", async () => {
    make(seed());
    state.adminAvailable = false;
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/belum dikonfigurasi di server/);
    expect(masters()).toContain(M);
    expect(writes()).toEqual([]);
    expect(sessionDeleteAttempts).toEqual([]);
    expect(sessionRpcCalls).toEqual([]);
    expect(fnRpc.calls).toEqual([]);
  });
});

describe("RPC contract: how the deleter reads the function's answer", () => {
  const args = { tenantId: "t1", campaignId: M, actorUserId: "u1" };
  const answer = (data: unknown, error: { code?: string; message: string } | null = null) => {
    make(seed());
    fnRpc.rawAnswer = { data, error };
    return getDraftCampaignDeleter()!(args);
  };

  it("success ONLY for a single row with outcome 'deleted' (pending_closed carried through)", async () => {
    expect(await answer([{ outcome: "deleted", detail: null, pending_closed: 2 }])).toEqual({ kind: "deleted", pendingClosed: 2 });
    expect(await answer({ outcome: "deleted", detail: null, pending_closed: 0 })).toEqual({ kind: "deleted", pendingClosed: 0 });
  });

  it.each([
    ["not_found", { kind: "not_found" }],
    ["not_draft", { kind: "not_draft" }],
    ["busy", { kind: "busy" }],
    ["forbidden", { kind: "forbidden" }],
  ])("outcome %s maps to its own kind", async (outcome, expected) => {
    expect(await answer([{ outcome, detail: null, pending_closed: 0 }])).toEqual(expected);
  });

  it.each(["launched_channel", "metrics", "manual_metrics", "conversions", "attributions", "approval_decided", "approval_channel", "recommendation"])("has_history detail %s is carried through", async (detail) => {
    expect(await answer([{ outcome: "has_history", detail, pending_closed: 0 }])).toEqual({ kind: "has_history", detail });
  });

  it.each(["history_table_missing", "history_fk_missing", "manual_metrics_fk_missing", "manual_metrics_drift", "manual_metrics_ledger_conflict", "ledger_unreadable", "schema_error"])(
    "schema_unknown detail %s is carried through (never a success)",
    async (detail) => {
      expect(await answer([{ outcome: "schema_unknown", detail, pending_closed: 0 }])).toEqual({ kind: "schema_unknown", detail });
    },
  );

  it("an unknown schema_unknown detail keeps the kind without a detail", async () => {
    expect(await answer([{ outcome: "schema_unknown", detail: "x", pending_closed: 0 }])).toEqual({ kind: "schema_unknown", detail: null });
  });

  it("an unknown has_history detail is reported without a detail, still never a success", async () => {
    expect(await answer([{ outcome: "has_history", detail: "something_new", pending_closed: 0 }])).toEqual({ kind: "has_history", detail: null });
  });

  it.each([
    ["null data", null],
    ["empty array", []],
    ["two rows", [{ outcome: "deleted", detail: null, pending_closed: 0 }, { outcome: "deleted", detail: null, pending_closed: 0 }]],
    ["unknown outcome", [{ outcome: "ok", detail: null, pending_closed: 0 }]],
    ["missing outcome", [{ detail: null, pending_closed: 0 }]],
    ["boolean true (a different function shape)", true],
    ["a string", "deleted"],
    ["outcome is not a string", [{ outcome: true }]],
  ])("%s is an error, never a success", async (_n, data) => {
    expect((await answer(data)).kind).toBe("error");
  });

  it("a non-numeric or negative pending_closed on 'deleted' does not break the success but is reported as 0", async () => {
    expect(await answer([{ outcome: "deleted", detail: null, pending_closed: "2" }])).toEqual({ kind: "deleted", pendingClosed: 0 });
    expect(await answer([{ outcome: "deleted", detail: null, pending_closed: -1 }])).toEqual({ kind: "deleted", pendingClosed: 0 });
  });

  it("any Postgres error means NOT deleted, even if the data looks like success", async () => {
    expect((await answer([{ outcome: "deleted", detail: null, pending_closed: 1 }], { code: "XX000", message: "x" })).kind).toBe("error");
    expect((await answer(null, { code: "42501", message: "permission denied" })).kind).toBe("permission_denied");
    expect((await answer(null, { code: "42883", message: "function does not exist" })).kind).toBe("rpc_missing");
    expect((await answer(null, { code: "PGRST202", message: "Could not find the function" })).kind).toBe("rpc_missing");
  });

  it("a thrown exception inside the call is an error outcome, not a crash and not a success", async () => {
    make(seed());
    const d = getDraftCampaignDeleter()!;
    fnRpc.beforeCall = () => {
      throw new Error("network");
    };
    expect((await d(args)).kind).toBe("error");
  });

  it("refuses an empty tenant, campaign or actor id before any call (a missing value must never reach the database)", async () => {
    make(seed());
    const d = getDraftCampaignDeleter()!;
    expect((await d({ ...args, tenantId: "" })).kind).toBe("invalid");
    expect((await d({ ...args, campaignId: "" })).kind).toBe("invalid");
    expect((await d({ ...args, actorUserId: "" })).kind).toBe("invalid");
    expect((await d({ ...args, tenantId: undefined as unknown as string })).kind).toBe("invalid");
    expect(fnRpc.calls).toEqual([]);
  });

  it("returns null (not a fallback client) when the key is not configured", () => {
    state.adminAvailable = false;
    expect(getDraftCampaignDeleter()).toBeNull();
  });

  it("the model itself honours the contract: wrong tenant, non-DRAFT and unknown id are refused without a change", async () => {
    make(seed({ master: { status: "AWAITING_APPROVAL" } }));
    const d = getDraftCampaignDeleter()!;
    expect((await d(args)).kind).toBe("not_draft");
    expect((await d({ ...args, tenantId: "t2", campaignId: "m-other" })).kind).toBe("not_found");
    expect((await d({ ...args, campaignId: "nope" })).kind).toBe("not_found");
    expect((await d({ ...args, campaignId: "m-other" })).kind).toBe("deleted");
    expect(masters()).toEqual([M, "m-t2"]);
  });
});

describe("static properties (CODE)", () => {
  const actions = read("features/campaigns/actions.ts");
  const server = read("lib/campaigns/delete-draft-server.ts");
  const code = (s: string) => s.split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n");
  const flat = (s: string) => code(s).replace(/\s+/g, " ");

  it("the action never deletes the master campaign through the session client and never imports the service-role client itself", () => {
    expect(code(actions)).not.toMatch(/createAdminClient|supabase\/admin/);
    expect(flat(actions)).not.toMatch(/from\(\s*"prompter_master_campaigns"\s*\)\s*\.delete\(/);
    expect(flat(actions)).not.toMatch(/\.rpc\(\s*"fn_delete_draft_campaign_atomic"/);
    expect(actions).toContain("getDraftCampaignDeleter");
  });

  it("the Owner check precedes the service-role door in the action source, and tenant/actor come from the session", () => {
    const body = actions.slice(actions.indexOf("export async function deleteCampaignAction"));
    expect(body.indexOf("canDeleteCampaign(session.role)")).toBeGreaterThan(-1);
    expect(body.indexOf("canDeleteCampaign(session.role)")).toBeLessThan(body.indexOf("getDraftCampaignDeleter()"));
    expect(body.indexOf('.eq("tenant_id", session.tenantId)')).toBeLessThan(body.indexOf("getDraftCampaignDeleter()"));
    expect(body.indexOf("getDraftCampaignDeleter()")).toBeLessThan(body.indexOf("deleteDraft({"));
    expect(flat(body)).toContain("deleteDraft({ tenantId: session.tenantId, campaignId, actorUserId: session.userId })");
  });

  it("the server module is server-only, makes ONE rpc call with the contract argument names, has no table access, no fallback and no ad API, finance, ledger, invoice or payment reference", () => {
    expect(server).toMatch(/^import "server-only";/);
    const c = flat(server);
    expect(c).not.toMatch(/\.from\(/);
    expect([...c.matchAll(/\.rpc\(/g)]).toHaveLength(1);
    expect(c).toContain('DELETE_DRAFT_RPC = "fn_delete_draft_campaign_atomic"');
    expect(c).toContain("p_tenant_id: tenantId, p_campaign_id: campaignId, p_actor_user_id: actorUserId");
    expect(c).not.toMatch(/\.(delete|update|insert|upsert)\(/);
    // "ledger" may only appear as the two schema_unknown reason codes (the read-only migration ledger inside the SQL function)
    expect(c.replace(/manual_metrics_ledger_conflict|ledger_unreadable/g, "")).not.toMatch(/fetch\(|connector|graph\.facebook|finance|ledger|invoice|payment|billing|subscription/i);
    expect(c).not.toMatch(/createClient|supabase\/server/);
  });

  it("DELETE is not re-opened for anon/authenticated by this code or its tests' helper", () => {
    expect(server + actions).not.toMatch(/\bgrant\b.*\bdelete\b/i);
  });

  it("the Hapus Draft button calls the server action (and shows its real result); the page renders it for the Owner only", () => {
    const btn = read("features/campaigns/delete-campaign-button.tsx");
    expect(btn).toContain("deleteCampaignAction(campaignId)");
    expect(btn).toContain("result.error");
    expect(read("app/(app)/campaigns/[id]/page.tsx")).toContain("canDeleteCampaign(session.role) ? <DeleteCampaignButton");
  });
});
