import sys, shutil, re, pathlib
src, root = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
def make(name):
    d = root/name; shutil.copytree(src, d); return d
def sub(d, f, old, new):
    p = d/f; t = p.read_text(); assert t.count(old)==1, (name, old, t.count(old)); p.write_text(t.replace(old,new))
CAP_OLD = 'IN IF capped /\\ n >= RoundCap THEN Filed(s) ELSE s'
CAP_NEW = 'IN IF capped /\\ n >= RoundCap /\\ r.round < RoundCap THEN Filed(s) ELSE s'
M='TaskLifecycle.tla'; CFG='TaskLifecycle.cfg'
name='cap-no-rehail'; d=make(name); sub(d,M,CAP_OLD,CAP_NEW)
name='cap-no-rehail-without-conjunct'; d=make(name); sub(d,M,CAP_OLD,CAP_NEW)
t=(d/M).read_text(); a=t.index('    \\* A new reject at the cap always'); b=t.index('\\* Safety: grading can always'); (d/M).write_text(t[:a]+'\n'+t[b:])
PROBES = '''ProbeNoGradeUnderCapHold ==
    [][\\A t \\in Tasks : (\\E v \\in Verdicts : Grade(t, v)) =>
         ~(task[t].hold = "captain" /\\ task[t].round >= RoundCap)]_vars
ProbeAnswerFreshWindow ==
    [][\\A t \\in Tasks : (task[t].hold = "captain" /\\ task'[t].hold = "none") =>
         ~task'[t].elapsed]_vars
TypeOK ==
'''
def probes(d):
    sub(d,M,'TypeOK ==\n',PROBES)
    (d/CFG).write_text((d/CFG).read_text()+'PROPERTY ProbeNoGradeUnderCapHold\nPROPERTY ProbeAnswerFreshWindow\n')
name='probes-target'; probes(make(name))
name='probes-no-grade-wait'; d=make(name); probes(d); sub(d,M,'    /\\ ~(r.hold = "captain" /\\ r.round >= RoundCap)\n','')
name='probes-stale-window'; d=make(name); probes(d); sub(d,M,'                                !.elapsed = FALSE,\n                                !.entries = IF keep','                                !.entries = IF keep')
name='invariant-only'; d=make(name); sub(d,M,'/\\ r.misses \\in 0..K','/\\ r.misses \\in 0..(K - 1)')
name='multiline-cfg'; d=make(name); sub(d,CFG,'PROPERTY TerminalOrHail\n','PROPERTIES\n    TerminalOrHail\n')
name='wrong-violates-line'; d=make(name); sub(d,'variants/hail-once.cfg','Violates: TerminalOrHail.','Violates: none.')
name='broken-model'; d=make(name); sub(d,M,'Min(a, b) == IF','Min(a, b) == IFF')
