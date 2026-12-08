-- Make customer self-registration link the customer portal regardless of auth trigger order.
--
-- Problem: when Auth confirms an email during INSERT (email confirmation disabled, or an admin-created user),
-- PostgreSQL fires same-event AFTER triggers alphabetically. `on_auth_user_customer_portal` sorts before
-- `on_auth_user_customer_registration`, so the portal link ran before the customer row existed and was skipped.
--
-- The original version of this migration renamed the portal trigger on auth.users so it sorted last. Supabase no
-- longer lets the project's `postgres` role create or drop triggers on auth.users ("must be owner of relation
-- users", 42501), so this version (2026-12-08) fixes the same problem using only Topline's own functions:
--   * the linking rules move into public.link_customer_portal_identity(...);
--   * the existing portal trigger function calls it (unchanged behaviour on confirmation/UPDATE);
--   * the registration trigger function calls it straight after it creates the customer row, so an
--     auto-confirmed signup is linked immediately whichever trigger fires first.
-- No auth.users DDL is performed. The existing triggers stay exactly as they are.

CREATE OR REPLACE FUNCTION public.link_customer_portal_identity(
  p_auth_user_id uuid,
  p_email text,
  p_email_confirmed_at timestamptz
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  matched_customer uuid;
  matched_count integer;
  matched_phones integer;
  existing_customer uuid;
BEGIN
  IF p_auth_user_id IS NULL OR p_email_confirmed_at IS NULL OR p_email IS NULL THEN
    RETURN;
  END IF;

  -- Several records with the same email are the same person when they also share one phone number (a guest who
  -- ordered more than once). Link the oldest. If different phone numbers share the address it is ambiguous, so
  -- nothing is linked automatically.
  SELECT (array_agg(c.id ORDER BY c.created_at ASC))[1], count(*),
         count(DISTINCT right(regexp_replace(coalesce(c.phone,''),'\D','','g'),9))
    INTO matched_customer, matched_count, matched_phones
    FROM public.customers c
   WHERE lower(trim(c.email)) = lower(trim(p_email));

  IF matched_customer IS NULL OR matched_count = 0 OR (matched_count > 1 AND matched_phones > 1) THEN
    RETURN;
  END IF;

  SELECT cpa.customer_id
    INTO existing_customer
    FROM public.customer_portal_access cpa
   WHERE cpa.auth_user_id = p_auth_user_id AND cpa.is_active = true
   LIMIT 1;

  IF existing_customer IS NOT NULL THEN
    UPDATE public.customer_portal_access
       SET last_login = now()
     WHERE auth_user_id = p_auth_user_id AND customer_id = matched_customer;
    RETURN;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.customer_portal_access cpa
     WHERE cpa.customer_id = matched_customer AND cpa.is_active = true
  ) THEN
    RETURN;
  END IF;

  INSERT INTO public.customer_portal_access(customer_id, auth_user_id, is_active, last_login)
  VALUES(matched_customer, p_auth_user_id, true, now())
  ON CONFLICT(customer_id) DO NOTHING;
END;
$function$;

REVOKE ALL ON FUNCTION public.link_customer_portal_identity(uuid, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.link_customer_portal_identity(uuid, text, timestamptz) TO service_role;

-- Portal trigger function (fires on INSERT and when email_confirmed_at changes): same rules, now shared.
CREATE OR REPLACE FUNCTION public.link_customer_portal_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  PERFORM public.link_customer_portal_identity(NEW.id, NEW.email, NEW.email_confirmed_at);
  RETURN NEW;
END;
$function$;

-- Registration trigger function: unchanged, except that it links the portal right after creating the customer.
CREATE OR REPLACE FUNCTION public.prepare_customer_registration()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  registration_requested boolean;
  existing_count integer;
  existing_customer uuid;
  registration_name text;
  registration_phone text;
  registration_company text;
BEGIN
  registration_requested := COALESCE((NEW.raw_user_meta_data ->> 'topline_customer_registration')::boolean, false);
  IF NOT registration_requested OR NEW.email IS NULL THEN
    RETURN NEW;
  END IF;

  registration_name := NULLIF(trim(NEW.raw_user_meta_data ->> 'name'), '');
  registration_phone := NULLIF(trim(NEW.raw_user_meta_data ->> 'phone'), '');
  registration_company := NULLIF(trim(NEW.raw_user_meta_data ->> 'company'), '');

  IF registration_name IS NULL OR registration_phone IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT count(*), (array_agg(c.id))[1]
    INTO existing_count, existing_customer
    FROM public.customers c
   WHERE lower(trim(c.email)) = lower(trim(NEW.email));

  IF existing_count = 1 THEN
    RETURN NEW;
  END IF;

  IF existing_count = 0 THEN
    INSERT INTO public.customers(name, email, phone, company, notes)
    VALUES (
      registration_name,
      lower(trim(NEW.email)),
      registration_phone,
      registration_company,
      'Self-registered customer account; pending email verification.'
    );
    -- Auto-confirmed signups: link now. The portal trigger may already have fired (before this row existed).
    PERFORM public.link_customer_portal_identity(NEW.id, NEW.email, NEW.email_confirmed_at);
  END IF;

  RETURN NEW;
END;
$function$;

COMMENT ON FUNCTION public.link_customer_portal_identity(uuid, text, timestamptz) IS
  'Links a confirmed auth identity to its unique customer record. Called by link_customer_portal_user() (portal trigger) and prepare_customer_registration() (after creating the customer), so linking does not depend on auth.users trigger order.';
