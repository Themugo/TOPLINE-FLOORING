-- Enquiry → quotation → communication flow regression (plain psql, rolled back).
--   psql -v ON_ERROR_STOP=1 -f supabase/tests/quotation_communication_flow_regression.sql
-- Drives the flow as visitor, staff, customer, inbound provider and scheduler; guards
-- 20261208110000_enquiry_quotation_communication_flow.sql.
BEGIN;
DO $t$
DECLARE
  owner_id uuid := gen_random_uuid(); cust_user uuid := gen_random_uuid(); cust_c uuid := gen_random_uuid();
  tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  guest text; member text; r json; rj jsonb; q1 uuid; q2 uuid; q3 uuid; q4 uuid; q5 uuid; l1 uuid; ref1 text; n integer; failed boolean;
  msg text; inbound uuid; v_today date := (now() AT TIME ZONE 'Africa/Nairobi')::date;
BEGIN
  guest := 'guest-' || tag || '@t.invalid';
  member := 'member-' || tag || '@t.invalid';
  INSERT INTO auth.users(id, email, email_confirmed_at) VALUES (owner_id, 'owner-' || tag || '@t.invalid', now()), (cust_user, member, now());
  PERFORM private.bootstrap_owner(owner_id, 'Owner');
  INSERT INTO public.customers(id, name, email, phone) VALUES (cust_c, 'Member', member, '0722000111');
  -- Deterministic staff inbox for alerts and reply-to.
  UPDATE public.site_integration_configs SET public_config = coalesce(public_config, '{}'::jsonb) || '{"quotation_admin_email":"office@t.invalid"}'::jsonb
   WHERE integration_key = 'communications.email';
  IF NOT FOUND THEN
    INSERT INTO public.site_integration_configs(integration_key, public_config) VALUES ('communications.email', '{"quotation_admin_email":"office@t.invalid"}'::jsonb);
  END IF;

  -- 1. Visitor request keeps company and area in their own fields; alert and acknowledgement are right.
  SET LOCAL ROLE anon;
  r := public.submit_quotation_request('Guest Buyer', guest, '0711222333', 'Nairobi', 'Epoxy Flooring', 'Epoxy Flooring',
         'Warehouse floor', NULL, 'Within 2 Weeks', 'Acme Ltd', '250 sqm');
  RESET ROLE;
  IF NOT (r->>'success')::boolean THEN RAISE EXCEPTION '1 intake failed: %', r; END IF;
  q1 := (r->>'quotation_id')::uuid; l1 := (r->>'lead_id')::uuid;
  ref1 := 'RFQ-' || upper(substr(replace(q1::text, '-', ''), 1, 8));
  IF (SELECT company || '|' || area_size FROM public.quotations WHERE id = q1) IS DISTINCT FROM 'Acme Ltd|250 sqm' THEN RAISE EXCEPTION '1a company/area not stored'; END IF;
  IF (SELECT company FROM public.leads WHERE id = l1) IS DISTINCT FROM 'Acme Ltd' THEN RAISE EXCEPTION '1b lead company missing'; END IF;
  SELECT message INTO msg FROM public.communication_outbox WHERE dedupe_key = 'quotation-intake:' || q1 || ':admin';
  IF msg IS NULL OR position('Company: Acme Ltd' IN msg) = 0 OR position('Area: 250 sqm' IN msg) = 0 THEN RAISE EXCEPTION '1c staff alert lacks company/area: %', msg; END IF;
  IF (SELECT reply_to FROM public.communication_outbox WHERE dedupe_key = 'quotation-intake:' || q1 || ':customer') IS DISTINCT FROM 'office@t.invalid' THEN
    RAISE EXCEPTION '1d customer acknowledgement has no business reply-to';
  END IF;

  -- 2. Contact message alert shows the visitor's subject, not the internal marker.
  SET LOCAL ROLE anon;
  r := public.submit_quotation_request('Contact Person', 'contact-' || tag || '@t.invalid', '0733444555', 'General Inquiry',
         'General Contact Message', 'Delivery to Mombasa', 'Do you deliver to Mombasa?');
  RESET ROLE;
  SELECT subject || E'\n' || message INTO msg FROM public.communication_outbox WHERE dedupe_key = 'quotation-intake:' || (r->>'quotation_id') || ':admin';
  IF position('Subject: Delivery to Mombasa' IN msg) = 0 OR position('General Inquiry' IN msg) > 0 OR position('Subject: General Contact Message' IN msg) > 0 THEN
    RAISE EXCEPTION '2 contact alert wrong: %', msg;
  END IF;

  -- 3. Staff: sales-flow transitions, numbering, validity, itemised email to a guest, lead follows.
  PERFORM set_config('request.jwt.claim.sub', owner_id::text, true); SET LOCAL ROLE authenticated;
  failed := false; BEGIN PERFORM public.transition_quotation_status(q1, 'converted', NULL); EXCEPTION WHEN OTHERS THEN failed := true; END;
  IF NOT failed THEN RAISE EXCEPTION '3a manual "converted" allowed'; END IF;
  failed := false; BEGIN PERFORM public.transition_quotation_status(q1, 'accepted', NULL); EXCEPTION WHEN OTHERS THEN failed := true; END;
  IF NOT failed THEN RAISE EXCEPTION '3b new -> accepted allowed'; END IF;
  failed := false; BEGIN PERFORM public.transition_quotation_status(q1, 'sent', NULL); EXCEPTION WHEN OTHERS THEN failed := true; END;
  IF NOT failed THEN RAISE EXCEPTION '3c sending without items allowed'; END IF;
  r := public.upsert_quotation_item_transaction(q1, NULL, 'Epoxy coating', 100, 'sqm', 1000, NULL);
  IF NOT (r->>'success')::boolean THEN RAISE EXCEPTION '3d item add failed: %', r; END IF;
  r := public.transition_quotation_status(q1, 'sent', NULL);
  IF NOT (r->>'customer_email_queued')::boolean OR r->>'customer_email' <> guest THEN RAISE EXCEPTION '3e guest not emailed: %', r; END IF;
  IF r->>'quotation_number' !~ '^QT-[0-9]{4}-[0-9]{5}$' OR (r->>'valid_until')::date <> current_date + 30 THEN RAISE EXCEPTION '3f number/validity: %', r; END IF;
  RESET ROLE;
  SELECT message INTO msg FROM public.communication_outbox WHERE dedupe_key LIKE 'quotation-sent:' || q1 || ':%' AND recipient = guest AND reply_to = 'office@t.invalid';
  IF msg IS NULL OR position(r->>'quotation_number' IN msg) = 0 OR position('Epoxy coating: 100 sqm x KES 1,000.00 = KES 100,000.00' IN msg) = 0
     OR position('VAT (16%): KES 16,000.00' IN msg) = 0 OR position('Total: KES 116,000.00' IN msg) = 0 OR position('Valid until:' IN msg) = 0
     OR position('/portal' IN msg) = 0 THEN
    RAISE EXCEPTION '3g itemised email wrong: %', msg;
  END IF;
  IF EXISTS (SELECT 1 FROM public.communication_outbox WHERE dedupe_key = 'quotation.status:' || q1 || ':sent:email') THEN RAISE EXCEPTION '3h generic sent email duplicated'; END IF;
  IF (SELECT status FROM public.leads WHERE id = l1) <> 'proposal' THEN RAISE EXCEPTION '3i lead not moved to proposal'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_activities WHERE lead_id = l1 AND activity_type = 'email' AND content LIKE 'Quotation emailed to%') THEN RAISE EXCEPTION '3j send not logged on lead'; END IF;

  -- 4. Items lock once sent; validity can still be extended; a past date is refused.
  PERFORM set_config('request.jwt.claim.sub', owner_id::text, true); SET LOCAL ROLE authenticated;
  r := public.upsert_quotation_item_transaction(q1, NULL, 'Extra', 1, 'item', 10, NULL);
  IF (r->>'success')::boolean OR position('Move it back' IN r->>'error') = 0 THEN RAISE EXCEPTION '4a edit after send allowed: %', r; END IF;
  r := public.remove_quotation_item_transaction((SELECT id FROM public.quotation_items WHERE quotation_id = q1 LIMIT 1));
  IF (r->>'success')::boolean THEN RAISE EXCEPTION '4b removal after send allowed'; END IF;
  r := public.set_quotation_valid_until(q1, current_date + 45);
  IF NOT (r->>'success')::boolean THEN RAISE EXCEPTION '4c extend validity failed: %', r; END IF;
  r := public.set_quotation_valid_until(q1, current_date - 1);
  IF (r->>'success')::boolean THEN RAISE EXCEPTION '4d past validity allowed'; END IF;

  -- 5. Staff marks accepted: no "customer responded" alert; conversion only through convert; converted is final.
  r := public.transition_quotation_status(q1, 'accepted', NULL);
  RESET ROLE;
  IF EXISTS (SELECT 1 FROM public.notification_events WHERE event_type = 'quotation.responded' AND entity_id = q1) THEN RAISE EXCEPTION '5a staff decision alerted as customer response'; END IF;
  PERFORM set_config('request.jwt.claim.sub', owner_id::text, true); SET LOCAL ROLE authenticated;
  r := public.convert_quotation_to_order(q1, NULL);
  IF NOT (r->>'success')::boolean THEN RAISE EXCEPTION '5b conversion failed: %', r; END IF;
  failed := false; BEGIN PERFORM public.transition_quotation_status(q1, 'draft', NULL); EXCEPTION WHEN OTHERS THEN failed := true; END;
  IF NOT failed THEN RAISE EXCEPTION '5c converted quotation reopened'; END IF;
  r := public.upsert_quotation_item_transaction(q1, NULL, 'Extra', 1, 'item', 10, NULL);
  IF (r->>'success')::boolean OR position('converted' IN r->>'error') = 0 THEN RAISE EXCEPTION '5d converted items editable: %', r; END IF;
  RESET ROLE;

  -- 6. Registered customer: one itemised email (no generic duplicate); their own response alerts staff; lead follows.
  SET LOCAL ROLE anon;
  r := public.submit_quotation_request('Member', member, '0722000111', 'Kiambu', 'Waterproofing', 'Waterproofing', 'Roof', NULL, NULL);
  RESET ROLE;
  q2 := (r->>'quotation_id')::uuid;
  PERFORM set_config('request.jwt.claim.sub', owner_id::text, true); SET LOCAL ROLE authenticated;
  PERFORM public.upsert_quotation_item_transaction(q2, NULL, 'Membrane', 50, 'sqm', 800, NULL);
  PERFORM public.transition_quotation_status(q2, 'sent', NULL);
  RESET ROLE;
  SELECT count(*) INTO n FROM public.communication_outbox WHERE recipient = member AND (dedupe_key LIKE 'quotation-sent:' || q2 || ':%' OR dedupe_key LIKE 'quotation.status:' || q2 || ':%');
  IF n <> 1 THEN RAISE EXCEPTION '6a registered customer got % quotation emails', n; END IF;
  DELETE FROM public.customer_portal_access WHERE auth_user_id = cust_user;
  PERFORM set_config('request.jwt.claim.sub', cust_user::text, true); SET LOCAL ROLE authenticated;
  PERFORM public.claim_customer_portal_access();
  rj := public.get_customer_portal_360();
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(rj->'quotations') x WHERE x->>'id' = q2::text AND x->>'valid_until' IS NOT NULL AND (x->>'tax_amount')::numeric = 6400) THEN
    RAISE EXCEPTION '6b portal lacks validity/tax: %', rj->'quotations';
  END IF;
  rj := public.respond_to_customer_quotation(q2, 'request_changes', 'Can you include skirting?');
  RESET ROLE;
  IF NOT EXISTS (SELECT 1 FROM public.notification_events WHERE event_type = 'quotation.responded' AND entity_id = q2) THEN RAISE EXCEPTION '6c customer response not alerted'; END IF;
  IF (SELECT l.status FROM public.leads l JOIN public.quotations q ON q.lead_id = l.id WHERE q.id = q2) <> 'negotiating' THEN RAISE EXCEPTION '6d lead not negotiating'; END IF;
  -- revise and re-send: a second itemised email goes out
  PERFORM set_config('request.jwt.claim.sub', owner_id::text, true); SET LOCAL ROLE authenticated;
  r := public.upsert_quotation_item_transaction(q2, NULL, 'Skirting', 20, 'm', 300, NULL);
  IF NOT (r->>'success')::boolean THEN RAISE EXCEPTION '6e editing while negotiating refused: %', r; END IF;
  RESET ROLE;
  PERFORM set_config('request.jwt.claim.sub', owner_id::text, true); SET LOCAL ROLE authenticated;
  r := public.transition_quotation_status(q2, 'sent', NULL);
  RESET ROLE;
  IF NOT (r->>'customer_email_queued')::boolean OR (SELECT count(*) FROM public.communication_outbox WHERE dedupe_key LIKE 'quotation-sent:' || q2 || ':%') <> 2 THEN
    RAISE EXCEPTION '6f re-send not emailed: %', r;
  END IF;
  -- staff decline: lead lost
  PERFORM set_config('request.jwt.claim.sub', owner_id::text, true); SET LOCAL ROLE authenticated;
  PERFORM public.transition_quotation_status(q2, 'rejected', 'Went with another supplier');
  RESET ROLE;
  IF (SELECT l.status || '|' || coalesce(l.lost_reason, '') FROM public.leads l JOIN public.quotations q ON q.lead_id = l.id WHERE q.id = q2) <> 'lost|Quotation declined' THEN
    RAISE EXCEPTION '6g lead not lost';
  END IF;

  -- 7. Inbound replies link to the quotation by reference, are logged on the lead once, and name the quotation.
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  SET LOCAL ROLE anon;
  r := public.submit_quotation_request('Reply Guest', 'reply-' || tag || '@t.invalid', '0744555666', 'Nakuru', 'Epoxy Flooring', NULL, 'Garage', NULL, NULL);
  RESET ROLE;
  q3 := (r->>'quotation_id')::uuid;
  inbound := public.record_inbound_communication_worker('brevo', 'email', 'Someone Else <other-' || tag || '@t.invalid>', NULL,
    'Re: We received your quotation request (RFQ-' || upper(substr(replace(q3::text, '-', ''), 1, 8)) || ')', 'Here are photos of the garage', 'msg-' || tag);
  IF (SELECT quotation_id FROM public.communication_inbound WHERE id = inbound) IS DISTINCT FROM q3 THEN RAISE EXCEPTION '7a reply not linked by reference'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.notification_events WHERE entity_id = inbound AND title LIKE 'Reply about quotation RFQ-%' AND metadata->>'quotation_id' = q3::text) THEN
    RAISE EXCEPTION '7b review notification does not name the quotation';
  END IF;
  PERFORM public.record_inbound_communication_worker('brevo', 'email', 'Someone Else <other-' || tag || '@t.invalid>', NULL, 'Re: again', 'retry', 'msg-' || tag);
  SELECT count(*) INTO n FROM public.lead_activities la JOIN public.quotations q ON q.lead_id = la.lead_id WHERE q.id = q3 AND la.subject LIKE 'Customer reply about%';
  IF n <> 1 THEN RAISE EXCEPTION '7c reply logged % times on the lead', n; END IF;
  -- no reference, but the sender has exactly one open quotation
  inbound := public.record_inbound_communication_worker('brevo', 'email', 'reply-' || tag || '@t.invalid', NULL, 'Question', 'When can you visit?', 'msg2-' || tag);
  IF (SELECT quotation_id FROM public.communication_inbound WHERE id = inbound) IS DISTINCT FROM q3 THEN RAISE EXCEPTION '7d reply not linked by sender'; END IF;

  -- 8. Daily follow-ups: one reminder per send, one expiry notice, one staff digest a day; workers only.
  SET LOCAL ROLE anon;
  r := public.submit_quotation_request('Slow Buyer', 'slow-' || tag || '@t.invalid', '0755666777', 'Nyeri', 'Epoxy Flooring', NULL, 'Shop', NULL, NULL);
  q4 := (r->>'quotation_id')::uuid;
  r := public.submit_quotation_request('Expiring Buyer', 'exp-' || tag || '@t.invalid', '0766777888', 'Thika', 'Epoxy Flooring', NULL, 'Office', NULL, NULL);
  q5 := (r->>'quotation_id')::uuid;
  RESET ROLE;
  INSERT INTO public.quotation_items(quotation_id, description, quantity, unit, unit_price) VALUES (q4, 'Epoxy', 10, 'sqm', 100), (q5, 'Epoxy', 10, 'sqm', 100);
  UPDATE public.quotations SET status = 'sent', subtotal = 1000, tax_amount = 160, total_amount = 1160, quotation_number = 'QT-2099-0000' || substr(tag, 1, 1),
         sent_at = now() - interval '4 days', last_sent_at = now() - interval '4 days', valid_until = v_today + 20 WHERE id = q4;
  UPDATE public.quotations SET status = 'sent', subtotal = 1000, tax_amount = 160, total_amount = 1160,
         sent_at = now() - interval '1 day', last_sent_at = now() - interval '1 day', valid_until = v_today + 1 WHERE id = q5;
  UPDATE public.quotations SET created_at = now() - interval '2 days' WHERE id = q3;   -- unanswered request
  PERFORM set_config('request.jwt.claim.role', 'anon', true);
  failed := false; BEGIN PERFORM public.queue_quotation_follow_ups_worker_360(); EXCEPTION WHEN OTHERS THEN failed := true; END;
  IF NOT failed THEN RAISE EXCEPTION '8a follow-up worker callable outside the service role'; END IF;
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  rj := public.queue_quotation_follow_ups_worker_360();
  IF NOT EXISTS (SELECT 1 FROM public.communication_outbox WHERE dedupe_key LIKE 'quotation-reminder:' || q4 || ':%' AND subject LIKE 'Reminder:%') THEN RAISE EXCEPTION '8b no reminder: %', rj; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.communication_outbox WHERE dedupe_key = 'quotation-expiry:' || q5 || ':' || (v_today + 1)::text) THEN RAISE EXCEPTION '8c no expiry notice: %', rj; END IF;
  IF EXISTS (SELECT 1 FROM public.communication_outbox WHERE dedupe_key LIKE 'quotation-reminder:' || q5 || ':%') THEN RAISE EXCEPTION '8d reminder sent alongside expiry notice'; END IF;
  IF NOT (rj->>'staff_digest_queued')::boolean OR NOT EXISTS (SELECT 1 FROM public.communication_outbox WHERE dedupe_key LIKE 'staff-alert:quotation-digest:%' AND message LIKE '%Unanswered request: RFQ-%') THEN
    RAISE EXCEPTION '8e no staff digest: %', rj;
  END IF;
  rj := public.queue_quotation_follow_ups_worker_360();
  IF (rj->>'customer_reminders')::int <> 0 OR (rj->>'expiry_notices')::int <> 0 OR (rj->>'staff_digest_queued')::boolean THEN RAISE EXCEPTION '8f follow-ups not idempotent: %', rj; END IF;
  IF (SELECT count(*) FROM public.notification_events WHERE event_type = 'quotation.follow_up_digest') <> 1 THEN RAISE EXCEPTION '8g digest notified twice'; END IF;
  PERFORM set_config('request.jwt.claim.role', '', true);

  -- 9. The browser cannot reach staff or worker functions anonymously.
  SET LOCAL ROLE anon;
  failed := false; BEGIN PERFORM public.transition_quotation_status(q3, 'draft', NULL); EXCEPTION WHEN OTHERS THEN failed := true; END;
  IF NOT failed THEN RAISE EXCEPTION '9a anonymous status change'; END IF;
  failed := false; BEGIN PERFORM public.set_quotation_valid_until(q3, current_date + 5); EXCEPTION WHEN OTHERS THEN failed := true; END;
  IF NOT failed THEN RAISE EXCEPTION '9b anonymous validity change'; END IF;
  RESET ROLE;

  RAISE NOTICE 'ok - quotation communication flow regression';
END $t$;
ROLLBACK;
