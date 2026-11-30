import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { constantTimeEqual, hmacSha256Hex } from "../_shared/security.ts";

interface StkCallback {
  CheckoutRequestID?: unknown;
  MerchantRequestID?: unknown;
  ResultCode?: unknown;
  ResultDesc?: string;
  CallbackMetadata?: { Item?: Array<{ Name?: string; Value?: unknown }> };
}
interface CallbackBody {
  provider?: unknown;
  Body?: { stkCallback?: StkCallback };
  stkCallback?: StkCallback;
  [key: string]: unknown;
}
const json=(status:number,body:Record<string,unknown>)=>Response.json(body,{status,headers:{"cache-control":"no-store"}});
const clean=(v:unknown)=>typeof v==='string'&&v.trim()?v.trim():null;
Deno.serve(async req=>{
 if(req.method!=='POST')return json(405,{success:false,error:'Method Not Allowed'});
 const url=Deno.env.get('SUPABASE_URL'),key=Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');if(!url||!key)return json(501,{success:false,error:'Payment callback service is not configured'});
 let body:CallbackBody={};let rawBody='';try{const bytes=await req.arrayBuffer();if(bytes.byteLength>65536)return json(413,{success:false,error:'Callback payload too large'});rawBody=new TextDecoder().decode(bytes);body=JSON.parse(rawBody);}catch{return json(400,{success:false,error:'Invalid callback payload'});}
 const db=createClient(url,key,{auth:{persistSession:false,autoRefreshToken:false}});let provider=(clean(req.headers.get('x-payment-provider'))||clean(body.provider)||'').toLowerCase();
 if(!provider && body.Body?.stkCallback)provider='mpesa';
 if(provider==='mpesa'){
   // Safaricom does not sign callbacks, so the registered MPESA_CALLBACK_URL must carry ?secret=<MPESA_CALLBACK_SECRET>. Fail closed: without a secret anyone who learns a CheckoutRequestID could post a forged success.
   const callbackSecret=Deno.env.get('MPESA_CALLBACK_SECRET');if(!callbackSecret)return json(501,{success:false,error:'M-Pesa callback secret is not configured'});if(!constantTimeEqual(new URL(req.url).searchParams.get('secret')||'',callbackSecret))return json(401,{success:false,error:'Invalid callback secret'});
   const cb=body.Body?.stkCallback||body.stkCallback;if(!cb)return json(400,{success:false,error:'Invalid M-Pesa callback'});const checkout=clean(cb.CheckoutRequestID);if(!checkout)return json(400,{success:false,error:'Missing M-Pesa checkout reference'});
   const items=Array.isArray(cb.CallbackMetadata?.Item)?cb.CallbackMetadata.Item:[];const get=(name:string)=>items.find((x:{Name?:string;Value?:unknown})=>x.Name===name)?.Value;const receipt=clean(get('MpesaReceiptNumber'));const amount=Number(get('Amount'));const resultCode=Number(cb.ResultCode);if(!Number.isInteger(resultCode)||resultCode<0)return json(400,{success:false,error:'Invalid M-Pesa result code'});const status=resultCode===0?'successful':'failed';const merchantRequest=clean(cb.MerchantRequestID);
   const {data:tx,error}=await db.from('payment_transactions').select('id,order_id,invoice_id,amount,status,provider_transaction_id,provider_reference').eq('provider','mpesa').eq('provider_transaction_id',checkout).maybeSingle();if(error||!tx)return json(404,{success:false,error:'Payment attempt not found'});
   // A repeat of a callback we already applied (Safaricom retries, or a replay). On success provider_reference is overwritten with the
   // receipt number, so the merchant-request check below would answer 409 and invite endless retries. Acknowledge it quietly instead.
   if(tx.status==='successful'&&receipt&&tx.provider_reference===receipt)return json(200,{success:true,status:'successful',duplicate:true,target_id:tx.order_id||tx.invoice_id,target_type:tx.order_id?'order':'invoice'});if(!merchantRequest||!tx.provider_reference||tx.provider_reference!==merchantRequest)return json(409,{success:false,error:'M-Pesa merchant request does not match payment attempt'});
   if(status==='successful'&&(!receipt||!Number.isFinite(amount)||amount!==Number(tx.amount)))return json(409,{success:false,error:'M-Pesa callback failed payment identity checks'});
   const targetId=tx.order_id||tx.invoice_id;const targetType=tx.order_id?'order':'invoice';const {data,error:applyError}=await db.rpc('apply_customer_payment_provider_event',{p_provider:'mpesa',p_provider_event_id:`mpesa:${checkout}:${resultCode}`,p_event_type:status==='successful'?'payment.success':'payment.failed',p_status:status,p_amount:Number.isFinite(amount)&&amount>0?amount:Number(tx.amount),p_currency:'KES',p_order_id:tx.order_id,p_invoice_id:tx.invoice_id,p_provider_transaction_id:checkout,p_provider_reference:receipt||checkout,p_payload:body});if(applyError||data?.success===false){console.error('M-Pesa callback reconciliation failed',{checkout,error:applyError?.message??(data as {error?:string}|null)?.error??'reconciliation returned success=false'});return json(500,{success:false,error:'Payment callback could not be reconciled; provider retry or staff reconciliation is required'});}return json(200,{success:true,status,target_id:targetId,target_type:targetType,reconciliation:data||null});
 }
 const secret=Deno.env.get('PAYMENT_CARD_WEBHOOK_SECRET')||Deno.env.get('PAYMENT_WEBHOOK_SECRET');if(!secret)return json(501,{success:false,error:'Card callback secret is not configured'});const supplied=clean(req.headers.get('x-payment-signature'));if(!supplied)return json(401,{success:false,error:'Missing callback signature'});const raw=rawBody;/* HMAC-SHA256 of the raw body. This used to call crypto.subtle.sign with an extra algorithm argument, which threw on every request (HTTP 500) and meant no card payment could ever be confirmed. */const expected=await hmacSha256Hex(secret,raw);if(!constantTimeEqual(supplied.replace(/^sha256=/i,'').toLowerCase(),expected.toLowerCase()))return json(401,{success:false,error:'Invalid callback signature'});
 const eventId=clean(body.event_id)||clean(body.id)||clean(body.transaction_id);const providerTx=clean(body.provider_transaction_id)||clean(body.transaction_id);const amount=Number(body.amount);const status=String(body.status||'').toLowerCase();const orderId=clean(body.order_id);const invoiceId=clean(body.invoice_id);if(!eventId||!providerTx||!Number.isFinite(amount)||!['successful','success','paid','failed','failure'].includes(status))return json(400,{success:false,error:'Invalid card callback'});/* Card payments are stored under the gateway's provider name (payment_gateway_methods.provider, 'card_gateway' by default), not the literal 'card'. Applying the event under the wrong name answers "Payment transaction not found" and the order never becomes paid, so use the name recorded on the transaction. */const {data:cardTx}=await db.from('payment_transactions').select('provider').eq('provider_transaction_id',providerTx).eq('method','card').order('created_at',{ascending:false}).limit(1).maybeSingle();const cardProvider=cardTx?.provider||'card_gateway';const {data,error}=await db.rpc('apply_customer_payment_provider_event',{p_provider:cardProvider,p_provider_event_id:eventId,p_event_type:status==='failed'||status==='failure'?'payment.failed':'payment.success',p_status:status,p_amount:amount,p_currency:clean(body.currency)||'KES',p_order_id:orderId,p_invoice_id:invoiceId,p_provider_transaction_id:providerTx,p_provider_reference:clean(body.reference),p_payload:body});if(error||data?.success===false)return json(500,{success:false,error:'Card payment callback could not be applied; provider retry or staff reconciliation is required'});return json(200,data||{success:true});
});
