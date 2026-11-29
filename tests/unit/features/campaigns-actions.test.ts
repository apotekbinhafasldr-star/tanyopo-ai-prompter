import { describe, expect, it, vi, beforeEach } from "vitest";

vi.mock("@/services/session", () => ({
  requireSessionContext: vi.fn(async () => ({ tenantId: "t1", userId: "u1", role: "owner" })),
}));

vi.mock("next/cache", () => ({ revalidatePath: vi.fn() }));

vi.mock("@/services/budget-guard", () => ({
  getOrCreateBudgetPolicy: vi.fn(async () => ({})),
  getMonthToDateSpend: vi.fn(async () => 0),
  checkBudgetGuard: vi.fn(() => ({ allowed: true, reason: null })),
}));

const { mirrorChannelCampaignStatusMock } = vi.hoisted(() => ({
  mirrorChannelCampaignStatusMock: vi.fn(async () => ({ ok: true, updated: 1, consistent: true })),
}));
vi.mock("@/services/channel-campaigns", () => ({
  syncChannelCampaigns: vi.fn(async () => undefined),
  readChannelAllocationRows: vi.fn(async () => ({
    ok: true,
    rows: [
      { id: "cc1", channel: "FACEBOOK", budgetPercentage: 50 },
      { id: "cc2", channel: "INSTAGRAM", budgetPercentage: 50 },
    ],
  })),
  mirrorChannelCampaignStatus: mirrorChannelCampaignStatusMock,
  transitionMasterCampaign: vi.fn(async () => "moved"),
  isMirrorConfirmed: (r: { ok: boolean; consistent: boolean }) => r.ok && r.consistent,
}));

/**
 * Builds a table-dispatching Supabase mock: `.from("prompter_master_campaigns")`
 * returns the campaign row via select().eq().eq().single(); `.from("prompter_approvals")`
 * supports both insert() and delete().eq().eq().eq().eq(); `.from("prompter_audit_logs")`
 * supports insert(). `.rpc()` is a separate top-level mock.
 */
function buildSupabase(opts: {
  campaign: { id: string; status: string; daily_budget: number | null; total_budget: number | null; currency: string };
  approvalInsertError?: { message: string; code?: string } | null;
  deleteResult?: { error: { message: string } | null; count?: number };
  rpcResult: { data: unknown; error: { message: string } | null };
}) {
  // The campaign needs complete active copy to be submittable (submit refuses a missing/blank headline, primary_text or cta).
  const campaignSingle = vi.fn(async () => ({
    data: { ai_proposal: { headline: "Judul", primary_text: "Teks utama", cta: "Pelajari" }, ...opts.campaign },
    error: null,
  }));
  const campaignEq2 = vi.fn(() => ({ single: campaignSingle }));
  const campaignEq1 = vi.fn(() => ({ eq: campaignEq2 }));
  const campaignSelect = vi.fn(() => ({ eq: campaignEq1 }));

  const approvalInsert = vi.fn(async () => ({ error: opts.approvalInsertError ?? null }));
  const deleteEq4 = vi.fn(async () => opts.deleteResult ?? { error: null, count: 1 });
  const deleteEq3 = vi.fn(() => ({ eq: deleteEq4 }));
  const deleteEq2 = vi.fn(() => ({ eq: deleteEq3 }));
  const deleteEq1 = vi.fn(() => ({ eq: deleteEq2 }));
  const approvalDelete = vi.fn(() => ({ eq: deleteEq1 }));

  const auditInsert = vi.fn(async () => ({ error: null }));

  const from = vi.fn((table: string) => {
    if (table === "prompter_master_campaigns") return { select: campaignSelect };
    if (table === "prompter_approvals") return { insert: approvalInsert, delete: approvalDelete };
    if (table === "prompter_audit_logs") return { insert: auditInsert };
    // Legacy landing-URL resolution at submission (product, then brand): this suite has neither.
    if (table === "prompter_products" || table === "prompter_brand_profiles") {
      const none = async () => ({ data: null, error: null });
      return { select: () => ({ eq: () => ({ maybeSingle: none, eq: () => ({ maybeSingle: none }) }) }) };
    }
    throw new Error(`unexpected table ${table}`);
  });

  const rpc = vi.fn(async () => opts.rpcResult);

  return { from, rpc, approvalInsert, approvalDelete, auditInsert };
}

vi.mock("@/lib/supabase/server", () => ({
  createClient: vi.fn(async () => currentSupabase),
}));

// eslint-disable-next-line @typescript-eslint/no-explicit-any
let currentSupabase: any;

import { submitForApprovalAction } from "@/features/campaigns/actions";

describe("submitForApprovalAction — Batch B9 P0-1/P2-2", () => {
  const draftCampaign = { id: "c1", status: "DRAFT", daily_budget: 100, total_budget: 1000, currency: "IDR" };

  beforeEach(() => {
    mirrorChannelCampaignStatusMock.mockClear();
  });

  it("the 5th consuming campaign on Starter succeeds — calls fn_reserve_active_campaign_slot and proceeds to sync/audit", async () => {
    currentSupabase = buildSupabase({
      campaign: draftCampaign,
      rpcResult: { data: [{ allowed: true, reason: null }], error: null },
    });

    const result = await submitForApprovalAction("c1");

    expect(result.error).toBeNull();
    expect(currentSupabase.rpc).toHaveBeenCalledWith("fn_reserve_active_campaign_slot", { p_campaign_id: "c1" });
    expect(mirrorChannelCampaignStatusMock).toHaveBeenCalledWith(expect.anything(), "t1", "c1", "SUBMIT");
    expect(currentSupabase.auditInsert).toHaveBeenCalled();
  });

  it("a mirror that updated rows but is NOT consistent (e.g. zero rows moved, rows still DRAFT) is not success", async () => {
    currentSupabase = buildSupabase({
      campaign: draftCampaign,
      rpcResult: { data: [{ allowed: true, reason: null }], error: null },
    });
    mirrorChannelCampaignStatusMock.mockResolvedValueOnce({ ok: true, updated: 0, consistent: false });

    const result = await submitForApprovalAction("c1");

    expect(result.error).toMatch(/BELUM selesai/);
    expect(currentSupabase.auditInsert).not.toHaveBeenCalled();
  });

  it("a failed channel mirror is reported (no success, no audit), not retried and not hidden", async () => {
    currentSupabase = buildSupabase({
      campaign: draftCampaign,
      rpcResult: { data: [{ allowed: true, reason: null }], error: null },
    });
    mirrorChannelCampaignStatusMock.mockResolvedValueOnce({ ok: false, updated: 0, consistent: false });

    const result = await submitForApprovalAction("c1");

    expect(result.error).toMatch(/BELUM selesai.*status channel tidak terkonfirmasi/);
    expect(mirrorChannelCampaignStatusMock).toHaveBeenCalledTimes(1);
    expect(currentSupabase.auditInsert).not.toHaveBeenCalled();
  });

  it("the 6th consuming campaign is rejected (CAMPAIGN_LIMIT_REACHED) and the orphaned PENDING approval row is deleted", async () => {
    currentSupabase = buildSupabase({
      campaign: draftCampaign,
      rpcResult: { data: [{ allowed: false, reason: "CAMPAIGN_LIMIT_REACHED" }], error: null },
    });

    const result = await submitForApprovalAction("c1");

    expect(result.error).toMatch(/batas jumlah campaign aktif/i);
    expect(currentSupabase.approvalDelete).toHaveBeenCalled();
    expect(mirrorChannelCampaignStatusMock).not.toHaveBeenCalled();
  });

  it("never attempts the reservation RPC for a campaign that isn't DRAFT (rejected before reaching the atomic check)", async () => {
    currentSupabase = buildSupabase({
      campaign: { ...draftCampaign, status: "AWAITING_APPROVAL" },
      rpcResult: { data: [{ allowed: true, reason: null }], error: null },
    });

    const result = await submitForApprovalAction("c1");

    expect(result.error).toMatch(/sudah diajukan/i);
    expect(currentSupabase.rpc).not.toHaveBeenCalled();
  });

  describe("Approval Guard v2: honest errors and a checked rollback", () => {
    const base = {
      campaign: draftCampaign,
      rpcResult: { data: [{ allowed: true, reason: null }], error: null },
    };

    it.each([
      ["the unique index (second submit)", { code: "23505", message: 'duplicate key value violates unique constraint "prompter_approvals_one_active_launch"' }, /sudah diajukan sebelumnya/],
      ["a guard refusal for incomplete copy", { code: "P0001", message: "approval_copy_incomplete" }, /Teks iklan belum lengkap/],
      ["a guard refusal for a campaign that left DRAFT", { code: "P0001", message: "approval_campaign_status" }, /berstatus Draft/],
      ["a guard refusal for a role", { code: "42501", message: "approval_role" }, /tidak diizinkan/],
    ])("%s is reported with its own message and the reservation is never attempted", async (_n, approvalInsertError, expected) => {
      currentSupabase = buildSupabase({ ...base, approvalInsertError });
      const result = await submitForApprovalAction("c1");
      expect(result.error).toMatch(expected);
      expect(currentSupabase.rpc).not.toHaveBeenCalled();
    });

    it("an unknown insert error keeps the generic message", async () => {
      currentSupabase = buildSupabase({ ...base, approvalInsertError: { message: "connection reset" } });
      expect((await submitForApprovalAction("c1")).error).toBe("Gagal mengajukan campaign untuk persetujuan.");
    });

    it("rollback of a failed reservation removes exactly one PENDING row and the message stays the plain reservation message", async () => {
      currentSupabase = buildSupabase({ ...base, rpcResult: { data: [{ allowed: false, reason: "CAMPAIGN_LIMIT_REACHED" }], error: null } });
      const result = await submitForApprovalAction("c1");
      expect(result.error).toMatch(/batas jumlah campaign aktif/i);
      expect(result.error).not.toMatch(/belum dapat ditarik/);
      expect(currentSupabase.approvalDelete).toHaveBeenCalledWith({ count: "exact" });
    });

    it.each([
      ["matched zero rows (a refused delete is silent)", { error: null, count: 0 }],
      ["failed with an error", { error: { message: "boom" } }],
      ["returned no count at all (unavailable count is NOT success)", { error: null }],
      ["matched more than one row", { error: null, count: 2 }],
    ])("rollback that %s is reported, not hidden", async (_n, deleteResult) => {
      currentSupabase = buildSupabase({ ...base, rpcResult: { data: [{ allowed: false, reason: "CAMPAIGN_LIMIT_REACHED" }], error: null }, deleteResult });
      const result = await submitForApprovalAction("c1");
      expect(result.error).toMatch(/batas jumlah campaign aktif/i);
      expect(result.error).toMatch(/approval PENDING yang gagal belum dapat ditarik otomatis/);
    });
  });
});
