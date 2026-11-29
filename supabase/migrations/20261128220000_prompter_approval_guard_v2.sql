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
-- Pemanggil tanpa JWT pengguna (auth.uid() NULL) TIDAK lagi dikecualikan: role anon/authenticated tanpa subjek ditolak (approval_no_identity);
-- sesi server tepercaya (service_role, postgres, tanpa SET ROLE) tetap terikat invarian: INSERT dipaksa PENDING dan context CAMPAIGN_LAUNCH
-- dibangun ulang dan distempel DB (context.copy_snapshot.source='db'), UPDATE hanya boleh menutup (EXPIRED), DELETE hanya baris PENDING
-- (kecuali cascade penghapusan tenant). Hanya stempel DB yang dipercaya launch; baris lama tanpa stempel ditolak launch dan tidak bisa disetujui.
--
-- BUKTI GUARD TAK TERPALSUKAN: kolom prompter_approvals.guard_version (nullable, tanpa default, tanpa backfill) hanya ditulis trigger INSERT
-- (nilai 2), immutable di UPDATE, wajib untuk APPROVE. Stempel JSON context.copy_snapshot.source saja BUKAN bukti (klien dapat menulisnya sebelum
-- migrasi aktif). Launch hanya mempercayai guard_version = 2 dan menolak (fail-closed) bila kolom tidak terbaca (42703) atau NULL.
--
-- URUTAN DEPLOY FINAL: MIGRASI DULU, kode aplikasi SESUDAHNYA (menggantikan rancangan awal "kode dulu"). Alasan: dengan migrasi lebih dulu tidak
-- pernah terbentuk baris tanpa guard; aplikasi lama tetap bisa submit/approve/cancel/recovery (trigger membangun ulang context, kolom tambahan
-- tidak dibaca aplikasi lama) dan hanya launch baru oleh kode lama tertahan (fail-closed, mengharapkan snapshot v1) sampai kode baru dideploy.
-- Kode baru tanpa migrasi juga fail-closed (launch menolak: kolom tidak ada), tetapi submit pada jendela itu membuat PENDING tanpa guard yang
-- tidak dapat disetujui/diluncurkan sesudah migrasi (batalkan lalu ajukan ulang). Jika migrasi ditunda, launch tetap tertutup (gerbang S1
-- BUDGET_WRITE_ENABLED_PLATFORMS kosong + pemeriksaan guard_version). Rincian ada di body PR #207 dan bagian "Pembaruan FIX-207-DEPLOYMENT-FINAL".
--
-- Transaksi eksplisit: atomik; lock_timeout 3 detik, statement_timeout 10 detik. Idempoten. Rollback (default = penguncian tulis, bukan pembukaan hak):
-- supabase/rollback/20261128220000_prompter_approval_guard_v2.down.sql; pemulihan: terapkan ulang migrasi ini.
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
-- 1a. Bukti guard yang tidak dapat dipalsukan klien: kolom guard_version
-- ---------------------------------------------------------------------------
-- Stempel JSON (context.copy_snapshot.source) dapat ditulis klien SEBELUM migrasi aktif (belum ada trigger). Kolom ini tidak: sebelum migrasi
-- kolomnya tidak ada (INSERT/UPDATE klien yang menyebutnya ditolak PostgREST), sesudah migrasi trigger menimpa nilai klien dengan 2 saat INSERT
-- dan menolak perubahan saat UPDATE. Baris lama (termasuk lima approval APPROVED) dan baris yang dibuat pada jendela deploy tetap NULL
-- (tanpa backfill, tanpa default) sehingga launch menolak dan approve menolak. Launch hanya mempercayai guard_version = 2.
alter table public.prompter_approvals add column if not exists guard_version smallint;
comment on column public.prompter_approvals.guard_version is 'Diisi HANYA oleh trigger guard (2). NULL = baris dibuat tanpa guard; tidak boleh diluncurkan.';

-- ---------------------------------------------------------------------------
-- 1b. Snapshot tujuan: dibangun DB dari purchase_destination tersimpan (dipakai INSERT dan, untuk verifikasi ulang, saat APPROVE)
-- ---------------------------------------------------------------------------
-- Campaign dengan purchase_destination objek: snapshot dibangun dari nilai tersimpan, snapshot klien diabaikan.
-- Campaign lama (tanpa purchase_destination): snapshot klien hanya diterima sebagai legacy_url (link http/https tanpa spasi, maks 2000)
-- atau legacy_unresolved dan dibangun ulang tanpa kunci lain; selain itu approval_destination_invalid. Pencocokan URL legacy ke
-- produk/brand TIDAK dilakukan di DB (normalisasi URL aplikasi tidak identik); pengikatan tepat dilakukan aplikasi saat keputusan dan launch.
create or replace function public.prompter_approval_destination_snapshot(p_proposal jsonb, p_client jsonb) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  v_dest jsonb := p_proposal -> 'purchase_destination';
  v_kind text;
  v_link text;
begin
  if v_dest is null or jsonb_typeof(v_dest) = 'null' then
    v_kind := case when jsonb_typeof(p_client) = 'object' then p_client ->> 'kind' end;
    if v_kind = 'legacy_url' then
      v_link := case when jsonb_typeof(p_client -> 'link') = 'string' then p_client ->> 'link' end;
      if v_link is null or length(v_link) > 2000 or v_link !~ '^https?://[^[:space:]]+$' then
        raise exception 'approval_destination_invalid';
      end if;
      return jsonb_build_object('version', 1, 'kind', 'legacy_url', 'link', v_link);
    elsif v_kind = 'legacy_unresolved' then
      return jsonb_build_object('version', 1, 'kind', 'legacy_unresolved');
    end if;
    raise exception 'approval_destination_invalid';
  elsif jsonb_typeof(v_dest) <> 'object' then
    return jsonb_build_object('version', 1, 'kind', 'invalid');
  elsif v_dest ->> 'type' = 'NONE' then
    return jsonb_build_object('version', 1, 'kind', 'none');
  elsif v_dest ->> 'type' in ('WEBSITE', 'WHATSAPP') then
    return jsonb_build_object('version', 1, 'kind', 'destination', 'type', v_dest ->> 'type',
                              'value', coalesce(v_dest ->> 'value', ''), 'link', coalesce(v_dest ->> 'link', ''));
  end if;
  return jsonb_build_object('version', 1, 'kind', 'invalid');
end $$;

-- ---------------------------------------------------------------------------
-- 2. INSERT: klien hanya mengajukan
-- ---------------------------------------------------------------------------
-- Identitas: auth.uid() NOT NULL = pengguna (jalur dijaga penuh). auth.uid() NULL TIDAK PERNAH otomatis dipercaya: hanya sesi tepercaya server
-- (GUC role = service_role/postgres/supabase_admin atau tanpa SET ROLE) yang lolos sebagai "tepercaya"; role anon/authenticated tanpa subjek JWT
-- ditolak (approval_no_identity). Jalur tepercaya TETAP dikenai invarian: status dipaksa PENDING, context CAMPAIGN_LAUNCH dibangun ulang dan
-- distempel DB, hanya boleh menutup (EXPIRED) di UPDATE, tidak boleh menghapus baris yang sudah diputuskan.
create or replace function public.prompter_approvals_guard_insert() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(current_setting('role', true), '');
  v_tenant uuid;
  v_camp record;
  v_hash text;
begin
  if v_uid is null and v_role not in ('none', '', 'postgres', 'supabase_admin', 'service_role') then
    raise exception 'approval_no_identity' using errcode = '42501';
  end if;

  if v_uid is not null then
    v_tenant := public.fn_current_tenant_id();
    if v_tenant is null or public.fn_current_role() is null or public.fn_current_role() not in ('owner', 'marketing') then
      raise exception 'approval_role' using errcode = '42501';
    end if;
    if new.tenant_id is distinct from v_tenant then
      raise exception 'approval_tenant_mismatch' using errcode = '42501';
    end if;
    new.requested_by := v_uid;
  end if;

  new.status := 'PENDING';
  new.decided_by := null;
  new.decided_at := null;
  new.reason := null;
  new.created_at := now();
  new.guard_version := 2;   -- nilai klien (termasuk NULL atau 99) selalu ditimpa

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

    -- context dibangun ULANG seluruhnya: kunci apa pun dari klien (termasuk guard dan source) dibuang. Stempel source=db hanya ditulis di sini.
    new.context := jsonb_build_object(
      'daily_budget', v_camp.daily_budget,
      'total_budget', v_camp.total_budget,
      -- audit saja (launch membaca kebijakan hidup); hanya objek yang diterima
      'approval_threshold', case when jsonb_typeof(new.context -> 'approval_threshold') = 'object' then new.context -> 'approval_threshold' else '{}'::jsonb end,
      'destination_snapshot', public.prompter_approval_destination_snapshot(v_camp.ai_proposal, new.context -> 'destination_snapshot'),
      'copy_snapshot', jsonb_build_object('version', 2, 'algorithm', 'sha256-netstring', 'hash', v_hash, 'source', 'db'),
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
-- Semua perbandingan memakai IS DISTINCT FROM (NULL tidak pernah lolos sebagai "sama"). Sesi tepercaya hanya boleh menutup (EXPIRED).
create or replace function public.prompter_approvals_guard_update() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(current_setting('role', true), '');
  v_camp record;
  v_hash text;
begin
  if v_uid is null and v_role not in ('none', '', 'postgres', 'supabase_admin', 'service_role') then
    raise exception 'approval_no_identity' using errcode = '42501';
  end if;

  if (new.id, new.tenant_id, new.approval_type, new.resource_type, new.resource_id, new.requested_by, new.context, new.created_at, new.guard_version)
     is distinct from
     (old.id, old.tenant_id, old.approval_type, old.resource_type, old.resource_id, old.requested_by, old.context, old.created_at, old.guard_version) then
    raise exception 'approval_immutable_column';
  end if;

  if new.status is distinct from old.status then
    if v_uid is not null then
      if public.fn_current_role() is distinct from 'owner' then raise exception 'approval_owner_only' using errcode = '42501'; end if;
    elsif new.status is distinct from 'EXPIRED' then
      raise exception 'approval_trusted_close_only' using errcode = '42501';
    end if;
    if not ((old.status = 'PENDING' and new.status in ('APPROVED', 'REJECTED', 'EXPIRED'))
            or (old.status = 'APPROVED' and new.status = 'EXPIRED')) then
      raise exception 'approval_transition_invalid';
    end if;

    if new.status = 'APPROVED' and new.approval_type = 'CAMPAIGN_LAUNCH' then
      select c.status, c.ai_proposal, c.daily_budget, c.total_budget
        into v_camp
        from public.prompter_master_campaigns c
       where c.id = new.resource_id and c.tenant_id = new.tenant_id
         for share;
      v_hash := public.prompter_copy_fingerprint_v2(v_camp.ai_proposal);
      -- Fail-closed: baris tanpa stempel DB (dibuat sebelum migrasi), copy kini tidak lengkap, hash/budget/tujuan berbeda, atau campaign
      -- bukan AWAITING_APPROVAL: semuanya approval_campaign_changed.
      if not found
         or v_camp.status is distinct from 'AWAITING_APPROVAL'
         or v_hash is null
         or new.guard_version is distinct from 2
         or (new.context -> 'copy_snapshot' ->> 'version') is distinct from '2'
         or (new.context -> 'copy_snapshot' ->> 'source') is distinct from 'db'
         or (new.context -> 'copy_snapshot' ->> 'hash') is distinct from v_hash
         or (case when jsonb_typeof(new.context -> 'daily_budget') = 'number' then (new.context ->> 'daily_budget')::numeric end) is distinct from v_camp.daily_budget
         or (case when jsonb_typeof(new.context -> 'total_budget') = 'number' then (new.context ->> 'total_budget')::numeric end) is distinct from v_camp.total_budget
         or (new.context -> 'destination_snapshot') is distinct from public.prompter_approval_destination_snapshot(v_camp.ai_proposal, new.context -> 'destination_snapshot') then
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
-- 4. DELETE: hanya PENDING milik pengaju sendiri (rollback submit); penghapusan tenant (cascade) tetap berjalan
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
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(current_setting('role', true), '');
begin
  -- Penghapusan tenant (ON DELETE CASCADE): tenant induk sudah tidak ada, jadi baris ikut hilang (tenants hanya DIBACA).
  if not exists (select 1 from public.tenants t where t.id = old.tenant_id) then return old; end if;
  if v_uid is null and v_role not in ('none', '', 'postgres', 'supabase_admin', 'service_role') then
    raise exception 'approval_no_identity' using errcode = '42501';
  end if;
  if old.status is distinct from 'PENDING' then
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
revoke all on function public.prompter_approval_destination_snapshot(jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.prompter_approvals_guard_insert() from public, anon, authenticated;
revoke all on function public.prompter_approvals_guard_update() from public, anon, authenticated;
revoke all on function public.prompter_approvals_guard_delete() from public, anon, authenticated;

revoke truncate, trigger, references on table public.prompter_approvals from public, anon, authenticated;
revoke insert, update, delete on table public.prompter_approvals from anon;
-- Pemulihan sesudah rollback default (yang mengunci tulis authenticated): menerapkan ulang migrasi ini memasang kembali trigger LALU membuka tulis
-- authenticated (RLS dan trigger tetap berlaku). Pada keadaan normal ini tidak mengubah apa pun (authenticated sudah memegang hak ini).
grant select, insert, update, delete on table public.prompter_approvals to authenticated;

commit;
