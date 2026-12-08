import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { constantTimeEqual } from "../_shared/security.ts";
import { renderTransactionalEmail } from "../_shared/email-template.ts";

type JsonValue = null | boolean | number | string | JsonValue[] | { [key:string]: JsonValue };
type JsonRecord = { [key:string]: JsonValue };
type OutboxMessage = {
  id: string;
  channel: "email" | "sms" | "whatsapp";
  recipient: string;
  subject: string | null;
  message: string;
  reply_to?: string | null;
  attempt_count: number;
};

const supabaseUrl = Deno.env.get("SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const brevoApiKey = Deno.env.get("BREVO_API_KEY");
const brevoSenderEmail = Deno.env.get("BREVO_SENDER_EMAIL");
const brevoSenderName = Deno.env.get("BREVO_SENDER_NAME") ?? "Topline Flooring & Waterproofing";
const brevoReplyToEmail = Deno.env.get("BREVO_REPLY_TO_EMAIL");
const siteUrl = (Deno.env.get("TOPLINE_SITE_URL") ?? "https://toplinefloorandwaterproofing.co.ke").replace(/\/+$/, "");
const brevoMarketingListId = Number(Deno.env.get("BREVO_MARKETING_LIST_ID") ?? "");
const whatsappProvider = Deno.env.get("WHATSAPP_PROVIDER") ?? "meta";
const whatsappAccessToken = Deno.env.get("WHATSAPP_ACCESS_TOKEN");
const whatsappPhoneNumberId = Deno.env.get("WHATSAPP_PHONE_NUMBER_ID");
const whatsappTemplateName = Deno.env.get("WHATSAPP_TEMPLATE_NAME");
const whatsappTemplateLanguage = Deno.env.get("WHATSAPP_TEMPLATE_LANGUAGE") ?? "en";
const atUsername = Deno.env.get("AT_USERNAME");
const atApiKey = Deno.env.get("AT_API_KEY");
const atSenderId = Deno.env.get("AT_SENDER_ID");
const workerSecret = Deno.env.get("TOPLINE_WORKER_SECRET");
const PROVIDER_TIMEOUT_MS = 20_000;

if (!supabaseUrl || !serviceRoleKey) throw new Error("Missing Supabase service configuration");

// Email-first launch: only channels whose provider credentials are present are claimed. Rows for other channels stay
// queued (see migration 20261102180000) instead of failing, burning retries and being lost.
function configuredChannels(): Array<"email" | "sms" | "whatsapp"> {
  const channels: Array<"email" | "sms" | "whatsapp"> = [];
  if (brevoApiKey && brevoSenderEmail) channels.push("email");
  if (atUsername && atApiKey) channels.push("sms");
  if (whatsappProvider === "meta" && whatsappAccessToken && whatsappPhoneNumberId) channels.push("whatsapp");
  return channels;
}
const admin = createClient(supabaseUrl, serviceRoleKey, { auth: { persistSession: false, autoRefreshToken: false } });

async function sendEmail(item: OutboxMessage) {
  if (!brevoApiKey || !brevoSenderEmail) throw new Error("Email provider is not configured");
  const subject = item.subject ?? "Topline Flooring & Waterproofing";
  const rendered = renderTransactionalEmail({ subject, message: item.message, brand: { name: brevoSenderName, siteUrl, supportEmail: brevoReplyToEmail } });
  // A message may carry its own reply-to (for example staff alerts reply straight to the buyer); otherwise the default.
  const replyTo = item.reply_to || brevoReplyToEmail;
  const response = await fetch("https://api.brevo.com/v3/smtp/email", {
    method: "POST",
    signal: AbortSignal.timeout(PROVIDER_TIMEOUT_MS),
    headers: { accept: "application/json", "api-key": brevoApiKey, "content-type": "application/json" },
    body: JSON.stringify({
      sender: { email: brevoSenderEmail, name: brevoSenderName },
      to: [{ email: item.recipient }],
      ...(replyTo ? { replyTo: { email: replyTo } } : {}),
      subject: rendered.subject,
      textContent: rendered.text,
      htmlContent: rendered.html,
      // Informational email header only. Brevo does not de-duplicate on it, so duplicate protection relies on the
      // attempt log and the ambiguous-failure handling above, not on this value.
      headers: { "Idempotency-Key": `topline-outbox-${item.id}` },
    }),
  });
  const body = await response.text();
  if (!response.ok) throw new Error(`Brevo ${response.status}: ${body.slice(0, 500)}`);
  let parsed: { messageId?: string } = {};
  try { parsed = JSON.parse(body); } catch { /* provider may return empty body */ }
  return { provider: "brevo", reference: parsed.messageId ?? null, httpStatus: response.status, raw: parsed };
}

type MarketingSyncItem = { id: string; email: string; action: "subscribe" | "unsubscribe"; attempt_count: number; created_at: string };

async function processBrevoMarketingSync(limit: number) {
  if (!brevoApiKey || !Number.isInteger(brevoMarketingListId) || brevoMarketingListId < 1) {
    return { processed: 0, configured: false, reason: "BREVO_API_KEY or BREVO_MARKETING_LIST_ID is missing" };
  }
  const { error: recoverError } = await admin.from("brevo_marketing_sync_queue")
    .update({ status: "queued", locked_at: null, next_attempt_at: new Date().toISOString() })
    .eq("status", "processing")
    .lt("locked_at", new Date(Date.now() - 10 * 60 * 1000).toISOString());
  if (recoverError) throw new Error(`Could not recover stale marketing sync locks: ${recoverError.message}`);
  const { data, error } = await admin.from("brevo_marketing_sync_queue")
    .select("id,email,action,attempt_count,created_at")
    .eq("status", "queued")
    .lte("next_attempt_at", new Date().toISOString())
    .order("created_at", { ascending: true })
    .limit(Math.max(1, Math.min(limit, 50)));
  if (error) throw new Error(`Could not read Brevo marketing sync queue: ${error.message}`);
  const results: Array<{ id: string; status: string; error?: string }> = [];
  for (const candidate of (data ?? []) as MarketingSyncItem[]) {
    const { data: claimed, error: claimError } = await admin.from("brevo_marketing_sync_queue")
      .update({ status: "processing", locked_at: new Date().toISOString(), attempt_count: candidate.attempt_count + 1, last_error: null })
      .eq("id", candidate.id).eq("status", "queued")
      .select("id,email,action,attempt_count,created_at").maybeSingle();
    if (claimError) { results.push({ id: candidate.id, status: "claim_failed", error: claimError.message }); continue; }
    if (!claimed) continue;
    const item = claimed as MarketingSyncItem;
    try {
      if (item.action === "subscribe") {
        // Newest consent decision wins: never (re-)subscribe an address that unsubscribed after this
        // request was queued, or one that is suppressed (bounce, complaint, unsubscribe).
        const { data: newerUnsubscribe, error: newerError } = await admin.from("brevo_marketing_sync_queue")
          .select("id").eq("email", item.email).eq("action", "unsubscribe")
          .in("status", ["queued", "processing", "synced"]).gt("created_at", item.created_at).limit(1);
        if (newerError) throw new Error(`Could not check newer consent changes: ${newerError.message}`);
        const { data: suppressed, error: suppressedError } = await admin.from("communication_suppressions")
          .select("reason").eq("email", item.email).limit(1);
        if (suppressedError) throw new Error(`Could not check suppression list: ${suppressedError.message}`);
        if ((newerUnsubscribe ?? []).length > 0 || (suppressed ?? []).length > 0) {
          const { error: supersedeError } = await admin.from("brevo_marketing_sync_queue")
            .update({ status: "superseded", locked_at: null, processed_at: new Date().toISOString(), last_error: "newer unsubscribe or suppression" })
            .eq("id", item.id).eq("status", "processing");
          if (supersedeError) throw new Error(`Could not supersede subscribe request: ${supersedeError.message}`);
          results.push({ id: item.id, status: "superseded" });
          continue;
        }
      }
      const url = item.action === "subscribe"
        ? "https://api.brevo.com/v3/contacts"
        : `https://api.brevo.com/v3/contacts/${encodeURIComponent(item.email)}`;
      const payload = item.action === "subscribe"
        ? { email: item.email, listIds: [brevoMarketingListId], updateEnabled: true }
        : { unlinkListIds: [brevoMarketingListId] };
      const response = await fetch(url, {
        method: item.action === "subscribe" ? "POST" : "PUT",
        signal: AbortSignal.timeout(PROVIDER_TIMEOUT_MS),
        headers: { accept: "application/json", "api-key": brevoApiKey, "content-type": "application/json" },
        body: JSON.stringify(payload),
      });
      const raw = await response.text();
      // A contact already absent from the list is a successful unsubscribe state.
      if (!response.ok && !(item.action === "unsubscribe" && response.status === 404)) {
        throw new Error(`Brevo marketing ${response.status}: ${raw.slice(0, 300)}`);
      }
      const { error: finishError } = await admin.from("brevo_marketing_sync_queue")
        .update({ status: "synced", locked_at: null, processed_at: new Date().toISOString(), last_error: null })
        .eq("id", item.id).eq("status", "processing");
      if (finishError) throw new Error(`Provider accepted sync but queue completion failed: ${finishError.message}`);
      results.push({ id: item.id, status: "synced" });
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      const exhausted = item.attempt_count >= 8;
      const delaySeconds = Math.min(3600, 30 * (2 ** Math.min(item.attempt_count, 7)));
      const { error: failError } = await admin.from("brevo_marketing_sync_queue")
        .update({ status: exhausted ? "failed" : "queued", locked_at: null, last_error: message.slice(0, 500), next_attempt_at: new Date(Date.now() + delaySeconds * 1000).toISOString() })
        .eq("id", item.id).eq("status", "processing");
      if (failError) console.error("Unable to record Brevo marketing sync failure", failError.message);
      results.push({ id: item.id, status: exhausted ? "failed" : "retry_queued", error: message });
    }
  }
  return { processed: results.length, configured: true, results };
}

async function sendSms(item: OutboxMessage) {
  if (!atUsername || !atApiKey) throw new Error("SMS provider is not configured");
  const params = new URLSearchParams({ username: atUsername, to: item.recipient, message: item.message });
  if (atSenderId) params.set("from", atSenderId);
  const response = await fetch("https://api.africastalking.com/version1/messaging", {
    method: "POST",
    signal: AbortSignal.timeout(PROVIDER_TIMEOUT_MS),
    headers: { apiKey: atApiKey, Accept: "application/json", "Content-Type": "application/x-www-form-urlencoded" },
    body: params,
  });
  const body = await response.text();
  if (!response.ok) throw new Error(`Africa's Talking ${response.status}: ${body.slice(0, 500)}`);
  let parsed: JsonRecord | null = null;
  try { parsed = JSON.parse(body); } catch { parsed = null; }
  const smsData=parsed?.SMSMessageData; const recipients=typeof smsData==="object"&&smsData!==null&&!Array.isArray(smsData)?smsData.Recipients:undefined; const recipient=Array.isArray(recipients)&&typeof recipients[0]==="object"&&recipients[0]!==null?recipients[0] as JsonRecord:undefined;
  const status = String(recipient?.status ?? "").toLowerCase();
  const messageId = recipient?.messageId ? String(recipient.messageId) : null;
  const cost = recipient?.cost ? String(recipient.cost) : null;
  if (!messageId) throw new Error(`Africa's Talking accepted SMS without a messageId: ${body.slice(0, 500)}`);
  return { provider: "africastalking", reference: messageId, status, cost, httpStatus: response.status, raw: parsed ?? body };
}

async function sendWhatsApp(item: OutboxMessage) {
  if (whatsappProvider !== "meta") throw new Error(`Unsupported WhatsApp provider: ${whatsappProvider}`);
  if (!whatsappAccessToken || !whatsappPhoneNumberId) throw new Error("WhatsApp Meta provider is not configured");
  const to = item.recipient.replace(/\D/g, "");
  if (!/^\d{8,15}$/.test(to)) throw new Error("Invalid WhatsApp recipient number");
  const body: Record<string, unknown> = { messaging_product: "whatsapp", recipient_type: "individual", to, biz_opaque_callback_data: item.id };
  if (whatsappTemplateName) {
    body.type = "template";
    body.template = { name: whatsappTemplateName, language: { code: whatsappTemplateLanguage }, components: [{ type: "body", parameters: [{ type: "text", text: item.message.slice(0, 4096) }] }] };
  } else {
    body.type = "text";
    body.text = { preview_url: true, body: item.message.slice(0, 4096) };
  }
  const response = await fetch(`https://graph.facebook.com/v21.0/${whatsappPhoneNumberId}/messages`, {
    method: "POST",
    signal: AbortSignal.timeout(PROVIDER_TIMEOUT_MS),
    headers: { Authorization: `Bearer ${whatsappAccessToken}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const raw = await response.text();
  if (!response.ok) throw new Error(`Meta WhatsApp ${response.status}: ${raw.slice(0, 500)}`);
  let parsed: JsonRecord = {};
  try { parsed = JSON.parse(raw); } catch { /* no-op */ }
  const messages=parsed.messages; const reference=Array.isArray(messages)&&typeof messages[0]==="object"&&messages[0]!==null&&"id" in messages[0]?String((messages[0] as JsonRecord).id):null;
  if (!reference) throw new Error(`Meta WhatsApp accepted without message id: ${raw.slice(0, 500)}`);
  return { provider: "meta_whatsapp", reference, httpStatus: response.status, raw: parsed };
}

async function recordAttempt(item: OutboxMessage, requestId: string, outcome: string, extra: Record<string, unknown> = {}) {
  const { error } = await admin.rpc("record_communication_delivery_attempt_worker", {
    p_outbox_id: item.id,
    p_attempt_number: item.attempt_count,
    p_provider: item.channel === "email" ? "brevo" : item.channel === "sms" ? "africastalking" : "meta_whatsapp",
    p_channel: item.channel,
    p_request_id: requestId,
    p_outcome: outcome,
    p_http_status: typeof extra.httpStatus === "number" ? extra.httpStatus : null,
    p_provider_reference: typeof extra.reference === "string" ? extra.reference : null,
    p_error_message: typeof extra.error === "string" ? extra.error : null,
    p_response_payload: extra.raw ?? {},
  });
  if (error) console.error("delivery attempt audit failed", error);
}

// Permanent provider rejections (bad recipient/payload) must not burn retries.
// 401/403 (credentials) and 408/425/429/5xx/network/timeouts stay retryable so an operator
// can fix configuration and queued messages still go out.
function isPermanentFailure(message: string): boolean {
  const m = message.match(/\b(?:Brevo|Africa's Talking|Meta WhatsApp) (\d{3}):/);
  if (!m) return /Invalid WhatsApp recipient number/.test(message);
  const status = Number(m[1]);
  return [400, 404, 410, 422].includes(status);
}

// A request that was SENT but whose outcome we never saw (timeout, connection dropped mid-flight) may already
// have been accepted by the provider. Retrying it would deliver a second copy (and a second SMS/WhatsApp charge),
// so these are parked as "uncertain" for a deliberate manual retry instead of being re-sent automatically.
// Failures before the request left this machine (DNS, connection refused/failed) are safe to retry.
function isAmbiguousSendFailure(error: unknown): boolean {
  if (!(error instanceof Error)) return false;
  if (error.name === "TimeoutError" || error.name === "AbortError") return true;
  if (error instanceof TypeError && /error sending request|connection (closed|reset|error)|broken pipe|unexpected eof|incomplete message/i.test(error.message)) {
    return !/\(Connect\)|dns error|failed to lookup|connection refused|tcp connect error/i.test(error.message);
  }
  return false;
}

// At-least-once safety: if an earlier attempt for this message was already ACCEPTED by the
// provider (worker died before completing the outbox row), never send it again.
async function findAcceptedAttempt(item: OutboxMessage): Promise<{ reference: string | null; provider: string } | null> {
  if (item.attempt_count <= 1) return null;
  const { data, error } = await admin
    .from("communication_delivery_attempts")
    .select("provider, provider_reference")
    .eq("outbox_id", item.id)
    .eq("outcome", "accepted")
    .order("started_at", { ascending: false })
    .limit(1);
  if (error) throw new Error(`Could not verify prior delivery attempts: ${error.message}`);
  const row = data?.[0] as { provider: string; provider_reference: string | null } | undefined;
  return row ? { provider: row.provider, reference: row.provider_reference } : null;
}

/** What every provider send returns. SMS adds the provider's per-message status and cost. */
type ProviderResult = {
  provider: string;
  reference: string | null;
  httpStatus: number;
  raw: unknown;
  status?: string | null;
  cost?: string | null;
};

async function processItem(item: OutboxMessage) {
  const requestId = crypto.randomUUID();
  let prior: { reference: string | null; provider: string } | null = null;
  try {
    prior = await findAcceptedAttempt(item);
  } catch (error) {
    // Cannot prove the message was not already sent: requeue instead of risking a duplicate.
    const message = error instanceof Error ? error.message : String(error);
    const { error: failError } = await admin.rpc("fail_communication_delivery_worker", { p_outbox_id: item.id, p_error_message: message, p_retry: true });
    if (failError) throw failError;
    return { id: item.id, status: "failed_or_requeued", error: message };
  }
  if (!prior) await recordAttempt(item, requestId, "started");
  try {
    const result: ProviderResult = prior
      ? { provider: prior.provider, reference: prior.reference, httpStatus: 0, raw: { recovered_from_prior_accepted_attempt: true } as JsonRecord }
      : item.channel === "email" ? await sendEmail(item) : item.channel === "sms" ? await sendSms(item) : await sendWhatsApp(item);
    if (!prior) await recordAttempt(item, requestId, "accepted", result);

    const { error } = await admin.rpc("complete_communication_delivery_worker", {
      p_outbox_id: item.id,
      p_provider: result.provider,
      p_provider_reference: result.reference,
      p_provider_message_id: result.reference,
    });
    if (error) {
      const message = error.message;
      await recordAttempt(item, requestId, "uncertain", { error: message });
      const { error: uncertainError } = await admin.rpc("mark_communication_delivery_uncertain_worker", {
        p_outbox_id: item.id,
        p_error_message: message,
      });
      if (uncertainError) throw uncertainError;
      return { id: item.id, status: "uncertain", provider: result.provider, error: message };
    }

    if (item.channel === "sms" && result.reference) {
      const { error: reportError } = await admin.rpc("record_sms_delivery_report", {
        p_provider_reference: result.reference,
        p_status: result.status === "success" ? "submitted" : (result.status || "submitted"),
        p_phone: item.recipient,
        p_payload: (result.raw ?? {}) as JsonRecord,
        p_cost: result.cost ? Number(result.cost.replace(/[^0-9.]/g, "")) || null : null,
      });
      if (reportError) console.error("initial SMS status audit failed", reportError);
    }
    return { id: item.id, status: "sent", provider: result.provider };
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    if (!prior && isAmbiguousSendFailure(error)) {
      const note = `Provider response not received (${message}). The message may already have been delivered; verify with the provider before re-sending.`;
      await recordAttempt(item, requestId, "uncertain", { error: message });
      const { error: uncertainError } = await admin.rpc("mark_communication_delivery_uncertain_worker", { p_outbox_id: item.id, p_error_message: note });
      if (uncertainError) throw uncertainError;
      return { id: item.id, status: "uncertain", error: note };
    }
    await recordAttempt(item, requestId, "failed", { error: message });
    const { error: failError } = await admin.rpc("fail_communication_delivery_worker", {
      p_outbox_id: item.id,
      p_error_message: message,
      p_retry: !isPermanentFailure(message),
    });
    if (failError) throw failError;
    return { id: item.id, status: "failed_or_requeued", error: message };
  }
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method Not Allowed", { status: 405 });
  if (!workerSecret || !constantTimeEqual(req.headers.get("x-topline-worker-secret"), workerSecret)) return new Response("Unauthorized", { status: 401 });
  if ((req.headers.get("content-length") && Number(req.headers.get("content-length")) > 32768)) return new Response("Payload Too Large", { status: 413 });
  try {
    const body = await req.json().catch(() => ({}));
    const limit = Math.max(1, Math.min(Number(body?.limit ?? 10), 50));
    const channels = configuredChannels();
    const { data, error } = await admin.rpc("claim_communication_outbox_worker", { p_limit: limit, p_channels: channels });
    if (error) throw error;
    const results = [];
    for (const item of (data ?? []) as OutboxMessage[]) {
      // One message failing to be recorded must not strand the rest of the claimed batch.
      try { results.push(await processItem(item)); }
      catch (itemError) { results.push({ id: item.id, status: "worker_error", error: itemError instanceof Error ? itemError.message : String(itemError) }); }
    }
    let marketingSync: unknown;
    try {
      marketingSync = await processBrevoMarketingSync(limit);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      console.error("Brevo marketing sync queue processing failed", message);
      marketingSync = { processed: 0, configured: Boolean(brevoApiKey && brevoMarketingListId > 0), error: message };
    }
    const deferred = (["email", "sms", "whatsapp"] as const).filter((c) => !channels.includes(c));
    return Response.json({ processed: results.length, results, channels_active: channels, channels_waiting_for_setup: deferred, marketing_sync: marketingSync });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    return Response.json({ error: message }, { status: 500 });
  }
});
