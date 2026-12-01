-- LINOE L1-B ROLLBACK (policy saja): turunan .down.sql 20261126100000 (md5 066046a6cb22eafcffa858f4f7d85ac1) TANPA flag bucket.
-- Mengembalikan policy FOR ALL Phase 1 dan menghapus empat policy L1. Flag public bucket dibalik TERPISAH lewat Dashboard.
begin;

set local lock_timeout = '3s';
set local statement_timeout = '10s';

drop policy if exists "Tenant baca file marketing miliknya sendiri" on storage.objects;
drop policy if exists "Tenant unggah file product-media miliknya sendiri" on storage.objects;
drop policy if exists "Tenant ubah file product-media miliknya sendiri" on storage.objects;
drop policy if exists "Tenant hapus file product-media miliknya sendiri" on storage.objects;

-- (L1-B) blok flag bucket DIHAPUS: bila flag bucket sudah diubah lewat Dashboard, kembalikan lewat Dashboard (langkah L1-B2R).

drop policy if exists "Tenant kelola file marketing miliknya sendiri" on storage.objects;
create policy "Tenant kelola file marketing miliknya sendiri"
  on storage.objects for all
  using (
    bucket_id in ('product-media', 'creative-assets', 'brand-assets', 'generated-content')
    and (storage.foldername(name))[1] = public.fn_current_tenant_id()::text
  )
  with check (
    bucket_id in ('product-media', 'creative-assets', 'brand-assets', 'generated-content')
    and (storage.foldername(name))[1] = public.fn_current_tenant_id()::text
  );

commit;
