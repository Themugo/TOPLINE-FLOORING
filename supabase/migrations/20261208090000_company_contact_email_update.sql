-- 2026-12-08: the business email changed from toplineflooringandwaterproofin@gmail.com to
-- toplinefloorandwaterproofing@gmail.com (the owner's instruction).
--
-- The public site reads contact details from CMS/settings rows first (the code defaults are only
-- fallbacks), and the original seed (migrations_legacy/..._006_cms_tables.sql) wrote the old address into
-- the contact page, footer and an FAQ answer. Replace the exact old address wherever company content keeps it.
-- Customer data (contact_messages, customer records, communication history) is deliberately NOT touched.
-- Safe to re-run: rows no longer containing the old address are skipped.
--
-- When the new domain (toplineflooringandwaterproofing.com) and its mailbox go live, change the address in
-- Admin > Site settings, or with a follow-up migration of the same shape.

DO $$
DECLARE
  v_old constant text := 'toplineflooringandwaterproofin@gmail.com';
  v_new constant text := 'toplinefloorandwaterproofing@gmail.com';
BEGIN
  UPDATE public.site_settings
     SET setting_value = replace(setting_value::text, v_old, v_new)::jsonb
   WHERE setting_value::text LIKE '%' || v_old || '%';

  UPDATE public.cms_content
     SET content = replace(content::text, v_old, v_new)::jsonb
   WHERE content::text LIKE '%' || v_old || '%';

  UPDATE public.faq_items
     SET answer = replace(answer, v_old, v_new)
   WHERE answer LIKE '%' || v_old || '%';

  UPDATE public.site_content_registry
     SET value = replace(value::text, v_old, v_new)::jsonb
   WHERE value::text LIKE '%' || v_old || '%';

  UPDATE public.site_page_blocks
     SET content = replace(content::text, v_old, v_new)::jsonb
   WHERE content::text LIKE '%' || v_old || '%';

  UPDATE public.site_pages
     SET seo_description = replace(seo_description, v_old, v_new)
   WHERE seo_description LIKE '%' || v_old || '%';

  UPDATE public.seo_pages
     SET meta_description = replace(meta_description, v_old, v_new),
         og_description = replace(og_description, v_old, v_new),
         structured_data = replace(structured_data::text, v_old, v_new)::jsonb
   WHERE coalesce(meta_description, '') || coalesce(og_description, '') || coalesce(structured_data::text, '') LIKE '%' || v_old || '%';

  UPDATE public.site_integration_configs
     SET public_config = replace(public_config::text, v_old, v_new)::jsonb
   WHERE public_config::text LIKE '%' || v_old || '%';
END $$;
