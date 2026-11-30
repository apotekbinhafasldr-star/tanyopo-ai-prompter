import { describe, expect, it } from "vitest";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";

/**
 * Approval Guard v2: static invariants of the migration and its rollback (no database access). Behaviour on PostgreSQL (>= 22 negative,
 * 8 positive, 4 concurrency scenarios, rollback, negative controls): supabase/tests/approval-guard/run-local.sh, run in CI by
 * tests/integration/pg/approval-guard-sql.test.ts (job "pg-concurrency").
 */
const root = path.resolve(__dirname, "../../..");
const read = (f: string) => readFileSync(path.join(root, f), "utf-8");
const NAME = "20261128220000_prompter_approval_guard_v2";
const MIG = `supabase/migrations/${NAME}.sql`;
const DOWN = `supabase/rollback/${NAME}.down.sql`;
const REOPEN = `supabase/rollback/${NAME}.down-reopen-grants.sql`;
const code = (s: string) => s.split("\n").map((l) => l.replace(/--.*$/, "")).join("\n");
const flat = (s: string) => code(s).replace(/\s+/g, " ");
const up = flat(read(MIG));
const down = flat(read(DOWN));

describe("Approval Guard v2 migration: scope", () => {
  it("lives in supabase/migrations (rollback outside) and sorts after the latest earlier migration", () => {
    expect(existsSync(path.join(root, MIG))).toBe(true);
    expect(existsSync(path.join(root, DOWN))).toBe(true);
    const files = readdirSync(path.join(root, "supabase/migrations")).filter((f) => f.endsWith(".sql")).sort();
    expect(files.some((f) => f.endsWith(".down.sql"))).toBe(false);
    // Paket B (20261130180000, atomic draft delete) is the only migration after Approval Guard v2.
    expect(files[files.length - 1]).toBe("20261130180000_prompter_atomic_delete_draft_campaign.sql");
    expect(files[files.length - 2]).toBe(`${NAME}.sql`);
    expect(files[files.length - 3]).toBe("20261127110000_prompter_consent_owner_audit_redaction.sql");
  });

  it("explicit transaction with lock and statement timeouts (up and down)", () => {
    for (const [n, sql] of [["up", up], ["down", down]] as const) {
      expect(sql.trim(), n).toMatch(/^begin; set local lock_timeout = '3s'; set local statement_timeout = '10s';/);
      expect(sql.trim(), n).toMatch(/commit;$/);
      expect((sql.match(/\bbegin;/g) ?? []).length, n).toBe(1);
    }
  });

  it("creates only prompter_* objects; the shared fn_current_* helpers are called, never created, altered or dropped", () => {
    const fns = [...up.matchAll(/create or replace function public\.([a-z0-9_]+)/g)].map((m) => m[1]).sort();
    expect(fns).toEqual([
      "prompter_approval_destination_snapshot",
      "prompter_approvals_guard_delete",
      "prompter_approvals_guard_insert",
      "prompter_approvals_guard_update",
      "prompter_copy_fingerprint_v2",
    ]);
    expect(up).toMatch(/public\.fn_current_role\(\)/);
    expect(up).not.toMatch(/(create|alter|drop)( or replace)? function public\.fn_current_/);
    expect([...up.matchAll(/create (?:unique )?index (?:if not exists )?([a-z0-9_]+)/g)].map((m) => m[1])).toEqual(["prompter_approvals_one_active_launch"]);
    expect(up).not.toMatch(/create table|drop table|create extension|create role|alter role|alter default privileges|cron\.|truncate table/);
    // the only ALTER is the additive, nullable, default-less proof column (metadata-only; existing rows are not rewritten)
    expect([...up.matchAll(/alter table [^;]*;/g)].map((x) => x[0])).toEqual(["alter table public.prompter_approvals add column if not exists guard_version smallint;"]);
    expect(down).not.toMatch(/create table|alter table|drop table|drop schema|fn_current_/);
  });

  it("touches no other product table (UMKMpro, PUBLOE, MITAPENG, tenants, user_profiles, auth) other than reading campaigns", () => {
    for (const sql of [up, down]) {
      expect(sql).not.toMatch(/publoe|mitapeng|umkmpro|apotek|user_profiles|auth\.users/i);
      expect(sql).not.toMatch(/(insert into|update|delete from|alter table|drop table|truncate)\s+(table\s+)?public\.(?!prompter_approvals\b)/);
    }
    expect(up).toContain("from public.prompter_master_campaigns c");
  });

  it("writes no row: no INSERT/UPDATE/DELETE statement on prompter_approvals (legacy rows are untouched)", () => {
    expect(up).not.toMatch(/(insert into|update|delete from) public\.prompter_approvals/);
    expect(down).not.toMatch(/(insert into|update|delete from) public\.prompter_approvals/);
  });
});

describe("Approval Guard v2 migration: guard properties", () => {
  it("every guard function is SECURITY DEFINER with a fixed search_path and no EXECUTE for clients", () => {
    for (const f of ["prompter_approvals_guard_insert", "prompter_approvals_guard_update", "prompter_approvals_guard_delete"]) {
      expect(up).toMatch(new RegExp(`create or replace function public\\.${f}\\(\\) returns trigger language plpgsql security definer set search_path = public, pg_temp`));
      expect(up).toContain(`revoke all on function public.${f}() from public, anon, authenticated;`);
    }
    expect(up).toContain("revoke all on function public.prompter_copy_fingerprint_v2(jsonb) from public, anon, authenticated;");
    expect(up).toContain("revoke all on function public.prompter_approval_destination_snapshot(jsonb, jsonb) from public, anon, authenticated;");
    expect(up).not.toMatch(/grant execute on function/);
  });

  it("hash function: built-in sha256 (no pgcrypto), netstring of UTF-8 byte lengths, immutable", () => {
    expect(up).toContain("language sql immutable parallel safe");
    expect(up).toContain("encode(sha256(convert_to(");
    expect(up).toContain("octet_length(convert_to(p ->> 'headline', 'UTF8'))::text || ':' ||");
    expect(up).not.toMatch(/pgcrypto|digest\(|extensions\./);
  });

  it("the three triggers and the DELETE policy are created idempotently", () => {
    for (const t of ["insert", "update", "delete"]) {
      expect(up).toContain(`drop trigger if exists prompter_approvals_guard_${t}_trg on public.prompter_approvals;`);
      expect(up).toContain(`create trigger prompter_approvals_guard_${t}_trg before ${t} on public.prompter_approvals for each row execute function public.prompter_approvals_guard_${t}();`);
    }
    expect(up).toContain('drop policy if exists "Pengaju mencabut approval PENDING sendiri" on public.prompter_approvals;');
    expect(up).toMatch(/create policy "Pengaju mencabut approval PENDING sendiri" on public\.prompter_approvals for delete using \( tenant_id = public\.fn_current_tenant_id\(\) and status = 'PENDING' and requested_by = auth\.uid\(\)/);
    // the three existing policies are neither dropped nor recreated here
    expect(up).not.toMatch(/(Lihat approval tenant sendiri|Owner\/marketing ajukan approval|Owner memutuskan approval)/);
  });

  it("unique partial index: only CAMPAIGN_LAUNCH, only PENDING/APPROVED", () => {
    expect(up).toContain(
      "create unique index if not exists prompter_approvals_one_active_launch on public.prompter_approvals (tenant_id, resource_id) where approval_type = 'CAMPAIGN_LAUNCH' and status in ('PENDING', 'APPROVED');",
    );
  });

  it("transitions: PENDING -> APPROVED/REJECTED/EXPIRED and APPROVED -> EXPIRED only; Owner only; approver filled by the database", () => {
    expect(up).toContain("(old.status = 'PENDING' and new.status in ('APPROVED', 'REJECTED', 'EXPIRED')) or (old.status = 'APPROVED' and new.status = 'EXPIRED')");
    expect(up).toContain("if public.fn_current_role() is distinct from 'owner' then raise exception 'approval_owner_only'");
    expect(up).toContain("new.decided_by := v_uid;");
    expect(up).toContain("v_camp.status is distinct from 'AWAITING_APPROVAL'");
    // approve-time binding is fail-closed: a missing hash, stamp, budget or destination can never compare as equal
    expect(up).toContain("v_hash is null");
    expect(up).toContain("(new.context -> 'copy_snapshot' ->> 'source') is distinct from 'db'");
    // the unforgeable proof: written by the INSERT trigger only, immutable afterwards, required to approve
    expect(up).toContain("new.guard_version := 2;");
    expect(up).toContain("or new.guard_version is distinct from 2");
    expect(up).toContain("new.created_at, new.guard_version) is distinct from (old.id");
    expect(up).toContain("is distinct from v_camp.daily_budget");
    expect(up).toContain("is distinct from v_camp.total_budget");
    expect(up).toContain("(new.context -> 'copy_snapshot' ->> 'version') is distinct from '2'");
  });

  it("revokes TRUNCATE, TRIGGER, REFERENCES from anon and authenticated; anon also loses INSERT/UPDATE/DELETE; authenticated keeps DML for RLS", () => {
    expect(up).toContain("revoke truncate, trigger, references on table public.prompter_approvals from public, anon, authenticated;");
    expect(up).toContain("revoke insert, update, delete on table public.prompter_approvals from anon;");
    expect(up).not.toMatch(/revoke [^;]*\b(select|insert|update|delete)\b[^;]* from [^;]*authenticated/);
  });
});

describe("Approval Guard v2: NULL identity is never a bypass", () => {
  it("no trigger returns early on a NULL auth.uid(); every one refuses an untrusted NULL identity and the trusted path stays bound by invariants", () => {
    expect(up).not.toMatch(/if v_uid is null then return new/);
    expect(up).not.toMatch(/auth\.uid\(\) is null then return/);
    expect((up.match(/raise exception 'approval_no_identity'/g) ?? []).length).toBe(3);
    expect((up.match(/v_uid is null and v_role not in \('none', '', 'postgres', 'supabase_admin', 'service_role'\)/g) ?? []).length).toBe(3);
    expect(up).toContain("raise exception 'approval_trusted_close_only'");
    expect(up).toContain("new.status := 'PENDING';");
    // the stamp is written in exactly one place, inside the INSERT trigger
    expect((up.match(/'source', 'db'/g) ?? []).length).toBe(2);
  });
});

describe("Approval Guard v2 rollback", () => {
  it("drops exactly what the migration created, idempotently, and does NOT reopen the revoked rights", () => {
    for (const t of ["insert", "update", "delete"]) {
      expect(down).toContain(`drop trigger if exists prompter_approvals_guard_${t}_trg on public.prompter_approvals;`);
      expect(down).toContain(`drop function if exists public.prompter_approvals_guard_${t}();`);
    }
    expect(down).toContain("drop function if exists public.prompter_copy_fingerprint_v2(jsonb);");
    expect(down).toContain("drop function if exists public.prompter_approval_destination_snapshot(jsonb, jsonb);");
    expect(down).toContain("drop index if exists public.prompter_approvals_one_active_launch;");
    expect(down).toContain('drop policy if exists "Pengaju mencabut approval PENDING sendiri" on public.prompter_approvals;');
    // the default rollback must never grant anything (#190 pattern: a revoked right stays revoked)
    expect(down).not.toMatch(/\bgrant\b/);
  });

  it("B: the default rollback LOCKS writes (no trigger + open INSERT/UPDATE would re-open approval manipulation) and keeps the proof column", () => {
    expect(down).toContain("revoke insert, update, delete, truncate, trigger, references on table public.prompter_approvals from public, anon, authenticated;");
    expect(down).not.toMatch(/drop column|alter table/);
    // recovery path 1: re-applying the migration re-installs the guard and only then re-opens authenticated DML
    expect(up).toContain("grant select, insert, update, delete on table public.prompter_approvals to authenticated;");
    expect(up.indexOf("create trigger prompter_approvals_guard_update_trg")).toBeLessThan(up.indexOf("grant select, insert, update, delete on table public.prompter_approvals to authenticated;"));
  });

  it("B hardening: the rollback revokes from EVERY non-trusted grantee (table and column ACL, PUBLIC, other grantors) with CASCADE and verifies the result", () => {
    expect(down).toContain("aclexplode(c.relacl)");
    expect(down).toContain("aclexplode(a.attacl)");
    expect(down).toContain("not in (v_owner::text, 'postgres', 'supabase_admin', 'service_role')");
    expect(down).toMatch(/revoke insert, update, delete, truncate, trigger, references on table public\.prompter_approvals from %s cascade/);
    expect(down).toContain("has_column_privilege(r.oid, v_rel, a.attnum, p.priv)");
    expect(down).toContain("raise exception 'rollback ditolak: hak tulis efektif masih tersisa pada prompter_approvals untuk: %'");
    expect(down).not.toMatch(/\bgrant\b/);
  });

  it("the pre-migration grants come back only through a separate, explicitly named opt-in file", () => {
    const reopen = flat(read(REOPEN));
    expect(reopen).toContain("grant truncate, trigger, references on table public.prompter_approvals to anon, authenticated;");
    expect(reopen).toContain("grant insert, update, delete on table public.prompter_approvals to anon;");
    expect(reopen).toContain("grant select, insert, update, delete on table public.prompter_approvals to authenticated;");
    expect(reopen).not.toMatch(/drop |create |alter /);
    expect(read(REOPEN)).toMatch(/OPT-IN, BERBAHAYA/);
  });

  it("plain SQL without psql meta-commands", () => {
    for (const f of [MIG, DOWN, REOPEN]) expect(read(f).split("\n").filter((l) => /^\s*\\/.test(l))).toEqual([]);
  });
});

describe("Approval Guard v2: the harness exists and matches the migration name", () => {
  it("run-local.sh, tests.sql, concurrency.sh and support.sql are present; the CI wrapper runs the harness", () => {
    for (const f of ["run-local.sh", "tests.sql", "concurrency.sh", "support.sql"]) {
      expect(existsSync(path.join(root, "supabase/tests/approval-guard", f)), f).toBe(true);
    }
    expect(read("supabase/tests/approval-guard/run-local.sh")).toContain(NAME);
    expect(read("tests/integration/pg/approval-guard-sql.test.ts")).toContain("ALL APPROVAL GUARD CHECKS PASSED");
  });

  it("the golden vectors in the SQL suite and in the TypeScript suite are the same set", () => {
    const sql = read("supabase/tests/approval-guard/tests.sql");
    const ts = read("tests/unit/lib/copy-fingerprint-v2.test.ts");
    for (const h of [
      "d68c82e8bd2cabb5119a83575b9e37dd2f5eb27fa33508dd3c560282d7d943e4",
      "6e73693b49b937026f2172cc516664316e4edd290366e6449d4aa6fb0ac3c5e9",
      "804e34a7d2df7522b77ec933f2e0b140effa9bd9ff35cea082570e4dd418a6ac",
      "abec0bdc24934079b13dc652d575e931fdb13b4791145b0b75ed5346704fa842",
      "c3ee9835e72c99edb65a7bd9e438b3448428973e3aee12539fbbcfb51aa5604c",
      "ec0c2366fbeb0b7af45a43922924d0d944814a4297fd00419d93a718782cb66a",
      "6f0e699c60cbf2abb4db1639cb58e990531de1113c4909f112e0b3e384ade4ac",
    ]) {
      expect(sql, h).toContain(h);
      expect(ts, h).toContain(h);
    }
  });
});
