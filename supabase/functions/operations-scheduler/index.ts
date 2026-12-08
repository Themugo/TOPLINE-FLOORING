import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { constantTimeEqual } from '../_shared/security.ts';

const supabaseUrlEnv = Deno.env.get('SUPABASE_URL');
const serviceRoleKeyEnv = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
const workerSecretEnv = Deno.env.get('TOPLINE_WORKER_SECRET');
if (!supabaseUrlEnv || !serviceRoleKeyEnv || !workerSecretEnv) throw new Error('Operations scheduler is not configured');
// Narrowed once at module load so every function below sees plain strings.
const supabaseUrl: string = supabaseUrlEnv;
const serviceRoleKey: string = serviceRoleKeyEnv;
const workerSecret: string = workerSecretEnv;

const supabase = createClient(supabaseUrl, serviceRoleKey, { auth: { persistSession: false } });
const jobs = ['deliver_communications','expire_inventory_reservations','reconcile_payment_provider_events','reconcile_communications','invoice_reminders','expire_payment_attempts','quotation_follow_ups'] as const;
type Job = typeof jobs[number];

function authorized(req: Request) {
  const direct = req.headers.get('x-topline-worker-secret');
  const bearer = req.headers.get('authorization')?.replace(/^Bearer\s+/i, '') ?? null;
  return constantTimeEqual(direct, workerSecret) || constantTimeEqual(bearer, workerSecret);
}

async function runJob(job: Job, source: string) {
  const started = await supabase.rpc('start_automation_job', { p_job_key: job, p_lock_seconds: 300, p_trigger_source: source });
  if (started.error) throw started.error;
  const lock = started.data as { acquired: boolean; run_id?: string; locked_until?: string };
  if (!lock.acquired || !lock.run_id) return { job, status: 'skipped', reason: 'already_running', run_id: lock.run_id ?? null };

  try {
    let result: unknown;
    if (job === 'deliver_communications') {
      const response = await fetch(`${supabaseUrl}/functions/v1/deliver-communications`, {
        method: 'POST',
        signal: AbortSignal.timeout(120_000),
        headers: {
          'content-type': 'application/json',
          'x-topline-worker-secret': workerSecret,
        },
        body: JSON.stringify({ limit: 20 }),
      });
      const raw = await response.text();
      let payload: unknown = raw;
      try { payload = JSON.parse(raw); } catch { /* preserve provider/worker text */ }
      if (!response.ok) throw new Error(`deliver-communications ${response.status}: ${raw.slice(0, 500)}`);
      result = payload;
    } else if (job === 'expire_inventory_reservations') {
      const response = await supabase.rpc('expire_inventory_reservations');
      if (response.error) throw response.error;
      result = { expired: response.data };
    } else if (job === 'reconcile_payment_provider_events') {
      const response = await supabase.rpc('reconcile_payment_provider_events', { p_since: new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString() });
      if (response.error) throw response.error;
      result = response.data;
    } else if (job === 'expire_payment_attempts') {
      const response = await supabase.rpc('expire_stale_payment_attempts_360');
      if (response.error) throw response.error;
      result = response.data;
    } else if (job === 'invoice_reminders') {
      const response = await supabase.rpc('queue_invoice_reminders_worker_360');
      if (response.error) throw response.error;
      result = response.data;
    } else if (job === 'quotation_follow_ups') {
      // Customer reminders for unanswered quotations, expiry notices and the daily staff follow-up digest.
      const response = await supabase.rpc('queue_quotation_follow_ups_worker_360');
      if (response.error) throw response.error;
      result = response.data;
    } else {
      const response = await supabase.rpc('reconcile_communications_worker_360');
      if (response.error) throw response.error;
      result = response.data;
    }
    const finished = await supabase.rpc('finish_automation_job', { p_run_id: lock.run_id, p_status: 'succeeded', p_result: result ?? {} });
    if (finished.error) throw finished.error;
    return { job, status: 'succeeded', run_id: lock.run_id, result };
  } catch (error) {
    const message = error instanceof Error ? error.message : 'Worker failed';
    await supabase.rpc('finish_automation_job', { p_run_id: lock.run_id, p_status: 'failed', p_result: {}, p_error_message: message });
    return { job, status: 'failed', run_id: lock.run_id, error: message };
  }
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return new Response('Method Not Allowed', { status: 405 });
  if (!authorized(req)) return new Response('Unauthorized', { status: 401 });
  const body = await req.text();
  if (body.length > 16384) return new Response('Payload Too Large', { status: 413 });
  let requested: Job[] = [...jobs];
  let source = 'operations-scheduler';
  if (body.trim()) {
    try {
      const parsed = JSON.parse(body) as { job?: string; jobs?: string[]; source?: string };
      if (typeof parsed.source === 'string' && parsed.source.trim()) source = parsed.source.trim().replace(/[^\w:.@-]/g, '').slice(0, 80) || source;
      const candidate = parsed.job ? [parsed.job] : parsed.jobs ?? [...jobs];
      requested = candidate.filter((value): value is Job => jobs.includes(value as Job));
      if (!requested.length) return Response.json({ success: false, error: 'No supported jobs requested' }, { status: 400 });
    } catch { return Response.json({ success: false, error: 'Invalid JSON payload' }, { status: 400 }); }
  }
  const results = [];
  for (const job of requested) results.push(await runJob(job, source));
  const failed = results.filter((r) => r.status === 'failed').length;
  return Response.json({ success: failed === 0, processed_at: new Date().toISOString(), results }, { status: failed ? 500 : 200 });
});
