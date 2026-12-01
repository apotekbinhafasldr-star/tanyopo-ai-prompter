#!/usr/bin/env bash
# LOCAL-ONLY. Uji terarah: approval PENDING yatim pada campaign TANPA channel (production 1 Des: tanpa Guard v2, setelah Opsi A).
# Mereplikasi kueri DB aplikasi sebagai klien sesi (RLS nyata): keputusan approval (features/approvals/actions.ts, update ... status='PENDING'),
# transisi master (services/channel-campaigns.ts transitionMasterCampaign, update ... eq status from), gerbang launch
# (features/campaigns/launch-actions.ts:421 status SCHEDULED; lib/campaigns/meta-launch-preflight.ts:47 approval TERBARU harus APPROVED).
# Logika TypeScript TIDAK dijalankan (kelas: SANDBOX untuk penjaga DB + CODE untuk logika TS).
set -uo pipefail
HOST="${PGHOST:-/tmp}"; PORT="${PGPORT:-5544}"; USER_="${PGUSER:-postgres}"
case "$HOST" in /*|localhost|127.0.0.1|::1) ;; *) echo "REFUSED: non-local PGHOST" >&2; exit 2;; esac
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/../../.." && pwd)"
PS() { psql -h "$HOST" -p "$PORT" -U "$USER_" -X -q "$@"; }; P() { PS -v ON_ERROR_STOP=1 "$@"; }; PA() { PS -At "$@"; }
W="$(mktemp -d)"; fail=0; n=0
eq() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (dapat '$2', harap '$3')"; fail=1; fi; }
TA=a0000000-0000-4000-8000-00000000000a; OA=11111111-1111-4111-8111-111111111111; MKA=22222222-2222-4222-8222-222222222222
M0=c0000000-0000-4000-8000-0000000000c0
as() { local out; out=$(PS -At -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -d "$1" -c "set role $2" -c "set request.jwt.claims = '{\"sub\":\"$3\",\"role\":\"$2\"}'" -c "$4" 2>&1)
  if echo "$out" | grep -q '^ERROR:'; then echo "ERR:$(echo "$out" | sed -n 's/^ERROR:  \([0-9A-Z]\{5\}\):.*/\1/p' | head -1)"; else echo "$out" | tail -1; fi; }
q() { PA -d "$1" -c "$2" 2>&1; }
echo "SANDBOX: $(PA -d postgres -c 'select version()')"
D=oa_nochan
P -d postgres -c "drop database if exists $D" -c "create database $D" >/dev/null
P -d $D -f "$here/stub.sql" >/dev/null || exit 1
for f in "$root"/supabase/migrations/2026*.sql; do b=$(basename "$f"); case "$b" in 20261018160000_*|20261128220000_*) continue;; esac
  sed '/^create extension if not exists pg_cron;/d' "$f" | P -d $D >/dev/null 2>"$W/e" || { echo "gagal $b: $(head -2 $W/e)"; exit 1; }; done
P -d $D -f "$here/seed.sql" >/dev/null && P -d $D -f "$root/supabase/tools/opsi-a/APPLY.sql" >/dev/null 2>&1
eq "Opsi A diterapkan, tanpa Guard v2 (trigger approvals = 0)" "$(q $D "select count(*) from pg_trigger where not tgisinternal and tgrelid='public.prompter_approvals'::regclass")" 0
q $D "insert into public.prompter_master_campaigns (id, tenant_id, name, objective, channels, status, daily_budget, currency, ai_proposal) values ('$M0','$TA','Tanpa Channel','INCREASE_SALES','{}','DRAFT',100000,'IDR','{\"purchase_destination\":{\"type\":\"NONE\"}}')" >/dev/null
# yatim: Marketing mengajukan (INSERT PENDING), reservasi gagal (dipaksa dengan 2 campaign aktif), penghapusan balik 0 baris
q $D "insert into public.prompter_master_campaigns (tenant_id, name, objective, status) values ('$TA','Aktif1','INCREASE_SALES','AWAITING_APPROVAL'),('$TA','Aktif2','INCREASE_SALES','AWAITING_APPROVAL')" >/dev/null
eq "INSERT approval PENDING (Marketing) = 1" "$(as $D authenticated $MKA "with i as (insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, requested_by, context) values ('$TA','CAMPAIGN_LAUNCH','prompter_master_campaigns','$M0','$MKA','{}') returning 1) select count(*) from i")" 1
eq "reservasi slot gagal" "$(as $D authenticated $MKA "select allowed::text from public.fn_reserve_active_campaign_slot('$M0')")" false
eq "penghapusan balik lewat sesi = 0 baris (yatim tertinggal)" "$(as $D authenticated $MKA "with d as (delete from public.prompter_approvals where resource_id='$M0' and status='PENDING' returning 1) select count(*) from d")" 0
q $D "delete from public.prompter_master_campaigns where name like 'Aktif%'" >/dev/null
eq "campaign tanpa channel tetap DRAFT, channel rows = 0" "$(q $D "select status||':'||(select count(*) from public.prompter_channel_campaigns where master_campaign_id='$M0') from public.prompter_master_campaigns where id='$M0'")" "DRAFT:0"
# preflight checkChannelCampaignState(before, APPROVE): expected channels {} vs rows 0 -> konsisten (tidak memblokir)
eq "preflight channel (replika): tidak ada channel hilang/status buruk -> lolos" "$(as $D authenticated $OA "select (select count(*) from unnest((select channels from public.prompter_master_campaigns where id='$M0')) c where c not in (select channel from public.prompter_channel_campaigns where master_campaign_id='$M0'))")" 0
# A. Owner menyetujui yatim saat campaign DRAFT
eq "A1 Owner: update approval PENDING->APPROVED = 1 baris (RLS mengizinkan Owner)" "$(as $D authenticated $OA "with u as (update public.prompter_approvals set status='APPROVED', decided_by='$OA', decided_at=now() where resource_id='$M0' and status='PENDING' returning 1) select count(*) from u")" 1
eq "A2 transisi master APPROVE (eq status AWAITING_APPROVAL) = 0 baris -> conflict" "$(as $D authenticated $OA "with u as (update public.prompter_master_campaigns set status='SCHEDULED' where id='$M0' and tenant_id='$TA' and status='AWAITING_APPROVAL' returning 1) select count(*) from u")" 0
eq "A3 campaign tetap DRAFT (gerbang launch status SCHEDULED tertutup)" "$(q $D "select status from public.prompter_master_campaigns where id='$M0'")" DRAFT
eq "A4 approval APPROVED basi tidak bisa diputuskan ulang (eq status PENDING) = 0" "$(as $D authenticated $OA "with u as (update public.prompter_approvals set status='REJECTED' where resource_id='$M0' and status='PENDING' returning 1) select count(*) from u")" 0
eq "A5 Marketing tidak bisa memutuskan (RLS update hanya Owner) / tidak ada PENDING" "$(as $D authenticated $MKA "with u as (update public.prompter_approvals set status='APPROVED' where resource_id='$M0' returning 1) select count(*) from u")" 0
# B. Pengajuan ulang sah -> AWAITING_APPROVAL, approval TERBARU = PENDING baru
sleep 1
eq "B1 pengajuan ulang: INSERT PENDING baru = 1" "$(as $D authenticated $MKA "with i as (insert into public.prompter_approvals (tenant_id, approval_type, resource_type, resource_id, requested_by, context) values ('$TA','CAMPAIGN_LAUNCH','prompter_master_campaigns','$M0','$MKA','{}') returning 1) select count(*) from i")" 1
eq "B2 reservasi slot berhasil -> AWAITING_APPROVAL" "$(as $D authenticated $MKA "select allowed::text from public.fn_reserve_active_campaign_slot('$M0')")" true
eq "B3 gerbang META: approval terbaru = PENDING (launch DITOLAK walau ada APPROVED basi)" "$(as $D authenticated $OA "select status from public.prompter_approvals where tenant_id='$TA' and approval_type='CAMPAIGN_LAUNCH' and resource_type='prompter_master_campaigns' and resource_id='$M0' order by created_at desc limit 1")" PENDING
# C. Balapan terburuk: yatim PENDING lama diputuskan SETELAH pengajuan ulang (campaign AWAITING_APPROVAL)
q $D "update public.prompter_approvals set status='PENDING', decided_by=null, decided_at=null where resource_id='$M0' and created_at=(select min(created_at) from public.prompter_approvals where resource_id='$M0')" >/dev/null
eq "C1 dua PENDING untuk campaign yang sama (tanpa unique index)" "$(q $D "select count(*) from public.prompter_approvals where resource_id='$M0' and status='PENDING'")" 2
eq "C2 Owner menyetujui PENDING LAMA (yatim) = 1" "$(as $D authenticated $OA "with u as (update public.prompter_approvals set status='APPROVED', decided_by='$OA', decided_at=now() where resource_id='$M0' and status='PENDING' and created_at=(select min(created_at) from public.prompter_approvals where resource_id='$M0') returning 1) select count(*) from u")" 1
eq "C3 transisi master AWAITING_APPROVAL->SCHEDULED BERHASIL (1 baris) atas dasar approval lama" "$(as $D authenticated $OA "with u as (update public.prompter_master_campaigns set status='SCHEDULED' where id='$M0' and tenant_id='$TA' and status='AWAITING_APPROVAL' returning 1) select count(*) from u")" 1
eq "C4 gerbang META: approval terbaru tetap PENDING -> launch META DITOLAK" "$(as $D authenticated $OA "select status from public.prompter_approvals where resource_id='$M0' order by created_at desc limit 1")" PENDING
eq "C5 PENDING baru tidak bisa lagi menjalankan transisi (campaign bukan AWAITING_APPROVAL) = 0" "$(as $D authenticated $OA "with u as (update public.prompter_master_campaigns set status='SCHEDULED' where id='$M0' and status='AWAITING_APPROVAL' returning 1) select count(*) from u")" 0
# Monitoring harian pada keadaan akhir (C): harus mendeteksi M2=0? M4=1 (SCHEDULED dengan approval terbaru PENDING)
MON=$(PA -d $D -F'|' -f "$root/supabase/tools/monitoring/APPROVAL_YATIM_HARIAN.sql")
echo "$MON"
eq "MON M4 mendeteksi campaign SCHEDULED dengan approval terbaru PENDING" "$(echo "$MON" | awk -F'|' '$1=="M4"{print $3}')" 1
eq "MON M1 mendeteksi PENDING yatim (campaign bukan AWAITING_APPROVAL)" "$(echo "$MON" | awk -F'|' '$1=="M1"{print $3}')" 1
echo "TOTAL: $n uji, $([ $fail = 0 ] && echo 'semua PASS' || echo 'ADA FAIL')"
P -d postgres -c "drop database if exists $D" >/dev/null; rm -rf "$W"; exit $fail
