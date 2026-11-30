import sys,json,hmac,hashlib,time; sys.path.insert(0,'/tmp/dbtest')
from webhooks import *
print('=== Card callback through the real payment-callback (card branch)')
o=new_order('cc'); OC=o['order_id']; TOT=float(o['total'])
ok,a=call('service_role',f"select public.create_payment_attempt_atomic_360('order','{OC}','card','card','card_gateway',{TOT},'KES','254712345678','cc-{RUN}','{'c'*64}',NULL)"); check('card attempt created with provider card_gateway (as payment-initiate does)', ok and a.get('success'), a)
TX=a['payment_transaction_id']; run(f"update public.payment_transactions set provider_transaction_id='CARD-TX-{RUN}' where id='{TX}'")
ev={'event_id':f'evt-card-{RUN}','status':'successful','amount':TOT,'currency':'KES','order_id':OC,'provider_transaction_id':f'CARD-TX-{RUN}','reference':f'CARD-REF-{RUN}'}
rb=json.dumps(ev).encode(); sig=hmac.new(b'pay-webhook-secret',rb,hashlib.sha256).hexdigest(); H={'Content-Type':'application/json'}
code,r=raw('POST','/fn/payment-callback',rb,{**H,'x-payment-signature':'sha256='+'0'*64}); check('card callback: forged signature rejected (401, not a crash)', code==401, (code,r))
code,r=raw('POST','/fn/payment-callback',rb,H); check('card callback: unsigned request rejected', code==401, (code,r))
check('order unpaid after forged callbacks', q1(f"select payment_status from public.orders where id='{OC}'")=='pending')
code,r=raw('POST','/fn/payment-callback',rb,{**H,'x-payment-signature':'sha256='+sig}); check('card callback: signed event accepted', code==200, (code,r[:160]))
check('card payment marks the order PAID', q1(f"select payment_status from public.orders where id='{OC}'")=='paid')
code,r=raw('POST','/fn/payment-callback',rb,{**H,'x-payment-signature':'sha256='+sig}); check('card callback: duplicate delivery is harmless', code==200 and q1(f"select count(*) from public.payment_transactions where order_id='{OC}' and status='successful'")=='1', (code,r[:120]))
bad=dict(ev,event_id=f'evt-card-b-{RUN}',amount=1.0); bb=json.dumps(bad).encode()
code,r=raw('POST','/fn/payment-callback',bb,{**H,'x-payment-signature':'sha256='+hmac.new(b'pay-webhook-secret',bb,hashlib.sha256).hexdigest()}); check('card callback: wrong amount not accepted', code>=400 or not json.loads(r).get('success',True), (code,r[:140]))
print(f"{sum(1 for _,c in results if c)}/{len(results)}")
