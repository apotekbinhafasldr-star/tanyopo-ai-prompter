import { describe, expect, it } from "vitest";
import { checkCampaignCountry, checkCampaignFlight, checkEarlyLaunchInputs, mayLaunchOnMeta } from "@/lib/campaigns/campaign-input-checks";

const NOW = new Date("2026-11-28T00:00:00Z");

describe("checkCampaignCountry (F-03)", () => {
  it("refuses an empty country when a budget is entered (paid intent), never defaults", () => {
    for (const country of ["", "   ", null, undefined]) {
      const r = checkCampaignCountry({ country, paidIntent: true });
      expect(r.ok).toBe(false);
      if (!r.ok) expect(r.message).toMatch(/Negara target wajib diisi/);
    }
  });

  it("allows an empty country for a strategy without budget", () => {
    expect(checkCampaignCountry({ country: "", paidIntent: false })).toEqual({ ok: true });
  });

  it("accepts a name or an ISO alpha-2 code and refuses an unknown value", () => {
    expect(checkCampaignCountry({ country: "Indonesia", paidIntent: true })).toEqual({ ok: true });
    expect(checkCampaignCountry({ country: "id", paidIntent: true })).toEqual({ ok: true });
    expect(checkCampaignCountry({ country: "Negeri Antah Berantah", paidIntent: false }).ok).toBe(false);
    expect(checkCampaignCountry({ country: "ZZ", paidIntent: true }).ok).toBe(false);
  });
});

describe("checkCampaignFlight (Meta: daily_budget needs duration > 24 h; lifetime/total needs an end)", () => {
  it("refuses 1 day for a Meta channel and for an undecided (AI-picked) channel list", () => {
    for (const channels of [["FACEBOOK"], ["INSTAGRAM", "SEO"], [], undefined]) {
      const r = checkCampaignFlight({ channels, durationDays: 1, totalBudget: null, now: NOW });
      expect(r.ok).toBe(false);
      if (!r.ok) expect(r.message).toMatch(/2 sampai 365/);
    }
  });

  it("refuses a total budget without a duration for Meta", () => {
    const r = checkCampaignFlight({ channels: ["FACEBOOK"], durationDays: undefined, totalBudget: 500000, now: NOW });
    expect(r.ok).toBe(false);
    if (!r.ok) expect(r.message).toMatch(/Budget total memerlukan durasi/);
  });

  it("accepts 2 days, and no duration without a total budget", () => {
    expect(checkCampaignFlight({ channels: ["FACEBOOK"], durationDays: 2, totalBudget: 500000, now: NOW })).toEqual({ ok: true });
    expect(checkCampaignFlight({ channels: ["FACEBOOK"], durationDays: undefined, totalBudget: null, now: NOW })).toEqual({ ok: true });
  });

  it("does not apply the Meta rule to non-Meta channels", () => {
    expect(checkCampaignFlight({ channels: ["TIKTOK", "X"], durationDays: 1, totalBudget: 1000, now: NOW })).toEqual({ ok: true });
  });

  it("mayLaunchOnMeta", () => {
    expect(mayLaunchOnMeta(["TIKTOK"])).toBe(false);
    expect(mayLaunchOnMeta(["FACEBOOK"])).toBe(true);
    expect(mayLaunchOnMeta([])).toBe(true);
  });
});

describe("checkEarlyLaunchInputs: organik tidak diblokir, berbayar tetap divalidasi", () => {
  it("tanpa budget: tanpa negara dan durasi 1 hari tetap lolos (campaign organik)", () => {
    expect(checkEarlyLaunchInputs({ targetCountry: "", durationDays: 1, channels: ["FACEBOOK"], now: NOW })).toBeNull();
    expect(checkEarlyLaunchInputs({ targetCountry: undefined, dailyBudget: 0, totalBudget: 0, now: NOW })).toBeNull();
  });

  it("tanpa budget tetapi negara diisi dan tidak dikenal: tetap ditolak", () => {
    expect(checkEarlyLaunchInputs({ targetCountry: "Negeri Antah Berantah", now: NOW })).toMatch(/./);
  });

  it("berbayar: negara kosong ditolak; durasi 1 hari ditolak; budget total tanpa durasi ditolak", () => {
    expect(checkEarlyLaunchInputs({ targetCountry: "", dailyBudget: 50000, now: NOW })).toMatch(/Negara target wajib diisi/);
    expect(checkEarlyLaunchInputs({ targetCountry: "Indonesia", dailyBudget: 50000, durationDays: 1, channels: ["FACEBOOK"], now: NOW })).toMatch(/2 sampai 365/);
    expect(checkEarlyLaunchInputs({ targetCountry: "Indonesia", totalBudget: 500000, channels: ["FACEBOOK"], now: NOW })).toMatch(/Budget total memerlukan durasi/);
  });

  it("berbayar: durasi 7/14/30/custom 2 dan negara Indonesia lolos", () => {
    for (const durationDays of [7, 14, 30, 2]) {
      expect(checkEarlyLaunchInputs({ targetCountry: "Indonesia", dailyBudget: 50000, totalBudget: 5000000, durationDays, channels: ["FACEBOOK"], now: NOW })).toBeNull();
    }
  });
});
