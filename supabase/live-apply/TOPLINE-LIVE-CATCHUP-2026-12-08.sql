-- =====================================================================================================
-- TOPLINE FLOORING & WATERPROOFING — LIVE CATCH-UP SCRIPT (2026-12-08)
-- Project: cvjmfplhdlfvqnnmzqcp
--
-- The live database is at 20261104180000 (147 migrations). This applies the 32 migrations it is missing,
-- in order, from 20261106120000 to 20261208090000, in ONE transaction: if any statement fails, nothing changes.
-- The 5 migrations that carried their own BEGIN;/COMMIT; have those two lines removed here (an inner COMMIT
-- would end this transaction partway). Each migration is recorded in Supabase's migration history.
--
-- Revision 2: migration 20261106120000 no longer changes triggers on auth.users (Supabase blocks that for the
-- postgres role: "must be owner of relation users"). It fixes the same signup-linking problem in Topline's
-- own functions instead.
--
-- Paste this WHOLE file into Supabase Dashboard > SQL Editor > New query > Run.
-- The result table at the bottom shows the outcome. Expected values are noted on each line.
-- =====================================================================================================

BEGIN;

-- Pre-flight: refuse to run against the wrong database or a different migration state.
DO $$
BEGIN
  IF to_regclass('public.business_payment_accounts') IS NULL OR to_regclass('public.communication_inbound') IS NULL THEN
    RAISE EXCEPTION 'STOP: this does not look like the Topline database (expected tables are missing).';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '20261104180000') THEN
    RAISE EXCEPTION 'STOP: expected the live database to be at 20261104180000 (about_page_public_setting); it is not.';
  END IF;
  IF EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version >= '20261106120000') THEN
    RAISE EXCEPTION 'STOP: migrations from 20261106120000 onward are already recorded. Nothing was changed; re-run the diagnostic.';
  END IF;
END $$;

-- =====================================================================================================
-- [1/32] 20261106120000_customer_auth_trigger_order_hardening
-- =====================================================================================================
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

-- =====================================================================================================
-- [2/32] 20261106130000_inventory_stock_adjustment_hardening
-- =====================================================================================================
-- Phase 2 inventory hardening: exact stock counts, variant audit trail and
-- correct global/warehouse quantity reconciliation.
--
-- `adjustment` with a warehouse means "set this warehouse's counted quantity";
-- the global product total changes only by that warehouse's delta. Without a
-- warehouse it means "set the global product total".
CREATE OR REPLACE FUNCTION public.adjust_product_stock(
  p_product_id uuid,
  p_quantity integer,
  p_movement_type text DEFAULT 'adjustment',
  p_warehouse_id uuid DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_reference_type text DEFAULT NULL,
  p_reference_id text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid;
  v_old integer;
  v_new integer;
  v_wh_old integer := 0;
  v_wh_new integer;
  v_delta integer;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_movement_type IS NULL OR p_movement_type NOT IN ('in','out','adjustment') THEN
    RAISE EXCEPTION 'Invalid movement type';
  END IF;
  IF p_quantity < 0 OR (p_movement_type IN ('in','out') AND p_quantity = 0) THEN
    RAISE EXCEPTION 'Quantity must be positive for stock in/out and cannot be negative for adjustment';
  END IF;

  SELECT stock_quantity INTO v_old
  FROM public.products WHERE id=p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'This product has active variants. Adjust stock on the specific variant.';
  END IF;

  IF p_warehouse_id IS NOT NULL THEN
    PERFORM 1 FROM public.warehouses WHERE id=p_warehouse_id AND is_active=true;
    IF NOT FOUND THEN RAISE EXCEPTION 'Warehouse is inactive or missing'; END IF;

    SELECT quantity INTO v_wh_old
    FROM public.warehouse_stock
    WHERE warehouse_id=p_warehouse_id AND product_id=p_product_id
    FOR UPDATE;
    v_wh_old := COALESCE(v_wh_old,0);

    v_wh_new := CASE
      WHEN p_movement_type='adjustment' THEN p_quantity
      WHEN p_movement_type='in' THEN v_wh_old + p_quantity
      ELSE v_wh_old - p_quantity
    END;
    IF v_wh_new < 0 THEN RAISE EXCEPTION 'Insufficient warehouse stock'; END IF;
    v_delta := v_wh_new-v_wh_old;
    v_new := v_old+v_delta;
  ELSE
    v_new := CASE
      WHEN p_movement_type='adjustment' THEN p_quantity
      WHEN p_movement_type='in' THEN v_old+p_quantity
      ELSE v_old-p_quantity
    END;
    v_delta := v_new-v_old;
  END IF;

  IF v_new < 0 THEN RAISE EXCEPTION 'Insufficient product stock'; END IF;

  UPDATE public.products
  SET stock_quantity=v_new,in_stock=(v_new>0),updated_at=now()
  WHERE id=p_product_id;

  IF p_warehouse_id IS NOT NULL THEN
    INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity,updated_at)
    VALUES(p_warehouse_id,p_product_id,v_wh_new,now())
    ON CONFLICT (warehouse_id,product_id)
    DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();
  END IF;

  IF v_delta <> 0 THEN
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,
      reference_type,reference_id,notes,created_by
    ) VALUES (
      p_product_id,p_warehouse_id,p_movement_type,abs(v_delta),
      CASE WHEN p_warehouse_id IS NULL THEN v_old ELSE v_wh_old END,
      CASE WHEN p_warehouse_id IS NULL THEN v_new ELSE v_wh_new END,
      COALESCE(p_reference_type,'manual_adjustment'),p_reference_id,p_notes,v_user
    );
  END IF;

  RETURN jsonb_build_object(
    'product_id',p_product_id,'previous_stock',v_old,'new_stock',v_new,
    'warehouse_previous',v_wh_old,'warehouse_new',v_wh_new,'delta',v_delta
  );
END;
$$;

-- Variant stock has its own stock counter and is consumed by variant-aware
-- checkout. All staff-side changes must use this audited exact-count RPC.
CREATE OR REPLACE FUNCTION public.set_product_variant_stock(
  p_variant_id uuid,
  p_quantity integer,
  p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid;
  v_variant public.product_variants%ROWTYPE;
  v_product_id uuid;
  v_delta integer;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_quantity < 0 THEN RAISE EXCEPTION 'Variant stock cannot be negative'; END IF;

  SELECT product_id INTO v_product_id
  FROM public.product_variants WHERE id=p_variant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product variant not found'; END IF;

  PERFORM 1 FROM public.products WHERE id=v_product_id FOR UPDATE;

  SELECT * INTO v_variant
  FROM public.product_variants WHERE id=p_variant_id AND product_id=v_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product variant not found'; END IF;

  v_delta := p_quantity-v_variant.stock_quantity;
  IF v_delta = 0 THEN
    RETURN jsonb_build_object('variant_id',p_variant_id,'previous_stock',v_variant.stock_quantity,'new_stock',p_quantity,'unchanged',true);
  END IF;

  UPDATE public.product_variants
  SET stock_quantity=p_quantity,updated_at=now()
  WHERE id=p_variant_id;

  UPDATE public.products p
  SET in_stock=EXISTS (
    SELECT 1 FROM public.product_variants pv
    WHERE pv.product_id=p.id AND pv.is_active=true AND pv.stock_quantity>0
  ),updated_at=now()
  WHERE p.id=v_variant.product_id;

  INSERT INTO public.inventory_movements(
    product_id,variant_id,movement_type,quantity,previous_stock,new_stock,
    reference_type,notes,created_by
  ) VALUES (
    v_variant.product_id,p_variant_id,'adjustment',abs(v_delta),
    v_variant.stock_quantity,p_quantity,'variant_stock_adjustment',
    NULLIF(trim(p_notes),''),v_user
  );

  RETURN jsonb_build_object('variant_id',p_variant_id,'previous_stock',v_variant.stock_quantity,'new_stock',p_quantity,'delta',v_delta);
END;
$$;

REVOKE ALL ON FUNCTION public.set_product_variant_stock(uuid,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_product_variant_stock(uuid,integer,text) TO authenticated;
REVOKE ALL ON FUNCTION public.adjust_product_stock(uuid,integer,text,uuid,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.adjust_product_stock(uuid,integer,text,uuid,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.transfer_stock(uuid,uuid,uuid,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.transfer_stock(uuid,uuid,uuid,integer,text) TO authenticated;
REVOKE ALL ON FUNCTION public.receive_purchase_order_item(uuid,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order_item(uuid,numeric) TO authenticated;
REVOKE ALL ON FUNCTION public.create_purchase_order(uuid,uuid,date,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_order(uuid,uuid,date,text) TO authenticated;
REVOKE ALL ON FUNCTION public.add_purchase_order_item(uuid,uuid,text,numeric,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.add_purchase_order_item(uuid,uuid,text,numeric,numeric) TO authenticated;
REVOKE ALL ON FUNCTION public.transition_purchase_order_lifecycle(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.transition_purchase_order_lifecycle(uuid,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_warehouse_stock(
  p_warehouse_id uuid, p_product_id uuid, p_quantity integer, p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid;
  v_old integer;
  v_delta integer;
  v_total integer;
  v_new integer;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_quantity < 0 THEN RAISE EXCEPTION 'Warehouse stock cannot be negative'; END IF;
  PERFORM 1 FROM public.warehouses WHERE id=p_warehouse_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Warehouse is inactive or missing'; END IF;

  SELECT stock_quantity INTO v_total
  FROM public.products WHERE id=p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Warehouse stock is not variant-aware. Adjust stock on the specific variant.';
  END IF;

  SELECT quantity INTO v_old
  FROM public.warehouse_stock
  WHERE warehouse_id=p_warehouse_id AND product_id=p_product_id
  FOR UPDATE;
  v_old := COALESCE(v_old,0);
  v_delta := p_quantity-v_old;
  v_new := v_total+v_delta;
  IF v_new < 0 THEN RAISE EXCEPTION 'Product stock cannot be negative'; END IF;

  INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity)
  VALUES(p_warehouse_id,p_product_id,p_quantity)
  ON CONFLICT (warehouse_id,product_id)
  DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();

  UPDATE public.products
  SET stock_quantity=v_new,in_stock=(v_new>0),updated_at=now()
  WHERE id=p_product_id;

  IF v_delta <> 0 THEN
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,
      reference_type,notes,created_by
    ) VALUES (
      p_product_id,p_warehouse_id,'adjustment',abs(v_delta),v_old,p_quantity,
      'warehouse_adjustment',p_notes,v_user
    );
  END IF;

  RETURN jsonb_build_object(
    'warehouse_previous',v_old,'warehouse_new',p_quantity,
    'product_previous',v_total,'product_new',v_new,'delta',v_delta
  );
END;
$$;

REVOKE ALL ON FUNCTION public.set_warehouse_stock(uuid,uuid,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_warehouse_stock(uuid,uuid,integer,text) TO authenticated;

-- A warehouse cannot be deleted while it holds stock: ON DELETE CASCADE on
-- warehouse_stock would otherwise erase inventory records without reducing
-- the product total or preserving a transfer/adjustment audit trail.
-- Variant deletion must never cascade away inventory movement history or
-- detach variants from active reservations/orders. Retire variants by setting
-- is_active=false after stock has been reconciled to zero.
CREATE OR REPLACE FUNCTION public.prevent_product_variant_delete_with_history()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.stock_quantity > 0 THEN
    RAISE EXCEPTION 'Variant still has stock. Record a stock adjustment to zero before archiving it.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.inventory_movements im WHERE im.variant_id=OLD.id)
     OR EXISTS (SELECT 1 FROM public.inventory_reservations ir WHERE ir.variant_id=OLD.id)
     OR EXISTS (SELECT 1 FROM public.inventory_alerts ia WHERE ia.variant_id=OLD.id)
     OR EXISTS (SELECT 1 FROM public.order_items oi WHERE oi.variant_id=OLD.id) THEN
    RAISE EXCEPTION 'Variant has inventory or order history. Archive it instead of deleting it.';
  END IF;
  RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS trg_prevent_product_variant_delete_with_history ON public.product_variants;
CREATE TRIGGER trg_prevent_product_variant_delete_with_history
BEFORE DELETE ON public.product_variants
FOR EACH ROW EXECUTE FUNCTION public.prevent_product_variant_delete_with_history();
REVOKE ALL ON FUNCTION public.prevent_product_variant_delete_with_history() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.prevent_warehouse_delete_with_stock()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.warehouse_stock ws
    WHERE ws.warehouse_id=OLD.id AND ws.quantity>0
  ) THEN
    RAISE EXCEPTION 'Warehouse still holds stock. Transfer or write off all stock before deleting it.';
  END IF;
  RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS trg_prevent_warehouse_delete_with_stock ON public.warehouses;
CREATE TRIGGER trg_prevent_warehouse_delete_with_stock
BEFORE DELETE ON public.warehouses
FOR EACH ROW EXECUTE FUNCTION public.prevent_warehouse_delete_with_stock();
REVOKE ALL ON FUNCTION public.prevent_warehouse_delete_with_stock() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.transition_purchase_order_lifecycle(
  p_purchase_order_id uuid,
  p_status text,
  p_note text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private
AS $$
DECLARE
  v_user uuid;
  v_po public.purchase_orders%ROWTYPE;
  v_allowed boolean := false;
  v_item_count integer;
  v_remaining numeric;
BEGIN
  v_user := private.require_staff_permission('procurement','update');

  IF p_status NOT IN ('draft','pending','sent','ordered','partial','received','cancelled')
    THEN RAISE EXCEPTION 'Invalid purchase order status'; END IF;

  SELECT * INTO v_po
  FROM public.purchase_orders
  WHERE id=p_purchase_order_id
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;

  IF v_po.status = p_status THEN
    RETURN jsonb_build_object('success',true,'purchase_order_id',p_purchase_order_id,
                              'status',p_status,'unchanged',true);
  END IF;

  v_allowed := CASE v_po.status
    WHEN 'draft' THEN p_status IN ('pending','sent','cancelled')
    WHEN 'pending' THEN p_status IN ('sent','ordered','cancelled')
    WHEN 'sent' THEN p_status IN ('ordered','cancelled')
    WHEN 'ordered' THEN p_status IN ('partial','received','cancelled')
    WHEN 'partial' THEN p_status IN ('received','cancelled')
    WHEN 'received' THEN false
    WHEN 'cancelled' THEN false
    ELSE false
  END;

  IF NOT v_allowed THEN
    RAISE EXCEPTION 'Invalid purchase order transition from % to %',v_po.status,p_status;
  END IF;

  SELECT count(*) INTO v_item_count
  FROM public.purchase_order_items
  WHERE purchase_order_id=p_purchase_order_id;

  IF p_status IN ('pending','sent','ordered') AND v_item_count=0
    THEN RAISE EXCEPTION 'Purchase order must contain at least one line item'; END IF;
  IF p_status IN ('pending','sent','ordered') AND EXISTS (
    SELECT 1 FROM public.purchase_order_items
    WHERE purchase_order_id=p_purchase_order_id AND product_id IS NULL
  ) THEN
    RAISE EXCEPTION 'Every stock purchase order line must be linked to a product before ordering';
  END IF;
  IF p_status IN ('pending','sent','ordered') AND EXISTS (
    SELECT 1 FROM public.purchase_order_items
    WHERE purchase_order_id=p_purchase_order_id
      AND (quantity_ordered <> trunc(quantity_ordered) OR quantity_received <> trunc(quantity_received))
  ) THEN
    RAISE EXCEPTION 'Purchase order inventory quantities must be whole units';
  END IF;

  IF p_status='ordered' AND v_po.warehouse_id IS NULL
    THEN RAISE EXCEPTION 'Purchase order requires a receiving warehouse'; END IF;

  IF p_status='received' THEN
    SELECT coalesce(sum(greatest(quantity_ordered-quantity_received,0)),0)
      INTO v_remaining
    FROM public.purchase_order_items
    WHERE purchase_order_id=p_purchase_order_id;
    IF v_remaining > 0 THEN RAISE EXCEPTION 'Purchase order still has unreceived quantities'; END IF;
  END IF;

  UPDATE public.purchase_orders
  SET status=p_status,
      actual_delivery_date=CASE WHEN p_status='received' THEN coalesce(actual_delivery_date,current_date)
                                ELSE actual_delivery_date END,
      updated_at=now()
  WHERE id=p_purchase_order_id;

  INSERT INTO public.procurement_events(
    purchase_order_id,event_type,from_status,to_status,note,created_by
  )
  VALUES(
    p_purchase_order_id,p_status,v_po.status,p_status,
    NULLIF(trim(p_note),''),v_user
  );

  RETURN jsonb_build_object('success',true,'purchase_order_id',p_purchase_order_id,
                            'status',p_status,'updated_by',v_user);
END;
$$;

CREATE OR REPLACE FUNCTION public.add_purchase_order_item(
  p_purchase_order_id uuid,
  p_product_id uuid,
  p_description text,
  p_quantity numeric,
  p_unit_cost numeric
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private
AS $$
DECLARE v_user uuid; v_id uuid; v_total numeric; v_status text;
BEGIN
  v_user := private.require_staff_permission('procurement','insert');

  IF p_product_id IS NULL THEN
    RAISE EXCEPTION 'Select a catalogue product for every stock purchase order line';
  END IF;
  IF p_quantity <= 0 OR p_quantity <> trunc(p_quantity) OR p_unit_cost < 0 THEN
    RAISE EXCEPTION 'Quantity must be a positive whole number and unit cost cannot be negative';
  END IF;
  IF NULLIF(trim(p_description),'') IS NULL THEN
    RAISE EXCEPTION 'Item description is required';
  END IF;

  SELECT status INTO v_status
  FROM public.purchase_orders
  WHERE id=p_purchase_order_id
  FOR UPDATE;
  IF NOT FOUND OR v_status NOT IN ('draft','pending') THEN
    RAISE EXCEPTION 'Purchase order is not editable';
  END IF;

  PERFORM 1 FROM public.products WHERE id=p_product_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found or inactive'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Purchase order receiving is not variant-aware. Use the variant stock adjustment until variant receiving is supported.';
  END IF;

  INSERT INTO public.purchase_order_items(
    purchase_order_id,product_id,description,quantity_ordered,unit_cost,total_price
  )
  VALUES(
    p_purchase_order_id,p_product_id,trim(p_description),p_quantity,p_unit_cost,
    round(p_quantity*p_unit_cost,2)
  )
  RETURNING id INTO v_id;

  SELECT coalesce(sum(quantity_ordered*unit_cost),0)
    INTO v_total
  FROM public.purchase_order_items
  WHERE purchase_order_id=p_purchase_order_id;

  UPDATE public.purchase_orders
  SET total_amount=round(v_total,2),updated_at=now()
  WHERE id=p_purchase_order_id;

  INSERT INTO public.procurement_events(
    purchase_order_id,event_type,note,created_by
  )
  VALUES(
    p_purchase_order_id,'item_added',
    format('Added item %s, qty %s at %s',trim(p_description),p_quantity,p_unit_cost),
    v_user
  );

  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.transfer_stock(
  p_from_warehouse_id uuid, p_to_warehouse_id uuid, p_product_id uuid, p_quantity integer, p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE v_user uuid; v_from integer; v_to integer; v_id uuid := gen_random_uuid(); v_no text;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_from_warehouse_id = p_to_warehouse_id THEN RAISE EXCEPTION 'Source and destination must differ'; END IF;
  IF p_quantity <= 0 THEN RAISE EXCEPTION 'Quantity must be positive'; END IF;
  PERFORM 1 FROM public.products WHERE id=p_product_id AND is_active=true FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product is inactive or missing'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Warehouse transfers are not variant-aware. Adjust stock on the specific variant.';
  END IF;
  PERFORM 1 FROM public.warehouses WHERE id=p_from_warehouse_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Source warehouse is inactive or missing'; END IF;
  PERFORM 1 FROM public.warehouses WHERE id=p_to_warehouse_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Destination warehouse is inactive or missing'; END IF;
  SELECT quantity INTO v_from FROM public.warehouse_stock WHERE warehouse_id=p_from_warehouse_id AND product_id=p_product_id FOR UPDATE;
  v_from := COALESCE(v_from,0); IF v_from < p_quantity THEN RAISE EXCEPTION 'Insufficient stock at source warehouse'; END IF;
  SELECT quantity INTO v_to FROM public.warehouse_stock WHERE warehouse_id=p_to_warehouse_id AND product_id=p_product_id FOR UPDATE;
  v_to := COALESCE(v_to,0);
  UPDATE public.warehouse_stock SET quantity=v_from-p_quantity,updated_at=now() WHERE warehouse_id=p_from_warehouse_id AND product_id=p_product_id;
  INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity) VALUES(p_to_warehouse_id,p_product_id,v_to+p_quantity)
    ON CONFLICT (warehouse_id,product_id) DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();
  v_no := 'TR-' || to_char(now(),'YYYYMMDDHH24MISS') || '-' || substr(replace(v_id::text,'-',''),1,6);
  INSERT INTO public.stock_transfers(id,transfer_number,from_warehouse_id,to_warehouse_id,product_id,quantity,status,notes,created_by)
  VALUES(v_id,v_no,p_from_warehouse_id,p_to_warehouse_id,p_product_id,p_quantity,'completed',p_notes,v_user);
  INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,reference_type,reference_id,notes,created_by)
  VALUES(p_product_id,p_from_warehouse_id,'out',p_quantity,v_from,v_from-p_quantity,'transfer',v_id::text,p_notes,v_user),
        (p_product_id,p_to_warehouse_id,'in',p_quantity,v_to,v_to+p_quantity,'transfer',v_id::text,p_notes,v_user);
  RETURN jsonb_build_object('id',v_id,'transfer_number',v_no,'from_quantity',v_from-p_quantity,'to_quantity',v_to+p_quantity);
END;
$$;

CREATE OR REPLACE FUNCTION public.receive_purchase_order_item(p_item_id uuid, p_quantity numeric)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid; v_item public.purchase_order_items%ROWTYPE; v_po public.purchase_orders%ROWTYPE;
  v_delta numeric; v_product_stock integer; v_wh integer; v_prev integer; v_new integer; v_purchase_order_id uuid;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_quantity <= 0 OR p_quantity <> trunc(p_quantity) THEN
    RAISE EXCEPTION 'Receipt quantity must be a positive whole number';
  END IF;
  SELECT purchase_order_id INTO v_purchase_order_id
  FROM public.purchase_order_items WHERE id=p_item_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order item not found'; END IF;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id=v_purchase_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
  IF v_po.status NOT IN ('ordered','partial') THEN
    RAISE EXCEPTION 'Purchase order is not open for receiving';
  END IF;

  SELECT * INTO v_item FROM public.purchase_order_items WHERE id=p_item_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order item not found'; END IF;
  v_delta := p_quantity;
  IF v_item.quantity_received + v_delta > v_item.quantity_ordered THEN RAISE EXCEPTION 'Cannot receive more than ordered'; END IF;
  IF v_item.product_id IS NULL THEN RAISE EXCEPTION 'Receipt requires a linked product'; END IF;
  SELECT stock_quantity INTO v_product_stock FROM public.products WHERE id=v_item.product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=v_item.product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Purchase order receiving is not variant-aware. Do not receive this line against parent-product stock.';
  END IF;
  v_new := v_product_stock + v_delta::integer;
  UPDATE public.products SET stock_quantity=v_new,in_stock=true,updated_at=now() WHERE id=v_item.product_id;
  UPDATE public.purchase_order_items SET quantity_received=quantity_received+v_delta WHERE id=p_item_id;
  IF v_po.warehouse_id IS NOT NULL THEN
    SELECT quantity INTO v_prev FROM public.warehouse_stock WHERE warehouse_id=v_po.warehouse_id AND product_id=v_item.product_id FOR UPDATE;
    v_prev := COALESCE(v_prev,0); v_wh := v_prev + v_delta::integer;
    INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity) VALUES(v_po.warehouse_id,v_item.product_id,v_wh)
      ON CONFLICT (warehouse_id,product_id) DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();
  END IF;
  INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,reference_type,reference_id,notes,created_by)
  VALUES(v_item.product_id,v_po.warehouse_id,'in',v_delta::integer,v_product_stock,v_new,'purchase_receipt',v_po.id::text,'Goods received',v_user);
  UPDATE public.purchase_orders SET status=CASE WHEN NOT EXISTS(SELECT 1 FROM public.purchase_order_items WHERE purchase_order_id=v_po.id AND quantity_received < quantity_ordered) THEN 'received' ELSE 'partial' END,
    actual_delivery_date=CASE WHEN NOT EXISTS(SELECT 1 FROM public.purchase_order_items WHERE purchase_order_id=v_po.id AND quantity_received < quantity_ordered) THEN current_date ELSE actual_delivery_date END,updated_at=now() WHERE id=v_po.id;

  INSERT INTO public.procurement_events(purchase_order_id,event_type,from_status,to_status,note,created_by)
  SELECT v_po.id,'goods_received',v_po.status,po.status,
    format('Received %s units for %s',v_delta,v_item.description),v_user
  FROM public.purchase_orders po WHERE po.id=v_po.id;

  RETURN jsonb_build_object('purchase_order_id',v_po.id,'item_id',p_item_id,'received',v_item.quantity_received+v_delta,'stock',v_new);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_order_payment_transaction(
  p_order_id uuid,
  p_amount numeric,
  p_method text,
  p_reference text DEFAULT NULL,
  p_provider text DEFAULT NULL,
  p_provider_transaction_id text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public,private
AS $$
DECLARE
  v_user uuid; v_order public.orders%ROWTYPE; v_paid numeric(12,2);
  v_item record; v_tx public.payment_transactions%ROWTYPE; v_status text;
  v_remaining numeric(12,2); v_reserved numeric(12,2); v_stock numeric(12,2);
BEGIN
  v_user := private.require_staff_permission('finance','update');
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Payment amount must be positive'; END IF;
  IF p_method NOT IN ('mpesa','card','bank_transfer','cash','cheque','other') THEN RAISE EXCEPTION 'Invalid payment method'; END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT * INTO v_tx FROM public.payment_transactions WHERE idempotency_key=trim(p_idempotency_key);
    IF FOUND THEN RETURN jsonb_build_object('success',true,'payment_id',v_tx.id,'status',v_tx.status,'idempotent_replay',true); END IF;
  END IF;
  IF p_provider IS NOT NULL AND p_provider_transaction_id IS NOT NULL THEN
    SELECT * INTO v_tx FROM public.payment_transactions WHERE provider=p_provider AND provider_transaction_id=p_provider_transaction_id;
    IF FOUND THEN RETURN jsonb_build_object('success',true,'payment_id',v_tx.id,'status',v_tx.status,'idempotent_replay',true); END IF;
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
  IF v_order.status='cancelled' THEN RAISE EXCEPTION 'Cancelled order cannot receive payment'; END IF;

  SELECT COALESCE(SUM(amount),0) INTO v_paid
    FROM public.payment_transactions WHERE order_id=p_order_id AND status='successful';
  v_remaining := GREATEST(v_order.total_amount-v_paid,0);
  IF p_amount > v_remaining THEN RAISE EXCEPTION 'Payment exceeds outstanding order balance'; END IF;

  IF p_amount = v_remaining THEN
    FOR v_item IN
      SELECT r.product_id,r.variant_id,SUM(r.quantity)::numeric AS required_qty
        FROM public.inventory_reservations r
       WHERE r.order_id=p_order_id AND r.status='reserved'
       GROUP BY r.product_id,r.variant_id
    LOOP
      SELECT COALESCE(SUM(r.quantity),0) INTO v_reserved
        FROM public.inventory_reservations r
       WHERE r.order_id=p_order_id
         AND r.product_id=v_item.product_id
         AND r.variant_id IS NOT DISTINCT FROM v_item.variant_id
         AND r.status='reserved'
         AND (r.expires_at IS NULL OR r.expires_at > now());
      IF v_reserved < v_item.required_qty THEN RAISE EXCEPTION 'Order stock reservation is no longer available'; END IF;

      IF v_item.variant_id IS NOT NULL THEN
        SELECT stock_quantity INTO v_stock FROM public.product_variants WHERE id=v_item.variant_id FOR UPDATE;
      ELSE
        SELECT stock_quantity INTO v_stock FROM public.products WHERE id=v_item.product_id FOR UPDATE;
      END IF;
      IF COALESCE(v_stock,0) < v_item.required_qty THEN RAISE EXCEPTION 'Insufficient stock to complete payment'; END IF;
    END LOOP;
  END IF;

  INSERT INTO public.payment_transactions(
    order_id,amount,method,provider,provider_transaction_id,
    provider_reference,status,idempotency_key,notes,paid_at,created_by
  ) VALUES(
    p_order_id,p_amount,p_method,p_provider,p_provider_transaction_id,
    p_reference,'successful',nullif(trim(coalesce(p_idempotency_key,'')),''),p_notes,now(),v_user
  ) RETURNING * INTO v_tx;

  v_paid := v_paid + p_amount;
  v_status := CASE WHEN v_paid >= v_order.total_amount THEN 'paid' WHEN v_paid > 0 THEN 'partial' ELSE 'pending' END;

  UPDATE public.orders
     SET payment_status=v_status,
         status=CASE WHEN v_status='paid' AND status='pending' THEN 'confirmed' ELSE status END,
         updated_at=now()
   WHERE id=p_order_id;

  IF v_status='paid' THEN
    FOR v_item IN
      SELECT r.product_id,r.variant_id,SUM(r.quantity)::integer AS qty
        FROM public.inventory_reservations r
       WHERE r.order_id=p_order_id AND r.status='reserved'
       GROUP BY r.product_id,r.variant_id
    LOOP
      IF v_item.variant_id IS NOT NULL THEN
        PERFORM 1 FROM public.products WHERE id=v_item.product_id FOR UPDATE;
        UPDATE public.product_variants
           SET stock_quantity=stock_quantity-v_item.qty,
               updated_at=now()
         WHERE id=v_item.variant_id AND stock_quantity >= v_item.qty;
        IF NOT FOUND THEN RAISE EXCEPTION 'Insufficient variant stock to complete payment'; END IF;
        UPDATE public.products p
           SET in_stock=EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p.id AND pv.is_active=true AND pv.stock_quantity>0),
               updated_at=now()
         WHERE p.id=v_item.product_id;
      ELSE
        UPDATE public.products
           SET stock_quantity=stock_quantity-v_item.qty,
               in_stock=(stock_quantity-v_item.qty > 0),
               updated_at=now()
         WHERE id=v_item.product_id AND stock_quantity >= v_item.qty;
        IF NOT FOUND THEN RAISE EXCEPTION 'Insufficient stock to complete payment'; END IF;
      END IF;

      INSERT INTO public.inventory_movements(
        product_id,variant_id,movement_type,quantity,reference_type,reference_id,notes,created_by
      ) VALUES(
        v_item.product_id,v_item.variant_id,'out',v_item.qty,'order',p_order_id::text,
        CASE WHEN v_item.variant_id IS NOT NULL THEN 'Stock consumed by paid ecommerce order variant' ELSE 'Stock consumed by paid ecommerce order' END,
        v_user
      );
    END LOOP;

    UPDATE public.inventory_reservations
       SET status='converted',updated_at=now()
     WHERE order_id=p_order_id AND status='reserved';
  END IF;

  RETURN jsonb_build_object('success',true,'payment_id',v_tx.id,'order_id',p_order_id,'amount_paid',v_paid,'payment_status',v_status);
END;
$$;


-- Low-stock alerts were readable/resolvable in the admin UI but no database
-- lifecycle created them. Maintain one active alert per product or variant and
-- resolve it automatically when stock recovers or the item is deactivated.
WITH ranked_product_alerts AS (
  SELECT id,row_number() OVER (PARTITION BY product_id ORDER BY created_at DESC,id DESC) AS rn
  FROM public.inventory_alerts
  WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
)
UPDATE public.inventory_alerts
SET is_resolved=true,resolved_at=now()
WHERE id IN (SELECT id FROM ranked_product_alerts WHERE rn>1);

WITH ranked_variant_alerts AS (
  SELECT id,row_number() OVER (PARTITION BY variant_id ORDER BY created_at DESC,id DESC) AS rn
  FROM public.inventory_alerts
  WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
)
UPDATE public.inventory_alerts
SET is_resolved=true,resolved_at=now()
WHERE id IN (SELECT id FROM ranked_variant_alerts WHERE rn>1);

CREATE UNIQUE INDEX IF NOT EXISTS inventory_alerts_active_product_low_stock_uidx
ON public.inventory_alerts(product_id)
WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false;

CREATE UNIQUE INDEX IF NOT EXISTS inventory_alerts_active_variant_low_stock_uidx
ON public.inventory_alerts(variant_id)
WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false;

CREATE OR REPLACE FUNCTION public.sync_product_low_stock_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_active
     AND NOT EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=NEW.id AND pv.is_active=true)
     AND NEW.stock_quantity <= NEW.low_stock_threshold THEN
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    VALUES(NEW.id,NULL,'low_stock',NEW.low_stock_threshold,NEW.stock_quantity,false)
    ON CONFLICT (product_id)
      WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  ELSE
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE product_id=NEW.id AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false;
  END IF;

  IF NOT NEW.is_active THEN
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE product_id=NEW.id AND variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false;
  ELSE
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    SELECT pv.product_id,pv.id,'low_stock',pv.low_stock_threshold,pv.stock_quantity,false
    FROM public.product_variants pv
    WHERE pv.product_id=NEW.id AND pv.is_active=true
      AND pv.stock_quantity<=pv.low_stock_threshold
    ON CONFLICT (variant_id)
      WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_variant_low_stock_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_product_active boolean;
BEGIN
  SELECT is_active INTO v_product_active
  FROM public.products WHERE id=NEW.product_id;

  IF NEW.is_active AND coalesce(v_product_active,false)
     AND NEW.stock_quantity <= NEW.low_stock_threshold THEN
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    VALUES(NEW.product_id,NEW.id,'low_stock',NEW.low_stock_threshold,NEW.stock_quantity,false)
    ON CONFLICT (variant_id)
      WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  ELSE
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE variant_id=NEW.id AND alert_type='low_stock' AND is_resolved=false;
  END IF;

  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=NEW.product_id AND pv.is_active=true) THEN
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE product_id=NEW.product_id AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false;
  ELSIF coalesce(v_product_active,false) THEN
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    SELECT p.id,NULL,'low_stock',p.low_stock_threshold,p.stock_quantity,false
    FROM public.products p
    WHERE p.id=NEW.product_id AND p.stock_quantity<=p.low_stock_threshold
    ON CONFLICT (product_id)
      WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_product_low_stock_alert ON public.products;
CREATE TRIGGER trg_sync_product_low_stock_alert
AFTER INSERT OR UPDATE OF stock_quantity,low_stock_threshold,is_active
ON public.products FOR EACH ROW EXECUTE FUNCTION public.sync_product_low_stock_alert();

DROP TRIGGER IF EXISTS trg_sync_variant_low_stock_alert ON public.product_variants;
CREATE TRIGGER trg_sync_variant_low_stock_alert
AFTER INSERT OR UPDATE OF stock_quantity,low_stock_threshold,is_active
ON public.product_variants FOR EACH ROW EXECUTE FUNCTION public.sync_variant_low_stock_alert();

REVOKE ALL ON FUNCTION public.sync_product_low_stock_alert() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.sync_variant_low_stock_alert() FROM PUBLIC,anon,authenticated;

-- Backfill current low-stock state once so the admin queue reflects existing
-- inventory as well as future stock movements.
INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
SELECT p.id,NULL,'low_stock',p.low_stock_threshold,p.stock_quantity,false
FROM public.products p
WHERE p.is_active=true
  AND p.stock_quantity<=p.low_stock_threshold
  AND NOT EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p.id AND pv.is_active=true)
ON CONFLICT (product_id)
  WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;

INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
SELECT pv.product_id,pv.id,'low_stock',pv.low_stock_threshold,pv.stock_quantity,false
FROM public.product_variants pv
JOIN public.products p ON p.id=pv.product_id AND p.is_active=true
WHERE pv.is_active=true AND pv.stock_quantity<=pv.low_stock_threshold
ON CONFLICT (variant_id)
  WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
CREATE OR REPLACE FUNCTION public.remove_purchase_order_item(
  p_item_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private
AS $$
DECLARE
  v_user uuid; v_item public.purchase_order_items%ROWTYPE; v_total numeric; v_po_id uuid; v_po_status text;
BEGIN
  v_user := private.require_staff_permission('procurement','update');

  SELECT purchase_order_id INTO v_po_id
  FROM public.purchase_order_items WHERE id=p_item_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order item not found'; END IF;

  SELECT status INTO v_po_status
  FROM public.purchase_orders WHERE id=v_po_id FOR UPDATE;
  IF NOT FOUND OR v_po_status NOT IN ('draft','pending') THEN
    RAISE EXCEPTION 'Purchase order is not editable';
  END IF;

  SELECT * INTO v_item
  FROM public.purchase_order_items
  WHERE id=p_item_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order item not found'; END IF;
  IF v_item.quantity_received > 0 THEN RAISE EXCEPTION 'Received items cannot be removed'; END IF;

  DELETE FROM public.purchase_order_items WHERE id=p_item_id;

  SELECT coalesce(sum(quantity_ordered*unit_cost),0)
    INTO v_total
  FROM public.purchase_order_items
  WHERE purchase_order_id=v_item.purchase_order_id;

  UPDATE public.purchase_orders
  SET total_amount=round(v_total,2),updated_at=now()
  WHERE id=v_item.purchase_order_id;

  INSERT INTO public.procurement_events(
    purchase_order_id,event_type,note,created_by
  )
  VALUES(v_item.purchase_order_id,'item_removed',
         format('Removed item %s',v_item.description),v_user);

  RETURN jsonb_build_object('success',true,'purchase_order_id',v_item.purchase_order_id);
END;
$$;

-- Phase 2 inventory hardening: exact stock counts, variant audit trail and
-- correct global/warehouse quantity reconciliation.
--
-- `adjustment` with a warehouse means "set this warehouse's counted quantity";
-- the global product total changes only by that warehouse's delta. Without a
-- warehouse it means "set the global product total".
CREATE OR REPLACE FUNCTION public.adjust_product_stock(
  p_product_id uuid,
  p_quantity integer,
  p_movement_type text DEFAULT 'adjustment',
  p_warehouse_id uuid DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_reference_type text DEFAULT NULL,
  p_reference_id text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid;
  v_old integer;
  v_new integer;
  v_wh_old integer := 0;
  v_wh_new integer;
  v_delta integer;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_movement_type IS NULL OR p_movement_type NOT IN ('in','out','adjustment') THEN
    RAISE EXCEPTION 'Invalid movement type';
  END IF;
  IF p_quantity < 0 OR (p_movement_type IN ('in','out') AND p_quantity = 0) THEN
    RAISE EXCEPTION 'Quantity must be positive for stock in/out and cannot be negative for adjustment';
  END IF;

  SELECT stock_quantity INTO v_old
  FROM public.products WHERE id=p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'This product has active variants. Adjust stock on the specific variant.';
  END IF;

  IF p_warehouse_id IS NOT NULL THEN
    PERFORM 1 FROM public.warehouses WHERE id=p_warehouse_id AND is_active=true;
    IF NOT FOUND THEN RAISE EXCEPTION 'Warehouse is inactive or missing'; END IF;

    SELECT quantity INTO v_wh_old
    FROM public.warehouse_stock
    WHERE warehouse_id=p_warehouse_id AND product_id=p_product_id
    FOR UPDATE;
    v_wh_old := COALESCE(v_wh_old,0);

    v_wh_new := CASE
      WHEN p_movement_type='adjustment' THEN p_quantity
      WHEN p_movement_type='in' THEN v_wh_old + p_quantity
      ELSE v_wh_old - p_quantity
    END;
    IF v_wh_new < 0 THEN RAISE EXCEPTION 'Insufficient warehouse stock'; END IF;
    v_delta := v_wh_new-v_wh_old;
    v_new := v_old+v_delta;
  ELSE
    v_new := CASE
      WHEN p_movement_type='adjustment' THEN p_quantity
      WHEN p_movement_type='in' THEN v_old+p_quantity
      ELSE v_old-p_quantity
    END;
    v_delta := v_new-v_old;
  END IF;

  IF v_new < 0 THEN RAISE EXCEPTION 'Insufficient product stock'; END IF;

  UPDATE public.products
  SET stock_quantity=v_new,in_stock=(v_new>0),updated_at=now()
  WHERE id=p_product_id;

  IF p_warehouse_id IS NOT NULL THEN
    INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity,updated_at)
    VALUES(p_warehouse_id,p_product_id,v_wh_new,now())
    ON CONFLICT (warehouse_id,product_id)
    DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();
  END IF;

  IF v_delta <> 0 THEN
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,
      reference_type,reference_id,notes,created_by
    ) VALUES (
      p_product_id,p_warehouse_id,p_movement_type,abs(v_delta),
      CASE WHEN p_warehouse_id IS NULL THEN v_old ELSE v_wh_old END,
      CASE WHEN p_warehouse_id IS NULL THEN v_new ELSE v_wh_new END,
      COALESCE(p_reference_type,'manual_adjustment'),p_reference_id,p_notes,v_user
    );
  END IF;

  RETURN jsonb_build_object(
    'product_id',p_product_id,'previous_stock',v_old,'new_stock',v_new,
    'warehouse_previous',v_wh_old,'warehouse_new',v_wh_new,'delta',v_delta
  );
END;
$$;

-- Variant stock has its own stock counter and is consumed by variant-aware
-- checkout. All staff-side changes must use this audited exact-count RPC.
CREATE OR REPLACE FUNCTION public.set_product_variant_stock(
  p_variant_id uuid,
  p_quantity integer,
  p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid;
  v_variant public.product_variants%ROWTYPE;
  v_product_id uuid;
  v_delta integer;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_quantity < 0 THEN RAISE EXCEPTION 'Variant stock cannot be negative'; END IF;

  SELECT product_id INTO v_product_id
  FROM public.product_variants WHERE id=p_variant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product variant not found'; END IF;

  PERFORM 1 FROM public.products WHERE id=v_product_id FOR UPDATE;

  SELECT * INTO v_variant
  FROM public.product_variants WHERE id=p_variant_id AND product_id=v_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product variant not found'; END IF;

  v_delta := p_quantity-v_variant.stock_quantity;
  IF v_delta = 0 THEN
    RETURN jsonb_build_object('variant_id',p_variant_id,'previous_stock',v_variant.stock_quantity,'new_stock',p_quantity,'unchanged',true);
  END IF;

  UPDATE public.product_variants
  SET stock_quantity=p_quantity,updated_at=now()
  WHERE id=p_variant_id;

  UPDATE public.products p
  SET in_stock=EXISTS (
    SELECT 1 FROM public.product_variants pv
    WHERE pv.product_id=p.id AND pv.is_active=true AND pv.stock_quantity>0
  ),updated_at=now()
  WHERE p.id=v_variant.product_id;

  INSERT INTO public.inventory_movements(
    product_id,variant_id,movement_type,quantity,previous_stock,new_stock,
    reference_type,notes,created_by
  ) VALUES (
    v_variant.product_id,p_variant_id,'adjustment',abs(v_delta),
    v_variant.stock_quantity,p_quantity,'variant_stock_adjustment',
    NULLIF(trim(p_notes),''),v_user
  );

  RETURN jsonb_build_object('variant_id',p_variant_id,'previous_stock',v_variant.stock_quantity,'new_stock',p_quantity,'delta',v_delta);
END;
$$;

REVOKE ALL ON FUNCTION public.set_product_variant_stock(uuid,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_product_variant_stock(uuid,integer,text) TO authenticated;
REVOKE ALL ON FUNCTION public.adjust_product_stock(uuid,integer,text,uuid,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.adjust_product_stock(uuid,integer,text,uuid,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.transfer_stock(uuid,uuid,uuid,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.transfer_stock(uuid,uuid,uuid,integer,text) TO authenticated;
REVOKE ALL ON FUNCTION public.receive_purchase_order_item(uuid,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order_item(uuid,numeric) TO authenticated;
REVOKE ALL ON FUNCTION public.create_purchase_order(uuid,uuid,date,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_order(uuid,uuid,date,text) TO authenticated;
REVOKE ALL ON FUNCTION public.add_purchase_order_item(uuid,uuid,text,numeric,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.add_purchase_order_item(uuid,uuid,text,numeric,numeric) TO authenticated;
REVOKE ALL ON FUNCTION public.transition_purchase_order_lifecycle(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.transition_purchase_order_lifecycle(uuid,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_warehouse_stock(
  p_warehouse_id uuid, p_product_id uuid, p_quantity integer, p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid;
  v_old integer;
  v_delta integer;
  v_total integer;
  v_new integer;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_quantity < 0 THEN RAISE EXCEPTION 'Warehouse stock cannot be negative'; END IF;
  PERFORM 1 FROM public.warehouses WHERE id=p_warehouse_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Warehouse is inactive or missing'; END IF;

  SELECT stock_quantity INTO v_total
  FROM public.products WHERE id=p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Warehouse stock is not variant-aware. Adjust stock on the specific variant.';
  END IF;

  SELECT quantity INTO v_old
  FROM public.warehouse_stock
  WHERE warehouse_id=p_warehouse_id AND product_id=p_product_id
  FOR UPDATE;
  v_old := COALESCE(v_old,0);
  v_delta := p_quantity-v_old;
  v_new := v_total+v_delta;
  IF v_new < 0 THEN RAISE EXCEPTION 'Product stock cannot be negative'; END IF;

  INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity)
  VALUES(p_warehouse_id,p_product_id,p_quantity)
  ON CONFLICT (warehouse_id,product_id)
  DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();

  UPDATE public.products
  SET stock_quantity=v_new,in_stock=(v_new>0),updated_at=now()
  WHERE id=p_product_id;

  IF v_delta <> 0 THEN
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,
      reference_type,notes,created_by
    ) VALUES (
      p_product_id,p_warehouse_id,'adjustment',abs(v_delta),v_old,p_quantity,
      'warehouse_adjustment',p_notes,v_user
    );
  END IF;

  RETURN jsonb_build_object(
    'warehouse_previous',v_old,'warehouse_new',p_quantity,
    'product_previous',v_total,'product_new',v_new,'delta',v_delta
  );
END;
$$;

REVOKE ALL ON FUNCTION public.set_warehouse_stock(uuid,uuid,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_warehouse_stock(uuid,uuid,integer,text) TO authenticated;

-- A warehouse cannot be deleted while it holds stock: ON DELETE CASCADE on
-- warehouse_stock would otherwise erase inventory records without reducing
-- the product total or preserving a transfer/adjustment audit trail.
-- Variant deletion must never cascade away inventory movement history or
-- detach variants from active reservations/orders. Retire variants by setting
-- is_active=false after stock has been reconciled to zero.
CREATE OR REPLACE FUNCTION public.prevent_product_variant_delete_with_history()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.stock_quantity > 0 THEN
    RAISE EXCEPTION 'Variant still has stock. Record a stock adjustment to zero before archiving it.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.inventory_movements im WHERE im.variant_id=OLD.id)
     OR EXISTS (SELECT 1 FROM public.inventory_reservations ir WHERE ir.variant_id=OLD.id)
     OR EXISTS (SELECT 1 FROM public.inventory_alerts ia WHERE ia.variant_id=OLD.id)
     OR EXISTS (SELECT 1 FROM public.order_items oi WHERE oi.variant_id=OLD.id) THEN
    RAISE EXCEPTION 'Variant has inventory or order history. Archive it instead of deleting it.';
  END IF;
  RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS trg_prevent_product_variant_delete_with_history ON public.product_variants;
CREATE TRIGGER trg_prevent_product_variant_delete_with_history
BEFORE DELETE ON public.product_variants
FOR EACH ROW EXECUTE FUNCTION public.prevent_product_variant_delete_with_history();
REVOKE ALL ON FUNCTION public.prevent_product_variant_delete_with_history() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.prevent_warehouse_delete_with_stock()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.warehouse_stock ws
    WHERE ws.warehouse_id=OLD.id AND ws.quantity>0
  ) THEN
    RAISE EXCEPTION 'Warehouse still holds stock. Transfer or write off all stock before deleting it.';
  END IF;
  RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS trg_prevent_warehouse_delete_with_stock ON public.warehouses;
CREATE TRIGGER trg_prevent_warehouse_delete_with_stock
BEFORE DELETE ON public.warehouses
FOR EACH ROW EXECUTE FUNCTION public.prevent_warehouse_delete_with_stock();
REVOKE ALL ON FUNCTION public.prevent_warehouse_delete_with_stock() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.transition_purchase_order_lifecycle(
  p_purchase_order_id uuid,
  p_status text,
  p_note text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private
AS $$
DECLARE
  v_user uuid;
  v_po public.purchase_orders%ROWTYPE;
  v_allowed boolean := false;
  v_item_count integer;
  v_remaining numeric;
BEGIN
  v_user := private.require_staff_permission('procurement','update');

  IF p_status NOT IN ('draft','pending','sent','ordered','partial','received','cancelled')
    THEN RAISE EXCEPTION 'Invalid purchase order status'; END IF;

  SELECT * INTO v_po
  FROM public.purchase_orders
  WHERE id=p_purchase_order_id
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;

  IF v_po.status = p_status THEN
    RETURN jsonb_build_object('success',true,'purchase_order_id',p_purchase_order_id,
                              'status',p_status,'unchanged',true);
  END IF;

  v_allowed := CASE v_po.status
    WHEN 'draft' THEN p_status IN ('pending','sent','cancelled')
    WHEN 'pending' THEN p_status IN ('sent','ordered','cancelled')
    WHEN 'sent' THEN p_status IN ('ordered','cancelled')
    WHEN 'ordered' THEN p_status IN ('partial','received','cancelled')
    WHEN 'partial' THEN p_status IN ('received','cancelled')
    WHEN 'received' THEN false
    WHEN 'cancelled' THEN false
    ELSE false
  END;

  IF NOT v_allowed THEN
    RAISE EXCEPTION 'Invalid purchase order transition from % to %',v_po.status,p_status;
  END IF;

  SELECT count(*) INTO v_item_count
  FROM public.purchase_order_items
  WHERE purchase_order_id=p_purchase_order_id;

  IF p_status IN ('pending','sent','ordered') AND v_item_count=0
    THEN RAISE EXCEPTION 'Purchase order must contain at least one line item'; END IF;
  IF p_status IN ('pending','sent','ordered') AND EXISTS (
    SELECT 1 FROM public.purchase_order_items
    WHERE purchase_order_id=p_purchase_order_id AND product_id IS NULL
  ) THEN
    RAISE EXCEPTION 'Every stock purchase order line must be linked to a product before ordering';
  END IF;
  IF p_status IN ('pending','sent','ordered') AND EXISTS (
    SELECT 1 FROM public.purchase_order_items
    WHERE purchase_order_id=p_purchase_order_id
      AND (quantity_ordered <> trunc(quantity_ordered) OR quantity_received <> trunc(quantity_received))
  ) THEN
    RAISE EXCEPTION 'Purchase order inventory quantities must be whole units';
  END IF;

  IF p_status='ordered' AND v_po.warehouse_id IS NULL
    THEN RAISE EXCEPTION 'Purchase order requires a receiving warehouse'; END IF;

  IF p_status='received' THEN
    SELECT coalesce(sum(greatest(quantity_ordered-quantity_received,0)),0)
      INTO v_remaining
    FROM public.purchase_order_items
    WHERE purchase_order_id=p_purchase_order_id;
    IF v_remaining > 0 THEN RAISE EXCEPTION 'Purchase order still has unreceived quantities'; END IF;
  END IF;

  UPDATE public.purchase_orders
  SET status=p_status,
      actual_delivery_date=CASE WHEN p_status='received' THEN coalesce(actual_delivery_date,current_date)
                                ELSE actual_delivery_date END,
      updated_at=now()
  WHERE id=p_purchase_order_id;

  INSERT INTO public.procurement_events(
    purchase_order_id,event_type,from_status,to_status,note,created_by
  )
  VALUES(
    p_purchase_order_id,p_status,v_po.status,p_status,
    NULLIF(trim(p_note),''),v_user
  );

  RETURN jsonb_build_object('success',true,'purchase_order_id',p_purchase_order_id,
                            'status',p_status,'updated_by',v_user);
END;
$$;

CREATE OR REPLACE FUNCTION public.add_purchase_order_item(
  p_purchase_order_id uuid,
  p_product_id uuid,
  p_description text,
  p_quantity numeric,
  p_unit_cost numeric
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private
AS $$
DECLARE v_user uuid; v_id uuid; v_total numeric; v_status text;
BEGIN
  v_user := private.require_staff_permission('procurement','insert');

  IF p_product_id IS NULL THEN
    RAISE EXCEPTION 'Select a catalogue product for every stock purchase order line';
  END IF;
  IF p_quantity <= 0 OR p_quantity <> trunc(p_quantity) OR p_unit_cost < 0 THEN
    RAISE EXCEPTION 'Quantity must be a positive whole number and unit cost cannot be negative';
  END IF;
  IF NULLIF(trim(p_description),'') IS NULL THEN
    RAISE EXCEPTION 'Item description is required';
  END IF;

  SELECT status INTO v_status
  FROM public.purchase_orders
  WHERE id=p_purchase_order_id
  FOR UPDATE;
  IF NOT FOUND OR v_status NOT IN ('draft','pending') THEN
    RAISE EXCEPTION 'Purchase order is not editable';
  END IF;

  PERFORM 1 FROM public.products WHERE id=p_product_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found or inactive'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Purchase order receiving is not variant-aware. Use the variant stock adjustment until variant receiving is supported.';
  END IF;

  INSERT INTO public.purchase_order_items(
    purchase_order_id,product_id,description,quantity_ordered,unit_cost,total_price
  )
  VALUES(
    p_purchase_order_id,p_product_id,trim(p_description),p_quantity,p_unit_cost,
    round(p_quantity*p_unit_cost,2)
  )
  RETURNING id INTO v_id;

  SELECT coalesce(sum(quantity_ordered*unit_cost),0)
    INTO v_total
  FROM public.purchase_order_items
  WHERE purchase_order_id=p_purchase_order_id;

  UPDATE public.purchase_orders
  SET total_amount=round(v_total,2),updated_at=now()
  WHERE id=p_purchase_order_id;

  INSERT INTO public.procurement_events(
    purchase_order_id,event_type,note,created_by
  )
  VALUES(
    p_purchase_order_id,'item_added',
    format('Added item %s, qty %s at %s',trim(p_description),p_quantity,p_unit_cost),
    v_user
  );

  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.transfer_stock(
  p_from_warehouse_id uuid, p_to_warehouse_id uuid, p_product_id uuid, p_quantity integer, p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE v_user uuid; v_from integer; v_to integer; v_id uuid := gen_random_uuid(); v_no text;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_from_warehouse_id = p_to_warehouse_id THEN RAISE EXCEPTION 'Source and destination must differ'; END IF;
  IF p_quantity <= 0 THEN RAISE EXCEPTION 'Quantity must be positive'; END IF;
  PERFORM 1 FROM public.products WHERE id=p_product_id AND is_active=true FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product is inactive or missing'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p_product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Warehouse transfers are not variant-aware. Adjust stock on the specific variant.';
  END IF;
  PERFORM 1 FROM public.warehouses WHERE id=p_from_warehouse_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Source warehouse is inactive or missing'; END IF;
  PERFORM 1 FROM public.warehouses WHERE id=p_to_warehouse_id AND is_active=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Destination warehouse is inactive or missing'; END IF;
  SELECT quantity INTO v_from FROM public.warehouse_stock WHERE warehouse_id=p_from_warehouse_id AND product_id=p_product_id FOR UPDATE;
  v_from := COALESCE(v_from,0); IF v_from < p_quantity THEN RAISE EXCEPTION 'Insufficient stock at source warehouse'; END IF;
  SELECT quantity INTO v_to FROM public.warehouse_stock WHERE warehouse_id=p_to_warehouse_id AND product_id=p_product_id FOR UPDATE;
  v_to := COALESCE(v_to,0);
  UPDATE public.warehouse_stock SET quantity=v_from-p_quantity,updated_at=now() WHERE warehouse_id=p_from_warehouse_id AND product_id=p_product_id;
  INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity) VALUES(p_to_warehouse_id,p_product_id,v_to+p_quantity)
    ON CONFLICT (warehouse_id,product_id) DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();
  v_no := 'TR-' || to_char(now(),'YYYYMMDDHH24MISS') || '-' || substr(replace(v_id::text,'-',''),1,6);
  INSERT INTO public.stock_transfers(id,transfer_number,from_warehouse_id,to_warehouse_id,product_id,quantity,status,notes,created_by)
  VALUES(v_id,v_no,p_from_warehouse_id,p_to_warehouse_id,p_product_id,p_quantity,'completed',p_notes,v_user);
  INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,reference_type,reference_id,notes,created_by)
  VALUES(p_product_id,p_from_warehouse_id,'out',p_quantity,v_from,v_from-p_quantity,'transfer',v_id::text,p_notes,v_user),
        (p_product_id,p_to_warehouse_id,'in',p_quantity,v_to,v_to+p_quantity,'transfer',v_id::text,p_notes,v_user);
  RETURN jsonb_build_object('id',v_id,'transfer_number',v_no,'from_quantity',v_from-p_quantity,'to_quantity',v_to+p_quantity);
END;
$$;

CREATE OR REPLACE FUNCTION public.receive_purchase_order_item(p_item_id uuid, p_quantity numeric)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE
  v_user uuid; v_item public.purchase_order_items%ROWTYPE; v_po public.purchase_orders%ROWTYPE;
  v_delta numeric; v_product_stock integer; v_wh integer; v_prev integer; v_new integer; v_purchase_order_id uuid;
BEGIN
  v_user := private.require_staff_permission('inventory','update');
  IF p_quantity <= 0 OR p_quantity <> trunc(p_quantity) THEN
    RAISE EXCEPTION 'Receipt quantity must be a positive whole number';
  END IF;
  SELECT purchase_order_id INTO v_purchase_order_id
  FROM public.purchase_order_items WHERE id=p_item_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order item not found'; END IF;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id=v_purchase_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
  IF v_po.status NOT IN ('ordered','partial') THEN
    RAISE EXCEPTION 'Purchase order is not open for receiving';
  END IF;

  SELECT * INTO v_item FROM public.purchase_order_items WHERE id=p_item_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order item not found'; END IF;
  v_delta := p_quantity;
  IF v_item.quantity_received + v_delta > v_item.quantity_ordered THEN RAISE EXCEPTION 'Cannot receive more than ordered'; END IF;
  IF v_item.product_id IS NULL THEN RAISE EXCEPTION 'Receipt requires a linked product'; END IF;
  SELECT stock_quantity INTO v_product_stock FROM public.products WHERE id=v_item.product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=v_item.product_id AND pv.is_active=true) THEN
    RAISE EXCEPTION 'Purchase order receiving is not variant-aware. Do not receive this line against parent-product stock.';
  END IF;
  v_new := v_product_stock + v_delta::integer;
  UPDATE public.products SET stock_quantity=v_new,in_stock=true,updated_at=now() WHERE id=v_item.product_id;
  UPDATE public.purchase_order_items SET quantity_received=quantity_received+v_delta WHERE id=p_item_id;
  IF v_po.warehouse_id IS NOT NULL THEN
    SELECT quantity INTO v_prev FROM public.warehouse_stock WHERE warehouse_id=v_po.warehouse_id AND product_id=v_item.product_id FOR UPDATE;
    v_prev := COALESCE(v_prev,0); v_wh := v_prev + v_delta::integer;
    INSERT INTO public.warehouse_stock(warehouse_id,product_id,quantity) VALUES(v_po.warehouse_id,v_item.product_id,v_wh)
      ON CONFLICT (warehouse_id,product_id) DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=now();
  END IF;
  INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,previous_stock,new_stock,reference_type,reference_id,notes,created_by)
  VALUES(v_item.product_id,v_po.warehouse_id,'in',v_delta::integer,v_product_stock,v_new,'purchase_receipt',v_po.id::text,'Goods received',v_user);
  UPDATE public.purchase_orders SET status=CASE WHEN NOT EXISTS(SELECT 1 FROM public.purchase_order_items WHERE purchase_order_id=v_po.id AND quantity_received < quantity_ordered) THEN 'received' ELSE 'partial' END,
    actual_delivery_date=CASE WHEN NOT EXISTS(SELECT 1 FROM public.purchase_order_items WHERE purchase_order_id=v_po.id AND quantity_received < quantity_ordered) THEN current_date ELSE actual_delivery_date END,updated_at=now() WHERE id=v_po.id;
  RETURN jsonb_build_object('purchase_order_id',v_po.id,'item_id',p_item_id,'received',v_item.quantity_received+v_delta,'stock',v_new);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_order_payment_transaction(
  p_order_id uuid,
  p_amount numeric,
  p_method text,
  p_reference text DEFAULT NULL,
  p_provider text DEFAULT NULL,
  p_provider_transaction_id text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public,private
AS $$
DECLARE
  v_user uuid; v_order public.orders%ROWTYPE; v_paid numeric(12,2);
  v_item record; v_tx public.payment_transactions%ROWTYPE; v_status text;
  v_remaining numeric(12,2); v_reserved numeric(12,2); v_stock numeric(12,2);
BEGIN
  v_user := private.require_staff_permission('finance','update');
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Payment amount must be positive'; END IF;
  IF p_method NOT IN ('mpesa','card','bank_transfer','cash','cheque','other') THEN RAISE EXCEPTION 'Invalid payment method'; END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT * INTO v_tx FROM public.payment_transactions WHERE idempotency_key=trim(p_idempotency_key);
    IF FOUND THEN RETURN jsonb_build_object('success',true,'payment_id',v_tx.id,'status',v_tx.status,'idempotent_replay',true); END IF;
  END IF;
  IF p_provider IS NOT NULL AND p_provider_transaction_id IS NOT NULL THEN
    SELECT * INTO v_tx FROM public.payment_transactions WHERE provider=p_provider AND provider_transaction_id=p_provider_transaction_id;
    IF FOUND THEN RETURN jsonb_build_object('success',true,'payment_id',v_tx.id,'status',v_tx.status,'idempotent_replay',true); END IF;
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
  IF v_order.status='cancelled' THEN RAISE EXCEPTION 'Cancelled order cannot receive payment'; END IF;

  SELECT COALESCE(SUM(amount),0) INTO v_paid
    FROM public.payment_transactions WHERE order_id=p_order_id AND status='successful';
  v_remaining := GREATEST(v_order.total_amount-v_paid,0);
  IF p_amount > v_remaining THEN RAISE EXCEPTION 'Payment exceeds outstanding order balance'; END IF;

  IF p_amount = v_remaining THEN
    FOR v_item IN
      SELECT r.product_id,r.variant_id,SUM(r.quantity)::numeric AS required_qty
        FROM public.inventory_reservations r
       WHERE r.order_id=p_order_id AND r.status='reserved'
       GROUP BY r.product_id,r.variant_id
    LOOP
      SELECT COALESCE(SUM(r.quantity),0) INTO v_reserved
        FROM public.inventory_reservations r
       WHERE r.order_id=p_order_id
         AND r.product_id=v_item.product_id
         AND r.variant_id IS NOT DISTINCT FROM v_item.variant_id
         AND r.status='reserved'
         AND (r.expires_at IS NULL OR r.expires_at > now());
      IF v_reserved < v_item.required_qty THEN RAISE EXCEPTION 'Order stock reservation is no longer available'; END IF;

      IF v_item.variant_id IS NOT NULL THEN
        SELECT stock_quantity INTO v_stock FROM public.product_variants WHERE id=v_item.variant_id FOR UPDATE;
      ELSE
        SELECT stock_quantity INTO v_stock FROM public.products WHERE id=v_item.product_id FOR UPDATE;
      END IF;
      IF COALESCE(v_stock,0) < v_item.required_qty THEN RAISE EXCEPTION 'Insufficient stock to complete payment'; END IF;
    END LOOP;
  END IF;

  INSERT INTO public.payment_transactions(
    order_id,amount,method,provider,provider_transaction_id,
    provider_reference,status,idempotency_key,notes,paid_at,created_by
  ) VALUES(
    p_order_id,p_amount,p_method,p_provider,p_provider_transaction_id,
    p_reference,'successful',nullif(trim(coalesce(p_idempotency_key,'')),''),p_notes,now(),v_user
  ) RETURNING * INTO v_tx;

  v_paid := v_paid + p_amount;
  v_status := CASE WHEN v_paid >= v_order.total_amount THEN 'paid' WHEN v_paid > 0 THEN 'partial' ELSE 'pending' END;

  UPDATE public.orders
     SET payment_status=v_status,
         status=CASE WHEN v_status='paid' AND status='pending' THEN 'confirmed' ELSE status END,
         updated_at=now()
   WHERE id=p_order_id;

  IF v_status='paid' THEN
    FOR v_item IN
      SELECT r.product_id,r.variant_id,SUM(r.quantity)::integer AS qty
        FROM public.inventory_reservations r
       WHERE r.order_id=p_order_id AND r.status='reserved'
       GROUP BY r.product_id,r.variant_id
    LOOP
      IF v_item.variant_id IS NOT NULL THEN
        PERFORM 1 FROM public.products WHERE id=v_item.product_id FOR UPDATE;
        UPDATE public.product_variants
           SET stock_quantity=stock_quantity-v_item.qty,
               updated_at=now()
         WHERE id=v_item.variant_id AND stock_quantity >= v_item.qty;
        IF NOT FOUND THEN RAISE EXCEPTION 'Insufficient variant stock to complete payment'; END IF;
        UPDATE public.products p
           SET in_stock=EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p.id AND pv.is_active=true AND pv.stock_quantity>0),
               updated_at=now()
         WHERE p.id=v_item.product_id;
      ELSE
        UPDATE public.products
           SET stock_quantity=stock_quantity-v_item.qty,
               in_stock=(stock_quantity-v_item.qty > 0),
               updated_at=now()
         WHERE id=v_item.product_id AND stock_quantity >= v_item.qty;
        IF NOT FOUND THEN RAISE EXCEPTION 'Insufficient stock to complete payment'; END IF;
      END IF;

      INSERT INTO public.inventory_movements(
        product_id,variant_id,movement_type,quantity,reference_type,reference_id,notes,created_by
      ) VALUES(
        v_item.product_id,v_item.variant_id,'out',v_item.qty,'order',p_order_id::text,
        CASE WHEN v_item.variant_id IS NOT NULL THEN 'Stock consumed by paid ecommerce order variant' ELSE 'Stock consumed by paid ecommerce order' END,
        v_user
      );
    END LOOP;

    UPDATE public.inventory_reservations
       SET status='converted',updated_at=now()
     WHERE order_id=p_order_id AND status='reserved';
  END IF;

  RETURN jsonb_build_object('success',true,'payment_id',v_tx.id,'order_id',p_order_id,'amount_paid',v_paid,'payment_status',v_status);
END;
$$;


-- Low-stock alerts were readable/resolvable in the admin UI but no database
-- lifecycle created them. Maintain one active alert per product or variant and
-- resolve it automatically when stock recovers or the item is deactivated.
WITH ranked_product_alerts AS (
  SELECT id,row_number() OVER (PARTITION BY product_id ORDER BY created_at DESC,id DESC) AS rn
  FROM public.inventory_alerts
  WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
)
UPDATE public.inventory_alerts
SET is_resolved=true,resolved_at=now()
WHERE id IN (SELECT id FROM ranked_product_alerts WHERE rn>1);

WITH ranked_variant_alerts AS (
  SELECT id,row_number() OVER (PARTITION BY variant_id ORDER BY created_at DESC,id DESC) AS rn
  FROM public.inventory_alerts
  WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
)
UPDATE public.inventory_alerts
SET is_resolved=true,resolved_at=now()
WHERE id IN (SELECT id FROM ranked_variant_alerts WHERE rn>1);

CREATE UNIQUE INDEX IF NOT EXISTS inventory_alerts_active_product_low_stock_uidx
ON public.inventory_alerts(product_id)
WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false;

CREATE UNIQUE INDEX IF NOT EXISTS inventory_alerts_active_variant_low_stock_uidx
ON public.inventory_alerts(variant_id)
WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false;

CREATE OR REPLACE FUNCTION public.sync_product_low_stock_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_active
     AND NOT EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=NEW.id AND pv.is_active=true)
     AND NEW.stock_quantity <= NEW.low_stock_threshold THEN
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    VALUES(NEW.id,NULL,'low_stock',NEW.low_stock_threshold,NEW.stock_quantity,false)
    ON CONFLICT (product_id)
      WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  ELSE
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE product_id=NEW.id AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false;
  END IF;

  IF NOT NEW.is_active THEN
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE product_id=NEW.id AND variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false;
  ELSE
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    SELECT pv.product_id,pv.id,'low_stock',pv.low_stock_threshold,pv.stock_quantity,false
    FROM public.product_variants pv
    WHERE pv.product_id=NEW.id AND pv.is_active=true
      AND pv.stock_quantity<=pv.low_stock_threshold
    ON CONFLICT (variant_id)
      WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_variant_low_stock_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_product_active boolean;
BEGIN
  SELECT is_active INTO v_product_active
  FROM public.products WHERE id=NEW.product_id;

  IF NEW.is_active AND coalesce(v_product_active,false)
     AND NEW.stock_quantity <= NEW.low_stock_threshold THEN
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    VALUES(NEW.product_id,NEW.id,'low_stock',NEW.low_stock_threshold,NEW.stock_quantity,false)
    ON CONFLICT (variant_id)
      WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  ELSE
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE variant_id=NEW.id AND alert_type='low_stock' AND is_resolved=false;
  END IF;

  IF EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=NEW.product_id AND pv.is_active=true) THEN
    UPDATE public.inventory_alerts
    SET is_resolved=true,resolved_at=now()
    WHERE product_id=NEW.product_id AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false;
  ELSIF coalesce(v_product_active,false) THEN
    INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
    SELECT p.id,NULL,'low_stock',p.low_stock_threshold,p.stock_quantity,false
    FROM public.products p
    WHERE p.id=NEW.product_id AND p.stock_quantity<=p.low_stock_threshold
    ON CONFLICT (product_id)
      WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
    DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_product_low_stock_alert ON public.products;
CREATE TRIGGER trg_sync_product_low_stock_alert
AFTER INSERT OR UPDATE OF stock_quantity,low_stock_threshold,is_active
ON public.products FOR EACH ROW EXECUTE FUNCTION public.sync_product_low_stock_alert();

DROP TRIGGER IF EXISTS trg_sync_variant_low_stock_alert ON public.product_variants;
CREATE TRIGGER trg_sync_variant_low_stock_alert
AFTER INSERT OR UPDATE OF stock_quantity,low_stock_threshold,is_active
ON public.product_variants FOR EACH ROW EXECUTE FUNCTION public.sync_variant_low_stock_alert();

REVOKE ALL ON FUNCTION public.sync_product_low_stock_alert() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.sync_variant_low_stock_alert() FROM PUBLIC,anon,authenticated;

-- Backfill current low-stock state once so the admin queue reflects existing
-- inventory as well as future stock movements.
INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
SELECT p.id,NULL,'low_stock',p.low_stock_threshold,p.stock_quantity,false
FROM public.products p
WHERE p.is_active=true
  AND p.stock_quantity<=p.low_stock_threshold
  AND NOT EXISTS (SELECT 1 FROM public.product_variants pv WHERE pv.product_id=p.id AND pv.is_active=true)
ON CONFLICT (product_id)
  WHERE product_id IS NOT NULL AND variant_id IS NULL AND alert_type='low_stock' AND is_resolved=false
DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;

INSERT INTO public.inventory_alerts(product_id,variant_id,alert_type,threshold,current_stock,is_resolved)
SELECT pv.product_id,pv.id,'low_stock',pv.low_stock_threshold,pv.stock_quantity,false
FROM public.product_variants pv
JOIN public.products p ON p.id=pv.product_id AND p.is_active=true
WHERE pv.is_active=true AND pv.stock_quantity<=pv.low_stock_threshold
ON CONFLICT (variant_id)
  WHERE variant_id IS NOT NULL AND alert_type='low_stock' AND is_resolved=false
DO UPDATE SET threshold=EXCLUDED.threshold,current_stock=EXCLUDED.current_stock;

-- =====================================================================================================
-- [3/32] 20261106140000_cart_checkout_variant_integrity
-- =====================================================================================================
-- Phase 3: cart and checkout integrity.
-- Phase 2 made variant-managed products use variant stock as their sellable stock.
-- Enforce that invariant at the order-line boundary too: a product with active
-- variants cannot be sold as an unqualified parent-product line, and a supplied
-- variant must belong to that product and still be active.

CREATE OR REPLACE FUNCTION public.enforce_order_item_variant_integrity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_has_active_variants boolean;
  v_variant_product_id uuid;
  v_variant_active boolean;
BEGIN
  IF NEW.product_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.product_variants pv
     WHERE pv.product_id = NEW.product_id AND pv.is_active = true
  ) INTO v_has_active_variants;

  IF NEW.variant_id IS NULL THEN
    IF v_has_active_variants THEN
      RAISE EXCEPTION 'Select an available product option before ordering this item'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  SELECT pv.product_id, pv.is_active
    INTO v_variant_product_id, v_variant_active
    FROM public.product_variants pv
   WHERE pv.id = NEW.variant_id;

  IF v_variant_product_id IS NULL
     OR v_variant_product_id <> NEW.product_id
     OR v_variant_active IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'The selected product option is unavailable'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.enforce_order_item_variant_integrity() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS order_items_variant_integrity ON public.order_items;
CREATE TRIGGER order_items_variant_integrity
  BEFORE INSERT OR UPDATE OF product_id, variant_id
  ON public.order_items
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_order_item_variant_integrity();

COMMENT ON FUNCTION public.enforce_order_item_variant_integrity() IS
  'Prevents an order line from bypassing variant-level stock by omitting its active product option; also validates product/variant ownership and active status.';

-- =====================================================================================================
-- [4/32] 20261107100000_order_fulfillment_finance_integrity
-- =====================================================================================================
-- Phase 4 — order cancellation idempotency, delivery-state integrity and refund ledger correctness.
-- Preserves existing RPC signatures and the established order/finance workflows.

CREATE OR REPLACE FUNCTION public.update_order_status_transaction(
  p_order_id uuid,
  p_status text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_user uuid;
  v_order public.orders%ROWTYPE;
  v_delivery record;
  v_allowed boolean := false;
BEGIN
  v_user := private.require_staff_permission('orders','update');
  IF p_status NOT IN ('pending','confirmed','processing','completed','cancelled') THEN
    RAISE EXCEPTION 'Invalid order status';
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;

  -- Terminal-state replays must be harmless. In particular, a repeated cancel
  -- must never decrement coupon usage a second time.
  IF v_order.status=p_status THEN
    RETURN jsonb_build_object('success',true,'order_id',p_order_id,'old_status',v_order.status,'status',v_order.status,'idempotent_replay',true,'updated_by',v_user);
  END IF;
  IF v_order.status IN ('completed','cancelled') THEN
    RAISE EXCEPTION 'Terminal orders cannot be reopened or changed';
  END IF;

  v_allowed := CASE v_order.status
    WHEN 'pending' THEN p_status IN ('confirmed','processing','cancelled')
    WHEN 'confirmed' THEN p_status IN ('processing','completed','cancelled')
    WHEN 'processing' THEN p_status IN ('completed','cancelled')
    ELSE false
  END;
  IF NOT v_allowed THEN
    RAISE EXCEPTION 'Invalid order status transition: % to %',v_order.status,p_status;
  END IF;

  IF p_status='cancelled' THEN
    IF v_order.payment_status IN ('paid','partial') THEN
      RAISE EXCEPTION 'Paid or partially paid orders require payment/refund handling before cancellation';
    END IF;
    -- Once a delivery has left the warehouse, cancellation is no longer a
    -- safe order-state-only operation. Staff must resolve the delivery first.
    IF EXISTS (SELECT 1 FROM public.deliveries d WHERE d.order_id=p_order_id AND d.status IN ('dispatched','in_transit','delivered')) THEN
      RAISE EXCEPTION 'An order with a dispatched or completed delivery cannot be cancelled';
    END IF;

    FOR v_delivery IN
      SELECT id,status FROM public.deliveries
      WHERE order_id=p_order_id AND status NOT IN ('cancelled','delivered')
      FOR UPDATE
    LOOP
      UPDATE public.deliveries SET status='cancelled',updated_at=now() WHERE id=v_delivery.id;
      INSERT INTO public.delivery_events(delivery_id,order_id,event_type,from_status,to_status,note,created_by)
      VALUES(v_delivery.id,p_order_id,'updated',v_delivery.status,'cancelled','Order cancelled',v_user);
    END LOOP;

    UPDATE public.inventory_reservations
       SET status='released',released_at=now(),updated_at=now()
     WHERE order_id=p_order_id AND status='reserved';

    IF v_order.coupon_id IS NOT NULL AND v_order.payment_status IN ('pending','failed') THEN
      UPDATE public.coupons SET current_uses=GREATEST(current_uses-1,0)
      WHERE id=v_order.coupon_id;
    END IF;
  END IF;

  UPDATE public.orders SET status=p_status,updated_at=now() WHERE id=p_order_id;
  RETURN jsonb_build_object('success',true,'order_id',p_order_id,'old_status',v_order.status,'status',p_status,'updated_by',v_user);
END;
$function$;

REVOKE ALL ON FUNCTION public.update_order_status_transaction(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_order_status_transaction(uuid,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_order_refund_request(
  p_order_id uuid,
  p_amount numeric,
  p_reason text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_user uuid;
  v_order public.orders%ROWTYPE;
  v_existing public.payment_refunds%ROWTYPE;
  v_payment public.payment_transactions%ROWTYPE;
  v_paid numeric(12,2);
  v_refunded numeric(12,2);
  v_remaining numeric(12,2);
  v_payment_refunded numeric(12,2);
  v_payment_remaining numeric(12,2);
  v_key text := NULLIF(trim(coalesce(p_idempotency_key,'')),'');
BEGIN
  v_user := private.require_staff_permission('finance','update');
  IF p_amount IS NULL OR p_amount<=0 OR p_amount<>round(p_amount,2) THEN
    RAISE EXCEPTION 'Refund amount must be positive and use at most two decimal places';
  END IF;
  IF v_key IS NOT NULL AND length(v_key)>200 THEN RAISE EXCEPTION 'Refund idempotency key is too long'; END IF;
  IF p_reason IS NOT NULL AND length(p_reason)>1000 THEN RAISE EXCEPTION 'Refund reason is too long'; END IF;

  SELECT * INTO v_order FROM public.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;

  IF v_key IS NOT NULL THEN
    SELECT * INTO v_existing FROM public.payment_refunds WHERE idempotency_key=v_key;
    IF FOUND THEN
      IF v_existing.order_id IS DISTINCT FROM p_order_id OR v_existing.amount IS DISTINCT FROM p_amount THEN
        RAISE EXCEPTION 'Refund idempotency key was already used for a different order or amount';
      END IF;
      RETURN jsonb_build_object('success',true,'refund_id',v_existing.id,'status',v_existing.status,'idempotent_replay',true);
    END IF;
  END IF;

  SELECT COALESCE(SUM(amount),0) INTO v_paid FROM public.payment_transactions
  WHERE order_id=p_order_id AND status='successful';
  SELECT COALESCE(SUM(amount),0) INTO v_refunded FROM public.payment_refunds
  WHERE order_id=p_order_id AND status IN ('pending','processing','successful');
  v_remaining := GREATEST(v_paid-v_refunded,0);
  IF p_amount>v_remaining THEN RAISE EXCEPTION 'Refund exceeds refundable amount'; END IF;

  -- A refund row references exactly one payment transaction. Do not attach a
  -- larger aggregate refund to an arbitrary latest payment: allocate only when
  -- one payment transaction has enough unrefunded balance. Split multi-payment
  -- refunds into separate requests, preserving the existing schema contract.
  FOR v_payment IN
    SELECT pt.* FROM public.payment_transactions pt
    WHERE pt.order_id=p_order_id AND pt.status='successful'
    ORDER BY pt.created_at DESC,pt.id DESC
    FOR UPDATE
  LOOP
    SELECT COALESCE(SUM(pr.amount),0) INTO v_payment_refunded
    FROM public.payment_refunds pr
    WHERE pr.payment_transaction_id=v_payment.id AND pr.status IN ('pending','processing','successful');
    v_payment_remaining := GREATEST(v_payment.amount-v_payment_refunded,0);
    IF v_payment_remaining>=p_amount THEN
      INSERT INTO public.payment_refunds(payment_transaction_id,order_id,amount,status,idempotency_key,reason,created_by)
      VALUES(v_payment.id,p_order_id,p_amount,'pending',v_key,left(p_reason,1000),v_user)
      RETURNING * INTO v_existing;
      RETURN jsonb_build_object('success',true,'refund_id',v_existing.id,'order_id',p_order_id,'payment_transaction_id',v_payment.id,'amount',p_amount,'status','pending');
    END IF;
  END LOOP;

  RAISE EXCEPTION 'Refund exceeds the remaining balance of any single payment. Split the refund across payment transactions.';
END;
$function$;

CREATE OR REPLACE FUNCTION public.complete_order_refund(
  p_refund_id uuid,
  p_success boolean,
  p_provider_refund_id text DEFAULT NULL,
  p_provider text DEFAULT NULL,
  p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_user uuid;
  v_refund public.payment_refunds%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_paid numeric(12,2);
  v_refunded numeric(12,2);
  v_new_payment_status text;
  v_provider text := NULLIF(lower(trim(coalesce(p_provider,''))),'');
  v_provider_refund_id text := NULLIF(trim(coalesce(p_provider_refund_id,'')),'');
BEGIN
  v_user := private.require_staff_permission('finance','update');
  IF p_success IS NULL THEN RAISE EXCEPTION 'Refund outcome is required'; END IF;
  IF p_success AND (v_provider IS NULL OR v_provider_refund_id IS NULL) THEN
    RAISE EXCEPTION 'Successful refund completion requires provider and provider refund id';
  END IF;
  IF v_provider IS NOT NULL AND length(v_provider)>80 THEN RAISE EXCEPTION 'Refund provider is invalid'; END IF;
  IF v_provider_refund_id IS NOT NULL AND length(v_provider_refund_id)>200 THEN RAISE EXCEPTION 'Provider refund id is invalid'; END IF;
  IF p_notes IS NOT NULL AND length(p_notes)>1000 THEN RAISE EXCEPTION 'Refund notes are too long'; END IF;

  SELECT * INTO v_refund FROM public.payment_refunds WHERE id=p_refund_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Refund request not found'; END IF;
  IF v_refund.status IN ('successful','failed','reversed') THEN
    IF v_refund.status='successful' AND (v_provider_refund_id IS DISTINCT FROM v_refund.provider_refund_id OR v_provider IS DISTINCT FROM v_refund.provider) THEN
      RAISE EXCEPTION 'Completed refund cannot be replayed with different provider identity';
    END IF;
    RETURN jsonb_build_object('success',true,'refund_id',v_refund.id,'status',v_refund.status,'idempotent_replay',true);
  END IF;

  IF v_refund.order_id IS NOT NULL THEN
    SELECT * INTO v_order FROM public.orders WHERE id=v_refund.order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Refund order no longer exists'; END IF;
  END IF;

  UPDATE public.payment_refunds
  SET status=CASE WHEN p_success THEN 'successful' ELSE 'failed' END,
      provider=v_provider,provider_refund_id=v_provider_refund_id,
      processed_at=CASE WHEN p_success THEN now() ELSE NULL END,
      reason=CASE WHEN p_notes IS NULL THEN reason ELSE left(concat_ws(' | ',NULLIF(reason,''),p_notes),1000) END,
      updated_at=now()
  WHERE id=p_refund_id;

  IF p_success AND v_refund.order_id IS NOT NULL THEN
    SELECT COALESCE(SUM(amount),0) INTO v_paid FROM public.payment_transactions
    WHERE order_id=v_refund.order_id AND status='successful';
    SELECT COALESCE(SUM(amount),0) INTO v_refunded FROM public.payment_refunds
    WHERE order_id=v_refund.order_id AND status='successful';
    IF v_refunded>v_paid THEN RAISE EXCEPTION 'Refunds exceed successful payments'; END IF;
    v_new_payment_status := CASE
      WHEN v_refunded>0 AND v_refunded>=v_paid THEN 'refunded'
      WHEN v_refunded>0 THEN 'partial'
      WHEN v_paid>=v_order.total_amount AND v_paid>0 THEN 'paid'
      WHEN v_paid>0 THEN 'partial'
      ELSE 'pending'
    END;
    UPDATE public.orders SET payment_status=v_new_payment_status,updated_at=now()
    WHERE id=v_refund.order_id;
  END IF;

  RETURN jsonb_build_object('success',true,'refund_id',p_refund_id,'status',CASE WHEN p_success THEN 'successful' ELSE 'failed' END,'updated_by',v_user);
END;
$function$;

REVOKE ALL ON FUNCTION public.create_order_refund_request(uuid,numeric,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_order_refund_request(uuid,numeric,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.complete_order_refund(uuid,boolean,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.complete_order_refund(uuid,boolean,text,text,text) TO authenticated;

COMMENT ON FUNCTION public.update_order_status_transaction(uuid,text) IS 'Permission-aware order transition; cancellation is replay-safe, releases stock and coupon usage once, and cancels only pre-dispatch deliveries.';
COMMENT ON FUNCTION public.create_order_refund_request(uuid,numeric,text,text) IS 'Creates a replay-safe refund request tied to a single payment transaction with per-transaction refundable balance enforcement.';
COMMENT ON FUNCTION public.complete_order_refund(uuid,boolean,text,text,text) IS 'Completes a finance-authorized refund once and derives payment status from paid and refunded ledger totals.';

-- =====================================================================================================
-- [5/32] 20261107110000_payment_initiation_atomic_reservation
-- =====================================================================================================
-- Serialize payment-attempt creation for one order/invoice. Edge Functions previously
-- performed a read for pending attempts and then inserted a transaction + attempt in
-- separate requests; two distinct idempotency keys could pass the read concurrently.
-- This RPC locks the payable target and creates both ledger rows in one transaction.

CREATE OR REPLACE FUNCTION public.create_payment_attempt_atomic_360(
  p_target_type text,
  p_target_id uuid,
  p_gateway_key text,
  p_payment_method text,
  p_provider text,
  p_amount numeric,
  p_currency text,
  p_customer_phone text,
  p_idempotency_key text,
  p_public_token_hash text,
  p_return_url text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
  v_invoice public.invoices%ROWTYPE;
  v_existing public.payment_attempts%ROWTYPE;
  v_tx public.payment_transactions%ROWTYPE;
  v_balance numeric(12,2);
  v_paid numeric(12,2);
  v_tx_id uuid;
  v_attempt_id uuid;
BEGIN
  IF coalesce(auth.role(),'') <> 'service_role' THEN
    RAISE EXCEPTION 'Payment attempt reservation is service-role only';
  END IF;
  IF p_target_type NOT IN ('order','invoice') OR p_target_id IS NULL THEN
    RAISE EXCEPTION 'A valid payment target is required';
  END IF;
  IF nullif(trim(coalesce(p_gateway_key,'')),'') IS NULL
     OR p_payment_method NOT IN ('mpesa','card','bank_transfer')
     OR nullif(trim(coalesce(p_idempotency_key,'')),'') IS NULL
     OR length(p_idempotency_key)>200
     OR nullif(trim(coalesce(p_public_token_hash,'')),'') IS NULL
     OR length(p_public_token_hash)<>64 THEN
    RAISE EXCEPTION 'Payment attempt identity is invalid';
  END IF;
  IF p_amount IS NULL OR p_amount<=0 OR p_amount<>round(p_amount,2)
     OR upper(coalesce(p_currency,'KES'))<>'KES' THEN
    RAISE EXCEPTION 'Payment amount or currency is invalid';
  END IF;

  -- Lock the target first. All payment starts for the same target serialize here.
  IF p_target_type='order' THEN
    SELECT * INTO v_order FROM public.orders WHERE id=p_target_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
    IF v_order.status='cancelled' OR v_order.payment_status='refunded' THEN
      RAISE EXCEPTION 'Cancelled or refunded order cannot be paid';
    END IF;
    SELECT coalesce(sum(amount),0) INTO v_paid
      FROM public.payment_transactions WHERE order_id=p_target_id AND status='successful';
    v_balance:=greatest(v_order.total_amount-v_paid,0);
  ELSE
    SELECT * INTO v_invoice FROM public.invoices WHERE id=p_target_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Invoice not found'; END IF;
    IF v_invoice.status IN ('cancelled','paid') THEN RAISE EXCEPTION 'Invoice is not payable'; END IF;
    v_balance:=greatest(v_invoice.total_amount-coalesce(v_invoice.amount_paid,0),0);
  END IF;
  IF p_amount>v_balance THEN RAISE EXCEPTION 'Payment amount exceeds outstanding balance'; END IF;

  -- An idempotency replay is not a new attempt. Return a conflict marker without
  -- rotating the one-time status token while another request may be returning it.
  SELECT * INTO v_existing FROM public.payment_attempts
   WHERE idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.target_type<>p_target_type OR v_existing.target_id<>p_target_id
       OR v_existing.gateway_key<>p_gateway_key OR v_existing.payment_method<>p_payment_method THEN
      RAISE EXCEPTION 'Idempotency key belongs to a different payment request';
    END IF;
    RETURN jsonb_build_object('success',true,'created',false,'reason','idempotency_replay',
      'attempt_id',v_existing.id,'payment_transaction_id',v_existing.payment_transaction_id,'status',v_existing.status);
  END IF;

  -- Do not create a second online charge while a prior request is still in its
  -- provider uncertainty window. Bank transfers are excluded because they do not
  -- dispatch an immediate charge and are reconciled manually.
  SELECT t.* INTO v_tx
    FROM public.payment_transactions t
   WHERE ((p_target_type='order' AND t.order_id=p_target_id)
       OR (p_target_type='invoice' AND t.invoice_id=p_target_id))
     AND t.status='pending'
     AND t.method<>'bank_transfer'
     AND coalesce(t.checkout_expires_at,t.created_at+interval '3 minutes')>now()
   ORDER BY t.created_at DESC LIMIT 1 FOR UPDATE;
  IF FOUND THEN
    RETURN jsonb_build_object('success',false,'created',false,'reason','payment_in_progress');
  END IF;

  INSERT INTO public.payment_transactions(
    order_id,invoice_id,amount,currency,method,provider,status,idempotency_key,
    metadata,customer_phone,initiated_at,created_at,updated_at
  ) VALUES (
    CASE WHEN p_target_type='order' THEN p_target_id ELSE NULL END,
    CASE WHEN p_target_type='invoice' THEN p_target_id ELSE NULL END,
    p_amount,'KES',p_payment_method,p_provider,'pending','attempt:'||p_idempotency_key,
    jsonb_build_object('gateway_key',p_gateway_key,'target_type',p_target_type,'initiation_outcome','not_dispatched'),
    nullif(trim(p_customer_phone),''),now(),now(),now()
  ) RETURNING id INTO v_tx_id;

  INSERT INTO public.payment_attempts(
    payment_transaction_id,target_type,target_id,gateway_key,payment_method,idempotency_key,
    public_token_hash,status,return_url,created_at,updated_at
  ) VALUES (
    v_tx_id,p_target_type,p_target_id,p_gateway_key,p_payment_method,p_idempotency_key,
    p_public_token_hash,'initiated',p_return_url,now(),now()
  ) RETURNING id INTO v_attempt_id;

  RETURN jsonb_build_object('success',true,'created',true,'attempt_id',v_attempt_id,
    'payment_transaction_id',v_tx_id,'status','initiated');
END;
$function$;

REVOKE ALL ON FUNCTION public.create_payment_attempt_atomic_360(text,uuid,text,text,text,numeric,text,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.create_payment_attempt_atomic_360(text,uuid,text,text,text,numeric,text,text,text,text,text) TO service_role;
COMMENT ON FUNCTION public.create_payment_attempt_atomic_360(text,uuid,text,text,text,numeric,text,text,text,text,text)
IS 'Atomically reserves a payment transaction and attempt under a locked order/invoice row to prevent concurrent duplicate provider charges.';

-- =====================================================================================================
-- [6/32] 20261107120000_finance_refund_reconciliation_hardening
-- =====================================================================================================
-- Phase 6 — finance reconciliation and refund concurrency hardening.
-- Preserve existing RPC contracts; serialize all order-scoped refund writes in order -> refund order.

CREATE OR REPLACE FUNCTION public.complete_order_refund(
  p_refund_id uuid,
  p_success boolean,
  p_provider_refund_id text DEFAULT NULL,
  p_provider text DEFAULT NULL,
  p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_user uuid;
  v_refund public.payment_refunds%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_order_id uuid;
  v_paid numeric(12,2);
  v_refunded numeric(12,2);
  v_payment_status text;
  v_provider text := NULLIF(lower(trim(coalesce(p_provider,''))),'');
  v_provider_refund_id text := NULLIF(trim(coalesce(p_provider_refund_id,'')),'');
BEGIN
  v_user := private.require_staff_permission('finance','update');
  IF p_success IS NULL THEN RAISE EXCEPTION 'Refund outcome is required'; END IF;
  IF p_success AND (v_provider IS NULL OR v_provider_refund_id IS NULL) THEN
    RAISE EXCEPTION 'Successful refund completion requires provider and provider refund id';
  END IF;
  IF v_provider IS NOT NULL AND length(v_provider)>80 THEN RAISE EXCEPTION 'Refund provider is invalid'; END IF;
  IF v_provider_refund_id IS NOT NULL AND length(v_provider_refund_id)>200 THEN RAISE EXCEPTION 'Provider refund id is invalid'; END IF;
  IF p_notes IS NOT NULL AND length(p_notes)>1000 THEN RAISE EXCEPTION 'Refund notes are too long'; END IF;

  -- Read the parent key without locking, then always lock parent before child.
  -- This matches create_order_refund_request and prevents order/refund deadlocks.
  SELECT order_id INTO v_order_id FROM public.payment_refunds WHERE id=p_refund_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Refund request not found'; END IF;
  IF v_order_id IS NOT NULL THEN
    SELECT * INTO v_order FROM public.orders WHERE id=v_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Refund order no longer exists'; END IF;
  END IF;

  SELECT * INTO v_refund FROM public.payment_refunds WHERE id=p_refund_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Refund request not found'; END IF;
  IF v_refund.order_id IS DISTINCT FROM v_order_id THEN
    RAISE EXCEPTION 'Refund parent changed during completion; retry the operation';
  END IF;
  IF v_refund.status IN ('successful','failed','reversed') THEN
    IF v_refund.status='successful' AND
       (v_provider_refund_id IS DISTINCT FROM v_refund.provider_refund_id OR v_provider IS DISTINCT FROM v_refund.provider) THEN
      RAISE EXCEPTION 'Completed refund cannot be replayed with different provider identity';
    END IF;
    RETURN jsonb_build_object('success',true,'refund_id',v_refund.id,'status',v_refund.status,'idempotent_replay',true);
  END IF;
  IF v_refund.status NOT IN ('pending','processing') THEN
    RAISE EXCEPTION 'Refund is not in a completable state';
  END IF;

  -- The unique provider/refund index remains the final duplicate-provider guard.
  UPDATE public.payment_refunds
  SET status=CASE WHEN p_success THEN 'successful' ELSE 'failed' END,
      provider=v_provider, provider_refund_id=v_provider_refund_id,
      processed_at=CASE WHEN p_success THEN now() ELSE NULL END,
      reason=CASE WHEN p_notes IS NULL THEN reason ELSE left(concat_ws(' | ',NULLIF(reason,''),p_notes),1000) END,
      updated_at=now()
  WHERE id=p_refund_id;

  INSERT INTO public.finance_control_events(entity_type,entity_id,event_type,amount,from_status,to_status,note,created_by)
  VALUES('refund',p_refund_id,CASE WHEN p_success THEN 'refund_succeeded' ELSE 'refund_failed' END,
         v_refund.amount,v_refund.status,CASE WHEN p_success THEN 'successful' ELSE 'failed' END,
         COALESCE(NULLIF(p_notes,''), 'Refund provider outcome recorded'),v_user);

  IF p_success AND v_order_id IS NOT NULL THEN
    SELECT COALESCE(SUM(amount),0) INTO v_paid FROM public.payment_transactions
      WHERE order_id=v_order_id AND status='successful';
    SELECT COALESCE(SUM(amount),0) INTO v_refunded FROM public.payment_refunds
      WHERE order_id=v_order_id AND status='successful';
    IF v_refunded>v_paid THEN RAISE EXCEPTION 'Refunds exceed successful payments'; END IF;
    v_payment_status := CASE
      WHEN v_paid>0 AND v_refunded>=v_paid THEN 'refunded'
      WHEN v_paid>=v_order.total_amount AND v_order.total_amount>0 THEN 'paid'
      WHEN v_paid>0 THEN 'partial'
      ELSE 'pending'
    END;
    UPDATE public.orders SET payment_status=v_payment_status,updated_at=now() WHERE id=v_order_id;
  END IF;

  RETURN jsonb_build_object('success',true,'refund_id',p_refund_id,
    'status',CASE WHEN p_success THEN 'successful' ELSE 'failed' END,'updated_by',v_user);
END;
$function$;

-- Reconciliation must derive refund state from the amount actually paid, not the
-- full order total. A fully refunded partial payment is still fully refunded.
CREATE OR REPLACE FUNCTION public.reconcile_finance_control_360(p_order_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user uuid; v_orders integer:=0; v_invoices integer:=0; v_invoice_fixes integer:=0; v_order_fixes integer:=0;
  v_invoice public.invoices%ROWTYPE; v_paid numeric; v_expected_status text;
  v_order public.orders%ROWTYPE; v_order_paid numeric; v_order_refunded numeric; v_order_status text;
BEGIN
  v_user := private.require_staff_permission('finance','update');
  FOR v_invoice IN SELECT i.* FROM public.invoices i
    WHERE (p_order_id IS NULL OR i.order_id=p_order_id) FOR UPDATE
  LOOP
    v_invoices:=v_invoices+1;
    SELECT COALESCE(SUM(p.amount),0) INTO v_paid FROM public.payments p WHERE p.invoice_id=v_invoice.id;
    v_expected_status:=CASE
      WHEN v_invoice.status='cancelled' THEN 'cancelled'
      WHEN v_paid>=v_invoice.total_amount AND v_invoice.total_amount>0 THEN 'paid'
      WHEN v_invoice.due_date IS NOT NULL AND v_invoice.due_date<current_date AND v_paid<v_invoice.total_amount THEN 'overdue'
      WHEN v_paid>0 THEN 'partial'
      ELSE v_invoice.status END;
    IF v_invoice.amount_paid IS DISTINCT FROM v_paid OR v_invoice.status IS DISTINCT FROM v_expected_status THEN
      UPDATE public.invoices SET amount_paid=v_paid,status=v_expected_status,updated_at=now() WHERE id=v_invoice.id;
      INSERT INTO public.invoice_events(invoice_id,event_type,from_status,to_status,amount,note,created_by)
      VALUES(v_invoice.id,v_expected_status,v_invoice.status,v_expected_status,v_paid,'Finance reconciliation corrected invoice ledger',v_user);
      v_invoice_fixes:=v_invoice_fixes+1;
      INSERT INTO public.finance_control_events(entity_type,entity_id,event_type,amount,from_status,to_status,note,created_by)
      VALUES('reconciliation',v_invoice.id,'invoice_reconciled',v_paid,v_invoice.status,v_expected_status,'Invoice payment ledger reconciled',v_user);
    END IF;
  END LOOP;

  FOR v_order IN SELECT o.* FROM public.orders o WHERE (p_order_id IS NULL OR o.id=p_order_id) FOR UPDATE
  LOOP
    v_orders:=v_orders+1;
    SELECT COALESCE(SUM(pt.amount),0) INTO v_order_paid FROM public.payment_transactions pt
      WHERE pt.order_id=v_order.id AND pt.status='successful';
    SELECT COALESCE(SUM(pr.amount),0) INTO v_order_refunded FROM public.payment_refunds pr
      WHERE pr.order_id=v_order.id AND pr.status='successful';
    IF v_order_refunded>v_order_paid THEN
      RAISE EXCEPTION 'Refund ledger exceeds successful payments for order %',v_order.id;
    END IF;
    v_order_status:=CASE
      WHEN v_order_paid>0 AND v_order_refunded>=v_order_paid THEN 'refunded'
      WHEN v_order_paid>=v_order.total_amount AND v_order.total_amount>0 THEN 'paid'
      WHEN v_order_paid>0 THEN 'partial'
      ELSE 'pending' END;
    IF v_order.payment_status IS DISTINCT FROM v_order_status THEN
      UPDATE public.orders SET payment_status=v_order_status,updated_at=now() WHERE id=v_order.id;
      v_order_fixes:=v_order_fixes+1;
      INSERT INTO public.finance_control_events(entity_type,entity_id,event_type,amount,from_status,to_status,note,created_by)
      VALUES('reconciliation',v_order.id,'order_payment_reconciled',v_order_paid,v_order.payment_status,v_order_status,'Order payment/refund ledger reconciled',v_user);
    END IF;
  END LOOP;
  RETURN jsonb_build_object('success',true,'orders_checked',v_orders,'invoices_checked',v_invoices,
    'invoice_fixes',v_invoice_fixes,'order_fixes',v_order_fixes,'reconciled_by',v_user,'reconciled_at',now());
END;
$function$;

REVOKE ALL ON FUNCTION public.complete_order_refund(uuid,boolean,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.complete_order_refund(uuid,boolean,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.reconcile_finance_control_360(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.reconcile_finance_control_360(uuid) TO authenticated;
COMMENT ON FUNCTION public.complete_order_refund(uuid,boolean,text,text,text) IS 'Finance-authorized, order-first locked refund completion with idempotent provider identity and immutable outcome event.';
COMMENT ON FUNCTION public.reconcile_finance_control_360(uuid) IS 'Finance reconciliation derives order payment state from successful payment and refund ledger totals; fully refunded partial payments remain refunded.';

-- =====================================================================================================
-- [7/32] 20261107120100_phase_16_quotation_order_project_integrity
-- =====================================================================================================
-- Phase 16: fail-closed, idempotent quotation -> order -> project conversion.
-- Preserves the existing lifecycle and permission model while rejecting incomplete
-- legacy conversion links and quotations that cannot identify a customer.
CREATE OR REPLACE FUNCTION public.convert_quotation_to_order(
  p_quotation_id uuid,
  p_project_title text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $fn$
DECLARE
  v_q public.quotations%ROWTYPE;
  v_customer public.customers%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_project public.projects%ROWTYPE;
  v_item record;
  v_project_title text;
  v_email text;
BEGIN
  IF NOT (
    private.current_user_has_permission('quotations','update')
    AND private.current_user_has_permission('orders','insert')
    AND private.current_user_has_permission('projects','insert')
  ) THEN
    RAISE EXCEPTION 'Insufficient permission to convert quotations';
  END IF;

  SELECT * INTO v_q
    FROM public.quotations
   WHERE id = p_quotation_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success',false,'error','Quotation not found');
  END IF;

  -- An existing conversion is valid only when both downstream records still exist
  -- and point back to this quotation/order/customer relationship.
  IF v_q.converted_order_id IS NOT NULL THEN
    SELECT * INTO v_order
      FROM public.orders
     WHERE id = v_q.converted_order_id;
    SELECT * INTO v_project
      FROM public.projects
     WHERE quotation_id = v_q.id
       AND order_id = v_q.converted_order_id
     ORDER BY created_at DESC
     LIMIT 1;
    IF v_order.id IS NULL OR v_project.id IS NULL
       OR v_project.customer_id IS DISTINCT FROM v_q.customer_id
       OR v_order.customer_id IS DISTINCT FROM v_q.customer_id THEN
      RAISE EXCEPTION 'Quotation conversion links are incomplete or inconsistent; reconcile before retrying';
    END IF;
    RETURN json_build_object(
      'success',true,'order_id',v_order.id,'project_id',v_project.id,
      'customer_id',v_q.customer_id,'already_converted',true
    );
  END IF;

  IF v_q.status NOT IN ('accepted','won') THEN
    RETURN json_build_object('success',false,'error','Only an accepted quotation can be converted to an order');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.quotation_items WHERE quotation_id = v_q.id) THEN
    RETURN json_build_object('success',false,'error','Quotation has no line items');
  END IF;

  v_email := lower(trim(coalesce(v_q.email,'')));
  IF v_email = '' THEN
    RETURN json_build_object('success',false,'error','A quotation email is required to identify the customer');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_email, 66017));

  IF v_q.customer_id IS NOT NULL THEN
    SELECT * INTO v_customer
      FROM public.customers
     WHERE id = v_q.customer_id
     FOR UPDATE;
  END IF;
  IF v_customer.id IS NULL THEN
    SELECT * INTO v_customer
      FROM public.customers
     WHERE lower(trim(email)) = v_email
     ORDER BY created_at ASC
     LIMIT 1
     FOR UPDATE;
  END IF;
  IF v_customer.id IS NULL THEN
    INSERT INTO public.customers(name,email,phone,company)
    VALUES (trim(v_q.name),v_email,trim(v_q.phone),v_q.company)
    RETURNING * INTO v_customer;
  END IF;

  INSERT INTO public.orders(
    customer_id,customer_name,customer_email,customer_phone,
    subtotal,total_amount,status,notes
  ) VALUES (
    v_customer.id,v_q.name,v_q.email,v_q.phone,
    v_q.subtotal,v_q.total_amount,'confirmed',
    'Converted from quotation ' || coalesce(v_q.quotation_number,v_q.id::text)
  ) RETURNING * INTO v_order;

  FOR v_item IN
    SELECT * FROM public.quotation_items
     WHERE quotation_id = v_q.id
     ORDER BY display_order,id
  LOOP
    INSERT INTO public.order_items(
      order_id,product_id,product_name,quantity,unit,unit_price
    ) VALUES (
      v_order.id,v_item.product_id,v_item.description,
      v_item.quantity,v_item.unit,v_item.unit_price
    );
  END LOOP;

  v_project_title := coalesce(
    nullif(trim(p_project_title),''),
    nullif(trim(v_q.project_type),''),
    'Topline Project - ' || v_q.name
  );
  INSERT INTO public.projects(
    title,slug,client_name,customer_id,quotation_id,order_id,
    project_type,service_type,location,project_date,status,
    project_value,description
  ) VALUES (
    v_project_title,
    lower(regexp_replace(regexp_replace(v_project_title,'[^a-zA-Z0-9]+','-','g'),'^-|-$','','g'))
      || '-' || substr(v_order.id::text,1,8),
    v_q.name,v_customer.id,v_q.id,v_order.id,
    v_q.project_type,v_q.service,v_q.location,current_date,'pending',
    v_q.total_amount,v_q.message
  ) RETURNING * INTO v_project;

  UPDATE public.quotations
     SET status='converted', converted_order_id=v_order.id,
         customer_id=v_customer.id, responded_at=coalesce(responded_at,now()),
         updated_at=now()
   WHERE id=v_q.id;

  IF v_q.lead_id IS NOT NULL THEN
    UPDATE public.leads
       SET status='won',converted_customer_id=v_customer.id,
           converted_quotation_id=v_q.id,outcome='won',updated_at=now()
     WHERE id=v_q.lead_id;
  END IF;

  INSERT INTO public.sales_project_lifecycle_events(
    event_type,lead_id,quotation_id,customer_id,order_id,project_id,
    previous_status,new_status,metadata,actor_user_id
  ) VALUES (
    'quotation_converted',v_q.lead_id,v_q.id,v_customer.id,v_order.id,v_project.id,
    v_q.status,'converted',
    jsonb_build_object('quotation_number',v_q.quotation_number,'total_amount',v_q.total_amount),
    auth.uid()
  );

  RETURN json_build_object(
    'success',true,'order_id',v_order.id,'project_id',v_project.id,
    'customer_id',v_customer.id,'already_converted',false
  );
END;
$fn$;

REVOKE ALL ON FUNCTION public.convert_quotation_to_order(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.convert_quotation_to_order(uuid,text) TO authenticated;

-- =====================================================================================================
-- [8/32] 20261107130000_customer_document_access_hardening
-- =====================================================================================================
-- Phase 7: customer self-service access to project documents and Storage path integrity.
-- Reuses the canonical project_documents table and existing private-documents bucket.

-- RLS was enabled by the canonical vault migration; re-assert it for this additive policy migration.
ALTER TABLE public.project_documents ENABLE ROW LEVEL SECURITY;

-- RLS-safe ownership predicate: this helper reads the project owner under a fixed,
-- privileged context so the policy does not depend on customers having direct projects-table access.
CREATE OR REPLACE FUNCTION private.customer_owns_project(p_project_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.projects p
    WHERE p.id = p_project_id
      AND p.customer_id = public.get_current_customer_id()
  );
$$;
REVOKE ALL ON FUNCTION private.customer_owns_project(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.customer_owns_project(uuid) TO authenticated;

-- Customer metadata visibility is limited to projects owned by the authenticated portal customer.
DROP POLICY IF EXISTS project_documents_customer_select ON public.project_documents;
CREATE POLICY project_documents_customer_select ON public.project_documents
  FOR SELECT TO authenticated
  USING (private.customer_owns_project(project_id));

-- The storage object must have a registered metadata row for a customer to read it.
-- Staff access remains governed by the existing projects.select permission policy.
DROP POLICY IF EXISTS "Topline project documents read" ON storage.objects;
CREATE POLICY "Topline project documents read" ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'private-documents'
    AND split_part(name, '/', 1) = 'projects'
    AND (
      private.current_user_has_permission('projects', 'select')
      OR EXISTS (
        SELECT 1
        FROM public.project_documents pd
        WHERE pd.storage_path = storage.objects.name
      )
    )
  );

-- Fix the customer-object UPDATE policy: USING checked ownership, but the former WITH CHECK
-- only checked the bucket/prefix, allowing an owned object to be renamed into another customer's
-- folder. Require the destination path to remain owned unless the actor has media.update.
DROP POLICY IF EXISTS "Topline private documents update" ON storage.objects;
CREATE POLICY "Topline private documents update" ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'private-documents'
    AND split_part(name, '/', 1) <> 'projects'
    AND (
      private.current_user_has_permission('media', 'update')
      OR EXISTS (
        SELECT 1 FROM public.customer_portal_access cpa
        WHERE cpa.auth_user_id = (SELECT auth.uid())
          AND cpa.is_active = true
          AND split_part(name, '/', 1) = cpa.customer_id::text
      )
    )
  )
  WITH CHECK (
    bucket_id = 'private-documents'
    AND split_part(name, '/', 1) <> 'projects'
    AND (
      private.current_user_has_permission('media', 'update')
      OR EXISTS (
        SELECT 1 FROM public.customer_portal_access cpa
        WHERE cpa.auth_user_id = (SELECT auth.uid())
          AND cpa.is_active = true
          AND split_part(name, '/', 1) = cpa.customer_id::text
      )
    )
  );

-- Return only customer-owned project document metadata and the private object path needed to
-- request a short-lived signed URL. No public URL, customer ID, or staff identity is exposed.
CREATE OR REPLACE FUNCTION public.get_customer_project_documents()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_customer_id uuid := public.get_current_customer_id();
BEGIN
  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION 'Customer portal access is not available for this account';
  END IF;

  RETURN COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
      'id', pd.id,
      'project_id', pd.project_id,
      'project_title', p.title,
      'file_name', pd.file_name,
      'doc_type', pd.doc_type,
      'mime_type', pd.mime_type,
      'file_size_bytes', pd.file_size_bytes,
      'created_at', pd.created_at,
      'storage_path', pd.storage_path
    ) ORDER BY pd.created_at DESC)
    FROM public.project_documents pd
    JOIN public.projects p ON p.id = pd.project_id
    WHERE p.customer_id = v_customer_id
  ), '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_project_documents() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_project_documents() TO authenticated;
COMMENT ON FUNCTION public.get_customer_project_documents() IS
  'Returns project document metadata and private storage paths only for the authenticated customer; downloads require Storage RLS and short-lived signed URLs.';

-- =====================================================================================================
-- [9/32] 20261107140000_communications_delivery_callback_hardening
-- =====================================================================================================
-- Phase 8 — communications callback integrity and provider readiness.
-- Route SMS DLRs through the same monotonic delivery transition ledger as other providers.

CREATE OR REPLACE FUNCTION public.record_sms_delivery_report(
  p_provider_reference text,
  p_status text,
  p_phone text DEFAULT NULL,
  p_description text DEFAULT NULL,
  p_payload jsonb DEFAULT '{}'::jsonb,
  p_cost numeric DEFAULT NULL
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_status text := lower(coalesce(p_status,'unknown'));
  v_recorded boolean;
BEGIN
  IF coalesce(auth.role(),'') <> 'service_role' THEN
    RAISE EXCEPTION 'Service role required';
  END IF;
  IF nullif(trim(p_provider_reference),'') IS NULL THEN
    RAISE EXCEPTION 'Provider message reference is required';
  END IF;
  IF p_cost IS NOT NULL AND p_cost < 0 THEN
    RAISE EXCEPTION 'Provider cost cannot be negative';
  END IF;
  IF v_status NOT IN ('sent','submitted','buffered','success','delivered','rejected','failed','expired') THEN
    v_status := 'unknown';
  ELSIF v_status = 'sent' THEN
    v_status := 'submitted';
  END IF;

  v_recorded := public.record_provider_delivery_event_worker(
    'africastalking','sms',v_status,p_provider_reference,p_provider_reference,
    p_phone,coalesce(p_payload,'{}'::jsonb) || jsonb_build_object('description',p_description)
  );

  IF v_recorded AND p_cost IS NOT NULL THEN
    UPDATE public.communication_outbox
    SET provider_cost = p_cost
    WHERE channel='sms' AND provider_reference=p_provider_reference;
  END IF;
  RETURN coalesce(v_recorded,false);
END;
$$;

REVOKE ALL ON FUNCTION public.record_sms_delivery_report(text,text,text,text,jsonb,numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_sms_delivery_report(text,text,text,text,jsonb,numeric) TO service_role;

-- =====================================================================================================
-- [10/32] 20261107150000_finance_invoice_lifecycle_hardening
-- =====================================================================================================
-- Phase 10 — Finance & Billing lifecycle integrity hardening.
-- Keep invoices/payments as the canonical ledger; lifecycle status is derived from
-- the locked invoice and its recorded payment rows, never from client assertions.

CREATE OR REPLACE FUNCTION public.transition_invoice_lifecycle(
  p_invoice_id uuid,
  p_status text,
  p_note text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user uuid;
  v_invoice public.invoices%ROWTYPE;
  v_paid numeric(12,2);
  v_balance numeric(12,2);
  v_allowed boolean := false;
  v_note text := NULLIF(trim(coalesce(p_note,'')), '');
BEGIN
  v_user := private.require_staff_permission('invoices','update');
  IF p_invoice_id IS NULL OR p_status IS NULL OR p_status NOT IN ('draft','sent','paid','partial','overdue','cancelled') THEN
    RAISE EXCEPTION 'Invalid invoice lifecycle request';
  END IF;
  IF v_note IS NOT NULL AND length(v_note)>1000 THEN RAISE EXCEPTION 'Invoice note is too long'; END IF;

  SELECT i.* INTO v_invoice FROM public.invoices i WHERE i.id=p_invoice_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invoice not found'; END IF;
  IF v_invoice.status=p_status THEN
    RETURN jsonb_build_object('success',true,'invoice_id',p_invoice_id,'status',p_status,'unchanged',true);
  END IF;

  -- Invoice payment rows are written under the same invoice row lock by the
  -- canonical payment RPC, so this sum is stable for the transition.
  SELECT COALESCE(sum(p.amount),0) INTO v_paid
  FROM public.payments p WHERE p.invoice_id=p_invoice_id;
  v_balance := greatest(v_invoice.total_amount-v_paid,0);

  v_allowed := CASE v_invoice.status
    WHEN 'draft' THEN p_status IN ('sent','cancelled')
    WHEN 'sent' THEN p_status IN ('partial','paid','overdue','cancelled')
    WHEN 'partial' THEN p_status IN ('paid','overdue','cancelled')
    WHEN 'overdue' THEN p_status IN ('partial','paid','cancelled')
    WHEN 'paid' THEN false
    WHEN 'cancelled' THEN false
    ELSE false END;
  IF NOT v_allowed THEN RAISE EXCEPTION 'Invalid invoice transition from % to %',v_invoice.status,p_status; END IF;

  IF p_status='sent' AND NOT EXISTS(SELECT 1 FROM public.invoice_items ii WHERE ii.invoice_id=p_invoice_id) THEN
    RAISE EXCEPTION 'Invoice must have at least one line item before sending';
  END IF;
  IF p_status='partial' AND NOT (v_paid>0 AND v_paid<v_invoice.total_amount AND v_invoice.total_amount>0) THEN
    RAISE EXCEPTION 'Partial status requires a positive payment and an outstanding balance';
  END IF;
  IF p_status='paid' AND NOT (v_invoice.total_amount>0 AND v_paid>=v_invoice.total_amount) THEN
    RAISE EXCEPTION 'Invoice cannot be marked paid until its positive total is fully collected';
  END IF;
  IF p_status='overdue' AND NOT (v_invoice.due_date IS NOT NULL AND v_invoice.due_date<current_date AND v_balance>0) THEN
    RAISE EXCEPTION 'Only an unpaid invoice past its due date can be marked overdue';
  END IF;
  IF v_invoice.amount_paid IS DISTINCT FROM v_paid THEN
    RAISE EXCEPTION 'Invoice payment total is out of sync; reconcile finance before changing lifecycle status';
  END IF;

  UPDATE public.invoices SET status=p_status,updated_at=now() WHERE id=p_invoice_id;
  INSERT INTO public.invoice_events(invoice_id,event_type,from_status,to_status,amount,note,created_by)
  VALUES(p_invoice_id,p_status,v_invoice.status,p_status,v_paid,v_note,v_user);
  RETURN jsonb_build_object('success',true,'invoice_id',p_invoice_id,'status',p_status,'updated_by',v_user);
END;
$function$;

CREATE OR REPLACE FUNCTION public.refresh_invoice_lifecycle_statuses()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user uuid;
  v_count integer:=0;
  r record;
  v_paid numeric(12,2);
  v_status text;
BEGIN
  v_user := private.require_staff_permission('invoices','update');
  FOR r IN
    SELECT i.id,i.status,i.amount_paid,i.total_amount,i.due_date
    FROM public.invoices i
    WHERE i.status IN ('sent','partial','overdue')
    ORDER BY i.id
    FOR UPDATE
  LOOP
    SELECT COALESCE(sum(p.amount),0) INTO v_paid
    FROM public.payments p WHERE p.invoice_id=r.id;
    v_status := CASE
      WHEN r.total_amount>0 AND v_paid>=r.total_amount THEN 'paid'
      WHEN r.due_date IS NOT NULL AND r.due_date<current_date AND v_paid<r.total_amount THEN 'overdue'
      WHEN v_paid>0 AND v_paid<r.total_amount THEN 'partial'
      ELSE 'sent' END;
    IF r.amount_paid IS DISTINCT FROM v_paid OR r.status IS DISTINCT FROM v_status THEN
      UPDATE public.invoices SET amount_paid=v_paid,status=v_status,updated_at=now() WHERE id=r.id;
      INSERT INTO public.invoice_events(invoice_id,event_type,from_status,to_status,amount,note,created_by)
      VALUES(r.id,v_status,r.status,v_status,v_paid,'Automatic lifecycle refresh from payment ledger',v_user);
      v_count:=v_count+1;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('success',true,'updated_count',v_count,'updated_by',v_user);
END;
$function$;

-- The finance workspace consumes the reporting permission used by the current
-- Finance Control snapshot. Keep its read contract consistent with that route.
CREATE OR REPLACE FUNCTION public.get_finance_operations_360(p_days integer DEFAULT 30)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user uuid;
  v_days integer;
  v_since timestamptz;
  v_result jsonb;
BEGIN
  v_user:=private.require_staff_permission('reports','select');
  v_days:=greatest(1,least(coalesce(p_days,30),365));
  v_since:=now()-make_interval(days=>v_days);
  SELECT jsonb_build_object(
    'days',v_days,
    'invoice_count',(SELECT count(*) FROM public.invoices WHERE created_at>=v_since),
    'invoiced',(SELECT coalesce(sum(total_amount),0) FROM public.invoices WHERE created_at>=v_since AND status<>'cancelled'),
    'collected',(SELECT coalesce(sum(amount),0) FROM public.payments WHERE paid_at>=v_since),
    'outstanding',(SELECT coalesce(sum(greatest(total_amount-amount_paid,0)),0) FROM public.invoices WHERE status NOT IN ('paid','cancelled')),
    'overdue_count',(SELECT count(*) FROM public.invoices WHERE status='overdue'),
    'overdue_value',(SELECT coalesce(sum(greatest(total_amount-amount_paid,0)),0) FROM public.invoices WHERE status='overdue'),
    'draft_count',(SELECT count(*) FROM public.invoices WHERE status='draft'),
    'sent_count',(SELECT count(*) FROM public.invoices WHERE status='sent'),
    'partial_count',(SELECT count(*) FROM public.invoices WHERE status='partial'),
    'paid_count',(SELECT count(*) FROM public.invoices WHERE status='paid'),
    'cancelled_count',(SELECT count(*) FROM public.invoices WHERE status='cancelled'),
    'payment_count',(SELECT count(*) FROM public.payments WHERE paid_at>=v_since),
    'payment_by_method',(SELECT coalesce(jsonb_object_agg(method,amount),'{}'::jsonb) FROM (SELECT method,sum(amount) amount FROM public.payments WHERE paid_at>=v_since GROUP BY method)x),
    'aging',(SELECT jsonb_build_object(
      'current',coalesce(sum(CASE WHEN due_date IS NULL OR due_date>=current_date THEN greatest(total_amount-amount_paid,0) ELSE 0 END),0),
      '1_30',coalesce(sum(CASE WHEN due_date<current_date AND due_date>=current_date-30 THEN greatest(total_amount-amount_paid,0) ELSE 0 END),0),
      '31_60',coalesce(sum(CASE WHEN due_date<current_date-30 AND due_date>=current_date-60 THEN greatest(total_amount-amount_paid,0) ELSE 0 END),0),
      '61_plus',coalesce(sum(CASE WHEN due_date<current_date-60 THEN greatest(total_amount-amount_paid,0) ELSE 0 END),0)
    ) FROM public.invoices WHERE status NOT IN ('paid','cancelled'))
  ) INTO v_result;
  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.transition_invoice_lifecycle(uuid,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.refresh_invoice_lifecycle_statuses() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_finance_operations_360(integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.transition_invoice_lifecycle(uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_invoice_lifecycle_statuses() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_finance_operations_360(integer) TO authenticated;

COMMENT ON FUNCTION public.transition_invoice_lifecycle(uuid,text,text) IS 'Staff-only invoice lifecycle transitions validated against canonical invoice payment rows.';
COMMENT ON FUNCTION public.refresh_invoice_lifecycle_statuses() IS 'Staff-only invoice lifecycle refresh derived from canonical payment rows.';
COMMENT ON FUNCTION public.get_finance_operations_360(integer) IS 'Staff reporting snapshot for invoice billing, collections and receivables aging.';

-- =====================================================================================================
-- [11/32] 20261107160000_phase11_inventory_procurement_access_and_snapshot_hardening
-- =====================================================================================================
-- Phase 11 hardening: align reporting RPC authorization with the route and
-- permission catalogue, expose procurement event history to the matching role,
-- and remove implicit PUBLIC execution from privileged SECURITY DEFINER RPCs.

CREATE OR REPLACE FUNCTION public.reconcile_inventory_procurement()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private
AS $$
DECLARE
  v_user uuid;
  v_product_discrepancies jsonb;
  v_warehouse_orphans jsonb;
BEGIN
  v_user := private.require_staff_permission('inventory','select');

  SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.product_name),'[]'::jsonb)
  INTO v_product_discrepancies
  FROM (
    SELECT p.id AS product_id, p.name AS product_name,
           p.stock_quantity AS product_stock,
           coalesce(sum(ws.quantity),0) AS warehouse_stock,
           p.stock_quantity - coalesce(sum(ws.quantity),0) AS discrepancy
    FROM public.products p
    LEFT JOIN public.warehouse_stock ws ON ws.product_id=p.id
    WHERE p.is_active=true
    GROUP BY p.id,p.name,p.stock_quantity
    HAVING p.stock_quantity <> coalesce(sum(ws.quantity),0)
  ) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.warehouse_name,x.product_name),'[]'::jsonb)
  INTO v_warehouse_orphans
  FROM (
    SELECT ws.warehouse_id,w.name AS warehouse_name,ws.product_id,
           p.name AS product_name,ws.quantity
    FROM public.warehouse_stock ws
    JOIN public.warehouses w ON w.id=ws.warehouse_id
    LEFT JOIN public.products p ON p.id=ws.product_id
    WHERE p.id IS NULL OR p.is_active=false
  ) x;

  RETURN jsonb_build_object(
    'checked_by',v_user,'checked_at',now(),
    'product_discrepancies',v_product_discrepancies,
    'warehouse_orphans',v_warehouse_orphans,
    'discrepancy_count',jsonb_array_length(v_product_discrepancies),
    'orphan_count',jsonb_array_length(v_warehouse_orphans)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_inventory_procurement_operations_360(
  p_days integer DEFAULT 30
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private
AS $$
DECLARE
  v_user uuid;
  v_days integer := greatest(1,least(coalesce(p_days,30),365));
  v_since timestamptz;
  v_result jsonb;
BEGIN
  v_user := private.require_staff_permission('inventory','select');
  v_since := now()-make_interval(days=>v_days);

  SELECT jsonb_build_object(
    'days',v_days,
    'active_products',(SELECT count(*) FROM public.products WHERE is_active=true),
    'low_stock',(SELECT count(*) FROM public.products WHERE is_active=true AND stock_quantity<=low_stock_threshold),
    'active_warehouses',(SELECT count(*) FROM public.warehouses WHERE is_active=true),
    'active_suppliers',(SELECT count(*) FROM public.suppliers WHERE is_active=true),
    'open_purchase_orders',(SELECT count(*) FROM public.purchase_orders WHERE status NOT IN ('received','cancelled')),
    'pending_receipts',(SELECT count(*) FROM public.purchase_orders WHERE status IN ('ordered','partial','sent','pending')),
    'procurement_value',(SELECT coalesce(sum(total_amount),0) FROM public.purchase_orders WHERE created_at>=v_since AND status<>'cancelled'),
    'received_value',(SELECT coalesce(sum(total_amount),0) FROM public.purchase_orders WHERE actual_delivery_date>=current_date-v_days AND status='received'),
    'movement_count',(SELECT count(*) FROM public.inventory_movements WHERE created_at>=v_since),
    'stock_units',(SELECT coalesce(sum(stock_quantity),0) FROM public.products WHERE is_active=true),
    'active_alerts',(SELECT count(*) FROM public.inventory_alerts WHERE is_resolved=false),
    'status_breakdown',(SELECT coalesce(jsonb_object_agg(status,cnt),'{}'::jsonb)
      FROM (SELECT status,count(*) cnt FROM public.purchase_orders WHERE status IS NOT NULL GROUP BY status) s)
  ) INTO v_result;

  RETURN v_result || jsonb_build_object('checked_by',v_user,'generated_at',now());
END;
$$;

ALTER TABLE public.procurement_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS procurement_events_read ON public.procurement_events;
CREATE POLICY procurement_events_read ON public.procurement_events
  FOR SELECT TO authenticated
  USING (private.current_user_has_permission('procurement','select'));

-- SECURITY DEFINER functions must never inherit the default PUBLIC EXECUTE grant.
REVOKE ALL ON FUNCTION public.create_supplier(text,text,text,text,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.update_supplier(uuid,text,text,text,text,text,text,boolean) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.transition_purchase_order_lifecycle(uuid,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.add_purchase_order_item(uuid,uuid,text,numeric,numeric) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.remove_purchase_order_item(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.reconcile_inventory_procurement() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_inventory_procurement_operations_360(integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_supplier(text,text,text,text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_supplier(uuid,text,text,text,text,text,text,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.transition_purchase_order_lifecycle(uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.add_purchase_order_item(uuid,uuid,text,numeric,numeric) TO authenticated;
GRANT EXECUTE ON FUNCTION public.remove_purchase_order_item(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_inventory_procurement() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_inventory_procurement_operations_360(integer) TO authenticated;

-- =====================================================================================================
-- [12/32] 20261107170000_customer_portal_identity_data_minimization
-- =====================================================================================================
-- Phase 12 hardening: minimize customer identity fields returned by the portal RPC.
CREATE OR REPLACE FUNCTION public.get_customer_portal_360()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path = ''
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

REVOKE ALL ON FUNCTION public.get_customer_portal_360() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_portal_360() TO authenticated;

-- =====================================================================================================
-- [13/32] 20261107180000_phase13_export_integrity_and_audit_access_hardening
-- =====================================================================================================
-- Phase 13 follow-up: use a cryptographic, data-only export digest and keep
-- export audit history behind the dedicated system.read staff permission.
-- The digest intentionally excludes export_id/exported_at so identical table
-- snapshots produce the same hash across separate export requests.

ALTER TABLE public.data_export_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.data_export_events FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.data_export_events TO authenticated;
DROP POLICY IF EXISTS data_export_events_staff_read ON public.data_export_events;
CREATE POLICY data_export_events_staff_read ON public.data_export_events
  FOR SELECT TO authenticated
  USING (private.current_user_has_permission('system', 'read'));

CREATE OR REPLACE FUNCTION public.create_operational_data_export()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  export_id uuid;
  payload jsonb;
  counts jsonb;
  hash text;
BEGIN
  PERFORM private.require_staff_permission('system', 'read');

  INSERT INTO public.data_export_events(export_type, status, requested_by)
  VALUES ('operational', 'requested', auth.uid())
  RETURNING id INTO export_id;

  payload := jsonb_build_object(
    'export_id', export_id,
    'exported_at', now(),
    'schema_version', 'phase-13-operations-360',
    'tables', jsonb_build_object(
      'customers', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,name,email,phone,company,created_at,updated_at FROM public.customers ORDER BY created_at,id) x), '[]'::jsonb),
      'orders', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,order_number,customer_id,customer_email,status,total_amount,created_at,updated_at FROM public.orders ORDER BY created_at,id) x), '[]'::jsonb),
      'quotations', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,quotation_number,customer_id,email,status,total_amount,created_at,updated_at FROM public.quotations ORDER BY created_at,id) x), '[]'::jsonb),
      'invoices', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,invoice_number,customer_id,status,total_amount,amount_paid,due_date,created_at,updated_at FROM public.invoices ORDER BY created_at,id) x), '[]'::jsonb),
      'projects', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,project_number,customer_id,title,status,progress_percentage,project_value,start_date,end_date,created_at,updated_at FROM public.projects ORDER BY created_at,id) x), '[]'::jsonb),
      'service_cases', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,case_number,customer_id,type,status,priority,issue_title,reported_at,resolved_at,created_at FROM public.service_cases ORDER BY created_at,id) x), '[]'::jsonb),
      'suppliers', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,name,email,phone,is_active,created_at,updated_at FROM public.suppliers ORDER BY created_at,id) x), '[]'::jsonb),
      'purchase_orders', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,po_number,supplier_id,warehouse_id,status,total_amount,created_at,updated_at FROM public.purchase_orders ORDER BY created_at,id) x), '[]'::jsonb),
      'warehouses', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,name,code,is_active,created_at,updated_at FROM public.warehouses ORDER BY created_at,id) x), '[]'::jsonb),
      'inventory_movements', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id) FROM (SELECT id,product_id,warehouse_id,movement_type,quantity,reference_type,reference_id,created_at FROM public.inventory_movements ORDER BY created_at,id) x), '[]'::jsonb)
    )
  );

  counts := jsonb_build_object(
    'customers',(SELECT count(*) FROM public.customers),
    'orders',(SELECT count(*) FROM public.orders),
    'quotations',(SELECT count(*) FROM public.quotations),
    'invoices',(SELECT count(*) FROM public.invoices),
    'projects',(SELECT count(*) FROM public.projects),
    'service_cases',(SELECT count(*) FROM public.service_cases),
    'suppliers',(SELECT count(*) FROM public.suppliers),
    'purchase_orders',(SELECT count(*) FROM public.purchase_orders),
    'warehouses',(SELECT count(*) FROM public.warehouses),
    'inventory_movements',(SELECT count(*) FROM public.inventory_movements)
  );

  hash := encode(pg_catalog.sha256(convert_to((payload -> 'tables')::text, 'UTF8')), 'hex');
  UPDATE public.data_export_events
  SET status = 'completed', row_counts = counts, payload_hash = hash, completed_at = now()
  WHERE id = export_id;

  RETURN jsonb_build_object(
    'event', jsonb_build_object('id', export_id, 'status', 'completed', 'row_counts', counts, 'payload_hash', hash, 'hash_algorithm', 'SHA-256', 'hash_scope', 'payload.tables'),
    'payload', payload
  );
EXCEPTION WHEN OTHERS THEN
  IF export_id IS NOT NULL THEN
    UPDATE public.data_export_events SET status = 'failed', completed_at = now() WHERE id = export_id;
  END IF;
  RAISE;
END;
$$;

REVOKE ALL ON FUNCTION public.create_operational_data_export() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_operational_data_export() TO authenticated;
COMMENT ON FUNCTION public.create_operational_data_export() IS
  'Staff-only operational export. SHA-256 covers canonical JSONB payload.tables and excludes per-export metadata; not a PostgreSQL backup.';
COMMENT ON TABLE public.data_export_events IS
  'Audit events for staff operational exports; SELECT is restricted to staff with system.read.';

-- =====================================================================================================
-- [14/32] 20261107190000_phase_17_site_visit_execution_integrity
-- =====================================================================================================
-- Phase 17: strengthen the existing canonical site_visits workflow.
-- No parallel visit model is introduced.

CREATE OR REPLACE FUNCTION public.create_site_visit(
  p_quotation_id uuid DEFAULT NULL,
  p_customer_id uuid DEFAULT NULL,
  p_scheduled_date date DEFAULT NULL,
  p_scheduled_time time DEFAULT NULL,
  p_visit_type text DEFAULT 'site_survey',
  p_assigned_to uuid DEFAULT NULL,
  p_visit_notes text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id uuid;
  v_customer_id uuid := p_customer_id;
  v_project_id uuid;
  v_quotation public.quotations%ROWTYPE;
  v_project public.projects%ROWTYPE;
BEGIN
  IF NOT private.current_user_has_permission('projects','insert') THEN
    RAISE EXCEPTION 'Insufficient permission to schedule site visits';
  END IF;
  IF p_scheduled_date IS NULL THEN
    RETURN json_build_object('success',false,'error','Scheduled date is required');
  END IF;
  IF p_scheduled_date < current_date OR (p_scheduled_date = current_date AND p_scheduled_time IS NOT NULL AND p_scheduled_time < localtime) THEN
    RETURN json_build_object('success',false,'error','Scheduled date and time cannot be in the past');
  END IF;
  IF p_visit_type IS NULL OR length(trim(p_visit_type)) = 0 OR length(trim(p_visit_type)) > 80 THEN
    RETURN json_build_object('success',false,'error','Visit type must contain 1 to 80 characters');
  END IF;
  IF p_visit_notes IS NOT NULL AND length(p_visit_notes) > 4000 THEN
    RETURN json_build_object('success',false,'error','Visit notes cannot exceed 4000 characters');
  END IF;

  IF p_quotation_id IS NOT NULL THEN
    SELECT * INTO v_quotation FROM public.quotations WHERE id=p_quotation_id FOR KEY SHARE;
    IF v_quotation.id IS NULL THEN
      RETURN json_build_object('success',false,'error','Quotation not found');
    END IF;
    SELECT * INTO v_project FROM public.projects WHERE quotation_id=p_quotation_id ORDER BY created_at DESC,id DESC LIMIT 1 FOR KEY SHARE;
    IF v_project.id IS NOT NULL THEN v_project_id := v_project.id; END IF;
    IF v_customer_id IS NULL THEN v_customer_id := coalesce(v_quotation.customer_id,v_project.customer_id); END IF;
    IF v_quotation.customer_id IS NOT NULL AND v_customer_id IS DISTINCT FROM v_quotation.customer_id THEN
      RETURN json_build_object('success',false,'error','Customer does not match the quotation');
    END IF;
    IF v_project.customer_id IS NOT NULL AND v_customer_id IS DISTINCT FROM v_project.customer_id THEN
      RETURN json_build_object('success',false,'error','Customer does not match the linked project');
    END IF;
    IF v_project_id IS NOT NULL AND v_project.quotation_id IS DISTINCT FROM p_quotation_id THEN
      RETURN json_build_object('success',false,'error','Project does not match the quotation');
    END IF;
  END IF;

  IF v_customer_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers WHERE id=v_customer_id) THEN
    RETURN json_build_object('success',false,'error','Customer not found');
  END IF;
  IF p_assigned_to IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.staff_profiles WHERE user_id=p_assigned_to AND is_active=true
  ) THEN
    RETURN json_build_object('success',false,'error','Assigned staff member is not active');
  END IF;

  INSERT INTO public.site_visits(
    project_id,quotation_id,customer_id,scheduled_date,scheduled_time,visit_type,assigned_to,visit_notes
  ) VALUES (
    v_project_id,p_quotation_id,v_customer_id,p_scheduled_date,p_scheduled_time,
    trim(p_visit_type),p_assigned_to,nullif(trim(p_visit_notes),'')
  ) RETURNING id INTO v_id;

  INSERT INTO public.sales_project_lifecycle_events(
    event_type,quotation_id,customer_id,project_id,site_visit_id,new_status,metadata,actor_user_id
  ) VALUES (
    'site_visit_scheduled',p_quotation_id,v_customer_id,v_project_id,v_id,'scheduled',
    jsonb_build_object('scheduled_date',p_scheduled_date,'scheduled_time',p_scheduled_time,'visit_type',trim(p_visit_type),'assigned_to',p_assigned_to),auth.uid()
  );
  RETURN json_build_object('success',true,'site_visit_id',v_id,'project_id',v_project_id,'customer_id',v_customer_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.update_site_visit_status(
  p_visit_id uuid,
  p_status text,
  p_visit_notes text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_old text;
  v_id uuid;
  v_project_id uuid;
  v_quotation_id uuid;
  v_customer_id uuid;
BEGIN
  IF NOT private.current_user_has_permission('projects','update') THEN
    RAISE EXCEPTION 'Insufficient permission to update site visits';
  END IF;
  IF p_status NOT IN ('scheduled','completed','cancelled') THEN
    RETURN json_build_object('success',false,'error','Invalid site visit status; use the reschedule workflow to change appointment time');
  END IF;
  IF p_visit_notes IS NOT NULL AND length(p_visit_notes) > 4000 THEN
    RETURN json_build_object('success',false,'error','Visit notes cannot exceed 4000 characters');
  END IF;

  SELECT status,project_id,quotation_id,customer_id
    INTO v_old,v_project_id,v_quotation_id,v_customer_id
    FROM public.site_visits WHERE id=p_visit_id FOR UPDATE;
  IF v_old IS NULL THEN
    RETURN json_build_object('success',false,'error','Site visit not found');
  END IF;
  IF v_old IN ('completed','cancelled') AND p_status <> v_old THEN
    RETURN json_build_object('success',false,'error','Completed or cancelled site visits cannot be reopened');
  END IF;
  IF v_old='rescheduled' AND p_status NOT IN ('scheduled','cancelled') THEN
    RETURN json_build_object('success',false,'error','Invalid rescheduled visit transition');
  END IF;

  UPDATE public.site_visits
     SET status=p_status,visit_notes=coalesce(nullif(trim(p_visit_notes),''),visit_notes),updated_at=now()
   WHERE id=p_visit_id RETURNING id INTO v_id;
  IF v_old IS DISTINCT FROM p_status OR p_visit_notes IS NOT NULL THEN
    INSERT INTO public.sales_project_lifecycle_events(
      event_type,quotation_id,customer_id,project_id,site_visit_id,previous_status,new_status,metadata,actor_user_id
    ) VALUES (
      'site_visit_status_changed',v_quotation_id,v_customer_id,v_project_id,v_id,v_old,p_status,
      jsonb_build_object('notes_changed',p_visit_notes IS NOT NULL),auth.uid()
    );
  END IF;
  RETURN json_build_object('success',true,'site_visit_id',v_id,'status',p_status,'previous_status',v_old);
END;
$$;

REVOKE ALL ON FUNCTION public.create_site_visit(uuid,uuid,date,time,text,uuid,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_site_visit_status(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_site_visit(uuid,uuid,date,time,text,uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_site_visit_status(uuid,text,text) TO authenticated;

-- =====================================================================================================
-- [15/32] 20261107200000_phase_18_inbound_provider_identity_hardening
-- =====================================================================================================
-- Phase 18 — inbound provider-response integrity.
-- Every inbound message must carry a stable provider ID so retries cannot create
-- duplicate customer timeline entries or duplicate staff notifications.

CREATE OR REPLACE FUNCTION public.record_inbound_communication_worker(
  p_provider text,
  p_channel text,
  p_sender text,
  p_recipient text DEFAULT NULL,
  p_subject text DEFAULT NULL,
  p_message text DEFAULT NULL,
  p_provider_message_id text DEFAULT NULL,
  p_conversation_id text DEFAULT NULL,
  p_media_url text DEFAULT NULL,
  p_payload jsonb DEFAULT '{}'
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_id uuid;
  v_customer_id uuid;
  v_provider text := nullif(btrim(p_provider), '');
  v_channel text := lower(coalesce(p_channel, ''));
  v_sender text := nullif(btrim(p_sender), '');
  v_message text := nullif(btrim(p_message), '');
  v_provider_message_id text := nullif(btrim(p_provider_message_id), '');
  v_payload jsonb := coalesce(p_payload, '{}'::jsonb);
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' THEN
    RAISE EXCEPTION 'Service role required';
  END IF;
  IF v_provider IS NULL OR length(v_provider) > 80 THEN
    RAISE EXCEPTION 'Valid provider is required';
  END IF;
  IF v_channel NOT IN ('email', 'sms', 'whatsapp') THEN
    RAISE EXCEPTION 'Invalid inbound channel';
  END IF;
  IF v_sender IS NULL OR length(v_sender) > 320 THEN
    RAISE EXCEPTION 'Valid inbound sender is required';
  END IF;
  IF v_message IS NULL OR length(v_message) > 262144 THEN
    RAISE EXCEPTION 'Inbound message is required and must not exceed 262144 characters';
  END IF;
  IF v_provider_message_id IS NULL OR length(v_provider_message_id) > 255 THEN
    RAISE EXCEPTION 'Stable provider message ID is required';
  END IF;
  IF jsonb_typeof(v_payload) <> 'object' THEN
    RAISE EXCEPTION 'Inbound provider payload must be a JSON object';
  END IF;
  IF p_media_url IS NOT NULL AND length(p_media_url) > 2048 THEN
    RAISE EXCEPTION 'Inbound media URL is too long';
  END IF;

  SELECT c.id INTO v_customer_id
  FROM public.customers c
  WHERE (v_channel = 'email' AND lower(btrim(c.email)) = lower(v_sender))
     OR (v_channel IN ('sms', 'whatsapp') AND public.normalize_customer_phone(c.phone) = public.normalize_customer_phone(v_sender))
  ORDER BY c.created_at ASC, c.id ASC
  LIMIT 1;

  INSERT INTO public.communication_inbound(
    customer_id, channel, sender, recipient, subject, message, provider,
    provider_message_id, conversation_id, media_url, payload
  ) VALUES (
    v_customer_id, v_channel, v_sender, nullif(btrim(p_recipient), ''),
    nullif(btrim(p_subject), ''), v_message, v_provider,
    v_provider_message_id, nullif(btrim(p_conversation_id), ''),
    p_media_url, v_payload
  )
  ON CONFLICT (provider, channel, provider_message_id) DO NOTHING
  RETURNING id INTO v_id;

  -- A provider retry resolves to the existing row. Only the transaction that
  -- inserted the row may append the customer timeline and staff notification.
  IF v_id IS NULL THEN
    SELECT i.id INTO v_id
    FROM public.communication_inbound i
    WHERE i.provider = v_provider
      AND i.channel = v_channel
      AND i.provider_message_id = v_provider_message_id
    LIMIT 1;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'Inbound provider event conflict could not be resolved';
    END IF;
    RETURN v_id;
  END IF;

  IF v_customer_id IS NOT NULL THEN
    INSERT INTO public.customer_communications(
      customer_id, channel, direction, subject, message, status,
      external_reference, created_at
    ) VALUES (
      v_customer_id, v_channel, 'inbound', nullif(btrim(p_subject), ''),
      v_message, 'logged', v_provider_message_id, now()
    );
    INSERT INTO public.notification_events(
      event_type, entity_type, entity_id, customer_id, title, message,
      severity, audience, metadata
    ) VALUES (
      'communication.inbound', 'communication', v_id, v_customer_id,
      'Customer response received', left(v_message, 500), 'info', 'staff',
      jsonb_build_object('channel', v_channel, 'provider', v_provider, 'sender', v_sender)
    );
  END IF;

  UPDATE public.communication_inbound SET processed_at = now() WHERE id = v_id;
  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.record_inbound_communication_worker(text,text,text,text,text,text,text,text,text,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_inbound_communication_worker(text,text,text,text,text,text,text,text,text,jsonb)
  TO service_role;

-- =====================================================================================================
-- [16/32] 20261107210000_phase_19_order_confirmation_delivery_reliability
-- =====================================================================================================
-- Phase 19 — restore the order -> customer event -> durable outbox path and expose delivery evidence.
-- The 2026-10-04 runtime SQL repair replaced emit_customer_journey_event() but omitted its
-- queue_customer_notification_for_event() call. Order rows therefore created in-app events
-- without creating the email/SMS/WhatsApp outbox records. Restore the call in the final function.

-- Order status confirmations are transactional, not marketing. Keep their email route enabled
-- when a customer disables optional email notifications; hard-bounce/invalid/spam suppression
-- remains enforced by the delivery worker.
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
  IF p_event_type = 'quotation.status' AND lower(coalesce(p_status, '')) NOT IN ('quoted', 'sent', 'accepted', 'rejected') THEN RETURN 0; END IF;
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


CREATE OR REPLACE FUNCTION public.emit_customer_journey_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  cid uuid;
  old_status text;
  new_status text;
  et text;
  entity text := TG_TABLE_NAME;
  eid uuid := NEW.id;
  v_match_count integer := 0;
BEGIN
  IF TG_TABLE_NAME = 'orders' THEN
    cid := NEW.customer_id;
    -- Older/manual order rows may not have customer_id. Resolve only an unambiguous exact
    -- email match; never choose an arbitrary customer when duplicate addresses exist.
    IF cid IS NULL AND nullif(trim(NEW.customer_email), '') IS NOT NULL THEN
      SELECT count(*), (array_agg(c.id))[1]
        INTO v_match_count, cid
        FROM public.customers c
       WHERE lower(trim(c.email)) = lower(trim(NEW.customer_email));
      IF v_match_count <> 1 THEN cid := NULL; END IF;
    END IF;
    new_status := NEW.status;
    et := 'order.status';
  ELSIF TG_TABLE_NAME = 'quotations' THEN
    SELECT count(*), (array_agg(c.id))[1]
      INTO v_match_count, cid
      FROM public.customers c
     WHERE lower(trim(c.email)) = lower(trim(NEW.email));
    IF v_match_count <> 1 THEN cid := NULL; END IF;
    new_status := NEW.status;
    et := 'quotation.status';
  ELSIF TG_TABLE_NAME = 'projects' THEN
    cid := NEW.customer_id;
    new_status := NEW.status;
    et := 'project.status';
  ELSIF TG_TABLE_NAME = 'invoices' THEN
    cid := NEW.customer_id;
    new_status := NEW.status;
    et := 'invoice.status';
  ELSE
    RAISE EXCEPTION 'Unsupported customer journey trigger table: %', TG_TABLE_NAME;
  END IF;

  IF TG_OP = 'UPDATE' THEN old_status := OLD.status; END IF;
  IF TG_OP = 'UPDATE' AND old_status IS NOT DISTINCT FROM new_status THEN RETURN NEW; END IF;

  INSERT INTO public.notification_events(
    event_type, entity_type, entity_id, customer_id, title, message, severity, audience, metadata
  ) VALUES (
    et,
    entity,
    eid,
    cid,
    initcap(replace(entity, '_', ' ')) || ' update',
    CASE WHEN old_status IS NULL
      THEN initcap(replace(entity, '_', ' ')) || ' created.'
      ELSE initcap(replace(entity, '_', ' ')) || ' changed from ' || coalesce(old_status, 'new') || ' to ' || coalesce(new_status, 'updated') || '.'
    END,
    CASE WHEN new_status IN ('cancelled', 'lost') THEN 'warning'
         WHEN new_status IN ('completed', 'paid', 'won') THEN 'success'
         ELSE 'info' END,
    'both',
    jsonb_build_object('old_status', old_status, 'new_status', new_status, 'customer_match_count', v_match_count)
  );

  -- This call is essential: in-app notification_events alone do not send customer email.
  -- queue_customer_notification_for_event applies the canonical rules/preferences, creates
  -- idempotent outbox rows, and records a workflow event in the same database transaction.
  IF cid IS NOT NULL THEN
    PERFORM public.queue_customer_notification_for_event(et, eid, cid, new_status);
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.emit_customer_journey_event() FROM PUBLIC, anon, authenticated;

-- Staff order detail uses this read-only RPC to distinguish queued, provider-accepted,
-- delivered, failed and suppressed communications for this exact order.
CREATE OR REPLACE FUNCTION public.get_order_communication_delivery_360(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
  v_rows jsonb;
BEGIN
  PERFORM private.require_staff_permission('orders', 'select');
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;

  SELECT coalesce(jsonb_agg(
    jsonb_build_object(
      'id', o.id,
      'channel', o.channel,
      'recipient', o.recipient,
      'subject', o.subject,
      'status', o.status,
      'delivery_status', o.delivery_status,
      'attempt_count', o.attempt_count,
      'max_attempts', o.max_attempts,
      'next_attempt_at', o.next_attempt_at,
      'last_attempt_at', o.last_attempt_at,
      'sent_at', o.sent_at,
      'provider', o.provider,
      'provider_message_id', o.provider_message_id,
      'error_message', o.error_message,
      'created_at', o.created_at
    ) ORDER BY o.created_at DESC
  ), '[]'::jsonb)
    INTO v_rows
    FROM public.communication_outbox o
   WHERE o.dedupe_key LIKE 'order.status:' || p_order_id::text || ':%';

  RETURN jsonb_build_object(
    'order_id', p_order_id,
    'order_number', v_order.order_number,
    'customer_email', v_order.customer_email,
    'communications', v_rows,
    'retrieved_at', now()
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_order_communication_delivery_360(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_order_communication_delivery_360(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_order_communication_delivery_360(uuid) IS
  'Staff-only order communication evidence. Provider acceptance is not represented as final delivery.';

-- =====================================================================================================
-- [17/32] 20261107220000_g18_data_governance_privacy_evidence_hardening
-- =====================================================================================================
-- G-18 Data Governance & Privacy: close evidence and access-review integrity gaps.
-- Safe additive hardening; does not execute erasure or alter customer/provider data.
-- (BEGIN; removed: this script runs in one transaction)

CREATE OR REPLACE FUNCTION public.complete_data_subject_request(
  p_request_id uuid, p_status text, p_resolution text, p_evidence_reference text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_user uuid := private.require_staff_permission('customers','update');
  v_evidence text := NULLIF(trim(coalesce(p_evidence_reference,'')), '');
BEGIN
  IF p_status NOT IN ('completed','rejected','cancelled') THEN
    RAISE EXCEPTION 'Completion status required';
  END IF;
  IF length(trim(coalesce(p_resolution,''))) < 5 THEN
    RAISE EXCEPTION 'Resolution is required';
  END IF;
  IF v_evidence IS NULL OR length(v_evidence) < 3 OR length(v_evidence) > 500 THEN
    RAISE EXCEPTION 'A valid evidence reference (3-500 characters) is required before closure';
  END IF;

  UPDATE public.data_subject_requests
     SET status = p_status,
         resolution = trim(p_resolution),
         evidence_reference = v_evidence,
         completed_at = now(),
         updated_at = now()
   WHERE id = p_request_id
     AND status NOT IN ('completed','rejected','cancelled');
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Open data-subject request not found';
  END IF;
  RETURN jsonb_build_object(
    'id', p_request_id, 'status', p_status,
    'completed_at', now(), 'updated_by', v_user,
    'evidence_recorded', true
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_access_review(
  p_reviewed_user_id uuid,
  p_review_due_at timestamptz,
  p_status text DEFAULT 'pending',
  p_role_snapshot jsonb DEFAULT '[]'::jsonb,
  p_findings text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_user uuid := private.require_staff_permission('staff','update');
  v_id uuid;
  v_snapshot jsonb := coalesce(p_role_snapshot, '[]'::jsonb);
  v_findings text := NULLIF(trim(coalesce(p_findings,'')), '');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.staff_profiles WHERE user_id = p_reviewed_user_id) THEN
    RAISE EXCEPTION 'Staff member not found';
  END IF;
  IF p_reviewed_user_id = v_user THEN
    RAISE EXCEPTION 'Independent access review is required; reviewers cannot review themselves';
  END IF;
  IF p_status NOT IN ('pending','approved','changes_required','revoked') THEN
    RAISE EXCEPTION 'Invalid access review status';
  END IF;
  IF p_review_due_at IS NULL OR p_review_due_at < now() THEN
    RAISE EXCEPTION 'Review due date must not be in the past';
  END IF;
  IF jsonb_typeof(v_snapshot) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Role snapshot must be a JSON array';
  END IF;
  IF jsonb_array_length(v_snapshot) > 100 THEN
    RAISE EXCEPTION 'Role snapshot must contain at most 100 entries';
  END IF;
  IF p_status <> 'pending' AND jsonb_array_length(v_snapshot) = 0 THEN
    RAISE EXCEPTION 'A role snapshot is required to complete an access review';
  END IF;
  IF p_status IN ('changes_required','revoked') AND v_findings IS NULL THEN
    RAISE EXCEPTION 'Findings are required when access changes or revocation are required';
  END IF;

  INSERT INTO public.access_reviews(
    reviewed_user_id, reviewer_id, review_due_at, status,
    role_snapshot, findings, completed_at
  )
  VALUES (
    p_reviewed_user_id, v_user, p_review_due_at, p_status,
    v_snapshot, v_findings,
    CASE WHEN p_status = 'pending' THEN NULL ELSE now() END
  )
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('id',v_id,'status',p_status,'reviewer_id',v_user);
END;
$$;

REVOKE ALL ON FUNCTION public.complete_data_subject_request(uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_data_subject_request(uuid,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.record_access_review(uuid,timestamptz,text,jsonb,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_access_review(uuid,timestamptz,text,jsonb,text) TO authenticated;

COMMENT ON FUNCTION public.complete_data_subject_request(uuid,text,text,text)
IS 'Closes an open data-subject request only with an explicit outcome and durable evidence reference; does not itself erase or export data.';
COMMENT ON FUNCTION public.record_access_review(uuid,timestamptz,text,jsonb,text)
IS 'Records an independently reviewed staff access snapshot; does not itself change roles or permissions.';

-- (COMMIT; removed: this script runs in one transaction)

-- =====================================================================================================
-- [18/32] 20261107230000_g19_hse_site_safety_integrity
-- =====================================================================================================
-- G-19 HSE operational integrity hardening.
-- Additive constraints to existing HSE RPC workflow; no site records are changed.
-- (BEGIN; removed: this script runs in one transaction)

CREATE OR REPLACE FUNCTION public.create_hse_site_event_360(
 p_control_id uuid,p_event_type text,p_severity text,p_description text,p_immediate_control text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_id uuid;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.hse_site_controls_360 WHERE id=p_control_id AND status='active') THEN
   RAISE EXCEPTION 'Active HSE site control not found';
 END IF;
 IF p_event_type NOT IN ('hazard','near_miss','incident','observation','toolbox_talk') THEN RAISE EXCEPTION 'Invalid event type'; END IF;
 IF p_severity NOT IN ('low','medium','high','critical') THEN RAISE EXCEPTION 'Invalid severity'; END IF;
 IF length(trim(coalesce(p_description,'')))<5 THEN RAISE EXCEPTION 'Description is required'; END IF;
 IF (p_event_type='incident' OR p_severity IN ('high','critical'))
    AND length(trim(coalesce(p_immediate_control,'')))<5 THEN
   RAISE EXCEPTION 'Immediate safety control (minimum 5 characters) is required for incidents and high/critical events';
 END IF;
 INSERT INTO public.hse_site_events_360(control_id,event_type,severity,description,reported_by,immediate_control,status)
 VALUES(p_control_id,p_event_type,p_severity,trim(p_description),v_actor,nullif(trim(coalesce(p_immediate_control,'')),''),CASE WHEN p_event_type='toolbox_talk' THEN 'resolved' ELSE 'open' END)
 RETURNING id INTO v_id;
 RETURN jsonb_build_object('id',v_id,'status',(SELECT status FROM public.hse_site_events_360 WHERE id=v_id));
END; $$;

CREATE OR REPLACE FUNCTION public.update_hse_event_360(
 p_event_id uuid,p_status text,p_immediate_control text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_event public.hse_site_events_360%rowtype;
BEGIN
 IF p_status NOT IN ('open','investigating','controlled','resolved','closed') THEN RAISE EXCEPTION 'Invalid HSE event status'; END IF;
 SELECT * INTO v_event FROM public.hse_site_events_360 WHERE id=p_event_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'HSE event not found'; END IF;
 IF v_event.status IN ('resolved','closed') AND p_status NOT IN (v_event.status) THEN
   RAISE EXCEPTION 'Resolved or closed HSE events cannot be reopened or downgraded';
 END IF;
 IF (v_event.event_type='incident' OR v_event.severity IN ('high','critical'))
    AND p_status IN ('controlled','resolved','closed')
    AND length(trim(coalesce(p_immediate_control,v_event.immediate_control,'')))<5 THEN
   RAISE EXCEPTION 'Immediate safety control evidence is required before advancing this event';
 END IF;
 IF p_status='closed' AND EXISTS(
   SELECT 1 FROM public.hse_corrective_actions_360
   WHERE event_id=p_event_id AND status NOT IN ('verified','closed')
 ) THEN RAISE EXCEPTION 'All HSE corrective actions must be verified or closed before event closure'; END IF;
 UPDATE public.hse_site_events_360
 SET status=p_status,
     immediate_control=CASE WHEN p_immediate_control IS NOT NULL THEN nullif(trim(p_immediate_control),'') ELSE immediate_control END,
     closed_at=CASE WHEN p_status='closed' THEN coalesce(closed_at,now()) ELSE closed_at END
 WHERE id=p_event_id;
 RETURN jsonb_build_object('id',p_event_id,'status',p_status,'actor',v_actor);
END; $$;

CREATE OR REPLACE FUNCTION public.update_hse_corrective_action_360(
 p_action_id uuid,p_status text,p_verification_notes text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_action public.hse_corrective_actions_360%rowtype;
BEGIN
 IF p_status NOT IN ('open','in_progress','blocked','completed','verified','closed') THEN RAISE EXCEPTION 'Invalid corrective action status'; END IF;
 SELECT * INTO v_action FROM public.hse_corrective_actions_360 WHERE id=p_action_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'HSE corrective action not found'; END IF;
 IF v_action.status IN ('verified','closed') AND p_status NOT IN (v_action.status) THEN
   RAISE EXCEPTION 'Verified or closed corrective actions cannot be reopened or downgraded';
 END IF;
 IF p_status='verified' AND v_action.status<>'completed' THEN
   RAISE EXCEPTION 'Corrective action must be completed before independent verification';
 END IF;
 IF p_status='closed' AND v_action.status<>'verified' THEN
   RAISE EXCEPTION 'Corrective action must be verified before closure';
 END IF;
 IF p_status IN ('verified','closed') AND length(trim(coalesce(p_verification_notes,'')))<10 THEN
   RAISE EXCEPTION 'Verification notes are required';
 END IF;
 UPDATE public.hse_corrective_actions_360
 SET status=p_status,
     completed_at=CASE WHEN p_status IN ('completed','verified','closed') THEN coalesce(completed_at,now()) ELSE completed_at END,
     verified_by=CASE WHEN p_status IN ('verified','closed') THEN v_actor ELSE verified_by END,
     verified_at=CASE WHEN p_status IN ('verified','closed') THEN coalesce(verified_at,now()) ELSE verified_at END,
     verification_notes=CASE WHEN p_verification_notes IS NOT NULL THEN trim(p_verification_notes) ELSE verification_notes END
 WHERE id=p_action_id;
 RETURN jsonb_build_object('id',p_action_id,'status',p_status,'actor',v_actor);
END; $$;

COMMENT ON FUNCTION public.create_hse_site_event_360(uuid,text,text,text,text)
IS 'Records HSE events; incidents and high/critical events require an immediate-control record.';
COMMENT ON FUNCTION public.update_hse_event_360(uuid,text,text)
IS 'Prevents reopening resolved/closed events and requires immediate-control evidence before high-risk event progression.';
COMMENT ON FUNCTION public.update_hse_corrective_action_360(uuid,text,text)
IS 'Enforces completed -> independently verified -> closed; verified/closed actions cannot be reopened.';

-- (COMMIT; removed: this script runs in one transaction)

-- =====================================================================================================
-- [19/32] 20261107240000_g20_data_subject_identity_verification
-- =====================================================================================================
-- G-20 privacy request handling: persist identity-verification evidence and
-- prevent a request from being marked completed before verification.
-- (BEGIN; removed: this script runs in one transaction)

ALTER TABLE public.data_subject_requests
  ADD COLUMN IF NOT EXISTS identity_verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS identity_verification_reference text;

ALTER TABLE public.data_subject_requests
  DROP CONSTRAINT IF EXISTS data_subject_request_identity_evidence_check;
ALTER TABLE public.data_subject_requests
  ADD CONSTRAINT data_subject_request_identity_evidence_check
  CHECK (
    (identity_verified_at IS NULL AND identity_verification_reference IS NULL)
    OR
    (identity_verified_at IS NOT NULL AND length(trim(identity_verification_reference)) BETWEEN 3 AND 500)
  );

CREATE OR REPLACE FUNCTION public.verify_data_subject_request(
  p_request_id uuid,
  p_identity_verification_reference text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_user uuid := private.require_staff_permission('customers','update');
  v_reference text := NULLIF(trim(coalesce(p_identity_verification_reference,'')), '');
BEGIN
  IF v_reference IS NULL OR length(v_reference) < 3 OR length(v_reference) > 500 THEN
    RAISE EXCEPTION 'A valid identity-verification evidence reference (3-500 characters) is required';
  END IF;

  UPDATE public.data_subject_requests
     SET status = 'verifying',
         identity_verified_at = now(),
         identity_verification_reference = v_reference,
         updated_at = now()
   WHERE id = p_request_id
     AND status IN ('received','verifying','in_progress')
     AND identity_verified_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Open, not-yet-verified data-subject request not found';
  END IF;

  RETURN jsonb_build_object(
    'id', p_request_id,
    'status', 'verifying',
    'identity_verified', true,
    'verified_at', now(),
    'verified_by', v_user
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_data_subject_request(
  p_request_id uuid, p_status text, p_resolution text, p_evidence_reference text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_user uuid := private.require_staff_permission('customers','update');
  v_evidence text := NULLIF(trim(coalesce(p_evidence_reference,'')), '');
  v_identity_verified_at timestamptz;
BEGIN
  IF p_status NOT IN ('completed','rejected','cancelled') THEN
    RAISE EXCEPTION 'Completion status required';
  END IF;
  IF length(trim(coalesce(p_resolution,''))) < 5 THEN
    RAISE EXCEPTION 'Resolution is required';
  END IF;
  IF v_evidence IS NULL OR length(v_evidence) < 3 OR length(v_evidence) > 500 THEN
    RAISE EXCEPTION 'A valid evidence reference (3-500 characters) is required before closure';
  END IF;

  SELECT identity_verified_at INTO v_identity_verified_at
    FROM public.data_subject_requests
   WHERE id = p_request_id
     AND status NOT IN ('completed','rejected','cancelled')
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Open data-subject request not found';
  END IF;
  IF p_status = 'completed' AND v_identity_verified_at IS NULL THEN
    RAISE EXCEPTION 'Identity verification is required before completing a data-subject request';
  END IF;

  UPDATE public.data_subject_requests
     SET status = p_status,
         resolution = trim(p_resolution),
         evidence_reference = v_evidence,
         completed_at = now(),
         updated_at = now()
   WHERE id = p_request_id;

  RETURN jsonb_build_object(
    'id', p_request_id, 'status', p_status,
    'completed_at', now(), 'updated_by', v_user,
    'evidence_recorded', true,
    'identity_verified', v_identity_verified_at IS NOT NULL
  );
END;
$$;

REVOKE ALL ON FUNCTION public.verify_data_subject_request(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_data_subject_request(uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.complete_data_subject_request(uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_data_subject_request(uuid,text,text,text) TO authenticated;

COMMENT ON COLUMN public.data_subject_requests.identity_verification_reference IS
  'Reference to a protected identity-verification record; do not store identity documents or personal data in this field.';
COMMENT ON FUNCTION public.verify_data_subject_request(uuid,text) IS
  'Records staff-confirmed identity verification evidence for an open data-subject request; does not itself disclose, correct, restrict or erase customer data.';
COMMENT ON FUNCTION public.complete_data_subject_request(uuid,text,text,text) IS
  'Closes an open data-subject request with resolution and evidence; successful completion requires prior identity verification; does not itself execute data export, correction, restriction or erasure.';

CREATE OR REPLACE FUNCTION public.get_data_governance_360()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER STABLE
SET search_path = public, private AS $$
DECLARE
  v_user uuid := private.require_staff_permission('reports','select');
  v_metrics jsonb;
  v_policies jsonb;
  v_requests jsonb;
  v_reviews jsonb;
BEGIN
  SELECT jsonb_build_object(
    'policies',count(*),
    'restricted',count(*) FILTER (WHERE classification='restricted'),
    'needs_review',count(*) FILTER (WHERE status='needs_review' OR (next_review_at IS NOT NULL AND next_review_at < now())),
    'overdue_requests',(SELECT count(*) FROM public.data_subject_requests dr WHERE dr.status NOT IN ('completed','rejected','cancelled') AND dr.due_at < now()),
    'open_requests',(SELECT count(*) FROM public.data_subject_requests dr WHERE dr.status NOT IN ('completed','rejected','cancelled')),
    'overdue_access_reviews',(SELECT count(*) FROM public.access_reviews ar WHERE ar.status='pending' AND ar.review_due_at < now()),
    'completed_access_reviews_90d',(SELECT count(*) FROM public.access_reviews ar WHERE ar.status <> 'pending' AND ar.completed_at >= now()-interval '90 days')
  ) INTO v_metrics FROM public.data_governance_policies;

  SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id,'domain',p.domain,'classification',p.classification,'title',p.title,'owner_id',p.owner_id,'retention_days',p.retention_days,'status',p.status,'next_review_at',p.next_review_at) ORDER BY CASE p.classification WHEN 'restricted' THEN 1 WHEN 'confidential' THEN 2 WHEN 'internal' THEN 3 ELSE 4 END,p.next_review_at NULLS LAST,p.title),'[]'::jsonb)
    INTO v_policies FROM public.data_governance_policies p WHERE p.status <> 'retired';

  SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'customer_id',r.customer_id,'request_type',r.request_type,'status',r.status,'received_at',r.received_at,'due_at',r.due_at,'completed_at',r.completed_at,'resolution',r.resolution,'identity_verified_at',r.identity_verified_at) ORDER BY r.due_at),'[]'::jsonb)
    INTO v_requests FROM public.data_subject_requests r WHERE r.status NOT IN ('completed','rejected','cancelled');

  SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.id,'reviewed_user_id',a.reviewed_user_id,'review_due_at',a.review_due_at,'status',a.status,'completed_at',a.completed_at,'findings',a.findings) ORDER BY a.review_due_at),'[]'::jsonb)
    INTO v_reviews FROM public.access_reviews a WHERE a.status='pending';

  RETURN jsonb_build_object('generated_at',now(),'viewer',v_user,'metrics',v_metrics,'policies',v_policies,'open_requests',v_requests,'pending_access_reviews',v_reviews);
END;
$$;

REVOKE ALL ON FUNCTION public.get_data_governance_360() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_data_governance_360() TO authenticated;
COMMENT ON FUNCTION public.get_data_governance_360() IS
  'Staff-only governance snapshot; exposes identity-verification timestamp but not the protected evidence reference.';
-- (COMMIT; removed: this script runs in one transaction)

-- =====================================================================================================
-- [20/32] 20261110130000_g19_hse_transition_and_independent_verification
-- =====================================================================================================
-- G-19 follow-up: enforce sequential HSE event/action transitions and independent verification.
-- Additive, transactional, and limited to HSE RPC behavior; no live site records are rewritten.
-- (BEGIN; removed: this script runs in one transaction)


CREATE OR REPLACE FUNCTION public.create_hse_site_control_360(
 p_project_id uuid,p_title text,p_site_name text,p_risk_level text DEFAULT 'medium',p_responsible_id uuid DEFAULT NULL,
 p_induction_required boolean DEFAULT true,p_ppe_required text DEFAULT NULL,p_emergency_notes text DEFAULT NULL,p_review_due_at timestamptz DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_id uuid;
BEGIN
 IF p_risk_level NOT IN ('low','medium','high','critical') THEN RAISE EXCEPTION 'Invalid risk level'; END IF;
 IF length(trim(coalesce(p_title,'')))<3 OR length(trim(coalesce(p_site_name,'')))<2 THEN RAISE EXCEPTION 'Title and site name are required'; END IF;
 IF p_responsible_id IS NULL THEN RAISE EXCEPTION 'A responsible site safety owner is required'; END IF;
 IF length(trim(coalesce(p_ppe_required,'')))<3 THEN RAISE EXCEPTION 'PPE requirements or a documented not-applicable reason are required'; END IF;
 IF length(trim(coalesce(p_emergency_notes,'')))<5 THEN RAISE EXCEPTION 'Emergency arrangements are required'; END IF;
 IF p_review_due_at IS NULL OR p_review_due_at<=now() THEN RAISE EXCEPTION 'A future safety review date is required'; END IF;
 INSERT INTO public.hse_site_controls_360(project_id,title,site_name,risk_level,responsible_id,induction_required,ppe_required,emergency_notes,review_due_at)
 VALUES(p_project_id,trim(p_title),trim(p_site_name),p_risk_level,p_responsible_id,coalesce(p_induction_required,true),trim(p_ppe_required),trim(p_emergency_notes),p_review_due_at)
 RETURNING id INTO v_id;
 RETURN jsonb_build_object('id',v_id,'status','active','actor',v_actor);
END; $$;

CREATE OR REPLACE FUNCTION public.create_hse_corrective_action_360(
 p_event_id uuid,p_action_plan text,p_owner_id uuid DEFAULT NULL,p_due_at timestamptz DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_event public.hse_site_events_360%rowtype; v_id uuid;
BEGIN
 SELECT * INTO v_event FROM public.hse_site_events_360 WHERE id=p_event_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'HSE event not found'; END IF;
 IF v_event.status IN ('resolved','closed') THEN RAISE EXCEPTION 'Corrective actions cannot be added after an HSE event is resolved'; END IF;
 IF length(trim(coalesce(p_action_plan,'')))<10 THEN RAISE EXCEPTION 'Action plan is required'; END IF;
 IF p_owner_id IS NULL THEN RAISE EXCEPTION 'A responsible owner is required for every corrective action'; END IF;
 IF p_due_at IS NULL THEN RAISE EXCEPTION 'A due date is required for every corrective action'; END IF;
 INSERT INTO public.hse_corrective_actions_360(event_id,action_plan,owner_id,due_at)
 VALUES(p_event_id,trim(p_action_plan),p_owner_id,p_due_at) RETURNING id INTO v_id;
 IF v_event.status='open' THEN UPDATE public.hse_site_events_360 SET status='investigating' WHERE id=p_event_id; END IF;
 RETURN jsonb_build_object('id',v_id,'status','open','actor',v_actor);
END; $$;

CREATE OR REPLACE FUNCTION public.update_hse_event_360(
 p_event_id uuid,p_status text,p_immediate_control text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_event public.hse_site_events_360%rowtype;
BEGIN
 IF p_status NOT IN ('open','investigating','controlled','resolved','closed') THEN RAISE EXCEPTION 'Invalid HSE event status'; END IF;
 SELECT * INTO v_event FROM public.hse_site_events_360 WHERE id=p_event_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'HSE event not found'; END IF;
 IF v_event.status='closed' AND p_status<>'closed' THEN RAISE EXCEPTION 'Closed HSE events cannot be reopened or downgraded'; END IF;
 IF p_status<>v_event.status AND NOT (
   (v_event.status='open' AND p_status='investigating') OR
   (v_event.status='investigating' AND p_status='controlled') OR
   (v_event.status='controlled' AND p_status='resolved') OR
   (v_event.status='resolved' AND p_status='closed')
 ) THEN RAISE EXCEPTION 'Invalid HSE event transition: % -> %',v_event.status,p_status; END IF;
 IF (v_event.event_type='incident' OR v_event.severity IN ('high','critical'))
    AND p_status IN ('controlled','resolved','closed')
    AND length(trim(coalesce(p_immediate_control,v_event.immediate_control,'')))<5 THEN
   RAISE EXCEPTION 'Immediate safety control evidence is required before advancing this event';
 END IF;
 IF p_status='closed' AND EXISTS (
   SELECT 1 FROM public.hse_corrective_actions_360 WHERE event_id=p_event_id AND status<>'closed'
 ) THEN RAISE EXCEPTION 'All HSE corrective actions must be closed before event closure'; END IF;
 UPDATE public.hse_site_events_360
 SET status=p_status,
     immediate_control=CASE WHEN p_immediate_control IS NOT NULL THEN nullif(trim(p_immediate_control),'') ELSE immediate_control END,
     closed_at=CASE WHEN p_status='closed' THEN coalesce(closed_at,now()) ELSE closed_at END
 WHERE id=p_event_id;
 RETURN jsonb_build_object('id',p_event_id,'status',p_status,'actor',v_actor);
END; $$;

CREATE OR REPLACE FUNCTION public.update_hse_corrective_action_360(
 p_action_id uuid,p_status text,p_verification_notes text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_action public.hse_corrective_actions_360%rowtype;
BEGIN
 IF p_status NOT IN ('open','in_progress','blocked','completed','verified','closed') THEN RAISE EXCEPTION 'Invalid corrective action status'; END IF;
 SELECT * INTO v_action FROM public.hse_corrective_actions_360 WHERE id=p_action_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'HSE corrective action not found'; END IF;
 IF v_action.status='closed' AND p_status<>'closed' THEN RAISE EXCEPTION 'Closed corrective actions cannot be reopened or downgraded'; END IF;
 IF p_status<>v_action.status AND NOT (
   (v_action.status='open' AND p_status='in_progress') OR
   (v_action.status='in_progress' AND p_status IN ('blocked','completed')) OR
   (v_action.status='blocked' AND p_status='in_progress') OR
   (v_action.status='completed' AND p_status IN ('in_progress','verified')) OR
   (v_action.status='verified' AND p_status='closed')
 ) THEN RAISE EXCEPTION 'Invalid corrective action transition: % -> %',v_action.status,p_status; END IF;
 IF p_status='verified' THEN
   IF v_action.owner_id IS NULL THEN RAISE EXCEPTION 'Corrective action must have an owner before independent verification'; END IF;
   IF v_action.owner_id=v_actor THEN RAISE EXCEPTION 'Corrective action owner cannot independently verify their own work'; END IF;
   IF length(trim(coalesce(p_verification_notes,'')))<10 THEN RAISE EXCEPTION 'Verification notes are required'; END IF;
 END IF;
 IF p_status='closed' AND length(trim(coalesce(p_verification_notes,v_action.verification_notes,'')))<10 THEN
   RAISE EXCEPTION 'Verification notes are required before closure';
 END IF;
 UPDATE public.hse_corrective_actions_360
 SET status=p_status,
     completed_at=CASE WHEN p_status IN ('completed','verified','closed') THEN coalesce(completed_at,now()) ELSE completed_at END,
     verified_by=CASE WHEN p_status='verified' THEN v_actor ELSE verified_by END,
     verified_at=CASE WHEN p_status='verified' THEN now() ELSE verified_at END,
     verification_notes=CASE WHEN p_verification_notes IS NOT NULL THEN trim(p_verification_notes) ELSE verification_notes END
 WHERE id=p_action_id;
 RETURN jsonb_build_object('id',p_action_id,'status',p_status,'actor',v_actor);
END; $$;

COMMENT ON FUNCTION public.create_hse_site_control_360(uuid,text,text,text,uuid,boolean,text,text,timestamptz)
IS 'Requires a named safety owner, documented PPE requirements, emergency arrangements and a future review date.';
COMMENT ON FUNCTION public.create_hse_corrective_action_360(uuid,text,uuid,timestamptz)
IS 'Requires accountable owner and due date; locks the parent event and rejects actions after resolution.';
COMMENT ON FUNCTION public.update_hse_event_360(uuid,text,text)
IS 'Enforces sequential event progression, allows resolved-to-closed, and requires all corrective actions closed.';
COMMENT ON FUNCTION public.update_hse_corrective_action_360(uuid,text,text)
IS 'Enforces sequential action progression and independent verification by staff other than the assigned owner.';

-- (COMMIT; removed: this script runs in one transaction)

-- =====================================================================================================
-- [21/32] 20261110140000_g19_hse_dashboard_evidence_and_owner_validation
-- =====================================================================================================
-- G-19 follow-up: expose recorded safety evidence in the admin snapshot and validate accountable staff.
-- Additive RPC hardening only; no existing site, event, or action records are rewritten.
-- (BEGIN; removed: this script runs in one transaction)

CREATE OR REPLACE FUNCTION public.create_hse_site_control_360(
 p_project_id uuid,p_title text,p_site_name text,p_risk_level text DEFAULT 'medium',p_responsible_id uuid DEFAULT NULL,
 p_induction_required boolean DEFAULT true,p_ppe_required text DEFAULT NULL,p_emergency_notes text DEFAULT NULL,p_review_due_at timestamptz DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_id uuid;
BEGIN
 IF p_risk_level NOT IN ('low','medium','high','critical') THEN RAISE EXCEPTION 'Invalid risk level'; END IF;
 IF length(trim(coalesce(p_title,'')))<3 OR length(trim(coalesce(p_site_name,'')))<2 THEN RAISE EXCEPTION 'Title and site name are required'; END IF;
 IF p_project_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.projects WHERE id=p_project_id) THEN RAISE EXCEPTION 'Project not found'; END IF;
 IF p_responsible_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.staff_profiles WHERE user_id=p_responsible_id AND is_active=true) THEN RAISE EXCEPTION 'An active staff member must be assigned as responsible site safety owner'; END IF;
 IF length(trim(coalesce(p_ppe_required,'')))<3 THEN RAISE EXCEPTION 'PPE requirements or a documented not-applicable reason are required'; END IF;
 IF length(trim(coalesce(p_emergency_notes,'')))<5 THEN RAISE EXCEPTION 'Emergency arrangements are required'; END IF;
 IF p_review_due_at IS NULL OR p_review_due_at<=now() THEN RAISE EXCEPTION 'A future safety review date is required'; END IF;
 INSERT INTO public.hse_site_controls_360(project_id,title,site_name,risk_level,responsible_id,induction_required,ppe_required,emergency_notes,review_due_at)
 VALUES(p_project_id,trim(p_title),trim(p_site_name),p_risk_level,p_responsible_id,coalesce(p_induction_required,true),trim(p_ppe_required),trim(p_emergency_notes),p_review_due_at)
 RETURNING id INTO v_id;
 RETURN jsonb_build_object('id',v_id,'status','active','actor',v_actor);
END; $$;

CREATE OR REPLACE FUNCTION public.create_hse_corrective_action_360(
 p_event_id uuid,p_action_plan text,p_owner_id uuid DEFAULT NULL,p_due_at timestamptz DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','update'); v_event public.hse_site_events_360%rowtype; v_id uuid;
BEGIN
 SELECT * INTO v_event FROM public.hse_site_events_360 WHERE id=p_event_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'HSE event not found'; END IF;
 IF v_event.status IN ('resolved','closed') THEN RAISE EXCEPTION 'Corrective actions cannot be added after an HSE event is resolved'; END IF;
 IF length(trim(coalesce(p_action_plan,'')))<10 THEN RAISE EXCEPTION 'Action plan is required'; END IF;
 IF p_owner_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.staff_profiles WHERE user_id=p_owner_id AND is_active=true) THEN RAISE EXCEPTION 'An active staff member must own every corrective action'; END IF;
 IF p_due_at IS NULL OR p_due_at<=now() THEN RAISE EXCEPTION 'A future due date is required for every corrective action'; END IF;
 INSERT INTO public.hse_corrective_actions_360(event_id,action_plan,owner_id,due_at)
 VALUES(p_event_id,trim(p_action_plan),p_owner_id,p_due_at) RETURNING id INTO v_id;
 IF v_event.status='open' THEN UPDATE public.hse_site_events_360 SET status='investigating' WHERE id=p_event_id; END IF;
 RETURN jsonb_build_object('id',v_id,'status','open','actor',v_actor);
END; $$;

CREATE OR REPLACE FUNCTION public.get_hse_site_compliance_360()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path=public,private AS $$
DECLARE v_actor uuid := private.require_staff_permission('projects','select');
BEGIN
 RETURN jsonb_build_object(
  'generated_at',now(),'viewer',v_actor,
  'metrics',jsonb_build_object(
   'sites_total',(SELECT count(*) FROM public.hse_site_controls_360),
   'high_risk_sites',(SELECT count(*) FROM public.hse_site_controls_360 WHERE risk_level IN ('high','critical') AND status='active'),
   'open_events',(SELECT count(*) FROM public.hse_site_events_360 WHERE status NOT IN ('resolved','closed')),
   'critical_events',(SELECT count(*) FROM public.hse_site_events_360 WHERE severity='critical' AND status NOT IN ('resolved','closed')),
   'overdue_actions',(SELECT count(*) FROM public.hse_corrective_actions_360 WHERE status NOT IN ('verified','closed') AND due_at IS NOT NULL AND due_at<now()),
   'review_due_sites',(SELECT count(*) FROM public.hse_site_controls_360 WHERE status='active' AND review_due_at IS NOT NULL AND review_due_at<=now()+interval '30 days')
  ),
  'sites',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.created_at DESC),'[]'::jsonb) FROM (
    SELECT c.id,c.created_at,c.project_id,c.title,c.site_name,c.risk_level,c.status,c.responsible_id,sp.display_name responsible_name,
           c.induction_required,c.ppe_required,c.emergency_notes,c.review_due_at
    FROM public.hse_site_controls_360 c LEFT JOIN public.staff_profiles sp ON sp.user_id=c.responsible_id
    ORDER BY c.created_at DESC LIMIT 50
  ) x),
  'events',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.occurred_at DESC),'[]'::jsonb) FROM (
    SELECT e.id,e.control_id,e.event_type,e.severity,e.description,e.immediate_control,e.reported_by,e.status,e.occurred_at,
           c.site_name,c.title control_title
    FROM public.hse_site_events_360 e JOIN public.hse_site_controls_360 c ON c.id=e.control_id
    WHERE e.status<>'closed' ORDER BY e.occurred_at DESC LIMIT 100
  ) x),
  'actions',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.due_at NULLS LAST,x.created_at DESC),'[]'::jsonb) FROM (
    SELECT a.id,a.created_at,a.event_id,a.action_plan,a.owner_id,owner.display_name owner_name,a.due_at,a.status,
           a.verified_by,verifier.display_name verifier_name,a.verified_at,a.verification_notes,e.description event_description
    FROM public.hse_corrective_actions_360 a JOIN public.hse_site_events_360 e ON e.id=a.event_id
    LEFT JOIN public.staff_profiles owner ON owner.user_id=a.owner_id
    LEFT JOIN public.staff_profiles verifier ON verifier.user_id=a.verified_by
    WHERE a.status<>'closed' ORDER BY a.due_at NULLS LAST,a.created_at DESC LIMIT 100
  ) x)
 );
END; $$;

COMMENT ON FUNCTION public.get_hse_site_compliance_360()
IS 'Returns HSE site ownership, emergency/PPE readiness, immediate-control evidence, corrective-action ownership and independent verification evidence to authorized staff.';

REVOKE ALL ON FUNCTION public.create_hse_site_control_360(uuid,text,text,text,uuid,boolean,text,text,timestamptz) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.create_hse_corrective_action_360(uuid,text,uuid,timestamptz) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_hse_site_compliance_360() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_hse_site_control_360(uuid,text,text,text,uuid,boolean,text,text,timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_hse_corrective_action_360(uuid,text,uuid,timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hse_site_compliance_360() TO authenticated;

-- (COMMIT; removed: this script runs in one transaction)

-- =====================================================================================================
-- [22/32] 20261112090000_payment_attempt_expiry_scheduler
-- =====================================================================================================
-- Schedule expiry of stale online payment attempts.
-- Previously expire_stale_payment_attempts_360 existed but nothing called it, so M-Pesa/card attempts whose
-- provider callback never arrived stayed "pending" forever. The old body also failed bank transfers after
-- 30 minutes even though they are confirmed manually within ~72 hours, so bank transfers are now excluded.
-- A late successful provider callback is still reconciled afterwards (apply_customer_payment_provider_event
-- accepts success on a failed transaction), so expiring here never loses a real payment.

CREATE OR REPLACE FUNCTION public.expire_stale_payment_attempts_360(p_age_minutes integer DEFAULT 30)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_attempts integer; v_transactions integer;
BEGIN
  IF p_age_minutes < 1 OR p_age_minutes > 1440 THEN RAISE EXCEPTION 'Invalid expiry window'; END IF;

  WITH stale AS (
    SELECT a.id AS attempt_id, t.id AS transaction_id
    FROM public.payment_attempts a
    JOIN public.payment_transactions t ON t.id = a.payment_transaction_id
    WHERE a.status IN ('initiated','pending')
      AND t.status = 'pending'
      AND coalesce(t.method, '') <> 'bank_transfer'
      AND a.created_at < now() - make_interval(mins => p_age_minutes)
      -- never expire while the provider checkout window (plus a 15 minute grace for slow callbacks) is open
      AND coalesce(t.checkout_expires_at, a.created_at) + interval '15 minutes' < now()
    FOR UPDATE OF a, t SKIP LOCKED
  ), expired_attempts AS (
    UPDATE public.payment_attempts a
    SET status = 'expired', failure_reason = 'Payment attempt expired without a final provider result', updated_at = now()
    FROM stale s WHERE a.id = s.attempt_id
    RETURNING a.id
  ), expired_transactions AS (
    UPDATE public.payment_transactions t
    SET status = 'failed', failure_reason = 'Payment attempt expired without a final provider result',
        completed_at = now(), updated_at = now()
    FROM stale s WHERE t.id = s.transaction_id
    RETURNING t.id
  )
  SELECT (SELECT count(*) FROM expired_attempts), (SELECT count(*) FROM expired_transactions)
  INTO v_attempts, v_transactions;

  RETURN jsonb_build_object('success', true, 'expired_attempts', v_attempts, 'expired_transactions', v_transactions);
END; $function$;
REVOKE ALL ON FUNCTION public.expire_stale_payment_attempts_360(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.expire_stale_payment_attempts_360(integer) TO service_role;

-- Allow the new job through the worker boundary (same body as 20261104100000 plus the new job key).
CREATE OR REPLACE FUNCTION public.start_automation_job(p_job_key text, p_lock_seconds integer DEFAULT 300, p_trigger_source text DEFAULT 'scheduler'::text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private'
AS $function$
DECLARE
  v_now timestamptz:=now(); v_lock public.automation_job_locks%ROWTYPE; v_run_id uuid;
  v_lock_seconds integer:=greatest(30,least(coalesce(p_lock_seconds,300),3600));
  v_job text:=lower(trim(coalesce(p_job_key,'')));
BEGIN
  IF auth.role()<>'service_role' THEN RAISE EXCEPTION 'Automation worker boundary is service-role only'; END IF;
  IF v_job NOT IN ('deliver_communications','expire_inventory_reservations','reconcile_payment_provider_events','reconcile_communications','invoice_reminders','expire_payment_attempts') THEN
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
 ('expire_payment_attempts', 'Expire stale payments', 'Closes M-Pesa and card payment attempts that never received a final result so customers can retry. Bank transfers are left for manual confirmation.', '*/10 * * * *')
ON CONFLICT (job_key) DO NOTHING;

SELECT private.ensure_automation_schedule();

-- =====================================================================================================
-- [23/32] 20261114100000_staff_update_order_delivery_address
-- =====================================================================================================
-- Staff had no way to set or correct an order's delivery address. Orders converted from quotations are created
-- without one, so the fulfilment readiness check ("Delivery address is missing") and dispatch could never succeed.
-- This RPC lets authorised staff set it. It only changes the address: delivery zone, charge and totals stay as priced.

CREATE OR REPLACE FUNCTION public.update_order_delivery_address(p_order_id uuid, p_delivery_address text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user uuid;
  v_order public.orders%ROWTYPE;
  v_address text := NULLIF(trim(coalesce(p_delivery_address, '')), '');
  v_delivery record;
BEGIN
  v_user := private.require_staff_permission('orders', 'update');
  IF v_address IS NULL OR length(v_address) < 5 THEN RAISE EXCEPTION 'Enter a delivery address of at least 5 characters'; END IF;
  IF length(v_address) > 500 THEN RAISE EXCEPTION 'Delivery address is too long'; END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
  IF v_order.status IN ('completed', 'cancelled') THEN RAISE EXCEPTION 'The delivery address of a completed or cancelled order cannot be changed'; END IF;
  IF EXISTS (SELECT 1 FROM public.deliveries d WHERE d.order_id = p_order_id AND d.status IN ('dispatched', 'in_transit', 'delivered')) THEN
    RAISE EXCEPTION 'The delivery has already left the warehouse; record a delivery exception instead of changing the address';
  END IF;
  IF v_order.delivery_address IS NOT DISTINCT FROM v_address THEN
    RETURN jsonb_build_object('success', true, 'order_id', p_order_id, 'delivery_address', v_address, 'idempotent_replay', true);
  END IF;

  UPDATE public.orders SET delivery_address = v_address, updated_at = now() WHERE id = p_order_id;

  -- Keep any not-yet-dispatched delivery in step with the order and leave an audit trail.
  FOR v_delivery IN
    SELECT id, status FROM public.deliveries
    WHERE order_id = p_order_id AND status NOT IN ('cancelled', 'delivered', 'failed')
    FOR UPDATE
  LOOP
    UPDATE public.deliveries SET delivery_address = v_address, updated_at = now() WHERE id = v_delivery.id;
    INSERT INTO public.delivery_events(delivery_id, order_id, event_type, from_status, to_status, note, created_by)
    VALUES (v_delivery.id, p_order_id, 'updated', v_delivery.status, v_delivery.status, 'Delivery address updated by staff', v_user);
  END LOOP;

  RETURN jsonb_build_object('success', true, 'order_id', p_order_id, 'delivery_address', v_address, 'updated_by', v_user);
END; $function$;
REVOKE ALL ON FUNCTION public.update_order_delivery_address(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_order_delivery_address(uuid, text) TO authenticated;
COMMENT ON FUNCTION public.update_order_delivery_address(uuid, text) IS 'Staff-only: sets the delivery address of an open order (and its undispatched delivery) so fulfilment readiness and dispatch can proceed. Does not change pricing.';

-- =====================================================================================================
-- [24/32] 20261114110000_reconcile_order_payment_totals_partial_refund
-- =====================================================================================================
-- reconcile_order_payment_totals (the staff "Reconcile payments" button) marked any order with a partial refund as
-- 'partial', even when the order was fully paid. complete_order_refund keeps such an order 'paid', so the two disagreed
-- and the customer portal (which treats 'partial' as unpaid) showed a phantom outstanding balance after a goodwill refund.
-- This aligns the reconcile rules with complete_order_refund: fully refunded -> refunded; fully paid -> paid
-- (even after a partial refund); some payment -> partial; none -> pending.

CREATE OR REPLACE FUNCTION public.reconcile_order_payment_totals(p_order_id uuid DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user uuid;
  v_count integer := 0;
  r record;
  v_paid numeric(12,2);
  v_refunded numeric(12,2);
  v_status text;
BEGIN
  v_user := private.require_staff_permission('finance', 'update');
  FOR r IN
    SELECT id, total_amount, payment_status
    FROM public.orders
    WHERE (p_order_id IS NULL OR id = p_order_id)
    FOR UPDATE
  LOOP
    SELECT COALESCE(SUM(amount), 0) INTO v_paid FROM public.payment_transactions WHERE order_id = r.id AND status = 'successful';
    SELECT COALESCE(SUM(amount), 0) INTO v_refunded FROM public.payment_refunds WHERE order_id = r.id AND status = 'successful';
    v_status := CASE
      WHEN v_paid > 0 AND v_refunded >= v_paid THEN 'refunded'
      WHEN v_paid >= r.total_amount AND r.total_amount > 0 THEN 'paid'
      WHEN v_paid > 0 THEN 'partial'
      ELSE 'pending'
    END;
    IF v_status IS DISTINCT FROM r.payment_status THEN
      UPDATE public.orders SET payment_status = v_status, updated_at = now() WHERE id = r.id;
    END IF;
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END; $function$;
REVOKE ALL ON FUNCTION public.reconcile_order_payment_totals(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reconcile_order_payment_totals(uuid) TO authenticated;

-- =====================================================================================================
-- [25/32] 20261114120000_public_site_settings_allowlist
-- =====================================================================================================
-- Visitors saw hard-coded defaults (wrong contact email, phone, WhatsApp, social links, hours, brand and page content)
-- while staff saw what they had saved. Migration 20261016150000 narrowed anonymous reads of site_settings to a
-- deliberate allow-list, and later migrations only added tax_settings and about_page, so the public contact/brand/
-- content rows became staff-only and the website silently fell back to its built-in defaults.
--
-- This adds the keys the public website genuinely needs. Each holds information that is already shown publicly:
--   Admin > Site Settings : site_info, contact (public email/phone/address), social_links, business_hours, footer
--   CMS content groups    : website_settings, homepage, about, services, projects, gallery, testimonials, faq, seo, theme_settings
-- Deliberately NOT exposed: company (registration/tax identifiers), media_library, seo_defaults, legacy logo/favicon
-- rows, and any key not listed here. Writes stay staff-only through the existing RBAC policies.

ALTER TABLE public.site_settings ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS site_settings_public_read ON public.site_settings;
CREATE POLICY site_settings_public_read ON public.site_settings FOR SELECT TO anon, authenticated
  USING (setting_key IN (
    'custom_css', 'tax_settings', 'about_page',
    'site_info', 'contact', 'social', 'social_links', 'business_hours', 'footer',
    'website_settings', 'homepage', 'about', 'services', 'projects', 'gallery', 'testimonials', 'faq', 'seo', 'theme_settings'
  ));
COMMENT ON POLICY site_settings_public_read ON public.site_settings IS
  'Browser roles may read only allow-listed public settings (contact details, brand, public page content, tax display). Add a key here deliberately; never expose the whole table.';

-- =====================================================================================================
-- [26/32] 20261116100000_refund_paid_customer_notification
-- =====================================================================================================
-- A customer whose refund was paid out heard nothing: delivery, installation, payment and order events notified them but
-- refunds did not. This adds a customer notification when a refund moves to 'successful' (money has been sent), using the
-- existing rule/queue machinery. Replays are safe: queue_customer_notification_for_event de-duplicates on an event key
-- (refund.status:<refund id>:processed), respects the customer's channel preferences and only queues SMS/WhatsApp when
-- those channels are enabled. Failed or pending refunds are internal and deliberately not announced.

INSERT INTO public.notification_rules(event_type, email_enabled, sms_enabled, whatsapp_enabled, subject_template, message_template, template_version, template_variables, enabled)
VALUES ('refund.status', true, true, false,
  'Your Topline refund has been {{status}}',
  'Hello {{customer_name}}, your Topline refund has been {{status}}. It can take a few working days to show in your account. Please contact us if you have any questions.',
  1, '["status","customer_name"]'::jsonb, true)
ON CONFLICT (event_type) DO NOTHING;

CREATE OR REPLACE FUNCTION public.emit_refund_paid_notification()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $function$
DECLARE v_customer uuid;
BEGIN
  IF NEW.status = 'successful' AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM NEW.status) AND NEW.order_id IS NOT NULL THEN
    SELECT customer_id INTO v_customer FROM public.orders WHERE id = NEW.order_id;
    PERFORM public.queue_customer_notification_for_event('refund.status', NEW.id, v_customer, 'processed');
  END IF;
  RETURN NEW;
END; $function$;
REVOKE ALL ON FUNCTION public.emit_refund_paid_notification() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS refund_paid_customer_notification ON public.payment_refunds;
CREATE TRIGGER refund_paid_customer_notification
  AFTER INSERT OR UPDATE OF status ON public.payment_refunds
  FOR EACH ROW EXECUTE FUNCTION public.emit_refund_paid_notification();

-- =====================================================================================================
-- [27/32] 20261118100000_orders_always_get_an_order_number
-- =====================================================================================================
-- Orders created by converting a quotation (convert_quotation_to_order) were inserted without an order_number:
-- the column is nullable, has no default and no trigger, and only create_secure_customer_order (the storefront) set one.
-- Those orders therefore showed a blank number in admin, could not be tracked by number, and any customer email or
-- invoice that quotes "your order <number>" was blank. Found by replaying the migrations on a real PostgreSQL and
-- walking a quotation through to an order.
--
-- Every insert path now gets a number from the same generator the storefront uses, and existing blanks are backfilled.

CREATE OR REPLACE FUNCTION public.ensure_order_number()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $function$
BEGIN
  IF NEW.order_number IS NULL OR btrim(NEW.order_number) = '' THEN
    NEW.order_number := public.generate_order_number();
  END IF;
  RETURN NEW;
END; $function$;
REVOKE ALL ON FUNCTION public.ensure_order_number() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_orders_ensure_order_number ON public.orders;
CREATE TRIGGER trg_orders_ensure_order_number
  BEFORE INSERT ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.ensure_order_number();

UPDATE public.orders SET order_number = public.generate_order_number() WHERE order_number IS NULL OR btrim(order_number) = '';

-- =====================================================================================================
-- [28/32] 20261120100000_customer_delivery_emails_plain_language
-- =====================================================================================================
-- Customers received five emails per delivery, two of them for internal steps ("Your Topline delivery is pending",
-- "... is processing"), and the others quoted raw database values ("... is now in_transit"). Found by running the real
-- communications worker against a migrated PostgreSQL and reading the messages it would send.
--
-- Now: only meaningful moments notify the customer, in plain language.
--   dispatched -> "out for delivery", in_transit -> "on its way to you", delivered -> "delivered", failed -> "delayed".
-- pending / processing / cancelled are internal and send nothing. The dedupe key still includes the status, so each
-- moment is sent at most once per delivery.

CREATE OR REPLACE FUNCTION public.emit_delivery_notification()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $function$
DECLARE cid uuid; v_label text;
BEGIN
  v_label := CASE NEW.status
    WHEN 'dispatched' THEN 'out for delivery'
    WHEN 'in_transit' THEN 'on its way to you'
    WHEN 'delivered'  THEN 'delivered'
    WHEN 'failed'     THEN 'delayed'
    ELSE NULL END;
  IF v_label IS NULL THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' OR NEW.status IS DISTINCT FROM OLD.status THEN
    SELECT customer_id INTO cid FROM public.orders WHERE id = NEW.order_id;
    PERFORM public.queue_customer_notification_for_event('delivery.status', NEW.id, cid, v_label);
  END IF;
  RETURN NEW;
END; $function$;

-- Reword the rule only while it still carries the original wording, so an admin's own edits are never overwritten.
UPDATE public.notification_rules
SET subject_template = 'Your Topline delivery update: {{status}}',
    message_template = 'Hello {{customer_name}}, update on your Topline delivery: it is {{status}}. We will provide the latest delivery information through your customer account.',
    template_version = template_version + 1
WHERE event_type = 'delivery.status'
  AND subject_template = 'Your Topline delivery is {{status}}'
  AND message_template = 'Hello {{customer_name}}, your Topline delivery is now {{status}}. We will provide the latest delivery information through your customer account.';

-- =====================================================================================================
-- [29/32] 20261124100000_keep_stock_while_payment_in_progress
-- =====================================================================================================
-- expire_inventory_reservations cancelled any unpaid order 24 hours after it was placed, regardless of what the customer was
-- doing. Two real problems found by running the flows on a real PostgreSQL:
--  1. A customer whose M-Pesa prompt was in flight when the reservation expired was charged, but the order had already been
--     cancelled, so the successful payment was refused ("Cancelled order cannot receive payment") and nothing recorded the money.
--  2. Bank-transfer customers are given about 72 hours (their payment attempt lives that long), but their order was cancelled
--     after 24, so a transfer made on day two or three arrived for a cancelled order.
-- Now an order keeps its stock while a payment attempt is still inside ITS OWN window (checkout_expires_at, plus the same 15 minute
-- grace the payment-expiry job uses). Once that window has passed it expires normally, so abandoned orders cannot hold stock forever.

CREATE OR REPLACE FUNCTION public.expire_inventory_reservations()
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $function$
DECLARE
  v_count integer := 0;
  v_order record;
BEGIN
  FOR v_order IN
    SELECT o.id, o.coupon_id
      FROM public.orders o
     WHERE EXISTS (
       SELECT 1 FROM public.inventory_reservations r
        WHERE r.order_id = o.id
          AND r.status = 'reserved'
          AND r.expires_at IS NOT NULL
          AND r.expires_at <= now()
     )
       AND o.payment_status IN ('pending','failed')
       AND o.status NOT IN ('cancelled','completed')
       AND NOT EXISTS (
         SELECT 1
           FROM public.payment_transactions t
          WHERE t.order_id = o.id
            AND t.status = 'pending'
            AND coalesce(t.checkout_expires_at, t.created_at + interval '30 minutes') + interval '15 minutes' > now()
       )
     FOR UPDATE OF o
  LOOP
    UPDATE public.inventory_reservations
       SET status = 'expired', released_at = now(), updated_at = now()
     WHERE order_id = v_order.id AND status = 'reserved';

    IF v_order.coupon_id IS NOT NULL THEN
      UPDATE public.coupons
         SET current_uses = GREATEST(current_uses - 1, 0)
       WHERE id = v_order.coupon_id;
    END IF;

    UPDATE public.orders
       SET status = 'cancelled', updated_at = now()
     WHERE id = v_order.id;
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$function$;
REVOKE ALL ON FUNCTION public.expire_inventory_reservations() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.expire_inventory_reservations() TO service_role;

-- =====================================================================================================
-- [30/32] 20261207090000_inbound_worker_restore_matching_and_size_bounds
-- =====================================================================================================
-- 2026-12-07 audit: restore inbound customer matching, conversation threading and size bounds.
--
-- 20261107200000_phase_18_inbound_provider_identity_hardening.sql rewrote
-- record_inbound_communication_worker to make the provider message ID mandatory, but the rewrite was based
-- on an older body and silently dropped four protections added earlier:
--
--   1. Ambiguous matching (20261002140000). When two customer records share an email/phone, the message was
--      attached to the OLDEST customer, so one customer's reply could appear on another customer's timeline.
--      It must stay unattached and be flagged for staff review instead.
--   2. match_status / match_reason / matched_at were no longer recorded, so the admin inbox could not show
--      which messages need review.
--   3. Conversation threading (ensure_communication_conversation_worker) and the staff "review" alert for
--      unmatched/ambiguous messages stopped running.
--   4. Size bounds (20261016190000). Bodies up to 262,144 characters and the full raw provider payload were
--      stored again, and an oversized message raised an error so the provider retried it forever.
--
-- This version keeps every Phase 18 guarantee (service-role only, empty search_path, mandatory stable
-- provider message ID, JSON-object payload, idempotent retries with no duplicate side effects) and restores
-- the four protections above. Oversized fields are truncated rather than rejected: anyone can email or text
-- the inbound addresses, and rejecting would make the provider retry the same message indefinitely.

CREATE OR REPLACE FUNCTION public.record_inbound_communication_worker(
  p_provider text,
  p_channel text,
  p_sender text,
  p_recipient text DEFAULT NULL,
  p_subject text DEFAULT NULL,
  p_message text DEFAULT NULL,
  p_provider_message_id text DEFAULT NULL,
  p_conversation_id text DEFAULT NULL,
  p_media_url text DEFAULT NULL,
  p_payload jsonb DEFAULT '{}'
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_id uuid;
  v_customer_id uuid;
  v_thread_id uuid;
  v_match_count integer := 0;
  v_match_status text := 'unmatched';
  v_match_reason text := 'no_customer_match';
  v_normalized text;
  v_provider text := nullif(btrim(p_provider), '');
  v_channel text := lower(btrim(coalesce(p_channel, '')));
  -- Inbound content comes from anyone who can email or text the business: bound every stored field.
  v_sender text := left(nullif(btrim(p_sender), ''), 320);
  v_recipient text := left(nullif(btrim(p_recipient), ''), 320);
  v_subject text := left(nullif(btrim(p_subject), ''), 500);
  v_message text := left(nullif(btrim(p_message), ''), 20000);
  v_provider_message_id text := nullif(btrim(p_provider_message_id), '');
  v_conversation_id text := left(nullif(btrim(p_conversation_id), ''), 255);
  v_media_url text := left(nullif(btrim(p_media_url), ''), 2048);
  v_payload jsonb := coalesce(p_payload, '{}'::jsonb);
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' THEN
    RAISE EXCEPTION 'Service role required';
  END IF;
  IF v_provider IS NULL OR length(v_provider) > 80 THEN
    RAISE EXCEPTION 'Valid provider is required';
  END IF;
  IF v_channel NOT IN ('email', 'sms', 'whatsapp') THEN
    RAISE EXCEPTION 'Invalid inbound channel';
  END IF;
  IF v_sender IS NULL THEN
    RAISE EXCEPTION 'Valid inbound sender is required';
  END IF;
  IF v_message IS NULL THEN
    RAISE EXCEPTION 'Inbound message is required';
  END IF;
  -- The stable provider message ID is the idempotency key for provider retries (Phase 18).
  IF v_provider_message_id IS NULL OR length(v_provider_message_id) > 255 THEN
    RAISE EXCEPTION 'Stable provider message ID is required';
  END IF;
  IF jsonb_typeof(v_payload) <> 'object' THEN
    RAISE EXCEPTION 'Inbound provider payload must be a JSON object';
  END IF;
  IF pg_column_size(v_payload) > 65536 THEN
    v_payload := jsonb_build_object('truncated', true, 'original_bytes', pg_column_size(v_payload));
  END IF;

  -- Match on a UNIQUE customer only. Two customers sharing an address/number is ambiguous and goes to
  -- staff review; attaching it to either record would show one customer's message to another.
  IF v_channel = 'email' THEN
    SELECT count(*), (array_agg(c.id))[1] INTO v_match_count, v_customer_id
    FROM public.customers c
    WHERE lower(btrim(coalesce(c.email, ''))) = lower(v_sender);
    IF v_match_count = 1 THEN
      v_match_status := 'matched'; v_match_reason := 'unique_email_match';
    ELSIF v_match_count > 1 THEN
      v_customer_id := NULL; v_match_status := 'ambiguous'; v_match_reason := 'duplicate_email_match';
    ELSE
      v_customer_id := NULL;
    END IF;
  ELSE
    v_normalized := public.normalize_customer_phone(v_sender);
    IF v_normalized IS NOT NULL THEN
      SELECT count(*), (array_agg(c.id))[1] INTO v_match_count, v_customer_id
      FROM public.customers c
      WHERE public.normalize_customer_phone(c.phone) = v_normalized;
      IF v_match_count = 1 THEN
        v_match_status := 'matched'; v_match_reason := 'unique_phone_match';
      ELSIF v_match_count > 1 THEN
        v_customer_id := NULL; v_match_status := 'ambiguous'; v_match_reason := 'duplicate_phone_match';
      ELSE
        v_customer_id := NULL;
      END IF;
    ELSE
      v_customer_id := NULL; v_match_reason := 'invalid_phone_format';
    END IF;
  END IF;

  INSERT INTO public.communication_inbound(
    customer_id, channel, sender, recipient, subject, message, provider,
    provider_message_id, conversation_id, media_url, payload,
    match_status, match_reason, matched_at
  ) VALUES (
    v_customer_id, v_channel, v_sender, v_recipient, v_subject, v_message, v_provider,
    v_provider_message_id, v_conversation_id, v_media_url, v_payload,
    v_match_status, v_match_reason, CASE WHEN v_match_status = 'matched' THEN now() END
  )
  ON CONFLICT (provider, channel, provider_message_id) DO NOTHING
  RETURNING id INTO v_id;

  -- A provider retry resolves to the existing row. Only the transaction that inserted the row may thread
  -- the conversation, append the customer timeline or notify staff.
  IF v_id IS NULL THEN
    SELECT i.id INTO v_id
    FROM public.communication_inbound i
    WHERE i.provider = v_provider
      AND i.channel = v_channel
      AND i.provider_message_id = v_provider_message_id
    LIMIT 1;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'Inbound provider event conflict could not be resolved';
    END IF;
    RETURN v_id;
  END IF;

  IF v_match_status = 'matched' THEN
    v_thread_id := public.ensure_communication_conversation_worker(
      v_customer_id, v_channel, v_provider, v_conversation_id, v_subject, 'inbound');
    UPDATE public.communication_inbound SET conversation_thread_id = v_thread_id WHERE id = v_id;
    INSERT INTO public.customer_communications(
      customer_id, channel, direction, subject, message, status, external_reference, created_at
    ) VALUES (
      v_customer_id, v_channel, 'inbound', v_subject, v_message, 'logged', v_provider_message_id, now()
    );
    INSERT INTO public.notification_events(
      event_type, entity_type, entity_id, customer_id, title, message, severity, audience, metadata
    ) VALUES (
      'communication.inbound', 'communication', v_id, v_customer_id,
      'Customer response received', left(v_message, 500), 'info', 'staff',
      jsonb_build_object('channel', v_channel, 'provider', v_provider, 'sender', v_sender,
                         'match_status', v_match_status, 'conversation_thread_id', v_thread_id)
    );
  ELSE
    INSERT INTO public.notification_events(
      event_type, entity_type, entity_id, customer_id, title, message, severity, audience, metadata
    ) VALUES (
      'communication.inbound.review', 'communication', v_id, NULL,
      CASE WHEN v_match_status = 'ambiguous' THEN 'Ambiguous customer response requires review'
           ELSE 'Unmatched customer response requires review' END,
      left(v_message, 500), 'warning', 'staff',
      jsonb_build_object('channel', v_channel, 'provider', v_provider, 'sender', v_sender,
                         'match_status', v_match_status, 'match_reason', v_match_reason)
    );
  END IF;

  UPDATE public.communication_inbound SET processed_at = now() WHERE id = v_id;
  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.record_inbound_communication_worker(text,text,text,text,text,text,text,text,text,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_inbound_communication_worker(text,text,text,text,text,text,text,text,text,jsonb)
  TO service_role;

-- =====================================================================================================
-- [31/32] 20261207091000_browser_role_privilege_drift_hardening
-- =====================================================================================================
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

-- =====================================================================================================
-- [32/32] 20261208090000_company_contact_email_update
-- =====================================================================================================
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

-- =====================================================================================================
-- Record all 32 in the migration history (keeps the Supabase CLI and the repository in sync).
-- =====================================================================================================
INSERT INTO supabase_migrations.schema_migrations (version, name) VALUES
  ('20261106120000', 'customer_auth_trigger_order_hardening'),
  ('20261106130000', 'inventory_stock_adjustment_hardening'),
  ('20261106140000', 'cart_checkout_variant_integrity'),
  ('20261107100000', 'order_fulfillment_finance_integrity'),
  ('20261107110000', 'payment_initiation_atomic_reservation'),
  ('20261107120000', 'finance_refund_reconciliation_hardening'),
  ('20261107120100', 'phase_16_quotation_order_project_integrity'),
  ('20261107130000', 'customer_document_access_hardening'),
  ('20261107140000', 'communications_delivery_callback_hardening'),
  ('20261107150000', 'finance_invoice_lifecycle_hardening'),
  ('20261107160000', 'phase11_inventory_procurement_access_and_snapshot_hardening'),
  ('20261107170000', 'customer_portal_identity_data_minimization'),
  ('20261107180000', 'phase13_export_integrity_and_audit_access_hardening'),
  ('20261107190000', 'phase_17_site_visit_execution_integrity'),
  ('20261107200000', 'phase_18_inbound_provider_identity_hardening'),
  ('20261107210000', 'phase_19_order_confirmation_delivery_reliability'),
  ('20261107220000', 'g18_data_governance_privacy_evidence_hardening'),
  ('20261107230000', 'g19_hse_site_safety_integrity'),
  ('20261107240000', 'g20_data_subject_identity_verification'),
  ('20261110130000', 'g19_hse_transition_and_independent_verification'),
  ('20261110140000', 'g19_hse_dashboard_evidence_and_owner_validation'),
  ('20261112090000', 'payment_attempt_expiry_scheduler'),
  ('20261114100000', 'staff_update_order_delivery_address'),
  ('20261114110000', 'reconcile_order_payment_totals_partial_refund'),
  ('20261114120000', 'public_site_settings_allowlist'),
  ('20261116100000', 'refund_paid_customer_notification'),
  ('20261118100000', 'orders_always_get_an_order_number'),
  ('20261120100000', 'customer_delivery_emails_plain_language'),
  ('20261124100000', 'keep_stock_while_payment_in_progress'),
  ('20261207090000', 'inbound_worker_restore_matching_and_size_bounds'),
  ('20261207091000', 'browser_role_privilege_drift_hardening'),
  ('20261208090000', 'company_contact_email_update')
ON CONFLICT (version) DO NOTHING;

COMMIT;

-- =====================================================================================================
-- VERIFICATION (read-only). Expected values are noted on each line.
-- =====================================================================================================
SELECT 'migrations recorded in total (expect 179)' AS check, count(*)::text AS result FROM supabase_migrations.schema_migrations
UNION ALL
SELECT 'latest recorded (expect 20261208090000)', max(version)::text FROM supabase_migrations.schema_migrations
UNION ALL
SELECT 'catch-up migrations recorded (expect 32)', count(*)::text FROM supabase_migrations.schema_migrations WHERE version IN ('20261106120000','20261106130000','20261106140000','20261107100000','20261107110000','20261107120000','20261107120100','20261107130000','20261107140000','20261107150000','20261107160000','20261107170000','20261107180000','20261107190000','20261107200000','20261107210000','20261107220000','20261107230000','20261107240000','20261110130000','20261110140000','20261112090000','20261114100000','20261114110000','20261114120000','20261116100000','20261118100000','20261120100000','20261124100000','20261207090000','20261207091000','20261208090000')
UNION ALL
SELECT 'auto-confirmed signups link to the customer portal (expect true)', (pg_get_functiondef('public.prepare_customer_registration()'::regprocedure) LIKE '%link_customer_portal_identity%')::text
UNION ALL
SELECT 'customer document storage policies in place (expect 2)', (SELECT count(*) FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname IN ('Topline project documents read', 'Topline private documents update'))::text
UNION ALL
SELECT 'orders get an order number automatically (expect true)', EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_orders_ensure_order_number' AND NOT tgisinternal)::text
UNION ALL
SELECT 'refund-paid customer notification active (expect true)', EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'refund_paid_customer_notification' AND NOT tgisinternal)::text
UNION ALL
SELECT 'visitors can read saved contact details (expect true)', EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'site_settings_public_read' AND qual LIKE '%site_info%')::text
UNION ALL
SELECT 'inbound replies: ambiguous senders go to review (expect true)', (pg_get_functiondef('public.record_inbound_communication_worker(text,text,text,text,text,text,text,text,text,jsonb)'::regprocedure) LIKE '%duplicate_email_match%')::text
UNION ALL
SELECT 'tables where browser roles can TRUNCATE/TRIGGER/REFERENCES (expect 0)', count(*)::text
  FROM information_schema.role_table_grants
 WHERE table_schema = 'public' AND grantee IN ('anon','authenticated') AND privilege_type IN ('TRUNCATE','TRIGGER','REFERENCES')
UNION ALL
SELECT 'tables anonymous visitors can write (expect page_visits)', coalesce(string_agg(DISTINCT table_name, ', '), 'none')
  FROM information_schema.role_table_grants
 WHERE table_schema = 'public' AND grantee = 'anon' AND privilege_type IN ('INSERT','UPDATE','DELETE')
UNION ALL
SELECT 'scheduled automation jobs (expect 6)', CASE WHEN to_regclass('cron.job') IS NULL THEN 'pg_cron not installed' ELSE (xpath('/row/c/text()', query_to_xml('SELECT count(*) AS c FROM cron.job WHERE jobname LIKE ''topline-%''', false, true, '')))[1]::text END
UNION ALL
SELECT 'company content still holding the OLD email (expect 0)', (
    (SELECT count(*) FROM public.site_settings WHERE setting_value::text LIKE '%toplineflooringandwaterproofin@gmail.com%')
  + (SELECT count(*) FROM public.cms_content WHERE content::text LIKE '%toplineflooringandwaterproofin@gmail.com%')
  + (SELECT count(*) FROM public.faq_items WHERE answer LIKE '%toplineflooringandwaterproofin@gmail.com%')
  + (SELECT count(*) FROM public.site_page_blocks WHERE content::text LIKE '%toplineflooringandwaterproofin@gmail.com%')
  + (SELECT count(*) FROM public.site_content_registry WHERE value::text LIKE '%toplineflooringandwaterproofin@gmail.com%'))::text;
