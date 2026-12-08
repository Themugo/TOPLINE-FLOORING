import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { constantTimeEqual, readBoundedBody } from "../_shared/security.ts";
type JsonValue = null | boolean | number | string | JsonValue[] | { [key:string]: JsonValue };
type JsonRecord = { [key:string]: JsonValue };
const url=Deno.env.get("SUPABASE_URL"); const key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"); const secret=Deno.env.get("EMAIL_INBOUND_SECRET");
if(!url||!key||!secret) throw new Error("Email inbound is not configured");
const admin=createClient(url,key,{auth:{persistSession:false,autoRefreshToken:false}});
/** A non-empty string, or null. Never stringifies objects. */
function textOf(value:JsonValue|undefined):string|null{ return typeof value==="string"&&value.trim()?value:null; }
/** The email address from a Brevo address object ({ Address } or legacy { Email }) or a plain string. */
function addressOf(value:JsonValue|undefined):string|null{
 if(typeof value==="string") return value.trim()||null;
 if(typeof value!=="object"||value===null||Array.isArray(value)) return null;
 return textOf(value.Address)||textOf(value.Email)||textOf(value.address)||textOf(value.email);
}
Deno.serve(async(req)=>{
 if(req.method!=="POST") return new Response("Method Not Allowed",{status:405});
 if(!constantTimeEqual(req.headers.get("x-topline-webhook-secret"),secret)) return new Response("Unauthorized",{status:401});
 const {body:raw,tooLarge}=await readBoundedBody(req,262_144); if(tooLarge) return new Response("Payload Too Large",{status:413});
 let body:JsonValue; try { body=JSON.parse(raw) as JsonValue; } catch { return Response.json({error:"Invalid JSON payload"},{status:400}); } const root=typeof body==='object'&&body!==null&&!Array.isArray(body)?body as JsonRecord:null; const items=root?.items; const list:JsonRecord[]=Array.isArray(items)?items.filter((x):x is JsonRecord=>typeof x==='object'&&x!==null&&!Array.isArray(x)):root?[root]:[];
 // Brevo may batch several inbound messages in one request: record every one, not just the first.
 let recorded=0; const failures:string[]=[];
 for(const item of list){
  // Brevo inbound parsing sends addresses as { Name, Address } (https://developers.brevo.com/docs/inbound-parse-webhooks).
  // Reading only `.Email` made String(item.From) store the literal "[object Object]" as every sender, so no reply
  // could ever be matched to a customer. `.Email`/lower-case keys are still accepted for older/test payloads.
  const sender=addressOf(item.From)||addressOf(item.from)||"";
  const recipient=Array.isArray(item.To)&&item.To.length?addressOf(item.To[0]):null;
  // RawTextBody is null for HTML-only emails; fall back to Brevo's extracted message instead of dropping the reply.
  const message=textOf(item.RawTextBody)||textOf(item.TextBody)||textOf(item.textBody)||textOf(item.ExtractedMarkdownMessage)||textOf(item.message)||"";
  const providerMessageId=textOf(item.MessageId)||textOf(item.messageId)||"";
  if(!sender||!message||!providerMessageId){ failures.push("Missing sender/message/provider message ID"); continue; }
  const {error}=await admin.rpc("record_inbound_communication_worker",{p_provider:"brevo_inbound",p_channel:"email",p_sender:sender,p_recipient:recipient,p_subject:textOf(item.Subject),p_message:message,p_provider_message_id:providerMessageId,p_payload:item});
  if(error) return Response.json({error:error.message,recorded},{status:500}); // provider retries; the RPC is idempotent on provider_message_id
  recorded++;
 }
 if(!recorded&&failures.length) return Response.json({error:failures[0]},{status:400});
 return Response.json({ok:true,recorded,skipped:failures.length});
});
