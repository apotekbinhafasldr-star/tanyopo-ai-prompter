import { describe, expect, it } from "vitest";
import { checkEarlyLaunchInputs } from "@/lib/campaigns/campaign-input-checks";
import {
  LINOE_MAX_DURATION_DAYS,
  META_MIN_DURATION_DAYS_FOR_DAILY_BUDGET,
  checkDurationForSubmit,
  checkDurationInput,
  metaDurationRuleApplies,
} from "@/lib/campaigns/duration-rules";
import { quickPromoteSchema, promoteWizardSchema } from "@/schemas/campaign";

const NOW = new Date("2026-11-28T00:00:00Z");
const PRODUCT = "11111111-1111-4111-8111-111111111111";
const VALUES = ["", "0", "1", "2", "7", "14", "30", "365", "366", "2.5", "-3", "abc"];
type Ctx = { name: string; daily: string; total: string; channels: string[] };
const CONTEXTS: Ctx[] = [
  { name: "organik, tanpa channel", daily: "", total: "", channels: [] },
  { name: "organik, Facebook", daily: "", total: "", channels: ["FACEBOOK"] },
  { name: "berbayar harian, TikTok", daily: "50000", total: "", channels: ["TIKTOK"] },
  { name: "berbayar harian, Meta", daily: "50000", total: "", channels: ["FACEBOOK"] },
  { name: "berbayar harian, tanpa channel (AI memilih)", daily: "50000", total: "", channels: [] },
  { name: "berbayar total, Instagram", daily: "", total: "500000", channels: ["INSTAGRAM"] },
  { name: "berbayar total, TikTok", daily: "", total: "500000", channels: ["TIKTOK"] },
];

/** Verdict the server gives for the same input: schema (both actions) AND the early launch check. */
function serverAccepts(value: string, c: Ctx, schema: "quick" | "wizard"): boolean {
  const base = {
    productId: PRODUCT,
    objective: "INCREASE_SALES",
    channels: c.channels.length ? c.channels : schema === "wizard" ? ["TIKTOK"] : undefined,
    targetCountry: "Indonesia",
    dailyBudget: c.daily || undefined,
    totalBudget: c.total || undefined,
    durationDays: value || undefined,
  };
  const parsed = (schema === "quick" ? quickPromoteSchema : promoteWizardSchema).safeParse(base);
  if (!parsed.success) return false;
  const d = parsed.data;
  return (
    checkEarlyLaunchInputs({
      targetCountry: d.targetCountry,
      dailyBudget: d.dailyBudget,
      totalBudget: d.totalBudget,
      durationDays: d.durationDays,
      channels: c.channels,
      now: NOW,
    }) === null
  );
}

describe("aturan durasi: UI (fungsi bersama) selaras dengan server untuk tabel nilai x konteks", () => {
  for (const c of CONTEXTS) {
    for (const v of VALUES) {
      it(`${c.name}: durasi "${v}"`, () => {
        const ui = checkDurationForSubmit({ raw: v, dailyBudget: c.daily, totalBudget: c.total, channels: c.channels });
        expect(ui.ok, "UI vs server (Quick Promote)").toBe(serverAccepts(v, c, "quick"));
        // Wizard lengkap mewajibkan channel; jalankan hanya bila konteks punya channel.
        if (c.channels.length) expect(ui.ok, "UI vs server (wizard lengkap)").toBe(serverAccepts(v, c, "wizard"));
      });
    }
  }
});

describe("aturan minimum Meta hanya untuk iklan berbayar yang bisa ke Meta", () => {
  const check = (raw: string, paidIntent: boolean, channels: string[]) => checkDurationInput({ raw, paidIntent, channels });
  it("organik: 1 hari diterima, di channel apa pun", () => {
    expect(check("1", false, []).ok).toBe(true);
    expect(check("1", false, ["FACEBOOK"]).ok).toBe(true);
  });
  it("berbayar non-Meta (TikTok): 1 hari diterima", () => {
    expect(check("1", true, ["TIKTOK"]).ok).toBe(true);
  });
  it("berbayar Meta atau channel belum dipilih: 1 hari ditolak, pesan menyebut Meta dan 2 hari", () => {
    for (const ch of [["FACEBOOK"], ["INSTAGRAM"], []]) {
      const r = check("1", true, ch);
      expect(r.ok).toBe(false);
      if (!r.ok) {
        expect(r.reason).toBe("meta_min");
        expect(r.message).toMatch(/Meta/);
        expect(r.message).toMatch(/2 hari/);
      }
    }
  });
  it("pesan batas 365 menyebutnya batas LINOE, bukan Meta", () => {
    const r = check("366", false, []);
    expect(r.ok).toBe(false);
    if (!r.ok) {
      expect(r.message).toMatch(/LINOE/);
      expect(r.message).not.toMatch(/Meta/);
    }
  });
  it("metaDurationRuleApplies", () => {
    expect(metaDurationRuleApplies({ paidIntent: false, channels: ["FACEBOOK"] })).toBe(false);
    expect(metaDurationRuleApplies({ paidIntent: true, channels: ["TIKTOK"] })).toBe(false);
    expect(metaDurationRuleApplies({ paidIntent: true, channels: [] })).toBe(true);
  });
  it("konstanta bersama bernilai sama dengan yang dipakai server", () => {
    expect(META_MIN_DURATION_DAYS_FOR_DAILY_BUDGET).toBe(2);
    expect(LINOE_MAX_DURATION_DAYS).toBe(365);
  });
});

import { readFileSync } from "node:fs";
describe("kedua UI memakai sumber aturan bersama, tanpa angka batas ditulis ulang", () => {
  for (const f of ["features/promote/quick-promote-wizard.tsx", "features/promote/promote-wizard.tsx"]) {
    it(f, () => {
      const src = readFileSync(f, "utf8");
      expect(src).toContain("@/lib/campaigns/duration-rules");
      expect(src).toContain("checkDurationForSubmit(");
      expect(src).not.toMatch(/max=\{365\}|min=\{2\}/);
    });
  }
});
