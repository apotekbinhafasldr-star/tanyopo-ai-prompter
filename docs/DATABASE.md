# Database

## Why one shared Supabase project

Tanyopo AI Promoter deliberately does **not** provision its own Supabase project. It uses the existing project that already runs UMKMpro AI (`umkmpro-ai`, project ref `wjjyqovhmwenbcvbnkgx`). This was an explicit product decision, not a default:

- Auth identity (`auth.users`) and tenant identity (`public.tenants`, `public.user_profiles`) already exist for every UMKMpro AI business owner. Reusing them means a business owner has one account across both products, immediately, with no bridging work.
- Promoter still behaves as a fully isolated tenant of data: every table it owns is prefixed `prompter_` and scoped by `tenant_id`, enforced by Row Level Security — not by application-level filtering.

**Hard rule:** migrations in this repository are additive-only. They create new `prompter_*` tables, functions, and policies. They never `ALTER`, `DROP`, or rename anything owned by UMKMpro AI (its ~80 existing tables, its RLS policies, its trigger functions). If a future feature genuinely needs to change shared behavior, that's a cross-team decision, not something a Promoter migration does unilaterally.

## Tenancy model

Promoter does **not** introduce its own `organizations` / `organization_members` schema. It reuses UMKMpro AI's:

| Table | Owned by | Promoter's relationship |
|---|---|---|
| `auth.users` | Supabase Auth | Shared identity |
| `public.tenants` | UMKMpro AI | One row = one business. Promoter's `tenant_id` foreign keys point here. |
| `public.user_profiles` | UMKMpro AI | `id = auth.uid()`, `tenant_id`, `role`. A signup trigger (`handle_new_user`, owned by UMKMpro AI) auto-creates a `tenants` + `user_profiles` row for every new `auth.users` row, regardless of which app the signup came from. |

RLS on every `prompter_*` table uses UMKMpro AI's existing helper functions rather than redefining tenant-scoping logic:

- `public.fn_current_tenant_id()` — the caller's `tenant_id`
- `public.fn_current_role()` — the caller's `user_profiles.role` (`owner`, `apoteker`, `kasir`, `admin_gudang`, `hr`, `marketing` — a UMKMpro-defined CHECK constraint Promoter does not control; Promoter's own permission language, e.g. OWNER/ADMIN/MARKETER/STAFF/VIEWER, maps onto these values in application code rather than changing the constraint)

### Standalone (non-UMKMpro) users

A user who registers directly through Promoter (`/register`) still gets a `tenants` + `user_profiles` row via the same shared trigger — `jenis_usaha` is set to `"lainnya"` since it isn't a UMKMpro business type. Real marketing context (business category, what they sell, primary goal, tone of voice, etc.) is collected in `/onboarding` and stored in `prompter_brand_profiles`, which is entirely Promoter's own table.

### Data access boundary — UMKMpro's operational domain

The shared project's `public` schema has ~79 non-`prompter_` tables today (POS, inventory, HR, workshop, F&B, tax, payroll, ...) — all owned and evolved by UMKMpro AI. Promoter's access to that domain is deliberately narrow:

| UMKMpro domain | Example tables | Shared or private | Promoter's access |
|---|---|---|---|
| Identity | `auth.users` | Shared | Session only, via Supabase Auth — never read as a table |
| Tenant / membership | `tenants`, `user_profiles` | Shared | Read-only reference (`tenant_id` FK, `fn_current_tenant_id()`/`fn_current_role()`) — Promoter never writes to either |
| Product / inventory | `products` (UMKMpro's own, 36 columns), `product_batches`, `warehouses`, `warehouse_stock`, `inventory_movements`, `purchase_orders`, `stock_opname_*` | Private | **None.** Promoter never queries these directly. A product reaches Promoter only through the signed `/api/v1/integrations/umkmpro/products` API, landing in Promoter's own `prompter_products` (mirror) and `prompter_product_snapshots` (append-only history) — see below |
| Sales / orders | `transactions`, `transaction_items`, `online_orders`, `pesanan_meja`, `receivables` | Private | **None.** Conversion/revenue signal comes only through the explicit, signed `/api/v1/integrations/umkmpro/conversions` API into Promoter's own `prompter_conversions` — never a join or direct read |
| HR / operations | `employees`, `attendance`, `payroll_notes`, `kontrak_karyawan`, `leave_requests`, ... | Private | **None.** Not marketing-relevant; no Promoter code references these tables at all |

Verified for this correction: a repository-wide search for any `.from("<umkmpro-table>")` call outside the `prompter_` prefix, across `app/`, `features/`, `services/`, `lib/`, found none — every Promoter data access is either a `prompter_*` table, the shared `tenants`/`user_profiles` reference read, or the signed UMKMpro integration API. There is no `organizations`/`organization_members` table in this schema at all — `tenants` **is** the organization entity and `user_profiles` **is** the membership record (role + tenant_id), so "shared tenant model" here means literally the same two tables, not a lookalike duplicate.

## Phase 0 schema

Migration: `supabase/migrations/20260829080127_prompter_foundation_schema.sql` (+ a follow-up linter fix in `20260829080155_prompter_fix_function_search_path.sql`).

### `prompter_brand_profiles`

One row per tenant. The AI-context/brand profile described in the product spec's "Brand Profile" and onboarding sections — distinct from `public.tenants`, which is UMKMpro's own business record.

| Column | Type | Notes |
|---|---|---|
| `tenant_id` | `uuid` PK | `references public.tenants(id) on delete cascade` |
| `brand_name`, `business_description`, `what_do_you_sell` | `text` | |
| `business_category` | `text` | CHECK: `PHYSICAL_PRODUCT`, `SERVICE`, `APPLICATION`, `SUBSCRIPTION`, `DIGITAL_PRODUCT` |
| `primary_goal` | `text` | CHECK: `INCREASE_SALES`, `GET_LEADS`, `INCREASE_FOLLOWERS`, `BRAND_AWARENESS`, `WEBSITE_TRAFFIC`, `PROMOTE_APP` |
| `tone_of_voice`, `target_market`, `prohibited_claims` | `text` | |
| `default_language` | `text` | CHECK: `id`, `en`. Default `id`. |
| `default_currency` | `text` | Default `IDR` (ISO code, not hard-coded formatting) |
| `default_timezone` | `text` | Default `Asia/Jakarta` |
| `logo_url`, `website_url` | `text` | |
| `onboarding_completed` | `boolean` | Gates access to `/dashboard` — see `services/session.ts` |
| `onboarding_step` | `smallint` | |
| `created_at`, `updated_at` | `timestamptz` | `updated_at` maintained by trigger |

RLS: any tenant member can `SELECT`/`INSERT` their own tenant's row; only `owner`/`marketing` roles can `UPDATE` it.

### `prompter_automation_settings`

One row per tenant. Governs Manual / AI Assist / Autopilot mode and the emergency stop switch. Defaults are the safest possible state (`manual`, stop inactive, no autopilot budget). No code path is allowed to set `automation_mode = 'autopilot'` without an explicit user action — see [SECURITY.md](SECURITY.md).

RLS: same pattern as `prompter_brand_profiles` (tenant `SELECT`/`INSERT`, `owner`/`marketing` `UPDATE`).

### `prompter_audit_logs`

Application-level append-only (see the guarantees and limits below). `tenant_id`, `actor_user_id`, `action`, `resource_type`, `resource_id`, `before_data`/`after_data` (JSONB), `context` (JSONB), `created_at`. Indexed on `(tenant_id, created_at desc)` and `(resource_type, resource_id)`.

RLS: tenant members can `SELECT` and `INSERT` (as themselves — `actor_user_id` must be `auth.uid()` or `null`). **No `UPDATE`/`DELETE` policy exists on purpose**, so app users (`anon`/`authenticated`) cannot change or delete rows through the API.

What this does **not** guarantee (this table is not tamper-proof and must not be described as immutable):

- `service_role` bypasses RLS and can `UPDATE`/`DELETE` rows; the table owner and database superusers can as well.
- There is **no trigger** that rejects `UPDATE`/`DELETE`/`TRUNCATE` on this table (unlike `finance_audit_logs`, which has one — migration `20261027100000`).
- Rows are deleted together with their tenant (`tenant_id ... on delete cascade`).
- `context` is free-form JSONB and may contain personal data; there is no automatic anonymisation tool.

Status: a guard trigger for this table is a separate database package and **has not been done yet**. The comment in the old migration (`20260829080127`) saying "rows are immutable" is historical and inaccurate; migrations are not edited after the fact, so this document is the corrected statement.

## Phase 1 schema

Migration: `supabase/migrations/20260829092303_prompter_phase1_schema.sql`. Same additive-only rule as Phase 0. Write access (`INSERT`/`UPDATE`/`DELETE`) on every table below is restricted to `owner`/`marketing` roles (these actions create real AI cost or are marketing-facing changes); `SELECT` is open to any tenant member.

| Table | Purpose |
|---|---|
| `prompter_products` | Product/service/app/subscription catalog. `source_system`/`source_product_id` are reserved for the Phase 4 UMKMpro handoff — every Phase 1 row has `source_system = 'promoter'`. |
| `prompter_product_media` | Uploaded product images/videos; `storage_path` points into the `product-media` bucket. |
| `prompter_ai_jobs` | One row per AI generation call — `job_type`, `status` (`QUEUED`/`PROCESSING`/`COMPLETED`/`FAILED`), `model`, token counts, `estimated_cost`, `error`. Written by `services/ai-jobs.ts#runAiJob()`, never left stuck `QUEUED`. |
| `prompter_marketing_blueprints` | One row per product (`unique(product_id)`) — regenerating overwrites via upsert rather than versioning. |
| `prompter_master_campaigns` | Campaign draft from the Promote Wizard. Phase 1 only ever writes `status = 'DRAFT'`; `channels` records the user's *intent*, not a live platform connection. `ai_proposal` is the validated `CampaignProposalSchema` output stored as JSONB. |
| `prompter_content_items` | AI-generated content (`CAPTION`/`AD_COPY`/`BLOG`/`VIDEO_SCRIPT`). Phase 1 only ever writes `status = 'DRAFT'` — scheduling/publishing states exist in the CHECK constraint for forward-compatibility but aren't reachable yet. |

### Storage buckets

Also created in the Phase 1 migration, all public-read at creation (so they can be embedded in ad previews and social posts; the three reserved ones become private with L1, below) with object paths namespaced `{tenant_id}/...` and a `storage.objects` RLS policy restricting writes to the caller's own tenant folder:

| Bucket | Limit | Status |
|---|---|---|
| `product-media` | 100 MB, image/video | In use (product media upload) |
| `creative-assets` | 100 MB, image/video | Reserved — Phase 3+ |
| `brand-assets` | 5 MB, image/svg | Reserved — logo upload, not yet built |
| `generated-content` | 100 MB, image/video | Reserved — AI-generated creative, not yet built |

#### Paket 2 L1 (storage bucket hardening) — `20261126100000_prompter_storage_bucket_l1.sql`

**Draft, NOT applied to any database** (production needs a separate approval and a new package beside `p0-2`; see `docs/storage-bucket-l1/`). Once applied:

- The three reserved buckets (`creative-assets`, `brand-assets`, `generated-content`) become **private** (`public = false`), and only if they exist, hold **no objects**, and are **proven LINOE's** (size limit and mime list equal the Phase 1 literals, no owner); a same-named bucket that does not match aborts the migration. It runs in one explicit transaction (`begin; ... commit;`) with `lock_timeout` 3s / `statement_timeout` 10s, so run it off-peak; any object aborts the whole migration (Jalur C = quarantine/delete only with a special approval per class and count).
- The Phase 1 `FOR ALL` policy is replaced by four per-command policies: `SELECT` on the four LINOE buckets (own tenant folder), and `INSERT`/`UPDATE`/`DELETE` **only on `product-media`** (own tenant folder). `UPDATE` on `product-media` is kept deliberately in L1 (the code uses `upsert: false` and no update/move); closing it is L1b/L3.
- Only policies recognised by name are touched; policies of other products on the shared project are never dropped or changed. File size and mime limits are unchanged (L1b).
- **Not closed by L1:** a permissive write policy of another party on `storage.objects` that does not mention `bucket_id` still lets tenants write to the reserved buckets. `supabase/tools/storage-bucket-l1/PRECHECK.sql` (Q0) / `POSTCHECK.sql` (P9) detect it. See `docs/storage-bucket-l1/LAPORAN_RISIKO.md`.
- Rollback: `supabase/rollback/20261126100000_prompter_storage_bucket_l1.down.sql`; steps in `docs/storage-bucket-l1/ROLLBACK.md`. Evidence so far is SANDBOX (throw-away PostgreSQL with a stub `storage` schema), not REAL.

#### Paket 3 (consent evidence and audit guard) — `20261127100000_prompter_consent_audit_guard.sql`

**Draft, NOT applied to any database.** Adds six `prompter_*` tables (consent catalog, consent events, legal-document events, settings, purge runs, audit-guard state) and `fn_prompter_*` functions, and puts a guard on `prompter_audit_logs`: `UPDATE/DELETE/TRUNCATE` are revoked from `anon`, `authenticated` and `service_role`, and `BEFORE UPDATE/DELETE` (row) and `BEFORE TRUNCATE` (statement) triggers reject them. This is **not** an immutability claim: the table owner or a superuser can still disable the trigger or change grants; a tenant delete still cascades (the DELETE guard lets a row go only when its parent tenant row no longer exists). No FK to `auth.users` or `tenants`; those, `user_profiles`, `handle_new_user` and `fn_create_ai_job_if_entitled` are never touched (`tenants` is only read). Retention is a nullable parameter (no number) with operator-only dry-run-first functions. Enforcement flags default OFF. Details, order, rollback and the legal UNKNOWNs: `docs/CONSENT_AUDIT_GUARD.md`. Rollback: `supabase/rollback/20261127100000_prompter_consent_audit_guard.down.sql`.

## Phase 2 schema

Migration: `supabase/migrations/20260829095447_prompter_phase2_schema.sql`. Same additive-only rule as Phase 0/1.

| Table | Purpose | Write access |
|---|---|---|
| `prompter_budget_policies` | One row per tenant (lazily created via `services/budget-guard.ts#getOrCreateBudgetPolicy()`). Hard limits (`daily_limit`, `campaign_limit`) checked before a campaign can be submitted. | **Owner only** — financial governance, stricter than the owner/marketing pattern used elsewhere |
| `prompter_channel_campaigns` | Per-channel row under a master campaign (`unique(master_campaign_id, channel)`), materialized from the campaign's `channels` + the AI proposal's `budget_allocation`. `status` mirrors the parent master campaign. `external_campaign_id` stays `null` until a Phase 3+ connector actually creates the ad — nothing in this app writes a fake one. | owner/marketing |
| `prompter_approvals` | Approval Center queue. Phase 2 only creates `CAMPAIGN_LAUNCH` rows (`resource_type = 'prompter_master_campaigns'`); the other types in the CHECK constraint (`BUDGET_CHANGE`, `CAMPAIGN_SCALE`, `CONTENT_PUBLISH`, `AUTOPILOT_ACTION`) are forward-compatible reservations. | Insert: owner/marketing (`requested_by` must be the caller). **Decide (update): owner only** — enforced by RLS, not just the UI, giving a real separation of duties between who submits and who approves. |
| `prompter_marketing_metrics` | Normalized daily metrics per channel campaign (spend, impressions, reach, clicks, conversions, revenue, ...). Empty until a Phase 3+ connector syncs real platform data — `/analytics` reads this table and shows an honest empty state, never a fabricated number. | owner/marketing |
| `prompter_conversions` | Conversion events. Phase 2 supports manual entry only (`source` defaults to `'manual'`) via the Analytics page's "Catat Konversi" form — there's no ad-platform conversion API or UMKMpro bridge yet (Phase 4). | owner/marketing |
| `prompter_attributions` | Attribution schema (`LAST_CLICK`/`FIRST_CLICK`/`MANUAL`/`UMKMPRO_VERIFIED` models). Modeled now so a future attribution engine doesn't need a schema migration on launch day — **no code path writes to this table yet**. | owner/marketing |

### Approval Guard v2 (migration `20261128220000`, NOT applied until the Founder approves a production apply)

`prompter_approvals` gets database-side guards: INSERT only creates `PENDING` rows (tenant, requester and, for `CAMPAIGN_LAUNCH`, budget, destination snapshot and copy hash are rebuilt from the campaign row), UPDATE may only change `status`/`reason` (PENDING to APPROVED/REJECTED/EXPIRED, APPROVED to EXPIRED, Owner only, `decided_by` filled by the database, APPROVED only for the copy that was submitted), DELETE only removes the requester's own PENDING row, one active (PENDING/APPROVED) `CAMPAIGN_LAUNCH` per campaign, and TRUNCATE/TRIGGER/REFERENCES are revoked from `anon`/`authenticated`. The copy hash is `prompter_copy_fingerprint_v2` (netstring of UTF-8 byte lengths, built-in sha256), identical to `copyFingerprintV2` in `lib/campaigns/copy-guard.ts`. The launch accepts only a version 2 snapshot; approvals made before this change are never upgraded and are refused at launch. Deploy the application first, then the migration. Tests: `supabase/tests/approval-guard/`.

### DBH2 tenants guard (migration `20261129160000`, OBSERVE; NOT applied until the Founder approves a production apply)

`public.tenants` is shared by LINOE, UMKMpro and PUBLOE. Its owner UPDATE policy has no column limit, so an owner could change `paket`, `status_langganan`, `telat_bayar_sejak`, `langganan_berakhir_pada`, `saldo_dompet_referral` and trigger referral commissions. The migration adds one `BEFORE UPDATE` trigger (`trg_aa_guard_tenants_protected`, `ENABLE ALWAYS`) and one invoker function (`fn_guard_tenants_protected_cols`): only `anon` and `authenticated` are restricted; `service_role`, `postgres` and SECURITY DEFINER functions owned by `postgres` pass. Ten columns are protected (`id`, `created_at`, `paket`, `status_langganan`, `trial_berakhir_pada`, `langganan_berakhir_pada`, `telat_bayar_sejak`, `saldo_dompet_referral`, `kode_referral_platform`, `direferensikan_oleh`); the other 23 stay writable, and rewriting a protected value with the same value is a no-op. OBSERVE does NOT close S-1: while it is the active mode every exploit path stays open and is only logged; the gap closes only after ENFORCE is applied. The migration installs OBSERVE only (a `TENANTS_GUARD_OBSERVE` WARNING in the Postgres log, names and ids, no values). ENFORCE (`42501 TENANT_PROTECTED_COLUMN`) is the separate stage file `supabase/staged/20261129160000_tenants_protected_columns_guard/enforce.sql`, deliberately outside `supabase/migrations`, to be applied only after the observation period and the confirmation of the UMKMpro and PUBLOE owners. Preconditions: exactly 33 columns on `tenants` (a new column is not protected until it is classified). Rollback: `supabase/rollback/20261129160000_tenants_protected_columns_guard.down.sql` (full removal, no GRANT/REVOKE) or `.down-to-observe.sql`. Tests: `supabase/tests/tenants-guard/`.

### Campaign status machine (Phase 2)

```
DRAFT --submit (passes Budget Guard)--> AWAITING_APPROVAL --Owner approves--> SCHEDULED
  ^                                           |
  |___________Owner rejects, or submitter cancels___________|
```

As of Phase 2, `ACTIVE`, `PAUSED`, `COMPLETED`, `FAILED` exist in the CHECK constraint (both `prompter_master_campaigns.status` and `prompter_channel_campaigns.status`) for forward compatibility, but no code path sets them yet — those transitions require a real platform connector to confirm the campaign is actually live, per the product spec's status-transparency rule (never claim "berhasil tayang" without external confirmation). Phase 3 adds exactly one such path — see below.

## Phase 3 schema

Migrations: `supabase/migrations/20260829102304_prompter_phase3_schema.sql` and a small follow-up (`20260829102947_prompter_channel_campaigns_add_error.sql`, adds `prompter_channel_campaigns.error`). Same additive-only rule as Phase 0-2.

| Table | Purpose | Write access |
|---|---|---|
| `prompter_platform_capabilities` | Global connector capability registry (`platform` × `capability` → `enabled`/`requires_oauth`/`requires_approval`/`api_version`), not tenant-scoped. Seeded by the migration itself. | **None** — no INSERT/UPDATE/DELETE policy exists at all; a capability change is a new migration, never a runtime write. |
| `prompter_connected_accounts` | OAuth connection metadata per tenant per platform (`unique(tenant_id, platform)`) — external account id/name, `status`, `scopes`, `expires_at`. **Never the token.** A missing row means `NOT_CONNECTED`; a row is only ever written after a real OAuth callback succeeds. | Owner only |
| `prompter_oauth_credentials` | Encrypted tokens (`lib/crypto/token-cipher.ts`, AES-256-GCM). RLS enabled with **zero policies** — see [SECURITY.md](SECURITY.md) "OAuth token storage." Only the service-role client can touch this table. | Service-role only (no app-level policy) |

`platform` here (`META`/`TIKTOK`/`X`) names an OAuth connector/provider, deliberately distinct from the `Channel` enum used on campaigns/content (`FACEBOOK`/`INSTAGRAM`/`TIKTOK`/`X`/`SEO`) — a single Meta connection covers both the Facebook and Instagram channels, matching the Connection Center's one "Facebook & Instagram" card.

### The one path to `ACTIVE`

`features/campaigns/launch-actions.ts#launchChannelCampaignAction()` is the only code in this repository that sets `prompter_channel_campaigns.status = 'ACTIVE'` — and only after Meta's Graph API has confirmed the campaign, ad set, creative, and ad were all actually created. A failure at any step is stored in the new `error` column and the row's status becomes `FAILED` instead; nothing is left in an ambiguous or fabricated state.

## Phase 4 schema

Migration: `supabase/migrations/20260829104743_prompter_phase4_schema.sql`. Same additive-only rule as Phase 0-3.

| Table | Purpose | Write access |
|---|---|---|
| `prompter_product_snapshots` | Append-only historical snapshot of a product as UMKMpro AI reported it at sync time (product spec §48). A campaign built from a snapshot stays historically accurate even after the source product's price/stock later changes in UMKMpro — `linked_product_id` points at the live, mutable `prompter_products` mirror the rest of the app queries; the snapshot itself is never mutated. | Service-role only (no app-level INSERT/UPDATE/DELETE policy) |
| `prompter_promotion_handoffs` | One-time "🚀 PROMOSIKAN DENGAN AI" handoff (product spec §47). UMKMpro AI creates one via the signed API, then redirects its user to `/promote?handoff=<id>`; Promoter's own tenant-scoped RLS SELECT is what "validates this belongs to the visiting user's tenant" means — a handoff for a different tenant simply never comes back from the query a logged-in user's browser makes. `status` moves `PENDING` → `CONSUMED` when `/promote` resolves it, or `EXPIRED` after `expires_at` (30 minutes). `unique(tenant_id, source_system, idempotency_key)` makes a retried UMKMpro request safe. | Insert: service-role only. Update (marking consumed): any tenant member |
| `prompter_webhook_events` | Idempotent receipt log for the generic webhook endpoint (product spec §56-57). `unique(source_system, external_event_id)` makes redelivery a safe no-op — a duplicate insert is caught and the existing row's id is returned instead of erroring. This table is the audit trail for webhook deliveries; it does not drive any further automated processing today. | Service-role only |

Two existing tables also gained a Phase 4 column/constraint:

- `prompter_products` — `unique(tenant_id, source_system, source_product_id)`. Every `'promoter'`-sourced row keeps `source_product_id = null`, and Postgres treats multiple `NULL`s in a unique constraint as mutually non-conflicting, so this constraint only actually constrains `'umkmpro'`-sourced rows — exactly what makes `upsertProductFromUmkmpro()` (`services/umkmpro.ts`) a safe upsert rather than a duplicate-row risk on every re-sync.
- `prompter_conversions` — new `external_event_id` column plus `unique(tenant_id, source, external_event_id)`, same NULL-distinctness trick: Phase 2's manual entries (`external_event_id IS NULL`) never collide with each other or with UMKMpro-sourced rows.

### UMKMpro AI integration surface

`/api/v1/integrations/umkmpro/{products,promotions,conversions,webhooks}` — signed service-to-service routes, no Supabase user session involved. See [INTEGRATIONS.md](INTEGRATIONS.md) and [SECURITY.md](SECURITY.md) for the authentication design; `services/umkmpro.ts` is the data-access layer every route calls into.

## Phase 5 schema

Migration: `supabase/migrations/20260829110644_prompter_phase5_schema.sql`. Same additive-only rule as Phase 0-4. Write access on every new table follows the Phase 1 pattern (owner/marketing write, any tenant member read).

| Table | Purpose |
|---|---|
| `prompter_growth_goals` | One row per tenant per social platform (`unique(tenant_id, platform)`), upserted on edit — a follower target the business sets for itself. No automation ever writes to this table; it exists only to give a real, organic growth effort something to track against. |
| `prompter_follower_snapshots` | Manually-logged follower count history (`unique(tenant_id, platform, recorded_at)` — logging again for today's date corrects rather than duplicates). `source` is a CHECK-constrained `'manual'` today; kept as text rather than a boolean specifically so a future real follower-count API integration doesn't need a schema migration to add a new source value — it needs the actual API code first, which doesn't exist for any platform yet (Meta's Marketing API used elsewhere in this app is ads-only, not an organic-follower reader). |
| `prompter_seo_projects` | One row per website a tenant wants SEO help for. `target_keywords` is the user's own starting list, kept separate from the AI's own suggestions below so a regenerated recommendation never overwrites what the user typed. |
| `prompter_seo_recommendations` | One row per project (`unique(project_id)`, upserted on regenerate — same pattern as `prompter_marketing_blueprints`). AI-generated: summary, refined target keywords, on-page fixes, content plan. The AI has no way to actually crawl the target site — see [AI_SYSTEM.md](AI_SYSTEM.md) and [INTEGRATIONS.md](INTEGRATIONS.md) for how that limitation is surfaced honestly rather than presented as a real audit. |

Two existing tables also changed:

- `prompter_content_items` gained `scheduled_at timestamptz` (nullable) — the content calendar (`/content`, "Kalender" tab) groups items by this date. Setting it on a `DRAFT` item moves it to `SCHEDULED`; clearing it on a `SCHEDULED` item reverts it to `DRAFT` — see `features/content/actions.ts#scheduleContentAction()`.
- `prompter_ai_jobs.job_type`'s CHECK constraint gained `'SEO_RECOMMENDATIONS'`.

## Phase 7 schema

Migration: `supabase/migrations/20260829114414_prompter_phase7_schema.sql`. Same additive-only rule as Phase 0-6. Write access on every new table follows the Phase 1 pattern (owner/marketing write, any tenant member read), except where noted.

| Table | Purpose | Write access |
|---|---|---|
| `prompter_analytics_insights` | One row per tenant (PK `tenant_id`, upserted on regenerate — same pattern as `prompter_marketing_blueprints`). Analytics Agent output: `summary`, `trends`, `top_channel`, `underperforming_channels`, `risks`, plus `ai_job_id`/`model`. Generation refuses (no AI call, no row written) when the tenant has zero `prompter_marketing_metrics` and zero `prompter_conversions` rows. | owner/marketing |
| `prompter_optimization_recommendations` | One row per master campaign (`unique(master_campaign_id)`, upserted on regenerate). Optimization Agent output: `summary` plus a `recommendations` array (channel, `action_type`, `suggested_daily_budget`, `rationale`, `risk_level`), each reasoned from that channel's real spend/conversions/estimated marketing contribution, plus `ai_job_id`/`model`. Generation refuses when the campaign has no channel data. | owner/marketing |
| `prompter_autopilot_policies` | One row per tenant per `policy_type` (`AUTO_PAUSE_UNDERPERFORMING`/`AUTO_PROPOSE_BUDGET_REALLOCATION`). `enabled` gates whether a matching Optimization Agent recommendation is auto-routed to the Approval Center when `prompter_automation_settings.automation_mode = 'autopilot'` — it never gates execution itself, which always requires an Owner's Approve decision. | **Owner only** — same governance level as `prompter_budget_policies` |

One existing table also changed: `prompter_ai_jobs.job_type`'s CHECK constraint gained `'ANALYTICS_INSIGHT'` and `'OPTIMIZATION_RECOMMENDATION'`.

`prompter_approvals.approval_type = 'AUTOPILOT_ACTION'` rows (reserved since the Phase 2 migration, unused until now) are the first to actually be created in Phase 7 — `context` (JSONB) carries `source` (`'optimization_agent'` or `'autopilot_policy'`), `master_campaign_id`, `channel`, `action_type`, `suggested_daily_budget`, `rationale`, and `risk_level`, giving `/approvals` and `features/approvals/actions.ts#executeAutopilotAction()` everything needed to both display and execute the decision without a second lookup.

## Billing foundation (Final Production Completion pass)

| Table | Purpose | Write access |
|---|---|---|
| `prompter_subscriptions` | One row per tenant (PK `tenant_id`, lazily created as `FREE`/`ACTIVE` — same pattern as `prompter_budget_policies`). `billing_provider` and `success_fee_rate_bps` are both nullable and stay `null` until a real payment processor and commercial success-fee rate are chosen — no code path sets either today. See [ROADMAP.md](ROADMAP.md) "Billing foundation". | **Owner only** for updates; every tenant member can read their own tenant's row |

`prompter_attributions` (schema-only since Phase 2) is also now actually written to by `services/attribution.ts#recordSingleTouchAttribution()` — no schema change, just the first application code that populates it.

## Payment provider abstraction (Final Blocker Resolution pass)

| Table | Purpose | Write access |
|---|---|---|
| `prompter_invoices` | Per-tenant invoice records. `provider`/`external_invoice_id`/`amount` are all null until a real payment processor issues one — structure only, no fabricated data. Unique on `(provider, external_invoice_id)` for idempotent webhook redelivery once a provider exists. | Select-only from the app (tenant-scoped); every row is written by the service-role client from a verified payment-provider webhook, same pattern as `prompter_product_snapshots` |

See [INTEGRATIONS.md](INTEGRATIONS.md) "Payment provider architecture" for `lib/billing/payment-provider.ts`.

## Background job queue (Final Blocker Resolution pass)

| Table | Purpose | Write access |
|---|---|---|
| `prompter_jobs` | Provider-neutral background job queue (DB-backed default implementation). `job_type` covers `AI_GENERATION`/`CONTENT_GENERATION`/`CAMPAIGN_EXECUTION`/`ANALYTICS_SYNC`/`WEBHOOK_PROCESSING`/`SEO_JOB`/`OPTIMIZATION_JOB`/`EXTERNAL_API_RETRY`. Idempotent on `(tenant_id, job_type, idempotency_key)` when a key is given. No existing feature enqueues into this yet — see [INTEGRATIONS.md](INTEGRATIONS.md) "Background job architecture". | Select-only from the app (tenant-scoped); every write (enqueue/claim/complete/fail/cancel) goes through the service-role client (`services/jobs.ts`) |

Also added: `prompter_claim_next_job(p_job_types)`, a `SECURITY DEFINER` function that atomically claims one due `PENDING` job (`for update skip locked`) and marks it `RUNNING`. Unlike `fn_current_tenant_id()`/`fn_current_role()` (also `SECURITY DEFINER`, callable by any signed-in user because they only ever resolve the caller's own identity), this one can see across every tenant's jobs — so `EXECUTE` is explicitly revoked from `anon`/`authenticated` and granted only to `service_role`, rather than left at the Postgres default of `PUBLIC`. Verified live end-to-end before being relied on: enqueue → claim (status `PENDING`→`RUNNING`, `attempts` incremented) → a second claim attempt on the same job_type returns null (no double-claim) → complete → an idempotent re-insert on the same key raises `23505` as designed. Test data was deleted after verification.

## Architecture correction — AI Router usage-accounting columns

Migration: `supabase/migrations/20260829155306_prompter_ai_router_usage_columns.sql`. Not a new phase — a hardening pass that added the multi-provider AI Router (`lib/ai/router.ts`, see [AI_SYSTEM.md](AI_SYSTEM.md)). Same additive-only rule as every phase before it.

`prompter_ai_jobs` gained four nullable columns: `provider` (which AI provider — `"openai"`/`"anthropic"` — actually produced the result, set by the router, never guessed by feature code), `actor_user_id` (the user who triggered the generation, `references user_profiles(id) on delete set null`), `fallback_provider` (set only when the router's primary provider failed live and a configured fallback served the request instead — names the primary that failed), and `error_category` (a CHECK-constrained coarse failure category — `AUTH`/`RATE_LIMIT`/`CONNECTION`/`API`/`REFUSAL`/`INVALID_OUTPUT`/`CONFIG`/`UNKNOWN` — so AI usage accounting can query without parsing vendor-specific error text). No RLS change was needed — the existing Phase 1 policy (`for all`, owner/marketing, tenant-scoped) already covers these new columns at the row level.

## TypeScript types

`types/database.ts` is **hand-authored**, not the full `supabase gen types typescript` output. The shared project's full schema is ~80 UMKMpro-specific tables (POS, inventory, HR, workshop, F&B, ...) that this app never queries; importing all of it would make every Promoter file's types depend on a schema this codebase doesn't own. Instead, `types/database.ts` declares only the tables Promoter actually touches: the `prompter_*` tables plus a read-oriented slice of `tenants`/`user_profiles`.

**When adding a table or column Promoter depends on, update `types/database.ts` by hand alongside the migration.** If a future feature needs a genuinely broad read across UMKMpro's schema, that's a signal to reconsider the approach, not to switch wholesale to the generated file.

## Naming convention

Every table, function, and trigger this app introduces is prefixed `prompter_` (the one exception is calling UMKMpro's pre-existing `fn_current_tenant_id()`/`fn_current_role()` helpers directly, since duplicating them would just be two sources of truth for the same tenant check).

## Manual ad metrics (Winning Ads Phase 2B)

| Table | Purpose | Write access |
|---|---|---|
| `prompter_manual_ad_metrics` | Daily ad metrics (spend, impressions, clicks, conversions, revenue, currency) that an owner/marketing user **types in** for ads they run themselves outside LINOE, so the Ad Performance Verdict (`lib/ad-performance-verdict.ts`) can be computed without the Meta Ads API. One row per channel campaign per day (`unique (channel_campaign_id, metric_date)`). Data is **unverified**: the UI always labels it "Data input manual, belum diverifikasi platform". | **Owner/marketing** insert/update/delete; every tenant member can read their own tenant's rows |

Migration file: `supabase/migrations/20261018160000_prompter_manual_ad_metrics.sql` — **prepared for review, NOT applied to production.** Applying it needs separate Founder approval and a deliberate, reviewed step (never `supabase db push` on the shared project). Until it is applied the application fails closed: the campaign page shows "Fitur input metrik manual belum aktif" and offers no form and no verdict.

Design decisions (Founder-approved "Option B"):

- **Separate table, not `prompter_marketing_metrics`.** That table is written by the connector sync (`upsert` on the same `(channel_campaign_id, date)` key) and is summed by Budget Guard (`services/budget-guard.ts`, `features/campaigns/launch-actions.ts`), Optimization, Analytics and the products page. Mixing user-typed numbers into it would let a manual row be overwritten by a sync (or the reverse) and would let typed spend lower an enforcement limit. `prompter_manual_ad_metrics` is read only by `features/campaigns/manual-metrics-section.tsx`; `tests/unit/features/manual-metrics-separation.test.ts` fails if any other module starts reading it, and if any module other than the connector sync writes `prompter_marketing_metrics`.
- **Tenant integrity is enforced twice, in the database.** (1) RLS `WITH CHECK` on insert/update requires an existing `prompter_channel_campaigns` row with the same `tenant_id`, `master_campaign_id` and `channel`, and `external_campaign_id is null`. (2) A `BEFORE INSERT OR UPDATE` trigger (`fn_prompter_manual_ad_metrics_guard`, `SECURITY DEFINER`, pinned `search_path`) re-checks the same facts without depending on the caller's RLS view, rejects future dates, freezes identity columns on update and sets `entered_by` from `auth.uid()` (a client cannot forge it). Both layers hold for a client writing straight through the database API. `tests/integration/pg/c13-manual-ad-metrics.test.ts` proves each layer **alone** against real PostgreSQL 16 (RLS enforced via `SET ROLE authenticated`; the trigger is disabled for the RLS-only block).
- **Platform-linked channels are excluded.** A channel campaign that has an `external_campaign_id` (launched through LINOE) rejects manual inserts/updates so there is never a second source of truth; existing manual rows can still be deleted.
- **CHECK constraints** cover non-negative and capped money/counts, `clicks <= impressions`, `conversions <= clicks`, `revenue > 0` only with conversions, ISO-style currency and the paid-ad channel list (SEO excluded). The caps are mirrored in `schemas/manual-ad-metrics.ts` and a unit test pins the two together.
- **Currency** is taken from the master campaign on the server, never from the client. The verdict is withheld (not guessed) when row, campaign and product currencies are not identical.
- **Assumptions the verdict makes** (stated in the UI): one conversion = one unit sold, and the product's *current* price/HPP is used. An empty HPP never yields a winner/scale verdict.
- **Audit (atomic, database-side).** An `AFTER INSERT/UPDATE/DELETE` row trigger (`fn_prompter_manual_ad_metrics_audit`, `SECURITY DEFINER`, `search_path = pg_catalog, public`, execute revoked from clients) writes a `prompter_audit_logs` row (`manual_metrics.create|update|delete`, before/after data, actor = `auth.uid()`, tenant from the audited row) in the **same transaction** as the change. If the audit insert fails the change rolls back; if the change fails (CHECK, unique, RLS, guard) no audit row exists. Writes made straight through PostgREST are audited too, and the server actions write no audit rows themselves (no duplicates). The only tolerated audit failure is the tenant-cascade delete case (the tenant, hence the audit row's parent, is already gone). `TRUNCATE` and sessions with `session_replication_role = replica` are not audited; neither is available to `authenticated`.
- **Privileges.** Supabase default ACLs grant `anon`/`authenticated` every privilege (including `TRUNCATE`, `REFERENCES`, `TRIGGER`) on new tables; the migration revokes all from `public`, `anon` and `authenticated` and grants `authenticated` only `SELECT, INSERT, UPDATE, DELETE` (RLS decides the rest). `service_role` keeps its default access.

### Known gap on the older metrics table (documented, deliberately NOT changed by Phase 2B)

`prompter_marketing_metrics`'s `"Owner/marketing kelola marketing metrics"` policy is `FOR ALL` and its `WITH CHECK` only compares `tenant_id`. Consequences, all limited to a user's own tenant: (a) `master_campaign_id` / `channel_campaign_id` are not verified to belong to the tenant; (b) an owner/marketing user can write rows directly through the database API, bypassing the server action — including a negative `spend`, because the table has no CHECK constraints; (c) because Budget Guard sums that table for the monthly limit, a `marketing`-role user could lower the sum Budget Guard sees. This needs its own security-remediation change (CHECK constraints + an ownership-checked, owner-only or connector-only write policy); it was left untouched here on instruction.

## Migration history and the production ledger

The production ledger (`supabase_migrations.schema_migrations` on the shared project `wjjyqovhmwenbcvbnkgx`) is the source of truth for migration **versions**. Each file in `supabase/migrations/` is named with the version recorded in that ledger, followed by the ledger name.

- **R1 reconciliation (2026-10-10):** 10 files were renamed to their ledger versions (content unchanged) and two files that exist only in the ledger were added verbatim: `20260909164100_prompter_growth_recommendation_job_type.sql` and `20260910060428_revert_unused_growth_recommendation_job_type.sql` (the second reverts the first, so the net `prompter_ai_jobs.job_type` constraint has six values). No database change was made.
- **Track B (`20260913163600_prompter_track_b_meta_page_picker.sql`) is not applied to production.** It has no ledger entry and keeps its draft version. When it is approved it must be applied through a deliberate, reviewed step, and the file renamed to the version the ledger records.
- **Do not run `supabase db push` / `supabase migration up` against the shared project.** The migrations before `20260829` belong to UMKMpro AI, are not in this repository, and cannot be replayed from here. A schema built only from this directory needs the UMKMpro identity layer first (`public.tenants`, `public.user_profiles`, `public.fn_current_tenant_id()`, `public.fn_current_role()`, `auth.users`, `storage`, `pg_cron`).
- `tests/unit/migrations/migration-ledger-reconciliation.test.ts` pins the file names and SQL hashes of the reconciled migrations.

#### Paket 3 revisi (Owner consent + audit PII redaction) — `20261127110000_prompter_consent_owner_audit_redaction.sql`

**Draft, NOT applied to any database; additive on top of `20261127100000` (which is not edited so its package hash stays).** `CONNECT_*` consent is Owner-only and per tenant, validated inside the RPC (`fn_prompter_consent_set` 4-arg, `fn_prompter_consent_check_tenant`); `fn_prompter_record_signup_legal` accepts a NULL privacy version (DELIVERED only when the form sent the exact version); `prompter_consent_events.text_sha256`; and a narrow operator-only path (no GRANT, dry-run required, allowlist, count-only audit entries, nonce-gated guard) to redact PII keys in `prompter_audit_logs.before_data/after_data/context`, plus a read-only canary scan (prerequisite for Paket 4b-2). It only reads `user_profiles`/`tenants` and never touches finance/ledger/security audits, Emergency Stop, `budget_policies`, `automation_settings`, `auth.users` or other products' triggers. Details: `docs/CONSENT_AUDIT_GUARD.md` section 8. Rollback (run before the first one): `supabase/rollback/20261127110000_prompter_consent_owner_audit_redaction.down.sql`.
