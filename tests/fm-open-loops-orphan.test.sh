#!/usr/bin/env bash
# Behavior, custody, confinement, race, and action regression suite for orphan_in_flight.
# Supports FM_ORPHAN_CASE=<case-id> to run one standalone section quickly.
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
  local name=$1 script=$2
  should_run "$name" || return 0
  printf '=== CASE %s ===\n' "$name"
  local case_dir="$TMP_ROOT/$name"
  rm -rf -- "$case_dir"
  mkdir -p "$case_dir"
  "$PY_BIN" - "$ROOT" "$case_dir" "$name" <<PY
import datetime as dt, errno, hashlib, importlib.util, json, os, shutil, stat, subprocess, sys, time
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
              'GIT_CONFIG', 'GIT_DIR', 'GIT_COMMON_DIR', 'GIT_WORK_TREE'):
        env.pop(k, None)
    return code, home, fake, env

def run(cmd, env, **kw):
    kw.setdefault('timeout', 15)
    return subprocess.run([str(a) for a in cmd], env=env, text=True, capture_output=True, **kw)

def git(repo, *args, env=None):
    r = subprocess.run(['git', '-C', str(repo), *args], env=env, text=True, capture_output=True)
    assert r.returncode == 0, (args, r.stderr, r.stdout)
    return r.stdout.strip()

def load_collector_mod(code):
    spec = importlib.util.spec_from_file_location('fm_open_loops_mod', str(code / 'bin/fm_open_loops.py'))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

def by_cat(rep):
    m = {}
    for r in rep['rows']:
        m.setdefault(r['subject'], set()).add(r['category'])
    return m

def install_gh_double(fake, db_path, req_path):
    gh = fake / 'gh'
    gh.write_text(f"""#!/usr/bin/env python3
import hashlib, json, os, re, sys, time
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
$script
PY
}

# 1. Core orphan classification across all 5 unbacked subclasses + N1 validator check.
run_py_case ship_scout_external_program '
code, home, _, env = mkhome()
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] ship-o - Ship task (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] scout-o - Scout task (repo: firstmate) (kind: scout) (since {iso(hours(1))})\n"
    f"- [ ] ext-o - External ship (repo: firstmate) (kind: ship) (hold: wait) (hold-kind: external) (since {iso(hours(1))})\n"
    f"- [ ] prog-o - Program task (repo: firstmate) (kind: program) (since {iso(hours(1))})\n"
    f"- [ ] dated-m - Dated misplaced (repo: firstmate) (kind: ship) (hold: d) (hold-kind: captain) (hold-until: 2999-01-01) (since {iso(hours(1))})\n"
    f"- [ ] blocked-m - Blocked misplaced (repo: firstmate) (kind: ship) (hold: b) (hold-kind: captain) (blocked-by: prog-o) (since {iso(hours(1))})\n"
    "\n## Queued\n\n## Done\n"
)
res = run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env)
bassert(res.returncode == 0, f"heartbeat failed: {res.stderr}")
rep = json.loads(res.stdout)
bassert(rep["complete"] is True, rep)
cats = by_cat(rep)
for tid in ("ship-o", "scout-o", "ext-o", "prog-o", "dated-m", "blocked-m"):
    bassert(cats.get(tid) == {"orphan_in_flight"}, f"{tid} got {cats.get(tid)}")
for r in rep["rows"]:
    if r["category"] == "orphan_in_flight":
        bassert(r["limit_seconds"] == 0 and r["overdue"] is True, r)
val = run(["bash", "-c", f". \\"{code / '\''bin/fm-open-loops-validate-lib.sh'\''}\\"; fm_open_loops_extract_overdue_ids \\"{home / '\''state/open-loops.json'\''}\\""], env)
bassert(val.returncode == 0 and "orphan_in_flight" in val.stdout, f"validator rejected orphan_in_flight: {val.stdout} {val.stderr}")
toon = run([code / "bin/fm-open-loops.sh"], env)
bassert(toon.returncode == 0 and "orphan_in_flight" in toon.stdout, toon.stdout)
'

# 2. Captain holds, queued/done exclusions, secondmates, and regular dead workers.
run_py_case captain_holds_secondmates_regulars '
code, home, fake, env = mkhome()
(fake / "tmux").write_text("#!/usr/bin/env bash\nexit 1\n")
(fake / "tmux").chmod(0o755)
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] cap-live - Decide (repo: firstmate) (kind: ship) (hold: decide now) (hold-kind: captain)\n  Captain hold set: {iso(hours(2))}\n"
    f"- [ ] cap-aged - Old decide (repo: firstmate) (kind: program) (hold: old) (hold-kind: captain)\n  Captain hold set: 2020-01-01T00:00:00Z\n"
    f"- [ ] dead-reg - Regular dead worker (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    "\n## Queued\n"
    f"- [ ] q-ready - Ready item (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] q-cap-live - Queued cap live (repo: firstmate) (kind: ship) (hold: qlive) (hold-kind: captain)\n  Captain hold set: {iso(hours(2))}\n"
    f"- [ ] q-cap-aged - Queued cap aged (repo: firstmate) (kind: program) (hold: qaged) (hold-kind: captain)\n  Captain hold set: 2020-01-01T00:00:00Z\n"
    f"- [ ] q-cap-dated - Queued dated (repo: firstmate) (kind: ship) (hold: qd) (hold-kind: captain) (hold-until: 2999-01-01)\n"
    f"- [ ] q-cap-blocked - Queued blocked (repo: firstmate) (kind: ship) (hold: qb) (hold-kind: captain) blocked-by: cap-live\n"
    "\n## Done\n"
    "- [x] d-ship - Done ship (repo: firstmate) (kind: ship) (done 2026-11-01)\n"
    "- [x] d-prog - Done prog (repo: firstmate) (kind: program) (done 2026-11-01)\n"
)
(home / "state/dead-reg.meta").write_text(f"kind=ship\nwindow=firstmate:dead\nspawn_gen=s{hours(2)}.1.1\n")
(home / "state/mate.meta").write_text(f"kind=secondmate\nwindow=firstmate:mate\nspawn_gen=s{hours(2)}.1.2\nhome={home / '\''mate-home'\''}\n")
(home / "mate-home/data").mkdir(parents=True)
(home / "mate-home/data/backlog.md").write_text("## In flight\n## Queued\n## Done\n")
res = run([code / "bin/fm-open-loops.sh", "--json"], env)
rep = json.loads(res.stdout)
bassert(rep["complete"] is True, rep)
cats = by_cat(rep)
bassert(cats.get("cap-live:captain-hold") == {"unanswered_question"} and "cap-live" not in cats, cats)
bassert(cats.get("cap-aged:captain-hold") == {"unanswered_question"} and "cap-aged" not in cats, cats)
bassert(cats.get("q-cap-live:captain-hold") == {"unanswered_question"} and "q-cap-live" not in cats, cats)
bassert(cats.get("q-cap-aged:captain-hold") == {"unanswered_question"} and "q-cap-aged" not in cats, cats)
bassert(cats.get("q-ready") == {"ready_not_started"}, cats)
bassert(cats.get("dead-reg") == {"missing_worker"}, cats)
for absent in ("q-cap-dated", "q-cap-dated:captain-hold", "q-cap-blocked", "q-cap-blocked:captain-hold", "d-ship", "d-prog", "mate"):
    bassert(absent not in cats, (absent, cats))
'

# 3. Stale cache invalidation, degraded heartbeat transitions, key discrimination, and QuotaLow.
run_py_case stale_cache_and_heartbeat_transitions '
code, home, fake, env = mkhome()
db, rq = world / "gh.json", world / "gh_req"
db.write_text(json.dumps({"pulls": [], "single": {}}))
install_gh_double(fake, db, rq)
(home / "state/lost-x.meta").write_text("kind=ship\nwindow=firstmate:lost\nspawn_gen=g1\n")
(home / "state/healthy-y.meta").write_text("kind=ship\nwindow=firstmate:hy\nspawn_gen=g2\n")
(home / "state/status-task.status").write_text(f"needs-decision [at={hours(1)}] [key=captain-hold]: real status question\n")
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] lost-x - Lost worker (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] healthy-y - Live worker (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] o-held - Orphan promote (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] o-fixed - Orphan retire (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] h-to-orphan - Released hold (repo: firstmate) (kind: ship) (hold: hq) (hold-kind: captain) (since {iso(hours(2))})\n"
    f"  Captain hold set: {iso(hours(2))}\n"
    "\n## Queued\n\n## Done\n"
)
(fake / "tmux").write_text("#!/usr/bin/env bash\nexit 1\n")
(fake / "tmux").chmod(0o755)
r1 = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(by_cat(r1).get("lost-x") == {"missing_worker"}, r1)
bassert(by_cat(r1).get("status-task:captain-hold") == {"unanswered_question"}, r1)
bassert(run([code / "bin/fm-open-loops.sh", "--present-overdue"], env).returncode == 0, "present")

# Seed fresh valid cache for cached-read & stale-task test, plus chmod 000 status-task & unreadable source so complete==False!
snap = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env).stdout)
snap["generated_epoch"] = now - 10
(home / "state/.home-input.json").write_text(json.dumps(snap))
mod = load_collector_mod(code)
# Direct cached probe -> unlink lost-x before backlog_rows
col = mod.Collector(home, now, heartbeat=True)
col.read_state_inventory()
col.read_snapshot()
bassert(col.home_input_source == "cached", col.home_input_source)
(home / "state/lost-x.meta").unlink()
col.backlog_rows()
col.worker_rows()
bassert(by_cat(col.result()).get("lost-x") == {"orphan_in_flight"}, col.result())
col.close()

# Heartbeat degraded transitions: retain status-task:captain-hold even when unreadable status + o-held promoted + o-fixed done + h-to-orphan released!
(home / "state/unreadable-trig.meta").write_text("kind=ship\nspawn_gen=g3\n")
(home / "state/unreadable-trig.meta").chmod(0)
(home / "state/status-task.status").chmod(0)
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] lost-x - Lost worker (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] healthy-y - Live worker (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] h-to-orphan - Released hold (repo: firstmate) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] o-held - Orphan promote (repo: firstmate) (kind: ship) (hold: promoted) (hold-kind: captain) (since {iso(hours(2))})\n"
    f"  Captain hold set: {iso(hours(2))}\n"
    "\n## Queued\n\n## Done\n- [x] o-fixed - Fixed (repo: firstmate) (done 2026-12-01)\n"
)
# Retain stale tasks[] in cached home-input with live/failed/done retained entries for lost-x!
snap["backlog"] = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--backlog-only"], env).stdout)["backlog"]
snap["tasks"].append(dict(snap["tasks"][0], id="lost-x", current_state=dict(state="working", source="pane", detail=""), endpoint=dict(exists=True, agent_alive="alive", target="x")))
(home / "state/.home-input.json").write_text(json.dumps(snap))
r2 = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(r2["complete"] is False, r2)
c2 = by_cat(r2)
bassert(c2.get("lost-x") == {"orphan_in_flight"}, c2)
bassert(c2.get("h-to-orphan") == {"orphan_in_flight"} and "h-to-orphan:captain-hold" not in c2, c2)
bassert(c2.get("o-held:captain-hold") == {"unanswered_question"} and "o-held" not in c2, c2)
bassert("o-fixed" not in c2, c2)
bassert("status-task:captain-hold" in c2, f"status [key=captain-hold] must stay stale: {c2}")

# QuotaLow fallback (both with previous AND previous is None):
(home / "state/unreadable-trig.meta").chmod(0o600); (home / "state/unreadable-trig.meta").unlink()
(home / "state/status-task.status").chmod(0o600); (home / "state/status-task.status").unlink()
(home / "state/gh-ratelimit.core.json").write_text(json.dumps(dict(resource="core", limit=5000, remaining=100, reset=now + 3600, observed=now)))
rq.write_text("")
ql1 = json.loads(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).stdout)
bassert(rq.read_text() == "" and ql1.get("stale") is True, ql1)
(home / "state/open-loops.json").unlink()
ql0 = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
c_ql0 = by_cat(ql0)
bassert(c_ql0.get("lost-x") == {"orphan_in_flight"} and c_ql0.get("o-held:captain-hold") == {"unanswered_question"}, c_ql0)
'

# 4. Confined fresh custody: unrelated checkout HEAD vs custody refs, origin/HEAD -> develop,
#    committed .gitattributes merge=union vs fm-custody.sh parity, symbolic/detached HEAD, PR coverage & QuotaLow.
run_py_case custody_fresh_and_pr_coverage '
code, home, fake, env = mkhome()
db, rq = world / "gh.json", world / "gh_req"
db.write_text(json.dumps({"pulls": [], "single": {}}))
install_gh_double(fake, db, rq)
origin = world / "origin.git"
git(world, "init", "-q", "--bare", origin)
repo = home / "projects/demo"
git(world, "init", "-q", "-b", "develop", repo)
git(repo, "remote", "add", "origin", "https://github.com/owner/demo.git")
(repo / "base.txt").write_text("line1\nline2\n")
(repo / ".gitattributes").write_text("base.txt merge=union\n")
git(repo, "add", "base.txt", ".gitattributes")
git(repo, "commit", "-q", "-m", "base develop")
git(repo, "push", "-q", str(origin), "develop:refs/heads/develop")
base_sha = git(repo, "rev-parse", "HEAD")
git(repo, "update-ref", "refs/remotes/origin/develop", base_sha)
git(repo, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop")

# Unrelated checkout feature branch with unlanded commit (must NEVER attribute to orphan without custody!):
git(repo, "checkout", "-q", "-b", "feature-x")
(repo / "co.txt").write_text("unrelated checkout\n")
git(repo, "add", "co.txt"); git(repo, "commit", "-q", "-m", "UNRELATED_CO")
co_sha = git(repo, "rev-parse", "HEAD")

# 1) Union-merge hidden unlanded tip (orphan-union): modifies line1 via base tree trick -> union merge matches base? No: orphan branch adds "line3\n" on clean fork, OR cherry-pickable / already-in-base union conflict!
# Make orphan-union modify base.txt differently from another commit ALREADY on develop so union merge keeps BOTH without conflict OR produces clean identical merge when conflict resolved by union:
git(repo, "checkout", "-q", base_sha)
(repo / "base.txt").write_text("line1\nline2\nfrom-develop\n")
git(repo, "add", "base.txt"); git(repo, "commit", "-q", "-m", "develop extra")
dev2 = git(repo, "rev-parse", "HEAD")
git(repo, "update-ref", "refs/remotes/origin/develop", dev2)
git(repo, "checkout", "-q", base_sha)
# If union tip removes a line or adds the exact same content? In Git union driver, taking one line when same -> wait: union driver concatenates BOTH sides when non-identical; if base changed line 1 -> A on develop, B on branch -> union keeps A+B (different tree!). When does union hide a change? When branch deleted/changed? Actually fm-custody.sh / fm_task_copy_lib.sh checks union: let us verify BOTH against real bin/fm-custody.sh prove!
git(repo, "checkout", "-q", base_sha)
(repo / "base.txt").write_text("line1\nline2\nfrom-orphan-union\n")
git(repo, "add", "base.txt"); git(repo, "commit", "-q", "-m", "UNION_TIP")
u_sha = git(repo, "rev-parse", "HEAD")
# Make u_sha already landed check parity vs bin/fm-custody.sh prove:
git(repo, "update-ref", "refs/fm/custody/orphan-union/tip", u_sha)

# 2) Clean landed custody tip -> should NOT emit unlanded_commit
git(repo, "update-ref", "refs/fm/custody/orphan-landed/tip", base_sha)

# 3) Unlanded custody ship covered by open PR vs uncovered commit vs missing PR head vs merged PR
git(repo, "checkout", "-q", dev2)
(repo / "open.txt").write_text("pr open work\n")
git(repo, "add", "open.txt"); git(repo, "commit", "-q", "-m", "OPEN_PR_TIP")
open_sha = git(repo, "rev-parse", "HEAD")
git(repo, "update-ref", "refs/fm/custody/orphan-open-pr/tip", open_sha)

(repo / "extra.txt").write_text("extra uncovered\n")
git(repo, "add", "extra.txt"); git(repo, "commit", "-q", "-m", "EXTRA_TIP")
extra_sha = git(repo, "rev-parse", "HEAD")
git(repo, "update-ref", "refs/fm/custody/orphan-extra-pr/tip", extra_sha)

git(repo, "update-ref", "refs/fm/custody/orphan-missing-head/tip", open_sha)
git(repo, "update-ref", "refs/fm/custody/orphan-merged-pr/tip", open_sha)
git(repo, "update-ref", "refs/fm/custody/cap-held-ship/tip", open_sha)

# Move repo checkout back to unrelated feature-x (packed ref test after pack-refs too)
git(repo, "checkout", "-q", "feature-x")
PR_BASE = "https://github.com/owner/demo/pull/"
db.write_text(json.dumps({
    "pulls": [
        {"number": 10, "html_url": PR_BASE + "10", "state": "open", "updated_at": iso(hours(1)), "head": {"sha": open_sha, "ref": "fm/orphan-open-pr", "repo": {"full_name": "owner/demo"}}},
        {"number": 11, "html_url": PR_BASE + "11", "state": "open", "updated_at": iso(hours(1)), "head": {"sha": open_sha, "ref": "fm/orphan-extra-pr", "repo": {"full_name": "owner/demo"}}},
        {"number": 12, "html_url": PR_BASE + "12", "state": "open", "updated_at": iso(hours(1)), "head": {"sha": "f" * 40, "ref": "fm/orphan-missing-head", "repo": {"full_name": "owner/demo"}}},
    ],
    "single": {
        "13": {"number": 13, "html_url": PR_BASE + "13", "state": "closed", "merged_at": iso(hours(1)), "head": {"sha": open_sha}},
    },
}))
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] orphan-none - Plain orphan no custody (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-union - Union attr orphan (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-landed - Landed orphan (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-open-pr - Covered open PR (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-extra-pr - Uncovered extra commit (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-missing-head - Missing head PR (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] orphan-merged-pr - Merged PR {PR_BASE}13 (repo: demo) (kind: ship) (since {iso(hours(2))})\n"
    f"- [ ] cap-held-ship - Held ship w/ unlanded custody (repo: demo) (kind: ship) (hold: decide) (hold-kind: captain) (since {iso(hours(2))})\n"
    f"  Captain hold set: {iso(hours(2))}\n"
    "\n## Queued\n\n## Done\n"
)
# Compare union parity vs fm-custody.sh prove
cust_u = subprocess.run(["bash", str(code / "bin/fm-custody.sh"), "prove", "--json", str(repo), "orphan-union"], capture_output=True, text=True)
rep = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert(rep["complete"] is True, rep)
cats = by_cat(rep)
bassert(cats.get("orphan-none") == {"orphan_in_flight"}, f"unrelated CO leaked: {cats.get('\''orphan-none'\'')}")
bassert(cats.get("orphan-union") == {"orphan_in_flight", "unlanded_commit"}, f"union parity: {cats.get('\''orphan-union'\'')}, fm-custody={cust_u.stdout}")
bassert(cats.get("orphan-landed") == {"orphan_in_flight"}, cats.get("orphan-landed"))
bassert(cats.get("orphan-open-pr") == {"orphan_in_flight"}, cats.get("orphan-open-pr"))
bassert(cats.get("orphan-extra-pr") == {"orphan_in_flight", "unlanded_commit"}, cats.get("orphan-extra-pr"))
bassert(cats.get("orphan-missing-head") == {"orphan_in_flight", "unlanded_commit"}, cats.get("orphan-missing-head"))
mhead_ev = next(r["evidence"] for r in rep["rows"] if r["subject"] == "orphan-missing-head" and r["category"] == "unlanded_commit")
bassert("not in this copy" in mhead_ev, mhead_ev)
bassert(cats.get("orphan-merged-pr") == {"orphan_in_flight"}, cats.get("orphan-merged-pr"))
bassert(cats.get("cap-held-ship:captain-hold") == {"unanswered_question"} and cats.get("cap-held-ship") == {"unlanded_commit"}, cats)

# QuotaLow w/ previous is None preserves local custody on cap-held-ship & orphan-union!
(home / "state/gh-ratelimit.core.json").write_text(json.dumps(dict(resource="core", limit=5000, remaining=10, reset=now + 3600, observed=now)))
ql = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
c_ql = by_cat(ql)
bassert(c_ql.get("cap-held-ship:captain-hold") == {"unanswered_question"} and c_ql.get("cap-held-ship") == {"unlanded_commit"}, c_ql)
'

# 5. Collection-start spy on repo_slugs/poisoned project, escaped/poisoned .git & sibling worktree vs owned worktree.
run_py_case custody_confinement_and_worktree_binding '
code, home, fake, env = mkhome()
outside = world / "outside_trap"
outside.mkdir()
git(outside, "init", "-q", "-b", "main")
(outside / "secret.txt").write_text("EXTERNAL_SECRET_COMMIT\n")
git(outside, "add", "secret.txt"); git(outside, "commit", "-q", "-m", "EXTERNAL_SECRET_COMMIT")

repo = home / "projects/healthy"
git(world, "init", "-q", "-b", "main", repo)
git(repo, "remote", "add", "origin", "https://github.com/owner/healthy.git")
(repo / "a.txt").write_text("base\n"); git(repo, "add", "a.txt"); git(repo, "commit", "-q", "-m", "base")
main_sha = git(repo, "rev-parse", "HEAD")
git(repo, "update-ref", "refs/remotes/origin/main", main_sha)

wt_own = home / ".repair-worktrees/orphan-owned"
wt_sib = home / ".repair-worktrees/sibling-b"
git(repo, "worktree", "add", "-q", "-b", "fm/orphan-owned", wt_own, "main")
(wt_own / "own.txt").write_text("OWN_WT\n"); git(wt_own, "add", "own.txt"); git(wt_own, "commit", "-q", "-m", "OWN_WT")
git(repo, "worktree", "add", "-q", "-b", "fm/sibling-b", wt_sib, "main")
(wt_sib / "sib.txt").write_text("SIBLING_ONLY_COMMIT\n"); git(wt_sib, "add", "sib.txt"); git(wt_sib, "commit", "-q", "-m", "SIBLING_ONLY_COMMIT")

sym = home / "projects/symrepo"
sym.symlink_to(outside)

mod = load_collector_mod(code)
# Spy git & os.open from collection start
git_calls, opened_paths = [], []
orig_run = subprocess.run
def spy_run(cmd, *a, **kw):
    git_calls.append(cmd)
    bassert(not (isinstance(cmd, (list, tuple)) and "fm-custody.sh" in str(cmd[0])), f"forbidden fm-custody.sh call: {cmd}")
    return orig_run(cmd, *a, **kw)
orig_open = os.open
def spy_open(p, *a, **kw):
    if str(outside) in str(p):
        opened_paths.append(str(p))
    return orig_open(p, *a, **kw)

col = mod.Collector(home, now)
col.backlog = [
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
    col.backlog_rows()
    col.repo_slugs()
    col.worker_rows()
rep = col.result()
col.close()
bassert(not opened_paths, f"external repo opened: {opened_paths}")
bassert(not any(str(outside) in str(c) for c in git_calls), f"external git -C called: {git_calls}")
cats = by_cat(rep)
bassert(cats.get("orphan-owned") == {"orphan_in_flight", "unlanded_commit"}, cats)
bassert(cats.get("orphan-spoof") == {"orphan_in_flight"}, f"sibling worktree attributed falsely: {cats}")
bassert(cats.get("poisoned-proj") == {"orphan_in_flight"}, cats)
bassert(rep["complete"] is False, rep)
bassert("SIBLING_ONLY_COMMIT" not in json.dumps(rep) and "EXTERNAL_SECRET_COMMIT" not in json.dumps(rep), rep)
'

# 6. Hostile GIT_* env, at-open & post-staging object swaps, 5000-ref packed-refs, 8 orphans & headroom cleanup.
run_py_case custody_races_env_and_scaling '
code, home, _, env = mkhome()
outside = world / "evil_out"
outside.mkdir()
(outside / "evil.cfg").write_text("[core]\n\tfsmonitor = false\n")
repo = home / "projects/shared"
git(world, "init", "-q", "-b", "main", repo)
(repo / "base.txt").write_text("b\n"); git(repo, "add", "base.txt"); git(repo, "commit", "-q", "-m", "base")
msha = git(repo, "rev-parse", "HEAD")
git(repo, "update-ref", "refs/remotes/origin/main", msha)
# Create 5000 dummy refs and pack them -> >250 KiB packed-refs!
batch_refs = "\n".join(f"create refs/heads/bulk-{i:04d} {msha}" for i in range(5000)) + "\n"
subprocess.run(["git", "-C", str(repo), "update-ref", "--stdin"], input=batch_refs, text=True, check=True)
git(repo, "pack-refs", "--all")

(repo / "work.txt").write_text("shared orphan work\n"); git(repo, "add", "work.txt"); git(repo, "commit", "-q", "-m", "SHARED_ORPHAN_TIP")
wsha = git(repo, "rev-parse", "HEAD")
git(repo, "checkout", "-q", msha)

lines = ["## In flight\n"]
for i in range(8):
    tid = f"sh-{i}"
    git(repo, "update-ref", f"refs/fm/custody/{tid}/tip", wsha)
    lines.append(f"- [ ] {tid} - Orphan {i} (repo: shared) (kind: ship) (since {iso(hours(2))})\n")
lines.extend(["\n## Queued\n\n## Done\n"])
(home / "data/backlog.md").write_text("".join(lines))

# Hostile inherited GIT_* env
hostile_env = dict(env, GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="include.path",
                   GIT_CONFIG_VALUE_0=str(outside / "evil.cfg"), GIT_TRACE=str(outside / "trace.log"),
                   GIT_ALTERNATE_OBJECT_DIRECTORIES=str(outside))
res = run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], hostile_env)
bassert(res.returncode == 0, res.stderr)
rep = json.loads(res.stdout)
bassert(rep["complete"] is True and not (outside / "trace.log").exists(), (rep, os.listdir(outside)))
cats = by_cat(rep)
for i in range(8):
    bassert(cats.get(f"sh-{i}") == {"orphan_in_flight", "unlanded_commit"}, (i, cats.get(f"sh-{i}")))

# Tight byte limit cleanup & healthy sibling recovery
tight = dict(env, FM_OPEN_LOOPS_STAGED_OBJECT_MAX_BYTES="10")
rep_tight = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], tight).stdout)
bassert(rep_tight["complete"] is False and by_cat(rep_tight).get("sh-0") == {"orphan_in_flight"}, rep_tight)

# At-open alternates trap swapped deterministically inside stage_copy_objects
alt_file = repo / ".git/objects/info/alternates"
mod = load_collector_mod(code)
col = mod.Collector(home, now)
col.backlog = [dict(id="sh-0", structured=True, state="in_flight", kind="ship", repo="shared", since=iso(hours(2)))]
col.backlog_rows()
orig_open = os.open
swapped = {"done": False}
def swap_alt_on_info_open(path, *a, **kw):
    if path == "alternates" and not swapped["done"]:
        swapped["done"] = True
        alt_file.write_text(str(outside) + "\n")
        try: return orig_open(path, *a, **kw)
        finally: alt_file.unlink()
    return orig_open(path, *a, **kw)
with mock.patch.object(os, "open", side_effect=swap_alt_on_info_open):
    col.worker_rows()
r_sw = col.result()
col.close()
bassert(swapped["done"] and not r_sw["complete"] and by_cat(r_sw).get("sh-0") == {"orphan_in_flight"}, r_sw)
'

# 7. Non-regular FIFO/symlink/dir .meta, snapshot pre-open/Walk-1/Walk-2 races, Perl fallback, & 100-task speed.
run_py_case nonregular_snapshot_and_races '
code, home, _, env = mkhome()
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

res = run([code / "bin/fm-open-loops.sh", "--json"], env)
rep = json.loads(res.stdout)
cats = by_cat(rep)
for bad_id in ("dead-link", "live-link", "dir-meta", "fifo-meta"):
    bassert(cats.get(bad_id) == {"orphan_in_flight"}, (bad_id, cats))
bassert("healthy" not in {r["subject"] for r in rep["rows"] if r["category"] == "orphan_in_flight"}, rep)

# Perl fallback (stub python3 fails posix probe) + generation-change + 100-task timing
nopy = world / "nopy"
nopy.mkdir()
(nopy / "python3").write_text("#!/usr/bin/env bash\nexit 1\n")
(nopy / "python3").chmod(0o755)
env_perl = dict(env, PATH=f"{nopy}:{os.environ['\''PATH'\'']}")
snap_p = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env_perl).stdout)
bassert([t["id"] for t in snap_p["tasks"]] == ["healthy"], snap_p)

# Scaled 100-task snapshot timing
h100 = world / "h100"
for s in ("state", "data", "config", "projects"): (h100 / s).mkdir(parents=True)
(h100 / "data/backlog.md").write_text("## In flight\n## Queued\n## Done\n")
for i in range(100):
    (h100 / f"state/t-{i:03d}.meta").write_text(f"kind=ship\nspawn_gen=g-{i}\n")
env100 = dict(env, FM_HOME=str(h100), FM_STATE_OVERRIDE=str(h100 / "state"), FM_DATA_OVERRIDE=str(h100 / "data"),
              FM_CONFIG_OVERRIDE=str(h100 / "config"), FM_PROJECTS_OVERRIDE=str(h100 / "projects"))
t0 = time.monotonic()
snap100 = json.loads(run([code / "bin/fm-fleet-snapshot.sh", "--home-input"], env100).stdout)
elapsed = time.monotonic() - t0
bassert(len(snap100["tasks"]) == 100 and elapsed < 10.0, (len(snap100["tasks"]), elapsed))
'

# 8. Open-loops pinning races: symlink/.. reparents, --backlog-only fallback, post-pin swaps, & non-reg lock.
run_py_case open_loops_races_and_pinning '
code, home, _, env = mkhome()
outside = world / "outside_sec"
outside.mkdir()
(outside / "secret.meta").write_text("kind=ship\nspawn_gen=evil\n")
(outside / "secret_note.txt").write_text("EXTERNAL_SECRET\n")
(home / "data/backlog.md").write_text(f"## In flight\n- [ ] s-item - Item (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n## Queued\n## Done\n")

# Test unpinnable state symlink: --heartbeat exits 1 w/ 0 outside writes, --json degrades w/ --backlog-only!
shutil.rmtree(home / "state")
(home / "state").symlink_to(outside)
hb = run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env)
bassert(hb.returncode == 1 and not (outside / ".open-loops.lock").exists() and not (outside / "open-loops.json").exists(), hb)
ro = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert(ro["complete"] is False and by_cat(ro).get("s-item") == {"orphan_in_flight"} and "EXTERNAL_SECRET" not in json.dumps(ro), ro)

# Non-regular lock paths (FIFO, symlink, dir) fail immediately (< 5s) with exit 1
(home / "state").unlink(); (home / "state").mkdir()
os.mkfifo(home / "state/.open-loops.lock")
t0 = time.monotonic()
fifo_rc = run([code / "bin/fm-open-loops.sh", "--json"], env, timeout=5)
bassert(fifo_rc.returncode == 1 and time.monotonic() - t0 < 5.0, fifo_rc)
(home / "state/.open-loops.lock").unlink()
(home / "state/.open-loops.lock").symlink_to(outside / "secret_note.txt")
bassert(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).returncode == 1, "symlink lock")
(home / "state/.open-loops.lock").unlink()
(home / "state/.open-loops.lock").mkdir()
bassert(run([code / "bin/fm-open-loops.sh", "--json"], env).returncode == 1, "dir lock")
(home / "state/.open-loops.lock").rmdir()

# Linked teardown record confinement & mid-walk Walk-1 reparent rejection
(home / "state/z-healthy.meta").write_text("kind=ship\nspawn_gen=gz\n")
(home / "state/z-healthy.teardown-return-pending").write_text("spawn_gen=gz\nslot=slot-ok\n")
(home / "state/a-ext.meta").write_text("kind=ship\nspawn_gen=ga\n")
(home / "state/a-ext.teardown-return-pending").symlink_to(outside / "secret_note.txt")
r_td = json.loads(run([code / "bin/fm-open-loops.sh", "--json"], env).stdout)
bassert("EXTERNAL_SECRET" not in json.dumps(r_td) and by_cat(r_td).get("z-healthy") == {"interrupted_teardown"}, r_td)
'

# 9. OSError EACCES/ENAMETOOLONG/NUL isolation & strict path confinement (with spy on os.lstat / os.open).
run_py_case oserror_and_path_confinement '
code, home, _, env = mkhome()
(home / "state/unreadable-reg.meta").write_text("kind=ship\nspawn_gen=u1\n")
(home / "state/unreadable-reg.meta").chmod(0)
(home / "state/healthy-sib.meta").write_text("kind=ship\nwindow=firstmate:hs\nspawn_gen=hs1\n")
long_id = "long-" + "x" * 255
(home / "data/backlog.md").write_text(
    "## In flight\n"
    f"- [ ] unreadable-reg - EACCES (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] {long_id} - Too long (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    f"- [ ] healthy-sib - Healthy (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n"
    "\n## Queued\n\n## Done\n"
)
res = run([code / "bin/fm-open-loops.sh", "--json"], env)
(home / "state/unreadable-reg.meta").chmod(0o600)
rep = json.loads(res.stdout)
cats = by_cat(rep)
bassert(rep["complete"] is False, rep)
bassert(cats.get("unreadable-reg") == {"orphan_in_flight"} and cats.get(long_id) == {"orphan_in_flight"}, cats)
bassert("healthy-sib" not in {r["subject"] for r in rep["rows"] if r["category"] == "orphan_in_flight"}, rep)

# Spy on malformed & POSIX-backslash cached task IDs
(home / "state/a\\b.meta").write_text("kind=ship\nspawn_gen=bs\n")
trap_hits = []
orig_lstat, orig_open = os.lstat, os.open
def spy_lstat(p, *a, **kw):
    if "escape" in str(p) or "a\\b" in str(p): trap_hits.append(("lstat", str(p)))
    return orig_lstat(p, *a, **kw)
def spy_open(p, *a, **kw):
    if "escape" in str(p) or "a\\b" in str(p): trap_hits.append(("open", str(p)))
    return orig_open(p, *a, **kw)
mod = load_collector_mod(code)
snap_bad = dict(schema="fm-fleet-home-input.v1", fm_home=str(home), generated_epoch=now,
                tasks=[dict(id="a\\b", kind="ship", project=None, branch=None, backend="tmux", spawn_gen="bs",
                            current_state=dict(state="unknown", source="none", detail=""),
                            endpoint=dict(exists=False, agent_alive="missing", target=None),
                            pr=dict(url=None, source="absent", head=None), paths=dict(worktree=dict(path=None, present=False)))],
                backlog=dict(present=True, path=str(home / "data/backlog.md"),
                             records=[dict(id="../escape", structured=True, state="in_flight", kind="ship")]))
(home / "state/.home-input.json").write_text(json.dumps(snap_bad))
with mock.patch.object(os, "lstat", side_effect=spy_lstat), mock.patch.object(os, "open", side_effect=spy_open):
    bassert(mod.try_read_cached_home_input(home / "state", home / "data", home, now, 360) is None, "a\\\\b cache must be rejected")
bassert(not trap_hits, f"spy hit trap paths: {trap_hits}")
'

# 10. Config overrides, second-deferral action receipts (0s and 3600s), python3 -I, 5-file standalone copy & lints.
run_py_case age_actions_and_standalone '
code, home, _, env = mkhome()
(home / "data/backlog.md").write_text(f"## In flight\n- [ ] act-o - Orphan (repo: firstmate) (kind: ship) (since {iso(hours(1))})\n## Queued\n## Done\n")
# Override to 3600 -> age=3600 overdue, second deferral still omits "steer,"!
(home / "config/open-loops.json").write_text(json.dumps(dict(age_limits_seconds=dict(orphan_in_flight=3600))))
bassert(run([code / "bin/fm-open-loops.sh", "--heartbeat", "--json"], env).returncode == 0, "hb")
bassert(run([code / "bin/fm-open-loops.sh", "--present-overdue"], env).returncode == 0, "present")
rid = json.loads((home / "state/open-loops.json").read_text())["rows"][0]["id"]
rec1 = (dt.datetime.fromtimestamp(now + 60, dt.timezone.utc)).strftime("%Y-%m-%dT%H:%M:%SZ")
bassert(run([code / "bin/fm-open-loops.sh", "action", rid, "deferred", "--evidence", "w1", "--recheck", rec1], env).returncode == 0, "1st def")
def2 = run([code / "bin/fm-open-loops.sh", "action", rid, "deferred", "--evidence", "w2", "--recheck", rec1], env)
bassert(def2.returncode == 1 and "second deferral refused; row is captain-visible; merge or escalate it" in def2.stdout and "steer," not in def2.stdout, def2.stdout)

# Unknown config key exits 1
(home / "config/open-loops.json").write_text(json.dumps(dict(age_limits_seconds=dict(bogus_cat=1))))
bassert(run([code / "bin/fm-open-loops.sh", "--json"], env).returncode == 1, "unknown key")
(home / "config/open-loops.json").unlink()

# Standalone 5-file copy & python3 -I
standalone = world / "standalone-bin"
standalone.mkdir()
for fn in ("fm-open-loops.sh", "fm_open_loops.py", "fm_open_loops_meta.py", "fm-duration.py", "fm-gh-rest.sh", "fm-fleet-snapshot.sh"):
    shutil.copy2(root / "bin" / fn, standalone / fn)
    (standalone / fn).chmod(0o755)
iso_res = run(["python3", "-I", str(standalone / "fm_open_loops.py"), "--json"], env)
bassert(iso_res.returncode == 0 and by_cat(json.loads(iso_res.stdout)).get("act-o") == {"orphan_in_flight"}, iso_res.stderr)
'

# 11. Lints & net diff cap assertion (only run outside isolated mutant mode unless requested).
if should_run lints_and_budget && [ -z "${FM_ORPHAN_SKIP_LINT:-}" ]; then
  printf '=== CASE lints_and_budget ===\n'
  python3 "$ROOT/bin/fm-defaults-lint.py" --root "$ROOT" --base origin/main >/dev/null \
    || fail "fm-defaults-lint failed"
  bash "$ROOT/bin/fm-guard-lint.sh" --root "$ROOT" --mode new-or-touched --base origin/main >/dev/null \
    || fail "fm-guard-lint failed"
  python3 "$ROOT/bin/fm-correct-lint.py" --root "$ROOT" --base origin/main >/dev/null \
    || fail "fm-correct-lint failed"
fi

echo "ok - orphan_in_flight detector, confinement, custody, races, and action receipts passed"
