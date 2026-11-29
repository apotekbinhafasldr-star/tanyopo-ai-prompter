/**
 * SINGLE source of the campaign-duration rules, shared by the server (meta-flight.ts, campaign-input-checks.ts,
 * schemas/campaign.ts) and both Promote UIs (Quick Promote and the full wizard). Pure: only imports the import-free meta-flight constants; no env, no network.
 *
 * Three layers, kept apart on purpose:
 *  1. LINOE input contract (every campaign, organic or paid): a whole number of days from 1 to 365.
 *     The 365 ceiling is LINOE's own limit, NOT a Meta rule (Meta's Marketing API docs read on 2026-11-28 state no
 *     maximum: UNVERIFIED as a Meta limit).
 *  2. OFFICIAL Meta rule, applied ONLY to a paid launch that may go to Meta (Facebook/Instagram, or no channel chosen
 *     yet): `daily_budget` is "allowed only for ad sets with a duration ... longer than 24 hours" (developers.facebook.com,
 *     Ad Campaign reference, read 2026-11-28), so the minimum is 2 whole days.
 *  3. Never applied to organic campaigns (no budget) or to non-Meta channels.
 */

import { LINOE_MAX_DURATION_DAYS, META_MIN_DURATION_DAYS_FOR_DAILY_BUDGET } from "@/lib/campaigns/meta-flight";

export { LINOE_MAX_DURATION_DAYS, META_MIN_DURATION_DAYS_FOR_DAILY_BUDGET };
export const LINOE_MIN_DURATION_DAYS = 1;

const META_CHANNELS: readonly string[] = ["FACEBOOK", "INSTAGRAM"];

/** True when Meta can be one of the campaign's channels: an explicit Meta channel, or no choice yet (AI picks). */
export function mayLaunchOnMeta(channels: readonly string[] | undefined | null): boolean {
  if (!channels || channels.length === 0) return true;
  return channels.some((c) => META_CHANNELS.includes(c));
}

/** Meta's minimum applies only to a paid launch (a daily or total budget was entered) that may go to Meta. */
export function metaDurationRuleApplies(input: { paidIntent: boolean; channels: readonly string[] | undefined | null }): boolean {
  return input.paidIntent && mayLaunchOnMeta(input.channels);
}

export type DurationInputCheck =
  | { ok: true; days: number | null }
  | { ok: false; reason: "format" | "range" | "meta_min"; message: string };

/**
 * Same parsing as the server schema (`z.coerce.number().int()`): Number(raw). Empty/blank = not set (always allowed here;
 * "total budget needs a duration" is a separate, Meta-paid-only rule in checkCampaignFlight).
 */
export function checkDurationInput(input: {
  raw: string | number | null | undefined;
  paidIntent: boolean;
  channels: readonly string[] | undefined | null;
}): DurationInputCheck {
  const text = typeof input.raw === "number" ? String(input.raw) : (input.raw ?? "").trim();
  if (text.length === 0) return { ok: true, days: null };
  const n = Number(text);
  if (!Number.isInteger(n)) {
    return { ok: false, reason: "format", message: "Durasi harus bilangan bulat (tanpa desimal), 1 sampai 365 hari." };
  }
  if (n < LINOE_MIN_DURATION_DAYS || n > LINOE_MAX_DURATION_DAYS) {
    return {
      ok: false,
      reason: "range",
      message: "Durasi harus 1 sampai 365 hari (batas 365 hari adalah batas LINOE).",
    };
  }
  if (n < META_MIN_DURATION_DAYS_FOR_DAILY_BUDGET && metaDurationRuleApplies(input)) {
    return {
      ok: false,
      reason: "meta_min",
      message:
        "Untuk iklan berbayar di Meta, durasi minimal 2 hari: Meta hanya menerima budget harian untuk durasi lebih dari 24 jam. Pilih durasi 2 hari atau lebih.",
    };
  }
  return { ok: true, days: n };
}

const TOTAL_BUDGET_NEEDS_DURATION =
  "Budget total memerlukan durasi campaign agar pengeluaran harian bisa dibatasi (Meta mewajibkan end_time untuk budget total/lifetime). Isi durasi atau kosongkan budget total.";

/**
 * What the UI asks before letting the person continue: the duration value itself plus the one cross-field rule
 * (a total budget on a Meta-capable paid launch needs a duration). Mirrors checkEarlyLaunchInputs/the schema on the
 * server for the duration, so the UI neither accepts what the server refuses nor refuses what it accepts.
 */
export function checkDurationForSubmit(input: {
  raw: string | number | null | undefined;
  dailyBudget: string | number | null | undefined;
  totalBudget: string | number | null | undefined;
  channels: readonly string[] | undefined | null;
}): DurationInputCheck {
  const positive = (v: string | number | null | undefined) => {
    const n = typeof v === "number" ? v : Number((v ?? "").toString().trim() === "" ? 0 : v);
    return Number.isFinite(n) && n > 0;
  };
  const paidIntent = positive(input.dailyBudget) || positive(input.totalBudget);
  const result = checkDurationInput({ raw: input.raw, paidIntent, channels: input.channels });
  if (!result.ok) return result;
  if (result.days === null && positive(input.totalBudget) && mayLaunchOnMeta(input.channels)) {
    return { ok: false, reason: "meta_min", message: TOTAL_BUDGET_NEEDS_DURATION };
  }
  return result;
}
