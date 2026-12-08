import json,urllib.request,urllib.error,subprocess
OWNER='11111111-1111-1111-1111-111111111111'
tok=lambda c: subprocess.run(['node','/tmp/dbtest/jwt.mjs',json.dumps(c)],capture_output=True,text=True).stdout.strip()
owner=tok({'role':'authenticated','sub':OWNER,'email':'owner@topline.test'}); anon=tok({'role':'anon'})
def call(method,path,token,body=None,extra=None):
    h={'Authorization':'Bearer '+token,'apikey':token,'Content-Type':'application/json','Accept':'application/json'}; h.update(extra or {})
    req=urllib.request.Request('http://127.0.0.1:3001'+path,data=json.dumps(body).encode() if body is not None else None,method=method,headers=h)
    try:
        with urllib.request.urlopen(req,timeout=20) as r: return r.status,r.read().decode()
    except urllib.error.HTTPError as e: return e.code,e.read().decode()
# what Admin > Site Settings > "Save All Settings" sends (supabase-js upsert onConflict setting_key)
rows=[
 {'setting_key':'site_info','setting_value':{'name':'Topline Live','tagline':'Floors that last','logo_url':'','favicon_url':''}},
 {'setting_key':'contact','setting_value':{'email':'hello@toplinelive.co.ke','phone':'0711 222 333','phone_alt':'','whatsapp':'+254711222333','address':'Mombasa Rd, Nairobi'}},
 {'setting_key':'social_links','setting_value':{'facebook':'https://facebook.com/toplinelive','instagram':'','linkedin':'','twitter':''}},
 {'setting_key':'business_hours','setting_value':{'weekdays':{'open':'07:30','close':'19:00'},'saturday':{'open':'09:00','close':'15:00'},'sunday':'By appointment'}},
 {'setting_key':'footer','setting_value':{'copyright':'© Topline Live','show_social':True}},
 {'setting_key':'company','setting_value':{'tax_id':'P051234567Z','registration_number':'CPR/2020/123456'}},
]
for r in rows:
    code,b=call('POST','/site_settings?on_conflict=setting_key',owner,r,{'Prefer':'resolution=merge-duplicates,return=minimal'}); print('admin save',r['setting_key'],'->',code,b[:100])
code,b=call('POST','/site_settings?on_conflict=setting_key',anon,rows[1],{'Prefer':'resolution=merge-duplicates,return=minimal'}); print('visitor trying to save contact ->',code,b[:120])
code,b=call('GET','/site_settings?select=setting_key,setting_value',anon); vis=json.loads(b); print('visitor can read keys:',sorted(r['setting_key'] for r in vis))
json.dump(vis,open('/tmp/dbtest/anon_rows.json','w'))
code,b=call('GET','/site_settings?select=setting_key',owner); print('admin can read keys:',sorted(r['setting_key'] for r in json.loads(b)))
