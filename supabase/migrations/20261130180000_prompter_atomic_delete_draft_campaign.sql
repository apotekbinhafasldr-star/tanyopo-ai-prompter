-- PAKET B (DRAF; PR #212): hapus draft kampanye ATOMIK, hanya lewat server (service_role).
-- Satu fungsi SECURITY DEFINER. Tidak membuka DELETE untuk anon/authenticated (Opsi A tetap berlaku).
-- Kunci (urutan SAMA dengan fn_reserve_active_campaign_slot): advisory lock tenant -> baris kampanye FOR UPDATE -> baris channel FOR UPDATE.
-- Penulis metrik/konversi/atribusi/approval mengambil KEY SHARE/FOR SHARE pada baris induk lewat FK/guard: mereka menunggu kita, atau kita menunggu mereka lalu melihat barisnya.
-- Hasil: deleted | not_found | not_draft | has_history | forbidden | busy. Galat lain = TIDAK terhapus (transaksi batal).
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
set search_path = pg_catalog, public
as $$
declare
  v_campaign public.prompter_master_campaigns%rowtype;
  v_channels uuid[];
  v_closed integer := 0;
  v_rows bigint;
  v_why text;
begin
  if p_tenant_id is null or p_campaign_id is null then
    return query select 'not_found'::text, null::text, 0;
    return;
  end if;

  begin
    perform set_config('lock_timeout', '3s', true);

    -- Pelaku harus Owner di tenant ini (dibaca dari DB; server tetap wajib memeriksa peran lebih dulu).
    if p_actor_user_id is null or not exists (
      select 1 from public.user_profiles u
      where u.id = p_actor_user_id and u.tenant_id = p_tenant_id and u.role::text = 'owner'
    ) then
      return query select 'forbidden'::text, null::text, 0;
      return;
    end if;

    -- Kunci 1: lock tenant yang sama dengan fn_reserve_active_campaign_slot (submit tidak bisa menyela).
    perform pg_advisory_xact_lock(hashtext('prompter_active_campaigns:' || p_tenant_id::text));

    -- Kunci 2: baris kampanye.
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

    -- Kunci 3: SEMUA channel induk ini (tanpa filter tenant: cascade akan menghapus semuanya). Menunggu penulis yang menahan KEY SHARE.
    perform 1 from public.prompter_channel_campaigns ch where ch.master_campaign_id = p_campaign_id for update;
    select coalesce(array_agg(ch.id), '{}') into v_channels
      from public.prompter_channel_campaigns ch where ch.master_campaign_id = p_campaign_id;

    -- Pemeriksaan riwayat (snapshot baru per pernyataan, setelah semua kunci): satu saja cukup untuk menolak.
    v_why := case
      when exists (select 1 from public.prompter_channel_campaigns ch where ch.master_campaign_id = p_campaign_id and ch.external_campaign_id is not null) then 'launched_channel'
      when exists (select 1 from public.prompter_marketing_metrics m where m.master_campaign_id = p_campaign_id or m.channel_campaign_id = any (v_channels)) then 'metrics'
      when exists (select 1 from public.prompter_manual_ad_metrics m where m.master_campaign_id = p_campaign_id or m.channel_campaign_id = any (v_channels)) then 'manual_metrics'
      when exists (select 1 from public.prompter_conversions k where k.master_campaign_id = p_campaign_id or k.channel_campaign_id = any (v_channels)) then 'conversions'
      when exists (select 1 from public.prompter_attributions a where a.master_campaign_id = p_campaign_id or a.channel_campaign_id = any (v_channels)) then 'attributions'
      when exists (select 1 from public.prompter_approvals ap where ap.resource_type = 'prompter_master_campaigns' and ap.resource_id = p_campaign_id
                     and (ap.status = 'APPROVED' or ap.decided_at is not null)) then 'approval_decided'
      when exists (select 1 from public.prompter_optimization_recommendations r where r.master_campaign_id = p_campaign_id
                     and r.recommendations is distinct from '[]'::jsonb) then 'recommendation'
      else null end;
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
            jsonb_build_object('source', 'fn_delete_draft_campaign_atomic', 'channel_rows', coalesce(array_length(v_channels, 1), 0), 'pending_closed', v_closed));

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
  end;
end;
$$;

comment on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) is
  'PAKET B: hapus draft kampanye atomik; hanya service_role. Hasil: deleted | not_found | not_draft | has_history(detail) | forbidden | busy. Tidak membuka DELETE untuk anon/authenticated.';

revoke all on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) from public;
revoke all on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) from anon, authenticated;
grant execute on function public.fn_delete_draft_campaign_atomic(uuid, uuid, uuid) to service_role;

commit;
