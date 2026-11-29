import { spawnSync } from "node:child_process";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { pgEnabled } from "./fixture";
import { resolvePgConfig } from "./pg-env";

/**
 * DBH2 tenants guard (supabase/migrations/20261129160000_tenants_protected_columns_guard.sql, OBSERVE; ENFORCE stage in supabase/staged).
 *
 * Runs the SQL harness supabase/tests/tenants-guard/run-local.sh (baseline exploits, OBSERVE, ENFORCE, 10 protected + 23 free columns one by one,
 * service_role / owner role / SECURITY DEFINER positives, RLS, rollbacks, prechecks G0-G5 and E1-E3, drift, negative controls) inside this job so
 * CI proves the migration without a new workflow job (ci.yml is on the tools side of the prod-pipeline separation rule and may not change in a
 * PR that adds a migration). The harness builds its OWN scratch databases (tg_*) on the same throw-away server with a 33-column MODEL of
 * public.tenants; it never touches linoe_pg_test. pg-env refuses anything that could be a shared or production database before the harness
 * starts, and run-local.sh refuses non-local hosts and credential variables again. CI runs PostgreSQL 16 here; production is 17.6 (UNKNOWN: not
 * rehearsed on 17.6, PostgREST or a real JWT; nothing in the guard is version specific beyond plpgsql basics).
 */
describe.skipIf(!pgEnabled)("tenants guard SQL harness", () => {
  it("passes (baseline, OBSERVE, ENFORCE, rollbacks, prechecks, drift, negative controls)", () => {
    const cfg = resolvePgConfig();
    const script = path.resolve(__dirname, "../../../supabase/tests/tenants-guard/run-local.sh");
    const run = spawnSync("bash", [script], {
      encoding: "utf8",
      timeout: 240_000,
      env: { ...process.env, PGHOST: cfg.host, PGPORT: cfg.port, PGUSER: cfg.user, PGPASSWORD: cfg.password, PGDATABASE: cfg.database },
    });
    const out = `${run.stdout}\n${run.stderr}`;
    expect(out, out).toContain("ALL TENANTS GUARD CHECKS PASSED");
    expect(out).not.toMatch(/^FAIL/m);
    expect(run.status).toBe(0);
  }, 250_000);
});
