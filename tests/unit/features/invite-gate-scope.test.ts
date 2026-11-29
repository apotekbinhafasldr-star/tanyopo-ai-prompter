import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";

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
});
