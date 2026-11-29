import { afterEach, describe, expect, it, vi } from "vitest";
import {
  evaluateInvite,
  INVITE_MAX_EMAILS,
  getInviteGateMode,
  isEmailInvited,
  isInviteGateActive,
  isUserInvited,
  normalizeInviteEmail,
  parseInviteEmails,
} from "@/lib/access/invite-gate";

afterEach(() => {
  vi.unstubAllEnvs();
});

function gate(active: string | undefined, list: string | undefined) {
  if (active === undefined) vi.stubEnv("LINOE_INVITE_ONLY", "");
  else vi.stubEnv("LINOE_INVITE_ONLY", active);
  if (list === undefined) vi.stubEnv("LINOE_INVITE_EMAILS", "");
  else vi.stubEnv("LINOE_INVITE_EMAILS", list);
}

const many = (n: number) => Array.from({ length: n }, (_, i) => `user${i}@example.test`).join(",");

describe("parseInviteEmails", () => {
  it("trims, lower-cases and de-duplicates", () => {
    const r = parseInviteEmails("  A@Example.test , a@example.TEST,b@example.test ");
    expect(r.ok).toBe(true);
    if (r.ok) expect([...r.emails].sort()).toEqual(["a@example.test", "b@example.test"]);
  });

  it("ignores empty segments (trailing or double commas)", () => {
    const r = parseInviteEmails("a@example.test,, ,b@example.test,");
    expect(r.ok && r.emails.size).toBe(2);
  });

  it.each([[undefined], [null], [""], ["   "], [",,,"]])("rejects an empty list: %j", (raw) => {
    expect(parseInviteEmails(raw as string | null | undefined)).toEqual({ ok: false, reason: "empty" });
  });

  it("accepts exactly the maximum and rejects one more", () => {
    expect(parseInviteEmails(many(INVITE_MAX_EMAILS)).ok).toBe(true);
    expect(parseInviteEmails(many(INVITE_MAX_EMAILS + 1))).toEqual({ ok: false, reason: "too_many" });
  });

  it("counts distinct addresses, so duplicates do not push a list over the limit", () => {
    expect(parseInviteEmails(`${many(INVITE_MAX_EMAILS)},USER0@example.test`).ok).toBe(true);
  });

  it.each([["not-an-email"], ["a@b"], ["*@example.test"], ["@example.test"], ["a b@example.test"], ["a@example.test;b@example.test"]])(
    "one malformed entry invalidates the whole list: %s",
    (bad) => {
      expect(parseInviteEmails(`ok@example.test,${bad}`)).toEqual({ ok: false, reason: "invalid_entry" });
    },
  );
});

describe("normalizeInviteEmail", () => {
  it("is exact: no dot or plus folding", () => {
    expect(normalizeInviteEmail("A.B+x@Example.test ")).toBe("a.b+x@example.test");
  });
  it.each([[null], [undefined], [42], [""], ["   "]])("returns null for %j", (v) => {
    expect(normalizeInviteEmail(v)).toBeNull();
  });
});

describe("isInviteGateActive", () => {
  it("only unset, empty and exactly 'false' leave the app open; 'true' is on", () => {
    for (const v of ["", "false"]) {
      vi.stubEnv("LINOE_INVITE_ONLY", v);
      expect(getInviteGateMode()).toBe("off");
      expect(isInviteGateActive()).toBe(false);
    }
    vi.stubEnv("LINOE_INVITE_ONLY", "true");
    expect(getInviteGateMode()).toBe("on");
    expect(isInviteGateActive()).toBe(true);
  });

  it.each(["TRUE", "True", "1", "yes", "on", "off", " ", " true", "true ", "false ", "FALSE", "False", "0", "no", "tru", "enabled"])(
    "invalid flag value %j is treated as ACTIVE (fail-closed), never as off",
    (v) => {
      vi.stubEnv("LINOE_INVITE_ONLY", v);
      expect(getInviteGateMode()).toBe("invalid_flag");
      expect(isInviteGateActive()).toBe(true);
    },
  );
});

describe("gate off (flag not 'true'): behaviour unchanged", () => {
  it.each([[undefined], [""], ["false"]])("allows anyone, even with no list (flag=%j)", (flag) => {
    gate(flag, undefined);
    expect(isEmailInvited("stranger@example.test")).toBe(true);
    expect(isEmailInvited(null)).toBe(true);
    expect(isUserInvited({ email: "stranger@example.test", email_confirmed_at: null })).toBe(true);
    expect(evaluateInvite(null)).toEqual({ allowed: true, reason: "gate_off" });
  });

  it.each(["TRUE", "True", "1", "yes", " ", " true", "off"])(
    "invalid flag %j denies EVERYONE, even a listed, confirmed address",
    (flag) => {
      gate(flag, "founder@example.test");
      const confirmed = { email: "founder@example.test", email_confirmed_at: "2026-11-29T00:00:00Z" };
      expect(isEmailInvited("founder@example.test")).toBe(false);
      expect(isUserInvited(confirmed)).toBe(false);
      expect(evaluateInvite(confirmed, { requireConfirmed: true })).toEqual({ allowed: false, reason: "flag_invalid" });
    },
  );

  it("ignores a garbage list while off", () => {
    gate("false", "garbage");
    expect(isEmailInvited("stranger@example.test")).toBe(true);
  });
});

describe("gate on: allow / deny matrix", () => {
  it("allows a listed address and denies an unlisted one", () => {
    gate("true", "a@example.test,b@example.test");
    expect(isEmailInvited("a@example.test")).toBe(true);
    expect(isEmailInvited("c@example.test")).toBe(false);
  });

  it("is case-insensitive on both sides", () => {
    gate("true", "Founder@Example.TEST");
    expect(isEmailInvited("FOUNDER@example.test")).toBe(true);
    expect(isEmailInvited("  founder@example.test ")).toBe(true);
  });

  it("is an exact match: no wildcard, domain, dot or plus tricks", () => {
    gate("true", "a.b@example.test");
    expect(isEmailInvited("ab@example.test")).toBe(false);
    expect(isEmailInvited("a.b+tag@example.test")).toBe(false);
    expect(isEmailInvited("a.b@sub.example.test")).toBe(false);
    expect(isEmailInvited("xa.b@example.test")).toBe(false);
    expect(isEmailInvited("a.b@example.test.evil.test")).toBe(false);
    gate("true", "*@example.test");
    expect(isEmailInvited("a@example.test")).toBe(false);
  });

  it.each([[null], [undefined], [""], ["   "]])("denies a missing address: %j", (v) => {
    gate("true", "a@example.test");
    expect(isEmailInvited(v)).toBe(false);
  });

  it("a session needs a CONFIRMED e-mail as well", () => {
    gate("true", "a@example.test");
    expect(isUserInvited({ email: "a@example.test", email_confirmed_at: null })).toBe(false);
    expect(isUserInvited({ email: "a@example.test" })).toBe(false);
    expect(isUserInvited({ email: "a@example.test", email_confirmed_at: "2026-11-29T00:00:00Z" })).toBe(true);
    // Only email_confirmed_at counts: a generic confirmed_at (e.g. phone/other identity) does not.
    expect(
      isUserInvited({ email: "a@example.test", confirmed_at: "2026-11-29T00:00:00Z" } as Parameters<typeof isUserInvited>[0]),
    ).toBe(false);
    expect(isUserInvited({ email: "x@example.test", email_confirmed_at: "2026-11-29T00:00:00Z" })).toBe(false);
    expect(isUserInvited(null)).toBe(false);
  });
});

describe("gate on: fail-closed (everyone denied, Founder included)", () => {
  const confirmed = { email: "founder@example.test", email_confirmed_at: "2026-11-29T00:00:00Z" };

  it.each([
    ["unset list", undefined],
    ["empty list", ""],
    ["blank list", "   "],
    ["only commas", ",,"],
    ["over the limit", many(INVITE_MAX_EMAILS + 1)],
    ["malformed entry", "founder@example.test,oops"],
  ])("denies all with %s", (_label, list) => {
    gate("true", list);
    expect(isEmailInvited("founder@example.test")).toBe(false);
    expect(isUserInvited(confirmed)).toBe(false);
    expect(evaluateInvite(confirmed, { requireConfirmed: true })).toMatchObject({ allowed: false });
  });

  it("reports list_invalid so the stage log can tell it apart", () => {
    gate("true", "");
    expect(evaluateInvite(confirmed)).toEqual({ allowed: false, reason: "list_invalid" });
  });

  it("denies (never throws) when evaluating the subject throws", () => {
    gate("true", "founder@example.test");
    const hostile = {
      get email(): string {
        throw new Error("boom");
      },
    };
    expect(() => evaluateInvite(hostile)).not.toThrow();
    expect(evaluateInvite(hostile)).toEqual({ allowed: false, reason: "error" });
  });
});
