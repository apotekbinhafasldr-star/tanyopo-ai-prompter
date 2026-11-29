-- Suite OBSERVE: guard installed with v_enforce = false. Nothing is refused (the exploits still work: that is the OBSERVE contract); the WARNING text
-- is asserted by run-local.sh (a WARNING is not visible inside plpgsql). SYNTHETIC data, THROW-AWAY database.
\ir helpers.sql
select chk('O01 observe: owner changes paket and the write goes through', as_owner('update public.tenants set paket = ''plus'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('paket') = 'plus');
select chk('O02 observe: owner changes nama_usaha (class 1)', as_owner('update public.tenants set nama_usaha = ''A2'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('nama_usaha') = 'A2');
select chk('O03 observe: owner writes saldo_dompet_referral and it goes through (still open, by design, until ENFORCE)', as_owner('update public.tenants set saldo_dompet_referral = 5 where id = fn_current_tenant_id()') = 'OK:1' and tcol('saldo_dompet_referral')::numeric = 5);
select tg_reset_fixture();
select chk('O04 observe: referred owner B self-activation still mints the commission (exploit open until ENFORCE)', as_ownerB('update public.tenants set status_langganan = ''aktif'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('saldo_dompet_referral')::numeric = 20000);
select tg_reset_fixture();
select chk('P01 observe: service_role writes status_langganan and telat_bayar_sejak', as_srv('update public.tenants set status_langganan = ''telat_bayar'', telat_bayar_sejak = now() where id = ''a0000000-0000-4000-8000-00000000000a''') = 'OK:1' and tcol('status_langganan') = 'telat_bayar');
select tg_reset_fixture();
select chk('O05 observe: the guard is in OBSERVE mode', (select prosrc ~ 'v_enforce constant boolean := false;' from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace));
select tg_reset_fixture();
select case when ok then 'PASS ' else 'FAIL ' end || n from chk_r order by seq;
