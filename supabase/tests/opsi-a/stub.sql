-- SALINAN (tanpa perubahan isi) dari supabase/tests/atomic-delete-draft/stub.sql di cabang feat/package-b-delete-draft-server
-- (diambil dengan git show 7949896:supabase/tests/atomic-delete-draft/stub.sql, 1 Des 2026) untuk harness Opsi A.
-- LOCAL/CI-ONLY stub of the Supabase and sibling-product pieces the prompter migrations need (roles, auth, tenants, user_profiles,
-- fn_current_*, storage, cron). SYNTHETIC. Never run against Supabase. Every prompter_* table, function, policy and trigger used by the
-- Paket B tests comes from the REAL migrations in supabase/migrations (run-local.sh applies them in order on top of this stub).
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;
create schema if not exists auth;
create table if not exists auth.users (
  id uuid primary key default gen_random_uuid(), email text, email_confirmed_at timestamptz, banned_until timestamptz, deleted_at timestamptz
);
create or replace function auth.uid() returns uuid language sql stable as
$$ select nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', '')::uuid $$;
create or replace function auth.role() returns text language sql stable as
$$ select nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role' $$;
create or replace function auth.jwt() returns jsonb language sql stable as
$$ select coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb) $$;
grant usage on schema public, auth to anon, authenticated, service_role;
grant execute on all functions in schema auth to anon, authenticated, service_role;

-- Supabase hands every new public table/function to anon/authenticated/service_role by default privileges (production simulation).
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;

-- Shared identity layer (owned by UMKMpro in production; minimal shape).
create table public.tenants (id uuid primary key default gen_random_uuid(), nama_usaha text);
create table public.user_profiles (id uuid primary key, tenant_id uuid references public.tenants(id), nama text, role text);
create function public.fn_current_tenant_id() returns uuid language sql stable security definer set search_path = public as
$$ select tenant_id from public.user_profiles where id = auth.uid() $$;
create function public.fn_current_role() returns text language sql stable security definer set search_path = public as
$$ select role from public.user_profiles where id = auth.uid() $$;

-- storage (phase 1 inserts buckets and creates policies on storage.objects)
create schema if not exists storage;
create table storage.buckets (id text primary key, name text not null, public boolean default false, file_size_limit bigint,
  allowed_mime_types text[], created_at timestamptz default now(), updated_at timestamptz default now(), owner uuid);
create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text, name text, owner uuid,
  created_at timestamptz default now(), metadata jsonb);
alter table storage.objects enable row level security;
create function storage.foldername(name text) returns text[] language sql immutable as
$$ select (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'), 1) - 1] $$;
grant usage on schema storage to anon, authenticated, service_role;

-- pg_cron is not available here: the two cron migrations are applied with their CREATE EXTENSION line removed (run-local.sh).
create schema if not exists cron;
create function cron.schedule(text, text, text) returns bigint language sql as $$ select 1::bigint $$;
create function cron.unschedule(text) returns boolean language sql as $$ select true $$;
