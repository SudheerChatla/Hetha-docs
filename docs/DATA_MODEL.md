# Data Model — Shared Supabase Backend

Both `Hetha_app` and `Hetha_admin` read and write the **same Supabase Postgres
database**. This document is the canonical, human-readable reference for that
schema. It is the contract between the two clients — change it whenever you run
a migration.

**Source of truth.** The canonical, machine-generated snapshot lives at
[`docs/db/schema.sql`](./db/schema.sql). This document is the human-readable view
of it. To re-sync after a backend change, follow
[`docs/db/REFRESH.md`](./db/REFRESH.md).

- **Tables / columns / constraints — last synced 2026-06-01** against the live
  database (Supabase → Copy as SQL). Verified accurate, including the
  `subscriptions.label` column and the misspelled `delivary_*` columns.
- **Functions/RPCs, RLS policies, triggers, and pg_cron jobs are NOT yet
  verified** against the live DB — the sections below reflect the repo SQL and
  the change logs. Pull and confirm them via `REFRESH.md` (the table export
  used for the sync above does not include them).

**Dates and times are India time.** Postgres on Supabase runs in UTC.
- "Today" in SQL is always `internal.today_ist()`, never `CURRENT_DATE` or `now()::date`. Migration 043 removed the last four uses; the DB suite fails if one comes back.
- `date` columns (`delivery_date`, `start_date`, …) are India calendar days.
- Most `*_at` columns are `timestamp without time zone` holding **UTC** wall-clock time (`orders.placed_at`, `users.created_at`, …).
- The admin panel shows every date through `lib/format.ts` (`formatDate`, `formatDateTime`, `formatTime`), which reads those as UTC and displays them in Asia/Kolkata.
- The app uses `lib/utils/date_utils.dart`:
  - `nowInIndia()` / `todayInIndia()` for "today" and pickers, never `DateTime.now()`.
  - `parseServerTimestampToIndia()` for reading timestamps.
  - `nowForServer()` (UTC with `Z`) for writing a timestamp.
  - These match `DateTime.now()` on a phone set to India time, and keep India dates on a phone set to any other timezone.

**Repo SQL mirrors** (should match `docs/db/`):

- `Hetha_app/doc-schema/schema.sql` — table definitions (mirror)
- `Hetha_app/doc-schema/migrations/` — applied migration scripts (audit trail)
- `Hetha_admin/docs/schema.sql` — admin-side table mirror

> **Conventions used below:** PK = primary key, FK = foreign key. All `id`
> columns are `uuid DEFAULT gen_random_uuid()` unless noted. Timestamps are
> `timestamp without time zone` storing UTC (see the timezone note in
> [ARCHITECTURE.md](./ARCHITECTURE.md#7-cross-cutting-concerns)).

---

## 1. Domain map

```
                         ┌────────────┐
                         │   users    │  (mirrors auth.users; wallet_balance)
                         └─────┬──────┘
        ┌──────────────┬───────┼───────────────┬──────────────────┐
        ▼              ▼       ▼               ▼                  ▼
  ┌──────────┐  ┌───────────┐ ┌────────────┐ ┌───────────────┐ ┌──────────────────┐
  │addresses │  │cart_items │ │   orders   │ │ subscriptions │ │wallet_transactions│
  └──────────┘  └─────┬─────┘ └─────┬──────┘ └───────┬───────┘ └──────────────────┘
                      │             │                │
                      ▼             ▼                ▼
              ┌──────────────┐ ┌───────────┐ ┌──────────────────┐
              │product_      │ │order_items│ │subscription_items│
              │  variants    │ └───────────┘ └──────────────────┘
              └──────┬───────┘                       │
                     ▼                                ▼
              ┌──────────┐                  ┌──────────────────────────┐
              │ products │                  │ subscription_daily_orders │
              └────┬─────┘                  │  + _daily_order_items     │
                   ▼                        │  + subscription_pauses    │
              ┌──────────┐                  └──────────────────────────┘
              │categories│
              └──────────┘

  Delivery geography:  delivery_areas → delivery_routes, pincodes,
                       delivery_schedule_exceptions, delivery_charge_tiers
  Admin/RBAC:          roles → admin_users → admin_role_permissions,
                       admin_permissions, audit_logs
```

---

## 2. Identity & customers

### `users`
The application-level customer profile (the Supabase `auth.users` row is the
authentication identity; this is the business profile).

| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | matches the auth user id |
| `email` / `phone` | text UNIQUE | |
| `first_name`, `last_name` | text | |
| `wallet_balance` | numeric | `CHECK (>= 0)` — prepaid funds |
| `notifications_enabled` | boolean | push preference; enforced in `notificationService.sendNotification` |
| `is_adhoc` | boolean | true for staff-created ad-hoc customers |
| `created_at`, `updated_at` | timestamp | |

> **Dropped by migration `018`** (applied 2026-08-18): `area`, `pincode`,
> `dark_mode`, `language`. `area`/`pincode` were unvalidated denormalised copies
> that drifted from the customer's real addresses — a customer's serviceable
> area comes from their address pincode via `pincodes` → `delivery_areas`.
> `dark_mode`/`language` were write-only: no dark theme or localisation exists
> in the app.

### `addresses`
| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | |
| `user_id` | uuid FK → users | |
| `name`, `phone_number` | text | recipient |
| `address_line1` … `pincode` | text | `address_type` ∈ Home/Work/Family/Other |
| `is_default` | boolean | |
| `is_deleted` | boolean | soft delete |
| `route_id` | uuid FK → delivery_routes | **Migration 033.** Assigned by staff; the route must belong to the delivery area that serves the address's pincode. NULL = unassigned. |

> **Route per address (migration 033).** A delivery route is assigned to the
> *address*, not the subscription. All deliveries to that address (subscriptions
> and one-time orders) go via the same route. Staff assigns routes using
> `set_address_route`; customers cannot change it. The `guard_address_route`
> trigger enforces the constraint; if a customer moves their address to a
> different area, the route is silently unassigned so the app keeps working.

---

## 3. Catalog

### `categories`
`id`, `name`, `image_url`, `display_order`, `is_active`. The app shows active categories ordered by `display_order`, then name and ID for deterministic ties. Admin category reorder uses the permission-checked, atomic `reorder_categories(uuid[])` RPC (**migration 047**).

### `products`
| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | |
| `category_id` | uuid FK → categories | |
| `name`, `description`, `hsn_code` | text | `hsn_code` for tax/invoice |
| `in_stock`, `is_bestseller` | boolean | merchandising flags. `in_stock=false` = temporarily unavailable (still listed, can't be ordered). |
| `is_archived` | boolean NOT NULL | **Migration 028.** Retired product: hidden from every customer listing and refused by `internal.normalize_cart` (so no cart, order, subscription or day edit can include it). Kept instead of deleted so order history stays intact. Set via `set_product_archived`. |
| `is_local` | boolean | **deprecated** — kept in sync with `delivery_scope` for backward compat |
| `delivery_scope` | text NOT NULL | `'local'` or `'all_india'`. Determines geographic availability. `local` = only serviceable pincodes (i.e. pincodes in `delivery_areas`). `all_india` = ships anywhere. Enforced by `place_order`. |
| `is_default_sub`, `is_additional_sub` | boolean | subscription eligibility |

### `product_variants`
The sellable unit (a product has one or more variants).

| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | |
| `product_id` | uuid FK → products | |
| `label` | text | e.g. "500 ml", "1 kg" |
| `price` | numeric | |
| `weight_grams` | numeric | drives weight-based delivery charge |
| `is_preferred` | boolean | default-selected variant |
| `is_active` | boolean | |
| `free_delivery` | boolean NOT NULL | when true, variant is excluded from weight-based delivery charge calculation |

### `product_images`
`id`, `product_id` FK, `image_url`, `display_order`. Images live here, **not** on
`products` — join and sort by `display_order` to get the primary image.

---

## 4. Cart & orders

### `cart_items`
`id`, `user_id` FK, `variant_id` FK, `quantity` (`CHECK > 0`), `added_at`.

### `orders`
One-time purchases (distinct from subscription daily orders).

| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | |
| `order_number` | text UNIQUE | human-facing |
| `user_id` | uuid FK → users | |
| `address_snapshot_id` | uuid FK → addresses | |
| `status` | text | `payment_pending`, `placed`, `processing`, `shipped`, `out_for_delivery`, `delivered`, `cancelled` |
| `payment_method` | text | `wallet`, `razorpay`, `wallet_razorpay`, `cod` |
| `payment_status` | text | `pending`, `paid`, `failed`, `refunded` |
| `subtotal`, `delivery_charge`, `total` | numeric | |
| `wallet_amount_used`, `razorpay_amount` | numeric | split-payment breakdown |
| `razorpay_order_id`, `razorpay_payment_id` | text | |
| `payment_pending_expires_at` | timestamp | hold expiry |
| `snapshot_*` | text | name/phone/address copied at order time |
| `cancellation_reason`, `cancelled_by`, `cancelled_at` | | |
| `placed_at`, `updated_at`, `expected_delivery_date`, `delivery_time_slot` | | |
| `delivered_at` | timestamptz | **Migration 033.** When the order was recorded as delivered via `record_order_delivery`. |
| `tracking_info` | text | **Migration 033.** Optional delivery notes (set by `record_order_delivery`). |

> **Automatic delivery date (migration 033).** When a new order is inserted with
> `expected_delivery_date` NULL, the `set_order_delivery_date` trigger computes
> it from the area's delivery schedule: base = tomorrow (or day after if past the
> area's cutoff), then `internal.next_delivery_date` finds the next delivery day.

### `order_items`
`order_id` FK, `variant_id` FK, `product_name_snapshot`,
`variant_label_snapshot`, `unit_price`, `quantity` (`CHECK > 0`), `total_price`,
`delivered_qty` (**migration 033**: NULL = not recorded yet, CHECK >= 0).

> **Short delivery (migration 033).** `delivered_qty` records the actual quantity
> delivered. When less than `quantity`, the difference is refunded to the
> customer's wallet (for paid orders) via `record_order_delivery`. The order's
> `subtotal` / `total` remain unchanged (migration 012 invariants).

### `order_tracking`
Per-order shipping/tracking trail: `status`, `courier_service`, `awb_number`,
`lr_number`, `tracking_url`, `customer_message`, `updated_by`, `updated_at`,
`user_id`.

> **`user_id` (migration 035)** is a copy of the parent order's `user_id`, kept
> in step by triggers — any value a writer supplies is overwritten. It exists so
> the app's Realtime listener can filter `user_id=eq.<own id>`; without a filter,
> Realtime ran the RLS check once per online customer for every tracking change.
> RLS still authorises through `orders`, not through this column.

### `payment_attempts`
Audit of payment tries per order: `attempt_number`, `razorpay_order_id`,
`razorpay_payment_id`, `total_amount`, `wallet_amount`, `razorpay_amount`,
`status` (`initiated`/`success`/`failed`/`expired`), `failure_reason`.

---

## 5. Subscriptions (the core domain)

### `subscriptions`
| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | |
| `user_id` | uuid FK → users | |
| `address_id` | uuid | |
| `route_id` | uuid FK → delivery_routes | |
| `status` | text | `active`, `paused`, `cancelled`, `pending_cancellation` |
| `label` | text | user-given name ("Home", "Parents") |
| `start_date`, `end_date` | date | |
| `is_custom_cancel_date`, `cancellation_type`, `cancellation_reason`, `cancelled_at` | | |
| `payment_method` | text | `wallet` (default) or `cod` |
| `snapshot_*` | text | name/phone/address copied at creation |
| `delivary_frequency` | bigint | **(sic)** every N days |
| `delivary_area` | text | **(sic)** — preserved misspelling; both clients depend on it |
| `version`, `created_at`, `last_modified_at` | | optimistic-concurrency / audit |

### `subscription_items`
The recurring line items.

`subscription_id` FK, `variant_id` FK, `product_name_snapshot`,
`variant_label_snapshot`, `unit_price`, `quantity` (`CHECK > 0`),
`item_start_date`, `item_end_date`, `is_active`.

> Daily cost of a subscription = Σ(`unit_price × quantity`) over active items.

### `subscription_pauses`
`subscription_id` FK, `pause_start_date`, `pause_end_date`, `reason`,
`created_by` (`user`/`admin`). Dates in a pause window produce no daily order.

### `subscription_daily_orders`
A concrete delivery generated for one subscription on one date (the run-sheet
output, and the override mechanism for one-time modifications).

| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | |
| `delivery_date` | date | |
| `subscription_id`, `user_id` | uuid FK | |
| `status` | text | `pending`, `skipped`, `delivered`, `cancelled` |
| `total_value` | numeric | |
| `payment_status` | text | `pending`, `paid`, `failed`, `refunded`. `failed` = the system skipped the order at finalize; nothing was taken. |
| `paid_amount` | numeric | **Migration 037.** Net amount taken from the wallet for this order (debits minus refunds). Written only by `internal.settle_daily_order` and the 037 backfill. Always equals the net of the order's `wallet_transactions` (`reference_type = 'subscription'`, `reference_id` = order id). |
| `skip_reason` | text | **Migration 037.** Why the system skipped it: `insufficient_balance` or `payment_error`. NULL for a staff/customer skip. Such an order can be put back with `retry_daily_order_payment`. |
| `settled_at` | timestamp | **Migration 037.** Last settlement. NULL = never settled by the 037 functions. |
| `settlement_hold_reason` | text | **Migration 037.** Set by the backfill when the wallet ledger and `payment_status` disagreed, or when the order went out under the old system with a failed debit. While set, no function moves money for the order. Cleared by hand after review (see the migration's verification section). |
| `wallet_deducted_at` | timestamp | when the daily wallet charge ran |
| `is_finalized`, `finalized_at`, `finalized_by` | | locks the day's order |
| `tracking_info`, `custom_route` | text | day-specific overrides |

**Settlement (migration 037).** What an order owes right now: 0 when `skipped`
or `cancelled`; otherwise Σ `unit_price` × delivered quantity for items that
have one, plus Σ `unit_price` × `quantity` for items that don't.
`internal.settle_daily_order` debits or refunds only `owed − paid_amount`, so
running it twice moves nothing. Finalize, delivery recording, status changes,
payment retry and reconcile all go through it. Cash-on-delivery subscriptions
are never settled through the wallet.

**Finalized-day lock (migration 038).** Two triggers refuse direct writes that
the Daily Ops functions did not make: payment and finalize fields
(`paid_amount`, `payment_status`, `is_finalized`, `finalized_at/by`,
`skip_reason`, `settled_at`, `settlement_hold_reason`, `wallet_deducted_at`)
change only inside them; on a finalized order only `tracking_info` and
`custom_route` may change directly, and on its items only `delivered_qty`
(0 … `quantity`); nothing at all on a reconciled day; a finalized order cannot
be deleted; a new order is inserted unpaid and unfinalized and not onto a
finalized day. Each trusted function starts with
`PERFORM set_config('hetha.daily_ops_rpc', 'on', true);` (transaction-local; a
PostgREST request runs one function per transaction). The SQL Editor (jwt role
`internal`) and `hetha.skip_money_checks` are also allowed. **A migration that
re-declares one of the trusted functions must keep that line.** (A
function-level `SET hetha.…` is not possible: the Supabase `postgres` role gets
"permission denied to set parameter".)

### `subscription_daily_order_items`
Line items for a daily order, including `is_adhoc_addition` (one-time extras) and
`delivered_qty` (requested vs actually delivered).

---

## 6. Delivery geography & pricing

### `delivery_areas`
Serviceable areas and their operating rules.

| Column | Type | Notes |
|--------|------|-------|
| `display_name` | text UNIQUE | Subscriptions reference the area by this name (`subscriptions.delivary_area`). |
| `is_active` | boolean | Shown as **"Serviceable area"** in the admin form. On → its pincodes get local-only products, free delivery (migration 024) and new subscriptions. The run-sheet generator does **not** check it, so existing subscriptions keep being delivered when it is off. |
| `support_email`, `support_phone`, `support_hours` | | Saved per area; **not shown anywhere in the customer app** yet. |
| `advance_order_days`, `max_order_days` | integer | **Unused** — loaded by the app but read by no logic. Removed from the admin form on 2026-09-30 (no longer written; values left as they were). |
| `order_cutoff_time` | time | The order cut-off for the next day's delivery. **Enforced in SQL since migration 036** through `internal.earliest_change_date`: before this time (India time) the earliest day a customer can start a subscription or change, pause or resume a day is tomorrow; after it, the day after. NULL → always tomorrow. The customer app also locks tomorrow's order after this time (it treats NULL as 23:59). The run sheet no longer has its own cut-off check. |
| `cancellation_cutoff_time` | time | Earliest cancellation date: tomorrow before this time, the day after once it has passed. NULL → 23:59. (Until 2026-09-30 every admin save wiped it to NULL.) |
| `delivary_frequency` | bigint | **(sic)** delivery cadence: 1 = daily, N = every N days |
| `reference_date` | date | A delivery day; the schedule counts forward from it when `delivary_frequency` > 1. **Required** in that case — without it the app shows no delivery days. |
| `version`, `created_at`, `updated_at` | | |

### `delivery_routes`
`area_id` FK, `route_name` (UNIQUE), `is_active`.

### `pincodes`
`area_id` FK, `pincode` (UNIQUE), `cod_eligible`. Maps a customer pincode to an
area and whether COD is allowed there.

### `delivery_schedule_exceptions`
`area_id` FK, `reference_date`, `exception_type`, `note` — holidays / off-days
that perturb the normal cadence.

### `delivery_charge_tiers`
Weight-based shipping price: `min_weight_grams`, `max_weight_grams`, `charge`
(`CHECK >= 0`). Order weight (Σ variant `weight_grams` for non-`free_delivery`
items) selects a tier. Variants with `free_delivery = true` are excluded from
the weight sum; if all cart items are free-delivery, the charge is ₹0.

**Serviceable pincodes pay nothing (migration 024).** Tiers apply only when the
delivery address pincode is **not** serviceable. A pincode listed in `pincodes`
whose `delivery_areas.is_active` is true is delivered by Hetha's own riders
(no third-party courier), so its delivery charge is ₹0 regardless of weight.
Same check as `internal.serviceable_area_id()`, which also gates local-only
products and drives the customer app's product visibility; an area switched
off in the admin panel pays tiers again.

---

## 7. Wallet & reviews & notifications

### `wallet_transactions`
Append-only ledger. `type` (`credit`/`debit`), `amount` (`CHECK > 0`),
`balance_after`, `description`, `reference_type`, `reference_id`, `initiated_by`.
`description` is shown to the customer in the app. `reference_type` values in
use: `order`, `subscription`, `wallet_topup` / `recharge`, and
`admin_adjustment` (manual change from the admin panel; `reference_id` = the
acting admin's user id — since 2026-09-30). `initiated_by` holds the actor role
(`user` / `admin` / `system`), not an id.
Always written alongside a wallet change — `users.wallet_balance` is only
writable by `internal.apply_wallet_delta()`, which writes both in one
transaction. `authenticated` has **no** UPDATE grant on that column.

### `wallet_notice_log` (migration 039)
Manual low-balance notices: one row per customer and delivery date, written
only when staff press Send in Daily Ops (`claim_manual_low_balance_notices`).
`source` is always `manual`. The primary key `(user_id, delivery_date)` is
what stops a second notice for the same delivery. `status` `claimed` →
`sent` / `failed` (`mark_wallet_notice_result`); a failed push may be sent
again; `attempts` counts sends, `claimed_by` is the admin. RLS on, no
policies, no grants: only the functions touch it. Nothing writes it
automatically (no scheduler, no Finalize notice).

### `payment_intents`
Server-side record of "this user must pay this much" — created before Razorpay
checkout opens and consumed once, atomically, after the payment is verified.

`user_id` FK, `purpose` (`wallet_topup`/`order`), `status`
(`created`/`paid`/`failed`/`expired`), `amount_paise` (**computed by the
server**), `razorpay_order_id` UNIQUE, `razorpay_payment_id` UNIQUE,
`address_id`, `cart_items` jsonb, `order_id`, `amount_paid_paise`,
`expires_at`, `consumed_at`.

RLS is enabled with **no policies** and all grants are revoked from
`anon`/`authenticated`: only the razorpay edge function (service role) touches
it. `orders.razorpay_payment_id` also carries a partial UNIQUE index, so one
Razorpay payment can back at most one order.

### `reviews`
`user_id`, `product_id`, `variant_id`, `order_id` FKs; `rating`
(`CHECK 1..5`), `description`. Tied to a delivered order.

### `notifications`
`user_id` FK, `type` (`push`/`sms`/`whatsapp`), `template_key`, `title`, `body`,
`data` (jsonb, optional route/payload for in-app navigation),
`reference_type`, `reference_id`, `status` (`pending`/`sent`/`failed`),
`read_at` (timestamptz, null = unread — used for in-app notification inbox),
`sent_at`.

The Flutter app displays these as an in-app notification inbox (bell icon on
home page). `read_at` is bulk-set when the user opens the notifications screen.
The `send-notification` Edge Function + admin `notificationService.ts` write to
this table alongside sending the FCM push.

### `device_tokens`

`user_id` FK (→ `auth.users`, not `public.users`), `fcm_token` (text, the
Firebase Cloud Messaging device token), `platform` (`android`/`ios`),
`created_at`, `updated_at`. UNIQUE on `(user_id, fcm_token)` — one user can
have multiple devices.

RLS: `FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id)`
(defined in `Hetha_app/supabase_migrations/create_device_tokens.sql`, not
mirrored into `docs/db/policies.sql` until this note). A signed-in user can
only see/touch their **own** rows — they have no way to read or delete a
different user's row for the same token, even one sitting on the same physical
device.

**Cross-account push leak (fixed by migration 023).** The uniqueness is on
`(user_id, fcm_token)`, not `fcm_token` alone, and FCM delivers by token, not
by "whoever is currently logged in." On a shared/reused device, logging out of
account A and into account B used to leave A's `device_tokens` row intact
(the app's logout button called `auth.signOut()` directly without releasing
the token, and `NotificationService.initialize()` — the only thing that
registered a token — ran once at process start, not on every sign-in). Result:
B could receive pushes addressed to A on the same phone.

Fix: `public.register_device_token(p_token, p_platform)` (`SECURITY DEFINER`)
first deletes any row for that exact `fcm_token` belonging to a **different**
user, then upserts the caller's own row — something a plain client upsert
cannot do under the RLS policy above. The customer app calls this (instead of
a raw upsert) on every app start, token refresh, **and now also right after a
successful sign-in** (`sign_in_page.dart`), and calls `unregisterToken()`
(still a plain client delete of the caller's own row — RLS allows that) before
`auth.signOut()` on logout (`profile_page.dart`). The RPC path means the leak
self-heals the next time *anyone* signs in on a device, even if the previous
session ended by a crash or app kill rather than a clean logout.

The `send-notification` Edge Function looks up tokens here and auto-cleans
stale/unregistered ones when FCM returns errors.

### `banners`
Admin-managed homepage carousel images. Stored in Supabase Storage (`banners`
bucket), URLs persisted here.

| Column | Type | Notes |
|--------|------|-------|
| `id` | uuid PK | |
| `image_url` | text NOT NULL | Public URL from Supabase Storage |
| `link_url` | text | Optional: deep link or external URL on tap |
| `display_order` | integer NOT NULL | Sorting order in the carousel. Admin reordering uses the permission-checked, atomic `reorder_banners(uuid[])` RPC (migration 048). |
| `is_active` | boolean NOT NULL | Toggle visibility without deleting |
| `created_at` | timestamptz | |

RLS: public `SELECT` for active banners (anon + authenticated can read).
Write gated by `has_permission('banners:edit')` or `is_super_admin()`. The app and admin sort by `display_order`, then `created_at` and ID for deterministic ties.
Added in migration 017.

---

## 8. Admin & RBAC

| Table | Purpose |
|-------|---------|
| `roles` | named roles (`role` UNIQUE) |
| `admin_users` | links an `auth.users` id to a role; `admin_name`, `email`, `is_active` |
| `admin_role_permissions` | permission strings granted to a role |
| `admin_permissions` | per-admin permission grants (`permission_key`, `granted_by`) |
| `audit_logs` | `action`, `table_name`, `record_id`, `old_values`/`new_values` jsonb, `ip_address` |

Permission keys are `resource:action` (`orders:view`, `subscriptions:edit`, …);
the page-level catalog lives in `Hetha_admin/lib/constants.ts`. `super_admin`
implies all permissions. See
[`Hetha_admin/docs/ARCHITECTURE.md`](../Hetha_admin/docs/ARCHITECTURE.md) for how
this is enforced.

---

## 9. Database functions (RPCs)

Trusted business logic runs in Postgres, not the clients. **Both schemas
re-exported from the live database 2026-07-28** — `public` in
[`docs/db/functions.sql`](./db/functions.sql), and the privileged `internal`
schema (not exposed through PostgREST) in
[`docs/db/functions_internal.sql`](./db/functions_internal.sql).

| RPC | Called by | What it does |
|-----|-----------|--------------|
| `quote_cart(p_cart_items, p_address_id = NULL)` | App (display), `create_payment_intent` | `SECURITY DEFINER STABLE`. Returns `{subtotal, delivery_charge, total}` computed from `product_variants` + the delivery-fee rule. **Migration 024:** with `p_address_id` the fee follows that address's pincode — ₹0 when the pincode is in an active delivery area, weight tiers otherwise; the address must belong to the caller (or the caller is staff/service). Without an address it is the weight-tier fee. Replaced the old 1-arg `quote_cart(p_cart_items)`. The client shows this; it never supplies pricing. |
| `place_order(p_user_id, p_address_id, p_payment_method, p_delivery_charge, p_cart_items)` | App (wallet/cod), admin (ad-hoc), edge fn (razorpay) | `SECURITY DEFINER`. Only ids + quantities are trusted: prices come from `product_variants`, the **delivery charge is recomputed server-side** (`p_delivery_charge` is honoured only for admin callers, as a fee waiver), quantities must be whole numbers 1–99, and inactive/out-of-stock variants are rejected. **Delivery scope enforcement (migration 016):** if the address pincode is not in a serviceable delivery area (per `internal.serviceable_area_id`) and the cart contains any `delivery_scope='local'` product, the order is rejected — admin callers bypass this. Requires `p_user_id = auth.uid()` unless the caller is an admin with `orders:edit`/service role. Wallet payments additionally reserve **3 × daily subscription commitment**. Customer-initiated `razorpay` orders are created as `status='payment_pending'` until a verified payment arrives. **Order number = `ORD-<YYYYMMDDHH24MISS>-<nnnn>`**, **RETURNS the order UUID** (as text). |
| `create_subscription(…, p_label)` **(7-arg, current)** | App, admin | Enforces **max 5 active/pending per user**, sets `label` (defaults to `Subscription N`), derives `delivary_area`/`delivary_frequency` from the address pincode, and takes `unit_price` from `product_variants` — the `price` field in the payload is ignored. Enforces the **3-day wallet buffer** for customer callers. Does **not** cancel existing subs. **Migration 036:** for customer callers a start date earlier than `internal.earliest_change_date` (or a missing one) is moved forward to it, and item start dates are never before the subscription start. Admin callers choose the start date freely. |
| `create_subscription(…)` **(6-arg, legacy)** | Admin ad-hoc only | Older overload still deployed: **cancels the user's active subscription** (`cancellation_type='replaced'`), no label. Same server-side pricing as the 7-arg version. Prefer the 7-arg version in the app. |
| `get_user_daily_commitment(p_user_id)` | App, `place_order`, `create_subscription` | Σ per-delivery cost across active/pending subs (the wallet reserve is this sum, `internal.wallet_reserve`, migration 039; it used to be ×3) (enforced in the DB as well as the UI). |
| `get_earliest_subscription_start(p_pincode)` | App | **Migration 036.** `STABLE SECURITY DEFINER`, `authenticated` only. Returns the earliest date a new subscription for that pincode can start (`internal.earliest_change_date` for the pincode's area; tomorrow for an unknown pincode). The app's start-date picker uses it as its first selectable day. |
| `update_wallet_balance(p_user_id, p_amount, p_type, p_description, p_initiated_by, [p_reference_type, p_reference_id])` | Admin, edge fns | `SECURITY DEFINER`. Thin authorization wrapper (`service_role`, `super_admin`, or `customers:edit`) around `internal.apply_wallet_delta`. Customer JWTs are rejected. The 5-arg overload was dropped — the defaults cover those callers. |
| `create_payment_intent` / `attach_razorpay_order` / `finalize_wallet_topup` / `finalize_order_payment` / `mark_payment_intent_failed` | razorpay edge fn (service role only) | Payment lifecycle. The intent stores the amount the server decided; settlement compares it against the amount Razorpay says was captured and is idempotent per `razorpay_payment_id`. |
| `finalize_daily_run(p_delivery_date, p_admin_id)` | Admin (daily ops) | `SECURITY DEFINER`. Requires `daily_ops:edit` (or super admin / service role). Locks the day's pending orders and settles each wallet order (**migration 037**). A wallet that cannot cover an order → the order is **skipped** (`skip_reason = 'insufficient_balance'`, `payment_status = 'failed'`), nothing is taken. **Charging order** per customer: oldest subscription first (`subscriptions.created_at`, then id), so the older subscription is the one delivered. A day can only be finalized from `draft`; the run row is locked, so a second finalize fails without charging. Returns `{finalized, total_deducted, total_refunded, total_value, charged[], skipped[], deduction_errors[]}`; the admin panel notifies from `charged` and `skipped`. Also refunds any skipped / cancelled order of the day that still holds money (refund sweep). |
| `unlock_daily_run(p_delivery_date)` | Admin (super admin) | **Migration 037.** `SECURITY DEFINER`. Run back to `draft`; orders still `pending` become editable. Paid amounts stay, so the next finalize charges or refunds only the difference. Refuses a reconciled or draft day. Replaces two separate API updates. |
| `record_subscription_delivery(p_daily_order_id, p_items, p_note)` | Admin (Deliveries page) | **Migration 037.** `SECURITY DEFINER`, `daily_ops:edit`. Stores a delivered quantity for every item, sets `delivered` (or `cancelled` when nothing was delivered) and refunds the shortfall. Safe to repeat; a correction settles only the difference. Requires a finalized, not reconciled day. Returns `{status, refunded, charged, short, user_id}`. |
| `set_daily_order_status(p_order_ids, p_status)` | Admin (daily ops) | **Migration 037.** `SECURITY DEFINER`, `daily_ops:edit`. On a finalized day: `delivered` records full quantities for items without one; `skipped` / `cancelled` refunds everything taken; `pending` (undo) clears recorded quantities and charges it again, raising if the wallet is short. On a day that is not finalized nothing is charged, but skipping or cancelling an order that already holds money (paid, then unlocked) refunds it at once. Refuses a reconciled day and a system-skipped order. |
| `retry_daily_order_payment(p_order_id)` | Admin (daily ops) | **Migration 037.** `SECURITY DEFINER`, `daily_ops:edit`. For an order with a `skip_reason`, on a finalized day: charges it and sets it back to `pending`. Raises, leaving it skipped, if the wallet is still short. |
| `reconcile_daily_run(p_delivery_date, p_admin_id)` | Admin (daily ops) | **Migration 037.** `SECURITY DEFINER`, `daily_ops:edit`. **Refuses (changing nothing) while any finalized order still `pending` has an item with no delivered quantity**; nothing is assumed delivered. Once every quantity is entered, each pending order becomes `delivered` (`cancelled` if all 0), every finalized order of the day is settled against its recorded quantities and the run becomes `reconciled`. Returns `{reconciled, delivered_user_ids, total_refunded, total_charged, refunds[], settlement_errors[]}`. |
| `get_dashboard_overview()` | Admin (dashboard) | **Migration 042.** `dashboard:view`. `{recent_orders (5 newest one-time, no payment_pending), week (7 India days: one_time_orders, subscription_deliveries), top_products (30 days, top 5 by delivered quantity), today_run {status, orders, pending}, low_balance_tomorrow {customers, not_notified}, held_orders}`. Read only. |
| `get_dashboard_stats()` | Admin (dashboard) | **Migration 041.** `dashboard:view`. `{today_orders, active_subscriptions, today_wallet_credits, total_customers}`; counted and summed in SQL; today = India day. |
| `get_wallet_reserve(p_user_id)` | App (checkout, create subscription), admin | **Migration 039.** Own id or `customers:view`. The wallet reserve: one upcoming delivery of each active subscription (`internal.wallet_reserve`). |
| `get_wallet_forecast(p_user_id, p_days = 14)` | App (wallet page), admin (customer profile) | **Migrations 039, 044.** Window = today + the next `p_days` days; today counts until it is paid (044). `covers_beyond_horizon` (044) = every delivery in the window is covered. Orders on settlement hold count 0. Own id or `customers:view`. `{balance, reserve, available, per_delivery_total, next_delivery_date, next_delivery_amount, next_delivery_covered, covered_until, first_uncovered_date, covered_deliveries, horizon_days, days[]}`; `days` = dates after today with a charge: existing orders (day edits; paid → only what is still owed; skipped / cancelled / held → 0) or the 038 delivery-day rule. |
| `get_low_balance_customers(p_delivery_date)` | Admin (Daily Ops → Low wallet balance) | **Migration 039.** `daily_ops:view`. Customers whose wallet cannot cover their orders on that date: `{user_id, name, phone, balance, required, shortfall, notice_status}` (`notice_status` from `wallet_notice_log`: null, `sent`, `failed`, `claimed`). Counts pending, not-held orders of wallet subscriptions (`total_value − paid_amount`). |
| `claim_manual_low_balance_notices(p_delivery_date, p_user_ids)` | Admin (Daily Ops Send) | **Migration 039.** `daily_ops:edit`. Claims a `wallet_notice_log` row for each chosen customer who is still short and not already notified (failed or stale-claimed rows may be claimed again) and returns `{user_id, balance, required}`. |
| `mark_wallet_notice_result(p_user_id, p_delivery_date, p_ok, p_error)` | Admin (Daily Ops Send) | **Migration 039.** `daily_ops:edit`. Marks a notice `sent` or `failed`. |
| `generate_daily_run(p_delivery_date, p_admin_id)` | Admin (daily ops, Generate) | **Migration 038.** `SECURITY DEFINER`, `daily_ops:edit`. Generation in one transaction, no row cap. Refuses a finalized or reconciled date. Deletes the day's *clean* orders (pending, not finalized, unpaid, not held, not customer-modified, no staff route/note, no ad-hoc item, no delivered quantity) and creates an order for every live subscription that delivers on the date (`internal.subscription_delivers_on`) and has none yet, priced from its items. Returns `{generated, deleted, skipped, date}`; `generated` counts rebuilt clean orders too. |
| `add_daily_order_item(p_order_id, p_variant_id, p_quantity)` | Admin (run sheet) | **Migration 038.** `daily_ops:edit`. Quantity 1–99. Pending, not finalized, not held orders only. Prices from the catalog (`product_variants.price`, active variants only); the same variant again raises that item's quantity. Item is `is_adhoc_addition`. Keeps `total_value = Σ items`. Staff only; the app has no add-to-subscription (D-4). |
| `remove_daily_order_item(p_item_id)` | Admin (run sheet) | **Migration 038.** `daily_ops:edit`. Same checks. Last item of an unpaid order deletes the order; of a paid one (paid, then unlocked) cancels it and refunds `paid_amount`, keeping the row. Returns `{deleted_order, cancelled, refunded, total_value}`. |
| `set_daily_order_item_quantity(p_item_id, p_quantity)` | Admin (run sheet) | **Migration 038.** `daily_ops:edit`. Same checks; 1–99; clears the item's `delivered_qty`; updates the order total. |
| `get_earliest_change_date(p_subscription_id)` | App (M-01) | **Migration 038.** `STABLE`. Owner or `subscriptions:edit`. The first day the customer may still change, pause or resume (`internal.subscription_earliest_change_date`, the migration 036 cut-off). |
| `update_address_as_default(p_user_id, p_address_id, p_address_data)` | App | Clears other defaults, updates + sets the target default. Fixed in migration 011: writes `phone_number` (accepts `phone` or `phone_number` in the payload), no longer writes a non-existent `updated_at`, and raises unless the address belongs to the caller. |
| `upsert_pauses(p_subscription_id, p_ranges)` / `remove_paused_dates(p_subscription_id, p_dates)` | App | Atomically merge/split subscription pause ranges. **Cut-off (migration 036), customer callers only:** no day before `internal.earliest_change_date` may become paused or be un-paused (today is always closed; tomorrow closes at the area's `order_cutoff_time`). Days in a pause range that are already paused are ignored, so extending a pause works; un-pausing a date that is not paused is a no-op. A refused request leaves every pause unchanged. Admins with `subscriptions:edit` bypass. |
| `claim_adhoc_user(p_auth_uid, p_email, p_phone, p_first_name, p_last_name, p_adhoc_id)` | App (sign-in), admin (convert) | `SECURITY DEFINER`. Merges an `is_adhoc` row onto a real auth account. **Migration 032:** non-service callers match ad-hoc rows ONLY by JWT claims (email/phone), ignoring body params for matching (closes phone spoofing). Service callers can pass `p_adhoc_id` to target a specific ad-hoc row, avoiding ambiguity. Phone matching normalises to 10-digit national format. Child rows follow via `ON UPDATE CASCADE`. |
| `cancel_subscription(p_subscription_id, p_user_id, p_end_date, p_is_immediate, p_cancellation_type, p_reason)` | App | Immediate → `status='cancelled'` + `cancelled_at`; scheduled → `status='pending_cancellation'` with the cutoff in `end_date` (fixed in migration 013). **Migration 030:** `SECURITY DEFINER`; caller must be `p_user_id` (or a `subscriptions:edit` admin / service role). Also deletes **this subscription's** pending, unfinalized, unpaid daily orders after the last delivered date (today for immediate, `end_date` for scheduled) — customer-edited days survive run-sheet regeneration and would otherwise be billed after the cancellation. Pauses are kept, so "Revert Cancellation" restores the schedule. |
| `delete_product(p_product_id)` | Admin | `SECURITY DEFINER` (migration 028), `products:edit`. Refuses — with the counts — if the product has any order, subscription, daily-delivery or review history ("Archive it instead"). Otherwise removes cart rows, images, variants and the product in one transaction; never half-deletes. |
| `set_product_archived(p_product_id, p_archived)` | Admin | `SECURITY DEFINER` (migration 028), `products:edit`. Archive / restore. Archiving is refused while an active/pending-cancellation subscription still delivers the product, and removes it from customers' carts. |
| `modify_daily_order(p_user_id, p_subscription_id, p_delivery_date, p_items)` | App, admin | `SECURITY DEFINER` (migration 022). Customer per-day delivery edit. Client sends only `{variant_id, quantity}` pairs; `unit_price` comes from `product_variants` (client price ignored). Verifies ownership, refuses past/finalized/`paid`/non-`pending` days, and replaces that subscription's order for the day (flagged `is_customer_modified=true`) and its items atomically. **Wallet rule (migration 025):** when the edit raises this subscription's cost for the day, the wallet must hold 3 × the customer's normal daily commitment + that day's one-off extra; trimming a day is never blocked. **Scope (025):** only this subscription's order for the date is looked up and replaced — other subscriptions' orders on the same date are untouched. Replaces the old direct client write that failed RLS with `42501`. **Cut-off (migration 036):** customers cannot change a day before `internal.earliest_change_date` (today is always closed; tomorrow closes at the area's `order_cutoff_time`). Admins with `subscriptions:edit` bypass. |
| `modify_daily_orders_bulk(p_user_id, p_subscription_id, p_days)` | App, admin | `SECURITY DEFINER` (migration 027). Atomic multi-day edit for "Edit multiple days" — `p_days` is `[{delivery_date, items:[{variant_id, quantity}]}, …]`. Validates every day first (ownership once; per day: not past, not finalized/non-`pending`/`paid`, priced from the catalog), then checks the wallet **once** against `3 × commitment + SUM of every day's positive extra in the batch`, and only then applies every day's insert/delete. A failure on any day (bad date, locked day, insufficient aggregate balance) leaves **every** day in the batch unchanged — the previous client-side loop over `modify_daily_order` committed each day separately and both stopped partway through on error and re-checked the wallet per day against the same stored balance, letting several expensive same-sitting edits each pass a check meant to cover only one of them. An empty `items` array for a day reverts that day to the default, same as `modify_daily_order`. Returns `{days:[…], total_extra}`. **Cut-off (migration 036):** every day in the batch must be on or after `internal.earliest_change_date` for customer callers, checked before anything is written. |
| `revert_daily_order(p_user_id, p_delivery_date, p_subscription_id)` | App | `SECURITY DEFINER` (migration 026). "Reset to Default" for **one subscription's** day: drops that subscription's pending, unfinalized, unpaid order for the date. The subscription must belong to `p_user_id`. The old 2-arg `revert_daily_order(p_user_id, p_delivery_date)` (022), which reset **every** subscription's order on the date, was **dropped in migration 031**. **Cut-off (migration 036):** same rule as `modify_daily_order` for customer callers. |
| `register_device_token(p_token, p_platform)` | App | `SECURITY DEFINER` (migration 023). Deletes any `device_tokens` row for this exact `fcm_token` belonging to a **different** user, then upserts the caller's own row. Fixes a cross-account push leak: `device_tokens` RLS only lets a user touch their own rows, so a stale row left by a previous account on a shared device could never be cleaned up by a plain client upsert. Called on app start, token refresh, and right after sign-in. |
| `set_address_route(p_address_id, p_route_id)` | Admin | `SECURITY DEFINER` (migration 033). Assigns a delivery route to a customer address. Requires `customers:edit` or service role. `p_route_id` NULL unassigns. Validates the route exists, is active, and its area serves the address's pincode. Returns the updated `addresses` row. |
| `record_order_delivery(p_order_id, p_items, p_note)` | Admin | `SECURITY DEFINER` (migration 033). Records actual delivery quantities for a one-time order. `p_items` is `[{item_id, delivered_qty}]`. Order status must be one of `placed`/`processing`/`shipped`/`out_for_delivery`. Updates `delivered_qty` on items, sets `delivered_at`, `tracking_info`. If all items have `delivered_qty = 0` → status `cancelled`; otherwise → `delivered`. Short deliveries on paid orders refund the difference to the wallet. Returns `{status, refunded, short}`. Never changes `subtotal`/`total` (migration 012 invariants). |
| `reschedule_order(p_order_id, p_date)` | Admin | `SECURITY DEFINER` (migration 033). Moves a pending order to a different delivery date. Requires `orders:edit`. Refuses delivered/cancelled orders and past dates. Returns the updated `orders` row. |
| `has_permission(p text)` | **RLS policies** | `SECURITY DEFINER STABLE`. True if the current `auth.uid()` admin has permission `p` (via `admin_role_permissions`). |
| `is_super_admin()` | **RLS policies** | `SECURITY DEFINER STABLE`. True if the current admin's role is `super_admin`. |
| `rls_auto_enable()` | event trigger | Auto-runs `ENABLE ROW LEVEL SECURITY` on every new `public` table created (why all tables have RLS on). |

#### Internal helpers (not exposed via PostgREST)

| Function | Notes |
|----------|-------|
| `internal.serviceable_area_id(p_pincode text)` | **Added migration 016.** `STABLE SECURITY DEFINER`. Returns the `area_id` (uuid) if the pincode belongs to an active delivery area, `NULL` otherwise. Used by `place_order` for delivery scope enforcement and can be reused by `create_subscription_core` for area derivation. |
| `internal.normalize_cart(p_items jsonb)` | Parses/validates cart payloads. Returns `(variant_id, quantity, unit_price, product_name, variant_label, weight_grams, free_delivery)`. |
| `internal.compute_delivery_charge(p_items jsonb)` | Weight-based delivery charge from `delivery_charge_tiers`. |
| `internal.apply_wallet_delta(…)` | Atomically updates `users.wallet_balance` and inserts a `wallet_transactions` row. |
| `internal.create_subscription_core(…)` | Shared implementation for both `create_subscription` overloads. **Migration 033:** also stores `address_id` from `p_address->>'id'` when it is a valid uuid belonging to the user. |
| `internal.next_delivery_date(p_area_id, p_from)` | **Migration 033.** `STABLE`. Computes the next delivery day for an area: frequency ≤ 1 → `p_from`; frequency > 1 with reference_date → first date ≥ `p_from` on cadence; frequency > 1 without reference_date → NULL. |
| `internal.earliest_change_date(p_area_id, p_now DEFAULT now())` | **Migration 036.** `STABLE`. The one cut-off rule for subscriptions: tomorrow in India time, or the day after once the area's `order_cutoff_time` has passed today. NULL area or NULL cut-off → tomorrow. `p_now` exists for tests. Same comparison as `internal.set_order_delivery_date` uses for one-time orders. |
| `internal.subscription_earliest_change_date(p_subscription_id)` | **Migration 036.** `STABLE`. `internal.earliest_change_date` for the subscription's area (from its snapshot pincode). Shared by the day-edit and pause checks. |
| `internal.assert_day_changeable(p_subscription_id, p_delivery_date)` | **Migration 036.** Raises when the date is in the past or before `internal.earliest_change_date` for the subscription's area (from its snapshot pincode). Called by the day-edit RPCs for customer callers. |
| `internal.guard_direct_pause_insert()` | **Trigger (migration 036).** BEFORE INSERT on `subscription_pauses`. A row inserted directly (not by `upsert_pauses` / `remove_paused_dates`, which set the transaction-local `hetha.pause_rpc`) cannot start before `internal.earliest_change_date`. Staff with `subscriptions:edit` and the service role are exempt. |
| `internal.daily_order_amount_owed(p_order_id)` | **Migration 037.** `STABLE`. What the order owes now (see `subscription_daily_orders` → Settlement). |
| `internal.settle_daily_order(p_order_id, p_on_short, p_refund_reason)` | **Migration 037.** The only place daily-order money moves. Debits or refunds `owed − paid_amount` through `internal.apply_wallet_delta` and updates `paid_amount` / `payment_status`. `p_on_short = 'skip'` (finalize) skips the order when the wallet is short and gives back anything already taken; `'raise'` (everything else) aborts the caller. Refuses an order on settlement hold. |
| `internal.wallet_reserve(p_user_id)` / `internal.wallet_reserve_with(p_user_id, p_extra)` | **Migration 039.** The only definition of the wallet reserve (D-1): `get_user_daily_commitment` (one delivery of each live subscription), plus a subscription being created. Used by `create_subscription_core`, `place_order_core`, `modify_daily_order_core`, `modify_daily_orders_bulk_core`. |
| `internal.wallet_forecast(p_user_id, p_days, p_today = today_ist())` | **Migrations 039, 044.** The forecast behind `get_wallet_forecast`; `p_today` lets tests evaluate from a given India day. |
| `internal.low_balance_customers(p_delivery_date)` | **Migration 039.** The list behind `get_low_balance_customers` and the re-check in `claim_manual_low_balance_notices`. |
| `internal.subscription_delivers_on(p_subscription_id, p_date)` | **Migration 038.** `STABLE`. The delivery-day rule, once: live status; not moved away by a move override; not paused (first and last day included); a move override onto the date skips the start/end/cadence checks; within start/end; cadence of the area (or the area borrowed by a swap override) when its frequency > 1 and it has a `reference_date`, else the subscription's own frequency from `start_date`; at least one active item that day. Used by `generate_daily_run`; the wallet forecast (039) will use it too. |
| `internal.subscription_items_on(p_subscription_id, p_date)` | **Migration 038.** `STABLE`. The subscription's items active on that date. |
| `internal.lock_editable_daily_order(p_order_id)` | **Migration 038.** Locks an order `FOR UPDATE` and raises unless it is pending, not finalized and not held. Shared by the three item functions. |
| `internal.daily_ops_write_allowed()` | **Migration 038.** True inside a trusted Daily Ops function (`hetha.daily_ops_rpc = 'on'`), with `hetha.skip_money_checks`, or in the SQL Editor. |
| `internal.guard_daily_order_write()` | **Trigger (migration 038).** BEFORE INSERT/UPDATE/DELETE on `subscription_daily_orders`: the finalized-day lock (see §5). A `user_id` change on a finalized order is allowed only when the old user no longer exists (`claim_adhoc_user` re-keying via `ON UPDATE CASCADE`). |
| `internal.guard_daily_order_item_write()` | **Trigger (migration 038).** BEFORE INSERT/UPDATE/DELETE on `subscription_daily_order_items`: items of a finalized order cannot be added or removed; only `delivered_qty` (0 … `quantity`) may change, and not on a reconciled day. |
| `internal.guard_paid_daily_order_delete()` | **Trigger (migration 037).** BEFORE DELETE on `subscription_daily_orders`. An order with `paid_amount > 0` cannot be deleted; cancel it instead, which refunds it. `hetha.skip_money_checks` bypasses it. |
| `internal.guard_address_route()` | **Trigger (migration 033).** BEFORE INSERT OR UPDATE on `addresses`. Non-admin callers cannot change `route_id`; route must serve the address pincode. |
| `internal.set_order_delivery_date()` | **Trigger (migration 033).** BEFORE INSERT on `orders`. Auto-populates `expected_delivery_date` when NULL, using the area's schedule and cutoff time. |
| `internal.set_order_tracking_user_id()` | **Trigger (migration 035).** BEFORE INSERT OR UPDATE on `order_tracking`. Sets `user_id` from the parent order, overwriting any supplied value. |
| `internal.sync_order_tracking_user_id()` | **Trigger (migration 035).** AFTER UPDATE on `orders` when `user_id` changes (e.g. `claim_adhoc_user` via `ON UPDATE CASCADE`). Carries the new owner to the order's tracking rows. |

> Historical note: an older 4-param `place_order` and a
> `verify_razorpay_recharge` RPC (which had the Razorpay secret hard-coded) were
> **dropped** — confirmed absent from the live DB. All payment verification
> happens in the edge function. Don't reintroduce secrets into the database.

### Known latent issues — all resolved (2026-07-28)

The three column-mismatch bugs found at the 2026-06-01 sync are now fixed:

1. **`cancel_subscription`** scheduled branch wrote `scheduled_end_date` /
   `cancellation_requested_at` (non-existent) → **fixed in migration 013**: it
   now writes `end_date`, which is what `processScheduledCancellations` and the
   run-sheet generator already read. Scheduled cancellation works.
2. **`update_address_as_default`** wrote `addresses.phone` / `.updated_at` →
   **fixed in migration 011** (correct `phone_number` column, no `updated_at`,
   plus the missing ownership check).
3. **`get_user_role`** referenced non-existent columns and was unused →
   **dropped in migration 013**.

### A note on order numbers

Some code comments and older change logs say order numbers are `HET-…`. **The
deployed `place_order` produces `ORD-…`.** Treat `ORD-` as authoritative; the
`HET-` references (e.g. in `orderService.ts` comments) are stale.

---

## 10. Edge functions

`supabase/functions/razorpay` (Deno) — single function, four actions:

| Action | Purpose |
|--------|---------|
| `create-order` | Requires `purpose` (`order` \| `wallet_topup`). Creates a `payment_intents` row with the **server-computed** amount (catalog price + tier delivery charge for orders; range-checked request for top-ups), then a Razorpay order for exactly that amount |
| `verify-payment` | Signature + `razorpay.payments.fetch` (status must be `captured`) + intent ownership → `finalize_wallet_topup` |
| `verify-order-payment` | Same checks → `finalize_order_payment` → `place_order_core` server-side |
| `payment-failed` | Marks an abandoned intent `failed` |

The amount is **never** read from the request body, and settlement is idempotent
per `razorpay_payment_id`, so a replayed callback cannot double-credit a wallet or
place a second order. The secret `key_secret` is read from the edge environment
only. Rewritten 2026-07-28 — see [`ARCHITECTURE.md#payments`](./ARCHITECTURE.md#payments).

No Razorpay **webhook** is deployed yet; a `payment.captured` webhook calling the
same `finalize_*` RPCs would close the "captured but never verified" gap.

---

## 11. Row-Level Security

**Verified 2026-06-01; updated 2026-07-28 (migrations 009–011).** RLS is
**enabled on all public tables** (30 including `payment_intents`); new tables get
it automatically via the `rls_auto_enable` event trigger. Full policy DDL is
in [`docs/db/policies.sql`](./db/policies.sql).

**Access model (the pattern almost every table follows):**

- **Customers** reach their own rows via an ownership check — `auth.uid() = user_id`,
  or an `EXISTS` join to a parent row they own (e.g. `order_items` → `orders`).
- **Admins** are gated by `is_super_admin() OR has_permission('<resource>:<action>')`.
- **Catalog tables** (`categories`, `products`, `product_variants`,
  `product_images`, `delivery_areas`, `delivery_charge_tiers`, `delivery_routes`,
  `pincodes`) and **`reviews`** are **world-readable** via a `SELECT USING (true)`
  policy — fine for a storefront.
- Policies are **permissive** (they combine with `OR`); many tables carry both a
  legacy `"Users can …"` owner policy and a newer `"<table>_*_policy"` RBAC
  policy.

### Money tables are read-only for customers (2026-07-28)

RLS alone was letting customers write rows that decide money, so these were
tightened. Customers still **read** their own rows; all writes go through
`SECURITY DEFINER` RPCs, which run as the table owner and therefore bypass RLS.

| Table | Customer write | Notes |
|-------|----------------|-------|
| `orders` | ❌ removed | `orders_create_policy` is now admin-only (`orders:edit`) |
| `order_items` | ❌ (already admin-only) | |
| `subscription_items` | ❌ removed | previously the owner could INSERT/UPDATE — including `unit_price` |
| `subscriptions` | ✅ own rows | needed for pause/cancel; `trg_guard_subscription_update` blocks `user_id` / `payment_method` changes |
| `users` | ✅ own row, **minus `wallet_balance`** | table-level UPDATE revoked, re-granted per column |
| `wallet_transactions` | ❌ (already admin-only) | written only by `internal.apply_wallet_delta` |
| `payment_intents` | ❌ | RLS on with **no policies** and all grants revoked — service role only |

**Grants matter as much as policies here.** Supabase's default privileges grant
EXECUTE on every new `public` function to `anon`/`authenticated`, and functions
created before that also carry an implicit PUBLIC grant, so `REVOKE … FROM PUBLIC`
alone is not enough. After migrations 010–011, `anon` can execute exactly three
functions: `quote_cart`, `has_permission`, `is_super_admin` (the last two are
required because RLS policy expressions are evaluated as the calling role).

Audit query — re-run it after adding any function:

```sql
select p.proname, r.rolname
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
cross join (values ('anon'),('authenticated')) as r(rolname)
where n.nspname = 'public' and has_function_privilege(r.rolname, p.oid, 'EXECUTE')
order by 1, 2;
```

### ⚠ RLS findings (worth fixing)

1. **Permission-key drift on `delivery_areas`.** Its write/extra-view policies
   check `has_permission('pincode:edit'/'pincode:view')` — **singular** — while
   `lib/constants.ts` and the `pincodes` table use **`pincodes:*`** (plural).
   Non-super-admins are likely never granted the singular key, so in practice
   **only `super_admin` can modify delivery areas**.
2. **Orphan `audit_logs` permissions.** Policies reference
   `audit_logs:create` / `audit_logs:view`, which aren't in the
   `PAGE_PERMISSIONS` catalog — so only `super_admin` can read/write audit logs.
3. **Redundant dual policies** (legacy owner + new RBAC) on many tables are
   harmless but candidates for cleanup.

1. **Permission-key drift on `delivery_areas`.** Its write/extra-view policies
   check `has_permission('pincode:edit'/'pincode:view')` — **singular** — while
   `lib/constants.ts` and the `pincodes` table use **`pincodes:*`** (plural).
   Non-super-admins are likely never granted the singular key, so in practice
   **only `super_admin` can modify delivery areas**.
2. **Orphan `audit_logs` permissions.** Policies reference
   `audit_logs:create` / `audit_logs:view`, which aren't in the
   `PAGE_PERMISSIONS` catalog — so only `super_admin` can read/write audit logs.
3. **Redundant dual policies** (legacy owner + new RBAC) on many tables are
   harmless but candidates for cleanup.
4. **`notifications`** has only a `SELECT` (own) policy — no `INSERT` policy, so
   rows are written only via `service_role` / `SECURITY DEFINER` paths.

---

## 12. Triggers & indexes

**Triggers** (added 2026-07-28 by migrations 009 and 012 — before that there were
none on any `public` table):

| Table | Trigger | Timing | What it enforces |
|-------|---------|--------|------------------|
| `orders` | `trg_orders_totals` | AFTER INSERT / UPDATE OF money cols, **DEFERRED** | `subtotal = Σ order_items.total_price`, `total = subtotal + delivery_charge`, `delivery_charge >= 0`, ≥ 1 line item |
| `order_items` | `trg_order_items_totals` | AFTER INSERT/UPDATE/DELETE, **DEFERRED** | same invariant, from the item side |
| `order_items` | `trg_order_items_price` | BEFORE INSERT/UPDATE | `unit_price` snapped to the catalog on insert; `total_price` always derived |
| `subscription_items` | `trg_subscription_items_price` | BEFORE INSERT/UPDATE | `unit_price` snapped to the catalog on insert, **immutable** after |
| `subscription_daily_orders` | `trg_daily_order_total` | AFTER INSERT / UPDATE OF `total_value`, **DEFERRED** | `total_value = Σ` its items |
| `subscription_daily_order_items` | `trg_daily_order_items_total` | AFTER INSERT/UPDATE/DELETE, **DEFERRED** | same, from the item side |
| `subscriptions` | `trg_guard_subscription_update` | BEFORE UPDATE | non-admins cannot change `user_id` or `payment_method` |
| `order_tracking` | `trg_set_order_tracking_user_id` | BEFORE INSERT/UPDATE | `user_id` = parent order's `user_id` (migration 035) |
| `orders` | `trg_sync_order_tracking_user_id` | AFTER UPDATE, WHEN `user_id` changed | tracking rows follow the order's owner (migration 035) |
| `subscription_pauses` | `trg_guard_direct_pause_insert` | BEFORE INSERT | a customer's direct pause insert cannot start before the order cut-off day (migration 036) |
| `subscription_daily_orders` | `trg_guard_paid_daily_order_delete` | BEFORE DELETE | an order that still holds the customer's money cannot be deleted (migration 037) |
| `subscription_daily_orders` | `trg_guard_daily_order_write` | BEFORE INSERT/UPDATE/DELETE | finalized-day lock: payment fields only via the Daily Ops functions; finalized orders only note/route; nothing on a reconciled day (migration 038) |
| `subscription_daily_order_items` | `trg_guard_daily_order_item_write` | BEFORE INSERT/UPDATE/DELETE | finalized order: only `delivered_qty` 0 … quantity; nothing on a reconciled day (migration 038) |

The deferred ones run at COMMIT, after a parent row and its items are both
written, which makes them agnostic about who did the writing — RPC, edge function,
admin panel or a hand-written `INSERT` all face the same rule. Bypass for
deliberate data repair: `SET LOCAL hetha.skip_money_checks = 'on'` (a session GUC,
so it is unreachable through PostgREST).

Order numbers (`ORD-<timestamp>-<nnnn>`) and `updated_at` are still set **inline
by functions**, not by triggers — except `reviews`, where a
`set_reviews_updated_at()` trigger function exists in the database (confirmed in
the 2026-07-28 function export). The trigger list above was captured with a
table filter that excluded `reviews`, so run query (E) in
[`REFRESH.md`](./db/REFRESH.md) unfiltered to confirm which table it is attached
to. The `rls_auto_enable` **event trigger** exists at the database level (not a
table trigger, so it doesn't appear in `information_schema.triggers`).

- **Indexes:** captured in [`docs/db/indexes.sql`](./db/indexes.sql) — FKs,
  status/date filter columns, and several partial indexes
  (`idx_orders_pending_expires`, `idx_products_in_stock`, `idx_users_is_adhoc`,
  `idx_sub_items_active`, `idx_notif_status`,
  `uq_orders_razorpay_payment_id` — partial unique, one order per Razorpay
  payment). Unique business keys: `uq_cart_user_variant`,
  `uq_sdo_subscription_date`, `uq_review_user_order_product`,
  `uq_admin_permission`, and `payment_intents.razorpay_order_id` /
  `razorpay_payment_id`.

---

## 13. Scheduled jobs (pg_cron)

Verified 2026-06-01 — **exactly one** job is deployed:

| Job | Schedule | What it does |
|-----|----------|--------------|
| `cancel-expired-subscriptions` | `30 18 * * *` (18:30 UTC = 00:00 IST), active | `UPDATE subscriptions SET status='cancelled', cancellation_type='expired' WHERE status='active' AND end_date IS NOT NULL AND end_date < CURRENT_DATE` |

> ⚠ The **wallet daily-deduction job is NOT scheduled.** A `wallet_deduction_cron.sql`
> file existed in the repo but has been deleted as the job was never deployed to pg_cron.
> Today, the daily wallet charge for subscription deliveries must therefore be happening through
> the admin daily-ops finalize path (which stamps
> `subscription_daily_orders.wallet_deducted_at`) or is simply not running yet —
> confirm before relying on it.

---

## 14. Ad-hoc customers & account claiming

Staff can create **ad-hoc** customers (`users.is_adhoc = true`) for walk-in or
phone orders before the customer installs the app. Later the records are merged
onto a real account:

- **Auto-claim:** when a customer signs in, the app calls `claim_adhoc_user`,
  which matches an ad-hoc row by email/phone and reassigns its id to the auth
  user. All child rows (addresses, orders, subscriptions, wallet, …) follow via
  `ON UPDATE CASCADE` FKs to `users(id)`.
- **Admin convert:** the admin panel's "Convert to App User" flow uses the
  **service-role** client to `auth.admin.createUser`, then runs
  `claim_adhoc_user` (rolling back the auth user if the claim fails).

---

## 15. Changing the schema

Because two clients depend on this schema:

1. Write the migration SQL and keep `doc-schema/` (app) and `docs/` (admin)
   mirrors in sync.
2. Update this document and the relevant TypeScript types
   (`Hetha_admin/lib/types.ts`) and Dart models (`Hetha_app/lib/models/`).
3. Check both clients for the changed table/column **before** deploying — a
   column rename can silently break one client.
4. Record the change in the dated `CHANGES_*.md` log.
