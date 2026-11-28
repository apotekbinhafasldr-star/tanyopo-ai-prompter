#!/usr/bin/env bash
# Real parallel backends against a throw-away database prepared by run-local.sh (support + real approvals DDL + migration).
# C1 two submits, C2 two approvals, C3 approve vs cancel, C4 approve vs edit of the proposal (row lock FOR SHARE).
set -uo pipefail
DB="$1"; HOST="${PGHOST:-/tmp}"; PORT="${PGPORT:-5544}"; USER_="${PGUSER:-postgres}"
export PGOPTIONS="-c client_min_messages=warning"
PA() { psql -h "$HOST" -p "$PORT" -U "$USER_" -d "$DB" -X -q -At "$@" 2>&1; }
TA=a0000000-0000-4000-8000-00000000000a; OA=a1000000-0000-4000-8000-0000000000a1; MA=a3000000-0000-4000-8000-0000000000a3; MA2=a5000000-0000-4000-8000-0000000000a5
PA -c "insert into public.tenants(id) values ('$TA') on conflict do nothing;
 insert into auth.users(id,email) values ('$OA','o@x.invalid'),('$MA','m@x.invalid'),('$MA2','m2@x.invalid') on conflict do nothing;
 insert into public.user_profiles(id,tenant_id,nama,role) values ('$OA','$TA','o','owner'),('$MA','$TA','m','marketing'),('$MA2','$TA','m2','marketing') on conflict do nothing;" >/dev/null
fail=0; pass() { echo "PASS: $*"; }; bad() { echo "FAIL: $*"; fail=1; }
W=$(mktemp -d)
PROP='{"headline":"Kopi Robusta","primary_text":"Rasakan kopi asli, pesan sekarang","cta":"Beli Sekarang"}'
newc() { local id; id=$(cat /proc/sys/kernel/random/uuid); PA -c "insert into public.prompter_master_campaigns(id,tenant_id,status,daily_budget,total_budget,ai_proposal) values ('$id','$TA','$2','1','2','$PROP')" >/dev/null; echo "$id"; }
# run SQL as an authenticated user in its own backend; output goes to a file
run() { # <uid> <file> <sql...>
  local uid="$1" out="$2"; shift 2
  printf "set role authenticated;\nselect set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', false);\n%s\n" "$uid" "$*" | psql -h "$HOST" -p "$PORT" -U "$USER_" -d "$DB" -X -q -At -v ON_ERROR_STOP=0 >"$out" 2>&1
}
INS() { echo "insert into public.prompter_approvals(tenant_id,approval_type,resource_type,resource_id,context) values ('$TA','CAMPAIGN_LAUNCH','prompter_master_campaigns','$1','{\"destination_snapshot\":{\"version\":1,\"kind\":\"legacy_unresolved\"}}');"; }

# C1 two parallel submits of one campaign (both hold their transaction open for 1.5 s): one wins, the other gets 23505
c=$(newc x DRAFT)
run $MA "$W/c1a" "begin; $(INS $c) select pg_sleep(1.5); commit;" & run $MA2 "$W/c1b" "begin; $(INS $c) select pg_sleep(1.5); commit;" & wait
rows=$(PA -c "select count(*) from public.prompter_approvals where resource_id='$c'"); dup=$(cat "$W"/c1a "$W"/c1b | grep -c 'duplicate key.*prompter_approvals_one_active_launch')
[ "$rows" = 1 ] && [ "$dup" = 1 ] && pass "C1 two parallel submits: exactly one row, the loser gets the unique violation (23505)" || bad "C1 rows=$rows dup=$dup $(cat $W/c1a $W/c1b)"

# C2 two parallel approvals (compare-and-set on PENDING, as the application does): one winner
c=$(newc x DRAFT); run $MA "$W/s" "$(INS $c)"; PA -c "update public.prompter_master_campaigns set status='AWAITING_APPROVAL' where id='$c'" >/dev/null
UPD="update public.prompter_approvals set status='APPROVED' where resource_id='$c' and status='PENDING' returning id;"
run $OA "$W/c2a" "begin; $UPD select pg_sleep(1); commit;" & run $OA "$W/c2b" "begin; $UPD select pg_sleep(1); commit;" & wait
won=$(cat "$W"/c2a "$W"/c2b | grep -cE '^[0-9a-f-]{36}$'); st=$(PA -c "select status||':'||(decided_by='$OA') from public.prompter_approvals where resource_id='$c'")
[ "$won" = 1 ] && [ "$st" = "APPROVED:true" ] && pass "C2 two parallel approvals: one winner, one APPROVED row decided by the owner" || bad "C2 won=$won st=$st $(cat $W/c2a $W/c2b)"

# C3 approve vs cancel (APPROVED vs EXPIRED, both CAS on PENDING): one winner, the other matches 0 rows
c=$(newc x DRAFT); run $MA "$W/s" "$(INS $c)"; PA -c "update public.prompter_master_campaigns set status='AWAITING_APPROVAL' where id='$c'" >/dev/null
run $OA "$W/c3a" "begin; update public.prompter_approvals set status='APPROVED' where resource_id='$c' and status='PENDING' returning id; select pg_sleep(1); commit;" &
run $OA "$W/c3b" "begin; update public.prompter_approvals set status='EXPIRED' where resource_id='$c' and status='PENDING' returning id; select pg_sleep(1); commit;" & wait
won=$(cat "$W"/c3a "$W"/c3b | grep -cE '^[0-9a-f-]{36}$'); n=$(PA -c "select count(*) from public.prompter_approvals where resource_id='$c' and status in ('APPROVED','EXPIRED')")
[ "$won" = 1 ] && [ "$n" = 1 ] && pass "C3 approve vs cancel in parallel: exactly one outcome" || bad "C3 won=$won n=$n"

# C4 approve vs edit of ai_proposal: the editor holds the campaign row for 2 s; the approval (FOR SHARE) waits and then sees the NEW copy
c=$(newc x DRAFT); run $MA "$W/s" "$(INS $c)"; PA -c "update public.prompter_master_campaigns set status='AWAITING_APPROVAL' where id='$c'" >/dev/null
run $MA "$W/c4e" "begin; update public.prompter_master_campaigns set ai_proposal = ai_proposal || '{\"headline\":\"Judul BARU\"}' where id='$c'; select pg_sleep(2); commit;" &
sleep 0.7
t0=$(date +%s.%N); run $OA "$W/c4a" "update public.prompter_approvals set status='APPROVED' where resource_id='$c' and status='PENDING';"; t1=$(date +%s.%N)
wait
waited=$(echo "$t1 - $t0 > 0.8" | bc -l 2>/dev/null || echo 1)
st=$(PA -c "select status from public.prompter_approvals where resource_id='$c'")
grep -q 'approval_campaign_changed' "$W/c4a" && [ "$st" = PENDING ] && [ "$waited" = 1 ] && pass "C4 approve vs concurrent edit of the copy: the approval waited for the editor and was refused (approval_campaign_changed); no approval over a different copy" || bad "C4 st=$st waited=$waited $(cat $W/c4a)"
# C4b the other order: the approver holds the lock; the edit waits and happens AFTER the approval commit (the launch compares the hash and refuses)
c=$(newc x DRAFT); run $MA "$W/s" "$(INS $c)"; PA -c "update public.prompter_master_campaigns set status='AWAITING_APPROVAL' where id='$c'" >/dev/null
run $OA "$W/c4b1" "begin; update public.prompter_approvals set status='APPROVED' where resource_id='$c' and status='PENDING'; select pg_sleep(2); commit;" &
sleep 0.7
t0=$(date +%s.%N); run $MA "$W/c4b2" "update public.prompter_master_campaigns set ai_proposal = ai_proposal || '{\"cta\":\"Lain\"}' where id='$c';"; t1=$(date +%s.%N)
wait
waited=$(echo "$t1 - $t0 > 0.8" | bc -l 2>/dev/null || echo 1)
h=$(PA -c "select (a.context->'copy_snapshot'->>'hash') is distinct from public.prompter_copy_fingerprint_v2(m.ai_proposal) from public.prompter_approvals a join public.prompter_master_campaigns m on m.id=a.resource_id where m.id='$c'")
[ "$waited" = 1 ] && [ "$h" = t ] && pass "C4b approve then edit: the edit waited for the approval commit; the stored hash no longer matches the edited copy (launch compares and refuses)" || bad "C4b waited=$waited h=$h"
rm -rf "$W"; [ "$fail" = 0 ]
