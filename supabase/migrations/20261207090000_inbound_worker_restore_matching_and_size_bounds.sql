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
