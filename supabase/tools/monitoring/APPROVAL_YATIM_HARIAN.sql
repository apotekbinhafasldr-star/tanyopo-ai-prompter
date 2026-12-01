-- LINOE MONITORING HARIAN approval yatim / ganda (HANYA SELECT, read-only). Jalankan di SQL Editor production; kirim hasil bila ada BUKAN 0.
-- Tidak menampilkan isi kampanye/konteks; hanya id. Sumber kriteria: uji sandbox supabase/tests/opsi-a/nochannel-approval.sh.
with a as (
  select ap.id, ap.tenant_id, ap.resource_id, ap.status, ap.created_at, mc.status as cstatus, (mc.id is null) as hilang
  from public.prompter_approvals ap
  left join public.prompter_master_campaigns mc on mc.id = ap.resource_id and mc.tenant_id = ap.tenant_id
  where ap.approval_type = 'CAMPAIGN_LAUNCH' and ap.resource_type = 'prompter_master_campaigns'
),
latest as (select distinct on (tenant_id, resource_id) tenant_id, resource_id, status from a order by tenant_id, resource_id, created_at desc),
m1 as (select id from a where status = 'PENDING' and (hilang or cstatus <> 'AWAITING_APPROVAL')),
m2 as (select tenant_id, resource_id from a where status = 'PENDING' group by 1, 2 having count(*) > 1),
m3 as (select id from a where status = 'APPROVED' and not hilang and cstatus = 'DRAFT'),
m4 as (select mc.id from public.prompter_master_campaigns mc
       left join latest l on l.resource_id = mc.id and l.tenant_id = mc.tenant_id
       where mc.status = 'SCHEDULED' and coalesce(l.status, '-') <> 'APPROVED')
select kode, uraian, jumlah, contoh_id, case when jumlah = 0 then 'OK' else 'TINJAU' end status from (
  select 1 o, 'M1' kode, 'PENDING yatim: campaign hilang atau bukan AWAITING_APPROVAL' uraian, (select count(*) from m1) jumlah,
    coalesce((select string_agg(id::text, ',') from (select id from m1 limit 10) x), '-') contoh_id
  union all select 2, 'M2', 'Lebih dari satu PENDING untuk campaign yang sama', (select count(*) from m2),
    coalesce((select string_agg(resource_id::text, ',') from (select resource_id from m2 limit 10) x), '-')
  union all select 3, 'M3', 'APPROVED basi pada campaign DRAFT', (select count(*) from m3),
    coalesce((select string_agg(id::text, ',') from (select id from m3 limit 10) x), '-')
  union all select 4, 'M4', 'Campaign SCHEDULED tetapi approval TERBARU bukan APPROVED (balapan approval lama)', (select count(*) from m4),
    coalesce((select string_agg(id::text, ',') from (select id from m4 limit 10) x), '-')
) q order by o;
