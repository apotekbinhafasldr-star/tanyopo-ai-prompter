import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { readFileSync, readdirSync, statSync } from "node:fs";
import path from "node:path";

/**
 * Kill-switch for the public, no-login demo's LIVE (billed) AI (lib/demo/ai-switch.ts). Fail-closed: only the exact
 * string "true" enables it. These tests call the server actions DIRECTLY (as a script posting to the action would, with a
 * valid demo session), never through the UI, and assert on the real cost/DB edges: the model router and the service-role
 * RPC. Everything else (rate limiter, cap logic) is the real code.
 */
const { routerMock, rpcMock, adminMock, sessionMock } = vi.hoisted(() => ({
  routerMock: vi.fn(),
  rpcMock: vi.fn(),
  adminMock: vi.fn(),
  sessionMock: vi.fn(),
}));

vi.mock("@/lib/ai/router", () => ({ routeStructuredGeneration: routerMock }));
vi.mock("@/lib/supabase/admin", () => ({ createAdminClient: () => adminMock() }));
vi.mock("@/lib/demo/is-demo-request", () => ({ getDemoSession: sessionMock }));

import { generateDemoBlueprintAction, generateDemoContentAction } from "@/features/demo/ai-actions";
import { isDemoAiEnabled } from "@/lib/demo/ai-switch";
import { DEMO_BLUEPRINT_FALLBACK, DEMO_CONTENT_FALLBACK, DEMO_PRODUCTS } from "@/lib/demo/dataset";
import { __resetRateLimitStateForTests } from "@/lib/rate-limit";

const PRODUCT_ID = DEMO_PRODUCTS[0].id;
const VALID_SESSION = { sessionId: "session-killswitch", issuedAt: 1, expiresAt: 2 };

function setFlag(value: string | undefined) {
  vi.unstubAllEnvs();
  if (value === undefined) {
    delete process.env.DEMO_AI_ENABLED;
  } else {
    vi.stubEnv("DEMO_AI_ENABLED", value);
  }
}

beforeEach(() => {
  __resetRateLimitStateForTests();
  routerMock.mockReset();
  rpcMock.mockReset();
  adminMock.mockReset();
  sessionMock.mockReset();
  sessionMock.mockResolvedValue(VALID_SESSION);
  adminMock.mockReturnValue({ rpc: rpcMock });
  rpcMock.mockResolvedValue({ data: [{ allowed: true, used_count: 1 }], error: null });
  routerMock.mockImplementation(async (taskClass: string) => ({
    data:
      taskClass === "STRATEGY"
        ? { ...DEMO_BLUEPRINT_FALLBACK, summary: "LIVE" }
        : { caption: "LIVE", hashtags: ["a", "b", "c"] },
    provider: "openai",
    model: "m",
    tokensInput: 1,
    tokensOutput: 1,
    fallbackUsed: false,
  }));
});

afterEach(() => {
  vi.unstubAllEnvs();
  delete process.env.DEMO_AI_ENABLED;
});

const NOT_EXACTLY_TRUE: Array<string | undefined> = [
  undefined,
  "",
  "false",
  "FALSE",
  "TRUE",
  "True",
  " true",
  "true ",
  "\ttrue",
  "true\n",
  "1",
  "yes",
  "on",
  "enabled",
  "truee",
  "tru",
];

describe("isDemoAiEnabled — fail-closed parsing", () => {
  it("is true only for the exact string \"true\"", () => {
    setFlag("true");
    expect(isDemoAiEnabled()).toBe(true);
    for (const value of NOT_EXACTLY_TRUE) {
      setFlag(value);
      expect(isDemoAiEnabled(), JSON.stringify(value)).toBe(false);
    }
  });
});

describe("direct action calls with a VALID demo session while the switch is off (no UI)", () => {
  for (const value of NOT_EXACTLY_TRUE) {
    it(`flag ${JSON.stringify(value)}: canned result, zero model calls, zero DB access, cookie never read`, async () => {
      setFlag(value);

      const blueprint = await generateDemoBlueprintAction(PRODUCT_ID);
      const content = await generateDemoContentAction(PRODUCT_ID);

      expect(blueprint).toEqual({ ...DEMO_BLUEPRINT_FALLBACK, simulated: true, aiDisabled: true });
      expect(content).toEqual({ ...DEMO_CONTENT_FALLBACK.body, simulated: true, aiDisabled: true });
      expect(routerMock).not.toHaveBeenCalled();
      expect(adminMock).not.toHaveBeenCalled();
      expect(rpcMock).not.toHaveBeenCalled();
      expect(sessionMock).not.toHaveBeenCalled();
    });
  }

  it("an unknown product id does not change that", async () => {
    setFlag(undefined);
    const result = await generateDemoBlueprintAction("../../not-a-product");
    expect(result.simulated).toBe(true);
    expect(routerMock).not.toHaveBeenCalled();
    expect(rpcMock).not.toHaveBeenCalled();
  });
});

describe("concurrency while the switch is off", () => {
  it("300 parallel direct calls across both actions and many sessions: zero model calls, zero DB access", async () => {
    setFlag(undefined);
    let n = 0;
    sessionMock.mockImplementation(async () => ({ ...VALID_SESSION, sessionId: `s-${n++ % 40}` }));

    const calls = Array.from({ length: 300 }, (_, i) =>
      i % 2 === 0 ? generateDemoBlueprintAction(PRODUCT_ID) : generateDemoContentAction(PRODUCT_ID),
    );
    const results = await Promise.all(calls);

    expect(results.every((r) => r.simulated === true && r.aiDisabled === true)).toBe(true);
    expect(routerMock).toHaveBeenCalledTimes(0);
    expect(adminMock).toHaveBeenCalledTimes(0);
    expect(rpcMock).toHaveBeenCalledTimes(0);
  });

  it("parallel calls with each non-enabling value: still zero model calls", async () => {
    const calls: Array<Promise<unknown>> = [];
    for (const value of NOT_EXACTLY_TRUE) {
      setFlag(value);
      for (let i = 0; i < 10; i += 1) {
        calls.push(generateDemoBlueprintAction(PRODUCT_ID), generateDemoContentAction(PRODUCT_ID));
      }
    }
    await Promise.all(calls);
    expect(routerMock).toHaveBeenCalledTimes(0);
    expect(rpcMock).toHaveBeenCalledTimes(0);
  });

  it("turning the switch off stops calls immediately, even for a session that was already using live AI", async () => {
    setFlag("true");
    expect((await generateDemoBlueprintAction(PRODUCT_ID)).simulated).toBe(false);
    expect(routerMock).toHaveBeenCalledTimes(1);

    setFlag("false");
    await Promise.all([generateDemoBlueprintAction(PRODUCT_ID), generateDemoContentAction(PRODUCT_ID)]);
    expect(routerMock).toHaveBeenCalledTimes(1);
    expect(rpcMock).toHaveBeenCalledTimes(1);
  });
});

describe("positive control: the test is not vacuous (switch exactly \"true\")", () => {
  it("both actions reach the model through the existing session, burst and DB cap path", async () => {
    setFlag("true");
    const blueprint = await generateDemoBlueprintAction(PRODUCT_ID);
    const content = await generateDemoContentAction(PRODUCT_ID);

    expect(blueprint.simulated).toBe(false);
    expect(blueprint.aiDisabled).toBeUndefined();
    expect(content.simulated).toBe(false);
    expect(routerMock).toHaveBeenCalledTimes(2);
    expect(rpcMock).toHaveBeenCalledTimes(2);
    expect(rpcMock).toHaveBeenCalledWith("fn_consume_demo_ai_usage", expect.objectContaining({ p_session_id: VALID_SESSION.sessionId }));
  });

  it("without a demo session it still serves canned content and does not call the model", async () => {
    setFlag("true");
    sessionMock.mockResolvedValue(null);
    const result = await generateDemoBlueprintAction(PRODUCT_ID);
    expect(result.simulated).toBe(true);
    expect(result.aiDisabled).toBeUndefined();
    expect(routerMock).not.toHaveBeenCalled();
  });

  it("existing burst limiter still holds under concurrency within one instance (2 per session per minute)", async () => {
    setFlag("true");
    await Promise.all(Array.from({ length: 40 }, () => generateDemoBlueprintAction(PRODUCT_ID)));
    expect(routerMock).toHaveBeenCalledTimes(2);
    expect(rpcMock).toHaveBeenCalledTimes(2);
  });
});

/** Source guards: the switch cannot silently be bypassed by a new caller or a reordered check. */
const root = path.resolve(__dirname, "../../..");
function executable(source: string): string {
  return source.replace(/\/\*[\s\S]*?\*\//g, "").replace(/^\s*\/\/.*$/gm, "");
}
function walk(dir: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir)) {
    if (entry === "node_modules" || entry === ".next" || entry.startsWith(".")) continue;
    const full = path.join(dir, entry);
    if (statSync(full).isDirectory()) walk(full, out);
    else if (/\.(ts|tsx|mjs)$/.test(entry)) out.push(full);
  }
  return out;
}

describe("source guards", () => {
  const actionsSource = executable(readFileSync(path.join(root, "features/demo/ai-actions.ts"), "utf-8"));

  it("in every demo action the switch check comes before the session, the cap/DB check and the model call", () => {
    const bodies = actionsSource.split(/export async function /).slice(1);
    expect(bodies.length).toBe(2);
    for (const body of bodies) {
      const flag = body.indexOf("isDemoAiEnabled()");
      expect(flag, body.slice(0, 40)).toBeGreaterThan(-1);
      expect(flag).toBeLessThan(body.indexOf("getDemoSession()"));
      expect(flag).toBeLessThan(body.indexOf("checkAndConsumeDemoAiUsage("));
      expect(flag).toBeLessThan(body.indexOf("routeStructuredGeneration("));
    }
  });

  it("the switch reads only DEMO_AI_ENABLED, compares to the exact string, and never touches DEMO_SESSION_SECRET", () => {
    const source = executable(readFileSync(path.join(root, "lib/demo/ai-switch.ts"), "utf-8"));
    expect(source).toMatch(/process\.env\.DEMO_AI_ENABLED === "true"/);
    expect(source).not.toMatch(/DEMO_SESSION_SECRET/);
    expect(source).not.toMatch(/\|\||\?\?/);
  });

  it("no other application code can reach the model router: only the demo actions and the tenant job runner call it", () => {
    const allowed = new Set(["features/demo/ai-actions.ts", "services/ai-jobs.ts", "lib/ai/router.ts"]);
    const offenders: string[] = [];
    for (const dir of ["app", "features", "lib", "services", "components", "netlify"]) {
      for (const file of walk(path.join(root, dir))) {
        const rel = path.relative(root, file).split(path.sep).join("/");
        if (allowed.has(rel)) continue;
        if (/routeStructuredGeneration\s*\(|new\s+(OpenAIProvider|AnthropicProvider)\s*\(/.test(executable(readFileSync(file, "utf-8")))) {
          offenders.push(rel);
        }
      }
    }
    expect(offenders).toEqual([]);
  });

  it("no app/api route imports the AI router, providers or the tenant AI job runner", () => {
    const offenders = walk(path.join(root, "app/api")).filter((file) =>
      /@\/lib\/ai\/|@\/services\/ai-jobs/.test(executable(readFileSync(file, "utf-8"))),
    );
    expect(offenders.map((f) => path.relative(root, f))).toEqual([]);
  });

  it("the UI only reports the state (aiDisabled); it holds no enforcement", () => {
    for (const file of ["features/demo/blueprint-generator.tsx", "features/demo/content-generator.tsx"]) {
      const source = executable(readFileSync(path.join(root, file), "utf-8"));
      expect(source).toMatch(/result\.aiDisabled/);
      expect(source).not.toMatch(/DEMO_AI_ENABLED|process\.env/);
    }
  });

  it(".env.example documents the flag with an empty value (off)", () => {
    expect(readFileSync(path.join(root, ".env.example"), "utf-8")).toMatch(/^DEMO_AI_ENABLED=\s*$/m);
  });
});
