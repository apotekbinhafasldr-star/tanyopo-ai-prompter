import { describe, expect, it } from "vitest";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";

/**
 * Paket B: static invariants of the atomic "delete a draft campaign" function (no database access; CODE class).
 * Behaviour of the SQL itself was proven on a throw-away PostgreSQL by the author of the SQL (SANDBOX class: 46/46 + 42/42 + 32/32
 * race checks, see the PR description); the contract between this SQL and the server code is pinned here and in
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
    expect(createHash("md5").update(readFileSync(path.join(root, MIG))).digest("hex")).toBe("b97345cfa7c36e31664265c22ef1fac3");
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
    expect(up).toContain("set search_path = pg_catalog, public");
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
    expect(up).not.toMatch(/ledger|invoice|payment|finance|billing|subscription|truncate|drop table|alter table/);
  });

  it("the decision is atomic: advisory tenant lock, then the campaign row and its channels FOR UPDATE, before the history checks and the delete", () => {
    const i = (needle: string) => up.indexOf(needle);
    expect(i("pg_advisory_xact_lock")).toBeGreaterThan(-1);
    expect(i("pg_advisory_xact_lock")).toBeLessThan(i("for update;"));
    expect(i("for update;")).toBeLessThan(i("v_why := case"));
    expect(i("v_why := case")).toBeLessThan(i("delete from public.prompter_master_campaigns"));
    expect(up).toContain("c.status = 'draft'");
    expect(up).toContain("if v_rows <> 1 then");
  });

  it("answers exactly the outcomes the server code understands; deleted only on success; busy on lock timeout and deadlock", () => {
    const outcomes = new Set([...up.matchAll(/select '([a-z_]+)'::text/g)].map((m) => m[1]));
    expect([...outcomes].sort()).toEqual(["busy", "deleted", "forbidden", "has_history", "not_draft", "not_found"]);
    expect(up).toContain("when lock_not_available or deadlock_detected then");
    for (const d of ["launched_channel", "metrics", "manual_metrics", "conversions", "attributions", "approval_decided", "recommendation"]) {
      expect(up, d).toContain(`then '${d}'`);
    }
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
    for (const o of ["deleted", "not_found", "not_draft", "has_history", "busy", "forbidden"]) expect(server, o).toContain(`case "${o}"`);
  });

  it("rollback only drops the function and touches no data or grant", () => {
    expect(down).toContain("drop function if exists public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid);");
    expect(down).not.toMatch(/\bgrant\b|\bdelete\b|\bupdate\b|\binsert\b|\btruncate\b/);
  });
});
