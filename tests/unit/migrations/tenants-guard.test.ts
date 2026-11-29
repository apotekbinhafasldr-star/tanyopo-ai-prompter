import { describe, expect, it } from "vitest";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";

/**
 * DBH2 tenants guard: static invariants of the OBSERVE migration, the ENFORCE stage file, the verification file and both rollbacks
 * (no database access). Behaviour on PostgreSQL (baseline exploits, OBSERVE, ENFORCE with every column one by one, service_role / DEFINER
 * positives, prechecks, rollbacks, drift, negative controls): supabase/tests/tenants-guard/run-local.sh, run in CI by
 * tests/integration/pg/tenants-guard-sql.test.ts (job "pg-concurrency").
 */
const root = path.resolve(__dirname, "../../..");
const read = (f: string) => readFileSync(path.join(root, f), "utf-8");
const NAME = "20261129160000_tenants_protected_columns_guard";
const MIG = `supabase/migrations/${NAME}.sql`;
const ENF = `supabase/staged/${NAME}/enforce.sql`;
const VER = `supabase/staged/${NAME}/verify_readonly.sql`;
const DOWN = `supabase/rollback/${NAME}.down.sql`;
const DTO = `supabase/rollback/${NAME}.down-to-observe.sql`;
const code = (s: string) => s.split("\n").map((l) => l.replace(/--.*$/, "")).join("\n");
const flat = (s: string) => code(s).replace(/\s+/g, " ");
const up = flat(read(MIG));
const enf = flat(read(ENF));
const down = flat(read(DOWN));
const dto = flat(read(DTO));
const ver = flat(read(VER));

const PROTECTED = [
  "id",
  "created_at",
  "paket",
  "status_langganan",
  "trial_berakhir_pada",
  "langganan_berakhir_pada",
  "telat_bayar_sejak",
  "saldo_dompet_referral",
  "kode_referral_platform",
  "direferensikan_oleh",
];
const fnBody = (sql: string) => {
  const m = /create or replace function public\.fn_guard_tenants_protected_cols\(\)[\s\S]*?end \$\$;/.exec(sql);
  expect(m, "guard function body").not.toBeNull();
  return m![0].replace(/v_enforce constant boolean := (true|false);/, "v_enforce constant boolean := <MODE>;");
};

describe("tenants guard: scope and placement", () => {
  it("the migration is the newest one; rollbacks and the ENFORCE stage live OUTSIDE supabase/migrations (never applied automatically)", () => {
    const files = readdirSync(path.join(root, "supabase/migrations")).filter((f) => f.endsWith(".sql")).sort();
    expect(files[files.length - 1]).toBe(`${NAME}.sql`);
    expect(files[files.length - 2]).toBe("20261128220000_prompter_approval_guard_v2.sql");
    expect(files.some((f) => f.endsWith(".down.sql"))).toBe(false);
    expect(files.filter((f) => /tenants/i.test(f))).toEqual([`${NAME}.sql`]);
    for (const f of [ENF, VER, DOWN, DTO]) expect(existsSync(path.join(root, f)), f).toBe(true);
    expect(readdirSync(path.join(root, "supabase/staged", NAME)).sort()).toEqual(["enforce.sql", "verify_readonly.sql"]);
  });

  it("explicit transaction with lock and statement timeouts in every state-changing file", () => {
    for (const [n, sql] of [["up", up], ["enforce", enf], ["down", down], ["down-to-observe", dto]] as const) {
      expect(sql.trim(), n).toMatch(/^begin; set local lock_timeout = '3s'; set local statement_timeout = '(30|10)s';/);
      expect(sql.trim(), n).toMatch(/commit;$/);
      expect((sql.match(/\bbegin;/g) ?? []).length, n).toBe(1);
    }
  });

  it("plain SQL without psql meta-commands", () => {
    for (const f of [MIG, ENF, VER, DOWN, DTO]) expect(read(f).split("\n").filter((l) => /^\s*\\/.test(l)), f).toEqual([]);
  });
});

describe("tenants guard: the migration touches one function and one trigger, nothing else (C5)", () => {
  it("creates exactly fn_guard_tenants_protected_cols and trg_aa_guard_tenants_protected", () => {
    expect([...up.matchAll(/create or replace function public\.([a-z0-9_]+)/g)].map((m) => m[1])).toEqual(["fn_guard_tenants_protected_cols"]);
    expect([...up.matchAll(/create trigger ([a-z0-9_]+)/g)].map((m) => m[1])).toEqual(["trg_aa_guard_tenants_protected"]);
    expect(up).toContain("create trigger trg_aa_guard_tenants_protected before update on public.tenants for each row execute function public.fn_guard_tenants_protected_cols();");
    expect(up).toContain("alter table public.tenants enable always trigger trg_aa_guard_tenants_protected;");
  });

  it("no GRANT, no policy, no column or table DDL, no row write, no extension, role, cron or other product object", () => {
    for (const [n, sql] of [["up", up], ["enforce", enf], ["dto", dto], ["down", down]] as const) {
      expect(sql, n).not.toMatch(/\bgrant\b/);
      expect(sql, n).not.toMatch(/create (or replace )?policy|alter policy|drop policy|create table|drop table|truncate|create extension|create role|alter role|alter default privileges|cron\./);
      expect(sql, n).not.toMatch(/(insert into|update|delete from)\s+(public\.)?(tenants|user_profiles|referral_platform_log)\b/);
      expect(sql, n).not.toMatch(/alter table public\.tenants (add|drop|alter|rename|disable|enable (row|replica)|force|no force)/);
      expect(sql, n).not.toMatch(/publoe|mitapeng|umkmpro|apotek|prompter_|auth\.users|handle_new_user|fn_proses_komisi_referral|fn_current_/i);
    }
    expect([...up.matchAll(/alter table [^;]*;/g)].map((x) => x[0])).toEqual(["alter table public.tenants enable always trigger trg_aa_guard_tenants_protected;"]);
    expect(down).not.toMatch(/alter table/);
  });

  it("the only REVOKE closes EXECUTE of the guard function from public, anon, authenticated", () => {
    for (const sql of [up, enf, dto]) {
      expect([...sql.matchAll(/revoke [^;]*;/g)].map((x) => x[0])).toEqual(["revoke all on function public.fn_guard_tenants_protected_cols() from public, anon, authenticated;"]);
    }
    expect(down).not.toMatch(/\brevoke\b/);
  });
});

describe("tenants guard: function properties", () => {
  const body = fnBody(up);

  it("SECURITY INVOKER (current_user is the caller; DEFINER callers show as the owner role), fixed search_path, trigger function", () => {
    expect(body).toContain("returns trigger language plpgsql set search_path = pg_catalog, public");
    expect(body).not.toMatch(/security definer/);
  });

  it("only anon and authenticated are restricted; every other role (service_role, postgres, DEFINER owner) returns at once", () => {
    expect(body).toContain("if current_user not in ('anon', 'authenticated') then return new; end if;");
  });

  it("compares exactly the 10 protected columns with IS DISTINCT FROM (NULL-safe, no-op rewrites pass) and nothing else", () => {
    const compared = [...body.matchAll(/if new\.([a-z_]+) +is distinct from old\.([a-z_]+) then v_cols := array_append\(v_cols, '([a-z_]+)'\); end if;/g)];
    expect(compared.map((m) => m[1])).toEqual(PROTECTED);
    for (const m of compared) {
      expect(m[2]).toBe(m[1]);
      expect(m[3]).toBe(m[1]);
    }
    expect((body.match(/\bnew\.[a-z_]+/g) ?? []).sort()).toEqual(PROTECTED.map((c) => `new.${c}`).sort());
    expect(body).toContain("if cardinality(v_cols) = 0 then return new; end if;");
  });

  it("ENFORCE raises 42501 TENANT_PROTECTED_COLUMN with the column names in detail; OBSERVE only warns, never logs a value", () => {
    expect(body).toContain("raise exception 'TENANT_PROTECTED_COLUMN' using errcode = '42501', detail = 'kolom: ' || array_to_string(v_cols, ',')");
    expect(body).toContain("raise warning 'TENANTS_GUARD_OBSERVE role=% tenant=% cols=%', current_user, old.id, array_to_string(v_cols, ',');");
    expect(body).toMatch(/if v_enforce then raise exception .*?; end if; raise warning .*?; return new; end \$\$;$/);
  });

  it("the trigger is BEFORE UPDATE only (INSERT, DELETE and RLS are unchanged) and fires even in replica mode", () => {
    expect(up).toMatch(/create trigger trg_aa_guard_tenants_protected before update on public\.tenants for each row/);
    expect(up).not.toMatch(/before (insert|delete)|after (insert|update|delete)|update of/);
    expect(up).toContain("enable always trigger trg_aa_guard_tenants_protected");
  });
});

describe("tenants guard: OBSERVE first, ENFORCE only through the separate stage file", () => {
  it("the migration installs OBSERVE and the three bodies are identical except the mode constant", () => {
    expect(up).toContain("v_enforce constant boolean := false;");
    expect(enf).toContain("v_enforce constant boolean := true;");
    expect(dto).toContain("v_enforce constant boolean := false;");
    expect(fnBody(enf)).toBe(fnBody(up));
    expect(fnBody(dto)).toBe(fnBody(up));
    expect(code(read(ENF)).match(/v_enforce constant boolean := (true|false);/g)).toContain("v_enforce constant boolean := true;");
  });

  it("prechecks G0-G5 in the migration: 33 columns, the 10 protected columns, no foreign trigger, no name clash, no silent downgrade", () => {
    expect(up).toContain("G0 public.tenants tidak ada");
    expect(up).toContain("column_name in ('id', 'created_at', 'paket', 'status_langganan', 'trial_berakhir_pada', 'langganan_berakhir_pada', 'telat_bayar_sejak', 'saldo_dompet_referral', 'kode_referral_platform', 'direferensikan_oleh')) <> 10");
    expect(up).toMatch(/count\(\*\) from information_schema\.columns where table_schema = 'public' and table_name = 'tenants'\) <> 33/);
    expect(up).toContain("tgname not in ('trg_proses_komisi_referral', 'trg_aa_guard_tenants_protected')");
    expect(up).toContain("G4 nama fungsi guard sudah dipakai objek lain");
    expect(up).toContain("p.prosrc like '%v_enforce constant boolean := true;%'");
    expect(up).toContain("G5 guard sudah ENFORCE");
  });

  it("the ENFORCE stage requires the OBSERVE install, an active guard trigger, 33 columns and no foreign trigger, then verifies", () => {
    for (const k of ["E0 ", "E1 jumlah kolom tenants <> 33", "E2 tahap OBSERVE belum terpasang", "E3 trigger guard tidak terpasang/aktif", "E4 ada trigger lain", "V2 mode ENFORCE tidak terpasang"]) expect(enf, k).toContain(k);
    expect(enf).toContain("t.tgfoid = 'public.fn_guard_tenants_protected_cols()'::regprocedure");
  });

  it("the migration verifies its own result (V1 trigger ENABLE ALWAYS, V2 OBSERVE, V3 EXECUTE closed)", () => {
    expect(up).toContain("tgenabled = 'A'");
    expect(up).toContain("V1 trigger guard tidak aktif");
    expect(up).toContain("V2 mode OBSERVE tidak terpasang");
    expect(up).toContain("V3 EXECUTE fungsi guard masih terbuka untuk anon/authenticated");
  });
});

describe("tenants guard: rollbacks never open a right and never remove a foreign object", () => {
  it("full rollback drops only our trigger and function, only when the marker proves they are ours, and verifies the result", () => {
    expect(down).toContain("drop trigger if exists trg_aa_guard_tenants_protected on public.tenants;");
    expect(down).toContain("drop function if exists public.fn_guard_tenants_protected_cols();");
    expect(down).toContain("D1 trigger trg_aa_guard_tenants_protected bukan milik migrasi ini");
    expect(down).toContain("D2 fungsi fn_guard_tenants_protected_cols bukan milik migrasi ini");
    expect(down).toContain("p.prosrc like '%TENANT_PROTECTED_COLUMN%'");
    expect(down).toContain("R1 objek guard masih ada setelah rollback");
    expect(down).not.toMatch(/\bgrant\b|\brevoke\b|drop column|drop policy|alter table|drop table/);
  });

  it("down-to-observe only swaps the function body back to OBSERVE and verifies it; it refuses when the guard is not installed", () => {
    expect(dto).toContain("O0 guard tidak terpasang");
    expect(dto).toContain("V2 mode OBSERVE tidak terpasang");
    expect(dto).not.toMatch(/drop |alter table|create trigger/);
  });

  it("the header of the full rollback states that it reopens the S-1 gap and points to down-to-observe", () => {
    const raw = read(DOWN);
    expect(raw).toMatch(/TIDAK ADA GRANT\/REVOKE/);
    expect(raw).toMatch(/down-to-observe/);
  });
});

describe("tenants guard: verification file is read-only", () => {
  it("holds six SELECT queries (V1-V6) and no write", () => {
    expect((ver.match(/\bselect\b/g) ?? []).length).toBeGreaterThanOrEqual(6);
    expect(ver).not.toMatch(/\b(insert|update|delete|alter|drop|create|grant|revoke|truncate)\b/);
    expect(read(VER)).toMatch(/V1 [^\n]*\n[^\n]*\n-- V2 /);
    expect(ver).toContain("information_schema.columns where table_schema = 'public' and table_name = 'tenants'");
  });

  it("V7 (role membership) and V8 (no INSERT/ALL policy on tenants) exist for the documented limits", () => {
    expect(ver).toContain("from pg_auth_members am");
    expect(ver).toContain("'anggota dari '");
    expect(ver).toContain("from pg_policy where polrelid = 'public.tenants'::regclass");
  });
});

describe("tenants guard: OBSERVE and ENFORCE stay separated; nothing applies the staged file automatically", () => {
  it("the local QA applier globs supabase/migrations/*.sql only and skips this migration explicitly; no script or workflow names supabase/staged", () => {
    const apply = read("scripts/qa/apply-local-db.sh");
    expect(apply).toContain('"$root"/supabase/migrations/*.sql');
    expect(apply).not.toMatch(/supabase\/staged|staged\//);
    for (const dir of ["scripts", ".github/workflows"]) {
      for (const f of readdirSync(path.join(root, dir), { recursive: true }) as string[]) {
        const full = path.join(root, dir, f);
        if (!/\.(sh|mjs|js|ts|py|yml|yaml)$/.test(f)) continue;
        expect(readFileSync(full, "utf-8"), `${dir}/${f}`).not.toMatch(/supabase\/staged/);
      }
    }
  });

  it("the production package manifest does not list the guard (it can only be applied through an explicit, separately approved step)", () => {
    expect(read("supabase/prod-packages/manifest.json")).not.toMatch(/tenants_protected_columns_guard|supabase\/staged/);
  });

  it("the migration header and the docs state that OBSERVE does NOT close S-1", () => {
    expect(read(MIG)).toMatch(/OBSERVE BUKAN PENUTUPAN S-1/);
    expect(read("docs/DATABASE.md")).toMatch(/OBSERVE does NOT close S-1/);
  });
});

describe("tenants guard: the harness exists and matches the migration name", () => {
  it("run-local.sh, support.sql, helpers.sql and the three suites are present; the CI wrapper runs the harness", () => {
    for (const f of ["run-local.sh", "support.sql", "helpers.sql", "t_baseline.sql", "t_observe.sql", "t_enforce.sql", "t_review.sql"]) {
      expect(existsSync(path.join(root, "supabase/tests/tenants-guard", f)), f).toBe(true);
    }
    expect(read("supabase/tests/tenants-guard/run-local.sh")).toContain(NAME);
    expect(read("tests/integration/pg/tenants-guard-sql.test.ts")).toContain("ALL TENANTS GUARD CHECKS PASSED");
  });

  it("the ENFORCE suite exercises every protected column by name and the model table has 33 columns", () => {
    const t = read("supabase/tests/tenants-guard/t_enforce.sql");
    for (const c of PROTECTED) expect(t, c).toContain(`kolom: ${c}'`);
    const support = read("supabase/tests/tenants-guard/support.sql");
    const table = /create table public\.tenants \(\n([\s\S]*?)\n constraint/.exec(support)![1];
    expect(table.split("\n").filter((l) => /^ [a-z_]+ /.test(l)).length).toBe(33);
  });
});
