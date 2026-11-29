-- Verifikasi BACA-SAJA sesudah apply (OBSERVE atau ENFORCE) untuk 20261129160000_tenants_protected_columns_guard. Hanya SELECT; tidak mengubah apa pun.
-- Aman dijalankan di SQL Editor dari HP. Harapan ada di komentar tiap query. Ulangi V5 mingguan (drift kolom).
-- V1 trigger: harapan 2 baris: trg_aa_guard_tenants_protected tgenabled='A' dan trg_proses_komisi_referral 'O'
select tgname, tgenabled from pg_trigger where tgrelid = 'public.tenants'::regclass and not tgisinternal order by 1;
-- V2 mode: false = OBSERVE (setelah migrasi), true = ENFORCE (setelah enforce.sql)
select prosrc ~ 'v_enforce constant boolean := true' as enforce from pg_proc where proname = 'fn_guard_tenants_protected_cols' and pronamespace = 'public'::regnamespace;
-- V3 EXECUTE tercabut: harapan false, false
select has_function_privilege('authenticated', 'public.fn_guard_tenants_protected_cols()', 'execute') as a, has_function_privilege('anon', 'public.fn_guard_tenants_protected_cols()', 'execute') as b;
-- V4 invarian kuota AI: harapan true (fungsi kuota TIDAK membaca tenants)
select not (prosrc ~* '\mtenants\M') as ai_quota_independent_of_tenants from pg_proc where proname = 'fn_create_ai_job_if_entitled' and pronamespace = 'public'::regnamespace;
-- V5 drift kolom: harapan 33
select count(*) as kolom_tenants from information_schema.columns where table_schema = 'public' and table_name = 'tenants';
-- V6 ACL/policy tabel tidak berubah: harapan relacl sama dengan baseline sebelum apply (postgres, anon, authenticated, service_role = arwdDxtm) dan jumlah policy sama (3)
select c.relacl::text as relacl, (select count(*) from pg_policy where polrelid = c.oid) as jumlah_policy from pg_class c where c.oid = 'public.tenants'::regclass;
-- V7 keanggotaan role (review DBH2): harapan anggota dari anon/authenticated hanya authenticator, postgres, supabase_admin (role server); BARIS LAIN = role anak yang
-- LOLOS guard karena current_user bukan anon/authenticated (celah K1). "induk dari" harus kosong (role induk istimewa yang bisa di-SET ROLE oleh session user).
select 'anggota dari ' || g.rolname as arah, m.rolname as role from pg_auth_members am join pg_roles g on g.oid = am.roleid join pg_roles m on m.oid = am.member where g.rolname in ('anon', 'authenticated')
union all select 'induk dari ' || m.rolname, g.rolname from pg_auth_members am join pg_roles g on g.oid = am.roleid join pg_roles m on m.oid = am.member where m.rolname in ('anon', 'authenticated') order by 1, 2;
-- V8 policy tabel: harapan TIDAK ADA policy INSERT ('a') atau ALL ('*') untuk tenants (guard hanya BEFORE UPDATE; INSERT ditutup oleh RLS tanpa policy INSERT)
select polname, polcmd::text as cmd, polroles::regrole[]::text as roles from pg_policy where polrelid = 'public.tenants'::regclass order by 1;
