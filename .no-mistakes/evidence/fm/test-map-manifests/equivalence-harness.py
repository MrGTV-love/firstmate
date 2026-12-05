import os, sys, subprocess, re, fnmatch, json, queue, time
from concurrent.futures import ThreadPoolExecutor
S=sys.argv[1]; W=sys.argv[2]; N=18
def git(repo,*a): return subprocess.run(['git','-C',repo,*a],capture_output=True,text=True,check=True).stdout
new=git(S+'/new','ls-files').splitlines(); old=git(S+'/old','ls-files').splitlines()
common=sorted(set(new)&set(old))
globs=set()
for f in os.listdir(S+'/new/tests/manifests/families'):
    if f.endswith('.paths'):
        for l in open(S+'/new/tests/manifests/families/'+f):
            if l.strip() and not l.startswith('#'): globs.add(l.split('\t')[0])
# patterns of every case arm in the base map
src=subprocess.run(['git','-C',W,'show','69cd9ae0b:bin/fm-test-run.sh'],capture_output=True,text=True).stdout
body=src[src.index('families_for_changed_path() {'):src.index('select_changed() {')].replace('\\\n','')
for l in body.splitlines():
    m=re.match(r'^\s{4}([^\s#(][^\s()]*)\)\s*$',l)
    if m:
        for p in m.group(1).split('|'):
            if p!='*': globs.add(p.strip())
synth=set()
for g in globs:
    base=re.sub(r'\[[^\]]*\]','a',g)
    for rep in ('zzsynth','','-zz/deep'):
        p=base.replace('*',rep).replace('?','z')
        p=p.rstrip('/')
        if p and not p.endswith('/') and '//' not in p and not p.startswith('/'):
            synth.add(p)
synth={p for p in synth if not os.path.lexists(S+'/new/'+p) and not os.path.lexists(S+'/old/'+p) and not p.endswith('.paths')}
def matches(p): return any(fnmatch.fnmatchcase(p,g) for g in globs)
import random; random.seed(1)
rest=[p for p in common if not (matches(p) or p.startswith('bin/'))]
keep=set(random.sample(rest,60))
cases=[('modify',p) for p in common if matches(p) or p.startswith('bin/') or p in keep]+[('add',p) for p in sorted(synth)]+[('delete',p) for p in common if matches(p)]
mode=sys.argv[3] if len(sys.argv)>3 else 'all'
print('globs',len(globs),'tracked',len(common),'synth',len(synth),'cases',len(cases),flush=True)
env=dict(os.environ)
pools={}
for r in ('old','new'):
    q=queue.Queue()
    for i in range(N): q.put(f'{S}/{r}-{i}')
    pools[r]=q
def run(r,kind,p):
    repo=pools[r].get()
    try:
        fp=os.path.join(repo,p); created=[]
        if kind=='modify':
            if os.path.islink(fp):
                t=os.readlink(fp); os.remove(fp); os.symlink(t+'x',fp)
            else:
                m=os.stat(fp).st_mode; os.chmod(fp,m^0o111)
        elif kind=='delete': os.remove(fp)
        else:
            d=os.path.dirname(fp); miss=[]
            while d and not os.path.exists(d): miss.append(d); d=os.path.dirname(d)
            if not os.path.isdir(d): return None
            os.makedirs(os.path.dirname(fp),exist_ok=True); open(fp,'w').close(); created=miss
        try:
            c=subprocess.run(['bash',repo+'/bin/fm-test-run.sh','--list','--changed','--base','HEAD'],cwd=repo,capture_output=True,text=True,env=env,timeout=300)
            st=subprocess.run(['git','-C',repo,'status','--porcelain','-uall'],capture_output=True,text=True).stdout
            return (c.returncode,c.stdout.replace(repo,'ROOT'),c.stderr.replace(repo,'ROOT'),bool(st.strip()))
        finally:
            if kind=='add':
                os.remove(fp)
                for d in created: os.rmdir(d)
            else: subprocess.run(['git','-C',repo,'checkout','-q','--',p],check=True)
    finally: pools[r].put(repo)
out=S+'/results.jsonl'
done=set()
if os.path.exists(out):
    for l in open(out): j=json.loads(l); done.add((j['kind'],j['path']))
todo=[c for c in cases if c not in done]
t0=time.time()
def both(c):
    if time.time()-t0>420: return
    a=run('old',*c); b=run('new',*c)
    return (c,a,b)
with ThreadPoolExecutor(N) as ex, open(out,'a') as f:
    for res in ex.map(both,todo):
        if res:
            c,a,b=res
            f.write(json.dumps({'kind':c[0],'path':c[1],'old':a,'new':b})+'\n'); f.flush()
n=sum(1 for _ in open(out))
print('completed',n,'of',len(cases),'secs',int(time.time()-t0))
