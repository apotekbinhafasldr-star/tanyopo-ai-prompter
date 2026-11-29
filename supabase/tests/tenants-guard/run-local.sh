#!/usr/bin/env bash
# LOCAL/CI-ONLY tests of the DBH2 tenants guard (OBSERVE migration, ENFORCE stage, rollbacks) on a THROW-AWAY PostgreSQL with SYNTHETIC data.
# Never touches Supabase. Refuses non-local hosts, shared-looking database names and any credential env var. REQUIRE_PG_MAJOR (optional) pins the major.
# public.tenants is a 33-column MODEL of the shared table (support.sql). Nothing here is applied anywhere real; the migration is only exercised here.
set -uo pipefail
HOST="${PGHOST:-/tmp}"; PORT="${PGPORT:-5544}"; USER_="${PGUSER:-postgres}"
case "$HOST" in /*|localhost|127.0.0.1|::1) ;; *) echo "REFUSED: non-local PGHOST=$HOST" >&2; exit 2;; esac
for k in SUPABASE_SECRET_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL POSTGRES_URL TOKEN_ENCRYPTION_KEY; do
  if [ -n "${!k:-}" ]; then echo "REFUSED: $k is set" >&2; exit 2; fi
done
case "${PGDATABASE:-}" in *supabase*|*prod*|*umkmpro*) echo "REFUSED: PGDATABASE looks like a shared database" >&2; exit 2;; esac
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/../../.." && pwd)"
M=20261129160000_tenants_protected_columns_guard
UP="$root/supabase/migrations/$M.sql"
ENF="$root/supabase/staged/$M/enforce.sql"
VER="$root/supabase/staged/$M/verify_readonly.sql"
DOWN="$root/supabase/rollback/$M.down.sql"
DTO="$root/supabase/rollback/$M.down-to-observe.sql"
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
mk() { P -d postgres -c "drop database if exists $1" -c "create database $1" >/dev/null && P -d "$1" -f "$here/support.sql" >/dev/null; }
# a database that fails the apply must fail whole: no guard object may remain
nogoo() { [ "$(PA -d "$1" -c "select to_regprocedure('public.fn_guard_tenants_protected_cols()') is null and not exists (select 1 from pg_trigger where tgname='trg_aa_guard_tenants_protected')")" = t ]; }
# a snapshot of everything the migration must NOT change: table ACL, column list/defaults, policies, constraints, the other triggers, all rows
SNAP="select 'acl:'||coalesce(relacl::text,'-')||':'||relrowsecurity||':'||relforcerowsecurity from pg_class where oid='public.tenants'::regclass
 union all select 'col:'||attnum||':'||attname||':'||format_type(atttypid,atttypmod)||':'||attnotnull||':'||coalesce(pg_get_expr(d.adbin,d.adrelid),'') from pg_attribute a left join pg_attrdef d on d.adrelid=a.attrelid and d.adnum=a.attnum where a.attrelid='public.tenants'::regclass and a.attnum>0 and not a.attisdropped
 union all select 'pol:'||polname||':'||polcmd::text||':'||coalesce(pg_get_expr(polqual,polrelid),'')||':'||coalesce(pg_get_expr(polwithcheck,polrelid),'') from pg_policy where polrelid='public.tenants'::regclass
 union all select 'con:'||conname||':'||pg_get_constraintdef(oid) from pg_constraint where conrelid='public.tenants'::regclass
 union all select 'trg:'||tgname||':'||tgenabled::text from pg_trigger where tgrelid='public.tenants'::regclass and not tgisinternal and tgname<>'trg_aa_guard_tenants_protected'
 union all select 'fn:'||p.proname||':'||md5(p.prosrc) from pg_proc p where p.pronamespace='public'::regnamespace and p.proname<>'fn_guard_tenants_protected_cols' and p.proname not like 'tg\_%' and p.proname not in ('chk','as_role','as_owner','as_ownerb','as_srv','tcol','tcolb')
 union all select 'rows:'||md5(coalesce(string_agg(to_jsonb(t)::text,'|' order by id),'')) from public.tenants t
 order by 1"
snapto() { PA -d "$1" -c "$SNAP" > "$2" 2>"$2.err" && [ -s "$2" ] || bad "snapshot query failed on $1: $(head -2 "$2.err")"; }
# ---- 1) baseline: the exploits are real before the guard (control for the negative tests)
mk tg_a
if PS -d tg_a -v ON_ERROR_STOP=1 -f "$here/t_baseline.sql" >"$W/base.txt" 2>&1 && ! grep -q '^FAIL' "$W/base.txt"; then pass "baseline (no guard = production today): $(grep -c '^PASS' "$W/base.txt") checks; the owner exploits B01-B05 are real on the model"; else bad "baseline suite"; grep -E '^FAIL|ERROR' "$W/base.txt" | head; fi
P -d tg_a -c "select tg_reset_fixture()" >/dev/null 2>&1
snapto tg_a "$W/snap_before.txt"
# ---- 2) the OBSERVE migration applies, is idempotent, and changes only the guard objects
P -d tg_a -f "$UP" >/dev/null && P -d tg_a -f "$UP" >/dev/null && pass "OBSERVE migration applies and re-applies cleanly (idempotent)" || bad "OBSERVE migration apply"
snapto tg_a "$W/snap_after.txt"
if diff -q "$W/snap_before.txt" "$W/snap_after.txt" >/dev/null; then pass "C5: ACL, columns, defaults, constraints, policies, other triggers, functions and ALL ROWS are identical after the migration"; else bad "C5: the migration changed something it must not"; diff "$W/snap_before.txt" "$W/snap_after.txt" | head; fi
[ "$(PA -d tg_a -c "select string_agg(tgname||':'||tgenabled::text, ',' order by tgname) from pg_trigger where tgrelid='public.tenants'::regclass and not tgisinternal")" = "trg_aa_guard_tenants_protected:A,trg_proses_komisi_referral:O" ] && pass "V1: the guard trigger is ENABLE ALWAYS and the commission trigger is untouched" || bad "V1 triggers"
[ "$(PA -d tg_a -c "select prosrc ~ 'v_enforce constant boolean := true' from pg_proc where proname='fn_guard_tenants_protected_cols'")" = f ] && pass "V2: the migration installs OBSERVE (v_enforce false)" || bad "V2 mode"
[ "$(PA -d tg_a -c "select has_function_privilege('authenticated','public.fn_guard_tenants_protected_cols()','execute')::text||has_function_privilege('anon','public.fn_guard_tenants_protected_cols()','execute')::text||has_function_privilege('public','public.fn_guard_tenants_protected_cols()','execute')::text")" = falsefalsefalse ] && pass "V3: EXECUTE is closed for anon, authenticated and PUBLIC (service_role keeps the Supabase default and is not blocked either way)" || bad "V3 execute"
[ "$(PA -d tg_a -c "select count(*) from information_schema.columns where table_schema='public' and table_name='tenants'")" = 33 ] && pass "V5: 33 columns" || bad "V5 drift"
if P -d tg_a -f "$VER" >"$W/ver.txt" 2>&1; then pass "verify_readonly.sql runs (V1-V6, SELECT only)"; else bad "verify_readonly.sql"; cat "$W/ver.txt" | head; fi
grep -Eqi '^[[:space:]]*(insert|update|delete|alter|drop|create|grant|revoke|truncate)\b' "$VER" && bad "verify_readonly.sql is not read-only" || pass "verify_readonly.sql holds only SELECT statements"

# ---- 3) OBSERVE behaviour: nothing is refused; the WARNING is written with columns and tenant, never with values
if PS -d tg_a -v ON_ERROR_STOP=1 -f "$here/t_observe.sql" >"$W/obs.txt" 2>&1 && ! grep -q '^FAIL' "$W/obs.txt"; then pass "OBSERVE suite: $(grep -c '^PASS' "$W/obs.txt") checks"; else bad "OBSERVE suite"; grep -E '^FAIL|ERROR' "$W/obs.txt" | head; fi
OA='a1000000-0000-4000-8000-0000000000a1'; TA='a0000000-0000-4000-8000-00000000000a'
asowner() { PS -d tg_a -At -c "set role authenticated" -c "select set_config('request.jwt.claims','{\"sub\":\"$OA\",\"role\":\"authenticated\"}',false)" -c "$1" 2>&1; }
OUT=$(asowner "update public.tenants set paket='pro', saldo_dompet_referral=777777, nama_usaha='Zed' where id='$TA'")
echo "$OUT" | grep -q "TENANTS_GUARD_OBSERVE role=authenticated tenant=$TA cols=paket,saldo_dompet_referral" && pass "O-WARN: one WARNING with role, tenant and the protected column names" || { bad "O-WARN: warning missing or malformed: $OUT"; }
echo "$OUT" | grep -qE '777777|Zed|pro\b' && bad "O-WARN: the log line leaks a value" || pass "O-WARN: the log line carries no value (only column names and ids)"
P -d tg_a -c "select tg_reset_fixture()" >/dev/null
OUT=$(asowner "update public.tenants set nama_usaha='Zed2' where id='$TA'")
echo "$OUT" | grep -q TENANTS_GUARD_OBSERVE && bad "O-QUIET: a class 1 write produced a WARNING" || pass "O-QUIET: a class 1 write produces no WARNING"
OUT=$(asowner "update public.tenants set paket=paket, nama_usaha='Zed3' where id='$TA'")
echo "$OUT" | grep -q TENANTS_GUARD_OBSERVE && bad "O-QUIET: a no-op rewrite of a protected column produced a WARNING" || pass "O-QUIET: a no-op rewrite of a protected column produces no WARNING"
P -d tg_a -c "select tg_reset_fixture()" >/dev/null

# ---- 4) the migration must refuse to run after ENFORCE (G5), and the ENFORCE stage must be idempotent and complete
P -d tg_a -f "$ENF" >/dev/null && P -d tg_a -f "$ENF" >/dev/null && pass "ENFORCE stage applies and re-applies cleanly (idempotent)" || bad "ENFORCE stage apply"
snapto tg_a "$W/snap_enf.txt"
diff -q "$W/snap_before.txt" "$W/snap_enf.txt" >/dev/null && pass "C5: after the ENFORCE stage ACL, columns, policies, other triggers, functions and ALL ROWS are still identical to the baseline" || { bad "C5: ENFORCE stage changed something it must not"; diff "$W/snap_before.txt" "$W/snap_enf.txt" | head; }
[ "$(PA -d tg_a -c "select prosrc ~ 'v_enforce constant boolean := true' from pg_proc where proname='fn_guard_tenants_protected_cols'")" = t ] && pass "V2: ENFORCE is on" || bad "V2 enforce"
if PS -d tg_a -v ON_ERROR_STOP=1 -f "$UP" >"$W/g5.txt" 2>&1; then bad "G5: the OBSERVE migration ran over ENFORCE"; else grep -q 'G5' "$W/g5.txt" && pass "G5: re-running the OBSERVE migration over ENFORCE is refused (no silent downgrade)" || bad "G5 message"; fi
[ "$(PA -d tg_a -c "select prosrc ~ 'v_enforce constant boolean := true' from pg_proc where proname='fn_guard_tenants_protected_cols'")" = t ] && pass "G5: the refused migration left ENFORCE in place" || bad "G5 left observe"
if PS -d tg_a -v ON_ERROR_STOP=1 -f "$here/t_enforce.sql" >"$W/enf.txt" 2>&1; then
  n=$(grep -c '^PASS' "$W/enf.txt"); pass "ENFORCE suite: $n checks passed"
else bad "ENFORCE suite"; grep -E '^FAIL|ERROR' "$W/enf.txt" | head -20; fi
grep -E '^FAIL' "$W/enf.txt" >/dev/null && { bad "ENFORCE suite reported FAIL lines"; grep -E '^FAIL' "$W/enf.txt" | head; }
neg=$(grep -c '^PASS N' "$W/enf.txt"); pos=$(grep -cE '^PASS (P|E|S)' "$W/enf.txt")
[ "$neg" -ge 22 ] && [ "$pos" -ge 40 ] && pass "matrix size: $neg negative and $pos positive checks (>= 22 / >= 40)" || bad "matrix too small: neg=$neg pos=$pos"


# ---- 4b) REVIEW suite (roles, effective grants, DEFINER, INSERT/UPSERT/MERGE, referral, documented limits K1-K5) on the ENFORCE install
if PS -d tg_a -v ON_ERROR_STOP=1 -f "$here/t_review.sql" >"$W/rev.txt" 2>&1 && ! grep -q '^FAIL' "$W/rev.txt"; then pass "REVIEW suite: $(grep -c '^PASS' "$W/rev.txt") checks (role bypass, effective grants, DEFINER, INSERT/UPSERT/MERGE, referral, documented limits)"; else bad "REVIEW suite"; grep -E '^FAIL|ERROR' "$W/rev.txt" | head; fi
# K2: SET ROLE is checked against the SESSION user (PostgREST: authenticator). A session user that is a member of a bypass role lets the client step around the guard;
# a role the session user is NOT a member of is refused. Uses SET SESSION AUTHORIZATION (superuser only) so no password-less login is needed.
PS -d tg_a -c "do \$\$ begin if not exists (select 1 from pg_roles where rolname='tg_sess') then create role tg_sess nologin in role authenticated, tg_bypass; end if; end \$\$" -c "grant usage on schema public to tg_sess" -c "select tg_reset_fixture()" >/dev/null
setrole() { PS -d tg_a -At -c "set session authorization tg_sess" -c "set role authenticated" -c "select set_config('request.jwt.claims','{\"sub\":\"$OA\",\"role\":\"authenticated\"}',false)" -c "set role $1" -c "update public.tenants set paket='pro' where id='$TA'" 2>&1; }
OUT=$(setrole tg_other); echo "$OUT" | grep -qi 'permission denied' && pass "K2: SET ROLE to a role the SESSION user is not a member of is refused" || bad "K2 negative: $OUT"
OUT=$(setrole tg_bypass); [ "$(PA -d tg_a -c "select paket from public.tenants where id='$TA'")" = pro ] && pass "K2 (documented limit): a session user that is a member of a bypass role lets a client with raw SQL step around the guard; check V7 in production (UNKNOWN there)" || bad "K2 positive control: $OUT"
PS -d tg_a -c "select tg_reset_fixture()" >/dev/null
# K6: an INSERT policy for authenticated would open INSERT with paket/saldo of the client's choice (the guard is BEFORE UPDATE only); V8 watches the policies
mk tg_ins; P -d tg_ins -f "$UP" >/dev/null; P -d tg_ins -f "$ENF" >/dev/null
P -d tg_ins -c "create policy tg_ins_open on public.tenants for insert to authenticated with check (true)" >/dev/null
OUT=$(PS -d tg_ins -At -c "set role authenticated" -c "insert into public.tenants(id,nama_usaha,paket,saldo_dompet_referral) values (gen_random_uuid(),'x','pro',999999)" 2>&1)
[ "$(PA -d tg_ins -c "select count(*) from public.tenants where paket='pro' and saldo_dompet_referral=999999")" = 1 ] && pass "K6 (documented limit): if someone ever adds an INSERT policy for authenticated, INSERT bypasses a BEFORE UPDATE guard; today there is none (V8 must show no INSERT policy)" || bad "K6 control: $OUT"

# ---- 5) back to OBSERVE and forward again
snapto tg_a "$W/snap_pre_dto.txt"
P -d tg_a -f "$DTO" >/dev/null && P -d tg_a -f "$DTO" >/dev/null && pass "down-to-observe applies and is idempotent" || bad "down-to-observe"
[ "$(PA -d tg_a -c "select prosrc ~ 'v_enforce constant boolean := false' from pg_proc where proname='fn_guard_tenants_protected_cols'")" = t ] && pass "down-to-observe: back to OBSERVE, guard objects still installed" || bad "down-to-observe mode"
snapto tg_a "$W/snap_dto.txt"; diff -q "$W/snap_pre_dto.txt" "$W/snap_dto.txt" >/dev/null && pass "down-to-observe changes no ACL, policy, column or row" || bad "down-to-observe changed something"
if PS -d tg_a -v ON_ERROR_STOP=1 -f "$here/t_observe.sql" >"$W/obs2.txt" 2>&1 && ! grep -q '^FAIL' "$W/obs2.txt"; then pass "after down-to-observe the OBSERVE suite passes again ($(grep -c '^PASS' "$W/obs2.txt") checks)"; else bad "OBSERVE suite after down-to-observe"; fi
P -d tg_a -f "$ENF" >/dev/null && pass "ENFORCE stage can be applied again after down-to-observe" || bad "re-enforce"

# ---- 6) full rollback: objects gone, baseline behaviour back, no ACL/policy/data change, no grants, idempotent, re-applicable
mk tg_r; snapto tg_r "$W/r_before.txt"
P -d tg_r -f "$UP" >/dev/null && P -d tg_r -f "$ENF" >/dev/null
P -d tg_r -f "$DOWN" >/dev/null && P -d tg_r -f "$DOWN" >/dev/null && pass "full rollback runs and is idempotent (from ENFORCE)" || bad "full rollback"
nogoo tg_r && pass "RB: trigger and function are gone" || bad "RB: guard objects remain"
snapto tg_r "$W/r_after.txt"; diff -q "$W/r_before.txt" "$W/r_after.txt" >/dev/null && pass "RB: the rollback restores the exact baseline (ACL, columns, policies, constraints, other triggers, functions, rows)" || { bad "RB: baseline not restored"; diff "$W/r_before.txt" "$W/r_after.txt" | head; }
if PS -d tg_r -v ON_ERROR_STOP=1 -f "$here/t_baseline.sql" >"$W/rb_base.txt" 2>&1 && ! grep -q '^FAIL' "$W/rb_base.txt"; then pass "RB: after the rollback the model behaves exactly like the baseline (the S-1 gap is open again, as documented)"; else bad "RB: baseline behaviour after rollback"; fi
[ "$(grep -cE '^[[:space:]]*\\' "$DOWN" "$DTO" "$UP" "$ENF" | awk -F: '{s+=$2} END{print s}')" = 0 ] && pass "all four SQL files are plain SQL (no psql meta-command)" || bad "psql meta-commands"
grep -Eqi '\b(grant|revoke)\b' <(sed 's/--.*$//' "$DOWN") && bad "full rollback grants or revokes something" || pass "the full rollback runs no GRANT or REVOKE (no right is opened or closed)"
grep -Eqi '\bgrant\b' <(sed 's/--.*$//' "$DTO" "$ENF" "$UP") && bad "a stage file grants something" || pass "no stage file runs a GRANT"
P -d tg_r -f "$UP" >/dev/null && P -d tg_r -f "$ENF" >/dev/null && pass "re-apply after the rollback works (OBSERVE then ENFORCE)" || bad "re-apply after rollback"
# the rollback must not remove objects it does not own
mk tg_x; P -d tg_x -c "create function public.fn_guard_tenants_protected_cols() returns trigger language plpgsql as \$f\$ begin return new; end \$f\$" >/dev/null
PS -d tg_x -v ON_ERROR_STOP=1 -f "$DOWN" >"$W/d2.txt" 2>&1 && bad "D2: rollback dropped a foreign function of the same name" || { grep -q D2 "$W/d2.txt" && pass "D2: the rollback refuses to drop a same-named function that is not ours" || bad "D2 message"; }
[ "$(PA -d tg_x -c "select to_regprocedure('public.fn_guard_tenants_protected_cols()') is not null")" = t ] && pass "D2: the foreign function is still there" || bad "D2 foreign function lost"
mk tg_y; P -d tg_y -c "create function public.tg_foreign() returns trigger language plpgsql as \$f\$ begin return new; end \$f\$" -c "create trigger trg_aa_guard_tenants_protected before update on public.tenants for each row execute function public.tg_foreign()" >/dev/null
PS -d tg_y -v ON_ERROR_STOP=1 -f "$DOWN" >"$W/d1.txt" 2>&1 && bad "D1: rollback dropped a foreign trigger of the same name" || { grep -q D1 "$W/d1.txt" && pass "D1: the rollback refuses to drop a same-named trigger that is not ours" || bad "D1 message"; }
PS -d tg_y -v ON_ERROR_STOP=1 -f "$UP" >"$W/y.txt" 2>&1 && bad "G3: migration installed over a foreign trigger" || { grep -q G3 "$W/y.txt" && pass "G3: a foreign trigger named like ours (or any other trigger) stops the migration" || bad "G3 message"; }

# ---- 7) prechecks: each one stops the migration whole (no guard object remains)
mk tg_g1; P -d tg_g1 -c "alter table public.tenants drop column paket" >/dev/null
PS -d tg_g1 -v ON_ERROR_STOP=1 -f "$UP" >"$W/g1.txt" 2>&1 && bad "G1 did not stop the migration" || { grep -q G1 "$W/g1.txt" && nogoo tg_g1 && pass "G1: a missing protected column stops the migration, nothing installed" || bad "G1"; }
mk tg_g2; P -d tg_g2 -c "alter table public.tenants add column fitur_baru_premium boolean default false" >/dev/null
PS -d tg_g2 -v ON_ERROR_STOP=1 -f "$UP" >"$W/g2.txt" 2>&1 && bad "G2 did not stop the migration" || { grep -q G2 "$W/g2.txt" && nogoo tg_g2 && pass "G2: 34 columns stop the migration (classification must be reviewed), nothing installed" || bad "G2"; }
mk tg_g3; P -d tg_g3 -c "create function public.tg_other() returns trigger language plpgsql as \$f\$ begin return new; end \$f\$" -c "create trigger trg_other before update on public.tenants for each row execute function public.tg_other()" >/dev/null
PS -d tg_g3 -v ON_ERROR_STOP=1 -f "$UP" >"$W/g3.txt" 2>&1 && bad "G3 did not stop the migration" || { grep -q G3 "$W/g3.txt" && nogoo tg_g3 && pass "G3: another trigger on tenants stops the migration, nothing installed" || bad "G3b"; }
mk tg_g4; P -d tg_g4 -c "create function public.fn_guard_tenants_protected_cols() returns int language sql as 'select 1'" >/dev/null
PS -d tg_g4 -v ON_ERROR_STOP=1 -f "$UP" >"$W/g4.txt" 2>&1 && bad "G4 did not stop the migration" || { grep -q G4 "$W/g4.txt" && pass "G4: a foreign function of the same name stops the migration" || bad "G4"; }
P -d postgres -c "drop database if exists tg_g0" -c "create database tg_g0" >/dev/null
PS -d tg_g0 -v ON_ERROR_STOP=1 -f "$UP" >"$W/g0.txt" 2>&1 && bad "G0 did not stop the migration" || { grep -q G0 "$W/g0.txt" && pass "G0: no public.tenants stops the migration" || bad "G0"; }
mk tg_e0; PS -d tg_e0 -v ON_ERROR_STOP=1 -f "$ENF" >"$W/e2.txt" 2>&1 && bad "E2 did not stop the ENFORCE stage" || { grep -q E2 "$W/e2.txt" && nogoo tg_e0 && pass "E2: the ENFORCE stage refuses to run before the OBSERVE migration" || bad "E2"; }
mk tg_e1; P -d tg_e1 -f "$UP" >/dev/null; P -d tg_e1 -c "alter table public.tenants add column fitur_baru_premium boolean default false" >/dev/null
PS -d tg_e1 -v ON_ERROR_STOP=1 -f "$ENF" >"$W/e1.txt" 2>&1 && bad "E1 did not stop the ENFORCE stage" || { grep -q E1 "$W/e1.txt" && [ "$(PA -d tg_e1 -c "select prosrc ~ 'v_enforce constant boolean := true' from pg_proc where proname='fn_guard_tenants_protected_cols'")" = f ] && pass "E1: column drift after OBSERVE stops the ENFORCE stage and leaves OBSERVE in place" || bad "E1"; }
# column drift: a new column is NOT protected (documented fail-open) until it is classified; the tests catch it
[ "$(PA -d tg_e1 -c "select as_role('authenticated','$OA','update public.tenants set fitur_baru_premium = true where id = fn_current_tenant_id()')" 2>/dev/null)" = "" ] || true
mk tg_e3; P -d tg_e3 -f "$UP" >/dev/null; P -d tg_e3 -c "alter table public.tenants disable trigger trg_aa_guard_tenants_protected" >/dev/null
PS -d tg_e3 -v ON_ERROR_STOP=1 -f "$ENF" >"$W/e3.txt" 2>&1 && bad "E3 did not stop the ENFORCE stage" || { grep -q E3 "$W/e3.txt" && pass "E3: a disabled guard trigger stops the ENFORCE stage" || bad "E3"; }
mk tg_dr; P -d tg_dr -f "$UP" >/dev/null; P -d tg_dr -f "$ENF" >/dev/null; P -d tg_dr -c "alter table public.tenants add column fitur_baru_premium boolean default false" >/dev/null
if PS -d tg_dr -v ON_ERROR_STOP=1 -f "$here/t_enforce.sql" >"$W/dr.txt" 2>&1 && ! grep -q '^FAIL' "$W/dr.txt"; then bad "drift: the suite did not notice a new column"; else grep -q '^FAIL D01' "$W/dr.txt" && pass "drift: a 34th column makes suite check D01 fail (the classification must be extended before the suite is green again)" || bad "drift: D01 did not fail as expected"; fi

# ---- 8) negative controls: the ENFORCE suite must FAIL when a guard property is sabotaged (a green run has to mean something)
sab() {   # $1 = label, $2 = sed script applied to the ENFORCE stage text, run on a fresh database that holds OBSERVE + the sabotaged ENFORCE
  mk tg_n; P -d tg_n -f "$UP" >/dev/null; sed "$2" "$ENF" > "$W/sab.sql"; P -d tg_n -f "$W/sab.sql" >/dev/null 2>&1 || { bad "negative control could not be built: $1"; return; }
  if ! PS -d tg_n -v ON_ERROR_STOP=1 -f "$here/t_enforce.sql" >"$W/neg.txt" 2>&1 || grep -q '^FAIL' "$W/neg.txt"; then pass "negative control fails the suite as it should: $1"; else bad "negative control did not fail: $1"; fi
}
sab "paket no longer compared" '/new.paket  *is distinct/d'
sab "saldo_dompet_referral no longer compared" '/new.saldo_dompet_referral  *is distinct/d'
sab "telat_bayar_sejak no longer compared" '/new.telat_bayar_sejak  *is distinct/d'
sab "status_langganan no longer compared" '/new.status_langganan  *is distinct/d'
sab "id no longer compared" '/new.id  *is distinct/d'
sab "service_role is no longer exempt (everybody is refused)" "s/if current_user not in ('anon', 'authenticated') then/if false then/"
sab "no early exit for anything (the exemption is gone)" "s/return new;                                   -- tulis ulang/null;                                   -- tulis ulang/"
mk tg_n; P -d tg_n -f "$UP" >/dev/null; P -d tg_n -f "$ENF" >/dev/null; P -d tg_n -f "$DTO" >/dev/null
if ! PS -d tg_n -v ON_ERROR_STOP=1 -f "$here/t_enforce.sql" >"$W/neg.txt" 2>&1 || grep -q '^FAIL' "$W/neg.txt"; then pass "negative control fails the suite as it should: guard back in OBSERVE mode"; else bad "negative control did not fail: guard in OBSERVE mode"; fi
for guard in "drop trigger trg_aa_guard_tenants_protected on public.tenants" \
             "alter table public.tenants disable trigger trg_aa_guard_tenants_protected" \
             "alter table public.tenants enable trigger trg_aa_guard_tenants_protected" \
             "grant execute on function public.fn_guard_tenants_protected_cols() to authenticated"; do
  mk tg_n; P -d tg_n -f "$UP" >/dev/null; P -d tg_n -f "$ENF" >/dev/null; P -d tg_n -c "$guard" >/dev/null
  if ! PS -d tg_n -v ON_ERROR_STOP=1 -f "$here/t_enforce.sql" >"$W/neg.txt" 2>&1 || grep -q '^FAIL' "$W/neg.txt"; then pass "negative control fails the suite as it should: $guard"; else bad "negative control did not fail: $guard"; fi
done

for d in tg_ins tg_a tg_r tg_x tg_y tg_g0 tg_g1 tg_g2 tg_g3 tg_g4 tg_e0 tg_e1 tg_e3 tg_dr tg_n; do PS -d postgres -c "drop database if exists $d" >/dev/null 2>&1; done
for r in tg_sess tg_child tg_other tg_bypass; do PS -d postgres -c "drop role if exists $r" >/dev/null 2>&1; done
rm -rf "$W"
[ "$fail" = 0 ] && echo "ALL TENANTS GUARD CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
