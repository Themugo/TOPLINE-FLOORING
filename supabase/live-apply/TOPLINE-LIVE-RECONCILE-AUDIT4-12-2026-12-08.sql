-- =====================================================================================================
-- TOPLINE — LIVE RECONCILE: audit4–audit12 (2026-12-08)
-- Project: cvjmfplhdlfvqnnmzqcp
--
-- GitHub main carries 9 migrations (20261106150000 … 20261106230000, "audit4"–"audit12") that never reached the
-- live database. Replayed in order with everything after them, their net effect is exactly:
--   * 8 newer function bodies: payment-callback target/stale-failure integrity (audit6, superseding audit4),
--     delivery-callback correlation within provider+channel (audit8), five delivery actions with terminal-state,
--     payment, address and active-driver checks (audit9), and an idempotent scheduler re-sync (audit10);
--   * 2 updated function comments (audit7, audit8).
-- Everything else in them is superseded by later migrations already on live (audit5 order status; audit8 SMS
-- report body; audit11 storage policy) or was removed before production (audit12, audit11 storage ALTER TABLE).
--
-- The definitions below were generated from a database built from all 188 repository migrations, and a test run
-- on a copy of the live database leaves it identical to that build. One transaction: all or nothing.
-- Paste the WHOLE file into Supabase Dashboard > SQL Editor > New query > Run.
-- =====================================================================================================

BEGIN;

DO $preflight$
BEGIN
  IF (SELECT max(version) FROM supabase_migrations.schema_migrations) <> '20261208090000' THEN
    RAISE EXCEPTION 'STOP: expected the latest recorded migration to be 20261208090000 (run the catch-up first).';
  END IF;
  IF EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version BETWEEN '20261106150000' AND '20261106230000') THEN
    RAISE EXCEPTION 'STOP: audit4–audit12 are already recorded. Nothing was changed.';
  END IF;
  IF to_regprocedure('public.apply_customer_payment_provider_event(text,text,text,text,numeric,text,uuid,uuid,text,text,jsonb)') IS NULL
     OR to_regprocedure('public.dispatch_order_delivery(uuid)') IS NULL
     OR to_regprocedure('private.ensure_automation_schedule()') IS NULL THEN
    RAISE EXCEPTION 'STOP: expected functions are missing; this does not look like the caught-up Topline database.';
  END IF;
END $preflight$;

-- ---- private.ensure_automation_schedule  (audit10)
CREATE OR REPLACE FUNCTION private.ensure_automation_schedule()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  s record;
  v_n integer := 0;
  v_job_name text;
BEGIN
  IF to_regnamespace('cron') IS NULL THEN RETURN 0; END IF;

  FOR s IN SELECT * FROM public.automation_job_settings ORDER BY job_key LOOP
    v_job_name := 'topline-' || s.job_key;

    -- Re-sync is intentionally idempotent: remove the prior named schedule
    -- before registering the current expression and enabled state.
    EXECUTE 'SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname = $1'
      USING v_job_name;

    IF s.enabled THEN
      EXECUTE 'SELECT cron.schedule($1, $2, $3)'
        USING v_job_name, s.cron_expression,
          format('SELECT private.dispatch_automation_job(%L, %L)', s.job_key, 'pg_cron');
      v_n := v_n + 1;
    END IF;
  END LOOP;

  RETURN v_n;
END $function$;

-- ---- public.apply_customer_payment_provider_event  (audit6 (supersedes audit4))
CREATE OR REPLACE FUNCTION public.apply_customer_payment_provider_event(p_provider text, p_provider_event_id text, p_event_type text, p_status text, p_amount numeric, p_currency text, p_order_id uuid DEFAULT NULL::uuid, p_invoice_id uuid DEFAULT NULL::uuid, p_provider_transaction_id text DEFAULT NULL::text, p_provider_reference text DEFAULT NULL::text, p_payload jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_event public.payment_provider_events%ROWTYPE;
  v_tx public.payment_transactions%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_invoice public.invoices%ROWTYPE;
  v_paid numeric;
  v_new text;
  v_type text := lower(trim(coalesce(p_event_type,'')));
  v_provider text := lower(trim(coalesce(p_provider,'')));
  v_event_id text := trim(coalesce(p_provider_event_id,''));
  v_hash text;
  v_item record;
  v_reserved numeric := 0;
  v_stock numeric := 0;
  v_inventory_ready boolean := true;
  v_inventory_reason text;
  v_inventory_consumed boolean := false;
  v_fulfillment_review_required boolean := false;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Payment provider event boundary is service-role only'; END IF;
  IF v_provider='' OR v_event_id='' THEN RAISE EXCEPTION 'Provider and event id are required'; END IF;
  IF (p_order_id IS NULL) = (p_invoice_id IS NULL) THEN RAISE EXCEPTION 'Exactly one payment target is required'; END IF;
  IF upper(coalesce(p_currency,'KES')) <> 'KES' THEN RAISE EXCEPTION 'Unsupported payment currency'; END IF;

  v_hash := encode(extensions.digest(coalesce(p_payload,'{}'::jsonb)::text,'sha256'),'hex');
  SELECT * INTO v_event FROM public.payment_provider_events
   WHERE provider=v_provider AND provider_event_id=v_event_id FOR UPDATE;
  IF FOUND THEN
    IF v_event.payload_hash<>v_hash OR v_event.order_id IS DISTINCT FROM p_order_id OR v_event.invoice_id IS DISTINCT FROM p_invoice_id THEN
      RAISE EXCEPTION 'Provider event replay target or payload mismatch';
    END IF;
    IF v_event.status IN ('processed','ignored') THEN
      RETURN jsonb_build_object('success',true,'event_id',v_event.id,'status',v_event.status,'idempotent_replay',true);
    END IF;
  END IF;

  INSERT INTO public.payment_provider_events(
    provider,provider_event_id,event_type,status,order_id,invoice_id,amount,currency,payload_hash,payload
  ) VALUES (
    v_provider,v_event_id,v_type,'received',p_order_id,p_invoice_id,p_amount,'KES',v_hash,coalesce(p_payload,'{}'::jsonb)
  ) ON CONFLICT(provider,provider_event_id) DO UPDATE SET status='received',updated_at=now()
  RETURNING * INTO v_event;

  IF p_provider_transaction_id IS NOT NULL AND trim(p_provider_transaction_id)<>'' THEN
    SELECT * INTO v_tx FROM public.payment_transactions
     WHERE provider=v_provider AND provider_transaction_id=trim(p_provider_transaction_id) FOR UPDATE;
  ELSIF p_order_id IS NOT NULL THEN
    SELECT * INTO v_tx FROM public.payment_transactions
     WHERE order_id=p_order_id AND provider=v_provider AND status IN ('pending','failed')
     ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  ELSE
    SELECT * INTO v_tx FROM public.payment_transactions
     WHERE invoice_id=p_invoice_id AND provider=v_provider AND status IN ('pending','failed')
     ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  END IF;
  IF NOT FOUND OR v_tx.id IS NULL THEN
    UPDATE public.payment_provider_events SET status='failed',error_message='Payment transaction not found',updated_at=now() WHERE id=v_event.id;
    RETURN jsonb_build_object('success',false,'error','Payment transaction not found','event_id',v_event.id);
  END IF;
  IF (p_order_id IS NOT NULL AND v_tx.order_id IS DISTINCT FROM p_order_id)
     OR (p_invoice_id IS NOT NULL AND v_tx.invoice_id IS DISTINCT FROM p_invoice_id) THEN
    UPDATE public.payment_provider_events SET status='failed',error_message='Provider target does not match payment transaction',updated_at=now() WHERE id=v_event.id;
    RAISE EXCEPTION 'Provider target does not match payment transaction';
  END IF;
  IF p_amount IS NOT NULL AND p_amount<>v_tx.amount THEN
    UPDATE public.payment_provider_events SET status='failed',error_message='Provider amount does not match payment transaction',updated_at=now() WHERE id=v_event.id;
    RAISE EXCEPTION 'Provider amount does not match payment transaction';
  END IF;

  IF v_type IN ('payment.failed','payment.cancelled','charge.failed','failed','failure')
     OR lower(coalesce(p_status,'')) IN ('failed','cancelled','failure') THEN
    IF v_tx.status IN ('successful','reversed','refunded','partially_refunded') THEN
      UPDATE public.payment_provider_events SET payment_transaction_id=v_tx.id,status='processed',processed_at=now(),updated_at=now() WHERE id=v_event.id;
      RETURN jsonb_build_object('success',true,'status',v_tx.status,'payment_transaction_id',v_tx.id,'ignored_stale_failure',true);
    END IF;
    UPDATE public.payment_transactions SET status='failed',failure_reason=coalesce(nullif(p_payload->>'ResultDesc',''),nullif(p_payload->>'message',''),'Provider payment failed'),completed_at=now(),updated_at=now() WHERE id=v_tx.id;
    UPDATE public.payment_attempts SET status='failed',failure_reason=coalesce(nullif(p_payload->>'ResultDesc',''),nullif(p_payload->>'message',''),'Provider payment failed'),updated_at=now() WHERE payment_transaction_id=v_tx.id;
    UPDATE public.payment_provider_events SET payment_transaction_id=v_tx.id,status='processed',processed_at=now(),updated_at=now() WHERE id=v_event.id;
    RETURN jsonb_build_object('success',true,'status','failed','payment_transaction_id',v_tx.id);
  END IF;
  IF v_type NOT IN ('payment.success','payment.succeeded','payment.completed','charge.succeeded','paid','success','successful')
     AND lower(coalesce(p_status,'')) NOT IN ('successful','success','paid','completed') THEN
    UPDATE public.payment_provider_events SET status='ignored',processed_at=now(),updated_at=now() WHERE id=v_event.id;
    RETURN jsonb_build_object('success',true,'status','ignored');
  END IF;
  IF p_provider_transaction_id IS NULL OR trim(p_provider_transaction_id)='' THEN RAISE EXCEPTION 'Successful provider payment requires transaction id'; END IF;
  IF v_tx.status='successful' THEN
    UPDATE public.payment_attempts SET status='successful',updated_at=now() WHERE payment_transaction_id=v_tx.id;
    UPDATE public.payment_provider_events SET payment_transaction_id=v_tx.id,status='processed',processed_at=now(),updated_at=now() WHERE id=v_event.id;
    RETURN jsonb_build_object('success',true,'status','successful','payment_transaction_id',v_tx.id,'idempotent_payment_replay',true);
  END IF;

  IF p_order_id IS NOT NULL THEN
    SELECT * INTO v_order FROM public.orders WHERE id=p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
    IF v_order.status='cancelled' THEN RAISE EXCEPTION 'Cancelled order cannot receive payment'; END IF;
    SELECT COALESCE(SUM(amount),0) INTO v_paid FROM public.payment_transactions WHERE order_id=v_order.id AND status='successful' AND id<>v_tx.id;
    IF v_paid+v_tx.amount>v_order.total_amount THEN RAISE EXCEPTION 'Payment exceeds outstanding order balance'; END IF;
    UPDATE public.payment_transactions SET status='successful',provider_transaction_id=trim(p_provider_transaction_id),provider_reference=p_provider_reference,paid_at=now(),completed_at=now(),updated_at=now() WHERE id=v_tx.id;
    SELECT COALESCE(SUM(amount),0) INTO v_paid FROM public.payment_transactions WHERE order_id=v_order.id AND status='successful';
    v_new:=CASE WHEN v_paid>=v_order.total_amount THEN 'paid' WHEN v_paid>0 THEN 'partial' ELSE 'pending' END;
    UPDATE public.orders SET payment_status=v_new,status=CASE WHEN v_new='paid' AND status='pending' THEN 'confirmed' ELSE status END,updated_at=now() WHERE id=v_order.id;

    IF v_new='paid' AND v_order.payment_status IS DISTINCT FROM 'paid' THEN
      FOR v_item IN SELECT oi.product_id,oi.variant_id,SUM(oi.quantity)::numeric required_qty FROM public.order_items oi WHERE oi.order_id=v_order.id GROUP BY oi.product_id,oi.variant_id LOOP
        SELECT COALESCE(SUM(r.quantity),0) INTO v_reserved FROM public.inventory_reservations r
         WHERE r.order_id=v_order.id AND r.product_id=v_item.product_id AND r.variant_id IS NOT DISTINCT FROM v_item.variant_id
           AND r.status='reserved' AND (r.expires_at IS NULL OR r.expires_at>now());
        IF v_reserved<v_item.required_qty THEN v_inventory_ready:=false; v_inventory_reason:='Payment confirmed after the inventory reservation expired or was released'; EXIT; END IF;
        IF v_item.variant_id IS NOT NULL THEN SELECT stock_quantity INTO v_stock FROM public.product_variants WHERE id=v_item.variant_id FOR UPDATE;
        ELSE SELECT stock_quantity INTO v_stock FROM public.products WHERE id=v_item.product_id FOR UPDATE; END IF;
        IF COALESCE(v_stock,0)<v_item.required_qty THEN v_inventory_ready:=false; v_inventory_reason:='Payment confirmed but available stock is insufficient; manual inventory review is required'; EXIT; END IF;
      END LOOP;
      IF v_inventory_ready THEN
        FOR v_item IN SELECT oi.product_id,oi.variant_id,SUM(oi.quantity)::integer qty FROM public.order_items oi WHERE oi.order_id=v_order.id GROUP BY oi.product_id,oi.variant_id LOOP
          IF v_item.variant_id IS NOT NULL THEN
            UPDATE public.product_variants SET stock_quantity=stock_quantity-v_item.qty,updated_at=now() WHERE id=v_item.variant_id AND stock_quantity>=v_item.qty;
            IF NOT FOUND THEN RAISE EXCEPTION 'Variant stock changed during payment reconciliation'; END IF;
            UPDATE public.products p SET in_stock=EXISTS(SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p.id AND pv.is_active=true AND pv.stock_quantity>0),updated_at=now() WHERE p.id=v_item.product_id;
          ELSE
            UPDATE public.products SET stock_quantity=stock_quantity-v_item.qty,in_stock=(stock_quantity-v_item.qty>0),updated_at=now() WHERE id=v_item.product_id AND stock_quantity>=v_item.qty;
            IF NOT FOUND THEN RAISE EXCEPTION 'Product stock changed during payment reconciliation'; END IF;
          END IF;
          INSERT INTO public.inventory_movements(product_id,movement_type,quantity,reference_type,reference_id,notes,created_by)
          VALUES(v_item.product_id,'out',v_item.qty,'order',v_order.id::text,CASE WHEN v_item.variant_id IS NOT NULL THEN 'Stock consumed by customer provider-confirmed paid order variant' ELSE 'Stock consumed by customer provider-confirmed paid order' END,NULL);
        END LOOP;
        UPDATE public.inventory_reservations SET status='converted',updated_at=now() WHERE order_id=v_order.id AND status='reserved' AND (expires_at IS NULL OR expires_at>now());
        v_inventory_consumed:=true;
      ELSE
        v_fulfillment_review_required:=true;
        INSERT INTO public.fulfillment_events(order_id,event_type,to_status,note,metadata,created_by)
        VALUES(v_order.id,'not_ready','not_ready',v_inventory_reason,jsonb_build_object('reason','payment_confirmed_inventory_exception','payment_transaction_id',v_tx.id,'inventory_review_required',true),NULL);
      END IF;
    END IF;
  ELSE
    SELECT * INTO v_invoice FROM public.invoices WHERE id=p_invoice_id FOR UPDATE;
    IF NOT FOUND OR v_invoice.status='cancelled' THEN RAISE EXCEPTION 'Invoice unavailable'; END IF;
    IF v_invoice.amount_paid+v_tx.amount>v_invoice.total_amount THEN RAISE EXCEPTION 'Payment exceeds outstanding invoice balance'; END IF;
    UPDATE public.payment_transactions SET status='successful',provider_transaction_id=trim(p_provider_transaction_id),provider_reference=p_provider_reference,paid_at=now(),completed_at=now(),updated_at=now() WHERE id=v_tx.id;
    INSERT INTO public.payments(invoice_id,amount,method,reference,recorded_by,notes) VALUES(v_invoice.id,v_tx.amount,v_tx.method,p_provider_reference,NULL,'Provider payment reconciled');
    v_new:=CASE WHEN v_invoice.amount_paid+v_tx.amount>=v_invoice.total_amount THEN 'paid' ELSE 'partial' END;
    UPDATE public.invoices SET amount_paid=amount_paid+v_tx.amount,status=v_new,updated_at=now() WHERE id=v_invoice.id;
  END IF;

  UPDATE public.payment_attempts SET status='successful',provider_request_id=coalesce(provider_request_id,trim(p_provider_transaction_id)),provider_checkout_id=coalesce(provider_checkout_id,trim(p_provider_transaction_id)),updated_at=now() WHERE payment_transaction_id=v_tx.id;
  UPDATE public.payment_provider_events SET payment_transaction_id=v_tx.id,status='processed',processed_at=now(),updated_at=now() WHERE id=v_event.id;
  RETURN jsonb_build_object('success',true,'status','successful','payment_transaction_id',v_tx.id,'payment_status',v_new,'inventory_consumed',v_inventory_consumed,'fulfillment_review_required',v_fulfillment_review_required);
EXCEPTION WHEN others THEN
  IF v_event.id IS NOT NULL THEN UPDATE public.payment_provider_events SET status='failed',error_message=left(SQLERRM,1000),updated_at=now() WHERE id=v_event.id; END IF;
  RAISE;
END;
$function$;

-- ---- public.dispatch_order_delivery  (audit9)
CREATE OR REPLACE FUNCTION public.dispatch_order_delivery(p_delivery_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE
  v_user uuid; v_order_id uuid; v_from text; v_payment text; v_address text; v_driver uuid; v_driver_active boolean;
BEGIN
  v_user := private.require_staff_permission('orders','update');
  SELECT d.order_id,d.status,d.assigned_driver_user_id,o.payment_status,o.delivery_address,
         EXISTS (SELECT 1 FROM public.staff_profiles sp WHERE sp.user_id=d.assigned_driver_user_id AND sp.is_active=true)
    INTO v_order_id,v_from,v_driver,v_payment,v_address,v_driver_active
  FROM public.deliveries d JOIN public.orders o ON o.id=d.order_id
  WHERE d.id=p_delivery_id FOR UPDATE OF d,o;
  IF NOT FOUND THEN RAISE EXCEPTION 'Delivery not found'; END IF;
  IF v_payment <> 'paid' THEN RAISE EXCEPTION 'Order must be fully paid before dispatch'; END IF;
  IF nullif(trim(COALESCE(v_address,'')),'') IS NULL THEN RAISE EXCEPTION 'Delivery address is required before dispatch'; END IF;
  IF v_driver IS NULL OR NOT v_driver_active THEN RAISE EXCEPTION 'An active delivery driver must be assigned before dispatch'; END IF;
  IF v_from NOT IN ('pending','processing') THEN RAISE EXCEPTION 'Delivery cannot be dispatched from its current state'; END IF;
  UPDATE public.deliveries SET status='dispatched',dispatched_at=now(),updated_at=now() WHERE id=p_delivery_id;
  UPDATE public.orders SET status='processing',updated_at=now() WHERE id=v_order_id;
  INSERT INTO public.delivery_events(delivery_id,order_id,event_type,from_status,to_status,created_by) VALUES(p_delivery_id,v_order_id,'dispatched',v_from,'dispatched',v_user);
  INSERT INTO public.fulfillment_events(order_id,delivery_id,event_type,from_status,to_status,created_by) VALUES(v_order_id,p_delivery_id,'assigned',v_from,'dispatched',v_user);
  RETURN jsonb_build_object('success',true,'delivery_id',p_delivery_id,'status','dispatched');
END; $function$;

-- ---- public.mark_delivery_picked  (audit9)
CREATE OR REPLACE FUNCTION public.mark_delivery_picked(p_delivery_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE
  v_user uuid;
  v_order_id uuid;
  v_status text;
  v_payment_status text;
BEGIN
  v_user := private.require_staff_permission('orders','update');
  SELECT d.order_id, d.status, o.payment_status
    INTO v_order_id, v_status, v_payment_status
  FROM public.deliveries d
  JOIN public.orders o ON o.id = d.order_id
  WHERE d.id = p_delivery_id
  FOR UPDATE OF d, o;
  IF NOT FOUND THEN RAISE EXCEPTION 'Delivery not found'; END IF;
  IF v_status NOT IN ('processing','pending') THEN
    RAISE EXCEPTION 'Delivery must be processing or pending before picking';
  END IF;
  IF v_payment_status <> 'paid' THEN
    RAISE EXCEPTION 'Order must be fully paid before picking';
  END IF;
  UPDATE public.deliveries
     SET status='processing', picked_at=COALESCE(picked_at,now()), updated_at=now()
   WHERE id=p_delivery_id;
  INSERT INTO public.fulfillment_events(order_id,delivery_id,event_type,from_status,to_status,created_by)
  VALUES(v_order_id,p_delivery_id,'picked',v_status,'processing',v_user);
  RETURN jsonb_build_object('success',true,'delivery_id',p_delivery_id,'status','processing','picked_at',now());
END; $function$;

-- ---- public.record_delivery_exception  (audit9)
CREATE OR REPLACE FUNCTION public.record_delivery_exception(p_delivery_id uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE v_user uuid; v_order_id uuid; v_status text;
BEGIN
  v_user := private.require_staff_permission('orders','update');
  IF nullif(trim(p_reason),'') IS NULL THEN RAISE EXCEPTION 'Exception reason is required'; END IF;
  SELECT order_id,status INTO v_order_id,v_status FROM public.deliveries WHERE id=p_delivery_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Delivery not found'; END IF;
  IF v_status IN ('delivered','cancelled') THEN RAISE EXCEPTION 'Closed delivery cannot receive an exception'; END IF;
  UPDATE public.deliveries
     SET status='failed',failed_reason=trim(p_reason),failed_at=now(),exception_count=exception_count+1,last_exception_at=now(),updated_at=now()
   WHERE id=p_delivery_id;
  INSERT INTO public.fulfillment_events(order_id,delivery_id,event_type,from_status,to_status,note,created_by)
  VALUES(v_order_id,p_delivery_id,'exception',v_status,'failed',trim(p_reason),v_user);
  RETURN jsonb_build_object('success',true,'delivery_id',p_delivery_id,'status','failed','reason',trim(p_reason));
END; $function$;

-- ---- public.record_provider_delivery_event_worker  (audit8)
CREATE OR REPLACE FUNCTION public.record_provider_delivery_event_worker(p_provider text, p_channel text, p_event_type text, p_provider_message_id text DEFAULT NULL::text, p_provider_reference text DEFAULT NULL::text, p_recipient text DEFAULT NULL::text, p_payload jsonb DEFAULT '{}'::jsonb)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE
  v_outbox public.communication_outbox%ROWTYPE;
  v_status text := lower(coalesce(p_event_type,'unknown'));
  v_norm text := regexp_replace(lower(coalesce(p_event_type,'unknown')), '[^a-z]', '', 'g');
  v_delivery text;
  v_email text;
  v_reason text;
BEGIN
  IF coalesce(auth.role(),'') <> 'service_role' THEN RAISE EXCEPTION 'Service role required'; END IF;
  IF p_channel NOT IN ('email','sms','whatsapp') THEN RAISE EXCEPTION 'Invalid channel'; END IF;

  INSERT INTO public.communication_provider_events(provider,channel,event_type,provider_message_id,provider_reference,recipient,payload)
  VALUES(p_provider,p_channel,p_event_type,p_provider_message_id,p_provider_reference,p_recipient,coalesce(p_payload,'{}'::jsonb))
  ON CONFLICT DO NOTHING;

  IF p_channel = 'email' THEN
    v_reason := CASE
      WHEN v_norm = 'hardbounce' THEN 'hard_bounce'
      WHEN v_norm IN ('invalidemail','invalid') THEN 'invalid_email'
      WHEN v_norm IN ('spam','complaint') THEN 'spam_complaint'
      WHEN v_norm IN ('unsubscribed','unsubscribe') THEN 'unsubscribed'
      ELSE NULL END;
    v_email := lower(btrim(coalesce(nullif(p_recipient,''), p_payload->>'email', '')));
    IF v_reason IS NOT NULL AND v_email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' AND length(v_email) <= 320 THEN
      INSERT INTO public.communication_suppressions AS s(email,reason,source,details)
      VALUES(v_email, v_reason, coalesce(p_provider,'provider') || '_webhook',
             jsonb_build_object('event', p_event_type, 'provider_message_id', p_provider_message_id))
      ON CONFLICT (email) DO UPDATE
        SET reason = CASE WHEN s.reason IN ('hard_bounce','invalid_email','spam_complaint') THEN s.reason ELSE EXCLUDED.reason END,
            details = EXCLUDED.details, updated_at = now();
      IF v_reason IN ('unsubscribed','spam_complaint','hard_bounce','invalid_email') THEN
        UPDATE public.customer_notification_preferences p
           SET marketing_email_enabled = false, updated_at = now()
          FROM public.customers c
         WHERE c.id = p.customer_id AND lower(btrim(c.email)) = v_email AND p.marketing_email_enabled;
        UPDATE public.brevo_marketing_sync_queue
           SET status = 'superseded', processed_at = now(), last_error = 'recipient suppressed: ' || v_reason
         WHERE email = v_email AND action = 'subscribe' AND status = 'queued';
      END IF;
    END IF;
  END IF;

  -- Provider references are scoped to the callback's channel and provider. A row whose provider has not yet
  -- been written is allowed for the narrow callback-before-completion race; it is still channel-bound.
  SELECT * INTO v_outbox
    FROM public.communication_outbox
   WHERE channel = p_channel
     AND (provider IS NULL OR lower(provider) = lower(coalesce(p_provider,'')))
     AND ((p_provider_message_id IS NOT NULL AND provider_message_id = p_provider_message_id)
       OR (p_provider_reference IS NOT NULL AND provider_reference = p_provider_reference))
   ORDER BY created_at DESC LIMIT 1;
  IF v_outbox.id IS NULL THEN RETURN false; END IF;

  v_delivery := CASE
    WHEN v_status IN ('delivered','success','read') THEN 'delivered'
    WHEN v_status IN ('sent','request','accepted','submitted','buffered') THEN v_status
    WHEN v_status IN ('failed','error','hardbounce','hard_bounce','softbounce','soft_bounce','rejected','blocked','spam','complaint','invalid','invalid_email','expired') THEN 'failed'
    ELSE 'unknown' END;
  PERFORM public.apply_communication_delivery_state_worker(
    v_outbox.id,p_provider,p_event_type,v_delivery,p_provider_message_id,p_provider_reference,coalesce(p_payload,'{}'::jsonb));
  RETURN true;
END; $function$;

-- ---- public.recover_failed_delivery  (audit9)
CREATE OR REPLACE FUNCTION public.recover_failed_delivery(p_delivery_id uuid, p_scheduled_date date DEFAULT NULL::date, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE v_user uuid; v_order_id uuid; v_status text; v_order_status text; v_payment_status text;
BEGIN
  v_user := private.require_staff_permission('orders','update');
  SELECT d.order_id,d.status,o.status,o.payment_status
    INTO v_order_id,v_status,v_order_status,v_payment_status
  FROM public.deliveries d JOIN public.orders o ON o.id=d.order_id
  WHERE d.id=p_delivery_id
  FOR UPDATE OF d,o;
  IF NOT FOUND THEN RAISE EXCEPTION 'Delivery not found'; END IF;
  IF v_status <> 'failed' THEN RAISE EXCEPTION 'Only failed deliveries can be recovered'; END IF;
  IF v_order_status IN ('cancelled','completed') THEN RAISE EXCEPTION 'Closed order cannot recover a delivery'; END IF;
  IF v_payment_status <> 'paid' THEN RAISE EXCEPTION 'Order must be fully paid before recovery'; END IF;
  IF p_scheduled_date IS NOT NULL AND p_scheduled_date < current_date THEN RAISE EXCEPTION 'Scheduled date must be today or later'; END IF;
  UPDATE public.deliveries SET status='processing',scheduled_date=COALESCE(p_scheduled_date,scheduled_date),failed_reason=NULL,updated_at=now() WHERE id=p_delivery_id;
  INSERT INTO public.fulfillment_events(order_id,delivery_id,event_type,from_status,to_status,note,created_by)
  VALUES(v_order_id,p_delivery_id,'exception_cleared','failed','processing',nullif(trim(p_note),''),v_user);
  RETURN jsonb_build_object('success',true,'delivery_id',p_delivery_id,'status','processing');
END; $function$;

-- ---- public.reschedule_order_delivery  (audit9)
CREATE OR REPLACE FUNCTION public.reschedule_order_delivery(p_delivery_id uuid, p_scheduled_date date, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
DECLARE v_user uuid; v_order_id uuid; v_status text; v_old date;
BEGIN
  v_user := private.require_staff_permission('orders','update');
  IF p_scheduled_date IS NULL OR p_scheduled_date < current_date THEN RAISE EXCEPTION 'Scheduled date must be today or later'; END IF;
  SELECT order_id,status,scheduled_date INTO v_order_id,v_status,v_old
    FROM public.deliveries WHERE id=p_delivery_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Delivery not found'; END IF;
  IF v_status IN ('delivered','cancelled') THEN RAISE EXCEPTION 'Closed delivery cannot be rescheduled'; END IF;
  UPDATE public.deliveries SET scheduled_date=p_scheduled_date,updated_at=now() WHERE id=p_delivery_id;
  INSERT INTO public.fulfillment_events(order_id,delivery_id,event_type,note,metadata,created_by)
  VALUES(v_order_id,p_delivery_id,'rescheduled',nullif(trim(p_note),''),jsonb_build_object('previous_date',v_old,'new_date',p_scheduled_date),v_user);
  RETURN jsonb_build_object('success',true,'delivery_id',p_delivery_id,'scheduled_date',p_scheduled_date);
END; $function$;

-- ---- Function comments
COMMENT ON FUNCTION private.ensure_automation_schedule() IS 'Idempotently reconciles named pg_cron schedules with automation_job_settings; private control-plane function.';
COMMENT ON FUNCTION public.apply_customer_payment_provider_event(text,text,text,text,numeric,text,uuid,uuid,text,text,jsonb) IS 'Phase 6 service-role callback reconciliation with exact target binding, stale-event protection, and late-success inventory recovery.';
COMMENT ON FUNCTION public.dispatch_order_delivery(uuid) IS 'Staff-only dispatch boundary; payment, address, state and active-driver checks are server enforced.';
COMMENT ON FUNCTION public.mark_delivery_picked(uuid) IS 'Staff-only picking boundary; paid orders only and auditable transition.';
COMMENT ON FUNCTION public.record_delivery_exception(uuid,text) IS 'Staff-only exception boundary; delivered and cancelled deliveries are terminal.';
COMMENT ON FUNCTION public.record_provider_delivery_event_worker(text,text,text,text,text,text,jsonb) IS 'Service-role provider callback boundary; correlation is constrained by provider and channel before monotonic state application.';
COMMENT ON FUNCTION public.recover_failed_delivery(uuid,date,text) IS 'Staff-only recovery boundary; closed orders and unpaid orders cannot re-enter fulfilment.';
COMMENT ON FUNCTION public.reschedule_order_delivery(uuid,date,text) IS 'Staff-only reschedule boundary; delivered and cancelled deliveries are terminal.';
COMMENT ON FUNCTION public.get_customer_portal_documents() IS 'Customer-bound document metadata view; file URLs are intentionally excluded. Authenticated downloads use the customer-document-download function and short-lived signed URLs.';
COMMENT ON FUNCTION public.record_sms_delivery_report(text,text,text,text,jsonb,numeric) IS 'Service-role SMS delivery report boundary; provider reference and normalized destination must match before monotonic state application.';

-- ---- Record audit4–audit12 in the migration history (so `supabase db push` treats them as applied)
INSERT INTO supabase_migrations.schema_migrations (version, name) VALUES
  ('20261106150000', 'audit4_payment_target_integrity'),
  ('20261106160000', 'audit5_order_lifecycle_end_to_end'),
  ('20261106170000', 'audit6_payment_callbacks_reconciliation'),
  ('20261106180000', 'audit7_customer_documents_self_service'),
  ('20261106190000', 'audit8_communications_delivery_hardening'),
  ('20261106200000', 'audit9_admin_permissions_operational_actions'),
  ('20261106210000', 'audit10_background_workers_scheduled_processes'),
  ('20261106220000', 'audit11_database_integrity_rls'),
  ('20261106230000', 'audit12_journey_regression_hardening')
ON CONFLICT (version) DO NOTHING;

COMMIT;

-- =====================================================================================================
-- VERIFICATION (read-only). Expected values are noted on each line.
-- =====================================================================================================
SELECT 'migrations recorded in total (expect 188)' AS check, count(*)::text AS result FROM supabase_migrations.schema_migrations
UNION ALL
SELECT 'audit4–audit12 recorded (expect 9)', count(*)::text FROM supabase_migrations.schema_migrations WHERE version BETWEEN '20261106150000' AND '20261106230000'
UNION ALL
SELECT 'payment callbacks enforce target match (expect true)', (pg_get_functiondef('public.apply_customer_payment_provider_event(text,text,text,text,numeric,text,uuid,uuid,text,text,jsonb)'::regprocedure) LIKE '%Provider target does not match%')::text
UNION ALL
SELECT 'functions identical to the 188-migration build (expect 10/10)', (SELECT count(*) FILTER (WHERE md5(p.prosrc||'|'||coalesce(obj_description(p.oid,'pg_proc'),'')) = e.h) || '/' || count(*)
   FROM (VALUES ('private.ensure_automation_schedule()','c0e65d5dbfa6cac70ffe35e54b2a3d9e'),
           ('public.apply_customer_payment_provider_event(text,text,text,text,numeric,text,uuid,uuid,text,text,jsonb)','770cb1526ffaf34317961e24243b300b'),
           ('public.dispatch_order_delivery(uuid)','91901ff56d7291b898f778acbcafd31c'),
           ('public.mark_delivery_picked(uuid)','7bdd4ee37ac660b38eca226536ad6ddc'),
           ('public.record_delivery_exception(uuid,text)','5fa28a565b160f5239465432d8acd2e2'),
           ('public.record_provider_delivery_event_worker(text,text,text,text,text,text,jsonb)','a9d99ccea1d4f66e5bf2ce6305c4ad14'),
           ('public.recover_failed_delivery(uuid,date,text)','d3d024f6fad2268542785ac185928dc3'),
           ('public.reschedule_order_delivery(uuid,date,text)','b1f6b6aa7d27db3f93efb99f69b18c62'),
           ('public.get_customer_portal_documents()','b53847252c3b82f9a9b6186d928d6ed0'),
           ('public.record_sms_delivery_report(text,text,text,text,jsonb,numeric)','27c18945e7d9690db47f397c3e5e9d01')) AS e(fn, h)
   JOIN pg_proc p ON p.oid = to_regprocedure(e.fn))
UNION ALL
SELECT 'scheduler re-sync is idempotent (expect true)', (pg_get_functiondef('private.ensure_automation_schedule()'::regprocedure) LIKE '%cron.unschedule%')::text
UNION ALL
SELECT 'scheduled automation jobs unchanged (expect 6)', CASE WHEN to_regclass('cron.job') IS NULL THEN 'pg_cron not installed' ELSE (xpath('/row/c/text()', query_to_xml('SELECT count(*) AS c FROM cron.job WHERE jobname LIKE ''topline-%''', false, true, '')))[1]::text END;
