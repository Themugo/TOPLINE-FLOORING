-- Regression: a customer whose email is confirmed at signup (INSERT already carries email_confirmed_at) must be
-- linked to the customer portal, whichever auth.users trigger fires first. The portal trigger sorts before the
-- registration trigger, so before 20261106120000 (2026-12-08 version) the link was silently skipped.
BEGIN;
DO $t$
DECLARE u uuid := gen_random_uuid(); u2 uuid := gen_random_uuid(); c uuid;
BEGIN
  INSERT INTO auth.users(id, email, email_confirmed_at, raw_user_meta_data)
  VALUES (u, 'auto-confirmed-' || u || '@t.invalid', now(),
          jsonb_build_object('topline_customer_registration', true, 'name', 'Auto Confirmed', 'phone', '0712000111'));
  SELECT id INTO c FROM public.customers WHERE email = 'auto-confirmed-' || u || '@t.invalid';
  IF c IS NULL THEN RAISE EXCEPTION 'registration did not create the customer record'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customer_portal_access WHERE customer_id = c AND auth_user_id = u AND is_active) THEN
    RAISE EXCEPTION 'auto-confirmed signup was not linked to the customer portal';
  END IF;

  -- Normal flow (confirmation email): not linked at signup, linked when the email is confirmed.
  INSERT INTO auth.users(id, email, email_confirmed_at, raw_user_meta_data)
  VALUES (u2, 'later-confirmed-' || u2 || '@t.invalid', NULL,
          jsonb_build_object('topline_customer_registration', true, 'name', 'Later Confirmed', 'phone', '0712000222'));
  IF EXISTS (SELECT 1 FROM public.customer_portal_access WHERE auth_user_id = u2) THEN
    RAISE EXCEPTION 'unconfirmed signup must not be linked yet';
  END IF;
  UPDATE auth.users SET email_confirmed_at = now() WHERE id = u2;
  IF NOT EXISTS (SELECT 1 FROM public.customer_portal_access WHERE auth_user_id = u2 AND is_active) THEN
    RAISE EXCEPTION 'confirming the email did not link the customer portal';
  END IF;
  RAISE NOTICE 'ok 1 - customer portal linking does not depend on auth trigger order';
END $t$;
ROLLBACK;
