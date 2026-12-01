#!/usr/bin/env bash
# LOCAL-ONLY uji paket Opsi A (supabase/tools/opsi-a/*.sql) pada PostgreSQL SEKALI PAKAI dengan data SINTETIS. Tidak pernah menyentuh Supabase.
# Menolak host non-lokal, nama database yang mirip database bersama, dan variabel kredensial. REQUIRE_PG_MAJOR=17 menolak versi lain.
# Skema: stub.sql (salinan stub harness #212: role anon/authenticated/service_role, auth.uid() dari request.jwt.claims, tenants,
# user_profiles, fn_current_*, storage, cron, DAN default privileges Supabase "grant all on tables to anon, authenticated, service_role")
# + migrasi ASLI repo berurutan, KECUALI 20261018160000 (manual ad metrics) dan 20261128220000 (Approval Guard v2): temuan production
# 1 Des (keduanya tidak tercatat di ledger). Skenario Guard v2 menerapkan migrasi aslinya pada klon. Bukti kelas SANDBOX, bukan REAL.
set -uo pipefail
HOST="${PGHOST:-/tmp}"; PORT="${PGPORT:-5544}"; USER_="${PGUSER:-postgres}"
case "$HOST" in /*|localhost|127.0.0.1|::1) ;; *) echo "REFUSED: non-local PGHOST=$HOST" >&2; exit 2;; esac
for k in SUPABASE_SECRET_KEY SUPABASE_SERVICE_ROLE_KEY SUPABASE_ACCESS_TOKEN DATABASE_URL POSTGRES_URL TOKEN_ENCRYPTION_KEY; do
  if [ -n "${!k:-}" ]; then echo "REFUSED: $k is set" >&2; exit 2; fi
done
case "${PGDATABASE:-}" in *supabase*|*prod*|*umkmpro*) echo "REFUSED: PGDATABASE looks like a shared database" >&2; exit 2;; esac
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/../../.." && pwd)"; T="$root/supabase/tools/opsi-a"
PRE="$T/PRECHECK.sql"; APPLY="$T/APPLY.sql"; DRY="$T/DRYRUN.sql"; POST="$T/POSTCHECK.sql"; RB="$T/ROLLBACK.sql"
GUARD="$root/supabase/migrations/20261128220000_prompter_approval_guard_v2.sql"
PS() { PGOPTIONS="-c client_min_messages=warning" psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q "$@"; }
P() { PS -v ON_ERROR_STOP=1 "$@"; }
PA() { PS -At "$@"; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fail=0; SEC=""; declare -A SP SF; ORDER=()
pass() { echo "PASS: [$SEC] $*"; [ -z "${SP[$SEC]+x}" ] && [ -z "${SF[$SEC]+x}" ] && ORDER+=("$SEC"); SP[$SEC]=$(( ${SP[$SEC]:-0} + 1 )); }
bad() { echo "FAIL: [$SEC] $*"; [ -z "${SP[$SEC]+x}" ] && [ -z "${SF[$SEC]+x}" ] && ORDER+=("$SEC"); SF[$SEC]=$(( ${SF[$SEC]:-0} + 1 )); fail=1; }
note() { echo "NOTE: [$SEC] $*"; }
eq() { [ "$2" = "$3" ] && pass "$1" || bad "$1 (dapat '$2', harap '$3')"; }
SRV=$(PA -d postgres -c "show server_version_num") || { echo "FAIL: cannot connect"; exit 1; }
if [ -n "${REQUIRE_PG_MAJOR:-}" ]; then
  [ $((SRV/10000)) = "$REQUIRE_PG_MAJOR" ] || { echo "REFUSED: server_version_num=$SRV is not PostgreSQL $REQUIRE_PG_MAJOR" >&2; exit 2; }
fi
echo "SANDBOX: $(PA -d postgres -c 'select version()')"
for f in "$PRE" "$DRY" "$APPLY" "$POST" "$RB" "$here/stub.sql" "$here/seed.sql"; do echo "md5 $(md5sum "$f" | cut -d' ' -f1)  ${f#$root/}"; done

TA=a0000000-0000-4000-8000-00000000000a; TB=b0000000-0000-4000-8000-00000000000b
OA=11111111-1111-4111-8111-111111111111; MKA=22222222-2222-4222-8222-222222222222; OB=33333333-3333-4333-8333-333333333333
MA=c0000000-0000-4000-8000-0000000000a1; MB=c0000000-0000-4000-8000-0000000000b2; PRA=d0000000-0000-4000-8000-0000000000a1

# as <db> <role> <sub|-> <sql>: hasil baris terakhir, atau ERR:<sqlstate> bila error
as() {
  local out claims=""
  [ "$3" != "-" ] && claims="{\"sub\":\"$3\",\"role\":\"$2\"}"
  out=$(PS -At -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -d "$1" -c "set role $2" -c "set request.jwt.claims = '$claims'" -c "$4" 2>&1)
  if echo "$out" | grep -q '^ERROR:'; then echo "ERR:$(echo "$out" | sed -n 's/^ERROR:  \([0-9A-Z]\{5\}\):.*/\1/p' | head -1)"; else echo "$out" | tail -1; fi
}
q() { PA -d "$1" -c "$2" 2>&1; }
cnt() { q "$1" "select count(*) from $2"; }
build_base() {
  P -d postgres -c "drop database if exists $1" -c "create database $1" >/dev/null || return 1
  P -d "$1" -f "$here/stub.sql" >/dev/null || return 1
  local f b
  for f in "$root"/supabase/migrations/2026*.sql; do
    b=$(basename "$f")
    case "$b" in 20261018160000_*|20261128220000_*) continue;; esac
    sed '/^create extension if not exists pg_cron;/d' "$f" | P -d "$1" >/dev/null 2>"$W/apply.err" || { echo "base $1: $b gagal: $(head -2 "$W/apply.err")"; return 1; }
  done
}
clone() { P -d postgres -c "drop database if exists $1" -c "create database $1 template $2" >/dev/null && P -d "$1" -f "$here/seed.sql" >/dev/null; }
pre() { PA -F'|' -d "$1" -f "$PRE" 2>&1; }
val() { grep "^[0-9]*|$2|" "$1" | awk -F'|' '{print $4}'; }
stat() { grep "^[0-9]*|$2|" "$1" | awk -F'|' '{print $5}'; }
post() { # <db> <fase> <precheck file>
  sed -e "s/'ISI_FASE'/'$2'/" -e "s/'ISI_F1'/'$(val "$3" F1)'/" -e "s/'ISI_F2'/'$(val "$3" F2)'/" -e "s/'ISI_F3'/'$(val "$3" F3)'/" \
      -e "s/'ISI_F4'/'$(val "$3" F4)'/" -e "s/'ISI_F5'/'$(val "$3" F5)'/" -e "s/'ISI_F7'/'$(val "$3" F7)'/" "$POST" > "$W/post.sql"
  PA -F'|' -d "$1" -f "$W/post.sql" 2>&1
}
rbfile() { sed -e "s/'ISI_RB'/'$1'/" -e "s/'ISI_F1'/'$2'/" "$RB" > "$W/rb.sql"; echo "$W/rb.sql"; }
STATE="select md5(string_agg(c.relname || ':' || coalesce(c.relacl::text, 'NULL'), '|' order by c.relname)) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public'"
TGT="select count(*) from unnest(array['prompter_attributions','prompter_channel_campaigns','prompter_conversions','prompter_marketing_metrics','prompter_master_campaigns','prompter_optimization_recommendations']) t cross join unnest(array['anon','authenticated']) r cross join unnest(array['DELETE','TRUNCATE','TRIGGER','REFERENCES','MAINTAIN']) p where has_table_privilege(r, ('public.'||t)::regclass, p)"

SEC="build"
build_base oa_tpl && pass "skema dari stub + migrasi repo (tanpa 20261018160000, 20261128220000)" || { bad "build base"; exit 1; }
eq "ACL awal prompter_master_campaigns = default Supabase (arwdDxtm)" "$(q oa_tpl "select relacl::text from pg_class where oid='public.prompter_master_campaigns'::regclass")" "{postgres=arwdDxtm/postgres,anon=arwdDxtm/postgres,authenticated=arwdDxtm/postgres,service_role=arwdDxtm/postgres}"

# ---------------- S0 statis ----------------
SEC="S0-statis"
for f in "$PRE" "$POST"; do
  grep -viE '^\s*--' "$f" | sed "s/'[^']*'//g" | grep -qiE '\b(insert into|update [a-z_."]+ set|delete from|drop |create |alter |truncate |grant |revoke |do \$|execute|set_config|copy)\b' \
    && bad "$(basename "$f") mengandung DDL/DML/execute" || pass "$(basename "$f") hanya SELECT"
done
DIFF=$(diff <(grep -v '^--' "$APPLY") <(grep -v '^--' "$DRY"))
[ "$(echo "$DIFF" | grep -c '^[<>]')" = 2 ] && echo "$DIFF" | grep -q '^< commit;$' && echo "$DIFF" | grep -q '^> rollback;$' \
  && pass "DRYRUN = APPLY persis kecuali commit -> rollback (di luar komentar)" || bad "DRYRUN berbeda: $DIFF"
grep -q '^revoke delete, truncate, trigger, references, maintain$' "$APPLY" && pass "APPLY memuat REVOKE literal lima privilege" || bad "REVOKE literal"
grep -qi 'prompter_approvals' <(grep -i '^revoke\|^  on table\|^  from' "$APPLY") && bad "REVOKE menyebut prompter_approvals" || pass "REVOKE tidak menyebut prompter_approvals"

# ---------------- S1 alur utama ----------------
SEC="S1-alur"
D=oa_s1; clone $D oa_tpl
S_AWAL=$(q $D "$STATE")
pre $D > "$W/pre1.txt"; cp "$W/pre1.txt" "$W/pre_baseline.txt"
eq "PRECHECK Z LANJUT" "$(stat "$W/pre1.txt" Z)" LANJUT
eq "PRECHECK S0 LANJUT (60 dari 60 masih ada)" "$(val "$W/pre1.txt" S0)|$(stat "$W/pre1.txt" S0)" "60 dari 60|LANJUT"
eq "PRECHECK K2 tanpa grant PUBLIC" "$(stat "$W/pre1.txt" K2)" LANJUT
eq "PRECHECK K3 tanpa keanggotaan role" "$(stat "$W/pre1.txt" K3)" LANJUT
eq "PRECHECK RB 60 digit 1 (default Supabase)" "$(val "$W/pre1.txt" RB)" "$(printf '1%.0s' $(seq 60))"
eq "PRECHECK 18 baris A (6 tabel x 3 role)" "$(grep -c '|A:prompter_' "$W/pre1.txt")" 18
echo "--- PRECHECK S1 (sandbox) ---"; cat "$W/pre1.txt"; echo "--- akhir PRECHECK ---"
# kontrol: sebelum Opsi A, authenticated Owner BISA DELETE (membuktikan uji 42501 nanti tidak tautologis)
q $D "insert into public.prompter_master_campaigns (id, tenant_id, name, objective, status) values ('c0000000-0000-4000-8000-0000000000f1', '$TA', 'Sementara', 'INCREASE_SALES', 'DRAFT')" >/dev/null
eq "SEBELUM APPLY: Owner A DELETE draft sendiri berhasil (1 baris)" "$(as $D authenticated $OA "with d as (delete from public.prompter_master_campaigns where id='c0000000-0000-4000-8000-0000000000f1' returning 1) select count(*) from d")" 1
# DRYRUN
PGOPTIONS="-c client_min_messages=notice" psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q -v ON_ERROR_STOP=1 -d $D -f "$DRY" -At -F'|' > "$W/dry.txt" 2>"$W/dry.err" && pass "DRYRUN selesai tanpa error" || bad "DRYRUN: $(cat "$W/dry.err")"
grep -q "OPSI-A asersi lulus" "$W/dry.err" && pass "DRYRUN: asersi di dalam transaksi lulus" || bad "DRYRUN asersi"
eq "DRYRUN: SELECT akhir 6 tabel keadaan=SEMULA" "$(grep -c '|SEMULA$' "$W/dry.txt")" 6
eq "DRYRUN: ACL seluruh public identik dengan awal (relacl mentah)" "$(q $D "$STATE")" "$S_AWAL"
pre $D > "$W/pre1b.txt"; eq "DRYRUN: F1..F7 dan RB sama dengan PRECHECK" "$(grep -E '\|(F[1-7]|RB)\|' "$W/pre1b.txt" | md5sum)" "$(grep -E '\|(F[1-7]|RB)\|' "$W/pre1.txt" | md5sum)"
# APPLY
P -d $D -f "$APPLY" -At -F'|' > "$W/apply.txt" 2>"$W/apply.err" && pass "APPLY selesai tanpa error" || bad "APPLY: $(cat "$W/apply.err")"
eq "APPLY: 6 tabel keadaan=TERCABUT" "$(grep -c '|TERCABUT$' "$W/apply.txt")" 6
eq "APPLY: 0 dari 60 privilege sasaran tersisa" "$(q $D "$TGT")" 0
eq "APPLY: ACL anon master = arw (SELECT/INSERT/UPDATE tetap)" "$(q $D "select array_to_string(array(select a from unnest(relacl::text[]) a where a like 'anon=%' or a like 'authenticated=%' or a like 'service_role=%'), ',') from pg_class where oid='public.prompter_master_campaigns'::regclass")" "anon=arw/postgres,authenticated=arw/postgres,service_role=arwdDxtm/postgres"
eq "APPLY: prompter_approvals tidak berubah (ACL)" "$(q $D "select relacl::text from pg_class where oid='public.prompter_approvals'::regclass")" "{postgres=arwdDxtm/postgres,anon=arwdDxtm/postgres,authenticated=arwdDxtm/postgres,service_role=arwdDxtm/postgres}"
eq "APPLY: RLS enam tabel tetap aktif" "$(q $D "select count(*) from pg_class where relname in ('prompter_attributions','prompter_channel_campaigns','prompter_conversions','prompter_marketing_metrics','prompter_master_campaigns','prompter_optimization_recommendations') and relrowsecurity")" 6
eq "APPLY: jumlah policy tidak berubah" "$(q $D "select count(*) from pg_policies where schemaname='public'")" "$(q oa_tpl "select count(*) from pg_policies where schemaname='public'")"
echo "--- APPLY S1 (SELECT akhir) ---"; cat "$W/apply.txt"
# POSTCHECK
post $D SETELAH-APPLY "$W/pre1.txt" > "$W/post1.txt"
for p in P0 P1 P2 P3 P4 P5 P6 P7; do eq "POSTCHECK SETELAH-APPLY $p PASS" "$(stat "$W/post1.txt" $p)" PASS; done
eq "POSTCHECK SETELAH-APPLY Z PASS" "$(stat "$W/post1.txt" Z)" PASS
echo "--- POSTCHECK SETELAH-APPLY ---"; cat "$W/post1.txt"
eq "POSTCHECK tanpa placeholder terisi -> Z UNKNOWN (bukan PASS)" "$(PA -F'|' -d $D -f "$POST" | grep '|Z|' | awk -F'|' '{print $5}')" UNKNOWN
# idempoten
S_APPLY=$(q $D "$STATE")
P -d $D -f "$APPLY" -At > /dev/null 2>"$W/apply2.err" && pass "APPLY kedua tanpa error" || bad "APPLY kedua: $(cat "$W/apply2.err")"
NOTI=$(PGOPTIONS="-c client_min_messages=notice" psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q -v ON_ERROR_STOP=1 -d $D -f "$APPLY" -At 2>&1 >/dev/null); echo "$NOTI" | grep -q "SUDAH-DITERAPKAN" && pass "APPLY kedua memberi NOTICE SUDAH-DITERAPKAN" || bad "notice SUDAH-DITERAPKAN"
eq "APPLY kedua: ACL identik (idempoten)" "$(q $D "$STATE")" "$S_APPLY"
pre $D > "$W/pre_after.txt"
eq "PRECHECK setelah APPLY: S0 SUDAH-DITERAPKAN" "$(stat "$W/pre_after.txt" S0)" SUDAH-DITERAPKAN
eq "PRECHECK setelah APPLY: Z SUDAH-DITERAPKAN" "$(stat "$W/pre_after.txt" Z)" SUDAH-DITERAPKAN
eq "PRECHECK setelah APPLY: RB 60 digit 0" "$(val "$W/pre_after.txt" RB)" "$(printf '0%.0s' $(seq 60))"

# ---------------- S2 kontrol negatif / positif sesudah APPLY (DB yang sama) ----------------
SEC="S2-kontrol"
r=$(as $D authenticated $OA "delete from public.prompter_master_campaigns where id='$MA'"); eq "Owner A DELETE draft (jalur Hapus Draft lama) -> 42501" "$r" ERR:42501
r=$(as $D authenticated $MKA "delete from public.prompter_master_campaigns where id='$MA'"); eq "Marketing A DELETE draft -> 42501" "$r" ERR:42501
r=$(as $D anon - "delete from public.prompter_master_campaigns"); eq "anon DELETE -> 42501" "$r" ERR:42501
r=$(as $D authenticated $OA "truncate public.prompter_master_campaigns cascade"); eq "authenticated TRUNCATE -> 42501" "$r" ERR:42501
r=$(as $D authenticated $OA "delete from public.prompter_channel_campaigns where master_campaign_id='$MA'"); eq "authenticated DELETE channel_campaigns -> 42501" "$r" ERR:42501
r=$(as $D authenticated $OA "delete from public.prompter_attributions where conversion_id='e0000000-0000-4000-8000-0000000000a1'"); eq "authenticated DELETE attributions (services/attribution.ts, sesi) -> 42501" "$r" ERR:42501
for t in prompter_conversions prompter_marketing_metrics prompter_optimization_recommendations; do
  r=$(as $D authenticated $OA "delete from public.$t where tenant_id='$TA'"); eq "authenticated DELETE $t -> 42501" "$r" ERR:42501
done
r=$(PS -d $D -c "set role authenticated" -c "vacuum public.prompter_master_campaigns" 2>&1 | grep -m1 WARNING); note "authenticated VACUUM sesudah APPLY (MAINTAIN dicabut): $r"
eq "campaign M1 masih ada setelah percobaan DELETE ditolak" "$(cnt $D "public.prompter_master_campaigns where id='$MA'")" 1
eq "authenticated SELECT campaign tenant sendiri (RLS) = 1" "$(as $D authenticated $OA "select count(*) from public.prompter_master_campaigns where tenant_id='$TA'")" 1
eq "authenticated SELECT campaign tenant B (RLS) = 0" "$(as $D authenticated $OA "select count(*) from public.prompter_master_campaigns where id='$MB'")" 0
eq "authenticated INSERT draft tenant sendiri = 1" "$(as $D authenticated $MKA "with i as (insert into public.prompter_master_campaigns (tenant_id, name, objective) values ('$TA', 'Baru', 'INCREASE_SALES') returning 1) select count(*) from i")" 1
eq "authenticated INSERT ke tenant B ditolak RLS (42501)" "$(as $D authenticated $MKA "insert into public.prompter_master_campaigns (tenant_id, name, objective) values ('$TB', 'X', 'INCREASE_SALES')")" ERR:42501
eq "authenticated UPDATE draft sendiri = 1" "$(as $D authenticated $OA "with u as (update public.prompter_master_campaigns set name='Ubah' where id='$MA' returning 1) select count(*) from u")" 1
eq "authenticated UPDATE campaign tenant B = 0 (RLS)" "$(as $D authenticated $OA "with u as (update public.prompter_master_campaigns set name='X' where id='$MB' returning 1) select count(*) from u")" 0
eq "authenticated INSERT konversi + atribusi tetap jalan" "$(as $D authenticated $OA "with c as (insert into public.prompter_conversions (tenant_id, event_type) values ('$TA','LEAD') returning id), a as (insert into public.prompter_attributions (tenant_id, conversion_id, attribution_model, weight) select '$TA', id, 'MANUAL', 100 from c returning 1) select count(*) from a")" 1
eq "authenticated INSERT optimization_recommendations tetap jalan" "$(as $D authenticated $OA "with c as (insert into public.prompter_master_campaigns (tenant_id, name, objective) values ('$TA', 'Rek', 'INCREASE_SALES') returning id), i as (insert into public.prompter_optimization_recommendations (tenant_id, master_campaign_id, recommendations) select '$TA', id, '[1]' from c returning 1) select count(*) from i")" 1
eq "authenticated hapus PRODUK yang dirujuk campaign (FK SET NULL dijalankan sebagai pemilik) tetap jalan" "$(as $D authenticated $OA "with d as (delete from public.prompter_products where id='$PRA' returning 1) select count(*) from d")" 1
eq "... dan product_id campaign menjadi NULL" "$(q $D "select coalesce(product_id::text,'NULL') from public.prompter_master_campaigns where id='$MA'")" NULL
eq "service_role DELETE campaign masih bisa (1 baris, cascade channel)" "$(as $D service_role - "with d as (delete from public.prompter_master_campaigns where id='$MA' returning 1) select count(*) from d")" 1
eq "cascade: channel M1 ikut hilang" "$(cnt $D "public.prompter_channel_campaigns where master_campaign_id='$MA'")" 0
eq "service_role TRUNCATE masih diizinkan (diuji di dalam transaksi yang di-rollback)" "$(PA -d $D -c "begin" -c "set local role service_role" -c "truncate public.prompter_attributions" -c "select 'ok'" -c "rollback" 2>&1 | grep -c '^ok$')" 1

# ---------------- S3 rollback ----------------
SEC="S3-rollback"
P -d $D -f "$RB" >/dev/null 2>"$W/rb0.err" && bad "ROLLBACK tanpa ISI_RB seharusnya ditolak" || { grep -q "ISI_RB belum diisi" "$W/rb0.err" && pass "ROLLBACK tanpa ISI_RB ditolak, tanpa perubahan" || bad "pesan: $(cat "$W/rb0.err")"; }
eq "... ACL tetap keadaan APPLY" "$(q $D "$STATE")" "$S_APPLY"
P -d $D -f "$(rbfile "$(val "$W/pre_baseline.txt" RB)" "0123456789abcdef0123456789abcdef")" >/dev/null 2>"$W/rb1.err" && bad "ROLLBACK dengan F1 salah seharusnya batal" || { grep -q "F1 sesudah" "$W/rb1.err" && pass "ROLLBACK dengan F1 salah: batal seluruhnya" || bad "pesan F1: $(cat "$W/rb1.err")"; }
eq "... ACL tetap keadaan APPLY (grant di dalam transaksi ikut batal)" "$(q $D "$STATE")" "$S_APPLY"
P -d $D -At -F'|' -f "$(rbfile "$(val "$W/pre_baseline.txt" RB)" "$(val "$W/pre_baseline.txt" F1)")" > "$W/rb.txt" 2>"$W/rb.err" && pass "ROLLBACK (RB+F1 dari PRECHECK) selesai" || bad "ROLLBACK: $(cat "$W/rb.err")"
eq "ROLLBACK: 6 tabel keadaan=SEMULA" "$(grep -c '|SEMULA$' "$W/rb.txt")" 6
eq "ROLLBACK: relacl mentah seluruh public identik dengan sebelum APPLY (termasuk urutan dan grantor)" "$(q $D "$STATE")" "$S_AWAL"
post $D SETELAH-ROLLBACK "$W/pre_baseline.txt" > "$W/post2.txt"
for p in P0 P1 P2 P3 P4 P5 P6 P7; do eq "POSTCHECK SETELAH-ROLLBACK $p PASS" "$(stat "$W/post2.txt" $p)" PASS; done
eq "POSTCHECK SETELAH-ROLLBACK Z PASS" "$(stat "$W/post2.txt" Z)" PASS
pre $D > "$W/pre_rb.txt"
eq "PRECHECK setelah ROLLBACK: F1..F7 dan RB = baseline" "$(grep -E '\|(F[1-7]|RB)\|' "$W/pre_rb.txt" | md5sum)" "$(grep -E '\|(F[1-7]|RB)\|' "$W/pre_baseline.txt" | md5sum)"
P -d $D -f "$(rbfile "$(val "$W/pre_baseline.txt" RB)" "$(val "$W/pre_baseline.txt" F1)")" >/dev/null 2>&1 && eq "ROLLBACK kedua idempoten" "$(q $D "$STATE")" "$S_AWAL" || bad "ROLLBACK kedua"
r=$(as $D authenticated $OA "with d as (delete from public.prompter_master_campaigns where id='$MB' returning 1) select count(*) from d"); eq "setelah ROLLBACK: DELETE authenticated kembali lolos privilege (RLS menyaring tenant B = 0)" "$r" 0
# rollback parsial: baseline tanpa MAINTAIN (mis. tabel dibuat sebelum upgrade PG17) -> MAINTAIN TIDAK dikembalikan
D2=oa_s3b; clone $D2 oa_tpl
q $D2 "revoke maintain on public.prompter_attributions, public.prompter_channel_campaigns, public.prompter_conversions, public.prompter_marketing_metrics, public.prompter_master_campaigns, public.prompter_optimization_recommendations from anon, authenticated" >/dev/null
pre $D2 > "$W/pre3b.txt"; S3B=$(q $D2 "$STATE")
eq "baseline tanpa MAINTAIN: RB memuat 0 di posisi MAINTAIN" "$(val "$W/pre3b.txt" RB)" "$(printf '11110%.0s' $(seq 12))"
P -d $D2 -f "$APPLY" >/dev/null 2>&1 && P -d $D2 -f "$(rbfile "$(val "$W/pre3b.txt" RB)" "$(val "$W/pre3b.txt" F1)")" >/dev/null 2>"$W/rb3b.err" \
  && eq "APPLY lalu ROLLBACK parsial: ACL identik dengan baseline (MAINTAIN tidak dikembalikan)" "$(q $D2 "$STATE")" "$S3B" || bad "S3b: $(cat "$W/rb3b.err")"
P -d $D2 -f "$APPLY" >/dev/null 2>&1; P -d $D2 -f "$(rbfile DEFAULT-SUPABASE "")" >/dev/null 2>"$W/rb3c.err" && \
  eq "ROLLBACK DEFAULT-SUPABASE: kelima privilege (termasuk MAINTAIN) diberikan" "$(q $D2 "$TGT")" 60 || bad "DEFAULT-SUPABASE: $(cat "$W/rb3c.err")"

# ---------------- S4 guard prasyarat (tanpa perubahan) ----------------
SEC="S4-guard"
gtest() { # <label> <setup sql> <pesan harap> [<cek precheck butir> <status harap>]
  local D=oa_g$RANDOM; clone $D oa_tpl; q $D "$2" >/dev/null
  local S0; S0=$(q $D "$STATE")
  if [ -n "${4:-}" ]; then pre $D > "$W/preg.txt"; eq "$1: PRECHECK $4 = $5" "$(stat "$W/preg.txt" "$4")" "$5"; eq "$1: PRECHECK Z BERHENTI" "$(stat "$W/preg.txt" Z)" BERHENTI; fi
  P -d $D -f "$APPLY" >/dev/null 2>"$W/g.err" && bad "$1: APPLY seharusnya menolak" || { grep -q "$3" "$W/g.err" && pass "$1: APPLY menolak ('$3')" || bad "$1: pesan $(head -2 "$W/g.err")"; }
  eq "$1: tanpa perubahan ACL" "$(q $D "$STATE")" "$S0"
  P -d postgres -c "drop database $D" >/dev/null
}
gtest "tabel hilang" "alter table public.prompter_conversions rename to prompter_conversions_x" "tabel tidak ada" "K1:prompter_conversions" BERHENTI
gtest "RLS mati" "alter table public.prompter_attributions disable row level security" "RLS tidak aktif" "K1:prompter_attributions" BERHENTI
gtest "PUBLIC memegang DELETE" "grant delete on public.prompter_attributions to public" "PUBLIC memegang privilege sasaran" K2 BERHENTI
gtest "hak lewat keanggotaan role" "create role oa_x nologin; grant delete on public.prompter_master_campaigns to oa_x; grant oa_x to authenticated" "masih efektif" "A:prompter_master_campaigns:authenticated" BERHENTI
gtest "REFERENCES tingkat kolom" "grant references (id) on public.prompter_master_campaigns to authenticated" "REFERENCES tingkat kolom" K4 BERHENTI
D=oa_own; clone $D oa_tpl
q $D "create role oa_owner nologin; create role oa_runner nologin; alter table public.prompter_marketing_metrics owner to oa_owner" >/dev/null 2>&1; S0=$(q $D "$STATE")
PS -v ON_ERROR_STOP=1 -d $D -c "set role oa_runner" -f "$APPLY" >/dev/null 2>"$W/own.err" && bad "non-pemilik: APPLY seharusnya menolak" || { grep -q "tidak berhak sebagai pemilik" "$W/own.err" && pass "dijalankan role non-pemilik (bukan superuser): APPLY menolak sebelum REVOKE (REVOKE non-pemilik hanya WARNING)" || bad "non-pemilik: $(head -2 "$W/own.err")"; }
eq "non-pemilik: tanpa perubahan" "$(q $D "$STATE")" "$S0"
q $D "alter table public.prompter_marketing_metrics owner to postgres" >/dev/null; P -d postgres -c "drop database $D" >/dev/null
q postgres "drop role if exists oa_x" >/dev/null 2>&1
# lock_timeout: sesi lain menahan baris pg_class tabel (GRANT belum commit) -> APPLY gagal <= ~3 detik, tanpa perubahan
D=oa_lock; clone $D oa_tpl; S0=$(q $D "$STATE")
( PS -d $D -c "begin" -c "grant select on public.prompter_master_campaigns to service_role" -c "select pg_sleep(8)" -c "commit" >/dev/null 2>&1 ) &
sleep 1; t0=$(date +%s.%N); P -d $D -f "$APPLY" >/dev/null 2>"$W/lock.err"; rc=$?; t1=$(date +%s.%N); wait
el=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}')
[ $rc != 0 ] && grep -q "55P03\|lock timeout\|canceling statement due to lock timeout" "$W/lock.err" && pass "APPLY gagal karena lock_timeout setelah ${el}s (sesi lain memegang baris katalog tabel)" || bad "lock: rc=$rc ${el}s $(head -2 "$W/lock.err")"
eq "lock_timeout: tanpa perubahan" "$(q $D "$STATE")" "$S0"
LK=$(PA -d $D -c "begin" -c "revoke delete on public.prompter_master_campaigns from anon" -c "select count(*) from pg_locks where pid=pg_backend_pid() and locktype='relation' and relation='public.prompter_master_campaigns'::regclass" -c "rollback" 2>&1 | grep -E '^[0-9]+$' | head -1)
eq "REVOKE tidak mengambil kunci relasi pada tabel (hanya baris katalog pg_class)" "$LK" 0

# ---------------- S5 simulasi SQL Editor (seluruh berkas = SATU query, simple protocol) ----------------
SEC="S5-sqleditor"
D=oa_ed; clone $D oa_tpl; S0=$(q $D "$STATE")
PA -F'|' -d $D -c "$(cat "$DRY")" > "$W/ed_dry.txt" 2>&1; eq "DRYRUN sebagai satu query: hasil terakhir 6 baris SEMULA" "$(grep -c '|SEMULA$' "$W/ed_dry.txt")" 6
eq "DRYRUN satu query: tanpa perubahan" "$(q $D "$STATE")" "$S0"
PA -F'|' -d $D -c "$(cat "$APPLY")" > "$W/ed_apply.txt" 2>&1; eq "APPLY sebagai satu query: 6 baris TERCABUT" "$(grep -c '|TERCABUT$' "$W/ed_apply.txt")" 6
q $D "alter table public.prompter_conversions rename to prompter_conversions_x" >/dev/null; S1=$(q $D "$STATE")
PA -d $D -c "$(cat "$(rbfile DEFAULT-SUPABASE "")")" >/dev/null 2>&1; eq "ROLLBACK satu query dengan tabel hilang: ditolak, tanpa perubahan" "$(q $D "$STATE")" "$S1"
q $D "alter table public.prompter_conversions_x rename to prompter_conversions" >/dev/null
# psql tanpa ON_ERROR_STOP: error di guard -> sisa transaksi batal, tidak ada perubahan
D=oa_ed2; clone $D oa_tpl; q $D "alter table public.prompter_attributions disable row level security" >/dev/null; S4=$(q $D "$STATE")
psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q -d $D -f "$APPLY" >/dev/null 2>&1
eq "APPLY via psql TANPA ON_ERROR_STOP dengan guard gagal: tanpa perubahan (begin/commit eksplisit)" "$(q $D "$STATE")" "$S4"
P -d $D -f "$APPLY" >/dev/null 2>&1; S5=$(q $D "$STATE")
psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q -d $D -f "$RB" >/dev/null 2>&1
eq "ROLLBACK via psql TANPA ON_ERROR_STOP dengan placeholder kosong: tanpa perubahan" "$(q $D "$STATE")" "$S5"

# ---------------- S6 penghapusan balik approval PENDING (features/campaigns/actions.ts submitForApprovalAction) ----------------
SEC="S6-approval-rollback"
approval_case() { # <db> <label> <actor>
  local D=$1 L=$2 A=$3
  q $D "insert into public.prompter_master_campaigns (tenant_id, name, objective, status) values ('$TA','Aktif1','INCREASE_SALES','AWAITING_APPROVAL'), ('$TA','Aktif2','INCREASE_SALES','AWAITING_APPROVAL')" >/dev/null
  local ins; ins=$(as $D authenticated $A "with i as (insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, requested_by, context) values ('$TA','CAMPAIGN_LAUNCH','prompter_master_campaigns','$MA','$A','{}') returning 1) select count(*) from i")
  eq "$L: INSERT approval PENDING lewat klien sesi = 1" "$ins" 1
  eq "$L: rpc fn_reserve_active_campaign_slot gagal (paket FREE, 2 campaign aktif)" "$(as $D authenticated $A "select allowed::text || ':' || coalesce(reason,'') from public.fn_reserve_active_campaign_slot('$MA')")" "false:CAMPAIGN_LIMIT_REACHED"
  DEL=$(as $D authenticated $A "with d as (delete from public.prompter_approvals where tenant_id='$TA' and resource_type='prompter_master_campaigns' and resource_id='$MA' and status='PENDING' returning 1) select count(*) from d")
}
for phase in sebelum sesudah; do
  D=oa_ap_$phase; clone $D oa_tpl; [ $phase = sesudah ] && P -d $D -f "$APPLY" >/dev/null 2>&1
  for who in MKA OA; do
    A=${!who}; q $D "delete from public.prompter_approvals; delete from public.prompter_master_campaigns where name like 'Aktif%'" >/dev/null
    approval_case $D "tanpa Guard v2, Opsi A $phase, $who" $A; r=$DEL
    eq "tanpa Guard v2 (production 1 Des), Opsi A $phase, $who: DELETE approval PENDING lewat sesi = 0 baris (tidak ada policy DELETE)" "$r" 0
    eq "... approval PENDING yatim tertinggal = 1 (campaign tetap DRAFT: $(q $D "select status from public.prompter_master_campaigns where id='$MA'"))" "$(cnt $D "public.prompter_approvals where resource_id='$MA' and status='PENDING'")" 1
  done
  eq "tanpa Guard v2: policy DELETE pada prompter_approvals = 0" "$(q $D "select count(*) from pg_policies where tablename='prompter_approvals' and cmd in ('DELETE','ALL')")" 0
done
# tanpa unique index: pengajuan ulang membuat PENDING kedua
D=oa_ap_sesudah; r=$(as $D authenticated $MKA "with i as (insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, requested_by, context) values ('$TA','CAMPAIGN_LAUNCH','prompter_master_campaigns','$MA','$MKA','{}') returning 1) select count(*) from i")
eq "tanpa Guard v2: pengajuan ulang menambah PENDING kedua (tidak ada unique index)" "$(cnt $D "public.prompter_approvals where resource_id='$MA' and status='PENDING'")" 2
# dengan Guard v2 (migrasi asli diterapkan pada klon)
for phase in sebelum sesudah; do
  D=oa_gv2_$phase; clone $D oa_tpl; P -d $D -f "$GUARD" >/dev/null 2>"$W/gv2.err" || { bad "Guard v2 gagal diterapkan: $(head -2 "$W/gv2.err")"; continue; }
  [ $phase = sesudah ] && { P -d $D -f "$APPLY" >/dev/null 2>"$W/gv2a.err" && pass "Opsi A di atas Guard v2: APPLY lulus asersi (F2 approvals tidak berubah)" || bad "APPLY di Guard v2: $(cat "$W/gv2a.err")"; }
  q $D "delete from public.prompter_master_campaigns where name like 'Aktif%'" >/dev/null
  approval_case $D "Guard v2, Opsi A $phase, MKA" $MKA; r=$DEL
  eq "Guard v2, Opsi A $phase, pengaju Marketing: DELETE approval PENDING sendiri = 1 baris" "$r" 1
  eq "... approval PENDING tersisa = 0" "$(cnt $D "public.prompter_approvals where resource_id='$MA' and status='PENDING'")" 0
  q $D "delete from public.prompter_master_campaigns where name like 'Aktif%'" >/dev/null
  as $D authenticated $MKA "insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, requested_by, context) values ('$TA','CAMPAIGN_LAUNCH','prompter_master_campaigns','$MA','$MKA','{}')" >/dev/null
  eq "Guard v2, Opsi A $phase: Owner menghapus PENDING milik Marketing = 0 baris (policy: requested_by = auth.uid())" "$(as $D authenticated $OA "with d as (delete from public.prompter_approvals where resource_id='$MA' and status='PENDING' returning 1) select count(*) from d")" 0
done

# ---------------- S7 percobaan rumus fingerprint lama (sesi 30 Nov) ----------------
SEC="S7-fp-lama"
D=oa_fp; clone $D oa_tpl
FPQ() { q $D "with t as (select relname::text r, coalesce(relacl::text,'NULL') a from pg_class where relnamespace='public'::regnamespace and relname in ('prompter_attributions','prompter_channel_campaigns','prompter_conversions','prompter_marketing_metrics','prompter_master_campaigns','prompter_optimization_recommendations'))
  select md5(string_agg(r||':'||a,'|' order by r))||' '||md5(string_agg(r||':'||a,',' order by r))||' '||md5(string_agg(a,'' order by r))||' '||md5(string_agg(r||'='||a,E'\n' order by r))||' '||md5(string_agg(r||' '||a,E'\n' order by r)) from t"; }
C0=$(FPQ); P -d $D -f "$APPLY" >/dev/null 2>&1; C1=$(FPQ)
note "kandidat rumus (5) ACL awal: $C0"
note "kandidat rumus (5) ACL akhir: $C1"
echo "$C0 $C1" | grep -q "f8af58352f9a3c279b164603f9f5a505\|77bd2a204966cd23184aa4359c2a786e" && note "ADA yang cocok dengan angka lama" || pass "tidak ada kandidat yang cocok dengan ACL awal f8af5835.../akhir 77bd2a20... (diharapkan: ACL sandbox bukan ACL production; tidak ada klaim kesamaan)"

for d in $(PA -d postgres -c "select datname from pg_database where datname like 'oa\_%'"); do P -d postgres -c "drop database if exists $d" >/dev/null; done
q postgres "drop role if exists oa_owner" >/dev/null 2>&1; q postgres "drop role if exists oa_runner" >/dev/null 2>&1
echo "================ RINGKASAN ================"
tp=0; tf=0
for s in "${ORDER[@]}"; do echo "$s: ${SP[$s]:-0} PASS, ${SF[$s]:-0} FAIL"; tp=$((tp + ${SP[$s]:-0})); tf=$((tf + ${SF[$s]:-0})); done
echo "TOTAL: $tp PASS, $tf FAIL"
[ "$fail" = 0 ] && echo "ALL PASSED" || echo "SOME FAILED"
exit $fail
