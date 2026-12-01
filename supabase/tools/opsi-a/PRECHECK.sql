-- Opsi A PRECHECK (HANYA SELECT, tanpa DDL/DML) -- VERSI BARU (rekonstruksi 1 Des 2026), BUKAN skrip G0-G10 sesi 30 Nov.
-- Tempel utuh di Supabase SQL Editor (project umkmpro-ai). Hasil: SATU tabel (no, butir, objek, nilai, status).
-- Status: LANJUT | BERHENTI | CATAT | SUDAH-DITERAPKAN. Baris Z = ringkasan. Satu BERHENTI = jangan jalankan APPLY.
-- CATAT nilai F1..F7 dan RB (salin ke POSTCHECK.sql dan ROLLBACK.sql).
--
-- Enam tabel Opsi A: prompter_attributions, prompter_channel_campaigns, prompter_conversions, prompter_marketing_metrics,
-- prompter_master_campaigns, prompter_optimization_recommendations (schema public). prompter_approvals TIDAK termasuk.
-- Privilege sasaran (dicabut dari anon, authenticated): DELETE, TRUNCATE, TRIGGER, REFERENCES, MAINTAIN (PG17).
--
-- DEFINISI FINGERPRINT BARU "OA2" (tidak dapat dibandingkan dengan angka sesi 30 Nov; rumus lama tidak diketahui):
--   ACL kanonik sebuah relasi = aclexplode(coalesce(relacl, acldefault('r', relowner))); grantee 0 ditulis 'PUBLIC',
--   lainnya pg_get_userbyid(grantee). GRANTOR TIDAK ikut (agar grant ulang oleh postgres tidak mengubah sidik).
--   Butir = relname || ':' || grantee || ':' || privilege_type || ':' || ('G' bila is_grantable, '-' bila tidak).
--   F1 = md5(coalesce(string_agg(butir, '|' order by butir), '')) atas ENAM tabel.
--   F2 = rumus F1 atas public.prompter_approvals saja.
--   F3 = rumus F1 atas SEMUA relasi public relkind r,p,v,m,f KECUALI enam tabel (termasuk prompter_approvals dan tabel finance).
--   F4 = md5(string_agg(relname||':service_role:'||priv||':'||has_table_privilege(...)::text, '|' order by relname, urutan priv))
--        atas enam tabel x 8 privilege (SELECT,INSERT,UPDATE,DELETE,TRUNCATE,TRIGGER,REFERENCES,MAINTAIN) -- hak EFEKTIF.
--   F5 = rumus F4 untuk role anon lalu authenticated, privilege SELECT,INSERT,UPDATE saja (urut relname, role, priv) -- EFEKTIF.
--   F6 = md5(string_agg(relname||':'||coalesce(relacl::text,'NULL'), '|' order by relname)) enam tabel (ACL mentah DENGAN grantor; info).
--   F7 = md5(coalesce(string_agg(relname.attname:grantee:priv:G/-, '|' order by ...), '')) hak KOLOM (attacl) enam tabel.
--   RB = 60 digit 0/1: untuk tabel urut abjad, role anon lalu authenticated, privilege DELETE,TRUNCATE,TRIGGER,REFERENCES,MAINTAIN:
--        1 = grant LANGSUNG ke role itu ada sekarang. Dipakai ROLLBACK.sql agar hanya mengembalikan yang memang ada sebelumnya.
-- has_table_privilege mencakup hak lewat PUBLIC dan keanggotaan role; baris A memisahkan langsung / via PUBLIC / via keanggotaan
-- (via keanggotaan = role lain yang hak-nya diwarisi role ini memegang grant langsung; dihitung walau role ini juga punya grant langsung,
-- karena setelah REVOKE langsung hak warisan itu tetap efektif -> BERHENTI untuk privilege sasaran).
with
v as (select current_setting('server_version_num')::int as num, current_setting('server_version') as txt),
t6(tbl) as (values ('prompter_attributions'), ('prompter_channel_campaigns'), ('prompter_conversions'),
                   ('prompter_marketing_metrics'), ('prompter_master_campaigns'), ('prompter_optimization_recommendations')),
roles(rol, rk) as (values ('anon', 1), ('authenticated', 2), ('service_role', 3)),
privs(priv, pk, target) as (values ('SELECT', 1, false), ('INSERT', 2, false), ('UPDATE', 3, false), ('DELETE', 4, true),
                                   ('TRUNCATE', 5, true), ('TRIGGER', 6, true), ('REFERENCES', 7, true), ('MAINTAIN', 8, true)),
rel as (
  select c.oid, c.relname::text as relname, c.relowner, c.relrowsecurity, c.relkind, c.relacl
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'm', 'f')
),
t6r as (select t.tbl, r.oid, r.relowner, r.relrowsecurity, r.relkind from t6 t left join rel r on r.relname = t.tbl),
acl as (
  select r.relname as tbl, a.grantee, case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as gname,
         a.privilege_type as priv, a.is_grantable
  from rel r cross join lateral aclexplode(coalesce(r.relacl, acldefault('r', r.relowner))) a
),
canon as (select tbl, tbl || ':' || gname || ':' || priv || ':' || case when is_grantable then 'G' else '-' end as butir from acl),
m as (
  select t.tbl, ro.rol, ro.rk, p.priv, p.pk, p.target,
         case when (select num from v) >= 170000 then has_table_privilege(rr.oid, t.oid, p.priv) end as efektif,
         exists (select 1 from acl a where a.tbl = t.tbl and a.gname = ro.rol and a.priv = p.priv) as langsung,
         exists (select 1 from acl a where a.tbl = t.tbl and a.grantee = 0 and a.priv = p.priv) as publik,
         exists (select 1 from acl a join pg_roles g on g.rolname = a.gname
                  where a.tbl = t.tbl and a.priv = p.priv and g.rolname <> ro.rol and rr.oid is not null
                    and pg_has_role(rr.oid, g.oid, 'USAGE')) as anggota
  from t6r t cross join roles ro cross join privs p left join pg_roles rr on rr.rolname = ro.rol
),
colacl as (
  select c.relname::text as tbl, at.attname::text as col,
         case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as gname, a.privilege_type as priv, a.is_grantable
  from pg_attribute at join pg_class c on c.oid = at.attrelid join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(at.attacl) a
  where n.nspname = 'public' and c.relname in (select tbl from t6) and at.attnum > 0 and not at.attisdropped and at.attacl is not null
),
fp as (
  select
    (select md5(coalesce(string_agg(butir, '|' order by butir), '')) from canon where tbl in (select tbl from t6)) as f1,
    (select md5(coalesce(string_agg(butir, '|' order by butir), '')) from canon where tbl = 'prompter_approvals') as f2,
    (select md5(coalesce(string_agg(butir, '|' order by butir), '')) from canon where tbl not in (select tbl from t6)) as f3,
    (select count(*) from rel where relname not in (select tbl from t6)) as n3,
    (select md5(string_agg(tbl || ':service_role:' || priv || ':' || coalesce(efektif::text, 'null'), '|' order by tbl, pk))
       from m where rol = 'service_role') as f4,
    (select md5(string_agg(tbl || ':' || rol || ':' || priv || ':' || coalesce(efektif::text, 'null'), '|' order by tbl, rk, pk))
       from m where rol in ('anon', 'authenticated') and pk <= 3) as f5,
    (select md5(string_agg(t.tbl || ':' || coalesce(r.relacl::text, 'NULL'), '|' order by t.tbl)) from t6 t left join rel r on r.relname = t.tbl) as f6,
    (select md5(coalesce(string_agg(tbl || '.' || col || ':' || gname || ':' || priv || ':' || case when is_grantable then 'G' else '-' end,
                                    '|' order by tbl, col, gname, priv), '')) from colacl) as f7,
    (select string_agg(case when langsung then '1' else '0' end, '' order by tbl, rk, pk)
       from m where rol in ('anon', 'authenticated') and target) as rb
),
baris as (
  select 0 as no, 'K0' as butir, 'server_version' as objek, (select txt from v) as nilai,
         case when (select num from v) >= 170000 then 'LANJUT' else 'BERHENTI' end as status
  union all
  select 10 + row_number() over (order by t.tbl), 'K1:' || t.tbl, 'ada/RLS/pemilik',
         case when t.oid is null then 'TIDAK ADA'
              else 'ada relkind=' || t.relkind::text || '; rls=' || t.relrowsecurity::text || '; pemilik=' || pg_get_userbyid(t.relowner)
                   || '; current_user=' || current_user || '; current_user_berhak_pemilik=' || pg_has_role(current_user, t.relowner, 'USAGE')::text end,
         case when t.oid is null or t.relkind::text not in ('r', 'p') or not t.relrowsecurity or not pg_has_role(current_user, t.relowner, 'USAGE')
              then 'BERHENTI' else 'LANJUT' end
  from t6r t
  union all
  select 20, 'K2', 'grant ke PUBLIC pada enam tabel',
         coalesce((select string_agg(tbl || ':' || priv, ',' order by tbl, priv) from acl where grantee = 0 and tbl in (select tbl from t6)), '-'),
         case when exists (select 1 from acl where grantee = 0 and tbl in (select tbl from t6)
                             and priv in ('DELETE', 'TRUNCATE', 'TRIGGER', 'REFERENCES', 'MAINTAIN')) then 'BERHENTI'
              when exists (select 1 from acl where grantee = 0 and tbl in (select tbl from t6)) then 'CATAT' else 'LANJUT' end
  union all
  select 21, 'K3', 'keanggotaan anon/authenticated/service_role pada role lain',
         coalesce((select string_agg(pg_get_userbyid(am.member) || ' anggota ' || pg_get_userbyid(am.roleid)
                                     || case when am.inherit_option then ' (inherit)' else ' (noinherit)' end, ',' order by 1)
                   from pg_auth_members am where pg_get_userbyid(am.member) in ('anon', 'authenticated', 'service_role')), '-'),
         case when exists (select 1 from pg_auth_members am where pg_get_userbyid(am.member) in ('anon', 'authenticated', 'service_role'))
              then 'CATAT' else 'LANJUT' end
  union all
  select 22, 'K4', 'hak KOLOM (attacl) enam tabel; REVOKE REFERENCES tabel ikut mencabut REFERENCES kolom',
         coalesce((select string_agg(tbl || '.' || col || ':' || gname || ':' || priv, ',' order by tbl, col, gname, priv) from colacl), '-'),
         case when exists (select 1 from colacl where gname in ('anon', 'authenticated', 'PUBLIC') and priv = 'REFERENCES') then 'BERHENTI'
              when exists (select 1 from colacl) then 'CATAT' else 'LANJUT' end
  union all
  select 30 + row_number() over (order by m.tbl, m.rk), 'A:' || m.tbl || ':' || m.rol, 'hak tabel (efektif = has_table_privilege)',
         'efektif=' || coalesce(string_agg(m.priv, ',' order by m.pk) filter (where m.efektif), '-')
         || '; langsung=' || coalesce(string_agg(m.priv, ',' order by m.pk) filter (where m.langsung), '-')
         || '; via_PUBLIC=' || coalesce(string_agg(m.priv, ',' order by m.pk) filter (where m.publik), '-')
         || '; via_keanggotaan=' || coalesce(string_agg(m.priv, ',' order by m.pk) filter (where m.anggota), '-'),
         case when bool_or(m.efektif is null) then 'BERHENTI'
              when m.rol in ('anon', 'authenticated') and bool_or(m.target and (m.publik or m.anggota or (m.efektif and not m.langsung))) then 'BERHENTI'
              when m.rol = 'service_role' and bool_or(m.pk <= 4 and not m.efektif) then 'CATAT'
              else 'LANJUT' end
  from m group by m.tbl, m.rol, m.rk
  union all select 71, 'F1', 'ACL kanonik enam tabel', (select f1 from fp), 'CATAT'
  union all select 72, 'F2', 'ACL kanonik prompter_approvals', (select f2 from fp), 'CATAT'
  union all select 73, 'F3', (select n3 from fp)::text || ' relasi public lain (bukan enam tabel)', (select f3 from fp), 'CATAT'
  union all select 74, 'F4', 'hak efektif service_role enam tabel x 8', (select f4 from fp), 'CATAT'
  union all select 75, 'F5', 'hak efektif SELECT/INSERT/UPDATE anon+authenticated enam tabel', (select f5 from fp), 'CATAT'
  union all select 76, 'F6', 'ACL mentah enam tabel (dengan grantor; info)', (select f6 from fp), 'CATAT'
  union all select 77, 'F7', 'hak kolom enam tabel', (select f7 from fp), 'CATAT'
  union all select 80, 'RB', 'baseline rollback (60 digit, lihat definisi)', (select rb from fp),
         case when (select rb from fp) ~ '^[01]{60}$' then 'CATAT' else 'BERHENTI' end
  union all
  select 90, 'S0', 'anon/authenticated masih punya DELETE/TRUNCATE/TRIGGER/REFERENCES/MAINTAIN (efektif)',
         coalesce((select count(*) from m where rol in ('anon', 'authenticated') and target and efektif)::text, 'null') || ' dari 60',
         case when (select count(*) from m where rol in ('anon', 'authenticated') and target and coalesce(efektif, true)) = 0
              then 'SUDAH-DITERAPKAN' else 'LANJUT' end
)
select no, butir, objek, nilai, status from baris
union all
select 99, 'Z', 'ringkasan',
       (select count(*) from baris where status = 'BERHENTI')::text || ' BERHENTI; '
       || (select count(*) from baris where status = 'CATAT')::text || ' CATAT',
       case when exists (select 1 from baris where status = 'BERHENTI') then 'BERHENTI'
            when exists (select 1 from baris where status = 'SUDAH-DITERAPKAN') then 'SUDAH-DITERAPKAN'
            else 'LANJUT' end
order by no, butir;
