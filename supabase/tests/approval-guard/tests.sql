-- Approval Guard v2: behaviour matrix (negative N*, positive P*). SYNTHETIC data on a THROW-AWAY database only.
-- Runs as the database owner; each statement under test is executed AS a role + JWT subject (SET LOCAL ROLE + request.jwt.claims),
-- so RLS, grants and triggers apply exactly as for PostgREST. Prints "PASS <id> ..." / "FAIL <id> ..." lines at the end.
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\set A 'a0000000-0000-4000-8000-00000000000a'
\set B 'b0000000-0000-4000-8000-00000000000b'
\set oa 'a1000000-0000-4000-8000-0000000000a1'
\set ma 'a3000000-0000-4000-8000-0000000000a3'
\set ma2 'a5000000-0000-4000-8000-0000000000a5'
\set ka 'a4000000-0000-4000-8000-0000000000a4'
\set ob 'b1000000-0000-4000-8000-0000000000b1'
\set mb 'b3000000-0000-4000-8000-0000000000b3'

insert into public.tenants(id) values (:'A'), (:'B') on conflict do nothing;
insert into auth.users(id, email) values
 (:'oa','owner-a@example.invalid'), (:'ma','mkt-a@example.invalid'), (:'ma2','mkt2-a@example.invalid'), (:'ka','kasir-a@example.invalid'),
 (:'ob','owner-b@example.invalid'), (:'mb','mkt-b@example.invalid');
insert into public.user_profiles(id, tenant_id, nama, role) values
 (:'oa',:'A','Owner A','owner'), (:'ma',:'A','Marketing A','marketing'), (:'ma2',:'A','Marketing A2','marketing'), (:'ka',:'A','Kasir A','kasir'),
 (:'ob',:'B','Owner B','owner'), (:'mb',:'B','Marketing B','marketing');
insert into public.prompter_products(id, tenant_id, website_url) values ('d0000000-0000-4000-8000-0000000000d1', :'A', 'https://toko.example/produk');

create table chk_r(seq serial primary key, n text, ok boolean, detail text);
create function chk(p_n text, p_ok boolean, p_d text default '') returns void language sql as
  $$ insert into chk_r(n, ok, detail) values (p_n, coalesce(p_ok, false), p_d) $$;

-- Run a statement as a role + JWT subject; returns 'OK:<rows>' or '<sqlstate>:<message>'. Everything is local to the call.
create function as_role(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $$
declare n bigint;
begin
  perform set_config('request.jwt.claims', case when p_uid is null then '{}' else json_build_object('sub', p_uid, 'role', p_role)::text end, true);
  execute format('set local role %I', p_role);
  execute p_sql;
  get diagnostics n = row_count;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return 'OK:' || n;
exception when others then
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return sqlstate || ':' || sqlerrm;
end $$;
create function as_user(p_uid uuid, p_sql text) returns text language sql as $$ select as_role('authenticated', p_uid, p_sql) $$;

create function prop(h text default 'Kopi Robusta', p text default 'Rasakan kopi asli, pesan sekarang', c text default 'Beli Sekarang', dest jsonb default null) returns jsonb
language sql as $$ select jsonb_strip_nulls(jsonb_build_object('headline', h, 'primary_text', p, 'cta', c, 'purchase_destination', dest)) $$;
create function camp(p_tenant uuid, p_status text default 'DRAFT', p_prop jsonb default null) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into public.prompter_master_campaigns(id, tenant_id, status, daily_budget, total_budget, ai_proposal)
  values (v, p_tenant, p_status, 50000, 500000, coalesce(p_prop, prop(dest => '{"type":"WEBSITE","value":"https://toko.example/a","link":"https://toko.example/a"}')));
  return v;
end $$;
-- the INSERT a submit would send (the client lies as much as it likes through the optional arguments)
create function ins_sql(p_camp uuid, p_tenant uuid, p_ctx jsonb default '{}', p_status text default 'PENDING', p_decided_by uuid default null,
                        p_requested_by uuid default null, p_type text default 'CAMPAIGN_LAUNCH', p_res text default 'prompter_master_campaigns') returns text language sql as $$
  select format($f$insert into public.prompter_approvals(tenant_id, approval_type, status, resource_type, resource_id, requested_by, decided_by, decided_at, context)
                   values (%L, %L, %L, %L, %L, %L, %L, case when %L is null then null else now() end, %L::jsonb)$f$,
                p_tenant, p_type, p_status, p_res, p_camp, p_requested_by, p_decided_by, p_decided_by, p_ctx)
$$;
create function ap(p_camp uuid) returns public.prompter_approvals language sql as
  $$ select * from public.prompter_approvals where resource_id = p_camp order by created_at desc, id limit 1 $$;
-- a row exactly as the guard would have produced it, written by the trusted path (no JWT), for tests of later transitions
create function seed(p_camp uuid, p_status text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  perform set_config('session_replication_role', 'replica', true);   -- FIXTURE ONLY: superuser skips the guard to build rows in a final state
  insert into public.prompter_approvals(id, tenant_id, approval_type, status, resource_type, resource_id, decided_by, decided_at, context, guard_version)
  values (v, 'a0000000-0000-4000-8000-00000000000a', 'CAMPAIGN_LAUNCH', p_status, 'prompter_master_campaigns', p_camp,
          case when p_status in ('APPROVED','REJECTED') then 'a1000000-0000-4000-8000-0000000000a1'::uuid end,
          case when p_status in ('APPROVED','REJECTED') then now() end,
          jsonb_build_object('copy_snapshot', jsonb_build_object('version', 2, 'algorithm', 'sha256-netstring',
            'hash', public.prompter_copy_fingerprint_v2((select ai_proposal from public.prompter_master_campaigns where id = p_camp)), 'source', 'db'),
            'daily_budget', 50000, 'total_budget', 500000, 'destination_snapshot', public.prompter_approval_destination_snapshot((select ai_proposal from public.prompter_master_campaigns where id = p_camp), null)), 2);
  perform set_config('session_replication_role', 'origin', true);
  return v;
end $$;

-- ============================ NEGATIVE ============================
do $$
declare c uuid; r text; a public.prompter_approvals; cb uuid; id1 uuid;
  oa uuid := 'a1000000-0000-4000-8000-0000000000a1'; ma uuid := 'a3000000-0000-4000-8000-0000000000a3'; ma2 uuid := 'a5000000-0000-4000-8000-0000000000a5';
  ka uuid := 'a4000000-0000-4000-8000-0000000000a4'; ob uuid := 'b1000000-0000-4000-8000-0000000000b1';
  ta uuid := 'a0000000-0000-4000-8000-00000000000a'; tb uuid := 'b0000000-0000-4000-8000-00000000000b';
begin
  -- N1 status APPROVED from the client is stored as PENDING
  c := camp(ta); r := as_user(ma, ins_sql(c, ta, '{}', 'APPROVED', oa)); a := ap(c);
  perform chk('N1 marketing INSERT status APPROVED is stored PENDING', r = 'OK:1' and a.status = 'PENDING', r || '/' || a.status);
  -- N2 decided_by forged
  perform chk('N2 INSERT decided_by=owner is cleared', a.decided_by is null and a.decided_at is null);
  -- N3 requested_by of someone else is overwritten
  c := camp(ta); r := as_user(ma, ins_sql(c, ta, '{}', 'PENDING', null, oa)); a := ap(c);
  perform chk('N3 INSERT requested_by=other user is overwritten with auth.uid()', a.requested_by = ma, r || '/' || coalesce(a.requested_by::text, 'null'));
  -- N4 tenant of another tenant
  c := camp(ta); r := as_user(ma, ins_sql(c, tb));
  perform chk('N4 INSERT tenant_id of another tenant is refused', r like '42501:%', r);
  -- N5 campaign of another tenant (tenant_id stays own)
  cb := camp(tb); r := as_user(ma, ins_sql(cb, ta));
  perform chk('N5 INSERT resource_id of another tenant campaign -> approval_campaign_not_found', r like '%approval_campaign_not_found%', r);
  -- N6 campaign does not exist
  r := as_user(ma, ins_sql(gen_random_uuid(), ta));
  perform chk('N6 INSERT unknown resource_id -> approval_campaign_not_found', r like '%approval_campaign_not_found%', r);
  -- N7 campaign statuses that cannot be submitted
  r := as_user(ma, ins_sql(camp(ta, 'ACTIVE'), ta)) || '|' || as_user(ma, ins_sql(camp(ta, 'FAILED'), ta)) || '|' || as_user(ma, ins_sql(camp(ta, 'SCHEDULED'), ta));
  perform chk('N7 campaign ACTIVE/FAILED/SCHEDULED -> approval_campaign_status (x3)', (length(r) - length(replace(r, 'approval_campaign_status', ''))) = 3 * length('approval_campaign_status'), r);
  -- N8 forged copy snapshot (v1 and a made-up v2 hash) is replaced by the DB hash
  c := camp(ta); r := as_user(ma, ins_sql(c, ta, '{"copy_snapshot":{"version":1,"algorithm":"sha256","hash":"forged"},"guard":{"x":1},"extra":"y"}')); a := ap(c);
  perform chk('N8 forged copy_snapshot/extra keys are replaced by DB-built context', r = 'OK:1'
    and a.context->'copy_snapshot' = jsonb_build_object('version', 2, 'algorithm', 'sha256-netstring', 'hash', public.prompter_copy_fingerprint_v2(prop()), 'source', 'db')
    and not (a.context ? 'extra') and a.context->'guard' = '{"version":2,"source":"db"}', a.context::text);
  -- N9 forged destination snapshot differs from the stored destination -> overwritten
  c := camp(ta, 'DRAFT', prop(dest => '{"type":"WEBSITE","value":"https://toko.example/a","link":"https://toko.example/a"}'));
  r := as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"destination","type":"WEBSITE","value":"https://evil.example","link":"https://evil.example"}}')); a := ap(c);
  perform chk('N9 destination_snapshot is bound to the stored purchase_destination', a.context->'destination_snapshot'->>'link' = 'https://toko.example/a' and a.context->'destination_snapshot'->>'kind' = 'destination', a.context->>'destination_snapshot');
  -- N10 legacy campaign: legacy_url must be a plain http(s) URL; other kinds are refused
  c := camp(ta, 'DRAFT', prop());
  r := as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_url","link":"javascript:alert(1)"}}'))
    || '|' || as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"destination","type":"WEBSITE","value":"x","link":"https://x.example"}}'))
    || '|' || as_user(ma, ins_sql(c, ta, '{}'));
  perform chk('N10 legacy campaign: bad legacy_url / kind destination / no snapshot -> approval_destination_invalid (x3)', (length(r) - length(replace(r, 'approval_destination_invalid', ''))) = 3 * length('approval_destination_invalid'), r);
  -- N11 incomplete copy
  r := as_user(ma, ins_sql(camp(ta, 'DRAFT', prop(h => '   ')), ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'))
    || '|' || as_user(ma, ins_sql(camp(ta, 'DRAFT', '{"headline":5,"primary_text":"a","cta":"b"}'), ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'))
    || '|' || as_user(ma, ins_sql(camp(ta, 'DRAFT', '{"headline":"a","cta":"b"}'), ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'));
  perform chk('N11 empty / non-string / missing copy -> approval_copy_incomplete (x3)', (length(r) - length(replace(r, 'approval_copy_incomplete', ''))) = 3 * length('approval_copy_incomplete'), r);
  -- N12 roles that may not submit
  r := as_user(ka, ins_sql(camp(ta), ta));
  perform chk('N12 kasir INSERT is refused', r like '42501:%', r);
  -- N13 marketing cannot decide
  c := camp(ta); perform as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}')); update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  r := as_user(ma, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  alter table public.prompter_approvals disable row level security;
  r := r || '|' || as_user(ma, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  alter table public.prompter_approvals enable row level security;
  perform chk('N13 marketing UPDATE status -> 0 rows (RLS) and approval_owner_only when RLS is off', r like 'OK:0|%approval_owner_only%' and (ap(c)).status = 'PENDING', r);
  -- N14 immutable columns
  r := as_user(oa, format($q$update public.prompter_approvals set context = '{"x":1}' where resource_id = %L$q$, c))
    || '|' || as_user(oa, format('update public.prompter_approvals set resource_id = %L where resource_id = %L', gen_random_uuid(), c))
    || '|' || as_user(oa, format('update public.prompter_approvals set tenant_id = %L where resource_id = %L', tb, c))
    || '|' || as_user(oa, format('update public.prompter_approvals set requested_by = %L where resource_id = %L', oa, c))
    || '|' || as_user(oa, format('update public.prompter_approvals set approval_type = %L where resource_id = %L', 'BUDGET_CHANGE', c));
  perform chk('N14 owner UPDATE of context/resource_id/tenant_id/requested_by/approval_type -> approval_immutable_column (x5)', (length(r) - length(replace(r, 'approval_immutable_column', ''))) = 5 * length('approval_immutable_column'), r);
  -- N15 decided_by cannot be forged without a status change
  r := as_user(oa, format('update public.prompter_approvals set decided_by = %L, reason = %L where resource_id = %L', ma, 'catatan', c));
  perform chk('N15 owner UPDATE decided_by without status change leaves decided_by unchanged (reason may change)', r = 'OK:1' and (ap(c)).decided_by is null and (ap(c)).reason = 'catatan', r);
  -- N16 illegal transitions
  r := as_user(oa, format('update public.prompter_approvals set status = %L where id = %L', 'APPROVED', seed(camp(ta, 'AWAITING_APPROVAL'), 'REJECTED')))
    || '|' || as_user(oa, format('update public.prompter_approvals set status = %L where id = %L', 'APPROVED', seed(camp(ta, 'AWAITING_APPROVAL'), 'EXPIRED')))
    || '|' || as_user(oa, format('update public.prompter_approvals set status = %L where id = %L', 'REJECTED', seed(camp(ta, 'AWAITING_APPROVAL'), 'APPROVED')))
    || '|' || as_user(oa, format('update public.prompter_approvals set status = %L where id = %L', 'PENDING', seed(camp(ta, 'AWAITING_APPROVAL'), 'APPROVED')));
  perform chk('N16 REJECTED->APPROVED, EXPIRED->APPROVED, APPROVED->REJECTED, APPROVED->PENDING -> approval_transition_invalid (x4)', (length(r) - length(replace(r, 'approval_transition_invalid', ''))) = 4 * length('approval_transition_invalid'), r);
  id1 := seed(camp(ta, 'AWAITING_APPROVAL'), 'APPROVED');
  r := as_user(oa, format('update public.prompter_approvals set status = %L, decided_by = %L where id = %L', 'APPROVED', ma, id1));
  perform chk('N16b APPROVED->APPROVED is a no-op and cannot rewrite decided_by', r = 'OK:1' and (select decided_by from public.prompter_approvals where id = id1) = oa, r);
  -- N17 approve after the copy changed
  c := camp(ta); perform as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  update public.prompter_master_campaigns set ai_proposal = ai_proposal || '{"headline":"Kopi Robusta BARU"}' where id = c;
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('N17 approve after the proposal copy changed -> approval_campaign_changed', r like '%approval_campaign_changed%' and (ap(c)).status = 'PENDING', r);
  -- N18 approve when the campaign is not AWAITING_APPROVAL
  c := camp(ta); perform as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'));
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('N18 approve while the campaign is still DRAFT -> approval_campaign_changed', r like '%approval_campaign_changed%', r);
  -- N19 second active approval for the same campaign
  c := camp(ta); perform as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'));
  r := as_user(ma2, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'));
  perform chk('N19 second PENDING/APPROVED CAMPAIGN_LAUNCH for one campaign -> 23505', r like '23505:%', r);
  -- N20 decided rows are never deleted (RLS gives 0 rows; with RLS off the trigger refuses)
  id1 := seed(camp(ta, 'AWAITING_APPROVAL'), 'APPROVED');
  r := as_user(oa, format('delete from public.prompter_approvals where id = %L', id1));
  alter table public.prompter_approvals disable row level security;
  r := r || '|' || as_user(oa, format('delete from public.prompter_approvals where id = %L', id1))
         || '|' || as_user(oa, format('delete from public.prompter_approvals where id = %L', seed(camp(ta, 'AWAITING_APPROVAL'), 'REJECTED')))
         || '|' || as_user(oa, format('delete from public.prompter_approvals where id = %L', seed(camp(ta, 'AWAITING_APPROVAL'), 'EXPIRED')));
  alter table public.prompter_approvals enable row level security;
  perform chk('N20 DELETE APPROVED/REJECTED/EXPIRED -> 0 rows (RLS), approval_delete_forbidden when RLS is off (x3)', r like 'OK:0|%' and (length(r) - length(replace(r, 'approval_delete_forbidden', ''))) = 3 * length('approval_delete_forbidden')
    and exists (select 1 from public.prompter_approvals where id = id1), r);
  -- N21 someone else's PENDING cannot be deleted
  c := camp(ta); perform as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'));
  r := as_user(ma2, format('delete from public.prompter_approvals where resource_id = %L', c)) || '|' || as_user(oa, format('delete from public.prompter_approvals where resource_id = %L', c));
  perform chk('N21 DELETE of another user''s PENDING (marketing and owner) -> 0 rows', r = 'OK:0|OK:0' and (ap(c)).id is not null, r);
  -- N23 TRUNCATE / TRIGGER / REFERENCES rights
  r := as_user(oa, 'truncate public.prompter_approvals') || '|' || as_role('anon', null, 'truncate public.prompter_approvals');
  perform chk('N23 TRUNCATE as authenticated and anon -> permission denied', r like '42501:%|42501:%', r);
  perform chk('N24 anon/authenticated hold no TRUNCATE, TRIGGER or REFERENCES; anon holds no INSERT/UPDATE/DELETE',
    not (select bool_or(has_table_privilege(g.r, 'public.prompter_approvals', p)) from (values ('anon'), ('authenticated')) g(r), (values ('TRUNCATE'), ('TRIGGER'), ('REFERENCES')) q(p))
    and not (select bool_or(has_table_privilege('anon', 'public.prompter_approvals', p)) from (values ('INSERT'), ('UPDATE'), ('DELETE')) q(p)));
  perform chk('N24b authenticated keeps SELECT/INSERT/UPDATE/DELETE (RLS and triggers decide)', has_table_privilege('authenticated', 'public.prompter_approvals', 'SELECT,INSERT,UPDATE,DELETE'));
  -- N25 anon cannot write
  r := as_role('anon', null, ins_sql(camp(ta), ta));
  perform chk('N25 anon INSERT is refused', r like '42501:%', r);
  -- N26 cross-tenant decide
  c := camp(ta); perform as_user(ma, ins_sql(c, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}')); update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  r := as_user(ob, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('N26 owner of another tenant cannot decide (0 rows)', r = 'OK:0' and (ap(c)).status = 'PENDING', r);
  -- N27 other approval types are forced to PENDING too
  c := gen_random_uuid(); r := as_user(ma, ins_sql(c, ta, '{"suggested_daily_budget":1}', 'APPROVED', oa, null, 'AUTOPILOT_ACTION', 'prompter_channel_campaigns')); a := ap(c);
  perform chk('N27 AUTOPILOT_ACTION INSERT status APPROVED/decided_by forged -> PENDING, decided_by null', r = 'OK:1' and a.status = 'PENDING' and a.decided_by is null, r);
  -- N28 CAMPAIGN_LAUNCH with the wrong resource_type
  r := as_user(ma, ins_sql(camp(ta), ta, '{}', 'PENDING', null, null, 'CAMPAIGN_LAUNCH', 'prompter_channel_campaigns'));
  perform chk('N28 CAMPAIGN_LAUNCH with resource_type other than prompter_master_campaigns -> approval_resource_invalid', r like '%approval_resource_invalid%', r);
end $$;

-- N22 hash vectors: the five golden vectors are the SAME as in tests/unit/lib/copy-fingerprint-v2.test.ts (computed with python hashlib, not with product code)
select chk('N22 hash: ("ab","c","d") <> ("a","bc","d") and 5/5 golden vectors match',
  public.prompter_copy_fingerprint_v2(prop('ab','c','d')) <> public.prompter_copy_fingerprint_v2(prop('a','bc','d'))
  and public.prompter_copy_fingerprint_v2(prop('Kopi Robusta','Rasakan kopi asli, pesan sekarang','Beli Sekarang')) = 'd68c82e8bd2cabb5119a83575b9e37dd2f5eb27fa33508dd3c560282d7d943e4'
  and public.prompter_copy_fingerprint_v2(prop('ab','c','d')) = '6e73693b49b937026f2172cc516664316e4edd290366e6449d4aa6fb0ac3c5e9'
  and public.prompter_copy_fingerprint_v2(prop('a','bc','d')) = '804e34a7d2df7522b77ec933f2e0b140effa9bd9ff35cea082570e4dd418a6ac'
  and public.prompter_copy_fingerprint_v2(prop('Diskon 50% "hari ini" \ ok', E'baris1\nbaris2 \x1f ✓ 🔥', 'Pesan')) = 'abec0bdc24934079b13dc652d575e931fdb13b4791145b0b75ed5346704fa842'
  and public.prompter_copy_fingerprint_v2(prop('1:a','2:bc','d')) = 'c3ee9835e72c99edb65a7bd9e438b3448428973e3aee12539fbbcfb51aa5604c');
select chk('N22b extra vectors: blank (spaces) -> NULL; tab is not blank for btrim; multibyte UTF-8 bytes counted; non-string -> NULL',
  public.prompter_copy_fingerprint_v2(prop('  ','x','y')) is null
  and public.prompter_copy_fingerprint_v2(prop(E'\t','x','y')) = 'ec0c2366fbeb0b7af45a43922924d0d944814a4297fd00419d93a718782cb66a'
  and public.prompter_copy_fingerprint_v2(prop('é','日本','🔥')) = '6f0e699c60cbf2abb4db1639cb58e990531de1113c4909f112e0b3e384ade4ac'
  and public.prompter_copy_fingerprint_v2('{"headline":1,"primary_text":"a","cta":"b"}') is null
  and public.prompter_copy_fingerprint_v2(null) is null);

-- ============================ POSITIVE ============================
do $$
declare c uuid; c2 uuid; r text; a public.prompter_approvals; id1 uuid; n int;
  oa uuid := 'a1000000-0000-4000-8000-0000000000a1'; ma uuid := 'a3000000-0000-4000-8000-0000000000a3';
  ob uuid := 'b1000000-0000-4000-8000-0000000000b1';
  ta uuid := 'a0000000-0000-4000-8000-00000000000a'; tb uuid := 'b0000000-0000-4000-8000-00000000000b';
begin
  -- P1 a valid submit; the context is filled by the DB from the campaign row
  c := camp(ta, 'DRAFT', prop(dest => '{"type":"WHATSAPP","value":"6281234567890","link":"https://wa.me/6281234567890"}'));
  r := as_user(ma, ins_sql(c, ta, '{"approval_threshold":{"require_approval_above":1000,"above_threshold":false}}')); a := ap(c);
  perform chk('P1 marketing INSERT PENDING valid: PENDING, requested_by=caller, DB-built context with guard stamp, golden hash, budgets', r = 'OK:1' and a.status = 'PENDING' and a.requested_by = ma
    and a.context->'copy_snapshot'->>'hash' = 'd68c82e8bd2cabb5119a83575b9e37dd2f5eb27fa33508dd3c560282d7d943e4' and a.context->'guard'->>'source' = 'db'
    and (a.context->>'daily_budget')::numeric = 50000 and a.context->'destination_snapshot'->>'type' = 'WHATSAPP' and a.context->'approval_threshold'->>'require_approval_above' = '1000', a.context::text);
  -- P2 owner approves; approver and time are filled by the DB
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  r := as_user(oa, format('update public.prompter_approvals set status = %L, decided_by = %L, decided_at = %L where resource_id = %L', 'APPROVED', ma, '2001-01-01', c)); a := ap(c);
  perform chk('P2 owner PENDING->APPROVED: decided_by=owner (forged value ignored), decided_at=now()', r = 'OK:1' and a.status = 'APPROVED' and a.decided_by = oa and a.decided_at > now() - interval '1 minute', r);
  -- P3 recovery then resubmit
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L and status = %L', 'EXPIRED', c, 'APPROVED'));
  update public.prompter_master_campaigns set status = 'DRAFT' where id = c;
  perform chk('P3a owner APPROVED->EXPIRED keeps decided_by of the approval', r = 'OK:1' and (select decided_by from public.prompter_approvals where resource_id = c and status = 'EXPIRED') = oa, r);
  r := as_user(ma, ins_sql(c, ta));
  perform chk('P3 after EXPIRED a new submission succeeds', r = 'OK:1', r);
  -- P4 rollback of a failed submit
  c2 := camp(ta); perform as_user(ma, ins_sql(c2, ta, '{"destination_snapshot":{"version":1,"kind":"legacy_unresolved"}}'));
  r := as_user(ma, format('delete from public.prompter_approvals where tenant_id = %L and resource_id = %L and status = %L', ta, c2, 'PENDING'));
  perform chk('P4 marketing DELETE of its own PENDING (rollback of submit) removes exactly one row', r = 'OK:1' and not exists (select 1 from public.prompter_approvals where resource_id = c2), r);
  -- P5 autopilot: PENDING insert (several per resource), owner decides, owner may add the execution note afterwards
  c2 := gen_random_uuid();
  r := as_user(ma, ins_sql(c2, ta, '{"suggested_daily_budget":75000}', 'PENDING', null, null, 'AUTOPILOT_ACTION', 'prompter_channel_campaigns'))
    || '|' || as_user(ma, ins_sql(c2, ta, '{"suggested_daily_budget":80000}', 'PENDING', null, null, 'AUTOPILOT_ACTION', 'prompter_channel_campaigns'));
  r := r || '|' || as_user(oa, format('update public.prompter_approvals set status = %L, reason = %L where resource_id = %L and context->>%L = %L', 'APPROVED', 'ok', c2, 'suggested_daily_budget', '75000'))
         || '|' || as_user(oa, format('update public.prompter_approvals set reason = %L where resource_id = %L and status = %L', 'ok | dijalankan', c2, 'APPROVED'));
  perform chk('P5 AUTOPILOT_ACTION: two PENDING per resource, owner approve, owner reason update after the decision, context intact', r = 'OK:1|OK:1|OK:1|OK:1'
    and (select reason from public.prompter_approvals where resource_id = c2 and status = 'APPROVED') = 'ok | dijalankan'
    and (select context->>'suggested_daily_budget' from public.prompter_approvals where resource_id = c2 and status = 'APPROVED') = '75000', r);
  -- P6 legacy rows (inserted before the migration) stay readable, are tenant scoped and can be closed
  r := as_user(oa, 'select * from public.prompter_approvals where id = ''11111111-0000-4000-8000-000000000002''');
  select count(*) into n from public.prompter_approvals where id in ('11111111-0000-4000-8000-000000000001', '11111111-0000-4000-8000-000000000002', '11111111-0000-4000-8000-000000000003');
  perform chk('P6a the three legacy APPROVED rows are still present and unchanged in status', n = 3 and (select count(*) from public.prompter_approvals where id::text like '11111111-%' and status = 'APPROVED') = 3, n::text);
  r := as_user(oa, 'update public.prompter_approvals set status = ''EXPIRED'' where id = ''11111111-0000-4000-8000-000000000002''');
  perform chk('P6 owner can still close a legacy APPROVED row without a v2 snapshot (APPROVED->EXPIRED); other tenant row untouched', r = 'OK:1'
    and (select status from public.prompter_approvals where id = '11111111-0000-4000-8000-000000000003') = 'APPROVED', r);
  r := as_user(ob, 'update public.prompter_approvals set status = ''EXPIRED'' where id = ''11111111-0000-4000-8000-000000000001''');
  perform chk('P6b a legacy row of tenant ta is invisible to owner B', r = 'OK:0', r);
  -- P6c the legacy rows are never stamped or upgraded: no guard key, no v2 snapshot, context untouched even after a reason update
  r := as_user(oa, 'update public.prompter_approvals set reason = ''catatan owner'' where id = ''11111111-0000-4000-8000-000000000001''');
  perform chk('P6c legacy APPROVED rows are never stamped: no context.guard, no copy_snapshot v2, context unchanged after a reason update',
    r = 'OK:1'
    and (select count(*) from public.prompter_approvals where id::text like '11111111-%' and (context ? 'guard' or context->'copy_snapshot'->>'version' = '2')) = 0
    and (select context::text from public.prompter_approvals where id = '11111111-0000-4000-8000-000000000001') = '{"daily_budget": 1}'
    and (select status from public.prompter_approvals where id = '11111111-0000-4000-8000-000000000001') = 'APPROVED', r);
  -- P6d a PENDING without a v2 snapshot can never be approved, so an old copy cannot be authorised at approval time either
  c2 := camp(ta, 'AWAITING_APPROVAL');
  perform set_config('session_replication_role', 'replica', true);   -- FIXTURE: a PENDING row created before the migration (no stamp)
  insert into public.prompter_approvals(tenant_id, approval_type, status, resource_type, resource_id, context)
    values (ta, 'CAMPAIGN_LAUNCH', 'PENDING', 'prompter_master_campaigns', c2, '{"copy_snapshot":{"version":1,"algorithm":"sha256","hash":"x"}}');
  perform set_config('session_replication_role', 'origin', true);
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c2));
  perform chk('P6d approving a row without a v2 snapshot -> approval_campaign_changed (nothing is authorised by approval time)', r like '%approval_campaign_changed%' and (ap(c2)).status = 'PENDING', r);
  -- P7 trusted server paths (no JWT subject) are NOT a bypass: service_role may submit (forced PENDING, DB-stamped) and close (EXPIRED), never approve
  c2 := camp(ta, 'AWAITING_APPROVAL');
  r := as_role('service_role', null, ins_sql(c2, ta, '{"copy_snapshot":{"version":2,"algorithm":"sha256-netstring","hash":"x","source":"db"}}', 'APPROVED', oa));
  perform chk('P7 service_role INSERT claiming APPROVED/decided_by is stored PENDING with a DB-built stamped context',
    r = 'OK:1' and (ap(c2)).status = 'PENDING' and (ap(c2)).decided_by is null and (ap(c2)).context->'copy_snapshot'->>'hash' = public.prompter_copy_fingerprint_v2(prop(dest => '{"type":"WEBSITE","value":"https://toko.example/a","link":"https://toko.example/a"}')), r);
  r := as_role('service_role', null, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c2));
  perform chk('P7b service_role UPDATE to APPROVED -> approval_trusted_close_only (the service key cannot approve)', r like '%approval_trusted_close_only%' and (ap(c2)).status = 'PENDING', r);
  r := as_role('service_role', null, format('update public.prompter_approvals set status = %L where resource_id = %L', 'EXPIRED', c2));
  perform chk('P7c service_role may close a PENDING row (EXPIRED); decided_by stays NULL', r = 'OK:1' and (ap(c2)).status = 'EXPIRED' and (ap(c2)).decided_by is null, r);
  r := as_role('service_role', null, format('delete from public.prompter_approvals where id = %L', seed(camp(ta, 'AWAITING_APPROVAL'), 'APPROVED')));
  perform chk('P7d service_role DELETE of an APPROVED row -> approval_delete_forbidden', r like '%approval_delete_forbidden%', r);
  -- P7e direct superuser/table-owner session (no SET ROLE, as migrations and psql) is also bound by the invariants
  c2 := camp(ta, 'AWAITING_APPROVAL');
  insert into public.prompter_approvals(tenant_id, approval_type, status, resource_type, resource_id, decided_by, context)
    values (ta, 'CAMPAIGN_LAUNCH', 'APPROVED', 'prompter_master_campaigns', c2, oa, '{"k":1}');
  perform chk('P7e table-owner INSERT claiming APPROVED is stored PENDING and its context is rebuilt', (ap(c2)).status = 'PENDING' and (ap(c2)).decided_by is null and not ((ap(c2)).context ? 'k'), (ap(c2)).context::text);
  -- P8 the migration added exactly three triggers, one policy, one unique partial index on the table
  perform chk('P8 exactly the 3 guard triggers, the DELETE policy and the unique partial index exist on prompter_approvals',
    (select count(*) from pg_trigger where tgrelid = 'public.prompter_approvals'::regclass and not tgisinternal) = 3
    and (select count(*) from pg_policies where tablename = 'prompter_approvals') = 4
    and exists (select 1 from pg_indexes where indexname = 'prompter_approvals_one_active_launch' and indexdef like '%UNIQUE%' and indexdef like '%WHERE%'));
end $$;

-- ============================ FIX-207-FINAL: NULL identity, forged stamps, approve-time binding, lifecycle ============================
do $$
declare ta uuid := 'a0000000-0000-4000-8000-00000000000a'; tb uuid := 'b0000000-0000-4000-8000-00000000000b';
  oa uuid := 'a1000000-0000-4000-8000-0000000000a1'; ma uuid := 'a3000000-0000-4000-8000-0000000000a3'; ob uuid := 'b1000000-0000-4000-8000-0000000000b1';
  c uuid; c2 uuid; r text; a public.prompter_approvals; id1 uuid; n int;
begin
  -- Z1 authenticated/anon role with NO JWT subject (auth.uid() NULL) is not a trusted caller
  c := camp(ta);
  r := as_role('authenticated', null, ins_sql(c, ta));
  perform chk('Z1 role authenticated with NULL auth.uid() INSERT -> refused (RLS or approval_no_identity), nothing stored', r not like 'OK:%' and (ap(c)).id is null, r);
  -- Z2 NULL identity cannot be a bypass even when RLS is off (the trigger itself must refuse)
  alter table public.prompter_approvals disable row level security;
  r := as_role('authenticated', null, ins_sql(c, ta));
  id1 := seed(camp(ta, 'AWAITING_APPROVAL'), 'PENDING');
  r := r || '|' || as_role('authenticated', null, format('update public.prompter_approvals set status = %L where id = %L', 'EXPIRED', id1))
         || '|' || as_role('authenticated', null, format('delete from public.prompter_approvals where id = %L', id1))
         || '|' || as_role('anon', null, ins_sql(c, ta));
  alter table public.prompter_approvals enable row level security;
  perform chk('Z2 RLS off: authenticated with NULL uid INSERT/UPDATE/DELETE -> approval_no_identity (x3, the trigger fails closed by itself); anon INSERT -> 42501 (no grant)',
    (length(r) - length(replace(r, 'approval_no_identity', ''))) = 3 * length('approval_no_identity') and r like '%|42501:%' and (ap(c)).id is null and (select status from public.prompter_approvals where id = id1) = 'PENDING', r);
  -- Z3 NULL fingerprint on both sides is not equality: approve with the stored hash missing, and with the campaign copy emptied
  c := camp(ta, 'DRAFT'); perform as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  perform set_config('session_replication_role', 'replica', true);
  update public.prompter_approvals set context = context #- '{copy_snapshot,hash}' where resource_id = c;     -- FIXTURE: hash key missing
  perform set_config('session_replication_role', 'origin', true);
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('Z3 approve when context.copy_snapshot.hash is missing -> approval_campaign_changed (NULL is not "equal")', r like '%approval_campaign_changed%' and (ap(c)).status = 'PENDING', r);
  c := camp(ta, 'DRAFT'); perform as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL', ai_proposal = ai_proposal - 'headline' where id = c;
  perform set_config('session_replication_role', 'replica', true);
  update public.prompter_approvals set context = context #- '{copy_snapshot,hash}' where resource_id = c;
  perform set_config('session_replication_role', 'origin', true);
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('Z3b approve when both the stored hash and the campaign copy are NULL/empty -> approval_campaign_changed', r like '%approval_campaign_changed%' and (ap(c)).status = 'PENDING', r);
  -- Z4 NULL owner of a decision: a user without a profile (fn_current_role() NULL) cannot approve
  c := camp(ta, 'AWAITING_APPROVAL'); perform as_user(ma, ins_sql(c, ta));
  r := as_user('99999999-0000-4000-8000-000000000099', format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('Z4 JWT subject without a user profile (NULL role) cannot decide', r not like 'OK:1%' and (ap(c)).status = 'PENDING', r);
  -- Z5 NULL tenant/role on INSERT
  r := as_user('99999999-0000-4000-8000-000000000099', ins_sql(camp(ta), ta));
  perform chk('Z5 JWT subject without profile cannot submit', r not like 'OK:1%', r);
  -- Z6 a client cannot write the DB stamp: forged stamps in every shape are replaced at INSERT
  c := camp(ta);
  r := as_user(ma, ins_sql(c, ta, '{"copy_snapshot":{"version":2,"algorithm":"sha256-netstring","hash":"FORGED","source":"db"},"guard":{"version":2,"source":"db"}}'));
  a := ap(c);
  perform chk('Z6 forged v2+source=db stamp with a wrong hash is overwritten by the real hash at INSERT', r = 'OK:1' and a.context->'copy_snapshot'->>'hash' = public.prompter_copy_fingerprint_v2(prop(dest => '{"type":"WEBSITE","value":"https://toko.example/a","link":"https://toko.example/a"}')), a.context::text);
  -- Z7 and the context can never be edited afterwards (stamp forgery by UPDATE)
  r := as_user(oa, format('update public.prompter_approvals set context = jsonb_set(context, ''{copy_snapshot,hash}'', ''"x"'') where resource_id = %L', c))
    || '|' || as_user(ma, format('update public.prompter_approvals set context = %L::jsonb where resource_id = %L', '{}', c));
  perform chk('Z7 UPDATE of context (forging/removing the stamp) -> approval_immutable_column (owner) / RLS (marketing)', r like '%approval_immutable_column%|OK:0', r);
  -- B1 approve-time binding: budget changed after submit
  c := camp(ta, 'DRAFT'); perform as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL', daily_budget = 99999 where id = c;
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('B1 approve after daily_budget changed -> approval_campaign_changed', r like '%approval_campaign_changed%' and (ap(c)).status = 'PENDING', r);
  c := camp(ta, 'DRAFT'); perform as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL', total_budget = 1 where id = c;
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('B2 approve after total_budget changed -> approval_campaign_changed', r like '%approval_campaign_changed%', r);
  -- B3 destination changed after submit
  c := camp(ta, 'DRAFT'); perform as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL',
    ai_proposal = jsonb_set(ai_proposal, '{purchase_destination,link}', '"https://evil.example"') where id = c;
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L', 'APPROVED', c));
  perform chk('B3 approve after purchase_destination changed -> approval_campaign_changed (destination is bound at approve time)', r like '%approval_campaign_changed%', r);
  -- B4 campaign/tenant binding: an approval cannot be inserted for another tenant's campaign
  r := as_user(ma, ins_sql(camp(tb), ta));
  perform chk('B4 INSERT for a campaign of another tenant -> approval_campaign_not_found', r like '%approval_campaign_not_found%', r);
  -- B5 no UPDATE of resource_id (re-pointing an approval at another campaign)
  c := camp(ta, 'AWAITING_APPROVAL'); perform as_user(ma, ins_sql(c, ta));
  r := as_user(oa, format('update public.prompter_approvals set resource_id = %L where resource_id = %L', camp(ta, 'AWAITING_APPROVAL'), c));
  perform chk('B5 UPDATE resource_id (re-pointing an approval) -> approval_immutable_column', r like '%approval_immutable_column%', r);

  -- M1 matrix state "old app code, migration applied": the OLD app INSERT shape (v1 snapshot, no source) is rebuilt as v2+stamp; old launch then refuses (v1 check)
  c := camp(ta);
  r := as_user(ma, ins_sql(c, ta, '{"copy_snapshot":{"version":1,"algorithm":"sha256","hash":"abc"},"daily_budget":50000}'));
  a := ap(c);
  perform chk('M1 old-app-shaped INSERT (v1 snapshot) after the migration is stored as v2 + source=db (old launch code fails closed on version)',
    r = 'OK:1' and a.context->'copy_snapshot'->>'version' = '2' and a.context->'copy_snapshot'->>'source' = 'db', a.context::text);

  -- L full lifecycle: submit -> cancel -> resubmit -> approve -> schedule -> recovery -> resubmit -> reject -> resubmit -> delete draft closes pending
  c := camp(ta, 'DRAFT');
  r := as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  perform chk('L1 submit: PENDING + campaign AWAITING_APPROVAL', r = 'OK:1' and (ap(c)).status = 'PENDING', r);
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L and status = %L', 'EXPIRED', c, 'PENDING'));
  update public.prompter_master_campaigns set status = 'DRAFT' where id = c;
  perform chk('L2 cancel: PENDING -> EXPIRED and the campaign goes back to DRAFT', r = 'OK:1' and (select count(*) from public.prompter_approvals where resource_id = c and status = 'EXPIRED') = 1, r);
  r := as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  perform chk('L3 resubmit after cancel is allowed (EXPIRED does not hold the unique slot)', r = 'OK:1', r);
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L and status = %L', 'APPROVED', c, 'PENDING'));
  perform chk('L4 owner approves: APPROVED, decided_by = owner', r = 'OK:1' and (select decided_by from public.prompter_approvals where resource_id = c and status = 'APPROVED') = oa, r);
  update public.prompter_master_campaigns set status = 'SCHEDULED' where id = c;
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L and status = %L', 'EXPIRED', c, 'APPROVED'));
  update public.prompter_master_campaigns set status = 'DRAFT' where id = c;
  perform chk('L5 recovery: APPROVED -> EXPIRED (owner) and the campaign returns to DRAFT', r = 'OK:1' and (select count(*) from public.prompter_approvals where resource_id = c and status = 'EXPIRED') = 2, r);
  r := as_user(ma, ins_sql(c, ta));
  update public.prompter_master_campaigns set status = 'AWAITING_APPROVAL' where id = c;
  r := r || '|' || as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L and status = %L', 'REJECTED', c, 'PENDING'));
  perform chk('L6 resubmit then reject: REJECTED is terminal', r = 'OK:1|OK:1', r);
  r := as_user(oa, format('update public.prompter_approvals set status = %L where resource_id = %L and status = %L', 'APPROVED', c, 'REJECTED'));
  perform chk('L7 REJECTED cannot be revived', r like '%approval_transition_invalid%' or r = 'OK:0', r);
  update public.prompter_master_campaigns set status = 'DRAFT' where id = c;
  r := as_user(ma, ins_sql(c, ta));
  perform chk('L8 resubmit after REJECTED is allowed', r = 'OK:1', r);
  -- L9 rollback of a failed submit: the submitter deletes its own PENDING (count 1); a second delete matches 0 rows (count 0 = failure in the app)
  r := as_user(ma, format('delete from public.prompter_approvals where resource_id = %L and status = %L', c, 'PENDING'))
    || '|' || as_user(ma, format('delete from public.prompter_approvals where resource_id = %L and status = %L', c, 'PENDING'));
  perform chk('L9 submit rollback: own PENDING deleted (1 row), nothing left to delete the second time (0 rows)', r = 'OK:1|OK:0', r);

  -- A: the DB proof (guard_version) cannot be forged by a client, and a JSON stamp alone proves nothing
  -- A1 a PENDING row written BEFORE the migration (client-forged, otherwise perfect JSON stamp, guard_version NULL) cannot be approved
  c := camp(ta, 'AWAITING_APPROVAL'); id1 := seed(c, 'PENDING');
  perform set_config('session_replication_role', 'replica', true);
  update public.prompter_approvals set guard_version = null where id = id1;
  perform set_config('session_replication_role', 'origin', true);
  r := as_user(oa, format('update public.prompter_approvals set status = %L where id = %L', 'APPROVED', id1));
  perform chk('A1 PENDING row with a perfect forged JSON stamp but guard_version NULL (written before the migration) -> approval_campaign_changed', r like '%approval_campaign_changed%' and (select status from public.prompter_approvals where id = id1) = 'PENDING', r);
  -- A1b control: the very same row WITH guard_version = 2 is approvable, so guard_version is the only thing that differed
  c := camp(ta, 'AWAITING_APPROVAL'); id1 := seed(c, 'PENDING');
  r := as_user(oa, format('update public.prompter_approvals set status = %L where id = %L', 'APPROVED', id1));
  perform chk('A1b control: identical row with guard_version = 2 is approved', r = 'OK:1' and (select status from public.prompter_approvals where id = id1) = 'APPROVED', r);
  -- A2 a client cannot choose guard_version on INSERT (NULL, 99 and 2 all end as the trigger's 2) nor change it on UPDATE
  c := camp(ta);
  r := as_user(ma, format($f$insert into public.prompter_approvals(tenant_id, approval_type, resource_type, resource_id, guard_version, context) values (%L, 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', %L, NULL, '{}')$f$, ta, c));
  perform chk('A2 INSERT with guard_version NULL is stored with guard_version = 2 (trigger overwrites)', r = 'OK:1' and (ap(c)).guard_version = 2, r);
  c := camp(ta);
  r := as_user(ma, format($f$insert into public.prompter_approvals(tenant_id, approval_type, resource_type, resource_id, guard_version, context) values (%L, 'CAMPAIGN_LAUNCH', 'prompter_master_campaigns', %L, 99, '{}')$f$, ta, c));
  perform chk('A2b INSERT with guard_version 99 is stored with guard_version = 2', r = 'OK:1' and (ap(c)).guard_version = 2, r);
  r := as_user(oa, format('update public.prompter_approvals set guard_version = NULL where resource_id = %L', c))
    || '|' || as_user(oa, 'update public.prompter_approvals set guard_version = 2 where id = ''11111111-0000-4000-8000-000000000001''');
  perform chk('A3 UPDATE of guard_version (clearing a stamp, or stamping a legacy APPROVED row) -> approval_immutable_column (x2)', (length(r) - length(replace(r, 'approval_immutable_column', ''))) = 2 * length('approval_immutable_column'), r);
  perform chk('A4 the three legacy APPROVED rows have guard_version NULL (never stamped, never backfilled)',
    (select count(*) from public.prompter_approvals where id::text like '11111111-%' and guard_version is null) = 3, '');

  -- T tenant removal (ON DELETE CASCADE) still works with the delete guard
  insert into public.tenants(id) values ('c0000000-0000-4000-8000-00000000000c');
  perform set_config('session_replication_role', 'replica', true);
  insert into public.prompter_approvals(tenant_id, approval_type, status, resource_type, resource_id, decided_at, context)
    values ('c0000000-0000-4000-8000-00000000000c', 'CAMPAIGN_LAUNCH', 'APPROVED', 'prompter_master_campaigns', gen_random_uuid(), now(), '{}');
  perform set_config('session_replication_role', 'origin', true);
  begin
    delete from public.tenants where id = 'c0000000-0000-4000-8000-00000000000c';
    perform chk('T1 deleting a tenant cascades to its APPROVED approvals (the guard does not block the cascade)', not exists (select 1 from public.prompter_approvals where tenant_id = 'c0000000-0000-4000-8000-00000000000c'));
  exception when others then
    perform chk('T1 deleting a tenant cascades to its APPROVED approvals (the guard does not block the cascade)', false, sqlstate || ':' || sqlerrm);
  end;
end $$;

select case when ok then 'PASS ' else 'FAIL ' end || n || case when ok then '' else '  -> ' || coalesce(detail, '') end from chk_r order by seq;
