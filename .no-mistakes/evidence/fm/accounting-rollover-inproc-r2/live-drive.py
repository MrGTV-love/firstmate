import hashlib,json,os,shutil,signal,subprocess,sys,time,fcntl,stat
from pathlib import Path
WT=Path(sys.argv[1]); T=Path(sys.argv[2]).resolve()
code=T/"code"; code.mkdir()
for n in ("fm-github-accounting.py","fm-duration.py","fm-proc-budget-tree.py","fm-proc-info.py"):
    shutil.copy2(WT/"bin"/n, code/n)
OWNER=code/"fm-github-accounting.py"
fake=T/"fake"; fake.mkdir()
def tool(d,n,b):
    p=d/n; p.write_text("#!/bin/sh\n"+b); p.chmod(0o700)
tool(fake,"gh-axi","printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'\n")
BASE={k:v for k,v in os.environ.items() if not k.startswith(("FM_","XDG_","NO_MISTAKES"))}
BASE["PATH"]=str(fake)+":/usr/bin:/bin:/usr/sbin:/sbin"; BASE["PYTHONDONTWRITEBYTECODE"]="1"
roots=[]
def env(state,**kw):
    e=dict(BASE,FM_STATE_OVERRIDE=str(T/state)); e.update(kw); return e
def cli(e,*a,check=True,owner=OWNER):
    r=subprocess.run([sys.executable,str(owner),*a],env=e,capture_output=True,text=True,timeout=90)
    if check and r.returncode: raise AssertionError((a,r.returncode,r.stdout,r.stderr))
    return r
def status(e): return json.loads(cli(e,"status").stdout)
def recs(e,kind): return [json.loads(l) for l in cli(e,"records","--kind",kind).stdout.splitlines()]
def alive(p):
    r=subprocess.run(["/bin/ps","-o","stat=","-p",str(p)],capture_output=True,text=True)
    return bool(r.stdout.strip()) and not r.stdout.strip().startswith("Z")
def wait(pred,t=30):
    end=time.time()+t
    while time.time()<end:
        v=pred()
        if v: return v
        time.sleep(0.25)
    raise AssertionError("timeout")
def log(*a): print(*a,flush=True)
def start(e):
    roots.append(e); return json.loads(cli(e,"start").stdout)

def s_darwin():
    log("\n=== SCENARIO darwin-native-scan")
    callers=T/"callers"; callers.mkdir()
    (callers/"gh").write_text("sleep 8\ntrue\n")
    gh=str(callers/"gh")
    for label,extra,want in (("default",{},"darwin-kern-procargs2"),("force-ps-0",{"FM_GITHUB_ACCOUNTING_FORCE_PS":"0"},"darwin-kern-procargs2"),
                       ("force-ps-1",{"FM_GITHUB_ACCOUNTING_FORCE_PS":"1"},"ps-command-line-projection")):
        e=env("s-"+label,**extra); start(e)
        cenv=dict(BASE,LEAK_MARKER="ENVSECRET123")
        # parent with EMPTY argv[0], long (>64KiB) argv caller
        parent=subprocess.Popen(["","-c",'/bin/bash "$0" pr view --body TOPSECRET; true',gh],executable="/bin/bash",env=cenv)
        big=subprocess.Popen(["/bin/bash",gh,"issue","list","--search","B"*150000,"--json","TAILSECRET"],env=cenv)
        time.sleep(4); parent.wait(); big.wait(); time.sleep(2); cli(e,"stop")
        rows=recs(e,"process")
        mine=[r for r in rows if r["ppid"]==parent.pid or r["pid"]==big.pid]
        for r in mine:
            r2=dict(r,ancestors=r["ancestors"][:2]); log(label,json.dumps(r2)[:900])
        ids={r["pid"] for r in mine}
        blob=json.dumps(rows)
        for s in ("ENVSECRET123","TOPSECRET","TAILSECRET","BBBBBBBB"): assert s not in blob,(label,s)
        assert len(ids)==2,(label,ids)
        assert all(r["argv_source"]==want for r in mine),label
        if want.startswith("darwin"):
            b=[r for r in mine if r["pid"]==big.pid][0]["argv"]; assert b==["bash","gh","issue","list","[REDACTED]","[REDACTED]","--json","[REDACTED]"] or b[:4]==["bash","gh","issue","list"],b
        ends=[r for r in recs(e,"process_end") if r["pid"] in ids]
        assert len(ends)>=2,ends
        log("PASS",label,"source",want,"process_end rows",len(ends))
    # custom ps first on PATH
    cps=T/"customps"; cps.mkdir(); tool(cps,"ps","printf '%s\\n' '4242 0 Sun Nov  1 13:00:00 2026 /fixture/gh pr list'\nexec /bin/ps \"$@\" >/dev/null\n")
    tool(cps,"ps","printf '%s\\n' '4242 0 Sun Nov  1 13:00:00 2026 /fixture/gh pr list'\n")
    e=env("s-customps",PATH=str(cps)+":"+BASE["PATH"]); start(e); time.sleep(3); cli(e,"stop")
    r=recs(e,"process"); log("custom ps rows",[(x["pid"],x["argv"],x["argv_source"]) for x in r])
    assert {x["pid"] for x in r}=={4242} and r[0]["argv_source"]=="ps-command-line-projection"
    log("PASS custom-ps fallback")

def s_cpu():
    log("\n=== SCENARIO cpu comparison (owner run --duration 30, children included)")
    for label,extra in (("darwin-inproc",{}),("forced-ps",{"FM_GITHUB_ACCOUNTING_FORCE_PS":"1"})):
        e=env("cpu-"+label,**extra)
        r=subprocess.run(["/usr/bin/time","-p",sys.executable,str(OWNER),"run","--duration","30"],env=e,capture_output=True,text=True,timeout=120)
        s=recs(e,"sampling")
        log(label,"rc",r.returncode,r.stderr.replace("\n"," "),"scans",sum(x["scans"] for x in s),"failures",sum(x["failures"] for x in s))
        assert r.returncode==0 and sum(x["failures"] for x in s)==0

def s_rollover():
    log("\n=== SCENARIO code-digest rollover")
    e=env("roll"); a=start(e); log("started",a)
    assert len(a["code_sha256"])==64
    assert start(e)["pid"]==a["pid"]; log("repeat start idempotent")
    t=time.time(); (code/"fm-proc-info.py").open("a").write("\n# changed\n")
    wait(lambda: status(e)["state"]=="stopped",25); log("owner exited %.1fs after sibling edit"%(time.time()-t))
    o=recs(e,"owner"); log([(x["action"],x["run_id"][:6]) for x in o]); assert o[-1]["action"]=="code-rollover"
    b=start(e); assert b["code_sha256"]!=a["code_sha256"]; log("restart digest changed",a["code_sha256"][:12],"->",b["code_sha256"][:12])
    # start replaces immediately after main edit
    OWNER.open("a").write("\n# changed main\n")
    c=start(e); log("start after main edit",c)
    assert c["pid"]!=b["pid"] and c["code_sha256"]!=b["code_sha256"] and not alive(b["pid"])
    # main unreadable: no rollover, start leaves owner
    other=T/"copy2.py"
    os.chmod(OWNER,0); time.sleep(17); st=status_other(e); os.chmod(OWNER,0o755)
    log("after 17s with main unreadable:",st); assert st["pid"]==c["pid"]
    time.sleep(16); assert status(e)["pid"]==c["pid"]; log("restored identical bytes: owner kept")
    cli(e,"stop")
    # synthetic legacy lock without code_sha256
    (T/"syn"/"github-accounting").mkdir(parents=True)
    f=open(T/"syn"/"github-accounting"/"owner.lock","w"); json.dump({"state":"running","pid":os.getpid(),"run_id":"abc"},f); f.flush(); fcntl.flock(f,fcntl.LOCK_EX)
    r=cli(env("syn"),"start"); log("legacy lock start:",r.returncode,r.stdout.strip()); assert json.loads(r.stdout)["run_id"]=="abc" and not (T/"syn/github-accounting/stop").exists()
    f.close(); log("PASS rollover")
def status_other(e):
    return json.loads(cli(e,"status",owner=WT/"bin/fm-github-accounting.py").stdout)

def fd2(pid):
    r=subprocess.run(["/usr/sbin/lsof","-a","-p",str(pid),"-d","2","-F","in"],capture_output=True,text=True).stdout
    return {l[0]:l[1:] for l in r.split()}
def s_log():
    log("\n=== SCENARIO runtime owner.log bounding")
    e=env("logs"); a=start(e); p=T/"logs/github-accounting/owner.log"
    before=p.stat().st_ino
    with p.open("ab") as f:
        for i in range(8000): f.write(b"line %06d ................\n"%i)
    n=p.stat().st_size; log("inflated to",n,"inode",before)
    wait(lambda:p.stat().st_size<=32768,25)
    data=p.read_bytes(); h=fd2(a["pid"]); log("trimmed size",len(data),"inode",p.stat().st_ino,"owner fd2",h,"ends",data[-30:],"NULs",data.count(0))
    assert len(data)==32768 and b"\0" not in data and data.endswith(b"line 007999 ................\n") and int(h["i"])==p.stat().st_ino
    assert status(e)["pid"]==a["pid"]
    # adversarial: swap in a symlink under a live owner
    victim=T/"victim"; victim.write_bytes(b"V"*100000)
    moved=p.with_name("owner.log.moved"); p.rename(moved); p.symlink_to(victim)
    wait(lambda:not alive(a["pid"]),25)
    log("owner exited on symlinked log; victim size",victim.stat().st_size,"intact",victim.read_bytes()==b"V"*100000)
    tail=moved.read_bytes()[32768:]; log("stderr appended after trimmed bytes:",tail.decode()[-300:],"NULs",moved.read_bytes().count(0))
    assert victim.read_bytes()==b"V"*100000 and b"unavailable" in tail and 0 not in moved.read_bytes()
    r=cli(e,"start",check=False); log("start with symlink log: rc",r.returncode,r.stderr.strip()); assert r.returncode==1 and victim.stat().st_size==100000
    p.unlink(); os.mkfifo(p); r=cli(e,"start",check=False); log("start with FIFO log: rc",r.returncode,r.stderr.strip()); assert r.returncode==1
    p.unlink(); p.mkdir(); r=cli(e,"start",check=False); log("start with directory log: rc",r.returncode); assert r.returncode==1
    log("PASS log")

def s_children():
    log("\n=== SCENARIO child cleanup on stop")
    cps=T/"hangps"; cps.mkdir()
    pids=T/"pids"; pids.mkdir()
    tool(cps,"ps",f'for a in "$@"; do case "$a" in *lstart*) sleep 600 & echo $! > {pids}/grand; echo $$ > {pids}/ps; exit 0;; esac; done\nexec /bin/ps "$@"\n')
    tool(cps,"gh-axi",f'sleep 600 & echo $! > {pids}/qgrand; echo $$ > {pids}/q; wait\n')
    e=env("kids",PATH=str(cps)+":"+BASE["PATH"]); a=start(e)
    wait(lambda:all((pids/n).exists() and (pids/n).read_text().strip() for n in ("grand","qgrand","q","ps")),30)
    ids={n:int((pids/n).read_text()) for n in ("ps","grand","q","qgrand")}
    time.sleep(2)
    log("before stop alive",{n:alive(p) for n,p in ids.items()})
    assert alive(ids["grand"]) and alive(ids["q"]) and alive(ids["qgrand"])
    t=time.time(); cli(e,"stop"); log("stop took %.2fs"%(time.time()-t))
    time.sleep(1); after={n:alive(p) for n,p in ids.items()}; log("after stop alive",after)
    for p in ids.values():
        if alive(p): os.kill(p,9)
    assert not any(after.values()); log("PASS children")

def s_scope():
    log("\n=== SCENARIO host-scope state root")
    home=T/"acct"; home.mkdir(); fmh=T/"fmhome"; (fmh/"state/github-accounting").mkdir(parents=True)
    (fmh/"state/github-accounting/keep").write_text("old")
    cases=[("host+HOME",dict(FM_GITHUB_ACCOUNTING_HOST_SCOPE="1",HOME=str(home),FM_HOME=str(fmh),FM_STATE_OVERRIDE=""),home/".local/state/firstmate/github-accounting"),
      ("host+XDG",dict(FM_GITHUB_ACCOUNTING_HOST_SCOPE="1",HOME=str(home),XDG_STATE_HOME=str(T/"xdg"),FM_HOME=str(fmh)),T/"xdg/firstmate/github-accounting"),
      ("override wins",dict(FM_GITHUB_ACCOUNTING_HOST_SCOPE="1",XDG_STATE_HOME=str(T/"xdg2"),FM_STATE_OVERRIDE=str(T/"ovr")),T/"ovr/github-accounting"),
      ("default",dict(FM_HOME=str(fmh),HOME=str(home)),fmh/"state/github-accounting")]
    for name,kw,want in cases:
        e=dict(BASE,**kw); a=start(e)
        lock=want/"owner.lock"; got=json.loads(lock.read_text()); log(name,"->",str(lock).replace(str(T),"$T"),"pid",got["pid"])
        assert got["pid"]==a["pid"]; cli(e,"stop")
        assert sorted(p.name for p in (fmh/"state/github-accounting").iterdir())==["keep"] or name=="default"
    assert (fmh/"state/github-accounting/keep").read_text()=="old" and not (T/"xdg2").exists()
    log("PASS scope")

fails=[]
try:
    for f in (s_darwin,s_cpu,s_rollover,s_log,s_children,s_scope):
        try: f()
        except Exception:
            import traceback; traceback.print_exc(); fails.append(f.__name__)
finally:
    for e in roots:
        try: cli(e,"stop",check=False)
        except Exception as x: log("stop err",x)
log("\nFAILED:",fails)
