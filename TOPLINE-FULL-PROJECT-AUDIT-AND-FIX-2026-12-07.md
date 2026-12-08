# Topline Flooring & Waterproofing — Full Project Audit and Fix

Date: 2026-12-07
Baseline: `TOPLINE-FLOORING-FULL-PROJECT-2026-12-06.zip` (176 migrations, 15 edge functions, 177 verify gates)

## What was done differently from earlier passes

Earlier audits ran mostly static (text-matching) gates and could not install dependencies, replay the database or run a browser. This pass executed the real system end to end:

| Check | How | Before | After |
|---|---|---|---|
| TypeScript (app) | `npm run typecheck` | pass | pass |
| ESLint | `npm run lint` | 2 warnings | 0 warnings |
| Production build | `npm run build` | pass, 547 KB entry chunk, 12 MB `dist` | pass, 278 KB entry chunk, 4 MB `dist` |
| Render smoke tests | `npm run test:smoke` | 280/280 | 280/280 |
| Static verify gates | `npm run verify:all` | 193/194 | 194/194 |
| Migration replay | All migrations on scratch PostgreSQL 16 | 176/176 apply | 179/179 apply |
| SQL regression suites | `supabase/local-test-harness/run-local.sh` (Supabase default grants, pgTAP) | **3 failing + 2 un-runnable** | **16/16 pass** |
| Edge functions | `deno check` on all 15 (new gate) | **3 with type errors**, never checked | 15/15 |
| Browser certification | `npm run test:g09-responsive-browser` (6 viewports × 10 routes) | **crashed on every run** | 63/63 |
| Production dependency audit | `npm audit --omit=dev` | 1 high (DOMPurify) | 0 |

## Gaps found and fixed

### Security

1. **Signed-in users could TRUNCATE `business_payment_accounts`.** That table holds the M-Pesa/bank details customers pay into. TRUNCATE ignores row-level security. The Oct-16 hardening revoked TRUNCATE/TRIGGER/REFERENCES only from tables that existed then, and Supabase's default privileges re-grant them on every new table. Fixed by migration `20261207091000_browser_role_privilege_drift_hardening.sql`, which re-sweeps all tables **and** changes the default privileges so future tables can't regress. Regression test added.
2. **Customer replies could land on the wrong customer's timeline.** The Phase 18 rewrite (`20261107200000`) of `record_inbound_communication_worker` attached a message from an email/phone shared by two customers to the *oldest* customer. Fixed by migration `20261207090000_inbound_worker_restore_matching_and_size_bounds.sql`: shared addresses are flagged `ambiguous` for staff review. Regression test added.
3. **Anonymous visitors could execute the staff CMS function `save_site_page_block`.** It checks permissions internally, but anonymous execute was revoked as defense in depth.
4. **DOMPurify (shipped via jsPDF) had a high-severity advisory.** Fixed with non-breaking `npm audit fix`. Production dependencies: 0 vulnerabilities.
5. **The dev server listened on every network interface (`0.0.0.0`)** while Vite 5 has open dev-server advisories. It now binds to `127.0.0.1`. Opt in to LAN/phone testing with `TOPLINE_DEV_HOST=0.0.0.0`.

### Communications (customer replies were effectively broken)

6. **Every real inbound email was recorded with sender `"[object Object]"`.** Brevo sends `From: { Name, Address }`, but `email-inbound` read `From.Email` and then stringified the object, so no reply could ever be matched to a customer. HTML-only emails (`RawTextBody: null`) were also silently dropped. Fixed to read `Address` (still accepting the legacy `Email` shape) and fall back to `ExtractedMarkdownMessage`. Running the real function code before and after confirmed the bug and the fix. Added e2e case `IN-05` with Brevo's documented payload.
7. **Phase 18 also dropped** conversation threading, `match_status`/`match_reason`/`matched_at`, the staff "review" alert for unmatched replies, and the size bounds (bodies up to 262 KB and full raw payloads were stored again, and oversized messages raised errors that made providers retry forever). All restored in migration `20261207090000`, keeping Phase 18's mandatory provider message ID and idempotency.
8. **WhatsApp and Brevo Conversations retried forever on messages without an ID.** The RPC now requires an ID, so the webhook returned 500 and the provider re-sent the whole batch indefinitely, blocking the messages behind it. These messages are now skipped and logged.

### CI / release tooling

9. **The browser certification step crashed on every CI run.** There was a JavaScript syntax error (`})())`) in the mobile-menu probe, and a cleanup race (deleting Chrome's profile while Chrome was still writing) masked the result. Both fixed. Result: 63/63.
10. **Stale SQL tests.** `automation_comms_regression` expected 5 scheduled jobs (there are 6 since `expire_payment_attempts`), and `runtime_contracts` called the inbound worker without the now-mandatory message ID. Both updated.
11. **Live UAT templates and the plain-Postgres stub sat inside `supabase/tests`.** `supabase test db` (run in CI) executes every `.sql` file there through pg_prove. The `_live` templates contain `__G11_ORDER_ID__` placeholders and can never pass unattended. Moved to `supabase/uat/` and `supabase/local-test-harness/`, and all 4 scripts that read them were updated. The harness now mirrors Supabase's default grants, runs every suite on a fresh copy and reports all failures.
12. **Edge functions were never type-checked** (deploy bundles without checking). Added `npm run verify:edge-functions-typecheck` and a CI step with `denoland/setup-deno`. Fixed the type errors it found in `deliver-communications`, `email-inbound` (the bug in #6) and `operations-scheduler`.
13. **The Phase 18 gate only inspected the Phase 18 file**, so it could not see later regressions. It now checks the newest definition of the function and requires matching, threading, size bounds and the skip-without-ID behaviour.
14. Migration count updated 176 → 179 in every gate, the CI env, the deployment guide, the workflow register, the G-23 evidence register and the manifest.

### Public site, SEO and content honesty

15. **Six image files were corrupted** (`public/opengraph.jpg` and five photos in `public/images/`). Every byte ≥ 0x80 had been replaced by the UTF-8 replacement character, most likely by a text-mode copy or upload, and the originals cannot be recovered from this copy. The five photos were unreferenced and added 9 MB of unreadable data to every deploy, so they were removed. A valid 1200×630 `opengraph.jpg` was generated from the brand mark and site fonts.
16. **Shared links showed no preview image.** WhatsApp, Facebook, LinkedIn and X read only static HTML, and `index.html` had no `og:image`, `og:url` or `twitter:*` tags. Added. The runtime SEO hook now falls back to the share card (a square logo crops badly), and its company-name fallback said "Specialized Flooring & Waterproofing" instead of Topline.
17. **Stock photos were presented as Topline's work.** Products without a photo showed a random Unsplash photo of a different floor, portfolio projects without photos showed stock "industrial" shots, and the About page defaulted to a stock photo. The code comments called these "authentic … real commercial projects". Replaced with local branded panels; products now say "Product photo coming soon". The admin "copy the built-in picture into storage" buttons, which existed only to import those stock photos, were removed.
18. The admin SEO preview showed `https://example.com/...`. It now shows the real address (`/product/<id>`, `/service/<id>` and so on).
19. `.env.example` named the business "Flooring & Roofing".

### Performance

20. React and Supabase now build into separately cached vendor chunks. The app entry chunk is 278 KB (75 KB gzipped) instead of 547 KB, so each deploy invalidates only app code.

## New / changed migrations

- `20261207090000_inbound_worker_restore_matching_and_size_bounds.sql`
- `20261207091000_browser_role_privilege_drift_hardening.sql`
- `20261208090000_company_contact_email_update.sql` (added 2026-12-08, see below)

All three replay cleanly after the existing 176 and pass all SQL regression suites.

**Live state found on 2026-12-08:** the live project had stopped at `20261104180000` (147 migrations), so it was also missing 29 migrations from 6–24 Nov (payment, stock, refund, order-number, contact-details and inbound-reply fixes). `supabase/live-apply/TOPLINE-LIVE-CATCHUP-2026-12-08.sql` applies all 32 in one transaction from the SQL Editor, and `TOPLINE-LIVE-DIAGNOSTIC-2026-12-08.sql` reports what is actually in effect. The first attempt failed with `must be owner of relation users`: since April 2025 Supabase blocks trigger DDL on `auth.users`. `20261106120000` was therefore rewritten to fix the same signup-linking bug inside Topline's own functions, with new test `auth_trigger_order_regression.sql`. That test fails on the live state and passes after the fix.

## Follow-up decisions (2026-12-08)

- **Corrupted photos: removed for good.** The owner will re-upload photos through the admin media library if needed. Nothing references them, and the site shows branded panels where photos are missing.
- **Business email changed to `toplinefloorandwaterproofing@gmail.com`.** Updated in the code defaults (`company-defaults.ts`, `cms-defaults.ts`), both `security.txt` files and the hosting gate. Migration `20261208090000` replaces the old address in live company content (contact page, footer, FAQ, SEO, page blocks, site settings) without touching customer data, and is safe to re-run. It was tested against a copy seeded with the original CMS rows.
- **Domain:** the planned move to `toplineflooringandwaterproofing.com` (and its mailbox) has not been applied yet. The site, sitemap, share tags and Vercel/CSP settings still use `toplinefloorandwaterproofing.co.ke`.

## Not fixable from source: needs you or a live environment

- **Dev toolchain upgrade.** Vite 5 / Vitest 2 have dev-only advisories, fixed only in Vite ≥ 6.4.4 and Vitest ≥ 4.1.11. Upgrading hit an npm resolver crash in this environment, so it was not forced. Recommended next step on your machine: `npm i -D vite@^6.4.6 vitest@^4.1.12 @vitejs/plugin-react@^4.7.0`, then run `npm run test:smoke && npm run build`. Until then the dev server is localhost-only.
- **External release gates (unchanged, correctly blocked):** live M-Pesa/payment provider UAT, disaster-recovery drill evidence, inbox deliverability evidence, and the 13 pending G-23 evidence items. These require real provider accounts and people; nothing was fabricated.
- **Live Brevo check:** after deploying `email-inbound`, send one real reply to the inbound address and confirm the sender shows as an email address (not `[object Object]`) in the admin conversations view.

## Reproduce

```bash
npm ci
npm run typecheck && npm run lint && npm run build && npm run test:smoke
npm run verify:all
npm run verify:edge-functions-typecheck            # needs Deno 2
bash supabase/local-test-harness/run-local.sh      # needs PostgreSQL 14+ (pgTAP optional)
npm run test:g09-responsive-browser                # needs Chrome/Chromium, after build
```

## Reconciliation with GitHub main (2026-12-08)

After the push (`91f0818`), GitHub `main` turned out to also contain work that was not in the 2026-12-06 export:

- **9 migrations** `20261106150000`–`20261106230000` (audit4–audit12), never applied to live. Reconciled:
  - audit11 and audit12 lost `ALTER TABLE storage.objects …`, which Supabase rejects (42501).
  - audit12's rewrite of the contact email to `toplineflooringandwaterproofing@gmail.com` was removed. That is not the business inbox and is longer than Gmail allows; the confirmed address is applied by `20261208090000`.
  - Their surviving effect (8 function bodies, 2 comments) is applied to live by `supabase/live-apply/TOPLINE-LIVE-RECONCILE-AUDIT4-12-2026-12-08.sql`. A test run on a copy of the live database leaves it identical to a fresh build of all 188 migrations.
- **`customer-document-download` edge function.** It was missing its `config.toml` entry (now `verify_jwt = true`), and the portal never called it, so customers could see their shared documents but not open them. The portal now has an "Open document" button using five-minute signed links.
- **Frontend gaps that the audit gates expected but no commit delivered:**
  - Checkout payment options now have a "Retry payment options" button instead of a dead end.
  - Dialogs scroll within short phone screens.
- **Removed duplicates and junk** (127 files): 36 stale `scripts/verify-audit-*` copies of the `verify-phase-*` gates (older, with fewer checks), 50 renamed copies of `docs/PHASE*` reports, 40 copies of root `.cmd` scripts under `scripts/operations/`, and an accidental `tatus` file (captured `git diff` output).
- **Documentation and gates:**
  - `SUPABASE_ANON_KEY` and `PAYMENT_CARD_WEBHOOK_SECRET` added to the configuration checklist.
  - The environment-variable gate now also catches single-quoted `Deno.env.get('…')`, which is how these were missed.

Result on the reconciled tree:
- `verify:all` 200/200
- 188/188 migrations replay
- 17/17 SQL suites
- 16/16 edge functions type-check
- 280/280 smoke tests
- build OK
- browser checks 63/63
