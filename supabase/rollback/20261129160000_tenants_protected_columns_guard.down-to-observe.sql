-- Rollback minimal untuk 20261129160000_tenants_protected_columns_guard.sql: kembali ke mode OBSERVE TANPA menghapus objek guard.
-- Idempoten (aman diulang). Tidak menyentuh data, ACL, policy, atau kolom. Tidak ada GRANT. Dipakai bila ENFORCE menolak klien yang sah:
-- penolakan berhenti seketika (hanya WARNING di log), perlindungan tetap terpasang untuk diamati. Hanya mengganti badan fungsi; badan IDENTIK
-- dengan migrasi OBSERVE (diuji statis). Berbeda dari migrasi, berkas ini sengaja boleh menurunkan ENFORCE.
begin;

set local lock_timeout = '3s';
set local statement_timeout = '30s';

do $$
begin
  if not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = 'fn_guard_tenants_protected_cols'
                   and p.prosrc like '%TENANT_PROTECTED_COLUMN%')
  then raise exception 'O0 guard tidak terpasang: tidak ada yang diturunkan (tidak ada perubahan)'; end if;
end $$;

create or replace function public.fn_guard_tenants_protected_cols()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_enforce constant boolean := false;   -- false = OBSERVE (hanya WARNING di log), true = ENFORCE
  v_cols text[] := '{}';
begin
  -- Pola sama dengan fn_block_client_subscription_update (produksi): hanya peran klien PostgREST yang dibatasi.
  -- service_role, postgres, dan fungsi SECURITY DEFINER milik postgres (current_user = postgres) tidak terganggu.
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;
  if new.id                      is distinct from old.id                      then v_cols := array_append(v_cols, 'id'); end if;
  if new.created_at              is distinct from old.created_at              then v_cols := array_append(v_cols, 'created_at'); end if;
  if new.paket                   is distinct from old.paket                   then v_cols := array_append(v_cols, 'paket'); end if;
  if new.status_langganan        is distinct from old.status_langganan        then v_cols := array_append(v_cols, 'status_langganan'); end if;
  if new.trial_berakhir_pada     is distinct from old.trial_berakhir_pada     then v_cols := array_append(v_cols, 'trial_berakhir_pada'); end if;
  if new.langganan_berakhir_pada is distinct from old.langganan_berakhir_pada then v_cols := array_append(v_cols, 'langganan_berakhir_pada'); end if;
  if new.telat_bayar_sejak       is distinct from old.telat_bayar_sejak       then v_cols := array_append(v_cols, 'telat_bayar_sejak'); end if;
  if new.saldo_dompet_referral   is distinct from old.saldo_dompet_referral   then v_cols := array_append(v_cols, 'saldo_dompet_referral'); end if;
  if new.kode_referral_platform  is distinct from old.kode_referral_platform  then v_cols := array_append(v_cols, 'kode_referral_platform'); end if;
  if new.direferensikan_oleh     is distinct from old.direferensikan_oleh     then v_cols := array_append(v_cols, 'direferensikan_oleh'); end if;
  if cardinality(v_cols) = 0 then
    return new;                                   -- tulis ulang nilai sama (no-op) atau kolom kelas 1/3 saja: lolos
  end if;
  if v_enforce then
    raise exception 'TENANT_PROTECTED_COLUMN'
      using errcode = '42501', detail = 'kolom: ' || array_to_string(v_cols, ','),
            hint = 'Kolom paket, langganan, dan referral hanya dapat diubah oleh server tepercaya.';
  end if;
  raise warning 'TENANTS_GUARD_OBSERVE role=% tenant=% cols=%', current_user, old.id, array_to_string(v_cols, ',');
  return new;
end $$;

revoke all on function public.fn_guard_tenants_protected_cols() from public, anon, authenticated;

do $$
begin
  if not exists (select 1 from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace
                   and prosrc like '%v_enforce constant boolean := false;%')
  then raise exception 'V2 mode OBSERVE tidak terpasang'; end if;
end $$;

commit;
