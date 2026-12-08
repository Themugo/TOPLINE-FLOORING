-- Phase 12 regression hardening (reconciled 2026-12-08).
--
-- This migration originally (1) ran `ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY` and (2) rewrote the
-- contact email to toplineflooringandwaterproofing@gmail.com. Both were removed before it reached production:
--   (1) Supabase rejects ALTER TABLE on storage.objects for the postgres role (42501, owned by
--       supabase_storage_admin) and RLS is always enabled on that table;
--   (2) that address is not the business inbox (it is longer than Gmail allows). The owner confirmed the new
--       address as toplinefloorandwaterproofing@gmail.com, applied by 20261208090000_company_contact_email_update.sql.
-- Kept as a no-op so the migration history stays identical across environments.
SELECT 1;
