import { describe, expect, it } from "vitest";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";

/**
 * Paket B: static invariants of the atomic "delete a draft campaign" function (no database access; CODE class).
 * Behaviour of the SQL itself is proven on a throw-away PostgreSQL by supabase/tests/atomic-delete-draft/run-local.sh (SANDBOX class;
 * run in CI by tests/integration/pg/atomic-delete-draft-sql.test.ts, log of a local PostgreSQL 17 run in
 * docs/package-b/SANDBOX_LOG.txt); the contract between this SQL and the server code is pinned here and in
 * tests/unit/features/delete-draft-server.test.ts.
 */
const root = path.resolve(__dirname, "../../..");
const read = (f: string) => readFileSync(path.join(root, f), "utf-8");
const MIG = "supabase/migrations/20261130180000_prompter_atomic_delete_draft_campaign.sql";
const DOWN = "supabase/rollback/20261130180000_prompter_atomic_delete_draft_campaign.down.sql";
const code = (s: string) => s.split("\n").map((l) => l.replace(/--.*$/, "")).join("\n");
const flat = (s: string) => code(s).replace(/\s+/g, " ").toLowerCase();
const up = flat(read(MIG));
const down = flat(read(DOWN));

describe("Paket B migration: scope and shape", () => {
  it("is the newest migration, has a rollback outside supabase/migrations, and the SQL is byte-identical to the reviewed file", () => {
    expect(existsSync(path.join(root, MIG))).toBe(true);
    expect(existsSync(path.join(root, DOWN))).toBe(true);
    const files = readdirSync(path.join(root, "supabase/migrations")).sort();
    expect(files.at(-1)).toBe("20261130180000_prompter_atomic_delete_draft_campaign.sql");
    expect(files.some((f) => f.endsWith(".down.sql"))).toBe(false);
    expect(createHash("md5").update(readFileSync(path.join(root, MIG))).digest("hex")).toBe("156776d685becbb593d2583db431bda1");
  });

  it("explicit transaction with lock_timeout and statement_timeout (up and down)", () => {
    for (const [n, sql] of [["up", up], ["down", down]] as const) {
      expect(sql.trim(), n).toMatch(/^begin; set local lock_timeout = '3s'; set local statement_timeout = '10s';/);
      expect(sql.trim(), n).toMatch(/commit;$/);
    }
  });

  it("defines exactly one function with the contract signature, SECURITY DEFINER and a pinned search_path", () => {
    expect([...up.matchAll(/create or replace function ([a-z_.]+)\(/g)].map((m) => m[1])).toEqual(["public.fn_delete_draft_campaign_atomic"]);
    expect(up).toContain("p_tenant_id uuid, p_campaign_id uuid, p_actor_user_id uuid");
    expect(up).toContain("returns table(outcome text, detail text, pending_closed integer)");
    expect(up).toContain("security definer");
    expect(up).toContain("set search_path = pg_catalog, public, pg_temp as $$");
    // every catalog/system function call inside is schema-qualified or resolved from pg_catalog first
    expect(up).toContain("pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext(");
  });

  it("EXECUTE is revoked from public, anon and authenticated and granted to service_role ONLY; no table grant, no DELETE re-opened, no policy", () => {
    expect(up).toContain("revoke all on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) from public;");
    expect(up).toContain("revoke all on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) from anon, authenticated;");
    expect(up).toContain("grant execute on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) to service_role;");
    expect([...up.matchAll(/\bgrant\b[^;]*;/g)]).toHaveLength(1);
    expect(up).not.toMatch(/grant [^;]*\bon (table|all tables)/);
    expect(up).not.toMatch(/create policy|alter policy|drop policy|enable row level security|disable row level security/);
  });

  it("deletes only from the campaign tables, never from a finance, ledger, invoice or payment table", () => {
    expect([...up.matchAll(/delete from ([a-z_.]+)/g)].map((m) => m[1])).toEqual(["public.prompter_optimization_recommendations", "public.prompter_master_campaigns"]);
    expect([...up.matchAll(/\bupdate ([a-z_.]+) /g)].map((m) => m[1])).toEqual(["public.prompter_approvals"]);
    expect([...up.matchAll(/insert into ([a-z_.]+)/g)].map((m) => m[1])).toEqual(["public.prompter_audit_logs"]);
    expect(up).not.toMatch(/acct_|invoice|payment|finance|billing|subscription|truncate|drop table|alter table|create table|create trigger/);
  });

  it("the only dynamic SQL is ONE read of the migration ledger with %I identifiers and a bound parameter", () => {
    expect([...up.matchAll(/(?<!grant )\bexecute\b/g)]).toHaveLength(1);
    expect(up).toContain("execute format('select exists (select 1 from %i.%i s where s.version::text = $1)', 'supabase_migrations', 'schema_migrations') into v_ledger using '20261018160000';");
    expect(up).toContain("to_regclass('supabase_migrations.schema_migrations') is not null");
  });

  it("B1: the manual-metrics table may be absent ONLY when no trace of its migration exists; otherwise schema_unknown", () => {
    expect(up).toContain("to_regclass('public.prompter_manual_ad_metrics') is not null");
    for (const trace of [
      "k.relname like 'prompter\\_manual\\_ad\\_metrics%'",
      "con.conname like 'prompter\\_manual\\_ad\\_metrics%'",
      "t.tgname like 'trg\\_prompter\\_manual\\_ad\\_metrics%'",
      "'fn_prompter_manual_ad_metrics_guard', 'fn_prompter_manual_ad_metrics_audit'",
      "po.polname like '%metrik iklan manual%'",
    ]) expect(up, trace).toContain(trace);
    for (const d of ["history_table_missing", "history_fk_missing", "manual_metrics_fk_missing", "manual_metrics_drift", "manual_metrics_ledger_conflict", "ledger_unreadable", "schema_error"]) {
      expect(up, d).toContain(`'${d}'`);
    }
    // the manual table is only parsed inside a branch that runs when it was proven present
    const manualRead = up.indexOf("from public.prompter_manual_ad_metrics m");
    expect(manualRead).toBeGreaterThan(up.indexOf("if v_why is null and v_manual = 'present' then"));
    expect(up).toContain("v_manual := 'absent_verified'");
    expect(up).toContain("'manual_metrics_check', v_manual");
  });

  it("the decision is atomic: advisory tenant lock, approvals table lock, campaign row and channels FOR UPDATE, then schema + history checks, then the delete", () => {
    const i = (needle: string) => up.indexOf(needle);
    expect(i("pg_advisory_xact_lock")).toBeGreaterThan(-1);
    expect([...up.matchAll(/lock table/g)]).toHaveLength(1);
    expect(i("pg_advisory_xact_lock")).toBeLessThan(i("lock table public.prompter_approvals in share row exclusive mode;"));
    expect(i("lock table public.prompter_approvals in share row exclusive mode;")).toBeLessThan(i("for update;"));
    expect(i("for update;")).toBeLessThan(i("v_schema := null;"));
    expect(i("v_schema := null;")).toBeLessThan(i("v_why := null;"));
    expect(i("v_why := null;")).toBeLessThan(i("with closed as"));
    expect(i("with closed as")).toBeLessThan(i("delete from public.prompter_master_campaigns"));
    expect(up).toContain("c.status = 'draft'");
    expect(up).toContain("if v_rows <> 1 then");
  });

  it("answers exactly the outcomes the server code understands; deleted only on success; busy on lock timeout and deadlock", () => {
    const outcomes = new Set([...up.matchAll(/select '([a-z_]+)'::text/g)].map((m) => m[1]));
    expect([...outcomes].sort()).toEqual(["busy", "deleted", "forbidden", "has_history", "not_draft", "not_found", "schema_unknown"]);
    expect(up).toContain("when lock_not_available or deadlock_detected then");
    expect(up).toContain("when undefined_table or undefined_column then");
    for (const d of ["launched_channel", "metrics", "manual_metrics", "conversions", "attributions", "approval_decided", "approval_channel", "recommendation"]) {
      expect(up, d).toContain(`v_why := '${d}'`);
    }
    // a decision is history whether it was APPROVED or REJECTED
    expect(up).toContain("ap.status in ('approved', 'rejected') or ap.decided_at is not null or ap.decided_by is not null");
    expect(up).toContain("r.recommendations is distinct from '[]'::jsonb");
  });

  it("documents that the actor and tenant are supplied by the server session (not a JWT) and that only service_role may execute", () => {
    const raw = read(MIG).toLowerCase();
    expect(raw).toContain("disuplai server dari sesi");
    expect(raw).toContain("bukan dibaca dari jwt");
    expect(raw).toContain("server wajib jujur");
  });

  it("checks the actor is an Owner of THIS tenant in the database, and writes the campaign.deleted audit row in the same transaction", () => {
    expect(up).toContain("u.id = p_actor_user_id and u.tenant_id = p_tenant_id and u.role::text = 'owner'");
    expect(up).toContain("insert into public.prompter_audit_logs");
    expect(up).toContain("'campaign.deleted'");
    expect(up).toContain("set status = 'expired'");
    expect(up).toContain("ap.status = 'pending'");
  });

  it("the server code calls the same function name and argument names, and handles every outcome the SQL can return", () => {
    const server = read("lib/campaigns/delete-draft-server.ts");
    expect(server).toContain('"fn_delete_draft_campaign_atomic"');
    for (const a of ["p_tenant_id", "p_campaign_id", "p_actor_user_id"]) expect(server).toContain(a);
    for (const o of ["deleted", "not_found", "not_draft", "has_history", "schema_unknown", "busy", "forbidden"]) expect(server, o).toContain(`case "${o}"`);
    const actions = read("features/campaigns/actions.ts");
    for (const k of ["has_history", "schema_unknown", "busy", "forbidden", "not_draft", "not_found", "rpc_missing", "permission_denied"]) {
      expect(actions, k).toContain(`case "${k}"`);
    }
  });

  it("rollback only drops the function and touches no data or grant", () => {
    expect(down).toContain("drop function if exists public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid);");
    expect(down).not.toMatch(/\bgrant\b|\bdelete\b|\bupdate\b|\binsert\b|\btruncate\b/);
  });
});
