import re,glob,json,urllib.request,urllib.parse,urllib.error,subprocess,sys
OWNER='11111111-1111-1111-1111-111111111111'
jwt=subprocess.run(['node','/tmp/dbtest/jwt.mjs',json.dumps({'role':'authenticated','sub':OWNER,'email':'owner@topline.test'})],capture_output=True,text=True).stdout.strip()
anon=subprocess.run(['node','/tmp/dbtest/jwt.mjs','{"role":"anon"}'],capture_output=True,text=True).stdout.strip()
def get(path,token):
    req=urllib.request.Request('http://127.0.0.1:3001'+path,headers={'Authorization':'Bearer '+token,'apikey':token,'Accept':'application/json'})
    try:
        with urllib.request.urlopen(req,timeout=20) as r: return r.status,r.read().decode()
    except urllib.error.HTTPError as e: return e.code,e.read().decode()
seen={};
for f in glob.glob(__import__('os').environ.get('REPO','.')+'/src/**/*.ts*',recursive=True):
    if f.endswith('database.ts'): continue
    s=open(f).read()
    for m in re.finditer(r"\.from\('([a-z_0-9]+)'\)\s*\.select\(\s*(['\"`])(.*?)\2",s,re.S):
        t,sel=m.group(1),re.sub(r'\s+','',m.group(3))
        if '${' in sel: continue
        seen.setdefault((t,sel),f.split('/src/')[-1])
print(len(seen),'distinct table queries in the frontend')
bad=[]
for (t,sel),f in sorted(seen.items()):
    code,body=get(f"/{t}?select={urllib.parse.quote(sel,safe='(),*:!.')}&limit=1",jwt)
    if code>=400:
        try: msg=json.loads(body).get('message','')[:110]; hint=json.loads(body).get('details') or json.loads(body).get('hint') or ''
        except Exception: msg=body[:110]; hint=''
        bad.append((f,t,sel[:90],code,msg,str(hint)[:80]))
print(len(bad),'queries rejected by PostgREST:')
for b in bad: print(' ',b)
