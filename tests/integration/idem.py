import sys,json,time; sys.path.insert(0,'/tmp/dbtest')
exec(open('/tmp/dbtest/pricing.py').read().split("print('=== Delivery charges')")[0])
run(f"insert into public.coupons(code,coupon_type,discount_value,min_order_value,max_uses,is_active) values ('LAST{RUN}','percentage',10,0,1,true)")
c=q1(f"select id from public.coupons where code='LAST{RUN}'")
PH=phone()
phone=lambda: PH
key=f"idemlast{RUN}"
a=order([{"product_id":P1,"quantity":2}],coupon=c,key=key); print('first call :',a.get('success'),a.get('order_id'),a.get('error'))
b=order([{"product_id":P1,"quantity":2}],coupon=c,key=key); print('retry call :',b.get('success'),b.get('order_id'),b.get('error'))
check('retry with the same key after using the LAST coupon use returns the same order', b.get('order_id')==a.get('order_id'), b)
key2=f"idemlast2{RUN}"
x=order([{"product_id":P1,"quantity":2}],key=key2); y=order([{"product_id":P1,"quantity":2}],key=key2)
check('retry without a coupon returns the same order', x.get('order_id')==y.get('order_id'), y)
print(f"{sum(1 for _,c in results if c)}/{len(results)}")
