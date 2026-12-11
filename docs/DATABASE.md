# Database guide (Milestone 2)

PostgreSQL on Supabase. Dev project: `srs-trading-dev` (Mumbai). Built only from the files in
`supabase/migrations/` — never by hand in the dashboard.

## The big rules (enforced by the database itself)
1. **Every company's data is separate.** Every company-owned row has `company_id`; links between
   tables include `company_id`, so a row can never point at another company's data.
2. **Signed-in users can only read, only their own company, and only after unlocking with their PIN.** Row Level Security is on for
   every table. All changes go through backend domain operations (Milestone 4).
3. **Who sees what** (from each person's permissions):
   - grade names and customers: every staff member
   - rates: `money` or `rates`
   - orders, items, payments: `money`; anything kacha also needs `kacha`
   - cash count: `money` + `today`
   - audit history: `settings` (owner)
   - the weigher (no `money`) sees no amounts at all; the backend gives them a money-free weighing list
4. **Order stages:** estimate → accepted → weighed → done. No skipping or going back. Items can
   only be edited as an estimate; weights only while waiting to be weighed; "weighed" needs every
   item's weight; a finished order can never change. Only estimates can be deleted.
5. **Money records are permanent.** Payments, cash counts, rate history, weigh batches and the audit
   history can't be edited or deleted. A mistake gets a **reversal** (exact opposite amount, linked
   to the original, only once).
6. **Bills can always be reproduced.** Each item stores the rate, cutting rate and density used; each
   order stores the rules used and, when finished, its final amounts (which must add up; no GST on kacha).
7. **Automatic audit history** of every change, with who did it and before/after values.

## Tables
| Area | Table | What it holds |
|---|---|---|
| Company | `companies` | Each business on the platform (SRS Trading first) |
| | `company_settings` | GST %, no-bill %, smallest inch, slip numbering, densities, slip header |
| | `people` | Staff: name, role, permissions, language. *Who* someone is |
| | `private.auth_credentials` | *How* they log in: PIN today; phone/email/passkey/MFA later. Never exposed |
| | `private.session_unlocks` | Which phone/tablet logins are unlocked with a PIN right now (see `docs/LOGIN.md`) |
| Catalog | `materials` | Grades (EN8, SS304…), family, density override, info notes |
| | `material_rates` | Rate **history** (₹/kg and cutting ₹/sq in/cut) with the time each took effect |
| | `current_material_rates` (view) | Latest rate that has started |
| Customers | `customers` | Name, phone, notes |
| | `customer_rates` | Special-rate **history** per customer and grade (empty = removed) |
| | `current_customer_rates` (view) | Current special rates |
| Orders | `orders` | The slip: numbers, customer, stage, rules used, final bill amounts, khata flag |
| | `order_items` | Grade, shape, sizes as typed, mm/inch, **copies of rates and density used**, actual weight |
| | `order_item_lengths` | Each cut length with pieces and cuts (several per item) |
| | `weigh_batches` | One scale reading shared by items weighed together |
| Money | `payments` | Advances, pickup payments, khata payments, reversals. Permanent |
| | `cash_closes` | Daily cash count by the **shop's** date. Saving again adds a newer row |
| Platform | `audit_log` | Who changed what, when, before/after. Permanent |
| | `private.slip_counters` | Next internal and slip numbers (handed out one at a time) |
| | `private.idempotency_keys` | Stops a retried save from happening twice |
| Khata | `old_dues` | Old balances from the paper khata (lump sums or old slips, per side). Permanent; corrected by an exact opposite entry |
| Opening | `opening_imports` | Opening data brought in from Excel (9 Dec 2026): what each import made (`items`), so it is undone together. Never deleted. Its old balances (`old_dues.import_id`) and money with us (payment kind `opening`, mode Adjust — never money in) belong to it |
| Returns | `order_returns` | Steel brought back after a slip is finished (9 Dec 2026): items and kg, the steel's value (no-bill % in), kept back, GST, round-off, credit (adds up), reason, the khata credit (payment kind `return`, mode Adjust, `payments.return_id`), the Tally credit note no. (GST), cancelled by an owner (opposite entries, `sale_return_undo` stock moves). Never deleted; a slip with a return can't be deleted |
| | `reminders` | Every payment reminder someone approved: who, when, number, exact text. Permanent |
| | `private.ai_usage` | Ask Claude questions per company per day (for the daily limit) |
| | `private.jobs` | Background work queue (PDFs, WhatsApp, exports…). Worker comes later |

**Prototype → database names:** payment kind `pay` → `pickup`, `due` → `khata`. New kinds: `refund` (money returned, negative) and `transfer` (advance moved off an order, negative, mode `Adjust`; the matching entry points back with `from_payment_id`). Orders can be `cancelled`. An order payment's
pakka/kacha side comes from its order's bill; only khata payments store a side.

## Commands
```
npm run db:status         # which migrations are applied / pending (changes nothing)
npm run db:migrate        # apply pending migrations, each all-or-nothing, recorded in history
npm run db:test           # database tests; every test is rolled back, leaves no data
npm run db:replay-check   # rebuild everything from the migrations inside a cancelled transaction
npm run auth:e2e          # real login flow over the internet with dev test numbers
npm run domain:e2e        # full order lifecycle over the internet through the api function
npm run db:parity-check   # database slip numbers = @srs/core (2,000 moments, 6 time zones)
npm run seed:dev          # practice copy of SRS Trading in the dev project
npm run functions:deploy  # deploy backend functions (supabase/functions)
```
Migrations are **append-only**: to change something, add a new file. `db:migrate` stops if an
applied file was edited.

## Tests (`supabase/tests/`)
- `01_tenancy` — companies and staff are isolated; no direct writes; bad values refused
- `02_who_sees_what` — 6 test users × every table: exact row counts (60 checks)
- `03_cannot_break_it` — ~45 things that must be refused (stages, finished bills, payments, rates, cross-company links) and the allowed paths
- `05_login_and_pin` — login, PIN rules, lockouts, staff management (see `docs/LOGIN.md`)
- `07_advances_old_dues_reminders` — returning/moving/keeping an advance, cancelling, old balances, reminders log, change-rate permission
- `06_domain_operations` — the backend operations: permissions, companies never mix, retries never happen twice, slip numbers (starting number, daily/yearly in the shop's time zone), weighing, finishing, payment cancellation, cash count, settings, AI limit (see `docs/API.md`)
- `36_opening_import` — opening data from Excel: all saved together; money with us is never money in; only the import writes or reverses its entries; stock comes in once; the undo puts everything back with opposite entries and is refused (naming what) once something was used
- `37_charges_roundoff_checks` — transport / loading charges and the rupee round-off on a finished slip (they must add up, never more than 50 paise, only when the shop rounds), discounts (owners only, never more than is left, never money in), the owner checks at finish (rate below the list / the customer's own rate, steel sold without stock)
- `38_sale_returns` — returns: credit at the slip's rate with GST / no-bill %, kept back, rounded; kg back in stock (a finished stock item opens again); only the return writes or cancels its credit; a slip with a return can't be deleted; the credit note no. closes the card; owners cancel (not after a credit note); the Day book and the CA's month know returns
- `04_structure_guards` — whole-database checks that catch any future table missing RLS, `company_id`, safe links, indexes, write protection or edit protection
