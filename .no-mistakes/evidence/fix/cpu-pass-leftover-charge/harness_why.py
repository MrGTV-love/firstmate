import importlib.util,sys,subprocess,re
s=importlib.util.spec_from_file_location('e',sys.argv[1]+'/bin/fm-cpu-pass.py');e=importlib.util.module_from_spec(s);s.loader.exec_module(e)
st=e.judge_attempts(sys.argv[2],set())
for p,v in sorted(st.items()):
    if v['state']=='held' and 'proof' not in p:
        print(v['record']['run'],v.get('reasons') or v.get('reason'),v['processes'],v.get('possible',[])[:6])
pids={str(i[0]) for v in st.values() for i in list(v.get('possible',[]))+list(v['processes'])}
if pids: print(subprocess.run(['/bin/ps','-o','pid,ppid,stat,lstart,command','-p',','.join(sorted(pids))],capture_output=True,text=True).stdout[:3000])
