#!/usr/bin/env bash
# QA-1: menyiapkan basis data LOKAL sementara (Supabase lokal di runner CI): shim objek bersama, simulasi handle_new_user,
# lalu SEMUA migrasi repo berurutan. Menolak host non-lokal dan kredensial produksi (scripts/qa/local-stack-guard.mjs).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/../.." && pwd)"
# Struktural lokal-saja: target DB DITETAPKAN di sini (tidak mengikuti variabel luar) dan variabel libpq yang bisa menimpanya dihapus.
unset PGSERVICE PGSERVICEFILE PGHOSTADDR PGPASSFILE PGOPTIONS PGSSLMODE
node "$here/local-stack-guard.mjs"
export PGHOST=127.0.0.1 PGPORT=54322 PGUSER=postgres PGPASSWORD=postgres PGDATABASE=postgres
P() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }
echo "== shim objek bersama (tenants, user_profiles, fungsi tenant) -- disimulasikan, bukan salinan produksi"
P -f "$root/supabase/sandbox/doku/01_shim_shared_objects.sql" >/dev/null
echo "== simulasi handle_new_user"
P -f "$root/qa/supabase-local/sql/01_handle_new_user_simulation.sql" >/dev/null
n=0
for f in "$root"/supabase/migrations/*.sql; do
  # Guard tenants DBH2 (OBSERVE): prasyaratnya tepat 33 kolom public.tenants (bentuk produksi). Shim lokal hanya meniru sebagian kolom, jadi precheck G1/G2
  # menolak dengan benar; migrasi ini diuji di harness PG (supabase/tests/tenants-guard) dan tidak relevan untuk alur signup. Hanya yang ini dilewati.
  case "$(basename "$f")" in 20261129160000_tenants_protected_columns_guard.sql) echo "== lewati $(basename "$f") (prasyarat 33 kolom tenants produksi; diuji di harness tenants-guard)"; continue;; esac
  echo "== migrasi $(basename "$f")"
  P -f "$f" >/dev/null
  n=$((n+1))
done
echo "== $n migrasi diterapkan; memuat ulang skema PostgREST"
P -c "notify pgrst, 'reload schema'" >/dev/null
sleep 3
echo "APPLY_LOCAL_DB_OK migrations=$n"
