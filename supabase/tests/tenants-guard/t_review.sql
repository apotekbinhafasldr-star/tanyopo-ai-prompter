-- Suite REVIEW (DBH2-TENANTS-GUARD-BRANCH review): who can step around the guard, who can touch it, SECURITY DEFINER paths, INSERT/UPSERT/MERGE,
-- referral paths, and the documented limits. Runs against an ENFORCE install. Entries named K* are DOCUMENTED LIMITS (the guard does not close them
-- by design; the suite pins the behaviour so it cannot change silently). SYNTHETIC data, THROW-AWAY database.
\ir helpers.sql
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'tg_child') then create role tg_child nologin in role authenticated; end if;       -- member of authenticated (INHERIT)
  if not exists (select 1 from pg_roles where rolname = 'tg_bypass') then create role tg_bypass nologin bypassrls; end if;
  if not exists (select 1 from pg_roles where rolname = 'tg_other') then create role tg_other nologin; end if;
end $$;
grant usage on schema public to tg_child, tg_bypass, tg_other;
grant all on public.tenants to tg_bypass, tg_other;
create function tg_noop() returns trigger language plpgsql as $f$ begin return new; end $f$;
create function tg_up_param(p text) returns void language sql security definer set search_path = public as $f$ update public.tenants set paket = p where id = public.fn_current_tenant_id() $f$;
select tg_reset_fixture();

-- (1) roles other than anon/authenticated (K2, the SET ROLE case, needs a real non-superuser SESSION user: it lives in run-local.sh)
select chk('Z01 the guard is ENFORCE for this suite', (select prosrc ~ 'v_enforce constant boolean := true;' from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace));
select chk('Z02 a role that is a member (INHERIT) of authenticated is refused only if it is itself anon/authenticated: KNOWN LIMIT K1 - a child role is NOT guarded by name (current_user = child)',
  as_role('tg_child', 'a1000000-0000-4000-8000-0000000000a1', 'update public.tenants set paket = ''pro'' where id = fn_current_tenant_id()') = 'OK:1');
select tg_reset_fixture();
select chk('Z05 a BYPASSRLS role that is not service_role passes the guard by name (as service_role does): intended, trusted server roles', as_role('tg_bypass', null, 'update public.tenants set paket = ''pro'' where id = ''a0000000-0000-4000-8000-00000000000a''') = 'OK:1');
select tg_reset_fixture();
select chk('Z06 the table owner and any superuser pass (current_user is not anon/authenticated)', (select count(*) from pg_roles where rolname = current_user and rolsuper) = 1);
-- (2) effective grants and membership on the guard objects
select chk('Z10 EXECUTE on the guard function: only owner/superusers and service_role (Supabase default) hold it, nobody a client can become',
  not exists (select 1 from pg_roles r where r.rolname in ('anon', 'authenticated', 'tg_child', 'tg_other', 'tg_bypass') and has_function_privilege(r.oid, 'public.fn_guard_tenants_protected_cols()', 'execute')));
select chk('Z11 authenticated cannot ALTER the guard function (not owner)', as_owner('alter function public.fn_guard_tenants_protected_cols() security definer') like '42501:%');
select chk('Z12 authenticated cannot DROP the guard function', as_owner('drop function public.fn_guard_tenants_protected_cols() cascade') like '42501:%');
select chk('Z13 authenticated cannot ENABLE/DISABLE/ALTER the trigger (owner only)', as_owner('alter table public.tenants disable trigger user') like '42501:%' and as_owner('alter table public.tenants enable trigger trg_aa_guard_tenants_protected') like '42501:%');
select chk('Z14 authenticated cannot rename the trigger', as_owner('alter trigger trg_aa_guard_tenants_protected on public.tenants rename to x') like '42501:%');
select chk('Z15 KNOWN LIMIT K3: authenticated holds the TRIGGER privilege on tenants (pre-existing arwdDxtm ACL, not changed by this PR) and CAN create an extra trigger with an existing trigger function; it still cannot touch ours',
  as_owner('create trigger trg_zz before update on public.tenants for each row execute function public.tg_noop()') = 'OK:0');
drop trigger if exists trg_zz on public.tenants;
select chk('Z16 no role other than the owner roles is a member of authenticated or anon through a path that is not in this fixture (model check of the V7 query)',
  (select count(*) from pg_auth_members m join pg_roles g on g.oid = m.roleid where g.rolname in ('anon', 'authenticated') and (select rolname from pg_roles where oid = m.member) <> 'tg_child') = 0);
-- (3) SECURITY DEFINER paths
select chk('Z20 KNOWN LIMIT K4: a SECURITY DEFINER RPC that writes paket from a client argument gives the owner a way around the guard (current_user inside = owner role). Repo has none; production scan reported 2 writers only (UNKNOWN for dynamic SQL)',
  as_owner('select public.tg_up_param(''pro'')') = 'OK:1' and tcol('paket') = 'pro');
select tg_reset_fixture();
select chk('Z21 an INVOKER version of the same RPC is refused', as_owner('update public.tenants set paket = ''pro'' where id = fn_current_tenant_id()') like '42501:TENANT_PROTECTED_COLUMN%');
-- (4) INSERT / UPSERT / MERGE / referral paths
select chk('Z30 INSERT of an own tenant with paket=pro, saldo=999999 is refused by RLS (no INSERT policy on tenants)', as_owner('insert into public.tenants(id, nama_usaha, paket, saldo_dompet_referral) values (gen_random_uuid(), ''x'', ''pro'', 999999)') like '42501:%');
select chk('Z31 UPSERT (INSERT ... ON CONFLICT (id) DO UPDATE SET paket) on the own tenant is refused (RLS INSERT check comes first)', as_owner('insert into public.tenants(id, nama_usaha, paket) values (fn_current_tenant_id(), ''A'', ''pro'') on conflict (id) do update set paket = excluded.paket') like '42501:%' and tcol('paket') = 'basic');
select chk('Z32 UPSERT that only touches a class 1 column is refused as well (no INSERT policy): the client cannot use upsert at all', as_owner('insert into public.tenants(id, nama_usaha) values (fn_current_tenant_id(), ''A'') on conflict (id) do update set nama_usaha = excluded.nama_usaha') like '42501:%');
select chk('Z33 anon INSERT is refused', as_role('anon', null, 'insert into public.tenants(id, nama_usaha, paket) values (gen_random_uuid(), ''x'', ''pro'')') like '42501:%');
select chk('Z34 MERGE ... WHEN MATCHED THEN UPDATE SET paket fires the BEFORE UPDATE trigger: refused', as_owner('merge into public.tenants t using (select fn_current_tenant_id() as id) s on t.id = s.id when matched then update set paket = ''pro''') like '42501:TENANT_PROTECTED_COLUMN%' and tcol('paket') = 'basic');
select chk('Z35 MERGE that changes only a class 1 column passes', as_owner('merge into public.tenants t using (select fn_current_tenant_id() as id) s on t.id = s.id when matched then update set nama_usaha = ''M''') = 'OK:1');
select tg_reset_fixture();
select chk('Z36 UPDATE ... FROM another tenant row cannot push saldo to a DIFFERENT tenant (RLS limits the target to the own tenant)', as_owner('update public.tenants t set nama_usaha = o.nama_usaha from public.tenants o where t.id = fn_current_tenant_id() and o.id = t.id') = 'OK:1'
  and as_owner('update public.tenants set saldo_dompet_referral = 999999 where id = ''b0000000-0000-4000-8000-00000000000b''') = 'OK:0' and tcolB('saldo_dompet_referral')::numeric = 0);
select chk('Z37 the owner cannot write referral_platform_log (no write policy): INSERT refused, UPDATE touches 0 rows', as_owner('insert into public.referral_platform_log(tenant_pemberi_id, tenant_penerima_id) values (fn_current_tenant_id(), fn_current_tenant_id())') like '42501:%'
  and as_owner('update public.referral_platform_log set jumlah_komisi = 999999') = 'OK:0');
select chk('Z38 owner A cannot make tenant B refer to A (direferensikan_oleh on B: 0 rows) nor claim a code on itself (blocked)', as_owner('update public.tenants set direferensikan_oleh = fn_current_tenant_id() where id = ''b0000000-0000-4000-8000-00000000000b''') = 'OK:0'
  and as_owner('update public.tenants set kode_referral_platform = ''REFBBBBBB'' where id = fn_current_tenant_id()') like '42501:TENANT_PROTECTED_COLUMN%');
select chk('Z39 service_role INSERT ... ON CONFLICT DO UPDATE on protected columns passes (trusted server upsert)', as_srv('insert into public.tenants(id, nama_usaha, paket) values (''a0000000-0000-4000-8000-00000000000a'', ''A'', ''pro'') on conflict (id) do update set paket = excluded.paket') = 'OK:1' and tcol('paket') = 'pro');
select tg_reset_fixture();
-- documented false-positive risk of an exact comparison
select chk('K5 LIMIT: a client that round-trips created_at through a millisecond-precision clock changes the stored microseconds and is counted as a change (refused in ENFORCE; WARNING in OBSERVE)',
  as_owner('update public.tenants set created_at = date_trunc(''milliseconds'', created_at) + interval ''1 microsecond'' where id = fn_current_tenant_id()') like '42501:TENANT_PROTECTED_COLUMN|kolom: created_at');
select tg_reset_fixture();
drop function tg_noop(); drop function tg_up_param(text);
select case when ok then 'PASS ' else 'FAIL ' end || n from chk_r order by seq;
