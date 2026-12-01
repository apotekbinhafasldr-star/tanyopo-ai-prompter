#!/usr/bin/env bash
# LOCAL/CI-ONLY tests of Paket B (supabase/migrations/20261130180000_prompter_atomic_delete_draft_campaign.sql) on a THROW-AWAY
# PostgreSQL with SYNTHETIC data. Never touches Supabase. Refuses non-local hosts, shared-looking database names and credential variables.
# REQUIRE_PG_MAJOR (optional) pins the server major version.
#
# Schema: stub.sql (roles, auth, tenants, user_profiles, fn_current_*, storage, cron: Supabase/sibling pieces only) + the REAL repo
# migrations applied in order. Two bases, because the exact production migration set is UNKNOWN (ledger not verified):
#   FULL  = every repo migration EXCEPT 20261018160000 (manual ad metrics) and 20261128220000 (Approval Guard v2): the production finding
#           of 1 Dec (manual table absent, no trigger on prompter_approvals).
#   EARLY = only migrations before 20261018160000 (a database that never received the later packages).
# Scenarios that need the manual table or Guard v2 apply those REAL migration files on a clone.
set -uo pipefail
HOST="${PGHOST:-/tmp}"; PORT="${PGPORT:-5544}"; USER_="${PGUSER:-postgres}"
case "$HOST" in /*|localhost|127.0.0.1|::1) ;; *) echo "REFUSED: non-local PGHOST=$HOST" >&2; exit 2;; esac
for k in SUPABASE_SECRET_KEY SUPABASE_SERVICE_ROLE_KEY SUPABASE_ACCESS_TOKEN DATABASE_URL POSTGRES_URL TOKEN_ENCRYPTION_KEY; do
  if [ -n "${!k:-}" ]; then echo "REFUSED: $k is set" >&2; exit 2; fi
done
case "${PGDATABASE:-}" in *supabase*|*prod*|*umkmpro*) echo "REFUSED: PGDATABASE looks like a shared database" >&2; exit 2;; esac
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/../../.." && pwd)"
MIG="$root/supabase/migrations/20261130180000_prompter_atomic_delete_draft_campaign.sql"
DOWN="$root/supabase/rollback/20261130180000_prompter_atomic_delete_draft_campaign.down.sql"
MANUAL="$root/supabase/migrations/20261018160000_prompter_manual_ad_metrics.sql"
GUARD="$root/supabase/migrations/20261128220000_prompter_approval_guard_v2.sql"
PS() { PGOPTIONS="-c client_min_messages=warning" psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q "$@"; }
P() { PS -v ON_ERROR_STOP=1 "$@"; }
PA() { PS -At "$@"; }
fail=0; total_pass=0; total_fail=0; SEC=""
declare -A SP SF
pass() { echo "PASS: [$SEC] $*"; SP[$SEC]=$(( ${SP[$SEC]:-0} + 1 )); total_pass=$((total_pass + 1)); }
bad() { echo "FAIL: [$SEC] $*"; SF[$SEC]=$(( ${SF[$SEC]:-0} + 1 )); total_fail=$((total_fail + 1)); fail=1; }
note() { echo "NOTE: [$SEC] $*"; }
SRV=$(PA -d postgres -c "show server_version_num") || { echo "FAIL: cannot connect"; exit 1; }
if [ -n "${REQUIRE_PG_MAJOR:-}" ]; then
  [ $((SRV/10000)) = "$REQUIRE_PG_MAJOR" ] || { echo "REFUSED: server_version_num=$SRV is not PostgreSQL $REQUIRE_PG_MAJOR" >&2; exit 2; }
fi
echo "PostgreSQL $(PA -d postgres -c 'select version()')"
echo "migration md5: $(md5sum "$MIG" | cut -d' ' -f1)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

TA=a0000000-0000-4000-8000-00000000000a; TB=b0000000-0000-4000-8000-00000000000b
OA=11111111-1111-4111-8111-111111111111; MKA=22222222-2222-4222-8222-222222222222; OB=33333333-3333-4333-8333-333333333333
MA=c0000000-0000-4000-8000-0000000000a1; MB=c0000000-0000-4000-8000-0000000000b2
CA=cc000000-0000-4000-8000-0000000000a1; CB=cc000000-0000-4000-8000-0000000000b2
now() { date +%s.%N; }
el() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.2f", b-a}'; }
ge() { awk -v e="$1" -v m="$2" 'BEGIN{exit !(e>=m)}'; }
as_user() { echo "set role authenticated; select set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);"; }

apply_mig() { sed '/^create extension if not exists pg_cron;/d' "$2" | P -d "$1" >/dev/null 2>"$W/apply.err"; }
build_base() { # <db> <max version prefix (exclusive)>
  P -d postgres -c "drop database if exists $1" -c "create database $1" >/dev/null || return 1
  P -d "$1" -f "$here/stub.sql" >/dev/null || return 1
  local f b v
  for f in "$root"/supabase/migrations/2026*.sql; do
    b=$(basename "$f"); v=${b%%_*}
    case "$b" in 20261018160000_*|20261128220000_*|20261130180000_*) continue;; esac
    [ "$v" \< "$2" ] || continue
    apply_mig "$1" "$f" || { echo "base $1: $b failed: $(head -2 "$W/apply.err")"; return 1; }
  done
  P -d "$1" -f "$MIG" >/dev/null && P -d "$1" -f "$MIG" >/dev/null || return 1
}
clone() { # <new> <template>
  P -d postgres -c "drop database if exists $1" -c "create database $1 template $2" >/dev/null && P -d "$1" -f "$here/seed.sql" >/dev/null
}
del() { # <db> [tenant] [campaign] [actor]  -> outcome|detail|pending_closed  (as service_role)
  PA -d "$1" -c "set role service_role; select outcome||'|'||coalesce(detail,'')||'|'||pending_closed from public.fn_delete_draft_campaign_atomic('${2:-$TA}', '${3:-$MA}', '${4:-$OA}')" 2>&1
}
q() { PA -d "$1" -c "$2" 2>&1; }
alive() { q "$1" "select count(*) from public.prompter_master_campaigns where id = '${2:-$MA}'"; }
deleted_audits() { q "$1" "select count(*) from public.prompter_audit_logs where action = 'campaign.deleted' and resource_id = '${2:-$MA}'"; }
refused_clean() { # <db> <label>: campaign, channel and recommendation still there, no success audit
  [ "$(alive "$1")" = 1 ] && [ "$(q "$1" "select count(*) from public.prompter_channel_campaigns where master_campaign_id = '$MA'")" = 1 ] \
    && [ "$(deleted_audits "$1")" = 0 ] && pass "$2: nothing deleted, channel kept, no campaign.deleted audit" || bad "$2: state changed on refusal"
}
bg() { # <db> <name> <sql>: one real backend in the background
  ( t0=$(now); PS -v ON_ERROR_STOP=1 -At -d "$1" -c "$3" >"$W/$2.out" 2>&1; echo $? >"$W/$2.rc"; t1=$(now); el "$t0" "$t1" >"$W/$2.t" ) &
}
cname() { echo "add_$1_$RANDOM"; }

suite() { # <base template> <label>
  local B="$1" L="$2" D r t0 t1 e
  # ---------------- G: grants and function properties ----------------
  SEC="$L/G-grants"
  D=$(cname g); clone "$D" "$B"
  r=$(PS -At -v VERBOSITY=verbose -d "$D" -c "set role anon; select * from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')" 2>&1)
  echo "$r" | grep -q "42501" && pass "anon: EXECUTE refused (42501)" || bad "anon not refused: $r"
  r=$(PS -At -v VERBOSITY=verbose -d "$D" -c "$(as_user $OA) select * from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')" 2>&1)
  echo "$r" | grep -q "42501" && pass "authenticated Owner (JWT): EXECUTE refused (42501)" || bad "authenticated not refused: $r"
  r=$(PS -At -v VERBOSITY=verbose -d "$D" -c "$(as_user $MKA) select * from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')" 2>&1)
  echo "$r" | grep -q "42501" && pass "authenticated Marketing passing an Owner id: EXECUTE refused (42501)" || bad "marketing not refused: $r"
  [ "$(alive "$D")" = 1 ] && pass "after the refused calls the campaign is intact" || bad "refused call changed data"
  acl=$(q "$D" "select array_to_string(proacl, ',') from pg_proc where oid = 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)'::regprocedure")
  echo "$acl" | grep -q "service_role=X" && ! echo "$acl" | grep -qE "(^|,)=X|anon=|authenticated=" && pass "ACL is owner + service_role only ($acl)" || bad "ACL: $acl"
  [ "$(q "$D" "select prosecdef::text || '|' || array_to_string(proconfig, ';') from pg_proc where oid = 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)'::regprocedure")" = "true|search_path=pg_catalog, public, pg_temp" ] \
    && pass "SECURITY DEFINER with search_path = pg_catalog, public, pg_temp" || bad "secdef/search_path"
  [ "$(del "$D")" = "deleted||0" ] && pass "service_role: deleted" || bad "service_role call"
  P -d postgres -c "drop database $D" >/dev/null

  # ---------------- B: outcomes ----------------
  SEC="$L/B-outcomes"
  D=$(cname b1); clone "$D" "$B"
  q "$D" "insert into public.prompter_approvals (tenant_id, approval_type, status, resource_type, resource_id, requested_by) values
          ('$TA', 'CAMPAIGN_LAUNCH', 'PENDING', 'prompter_master_campaigns', '$MA', '$MKA'), ('$TA', 'CAMPAIGN_LAUNCH', 'EXPIRED', 'prompter_master_campaigns', '$MA', '$MKA')" >/dev/null
  r=$(del "$D")
  [ "$r" = "deleted||1" ] && pass "DRAFT with a PENDING and a cancelled (EXPIRED, never decided) approval: deleted, pending_closed=1" || bad "b1 got $r"
  [ "$(alive "$D")" = 0 ] && [ "$(q "$D" "select count(*) from public.prompter_channel_campaigns where master_campaign_id = '$MA'")" = 0 ] \
    && [ "$(q "$D" "select count(*) from public.prompter_optimization_recommendations where master_campaign_id = '$MA'")" = 0 ] \
    && pass "campaign, its channel (cascade) and its empty recommendation are gone" || bad "rows left after delete"
  [ "$(q "$D" "select count(*) from public.prompter_approvals where resource_id = '$MA' and status = 'PENDING'")" = 0 ] \
    && [ "$(q "$D" "select count(*) from public.prompter_approvals where resource_id = '$MA'")" = 2 ] && pass "PENDING approval closed to EXPIRED in the same transaction (rows kept, none deleted)" || bad "approval state"
  r=$(q "$D" "select actor_user_id||'|'||(context->>'manual_metrics_check')||'|'||(context->>'pending_closed')||'|'||(before_data->>'status') from public.prompter_audit_logs where action='campaign.deleted' and resource_id='$MA'")
  [ "$r" = "$OA|absent_verified|1|DRAFT" ] && pass "one campaign.deleted audit row: actor, manual_metrics_check=absent_verified, pending_closed, before_data" || bad "audit row: $r"
  [ "$(alive "$D" "$MB")" = 1 ] && pass "tenant B's campaign untouched" || bad "tenant B touched"
  [ "$(del "$D")" = "not_found||0" ] && pass "second call on the deleted campaign: not_found" || bad "second call"
  P -d postgres -c "drop database $D" >/dev/null

  D=$(cname b2); clone "$D" "$B"
  [ "$(del "$D" "$TA" "$MB")" = "not_found||0" ] && pass "tenant A Owner on tenant B's campaign id: not_found" || bad "cross tenant"
  [ "$(del "$D" "$TA" "c0000000-0000-4000-8000-0000000000ff")" = "not_found||0" ] && pass "unknown id: not_found" || bad "unknown id"
  [ "$(q "$D" "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic(null, '$MA', '$OA')")" = "not_found" ] \
    && [ "$(q "$D" "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA', null, '$OA')")" = "not_found" ] && pass "null tenant / null campaign: not_found" || bad "null args"
  [ "$(del "$D" "$TA" "$MA" "$MKA")" = "forbidden||0" ] && pass "actor is Marketing of tenant A: forbidden" || bad "marketing actor"
  [ "$(del "$D" "$TA" "$MA" "$OB")" = "forbidden||0" ] && pass "actor is Owner of ANOTHER tenant: forbidden" || bad "foreign owner"
  [ "$(q "$D" "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA', '$MA', null)")" = "forbidden" ] && pass "null actor: forbidden" || bad "null actor"
  [ "$(del "$D" "$TA" "$MA" "44444444-4444-4444-8444-444444444444")" = "forbidden||0" ] && pass "unknown actor: forbidden" || bad "unknown actor"
  q "$D" "update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = '$MA'" >/dev/null
  [ "$(del "$D")" = "not_draft||0" ] && pass "AWAITING_APPROVAL: not_draft" || bad "not_draft"
  q "$D" "update public.prompter_master_campaigns set status = 'DRAFT' where id = '$MA'" >/dev/null
  refused_clean "$D" "after forbidden/not_found/not_draft"
  P -d postgres -c "drop database $D" >/dev/null

  # ---------------- H: history refusals ----------------
  SEC="$L/H-history"
  local spec name sql want
  while IFS='~' read -r name want sql; do
    [ -z "$name" ] && continue
    D=$(cname h); clone "$D" "$B"
    q "$D" "$sql" >"$W/h.err" || true
    r=$(del "$D")
    [ "$r" = "has_history|$want|0" ] && pass "$name: has_history|$want" || bad "$name: got $r ($(head -1 "$W/h.err"))"
    refused_clean "$D" "$name"
    P -d postgres -c "drop database $D" >/dev/null
  done <<EOF
launched channel~launched_channel~update public.prompter_channel_campaigns set external_campaign_id = 'ext-1' where id = '$CA'
platform metrics on the master~metrics~insert into public.prompter_marketing_metrics (tenant_id, master_campaign_id, platform, date, spend) values ('$TA', '$MA', 'FACEBOOK', current_date, 1)
platform metrics on the channel only~metrics~insert into public.prompter_marketing_metrics (tenant_id, channel_campaign_id, platform, date, spend) values ('$TA', '$CA', 'FACEBOOK', current_date, 1)
conversion~conversions~insert into public.prompter_conversions (tenant_id, master_campaign_id, event_type, value) values ('$TA', '$MA', 'PURCHASE', 1)
conversion of ANOTHER tenant referencing this campaign (fail closed)~conversions~insert into public.prompter_conversions (tenant_id, master_campaign_id, event_type, value) values ('$TB', '$MA', 'PURCHASE', 1)
attribution~attributions~insert into public.prompter_conversions (id, tenant_id, event_type) values ('d0000000-0000-4000-8000-000000000001', '$TA', 'PURCHASE'); insert into public.prompter_attributions (tenant_id, conversion_id, channel_campaign_id, weight) values ('$TA', 'd0000000-0000-4000-8000-000000000001', '$CA', 100)
APPROVED approval~approval_decided~insert into public.prompter_approvals (tenant_id, approval_type, status, resource_type, resource_id, decided_by, decided_at) values ('$TA', 'CAMPAIGN_LAUNCH', 'APPROVED', 'prompter_master_campaigns', '$MA', '$OA', now())
REJECTED approval~approval_decided~insert into public.prompter_approvals (tenant_id, approval_type, status, resource_type, resource_id, decided_by, decided_at) values ('$TA', 'CAMPAIGN_LAUNCH', 'REJECTED', 'prompter_master_campaigns', '$MA', '$OA', now())
REJECTED approval without decided_at (legacy row)~approval_decided~insert into public.prompter_approvals (tenant_id, approval_type, status, resource_type, resource_id) values ('$TA', 'CAMPAIGN_LAUNCH', 'REJECTED', 'prompter_master_campaigns', '$MA')
approved then EXPIRED (decided_at kept)~approval_decided~insert into public.prompter_approvals (tenant_id, approval_type, status, resource_type, resource_id, decided_by, decided_at) values ('$TA', 'CAMPAIGN_LAUNCH', 'EXPIRED', 'prompter_master_campaigns', '$MA', '$OA', now())
autopilot approval on the channel~approval_channel~insert into public.prompter_approvals (tenant_id, approval_type, status, resource_type, resource_id) values ('$TA', 'AUTOPILOT_ACTION', 'PENDING', 'prompter_channel_campaigns', '$CA')
non-empty recommendation~recommendation~update public.prompter_optimization_recommendations set recommendations = '[{"action":"x"}]'::jsonb where master_campaign_id = '$MA'
recommendation that is an object~recommendation~update public.prompter_optimization_recommendations set recommendations = '{}'::jsonb where master_campaign_id = '$MA'
EOF
  D=$(cname h); clone "$D" "$B"
  q "$D" "insert into public.prompter_approvals (tenant_id, approval_type, status, resource_type, resource_id, decided_by, decided_at) values ('$TB', 'CAMPAIGN_LAUNCH', 'APPROVED', 'prompter_master_campaigns', '$MA', '$OB', now());
          insert into public.prompter_conversions (tenant_id, master_campaign_id, event_type) values ('$TB', '$MB', 'PURCHASE')" >/dev/null
  [ "$(del "$D")" = "deleted||0" ] && pass "an approval forged by ANOTHER tenant on this campaign id and another campaign's history do not block (no cross-tenant DoS)" || bad "foreign rows blocked"
  P -d postgres -c "drop database $D" >/dev/null

  # ---------------- S: schema states (B1) ----------------
  SEC="$L/S-schema"
  D=$(cname s); clone "$D" "$B"; apply_mig "$D" "$MANUAL" || bad "manual migration apply"
  [ "$(del "$D")" = "deleted||0" ] && [ "$(q "$D" "select context->>'manual_metrics_check' from public.prompter_audit_logs where action='campaign.deleted'")" = present ] \
    && pass "manual table installed (real migration, FKs present), no rows: deleted, audit says present" || bad "manual present/no rows"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname s); clone "$D" "$B"; apply_mig "$D" "$MANUAL"
  q "$D" "insert into public.prompter_manual_ad_metrics (tenant_id, master_campaign_id, channel_campaign_id, channel, metric_date, spend, impressions, clicks, conversions, revenue, currency)
          values ('$TA', '$MA', '$CA', 'FACEBOOK', current_date, 1000, 10, 1, 0, 0, 'IDR')" >"$W/m.err" || true
  r=$(del "$D"); [ "$r" = "has_history|manual_metrics|0" ] && pass "manual metric row: has_history|manual_metrics" || bad "manual row: $r ($(cat "$W/m.err"))"
  refused_clean "$D" "manual metric row"
  P -d postgres -c "drop database $D" >/dev/null
  while IFS='~' read -r name want sql; do
    [ -z "$name" ] && continue
    D=$(cname s); clone "$D" "$B"
    case "$sql" in MANUAL:*) apply_mig "$D" "$MANUAL" || bad "$name: manual migration apply"; sql=${sql#MANUAL:};; esac
    q "$D" "$sql" >"$W/s.err" || true
    r=$(del "$D")
    [ "$r" = "$want|0" ] && pass "$name: $want" || bad "$name: got $r ($(head -1 "$W/s.err"))"
    refused_clean "$D" "$name"
    P -d postgres -c "drop database $D" >/dev/null
  done <<EOF
manual table installed then RENAMED~schema_unknown|manual_metrics_drift~MANUAL:alter table public.prompter_manual_ad_metrics rename to prompter_mam_old
manual table dropped, its functions left behind~schema_unknown|manual_metrics_drift~MANUAL:drop table public.prompter_manual_ad_metrics
manual table moved to another schema~schema_unknown|manual_metrics_drift~MANUAL:create schema if not exists archive; alter table public.prompter_manual_ad_metrics set schema archive
only a leftover guard function of the manual migration~schema_unknown|manual_metrics_drift~create function public.fn_prompter_manual_ad_metrics_guard() returns trigger language plpgsql as \$\$ begin return new; end \$\$
manual table installed but its FK to the campaign dropped~schema_unknown|manual_metrics_fk_missing~MANUAL:alter table public.prompter_manual_ad_metrics drop constraint prompter_manual_ad_metrics_master_campaign_id_fkey
ledger lists 20261018160000 but the table is absent~schema_unknown|manual_metrics_ledger_conflict~create schema supabase_migrations; create table supabase_migrations.schema_migrations (version text primary key, statements text[], name text); insert into supabase_migrations.schema_migrations (version, name) values ('20260829095447', 'phase2'), ('20261018160000', 'prompter_manual_ad_metrics')
ledger with an unexpected shape (unreadable)~schema_unknown|ledger_unreadable~create schema supabase_migrations; create table supabase_migrations.schema_migrations (name text)
history table missing (attributions)~schema_unknown|history_table_missing~drop table public.prompter_attributions
FK of platform metrics to the campaign dropped~schema_unknown|history_fk_missing~alter table public.prompter_marketing_metrics drop constraint prompter_marketing_metrics_master_campaign_id_fkey
column drift (conversions.channel_campaign_id renamed)~schema_unknown|schema_error~alter table public.prompter_conversions rename column channel_campaign_id to channel_campaign_ref
EOF
  D=$(cname s); clone "$D" "$B"
  q "$D" "create schema supabase_migrations; create table supabase_migrations.schema_migrations (version text primary key, statements text[], name text); insert into supabase_migrations.schema_migrations (version, name) values ('20260829095447', 'phase2')" >/dev/null
  [ "$(del "$D")" = "deleted||0" ] && pass "ledger present WITHOUT 20261018160000 and no trace in the catalog: verified absent, deleted" || bad "ledger without version"
  P -d postgres -c "drop database $D" >/dev/null

  # Exact production state reported by PRECHECK 2B (1 Dec): ledger present, last version 20261103170000, 20261018160000 NOT listed,
  # table absent, no catalog trace. The ledger rows are built from the repo file names (synthetic; the real ledger is not read).
  D=$(cname s); clone "$D" "$B"
  vals=$(for f in "$root"/supabase/migrations/2026*.sql; do v=$(basename "$f"); v=${v%%_*}; [ "$v" = 20261018160000 ] && continue; [ "$v" \> 20261103170000 ] && continue; printf "('%s')," "$v"; done | sed 's/,$//')
  q "$D" "create schema supabase_migrations; create table supabase_migrations.schema_migrations (version text primary key, statements text[], name text); insert into supabase_migrations.schema_migrations (version) values $vals" >/dev/null
  r=$(q "$D" "select count(*) filter (where version = '20260915051359')||'|'||count(*) filter (where version = '20261018160000')||'|'||max(version) from supabase_migrations.schema_migrations")
  [ "$r" = "1|0|20261103170000" ] && pass "ledger fixture mirrors PRECHECK 2B (20260915051359 listed, 20261018160000 not, last 20261103170000)" || bad "ledger fixture $r"
  r=$(del "$D"); [ "$r" = "deleted||0" ] && [ "$(q "$D" "select context->>'manual_metrics_check' from public.prompter_audit_logs where action='campaign.deleted'")" = absent_verified ] \
    && pass "PRECHECK 2B state: verified not installed -> deleted (audit manual_metrics_check=absent_verified)" || bad "PRECHECK 2B state: $r"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname s); clone "$D" "$B"
  q "$D" "create schema supabase_migrations; create table supabase_migrations.schema_migrations (version text primary key, statements text[], name text); insert into supabase_migrations.schema_migrations (version) values $vals" >/dev/null
  q "$D" "create policy \"Lihat metrik iklan manual tenant sendiri\" on public.prompter_master_campaigns for select using (false)" >/dev/null
  r=$(del "$D"); [ "$r" = "schema_unknown|manual_metrics_drift|0" ] && pass "PRECHECK 2B ledger + one leftover policy of the manual migration: schema_unknown (catalog trace wins over the ledger)" || bad "2B + leftover: $r"
  P -d postgres -c "drop database $D" >/dev/null

  # ---------------- V: Approval Guard v2 installed (real migration) ----------------
  SEC="$L/V-guard-v2"
  D=$(cname v); clone "$D" "$B"
  q "$D" "update public.prompter_master_campaigns set ai_proposal = '{\"headline\":\"H\",\"primary_text\":\"P\",\"cta\":\"Beli\",\"purchase_destination\":{\"type\":\"NONE\"}}' where id = '$MA'" >/dev/null
  if apply_mig "$D" "$GUARD"; then
    q "$D" "$(as_user $MKA) insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, context) values ('$TA', 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', '$MA', '{}')" >"$W/v.err" 2>&1
    [ "$(q "$D" "select count(*) from public.prompter_approvals where resource_id='$MA' and status='PENDING' and guard_version=2")" = 1 ] && pass "guard-stamped PENDING approval created by Marketing" || bad "guard insert: $(cat "$W/v.err")"
    r=$(del "$D"); [ "$r" = "deleted||1" ] && pass "with Guard v2: deleted and the PENDING approval closed by the trusted service_role session" || bad "guard delete: $r"
    r=$(PS -At -d "$D" -c "$(as_user $MKA) insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, context) values ('$TA', 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', '$MA', '{}')" 2>&1)
    echo "$r" | grep -q "approval_campaign_not_found" && pass "with Guard v2: a new approval for the deleted campaign is refused (approval_campaign_not_found)" || bad "orphan insert with guard: $r"
  else bad "guard migration apply: $(head -2 "$W/apply.err")"; fi
  P -d postgres -c "drop database $D" >/dev/null
}

conc() { # <base template> <label>: real parallel backends
  local B="$1" L="$2" D r t0 t1 e hold="select pg_sleep(2)"
  SEC="$L/C-concurrency"
  # C1 platform metric insert vs delete (both orders)
  D=$(cname c); clone "$D" "$B"
  bg "$D" a "begin; insert into public.prompter_marketing_metrics (tenant_id, master_campaign_id, platform, date, spend) values ('$TA', '$MA', 'FACEBOOK', current_date, 5); $hold; commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  [ "$r" = "has_history|metrics|0" ] && ge "$e" 1 && pass "metric insert first (uncommitted): delete waited ${e}s then saw it -> has_history|metrics" || bad "C1a r=$r e=$e"
  refused_clean "$D" "C1a"; P -d postgres -c "drop database $D" >/dev/null
  D=$(cname c); clone "$D" "$B"
  bg "$D" b "begin; set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA'); $hold; commit;"
  sleep 0.5; bg "$D" a "insert into public.prompter_marketing_metrics (tenant_id, master_campaign_id, platform, date, spend) values ('$TA', '$MA', 'FACEBOOK', current_date, 5)"; wait
  grep -q deleted "$W/b.out" && [ "$(cat "$W/a.rc")" != 0 ] && grep -q "foreign key" "$W/a.out" && ge "$(cat "$W/a.t")" 1 \
    && pass "delete first: metric insert waited $(cat "$W/a.t")s then failed on the FK (no orphan metric)" || bad "C1b b=$(cat "$W/b.out") a=$(cat "$W/a.out")"
  [ "$(q "$D" "select count(*) from public.prompter_marketing_metrics")" = 0 ] && pass "no metric row exists for the deleted campaign" || bad "orphan metric"
  P -d postgres -c "drop database $D" >/dev/null

  # C2 conversion insert vs delete (ON DELETE SET NULL FK: the insert must not survive as an orphan either)
  D=$(cname c); clone "$D" "$B"
  bg "$D" a "begin; insert into public.prompter_conversions (tenant_id, channel_campaign_id, event_type) values ('$TA', '$CA', 'PURCHASE'); $hold; commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  [ "$r" = "has_history|conversions|0" ] && ge "$e" 1 && pass "conversion on the channel first: delete waited ${e}s -> has_history|conversions" || bad "C2a r=$r e=$e"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname c); clone "$D" "$B"
  bg "$D" b "begin; set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA'); $hold; commit;"
  sleep 0.5; bg "$D" a "insert into public.prompter_conversions (tenant_id, master_campaign_id, event_type) values ('$TA', '$MA', 'PURCHASE')"; wait
  grep -q deleted "$W/b.out" && grep -q "foreign key" "$W/a.out" && pass "delete first: conversion insert waited $(cat "$W/a.t")s then failed on the FK" || bad "C2b a=$(cat "$W/a.out")"
  P -d postgres -c "drop database $D" >/dev/null

  # C3 manual metric insert vs delete (manual migration installed)
  D=$(cname c); clone "$D" "$B"; apply_mig "$D" "$MANUAL"
  bg "$D" a "begin; insert into public.prompter_manual_ad_metrics (tenant_id, master_campaign_id, channel_campaign_id, channel, metric_date, spend, impressions, clicks, conversions, revenue, currency) values ('$TA', '$MA', '$CA', 'FACEBOOK', current_date, 1, 1, 0, 0, 0, 'IDR'); $hold; commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  [ "$r" = "has_history|manual_metrics|0" ] && ge "$e" 1 && pass "manual metric first: delete waited ${e}s -> has_history|manual_metrics" || bad "C3a r=$r e=$e $(cat "$W/a.out")"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname c); clone "$D" "$B"; apply_mig "$D" "$MANUAL"
  bg "$D" b "begin; set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA'); $hold; commit;"
  sleep 0.5; bg "$D" a "insert into public.prompter_manual_ad_metrics (tenant_id, master_campaign_id, channel_campaign_id, channel, metric_date, spend, impressions, clicks, conversions, revenue, currency) values ('$TA', '$MA', '$CA', 'FACEBOOK', current_date, 1, 1, 0, 0, 0, 'IDR')"; wait
  grep -q deleted "$W/b.out" && [ "$(cat "$W/a.rc")" != 0 ] && [ "$(q "$D" "select count(*) from public.prompter_manual_ad_metrics")" = 0 ] \
    && pass "delete first: manual metric insert waited $(cat "$W/a.t")s then failed ($(grep -o 'ERROR:.*' "$W/a.out" | head -1 | cut -c1-80))" || bad "C3b a=$(cat "$W/a.out")"
  P -d postgres -c "drop database $D" >/dev/null

  # C4 submit (the REAL fn_reserve_active_campaign_slot, as the authenticated Owner) vs delete
  D=$(cname c); clone "$D" "$B"
  bg "$D" a "$(as_user $OA) begin; select allowed from public.fn_reserve_active_campaign_slot('$MA'); $hold; commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  grep -q '^t$' "$W/a.out" && [ "$r" = "not_draft||0" ] && ge "$e" 1 && [ "$(q "$D" "select status from public.prompter_master_campaigns where id='$MA'")" = AWAITING_APPROVAL ] \
    && pass "submit first: delete waited ${e}s on the tenant lock -> not_draft, campaign AWAITING_APPROVAL kept" || bad "C4a r=$r e=$e a=$(cat "$W/a.out")"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname c); clone "$D" "$B"
  bg "$D" b "begin; set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA'); $hold; commit;"
  sleep 0.5; bg "$D" a "$(as_user $OA) select coalesce(reason, 'ALLOWED') from public.fn_reserve_active_campaign_slot('$MA')"; wait
  grep -q deleted "$W/b.out" && grep -q NOT_FOUND "$W/a.out" && ge "$(cat "$W/a.t")" 1 && pass "delete first: submit waited $(cat "$W/a.t")s -> NOT_FOUND (no AWAITING_APPROVAL ghost)" || bad "C4b a=$(cat "$W/a.out") b=$(cat "$W/b.out")"
  P -d postgres -c "drop database $D" >/dev/null

  # C5 approve / reject (Owner UPDATE through RLS, no Guard v2) vs delete
  local dec
  for dec in APPROVED REJECTED; do
    D=$(cname c); clone "$D" "$B"
    q "$D" "insert into public.prompter_approvals (id, tenant_id, approval_type, status, resource_type, resource_id) values ('e0000000-0000-4000-8000-000000000001', '$TA', 'CAMPAIGN_LAUNCH', 'PENDING', 'prompter_master_campaigns', '$MA')" >/dev/null
    bg "$D" a "$(as_user $OA) begin; update public.prompter_approvals set status = '$dec', decided_by = '$OA', decided_at = now() where id = 'e0000000-0000-4000-8000-000000000001' and status = 'PENDING'; $hold; commit;"
    sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
    [ "$r" = "has_history|approval_decided|0" ] && ge "$e" 1 && pass "$dec first (uncommitted): delete waited ${e}s on the approvals lock -> has_history|approval_decided" || bad "C5a $dec r=$r e=$e"
    refused_clean "$D" "C5a $dec"; P -d postgres -c "drop database $D" >/dev/null
    D=$(cname c); clone "$D" "$B"
    q "$D" "insert into public.prompter_approvals (id, tenant_id, approval_type, status, resource_type, resource_id) values ('e0000000-0000-4000-8000-000000000001', '$TA', 'CAMPAIGN_LAUNCH', 'PENDING', 'prompter_master_campaigns', '$MA')" >/dev/null
    bg "$D" b "begin; set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA'); $hold; commit;"
    sleep 0.5; bg "$D" a "$(as_user $OA) update public.prompter_approvals set status = '$dec', decided_by = '$OA', decided_at = now() where id = 'e0000000-0000-4000-8000-000000000001' and status = 'PENDING' returning id"; wait
    grep -q deleted "$W/b.out" && ! grep -q 'e0000000' "$W/a.out" && ge "$(cat "$W/a.t")" 1 && [ "$(q "$D" "select status from public.prompter_approvals where id='e0000000-0000-4000-8000-000000000001'")" = EXPIRED ] \
      && pass "delete first: the $dec decision waited $(cat "$W/a.t")s and matched 0 rows (approval stays EXPIRED, decision not recorded)" || bad "C5b $dec a=$(cat "$W/a.out")"
    P -d postgres -c "drop database $D" >/dev/null
  done

  # C6 new approval INSERT (Marketing through RLS, no Guard v2) vs delete
  D=$(cname c); clone "$D" "$B"
  bg "$D" a "$(as_user $MKA) begin; insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, requested_by) values ('$TA', 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', '$MA', '$MKA'); $hold; commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  [ "$r" = "deleted||1" ] && ge "$e" 1 && [ "$(q "$D" "select count(*) from public.prompter_approvals where resource_id='$MA' and status='PENDING'")" = 0 ] \
    && pass "approval INSERT first (uncommitted): delete waited ${e}s, then closed it (pending_closed=1): no orphan PENDING" || bad "C6a r=$r e=$e"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname c); clone "$D" "$B"
  bg "$D" b "begin; set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA'); $hold; commit;"
  sleep 0.5; bg "$D" a "$(as_user $MKA) insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, requested_by) values ('$TA', 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', '$MA', '$MKA')"; wait
  if grep -q deleted "$W/b.out" && ge "$(cat "$W/a.t")" 1 && [ "$(cat "$W/a.rc")" = 0 ] && [ "$(q "$D" "select count(*) from public.prompter_approvals where resource_id='$MA' and status='PENDING'")" = 1 ]; then
    pass "KNOWN RESIDUAL (documented, P2): delete first -> the approval INSERT waited $(cat "$W/a.t")s on the lock, then succeeded AFTER the delete: one orphan PENDING approval (no FK/trigger without Guard v2)"
  else bad "C6b unexpected: a=$(cat "$W/a.out") rc=$(cat "$W/a.rc")"; fi
  P -d postgres -c "drop database $D" >/dev/null

  # C6g the same race with Guard v2 installed: insert refused, and insert-first does not deadlock
  D=$(cname c); clone "$D" "$B"
  q "$D" "update public.prompter_master_campaigns set ai_proposal = '{\"headline\":\"H\",\"primary_text\":\"P\",\"cta\":\"Beli\",\"purchase_destination\":{\"type\":\"NONE\"}}' where id = '$MA'" >/dev/null
  apply_mig "$D" "$GUARD"
  bg "$D" b "begin; set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA'); $hold; commit;"
  sleep 0.5; bg "$D" a "$(as_user $MKA) insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, context) values ('$TA', 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', '$MA', '{}')"; wait
  grep -q deleted "$W/b.out" && grep -q approval_campaign_not_found "$W/a.out" && [ "$(q "$D" "select count(*) from public.prompter_approvals where resource_id='$MA'")" = 0 ] \
    && pass "with Guard v2, delete first: the approval INSERT waited $(cat "$W/a.t")s and was refused (approval_campaign_not_found): no orphan" || bad "C6g a=$(cat "$W/a.out")"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname c); clone "$D" "$B"
  q "$D" "update public.prompter_master_campaigns set ai_proposal = '{\"headline\":\"H\",\"primary_text\":\"P\",\"cta\":\"Beli\",\"purchase_destination\":{\"type\":\"NONE\"}}' where id = '$MA'" >/dev/null
  apply_mig "$D" "$GUARD"
  bg "$D" a "$(as_user $MKA) begin; insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, context) values ('$TA', 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', '$MA', '{}'); $hold; commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  [ "$r" = "deleted||1" ] && ! grep -qi deadlock "$W/a.out" && [ "$(cat "$W/a.rc")" = 0 ] && pass "with Guard v2, insert first (trigger holds FOR SHARE on the campaign): delete waited ${e}s, no deadlock, approval closed" || bad "C6h r=$r a=$(cat "$W/a.out")"
  P -d postgres -c "drop database $D" >/dev/null

  # C7 busy: a writer holds the campaign row, or the approvals table, longer than lock_timeout (3s)
  D=$(cname c); clone "$D" "$B"
  bg "$D" a "begin; select 1 from public.prompter_master_campaigns where id = '$MA' for update; select pg_sleep(5); commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  [ "$r" = "busy||0" ] && ge "$e" 2.5 && awk -v e="$e" 'BEGIN{exit !(e<4.6)}' && pass "campaign row held 5s: busy after ${e}s (lock_timeout 3s)" || bad "C7a r=$r e=$e"
  refused_clean "$D" "C7a busy"
  [ "$(q "$D" "show lock_timeout")" = 0 ] && pass "lock_timeout is transaction-local (a new session still has the server default)" || bad "lock_timeout leaked"
  bg "$D" a "$(as_user $OB) begin; insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id) values ('$TB', 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', '$MB'); select pg_sleep(5); commit;"
  sleep 0.5; t0=$(now); r=$(del "$D"); t1=$(now); wait; e=$(el "$t0" "$t1")
  [ "$r" = "busy||0" ] && ge "$e" 2.5 && pass "an approval write of ANOTHER tenant held 5s: busy after ${e}s (documented cost of the table lock), nothing deleted" || bad "C7b r=$r e=$e"
  refused_clean "$D" "C7b busy"
  P -d postgres -c "drop database $D" >/dev/null

  # C8 two deletes of the same campaign at once; C9 deletes in two tenants at once
  D=$(cname c); clone "$D" "$B"
  bg "$D" a "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')"
  bg "$D" b "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')"; wait
  [ "$(cat "$W/a.out" "$W/b.out" | sort | tr '\n' ' ')" = "deleted not_found " ] && [ "$(deleted_audits "$D")" = 1 ] && pass "two parallel deletes: exactly one deleted, the other not_found, one audit row" || bad "C8 a=$(cat "$W/a.out") b=$(cat "$W/b.out")"
  P -d postgres -c "drop database $D" >/dev/null
  D=$(cname c); clone "$D" "$B"
  bg "$D" a "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')"
  bg "$D" b "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TB','$MB','$OB')"; wait
  [ "$(cat "$W/a.out")" = deleted ] && [ "$(cat "$W/b.out")" = deleted ] && pass "parallel deletes in two tenants: both deleted (serialised on the approvals lock, no deadlock)" || bad "C9 a=$(cat "$W/a.out") b=$(cat "$W/b.out")"
  P -d postgres -c "drop database $D" >/dev/null
}

# ---------------- build bases ----------------
SEC="build"
build_base add_full 99999999999999 && pass "FULL base: stub + every repo migration except manual metrics and Approval Guard v2, then Paket B twice (idempotent)" || { bad "FULL base"; exit 1; }
build_base add_early 20261018160000 && pass "EARLY base: stub + migrations before 20261018160000, then Paket B twice" || { bad "EARLY base"; exit 1; }
for b in add_full add_early; do
  [ "$(q $b "select (to_regclass('public.prompter_manual_ad_metrics') is null)::text || '|' || (select count(*) from pg_trigger where tgrelid = 'public.prompter_approvals'::regclass and not tgisinternal)")" = "true|0" ] \
    && pass "$b matches the production finding: no prompter_manual_ad_metrics, no trigger on prompter_approvals" || bad "$b shape"
done

suite add_full FULL
conc add_full FULL
suite add_early EARLY
conc add_early EARLY

# ---------------- N: negative controls (a weakened function must make the checks above fail) ----------------
SEC="N-negative-controls"
mutant() { # <db> <file>: clone FULL and replace the function with a mutated copy of the migration
  clone "$1" add_full && P -d "$1" -f "$2" >/dev/null
}
sed '/^    lock table public.prompter_approvals in share row exclusive mode;$/d' "$MIG" > "$W/n1.sql"
if cmp -s "$MIG" "$W/n1.sql"; then bad "N1 mutation did not apply"; else
  D=$(cname n); mutant "$D" "$W/n1.sql"
  q "$D" "insert into public.prompter_approvals (id, tenant_id, approval_type, status, resource_type, resource_id) values ('e0000000-0000-4000-8000-000000000001', '$TA', 'CAMPAIGN_LAUNCH', 'PENDING', 'prompter_master_campaigns', '$MA')" >/dev/null
  bg "$D" a "$(as_user $OA) begin; update public.prompter_approvals set status = 'APPROVED', decided_by = '$OA', decided_at = now() where id = 'e0000000-0000-4000-8000-000000000001' and status = 'PENDING'; select pg_sleep(2); commit;"
  sleep 0.5; r=$(del "$D"); wait
  [ "$r" != "has_history|approval_decided|0" ] && pass "without the approvals table lock the approve-vs-delete race is LOST (got '$r': an APPROVED approval of a deleted campaign); the C5a check detects it" || bad "N1 control did not change the outcome ($r)"
  P -d postgres -c "drop database $D" >/dev/null
fi
sed "s/^      v_schema := 'manual_metrics_drift';$/      v_manual := 'absent_verified';/" "$MIG" > "$W/n2.sql"
if cmp -s "$MIG" "$W/n2.sql"; then bad "N2 mutation did not apply"; else
  D=$(cname n); mutant "$D" "$W/n2.sql"
  q "$D" "create function public.fn_prompter_manual_ad_metrics_guard() returns trigger language plpgsql as \$\$ begin return new; end \$\$" >/dev/null
  r=$(del "$D")
  [ "$r" = "deleted||0" ] && pass "with the drift branch disabled a leftover of the manual migration is ignored and the draft is deleted; the S check detects it" || bad "N2 control ($r)"
  P -d postgres -c "drop database $D" >/dev/null
fi
{ cat "$MIG"; echo "grant execute on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) to authenticated;"; } > "$W/n3.sql"
D=$(cname n); mutant "$D" "$W/n3.sql"
r=$(PS -At -v VERBOSITY=verbose -d "$D" -c "$(as_user $OA) select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')" 2>&1)
echo "$r" | grep -q 42501 && bad "N3 control: grant had no effect" || pass "with EXECUTE granted to authenticated the JWT caller gets through ('$(echo "$r" | tail -1)'); the G check detects it"
P -d postgres -c "drop database $D" >/dev/null
if old=$(git -C "$root" show 90065bb01e3658986f3a23193f6a3663f54d4fe1:supabase/migrations/20261130180000_prompter_atomic_delete_draft_campaign.sql 2>/dev/null); then
  echo "$old" > "$W/n4.sql"; D=$(cname n); mutant "$D" "$W/n4.sql"
  r=$(PS -At -v VERBOSITY=verbose -d "$D" -c "set role service_role; select outcome from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')" 2>&1)
  echo "$r" | grep -q "42P01" && pass "the PREVIOUS version (90065bb) on the production-like schema fails with 42P01 (manual table missing): generic error, no specific outcome" || bad "N4 old version: $r"
  P -d postgres -c "drop database $D" >/dev/null
else note "N4 skipped: commit 90065bb not reachable in this checkout"; fi

# ---------------- R: rollback ----------------
SEC="R-rollback"
D=$(cname r); clone "$D" add_full
grep -qE '^[[:space:]]*\\' "$DOWN" && bad "rollback has psql meta-commands" || pass "rollback is plain SQL"
P -d "$D" -f "$DOWN" >/dev/null && P -d "$D" -f "$DOWN" >/dev/null && pass "rollback runs twice (idempotent)" || bad "rollback"
[ "$(q "$D" "select to_regprocedure('public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)') is null")" = t ] && [ "$(alive "$D")" = 1 ] && pass "rollback drops only the function; data untouched" || bad "rollback state"
r=$(PS -At -v VERBOSITY=verbose -d "$D" -c "set role service_role; select * from public.fn_delete_draft_campaign_atomic('$TA','$MA','$OA')" 2>&1)
echo "$r" | grep -q 42883 && pass "after rollback the call fails 42883 (the app maps it to rpc_missing, nothing deleted)" || bad "after rollback: $r"
P -d "$D" -f "$MIG" >/dev/null && [ "$(del "$D")" = "deleted||0" ] && pass "re-apply after rollback works" || bad "re-apply"
P -d postgres -c "drop database $D" >/dev/null
P -d postgres -c "drop database add_full" -c "drop database add_early" >/dev/null

echo "---- summary per section (pass/fail) ----"
for s in $(printf '%s\n' "${!SP[@]}" "${!SF[@]}" | sort -u); do echo "SECTION $s: ${SP[$s]:-0} passed, ${SF[$s]:-0} failed"; done
echo "TOTAL: $total_pass passed, $total_fail failed"
[ "$fail" = 0 ] && echo "ALL ATOMIC DELETE DRAFT CHECKS PASSED" || { echo "SOME ATOMIC DELETE DRAFT CHECKS FAILED"; exit 1; }
