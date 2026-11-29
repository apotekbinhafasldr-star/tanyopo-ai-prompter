-- Suite BASELINE: the database BEFORE the guard (= production today). The exploits are REAL on the model; this is the control that proves the
-- negative tests mean something (they would fail here). Prints PASS/FAIL lines. SYNTHETIC data, THROW-AWAY database.
\ir helpers.sql
select chk('B01 baseline: owner raises paket basic->pro', as_owner('update public.tenants set paket = ''pro'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('paket') = 'pro');
select tg_reset_fixture();
update public.tenants set telat_bayar_sejak = now() - interval '5 days' where id = :'A';
select chk('B02 baseline: owner nonaktif->aktif and clears telat_bayar_sejak', as_owner('update public.tenants set status_langganan = ''aktif'', telat_bayar_sejak = null where id = fn_current_tenant_id()') = 'OK:1'
  and tcol('status_langganan') = 'aktif' and tcol('telat_bayar_sejak') is null);
select chk('B03 baseline: owner writes saldo_dompet_referral = 999999', as_owner('update public.tenants set saldo_dompet_referral = 999999 where id = fn_current_tenant_id()') = 'OK:1' and tcol('saldo_dompet_referral')::numeric = 999999);
select chk('B04 baseline: owner extends langganan_berakhir_pada by a year', as_owner('update public.tenants set langganan_berakhir_pada = now() + interval ''1 year'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('langganan_berakhir_pada') is not null);
select tg_reset_fixture();
select chk('B05 baseline: referred owner B activates himself and mints commission for A (20000)', as_ownerB('update public.tenants set status_langganan = ''aktif'' where id = fn_current_tenant_id()') = 'OK:1' and tcol('saldo_dompet_referral')::numeric = 20000);
select tg_reset_fixture();
select chk('B06 baseline: no guard objects exist yet', to_regprocedure('public.fn_guard_tenants_protected_cols()') is null
  and not exists (select 1 from pg_trigger where tgrelid = 'public.tenants'::regclass and tgname = 'trg_aa_guard_tenants_protected'));
select case when ok then 'PASS ' else 'FAIL ' end || n from chk_r order by seq;
