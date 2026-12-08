-- TOPLINE live apply: migration 20261208100000_database_linter_hardening (2026-12-08)
-- Run once in the Supabase SQL Editor for project cvjmfplhdlfvqnnmzqcp, AFTER the catch-up and audit4-12
-- reconcile scripts (the live database should already have 188 migrations recorded, latest 20261208090000).
-- Paste this file as sent in the chat (not a copy from a Windows folder) and run it as one script.
-- All-or-nothing: if any statement fails, nothing is changed. Safe: no data is modified.

BEGIN;

DO $$
BEGIN
  IF to_regclass('public.project_templates') IS NULL OR to_regclass('public.admin_notification_states') IS NULL THEN
    RAISE EXCEPTION 'STOP: this does not look like the Topline database (expected tables are missing).';
  END IF;
  IF EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '20261208100000') THEN
    RAISE EXCEPTION 'STOP: 20261208100000 (database_linter_hardening) is already recorded. Nothing was changed.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '20261208090000') THEN
    RAISE EXCEPTION 'STOP: prerequisite 20261208090000 (company_contact_email_update) is not recorded. Nothing was changed.';
  END IF;
END $$;

-- 1. Pin search_path ----------------------------------------------------------------------------------
ALTER FUNCTION public.communication_delivery_state_rank(text) SET search_path = '';
ALTER FUNCTION public.set_project_template_created_by() SET search_path = '';
ALTER FUNCTION public.set_project_template_updated_at() SET search_path = '';

-- 2. Cover foreign keys --------------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS communication_certification_runs_performed_by_idx
  ON public.communication_certification_runs (performed_by);
CREATE INDEX IF NOT EXISTS payment_provider_certifications_certified_by_idx
  ON public.payment_provider_certifications (certified_by);
CREATE INDEX IF NOT EXISTS project_documents_uploaded_by_idx
  ON public.project_documents (uploaded_by);
CREATE INDEX IF NOT EXISTS project_templates_created_by_idx
  ON public.project_templates (created_by);

-- 3. Drop exact duplicate indexes (canonical copy kept) -------------------------------------------------
DROP INDEX IF EXISTS public.idx_projects_customer_id;      -- duplicate of projects_customer_idx (customer_id)
DROP INDEX IF EXISTS public.idx_warehouse_stock_product;   -- duplicate of warehouse_stock_product_idx (product_id)
DROP INDEX IF EXISTS public.idx_access_reviews_due;        -- duplicate of idx_access_reviews_status_due (status, review_due_at)

-- 4. Evaluate auth.uid() once per statement --------------------------------------------------------------
ALTER POLICY project_templates_staff_insert ON public.project_templates
  WITH CHECK (
    private.current_user_has_permission('projects'::text, 'insert'::text)
    AND (created_by = (SELECT auth.uid()) OR created_by IS NULL)
  );

ALTER POLICY admin_notification_states_staff ON public.admin_notification_states
  USING (
    user_id = (SELECT auth.uid())
    AND private.current_user_has_permission('projects'::text, 'select'::text)
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND private.current_user_has_permission('projects'::text, 'select'::text)
  );

INSERT INTO supabase_migrations.schema_migrations (version, name)
VALUES ('20261208100000', 'database_linter_hardening');

COMMIT;

-- Verification (each row should show the expected value)
SELECT 'migrations recorded in total (expect 189)' AS check, count(*)::text AS result FROM supabase_migrations.schema_migrations
UNION ALL
SELECT 'latest recorded (expect 20261208100000)', max(version)::text FROM supabase_migrations.schema_migrations
UNION ALL
SELECT 'functions with pinned search_path (expect 3/3)', count(*) FILTER (WHERE EXISTS (SELECT 1 FROM unnest(coalesce(p.proconfig, '{}'::text[])) c WHERE c LIKE 'search_path=%'))::text || '/3'
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public' AND p.proname IN ('communication_delivery_state_rank', 'set_project_template_created_by', 'set_project_template_updated_at')
UNION ALL
SELECT 'new foreign-key indexes (expect 4/4)', count(*)::text || '/4' FROM pg_indexes
 WHERE schemaname = 'public' AND indexname IN ('communication_certification_runs_performed_by_idx', 'payment_provider_certifications_certified_by_idx', 'project_documents_uploaded_by_idx', 'project_templates_created_by_idx')
UNION ALL
SELECT 'duplicate indexes remaining (expect 0)', count(*)::text FROM pg_indexes
 WHERE schemaname = 'public' AND indexname IN ('idx_projects_customer_id', 'idx_warehouse_stock_product', 'idx_access_reviews_due')
UNION ALL
SELECT 'canonical indexes kept (expect 3/3)', count(*)::text || '/3' FROM pg_indexes
 WHERE schemaname = 'public' AND indexname IN ('projects_customer_idx', 'warehouse_stock_product_idx', 'idx_access_reviews_status_due')
UNION ALL
SELECT 'policies calling auth.uid() per row (expect 0)', count(*)::text FROM pg_policies
 WHERE schemaname = 'public'
   AND regexp_replace(coalesce(qual, '') || ' ' || coalesce(with_check, ''), 'SELECT auth\.(uid|jwt|role)\(\)', '', 'gi') ~ 'auth\.(uid|jwt|role)\(\)';
