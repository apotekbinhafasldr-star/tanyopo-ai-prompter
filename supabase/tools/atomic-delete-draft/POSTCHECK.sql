-- LINOE POSTCHECK migrasi guard atomik #212 (HANYA SELECT). Migrasi md5 156776d685becbb593d2583db431bda1.
select kode, nilai, status from (
  select 1 o, 'G1 fungsi_ada' kode, count(*)::text nilai, case when count(*) = 1 then 'PASS' else 'GAGAL' end status
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'fn_delete_draft_campaign_atomic'
  union all
  select 2, 'G2 isi_fungsi_md5', md5(p.prosrc),
    case when md5(p.prosrc) = 'e9c2395eea54e54ee6d422c55485eea1' then 'PASS' else 'GAGAL' end
    from pg_proc p where p.oid = 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)'::regprocedure
  union all
  select 3, 'G3 security_definer_search_path',
    p.prosecdef::text || '; ' || coalesce(array_to_string(p.proconfig, ','), '-'),
    case when p.prosecdef and p.proconfig @> array['search_path=pg_catalog, public, pg_temp'] then 'PASS' else 'GAGAL' end
    from pg_proc p where p.oid = 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)'::regprocedure
  union all
  select 4, 'G4 pemilik', pg_get_userbyid(p.proowner),
    case when pg_get_userbyid(p.proowner) = 'postgres' then 'PASS' else 'TINJAU' end
    from pg_proc p where p.oid = 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)'::regprocedure
  union all
  select 5, 'G5 execute anon/authenticated/service_role',
    has_function_privilege('anon', 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)', 'EXECUTE')::text || '/'
    || has_function_privilege('authenticated', 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)', 'EXECUTE')::text || '/'
    || has_function_privilege('service_role', 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)', 'EXECUTE')::text
    || '; acl=' || coalesce((select array_to_string(proacl, ',') from pg_proc where oid = 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)'::regprocedure), 'NULL'),
    case when not has_function_privilege('anon', 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)', 'EXECUTE')
          and not has_function_privilege('authenticated', 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)', 'EXECUTE')
          and has_function_privilege('service_role', 'public.fn_delete_draft_campaign_atomic(uuid,uuid,uuid)', 'EXECUTE') then 'PASS' else 'GAGAL' end
) q order by o;
