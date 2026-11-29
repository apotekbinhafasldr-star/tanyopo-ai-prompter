-- Rollback untuk 20261128220000_prompter_approval_guard_v2.sql. Idempoten (aman diulang). Tidak menyentuh data baris.
-- DEFAULT AMAN = ROLLBACK DENGAN PENGUNCIAN. Melepas trigger, fungsi, indeks, dan kebijakan DELETE, dan SEKALIGUS mencabut INSERT/UPDATE/DELETE
-- dari authenticated dan anon (serta TRUNCATE/TRIGGER/REFERENCES). Tanpa trigger, hak tulis authenticated akan membuka kembali celah
-- manipulasi approval (status, context, decided_by), jadi tulis ditutup: SELECT tetap jalan (halaman dibaca), service_role tidak terpengaruh.
-- Kolom guard_version DIPERTAHANKAN (tanpa kehilangan data; nilainya tak dapat dipalsukan karena authenticated tidak bisa menulis).
-- DAMPAK: selama terkunci, pengajuan/keputusan/pembatalan approval dari aplikasi gagal (fail-closed, aplikasi menampilkan pesan terkunci);
--         launch menolak approval tanpa guard_version = 2.
-- PROSEDUR PEMULIHAN AMAN: (1) PILIHAN UTAMA: terapkan ulang 20261128220000_prompter_approval_guard_v2.sql (idempoten; memasang trigger LALU
--   membuka tulis authenticated; baris tidak berubah). (2) DARURAT, hanya dengan keputusan pemilik sistem sadar akan kerentanan:
--   ...down-reopen-grants.sql (mengembalikan hak tepat seperti sebelum migrasi, TANPA pagar). Tidak pernah otomatis.
-- Baris yang sudah memuat context.guard atau guard_version tetap sah dibaca. Kebijakan SELECT/INSERT/UPDATE lama tidak diubah.
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

drop trigger if exists prompter_approvals_guard_insert_trg on public.prompter_approvals;
drop trigger if exists prompter_approvals_guard_update_trg on public.prompter_approvals;
drop trigger if exists prompter_approvals_guard_delete_trg on public.prompter_approvals;

drop function if exists public.prompter_approvals_guard_insert();
drop function if exists public.prompter_approvals_guard_update();
drop function if exists public.prompter_approvals_guard_delete();
drop function if exists public.prompter_approval_destination_snapshot(jsonb, jsonb);
drop function if exists public.prompter_copy_fingerprint_v2(jsonb);

drop index if exists public.prompter_approvals_one_active_launch;
drop policy if exists "Pengaju mencabut approval PENDING sendiri" on public.prompter_approvals;

revoke insert, update, delete, truncate, trigger, references on table public.prompter_approvals from public, anon, authenticated;

-- Kunci TUNTAS, bukan hanya untuk nama role yang dikenal: REVOKE di atas tidak menyentuh (a) role induk yang diwarisi anon/authenticated,
-- (b) role anak atau anggota, (c) hak yang diberikan oleh pemberi hak LAIN (WITH GRANT OPTION), (d) hak kolom milik role yang tidak punya hak tabel.
-- Maka semua grantee (tabel dan kolom, termasuk PUBLIC) selain pemilik dan role server tepercaya dicabut tulisnya dengan CASCADE (REVOKE tingkat tabel
-- juga mencabut hak kolom yang sama). Yang dicabut dicatat lewat NOTICE agar dapat dipulihkan manual bila memang sah. Terakhir, rollback MEMERIKSA hasilnya
-- (hak efektif tabel dan kolom semua role non-tepercaya, termasuk lewat keanggotaan); bila masih ada hak tulis, rollback GAGAL dan batal seluruhnya
-- (transaksi), sehingga guard tetap terpasang, bukan setengah terlepas.
do $lockdown$
declare
  v_owner name;
  v_rel regclass := 'public.prompter_approvals'::regclass;
  g record;
  v_bad text;
begin
  select pg_get_userbyid(c.relowner) into v_owner from pg_class c where c.oid = v_rel;

  for g in
    select distinct x.grantee,
           case when x.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(x.grantee)) end as role_sql,
           case when x.grantee = 0 then 'PUBLIC' else pg_get_userbyid(x.grantee) end as role_label
      from (
        select (aclexplode(c.relacl)).grantee as grantee from pg_class c where c.oid = v_rel and c.relacl is not null
        union
        select (aclexplode(a.attacl)).grantee from pg_attribute a where a.attrelid = v_rel and a.attacl is not null
      ) x
     where x.grantee = 0 or pg_get_userbyid(x.grantee) not in (v_owner::text, 'postgres', 'supabase_admin', 'service_role')
  loop
    execute format('revoke insert, update, delete, truncate, trigger, references on table public.prompter_approvals from %s cascade', g.role_sql);
    raise notice 'prompter_approvals lockdown: write rights revoked from %', g.role_label;
  end loop;

  -- verification: no non-trusted role may keep an effective write right (table or any column), whether direct, via PUBLIC or via membership
  select string_agg(r.rolname || ':' || p.priv, ', ') into v_bad
    from pg_roles r
    cross join unnest(array['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) as p(priv)
   where not r.rolsuper and not r.rolbypassrls
     and r.rolname not in (v_owner::text, 'postgres', 'supabase_admin', 'service_role')
     and r.rolname !~ '^pg_'
     and not pg_has_role(r.oid, (select c.relowner from pg_class c where c.oid = v_rel), 'USAGE')
     and not (exists (select 1 from pg_roles s where s.rolname = 'service_role') and pg_has_role(r.oid, (select s.oid from pg_roles s where s.rolname = 'service_role'), 'USAGE'))
     and (has_table_privilege(r.oid, v_rel, p.priv)
          or (p.priv in ('INSERT', 'UPDATE')
              and exists (select 1 from pg_attribute a where a.attrelid = v_rel and a.attnum > 0 and not a.attisdropped and has_column_privilege(r.oid, v_rel, a.attnum, p.priv))));
  if v_bad is not null then
    raise exception 'rollback ditolak: hak tulis efektif masih tersisa pada prompter_approvals untuk: %', v_bad using errcode = '42501';
  end if;
end
$lockdown$;

commit;
