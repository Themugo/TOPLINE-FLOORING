import sys,json; sys.path.insert(0,'/tmp/dbtest')
from h import *
OWNER='11111111-1111-1111-1111-111111111111'; CUST='44444444-4444-4444-4444-444444444444'; SALES='55555555-5555-5555-5555-555555555555'; STRANGER='66666666-6666-6666-6666-666666666666'
run(f"INSERT INTO auth.users(id,email,email_confirmed_at) VALUES ('{STRANGER}','stranger@example.co.ke',now()) ON CONFLICT DO NOTHING")
tables=[l for l in run("select table_name from information_schema.tables where table_schema='public' and table_type='BASE TABLE' order by 1")[1].split('\n') if l and l not in('BEGIN','COMMIT')]
def count(t,role,sub=None):
    rc,out,err=run(f"select count(*) from public.{t}",role=role,sub=sub)
    if rc!=0: return 'denied'
    l=last(out); return int(l[-1]) if l else 0
print(f"{'table':38}{'total':>6}{'anon':>8}{'stranger':>10}{'customer':>10}{'sales':>8}{'owner':>8}")
for t in tables:
    total=count(t,'postgres')
    if total==0: continue
    print(f"{t:38}{total:>6}{str(count(t,'anon')):>8}{str(count(t,'authenticated',STRANGER)):>10}{str(count(t,'authenticated',CUST)):>10}{str(count(t,'authenticated',SALES)):>8}{str(count(t,'authenticated',OWNER)):>8}")
