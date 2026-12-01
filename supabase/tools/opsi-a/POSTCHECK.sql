-- Opsi A POSTCHECK (HANYA SELECT, tanpa DDL/DML) -- VERSI BARU (rekonstruksi 1 Des 2026). Tempel utuh di SQL Editor.
-- Isi CTE ref dengan nilai PRECHECK SEBELUM APPLY (F1, F2, F3, F4, F5, F7) dan fase:
--   'ISI_FASE' -> 'SETELAH-APPLY' (P1 = anon/authenticated tanpa kelima privilege) atau
--                 'SETELAH-ROLLBACK' (P1 = ACL kanonik enam tabel kembali = F1 PRECHECK).
-- Placeholder yang belum diisi menghasilkan UNKNOWN, bukan PASS. Hasil: SATU tabel (no, butir, objek, nilai, status PASS/GAGAL/UNKNOWN/INFO).
-- Rumus fingerprint OA2: lihat PRECHECK.sql (identik). Catatan database bersama: P5 (F3) bisa GAGAL karena produk lain mengubah
-- ACL/tabel di antara PRECHECK dan POSTCHECK; GAGAL P5 = BERHENTI dan bandingkan daftar relasi sebelum menyimpulkan apa pun.
with
ref as (select 'ISI_FASE'::text as fase, 'ISI_F1'::text as f1, 'ISI_F2'::text as f2, 'ISI_F3'::text as f3,
               'ISI_F4'::text as f4, 'ISI_F5'::text as f5, 'ISI_F7'::text as f7),
t6(tbl) as (values ('prompter_attributions'), ('prompter_channel_campaigns'), ('prompter_conversions'),
                   ('prompter_marketing_metrics'), ('prompter_master_campaigns'), ('prompter_optimization_recommendations')),
roles(rol, rk) as (values ('anon', 1), ('authenticated', 2), ('service_role', 3)),
privs(priv, pk) as (values ('SELECT', 1), ('INSERT', 2), ('UPDATE', 3), ('DELETE', 4), ('TRUNCATE', 5), ('TRIGGER', 6),
                           ('REFERENCES', 7), ('MAINTAIN', 8)),
rel as (
  select c.oid, c.relname::text as relname, c.relowner, c.relrowsecurity, c.relkind, c.relacl
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'm', 'f')
),
acl as (
  select r.relname as tbl, a.grantee, case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as gname,
         a.privilege_type as priv, a.is_grantable
  from rel r cross join lateral aclexplode(coalesce(r.relacl, acldefault('r', r.relowner))) a
),
canon as (select tbl, tbl || ':' || gname || ':' || priv || ':' || case when is_grantable then 'G' else '-' end as butir from acl),
m as (
  select t.tbl, ro.rol, ro.rk, p.priv, p.pk,
         case when current_setting('server_version_num')::int >= 170000 then has_table_privilege(rr.oid, r.oid, p.priv) end as efektif
  from t6 t left join rel r on r.relname = t.tbl cross join roles ro cross join privs p left join pg_roles rr on rr.rolname = ro.rol
),
colacl as (
  select c.relname::text as tbl, at.attname::text as col,
         case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as gname, a.privilege_type as priv, a.is_grantable
  from pg_attribute at join pg_class c on c.oid = at.attrelid join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(at.attacl) a
  where n.nspname = 'public' and c.relname in (select tbl from t6) and at.attnum > 0 and not at.attisdropped and at.attacl is not null
),
now_ as (
  select
    (select md5(coalesce(string_agg(butir, '|' order by butir), '')) from canon where tbl in (select tbl from t6)) as f1,
    (select md5(coalesce(string_agg(butir, '|' order by butir), '')) from canon where tbl = 'prompter_approvals') as f2,
    (select md5(coalesce(string_agg(butir, '|' order by butir), '')) from canon where tbl not in (select tbl from t6)) as f3,
    (select count(*) from rel where relname not in (select tbl from t6)) as n3,
    (select md5(string_agg(tbl || ':service_role:' || priv || ':' || coalesce(efektif::text, 'null'), '|' order by tbl, pk))
       from m where rol = 'service_role') as f4,
    (select md5(string_agg(tbl || ':' || rol || ':' || priv || ':' || coalesce(efektif::text, 'null'), '|' order by tbl, rk, pk))
       from m where rol in ('anon', 'authenticated') and pk <= 3) as f5,
    (select md5(coalesce(string_agg(tbl || '.' || col || ':' || gname || ':' || priv || ':' || case when is_grantable then 'G' else '-' end,
                                    '|' order by tbl, col, gname, priv), '')) from colacl) as f7,
    (select count(*) from m where rol in ('anon', 'authenticated') and pk >= 4 and coalesce(efektif, true)) as sisa
),
cmp(no, butir, objek, nilai, harap) as (
  select 2, 'P2', 'SELECT/INSERT/UPDATE anon+authenticated = sebelum (F5)', (select f5 from now_), (select f5 from ref)
  union all select 3, 'P3', 'hak service_role = sebelum (F4)', (select f4 from now_), (select f4 from ref)
  union all select 4, 'P4', 'ACL prompter_approvals = sebelum (F2)', (select f2 from now_), (select f2 from ref)
  union all select 5, 'P5', (select n3 from now_)::text || ' relasi public lain = sebelum (F3)', (select f3 from now_), (select f3 from ref)
  union all select 6, 'P6', 'hak kolom enam tabel = sebelum (F7)', (select f7 from now_), (select f7 from ref)
),
baris as (
  select 0 as no, 'P0' as butir, 'PG>=17, enam tabel ada, RLS aktif' as objek,
         current_setting('server_version') || '; ada=' || (select count(*) from t6 join rel on rel.relname = t6.tbl and rel.relkind in ('r', 'p'))
         || '; rls=' || (select count(*) from t6 join rel on rel.relname = t6.tbl and rel.relrowsecurity) as nilai,
         case when current_setting('server_version_num')::int >= 170000
               and (select count(*) from t6 join rel on rel.relname = t6.tbl and rel.relkind in ('r', 'p') and rel.relrowsecurity) = 6
              then 'PASS' else 'GAGAL' end as status
  union all
  select 1, 'P1',
         case (select fase from ref) when 'SETELAH-ROLLBACK' then 'ACL kanonik enam tabel = F1 PRECHECK'
              else 'anon/authenticated tanpa DELETE/TRUNCATE/TRIGGER/REFERENCES/MAINTAIN (efektif)' end,
         case (select fase from ref) when 'SETELAH-ROLLBACK' then (select f1 from now_) || ' vs ' || (select f1 from ref)
              else (select sisa from now_)::text || ' dari 60 masih ada' end,
         case (select fase from ref)
           when 'SETELAH-APPLY' then case when (select sisa from now_) = 0 then 'PASS' else 'GAGAL' end
           when 'SETELAH-ROLLBACK' then case when (select f1 from ref) !~ '^[0-9a-f]{32}$' then 'UNKNOWN'
                                             when (select f1 from now_) = (select f1 from ref) then 'PASS' else 'GAGAL' end
           else 'UNKNOWN' end
  union all
  select no, butir, objek, nilai || case when harap ~ '^[0-9a-f]{32}$' and harap <> nilai then ' (sebelum ' || harap || ')' else '' end,
         case when harap !~ '^[0-9a-f]{32}$' then 'UNKNOWN' when nilai = harap then 'PASS' else 'GAGAL' end
  from cmp
  union all
  select 7, 'P7', 'PUBLIC tanpa DELETE/TRUNCATE/TRIGGER/REFERENCES/MAINTAIN pada enam tabel (daftar = semua grant PUBLIC)',
         coalesce((select string_agg(tbl || ':' || priv, ',' order by tbl, priv) from acl where grantee = 0 and tbl in (select tbl from t6)), '-'),
         case when exists (select 1 from acl where grantee = 0 and tbl in (select tbl from t6)
                             and priv in ('DELETE', 'TRUNCATE', 'TRIGGER', 'REFERENCES', 'MAINTAIN')) then 'GAGAL' else 'PASS' end
  union all
  select 8, 'P8', 'F1 sekarang (info, catat di laporan)', (select f1 from now_), 'INFO'
)
select no, butir, objek, nilai, status from baris
union all
select 99, 'Z', 'ringkasan',
       (select count(*) from baris where status = 'PASS')::text || ' PASS; ' || (select count(*) from baris where status = 'GAGAL')::text
       || ' GAGAL; ' || (select count(*) from baris where status = 'UNKNOWN')::text || ' UNKNOWN',
       case when exists (select 1 from baris where status = 'GAGAL') then 'GAGAL'
            when exists (select 1 from baris where status = 'UNKNOWN') then 'UNKNOWN' else 'PASS' end
order by no;
