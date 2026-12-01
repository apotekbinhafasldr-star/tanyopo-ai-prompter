-- Opsi A ROLLBACK -- VERSI BARU (rekonstruksi 1 Des 2026). Frasa: APPROVE OPSI-A-ROLLBACK.
-- Mengembalikan HANYA privilege yang dicabut APPLY (DELETE, TRUNCATE, TRIGGER, REFERENCES, MAINTAIN) ke anon/authenticated pada enam
-- tabel, dan HANYA yang tercatat ADA (grant langsung) di PRECHECK sebelum APPLY. Acuan = PRECHECK baris RB (60 digit 0/1) dan F1.
-- WAJIB isi sebelum menempel:
--   'ISI_RB' -> nilai RB dari PRECHECK sebelum APPLY (mis. 1111...1, 60 digit). Bila baseline hilang, tulis 'DEFAULT-SUPABASE'
--               (= keadaan default Supabase: kelima privilege untuk anon dan authenticated di keenam tabel; MAINTAIN termasuk).
--   'ISI_F1' -> nilai F1 dari PRECHECK sebelum APPLY. Bila diisi, ROLLBACK membatalkan diri kecuali ACL kanonik enam tabel = F1 persis.
--               Dibiarkan 'ISI_F1' = pemeriksaan ini dilewati (NOTICE), sisanya tetap diasersi.
-- Urutan bit RB: tabel urut abjad (attributions, channel_campaigns, conversions, marketing_metrics, master_campaigns,
--   optimization_recommendations) x role (anon, authenticated) x privilege (DELETE, TRUNCATE, TRIGGER, REFERENCES, MAINTAIN).
-- Atomik (begin ... commit). Tidak menyentuh SELECT/INSERT/UPDATE, service_role, prompter_approvals, tabel lain, RLS. Idempoten.
-- Catatan: grant dibuat oleh current_user (postgres di SQL Editor); sidik OA2 sengaja tanpa grantor. Hak KOLOM REFERENCES yang mungkin
-- ikut tercabut TIDAK dipulihkan (APPLY menolak berjalan bila ada; PRECHECK K4).
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

do $oa_rollback$
declare
  v_rb text := 'ISI_RB';
  v_f1 text := 'ISI_F1';
  v_t6 text[] := array['prompter_attributions', 'prompter_channel_campaigns', 'prompter_conversions',
                       'prompter_marketing_metrics', 'prompter_master_campaigns', 'prompter_optimization_recommendations'];
  v_roles text[] := array['anon', 'authenticated'];
  v_privs text[] := array['DELETE', 'TRUNCATE', 'TRIGGER', 'REFERENCES', 'MAINTAIN'];
  v_sebelum text[];
  v_sesudah text[];
  v_bad text;
  i int; j int; k int; v_bit char;
  v_n int := 0;
begin
  if current_setting('server_version_num')::int < 170000 then
    raise exception 'OPSI-A ROLLBACK BERHENTI: PostgreSQL < 17. Tidak ada perubahan.';
  end if;
  if v_rb = 'DEFAULT-SUPABASE' then v_rb := repeat('1', 60); end if;
  if v_rb !~ '^[01]{60}$' then
    raise exception 'OPSI-A ROLLBACK BERHENTI: ISI_RB belum diisi / tidak valid (harus 60 digit 0/1 dari PRECHECK atau DEFAULT-SUPABASE). Tidak ada perubahan.';
  end if;
  select string_agg(t, ',') into v_bad from unnest(v_t6) t
   where not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                     where n.nspname = 'public' and c.relname = t and c.relkind in ('r', 'p'));
  if v_bad is not null then raise exception 'OPSI-A ROLLBACK BERHENTI: tabel tidak ada: %. Tidak ada perubahan.', v_bad; end if;

  v_sebelum := string_to_array((with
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

  for i in 1..6 loop
    for j in 1..2 loop
      for k in 1..5 loop
        v_bit := substr(v_rb, (i - 1) * 10 + (j - 1) * 5 + k, 1);
        if v_bit = '1' then
          execute format('grant %s on table public.%I to %I', v_privs[k], v_t6[i], v_roles[j]);
          v_n := v_n + 1;
        end if;
      end loop;
    end loop;
  end loop;

  -- asersi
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
  for i in 1..6 loop
    for j in 1..2 loop
      for k in 1..5 loop
        if substr(v_rb, (i - 1) * 10 + (j - 1) * 5 + k, 1) = '1'
           and not has_table_privilege(v_roles[j], ('public.' || quote_ident(v_t6[i]))::regclass, v_privs[k]) then
          raise exception 'OPSI-A ROLLBACK GAGAL: % tidak punya % pada % setelah grant. Transaksi dibatalkan.', v_roles[j], v_privs[k], v_t6[i];
        end if;
      end loop;
    end loop;
  end loop;
  if v_sesudah[5] is distinct from v_sebelum[5] then raise exception 'OPSI-A ROLLBACK GAGAL: F5 berubah. Transaksi dibatalkan.'; end if;
  if v_sesudah[4] is distinct from v_sebelum[4] then raise exception 'OPSI-A ROLLBACK GAGAL: F4 (service_role) berubah. Transaksi dibatalkan.'; end if;
  if v_sesudah[2] is distinct from v_sebelum[2] then raise exception 'OPSI-A ROLLBACK GAGAL: F2 (prompter_approvals) berubah. Transaksi dibatalkan.'; end if;
  if v_sesudah[3] is distinct from v_sebelum[3] then raise exception 'OPSI-A ROLLBACK GAGAL: F3 (relasi lain) berubah. Transaksi dibatalkan.'; end if;
  if v_sesudah[6] is distinct from v_sebelum[6] then raise exception 'OPSI-A ROLLBACK GAGAL: F7 (hak kolom) berubah. Transaksi dibatalkan.'; end if;
  if v_f1 ~ '^[0-9a-f]{32}$' then
    if v_sesudah[1] is distinct from v_f1 then
      raise exception 'OPSI-A ROLLBACK GAGAL: F1 sesudah (%) <> F1 PRECHECK (%). Transaksi dibatalkan.', v_sesudah[1], v_f1;
    end if;
    raise notice 'OPSI-A ROLLBACK: F1 = baseline PRECHECK (%)', v_f1;
  else
    raise notice 'OPSI-A ROLLBACK: ISI_F1 tidak diisi, pembandingan F1 dilewati (F1 sekarang %)', v_sesudah[1];
  end if;
  raise notice 'OPSI-A ROLLBACK asersi lulus: % grant dijalankan', v_n;
end
$oa_rollback$;

commit;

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
