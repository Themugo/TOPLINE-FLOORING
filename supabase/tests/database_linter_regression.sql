-- Database linter regression: fails if any of the Supabase linter defects cleared by
-- 20261208100000_database_linter_hardening.sql comes back in a later migration.
-- Runs in the local replay harness (supabase/local-test-harness/run-local.sh) and with `supabase test db`.
BEGIN;
DO $$
DECLARE
  v_bad text;
BEGIN
  -- lint 0011: every application function in public pins its search_path.
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_bad
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.prokind IN ('f', 'p')
    AND p.proname <> 'rls_auto_enable'                      -- Supabase-managed helper, not ours
    AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
    AND NOT EXISTS (SELECT 1 FROM unnest(coalesce(p.proconfig, '{}'::text[])) c WHERE c LIKE 'search_path=%');
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'not ok - public functions without a pinned search_path: %', v_bad; END IF;

  -- lint 0001: every public foreign key has an index whose leading columns are exactly the key columns.
  SELECT string_agg(c.conrelid::regclass::text || '.' || c.conname, ', ') INTO v_bad
  FROM pg_constraint c JOIN pg_class t ON t.oid = c.conrelid JOIN pg_namespace n ON n.oid = t.relnamespace
  WHERE c.contype = 'f' AND n.nspname = 'public'
    AND NOT EXISTS (
      SELECT 1 FROM pg_index i
      WHERE i.indrelid = c.conrelid
        AND (i.indkey::int2[])[0:array_length(c.conkey, 1) - 1] @> c.conkey
        AND (i.indkey::int2[])[0:array_length(c.conkey, 1) - 1] <@ c.conkey);
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'not ok - unindexed foreign keys: %', v_bad; END IF;

  -- lint 0009: no two indexes on a public table are identical.
  SELECT string_agg(x.names, '; ') INTO v_bad FROM (
    SELECT string_agg(i.indexrelid::regclass::text, ' = ') AS names
    FROM pg_index i JOIN pg_class t ON t.oid = i.indrelid JOIN pg_namespace n ON n.oid = t.relnamespace
    WHERE n.nspname = 'public'
    GROUP BY i.indrelid, i.indkey::text, i.indclass::text, i.indisunique,
             coalesce(pg_get_expr(i.indexprs, i.indrelid), ''), coalesce(pg_get_expr(i.indpred, i.indrelid), '')
    HAVING count(*) > 1) x;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'not ok - duplicate indexes: %', v_bad; END IF;

  -- lint 0003: policies wrap auth.uid()/auth.jwt()/auth.role() in a scalar sub-select.
  SELECT string_agg(tablename || '.' || policyname, ', ') INTO v_bad
  FROM pg_policies
  WHERE schemaname = 'public'
    AND regexp_replace(coalesce(qual, '') || ' ' || coalesce(with_check, ''),
                       'SELECT auth\.(uid|jwt|role)\(\)', '', 'gi') ~ 'auth\.(uid|jwt|role)\(\)';
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'not ok - policies calling auth functions per row: %', v_bad; END IF;

  -- lint 0013: every public table has RLS enabled.
  SELECT string_agg(c.relname, ', ') INTO v_bad
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND NOT c.relrowsecurity;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'not ok - public tables without RLS: %', v_bad; END IF;

  RAISE NOTICE 'ok - database linter regression';
END $$;
ROLLBACK;
