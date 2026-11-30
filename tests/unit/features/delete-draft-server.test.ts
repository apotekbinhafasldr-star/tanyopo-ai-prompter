import { beforeEach, describe, expect, it, vi } from "vitest";
import { readFileSync } from "node:fs";
import path from "node:path";
import { createFakeDb, type FakeDb, type Row } from "../helpers/stateful-fake-db";

/**
 * Package B: "Hapus Draft" through the SERVER path (service role, after session + Owner + tenant + DRAFT + history checks).
 *
 * The harness models the DB-level mitigation (REVOKE DELETE from anon/authenticated): ANY delete issued through the SESSION
 * client fails with 42501, so a green test means the delete really went through the server path. The admin client shares the
 * same stateful database but is a separate object whose calls are tracked. Evidence class: UNIT/MOCK (no real database).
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
let hook: ((ctx: { table: string; op: string; db: FakeDb }) => void) | null = null;
/** Every statement the SERVER (admin) client issued: table + op + filters. */
let adminOps: { table: string; op: string }[] = [];
let sessionDeleteAttempts: string[] = [];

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
    };
  }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: vi.fn(async () => ({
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
  adminFactory.calls = 0;
  vi.mocked(createAdminClient).mockClear();
});

describe("harness control: the model of the REVOKE is real", () => {
  it("a delete through the SESSION client is refused 42501, so success below can only come from the server path", async () => {
    make(seed());
    const { createClient } = await import("@/lib/supabase/server");
    const s = await createClient();
    const r = await (s.from("prompter_master_campaigns").delete() as unknown as Promise<{ error: { code: string } }>);
    expect(r.error.code).toBe("42501");
    expect(masters()).toContain(M);
  });
});

describe("Owner deletes a DRAFT: server path, one conditional statement, honest audit", () => {
  it("deletes exactly that campaign; the session client never deletes; the admin client issues ONE delete on the master table only", async () => {
    make(seed());
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(masters()).toEqual(["m-other", "m-t2"]);
    expect(sessionDeleteAttempts).toEqual([]);
    expect(adminOps).toEqual([{ table: "prompter_master_campaigns", op: "delete" }]);
    const del = db.log.filter((l) => l.op === "delete");
    expect(del).toHaveLength(1);
    // the single DELETE is scoped by id + tenant (from the session) + DRAFT
    expect(del[0].filters).toEqual([["id", M], ["tenant_id", "t1"], ["status", "DRAFT"]]);
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.deleted"]);
    expect(db.tables.prompter_audit_logs[0]).toMatchObject({ tenant_id: "t1", actor_user_id: "u1", resource_id: M, context: { via: "server_admin" } });
  });

  it("the audit intent row is written BEFORE the delete", async () => {
    make(seed());
    await deleteCampaignAction(M);
    const order = writes().map((l) => `${l.table}:${l.op}`);
    expect(order.indexOf("prompter_audit_logs:insert")).toBeLessThan(order.indexOf("prompter_master_campaigns:delete"));
  });

  it("PENDING approvals are closed only AFTER the confirmed delete", async () => {
    make(seed({ approvals: [{ id: "a1", tenant_id: "t1", resource_type: "prompter_master_campaigns", resource_id: M, status: "PENDING" }] }));
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
    const order = writes().map((l) => `${l.table}:${l.op}`);
    expect(order.indexOf("prompter_master_campaigns:delete")).toBeLessThan(order.indexOf("prompter_approvals:update"));
  });
});

describe("authorization comes first: the service-role client is not even created", () => {
  it.each(["marketing", "apoteker", "kasir", "admin_gudang", "hr", "viewer", "finance", ""])("role %j: refused, no read, no write, no admin client", async (role) => {
    make(seed());
    state.role = role;
    const r = await deleteCampaignAction(M);
    expect(r.error).toBe("Hanya Owner yang dapat menghapus draft campaign.");
    expect(db.log).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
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

  it("tenant is taken from the session: an Owner of t2 cannot delete t1's campaign even with its id", async () => {
    make(seed());
    state.tenantId = "t2";
    const r = await deleteCampaignAction(M);
    expect(r.error).toBe("Campaign tidak ditemukan.");
    expect(masters()).toContain(M);
    expect(adminOps).toEqual([]);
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

describe("what must never be deleted (refused BEFORE the admin client exists)", () => {
  it.each(["AWAITING_APPROVAL", "SCHEDULED", "ACTIVE", "PAUSED", "COMPLETED", "FAILED"])("status %s is refused with a clear message", async (status) => {
    make(seed({ master: { status } }));
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Hanya campaign berstatus Draft/);
    expect(writes()).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
    expect(masters()).toContain(M);
  });

  const APPR = (id: string, status: string, extra: Row = {}) => ({
    id, tenant_id: "t1", approval_type: "CAMPAIGN_LAUNCH", resource_type: "prompter_master_campaigns", resource_id: M, status, ...extra,
  });
  it.each([
    ["a channel with an external_campaign_id (launched)", { channels: [{ id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "DRAFT", external_campaign_id: "ext-1" }] }],
    ["platform metrics (spend)", { extra: { prompter_marketing_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["manual spend metrics", { extra: { prompter_manual_ad_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["conversions (revenue)", { extra: { prompter_conversions: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["attributions", { extra: { prompter_attributions: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["an APPROVED approval", { approvals: [APPR("a1", "APPROVED")] }],
    ["an approval that was approved and later expired", { approvals: [APPR("a1", "EXPIRED", { decided_at: "2026-10-02T00:00:00Z" })] }],
  ] as [string, Parameters<typeof seed>[0]][])("%s: refused as business/financial history, nothing written, no admin client", async (_n, over) => {
    make(seed(over));
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/riwayat bisnis/);
    expect(writes()).toEqual([]);
    expect(createAdminClient).not.toHaveBeenCalled();
    expect(masters()).toContain(M);
  });

  it("another campaign's or another tenant's history does not block this delete", async () => {
    make(seed({ extra: { prompter_conversions: [{ id: "x", tenant_id: "t2", master_campaign_id: M }, { id: "y", tenant_id: "t1", master_campaign_id: "m-other" }] } }));
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(masters()).not.toContain(M);
  });

  it("an unreadable history/finance check refuses the delete (fail closed), for every table", async () => {
    for (const table of ["prompter_conversions", "prompter_attributions", "prompter_marketing_metrics", "prompter_manual_ad_metrics", "prompter_channel_campaigns", "prompter_approvals"]) {
      make(seed(), { failWhen: (c) => (c.table === table && c.op === "select" ? "boom" : null) });
      const r = await deleteCampaignAction(M);
      expect(r.error, table).toMatch(/tidak dapat diperiksa/);
      expect(masters(), table).toContain(M);
      expect(writes(), table).toEqual([]);
      expect(createAdminClient).not.toHaveBeenCalled();
    }
  });
});

describe("concurrency: one conditional statement decides", () => {
  it("a submit that lands between the read and the DELETE: zero rows, reported, audited delete_failed, campaign and approval untouched", async () => {
    make(seed({ approvals: [{ id: "a1", tenant_id: "t1", resource_type: "prompter_master_campaigns", resource_id: M, status: "PENDING" }] }));
    let done = false;
    hook = (ctx) => {
      if (!done && ctx.table === "prompter_master_campaigns" && ctx.op === "delete") {
        done = true;
        ctx.db.tables.prompter_master_campaigns[0].status = "AWAITING_APPROVAL";
      }
    };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/baru saja berubah status/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_master_campaigns[0].status).toBe("AWAITING_APPROVAL");
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "zero_rows" });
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
    expect(db.log.filter((l) => l.op === "delete" && l.matched === 1)).toHaveLength(1);
  });

  it("a delete that matches more or fewer rows than one is never reported as success", async () => {
    for (const rows of [0, 2]) {
      make(seed());
      const d = getDraftCampaignDeleter()!;
      const proto = db.from;
      db.from = (t: string) => {
        const b = proto(t) as Record<string, unknown>;
        if (t !== "prompter_master_campaigns") return b;
        return { ...b, delete: () => ({ eq: () => ({ eq: () => ({ eq: () => ({ select: async () => ({ data: Array.from({ length: rows }, (_, i) => ({ id: `r${i}` })), error: null }) }) }) }) }) };
      };
      expect((await d({ tenantId: "t1", campaignId: M })).kind).toBe(rows === 0 ? "zero_rows" : "error");
    }
  });
});

describe("database failures are honest", () => {
  it("a DELETE error: generic message, delete_failed audited, nothing deleted, PENDING approval stays", async () => {
    make(seed({ approvals: [{ id: "a1", tenant_id: "t1", resource_type: "prompter_master_campaigns", resource_id: M, status: "PENDING" }] }), {
      failWhen: (c) => (c.table === "prompter_master_campaigns" && c.op === "delete" ? "deadlock detected" : null),
    });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Gagal menghapus campaign/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(audits()).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "delete_error" });
  });

  it("even the server path refused by the database (42501): 'temporarily unavailable', never a generic error, nothing deleted", async () => {
    make(seed(), { failWhen: (c) => (c.table === "prompter_master_campaigns" && c.op === "delete" ? "permission denied for table prompter_master_campaigns" : null) });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Penghapusan campaign sementara tidak tersedia/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "delete_unavailable_permission_denied" });
  });

  it("a foreign-key violation (a table that still points at the campaign): clear message, nothing deleted, audited", async () => {
    make(seed(), { failWhen: (c) => (c.table === "prompter_master_campaigns" && c.op === "delete" ? 'update or delete on table "prompter_master_campaigns" violates foreign key constraint "x"' : null) });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/masih terhubung dengan data lain/);
    expect(masters()).toContain(M);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "fk_violation" });
  });

  it("a thrown exception inside the server delete is an error outcome, not a crash and not a success", async () => {
    make(seed());
    const d = getDraftCampaignDeleter()!;
    db.from = () => {
      throw new Error("network");
    };
    expect((await d({ tenantId: "t1", campaignId: M })).kind).toBe("error");
  });

  it("if the audit intent row cannot be written the delete is never issued", async () => {
    make(seed(), { failWhen: (c) => (c.table === "prompter_audit_logs" && c.op === "insert" ? "rls" : null) });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/audit penghapusan tidak dapat ditulis/);
    expect(masters()).toContain(M);
    expect(db.log.some((l) => l.op === "delete")).toBe(false);
    expect(adminOps.filter((o) => o.op === "delete")).toEqual([]);
  });

  it("if even the delete_failed audit cannot be written the answer says so", async () => {
    make(seed(), {
      failWhen: (c) => (c.table === "prompter_master_campaigns" && c.op === "delete" ? "boom" : c.table === "prompter_audit_logs" && c.op === "insert" && db.log.filter((l) => l.table === "prompter_audit_logs" && l.op === "insert").length >= 1 ? "rls" : null),
    });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/audit kegagalan juga tidak dapat ditulis/);
    expect(masters()).toContain(M);
  });
});

describe("service role not configured: fail closed, no fallback, nothing written", () => {
  it("refuses with a clear message BEFORE the audit intent row; the session client does not try to delete", async () => {
    make(seed());
    state.adminAvailable = false;
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/belum dikonfigurasi di server/);
    expect(masters()).toContain(M);
    expect(writes()).toEqual([]);
    expect(sessionDeleteAttempts).toEqual([]);
  });
});

describe("the server deleter itself", () => {
  it("refuses an empty tenant or campaign id before any query (a missing filter must never become an unscoped DELETE)", async () => {
    make(seed());
    const d = getDraftCampaignDeleter()!;
    expect((await d({ tenantId: "", campaignId: M })).kind).toBe("invalid");
    expect((await d({ tenantId: "t1", campaignId: "" })).kind).toBe("invalid");
    expect((await d({ tenantId: undefined as unknown as string, campaignId: M })).kind).toBe("invalid");
    expect(db.log).toEqual([]);
  });

  it("returns null (not a fallback client) when the key is not configured", () => {
    state.adminAvailable = false;
    expect(getDraftCampaignDeleter()).toBeNull();
  });

  it("deletes a DRAFT of the right tenant and refuses the same id for the wrong tenant or a non-DRAFT row, in one statement each", async () => {
    make(seed({ master: { status: "AWAITING_APPROVAL" } }));
    const d = getDraftCampaignDeleter()!;
    expect((await d({ tenantId: "t1", campaignId: M })).kind).toBe("zero_rows");
    expect((await d({ tenantId: "t2", campaignId: "m-other" })).kind).toBe("zero_rows");
    expect((await d({ tenantId: "t1", campaignId: "m-other" })).kind).toBe("deleted");
    expect(masters()).toEqual([M, "m-t2"]);
  });
});

describe("static properties (CODE)", () => {
  const actions = read("features/campaigns/actions.ts");
  const server = read("lib/campaigns/delete-draft-server.ts");
  const code = (s: string) => s.split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n");

  it("the action no longer deletes the master campaign through the session client and never imports the service-role client itself", () => {
    expect(code(actions)).not.toMatch(/createAdminClient|supabase\/admin/);
    expect(code(actions).replace(/\s+/g, " ")).not.toMatch(/from\(\s*"prompter_master_campaigns"\s*\)\s*\.delete\(/);
    expect(actions).toContain("getDraftCampaignDeleter");
  });

  it("the Owner check precedes the service-role door in the action source", () => {
    const body = actions.slice(actions.indexOf("export async function deleteCampaignAction"));
    expect(body.indexOf("canDeleteCampaign(session.role)")).toBeGreaterThan(-1);
    expect(body.indexOf("canDeleteCampaign(session.role)")).toBeLessThan(body.indexOf("getDraftCampaignDeleter()"));
    expect(body.indexOf('.eq("tenant_id", session.tenantId)')).toBeLessThan(body.indexOf("getDraftCampaignDeleter()"));
    expect(body.indexOf("getDraftCampaignDeleter()")).toBeLessThan(body.indexOf("deleteDraft({"));
    expect(body).toContain("tenantId: session.tenantId");
  });

  it("the server module is server-only, deletes from ONE table with id + tenant + DRAFT, and touches no ad API, finance, ledger, invoice or payment table", () => {
    expect(server).toMatch(/^import "server-only";/);
    const c = code(server).replace(/\s+/g, " ");
    expect([...c.matchAll(/\.from\("([a-z_]+)"\)/g)].map((m) => m[1])).toEqual(["prompter_master_campaigns"]);
    expect(c).toContain('.delete() .eq("id", campaignId) .eq("tenant_id", tenantId) .eq("status", "DRAFT") .select("id")');
    expect(c).not.toMatch(/fetch\(|connector|meta|graph\.facebook|finance|ledger|invoice|payment|billing|subscription|\.rpc\(/i);
    expect(c).not.toMatch(/\.(update|insert|upsert)\(/);
  });

  it("no migration is added and DELETE is not re-opened (this change touches no SQL, no grant)", () => {
    expect(server + actions).not.toMatch(/\bgrant\b.*\bdelete\b/i);
  });

  it("the Hapus Draft button calls the server action (and shows its real result); the page renders it for the Owner only", () => {
    const btn = read("features/campaigns/delete-campaign-button.tsx");
    expect(btn).toContain("deleteCampaignAction(campaignId)");
    expect(btn).toContain("result.error");
    expect(read("app/(app)/campaigns/[id]/page.tsx")).toContain("canDeleteCampaign(session.role) ? <DeleteCampaignButton");
  });
});
