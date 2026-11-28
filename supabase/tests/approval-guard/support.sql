-- SYNTHETIC stand-ins so the approvals migration can be exercised on a throw-away database. Nothing real.
-- Objects owned by sibling products (tenants, user_profiles, fn_current_*) are minimal copies of the shape used by the other harnesses;
-- prompter_approvals itself is NOT a copy: run-local.sh loads the REAL DDL and policies from the phase 2 migration.
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;
create schema if not exists auth;
create table if not exists auth.users (id uuid primary key default gen_random_uuid(), email text);
create or replace function auth.uid() returns uuid language sql stable as $$ select nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', '')::uuid $$;
grant usage on schema public, auth to anon, authenticated, service_role;

-- Production simulation (Supabase): the migrating role has DEFAULT PRIVILEGES that hand every new table and function to
-- anon/authenticated/service_role (preflight Q6: anon and authenticated hold ALL table rights on prompter_approvals).
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;

create table public.tenants (id uuid primary key default gen_random_uuid(), nama_usaha text);
create table public.user_profiles (id uuid primary key, tenant_id uuid references public.tenants(id), nama text, role text);
create function public.fn_current_tenant_id() returns uuid language sql stable security definer set search_path = public as $$ select tenant_id from public.user_profiles where id = auth.uid() $$;
create function public.fn_current_role() returns text language sql stable security definer set search_path = public as $$ select role from public.user_profiles where id = auth.uid() $$;

create table public.prompter_products (id uuid primary key default gen_random_uuid(), tenant_id uuid not null references public.tenants(id), website_url text);
create table public.prompter_brand_profiles (id uuid primary key default gen_random_uuid(), tenant_id uuid not null references public.tenants(id), website_url text);
-- columns of the real table that the guard reads (full shape in supabase/migrations/20260829092303_prompter_phase1_schema.sql)
create table public.prompter_master_campaigns (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  product_id uuid,
  name text not null default 'c',
  status text not null default 'DRAFT' check (status in ('DRAFT','AWAITING_APPROVAL','SCHEDULED','ACTIVE','PAUSED','COMPLETED','FAILED')),
  daily_budget numeric(14,2),
  total_budget numeric(14,2),
  ai_proposal jsonb
);
alter table public.prompter_master_campaigns enable row level security;
create policy "sel" on public.prompter_master_campaigns for select using (tenant_id = public.fn_current_tenant_id());
create policy "mod" on public.prompter_master_campaigns for all
  using (tenant_id = public.fn_current_tenant_id() and public.fn_current_role() in ('owner','marketing'))
  with check (tenant_id = public.fn_current_tenant_id() and public.fn_current_role() in ('owner','marketing'));
