import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("next/navigation", () => ({
  redirect: vi.fn((url: string) => {
    throw new Error(`REDIRECT:${url}`);
  }),
}));
vi.mock("next/headers", () => ({ headers: vi.fn(async () => new Headers()) }));
vi.mock("@/lib/rate-limit", () => ({
  checkRateLimit: vi.fn(() => ({ allowed: true })),
  getClientIp: vi.fn(() => "127.0.0.1"),
}));

const { signUpMock, getUserMock, fromMock, rpcMock } = vi.hoisted(() => ({
  signUpMock: vi.fn(),
  getUserMock: vi.fn(),
  fromMock: vi.fn(),
  rpcMock: vi.fn(),
}));

vi.mock("@/lib/supabase/server", () => ({
  createClient: vi.fn(async () => ({
    auth: { signUp: signUpMock, getUser: getUserMock, signOut: vi.fn(async () => ({ error: null })) },
    from: fromMock,
    rpc: rpcMock,
  })),
}));

import { registerAction } from "@/features/auth/actions";
import { requireSessionContext } from "@/services/session";
import { completeOnboardingAction, skipOnboardingAction } from "@/features/onboarding/actions";
import { checkRateLimit } from "@/lib/rate-limit";
import { INVITE_DENIED_MESSAGE } from "@/lib/access/invite-gate";

const CONFIRMED_AT = "2026-11-29T00:00:00Z";
const INVITED = "invited@example.test";
const STRANGER = "stranger@example.test";

function gateOn(list = `${INVITED},other@example.test`) {
  vi.stubEnv("LINOE_INVITE_ONLY", "true");
  vi.stubEnv("LINOE_INVITE_EMAILS", list);
}

function registerForm(email: string) {
  const fd = new FormData();
  fd.set("acceptLegal", "on");
  fd.set("nama", "Budi");
  fd.set("namaUsaha", "Toko Budi");
  fd.set("email", email);
  fd.set("password", "password123");
  return fd;
}

function onboardingForm() {
  const fd = new FormData();
  fd.set("brandName", "Toko Budi");
  fd.set("countryCode", "ID");
  fd.set("language", "id");
  fd.set("timezone", "Asia/Jakarta");
  fd.set("currency", "IDR");
  fd.set("businessCategory", "SERVICE");
  fd.set("whatDoYouSell", "Jasa desain");
  fd.set("primaryGoal", "GET_LEADS");
  return fd;
}

async function expectRedirect(promise: Promise<unknown>, to: string) {
  await expect(promise).rejects.toThrow(`REDIRECT:${to}`);
}

let warnSpy: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
  signUpMock.mockReset();
  getUserMock.mockReset();
  fromMock.mockReset();
  rpcMock.mockReset();
  vi.mocked(checkRateLimit).mockClear();
  warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});
});

afterEach(() => {
  vi.unstubAllEnvs();
  warnSpy.mockRestore();
});

describe("registerAction + invite gate (server-side, no UI involved)", () => {
  beforeEach(() => {
    getUserMock.mockResolvedValue({ data: { user: null } });
  });

  it("rejects an address that is not invited: signUp is never called, fixed message, rate limit consumed first", async () => {
    gateOn();
    const result = await registerAction({ error: null }, registerForm(STRANGER));

    expect(result.error).toBe(INVITE_DENIED_MESSAGE);
    expect(result.info).toBeUndefined();
    expect(result.existingAccount).toBeUndefined();
    expect(signUpMock).not.toHaveBeenCalled();
    expect(checkRateLimit).toHaveBeenCalledTimes(1);
  });

  it("gives the same answer for an address that may or may not have an account (no enumeration)", async () => {
    gateOn();
    const a = await registerAction({ error: null }, registerForm("never-seen@example.test"));
    const b = await registerAction({ error: null }, registerForm("maybe-existing@example.test"));
    expect(a.error).toBe(b.error);
    expect(signUpMock).not.toHaveBeenCalled();
  });

  it("lets an invited address through to signUp, case-insensitively", async () => {
    gateOn();
    signUpMock.mockResolvedValue({ data: { user: { identities: [{}] }, session: null }, error: null });
    const result = await registerAction({ error: null }, registerForm("INVITED@Example.TEST"));

    expect(signUpMock).toHaveBeenCalledTimes(1);
    expect(result.error).toBeNull();
    expect(result.info).toMatch(/cek email/i);
  });

  it.each([
    ["empty list", ""],
    ["more than 10", Array.from({ length: 11 }, (_, i) => `u${i}@example.test`).join(",")],
    ["malformed entry", `${INVITED},broken`],
  ])("fails closed with %s: even the listed address is refused", async (_l, list) => {
    gateOn(list);
    const result = await registerAction({ error: null }, registerForm(INVITED));
    expect(result.error).toBe(INVITE_DENIED_MESSAGE);
    expect(signUpMock).not.toHaveBeenCalled();
  });

  it("fails closed when the flag is on and the list variable is missing", async () => {
    vi.stubEnv("LINOE_INVITE_ONLY", "true");
    vi.stubEnv("LINOE_INVITE_EMAILS", "");
    const result = await registerAction({ error: null }, registerForm(INVITED));
    expect(result.error).toBe(INVITE_DENIED_MESSAGE);
    expect(signUpMock).not.toHaveBeenCalled();
  });

  it.each(["True", "1", "yes", " "])("invalid flag %j: registration is refused for everyone, signUp not called", async (flag) => {
    vi.stubEnv("LINOE_INVITE_ONLY", flag);
    vi.stubEnv("LINOE_INVITE_EMAILS", INVITED);
    const result = await registerAction({ error: null }, registerForm(INVITED));
    expect(result.error).toBe(INVITE_DENIED_MESSAGE);
    expect(signUpMock).not.toHaveBeenCalled();
  });

  it("flag not set: behaves exactly as before, any address reaches signUp", async () => {
    signUpMock.mockResolvedValue({ data: { user: { identities: [{}] }, session: null }, error: null });
    const result = await registerAction({ error: null }, registerForm(STRANGER));
    expect(signUpMock).toHaveBeenCalledTimes(1);
    expect(result.error).toBeNull();
  });

  it("never logs the e-mail address", async () => {
    gateOn();
    await registerAction({ error: null }, registerForm(STRANGER));
    const logged = JSON.stringify(warnSpy.mock.calls);
    expect(logged).toContain("invite_denied");
    expect(logged).not.toContain("stranger");
    expect(logged).not.toContain("example.test");
  });
});

describe("requireSessionContext + invite gate", () => {
  it("redirects an unlisted (but signed-in, confirmed) user to /akses-undangan before any data query", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: { id: "u2", email: STRANGER, email_confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(requireSessionContext(), "/akses-undangan");
    expect(fromMock).not.toHaveBeenCalled();
  });

  it("redirects a listed address whose e-mail is not confirmed", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: { id: "u3", email: INVITED, email_confirmed_at: null } } });
    await expectRedirect(requireSessionContext({ allowIncompleteOnboarding: true }), "/akses-undangan");
    expect(fromMock).not.toHaveBeenCalled();
  });

  it("redirects everybody when the list is empty (fail-closed)", async () => {
    gateOn("");
    getUserMock.mockResolvedValue({ data: { user: { id: "u4", email: INVITED, email_confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(requireSessionContext(), "/akses-undangan");
  });

  it("still sends a signed-out visitor to /login", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: null } });
    await expectRedirect(requireSessionContext(), "/login");
  });

  it("passes a listed, confirmed user through to the normal flow (profile lookup runs)", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: { id: "u5", email: "Invited@EXAMPLE.test", email_confirmed_at: CONFIRMED_AT } } });
    const chain = { select: vi.fn().mockReturnThis(), eq: vi.fn().mockReturnThis(), single: vi.fn(async () => ({ data: null, error: { message: "x" } })) };
    fromMock.mockReturnValue(chain);
    await expectRedirect(requireSessionContext(), "/session-error");
    expect(fromMock).toHaveBeenCalledWith("user_profiles");
  });

  it.each(["True", "1", "yes", " "])("invalid flag %j redirects even a listed, confirmed user", async (flag) => {
    vi.stubEnv("LINOE_INVITE_ONLY", flag);
    vi.stubEnv("LINOE_INVITE_EMAILS", INVITED);
    getUserMock.mockResolvedValue({ data: { user: { id: "u12", email: INVITED, email_confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(requireSessionContext(), "/akses-undangan");
    expect(fromMock).not.toHaveBeenCalled();
  });

  it("a generic confirmed_at without email_confirmed_at is not enough", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: { id: "u13", email: INVITED, email_confirmed_at: null, confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(requireSessionContext(), "/akses-undangan");
  });

  it("flag off: an unlisted, unconfirmed user is not stopped by the gate (existing behaviour)", async () => {
    getUserMock.mockResolvedValue({ data: { user: { id: "u6", email: STRANGER, email_confirmed_at: null } } });
    const chain = { select: vi.fn().mockReturnThis(), eq: vi.fn().mockReturnThis(), single: vi.fn(async () => ({ data: null, error: { message: "x" } })) };
    fromMock.mockReturnValue(chain);
    await expectRedirect(requireSessionContext(), "/session-error");
  });
});

describe("onboarding actions + invite gate", () => {
  it("completeOnboardingAction: unlisted user is refused, nothing is written", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: { id: "u7", email: STRANGER, email_confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(completeOnboardingAction({ error: null }, onboardingForm()), "/akses-undangan");
    expect(rpcMock).not.toHaveBeenCalled();
    expect(fromMock).not.toHaveBeenCalled();
  });

  it("skipOnboardingAction: unlisted user is refused, nothing is written", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: { id: "u8", email: STRANGER, email_confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(skipOnboardingAction(), "/akses-undangan");
    expect(rpcMock).not.toHaveBeenCalled();
    expect(fromMock).not.toHaveBeenCalled();
  });

  it("fails closed with an empty list even for a listed address", async () => {
    gateOn("");
    getUserMock.mockResolvedValue({ data: { user: { id: "u9", email: INVITED, email_confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(skipOnboardingAction(), "/akses-undangan");
    expect(fromMock).not.toHaveBeenCalled();
  });

  it("a listed, confirmed user reaches the tenant lookup", async () => {
    gateOn();
    getUserMock.mockResolvedValue({ data: { user: { id: "u10", email: INVITED, email_confirmed_at: CONFIRMED_AT } } });
    rpcMock.mockResolvedValue({ data: null, error: { message: "x" } });
    const result = await completeOnboardingAction({ error: null }, onboardingForm());
    expect(rpcMock).toHaveBeenCalledWith("fn_current_tenant_id");
    expect(result.error).toMatch(/Gagal memuat data akun/);
  });

  it("invalid flag value refuses onboarding for everyone", async () => {
    vi.stubEnv("LINOE_INVITE_ONLY", "True");
    vi.stubEnv("LINOE_INVITE_EMAILS", INVITED);
    getUserMock.mockResolvedValue({ data: { user: { id: "u14", email: INVITED, email_confirmed_at: CONFIRMED_AT } } });
    await expectRedirect(skipOnboardingAction(), "/akses-undangan");
    expect(fromMock).not.toHaveBeenCalled();
  });

  it("flag off: reaches the tenant lookup for any signed-in user", async () => {
    getUserMock.mockResolvedValue({ data: { user: { id: "u11", email: STRANGER, email_confirmed_at: null } } });
    rpcMock.mockResolvedValue({ data: null, error: { message: "x" } });
    await completeOnboardingAction({ error: null }, onboardingForm());
    expect(rpcMock).toHaveBeenCalledWith("fn_current_tenant_id");
  });
});
