import { spawnSync } from "node:child_process";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { pgEnabled } from "./fixture";
import { resolvePgConfig } from "./pg-env";

/**
 * Approval Guard v2 (supabase/migrations/20261128220000_prompter_approval_guard_v2.sql).
 *
 * Runs the SQL harness supabase/tests/approval-guard/run-local.sh (>= 22 negative, >= 8 positive, 4 concurrency scenarios, rollback, negative
 * controls) inside this job so CI proves the migration without a new workflow job (ci.yml is on the tools side of the prod-pipeline separation
 * rule and may not change in a PR that adds a migration). The harness creates its OWN scratch databases (ag_a, ag_c, ag_r, ag_n) on the same
 * throw-away server; it never touches linoe_pg_test and builds prompter_approvals from the real phase 2 migration. pg-env refuses anything that
 * could be a shared or production database before the harness starts, and run-local.sh refuses non-local hosts and credential variables again.
 * CI runs PostgreSQL 16 here; production is 17.6 (nothing in the migration is version specific beyond built-in sha256, PostgreSQL 11+).
 */
describe.skipIf(!pgEnabled)("approval guard SQL harness", () => {
  it("passes (matrix, concurrency, rollback, negative controls)", () => {
    const cfg = resolvePgConfig();
    const script = path.resolve(__dirname, "../../../supabase/tests/approval-guard/run-local.sh");
    const run = spawnSync("bash", [script], {
      encoding: "utf8",
      timeout: 240_000,
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", PGHOST: cfg.host, PGPORT: cfg.port, PGUSER: cfg.user, PGPASSWORD: cfg.password, PGDATABASE: cfg.database },
    });
    const out = `${run.stdout}\n${run.stderr}`;
    expect(out, out).toContain("ALL APPROVAL GUARD CHECKS PASSED");
    expect(out).not.toMatch(/^FAIL/m);
    expect(run.status).toBe(0);
  }, 250_000);
});
