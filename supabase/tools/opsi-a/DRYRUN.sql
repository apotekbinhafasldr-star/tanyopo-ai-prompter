-- Opsi A DRYRUN (APPLY persis, commit diganti rollback; SELECT akhir harus keadaan=SEMULA) -- VERSI BARU (rekonstruksi 1 Des 2026), BUKAN skrip G0-G10 sesi 30 Nov. Frasa: APPROVE OPSI-A-DRYRUN-ROLLBACK.
-- Mencabut DELETE, TRUNCATE, TRIGGER, REFERENCES, MAINTAIN dari anon dan authenticated pada ENAM tabel LINOE (schema public):
--   prompter_attributions, prompter_channel_campaigns, prompter_conversions, prompter_marketing_metrics,
--   prompter_master_campaigns, prompter_optimization_recommendations.
-- TIDAK menyentuh: prompter_approvals, SELECT/INSERT/UPDATE, service_role, RLS/policy, tabel finance, tabel produk lain, PUBLIC.
-- Keputusan PUBLIC: APPLY TIDAK mencabut dari PUBLIC (database bersama; pada Supabase tabel public tidak di-grant ke PUBLIC).
--   Bila PRECHECK K2 menunjukkan PUBLIC memegang salah satu privilege sasaran, guard di bawah MENOLAK (Opsi A tidak efektif
--   tanpa mencabut dari PUBLIC, dan itu keputusan terpisah Founder).
-- Tempel UTUH di SQL Editor (satu kiriman = satu query; error di mana pun = tidak ada perubahan). Lewat psql: -v ON_ERROR_STOP=1.
-- Atomik: begin ... commit eksplisit. lock_timeout 3 detik, statement_timeout 10 detik. Idempoten: dijalankan ulang = tanpa perubahan.
-- Fingerprint OA2 (F1..F7) didefinisikan di PRECHECK.sql; blok asersi menghitung ulang rumus yang sama di dalam transaksi.
-- Hasil yang diharapkan: SATU tabel akhir; enam baris keadaan=TERCABUT, baris F1 berisi sidik baru.
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

-- G: guard prasyarat (RAISE EXCEPTION = tidak ada perubahan) + potret keadaan sebelum (GUC lokal transaksi, tanpa objek baru)
do $oa_guard$
declare
  v_t6 text[] := array['prompter_attributions', 'prompter_channel_campaigns', 'prompter_conversions',
                       'prompter_marketing_metrics', 'prompter_master_campaigns', 'prompter_optimization_recommendations'];
  v_bad text;
  v_fp text;
begin
  if current_setting('server_version_num')::int < 170000 then
    raise exception 'OPSI-A BERHENTI: PostgreSQL % < 17 (privilege MAINTAIN tidak ada). Tidak ada perubahan.', current_setting('server_version');
  end if;
  select string_agg(r, ',') into v_bad from unnest(array['anon', 'authenticated', 'service_role']) r
   where not exists (select 1 from pg_roles where rolname = r);
  if v_bad is not null then raise exception 'OPSI-A BERHENTI: role tidak ada: %. Tidak ada perubahan.', v_bad; end if;
  select string_agg(t, ',') into v_bad from unnest(v_t6) t
   where not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                     where n.nspname = 'public' and c.relname = t and c.relkind in ('r', 'p'));
  if v_bad is not null then raise exception 'OPSI-A BERHENTI: tabel tidak ada: %. Tidak ada perubahan.', v_bad; end if;
  select string_agg(c.relname, ',') into v_bad from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname = any (v_t6) and not c.relrowsecurity;
  if v_bad is not null then raise exception 'OPSI-A BERHENTI: RLS tidak aktif pada: %. Tidak ada perubahan.', v_bad; end if;
  select string_agg(c.relname || '(pemilik ' || pg_get_userbyid(c.relowner) || ')', ',') into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname = any (v_t6) and not pg_has_role(current_user, c.relowner, 'USAGE');
  if v_bad is not null then
    raise exception 'OPSI-A BERHENTI: % tidak berhak sebagai pemilik atas: % (REVOKE hanya akan WARNING). Tidak ada perubahan.', current_user, v_bad;
  end if;
  select string_agg(c.relname || ':' || a.privilege_type, ',') into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace cross join lateral aclexplode(c.relacl) a
   where n.nspname = 'public' and c.relname = any (v_t6) and a.grantee = 0
     and a.privilege_type in ('DELETE', 'TRUNCATE', 'TRIGGER', 'REFERENCES', 'MAINTAIN');
  if v_bad is not null then
    raise exception 'OPSI-A BERHENTI: PUBLIC memegang privilege sasaran (%); butuh keputusan terpisah. Tidak ada perubahan.', v_bad;
  end if;
  select string_agg(c.relname || '.' || at.attname || ':' || case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end, ',')
    into v_bad
    from pg_attribute at join pg_class c on c.oid = at.attrelid join pg_namespace n on n.oid = c.relnamespace
    cross join lateral aclexplode(at.attacl) a
   where n.nspname = 'public' and c.relname = any (v_t6) and at.attnum > 0 and at.attacl is not null
     and a.privilege_type = 'REFERENCES' and (a.grantee = 0 or pg_get_userbyid(a.grantee) in ('anon', 'authenticated'));
  if v_bad is not null then
    raise exception 'OPSI-A BERHENTI: ada REFERENCES tingkat kolom untuk anon/authenticated/PUBLIC (%); ROLLBACK tidak memulihkannya. Tidak ada perubahan.', v_bad;
  end if;
  v_fp := (with
    t6(tbl) as (values ('prompter_attributions'), ('prompter_channel_campaigns'), ('prompter_conversions'),
                       ('prompter_marketing_metrics'), ('prompter_master_campaigns'), ('prompter_optimization_recommendations')),
    rel as (select c.oid, c.relname::text as relname, c.relowner, c.relacl from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'm', 'f')),
    canon as (select r.relname as tbl, r.relname || ':' || case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
                     || ':' || a.privilege_type || ':' || case when a.is_grantable then 'G' else '-' end as b
              from rel r cross join lateral aclexplode(coalesce(r.relacl, acldefault('r', r.relowner))) a),
    m as (select t.tbl, ro.rol, ro.rk, p.priv, p.pk, has_table_privilege(ro.rol, r.oid, p.priv) as ef
          from t6 t join rel r on r.relname = t.tbl
          cross join (values ('anon', 1), ('authenticated', 2), ('service_role', 3)) ro(rol, rk)
          cross join (values ('SELECT', 1), ('INSERT', 2), ('UPDATE', 3), ('DELETE', 4), ('TRUNCATE', 5), ('TRIGGER', 6),
                             ('REFERENCES', 7), ('MAINTAIN', 8)) p(priv, pk)),
    colacl as (select c.relname::text || '.' || at.attname::text || ':' || case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
                      || ':' || a.privilege_type || ':' || case when a.is_grantable then 'G' else '-' end as b,
                      c.relname::text as tbl, at.attname::text as col, case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as gname,
                      a.privilege_type as priv
               from pg_attribute at join pg_class c on c.oid = at.attrelid join pg_namespace n on n.oid = c.relnamespace
               cross join lateral aclexplode(at.attacl) a
               where n.nspname = 'public' and c.relname in (select tbl from t6) and at.attnum > 0 and not at.attisdropped and at.attacl is not null)
  select concat_ws(';',
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl in (select tbl from t6)),
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl = 'prompter_approvals'),
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl not in (select tbl from t6)),
    (select md5(string_agg(tbl || ':service_role:' || priv || ':' || ef::text, '|' order by tbl, pk)) from m where rol = 'service_role'),
    (select md5(string_agg(tbl || ':' || rol || ':' || priv || ':' || ef::text, '|' order by tbl, rk, pk)) from m
       where rol in ('anon', 'authenticated') and pk <= 3),
    (select md5(coalesce(string_agg(b, '|' order by tbl, col, gname, priv), '')) from colacl),
    (select count(*) from m where rol in ('anon', 'authenticated') and pk >= 4 and ef)::text,
    (select count(*) from rel where relname not in (select tbl from t6))::text));
  perform set_config('oa.sebelum', v_fp, true);
  if split_part(v_fp, ';', 7) = '0' then
    raise notice 'OPSI-A SUDAH-DITERAPKAN: anon/authenticated sudah tanpa privilege sasaran; REVOKE di bawah tidak mengubah apa pun.';
  end if;
end
$oa_guard$;

revoke delete, truncate, trigger, references, maintain
  on table public.prompter_attributions, public.prompter_channel_campaigns, public.prompter_conversions,
           public.prompter_marketing_metrics, public.prompter_master_campaigns, public.prompter_optimization_recommendations
  from anon, authenticated;

-- A: asersi di dalam transaksi (RAISE EXCEPTION = seluruh transaksi batal, tidak ada perubahan)
do $oa_asersi$
declare
  v_sebelum text[] := string_to_array(current_setting('oa.sebelum'), ';');
  v_sesudah text[];
  v_bad text;
begin
  v_sesudah := string_to_array((with
    t6(tbl) as (values ('prompter_attributions'), ('prompter_channel_campaigns'), ('prompter_conversions'),
                       ('prompter_marketing_metrics'), ('prompter_master_campaigns'), ('prompter_optimization_recommendations')),
    rel as (select c.oid, c.relname::text as relname, c.relowner, c.relacl from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'm', 'f')),
    canon as (select r.relname as tbl, r.relname || ':' || case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
                     || ':' || a.privilege_type || ':' || case when a.is_grantable then 'G' else '-' end as b
              from rel r cross join lateral aclexplode(coalesce(r.relacl, acldefault('r', r.relowner))) a),
    m as (select t.tbl, ro.rol, ro.rk, p.priv, p.pk, has_table_privilege(ro.rol, r.oid, p.priv) as ef
          from t6 t join rel r on r.relname = t.tbl
          cross join (values ('anon', 1), ('authenticated', 2), ('service_role', 3)) ro(rol, rk)
          cross join (values ('SELECT', 1), ('INSERT', 2), ('UPDATE', 3), ('DELETE', 4), ('TRUNCATE', 5), ('TRIGGER', 6),
                             ('REFERENCES', 7), ('MAINTAIN', 8)) p(priv, pk)),
    colacl as (select c.relname::text || '.' || at.attname::text || ':' || case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
                      || ':' || a.privilege_type || ':' || case when a.is_grantable then 'G' else '-' end as b,
                      c.relname::text as tbl, at.attname::text as col, case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as gname,
                      a.privilege_type as priv
               from pg_attribute at join pg_class c on c.oid = at.attrelid join pg_namespace n on n.oid = c.relnamespace
               cross join lateral aclexplode(at.attacl) a
               where n.nspname = 'public' and c.relname in (select tbl from t6) and at.attnum > 0 and not at.attisdropped and at.attacl is not null)
  select concat_ws(';',
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl in (select tbl from t6)),
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl = 'prompter_approvals'),
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl not in (select tbl from t6)),
    (select md5(string_agg(tbl || ':service_role:' || priv || ':' || ef::text, '|' order by tbl, pk)) from m where rol = 'service_role'),
    (select md5(string_agg(tbl || ':' || rol || ':' || priv || ':' || ef::text, '|' order by tbl, rk, pk)) from m
       where rol in ('anon', 'authenticated') and pk <= 3),
    (select md5(coalesce(string_agg(b, '|' order by tbl, col, gname, priv), '')) from colacl),
    (select count(*) from m where rol in ('anon', 'authenticated') and pk >= 4 and ef)::text,
    (select count(*) from rel where relname not in (select tbl from t6))::text)), ';');
  select string_agg(t || ':' || r || ':' || p, ',') into v_bad
    from unnest(array['prompter_attributions', 'prompter_channel_campaigns', 'prompter_conversions', 'prompter_marketing_metrics',
                      'prompter_master_campaigns', 'prompter_optimization_recommendations']) t
    cross join unnest(array['anon', 'authenticated']) r
    cross join unnest(array['DELETE', 'TRUNCATE', 'TRIGGER', 'REFERENCES', 'MAINTAIN']) p
   where has_table_privilege(r, ('public.' || quote_ident(t))::regclass, p);
  if v_bad is not null then
    raise exception 'OPSI-A GAGAL: privilege masih efektif (mis. lewat PUBLIC/keanggotaan): %. Transaksi dibatalkan.', v_bad;
  end if;
  if v_sesudah[5] is distinct from v_sebelum[5] then
    raise exception 'OPSI-A GAGAL: SELECT/INSERT/UPDATE anon/authenticated berubah (F5 % -> %). Transaksi dibatalkan.', v_sebelum[5], v_sesudah[5];
  end if;
  if v_sesudah[4] is distinct from v_sebelum[4] then
    raise exception 'OPSI-A GAGAL: hak service_role berubah (F4 % -> %). Transaksi dibatalkan.', v_sebelum[4], v_sesudah[4];
  end if;
  if v_sesudah[2] is distinct from v_sebelum[2] then
    raise exception 'OPSI-A GAGAL: ACL prompter_approvals berubah (F2 % -> %). Transaksi dibatalkan.', v_sebelum[2], v_sesudah[2];
  end if;
  if v_sesudah[3] is distinct from v_sebelum[3] then
    raise exception 'OPSI-A GAGAL: ACL relasi public lain berubah (F3 % -> %). Transaksi dibatalkan.', v_sebelum[3], v_sesudah[3];
  end if;
  if v_sesudah[6] is distinct from v_sebelum[6] then
    raise exception 'OPSI-A GAGAL: hak kolom enam tabel berubah (F7 % -> %). Transaksi dibatalkan.', v_sebelum[6], v_sesudah[6];
  end if;
  if exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
              where n.nspname = 'public' and c.relname in ('prompter_attributions', 'prompter_channel_campaigns', 'prompter_conversions',
                    'prompter_marketing_metrics', 'prompter_master_campaigns', 'prompter_optimization_recommendations')
                and not c.relrowsecurity) then
    raise exception 'OPSI-A GAGAL: RLS tidak aktif. Transaksi dibatalkan.';
  end if;
  raise notice 'OPSI-A asersi lulus: F1 sebelum % sesudah %', v_sebelum[1], v_sesudah[1];
end
$oa_asersi$;

rollback;

-- Hasil akhir (hanya tampil bila semua di atas berhasil di SQL Editor).
-- keadaan: TERCABUT = anon dan authenticated tanpa kelima privilege; SEMULA = keduanya masih punya kelimanya; SEBAGIAN = lainnya.
select t.tbl as tabel,
       (select coalesce(string_agg(p, ',' order by o), '-') from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','TRIGGER','REFERENCES','MAINTAIN'])
          with ordinality x(p, o) where has_table_privilege('anon', ('public.' || t.tbl)::regclass, p)) as anon,
       (select coalesce(string_agg(p, ',' order by o), '-') from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','TRIGGER','REFERENCES','MAINTAIN'])
          with ordinality x(p, o) where has_table_privilege('authenticated', ('public.' || t.tbl)::regclass, p)) as authenticated,
       (select coalesce(string_agg(p, ',' order by o), '-') from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','TRIGGER','REFERENCES','MAINTAIN'])
          with ordinality x(p, o) where has_table_privilege('service_role', ('public.' || t.tbl)::regclass, p)) as service_role,
       case (select count(*) from unnest(array['anon','authenticated']) r cross join unnest(array['DELETE','TRUNCATE','TRIGGER','REFERENCES','MAINTAIN']) p
              where has_table_privilege(r, ('public.' || t.tbl)::regclass, p))
         when 0 then 'TERCABUT' when 10 then 'SEMULA' else 'SEBAGIAN' end as keadaan
from unnest(array['prompter_attributions', 'prompter_channel_campaigns', 'prompter_conversions', 'prompter_marketing_metrics',
                  'prompter_master_campaigns', 'prompter_optimization_recommendations']) t(tbl)
union all
select 'F1/F2/F3/F4/F5/F7 (OA2)', null, null, null, array_to_string((string_to_array((with
    t6(tbl) as (values ('prompter_attributions'), ('prompter_channel_campaigns'), ('prompter_conversions'),
                       ('prompter_marketing_metrics'), ('prompter_master_campaigns'), ('prompter_optimization_recommendations')),
    rel as (select c.oid, c.relname::text as relname, c.relowner, c.relacl from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'm', 'f')),
    canon as (select r.relname as tbl, r.relname || ':' || case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
                     || ':' || a.privilege_type || ':' || case when a.is_grantable then 'G' else '-' end as b
              from rel r cross join lateral aclexplode(coalesce(r.relacl, acldefault('r', r.relowner))) a),
    m as (select t.tbl, ro.rol, ro.rk, p.priv, p.pk, has_table_privilege(ro.rol, r.oid, p.priv) as ef
          from t6 t join rel r on r.relname = t.tbl
          cross join (values ('anon', 1), ('authenticated', 2), ('service_role', 3)) ro(rol, rk)
          cross join (values ('SELECT', 1), ('INSERT', 2), ('UPDATE', 3), ('DELETE', 4), ('TRUNCATE', 5), ('TRIGGER', 6),
                             ('REFERENCES', 7), ('MAINTAIN', 8)) p(priv, pk)),
    colacl as (select c.relname::text || '.' || at.attname::text || ':' || case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
                      || ':' || a.privilege_type || ':' || case when a.is_grantable then 'G' else '-' end as b,
                      c.relname::text as tbl, at.attname::text as col, case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as gname,
                      a.privilege_type as priv
               from pg_attribute at join pg_class c on c.oid = at.attrelid join pg_namespace n on n.oid = c.relnamespace
               cross join lateral aclexplode(at.attacl) a
               where n.nspname = 'public' and c.relname in (select tbl from t6) and at.attnum > 0 and not at.attisdropped and at.attacl is not null)
  select concat_ws(';',
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl in (select tbl from t6)),
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl = 'prompter_approvals'),
    (select md5(coalesce(string_agg(b, '|' order by b), '')) from canon where tbl not in (select tbl from t6)),
    (select md5(string_agg(tbl || ':service_role:' || priv || ':' || ef::text, '|' order by tbl, pk)) from m where rol = 'service_role'),
    (select md5(string_agg(tbl || ':' || rol || ':' || priv || ':' || ef::text, '|' order by tbl, rk, pk)) from m
       where rol in ('anon', 'authenticated') and pk <= 3),
    (select md5(coalesce(string_agg(b, '|' order by tbl, col, gname, priv), '')) from colacl),
    (select count(*) from m where rol in ('anon', 'authenticated') and pk >= 4 and ef)::text,
    (select count(*) from rel where relname not in (select tbl from t6))::text)), ';'))[1:6], ' ')
order by 1;
