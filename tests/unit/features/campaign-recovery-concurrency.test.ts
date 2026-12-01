import { beforeEach, describe, expect, it, vi } from "vitest";
import { createFakeDb, type FakeDb, type Row } from "../helpers/stateful-fake-db";
import { createDeleteDraftRpcModel } from "../helpers/fake-delete-draft-rpc";
import { checkLaunchApproval } from "@/lib/campaigns/meta-launch-preflight";
import { CAMPAIGN_DELETE_ROLES, CAMPAIGN_EDIT_ROLES, canDeleteCampaign, canEditCampaign, isDbPermissionDenied } from "@/lib/campaigns/campaign-roles";

/**
 * BEHAVIOUR tests on a stateful in-memory database (every statement atomic, like one PostgREST request,
 * `updated_at` bumped by a modelled trigger). Real server actions and real services; only the edges are
 * mocked. A "concurrent writer" is injected right before a chosen statement executes.
 */
const state = vi.hoisted(() => ({ role: "owner" as string, tenantId: "t1" }));
vi.mock("@/services/session", () => ({
  requireSessionContext: vi.fn(async () => ({ tenantId: state.tenantId, userId: "u1", role: state.role })),
}));
vi.mock("next/cache", () => ({ revalidatePath: vi.fn() }));
// The server delete path (lib/campaigns/delete-draft-server.ts) calls fn_delete_draft_campaign_atomic through the admin client;
// the contract model (tests/unit/helpers/fake-delete-draft-rpc.ts) runs it atomically on the same stateful database.
vi.mock("@/lib/supabase/admin", () => ({
  createAdminClient: vi.fn(() => ({ from: (t: string) => db.from(t), rpc: (fn: string, args: Record<string, unknown>) => deleteRpc.rpc(fn, args) })),
}));
vi.mock("@/lib/crypto/token-cipher", () => ({ decryptToken: vi.fn() }));
vi.mock("@/lib/connectors/get-connector", () => ({ getConnector: vi.fn() }));
vi.mock("@/services/budget-guard", () => ({
  getOrCreateBudgetPolicy: vi.fn(async () => ({})),
  getMonthToDateSpend: vi.fn(async () => 0),
  checkBudgetGuard: vi.fn(() => ({ allowed: true, reason: null })),
}));
vi.mock("@/services/channel-performance", () => ({ getTenantChannelPerformance: vi.fn(async () => []) }));
const prompts = vi.hoisted(() => ({
  buildSystemPreamble: vi.fn(() => "system"),
  buildCampaignProposalPrompt: vi.fn((..._args: unknown[]) => (void _args, "prompt")),
}));
vi.mock("@/lib/ai/prompts", () => prompts);
const ai = vi.hoisted(() => ({
  hook: null as null | (() => void),
  run: vi.fn(),
}));
vi.mock("@/services/ai-jobs", () => ({ runAiJob: ai.run }));
vi.mock("@/services/channel-campaigns", async (importOriginal) => {
  const real = await importOriginal<typeof import("@/services/channel-campaigns")>();
  return { ...real, syncChannelCampaigns: vi.fn(async () => undefined) };
});

let db: FakeDb;
const deleteRpc = createDeleteDraftRpcModel(() => db);
let hook: ((ctx: { table: string; op: string; db: FakeDb }) => void) | null = null;
/** Runs once at the start of the next slot-reservation RPC (models another request landing between submit's approval INSERT and its reservation). */
let rpcHook: (() => Promise<void>) | null = null;

vi.mock("@/lib/supabase/server", () => ({
  createClient: vi.fn(async () => ({
    from: (t: string) => db.from(t),
    // fn_reserve_active_campaign_slot: DRAFT -> AWAITING_APPROVAL in one step (trigger bumps updated_at).
    rpc: async (_fn: string, args: { p_campaign_id: string }) => {
      void _fn;
      if (rpcHook) {
        const h = rpcHook;
        rpcHook = null;
        await h();
      }
      const m = db.tables.prompter_master_campaigns.find((r) => r.id === args.p_campaign_id && r.status === "DRAFT");
      if (!m) return { data: [{ allowed: false, reason: "NOT_DRAFT" }], error: null };
      m.status = "AWAITING_APPROVAL";
      m.updated_at = `ts-rpc-${db.log.length}`;
      return { data: [{ allowed: true, reason: null }], error: null };
    },
  })),
}));

import {
  cancelSubmissionAction,
  deleteCampaignAction,
  recoverBlockedScheduledCampaignAction,
  regenerateCampaignProposalAction,
  scheduleChannelCampaignAction,
  selectCampaignCandidateAction,
  selectCampaignMediaAction,
  submitForApprovalAction,
  updateCampaignCopyAction,
  updateCampaignDestinationAction,
} from "@/features/campaigns/actions";
import { decideApprovalAction } from "@/features/approvals/actions";

const M = "m1";
const WEB = { version: 1, type: "WEBSITE", value: "https://tokosaya.com/a", link: "https://tokosaya.com/a" };
const WA = { version: 1, type: "WHATSAPP", value: "6281234567890", link: "https://wa.me/6281234567890" };
const PRODUCT_URL = "https://toko-saya.co.id/produk";
const CAND = { hook: "h", headline: "Baru", cta: "Beli", primary_text: "teks" };
const AI_DATA = { candidates: [CAND, CAND], budget_allocation: [], hook: "h", headline: "Baru", cta: "Beli", primary_text: "teks" };

function seed(over: { master?: Row; channels?: Row[]; approvals?: Row[]; extra?: Record<string, Row[]> } = {}) {
  const channels = over.channels ?? [
    { id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "DRAFT", external_campaign_id: null, budget_percentage: 50 },
    { id: "c2", tenant_id: "t1", master_campaign_id: M, channel: "INSTAGRAM", status: "DRAFT", external_campaign_id: null, budget_percentage: 50 },
  ];
  return {
    prompter_master_campaigns: [
      {
        id: M,
        tenant_id: "t1",
        status: "DRAFT",
        product_id: "p1",
        objective: "BRAND_AWARENESS",
        channels: ["FACEBOOK", "INSTAGRAM"],
        daily_budget: 100000,
        total_budget: null,
        currency: "IDR",
        ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", hook: "x", candidates: [CAND, CAND] },
        updated_at: "ts-0",
        ...over.master,
      },
    ],
    prompter_channel_campaigns: channels,
    prompter_approvals: over.approvals ?? [],
    prompter_products: [{ id: "p1", tenant_id: "t1", name: "Produk", website_url: PRODUCT_URL }],
    prompter_brand_profiles: [],
    prompter_audit_logs: [],
    prompter_marketing_metrics: [],
    prompter_manual_ad_metrics: [],
    ...over.extra,
  } as Record<string, Row[]>;
}

function make(s: Record<string, Row[]>) {
  db = createFakeDb(s, {
    touchOnUpdate: { prompter_master_campaigns: "updated_at" },
    insertDefaults: {
      prompter_approvals: (n) => ({ id: `ap${n}`, status: "PENDING", created_at: `2026-10-25T00:00:${String(n).padStart(2, "0")}Z` }),
    },
    beforeExec: (ctx) => hook?.(ctx),
    // Production RLS (verified read-only): prompter_approvals UPDATE is OWNER-only; INSERT is owner/marketing.
    denyWhen: (c) => c.table === "prompter_approvals" && c.op === "update" && state.role !== "owner",
  });
}
const master = () => db.tables.prompter_master_campaigns[0];
const proposal = () => master().ai_proposal as Record<string, unknown>;
const channelStatuses = () => db.tables.prompter_channel_campaigns.map((r) => r.status);
const form = (entries: Record<string, string>) => {
  const f = new FormData();
  for (const [k, v] of Object.entries(entries)) f.set(k, v);
  return f;
};
const dest = (type: string, value: string) => form({ destinationType: type, destinationValue: value });
const DEST_INIT = { error: null, saved: false };
const CAMP_INIT = { error: null };
const REC_INIT = { error: null, done: false };
const REC = () => recoverBlockedScheduledCampaignAction(M, REC_INIT, new FormData());

/** Runs `fn` once, right before the first statement matching the predicate. */
function injectOnce(match: (ctx: { table: string; op: string }) => boolean, fn: () => void) {
  let done = false;
  hook = (ctx) => {
    if (!done && match(ctx)) {
      done = true;
      fn();
    }
  };
}
const bump = (patch: Row) => {
  Object.assign(master(), patch);
  master().updated_at = `ts-concurrent-${db.log.length}`;
};

beforeEach(() => {
  vi.clearAllMocks();
  state.role = "owner";
  state.tenantId = "t1";
  hook = null;
  rpcHook = null;
  deleteRpc.reset();
  ai.hook = null;
  ai.run.mockImplementation(async () => {
    ai.hook?.();
    return { ok: true, jobId: "job1", data: AI_DATA };
  });
});

describe("P2-1 lost update on ai_proposal (compare-and-swap)", () => {
  it("copy edit does NOT overwrite a destination saved by a concurrent request", async () => {
    make(seed());
    injectOnce(
      (c) => c.table === "prompter_master_campaigns" && c.op === "update",
      () => bump({ ai_proposal: { ...proposal(), purchase_destination: WEB } }),
    );
    const r = await updateCampaignCopyAction(M, CAMP_INIT, form({ headline: "Judul baru", primaryText: "p", cta: "c", hook: "h" }));
    expect(r.error).toMatch(/baru saja diubah/);
    expect(proposal().purchase_destination).toEqual(WEB);
    expect(proposal().headline).toBe("Lama");
  });

  it("destination edit does NOT overwrite copy saved by a concurrent request", async () => {
    make(seed());
    injectOnce(
      (c) => c.table === "prompter_master_campaigns" && c.op === "update",
      () => bump({ ai_proposal: { ...proposal(), headline: "Dari tab lain" } }),
    );
    const r = await updateCampaignDestinationAction(M, DEST_INIT, dest("WEBSITE", "https://tokosaya.com/a"));
    expect(r.saved).toBe(false);
    expect(r.error).toMatch(/baru saja diubah/);
    expect(proposal().headline).toBe("Dari tab lain");
    expect(proposal().purchase_destination).toBeUndefined();
    expect(db.tables.prompter_audit_logs).toHaveLength(0);
  });

  it("candidate selection does not overwrite a concurrent destination edit", async () => {
    make(seed());
    injectOnce(
      (c) => c.table === "prompter_master_campaigns" && c.op === "update",
      () => bump({ ai_proposal: { ...proposal(), purchase_destination: WEB } }),
    );
    const r = await selectCampaignCandidateAction(M, 1);
    expect(r.error).toMatch(/baru saja diubah/);
    expect(proposal().purchase_destination).toEqual(WEB);
  });

  it("regenerate (seconds of AI) does not overwrite a destination edited while the AI was running", async () => {
    make(seed({ master: { ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WEB } } }));
    ai.hook = () => bump({ ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WA } });
    const r = await regenerateCampaignProposalAction(M);
    expect(r.error).toMatch(/baru saja diubah/);
    expect(proposal().purchase_destination).toEqual(WA);
    expect(proposal().headline).toBe("Lama");
  });

  it("regenerate writes nothing if the campaign was submitted while the AI was running", async () => {
    make(seed({ master: { ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WEB } } }));
    ai.hook = () => bump({ status: "AWAITING_APPROVAL" });
    const r = await regenerateCampaignProposalAction(M);
    expect(r.error).toBeTruthy();
    expect(proposal().headline).toBe("Lama");
  });

  it("each write is one statement scoped by id, tenant, DRAFT and the updated_at that was read", async () => {
    make(seed());
    await updateCampaignDestinationAction(M, DEST_INIT, dest("WEBSITE", "https://tokosaya.com/a"));
    const write = db.log.find((l) => l.table === "prompter_master_campaigns" && l.op === "update")!;
    expect(write.filters).toEqual([["id", M], ["tenant_id", "t1"], ["status", "DRAFT"], ["updated_at", "ts-0"]]);
    expect(write.matched).toBe(1);
  });

  it("without a concurrent writer both edits succeed one after the other", async () => {
    make(seed());
    expect((await updateCampaignDestinationAction(M, DEST_INIT, dest("WEBSITE", "https://tokosaya.com/a"))).saved).toBe(true);
    expect((await updateCampaignCopyAction(M, CAMP_INIT, form({ headline: "Judul", primaryText: "p", cta: "c", hook: "h" }))).error).toBeNull();
    expect(proposal().purchase_destination).toMatchObject({ type: "WEBSITE" });
    expect(proposal().headline).toBe("Judul");
  });
});

describe("regenerate preserves the destination", () => {
  it("a stored destination survives regeneration and is passed to the AI (host only)", async () => {
    make(seed({ master: { ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WEB } } }));
    const r = await regenerateCampaignProposalAction(M);
    expect(r.error).toBeNull();
    expect(proposal().purchase_destination).toEqual(WEB);
    expect(proposal().headline).toBe("Baru");
    expect(prompts.buildCampaignProposalPrompt.mock.calls[0][2]).toEqual({ type: "WEBSITE", host: "tokosaya.com" });
  });

  it("a legacy campaign stays legacy (no destination key is invented)", async () => {
    make(seed());
    await regenerateCampaignProposalAction(M);
    expect(proposal()).not.toHaveProperty("purchase_destination");
  });

  it("another tenant's campaign is not regenerated", async () => {
    state.tenantId = "t2";
    make(seed());
    const r = await regenerateCampaignProposalAction(M);
    expect(r.error).toMatch(/tidak ditemukan/);
    expect(ai.run).not.toHaveBeenCalled();
  });
});

describe("P2-2 race between submit, edit and approval", () => {
  it("a destination edit that slips in during submission can never be approved", async () => {
    make(seed({ master: { ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WEB } } }));
    // Edit lands after submit has read the campaign (snapshot = WEB) but before the status flips.
    injectOnce(
      (c) => c.table === "prompter_approvals" && c.op === "insert",
      () => bump({ ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WA } }),
    );
    expect((await submitForApprovalAction(M)).error).toBeNull();
    expect(master().status).toBe("AWAITING_APPROVAL");

    const decided = await decideApprovalAction("ap1", "APPROVED", null);
    expect(decided.error).toMatch(/berbeda dari yang disetujui/);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING"); // not consumed
    expect(master().status).toBe("AWAITING_APPROVAL");

    // Recovery path: cancel, re-submit with the real current destination, approve.
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("DRAFT");
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
    expect((await submitForApprovalAction(M)).error).toBeNull();
    const second = db.tables.prompter_approvals[1];
    expect((second.context as Record<string, unknown>).destination_snapshot).toMatchObject({ type: "WHATSAPP" });
    expect((await decideApprovalAction(String(second.id), "APPROVED", null)).error).toBeNull();
    expect(master().status).toBe("SCHEDULED");
  });

  it("while AWAITING_APPROVAL no action can change the destination", async () => {
    make(seed({ master: { ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WEB } } }));
    await submitForApprovalAction(M);
    const r = await updateCampaignDestinationAction(M, DEST_INIT, dest("WHATSAPP", "081234567890"));
    expect(r.saved).toBe(false);
    expect(proposal().purchase_destination).toEqual(WEB);
  });

  it("an edit racing the submit's status flip loses (conditional on DRAFT)", async () => {
    make(seed({ master: { ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: WEB } } }));
    injectOnce(
      (c) => c.table === "prompter_master_campaigns" && c.op === "update",
      () => bump({ status: "AWAITING_APPROVAL" }),
    );
    const r = await updateCampaignDestinationAction(M, DEST_INIT, dest("WHATSAPP", "081234567890"));
    expect(r.saved).toBe(false);
    expect(proposal().purchase_destination).toEqual(WEB);
  });

  it("a legacy campaign cannot be approved after its product URL changed since the submission", async () => {
    make(seed());
    expect((await submitForApprovalAction(M)).error).toBeNull();
    expect((db.tables.prompter_approvals[0].context as Record<string, unknown>).destination_snapshot).toEqual({
      version: 1,
      kind: "legacy_url",
      link: PRODUCT_URL,
    });
    db.tables.prompter_products[0].website_url = "https://toko-lain.co.id/";
    const r = await decideApprovalAction("ap1", "APPROVED", null);
    expect(r.error).toMatch(/berbeda dari yang disetujui/);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
  });

  it("an unchanged campaign is approved normally (legacy and new-format)", async () => {
    make(seed());
    await submitForApprovalAction(M);
    expect((await decideApprovalAction("ap1", "APPROVED", null)).error).toBeNull();
    expect(master().status).toBe("SCHEDULED");
  });

  it("a campaign without a destination (NONE) can still be approved; launch refuses it on its own", async () => {
    make(seed({ master: { ai_proposal: { headline: "Lama", primary_text: "teks", cta: "Beli", purchase_destination: { version: 1, type: "NONE", value: null, link: null } } } }));
    await submitForApprovalAction(M);
    expect((await decideApprovalAction("ap1", "APPROVED", null)).error).toBeNull();
  });
});

describe("P1-1 recovery of a blocked SCHEDULED campaign", () => {
  const oldApproval = (extra: Row = {}): Row => ({
    id: "old1",
    tenant_id: "t1",
    approval_type: "CAMPAIGN_LAUNCH",
    resource_type: "prompter_master_campaigns",
    resource_id: M,
    status: "APPROVED",
    created_at: "2026-10-01T00:00:00Z",
    context: { daily_budget: 100000 },
    ...extra,
  });
  const scheduled = (over: { master?: Row; channels?: Row[]; approvals?: Row[]; extra?: Record<string, Row[]> } = {}) =>
    seed({
      master: { status: "SCHEDULED", ...over.master },
      channels: over.channels ?? [
        { id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "SCHEDULED", external_campaign_id: null, budget_percentage: 50 },
        { id: "c2", tenant_id: "t1", master_campaign_id: M, channel: "INSTAGRAM", status: "SCHEDULED", external_campaign_id: null, budget_percentage: 50 },
      ],
      approvals: over.approvals ?? [oldApproval()],
      extra: over.extra,
    });

  it("a SCHEDULED campaign whose old approval has no snapshot is returned to DRAFT, approval expired, audit kept", async () => {
    make(scheduled());
    const r = await REC();
    expect(r).toEqual({ error: null, done: true });
    expect(master().status).toBe("DRAFT");
    expect(channelStatuses()).toEqual(["DRAFT", "DRAFT"]);
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
    expect(db.tables.prompter_audit_logs[0]).toMatchObject({ action: "campaign.recovered_to_draft" });
    expect(db.log.some((l) => l.op === "delete")).toBe(false); // nothing is deleted
  });

  it("the old approval no longer authorises anything, and a fresh submission becomes the latest", async () => {
    make(scheduled());
    await REC();
    expect(checkLaunchApproval(db.tables.prompter_approvals as { status: string; created_at: string }[]).ok).toBe(false);
    expect((await submitForApprovalAction(M)).error).toBeNull();
    const rows = db.tables.prompter_approvals as { status: string; created_at: string }[];
    expect(rows).toHaveLength(2);
    expect(checkLaunchApproval(rows).ok).toBe(false); // new one is PENDING
    expect((await decideApprovalAction("ap1", "APPROVED", null)).error).toBeNull();
    expect(checkLaunchApproval(db.tables.prompter_approvals as { status: string; created_at: string }[]).ok).toBe(true);
  });

  it("a new-format campaign whose destination changed after approval is recoverable", async () => {
    const snap = { destination_snapshot: { version: 1, kind: "destination", type: "WEBSITE", value: WEB.value, link: WEB.link } };
    make(scheduled({ master: { ai_proposal: { headline: "x", purchase_destination: WA } }, approvals: [oldApproval({ context: snap })] }));
    expect((await REC()).done).toBe(true);
  });

  it("a campaign that is NOT blocked (destination equals the approved snapshot) is refused and unchanged", async () => {
    const snap = { destination_snapshot: { version: 1, kind: "destination", type: "WEBSITE", value: WEB.value, link: WEB.link } };
    make(scheduled({ master: { ai_proposal: { headline: "x", purchase_destination: WEB } }, approvals: [oldApproval({ context: snap })] }));
    const r = await REC();
    expect(r.error).toMatch(/tidak terblokir/);
    expect(master().status).toBe("SCHEDULED");
    expect(channelStatuses()).toEqual(["SCHEDULED", "SCHEDULED"]);
    expect(db.tables.prompter_approvals[0].status).toBe("APPROVED");
  });

  it.each(["DRAFT", "AWAITING_APPROVAL", "ACTIVE", "PAUSED", "COMPLETED", "FAILED"])("status %s cannot be recovered", async (status) => {
    make(scheduled({ master: { status } }));
    const r = await REC();
    expect(r.done).toBe(false);
    expect(master().status).toBe(status);
    expect(db.log.some((l) => l.op === "update")).toBe(false);
  });

  it.each([
    ["a channel already launched (ACTIVE)", { status: "ACTIVE", external_campaign_id: "ext1" }],
    ["a channel claimed by a launch (FAILED)", { status: "FAILED", external_campaign_id: null }],
    ["a channel with an external id", { status: "SCHEDULED", external_campaign_id: "ext9" }],
    ["a paused channel", { status: "PAUSED", external_campaign_id: "ext2" }],
  ])("%s blocks recovery and nothing changes", async (_n, patch) => {
    make(
      scheduled({
        channels: [
          { id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "SCHEDULED", external_campaign_id: null },
          { id: "c2", tenant_id: "t1", master_campaign_id: M, channel: "INSTAGRAM", ...patch },
        ],
      }),
    );
    const r = await REC();
    expect(r.error).toMatch(/sudah pernah diluncurkan|sedang diproses/);
    expect(master().status).toBe("SCHEDULED");
    expect(db.tables.prompter_channel_campaigns[0].status).toBe("SCHEDULED");
    expect(db.tables.prompter_approvals[0].status).toBe("APPROVED");
  });

  it("any platform ad metrics row blocks recovery", async () => {
    make(scheduled({ extra: { prompter_marketing_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M, spend: 0 }] } }));
    const r = await REC();
    expect(r.error).toMatch(/data performa atau pengeluaran/);
    expect(master().status).toBe("SCHEDULED");
  });

  it("any manually entered spend blocks recovery", async () => {
    make(scheduled({ extra: { prompter_manual_ad_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M, spend: 10 }] } }));
    const r = await REC();
    expect(r.error).toMatch(/data performa atau pengeluaran/);
    expect(master().status).toBe("SCHEDULED");
  });

  it.each(["marketing", "kasir", "apoteker", "admin_gudang", "hr"])("role %s is refused on the server before any read", async (role) => {
    state.role = role;
    make(scheduled());
    const r = await REC();
    expect(r.error).toMatch(/Hanya Owner/);
    expect(db.log).toHaveLength(0);
    expect(master().status).toBe("SCHEDULED");
    expect(db.tables.prompter_approvals[0].status).toBe("APPROVED");
  });

  it("another tenant cannot recover this campaign", async () => {
    state.tenantId = "t2";
    make(scheduled());
    const r = await REC();
    expect(r.error).toMatch(/tidak ditemukan/);
    expect(master().status).toBe("SCHEDULED");
    expect(channelStatuses()).toEqual(["SCHEDULED", "SCHEDULED"]);
    expect(db.tables.prompter_approvals[0].status).toBe("APPROVED");
  });

  it("race with a launch claim: the claimed channel is never touched and the rest are put back", async () => {
    make(scheduled());
    // The launch claim (SCHEDULED -> FAILED on one channel) wins right before recovery moves the channels.
    injectOnce(
      (c) => c.table === "prompter_channel_campaigns" && c.op === "update",
      () => {
        const claimed = db.tables.prompter_channel_campaigns[0];
        claimed.status = "FAILED";
        claimed.error = "claim-note";
      },
    );
    const r = await REC();
    expect(r.done).toBe(false);
    expect(master().status).toBe("SCHEDULED");
    expect(channelStatuses()).toEqual(["FAILED", "SCHEDULED"]);
    // Old approval was already declared void: the campaign can not launch, and the message says so.
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
    expect(r.error).toMatch(/kedaluwarsa/);
    expect(checkLaunchApproval(db.tables.prompter_approvals as { status: string; created_at: string }[]).ok).toBe(false);
  });

  it("race with another status change of the master: channels are restored, nothing is reported done", async () => {
    make(scheduled());
    injectOnce(
      (c) => c.table === "prompter_master_campaigns" && c.op === "update",
      () => bump({ status: "ACTIVE" }),
    );
    const r = await REC();
    expect(r.done).toBe(false);
    expect(master().status).toBe("ACTIVE");
    expect(channelStatuses()).toEqual(["SCHEDULED", "SCHEDULED"]);
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
  });

  it("a database failure while moving channels leaves the master untouched and the campaign unlaunchable", async () => {
    db = createFakeDb(scheduled(), {
      failWhen: (c) => (c.table === "prompter_channel_campaigns" && c.op === "update" ? "boom" : null),
    });
    const r = await REC();
    expect(r.done).toBe(false);
    expect(master().status).toBe("SCHEDULED");
    expect(channelStatuses()).toEqual(["SCHEDULED", "SCHEDULED"]);
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
  });

  it("a partial recovery stays fail-closed and a retry completes it", async () => {
    make(scheduled());
    injectOnce(
      (c) => c.table === "prompter_master_campaigns" && c.op === "update",
      () => bump({ status: "ACTIVE" }),
    );
    expect((await REC()).done).toBe(false);
    master().status = "SCHEDULED"; // the other request ended up not launching
    hook = null;
    const retry = await REC();
    expect(retry).toEqual({ error: null, done: true });
    expect(master().status).toBe("DRAFT");
    expect(channelStatuses()).toEqual(["DRAFT", "DRAFT"]);
  });

  it("an unreadable approval fails closed", async () => {
    db = createFakeDb(scheduled(), {
      failWhen: (c) => (c.table === "prompter_approvals" && c.op === "select" ? "boom" : null),
    });
    const r = await REC();
    expect(r.done).toBe(false);
    expect(master().status).toBe("SCHEDULED");
  });

  describe("approvals MUST be confirmed EXPIRED (production RLS: only the Owner can update an approval)", () => {
    it("an Owner recovery expires the APPROVED approval and any stray PENDING one, and says how many", async () => {
      make(scheduled({ approvals: [oldApproval(), oldApproval({ id: "stray", status: "PENDING", created_at: "2026-10-02T00:00:00Z" })] }));
      const r = await REC();
      expect(r).toEqual({ error: null, done: true });
      expect(db.tables.prompter_approvals.map((a) => a.status)).toEqual(["EXPIRED", "EXPIRED"]);
      expect(db.tables.prompter_audit_logs[0].context).toEqual({ approvals_expired: 2 });
    });

    it("the approval is expired BEFORE the campaign changes", async () => {
      make(scheduled());
      await REC();
      const firstApprovalWrite = db.log.findIndex((l) => l.table === "prompter_approvals" && l.op === "update");
      const firstCampaignWrite = db.log.findIndex(
        (l) => (l.table === "prompter_channel_campaigns" || l.table === "prompter_master_campaigns") && l.op === "update",
      );
      expect(firstApprovalWrite).toBeGreaterThan(-1);
      expect(firstApprovalWrite).toBeLessThan(firstCampaignWrite);
    });

    it("a database error while expiring is NOT reported as success and changes nothing else", async () => {
      db = createFakeDb(scheduled(), {
        failWhen: (c) => (c.table === "prompter_approvals" && c.op === "update" ? "boom" : null),
      });
      const r = await REC();
      expect(r.done).toBe(false);
      expect(r.error).toMatch(/DIBATALKAN.*kedaluwarsa/);
      expect(master().status).toBe("SCHEDULED");
      expect(channelStatuses()).toEqual(["SCHEDULED", "SCHEDULED"]);
      expect(db.tables.prompter_approvals[0].status).toBe("APPROVED");
      expect(db.tables.prompter_audit_logs).toHaveLength(0);
    });

    it("RLS silently refusing the update (zero rows) is detected and NOT reported as success", async () => {
      db = createFakeDb(scheduled(), { denyWhen: (c) => c.table === "prompter_approvals" && c.op === "update" });
      const r = await REC();
      expect(r.done).toBe(false);
      expect(r.error).toMatch(/DIBATALKAN/);
      expect(master().status).toBe("SCHEDULED");
      expect(channelStatuses()).toEqual(["SCHEDULED", "SCHEDULED"]);
      expect(db.tables.prompter_approvals[0].status).toBe("APPROVED");
    });

    it("a partial expire (fewer rows than found) is refused", async () => {
      make(scheduled({ approvals: [oldApproval(), oldApproval({ id: "old2", created_at: "2026-10-02T00:00:00Z" })] }));
      injectOnce(
        (c) => c.table === "prompter_approvals" && c.op === "update",
        () => {
          db.tables.prompter_approvals[1].tenant_id = "t-other"; // one row slips out of reach
        },
      );
      const r = await REC();
      expect(r.done).toBe(false);
      expect(master().status).toBe("SCHEDULED");
      expect(channelStatuses()).toEqual(["SCHEDULED", "SCHEDULED"]);
    });

    it("a failed audit write after a completed recovery is reported honestly (campaign is Draft)", async () => {
      db = createFakeDb(scheduled(), {
        failWhen: (c) => (c.table === "prompter_audit_logs" && c.op === "insert" ? "boom" : null),
      });
      const r = await REC();
      expect(r.done).toBe(true);
      expect(r.error).toMatch(/audit gagal/);
      expect(master().status).toBe("DRAFT");
      expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
    });
  });
});

describe("cancelSubmissionAction (Owner-only, fail-closed under production RLS)", () => {
  const pending = (): Row => ({
    id: "ap1",
    tenant_id: "t1",
    approval_type: "CAMPAIGN_LAUNCH",
    resource_type: "prompter_master_campaigns",
    resource_id: M,
    status: "PENDING",
    created_at: "2026-10-25T00:00:01Z",
    context: {},
  });
  const awaiting = () =>
    seed({
      master: { status: "AWAITING_APPROVAL" },
      channels: [
        { id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "AWAITING_APPROVAL", external_campaign_id: null },
        { id: "c2", tenant_id: "t1", master_campaign_id: M, channel: "INSTAGRAM", status: "AWAITING_APPROVAL", external_campaign_id: null },
      ],
      approvals: [pending()],
    });

  it("Owner cancel: campaign back to Draft AND the approval expired", async () => {
    make(awaiting());
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("DRAFT");
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
  });

  it.each(["marketing", "kasir", "apoteker", "admin_gudang", "hr"])("role %s is refused before any read or write", async (role) => {
    state.role = role;
    make(awaiting());
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(db.log).toHaveLength(0);
    expect(master().status).toBe("AWAITING_APPROVAL");
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
  });

  it("another tenant cannot cancel this campaign", async () => {
    state.tenantId = "t-other";
    make(awaiting());
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("AWAITING_APPROVAL");
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(db.log.some((l) => l.op === "update")).toBe(false);
  });

  it("no PENDING approval is left after a successful cancel (including stray ones)", async () => {
    make(
      seed({
        master: { status: "AWAITING_APPROVAL" },
        channels: [{ id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "AWAITING_APPROVAL", external_campaign_id: null }],
        approvals: [pending(), { ...pending(), id: "ap2" }],
      }),
    );
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("DRAFT");
    expect(db.tables.prompter_approvals.filter((a) => a.status === "PENDING")).toHaveLength(0);
  });

  it("a failed expire (error) is not success: campaign stays awaiting, nothing else changes", async () => {
    db = createFakeDb(awaiting(), { failWhen: (c) => (c.table === "prompter_approvals" && c.op === "update" ? "boom" : null) });
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("AWAITING_APPROVAL");
    expect(db.tables.prompter_channel_campaigns.map((r) => r.status)).toEqual(["AWAITING_APPROVAL", "AWAITING_APPROVAL"]);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
  });

  it("RLS silently refusing the expire (0 rows) is not success either", async () => {
    db = createFakeDb(awaiting(), { denyWhen: (c) => c.table === "prompter_approvals" && c.op === "update" });
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("AWAITING_APPROVAL");
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
  });

  it("after a failed cancel the retry succeeds", async () => {
    let fail = true;
    db = createFakeDb(awaiting(), { failWhen: (c) => (fail && c.table === "prompter_approvals" && c.op === "update" ? "boom" : null) });
    await cancelSubmissionAction(form({ campaignId: M }));
    fail = false;
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("DRAFT");
    expect(db.tables.prompter_approvals[0].status).toBe("EXPIRED");
  });

  it("a campaign approved concurrently is not cancelled and its approval stays valid", async () => {
    make(awaiting());
    injectOnce(
      (c) => c.table === "prompter_approvals" && c.op === "update",
      () => {
        db.tables.prompter_approvals[0].status = "APPROVED";
        bump({ status: "SCHEDULED" });
      },
    );
    await cancelSubmissionAction(form({ campaignId: M }));
    expect(master().status).toBe("SCHEDULED");
    expect(db.tables.prompter_approvals[0].status).toBe("APPROVED");
  });
});

describe("server-side role guard on strategy and copy writers (FIX-195-SERVER-AUTHORIZATION)", () => {
  const writes = () => db.log.filter((l) => l.op !== "select");
  const FORM = () => form({ headline: "Judul", primaryText: "Teks", cta: "Beli", hook: "Hook" });
  const calls: [string, () => Promise<{ error: string | null }>][] = [
    ["regenerateCampaignProposalAction", () => regenerateCampaignProposalAction(M)],
    ["updateCampaignCopyAction", () => updateCampaignCopyAction(M, CAMP_INIT, FORM())],
    ["selectCampaignCandidateAction", () => selectCampaignCandidateAction(M, 1)],
  ];

  /** Nothing touched: no read, no AI call (no quota), no insert/update/delete, no audit, no mirror. */
  function expectZeroSideEffects() {
    expect(ai.run).not.toHaveBeenCalled();
    expect(prompts.buildCampaignProposalPrompt).not.toHaveBeenCalled();
    expect(writes()).toEqual([]);
    expect(db.tables.prompter_audit_logs).toHaveLength(0);
    expect(channelStatuses()).toEqual(["DRAFT", "DRAFT"]);
  }

  it.each(["apoteker", "kasir", "admin_gudang", "hr", "viewer", "finance", ""])(
    "role %j is refused by every writer BEFORE any read, AI call or write",
    async (role) => {
      for (const [name, run] of calls) {
        make(seed());
        state.role = role;
        const r = await run();
        expect(r.error, name).toBe("Hanya Owner atau Marketing yang dapat mengubah strategi dan teks iklan campaign.");
        expect(db.log, name).toEqual([]); // not even a read
        expectZeroSideEffects();
        expect(proposal().headline).toBe("Lama");
        vi.clearAllMocks();
      }
    },
  );

  it("a campaign of ANOTHER tenant is not found: no AI call, no write", async () => {
    for (const [name, run] of calls) {
      make(seed());
      state.tenantId = "t2";
      const r = await run();
      expect(r.error, name).toMatch(/tidak ditemukan|Belum ada kandidat/);
      expectZeroSideEffects();
      state.tenantId = "t1";
      vi.clearAllMocks();
    }
  });

  it.each(["AWAITING_APPROVAL", "SCHEDULED", "ACTIVE", "PAUSED", "COMPLETED", "FAILED"])(
    "status %s is refused by every writer before the AI call or any write",
    async (status) => {
      for (const [name, run] of calls) {
        make(seed({ master: { status } }));
        const r = await run();
        expect(r.error, name).toMatch(/sudah diajukan|tidak bisa/);
        expect(ai.run, name).not.toHaveBeenCalled();
        expect(writes(), name).toEqual([]);
        expect(master().status).toBe(status);
        vi.clearAllMocks();
      }
    },
  );

  it.each(["owner", "marketing"])("role %s still works: edit copy and regenerate", async (role) => {
    make(seed());
    state.role = role;
    expect((await updateCampaignCopyAction(M, CAMP_INIT, FORM())).error).toBeNull();
    expect(proposal().headline).toBe("Judul");
    expect((await regenerateCampaignProposalAction(M)).error).toBeNull();
    expect(ai.run).toHaveBeenCalledTimes(1);
    expect(proposal().headline).toBe("Baru");
  });

  it("the allowed roles are exactly owner and marketing (the UI list in the recovery card must match)", () => {
    expect([...CAMPAIGN_EDIT_ROLES]).toEqual(["owner", "marketing"]);
  });
});

describe("server-side role and lifecycle guard on submit, media, schedule and delete (AUTHZ-REMAINING-4)", () => {
  const MEDIA = { id: "media1", tenant_id: "t1", product_id: "p1", storage_path: "x" };
  const SCHED = (() => {
    const f = new FormData();
    f.set("scheduledAt", "2026-12-25T10:00");
    return f;
  })();
  const seedWith = (over: Parameters<typeof seed>[0] = {}) => {
    const base = seed(over);
    base.prompter_product_media = [MEDIA];
    return base;
  };
  const writes = () => db.log.filter((l) => l.op !== "select");

  const actions: [string, () => Promise<{ error: string | null }>, "edit" | "delete"][] = [
    ["submitForApprovalAction", () => submitForApprovalAction(M), "edit"],
    ["selectCampaignMediaAction", () => selectCampaignMediaAction(M, "media1"), "edit"],
    ["scheduleChannelCampaignAction", () => scheduleChannelCampaignAction("c1", { error: null }, SCHED), "edit"],
    ["deleteCampaignAction", () => deleteCampaignAction(M), "delete"],
  ];

  it.each(["apoteker", "kasir", "admin_gudang", "hr", "viewer", "finance", ""])(
    "role %j is refused by all four BEFORE any read, write or AI call",
    async (role) => {
      for (const [name, run] of actions) {
        make(seedWith());
        state.role = role;
        const r = await run();
        expect(r.error, name).toMatch(/^Hanya Owner/);
        expect(db.log, name).toEqual([]);
        expect(ai.run, name).not.toHaveBeenCalled();
        expect(master().status).toBe("DRAFT");
        vi.clearAllMocks();
      }
    },
  );

  it("marketing may submit, pick media and schedule, but may NOT delete (owner only)", async () => {
    make(seedWith());
    state.role = "marketing";
    expect((await selectCampaignMediaAction(M, "media1")).error).toBeNull();
    expect(master().selected_media_id).toBe("media1");
    expect((await scheduleChannelCampaignAction("c1", { error: null }, SCHED)).error).toBeNull();
    expect(db.tables.prompter_channel_campaigns[0].scheduled_at).toBeTruthy();
    expect((await submitForApprovalAction(M)).error).toBeNull();
    expect(master().status).toBe("AWAITING_APPROVAL");

    make(seedWith());
    state.role = "marketing";
    const r = await deleteCampaignAction(M);
    expect(r.error).toBe("Hanya Owner yang dapat menghapus draft campaign.");
    expect(db.log).toEqual([]);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
  });

  it("owner can do all four", async () => {
    make(seedWith());
    expect((await selectCampaignMediaAction(M, "media1")).error).toBeNull();
    expect((await scheduleChannelCampaignAction("c1", { error: null }, SCHED)).error).toBeNull();
    expect((await submitForApprovalAction(M)).error).toBeNull();
    make(seedWith());
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(db.tables.prompter_master_campaigns).toHaveLength(0);
    expect(db.tables.prompter_audit_logs.map((a) => a.action)).toEqual(["campaign.delete_requested", "campaign.deleted"]);
    expect(db.tables.prompter_audit_logs[0]).toMatchObject({
      resource_id: M,
      actor_user_id: "u1",
      before_data: { id: M, status: "DRAFT", tenant_id: "t1", actor_user_id: "u1", daily_budget: 100000, currency: "IDR" },
    });
  });

  it("another tenant's campaign is not found by any of the four, with no write", async () => {
    for (const [name, run] of actions) {
      make(seedWith());
      state.tenantId = "t2";
      const r = await run();
      expect(r.error, name).toMatch(/tidak ditemukan/);
      expect(writes(), name).toEqual([]);
      expect(db.tables.prompter_master_campaigns).toHaveLength(1);
      state.tenantId = "t1";
      vi.clearAllMocks();
    }
  });

  it.each(["AWAITING_APPROVAL", "SCHEDULED", "ACTIVE", "PAUSED", "COMPLETED", "FAILED"])(
    "status %s: submit, media, schedule and delete are refused with no write",
    async (status) => {
      for (const [name, run] of actions) {
        make(
          seedWith({
            master: { status },
            channels: [{ id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "AWAITING_APPROVAL", external_campaign_id: null }],
          }),
        );
        const r = await run();
        expect(r.error, name).toBeTruthy();
        expect(writes(), name).toEqual([]);
        expect(db.tables.prompter_master_campaigns).toHaveLength(1);
        expect(master().status).toBe(status);
        vi.clearAllMocks();
      }
    },
  );

  it("media write is conditional: a submit that lands between the read and the write is reported, not overwritten", async () => {
    make(seedWith());
    injectOnce(
      (c) => c.table === "prompter_master_campaigns" && c.op === "update",
      () => bump({ status: "AWAITING_APPROVAL" }),
    );
    const r = await selectCampaignMediaAction(M, "media1");
    expect(r.error).toMatch(/baru saja berubah status/);
    expect(master().selected_media_id).toBeUndefined();
  });

  it("schedule write is conditional on the channel row still being DRAFT", async () => {
    make(seedWith());
    injectOnce(
      (c) => c.table === "prompter_channel_campaigns" && c.op === "update",
      () => {
        db.tables.prompter_channel_campaigns[0].status = "AWAITING_APPROVAL";
      },
    );
    const r = await scheduleChannelCampaignAction("c1", { error: null }, SCHED);
    expect(r.error).toMatch(/baru saja berubah status/);
    expect(db.tables.prompter_channel_campaigns[0].scheduled_at).toBeUndefined();
  });

  const APPR = (id: string, status: string, extra: Row = {}) => ({
    id, tenant_id: "t1", approval_type: "CAMPAIGN_LAUNCH", resource_type: "prompter_master_campaigns", resource_id: M, status, created_at: "2026-10-01T00:00:00Z", context: {}, ...extra,
  });
  const HISTORY = /riwayat bisnis/;

  it.each([
    ["conversions", { extra: { prompter_conversions: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["attributions", { extra: { prompter_attributions: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["platform metrics", { extra: { prompter_marketing_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["manual metrics", { extra: { prompter_manual_ad_metrics: [{ id: "x", tenant_id: "t1", master_campaign_id: M }] } }],
    ["an approved approval", { approvals: [APPR("a1", "APPROVED")] }],
    ["an approval that was approved and later expired (decided_at kept)", { approvals: [APPR("a1", "EXPIRED", { decided_at: "2026-10-02T00:00:00Z" })] }],
    [
      "a channel that has an external campaign id",
      { channels: [{ id: "c1", tenant_id: "t1", master_campaign_id: M, channel: "FACEBOOK", status: "DRAFT", external_campaign_id: "ext-1" }] },
    ],
  ] as [string, Parameters<typeof seed>[0]][])("delete is REFUSED with no write at all (not even audit) when the campaign has %s", async (_n, over) => {
    make(seedWith(over));
    expect((await deleteCampaignAction(M)).error).toMatch(HISTORY);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(writes()).toEqual([]);
  });

  it("history of another campaign does not block this delete", async () => {
    make(seedWith({ extra: { prompter_conversions: [{ id: "y", tenant_id: "t1", master_campaign_id: "other" }] } }));
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(db.tables.prompter_master_campaigns).toHaveLength(0);
  });

  it("a row of ANOTHER tenant that references this campaign id is refused by the database function (fail closed: the cascade would touch another tenant's data)", async () => {
    make(seedWith({ extra: { prompter_conversions: [{ id: "x", tenant_id: "t2", master_campaign_id: M }] } }));
    expect((await deleteCampaignAction(M)).error).toMatch(HISTORY);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
  });

  it("an unreadable history check refuses the delete (fail closed), for every table", async () => {
    for (const table of ["prompter_conversions", "prompter_attributions", "prompter_marketing_metrics", "prompter_manual_ad_metrics", "prompter_channel_campaigns", "prompter_approvals"]) {
      make(seedWith());
      db = createFakeDb(db.tables, { failWhen: (c) => (c.table === table && c.op === "select" ? "boom" : null) });
      const r = await deleteCampaignAction(M);
      expect(r.error, table).toMatch(/tidak dapat diperiksa/);
      expect(db.tables.prompter_master_campaigns, table).toHaveLength(1);
      expect(db.log.filter((l) => l.op !== "select"), table).toEqual([]);
    }
  });

  it("manual metrics table missing in this database (production fact): the early check defers to the database function, which decides (B1)", async () => {
    const missing = { failWhen: (c: { table: string }) => (c.table === "prompter_manual_ad_metrics" ? 'relation "public.prompter_manual_ad_metrics" does not exist' : null) };
    // the function proves the manual-metrics migration is not installed -> deleted
    make(seedWith());
    db = createFakeDb(db.tables, missing);
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(db.tables.prompter_master_campaigns).toHaveLength(0);
    // the function cannot prove it (drift) -> schema_unknown: honest message, nothing deleted
    make(seedWith());
    db = createFakeDb(db.tables, missing);
    deleteRpc.schemaUnknown = "manual_metrics_drift";
    const r = await deleteCampaignAction(M);
    deleteRpc.schemaUnknown = null;
    expect(r.error).toMatch(/Hapus Draft dinonaktifkan sementara/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
  });

  it("audit intent is written BEFORE the delete and a failing audit refuses the delete (the RPC is never even called)", async () => {
    make(seedWith());
    db = createFakeDb(db.tables, { failWhen: (c) => (c.table === "prompter_audit_logs" && c.op === "insert" ? "rls" : null) });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/audit penghapusan tidak dapat ditulis/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(deleteRpc.calls).toEqual([]);

    make(seedWith());
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(db.tables.prompter_audit_logs.map((a) => a.action)).toEqual(["campaign.delete_requested", "campaign.deleted"]);
    expect(deleteRpc.calls).toHaveLength(1);
  });

  it("the function says not_draft (status changed after the read): reported, audited as delete_failed, nothing closed", async () => {
    make(seedWith({ approvals: [APPR("a1", "PENDING")] }));
    deleteRpc.beforeCall = () => bump({ status: "AWAITING_APPROVAL" });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/baru saja berubah status/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(db.tables.prompter_audit_logs.map((a) => a.action)).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "not_draft" });
  });

  it("history that appears AFTER the UX pre-check is caught atomically by the function: has_history, nothing deleted, audited", async () => {
    make(seedWith({ approvals: [APPR("a1", "PENDING")] }));
    deleteRpc.beforeCall = () => (db.tables.prompter_conversions ??= []).push({ id: "late", tenant_id: "t1", master_campaign_id: M });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(HISTORY);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(db.tables.prompter_conversions).toHaveLength(1);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "has_history:conversions" });
  });

  it("a Postgres error from the function is reported with the generic message, audited as delete_failed, and the campaign and its PENDING approval stay", async () => {
    make(seedWith({ approvals: [APPR("a1", "PENDING")] }));
    deleteRpc.failWith = { code: "XX000", message: "boom" };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Gagal menghapus campaign/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(db.tables.prompter_audit_logs.map((a) => a.action)).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "delete_error" });
  });

  it("the function refused by the database (42501) gives the honest 'temporarily unavailable' message, audits delete_failed and changes nothing", async () => {
    make(seedWith({ approvals: [APPR("a1", "PENDING")] }));
    deleteRpc.failWith = { code: "42501", message: "permission denied for function fn_delete_draft_campaign_atomic" };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Penghapusan campaign sementara tidak tersedia/);
    expect(r.error).not.toMatch(/Gagal menghapus campaign/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "delete_unavailable_permission_denied" });
  });

  it("the function is not installed in this database (migration not applied): refused with an honest message, nothing deleted (no fallback)", async () => {
    make(seedWith());
    deleteRpc.failWith = { code: "PGRST202", message: "Could not find the function public.fn_delete_draft_campaign_atomic in the schema cache" };
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/belum terpasang/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(db.tables.prompter_audit_logs[1].context).toEqual({ reason: "rpc_missing" });
  });

  it("the function's own audit insert fails: the whole transaction rolls back, nothing is deleted or closed, and the user is told it failed (no false success)", async () => {
    make(seedWith({ approvals: [APPR("a1", "PENDING")] }));
    const channelsBefore = db.tables.prompter_channel_campaigns.length;
    deleteRpc.auditFails = true;
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/Gagal menghapus campaign/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
    expect(db.tables.prompter_channel_campaigns).toHaveLength(channelsBefore);
    expect(db.tables.prompter_approvals[0].status).toBe("PENDING");
    expect(db.tables.prompter_audit_logs.map((a) => a.action)).toEqual(["campaign.delete_requested", "campaign.delete_failed"]);
    expect(db.tables.prompter_audit_logs.some((a) => a.action === "campaign.deleted")).toBe(false);
  });

  it("if even the delete_failed audit cannot be written, the answer says so (never silent)", async () => {
    make(seedWith());
    deleteRpc.failWith = { code: "XX000", message: "boom" };
    let audits = 0;
    db = createFakeDb(db.tables, { failWhen: (c) => (c.table === "prompter_audit_logs" && c.op === "insert" ? (++audits >= 2 ? "rls" : null) : null) });
    const r = await deleteCampaignAction(M);
    expect(r.error).toMatch(/audit kegagalan juga tidak dapat ditulis/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
  });

  it("two simultaneous deletes: exactly one wins, the other is told, one campaign row removed, one campaign.deleted audit row", async () => {
    make(seedWith());
    const [r1, r2] = await Promise.all([deleteCampaignAction(M), deleteCampaignAction(M)]);
    expect([r1.error, r2.error].filter((e) => e === null)).toHaveLength(1);
    expect([r1.error, r2.error].find((e) => e !== null)).toMatch(/tidak ditemukan|baru saja berubah|sudah dihapus/);
    expect(db.tables.prompter_master_campaigns).toHaveLength(0);
    expect(db.tables.prompter_audit_logs.filter((a) => a.action === "campaign.deleted")).toHaveLength(1);
    expect(deleteRpc.deletedCount()).toBe(1);
  });

  it("delete lands while a submit is between its approval INSERT and its slot reservation: no AWAITING campaign with a dead approval", async () => {
    make(seedWith());
    rpcHook = async () => {
      expect((await deleteCampaignAction(M)).error).toBeNull();
    };
    const r = await submitForApprovalAction(M);
    expect(r.error).toBeTruthy();
    expect(db.tables.prompter_master_campaigns).toHaveLength(0);
    // the function closes the PENDING approval the submit inserted (or submit's own rollback removed it): never PENDING
    expect(db.tables.prompter_approvals.filter((a) => a.status === "PENDING")).toEqual([]);
    expect(db.tables.prompter_audit_logs.map((a) => a.action)).toContain("campaign.deleted");
  });

  it("a REJECTED approval is decision history: the delete is refused and every approval is left as it was", async () => {
    make(seedWith({ approvals: [APPR("a1", "PENDING"), APPR("a2", "REJECTED", { decided_at: "2026-10-02T00:00:00Z" })] }));
    expect((await deleteCampaignAction(M)).error).toMatch(/disetujui atau ditolak/);
    expect(db.tables.prompter_approvals.map((a) => [a.id, a.status])).toEqual([["a1", "PENDING"], ["a2", "REJECTED"]]);
    expect(db.tables.prompter_master_campaigns).toHaveLength(1);
  });

  it("delete keeps approvals and audit rows: a PENDING one is closed IN THE SAME TRANSACTION, a never-decided EXPIRED one is untouched", async () => {
    make(seedWith({ approvals: [APPR("a1", "PENDING"), APPR("a3", "EXPIRED")] }));
    db.tables.prompter_audit_logs.push({ id: "old", tenant_id: "t1", action: "campaign.submitted_for_approval", resource_id: M });
    expect((await deleteCampaignAction(M)).error).toBeNull();
    expect(db.tables.prompter_approvals.map((a) => [a.id, a.status])).toEqual([["a1", "EXPIRED"], ["a3", "EXPIRED"]]);
    expect(db.tables.prompter_audit_logs.map((a) => a.action)).toEqual(["campaign.submitted_for_approval", "campaign.delete_requested", "campaign.deleted"]);
    // the action itself no longer updates approvals or writes the success audit: the function did both
    expect(db.log.filter((l) => l.op !== "select").map((l) => `${l.table}:${l.op}`)).toEqual(["prompter_audit_logs:insert"]);
    expect(db.tables.prompter_audit_logs[2].context).toMatchObject({ pending_closed: 1, pending_approval_ids: ["a1"] });
  });

  it("isDbPermissionDenied recognises SQLSTATE 42501 and the message, and nothing else", () => {
    expect(isDbPermissionDenied({ code: "42501", message: "x" })).toBe(true);
    expect(isDbPermissionDenied({ message: "permission denied for table t" })).toBe(true);
    expect(isDbPermissionDenied({ code: "23503", message: "fk violation" })).toBe(false);
    expect(isDbPermissionDenied(null)).toBe(false);
  });

  it("role helpers: edit = owner and marketing, delete = owner only (literal lists, mirrored by the UI)", () => {
    expect([...CAMPAIGN_EDIT_ROLES]).toEqual(["owner", "marketing"]);
    expect([...CAMPAIGN_DELETE_ROLES]).toEqual(["owner"]);
    expect(canEditCampaign("marketing")).toBe(true);
    expect(canDeleteCampaign("marketing")).toBe(false);
    expect(canDeleteCampaign("owner")).toBe(true);
    expect(canDeleteCampaign(undefined)).toBe(false);
  });
});
