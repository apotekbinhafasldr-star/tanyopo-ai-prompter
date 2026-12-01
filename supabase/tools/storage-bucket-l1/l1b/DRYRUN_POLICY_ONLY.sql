-- LINOE L1-B DRYRUN (policy saja, diakhiri ROLLBACK): turunan migrasi 20261126100000 (md5 0865a3b51e31dd94861c9db2be8b2d06) TANPA perubahan baris bucket.
-- Alasan: dokumentasi Supabase mendukung policy storage lewat SQL (Storage Quickstart, Access Control); mengubah baris
-- bucket lewat UPDATE SQL tidak terdokumentasi eksplisit, jadi flag public diubah lewat Dashboard (langkah L1-B2).
-- Guard sidik bucket dan hitungan objek tetap ada. Error di mana pun = tidak ada perubahan.
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

do $$
declare
  v_reserved constant text[] := array['creative-assets', 'brand-assets', 'generated-content'];
  v_ref record;
  v_count bigint;
begin
  for v_ref in select * from (values
      ('creative-assets', 104857600::bigint, array['image/jpeg', 'image/png', 'image/webp', 'video/mp4', 'video/quicktime']::text[]),
      ('brand-assets', 5242880::bigint, array['image/jpeg', 'image/png', 'image/webp', 'image/svg+xml']::text[]),
      ('generated-content', 104857600::bigint, array['image/jpeg', 'image/png', 'image/webp', 'video/mp4']::text[])
    ) as t(id, lim, mimes) loop
    if exists (select 1 from storage.buckets b where b.id = v_ref.id) then
      if not exists (
        select 1 from storage.buckets b
        where b.id = v_ref.id
        and b.file_size_limit is not distinct from v_ref.lim
        and coalesce(b.allowed_mime_types @> v_ref.mimes and b.allowed_mime_types <@ v_ref.mimes, false)
        and (to_jsonb(b) ->> 'owner') is null and (to_jsonb(b) ->> 'owner_id') is null
      ) then
        raise exception 'L1 BERHENTI: bucket % tidak cocok sidik Phase 1 LINOE (batas/mime/owner berbeda); bukan terbukti milik LINOE. Tidak ada yang diubah.', v_ref.id
          using errcode = 'P0001';
      end if;
    else
      raise notice 'L1: bucket % tidak ada, dilewati', v_ref.id;
    end if;
  end loop;

  select count(*) into v_count from storage.objects where bucket_id = any (v_reserved);
  if v_count > 0 then
    raise exception 'L1 BERHENTI: % objek ada di bucket cadangan (creative-assets/brand-assets/generated-content). Tidak ada yang diubah. Jalur C (karantina/hapus) butuh persetujuan khusus per kelas dan jumlah.', v_count
      using errcode = 'P0001';
  end if;
end
$$;

drop policy if exists "Tenant kelola file marketing miliknya sendiri" on storage.objects;

do $$
declare
  v_reserved constant text[] := array['creative-assets', 'brand-assets', 'generated-content'];
  v_ref record;
  v_count bigint;
begin
  select count(*) into v_count from storage.objects where bucket_id = any (v_reserved);
  if v_count > 0 then
    raise exception 'L1 BERHENTI: % objek muncul di bucket cadangan selama migrasi. Semua perubahan dibatalkan.', v_count
      using errcode = 'P0001';
  end if;

  -- (L1-B) blok pengubah flag public bucket DIHAPUS: flag diubah lewat Dashboard Storage (langkah L1-B2).
end
$$;

drop policy if exists "Tenant baca file marketing miliknya sendiri" on storage.objects;
create policy "Tenant baca file marketing miliknya sendiri"
  on storage.objects for select
  using (
    bucket_id in ('product-media', 'creative-assets', 'brand-assets', 'generated-content')
    and (storage.foldername(name))[1] = public.fn_current_tenant_id()::text
  );

drop policy if exists "Tenant unggah file product-media miliknya sendiri" on storage.objects;
create policy "Tenant unggah file product-media miliknya sendiri"
  on storage.objects for insert
  with check (
    bucket_id = 'product-media'
    and (storage.foldername(name))[1] = public.fn_current_tenant_id()::text
  );

drop policy if exists "Tenant ubah file product-media miliknya sendiri" on storage.objects;
create policy "Tenant ubah file product-media miliknya sendiri"
  on storage.objects for update
  using (
    bucket_id = 'product-media'
    and (storage.foldername(name))[1] = public.fn_current_tenant_id()::text
  )
  with check (
    bucket_id = 'product-media'
    and (storage.foldername(name))[1] = public.fn_current_tenant_id()::text
  );

drop policy if exists "Tenant hapus file product-media miliknya sendiri" on storage.objects;
create policy "Tenant hapus file product-media miliknya sendiri"
  on storage.objects for delete
  using (
    bucket_id = 'product-media'
    and (storage.foldername(name))[1] = public.fn_current_tenant_id()::text
  );


do $$
declare v_lama int; v_baru int;
begin
  select count(*) into v_lama from pg_policies where schemaname='storage' and tablename='objects' and policyname='Tenant kelola file marketing miliknya sendiri';
  select count(*) into v_baru from pg_policies where schemaname='storage' and tablename='objects' and policyname in ('Tenant baca file marketing miliknya sendiri','Tenant unggah file product-media miliknya sendiri','Tenant ubah file product-media miliknya sendiri','Tenant hapus file product-media miliknya sendiri');
  if v_lama <> 0 or v_baru <> 4 then raise exception 'GLADI GAGAL: lama=% baru=% (harapan 0/4)', v_lama, v_baru; end if;
end $$;

rollback;

select 'GLADI-L1B-SELESAI-DIBATALKAN' as hasil,
  'lama=' || (select count(*) from pg_policies where schemaname='storage' and tablename='objects' and policyname='Tenant kelola file marketing miliknya sendiri')
  || '; baru=' || (select count(*) from pg_policies where schemaname='storage' and tablename='objects' and policyname in ('Tenant baca file marketing miliknya sendiri','Tenant unggah file product-media miliknya sendiri','Tenant ubah file product-media miliknya sendiri','Tenant hapus file product-media miliknya sendiri'))
  || '; publik_cadangan=' || (select count(*) from storage.buckets where id in ('creative-assets','brand-assets','generated-content') and public) as keadaan;
