-- Approval Guard v2 (LINOE). BELUM DITERAPKAN ke database mana pun: penerapan butuh persetujuan Founder terpisah
-- (APPROVE APPROVAL-GUARD-PROD-APPLY). Migrasi ini TIDAK dijalankan oleh PR yang memuatnya.
--
-- Masalah (terkonfirmasi di produksi lewat preflight baca-saja, kebijakan produksi = migrasi repo): pada public.prompter_approvals,
-- role marketing dapat INSERT status APPROVED dengan decided_by dan context bebas; owner dapat UPDATE kolom apa pun; tidak ada
-- pagar basis data. Rollback submit (DELETE PENDING) tidak pernah berhasil karena tidak ada kebijakan DELETE; anon dan authenticated
-- memegang semua hak tabel termasuk TRUNCATE.
--
-- Isi (hanya objek LINOE; semua bernama eksplisit):
--   1. Fungsi prompter_copy_fingerprint_v2(jsonb): hash snapshot copy v2 (netstring panjang-byte UTF-8 + sha256 bawaan PostgreSQL,
--      TANPA pgcrypto). Sama persis dengan copyFingerprintV2 di lib/campaigns/copy-guard.ts (5 vektor emas diuji di kedua sisi).
--   2. Trigger BEFORE INSERT: klien hanya boleh MENGAJUKAN. status dipaksa PENDING; decided_by/decided_at/reason dikosongkan;
--      requested_by = auth.uid(); tenant harus tenant pemanggil; created_at = now(). Untuk CAMPAIGN_LAUNCH: campaign harus ada di tenant
--      yang sama dan berstatus DRAFT/AWAITING_APPROVAL; context dibangun ULANG dari baris campaign (budget, snapshot tujuan, hash copy v2).
--   3. Trigger BEFORE UPDATE: hanya status dan reason yang boleh berubah; transisi PENDING -> APPROVED/REJECTED/EXPIRED dan APPROVED -> EXPIRED
--      saja, status oleh Owner; decided_by diisi DB (auth.uid()); APPROVED CAMPAIGN_LAUNCH hanya untuk copy yang sama dengan yang diajukan
--      dan campaign yang masih AWAITING_APPROVAL.
--   4. Trigger BEFORE DELETE + kebijakan DELETE: hanya baris PENDING milik pengaju sendiri (rollback submit); yang sudah diputuskan tidak dihapus.
--   5. Indeks unik parsial: satu approval CAMPAIGN_LAUNCH aktif (PENDING/APPROVED) per campaign.
--   6. REVOKE TRUNCATE, TRIGGER, REFERENCES dari anon dan authenticated (dan INSERT/UPDATE/DELETE dari anon) pada prompter_approvals.
--
-- Baris lama TIDAK diubah: migrasi ini tidak menjalankan UPDATE/DELETE apa pun pada data. Trigger hanya berlaku pada pernyataan baru dan
-- tidak memblokir pembacaan maupun penutupan baris lama (APPROVED -> EXPIRED tetap boleh). Lima approval lama tanpa copy_snapshot v2 tetap
-- ada dan ditolak di launch (fail-closed, kode aplikasi); Owner dapat mengubahnya ke EXPIRED lewat jalur yang sudah ada.
--
-- TIDAK menyentuh: fn_current_role/fn_current_tenant_id (milik bersama dengan UMKMpro; hanya DIPANGGIL), tabel/fungsi/kebijakan PUBLOE,
-- MITAPENG, UMKMpro, tenants, user_profiles, auth.*. prompter_master_campaigns, prompter_products, prompter_brand_profiles hanya DIBACA oleh
-- trigger. Kebijakan SELECT/INSERT/UPDATE lama pada prompter_approvals tidak diubah.
--
-- Pemanggil tanpa JWT pengguna (auth.uid() NULL: service_role, postgres) dikecualikan dari trigger (jalur tepercaya server). anon tidak
-- punya hak tulis lagi dan RLS menolaknya.
--
-- URUTAN DEPLOY (lihat PR): kode aplikasi DULU, migrasi SESUDAHNYA. Kode baru menulis dan menerima HANYA snapshot v2 dan berfungsi dengan
-- atau tanpa migrasi ini. Migrasi ini menimpa context pengajuan dengan nilai yang sama (hash v2 identik), jadi aplikasi lama maupun baru
-- tidak terblokir pada INSERT; aplikasi lama (menerima hanya v1) akan menolak launch approval ber-v2 (fail-closed), karena itu kode lebih dulu.
--
-- Transaksi eksplisit: atomik; lock_timeout 3 detik, statement_timeout 10 detik. Idempoten. Rollback:
-- supabase/rollback/20261128220000_prompter_approval_guard_v2.down.sql.
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

-- ---------------------------------------------------------------------------
-- 1. Hash snapshot copy v2 (serialisasi kanonik tak ambigu)
-- ---------------------------------------------------------------------------
-- Untuk (headline, primary_text, cta) berurutan: <jumlah byte UTF-8>:<teks> disambung langsung, lalu sha256 heksa huruf kecil.
-- Ketiganya harus string JSON dan tidak kosong setelah btrim (btrim hanya membuang spasi U+0020; TS memakai aturan yang sama);
-- selain itu NULL. Tanpa normalisasi Unicode: byte apa adanya.
create or replace function public.prompter_copy_fingerprint_v2(p jsonb) returns text
language sql immutable parallel safe set search_path = pg_catalog, pg_temp as $$
  select case
    when jsonb_typeof(p -> 'headline') = 'string' and jsonb_typeof(p -> 'primary_text') = 'string' and jsonb_typeof(p -> 'cta') = 'string'
         and btrim(p ->> 'headline') <> '' and btrim(p ->> 'primary_text') <> '' and btrim(p ->> 'cta') <> ''
    then encode(sha256(convert_to(
           octet_length(convert_to(p ->> 'headline', 'UTF8'))::text || ':' || (p ->> 'headline') ||
           octet_length(convert_to(p ->> 'primary_text', 'UTF8'))::text || ':' || (p ->> 'primary_text') ||
           octet_length(convert_to(p ->> 'cta', 'UTF8'))::text || ':' || (p ->> 'cta'), 'UTF8')), 'hex')
  end
$$;

-- ---------------------------------------------------------------------------
-- 2. INSERT: klien hanya mengajukan
-- ---------------------------------------------------------------------------
create or replace function public.prompter_approvals_guard_insert() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_tenant uuid;
  v_camp record;
  v_dest jsonb;
  v_snap jsonb;
  v_kind text;
  v_link text;
  v_hash text;
begin
  if v_uid is null then return new; end if;   -- jalur tepercaya server (service_role/postgres)

  v_tenant := public.fn_current_tenant_id();
  if v_tenant is null or public.fn_current_role() is null or public.fn_current_role() not in ('owner', 'marketing') then
    raise exception 'approval_role' using errcode = '42501';
  end if;
  if new.tenant_id is distinct from v_tenant then
    raise exception 'approval_tenant_mismatch' using errcode = '42501';
  end if;

  new.requested_by := v_uid;
  new.status := 'PENDING';
  new.decided_by := null;
  new.decided_at := null;
  new.reason := null;
  new.created_at := now();

  if new.approval_type = 'CAMPAIGN_LAUNCH' then
    if new.resource_type is distinct from 'prompter_master_campaigns' then
      raise exception 'approval_resource_invalid';
    end if;

    -- Kunci bersama pada baris campaign: ai_proposal tidak berubah antara pemeriksaan ini dan commit.
    select c.status, c.ai_proposal, c.daily_budget, c.total_budget
      into v_camp
      from public.prompter_master_campaigns c
     where c.id = new.resource_id and c.tenant_id = new.tenant_id
       for share;
    if not found then raise exception 'approval_campaign_not_found'; end if;
    if v_camp.status not in ('DRAFT', 'AWAITING_APPROVAL') then raise exception 'approval_campaign_status'; end if;

    v_hash := public.prompter_copy_fingerprint_v2(v_camp.ai_proposal);
    if v_hash is null then raise exception 'approval_copy_incomplete'; end if;

    -- Tujuan: bila campaign punya purchase_destination tersimpan, DB mengikat snapshot ke nilai tersimpan itu.
    -- Validasi URL/host penuh tetap di aplikasi (dilakukan lagi saat keputusan dan launch).
    v_dest := v_camp.ai_proposal -> 'purchase_destination';
    if v_dest is null or jsonb_typeof(v_dest) = 'null' then
      -- Campaign lama tanpa tujuan tersimpan: snapshot dari klien hanya diterima dalam dua bentuk dan dibangun ulang tanpa kunci lain.
      v_snap := new.context -> 'destination_snapshot';
      v_kind := case when jsonb_typeof(v_snap) = 'object' then v_snap ->> 'kind' end;
      if v_kind = 'legacy_url' then
        v_link := case when jsonb_typeof(v_snap -> 'link') = 'string' then v_snap ->> 'link' end;
        if v_link is null or length(v_link) > 2000 or v_link !~ '^https?://[^[:space:]]+$' then
          raise exception 'approval_destination_invalid';
        end if;
        v_snap := jsonb_build_object('version', 1, 'kind', 'legacy_url', 'link', v_link);
      elsif v_kind = 'legacy_unresolved' then
        v_snap := jsonb_build_object('version', 1, 'kind', 'legacy_unresolved');
      else
        raise exception 'approval_destination_invalid';
      end if;
    elsif jsonb_typeof(v_dest) <> 'object' then
      v_snap := jsonb_build_object('version', 1, 'kind', 'invalid');
    elsif v_dest ->> 'type' = 'NONE' then
      v_snap := jsonb_build_object('version', 1, 'kind', 'none');
    elsif v_dest ->> 'type' in ('WEBSITE', 'WHATSAPP') then
      v_snap := jsonb_build_object('version', 1, 'kind', 'destination', 'type', v_dest ->> 'type',
                                   'value', coalesce(v_dest ->> 'value', ''), 'link', coalesce(v_dest ->> 'link', ''));
    else
      v_snap := jsonb_build_object('version', 1, 'kind', 'invalid');
    end if;

    new.context := jsonb_build_object(
      'daily_budget', v_camp.daily_budget,
      'total_budget', v_camp.total_budget,
      -- audit saja (launch membaca kebijakan hidup); hanya objek yang diterima
      'approval_threshold', case when jsonb_typeof(new.context -> 'approval_threshold') = 'object' then new.context -> 'approval_threshold' else '{}'::jsonb end,
      'destination_snapshot', v_snap,
      'copy_snapshot', jsonb_build_object('version', 2, 'algorithm', 'sha256-netstring', 'hash', v_hash),
      'guard', jsonb_build_object('version', 2, 'source', 'db')
    );
  end if;   -- tipe lain: tetap dipaksa PENDING; context lolos apa adanya (AUTOPILOT_ACTION ditunda, butuh keputusan terpisah)
  return new;
end $$;

drop trigger if exists prompter_approvals_guard_insert_trg on public.prompter_approvals;
create trigger prompter_approvals_guard_insert_trg
  before insert on public.prompter_approvals
  for each row execute function public.prompter_approvals_guard_insert();

-- ---------------------------------------------------------------------------
-- 3. UPDATE: hanya status dan reason; transisi dibatasi; approver diisi DB
-- ---------------------------------------------------------------------------
create or replace function public.prompter_approvals_guard_update() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_camp record;
begin
  if v_uid is null then return new; end if;   -- jalur tepercaya server

  if (new.id, new.tenant_id, new.approval_type, new.resource_type, new.resource_id, new.requested_by, new.context, new.created_at)
     is distinct from
     (old.id, old.tenant_id, old.approval_type, old.resource_type, old.resource_id, old.requested_by, old.context, old.created_at) then
    raise exception 'approval_immutable_column';
  end if;

  if new.status is distinct from old.status then
    if public.fn_current_role() is distinct from 'owner' then raise exception 'approval_owner_only' using errcode = '42501'; end if;
    if not ((old.status = 'PENDING' and new.status in ('APPROVED', 'REJECTED', 'EXPIRED'))
            or (old.status = 'APPROVED' and new.status = 'EXPIRED')) then
      raise exception 'approval_transition_invalid';
    end if;

    if new.status = 'APPROVED' and new.approval_type = 'CAMPAIGN_LAUNCH' then
      select c.status, c.ai_proposal
        into v_camp
        from public.prompter_master_campaigns c
       where c.id = new.resource_id and c.tenant_id = new.tenant_id
         for share;
      if not found
         or v_camp.status <> 'AWAITING_APPROVAL'
         or (new.context -> 'copy_snapshot' ->> 'version') is distinct from '2'
         or (new.context -> 'copy_snapshot' ->> 'hash') is distinct from public.prompter_copy_fingerprint_v2(v_camp.ai_proposal) then
        raise exception 'approval_campaign_changed';
      end if;
    end if;

    if new.status in ('APPROVED', 'REJECTED') then
      new.decided_by := v_uid;
      new.decided_at := now();
    else
      new.decided_by := old.decided_by;
      new.decided_at := old.decided_at;
    end if;
  else
    -- reason boleh berubah; approver dan waktu keputusan tidak
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
  end if;
  return new;
end $$;

drop trigger if exists prompter_approvals_guard_update_trg on public.prompter_approvals;
create trigger prompter_approvals_guard_update_trg
  before update on public.prompter_approvals
  for each row execute function public.prompter_approvals_guard_update();

-- ---------------------------------------------------------------------------
-- 4. DELETE: hanya PENDING milik pengaju sendiri (rollback submit)
-- ---------------------------------------------------------------------------
drop policy if exists "Pengaju mencabut approval PENDING sendiri" on public.prompter_approvals;
create policy "Pengaju mencabut approval PENDING sendiri"
  on public.prompter_approvals for delete
  using (
    tenant_id = public.fn_current_tenant_id()
    and status = 'PENDING'
    and requested_by = auth.uid()
    and public.fn_current_role() in ('owner', 'marketing')
  );

create or replace function public.prompter_approvals_guard_delete() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is not null and old.status <> 'PENDING' then
    raise exception 'approval_delete_forbidden' using errcode = '42501';
  end if;
  return old;
end $$;

drop trigger if exists prompter_approvals_guard_delete_trg on public.prompter_approvals;
create trigger prompter_approvals_guard_delete_trg
  before delete on public.prompter_approvals
  for each row execute function public.prompter_approvals_guard_delete();

-- ---------------------------------------------------------------------------
-- 5. Satu approval CAMPAIGN_LAUNCH aktif per campaign (tipe lain boleh punya beberapa PENDING per resource)
-- ---------------------------------------------------------------------------
create unique index if not exists prompter_approvals_one_active_launch
  on public.prompter_approvals (tenant_id, resource_id)
  where approval_type = 'CAMPAIGN_LAUNCH' and status in ('PENDING', 'APPROVED');

-- ---------------------------------------------------------------------------
-- 6. Hak: fungsi hanya dipanggil trigger; TRUNCATE/TRIGGER/REFERENCES dicabut
-- ---------------------------------------------------------------------------
revoke all on function public.prompter_copy_fingerprint_v2(jsonb) from public, anon, authenticated;
revoke all on function public.prompter_approvals_guard_insert() from public, anon, authenticated;
revoke all on function public.prompter_approvals_guard_update() from public, anon, authenticated;
revoke all on function public.prompter_approvals_guard_delete() from public, anon, authenticated;

revoke truncate, trigger, references on table public.prompter_approvals from public, anon, authenticated;
revoke insert, update, delete on table public.prompter_approvals from anon;

commit;
