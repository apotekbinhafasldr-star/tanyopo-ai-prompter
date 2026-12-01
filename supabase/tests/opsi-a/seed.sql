-- SYNTHETIC rows only (pola sama dengan supabase/tests/atomic-delete-draft/seed.sql cabang #212, ditambah baris untuk Opsi A).
-- Tenant A: Owner OA, Marketing MKA, produk PA, DRAFT M1 (+ channel C1, rekomendasi, konversi+atribusi). Tenant B: Owner OB, DRAFT M2.
insert into auth.users (id, email) values
  ('11111111-1111-4111-8111-111111111111', 'owner-a@example.invalid'),
  ('22222222-2222-4222-8222-222222222222', 'marketing-a@example.invalid'),
  ('33333333-3333-4333-8333-333333333333', 'owner-b@example.invalid');
insert into public.tenants (id, nama_usaha) values
  ('a0000000-0000-4000-8000-00000000000a', 'Tenant A'), ('b0000000-0000-4000-8000-00000000000b', 'Tenant B');
insert into public.user_profiles (id, tenant_id, nama, role) values
  ('11111111-1111-4111-8111-111111111111', 'a0000000-0000-4000-8000-00000000000a', 'Owner A', 'owner'),
  ('22222222-2222-4222-8222-222222222222', 'a0000000-0000-4000-8000-00000000000a', 'Marketing A', 'marketing'),
  ('33333333-3333-4333-8333-333333333333', 'b0000000-0000-4000-8000-00000000000b', 'Owner B', 'owner');
insert into public.prompter_products (id, tenant_id, name, product_type) values
  ('d0000000-0000-4000-8000-0000000000a1', 'a0000000-0000-4000-8000-00000000000a', 'Produk A', 'PHYSICAL_PRODUCT');
insert into public.prompter_master_campaigns (id, tenant_id, product_id, name, objective, channels, status, daily_budget, currency, ai_proposal) values
  ('c0000000-0000-4000-8000-0000000000a1', 'a0000000-0000-4000-8000-00000000000a', 'd0000000-0000-4000-8000-0000000000a1', 'Draft A',
   'INCREASE_SALES', array['FACEBOOK'], 'DRAFT', 100000, 'IDR', '{"headline":"H","primary_text":"P","cta":"Beli","purchase_destination":{"type":"NONE"}}'),
  ('c0000000-0000-4000-8000-0000000000b2', 'b0000000-0000-4000-8000-00000000000b', null, 'Draft B',
   'INCREASE_SALES', array['FACEBOOK'], 'DRAFT', 100000, 'IDR', '{"headline":"H","primary_text":"P","cta":"Beli","purchase_destination":{"type":"NONE"}}');
insert into public.prompter_channel_campaigns (id, tenant_id, master_campaign_id, channel, status, budget_percentage) values
  ('cc000000-0000-4000-8000-0000000000a1', 'a0000000-0000-4000-8000-00000000000a', 'c0000000-0000-4000-8000-0000000000a1', 'FACEBOOK', 'DRAFT', 100),
  ('cc000000-0000-4000-8000-0000000000b2', 'b0000000-0000-4000-8000-00000000000b', 'c0000000-0000-4000-8000-0000000000b2', 'FACEBOOK', 'DRAFT', 100);
insert into public.prompter_optimization_recommendations (tenant_id, master_campaign_id, recommendations) values
  ('a0000000-0000-4000-8000-00000000000a', 'c0000000-0000-4000-8000-0000000000a1', '[]'::jsonb);
insert into public.prompter_conversions (id, tenant_id, event_type, master_campaign_id) values
  ('e0000000-0000-4000-8000-0000000000a1', 'a0000000-0000-4000-8000-00000000000a', 'PURCHASE', 'c0000000-0000-4000-8000-0000000000a1');
insert into public.prompter_attributions (tenant_id, conversion_id, master_campaign_id, attribution_model, weight) values
  ('a0000000-0000-4000-8000-00000000000a', 'e0000000-0000-4000-8000-0000000000a1', 'c0000000-0000-4000-8000-0000000000a1', 'MANUAL', 100);
