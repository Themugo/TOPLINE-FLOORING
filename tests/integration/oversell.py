import sys,json,threading,time,subprocess; sys.path.insert(0,'/tmp/dbtest')
from h import *
def q1(sql):
    rc,out,err=run(sql); l=last(out); return l[-1] if l else None
RUN=str(int(time.time())%1000000)
run(f"insert into public.products(name,slug,price,stock_quantity,in_stock,is_active,status) values ('Last Item {RUN}','last-item-{RUN}',500,1,true,true,'active')")
PID=q1(f"select id from public.products where slug='last-item-{RUN}'")
def order(i,res,qty=1):
    items=json.dumps([{"product_id":PID,"quantity":qty}])
    phone='07'+str(20000000+abs(hash((RUN,i)))%70000000)
    rc,out,err=run(f"select public.create_secure_customer_order('Buyer {i} Test','buyer{i}{RUN}@example.co.ke','{phone}','{items}'::jsonb,'',NULL,NULL,'Nairobi','bank_transfer','os-{RUN}-{i}')",role='anon')
    try: res[i]=json.loads(last(out)[-1])
    except Exception: res[i]={'success':False,'error':(err or out)[:120]}
print('=== Two customers, one item, same instant')
wins=0
for rnd in range(4):
    run(f"update public.products set stock_quantity=1 where id='{PID}'; delete from public.inventory_reservations where product_id='{PID}'")
    res={}; ts=[threading.Thread(target=order,args=(f'{rnd}a',res)),threading.Thread(target=order,args=(f'{rnd}b',res))]
    [t.start() for t in ts]; [t.join() for t in ts]
    ok=[k for k,v in res.items() if v.get('success')]; reserved=q1(f"select coalesce(sum(quantity),0) from public.inventory_reservations where product_id='{PID}' and status='reserved'")
    print(f"  round {rnd}: succeeded={ok} reserved_units={reserved} errors={[v.get('error') for v in res.values() if not v.get('success')]}")
    check(f'round {rnd}: exactly one buyer gets the last item', len(ok)==1 and float(reserved)==1, res)
print('=== Ten buyers, five in stock')
run(f"update public.products set stock_quantity=5 where id='{PID}'; delete from public.inventory_reservations where product_id='{PID}'")
res={}; ts=[threading.Thread(target=order,args=(f'm{i}',res)) for i in range(10)]; [t.start() for t in ts]; [t.join() for t in ts]
ok=[k for k,v in res.items() if v.get('success')]; reserved=q1(f"select coalesce(sum(quantity),0) from public.inventory_reservations where product_id='{PID}' and status='reserved'")
print('  succeeded:',len(ok),'reserved units:',reserved)
check('never more orders than stock (5 of 10)', len(ok)==5 and float(reserved)==5, (len(ok),reserved))
print(f"\n{sum(1 for _,c in results if c)}/{len(results)} checks passed")
