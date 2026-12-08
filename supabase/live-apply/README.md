# Live apply scripts (Supabase SQL Editor)

Used on 2026-12-08 because the live project (`cvjmfplhdlfvqnnmzqcp`) had stopped at `20261104180000` (147 migrations).

- `TOPLINE-LIVE-DIAGNOSTIC-2026-12-08.sql`: read-only. For each migration since 1 Nov 2026, reports whether it is recorded and whether its functions, triggers and policies are actually in effect.
- `TOPLINE-LIVE-CATCHUP-2026-12-08.sql`: applies `20261106120000` … `20261208090000` (32 migrations) in one transaction, records them in `supabase_migrations.schema_migrations`, and prints a verification table. It refuses to run against a different state.

Supabase note: since April 2025 the `postgres` role cannot create or drop triggers on `auth.users` (or alter `auth`/`storage`/`realtime` tables). Policies on `storage.objects` are still allowed. Migrations must not include auth/storage table DDL.

- `TOPLINE-LIVE-RECONCILE-AUDIT4-12-2026-12-08.sql`: run after the catch-up. Applies the net effect of the 9 GitHub-only migrations `20261106150000`–`20261106230000` (8 function bodies, 2 comments, generated from a build of all 188 migrations) and records them, bringing live to 188. A test run on a copy of the live database left it identical to the 188-migration build (functions, policies, triggers, grants).

The diagnostic script predates both revisions, so it now misreports `20261106120000` and does not know the audit migrations. Treat its output as historical only.

- `TOPLINE-LIVE-LINTER-HARDENING-2026-12-08.sql`: run after the reconcile script (live at 188, latest `20261208090000`). Applies migration `20261208100000_database_linter_hardening` (search_path on 3 functions, 4 foreign-key indexes, 3 duplicate indexes dropped, 2 policies rewritten; no data changes), records it, and prints 7 checks. Refuses to run twice. Tested on a 188-migration replica: all checks as expected, and the result passes `supabase/tests/database_linter_regression.sql`.

- `TOPLINE-LIVE-QUOTATION-FLOW-2026-12-08.sql`: run after the linter-hardening script (live at 189, latest `20261208100000`). Applies migration `20261208110000_enquiry_quotation_communication_flow` (enquiry → quotation → communication fixes; only data change is copying `sent_at` to the new `last_sent_at`), records it, and prints 10 checks, the last showing which inbox customer replies will reach. Refuses to run twice. Tested on a 189-migration replica; the result passes `quotation_communication_flow_regression.sql` and `database_linter_regression.sql`.
