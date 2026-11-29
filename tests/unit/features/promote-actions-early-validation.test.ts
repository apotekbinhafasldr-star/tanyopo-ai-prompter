import { readFileSync } from "node:fs";
import { beforeEach, describe, expect, it, vi } from "vitest";

// Semua efek samping di-mock: asersi inti adalah pemanggilan NOL ke sesi, klien DB, runAiJob/kuota, dan INSERT.
const redirect = vi.fn();
const requireSessionContext = vi.fn();
const createClient = vi.fn();
const runAiJob = vi.fn();
const syncChannelCampaigns = vi.fn();
const getTenantChannelPerformance = vi.fn();

vi.mock("next/navigation", () => ({ redirect: (...a: unknown[]) => redirect(...a) }));
vi.mock("@/services/session", () => ({ requireSessionContext: (...a: unknown[]) => requireSessionContext(...a) }));
vi.mock("@/lib/supabase/server", () => ({ createClient: (...a: unknown[]) => createClient(...a) }));
vi.mock("@/services/ai-jobs", () => ({ runAiJob: (...a: unknown[]) => runAiJob(...a) }));
vi.mock("@/services/channel-campaigns", () => ({ syncChannelCampaigns: (...a: unknown[]) => syncChannelCampaigns(...a) }));
vi.mock("@/services/channel-performance", () => ({
  getTenantChannelPerformance: (...a: unknown[]) => getTenantChannelPerformance(...a),
}));

import { generateCampaignDraftAction, generateQuickCampaignDraftAction } from "@/features/promote/actions";

const PRODUCT = "11111111-1111-4111-8111-111111111111";

function form(fields: Record<string, string | string[]>): FormData {
  const fd = new FormData();
  fd.set("productId", PRODUCT);
  fd.set("objective", "INCREASE_SALES");
  // Form asli selalu mengirim kolom teks (kosong bila tidak diisi); FormData.get() atas kolom absen = null dan ditolak skema.
  for (const k of ["targetCountry", "targetRegion", "targetCity", "audienceNotes", "startDate"]) fd.set(k, "");
  for (const [k, v] of Object.entries(fields)) {
    if (Array.isArray(v)) v.forEach((x) => fd.append(k, x));
    else fd.set(k, v);
  }
  return fd;
}

function expectNothingTouched() {
  expect(requireSessionContext).not.toHaveBeenCalled();
  expect(createClient).not.toHaveBeenCalled();
  expect(runAiJob).not.toHaveBeenCalled();
  expect(syncChannelCampaigns).not.toHaveBeenCalled();
  expect(getTenantChannelPerformance).not.toHaveBeenCalled();
  expect(redirect).not.toHaveBeenCalled();
}

beforeEach(() => {
  vi.clearAllMocks();
});

const actions = [
  ["wizard lengkap", generateCampaignDraftAction],
  ["Quick Promote", generateQuickCampaignDraftAction],
] as const;

describe.each(actions)("%s: input tidak valid ditolak sebelum sesi, kuota/AI, dan INSERT", (_name, action) => {
  it("budget terisi tanpa negara", async () => {
    const r = await action({ error: null }, form({ dailyBudget: "50000", targetCountry: "", durationDays: "7", channels: ["FACEBOOK"] }));
    expect(r.error).toMatch(/Negara target wajib diisi/);
    expectNothingTouched();
  });

  it("negara terisi tetapi tidak dikenal", async () => {
    const r = await action({ error: null }, form({ dailyBudget: "50000", targetCountry: "Atlantis Raya", durationDays: "7", channels: ["FACEBOOK"] }));
    expect(r.error).toBeTruthy();
    expectNothingTouched();
  });

  it("negara tidak dikenal ditolak juga tanpa budget", async () => {
    const r = await action({ error: null }, form({ targetCountry: "Atlantis Raya", channels: ["TIKTOK"] }));
    expect(r.error).toBeTruthy();
    expectNothingTouched();
  });

  it("durasi 1 hari dengan budget harian di channel Meta", async () => {
    const r = await action({ error: null }, form({ dailyBudget: "50000", targetCountry: "Indonesia", durationDays: "1", channels: ["INSTAGRAM"] }));
    expect(r.error).toMatch(/2 sampai 365/);
    expectNothingTouched();
  });

  it("budget total tanpa durasi di channel Meta", async () => {
    const r = await action({ error: null }, form({ totalBudget: "500000", targetCountry: "Indonesia", channels: ["FACEBOOK"] }));
    expect(r.error).toMatch(/Budget total memerlukan durasi/);
    expectNothingTouched();
  });
});

describe.each(actions)("%s: aturan Meta tidak membatasi campaign organik atau non-Meta", (_name, action) => {
  // Input valid dilanjutkan melewati pemeriksaan awal; titik berhenti dibuat sendiri (sesi gagal) agar tidak ada efek nyata.
  beforeEach(() => {
    requireSessionContext.mockRejectedValue(new Error("STOP_AFTER_EARLY_CHECK"));
  });

  it("organik (tanpa budget) tanpa negara dan tanpa durasi lolos pemeriksaan awal", async () => {
    await expect(action({ error: null }, form({ targetCountry: "", channels: ["TIKTOK"] }))).rejects.toThrow("STOP_AFTER_EARLY_CHECK");
    expect(requireSessionContext).toHaveBeenCalledTimes(1);
    expect(runAiJob).not.toHaveBeenCalled();
  });

  it("organik di channel Meta dengan durasi 1 hari tidak ditolak", async () => {
    await expect(action({ error: null }, form({ targetCountry: "", durationDays: "1", channels: ["FACEBOOK"] }))).rejects.toThrow("STOP_AFTER_EARLY_CHECK");
  });

  it("berbayar di channel non-Meta: durasi 1 hari tidak dibatasi aturan Meta", async () => {
    await expect(
      action({ error: null }, form({ dailyBudget: "50000", targetCountry: "Indonesia", durationDays: "1", channels: ["TIKTOK"] })),
    ).rejects.toThrow("STOP_AFTER_EARLY_CHECK");
  });
});

describe("urutan statis di actions.ts", () => {
  const src = readFileSync("features/promote/actions.ts", "utf8");
  const bodyOf = (name: string) => {
    const start = src.indexOf(`export async function ${name}`);
    const next = src.indexOf("export async function", start + 10);
    return src.slice(start, next === -1 ? undefined : next);
  };
  it.each(["generateCampaignDraftAction", "generateQuickCampaignDraftAction"])("%s: pemeriksaan awal mendahului sesi, klien, runAiJob, dan INSERT", (fn) => {
    const body = bodyOf(fn);
    const early = body.indexOf("checkEarlyLaunchInputs(");
    expect(early).toBeGreaterThan(-1);
    for (const marker of ["requireSessionContext()", "createClient()", "runAiJob(", ".insert("]) {
      const at = body.indexOf(marker);
      expect(at, `${fn}: ${marker}`).toBeGreaterThan(early);
    }
  });
});
