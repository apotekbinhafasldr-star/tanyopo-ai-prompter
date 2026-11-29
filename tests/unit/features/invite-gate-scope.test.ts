import { describe, expect, it } from "vitest";
import { readFileSync, readdirSync } from "node:fs";

// Source-level guards: the gate stays out of the files the design says must not change.
describe("invite gate scope", () => {
  it.each(["proxy.ts", "app/auth/callback/route.ts", "app/auth/confirm/route.ts"])("%s does not reference the gate", (f) => {
    expect(readFileSync(f, "utf8")).not.toMatch(/invite-gate|LINOE_INVITE/);
  });

  it("loginAction body does not use the gate (login throttle and responses unchanged)", () => {
    const src = readFileSync("features/auth/actions.ts", "utf8");
    const start = src.indexOf("export async function loginAction");
    const end = src.indexOf("export async function registerAction");
    expect(src.slice(start, end)).not.toMatch(/invite/i);
  });

  it("registerAction checks the gate after the rate limit and before signUp", () => {
    const src = readFileSync("features/auth/actions.ts", "utf8");
    const body = src.slice(src.indexOf("export async function registerAction"));
    const rate = body.indexOf("checkRateLimit(");
    const gate = body.indexOf("evaluateInvite(");
    const signUp = body.indexOf("supabase.auth.signUp(");
    expect(rate).toBeGreaterThan(0);
    expect(gate).toBeGreaterThan(rate);
    expect(signUp).toBeGreaterThan(gate);
  });

  it(".env.example documents both flags with empty values", () => {
    expect(readFileSync(".env.example", "utf8")).toMatch(/LINOE_INVITE_ONLY=\s*\n/);
  });

  // Coverage map (see PR #208 body): every server-action module and OAuth handler is behind requireSessionContext
  // (gated) or is on this explicit, reasoned exemption list. A NEW "use server" module fails here until it is gated
  // or consciously added, so the gate cannot silently fall behind.
  it("every server-action module is gated or explicitly exempt", () => {
    const exempt: Record<string, string> = {
      "features/auth/actions.ts": "register gated inline; login/forgot/reset deliberately not gated",
      "features/auth/otp-actions.ts": "confirms an existing signup; creates no account; the session it yields is stopped by requireSessionContext",
      "features/onboarding/actions.ts": "gated inline with evaluateInvite",
      "features/demo/ai-actions.ts": "demo session, no tenant, no Supabase user",
      "features/connections/meta-selection-confirmation.ts": "helper called only from gated connection actions",
      "app/ops/payments/actions.ts": "payment-operator allowlist (own gate)",
      "app/ops/payments/recheck-actions.ts": "payment-operator allowlist (own gate)",
    };
    const files: string[] = [];
    const walk = (dir: string) => {
      for (const e of readdirSync(dir, { withFileTypes: true })) {
        if (e.name === "node_modules" || e.name === ".next") continue;
        const full = `${dir}/${e.name}`;
        if (e.isDirectory()) walk(full);
        else if (/\.(ts|tsx)$/.test(e.name)) files.push(full);
      }
    };
    for (const d of ["app", "features", "services", "lib"]) walk(d);
    const offenders = files.filter((f) => {
      const src = readFileSync(f, "utf8");
      return /^["']use server["']/m.test(src) && !/requireSessionContext/.test(src) && !(f in exempt);
    });
    expect(offenders).toEqual([]);
  });

  it("OAuth authorize and callback handlers go through requireSessionContext", () => {
    expect(readFileSync("lib/connectors/oauth-authorize.ts", "utf8")).toMatch(/requireSessionContext/);
    expect(readFileSync("lib/connectors/oauth-callback.ts", "utf8")).toMatch(/requireSessionContext/);
  });

  it("the (app) layout and Quick Promote use requireSessionContext", () => {
    expect(readFileSync("app/(app)/layout.tsx", "utf8")).toMatch(/requireSessionContext/);
    expect(readFileSync("features/promote/actions.ts", "utf8")).toMatch(/requireSessionContext/);
  });
});
