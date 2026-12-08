-- Database linter hardening (full-system audit, 2026-12-08).
--
-- Clears the remaining Supabase database-linter findings that are real defects. No table, column, row or
-- function behaviour changes; every statement is safe to run on the live project and is idempotent.
--
-- 1. function_search_path_mutable (lint 0011): three public functions ran with the caller's search_path.
--    Their bodies only use pg_catalog built-ins and the schema-qualified auth.uid(), so an empty search_path
--    is safe and removes the object-shadowing risk.
-- 2. unindexed_foreign_keys (lint 0001): four audit/ownership foreign keys had no covering index, so deletes
--    of the referenced auth/staff rows and "who created this" lookups scanned the whole table.
-- 3. duplicate_index (lint 0009): three indexes were exact copies of an older index on the same columns.
--    The canonical (first-created) copy is kept; the later duplicate only cost write amplification.
-- 4. auth_rls_initplan (lint 0003): two policies called auth.uid() once per row instead of once per query.
--    ALTER POLICY keeps each policy's command, roles and permissive mode and only rewrites the expressions.
--
-- Deliberately NOT changed (reviewed, intentional; recorded so future audits do not re-open them):
-- * rls_enabled_no_policy (lint 0008) on internal tables (automation_job_*, brevo_marketing_sync_queue,
--   communication_* worker/state tables, payment_provider_events): RLS on with no policy means deny-all for
--   anon/authenticated; only service-role workers and SECURITY DEFINER functions touch them.
-- * multiple_permissive_policies (lint 0006): staff-permission and owner policies are kept separate on
--   purpose so each access path is auditable and testable on its own; merging them is a performance-only
--   change with authorisation risk and is deferred.
-- * security_definer_view (lint 0010) public.public_projects: intentional. It is the privacy boundary for
--   the public portfolio (active projects only, client name only with consent) and is the only projects
--   surface granted to anon (see 20261102150000_portfolio_client_consent_and_review_privacy.sql).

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
