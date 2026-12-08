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
