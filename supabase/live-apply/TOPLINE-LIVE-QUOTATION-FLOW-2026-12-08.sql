-- TOPLINE live apply: migration 20261208110000_enquiry_quotation_communication_flow (2026-12-08)
-- Run once in the Supabase SQL Editor for project cvjmfplhdlfvqnnmzqcp. The live database should have 189 migrations
-- recorded, latest 20261208100000 (database_linter_hardening).
-- Paste this file as sent in the chat (not a copy from a Windows folder) and run it as one script.
-- All-or-nothing: if any statement fails, nothing is changed. Existing quotations, leads and messages are kept;
-- the only data change is copying sent_at into the new last_sent_at column for quotations already sent.

BEGIN;

DO $$
BEGIN
  IF to_regclass('public.quotations') IS NULL OR to_regclass('public.communication_inbound') IS NULL THEN
    RAISE EXCEPTION 'STOP: this does not look like the Topline database (expected tables are missing).';
  END IF;
  IF EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '20261208110000') THEN
    RAISE EXCEPTION 'STOP: 20261208110000 (enquiry_quotation_communication_flow) is already recorded. Nothing was changed.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '20261208100000') THEN
    RAISE EXCEPTION 'STOP: prerequisite 20261208100000 (database_linter_hardening) is not recorded. Nothing was changed.';
  END IF;
END $$;

-- Enquiry → quotation → communication flow (full-flow audit, 2026-12-08).
--
-- Closes the gaps found when the whole path was traced from the public forms to delivered messages:
--  1. Intake kept company and area only inside the free-text message, so staff alerts always said
--     "Company: Not provided" and leads had no company. submit_quotation_request now takes p_company and
--     p_area_size (optional, trailing; existing callers are unaffected).
--  2. Contact-form alerts showed "Subject: General Contact Message" and "Location: General Inquiry" instead of
--     the visitor's own subject.
--  3. Nothing ever assigned a quotation number or a validity date. Sending now assigns QT-YYYY-NNNNN and a
--     30-day "valid until" when missing; staff can change the date (set_quotation_valid_until).
--  4. Marking a quotation "sent" emailed nobody unless a customer record already existed, and even then only
--     "Your Topline quotation is sent". The customer now always receives the itemised quotation (number,
--     lines, subtotal, VAT, total, validity, how to accept) at the request's email address, with replies going
--     to the business inbox. The generic one-line "sent" email is no longer queued (it would duplicate it).
--  5. Any status could be set from any other, including "converted" without an order and reopening a converted
--     quotation. Transitions now follow the sales flow; "converted" happens only through conversion.
--  6. Line items could be changed after a quotation was sent, accepted, declined or converted.
--  7. A staff member marking a quotation accepted/declined raised the "customer responded" staff alert.
--  8. Replies from people without a customer record were "unmatched" with no link to their quotation. Inbound
--     messages are now linked by reference (QT-…, RFQ-…, MSG-…) or by a unique open quotation for the sender,
--     the staff notification names the quotation, and the reply is logged on the lead.
--  9. Leads did not follow the quotation (sent → proposal, negotiating, declined → lost).
-- 10. Nothing followed up: a daily job now reminds customers about unanswered quotations once, warns two days
--     before expiry, and sends staff a digest of unanswered requests, expired quotations and pending changes.
-- 11. Customer acknowledgements had no explicit reply-to; replies now go to the staff quotation inbox.
-- 12. The customer portal now receives validity, subtotal, VAT and last-sent date for each quotation.

-- 0. Schema ---------------------------------------------------------------------------------------------
ALTER TABLE public.quotations ADD COLUMN IF NOT EXISTS last_sent_at timestamptz;
UPDATE public.quotations SET last_sent_at = sent_at WHERE last_sent_at IS NULL AND sent_at IS NOT NULL;
COMMENT ON COLUMN public.quotations.last_sent_at IS 'When the quotation was last sent to the customer (sent_at keeps the first send).';

ALTER TABLE public.communication_inbound ADD COLUMN IF NOT EXISTS quotation_id uuid REFERENCES public.quotations(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS communication_inbound_quotation_id_idx ON public.communication_inbound (quotation_id);
CREATE INDEX IF NOT EXISTS quotations_status_last_sent_idx ON public.quotations (status, last_sent_at);

CREATE SEQUENCE IF NOT EXISTS public.quotation_number_seq;
REVOKE ALL ON SEQUENCE public.quotation_number_seq FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.next_quotation_number()
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v text;
BEGIN
  LOOP
    v := 'QT-' || to_char(now() AT TIME ZONE 'Africa/Nairobi', 'YYYY') || '-' || lpad(nextval('public.quotation_number_seq')::text, 5, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.quotations WHERE quotation_number = v);
  END LOOP;
  RETURN v;
END $function$;
REVOKE ALL ON FUNCTION private.next_quotation_number() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.quotation_reference(p_id uuid, p_number text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $function$
  SELECT coalesce(nullif(btrim(p_number), ''), 'RFQ-' || upper(substr(replace(p_id::text, '-', ''), 1, 8)));
$function$;
REVOKE ALL ON FUNCTION private.quotation_reference(uuid, text) FROM PUBLIC, anon, authenticated;

-- One send = one email. The key carries the exact send time, so a revised quotation sent again gets a new email
-- while a retried queue attempt for the same send does not.
CREATE OR REPLACE FUNCTION private.quotation_email_key(p_kind text, p_id uuid, p_at timestamptz)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $function$
  SELECT 'quotation-' || p_kind || ':' || p_id::text || ':' || floor(extract(epoch FROM p_at) * 1000)::bigint::text;
$function$;
REVOKE ALL ON FUNCTION private.quotation_email_key(text, uuid, timestamptz) FROM PUBLIC, anon, authenticated;

-- 1. Intake keeps company and area in their own fields ---------------------------------------------------
DROP FUNCTION IF EXISTS public.submit_quotation_request(text, text, text, text, text, text, text, text, text);
CREATE OR REPLACE FUNCTION public.submit_quotation_request(
  p_name text, p_email text, p_phone text, p_county text DEFAULT NULL, p_project_type text DEFAULT NULL,
  p_service text DEFAULT NULL, p_message text DEFAULT NULL, p_budget_range text DEFAULT NULL, p_timeline text DEFAULT NULL,
  p_company text DEFAULT NULL, p_area_size text DEFAULT NULL)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
DECLARE
  v_lead_id uuid; v_quotation_id uuid;
  v_email text; v_phone text; v_message text; v_company text; v_area text;
BEGIN
  IF length(trim(coalesce(p_name,''))) NOT BETWEEN 2 AND 200 THEN RETURN json_build_object('success',false,'error','Invalid name'); END IF;
  IF trim(coalesce(p_email,'')) !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' OR length(trim(p_email)) > 320 THEN RETURN json_build_object('success',false,'error','Invalid email'); END IF;
  IF length(trim(coalesce(p_phone,''))) NOT BETWEEN 3 AND 30 THEN RETURN json_build_object('success',false,'error','Invalid phone number'); END IF;
  IF length(coalesce(p_county,''))>120 OR length(coalesce(p_project_type,''))>120 OR length(coalesce(p_service,''))>160 OR length(coalesce(p_budget_range,''))>120
     OR length(coalesce(p_timeline,''))>120 OR length(coalesce(p_message,''))>5000 OR length(coalesce(p_company,''))>200 OR length(coalesce(p_area_size,''))>60 THEN
    RETURN json_build_object('success',false,'error','Quotation request is too long');
  END IF;

  v_email := lower(trim(p_email));
  v_phone := trim(p_phone);
  v_message := nullif(trim(coalesce(p_message,'')),'');
  v_company := nullif(trim(coalesce(p_company,'')),'');
  v_area := nullif(trim(coalesce(p_area_size,'')),'');

  -- A double-click or retry of the same enquiry returns the original record instead of creating a duplicate.
  SELECT q.id, q.lead_id INTO v_quotation_id, v_lead_id
  FROM public.quotations q
  WHERE q.email = v_email AND q.created_at > now() - interval '2 minutes'
    AND q.message IS NOT DISTINCT FROM v_message
  ORDER BY q.created_at DESC LIMIT 1;
  IF v_quotation_id IS NOT NULL THEN
    RETURN json_build_object('success',true,'lead_id',v_lead_id,'quotation_id',v_quotation_id,'duplicate',true);
  END IF;

  -- Per-contact limits stop one address or number being used to flood the team or the recipient.
  IF (SELECT count(*) FROM public.quotations WHERE email = v_email AND created_at > now() - interval '1 hour') >= 3
     OR (SELECT count(*) FROM public.quotations WHERE email = v_email AND created_at > now() - interval '24 hours') >= 8
     OR (SELECT count(*) FROM public.quotations WHERE phone = v_phone AND created_at > now() - interval '1 hour') >= 5 THEN
    RETURN json_build_object('success',false,'code','rate_limited',
      'error','Too many enquiries have been sent from these contact details. Please wait a little while before sending another, or call us directly.');
  END IF;

  INSERT INTO public.leads(name,company,email,phone,source,status,budget_range,project_location,notes)
  VALUES(trim(p_name),v_company,v_email,v_phone,'website','new',nullif(trim(coalesce(p_budget_range,'')),''),nullif(trim(coalesce(p_county,'')),''),v_message) RETURNING id INTO v_lead_id;
  INSERT INTO public.quotations(name,email,phone,company,project_type,service,area_size,location,county,budget_range,timeline,message,status,lead_id,customer_id)
  VALUES(trim(p_name),v_email,v_phone,v_company,nullif(trim(coalesce(p_project_type,'')),''),nullif(trim(coalesce(p_service,'')),''),v_area,
         nullif(trim(coalesce(p_county,'')),''),nullif(trim(coalesce(p_county,'')),''),nullif(trim(coalesce(p_budget_range,'')),''),
         nullif(trim(coalesce(p_timeline,'')),''),v_message,'new',v_lead_id,public.get_current_customer_id()) RETURNING id INTO v_quotation_id;
  UPDATE public.leads SET converted_quotation_id=v_quotation_id WHERE id=v_lead_id;
  RETURN json_build_object('success',true,'lead_id',v_lead_id,'quotation_id',v_quotation_id);
END; $function$;
REVOKE ALL ON FUNCTION public.submit_quotation_request(text,text,text,text,text,text,text,text,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_quotation_request(text,text,text,text,text,text,text,text,text,text,text) TO anon,authenticated,service_role;

-- 3/4/5. Sales-flow transitions, numbering, validity --------------------------------------------------------
CREATE OR REPLACE FUNCTION private.quotation_status_allowed(p_from text, p_to text)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = '' AS $function$
  SELECT CASE
    WHEN p_to IS NULL OR p_to = 'converted' OR p_from = 'converted' THEN false
    WHEN p_to = p_from THEN true
    WHEN p_from IN ('new', 'contacted', 'draft') THEN p_to IN ('draft', 'sent', 'rejected')
    WHEN p_from IN ('sent', 'quoted') THEN p_to IN ('draft', 'negotiating', 'accepted', 'rejected')
    WHEN p_from = 'negotiating' THEN p_to IN ('draft', 'sent', 'accepted', 'rejected')
    WHEN p_from IN ('accepted', 'won') THEN p_to IN ('negotiating', 'rejected')
    WHEN p_from IN ('rejected', 'lost') THEN p_to IN ('draft', 'negotiating')
    ELSE false
  END;
$function$;
REVOKE ALL ON FUNCTION private.quotation_status_allowed(text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.transition_quotation_status(p_quotation_id uuid, p_status text, p_reason text DEFAULT NULL::text)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE
  v_q public.quotations%ROWTYPE; v_old text; v_now timestamptz := now();
  v_new text := lower(btrim(coalesce(p_status, ''))); v_recipient text;
BEGIN
  IF NOT private.current_user_has_permission('quotations','update') THEN RAISE EXCEPTION 'Insufficient permission to update quotations'; END IF;
  IF v_new = 'converted' THEN
    RAISE EXCEPTION 'Use "Convert to order" on an accepted quotation; it creates the order and the project.';
  END IF;
  IF v_new NOT IN ('draft','sent','negotiating','accepted','rejected') THEN RAISE EXCEPTION 'Invalid quotation status'; END IF;
  SELECT * INTO v_q FROM public.quotations WHERE id = p_quotation_id FOR UPDATE;
  IF v_q.id IS NULL THEN RAISE EXCEPTION 'Quotation not found'; END IF;
  v_old := v_q.status;
  IF v_old = v_new THEN
    RETURN json_build_object('success',true,'quotation_id',v_q.id,'status',v_new,'previous_status',v_old,'reason',p_reason,'unchanged',true);
  END IF;
  IF NOT private.quotation_status_allowed(v_old, v_new) THEN
    RAISE EXCEPTION 'A quotation that is % cannot be moved to %', v_old, v_new;
  END IF;
  IF v_new = 'sent' THEN
    IF NOT EXISTS (SELECT 1 FROM public.quotation_items WHERE quotation_id = v_q.id) THEN
      RAISE EXCEPTION 'Quotation must contain line items before sending';
    END IF;
    IF coalesce(v_q.total_amount, 0) <= 0 THEN RAISE EXCEPTION 'Quotation total must be greater than zero before sending'; END IF;
    IF v_q.valid_until IS NOT NULL AND v_q.valid_until < current_date THEN
      RAISE EXCEPTION 'The "valid until" date (%) has passed. Set a new date before sending.', v_q.valid_until;
    END IF;
  END IF;

  -- Staff decisions are not customer responses: trg_alert_quotation_response checks this flag.
  PERFORM set_config('topline.quotation_actor', 'staff', true);
  UPDATE public.quotations SET
    status = v_new,
    quotation_number = CASE WHEN v_new = 'sent' THEN coalesce(quotation_number, private.next_quotation_number()) ELSE quotation_number END,
    valid_until = CASE WHEN v_new = 'sent' THEN coalesce(valid_until, current_date + 30) ELSE valid_until END,
    sent_at = CASE WHEN v_new = 'sent' THEN coalesce(sent_at, v_now) ELSE sent_at END,
    last_sent_at = CASE WHEN v_new = 'sent' THEN clock_timestamp() ELSE last_sent_at END,
    responded_at = CASE WHEN v_new IN ('accepted','rejected') THEN coalesce(responded_at, v_now) ELSE responded_at END,
    updated_at = v_now
  WHERE id = v_q.id RETURNING * INTO v_q;
  PERFORM set_config('topline.quotation_actor', '', true);   -- scope the flag to this update only

  IF v_new = 'sent' THEN
    SELECT o.recipient INTO v_recipient FROM public.communication_outbox o
     WHERE o.dedupe_key = private.quotation_email_key('sent', v_q.id, v_q.last_sent_at);
  END IF;

  INSERT INTO public.commercial_lifecycle_events(event_type, quotation_id, metadata, actor_user_id)
  VALUES ('quotation_status_changed', v_q.id, jsonb_build_object('from', v_old, 'to', v_new, 'reason', p_reason), auth.uid());

  RETURN json_build_object('success',true,'quotation_id',v_q.id,'status',v_new,'previous_status',v_old,'reason',p_reason,
    'quotation_number',v_q.quotation_number,'valid_until',v_q.valid_until,
    'customer_email_queued', v_recipient IS NOT NULL, 'customer_email', v_recipient);
END; $function$;
REVOKE ALL ON FUNCTION public.transition_quotation_status(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.transition_quotation_status(uuid, text, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.set_quotation_valid_until(p_quotation_id uuid, p_valid_until date)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE v_status text;
BEGIN
  IF NOT private.current_user_has_permission('quotations','update') THEN RAISE EXCEPTION 'Insufficient permission to update quotations'; END IF;
  SELECT status INTO v_status FROM public.quotations WHERE id = p_quotation_id FOR UPDATE;
  IF v_status IS NULL THEN RETURN json_build_object('success',false,'error','Quotation not found'); END IF;
  IF v_status IN ('accepted','rejected','converted','won','lost') THEN
    RETURN json_build_object('success',false,'error','This quotation is ' || v_status || '; its validity can no longer change.');
  END IF;
  IF p_valid_until IS NULL OR p_valid_until < current_date OR p_valid_until > current_date + 365 THEN
    RETURN json_build_object('success',false,'error','Choose a date between today and one year from now.');
  END IF;
  UPDATE public.quotations SET valid_until = p_valid_until, updated_at = now() WHERE id = p_quotation_id;
  INSERT INTO public.commercial_lifecycle_events(event_type, quotation_id, metadata, actor_user_id)
  VALUES ('quotation_validity_changed', p_quotation_id, jsonb_build_object('valid_until', p_valid_until), auth.uid());
  RETURN json_build_object('success',true,'quotation_id',p_quotation_id,'valid_until',p_valid_until);
END; $function$;
REVOKE ALL ON FUNCTION public.set_quotation_valid_until(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_quotation_valid_until(uuid, date) TO authenticated, service_role;

-- 6. Items are locked once the customer has the quotation ------------------------------------------------
CREATE OR REPLACE FUNCTION private.quotation_items_locked_message(p_status text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $function$
  SELECT CASE
    WHEN p_status IN ('converted', 'won') THEN 'This quotation has been converted to an order; its items can no longer change.'
    WHEN p_status IN ('sent', 'quoted', 'accepted', 'rejected', 'lost') THEN
      'This quotation is ' || p_status || '. Move it back to Draft or Negotiating to change its items, then send it again.'
    ELSE NULL
  END;
$function$;
REVOKE ALL ON FUNCTION private.quotation_items_locked_message(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.upsert_quotation_item_transaction(p_quotation_id uuid, p_item_id uuid DEFAULT NULL::uuid, p_description text DEFAULT NULL::text, p_quantity numeric DEFAULT 1, p_unit text DEFAULT 'sqm'::text, p_unit_price numeric DEFAULT 0, p_product_id uuid DEFAULT NULL::uuid)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE v_id uuid; v_subtotal numeric; v_tax numeric; v_total numeric; v_tax_rate numeric; v_status text; v_locked text;
BEGIN
  IF NOT private.current_user_has_permission('quotations','update') THEN RAISE EXCEPTION 'Insufficient permission to edit quotation items'; END IF;
  SELECT status INTO v_status FROM public.quotations WHERE id=p_quotation_id FOR UPDATE;
  IF NOT FOUND THEN RETURN json_build_object('success',false,'error','Quotation not found'); END IF;
  v_locked := private.quotation_items_locked_message(v_status);
  IF v_locked IS NOT NULL THEN RETURN json_build_object('success',false,'error',v_locked); END IF;
  IF nullif(trim(p_description),'') IS NULL THEN RETURN json_build_object('success',false,'error','Item description is required'); END IF;
  IF p_quantity <= 0 OR p_unit_price < 0 THEN RETURN json_build_object('success',false,'error','Quantity must be positive and price cannot be negative'); END IF;
  IF p_item_id IS NULL THEN
    INSERT INTO public.quotation_items(quotation_id,product_id,description,quantity,unit,unit_price)
    VALUES(p_quotation_id,p_product_id,trim(p_description),p_quantity,coalesce(nullif(trim(p_unit),''),'sqm'),p_unit_price)
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.quotation_items SET product_id=coalesce(p_product_id,product_id),description=trim(p_description),quantity=p_quantity,unit=coalesce(nullif(trim(p_unit),''),unit),unit_price=p_unit_price
    WHERE id=p_item_id AND quotation_id=p_quotation_id RETURNING id INTO v_id;
    IF v_id IS NULL THEN RETURN json_build_object('success',false,'error','Quotation item not found'); END IF;
  END IF;
  SELECT coalesce(sum(line_total),0) INTO v_subtotal FROM public.quotation_items WHERE quotation_id=p_quotation_id;
  SELECT tax_rate INTO v_tax_rate FROM public.quotations WHERE id=p_quotation_id;
  v_tax := round(v_subtotal * coalesce(v_tax_rate,16) / 100,2); v_total := v_subtotal + v_tax;
  UPDATE public.quotations SET subtotal=v_subtotal,tax_amount=v_tax,total_amount=v_total,updated_at=now() WHERE id=p_quotation_id;
  INSERT INTO public.commercial_lifecycle_events(event_type,quotation_id,metadata,actor_user_id)
  VALUES('quotation_item_upserted',p_quotation_id,jsonb_build_object('item_id',v_id,'subtotal',v_subtotal,'total',v_total),auth.uid());
  RETURN json_build_object('success',true,'item_id',v_id,'subtotal',v_subtotal,'tax_amount',v_tax,'total_amount',v_total);
END; $function$;

CREATE OR REPLACE FUNCTION public.remove_quotation_item_transaction(p_item_id uuid)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE v_qid uuid; v_subtotal numeric; v_tax numeric; v_total numeric; v_tax_rate numeric; v_status text; v_locked text;
BEGIN
  IF NOT private.current_user_has_permission('quotations','update') THEN RAISE EXCEPTION 'Insufficient permission to edit quotation items'; END IF;
  SELECT quotation_id INTO v_qid FROM public.quotation_items WHERE id=p_item_id;
  IF v_qid IS NULL THEN RETURN json_build_object('success',false,'error','Quotation item not found'); END IF;
  SELECT status, tax_rate INTO v_status, v_tax_rate FROM public.quotations WHERE id=v_qid FOR UPDATE;
  v_locked := private.quotation_items_locked_message(v_status);
  IF v_locked IS NOT NULL THEN RETURN json_build_object('success',false,'error',v_locked); END IF;
  DELETE FROM public.quotation_items WHERE id=p_item_id;
  SELECT coalesce(sum(line_total),0) INTO v_subtotal FROM public.quotation_items WHERE quotation_id=v_qid;
  v_tax := round(v_subtotal * coalesce(v_tax_rate,16) / 100,2); v_total := v_subtotal + v_tax;
  UPDATE public.quotations SET subtotal=v_subtotal,tax_amount=v_tax,total_amount=v_total,updated_at=now() WHERE id=v_qid;
  INSERT INTO public.commercial_lifecycle_events(event_type,quotation_id,metadata,actor_user_id)
  VALUES('quotation_item_removed',v_qid,jsonb_build_object('item_id',p_item_id,'subtotal',v_subtotal,'total',v_total),auth.uid());
  RETURN json_build_object('success',true,'quotation_id',v_qid,'subtotal',v_subtotal,'tax_amount',v_tax,'total_amount',v_total);
END; $function$;

-- 4/11. The customer always receives the itemised quotation, replies go to the business ----------------------
CREATE OR REPLACE FUNCTION private.queue_quotation_customer_email(p_quotation_id uuid, p_kind text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE
  q public.quotations%ROWTYPE; it record;
  v_recipient text; v_name text; v_ref text; v_items text := ''; v_n integer := 0;
  v_site text := private.topline_site_url(); v_phone text; v_reply text; v_subject text; v_intro text;
  v_body text; v_key text; v_valid text; v_project text; v_queued boolean := false;
BEGIN
  IF p_kind NOT IN ('sent', 'reminder', 'expiry') THEN RAISE EXCEPTION 'Unknown quotation email kind %', p_kind; END IF;
  SELECT * INTO q FROM public.quotations WHERE id = p_quotation_id;
  IF q.id IS NULL THEN RETURN false; END IF;
  v_recipient := lower(btrim(coalesce(q.email, '')));
  IF v_recipient !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' OR length(v_recipient) > 320 THEN RETURN false; END IF;
  IF EXISTS (SELECT 1 FROM public.communication_suppressions s
              WHERE s.email = v_recipient AND s.reason IN ('hard_bounce','invalid_email','spam_complaint')) THEN
    RETURN false;
  END IF;

  FOR it IN SELECT description, quantity, unit, unit_price, line_total FROM public.quotation_items
             WHERE quotation_id = q.id ORDER BY display_order, created_at LOOP
    v_n := v_n + 1;
    IF v_n <= 30 THEN
      v_items := v_items || format(E'- %s: %s %s x KES %s = KES %s\n',
        private.sanitize_inline_text(it.description, 160),
        rtrim(to_char(it.quantity, 'FM999999990.###'), '.'),
        coalesce(private.sanitize_inline_text(it.unit, 20), ''),
        to_char(it.unit_price, 'FM999,999,990.00'), to_char(it.line_total, 'FM999,999,990.00'));
    END IF;
  END LOOP;
  IF v_n = 0 THEN RETURN false; END IF;
  IF v_n > 30 THEN v_items := v_items || format(E'- and %s more item(s), shown in your customer account\n', v_n - 30); END IF;

  v_ref := private.quotation_reference(q.id, q.quotation_number);
  v_name := coalesce(nullif(private.sanitize_inline_text(q.name, 80), ''), 'there');
  v_project := nullif(private.sanitize_inline_text(coalesce(q.project_type, q.service), 120), '');
  v_valid := CASE WHEN q.valid_until IS NOT NULL THEN to_char(q.valid_until, 'DD Mon YYYY') END;
  SELECT nullif(btrim(ss.setting_value->>'phone'), '') INTO v_phone FROM public.site_settings ss WHERE ss.setting_key = 'contact' LIMIT 1;
  v_reply := (private.staff_alert_recipients())[1];

  IF p_kind = 'sent' THEN
    v_key := private.quotation_email_key('sent', q.id, coalesce(q.last_sent_at, q.sent_at, now()));
    v_subject := 'Your quotation ' || v_ref || ' from TOPLINE Flooring & Waterproofing';
    v_intro := 'Thank you for your enquiry. Your quotation is ready; here is a summary.';
  ELSIF p_kind = 'reminder' THEN
    v_key := private.quotation_email_key('reminder', q.id, coalesce(q.last_sent_at, q.sent_at, now()));
    v_subject := 'Reminder: your quotation ' || v_ref || ' is waiting for your response';
    v_intro := 'We sent you this quotation on ' || to_char(coalesce(q.last_sent_at, q.sent_at, now()) AT TIME ZONE 'Africa/Nairobi', 'DD Mon YYYY')
               || ' and wanted to check whether you have any questions. Here is the summary again.';
  ELSE
    v_key := 'quotation-expiry:' || q.id::text || ':' || coalesce(q.valid_until::text, 'none');
    v_subject := 'Your quotation ' || v_ref || ' expires on ' || coalesce(v_valid, 'soon');
    v_intro := 'Your quotation is valid until ' || coalesce(v_valid, 'soon')
               || '. If you would like to go ahead, please respond before then so these prices can be held.';
  END IF;

  v_body := format(
    E'Hello %s,\n\n%s\n\nQuotation: %s\n%sItems:\n%s\nSubtotal: KES %s\n%sTotal: KES %s\n%s\nTo accept the quotation, ask for changes or decline it, sign in to your customer account at %s/portal and open it under Quotations. If you do not have an account yet, create a free one with this email address (%s) and the quotation will appear there automatically.\n\nQuestions? Simply reply to this email%s.\n\nTOPLINE Flooring & Waterproofing',
    v_name, v_intro, v_ref,
    CASE WHEN v_project IS NOT NULL THEN 'Project: ' || v_project || E'\n' ELSE '' END,
    v_items,
    to_char(coalesce(q.subtotal, 0), 'FM999,999,990.00'),
    CASE WHEN coalesce(q.tax_amount, 0) > 0
         THEN format(E'VAT (%s%%): KES %s\n', rtrim(to_char(coalesce(q.tax_rate, 16), 'FM990.99'), '.'), to_char(q.tax_amount, 'FM999,999,990.00'))
         ELSE '' END,
    to_char(coalesce(q.total_amount, 0), 'FM999,999,990.00'),
    CASE WHEN v_valid IS NOT NULL THEN 'Valid until: ' || v_valid || E'\n' ELSE '' END,
    v_site, v_recipient,
    CASE WHEN v_phone IS NOT NULL THEN ' or call us on ' || private.sanitize_inline_text(v_phone, 40) ELSE '' END);

  INSERT INTO public.communication_outbox(customer_id, channel, recipient, subject, message, dedupe_key, reply_to)
  VALUES (q.customer_id, 'email', v_recipient, left(v_subject, 150), v_body, v_key, v_reply)
  ON CONFLICT (dedupe_key) WHERE dedupe_key IS NOT NULL DO NOTHING;
  v_queued := FOUND;

  IF v_queued AND q.lead_id IS NOT NULL THEN
    INSERT INTO public.lead_activities(lead_id, activity_type, subject, content, performed_by)
    VALUES (q.lead_id, 'email', left(v_subject, 200),
            CASE p_kind WHEN 'sent' THEN 'Quotation emailed to ' WHEN 'reminder' THEN 'Reminder emailed to ' ELSE 'Expiry notice emailed to ' END || v_recipient,
            auth.uid());
  END IF;
  RETURN v_queued;
END $function$;
REVOKE ALL ON FUNCTION private.queue_quotation_customer_email(uuid, text) FROM PUBLIC, anon, authenticated;

-- 4/9. What happens when the status changes ----------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.quotation_status_follow_through()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;

  IF NEW.status = 'sent' THEN
    BEGIN
      PERFORM private.queue_quotation_customer_email(NEW.id, 'sent');
    EXCEPTION WHEN OTHERS THEN
      -- Never block the status change; transition_quotation_status reports customer_email_queued = false.
      RAISE WARNING 'Quotation % email could not be queued: %', NEW.id, SQLERRM;
    END;
  END IF;

  IF NEW.lead_id IS NOT NULL THEN
    IF NEW.status IN ('sent', 'quoted') THEN
      UPDATE public.leads SET status = 'proposal', updated_at = now()
       WHERE id = NEW.lead_id AND status IN ('new', 'contacted', 'qualified');
    ELSIF NEW.status = 'negotiating' THEN
      UPDATE public.leads SET status = 'negotiating', updated_at = now()
       WHERE id = NEW.lead_id AND status IN ('new', 'contacted', 'qualified', 'proposal', 'lost');
    ELSIF NEW.status = 'rejected' THEN
      UPDATE public.leads SET status = 'lost', outcome = 'lost',
             lost_reason = coalesce(nullif(btrim(lost_reason), ''), 'Quotation declined'), updated_at = now()
       WHERE id = NEW.lead_id AND status <> 'won';
    END IF;
    IF NEW.status <> 'converted' THEN   -- conversion records its own lead outcome
      INSERT INTO public.lead_activities(lead_id, activity_type, subject, content, performed_by)
      VALUES (NEW.lead_id, 'status_change',
              left('Quotation ' || private.quotation_reference(NEW.id, NEW.quotation_number) || ' is now ' || NEW.status, 200),
              'Previous status: ' || coalesce(OLD.status, 'none'), auth.uid());
    END IF;
  END IF;
  RETURN NEW;
END $function$;
REVOKE ALL ON FUNCTION private.quotation_status_follow_through() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS quotations_status_follow_through ON public.quotations;
CREATE TRIGGER quotations_status_follow_through AFTER UPDATE OF status ON public.quotations
  FOR EACH ROW EXECUTE FUNCTION private.quotation_status_follow_through();

-- 8. Replies are linked to their quotation ----------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.link_inbound_to_quotation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE v_text text; v_ref text; v_ids uuid[]; v_email text; v_phone text;
BEGIN
  IF NEW.quotation_id IS NOT NULL THEN RETURN NEW; END IF;
  v_text := coalesce(NEW.subject, '') || ' ' || left(coalesce(NEW.message, ''), 4000);

  v_ref := upper(substring(v_text FROM '(?i)\m(QT-[0-9]{4}-[0-9]{5})\M'));
  IF v_ref IS NOT NULL THEN
    SELECT array_agg(id) INTO v_ids FROM public.quotations WHERE upper(quotation_number) = v_ref;
  END IF;
  IF coalesce(array_length(v_ids, 1), 0) <> 1 THEN
    v_ref := upper(substring(v_text FROM '(?i)\m(?:RFQ|MSG)-([0-9A-F]{8})\M'));
    IF v_ref IS NOT NULL THEN
      SELECT array_agg(id) INTO v_ids FROM public.quotations WHERE upper(substr(replace(id::text, '-', ''), 1, 8)) = v_ref;
    END IF;
  END IF;
  -- No usable reference: link only when the sender has exactly one open quotation.
  IF coalesce(array_length(v_ids, 1), 0) <> 1 THEN
    v_ids := NULL;
    IF NEW.channel = 'email' THEN
      v_email := lower(btrim(coalesce(NEW.sender, '')));
      v_email := coalesce(substring(v_email FROM '<([^<>[:space:]]+@[^<>[:space:]]+)>'), v_email);
      IF v_email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN
        SELECT array_agg(id) INTO v_ids FROM public.quotations
         WHERE lower(btrim(email)) = v_email AND status IN ('new','contacted','draft','sent','quoted','negotiating')
           AND created_at > now() - interval '180 days';
      END IF;
    ELSE
      v_phone := public.normalize_customer_phone(NEW.sender);
      IF nullif(v_phone, '') IS NOT NULL THEN
        SELECT array_agg(id) INTO v_ids FROM public.quotations
         WHERE public.normalize_customer_phone(phone) = v_phone AND status IN ('new','contacted','draft','sent','quoted','negotiating')
           AND created_at > now() - interval '180 days';
      END IF;
    END IF;
  END IF;
  IF coalesce(array_length(v_ids, 1), 0) = 1 THEN NEW.quotation_id := v_ids[1]; END IF;
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;   -- linking is a convenience; it must never lose an inbound message
END $function$;
REVOKE ALL ON FUNCTION private.link_inbound_to_quotation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS communication_inbound_link_quotation ON public.communication_inbound;
CREATE TRIGGER communication_inbound_link_quotation BEFORE INSERT ON public.communication_inbound
  FOR EACH ROW EXECUTE FUNCTION private.link_inbound_to_quotation();

CREATE OR REPLACE FUNCTION private.log_inbound_quotation_reply()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE v_lead uuid; v_ref text;
BEGIN
  IF NEW.quotation_id IS NULL THEN RETURN NEW; END IF;
  SELECT lead_id, private.quotation_reference(id, quotation_number) INTO v_lead, v_ref FROM public.quotations WHERE id = NEW.quotation_id;
  IF v_lead IS NOT NULL THEN
    INSERT INTO public.lead_activities(lead_id, activity_type, subject, content)
    VALUES (v_lead, CASE WHEN NEW.channel = 'email' THEN 'email' ELSE 'note' END,
            left('Customer reply about ' || v_ref || ' via ' || NEW.channel, 200), left(NEW.message, 2000));
  END IF;
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;
END $function$;
REVOKE ALL ON FUNCTION private.log_inbound_quotation_reply() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS communication_inbound_log_quotation_reply ON public.communication_inbound;
-- AFTER INSERT: provider retries resolved by ON CONFLICT DO NOTHING insert no row, so nothing is logged twice.
CREATE TRIGGER communication_inbound_log_quotation_reply AFTER INSERT ON public.communication_inbound
  FOR EACH ROW EXECUTE FUNCTION private.log_inbound_quotation_reply();

CREATE OR REPLACE FUNCTION private.enrich_inbound_notification_with_quotation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE v_qid uuid; v_ref text; v_name text;
BEGIN
  IF NEW.entity_type <> 'communication' OR NEW.event_type NOT IN ('communication.inbound', 'communication.inbound.review') OR NEW.entity_id IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT i.quotation_id INTO v_qid FROM public.communication_inbound i WHERE i.id = NEW.entity_id;
  IF v_qid IS NULL THEN RETURN NEW; END IF;
  SELECT private.quotation_reference(q.id, q.quotation_number), q.name INTO v_ref, v_name FROM public.quotations q WHERE q.id = v_qid;
  NEW.title := left(CASE WHEN NEW.event_type = 'communication.inbound.review'
                         THEN 'Reply about quotation ' || v_ref || ' from ' || coalesce(private.sanitize_inline_text(v_name, 80), 'a customer') || ' needs review'
                         ELSE 'Customer reply about quotation ' || v_ref END, 150);
  NEW.metadata := coalesce(NEW.metadata, '{}'::jsonb) || jsonb_build_object('quotation_id', v_qid, 'quotation_reference', v_ref);
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;
END $function$;
REVOKE ALL ON FUNCTION private.enrich_inbound_notification_with_quotation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS notification_events_quotation_reply ON public.notification_events;
CREATE TRIGGER notification_events_quotation_reply BEFORE INSERT ON public.notification_events
  FOR EACH ROW EXECUTE FUNCTION private.enrich_inbound_notification_with_quotation();

-- 10. Daily follow-ups ---------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.queue_quotation_follow_ups_worker_360()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private' AS $function$
DECLARE
  r record; v_today date := (now() AT TIME ZONE 'Africa/Nairobi')::date;
  v_reminders integer := 0; v_expiry integer := 0; v_new integer := 0; v_expired integer := 0; v_changes integer := 0;
  v_lines text := ''; v_listed integer := 0; v_digest boolean := false; v_site text := private.topline_site_url();
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Automation worker boundary is service-role only'; END IF;

  -- One reminder per send, three days after it, while the quotation is not about to expire.
  FOR r IN
    SELECT q.id FROM public.quotations q
     WHERE q.status IN ('sent', 'quoted') AND q.last_sent_at < now() - interval '3 days'
       AND (q.valid_until IS NULL OR q.valid_until > v_today + 2)
       AND NOT EXISTS (SELECT 1 FROM public.communication_outbox o
                        WHERE o.dedupe_key = private.quotation_email_key('reminder', q.id, q.last_sent_at))
     ORDER BY q.last_sent_at LIMIT 100
  LOOP
    IF private.queue_quotation_customer_email(r.id, 'reminder') THEN v_reminders := v_reminders + 1; END IF;
  END LOOP;

  -- One notice when a quotation that is still open will expire within two days.
  FOR r IN
    SELECT q.id FROM public.quotations q
     WHERE q.status IN ('sent', 'quoted', 'negotiating') AND q.valid_until BETWEEN v_today AND v_today + 2
       AND NOT EXISTS (SELECT 1 FROM public.communication_outbox o
                        WHERE o.dedupe_key = 'quotation-expiry:' || q.id::text || ':' || q.valid_until::text)
     ORDER BY q.valid_until LIMIT 100
  LOOP
    IF private.queue_quotation_customer_email(r.id, 'expiry') THEN v_expiry := v_expiry + 1; END IF;
  END LOOP;

  -- Staff digest, at most once a day.
  SELECT count(*) INTO v_new FROM public.quotations WHERE status = 'new' AND created_at < now() - interval '24 hours';
  SELECT count(*) INTO v_expired FROM public.quotations WHERE status IN ('sent', 'quoted') AND valid_until < v_today;
  SELECT count(*) INTO v_changes FROM public.quotations WHERE status = 'negotiating' AND updated_at < now() - interval '2 days';
  IF v_new + v_expired + v_changes > 0 AND NOT EXISTS (
       SELECT 1 FROM public.notification_events
        WHERE event_type = 'quotation.follow_up_digest' AND (created_at AT TIME ZONE 'Africa/Nairobi')::date = v_today) THEN
    FOR r IN
      SELECT x.label, x.ref, x.name, x.since FROM (
        SELECT 1 AS ord, 'Unanswered request' AS label, private.quotation_reference(id, quotation_number) AS ref, name, created_at AS since
          FROM public.quotations WHERE status = 'new' AND created_at < now() - interval '24 hours'
        UNION ALL
        SELECT 2, 'Customer asked for changes', private.quotation_reference(id, quotation_number), name, updated_at
          FROM public.quotations WHERE status = 'negotiating' AND updated_at < now() - interval '2 days'
        UNION ALL
        SELECT 3, 'Expired without a response', private.quotation_reference(id, quotation_number), name, valid_until::timestamptz
          FROM public.quotations WHERE status IN ('sent', 'quoted') AND valid_until < v_today
      ) x ORDER BY x.ord, x.since LIMIT 25
    LOOP
      v_listed := v_listed + 1;
      v_lines := v_lines || format(E'- %s: %s, %s (since %s)\n', r.label, r.ref,
        coalesce(private.sanitize_inline_text(r.name, 80), 'Unknown'), to_char(r.since AT TIME ZONE 'Africa/Nairobi', 'DD Mon'));
    END LOOP;
    PERFORM private.queue_staff_alert('quotation.follow_up_digest', 'quotation', NULL,
      'quotation-digest:' || v_today::text,
      'Quotation follow-ups: ' || (v_new + v_expired + v_changes) || ' need attention',
      format(E'Quotations that need attention today:\n\nUnanswered requests (over 24 hours): %s\nCustomers waiting for changes (over 2 days): %s\nSent quotations that expired without a response: %s\n\n%s%s\nOpen the quotations page: %s/admin/quotations',
        v_new, v_changes, v_expired, v_lines,
        CASE WHEN v_new + v_expired + v_changes > v_listed THEN format(E'... and %s more\n', v_new + v_expired + v_changes - v_listed) ELSE '' END,
        v_site),
      NULL, 'warning');
    v_digest := true;
  END IF;

  RETURN jsonb_build_object('success', true, 'customer_reminders', v_reminders, 'expiry_notices', v_expiry,
    'unanswered_requests', v_new, 'awaiting_changes', v_changes, 'expired_unanswered', v_expired, 'staff_digest_queued', v_digest);
END $function$;
REVOKE ALL ON FUNCTION public.queue_quotation_follow_ups_worker_360() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.queue_quotation_follow_ups_worker_360() TO service_role;

-- 2/11. Intake emails: contact subject and location, area line, reply-to on the acknowledgement ----------
CREATE OR REPLACE FUNCTION public.queue_quotation_intake_emails()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE
  v_raw text;
  v_admins text[];
  v_admin text;
  v_index integer := 0;
  v_is_contact boolean;
  v_prefix text;
  v_ref text;
  v_site text := private.topline_site_url();
  v_recipient text;
  v_name text;
  v_name_staff text;
  v_project text;
  v_location text;
  v_timeline text;
  v_customer_subject text;
  v_customer_message text;
  v_staff_subject text;
  v_staff_message text;
  v_received text;
  v_staff_queued boolean := false;
BEGIN
  -- Staff alert recipients: one or more addresses in the communications settings, with the CMS contact email as fallback.
  SELECT ic.public_config->>'quotation_admin_email' INTO v_raw
    FROM public.site_integration_configs ic WHERE ic.integration_key = 'communications.email';
  v_admins := private.parse_notification_recipients(v_raw);
  IF coalesce(array_length(v_admins, 1), 0) = 0 THEN
    SELECT cc.content->>'email' INTO v_raw FROM public.cms_content cc WHERE cc.page = 'contact' AND cc.section = 'info' LIMIT 1;
    v_admins := private.parse_notification_recipients(v_raw);
  END IF;
  IF coalesce(array_length(v_admins, 1), 0) = 0 THEN
    SELECT cc.content->>'email' INTO v_raw FROM public.cms_content cc WHERE cc.page = 'footer' AND cc.section = 'contact' LIMIT 1;
    v_admins := private.parse_notification_recipients(v_raw);
  END IF;
  -- The Admin > Site Settings > Contact email is what the public site shows, so it is the last, most reliable fallback.
  IF coalesce(array_length(v_admins, 1), 0) = 0 THEN
    SELECT ss.setting_value->>'email' INTO v_raw FROM public.site_settings ss WHERE ss.setting_key = 'contact' LIMIT 1;
    v_admins := private.parse_notification_recipients(v_raw);
  END IF;

  -- The Contact page stores its messages with this marker project type.
  v_is_contact := lower(btrim(coalesce(NEW.project_type, ''))) = 'general contact message';
  v_prefix := CASE WHEN v_is_contact THEN 'MSG-' ELSE 'RFQ-' END;
  v_ref := v_prefix || upper(substr(replace(NEW.id::text, '-', ''), 1, 8));
  v_recipient := lower(btrim(coalesce(NEW.email, '')));
  v_name := coalesce(nullif(private.sanitize_inline_text(NEW.name, 80), ''), 'there');
  v_name_staff := coalesce(nullif(private.sanitize_inline_text(NEW.name, 200), ''), 'Unknown');
  -- Contact messages carry the visitor's own subject in `service`; `project_type` is only the contact marker.
  IF v_is_contact THEN
    v_project := coalesce(nullif(private.sanitize_inline_text(CASE WHEN lower(btrim(coalesce(NEW.service, ''))) = 'general contact message' THEN NULL ELSE NEW.service END, 120), ''), 'General enquiry');
    v_location := coalesce(nullif(private.sanitize_inline_text(CASE WHEN lower(btrim(coalesce(NEW.county, NEW.location, ''))) = 'general inquiry' THEN NULL ELSE coalesce(NEW.county, NEW.location) END, 120), ''), 'Not provided');
  ELSE
    v_project := coalesce(nullif(private.sanitize_inline_text(coalesce(NEW.project_type, NEW.service), 120), ''), 'Not specified');
    v_location := coalesce(nullif(private.sanitize_inline_text(coalesce(NEW.county, NEW.location), 120), ''), 'Not specified');
  END IF;
  v_timeline := nullif(private.sanitize_inline_text(NEW.timeline, 120), '');
  v_received := to_char(NEW.created_at AT TIME ZONE 'Africa/Nairobi', 'DD Mon YYYY, HH24:MI') || ' (EAT)';

  IF v_is_contact THEN
    v_customer_subject := 'We received your message (' || v_ref || ')';
    v_customer_message := format(
      E'Hello %s,\n\nThank you for contacting TOPLINE Flooring & Waterproofing. We have received your message and a member of our team will reply to you using the details you provided.\n\nReference: %s\n\nIf you would like to add something, simply reply to this email.\n\nWant to follow your requests and orders online? Create a free account with this email address: %s/portal\n\nTOPLINE Flooring & Waterproofing',
      v_name, v_ref, v_site);
    v_staff_subject := left('New website message ' || v_ref || ' from ' || v_name_staff, 150);
  ELSE
    v_customer_subject := 'We received your quotation request (' || v_ref || ')';
    v_customer_message := format(
      E'Hello %s,\n\nThank you for your quotation request. We have received it and our team will review the details and contact you using the information you provided.\n\nReference: %s\nProject type: %s\nLocation: %s\n%s\nIf anything changes, or you would like to add details, simply reply to this email.\n\nWant to follow this request online? Create a free account with this email address: %s/portal\n\nThis is a transactional acknowledgement, not a marketing subscription.\n\nTOPLINE Flooring & Waterproofing',
      v_name, v_ref, v_project, v_location,
      CASE WHEN v_timeline IS NOT NULL THEN 'Timeline: ' || v_timeline || E'\n' ELSE '' END,
      v_site);
    v_staff_subject := left('New quotation request ' || v_ref || ': ' || left(v_project, 60) || ' - ' || v_name_staff, 150);
  END IF;

  v_staff_message := format(
    E'%s\n\nReference: %s\nReceived: %s\nName: %s\nEmail: %s\nPhone: %s\nCompany: %s\n%sLocation: %s\nTimeline: %s\nBudget range: %s\n\nMessage:\n%s\n\nReply to this email to answer the buyer directly; your reply goes to %s.\nReview and assign follow-up in the admin dashboard: %s/admin/quotations',
    CASE WHEN v_is_contact THEN 'A new message was sent through the website contact form.' ELSE 'A new quotation request was submitted on the website.' END,
    v_ref, v_received, v_name_staff,
    private.sanitize_inline_text(NEW.email, 320),
    private.sanitize_inline_text(NEW.phone, 30),
    coalesce(nullif(private.sanitize_inline_text(NEW.company, 200), ''), 'Not provided'),
    CASE WHEN v_is_contact THEN 'Subject: ' || v_project || E'\n'
         ELSE 'Project: ' || v_project || E'\n'
              || CASE WHEN nullif(private.sanitize_inline_text(NEW.area_size, 60), '') IS NOT NULL
                      THEN 'Area: ' || private.sanitize_inline_text(NEW.area_size, 60) || E'\n' ELSE '' END END,
    v_location,
    coalesce(v_timeline, 'Not provided'),
    coalesce(nullif(private.sanitize_inline_text(NEW.budget_range, 120), ''), 'Not provided'),
    coalesce(nullif(private.sanitize_block_text(NEW.message, 5000), ''), 'Not provided'),
    private.sanitize_inline_text(NEW.email, 320),
    v_site);

  -- Customer acknowledgement: at most two per address per day, never to a bounced or complaining address.
  -- The buyer's free text is deliberately not echoed back (it would let a stranger make us mail attacker-written text).
  IF v_recipient <> ''
     AND (SELECT count(*) FROM public.communication_outbox o
           WHERE o.recipient = v_recipient AND o.dedupe_key LIKE 'quotation-intake:%:customer'
             AND o.created_at > now() - interval '24 hours') < 2
     AND NOT EXISTS (SELECT 1 FROM public.communication_suppressions s
                      WHERE s.email = v_recipient AND s.reason IN ('hard_bounce','invalid_email','spam_complaint')) THEN
    -- "Simply reply to this email" must reach the business inbox, not the no-reply sender.
    INSERT INTO public.communication_outbox(customer_id, channel, recipient, subject, message, dedupe_key, reply_to)
    VALUES (NEW.customer_id, 'email', v_recipient, v_customer_subject, v_customer_message, 'quotation-intake:' || NEW.id::text || ':customer', v_admins[1])
    ON CONFLICT (dedupe_key) WHERE dedupe_key IS NOT NULL DO NOTHING;
  END IF;

  -- Staff alerts: one copy per configured address, each capped at 30 per hour so a flood cannot swamp an inbox.
  -- Replies go to the buyer. Every request is still saved and shown in the admin notifications.
  FOREACH v_admin IN ARRAY v_admins LOOP
    v_index := v_index + 1;
    IF (SELECT count(*) FROM public.communication_outbox o
         WHERE o.recipient = v_admin AND o.dedupe_key LIKE 'quotation-intake:%:admin%'
           AND o.created_at > now() - interval '1 hour') < 30 THEN
      INSERT INTO public.communication_outbox(customer_id, channel, recipient, subject, message, dedupe_key, reply_to)
      VALUES (NULL, 'email', v_admin, v_staff_subject, v_staff_message,
              'quotation-intake:' || NEW.id::text || CASE WHEN v_index = 1 THEN ':admin' ELSE ':admin-' || v_index::text END,
              CASE WHEN v_recipient ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN v_recipient ELSE NULL END)
      ON CONFLICT (dedupe_key) WHERE dedupe_key IS NOT NULL DO NOTHING;
      v_staff_queued := true;
    END IF;
  END LOOP;

  INSERT INTO public.notification_events(event_type, entity_type, entity_id, title, message, severity, audience, metadata)
  VALUES ('quotation.received', 'quotation', NEW.id,
          CASE WHEN v_is_contact THEN 'New website message' ELSE 'New quotation request' END,
          v_staff_message, 'info', 'staff',
          jsonb_build_object('quotation_id', NEW.id, 'reference', v_ref, 'contact_message', v_is_contact,
                             'admin_email_queued', v_staff_queued, 'admin_recipients', coalesce(array_length(v_admins, 1), 0)));
  RETURN NEW;
END; $function$;

-- 4. Generic quotation emails no longer duplicate the itemised "sent" email ---------------------------------
CREATE OR REPLACE FUNCTION public.queue_customer_notification_for_event(p_event_type text, p_entity_id uuid, p_customer_id uuid, p_status text DEFAULT NULL::text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE
  r public.notification_rules%ROWTYPE;
  pref public.customer_notification_preferences%ROWTYPE;
  c public.customers%ROWTYPE;
  v_message text; v_subject text; v_count integer:=0; v_key text; v_status text;
  v_channels integer:=0;
  v_sms_on boolean:=false; v_wa_on boolean:=false; o public.orders%ROWTYPE;
BEGIN
  IF p_customer_id IS NULL THEN RETURN 0; END IF;
  -- Customers are told about states that mean something to them, not internal pipeline steps. A new quotation is
  -- already acknowledged by the quotation-intake email, a draft invoice is not ready to share, and states such as
  -- "contacted", "won" or "lost" are sales jargon ("Your Topline quotation is lost").
  -- A sent quotation is emailed in full by private.queue_quotation_customer_email (to the request's address, account or not).
  IF p_event_type = 'quotation.status' AND lower(coalesce(p_status, '')) NOT IN ('quoted', 'accepted', 'rejected') THEN RETURN 0; END IF;
  IF p_event_type = 'project.status' AND lower(coalesce(p_status, '')) = 'pending' THEN RETURN 0; END IF;
  IF p_event_type = 'invoice.status' AND lower(coalesce(p_status, '')) NOT IN ('sent', 'paid', 'partial', 'overdue', 'cancelled') THEN RETURN 0; END IF;
  v_key:=p_event_type||':'||coalesce(p_entity_id::text,p_customer_id::text)||':'||coalesce(p_status,'updated');
  IF EXISTS (SELECT 1 FROM public.communication_workflow_events WHERE event_key=v_key) THEN
    RETURN COALESCE((SELECT queued_count FROM public.communication_workflow_events WHERE event_key=v_key),0);
  END IF;
  SELECT * INTO r FROM public.notification_rules WHERE event_type=p_event_type AND enabled;
  SELECT * INTO c FROM public.customers WHERE id=p_customer_id;
  IF NOT FOUND OR r.event_type IS NULL THEN
    INSERT INTO public.communication_workflow_events(event_key,event_type,entity_id,customer_id,status,metadata)
    VALUES(v_key,p_event_type,p_entity_id,p_customer_id,'suppressed',jsonb_build_object('reason',CASE WHEN r.event_type IS NULL THEN 'no_enabled_rule' ELSE 'customer_not_found' END));
    RETURN 0;
  END IF;
  -- Only queue SMS/WhatsApp rows when that channel is actually switched on; otherwise they pile up and go out days later.
  SELECT coalesce(bool_or(is_enabled),false) INTO v_sms_on FROM public.site_integration_configs WHERE integration_key='communications.sms';
  SELECT coalesce(bool_or(is_enabled),false) INTO v_wa_on FROM public.site_integration_configs WHERE integration_key='communications.whatsapp';
  INSERT INTO public.customer_notification_preferences(customer_id) VALUES(p_customer_id) ON CONFLICT DO NOTHING;
  SELECT * INTO pref FROM public.customer_notification_preferences WHERE customer_id=p_customer_id;
  v_subject:=replace(r.subject_template,'{{status}}',coalesce(p_status,'updated'));
  v_message:=replace(replace(r.message_template,'{{status}}',coalesce(p_status,'updated')),'{{customer_name}}',coalesce(nullif(private.sanitize_inline_text(c.name,60),''),'Customer'));

  IF p_event_type='order.status' AND lower(coalesce(p_status,''))='pending' THEN
    SELECT * INTO o FROM public.orders WHERE id=p_entity_id;
    IF FOUND THEN
      v_subject:='We received your order '||coalesce(o.order_number,'');
      v_message:=format(E'Hello %s, thank you for your order. We have received it.\n\nOrder: %s\n\n%s\n\nPayment method: %s\n\nTrack your order here: %s/track-order',
        coalesce(nullif(private.sanitize_inline_text(c.name,60),''),'Customer'), coalesce(o.order_number,'n/a'),
        private.order_breakdown_text(o.subtotal,o.discount_amount,o.delivery_charge,o.total_amount), coalesce(nullif(private.sanitize_inline_text(o.payment_method,40),''),'not chosen yet'), private.topline_site_url());
      IF o.payment_method='bank_transfer' THEN
        v_message:=v_message||E'\n\n'||private.manual_payment_instructions_text(coalesce(o.order_number,''));
      END IF;
    END IF;
  END IF;

  -- Order confirmations/status changes are transactional; keep them enabled even if optional email notifications are off.
  IF r.email_enabled AND (pref.email_enabled OR p_event_type = 'order.status') AND nullif(trim(c.email),'') IS NOT NULL THEN
    INSERT INTO public.communication_outbox(customer_id,channel,recipient,subject,message,dedupe_key)
    VALUES(p_customer_id,'email',trim(c.email),v_subject,v_message,v_key||':email') ON CONFLICT DO NOTHING;
    IF FOUND THEN v_count:=v_count+1; END IF;
  END IF;
  IF v_sms_on AND r.sms_enabled AND pref.sms_enabled AND nullif(public.normalize_customer_phone(c.phone),'') IS NOT NULL THEN
    INSERT INTO public.communication_outbox(customer_id,channel,recipient,message,dedupe_key)
    VALUES(p_customer_id,'sms',public.normalize_customer_phone(c.phone),v_message,v_key||':sms') ON CONFLICT DO NOTHING;
    IF FOUND THEN v_count:=v_count+1; END IF;
  END IF;
  IF v_wa_on AND r.whatsapp_enabled AND pref.whatsapp_enabled AND nullif(public.normalize_customer_phone(c.phone),'') IS NOT NULL THEN
    INSERT INTO public.communication_outbox(customer_id,channel,recipient,subject,message,dedupe_key)
    VALUES(p_customer_id,'whatsapp',public.normalize_customer_phone(c.phone),v_subject,v_message,v_key||':whatsapp') ON CONFLICT DO NOTHING;
    IF FOUND THEN v_count:=v_count+1; END IF;
  END IF;
  v_channels := (CASE WHEN r.email_enabled AND (pref.email_enabled OR p_event_type = 'order.status') AND nullif(trim(c.email),'') IS NOT NULL THEN 1 ELSE 0 END)
              + (CASE WHEN v_sms_on AND r.sms_enabled AND pref.sms_enabled AND nullif(public.normalize_customer_phone(c.phone),'') IS NOT NULL THEN 1 ELSE 0 END)
              + (CASE WHEN v_wa_on AND r.whatsapp_enabled AND pref.whatsapp_enabled AND nullif(public.normalize_customer_phone(c.phone),'') IS NOT NULL THEN 1 ELSE 0 END);
  v_status:=CASE WHEN v_count>0 THEN CASE WHEN v_count<v_channels THEN 'partially_queued' ELSE 'queued' END ELSE 'suppressed' END;
  INSERT INTO public.communication_workflow_events(event_key,event_type,entity_id,customer_id,status,queued_count,metadata)
  VALUES(v_key,p_event_type,p_entity_id,p_customer_id,v_status,v_count,jsonb_build_object('configured_channels',v_channels,'status',p_status));
  RETURN v_count;
END; $function$;

-- 7. The "customer responded" alert fires only for customer responses -------------------------------------
CREATE OR REPLACE FUNCTION private.trg_alert_quotation_response()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE v_ref text := 'RFQ-' || upper(substr(replace(NEW.id::text, '-', ''), 1, 8)); v_note text;
BEGIN
  IF NEW.responded_at IS NULL OR NEW.responded_at IS NOT DISTINCT FROM OLD.responded_at THEN RETURN NEW; END IF;
  -- transition_quotation_status marks staff decisions; only the customer's own response raises this alert.
  IF current_setting('topline.quotation_actor', true) = 'staff' THEN RETURN NEW; END IF;
  IF lower(coalesce(NEW.status, '')) NOT IN ('accepted', 'rejected', 'negotiating') THEN RETURN NEW; END IF;
  v_note := substring(coalesce(NEW.message, '') FROM '(?s)\[Customer response[^\]]*\]\s*(.*)$');
  PERFORM private.queue_staff_alert('quotation.responded', 'quotation', NEW.id,
    'quotation-response:' || NEW.id::text || ':' || to_char(NEW.responded_at, 'YYYYMMDDHH24MISS'),
    'Customer ' || lower(NEW.status) || ' quotation ' || coalesce(NEW.quotation_number, v_ref),
    format(E'A customer responded to a quotation.\n\nQuotation: %s\nCustomer: %s\nEmail: %s\nPhone: %s\nNew status: %s\nTotal: KES %s\n%s\nReview it in the admin dashboard: %s/admin/quotations',
      coalesce(NEW.quotation_number, v_ref), private.sanitize_inline_text(NEW.name, 200), private.sanitize_inline_text(NEW.email, 320),
      private.sanitize_inline_text(NEW.phone, 30), NEW.status, to_char(coalesce(NEW.total_amount, 0), 'FM999,999,990.00'),
      CASE WHEN nullif(btrim(v_note), '') IS NOT NULL THEN E'\nCustomer note:\n' || private.sanitize_block_text(v_note, 1500) || E'\n' ELSE '' END,
      private.topline_site_url()),
    NEW.email, CASE WHEN lower(NEW.status) = 'accepted' THEN 'success' ELSE 'warning' END);
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN RETURN NEW;
END $function$;

-- 12. Portal: validity, subtotal and VAT for each quotation -----------------------------------------------
CREATE OR REPLACE FUNCTION public.get_customer_portal_360()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE cid uuid;
BEGIN
  cid := public.get_current_customer_id();
  IF cid IS NULL THEN
    RAISE EXCEPTION 'Customer portal access is not available for this account';
  END IF;

  RETURN jsonb_build_object(
    'customer', (SELECT jsonb_build_object('id', c.id, 'name', c.name, 'email', c.email, 'phone', c.phone, 'company', c.company) FROM public.customers c WHERE c.id = cid),
    'quotations', COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'id',q.id,'quotation_number',q.quotation_number,'project_type',q.project_type,'service',q.service,
      'status',q.status,'total_amount',q.total_amount,'created_at',q.created_at,
      'subtotal',q.subtotal,'tax_rate',q.tax_rate,'tax_amount',q.tax_amount,'valid_until',q.valid_until,'last_sent_at',q.last_sent_at,
      'items',COALESCE((SELECT jsonb_agg(jsonb_build_object('description',qi.description,'quantity',qi.quantity,'unit',qi.unit,'unit_price',qi.unit_price,'line_total',qi.line_total) ORDER BY qi.display_order,qi.created_at) FROM public.quotation_items qi WHERE qi.quotation_id=q.id),'[]'::jsonb)
    ) ORDER BY q.created_at DESC) FROM public.quotations q WHERE q.status <> 'draft' AND (q.customer_id=cid OR (q.customer_id IS NULL AND lower(q.email)=lower((SELECT c.email FROM public.customers c WHERE c.id=cid))))), '[]'::jsonb),
    'orders', COALESCE((SELECT jsonb_agg(jsonb_build_object('id',o.id,'order_number',o.order_number,'status',o.status,'payment_status',o.payment_status,'payment_method',o.payment_method,'customer_phone',o.customer_phone,'total_amount',o.total_amount,'created_at',o.created_at,'notes',o.notes,'items',COALESCE((SELECT jsonb_agg(jsonb_build_object('product_name',oi.product_name,'quantity',oi.quantity,'unit',oi.unit,'unit_price',oi.unit_price) ORDER BY oi.created_at) FROM public.order_items oi WHERE oi.order_id=o.id),'[]'::jsonb)) ORDER BY o.created_at DESC) FROM public.orders o WHERE o.customer_id=cid OR (o.customer_id IS NULL AND lower(o.customer_email)=lower((SELECT c.email FROM public.customers c WHERE c.id=cid)))), '[]'::jsonb),
    'projects', COALESCE((SELECT jsonb_agg(jsonb_build_object('id',p.id,'project_number',p.project_number,'title',p.title,'project_type',p.project_type,'service_type',p.service_type,'location',p.location,'status',p.status,'progress_percentage',p.progress_percentage,'progress_notes',p.progress_notes,'start_date',p.start_date,'end_date',p.end_date,'completion_date',p.completion_date,'project_value',p.project_value,'description',p.description,'completion_notes',p.completion_notes) ORDER BY p.created_at DESC) FROM public.projects p WHERE p.customer_id=cid),'[]'::jsonb),
    'invoices', COALESCE((SELECT jsonb_agg(jsonb_build_object('id',i.id,'invoice_number',i.invoice_number,'status',i.status,'subtotal',i.subtotal,'tax_amount',i.tax_amount,'total_amount',i.total_amount,'amount_paid',i.amount_paid,'due_date',i.due_date,'pdf_url',i.pdf_url,'created_at',i.created_at,'notes',i.notes,'items',COALESCE((SELECT jsonb_agg(jsonb_build_object('description',ii.description,'quantity',ii.quantity,'unit_price',ii.unit_price,'line_total',ii.line_total) ORDER BY ii.display_order,ii.created_at) FROM public.invoice_items ii WHERE ii.invoice_id=i.id),'[]'::jsonb)) ORDER BY i.created_at DESC) FROM public.invoices i WHERE i.customer_id=cid AND i.status <> 'draft'),'[]'::jsonb),
    'service_cases', COALESCE((SELECT jsonb_agg(jsonb_build_object('id',s.id,'case_number',s.case_number,'type',s.type,'status',s.status,'priority',s.priority,'issue_title',s.issue_title,'description',s.description,'reported_at',s.reported_at,'scheduled_date',s.scheduled_date,'resolution',s.resolution,'resolved_at',s.resolved_at,'project_id',s.project_id,'order_id',s.order_id) ORDER BY s.created_at DESC) FROM public.service_cases s WHERE s.customer_id=cid),'[]'::jsonb),
    'site_visits', COALESCE((SELECT jsonb_agg(jsonb_build_object('id',v.id,'scheduled_date',v.scheduled_date,'scheduled_time',v.scheduled_time,'visit_type',v.visit_type,'status',v.status,'visit_notes',v.visit_notes,'project_id',v.project_id,'quotation_id',v.quotation_id) ORDER BY v.scheduled_date DESC NULLS LAST,v.created_at DESC) FROM public.site_visits v WHERE v.customer_id=cid),'[]'::jsonb),
    'installations', COALESCE((SELECT jsonb_agg(jsonb_build_object('id',ins.id,'installation_number',ins.installation_number,'scheduled_date',ins.scheduled_date,'scheduled_time',ins.scheduled_time,'status',ins.status,'notes',ins.notes,'progress_photos',ins.progress_photos,'customer_confirmation',ins.customer_confirmation,'completion_certificate',ins.completion_certificate,'project_id',ins.project_id,'order_id',ins.order_id) ORDER BY ins.scheduled_date DESC NULLS LAST,ins.created_at DESC) FROM public.installations ins LEFT JOIN public.projects p ON p.id=ins.project_id LEFT JOIN public.orders o ON o.id=ins.order_id WHERE p.customer_id=cid OR o.customer_id=cid),'[]'::jsonb),
    'summary', jsonb_build_object('active_projects',(SELECT count(*) FROM public.projects p WHERE p.customer_id=cid AND p.status IN ('pending','scheduled','in_progress')),'open_orders',(SELECT count(*) FROM public.orders o WHERE o.customer_id=cid AND o.status NOT IN ('completed','cancelled')),'outstanding_invoices',COALESCE((SELECT sum(GREATEST(i.total_amount-i.amount_paid,0)) FROM public.invoices i WHERE i.customer_id=cid AND i.status NOT IN ('paid','cancelled','draft')),0),'open_service_cases',(SELECT count(*) FROM public.service_cases s WHERE s.customer_id=cid AND s.status NOT IN ('resolved','closed','rejected')))
  );
END;
$function$;

-- 10. Scheduler boundary accepts the quotation follow-up job ------------------------------------------------
CREATE OR REPLACE FUNCTION public.start_automation_job(p_job_key text, p_lock_seconds integer DEFAULT 300, p_trigger_source text DEFAULT 'scheduler'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE
  v_now timestamptz:=now(); v_lock public.automation_job_locks%ROWTYPE; v_run_id uuid;
  v_lock_seconds integer:=greatest(30,least(coalesce(p_lock_seconds,300),3600));
  v_job text:=lower(trim(coalesce(p_job_key,'')));
BEGIN
  IF auth.role()<>'service_role' THEN RAISE EXCEPTION 'Automation worker boundary is service-role only'; END IF;
  IF v_job NOT IN ('deliver_communications','expire_inventory_reservations','reconcile_payment_provider_events','reconcile_communications','invoice_reminders','expire_payment_attempts','quotation_follow_ups') THEN
    RAISE EXCEPTION 'Unsupported automation job';
  END IF;
  SELECT * INTO v_lock FROM public.automation_job_locks WHERE job_key=v_job FOR UPDATE;
  IF FOUND AND v_lock.locked_until>v_now THEN
    RETURN jsonb_build_object('acquired',false,'job_key',v_job,'run_id',v_lock.run_id,'locked_until',v_lock.locked_until);
  END IF;
  IF FOUND THEN
    UPDATE public.automation_job_runs SET status='timed_out',finished_at=v_now,error_message='Worker lock expired before completion' WHERE id=v_lock.run_id AND status='running';
  END IF;
  INSERT INTO public.automation_job_runs(job_key,status,trigger_source) VALUES(v_job,'running',left(coalesce(nullif(trim(p_trigger_source),''),'scheduler'),80)) RETURNING id INTO v_run_id;
  INSERT INTO public.automation_job_locks(job_key,run_id,locked_until,updated_at)
  VALUES(v_job,v_run_id,v_now+make_interval(secs=>v_lock_seconds),v_now)
  ON CONFLICT(job_key) DO UPDATE SET run_id=excluded.run_id,locked_until=excluded.locked_until,updated_at=excluded.updated_at;
  RETURN jsonb_build_object('acquired',true,'job_key',v_job,'run_id',v_run_id,'locked_until',v_now+make_interval(secs=>v_lock_seconds));
END; $function$;

INSERT INTO public.automation_job_settings(job_key, title, description, cron_expression) VALUES
 ('quotation_follow_ups', 'Quotation follow-ups',
  'Reminds customers once about quotations awaiting a response, warns two days before a quotation expires, and sends staff a daily digest of unanswered requests, pending changes and expired quotations.',
  '15 6 * * *')
ON CONFLICT (job_key) DO NOTHING;

SELECT private.ensure_automation_schedule();

INSERT INTO supabase_migrations.schema_migrations (version, name)
VALUES ('20261208110000', 'enquiry_quotation_communication_flow');

COMMIT;

-- Verification (each row should show the expected value)
SELECT 'migrations recorded in total (expect 190)' AS check, count(*)::text AS result FROM supabase_migrations.schema_migrations
UNION ALL
SELECT 'latest recorded (expect 20261208110000)', max(version)::text FROM supabase_migrations.schema_migrations
UNION ALL
SELECT 'intake takes company and area (expect true)', (to_regprocedure('public.submit_quotation_request(text,text,text,text,text,text,text,text,text,text,text)') IS NOT NULL)::text
UNION ALL
SELECT 'old 9-argument intake removed (expect true)', (to_regprocedure('public.submit_quotation_request(text,text,text,text,text,text,text,text,text)') IS NULL)::text
UNION ALL
SELECT 'new functions present (expect 7/7)', (
  (to_regprocedure('public.set_quotation_valid_until(uuid,date)') IS NOT NULL)::int + (to_regprocedure('public.queue_quotation_follow_ups_worker_360()') IS NOT NULL)::int
  + (to_regprocedure('private.queue_quotation_customer_email(uuid,text)') IS NOT NULL)::int + (to_regprocedure('private.quotation_status_allowed(text,text)') IS NOT NULL)::int
  + (to_regprocedure('private.next_quotation_number()') IS NOT NULL)::int + (to_regprocedure('private.link_inbound_to_quotation()') IS NOT NULL)::int
  + (to_regprocedure('private.quotation_email_key(text,uuid,timestamp with time zone)') IS NOT NULL)::int)::text || '/7'
UNION ALL
SELECT 'new triggers present (expect 4/4)', count(*)::text || '/4' FROM pg_trigger
 WHERE NOT tgisinternal AND tgname IN ('quotations_status_follow_through','communication_inbound_link_quotation','communication_inbound_log_quotation_reply','notification_events_quotation_reply')
UNION ALL
SELECT 'new columns present (expect 2/2)', count(*)::text || '/2' FROM information_schema.columns
 WHERE table_schema = 'public' AND ((table_name = 'quotations' AND column_name = 'last_sent_at') OR (table_name = 'communication_inbound' AND column_name = 'quotation_id'))
UNION ALL
SELECT 'follow-up job configured (expect true)', EXISTS (SELECT 1 FROM public.automation_job_settings WHERE job_key = 'quotation_follow_ups' AND enabled)::text
UNION ALL
SELECT 'follow-up job scheduled in pg_cron (expect true)', (to_regclass('cron.job') IS NOT NULL AND EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'topline-quotation_follow_ups'))::text
UNION ALL
SELECT 'staff alert inbox (reply-to for customers)', coalesce((private.staff_alert_recipients())[1], 'NONE - set a contact email in Admin > Site Settings');
