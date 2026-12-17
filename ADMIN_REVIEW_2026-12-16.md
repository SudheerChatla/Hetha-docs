# Hetha admin panel code review

2026-12-16 · Sudheer Chatla · `Hetha_admin` at commit `d9892dc`

Online copy (Claude Doc): https://claude.ai/artifact/LfLvj84PRPUy19BKCsKf2f

## Summary

The admin panel is in reasonable shape at its core, but it has **1 critical security hole, 1 critical dependency upgrade and 9 high-severity money and data issues** to fix before launch. Every API route checks auth and permission first. The service-role key is used only behind that check. Concurrency on deliveries and daily ops uses version guards, and IST date handling is correct throughout. The main pattern behind the problems: some write paths still **spread the request body into direct table writes** instead of going through validated RPCs. That quietly breaks the "database decides money" rule.

| Severity | Count | Meaning |
| --- | --- | --- |
| Critical | 2 | Exploitable now; fix this week |
| High | 11 | Wrong money or wrong data is possible; fix before launch |
| Medium | 14 | Races, silent failures, hardening |
| Low | 11 | Maintainability, tests, polish |

**Scope and method.** This was a time-boxed review of `Hetha_admin` at commit `d9892dc` (about 26,500 lines of TS/TSX), done in roughly 10 minutes:

- **Read by hand:** the auth layer (`proxy.ts`, `lib/api-auth.ts`, the admin layout, `RouteGuard`, the Supabase clients).
- **Read by two parallel reviewers:** `app/api/admin/**`, `services/**` and the large pages.
- **Spot-checked against the code:** every critical and high item.
- **Gates:** `tsc` is clean, lint shows 2 warnings, and `npm test` passes 60/60.

**Not covered:**

- live RLS and storage policies
- DB `CHECK` and unique constraints
- the smaller pages (banners, reviews, settings) in depth
- UI and accessibility

Items marked "not verified" depend on those.

## Security

One critical hole: a customer can run JavaScript in a staff member's admin session through the printed route sheets. The auth layer itself is sound. Every `/api/admin/*` handler calls `requireAdmin(perm)` first, the service-role client is used only after that gate, and the other routes run under RLS.

| # | Severity | Issue | Where | Failure scenario | Fix |
| --- | --- | --- | --- | --- | --- |
| S1 | Critical | Stored XSS in the print route sheets. Customer name, phone, address, product names and route name are put into HTML without escaping. The browser then writes that HTML into a same-origin `about:blank` window. | `app/api/admin/daily-ops/sheets/route.ts:76-96`, `app/admin/daily-ops/hooks/useDailyOps.ts:552-553` | A customer saves `<img src=x onerror="fetch('/api/admin/customers/<id>/wallet',{method:'POST',...})">` as their name in the app. When staff print sheets, the script runs with the staff session and can credit wallets. With a super admin it can create admins. | Add an `escapeHtml()` (`& < > " '`) and use it on every value. Better, render the sheet as a React print page. Add a CSP (L9). |
| S2 | Critical | `next` 16.2.1 has a critical advisory. `npm audit` also reports `tar` (critical) and `ws`, `sharp`, `postcss`, `nanoid` (high), 10 production advisories in total. | `package.json` | Known framework vulnerabilities are live on the Vercel deploy. | Upgrade to `next@16.5.2` (no breaking semver change), run `npm audit fix`, then run the full gate set. |
| S3 | High | The address update spreads the request body into `update()` and never checks that the address belongs to the customer in the URL. DELETE has the same gap. | `app/api/admin/customers/[id]/addresses/[addressId]/route.ts:12-14, 28-29`, `services/customerService.ts:328-333` | A body with `user_id` moves an address to a different customer. A wrong `addressId` edits someone else's address. | Allow-list the fields (zod), and add `.eq('user_id', id)` to both the update and the delete. |
| S4 | High | Variant updates filter only by variant `id`, not by `product_id`, and `price` is not validated. | `app/api/admin/products/route.ts:196-215` | Editing product A with variant ids from product B changes B's prices. A negative, NaN or string price passes. | Add `.eq('product_id', id)` and require `price > 0`. Do the whole upsert in one RPC (see H6). |
| S5 | Medium | The other create/update routes also spread request bodies (mass assignment): categories, delivery areas, delivery-charge tiers, new addresses. | `categoryService.ts:60-64`, `deliveryService.ts:45-63, 164-188`, `customerService.ts:~317` | Any column, including `id` or flags, can be set from the request. | One zod schema per route, and pass only the parsed fields to the service. |
| S6 | Medium | CSV export is open to formula injection. `csvEscape(null)` can throw, and the unvalidated `route` value goes into `Content-Disposition`. | `app/api/admin/daily-ops/export/route.ts:45, 59-63` | A customer named `=HYPERLINK(...)` runs a formula when staff open the file in Excel. | Prefix cells starting with `= + - @` with `'`, coerce null to `''`, and sanitise the filename. |
| S7 | Medium | Raw PostgREST error messages are returned to the browser, and validation failures come back as 500. | `banners/route.ts:18-20, 34, 66, 99`, `delivery-partners/route.ts`, `dashboard/route.ts`, `categories/route.ts:42, 62`, `products/route.ts:152`, `convert-to-app-user/route.ts:82, 168, 192` | Responses expose table, constraint and RLS names. Ops staff see "500" for simple input mistakes. | Use the existing `errorStatus()` everywhere, map `P0001`→400 and `23505`→409, and return a generic message for 500s (log the detail on the server). |
| S8 | Medium | The notification broadcast has no length or type checks, no cap on `userIds`, and no duplicate protection on `sendToAll`. | `app/api/admin/notifications/route.ts:13-43` | A double-click pushes the same message to every customer twice. | Validate and cap the fields, add a confirm step, and add an idempotency key or a 60-second cooldown. |
| S9 | Low | `delivery-routes` is gated on `delivery_charges:*`. | `app/api/admin/delivery-routes/route.ts:6, 20` | Staff who manage charges can rename routes, and route managers cannot. | Decide the right permission (probably `pincodes:*` or `daily_ops:*`). |

## High: money and data integrity

In several places the admin panel breaks the rule "the database decides money". The worst is the delivery charge: the browser works it out, and the database uses it.

| # | Issue | Where | Failure scenario | Fix |
| --- | --- | --- | --- | --- |
| H1 | The admin "Create order" dialog computes the delivery charge in the browser, and `place_order` honours that value for admin callers. The service also defaults it to `0`. | `CreateOrderDialog.tsx:143-185, 246`, `services/orderService.ts:203, 242` | A tier change makes the browser formula differ from `internal.compute_delivery_charge`, and the customer is charged the wrong amount. Any caller that leaves out the field ships for ₹0, and nothing records it as a waiver. | Default to `null` so the database decides. Send a charge only for a deliberate waiver, behind its own permission, with a logged reason. Show the preview from a database quote RPC. |
| H2 | Subscription "add item" inserts the request body straight into `subscription_items`, skipping the wallet-reserve (039) and cutoff (036) rules. The price is safe because the trigger re-snaps it. | `app/api/admin/subscriptions/route.ts:150-155`, `services/subscriptionService.ts:279-288`, `subscriptions/page.tsx:344-352` | An item is added with yesterday's `item_start_date`, or to a wallet that cannot cover the reserve, and the next run debits it. Quantity has no upper limit. | A `SECURITY DEFINER` RPC `admin_add_subscription_item(sub_id, variant_id, qty)` that sets the start date and enforces the cutoff and reserve. |
| H3 | Subscription PATCH writes any `status` string directly. The cancel path saves other fields first, then calls the RPC, and the read-then-cancel can race. | `app/api/admin/subscriptions/route.ts:84-130`, `subscriptionService.ts:229-265` | `status: 'active'` revives a cancelled subscription. `'paused'` skips the pause RPC and its reserve check. If the cancel RPC fails, half the edit is still saved. | Only accept statuses from a fixed list, and send every status change through its RPC as one call. |
| H4 | Wallet adjustments and admin orders have no idempotency key. Wallet credits need only `customers:edit`. | `customers/[id]/wallet/route.ts:45`, `orders/route.ts:58-59` | A double-click or network retry credits ₹X twice, or places two orders and debits twice. Any customer-support login can issue unlimited ₹100,000 credits. | The client sends a UUID per submit, stored under a unique constraint and checked in the RPC. Disable the button while pending. Add a separate `wallet:adjust` permission. |
| H5 | Three daily-order writes skip the `edit_version` guard used everywhere else. `updateDeliveredQty` checks the quantity in a separate read before writing. | `services/dailyOps/orders.ts:143-197` | Two staff members overwrite each other's delivered quantity, and reconcile then settles the wallet from the wrong number. | Send them through the guarded RPC with `expectedVersion`, as the deliveries page already does. |
| H6 | Product create and update are many separate writes, and most errors are ignored. Images are deleted before the re-insert, whose result is ignored. | `app/api/admin/products/route.ts:78-130, 159-229` | A failed insert leaves a product with no images, or a new product with no variants. The customer app then shows it with no price. | One `admin_upsert_product` RPC (one transaction) that checks every result. |
| H7 | Delivery-charge tiers are saved without checking amounts or weight ranges. | `services/deliveryService.ts:164-188` | A typo saves a negative charge or overlapping ranges, and every non-area order is priced from it. | Validate `charge >= 0`, `min < max` and no overlap. Add DB `CHECK` constraints as the backstop. |
| H8 | The subscriptions list counts removed (soft-deleted) items in "Daily cost". | `services/subscriptionService.ts:52-58`, `subscriptions/page.tsx:512, 525-535` | Staff remove an item, and the list still shows it and overstates the cost. The customer page (which filters `is_active`) disagrees. | Add `.eq('subscription_items.is_active', true)`, and read the per-delivery cost from the database. |
| H9 | The wallet-adjust 2-decimal check uses float maths: `Math.round(a*100) !== a*100`. | `lib/customerSummary.ts:54` | Entering ₹1.10 or ₹0.29 is rejected with "Use at most 2 decimal places" (1.1×100 = 110.00000000000001). | Validate the string with `/^\d+(\.\d{1,2})?$/`. Add a unit test for 1.10 and 0.29. |

## Medium: reliability, races and performance

These cause wrong screens, silent failures or slow pages during busy operations hours. Most are race conditions in the daily-ops and orders flows.

| # | Issue | Where | Failure scenario | Fix |
| --- | --- | --- | --- | --- |
| M1 | The run sheet has no stale-response guard when the date changes. | `app/admin/daily-ops/hooks/useDailyOps.ts:103-135` | Staff switch from day A to day B. A's slower response arrives last, so A's orders show under B's header and staff edit the wrong day. | Add an AbortController or request-sequence ref, as `subscriptions/page.tsx:94,109` already does. Better, move it to `useQuery` keyed on `[date, filters]`. |
| M2 | Realtime UPDATEs on the run sheet copy only `status`, `payment_status` and `is_finalized`. | `useDailyOps.ts:174-182` | Another staff member edits an order. This screen keeps the old `edit_version`, so the next save fails with a 409 and the totals stay stale. | Also merge `edit_version` and `total_value` from `payload.new`, or refetch with a debounce. |
| M3 | The realtime channel is rebuilt on every filter or search change. | `useDailyOps.ts:156-210` | Typing in search closes and reopens the websocket, and events in the gap are lost. | Depend only on `date` and call `fetchOrders` through a ref, as `hooks/useRealtimeSubscription.ts:43-46` does. |
| M4 | Fetches never check `res.ok`, and one can crash the page. | `CreateOrderDialog.tsx:83-100`, `CreateSubscriptionDialog.tsx:99-116`, `subscriptions/page.tsx:139-146`, `useDailyOps.ts:92-97`, `deliveriesService.ts:232` | If the routes API returns `{error}`, `routes.filter` throws. If run status fails to load, the day looks unlocked and Generate stays enabled. | One shared `fetchJson` helper that throws when `!res.ok`, used through `useQuery` so errors show on screen. |
| M5 | Customer details load the full wallet and order history with no limit. | `services/customerService.ts:206-228` | A daily subscriber adds about 365 wallet rows a year. The page slows down, and PostgREST's 1000-row cap silently cuts off older history. | Load the latest 50 with "load more". Take the balance and forecast from `users` / `get_wallet_forecast`, not from summing history. |
| M6 | Creating a delivery-day override is two separate inserts. | `services/dailyOps/overrides.ts:126-160` and `:234-268` | The child insert fails and the cleanup delete also fails. An empty override is left behind and still changes run-sheet generation. | Do both inserts in one RPC (one transaction). |
| M7 | `fetchAll` pages with offsets over live data. | `lib/fetchAll.ts`, used by `dailyOps/orders.ts:65,249` | An order inserted mid-read shifts the pages, so one row is read twice or skipped. | Use keyset paging (`id > last_id`), or read inside one RPC that returns the whole day. |
| M8 | Storage bucket policies for `banners`, `product_images` and categories are not in `docs/db`. Uploads go straight from the browser with the anon key. | `docs/db/policies.sql` (no `storage.objects` policy), upload code in L10 | If a bucket allows writes by any `authenticated` user, a customer app account can upload to, or overwrite, store images. Not verified on live. | Check the live bucket policies. Write them into a migration that allows writes only when `has_permission(...)` is true. |

Two smaller items at the same level:

- **M9: uniqueness checks that race.** `createCustomer` and convert-to-app-user check phone and email, then insert (`customerService.ts:~395-425`, `convert-to-app-user/route.ts:110-140`). `addCategory` uses an unescaped `.ilike(name).single()`, which fails open when `%` or `_` matches several rows. Fix: rely on unique indexes and map `23505` to 409.
- **M10: arrays and dates with no limits.** `userIds`, `subscriptionIds`, bulk pincodes and product variants have no length cap, and the daily-ops `date` is not format-checked (`daily-ops/route.ts:129, 150, 269`). The notifications page loads every device token just to count platforms (`notifications/route.ts:72-78`). Fix: cap arrays (for example 500), validate `YYYY-MM-DD`, and use `count: 'exact', head: true`.

## Low: code quality, maintainability, testing gaps

None of these break production today. They make future changes riskier and slower.

| # | Issue | Where | Fix |
| --- | --- | --- | --- |
| L1 | Pagination uses only the timestamp as its cursor. Rows that share a `created_at` / `placed_at` can be skipped or repeated at page edges. | `services/subscriptionService.ts:79-85`, `services/orderService.ts:121-127` | Use a compound cursor `(created_at, id)`. |
| L2 | The orders page refetches every `['orders']` query on every app-order INSERT. Its 30-minute toast timers are never cleared on unmount. | `app/admin/orders/page.tsx:148-183` | Debounce the invalidation (about 2 s). Clear the timers in the effect cleanup. |
| L3 | The order and subscription dialogs load at most 200 products. Product 201 onwards silently cannot be added. | `CreateOrderDialog.tsx:83`, `CreateSubscriptionDialog.tsx:99` | Use a server-side search box instead of one large list. |
| L4 | `RouteGuard` has no entry for `/admin/ad-hoc`, `banners`, `delivery-partners`, `notifications` or `settings`, so any admin can open those screens. The API still blocks writes, so this is cosmetic. | `components/admin/RouteGuard.tsx:17-30` | Add those routes with their permission keys. Better, generate both the guard and the sidebar from one route table. |
| L5 | Three oversized files: subscriptions page (924 lines, about 25 `useState`s), deliveries page (973 lines), and `useDailyOps` (one hook returning about 60 values). | `app/admin/subscriptions/page.tsx`, `app/admin/deliveries/page.tsx`, `app/admin/daily-ops/hooks/useDailyOps.ts` | Split by concern (list, detail, mutations, realtime) and move fetches to TanStack Query. |
| L6 | No request-body validation library. Each route hand-checks `typeof` and spreads bodies. | all `app/api/admin/**` | Add `zod` schemas per route and parse the body once at the top. |
| L7 | Tests cover formatting, pagination and a few services (8 files, 60 tests). Nothing tests `requireAdmin` or any route's permission gate. | `lib/__tests__`, `services/__tests__` | Add a table-driven test: for every route and method, a caller without the permission gets 403. |
| L8 | Lint has 2 `exhaustive-deps` warnings. | `delivery-areas/page.tsx:46`, `delivery-charges/page.tsx:45` | Wrap the fetchers in `useCallback` or move them to `useQuery`. |
| L9 | Security headers have no Content-Security-Policy. `X-XSS-Protection` is obsolete. | `next.config.ts:3-9` | Add a CSP (`default-src 'self'`, plus the Supabase host for `connect-src`/`img-src`) and drop `X-XSS-Protection`. |
| L10 | Image uploads trust the browser MIME type and file-name extension, with no size cap. A failed DB insert leaves an orphaned file in storage. | `banners/page.tsx:46-60`, `ProductForm.tsx:163-176`, `CategoryClient.tsx:93` | Allow-list the extensions, cap the size (for example 2 MB), and delete the object if the record insert fails. |

## Suggested fix order

Each step is small enough for one commit. Run the admin gates (`tsc`, lint, `npm test`, build) after each, plus the DB suite for any migration.

1. **Today (about 1 hour):** S1 (escape the print sheets) and S2 (`next@16.5.2` + `npm audit fix`). Both are quick and close the only exploitable holes.
2. **One migration, "admin write RPCs":**
    - H1: stop trusting the client delivery charge; default it to `null`.
    - H2: `admin_add_subscription_item`.
    - H3: status changes only through RPCs.
    - H6: `admin_upsert_product`.
    - H7: tier `CHECK` constraints.

    Add each to `verify_money_integrity.mjs` with tests, per CLAUDE.md.
3. **Idempotency (H4):** a request-id column with a unique index on wallet adjustments and admin orders, plus a `wallet:adjust` permission.
4. **Input validation sweep (S3-S5, S7, S8, M9, M10):** add `zod`, one schema per route, ownership filters, and `errorStatus()` everywhere.
5. **Daily-ops reliability (H5, M1-M4, M6, M7):** move `useDailyOps` fetches to TanStack Query, guard the three writes with `edit_version`, and make the override create a single RPC.
6. **Quick wins (H8, H9, M5):** active-only items, the regex decimal check, and paged customer history.
7. **Hardening and cleanup:** CSP (L9), upload limits (L10), a storage-policy migration (M8), RouteGuard coverage (L4), a permission-gate test table (L7), and splitting the three oversized files (L5).
