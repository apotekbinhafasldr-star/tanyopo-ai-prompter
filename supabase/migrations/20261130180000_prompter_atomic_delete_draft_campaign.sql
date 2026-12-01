-- PAKET B (DRAF; PR #212): hapus draft kampanye ATOMIK, hanya lewat server (service_role). BELUM DITERAPKAN ke database mana pun.
-- Satu fungsi SECURITY DEFINER. Tidak membuka DELETE untuk anon/authenticated (Opsi A tetap berlaku). Tidak ada GRANT tabel, role, owner,
-- trigger atau kebijakan baru.
--
-- KEPERCAYAAN PEMANGGIL (wajib dibaca):
--   * EXECUTE hanya untuk service_role (dicabut dari public, anon, authenticated). Pemanggil satu-satunya adalah kode server
--     (lib/campaigns/delete-draft-server.ts) SESUDAH memeriksa sesi + peran Owner + tenant.
--   * p_tenant_id dan p_actor_user_id DISUPLAI SERVER dari sesi pengguna yang sudah diverifikasi, BUKAN dibaca dari JWT di dalam fungsi
--     (panggilan service_role tidak membawa subjek pengguna; auth.uid() di sini NULL). Fungsi hanya memeriksa ulang bahwa p_actor_user_id
--     adalah Owner tenant itu di user_profiles. Server WAJIB jujur: server yang memalsukan p_actor_user_id dapat menghapus atas nama Owner
--     lain di tenant itu. Itulah sebabnya fungsi ini tidak boleh pernah di-GRANT ke anon/authenticated.
--
-- Urutan kunci (bebas siklus terhadap penulis yang diketahui, lihat PR):
--   1. pg_advisory_xact_lock(hashtext('prompter_active_campaigns:' || tenant)) - sama dengan fn_reserve_active_campaign_slot (submit).
--   2. LOCK TABLE public.prompter_approvals IN SHARE ROW EXCLUSIVE MODE - Approval Guard v2 belum terpasang di produksi, jadi tidak ada
--      FK/trigger yang mengikat approval ke kampanye. Kunci tabel ini menunggu SEMUA penulis approval yang sedang berjalan (INSERT/UPDATE)
--      selesai, lalu menahan penulis baru sampai transaksi ini selesai (milidetik). Diambil SEBELUM baris kampanye agar tidak membentuk
--      siklus dengan trigger Guard v2 (yang memegang kunci tabel approval lalu meminta FOR SHARE baris kampanye).
--   3. baris kampanye FOR UPDATE (bentrok dengan FOR KEY SHARE dari FK metrik/konversi/atribusi/channel baru).
--   4. semua baris channel FOR UPDATE.
--   lock_timeout 3 detik: kunci yang tidak didapat -> 'busy' (tidak ada yang terhapus).
--
-- Skema (B1): tabel riwayat yang wajib ada beserta FK ke prompter_master_campaigns diperiksa. prompter_manual_ad_metrics boleh TIDAK ada
-- HANYA bila terbukti "migrasi 20261018160000 belum terpasang": tidak ada satu pun jejak objeknya di katalog (relasi/indeks, constraint,
-- trigger, fungsi, kebijakan) DAN ledger supabase_migrations (bila ada) tidak mencatat versi itu. Selain itu -> 'schema_unknown'
-- (tidak menghapus). Bila tabel ada, FK ke kampanye dan channel wajib ada.
--
-- Hasil: deleted | not_found | not_draft | has_history(detail) | schema_unknown(detail) | forbidden | busy.
-- Galat lain = TIDAK terhapus (transaksi batal).
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

create or replace function public.fn_delete_draft_campaign_atomic(
  p_tenant_id uuid,
  p_campaign_id uuid,
  p_actor_user_id uuid
)
returns table(outcome text, detail text, pending_closed integer)
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_campaign public.prompter_master_campaigns%rowtype;
  v_channels uuid[];
  v_closed integer := 0;
  v_rows bigint;
  v_why text;
  v_schema text;
  v_manual text;
  v_ledger boolean;
begin
  if p_tenant_id is null or p_campaign_id is null then
    return query select 'not_found'::text, null::text, 0;
    return;
  end if;

  begin
    perform pg_catalog.set_config('lock_timeout', '3s', true);

    -- Pelaku harus Owner di tenant ini (dibaca dari DB). p_actor_user_id berasal dari sesi server, bukan dari JWT (lihat kepala berkas).
    if p_actor_user_id is null or not exists (
      select 1 from public.user_profiles u
      where u.id = p_actor_user_id and u.tenant_id = p_tenant_id and u.role::text = 'owner'
    ) then
      return query select 'forbidden'::text, null::text, 0;
      return;
    end if;

    -- Kunci 1: lock tenant yang sama dengan fn_reserve_active_campaign_slot (submit tidak bisa menyela).
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('prompter_active_campaigns:' || p_tenant_id::text));

    -- Kunci 2: semua penulis approval (INSERT/UPDATE oleh authenticated lewat RLS, tanpa trigger Guard v2) diserialkan dengan penghapusan ini.
    lock table public.prompter_approvals in share row exclusive mode;

    -- Kunci 3: baris kampanye.
    select * into v_campaign from public.prompter_master_campaigns c
     where c.id = p_campaign_id and c.tenant_id = p_tenant_id for update;
    if not found then
      return query select 'not_found'::text, null::text, 0;
      return;
    end if;
    if v_campaign.status <> 'DRAFT' then
      return query select 'not_draft'::text, null::text, 0;
      return;
    end if;

    -- Kunci 4: SEMUA channel induk ini (tanpa filter tenant: cascade akan menghapus semuanya). Menunggu penulis yang menahan KEY SHARE.
    perform 1 from public.prompter_channel_campaigns ch where ch.master_campaign_id = p_campaign_id for update;
    select coalesce(array_agg(ch.id), '{}') into v_channels
      from public.prompter_channel_campaigns ch where ch.master_campaign_id = p_campaign_id;

    -- Skema (sesudah kunci 3: DDL yang menambah FK ke kampanye harus menunggu transaksi ini). Gagal-tertutup bila tidak dapat dipastikan.
    v_schema := null;
    if to_regclass('public.prompter_marketing_metrics') is null or to_regclass('public.prompter_conversions') is null
       or to_regclass('public.prompter_attributions') is null or to_regclass('public.prompter_optimization_recommendations') is null then
      v_schema := 'history_table_missing';
    elsif (select count(distinct con.conrelid) from pg_catalog.pg_constraint con
            where con.contype = 'f' and con.confrelid = 'public.prompter_master_campaigns'::regclass
              and con.conrelid in (to_regclass('public.prompter_marketing_metrics'), to_regclass('public.prompter_conversions'),
                                   to_regclass('public.prompter_attributions'), to_regclass('public.prompter_optimization_recommendations'))) <> 4 then
      v_schema := 'history_fk_missing';
    elsif to_regclass('public.prompter_manual_ad_metrics') is not null then
      if (select count(distinct con.confrelid) from pg_catalog.pg_constraint con
           where con.contype = 'f' and con.conrelid = to_regclass('public.prompter_manual_ad_metrics')
             and con.confrelid in ('public.prompter_master_campaigns'::regclass, 'public.prompter_channel_campaigns'::regclass)) <> 2 then
        v_schema := 'manual_metrics_fk_missing';
      else
        v_manual := 'present';
      end if;
    elsif exists (select 1 from pg_catalog.pg_class k
                   where k.relname like 'prompter\_manual\_ad\_metrics%' or k.relname like 'idx\_prompter\_manual\_ad\_metrics%')
       or exists (select 1 from pg_catalog.pg_constraint con where con.conname like 'prompter\_manual\_ad\_metrics%')
       or exists (select 1 from pg_catalog.pg_trigger t where t.tgname like 'trg\_prompter\_manual\_ad\_metrics%')
       or exists (select 1 from pg_catalog.pg_proc p
                   where p.proname in ('fn_prompter_manual_ad_metrics_guard', 'fn_prompter_manual_ad_metrics_audit'))
       or exists (select 1 from pg_catalog.pg_policy po where po.polname like '%metrik iklan manual%') then
      -- Tabel hilang tetapi jejak migrasinya ada: drift (diganti nama, dihapus manual, terpasang sebagian).
      v_schema := 'manual_metrics_drift';
    else
      -- Tidak ada jejak di katalog. Ledger dipakai HANYA sebagai bukti yang membantah: bila mencatat versi itu, keadaan bertentangan.
      if to_regclass('supabase_migrations.schema_migrations') is not null then
        begin
          execute format('select exists (select 1 from %I.%I s where s.version::text = $1)', 'supabase_migrations', 'schema_migrations')
             into v_ledger using '20261018160000';
        exception when insufficient_privilege or undefined_column or undefined_table or undefined_function or datatype_mismatch then
          v_ledger := null;
          v_schema := 'ledger_unreadable';
        end;
        if v_schema is null and v_ledger then
          v_schema := 'manual_metrics_ledger_conflict';
        end if;
      end if;
      if v_schema is null then
        v_manual := 'absent_verified';
      end if;
    end if;
    if v_schema is not null then
      return query select 'schema_unknown'::text, v_schema, 0;
      return;
    end if;

    -- Pemeriksaan riwayat (snapshot baru per pernyataan, sesudah semua kunci): satu saja cukup untuk menolak.
    v_why := null;
    if exists (select 1 from public.prompter_channel_campaigns ch where ch.master_campaign_id = p_campaign_id and ch.external_campaign_id is not null) then
      v_why := 'launched_channel';
    end if;
    if v_why is null and exists (select 1 from public.prompter_marketing_metrics m
                                  where m.master_campaign_id = p_campaign_id or m.channel_campaign_id = any (v_channels)) then
      v_why := 'metrics';
    end if;
    if v_why is null and v_manual = 'present' then
      -- Pernyataan terpisah: hanya diurai bila tabelnya terbukti ada.
      if exists (select 1 from public.prompter_manual_ad_metrics m
                  where m.master_campaign_id = p_campaign_id or m.channel_campaign_id = any (v_channels)) then
        v_why := 'manual_metrics';
      end if;
    end if;
    if v_why is null and exists (select 1 from public.prompter_conversions k
                                  where k.master_campaign_id = p_campaign_id or k.channel_campaign_id = any (v_channels)) then
      v_why := 'conversions';
    end if;
    if v_why is null and exists (select 1 from public.prompter_attributions a
                                  where a.master_campaign_id = p_campaign_id or a.channel_campaign_id = any (v_channels)) then
      v_why := 'attributions';
    end if;
    -- Approval yang pernah DIPUTUSKAN (disetujui ATAU ditolak; termasuk yang kemudian ditutup EXPIRED) adalah riwayat keputusan Owner.
    if v_why is null and exists (select 1 from public.prompter_approvals ap
                                  where ap.tenant_id = p_tenant_id and ap.resource_type = 'prompter_master_campaigns' and ap.resource_id = p_campaign_id
                                    and (ap.status in ('APPROVED', 'REJECTED') or ap.decided_at is not null or ap.decided_by is not null)) then
      v_why := 'approval_decided';
    end if;
    -- Approval apa pun pada channel kampanye ini (mis. AUTOPILOT_ACTION): cascade akan membuatnya yatim, jadi ditolak.
    if v_why is null and exists (select 1 from public.prompter_approvals ap
                                  where ap.tenant_id = p_tenant_id and ap.resource_type = 'prompter_channel_campaigns' and ap.resource_id = any (v_channels)) then
      v_why := 'approval_channel';
    end if;
    -- Rekomendasi optimasi yang berisi (bukan array kosong) adalah hasil analisis yang tersimpan.
    if v_why is null and exists (select 1 from public.prompter_optimization_recommendations r
                                  where r.master_campaign_id = p_campaign_id and r.recommendations is distinct from '[]'::jsonb) then
      v_why := 'recommendation';
    end if;
    if v_why is not null then
      return query select 'has_history'::text, v_why, 0;
      return;
    end if;

    -- Tutup approval PENDING (tutup tepercaya PENDING -> EXPIRED) dan catat audit di transaksi yang SAMA.
    with closed as (
      update public.prompter_approvals ap set status = 'EXPIRED'
       where ap.tenant_id = p_tenant_id and ap.resource_type = 'prompter_master_campaigns'
         and ap.resource_id = p_campaign_id and ap.status = 'PENDING'
       returning ap.id)
    select count(*)::integer into v_closed from closed;

    insert into public.prompter_audit_logs (tenant_id, actor_user_id, action, resource_type, resource_id, before_data, context)
    values (p_tenant_id, p_actor_user_id, 'campaign.deleted', 'prompter_master_campaigns', p_campaign_id,
            jsonb_build_object('id', v_campaign.id, 'name', v_campaign.name, 'status', v_campaign.status,
                               'daily_budget', v_campaign.daily_budget, 'total_budget', v_campaign.total_budget,
                               'currency', v_campaign.currency, 'channels', v_campaign.channels, 'product_id', v_campaign.product_id),
            jsonb_build_object('source', 'fn_delete_draft_campaign_atomic', 'channel_rows', coalesce(array_length(v_channels, 1), 0),
                               'pending_closed', v_closed, 'manual_metrics_check', v_manual));

    -- Hapus anak yang SUDAH terbukti kosong/tanpa nilai secara eksplisit, lalu induk; harus tepat 1 baris.
    delete from public.prompter_optimization_recommendations r where r.master_campaign_id = p_campaign_id;
    delete from public.prompter_master_campaigns c where c.id = p_campaign_id and c.tenant_id = p_tenant_id and c.status = 'DRAFT';
    get diagnostics v_rows = row_count;
    if v_rows <> 1 then
      raise exception 'fn_delete_draft_campaign_atomic: baris terhapus=% (harus 1), transaksi dibatalkan', v_rows using errcode = 'P0001';
    end if;

    return query select 'deleted'::text, null::text, v_closed;
    return;
  exception
    when lock_not_available or deadlock_detected then
      return query select 'busy'::text, null::text, 0;
      return;
    when undefined_table or undefined_column then
      -- Tabel/kolom yang dirujuk tidak ada (drift tak terduga): tidak ada yang berubah (subtransaksi dibatalkan).
      return query select 'schema_unknown'::text, 'schema_error'::text, 0;
      return;
  end;
end;
$$;

comment on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) is
  'PAKET B: hapus draft kampanye atomik; hanya service_role. p_tenant_id/p_actor_user_id disuplai server dari sesi (bukan JWT); server wajib jujur. Hasil: deleted | not_found | not_draft | has_history(detail) | schema_unknown(detail) | forbidden | busy. Tidak membuka DELETE untuk anon/authenticated.';

revoke all on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) from public;
revoke all on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) from anon, authenticated;
grant execute on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) to service_role;

commit;
