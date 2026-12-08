import sys,json,hmac,hashlib,time; sys.path.insert(0,'/tmp/dbtest')
from webhooks import *
OWNER='11111111-1111-1111-1111-111111111111'; CUSTU='44444444-4444-4444-4444-444444444444'
run("update public.payment_gateway_methods set is_enabled=true where gateway_key in ('mpesa','card')")
http('POST','/__mock/config',{'mpesaStk':'ok'})
run(f"insert into auth.users(id,email,email_confirmed_at) values ('{CUSTU}','cust@example.co.ke',now()) on conflict do nothing; insert into public.customers(name,email,phone) select 'Cust One','cust@example.co.ke','0700111222' where not exists (select 1 from public.customers where email='cust@example.co.ke')")
CUS=q1("select id from public.customers where email='cust@example.co.ke'"); print('portal customer:',CUS)
def mk_invoice(item_price,qty=1):
    inv=call('authenticated',f"select public.create_invoice_transaction('{CUS}',NULL,NULL,'Cust One','cust@example.co.ke','0700111222','Nairobi',16,current_date+14,'Floor coating')",sub=OWNER)
    I=q1("select id from public.invoices order by created_at desc limit 1")
    call('authenticated',f"select public.add_invoice_item_transaction('{I}','Coating',{qty},{item_price})",sub=OWNER)
    call('authenticated',f"select public.transition_invoice_lifecycle('{I}','sent',NULL)",sub=OWNER)
    return I
def pay(I,key,email='cust@example.co.ke',method='mpesa'):
    body={'target_type':'invoice','target_id':I,'email':email,'phone':'0711000222','payment_method':method,'gateway_key':method,'idempotency_key':key+RUN,'return_url':ORIGIN+'/payment-return'}
    reset(); return http('POST','/fn/payment-initiate',body)
print('=== A. Invoice with whole-shilling total (1,000 + 16% VAT = 1,160)')
I=mk_invoice(1000); tot=q1(f"select total_amount from public.invoices where id='{I}'"); print('   invoice total:',tot)
code,r=pay(I,'ia'); check('portal customer starts an M-Pesa payment for the invoice', code==200 and r.get('success'), (code,str(r)[:200]))
stk=[c for c in mock() if 'stkpush' in c['path']]; check('STK amount equals the invoice balance', stk and stk[0]['body'].get('Amount')==1160, stk[0]['body'].get('Amount') if stk else None)
code,bad=pay(I,'ib',email='someone-else@example.co.ke'); check("another person's email cannot pay the invoice", code>=400 and not bad.get('success'), (code,str(bad)[:140])); print('   ->',str(bad)[:140])
CKO=q1(f"select provider_transaction_id from public.payment_transactions where invoice_id='{I}' order by created_at desc limit 1"); MR=q1(f"select provider_reference from public.payment_transactions where invoice_id='{I}' order by created_at desc limit 1")
cb={'Body':{'stkCallback':{'MerchantRequestID':MR,'CheckoutRequestID':CKO,'ResultCode':0,'ResultDesc':'ok','CallbackMetadata':{'Item':[{'Name':'Amount','Value':1160},{'Name':'MpesaReceiptNumber','Value':'INVREC'+RUN},{'Name':'PhoneNumber','Value':254711000222}]}}}}
code,r=http('POST','/fn/payment-callback?secret=cb-secret-123',cb,{'x-payment-provider':'mpesa'}); check('success callback accepted', code==200, (code,str(r)[:160]))
st=q1(f"select status||'/'||amount_paid from public.invoices where id='{I}'"); check('invoice becomes paid with the full amount', st.startswith('paid/1160'), st)
check('customer is told their payment was received', int(q1(f"select count(*) from public.communication_outbox where recipient='cust@example.co.ke' and subject ilike 'Payment received%' and created_at>now()-interval '2 minutes'"))>=1)
print('=== B. Invoice whose VAT produces cents (2,345 + 16% = 2,720.20)')
I2=mk_invoice(2345); tot=q1(f"select total_amount from public.invoices where id='{I2}'"); print('   invoice total:',tot)
code,r=pay(I2,'ic'); print('   M-Pesa initiate ->',code,str(r)[:240])
check('a VAT-inclusive invoice total with cents can be paid by M-Pesa', code==200 and r.get('success'), (code,str(r)[:200]))
print(f"\n{sum(1 for _,c in results if c)}/{len(results)} checks passed")
