import { describe, expect, it } from "vitest";
import { readFileSync, readdirSync, statSync } from "node:fs";
import path from "node:path";
import { BUDGET_WRITE_ENABLED_PLATFORMS, isBudgetWritePlatformEnabled } from "@/lib/campaigns/external-budget-guard";

/**
 * Approval Guard v2, deployment safety (no database): while the migration is NOT applied (column guard_version missing, rows without guard)
 * every launch path must fail closed. This pins the facts that argument rests on:
 *  - guard_version is READ in exactly one place (the Meta launch) and written nowhere in application code (only the DB trigger writes it),
 *  - the launch checks it BEFORE the claim and BEFORE any connector is obtained,
 *  - an error while reading it (undefined column 42703 included) is a refusal, never skipped,
 *  - no platform may write a budget at all (S1 allowlist empty and frozen), so even a hole in the approval check could not reach a platform.
 */
const root = path.resolve(__dirname, "../../..");
const SKIP = new Set(["node_modules", ".next", "tests", "supabase", ".git"]);
function walk(dir: string, out: string[] = []): string[] {
  for (const e of readdirSync(dir)) {
    if (SKIP.has(e)) continue;
    const full = path.join(dir, e);
    if (statSync(full).isDirectory()) walk(full, out);
    else if (/\.(ts|tsx)$/.test(e)) out.push(path.relative(root, full));
  }
  return out;
}
const sources = ["app", "features", "lib", "types"].flatMap((d) => walk(path.join(root, d)));
const read = (f: string) => readFileSync(path.join(root, f), "utf-8");

describe("guard_version usage in application code", () => {
  it("is referenced only by the Meta launch, the copy guard and the generated row type", () => {
    const users = sources.filter((f) => read(f).includes("guard_version")).sort();
    expect(users).toEqual(["features/campaigns/launch-actions.ts", "lib/campaigns/copy-guard.ts", "types/database.ts"]);
  });

  it("is never written by the application (no insert/update payload names it)", () => {
    for (const f of ["features/campaigns/launch-actions.ts", "lib/campaigns/copy-guard.ts"]) {
      expect(read(f), f).not.toMatch(/guard_version\s*:\s*\d/);
      expect(read(f), f).not.toMatch(/\.(insert|update|upsert)\([^)]*guard_version/);
    }
  });

  it("the launch refuses on a read error (42703 gets its own message) and checks the proof before any connector is obtained", () => {
    const src = read("features/campaigns/launch-actions.ts");
    expect(src).toContain('approvalError.code === "42703"');
    expect(src.indexOf("if (approvalError) {")).toBeGreaterThan(0);
    expect(src.indexOf("if (approvalError) {")).toBeLessThan(src.indexOf("checkApprovalGuardVersion(approvalGuardVersion)"));
    const proof = src.indexOf("checkApprovalGuardVersion(approvalGuardVersion)");
    expect(proof).toBeGreaterThan(0);
    expect(src.indexOf('const approval = checkLaunchApproval(approvalRows)')).toBeGreaterThan(0);
    expect(proof).toBeLessThan(src.indexOf("const connector = getConnector(connectorPlatform)"));
    expect(proof).toBeLessThan(src.indexOf("await claimChannelCampaignLaunch("));
    expect(proof).toBeLessThan(src.indexOf('step = "createCreative"'));
    // NULL is never "safe": the check accepts only the number 2
    expect(read("lib/campaigns/copy-guard.ts")).toContain("guardVersion === 2");
  });
});

describe("S1 gate: with the allowlist empty no platform can launch, whatever the approval table says", () => {
  it("the allowlist is empty and frozen, and every connector platform is denied", () => {
    expect(BUDGET_WRITE_ENABLED_PLATFORMS).toEqual([]);
    expect(Object.isFrozen(BUDGET_WRITE_ENABLED_PLATFORMS)).toBe(true);
    for (const p of ["META", "TIKTOK", "X"] as const) expect(isBudgetWritePlatformEnabled(p)).toBe(false);
  });

  it("the launch consults the S1 allowlist before any approval or connector work", () => {
    const src = read("features/campaigns/launch-actions.ts");
    expect(src.indexOf("isBudgetWritePlatformEnabled(connectorPlatform)")).toBeLessThan(src.indexOf('.from("prompter_approvals")'));
    expect(src.indexOf("isBudgetWritePlatformEnabled(connectorPlatform)")).toBeLessThan(src.indexOf("const connector = getConnector(connectorPlatform)"));
  });
});
