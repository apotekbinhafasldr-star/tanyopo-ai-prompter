import { spawnSync } from "node:child_process";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { pgEnabled } from "./fixture";
import { resolvePgConfig } from "./pg-env";

/**
 * Paket B (supabase/migrations/20261130180000_prompter_atomic_delete_draft_campaign.sql): runs the SQL harness
 * supabase/tests/atomic-delete-draft/run-local.sh inside this job so CI proves the function without a new workflow job (ci.yml is on
 * the tools side of the prod-pipeline separation rule). The harness builds its OWN scratch databases (add_full, add_early and clones)
 * on the same throw-away server from a Supabase stub + the REAL repo migrations; it never touches linoe_pg_test. pg-env refuses
 * anything that could be a shared or production database before the harness starts, and run-local.sh refuses non-local hosts and
 * credential variables again. Covers: grants (anon/authenticated 42501, service_role), outcomes, history, schema states (B1),
 * Approval Guard v2 absent and present, real two-session races (metrics, conversions, manual metrics, submit, approve/reject,
 * approval insert, busy), negative controls and rollback.
 * CI runs PostgreSQL 16 here; production is 17.x (a local PostgreSQL 17 run is logged in docs/package-b/SANDBOX_LOG.txt).
 */
describe.skipIf(!pgEnabled)("atomic delete draft SQL harness", () => {
  it("passes (grants, outcomes, history, schema, guard v2, concurrency, negative controls, rollback)", () => {
    const cfg = resolvePgConfig();
    const script = path.resolve(__dirname, "../../../supabase/tests/atomic-delete-draft/run-local.sh");
    const run = spawnSync("bash", [script], {
      encoding: "utf8",
      timeout: 840_000,
      env: { ...process.env, PGHOST: cfg.host, PGPORT: cfg.port, PGUSER: cfg.user, PGPASSWORD: cfg.password, PGDATABASE: cfg.database },
    });
    const out = `${run.stdout}\n${run.stderr}`;
    expect(out, out).toContain("ALL ATOMIC DELETE DRAFT CHECKS PASSED");
    expect(out).not.toMatch(/^FAIL/m);
    expect(run.status).toBe(0);
  }, 900_000);
});
