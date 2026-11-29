#!/usr/bin/env bash
# LOCAL/CI-ONLY tests of the Approval Guard v2 migration on a THROW-AWAY PostgreSQL with SYNTHETIC data. Never touches Supabase.
# Refuses non-local hosts, shared-looking database names and any credential env var. REQUIRE_PG_MAJOR (optional) pins the major.
# prompter_approvals is built from the REAL phase 2 migration (table + policies), then legacy rows are inserted BEFORE the
# migration (as in production), the migration is applied twice, and tests.sql + concurrency.sh run against the result.
set -uo pipefail
HOST="${PGHOST:-/tmp}"; PORT="${PGPORT:-5544}"; USER_="${PGUSER:-postgres}"
case "$HOST" in /*|localhost|127.0.0.1|::1) ;; *) echo "REFUSED: non-local PGHOST=$HOST" >&2; exit 2;; esac
for k in SUPABASE_SECRET_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL POSTGRES_URL TOKEN_ENCRYPTION_KEY; do
  if [ -n "${!k:-}" ]; then echo "REFUSED: $k is set" >&2; exit 2; fi
done
case "${PGDATABASE:-}" in *supabase*|*prod*|*umkmpro*) echo "REFUSED: PGDATABASE looks like a shared database" >&2; exit 2;; esac
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/../../.." && pwd)"
M=20261128220000_prompter_approval_guard_v2
UP="$root/supabase/migrations/$M.sql"; DOWN="$root/supabase/rollback/$M.down.sql"; REOPEN="$root/supabase/rollback/$M.down-reopen-grants.sql"
PHASE2="$root/supabase/migrations/20260829095447_prompter_phase2_schema.sql"
PS() { PGOPTIONS="-c client_min_messages=warning" psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q "$@"; }
P() { PS -v ON_ERROR_STOP=1 "$@"; }
PA() { PS -At "$@"; }
fail=0; pass() { echo "PASS: $*"; }; bad() { echo "FAIL: $*"; fail=1; }
SRV=$(PA -d postgres -c "show server_version_num")
if [ -n "${REQUIRE_PG_MAJOR:-}" ]; then
  [ $((SRV/10000)) = "$REQUIRE_PG_MAJOR" ] || { echo "REFUSED: server_version_num=$SRV is not PostgreSQL $REQUIRE_PG_MAJOR" >&2; exit 2; }
fi
echo "PostgreSQL server_version_num=$SRV"
W="$(mktemp -d)"
# the REAL approvals DDL and policies, cut out of the phase 2 migration
awk '/^create table if not exists public.prompter_approvals/{on=1} /^-- prompter_marketing_metrics/{on=0} on' "$PHASE2" | sed '$d' > "$W/approvals_real.sql"
grep -q 'Owner memutuskan approval' "$W/approvals_real.sql" || { echo "FAIL: could not extract the real approvals DDL"; exit 1; }

mk() { P -d postgres -c "drop database if exists $1" -c "create database $1" >/dev/null && P -d "$1" -f "$here/support.sql" >/dev/null && P -d "$1" -f "$W/approvals_real.sql" >/dev/null; }
LEG="insert into public.tenants(id) values ('a0000000-0000-4000-8000-00000000000a'),('b0000000-0000-4000-8000-00000000000b') on conflict do nothing;
insert into public.prompter_approvals(id,tenant_id,approval_type,status,resource_type,resource_id,decided_at,context) values
 ('11111111-0000-4000-8000-000000000001','a0000000-0000-4000-8000-00000000000a','CAMPAIGN_LAUNCH','APPROVED','prompter_master_campaigns','c0000000-0000-4000-8000-0000000000e1',now(),'{\"daily_budget\":1}'),
 ('11111111-0000-4000-8000-000000000002','a0000000-0000-4000-8000-00000000000a','CAMPAIGN_LAUNCH','APPROVED','prompter_master_campaigns','c0000000-0000-4000-8000-0000000000e2',now(),'{\"copy_snapshot\":{\"version\":1,\"algorithm\":\"sha256\",\"hash\":\"x\"}}'),
 ('11111111-0000-4000-8000-000000000003','b0000000-0000-4000-8000-00000000000b','CAMPAIGN_LAUNCH','APPROVED','prompter_master_campaigns','c0000000-0000-4000-8000-0000000000e3',now(),'{}');"
CATALOG="select 'proc:'||proname from pg_proc where pronamespace='public'::regnamespace
 union all select 'tbl:'||relname||':'||relrowsecurity from pg_class where relnamespace='public'::regnamespace and relkind='r'
 union all select 'pol:'||tablename||'.'||policyname from pg_policies where schemaname='public'
 union all select 'trg:'||tgrelid::regclass||'.'||tgname from pg_trigger where not tgisinternal
 union all select 'idx:'||indexname from pg_indexes where schemaname='public'
 union all select 'grant:'||table_name||':'||grantee||':'||privilege_type from information_schema.role_table_grants where table_schema='public' and table_name<>'prompter_approvals'
 order by 1"

# 1) legacy rows first, then the migration; the migration must not rewrite them; it re-applies cleanly
mk ag_a
P -d ag_a -c "$LEG" >/dev/null
before_rows=$(PA -d ag_a -c "select md5(string_agg((to_jsonb(t) - 'guard_version')::text, '|' order by id)) from public.prompter_approvals t")
PA -d ag_a -c "$CATALOG" > "$W/cat_before.txt"
P -d ag_a -f "$UP" >/dev/null && P -d ag_a -f "$UP" >/dev/null && pass "migration applies on a table that already holds legacy APPROVED rows and re-applies cleanly" || bad "migration apply"
after_rows=$(PA -d ag_a -c "select md5(string_agg((to_jsonb(t) - 'guard_version')::text, '|' order by id)) from public.prompter_approvals t")
[ "$before_rows" = "$after_rows" ] && pass "legacy rows are identical after the migration (every original column; no UPDATE/DELETE)" || bad "legacy rows changed"
[ "$(PA -d ag_a -c "select count(*) from public.prompter_approvals where guard_version is not null")" = 0 ] && pass "the five-style legacy rows keep guard_version NULL: nothing is backfilled or stamped" || bad "legacy rows were stamped"
PA -d ag_a -c "$CATALOG" > "$W/cat_after.txt"
extra=$(diff "$W/cat_before.txt" "$W/cat_after.txt" | grep '^[<>]' | grep -v -E 'prompter_approvals|prompter_copy_fingerprint_v2|prompter_approval_destination_snapshot|prompter_approvals_guard_' || true)
[ -z "$extra" ] && pass "P8 catalog diff: only prompter_approvals objects and prompter_copy_fingerprint_v2/guard functions changed" || { bad "P8 unexpected catalog change"; echo "$extra"; }
diff "$W/cat_before.txt" "$W/cat_after.txt" | grep '^>' | grep -q 'grant:' && bad "grants of other tables changed" || pass "no grant of any other table changed"

# 2) behaviour suite (legacy rows are present, as in production)
if PS -d ag_a -v ON_ERROR_STOP=1 -f "$here/tests.sql" >"$W/tests.txt" 2>&1; then
  n=$(grep -c '^PASS' "$W/tests.txt"); pass "behaviour suite: $n checks passed"
else
  bad "behaviour suite"; grep -E '^FAIL|ERROR' "$W/tests.txt" | head -20
fi
grep -E '^FAIL' "$W/tests.txt" >/dev/null && bad "suite reported FAIL lines"
neg=$(grep -c '^PASS N' "$W/tests.txt"); pos=$(grep -c '^PASS P' "$W/tests.txt")
[ "$neg" -ge 22 ] && [ "$pos" -ge 8 ] && pass "matrix size: $neg negative and $pos positive checks (>= 22 / >= 8)" || bad "matrix too small: neg=$neg pos=$pos"

# 3) real parallel backends
mk ag_c; P -d ag_c -f "$UP" >/dev/null
if bash "$here/concurrency.sh" ag_c >"$W/conc.txt" 2>&1; then cat "$W/conc.txt" | grep '^PASS'; else bad "concurrency"; cat "$W/conc.txt"; fi

# 4) rollback: plain SQL, idempotent, restores the grants, leaves rows alone; re-apply works
[ "$(grep -cE '^[[:space:]]*\\' "$DOWN")" = 0 ] && pass "rollback is plain SQL (no psql meta-command)" || bad "rollback has meta-commands"
mk ag_r; P -d ag_r -c "$LEG" >/dev/null; P -d ag_r -f "$UP" >/dev/null
P -d ag_r -f "$DOWN" >/dev/null && P -d ag_r -f "$DOWN" >/dev/null && pass "rollback runs and is idempotent" || bad "rollback"
[ "$(PA -d ag_r -c "select count(*) from pg_trigger where tgrelid='public.prompter_approvals'::regclass and not tgisinternal")" = 0 ] && \
[ "$(PA -d ag_r -c "select to_regprocedure('public.prompter_copy_fingerprint_v2(jsonb)') is null and to_regprocedure('public.prompter_approval_destination_snapshot(jsonb,jsonb)') is null and not exists (select 1 from pg_indexes where indexname='prompter_approvals_one_active_launch') and not exists (select 1 from pg_policies where policyname like 'Pengaju mencabut%')")" = t ] && pass "rollback removes every object the migration added" || bad "rollback left objects"
[ "$(PA -d ag_r -c "select count(*) from public.prompter_approvals")" = 3 ] && pass "rollback leaves rows alone" || bad "rollback changed rows"
# B: the default rollback LOCKS the writes (no trigger + open INSERT/UPDATE would re-open approval manipulation); reads stay
PRIV() { PA -d "$1" -c "select string_agg(r||':'||p||':'||has_table_privilege(r,'public.prompter_approvals',p), ' ' order by r,p) from unnest(array['anon','authenticated']) r, unnest(array['INSERT','UPDATE','DELETE','TRUNCATE','TRIGGER','REFERENCES']) p"; }
echo "$(PRIV ag_r)" | grep -q true && bad "after rollback some write right is still open: $(PRIV ag_r)" || pass "B: after the default rollback authenticated and anon hold NO write right on prompter_approvals (INSERT/UPDATE/DELETE/TRUNCATE closed)"
[ "$(PA -d ag_r -c "select has_table_privilege('authenticated','public.prompter_approvals','SELECT')")" = t ] && pass "B: reads stay open after the rollback" || bad "rollback closed SELECT"
LOCK=$(PS -d ag_r -At -c "set role authenticated" -c "insert into public.prompter_approvals(tenant_id,approval_type,status,resource_type,resource_id,context) values ('a0000000-0000-4000-8000-00000000000a','CAMPAIGN_LAUNCH','APPROVED','prompter_master_campaigns',gen_random_uuid(),'{}')" 2>&1 | head -1)
case "$LOCK" in *"permission denied"*) pass "B negative: a locked-down authenticated INSERT (the forged APPROVED row) is refused: permission denied";; *) bad "B: forged INSERT after rollback was not refused: $LOCK";; esac
LOCK=$(PS -d ag_r -At -c "set role authenticated" -c "update public.prompter_approvals set status='APPROVED'" 2>&1 | head -1)
case "$LOCK" in *"permission denied"*) pass "B negative: a locked-down authenticated UPDATE (status -> APPROVED) is refused: permission denied";; *) bad "B: forged UPDATE after rollback was not refused: $LOCK";; esac
P -d ag_r -f "$UP" >/dev/null && pass "migration re-applies after a rollback (recovery path 1)" || bad "re-apply after rollback"
[ "$(PA -d ag_r -c "select has_table_privilege('authenticated','public.prompter_approvals','INSERT') and has_table_privilege('authenticated','public.prompter_approvals','UPDATE') and not has_table_privilege('authenticated','public.prompter_approvals','TRUNCATE') and not has_table_privilege('anon','public.prompter_approvals','INSERT')")" = t ] && pass "recovery: the re-applied migration reopens authenticated DML (trigger-guarded) and keeps TRUNCATE and anon closed" || bad "recovery grants wrong"
if PS -d ag_r -v ON_ERROR_STOP=1 -f "$here/tests.sql" >"$W/rec.txt" 2>&1 && ! grep -q '^FAIL' "$W/rec.txt"; then pass "recovery: after rollback + re-apply the whole behaviour suite passes again ($(grep -c '^PASS' "$W/rec.txt") checks)"; else bad "recovery: behaviour suite after re-apply"; grep -E '^FAIL|ERROR' "$W/rec.txt" | head; fi
mk ag_o; P -d ag_o -f "$UP" >/dev/null; P -d ag_o -f "$REOPEN" >/dev/null && P -d ag_o -f "$REOPEN" >/dev/null && \
  [ "$(PA -d ag_o -c "select has_table_privilege('authenticated','public.prompter_approvals','TRUNCATE') and has_table_privilege('anon','public.prompter_approvals','INSERT') and has_table_privilege('authenticated','public.prompter_approvals','INSERT')")" = t ] && pass "the explicit opt-in file restores the pre-migration grants (and is idempotent)" || bad "reopen-grants file"

# 5) negative controls: the suite must FAIL when a guard is removed (a green run has to mean something)
for guard in "drop trigger prompter_approvals_guard_insert_trg on public.prompter_approvals" \
             "drop trigger prompter_approvals_guard_update_trg on public.prompter_approvals" \
             "drop trigger prompter_approvals_guard_delete_trg on public.prompter_approvals" \
             "drop index public.prompter_approvals_one_active_launch" \
             "grant truncate on public.prompter_approvals to authenticated"; do
  mk ag_n; P -d ag_n -f "$UP" >/dev/null; P -d ag_n -c "$guard" >/dev/null
  if ! PS -d ag_n -v ON_ERROR_STOP=1 -f "$here/tests.sql" >"$W/neg.txt" 2>&1 || grep -q '^FAIL' "$W/neg.txt"; then pass "negative control fails the suite as it should: $guard"; else bad "negative control did not fail: $guard"; fi
done

# 6) static properties of the migration
grep -v '^grant select, insert, update, delete on table public.prompter_approvals to authenticated;$' "$UP" | grep -Eqi 'grant [^;]* to (anon|authenticated|public)'  && bad "migration grants to anon/authenticated/public" || pass "nothing is granted to anon, authenticated or public"
code=$(sed 's/--.*$//' "$UP")
echo "$code" | grep -Eqi '^[[:space:]]*(update|delete from|insert into)[[:space:]]+public\.prompter_approvals' && bad "migration writes rows" || pass "migration writes no row"
rm -rf "$W"
[ "$fail" = 0 ] && echo "ALL APPROVAL GUARD CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
