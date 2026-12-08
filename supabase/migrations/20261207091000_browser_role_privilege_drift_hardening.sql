-- 2026-12-07 audit: close browser-role privilege drift and stop it recurring.
--
-- 20261016090000 revoked TRUNCATE, TRIGGER and REFERENCES from anon/authenticated (and every anonymous write
-- except page_visits) with a one-time loop over the tables that existed then. Supabase's default privileges
-- still grant ALL on every NEW public table to anon and authenticated, so tables created afterwards were not
-- covered. public.business_payment_accounts (20261102190000, the M-Pesa/bank details customers pay into)
-- revoked anon but explicitly kept only DML for authenticated, leaving TRUNCATE/TRIGGER/REFERENCES in place.
-- TRUNCATE is not subject to row-level security, so any signed-in customer could empty that table.
-- supabase/tests/public_surface_regression.sql reports this against a database with Supabase's default grants.
--
-- Fix: repeat the sweep for every current table and change the default privileges for objects that
-- migrations create (role postgres), so future tables never receive these privileges in the first place.

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT c.oid::regclass AS rel
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p')
  LOOP
    EXECUTE format('REVOKE TRUNCATE, TRIGGER, REFERENCES ON %s FROM anon, authenticated', r.rel);
  END LOOP;

  -- Anonymous visitors write to exactly one table (page_visits analytics); RLS remains the primary control.
  FOR r IN
    SELECT c.oid::regclass AS rel
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND c.relname <> 'page_visits'
  LOOP
    EXECUTE format('REVOKE INSERT, UPDATE, DELETE ON %s FROM anon', r.rel);
  END LOOP;
END $$;

-- Future tables created by migrations: never hand these privileges to browser roles by default.
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE TRUNCATE, TRIGGER, REFERENCES ON TABLES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE INSERT, UPDATE, DELETE ON TABLES FROM anon;

-- Defense in depth: the CMS block editor is staff-only (it checks content permissions internally) and is
-- only ever called by signed-in staff, so anonymous visitors have no reason to execute it.
REVOKE EXECUTE ON FUNCTION public.save_site_page_block(uuid, uuid, text, text, text, jsonb, integer, boolean, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_site_page_block(uuid, uuid, text, text, text, jsonb, integer, boolean, jsonb) TO authenticated, service_role;
