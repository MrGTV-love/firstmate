#!/usr/bin/env bash
# Behavior, custody, confinement, race, and action regression suite for orphan_in_flight.
# Supports FM_ORPHAN_CASE=<case-id> and FM_ORPHAN_PYTHON=<python-bin>.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-open-loops-orphan)
PY_BIN=${FM_ORPHAN_PYTHON:-python3}

should_run() {
  [ -z "${FM_ORPHAN_CASE:-}" ] || [ "$FM_ORPHAN_CASE" = "$1" ]
}

run_py_case() {
  local name=$1 script
  if ! should_run "$name"; then
    cat >/dev/null
    return 0
  fi
  script=$(cat)
  printf '=== CASE %s ===\n' "$name"
  local case_dir="$TMP_ROOT/$name"
  rm -rf -- "$case_dir"
  mkdir -p "$case_dir"
  FM_CASE_CODE=$script "$PY_BIN" - "$ROOT" "$case_dir" "$name" <<'PY'
import datetime as dt, errno, hashlib, importlib.util, json, os, re, shutil, stat, subprocess, sys, tempfile, time
from pathlib import Path
from unittest import mock

root, world_str, case_name = sys.argv[1:4]
root, world = Path(root), Path(world_str)
now = 1797020000
hours = lambda n: now - n * 3600
iso = lambda t: dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')

def bassert(cond, msg):
    if not cond:
        raise AssertionError(f'BEHAVIORAL_ASSERT_FAIL[{case_name}]: {msg}')

def mkhome(tag='h'):
    base = world / tag
    code, home, fake = base / 'code', base / 'home', base / 'fake'
    shutil.copytree(root / 'bin', code / 'bin')
    for sub in ('state', 'data', 'config', 'projects'):
        (home / sub).mkdir(parents=True, exist_ok=True)
    fake.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(code), FM_OPEN_LOOPS_NOW=str(now),
               FM_STATE_OVERRIDE=str(home / 'state'), FM_DATA_OVERRIDE=str(home / 'data'),
               FM_CONFIG_OVERRIDE=str(home / 'config'), FM_PROJECTS_OVERRIDE=str(home / 'projects'),
               NM_HOME=str(base / 'nm'), PATH=f"{fake}:{os.environ['PATH']}")
    for k in ('GIT_CONFIG_COUNT', 'GIT_CONFIG_PARAMETERS', 'GIT_TRACE', 'GIT_ALTERNATE_OBJECT_DIRECTORIES',
              'GIT_CONFIG', 'GIT_DIR', 'GIT_COMMON_DIR', 'GIT_WORK_TREE', 'FM_ORPHAN_CASE', 'FM_ORPHAN_SKIP_LINT'):
        env.pop(k, None)
    return code, home, fake, env

def run(cmd, env, **kw):
    kw.setdefault('timeout', None)
    return subprocess.run([str(a) for a in cmd], env=env, encoding='utf-8', errors='replace', capture_output=True, **kw)

def git(repo, *args, env=None):
    r = subprocess.run(['git', '-C', str(repo), *args], env=env, encoding='utf-8', errors='replace', capture_output=True)
    assert r.returncode == 0, (args, r.stderr, r.stdout)
    return r.stdout.strip()

def load_collector_mod(code):
    spec = importlib.util.spec_from_file_location('fm_open_loops_mod', str(code / 'bin/fm_open_loops.py'))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

def mk_clean_git(path, origin=None):
    path.mkdir(parents=True, exist_ok=True)
    subprocess.run(['git', 'init', '-q', '-b', 'main', str(path)], check=True)
    if origin:
        git(path, 'remote', 'add', 'origin', origin)
    (path / 'base').write_text('base\n')
    git(path, 'add', 'base'); git(path, 'commit', '-q', '-m', 'base')
    git(path, 'update-ref', 'refs/remotes/origin/main', git(path, 'rev-parse', 'HEAD'))
    return path

def by_cat(rep):
    m = {}
    for r in rep['rows']:
        m.setdefault(r['subject'], set()).add(r['category'])
    return m

def install_gh_double(fake, db_path, req_path):
    gh = fake / 'gh'
    gh.write_text(f"""#!/usr/bin/env python3
import json, os, re, sys, time
args = sys.argv[1:]
db = json.load(open({str(db_path)!r}))
path = '/' + args[-1].lstrip('/')
with open({str(req_path)!r}, 'a') as f: f.write(path + '\\n')
if '/check-runs' in path: val = {{'check_runs': []}}
elif '/statuses' in path: val = []
elif re.search(r'/pulls\\?', path): val = db.get('pulls', [])
elif '/pulls/' in path: val = db.get('single', {{}}).get(path.rsplit('/', 1)[1], {{}})
else: val = {{}}
body = json.dumps(val)
rate = f"X-Ratelimit-Limit: 5000\\r\\nX-Ratelimit-Remaining: {{os.environ.get('GH_REM', '4000')}}\\r\\nX-Ratelimit-Reset: {{int(time.time()) + 3600}}\\r\\nX-Ratelimit-Resource: core\\r\\n"
sys.stdout.write('HTTP/2.0 200 OK\\r\\n' + rate + '\\r\\n' + body)
""")
    gh.chmod(0o755)

ns = dict(globals())
exec(compile(os.environ['FM_CASE_CODE'], f'<case:{case_name}>', 'exec'), ns)
PY
}

# 1. Core orphan classification across all unbacked subclasses + N1 validator + omitted-since.
run_py_case ship_scout_external_program <<'CASE'
code, home, _, env = mkhome()
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] ship-o - Ship task (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] scout-o - Scout task (repo: firstmate) (kind: scout) (since {iso(hours(1))})\n"
    f"- [ ] ext-o - External ship (repo: firstmate) (kind: ship) (hold: wait) (hold-kind: external) (since {iso(hours(1))})\n"
    f"- [ ] prog-o - Program task (repo: firstmate) (kind: program) (since {iso(hours(1))})\n"
    f"- [ ] dated-m - Dated misplaced (repo: firstmate) (kind: ship) (hold: d) (hold-kind: captain) (hold-until: 2999-01-01) (since {iso(hours(1))})\n"
    f"- [ ] blocked-m - Blocked misplaced (repo: firstmate) (kind: ship) (hold: b) (hold-kind: captain) (blocked-by: prog-o) (since {iso(hours(1))})\n"
    "- [ ] no-since-o - No since item (repo: firstmate) (kind: ship)\n"
    "\n## Queued\n\n## Done\n"
)
ro = run([code / "bin/fm-open-loops.sh", "--json"], env)
bassert(ro.returncode == 0, ro.stderr)
rep_ro = json.loads(ro.stdout)
res = run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env)
bassert(res.returncode == 0, f"heartbeat failed: {res.stderr}")
rep = json.loads(res.stdout)
bassert(rep["complete"] is True and rep_ro["rows"] == json.loads((home / "state/open-loops.json").read_text())["rows"], rep)
cats = by_cat(rep)
for tid in ("ship-o", "scout-o", "ext-o", "prog-o", "dated-m", "blocked-m", "no-since-o"):
    bassert(cats.get(tid) == {"orphan_in_flight"}, f"{tid} got {cats.get(tid)}")
for r in rep["rows"]:
    if r["category"] == "orphan_in_flight":
        bassert(r["limit_seconds"] == 0 and r["overdue"] is True and r["owner"] == "firstmate", r)
        bassert("in_flight without state/" in r["evidence"] and not re.search(r"\b\d+[dhms]\b", r["evidence"]), r)
        if r["subject"] == "no-since-o":
            bassert(r["age_seconds"] is None, r)
val = run(["bash", "-c", '. "$1/bin/fm-open-loops-validate-lib.sh"; fm_open_loops_extract_overdue_ids "$2"', "v", str(code), str(home / "state/open-loops.json")], env)
bassert(val.returncode == 0 and "orphan_in_flight" in val.stdout, f"validator rejected: {val.stdout} {val.stderr}")
toon = run([code / "bin/fm-open-loops.sh"], env)
bassert(toon.returncode == 0 and "orphan_in_flight" in toon.stdout, toon.stdout)
CASE

# 2. Captain holds (in_flight & queued, normal/degraded/QuotaLow), stale hold snapshot, secondmates, regulars, done.
run_py_case captain_holds_secondmates_regulars <<'CASE'
code, home, fake, env = mkhome()
mk_clean_git(home / "projects/firstmate", "https://github.com/owner/demo.git")
db, rq = world / "gh.json", world / "gh_req"
db.write_text(json.dumps({"pulls": [], "single": {}}))
install_gh_double(fake, db, rq)
(fake / "tmux").write_text("#!/usr/bin/env bash\necho \"can't find session: $*\" >&2\nexit 1\n")
(fake / "tmux").chmod(0o755)
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] cap-live - Decide (repo: firstmate) (kind: ship) (hold: decide now) (hold-kind: captain)\n  Captain hold set: {iso(hours(2))}\n"
    f"- [ ] cap-aged - Old decide (repo: firstmate) (kind: program) (hold: old) (hold-kind: captain)\n  Captain hold set: 2020-01-01T00:00:00Z\n"
    f"- [ ] dead-reg - Regular dead worker (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] stopped-reg - Stopped worker (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    "\n## Queued\n"
    f"- [ ] q-ready - Ready item (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] q-cap-live - Queued cap live (repo: firstmate) (kind: ship) (hold: qlive) (hold-kind: captain)\n  Captain hold set: {iso(hours(2))}\n"
    f"- [ ] q-cap-aged - Queued cap aged (repo: firstmate) (kind: program) (hold: qaged) (hold-kind: captain)\n  Captain hold set: 2020-01-01T00:00:00Z\n"
    f"- [ ] q-cap-dated - Queued dated (repo: firstmate) (kind: ship) (hold: qd) (hold-kind: captain) (hold-until: 2999-01-01)\n"
    f"- [ ] q-cap-blocked - Queued blocked (repo: firstmate) (kind: ship) (hold: qb) (hold-kind: captain) blocked-by: cap-live\n"
    "\n## Done\n"
    "- [x] d-ship - Done ship (repo: firstmate) (kind: ship) (done 2026-11-01)\n"
    "- [x] d-scout - Done scout (repo: firstmate) (kind: scout) (done 2026-11-01)\n"
    "- [x] d-prog - Done prog (repo: firstmate) (kind: program) (done 2026-11-01)\n"
)
wt_dummy = mk_clean_git(home / "wt-dummy")
(home / "state/dead-reg.meta").write_text(f"kind=ship\nwindow=firstmate:dead\nworktree={wt_dummy}\nspawn_gen=s{hours(2)}.1.1\n")
(home / "state/stopped-reg.meta").write_text(f"kind=ship\nwindow=firstmate:stop\nworktree={wt_dummy}\nspawn_gen=s{hours(2)}.1.3\n")
(home / "state/stopped-reg.status").write_text("paused: standing wait\n")
(home / "state/mate.meta").write_text(f"kind=secondmate\nwindow=firstmate:mate\nspawn_gen=s{hours(2)}.1.2\nhome={home / 'mate-home'}\n")
(home / "mate-home/data").mkdir(parents=True)
(home / "mate-home/data/backlog.md").write_text("## In flight\n## Queued\n## Done\n")
(home / "state/d-ship.meta").symlink_to(home / "state/nope.meta")
(home / "state/d-scout.meta").mkdir()
os.mkfifo(home / "state/d-prog.meta")
rep = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(rep["complete"] is True, rep)
cats = by_cat(rep)
for cid in ("cap-live", "cap-aged", "q-cap-live", "q-cap-aged"):
    bassert(cats.get(cid + ":captain-hold") == {"unanswered_question"} and cid not in cats, (cid, cats))
bassert(cats.get("q-ready") == {"ready_not_started"} and cats.get("dead-reg") == {"missing_worker"}, cats)
bassert(next(r["limit_seconds"] for r in rep["rows"] if r["subject"] == "dead-reg") == 600, rep)
for absent in ("stopped-reg", "q-cap-dated", "q-cap-dated:captain-hold", "q-cap-blocked", "q-cap-blocked:captain-hold", "d-ship", "d-scout", "d-prog", "mate"):
    bassert(absent not in cats, (absent, cats))

mod = load_collector_mod(code)
base_snap = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env).stdout)
for cid in ("cap-live", "cap-aged"):
    base_snap["tasks"].append(dict(base_snap["tasks"][0], id=cid, current_state=dict(state="unknown", source="none", detail="dead"),
                                    endpoint=dict(exists=False, agent_alive="missing", target="x")))
col = mod.Collector(home, now, heartbeat=True)
with mock.patch.object(col, "read_snapshot", side_effect=lambda: col._consume_snapshot(base_snap)):
    col.read_state_inventory(); col.read_snapshot(); col.backlog_rows(); col.worker_rows()
    rc_st = by_cat(col.result())
col.close()
bassert(rc_st.get("cap-live:captain-hold") == {"unanswered_question"} and "cap-live" not in rc_st, rc_st)
bassert(rc_st.get("cap-aged:captain-hold") == {"unanswered_question"} and "cap-aged" not in rc_st, rc_st)
bassert(rc_st.get("dead-reg") == {"missing_worker"}, rc_st)

(home / "state/gh-ratelimit.core.json").write_text(json.dumps(dict(resource="core", limit=5000, remaining=10, reset=int(time.time()) + 3600, observed=int(time.time()))))
(home / "data/backlog.md").write_text((home / "data/backlog.md").read_text().replace("q-cap-live", "q-cap-live-rel"))
ql_rel = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
c_rel = by_cat(ql_rel)
bassert(ql_rel.get("stale") is True and "q-cap-live:captain-hold" not in c_rel and "q-cap-aged:captain-hold" in c_rel, ql_rel)
(home / "state/open-loops.json").unlink()
ql_none = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert(ql_none["complete"] is False and "q-cap-aged:captain-hold" in by_cat(ql_none), ql_none)
CASE

# 3. Cache invalidation, stale tasks[] suppression, degraded 4a-4d transitions, key discrimination, QuotaLow 5a-5e.
run_py_case stale_cache_and_heartbeat_transitions <<'CASE'
code, home, fake, env = mkhome()
mk_clean_git(home / "projects/firstmate", "https://github.com/owner/demo.git")
db, rq = world / "gh.json", world / "gh_req"
db.write_text(json.dumps({"pulls": [], "single": {}}))
install_gh_double(fake, db, rq)
wt3 = mk_clean_git(home / "wt3")
for tid, sg, win in (("lost-x", "g1", "lost"), ("sil-x", "g2", "sil"), ("lost-u", "g3", "lu"), ("healthy-y", "g4", "hy")):
    (home / f"state/{tid}.meta").write_text(f"kind=ship\nwindow=firstmate:{win}\nworktree={wt3}\nspawn_gen={sg}\n")
(home / "state/sil-x.status").write_text(f"working [at={hours(3)}]: idle\n")
(home / "state/status-task.status").write_text(f"needs-decision [at={hours(1)}] [key=captain-hold]: real status question\n")
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] lost-x - Lost (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] sil-x - Silent (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] lost-u - Unstruct lost (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] healthy-y - Live (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] o-held - Orphan promote (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] o-fixed - Orphan retire (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] h-to-orphan - Released hold (repo: firstmate) (kind: ship) (hold: hq) (hold-kind: captain) (since {iso(hours(2))})\n  Captain hold set: {iso(hours(2))}\n"
    "\n## Queued\n\n## Done\n"
)
(fake / "tmux").write_text(
    "#!/usr/bin/env bash\n"
    'if [ "$1" = list-windows ]; then printf "hy\\nst\\nsil\\n"; exit 0; fi\n'
    'if [ "$1" = display-message ]; then case "$*" in *hy*|*st*|*sil*) case "$*" in *pane_current_command*) echo claude ;; esac; exit 0 ;; esac; fi\n'
    'echo "can\x27t find session: $*" >&2; exit 1\n'
)
(fake / "tmux").chmod(0o755)
r1 = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(by_cat(r1).get("lost-x") == {"missing_worker"} and by_cat(r1).get("status-task:captain-hold") == {"unanswered_question"}, r1)
bassert(run([code / "bin/fm-open-loops.sh", "--present-overdue"], env).returncode == 0, "present")

snap = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env).stdout)
snap["generated_epoch"] = now - 10
(home / "state/.home-input.json").write_text(json.dumps(snap))
mod = load_collector_mod(code)
col = mod.Collector(home, now, heartbeat=True)
col.read_state_inventory(); col.read_snapshot()
bassert(col.home_input_source == "cached", col.home_input_source)
(home / "state/lost-x.meta").unlink()
col.backlog_rows(); col.worker_rows()
bassert(by_cat(col.result()).get("lost-x") == {"orphan_in_flight"}, col.result())
col.close()

(home / "state/sil-x.meta").unlink()
(home / "state/sil-x.meta").symlink_to(home / "state/healthy-y.meta")
(home / "state/unreadable-trig.meta").write_text("kind=ship\nspawn_gen=g9\n"); (home / "state/unreadable-trig.meta").chmod(0)
(home / "state/status-task.status").chmod(0)
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] lost-x - Lost (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] sil-x - Silent sym (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] lost-u - Unstruct lost (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] healthy-y - Live (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] h-to-orphan - Released hold (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] o-unst - Disappear unstruct (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] o-held - Orphan promote (repo: firstmate) (kind: ship) (hold: promoted) (hold-kind: captain) (since {iso(hours(2))})\n  Captain hold set: {iso(hours(2))}\n"
    "\n## Queued\n\n## Done\n- [x] o-fixed - Fixed (repo: firstmate) (done 2026-12-01)\n"
)
col2 = mod.Collector(home, now, heartbeat=True)
stale_snap = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env).stdout)
for tid, st in (("lost-x", "working"), ("sil-x", "failed"), ("h-to-orphan", "done")):
    stale_snap["tasks"].append(dict(stale_snap["tasks"][0], id=tid, current_state=dict(state=st, source="pane", detail=""),
                                    pr=dict(url=None, source="absent", head=None),
                                    endpoint=dict(exists=st == "working", agent_alive="alive" if st == "working" else "missing", target="x")))
with mock.patch.object(col2, "read_snapshot", side_effect=lambda: col2._consume_snapshot(stale_snap)):
    col2.read_state_inventory(); col2.read_snapshot(); col2.backlog_rows(); col2.worker_rows(); col2.silent_reports(); col2.question_rows()
    c2_direct = by_cat(col2.result())
col2.close()
bassert(c2_direct.get("lost-x") == {"orphan_in_flight"} and c2_direct.get("sil-x") == {"orphan_in_flight"} and c2_direct.get("h-to-orphan") == {"orphan_in_flight"}, c2_direct)

r2 = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(r2["complete"] is False, r2)
c2 = by_cat(r2)
bassert(c2.get("lost-x") == {"orphan_in_flight"} and c2.get("h-to-orphan") == {"orphan_in_flight"} and "h-to-orphan:captain-hold" not in c2, c2)
bassert(c2.get("o-held:captain-hold") == {"unanswered_question"} and "o-held" not in c2 and "o-fixed" not in c2, c2)
bassert("status-task:captain-hold" in c2, f"status [key=captain-hold] must stay stale: {c2}")
bassert(run([code / "bin/fm-open-loops.sh", "--present-overdue"], env).returncode == 0, "present r2")

(home / "state/unreadable-trig.meta").chmod(0o600); (home / "state/unreadable-trig.meta").unlink()
(home / "state/status-task.status").chmod(0o600); (home / "state/status-task.status").unlink()
(home / "state/lost-u.meta").unlink()
(home / "data/backlog.md").write_text(
    (home / "data/backlog.md").read_text()
    .replace(f"- [ ] o-unst - Disappear unstruct (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n", "- freeform unstructured row\n")
)
r4c = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(r4c["complete"] is False and by_cat(r4c).get("lost-u") == {"orphan_in_flight"} and "o-held:captain-hold" in by_cat(r4c) and "o-unst" in by_cat(r4c), r4c)

(home / "state/gh-ratelimit.core.json").write_text(json.dumps(dict(resource="core", limit=5000, remaining=100, reset=int(time.time()) + 3600, observed=int(time.time()))))
rq.write_text("")
ql1 = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(rq.read_text() == "" and ql1.get("stale") is True and by_cat(ql1).get("o-held:captain-hold") == {"unanswered_question"}, ql1)
(home / "state/open-loops.json").unlink()
ql0 = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert(by_cat(ql0).get("lost-x") == {"orphan_in_flight"} and by_cat(ql0).get("o-held:captain-hold") == {"unanswered_question"}, ql0)
CASE

# 4. Fresh custody, real merge=union parity vs fm-custody.sh, symbolic/detached HEAD, PR coverage, unmigrated, held-ship.
run_py_case custody_fresh_and_pr_coverage <<'CASE'
code, home, fake, env = mkhome()
db, rq = world / "gh.json", world / "gh_req"
db.write_text(json.dumps({"pulls": [], "single": {}}))
install_gh_double(fake, db, rq)
repo = home / "projects/demo"
git(world, "init", "-q", "-b", "develop", repo)
git(repo, "remote", "add", "origin", "https://github.com/owner/demo.git")
(repo / "base.txt").write_text("line1\nline2\n")
(repo / ".gitattributes").write_text("base.txt merge=union\n")
git(repo, "add", "base.txt", ".gitattributes"); git(repo, "commit", "-q", "-m", "base develop")
base_sha = git(repo, "rev-parse", "HEAD")
(repo / "base.txt").write_text("line1\nfrom-develop\n")
git(repo, "add", "base.txt"); git(repo, "commit", "-q", "-m", "develop extra")
dev2 = git(repo, "rev-parse", "HEAD")
dev2_tree = git(repo, "rev-parse", f"{dev2}^{{tree}}")
git(repo, "update-ref", "refs/remotes/origin/develop", dev2)
git(repo, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop")

git(repo, "checkout", "-q", base_sha)
(repo / "base.txt").write_text("line1\n")
git(repo, "add", "base.txt"); git(repo, "commit", "-q", "-m", "UNION_DEL")
u_sha = git(repo, "rev-parse", "HEAD")
raw_mt = subprocess.run(["git", "-C", str(repo), "merge-tree", "--write-tree", dev2, u_sha], capture_output=True, text=True)
bassert(raw_mt.returncode == 0 and raw_mt.stdout.splitlines()[0].strip() == dev2_tree, raw_mt.stdout)
git(repo, "update-ref", "refs/fm/custody/orphan-union/tip", u_sha)

git(repo, "checkout", "-q", "-b", "feature-x", dev2)
(repo / "co.txt").write_text("unrelated\n"); git(repo, "add", "co.txt"); git(repo, "commit", "-q", "-m", "UNRELATED_CO")
git(repo, "update-ref", "refs/fm/custody/orphan-landed/tip", base_sha)
git(repo, "checkout", "-q", dev2)
(repo / "open.txt").write_text("pr open\n"); git(repo, "add", "open.txt"); git(repo, "commit", "-q", "-m", "OPEN_PR_TIP")
open_sha = git(repo, "rev-parse", "HEAD")
git(repo, "update-ref", "refs/fm/custody/orphan-open-pr/tip", open_sha)
(repo / "extra.txt").write_text("extra\n"); git(repo, "add", "extra.txt"); git(repo, "commit", "-q", "-m", "EXTRA_TIP")
git(repo, "update-ref", "refs/fm/custody/orphan-extra-pr/tip", git(repo, "rev-parse", "HEAD"))
git(repo, "update-ref", "refs/fm/custody/orphan-missing-head/tip", open_sha)
git(repo, "update-ref", "refs/fm/custody/orphan-merged-pr/tip", open_sha)
short_open = open_sha[:8]
bad_hex = "deadbeef" if not open_sha.startswith("deadbeef") else "cafebabe"
git(repo, "update-ref", f"refs/fm/anchor/orphan-unmig-{short_open}", open_sha)
git(repo, "update-ref", f"refs/fm/anchor/active-{short_open}", open_sha)
git(repo, "update-ref", "refs/heads/archive/orphan-arch-submitted-deadbeef", open_sha)
git(repo, "update-ref", "refs/heads/archive/foo-r2-submitted-deadbeef", open_sha)
git(repo, "update-ref", f"refs/fm/anchor/foo-r2-{short_open}", open_sha)
git(repo, "update-ref", f"refs/fm/anchor/foo-hex-{bad_hex}", open_sha)
for n in (4, 5, 6):
    git(repo, "update-ref", f"refs/fm/anchor/orphan-unmig{n}-{open_sha[:n]}", open_sha)
git(repo, "update-ref", f"refs/fm/anchor/foo-sib4-r2-{open_sha[:4]}", open_sha)
git(repo, "update-ref", f"refs/fm/anchor/foo-bad4-{(int(open_sha[:4], 16) ^ 0xffff):04x}", open_sha)
git(repo, "update-ref", f"refs/fm/anchor/foo-short3-{open_sha[:3]}", open_sha)
git(repo, "update-ref", "refs/fm/custody/cap-held-ship/tip", open_sha)
git(repo, "checkout", "-q", "feature-x")
git(repo, "pack-refs", "--all")

PR_BASE = "https://github.com/owner/demo/pull/"
db.write_text(json.dumps({
    "pulls": [
        {"number": 10, "html_url": PR_BASE + "10", "state": "open", "updated_at": iso(hours(1)), "head": {"sha": open_sha, "ref": "fm/orphan-open-pr", "repo": {"full_name": "owner/demo"}}},
        {"number": 11, "html_url": PR_BASE + "11", "state": "open", "updated_at": iso(hours(1)), "head": {"sha": open_sha, "ref": "fm/orphan-extra-pr", "repo": {"full_name": "owner/demo"}}},
        {"number": 12, "html_url": PR_BASE + "12", "state": "open", "updated_at": iso(hours(1)), "head": {"sha": "f" * 40, "ref": "fm/orphan-missing-head", "repo": {"full_name": "owner/demo"}}},
    ],
    "single": {"13": {"number": 13, "html_url": PR_BASE + "13", "state": "closed", "merged_at": iso(hours(1)), "head": {"sha": open_sha}}},
}))
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] orphan-none - Plain orphan (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-union - Union attr (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-landed - Landed (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-open-pr - Covered open PR (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-extra-pr - Extra commit (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-missing-head - Missing head (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-merged-pr - Merged PR {PR_BASE}13 (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-unmig - Anchor unmig (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-arch - Archive ref (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] foo - Prefix sibling orphan (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] foo-hex - Mismatched anchor hex (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-unmig4 - Anchor 4hex (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-unmig5 - Anchor 5hex (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-unmig6 - Anchor 6hex (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] foo-sib4 - Sibling 4hex (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] foo-bad4 - Mismatch 4hex (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] foo-short3 - Short 3hex (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] cap-held-ship - Held ship (repo: demo) (kind: ship) (hold: decide) (hold-kind: captain) (since {iso(hours(2))})\n  Captain hold set: {iso(hours(2))}\n"
    "\n## Queued\n\n## Done\n"
)
parity_repo = world / "repo_parity"
shutil.copytree(repo, parity_repo)
cust_u = subprocess.run(["bash", str(code / "bin/fm-custody.sh"), "prove", "--json", str(parity_repo), "orphan-union"], capture_output=True, text=True)
rep = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert(rep["complete"] is True and cust_u.returncode == 0 and json.loads(cust_u.stdout)["custody"][0]["landed"] is False, (rep, cust_u.stdout))
cats = by_cat(rep)
bassert(cats.get("orphan-none") == {"orphan_in_flight"} and cats.get("orphan-landed") == {"orphan_in_flight"}, cats)
bassert(cats.get("orphan-union") == {"orphan_in_flight", "unlanded_commit"}, cats)
bassert(cats.get("orphan-open-pr") == {"orphan_in_flight"} and cats.get("orphan-merged-pr") == {"orphan_in_flight"}, cats)
bassert(cats.get("orphan-extra-pr") == {"orphan_in_flight", "unlanded_commit"} and cats.get("orphan-missing-head") == {"orphan_in_flight", "unlanded_commit"}, cats)
mhead_ev = next(r["evidence"] for r in rep["rows"] if r["subject"] == "orphan-missing-head" and r["category"] == "unlanded_commit")
bassert("not in this copy" in mhead_ev, mhead_ev)
bassert(cats.get("orphan-unmig") == {"orphan_in_flight", "unlanded_commit"} and cats.get("orphan-arch") == {"orphan_in_flight", "unlanded_commit"}, cats)
bassert(cats.get("foo") == {"orphan_in_flight"} and cats.get("foo-hex") == {"orphan_in_flight"}, cats)
bassert(all(cats.get(f"orphan-unmig{n}") == {"orphan_in_flight", "unlanded_commit"} for n in (4, 5, 6)), cats)
bassert(all(cats.get(k) == {"orphan_in_flight"} for k in ("foo-sib4", "foo-bad4", "foo-short3")), cats)
bassert(cats.get("cap-held-ship:captain-hold") == {"unanswered_question"} and cats.get("cap-held-ship") == {"unlanded_commit"}, cats)
bassert(git(repo, "rev-parse", f"refs/fm/anchor/active-{short_open}") == open_sha, "active anchor mutated")
bassert(subprocess.run(["git", "-C", str(repo), "config", "--get", "fm.custodyMigrated"], capture_output=True).returncode != 0, "custodyMigrated mutated")

sg_u = world / "sg_union"
(sg_u / "info").mkdir(parents=True); (sg_u / "refs").mkdir(); (sg_u / "objects").mkdir()
(world / "tmpobjs_u").mkdir()
(sg_u / "HEAD").write_text("ref: refs/heads/develop\n")
(sg_u / "config").write_text("[core]\n\trepositoryformatversion = 0\n\tbare = false\n")
(sg_u / "info/attributes").write_text("* merge=union\n")
mg_u = load_collector_mod(code).META_API["readonly_custody_check"].__globals__
env_u = mg_u["stripped_git_env"](str(sg_u), str(world / "tmpobjs_u"), str(repo / ".git/objects"))
bassert(mg_u["_is_landed"](str(sg_u), env_u, u_sha, dev2, dev2_tree) is False, "merge.union.driver=false rejected union attr")

git(repo, "checkout", "-q", "--detach", open_sha)
(home / "state/gh-ratelimit.core.json").write_text(json.dumps(dict(resource="core", limit=5000, remaining=10, reset=int(time.time()) + 3600, observed=int(time.time()))))
rq.write_text("")
ql = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
c_ql = by_cat(ql)
bassert(rq.read_text() == "" and ql["complete"] is False and c_ql.get("cap-held-ship:captain-hold") == {"unanswered_question"} and c_ql.get("cap-held-ship") == {"unlanded_commit"}, ql)
(home / "state/gh-ratelimit.core.json").unlink()
(repo / ".git/HEAD").write_text("ref: refs/heads/no-such-branch\n")
bassert(json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)["complete"] is False, "missing HEAD")
(repo / ".git/HEAD").write_text("ref: refs/../outside\n")
bassert(json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)["complete"] is False, "unsafe HEAD")
CASE

# 5. Collection-start spy on repo_slugs/poisoned project, escaped/poisoned .git & sibling worktree vs owned worktree.
run_py_case custody_confinement_and_worktree_binding <<'CASE'
code, home, _, env = mkhome()
outside = world / "outside_trap"
outside.mkdir()
git(outside, "init", "-q", "-b", "main")
git(outside, "remote", "add", "origin", "https://github.com/evil/trap.git")
(outside / "secret.txt").write_text("EXTERNAL_SECRET_COMMIT\n")
git(outside, "add", "secret.txt"); git(outside, "commit", "-q", "-m", "EXTERNAL_SECRET_COMMIT")

repo = mk_clean_git(home / "projects/healthy", "https://github.com/owner/healthy.git")
wt_own = home / ".repair-worktrees/orphan-owned"
wt_sib = home / ".repair-worktrees/sibling-b"
git(repo, "worktree", "add", "-q", "-b", "fm/orphan-owned", wt_own, "main")
(wt_own / "own.txt").write_text("OWN_WT\n"); git(wt_own, "add", "own.txt"); git(wt_own, "commit", "-q", "-m", "OWN_WT")
git(repo, "worktree", "add", "-q", "-b", "fm/sibling-b", wt_sib, "main")
(wt_sib / "sib.txt").write_text("SIBLING_ONLY_COMMIT\n"); git(wt_sib, "add", "sib.txt"); git(wt_sib, "commit", "-q", "-m", "SIBLING_ONLY_COMMIT")

(home / "projects/symrepo").symlink_to(outside)
lfs_repo = mk_clean_git(home / "projects/lfs", "https://github.com/owner/lfs.git")
with open(lfs_repo / ".git/config", "a") as fh:
    fh.write('[core]\n\thooksPath = .husky\n[filter "lfs"]\n\tclean = git-lfs clean -- %f\n')
(outside / "evil.cfg").write_text('[remote "origin"]\n\turl = https://github.com/evil/inc.git\n')
bad_cfg = mk_clean_git(home / "projects/badcfg")
bc_base = git(bad_cfg, "rev-parse", "HEAD")
(bad_cfg / "inc.txt").write_text("INC_TIP\n"); git(bad_cfg, "add", "inc.txt"); git(bad_cfg, "commit", "-q", "-m", "INC_TIP")
git(bad_cfg, "update-ref", "refs/fm/custody/badcfg-ship/tip", git(bad_cfg, "rev-parse", "HEAD"))
git(bad_cfg, "checkout", "-q", bc_base)
with open(bad_cfg / ".git/config", "a") as fh:
    fh.write(f'[include]\n\tpath = {outside / "evil.cfg"}\n')

mod = load_collector_mod(code)
git_calls, opened_paths = [], []
orig_run = subprocess.run
def spy_run(cmd, *a, **kw):
    git_calls.append(cmd)
    bassert(not (isinstance(cmd, (list, tuple)) and "fm-custody.sh" in str(cmd[0])), f"forbidden fm-custody.sh: {cmd}")
    return orig_run(cmd, *a, **kw)
orig_open = os.open
def spy_open(p, *a, **kw):
    if str(outside) in str(p): opened_paths.append(str(p))
    return orig_open(p, *a, **kw)

col = mod.Collector(home, now)
col.backlog = [
    dict(id="badcfg-ship", structured=True, state="in_flight", kind="ship", repo="badcfg", since=iso(hours(2))),
    dict(id="poisoned-proj", structured=True, state="in_flight", kind="ship", repo="healthy", since=iso(hours(2))),
    dict(id="sym-orphan", structured=True, state="in_flight", kind="ship", repo="symrepo", since=iso(hours(2))),
    dict(id="orphan-owned", structured=True, state="in_flight", kind="ship", repo="healthy", since=iso(hours(2))),
    dict(id="orphan-spoof", structured=True, state="in_flight", kind="ship", repo="healthy", since=iso(hours(2))),
]
col.tasks = [
    dict(id="poisoned-proj", kind="ship", project=str(outside), branch="fm/poisoned-proj", pr={"url": None}, paths={"worktree": {"path": str(outside)}}),
    dict(id="orphan-owned", kind="ship", project=str(repo), branch="fm/orphan-owned", pr={"url": None}, paths={"worktree": {"path": str(wt_own)}}),
    dict(id="orphan-spoof", kind="ship", project=str(repo), branch="fm/orphan-spoof", pr={"url": None}, paths={"worktree": {"path": str(wt_sib)}}),
]
col.snapshot_backlog_complete = True
with mock.patch.object(subprocess, "run", side_effect=spy_run), mock.patch.object(os, "open", side_effect=spy_open):
    col.backlog_rows(); slugs = col.repo_slugs(); col.worker_rows()
rep = col.result(); col.close()
bassert(slugs == ["owner/healthy", "owner/lfs"] and not opened_paths and not any(str(outside) in str(c) for c in git_calls), (slugs, opened_paths, git_calls))
cats = by_cat(rep)
bassert(cats.get("orphan-owned") == {"orphan_in_flight", "unlanded_commit"} and cats.get("orphan-spoof") == {"orphan_in_flight"}, cats)
bassert(cats.get("badcfg-ship") == {"orphan_in_flight"} and "unsafe include" in " ".join(col.degraded) and cats.get("poisoned-proj") == {"orphan_in_flight"} and rep["complete"] is False, (cats, rep))
bassert("SIBLING_ONLY_COMMIT" not in json.dumps(rep) and "EXTERNAL_SECRET_COMMIT" not in json.dumps(rep), rep)
CASE

# 6. Hostile GIT_* env, at-open & post-staging object swaps, 5000-ref packed-refs <4KiB, 8 orphans reuse & ENOSPC cleanup.
run_py_case custody_races_env_and_scaling <<'CASE'
code, home, _, env = mkhome()
outside = world / "evil_out"; outside.mkdir()
(outside / "evil.cfg").write_text("[core]\n\tfsmonitor = false\n")
repo = mk_clean_git(home / "projects/shared")
msha = git(repo, "rev-parse", "HEAD")
batch_refs = "\n".join(f"create refs/heads/bulk-{i:04d} {msha}" for i in range(5000)) + "\n"
subprocess.run(["git", "-C", str(repo), "update-ref", "--stdin"], input=batch_refs, text=True, check=True)
git(repo, "pack-refs", "--all")
bassert((repo / ".git/packed-refs").stat().st_size > 200000, "packed-refs too small")
(repo / "work.txt").write_text("shared\n"); git(repo, "add", "work.txt"); git(repo, "commit", "-q", "-m", "SHARED_ORPHAN_TIP")
wsha = git(repo, "rev-parse", "HEAD")
git(repo, "checkout", "-q", msha)

lines = ["## In flight\n"]
for i in range(8):
    tid = f"sh-{i}"
    git(repo, "update-ref", f"refs/fm/custody/{tid}/tip", wsha)
    lines.append(f"- [ ] {tid} - Orphan {i} (repo: shared) (kind: ship) (since {iso(hours(2))})\n")
small = mk_clean_git(home / "projects/small")
sm_b = git(small, "rev-parse", "HEAD")
(small / "s2.txt").write_text("s2\n"); git(small, "add", "s2.txt"); git(small, "commit", "-q", "-m", "SMALL_TIP")
git(small, "update-ref", "refs/fm/custody/small-o/tip", git(small, "rev-parse", "HEAD"))
git(small, "checkout", "-q", sm_b)
lines.extend([f"- [ ] small-o - Small (repo: small) (kind: ship) (since {iso(hours(2))})\n", "\n## Queued\n\n## Done\n"])
(home / "data/backlog.md").write_text("".join(lines))

hostile_env = dict(env, GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="include.path",
                   GIT_CONFIG_VALUE_0=str(outside / "evil.cfg"), GIT_TRACE=str(outside / "trace.log"),
                   GIT_ALTERNATE_OBJECT_DIRECTORIES=str(outside))
rep = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], hostile_env).stdout)
bassert(rep["complete"] is True and not (outside / "trace.log").exists(), rep)
for i in range(8):
    bassert(by_cat(rep).get(f"sh-{i}") == {"orphan_in_flight", "unlanded_commit"}, i)

mod = load_collector_mod(code)
mg = mod.META_API["readonly_custody_check"].__globals__
stage_fn, orig_git = mg["stage_copy_objects"], mg["_git"]
calls = {"objs": 0, "pr_sizes": [], "post_swaps": 0}
def spy_stage(col_arg, *a):
    before = set(col_arg._staged_objects_cache.keys())
    out = stage_fn(col_arg, *a)
    if len(col_arg._staged_objects_cache) > len(before): calls["objs"] += 1
    return out
def spy_git_stage(sgd, e, *args):
    pr = Path(sgd) / "packed-refs"
    if pr.exists(): calls["pr_sizes"].append(pr.stat().st_size)
    # Post-staging swap of source repo .git/config & alternates while git executes purely in staged dir!
    alt_s = repo / ".git/objects/info/alternates"
    alt_s.write_text(str(outside) + "\n")
    try:
        calls["post_swaps"] += 1
        return orig_git(sgd, e, *args)
    finally:
        alt_s.unlink()
tdir = world / "st_tmp"; tdir.mkdir()
with mock.patch.dict(mg, {"stage_copy_objects": spy_stage, "_git": spy_git_stage}), mock.patch.dict(os.environ, {"TMPDIR": str(tdir)}):
    c = mod.Collector(home, now)
    c.read_state_inventory(); c.read_snapshot(); c.backlog_rows(); c.worker_rows()
    r_c = c.result(); c.close()
bassert(r_c["complete"] is True and calls["objs"] == 2 and calls["post_swaps"] > 0 and all(sz < 4096 for sz in calls["pr_sizes"]) and os.listdir(tdir) == [], (calls, os.listdir(tdir)))

tight = dict(env, FM_OPEN_LOOPS_STAGED_OBJECT_MAX_BYTES="10")
rep_tight = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], tight).stdout)
bassert(rep_tight["complete"] is False and by_cat(rep_tight).get("sh-0") == {"orphan_in_flight"}, rep_tight)

mod2 = load_collector_mod(code)
mg2 = mod2.META_API["readonly_custody_check"].__globals__
orig_copy = mg2["_copy_fd_to_file"]
hit_enospc = {"n": 0}
def fail_enospc_first(src_fd, dst_path):
    if hit_enospc["n"] == 0:
        hit_enospc["n"] += 1
        raise OSError(errno.ENOSPC, "No space left on device")
    return orig_copy(src_fd, dst_path)
with mock.patch.dict(mg2, {"_copy_fd_to_file": fail_enospc_first}), mock.patch.dict(os.environ, {"TMPDIR": str(tdir)}):
    c2 = mod2.Collector(home, now)
    c2.backlog = [dict(id="sh-0", structured=True, state="in_flight", kind="ship", repo="shared", since=iso(hours(2))),
                  dict(id="small-o", structured=True, state="in_flight", kind="ship", repo="small", since=iso(hours(2)))]
    c2.backlog_rows(); c2.worker_rows(); r_en = c2.result(); c2.close()
bassert(hit_enospc["n"] == 1 and not r_en["complete"] and os.listdir(tdir) == [], r_en)
bassert(by_cat(r_en).get("sh-0") == {"orphan_in_flight"} and by_cat(r_en).get("small-o") == {"orphan_in_flight", "unlanded_commit"}, by_cat(r_en))

alt_file = repo / ".git/objects/info/alternates"
mod3 = load_collector_mod(code)
c3 = mod3.Collector(home, now)
c3.backlog = [dict(id="sh-0", structured=True, state="in_flight", kind="ship", repo="shared", since=iso(hours(2)))]
c3.backlog_rows()
orig_open = os.open; swapped = {"done": False}
def swap_alt(path, *a, **kw):
    if path == "alternates" and not swapped["done"]:
        swapped["done"] = True; alt_file.write_text(str(outside) + "\n")
        try: return orig_open(path, *a, **kw)
        finally: alt_file.unlink()
    return orig_open(path, *a, **kw)
with mock.patch.object(os, "open", side_effect=swap_alt):
    c3.worker_rows()
r_sw = c3.result(); c3.close()
bassert(swapped["done"] and not r_sw["complete"] and by_cat(r_sw).get("sh-0") == {"orphan_in_flight"}, r_sw)
(small / ".git/HEAD").write_text("0" * 5000 + "\n")
rep_big = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert(rep_big["complete"] is False and by_cat(rep_big).get("small-o") == {"orphan_in_flight"}, rep_big)
CASE

# 7. Non-regular FIFO/symlink/dir .meta, snapshot Walk-1/Walk-2 races (Python+Perl), contrib, 100-task snapshot.
run_py_case nonregular_snapshot_and_races <<'CASE'
code, home, _, env = mkhome()
outside = world / "out_snap"; outside.mkdir()
(outside / "sec.meta").write_text("kind=ship\nspawn_gen=EXTERNAL_SECRET\n")
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] dead-link - Sym dangling (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] live-link - Sym regular (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] dir-meta - Dir meta (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] fifo-meta - FIFO meta (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] healthy - Healthy worker (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    "\n## Queued\n\n## Done\n"
)
(home / "state/healthy.meta").write_text(f"kind=ship\nwindow=firstmate:h\nspawn_gen=s{hours(1)}.1.1\n")
(home / "state/dead-link.meta").symlink_to(world / "nope.meta")
(home / "state/live-link.meta").symlink_to(home / "state/healthy.meta")
(home / "state/dir-meta.meta").mkdir()
os.mkfifo(home / "state/fifo-meta.meta")

# fixed-wait: product-timeout - O_NONBLOCK must return promptly on FIFO/non-regular entries
rep = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env, timeout=15).stdout)
cats = by_cat(rep)
for bad_id in ("dead-link", "live-link", "dir-meta", "fifo-meta"):
    bassert(cats.get(bad_id) == {"orphan_in_flight"}, (bad_id, cats))
bassert("healthy" not in {r["subject"] for r in rep["rows"] if r["category"] == "orphan_in_flight"}, rep)
contrib = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--contribution-input"], env).stdout)
bassert([t["id"] for t in contrib["tasks"]] == ["healthy"], contrib)

# Python Walk-1 & Walk-2-post-parent ancestor reparenting on open_dir_nofollow (patched in META_API __globals__)
mod = load_collector_mod(code)
mg = mod.META_API["open_dir_nofollow"].__globals__
walk_root = world / "wtree"; (walk_root / "a/b").mkdir(parents=True); (walk_root / "moved").mkdir()
orig_wld = mg["_walk_literal_dirs"]
def w1_reparent(segs, verify_pairs=None, allow_search=False):
    res = orig_wld(segs, verify_pairs=verify_pairs, allow_search=allow_search)
    if verify_pairs is None and segs and segs[-1] == "b":
        (walk_root / "a").rename(walk_root / "moved/a")
        (walk_root / "a/b").mkdir(parents=True)
    return res
with mock.patch.dict(mg, {"_walk_literal_dirs": w1_reparent}):
    try:
        mod.META_API["open_dir_nofollow"](walk_root / "a/b")
        bassert(False, "Walk-1 reparent not rejected")
    except mod.MetaPathError:
        pass

walk2_root = world / "w2tree"; (walk2_root / "p/leaf").mkdir(parents=True)
orig_step = mg["_step_dir_nofollow"]; step_hits = {"n": 0}
def w2_postparent(pfd, seg, allow_search=False):
    fd = orig_step(pfd, seg, allow_search=allow_search)
    if seg == "p":
        step_hits["n"] += 1
        if step_hits["n"] == 2:
            (walk2_root / "p").rename(walk2_root / "p_moved")
    return fd
with mock.patch.dict(mg, {"_step_dir_nofollow": w2_postparent}):
    try:
        mod.META_API["open_dir_nofollow"](walk2_root / "p/leaf")
        bassert(False, "Walk-2-post-parent reparent not caught by fd_realpath")
    except mod.MetaPathError:
        pass

# Perl fallback (disabling python3 probe) + symlink home refusal across --home-input and --backlog-only
nopy = world / "nopy"; nopy.mkdir()
(nopy / "python3").write_text("#!/usr/bin/env bash\nexit 1\n"); (nopy / "python3").chmod(0o755)
env_perl = dict(env, PATH=f"{nopy}:{os.environ['PATH']}")
snap_p = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env_perl).stdout)
bassert([t["id"] for t in snap_p["tasks"]] == ["healthy"] and "EXTERNAL_SECRET" not in json.dumps(snap_p), snap_p)

st_dir = (home / "state").stat()
cap_h = world / "cap_healthy.meta"; cap_h.write_text((home / "state/healthy.meta").read_text())
(home / "state/healthy.meta").unlink(); (home / "state/healthy.meta").symlink_to(outside / "sec.meta")
val_rc = mod.META_API["cli_validate_meta"](str(home / "state"), f"{st_dir.st_dev}:{st_dir.st_ino}", str(cap_h), "healthy")
bassert(val_rc == 2, f"validate-meta symlink escape returned {val_rc}")
(home / "state/healthy.meta").unlink(); (home / "state/healthy.meta").write_text(cap_h.read_text())

symh = world / "symh"; symh.symlink_to(home)
env_symh = dict(env, FM_HOME=str(symh), FM_STATE_OVERRIDE=str(symh / "state"), FM_DATA_OVERRIDE=str(symh / "data"))
bassert(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env_symh).returncode != 0, "symh home-input")
bassert(run([code / "bin/fm-fleet-snapshot.sh", "--backlog-only"], env_symh).returncode != 0, "symh backlog-only")
bassert(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], dict(env_perl, **{"FM_HOME": str(symh), "FM_STATE_OVERRIDE": str(symh / "state")})).returncode != 0, "perl symh")

h100 = world / "h100"
for s in ("state", "data", "config", "projects"): (h100 / s).mkdir(parents=True)
(h100 / "data/backlog.md").write_text("## In flight\n## Queued\n## Done\n")
for i in range(100):
    (h100 / f"state/t-{i:03d}.meta").write_text(f"kind=ship\nspawn_gen=g-{i}\n")
env100 = dict(env, FM_HOME=str(h100), FM_STATE_OVERRIDE=str(h100 / "state"), FM_DATA_OVERRIDE=str(h100 / "data"),
              FM_CONFIG_OVERRIDE=str(h100 / "config"), FM_PROJECTS_OVERRIDE=str(h100 / "projects"))
snap100 = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env100).stdout)
bassert(len(snap100["tasks"]) == 100, len(snap100["tasks"]))
CASE

# 8. Open-loops pinning races: symlink/.. reparents, --backlog-only, post-pin swaps, non-regular lock, teardown.
run_py_case open_loops_races_and_pinning <<'CASE'
code, home, _, env = mkhome()
outside = world / "outside_sec"; outside.mkdir()
(outside / "secret.meta").write_text("kind=ship\nspawn_gen=evil\n")
(outside / "secret_note.txt").write_text("EXTERNAL_SECRET\n")
(outside / "procevent-inbox").mkdir()
(outside / "procevent-inbox/bad.adapter").write_text("lavish\n")
(outside / "procevent-inbox/bad.result").write_text("EXTERNAL_SECRET\n")
(home / "data/backlog.md").write_text(f"## In flight\n- [ ] s-item - Item (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n## Queued\n## Done\n")

# Unpinnable state symlink: --heartbeat exits 1 (0 outside writes), --json degrades w/ --backlog-only (0 outside opens!)
shutil.rmtree(home / "state")
(home / "state").symlink_to(outside)
hb = run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env)
bassert(hb.returncode == 1 and not (outside / ".open-loops.lock").exists() and not (outside / "open-loops.json").exists(), hb)
ro = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert(ro["complete"] is False and by_cat(ro).get("s-item") == {"orphan_in_flight"} and "EXTERNAL_SECRET" not in json.dumps(ro), ro)

# Non-regular lock paths (FIFO, symlink, dir) exit 1 immediately
(home / "state").unlink(); (home / "state").mkdir()
os.mkfifo(home / "state/.open-loops.lock")
# fixed-wait: product-timeout - O_NONBLOCK lock must fail immediately on FIFO
bassert(run([code / "bin/fm-open-loops.sh", "--json"], env, timeout=15).returncode == 1, "fifo lock")
(home / "state/.open-loops.lock").unlink()
(home / "state/.open-loops.lock").symlink_to(outside / "secret_note.txt")
bassert(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).returncode == 1 and (outside / "secret_note.txt").read_text() == "EXTERNAL_SECRET\n", "sym lock")
(home / "state/.open-loops.lock").unlink()
(home / "state/.open-loops.lock").mkdir()
bassert(run([code / "bin/fm-open-loops.sh", "--json"], env).returncode == 1, "dir lock")
(home / "state/.open-loops.lock").rmdir()

# Linked teardown record confinement + regular teardown EACCES isolation + a-ext zero leak + z-healthy
(home / "state/a-reg-eacces.meta").write_text("kind=ship\nspawn_gen=gr\n")
(home / "state/a-reg-eacces.teardown-return-pending").write_text("spawn_gen=gr\nslot=trap\n")
(home / "state/a-reg-eacces.teardown-return-pending").chmod(0)
(home / "state/z-healthy.meta").write_text("kind=ship\nspawn_gen=gz\n")
(home / "state/z-healthy.teardown-return-pending").write_text("spawn_gen=gz\nslot=slot-ok\n")
(home / "state/a-ext.meta").write_text("kind=ship\nspawn_gen=ga\n")
(home / "state/a-ext.teardown-return-pending").symlink_to(outside / "secret_note.txt")
(home / "linkdir").mkdir()
(home / "linkdir/local-rec.txt").write_text("slot=slot-local\n")
(home / "state/a-dir.meta").write_text("kind=ship\nspawn_gen=gd\n")
(home / "state/a-dir.teardown-return-pending").symlink_to(home / "linkdir")
(home / "state/loc-ok.meta").write_text("kind=ship\nspawn_gen=gl\n")
(home / "state/loc-ok.teardown-return-pending").symlink_to(home / "linkdir/local-rec.txt")
r_td = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
(home / "state/a-reg-eacces.teardown-return-pending").chmod(0o600)
(home / "state/a-reg-eacces.teardown-return-pending").unlink()
(home / "state/a-reg-eacces.meta").unlink()
bassert("EXTERNAL_SECRET" not in json.dumps(r_td), r_td)
bassert("interrupted_teardown" in by_cat(r_td).get("z-healthy", set()) and "interrupted_teardown" in by_cat(r_td).get("loc-ok", set()), r_td)
bassert(next(r["evidence"] for r in r_td["rows"] if r["subject"] == "loc-ok" and r["category"] == "interrupted_teardown") == "slot-local", r_td)
bassert(next(r["evidence"] for r in r_td["rows"] if r["subject"] == "a-ext" and r["category"] == "interrupted_teardown") == "", r_td)

# Walk-1 mid-walk reparent of linkdir inside read_linked_record & post-pin state swap before publish()!
mod = load_collector_mod(code)
mg = mod.META_API["read_linked_record"].__globals__
orig_walk_rel = mg["_walk_rel_from_anchor"]
(home / "linkmoved").mkdir()
def reparent_linkdir(anchor_fd, anchor_phys, subdirs, verify_pairs=None):
    res = orig_walk_rel(anchor_fd, anchor_phys, subdirs, verify_pairs=verify_pairs)
    if verify_pairs is None and subdirs == ["linkdir"]:
        (home / "linkdir").rename(home / "linkmoved/linkdir")
        (home / "linkdir").mkdir(); (home / "linkdir/local-rec.txt").write_text("slot=EXTERNAL_SECRET_SWAP\n")
    return res
c_td = mod.Collector(home, now)
c_td.read_state_inventory()
with mock.patch.dict(mg, {"_walk_rel_from_anchor": reparent_linkdir}):
    txt = c_td.linked_record_text("loc-ok.teardown-return-pending", "loc-ok")
c_td.close()
bassert(txt == "", f"Walk-1 linked reparent leaked: {txt!r}")

(home / "state/swap.meta").write_text("kind=ship\nspawn_gen=gs\n")
c_sw = mod.Collector(home, now)
orig_open_s = os.open; sw_hit = {"n": 0}
def swap_to_link(p, *a, **kw):
    if p == "swap.meta" and sw_hit["n"] == 0:
        sw_hit["n"] += 1
        (home / "state/swap.meta").unlink()
        (home / "state/swap.meta").symlink_to(outside / "secret_note.txt")
    return orig_open_s(p, *a, **kw)
try:
    with mock.patch.object(os, "open", side_effect=swap_to_link):
        try:
            mod.META_API["read_regular_text"]("swap.meta", c_sw._roots["state_fd"])
            bassert(False, "pre-open symlink swap not rejected by read_regular_text")
        except mod.MetaPathError:
            pass
finally:
    c_sw.close()
    (home / "state/swap.meta").unlink(missing_ok=True)

(home / "state/.open-loops-stale-surfaced").write_text("1\n")
col = mod.Collector(home, now, heartbeat=True)
col.collect()
(home / "state").rename(home / "state.real_moved")
(home / "state").symlink_to(outside)
pub = col.publish(); col.close()
bassert((home / "state.real_moved/open-loops.json").exists() and not (home / "state.real_moved/.open-loops-stale-surfaced").exists(), pub)
bassert(not (outside / "open-loops.json").exists() and not (outside / ".open-loops.lock").exists(), "post-pin escaped")
CASE

# 9. OSError EACCES/ENAMETOOLONG/NUL isolation & A/B/C/D confinement suites w/ os.lstat/os.open spy.
run_py_case oserror_and_path_confinement <<'CASE'
code, home, _, env = mkhome()
(home / "escape.meta").write_text("kind=ship\nspawn_gen=esc\n")
abs_trap = world / "abs_trap.meta"
abs_trap.write_text("kind=ship\nspawn_gen=abs\n")
(world / "subout").mkdir()
(world / "subout/sub.meta").write_text("kind=ship\nspawn_gen=sub\n")
(home / "state/sublink").symlink_to(world / "subout")
(home / "state/a\\b.meta").write_text("kind=ship\nspawn_gen=bs\n")
(home / "state/unreadable-reg.meta").write_text("kind=ship\nspawn_gen=u1\n")
(home / "state/unreadable-reg.meta").chmod(0)
(home / "state/healthy-sib.meta").write_text("kind=ship\nwindow=firstmate:hs\nspawn_gen=hs1\n")
long_id = "long-" + "x" * 255
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] unreadable-reg - EACCES (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] {long_id} - Too long (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] sibling-orphan - After long (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] healthy-sib - Healthy (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    "\n## Queued\n\n## Done\n"
)
res = run([code / "bin/fm-open-loops.sh", "--json"], env)
(home / "state/unreadable-reg.meta").chmod(0o600)
rep = json.loads(res.stdout)
cats = by_cat(rep)
bassert(rep["complete"] is False and cats.get("unreadable-reg") == {"orphan_in_flight"} and cats.get(long_id) == {"orphan_in_flight"}, cats)
bassert(cats.get("sibling-orphan") == {"orphan_in_flight"} and "healthy-sib" in cats, cats)
bassert("healthy-sib" not in {r["subject"] for r in rep["rows"] if r["category"] == "orphan_in_flight"}, rep)

trap_hits = []
orig_lstat, orig_open = os.lstat, os.open
def watch_p(p):
    s = str(p)
    return any(x in s for x in ("escape", "abs_trap", "sublink", "subout", "a\\b", "\x00"))
def spy_lstat(p, *a, **kw):
    if watch_p(p): trap_hits.append(("lstat", str(p)))
    return orig_lstat(p, *a, **kw)
def spy_open(p, *a, **kw):
    if watch_p(p): trap_hits.append(("open", str(p)))
    return orig_open(p, *a, **kw)

mod = load_collector_mod(code)
# Suite A (uncached, including direct _consume_snapshot malformed tasks[] confinement)
colA = mod.Collector(home, now); colA.read_state_inventory()
snapA = dict(
    backlog=dict(present=True, records=[
        dict(id="", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id=".", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id="..", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id=".hidden", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id="../escape", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id=str(abs_trap).replace(".meta", ""), structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id="sublink/sub", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id="a\\b", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id="nul\x00id", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
        dict(id="../cap-live", structured=True, state="in_flight", kind="ship", hold_kind="captain", hold_bucket="live", hold_reason="hq", since=iso(hours(1))),
        dict(id="healthy-sib", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
    ]),
    tasks=[
        dict(id="../escape", kind="ship", project=None, branch=None, spawn_gen="e", current_state=dict(state="unknown", source="none", detail=""), pr=dict(url=None), paths=dict(worktree=dict(path=None)), endpoint=dict(exists=False, agent_alive="missing")),
        dict(id="a\\b", kind="ship", project=None, branch=None, spawn_gen="bs", current_state=dict(state="unknown", source="none", detail=""), pr=dict(url=None), paths=dict(worktree=dict(path=None)), endpoint=dict(exists=False, agent_alive="missing")),
        dict(id="../only-in-tasks", kind="ship", project=None, branch=None, spawn_gen="ot", current_state=dict(state="unknown", source="none", detail=""), pr=dict(url=None), paths=dict(worktree=dict(path=None)), endpoint=dict(exists=False, agent_alive="missing")),
        dict(id="healthy-sib", kind="ship", project=None, branch=None, spawn_gen="hs1", current_state=dict(state="unknown", source="none", detail=""), pr=dict(url=None), paths=dict(worktree=dict(path=None)), endpoint=dict(exists=False, agent_alive="missing")),
    ],
)
with mock.patch.object(os, "lstat", side_effect=spy_lstat), mock.patch.object(os, "open", side_effect=spy_open):
    colA._consume_snapshot(snapA)
    colA.backlog_rows(); colA.worker_rows(); resA = colA.result()
colA.close()
bassert(not trap_hits and resA["complete"] is False and [t["id"] for t in colA.tasks] == ["healthy-sib"], (trap_hits, colA.tasks, resA))
bassert(by_cat(resA).get("../cap-live:captain-hold") == {"unanswered_question"} and "../cap-live" not in by_cat(resA), by_cat(resA))

# Suite B (cached malformed backlog IDs), C (cached a\b task beside state/a\b.meta), D (cached empty ID) via --heartbeat --json!
(home / "state/a\\b.meta").unlink()
snap = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env).stdout)
b_recs = snap["backlog"]["records"] + [
    dict(id="../escape", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
    dict(id="sublink/sub", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
    dict(id="nul\x00id", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
    dict(id="sur\ud800bad", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
    dict(id="sibling-after-sur", structured=True, state="in_flight", kind="ship", since=iso(hours(1))),
]
(home / "state/.home-input.json").write_text(json.dumps(dict(snap, generated_epoch=now, backlog=dict(snap["backlog"], records=b_recs))))
hbB = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(hbB["home_input_source"] == "cached" and hbB["complete"] is False and by_cat(hbB).get("sublink/sub") == {"orphan_in_flight"} and by_cat(hbB).get("sur\ud800bad") == {"orphan_in_flight"} and by_cat(hbB).get("sibling-after-sur") == {"orphan_in_flight"} and "healthy-sib" in by_cat(hbB), hbB)

(home / "state/a\\b.meta").write_text("kind=ship\nspawn_gen=bs\n")
bassert(not mod._valid_cached_task(dict(snap["tasks"][0], id="a\\b")), "cached a\\b task must fail valid_task_id")
for label, bad_tasks, bad_recs in (
    ("tasks-bs", snap["tasks"] + [dict(snap["tasks"][0], id="a\\b", spawn_gen="bs")], snap["backlog"]["records"]),
    ("rec-empty", snap["tasks"], snap["backlog"]["records"] + [dict(id="", structured=True, state="in_flight", kind="ship")]),
):
    (home / "state/.home-input.json").write_text(json.dumps(dict(snap, generated_epoch=now, tasks=bad_tasks, backlog=dict(snap["backlog"], records=bad_recs))))
    hbCD = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
    bassert(hbCD["home_input_source"] == "fresh" and "healthy-sib" in by_cat(hbCD), (label, hbCD))
CASE

# 10. Config overrides, second-deferral action receipts (0s & 3600s), python3 -I, 3.9, 5-file copy & lints.
run_py_case age_actions_and_standalone <<'CASE'
code, home, _, env = mkhome()
(home / "data/backlog.md").write_text(f"## In flight\n- [ ] act-o - Orphan (repo: firstmate) (kind: ship) (since {iso(hours(24))})\n## Queued\n## Done\n")

rep0 = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
r0 = rep0["rows"][0]
bassert(r0["limit_seconds"] == 0 and r0["overdue"] is True, r0)
bassert(run([code / "bin/fm-open-loops.sh", "--present-overdue"], env).returncode == 0, "present0")
bassert(run([code / "bin/fm-open-loops.sh", "--check-actions"], env).returncode == 1, "check-actions unpaid")
rec1 = (dt.datetime.fromtimestamp(now + 60, dt.timezone.utc)).strftime("%Y-%m-%dT%H:%M:%SZ")
bassert(run([code / "bin/fm-open-loops.sh", "action", r0["id"], "deferred", "--evidence", "d1", "--recheck", rec1], env).returncode == 0, "1st def0")
bassert(run([code / "bin/fm-open-loops.sh", "--check-actions"], env).returncode == 0, "check-actions paid")
def0_2 = run([code / "bin/fm-open-loops.sh", "action", r0["id"], "deferred", "--evidence", "d2", "--recheck", rec1], env)
bassert(def0_2.returncode == 1 and "second deferral refused; row is captain-visible; merge or escalate it" in def0_2.stdout and "steer," not in def0_2.stdout, def0_2.stdout)
bassert(run([code / "bin/fm-open-loops.sh", "action", r0["id"], "steered", "--evidence", "001.msg"], env).returncode == 1, "steered without inbox")
bassert(run([code / "bin/fm-open-loops.sh", "action", r0["id"], "escalated", "--evidence", "esc"], env).returncode == 0, "escalated")

(home / "state/open-loops.json").unlink()
(home / "config/open-loops.json").write_text(json.dumps(dict(age_limits_seconds=dict(orphan_in_flight=3600))))
rep_f = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], dict(env, FM_OPEN_LOOPS_NOW=str(hours(24) + 600))).stdout)
bassert(rep_f["rows"][0]["limit_seconds"] == 3600 and rep_f["rows"][0]["overdue"] is False, rep_f)
bassert(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).returncode == 0, "hb3600")
bassert(run([code / "bin/fm-open-loops.sh", "--present-overdue"], env).returncode == 0, "present3600")
bassert(run([code / "bin/fm-open-loops.sh", "action", r0["id"], "deferred", "--evidence", "w1", "--recheck", rec1], env).returncode == 0, "1st def3600")
def36_2 = run([code / "bin/fm-open-loops.sh", "action", r0["id"], "deferred", "--evidence", "w2", "--recheck", rec1], env)
bassert(def36_2.returncode == 1 and "second deferral refused; row is captain-visible; merge or escalate it" in def36_2.stdout and "steer," not in def36_2.stdout, def36_2.stdout)

(home / "config/open-loops.json").write_text(json.dumps(dict(age_limits_seconds=dict(bogus_cat=1))))
bassert(run([code / "bin/fm-open-loops.sh", "--json"], env).returncode == 1, "unknown key")
(home / "config/open-loops.json").unlink()

standalone = world / "standalone-bin"; standalone.mkdir()
for fn in ("fm-open-loops.sh", "fm_open_loops.py", "fm_open_loops_meta.py", "fm-duration.py", "fm-gh-rest.sh"):
    shutil.copy2(root / "bin" / fn, standalone / fn)
    (standalone / fn).chmod(0o755)
snap_payload = run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env).stdout
(standalone / "fm-fleet-snapshot.sh").write_text("#!/usr/bin/env bash\ncat <<'JSON'\n" + snap_payload + "\nJSON\n")
(standalone / "fm-fleet-snapshot.sh").chmod(0o755)
for pyexe in ("python3", "/usr/bin/python3"):
    if not shutil.which(pyexe): continue
    iso_res = run([pyexe, "-I", str(standalone / "fm_open_loops.py"), "--json"], env)
    iso_rep = json.loads(iso_res.stdout) if iso_res.returncode == 0 else {}
    bassert(iso_res.returncode == 0 and iso_rep.get("complete") is True and by_cat(iso_rep).get("act-o") == {"orphan_in_flight"}, (pyexe, iso_res.stderr, iso_rep))
sh5 = json.loads(run([standalone / "fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(sh5.get("complete") is True and by_cat(sh5).get("act-o") == {"orphan_in_flight"}, sh5)
mk_clean_git(home / "projects/firstmate")
deg5 = json.loads(run([standalone / "fm-open-loops.sh", "--json"], env).stdout)
bassert(deg5.get("complete") is False and by_cat(deg5).get("act-o") == {"orphan_in_flight"} and "coverage" in by_cat(deg5).get("ledger degraded", set()), deg5)
CASE

# 11. Lints & fixed-wait guard (skipped under mutant harness if requested).
if should_run lints_and_budget && [ -z "${FM_ORPHAN_SKIP_LINT:-}" ]; then
  printf '=== CASE lints_and_budget ===\n'
  python3 "$ROOT/bin/fm-defaults-lint.py" --root "$ROOT" --base origin/main >/dev/null \
    || fail "fm-defaults-lint failed"
  bash "$ROOT/bin/fm-guard-lint.sh" --root "$ROOT" --mode new-or-touched --base origin/main >/dev/null \
    || fail "fm-guard-lint failed"
  python3 "$ROOT/bin/fm-correct-lint.py" --root "$ROOT" --base origin/main >/dev/null \
    || fail "fm-correct-lint failed"
  python3 "$ROOT/bin/fm-test-fixed-waits.py" check "$ROOT/tests/fm-open-loops-orphan.test.sh" >/dev/null \
    || fail "fm-test-fixed-waits failed"
fi

echo "ok - orphan_in_flight detector, confinement, custody, races, and action receipts passed"
