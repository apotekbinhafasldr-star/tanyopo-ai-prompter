-- Shared helpers for the three suites. Runs as the database owner. Each statement under test is executed AS a role + JWT subject
-- (SET LOCAL ROLE + request.jwt.claims), so RLS, grants and triggers apply exactly as for PostgREST. Idempotent (CREATE OR REPLACE).
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\set A 'a0000000-0000-4000-8000-00000000000a'
\set B 'b0000000-0000-4000-8000-00000000000b'
\set D 'd0000000-0000-4000-8000-00000000000d'
\set oa 'a1000000-0000-4000-8000-0000000000a1'
\set ma 'a3000000-0000-4000-8000-0000000000a3'
\set ob 'b1000000-0000-4000-8000-0000000000b1'
\set od 'd1000000-0000-4000-8000-0000000000d1'
drop table if exists chk_r;
create table chk_r(seq serial primary key, n text, ok boolean, detail text);
create or replace function chk(p_n text, p_ok boolean, p_d text default '') returns void language sql as
  $$ insert into chk_r(n, ok, detail) values (p_n, coalesce(p_ok, false), p_d) $$;
-- Run a statement as a role + JWT subject; returns 'OK:<rows>' or '<sqlstate>:<message>|<detail>'. Everything is local to the call.
create or replace function as_role(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $$
declare n bigint; d text;
begin
  perform set_config('request.jwt.claims', case when p_uid is null then '{}' else json_build_object('sub', p_uid, 'role', p_role)::text end, true);
  execute format('set local role %I', p_role);
  execute p_sql;
  get diagnostics n = row_count;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return 'OK:' || n;
exception when others then
  get stacked diagnostics d = pg_exception_detail;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return sqlstate || ':' || sqlerrm || '|' || coalesce(d, '');
end $$;
create or replace function as_owner(p_sql text) returns text language sql as $$ select as_role('authenticated', 'a1000000-0000-4000-8000-0000000000a1', p_sql) $$;
create or replace function as_ownerB(p_sql text) returns text language sql as $$ select as_role('authenticated', 'b1000000-0000-4000-8000-0000000000b1', p_sql) $$;
create or replace function as_srv(p_sql text) returns text language sql as $$ select as_role('service_role', null, p_sql) $$;
-- VOLATILE on purpose: a STABLE function would read the snapshot of the calling statement and miss the write made by as_role in the same SELECT
create or replace function tcol(p_col text) returns text language sql volatile as $$ select to_jsonb(t) ->> p_col from public.tenants t where id = 'a0000000-0000-4000-8000-00000000000a' $$;
create or replace function tcolB(p_col text) returns text language sql volatile as $$ select to_jsonb(t) ->> p_col from public.tenants t where id = 'b0000000-0000-4000-8000-00000000000b' $$;
create or replace function tlog() returns text language sql volatile as $$ select status from public.referral_platform_log limit 1 $$;
select tg_reset_fixture();
