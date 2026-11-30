import sys,json,hmac,hashlib,time; sys.path.insert(0,'/tmp/dbtest')
from webhooks import *
print('=== Card payment, whole chain through the real functions')
o=new_order('cf'); OC=o['order_id']; TOT=float(o['total'])
body={'target_type':'order','target_id':OC,'email':o['email'],'phone':o['phone'],'payment_method':'card','gateway_key':'card','idempotency_key':'cf-'+RUN,'return_url':ORIGIN+'/payment-return'}
reset(); code,r=http('POST','/fn/payment-initiate',body)
check('card initiate returns a hosted checkout URL', code==200 and r.get('success') and str(r.get('checkout_url','')).startswith('https://pay.card.test/'), (code,str(r)[:200]))
cc=[c for c in mock() if c['service']=='card']
check('provider called once with the bearer secret', len(cc)==1 and cc[0]['headers'].get('authorization')=='Bearer card-secret', len(cc))
check('amount sent to the provider equals the order total', bool(cc) and float(cc[0]['body']['amount'])==TOT)
ptx=q1(f"select provider_transaction_id from public.payment_transactions where order_id='{OC}' order by created_at desc limit 1"); check('provider transaction id stored', bool(ptx) and ptx.startswith('CARD-TX-'), ptx)
ev={'event_id':f'evt-cf-{RUN}','status':'paid','amount':TOT,'currency':'KES','order_id':OC,'provider_transaction_id':ptx,'reference':'CARD-REF'}
rb=json.dumps(ev).encode(); sig=hmac.new(b'pay-webhook-secret',rb,hashlib.sha256).hexdigest()
code,r=raw('POST','/fn/payment-callback',rb,{'Content-Type':'application/json','x-payment-signature':'sha256='+sig}); check('provider callback marks the order paid', code==200 and q1(f"select payment_status from public.orders where id='{OC}'")=='paid', (code,r[:160]))
print(f"{sum(1 for _,c in results if c)}/{len(results)}")
