#!/usr/bin/env bash
# Live driver: runs the real firstmate scripts against disposable homes inside a
# throwaway Linux container. /src is the worktree (read-only); /small is a tiny tmpfs.
set -u
mkdir /tmp/work && (cd /src && tar --exclude=./.git -cf - .) | tar -xf - -C /tmp/work
cd /tmp/work || exit 1
git init -q && git -c user.name=t -c user.email=t@example.invalid add -A \
  && git -c user.name=t -c user.email=t@example.invalid commit -qm snapshot
R=/tmp/work
export FM_GATE_REFUSE_BYPASS=1 FM_GITHUB_ACCOUNTING=0
unset NO_MISTAKES_GATE
mkdir /tmp/fake && printf '#!/bin/sh\nexit 1\n' > /tmp/fake/tmux && chmod +x /tmp/fake/tmux
export PATH="/tmp/fake:$PATH"
# Observe process starts: every non-interactive bash logs its script name.
printf 'printf "%%s %%s\\n" "${0##*/}" "$*" >> "${STARTS:-/dev/null}"\n' > /tmp/count.env

check() { if eval "$2" >/dev/null 2>&1; then echo "  PASS $1"; else echo "  FAIL $1"; fi; }

mkhome() { # <dir> [state-dir]
  H=$1
  mkdir -p "$H/data" "$H/config" "$H/projects"
  if [ -n "${2:-}" ]; then ln -sfn "$2" "$H/state"; S=$2; else mkdir -p "$H/state"; S=$H/state; fi
  printf '## In flight\n- [ ] task-01 - first (repo: demo)\n- [ ] task-02 - second (repo: demo)\n\n## Queued\n\n## Done\n' > "$H/data/backlog.md"
  local n
  for n in 01 02; do
    printf 'window=test:fm-task-%s\nkind=ship\nharness=claude\nbackend=tmux\nspawn_gen=g1\n' "$n" > "$S/task-$n.meta"
    printf 'working: busy\n' > "$S/task-$n.status"
  done
  export FM_HOME=$H FM_STATE_OVERRIDE=$S FM_DATA_OVERRIDE=$H/data FM_CONFIG_OVERRIDE=$H/config FM_PROJECTS_OVERRIDE=$H/projects FM_ROOT_OVERRIDE=$R
}
refresh() { "$R/bin/fm-home-summary-refresh.sh"; }
ol() { : > /tmp/starts; STARTS=/tmp/starts BASH_ENV=/tmp/count.env "$R/bin/fm-open-loops.sh" "$@" > /tmp/ol.out 2>/tmp/ol.err; OLRC=$?; N=$(grep -c '^fm-fleet-snapshot.sh --home-input' /tmp/starts); }
src() { jq -r '.home_input_source // "absent"' /tmp/ol.out 2>/dev/null; }
show() { echo "  $1: rc=$OLRC source=$(src) snapshot_starts=$N"; }
perm() { stat -c '%a %F' "$1"; }

echo "== A. refresh publishes the shared input"
mkhome /tmp/h1
refresh; echo "  refresh rc=$?"
echo "  home-input: $(perm "$S/.home-input.json") | stage dir: $(perm "$S/.home-summary-stage") entries=$(ls -A "$S/.home-summary-stage" | wc -l)"
jq -c '{schema,fm_home,generated_epoch,tasks:[.tasks[].id],records:(.backlog.records|length)}' "$S/.home-input.json" | sed 's/^/  /'
check "input 0600 regular, stage 0700 empty" '[ "$(perm $S/.home-input.json)" = "600 regular file" ] && [ "$(stat -c %a $S/.home-summary-stage)" = 700 ] && [ -z "$(ls -A $S/.home-summary-stage)" ]'
FM_SNAPSHOT_NOW=2026-12-02T00:00:00Z FM_SNAPSHOT_NOW_EPOCH=1796169600 "$R/bin/fm-fleet-snapshot.sh" --secondmate-home-summary > /tmp/plain.json
FM_SNAPSHOT_NOW=2026-12-02T00:00:00Z FM_SNAPSHOT_NOW_EPOCH=1796169600 "$R/bin/fm-fleet-snapshot.sh" --secondmate-home-summary --emit-home-input /tmp/e.json > /tmp/emit.json
check "summary stdout identical with and without --emit-home-input" '[ -s /tmp/plain.json ] && cmp /tmp/plain.json /tmp/emit.json'

echo "== B. heartbeat reuses it; other modes read fresh"
ol --heartbeat --json; show "--heartbeat --json"
check "cached with zero snapshot starts" '[ $OLRC = 0 ] && [ "$(src)" = cached ] && [ $N = 0 ]'
cp /tmp/ol.out /tmp/cached.json
check "published state/open-loops.json carries source and epoch" 'jq -e ".home_input_source==\"cached\" and (.home_input_generated_epoch|type==\"number\")" $S/open-loops.json'
mv "$S/.home-input.json" /tmp/hold.json; ol --heartbeat --json; show "--heartbeat, input absent"
check "absent -> fresh" '[ "$(src)" = fresh ] && [ $N = 1 ]'
check "cached and fresh heartbeats report the same rows (ids/kinds)" '[ "$(jq -cS "[.rows[]|[.id,.kind]]" /tmp/cached.json)" = "$(jq -cS "[.rows[]|[.id,.kind]]" /tmp/ol.out)" ]'
mv /tmp/hold.json "$S/.home-input.json"
ol --json; show "--json (no heartbeat)"; check "non-heartbeat fresh, no new fields" '[ $N = 1 ] && [ "$(src)" = absent ]'
ol --heartbeat --check-in task-01; show "--heartbeat --check-in task-01"; check "check-in reads fresh" '[ $N -ge 1 ]'

echo "== C. adversarial fallbacks"
refresh; cp "$S/.home-input.json" /tmp/good.json
fb() { # <label>
  ol --heartbeat --json; show "$1"; check "$1 -> fresh" '[ $OLRC = 0 ] && [ "$(src)" = fresh ] && [ $N = 1 ]'
  rm -rf "$S/.home-input.json"; cp /tmp/good.json "$S/.home-input.json"
}
mut() { jq -c "$1" /tmp/good.json > "$S/.home-input.json"; }
ol --heartbeat --json; check "control: untouched copy is cached" '[ "$(src)" = cached ]'
mut '.generated_epoch -= 400'; fb "older than 360 s"
mut '.generated_epoch += 600'; fb "future timestamp"
mut '.generated_epoch |= tostring'; fb "string epoch"
mut '.fm_home="/tmp/elsewhere"'; fb "wrong home"
mut '.schema="x"'; fb "wrong schema"
mut '.tasks[0].endpoint=null'; fb "bad task shape"
printf '{trunc' > "$S/.home-input.json"; fb "truncated JSON"
rm "$S/.home-input.json"; ln -s /tmp/good.json "$S/.home-input.json"; fb "symlinked input"
cp "$S/task-02.meta" /tmp/m2
sed -i s/spawn_gen=g1/spawn_gen=g2/ "$S/task-02.meta"; fb "task relaunched (spawn_gen)"; cp /tmp/m2 "$S/task-02.meta"
cp /tmp/m2 "$S/task-03.meta"; fb "task added"; rm "$S/task-03.meta"
mv "$S/task-02.meta" /tmp/m2gone; fb "task removed"; mv /tmp/m2gone "$S/task-02.meta"
mkdir /tmp/otherdata; cp "$FM_DATA_OVERRIDE/backlog.md" /tmp/otherdata/
FM_DATA_OVERRIDE=/tmp/otherdata ol --heartbeat --json; show "FM_DATA_OVERRIDE changed"; check "other data dir -> fresh" '[ "$(src)" = fresh ] && [ $N = 1 ]'
refresh; sleep 3
FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE=1 ol --heartbeat --json; show "MAX_AGE=1 after 3 s"; check "setting honored" '[ "$(src)" = fresh ]'

echo "== D. SIGKILL mid-refresh, then sweep"
mkhome /tmp/h2; refresh
: > "$S/.home-input.json.backup"; : > "$S/.home-summary.json.unrelated"; : > "$S/.home-summary-error.old"
: > "$S/.home-summary-stage/.keepme"; ln -s /tmp/good.json "$S/.home-summary-stage/.home-input.json.link"
setsid "$R/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1 &
P=$!
for _ in $(seq 1 2000); do [ "$(find "$S/.home-summary-stage" -type f -name '.home-*' | wc -l)" -ge 3 ] && break; sleep 0.005; done
kill -9 -- -"$P"; wait "$P" 2>/dev/null
echo "  leaked after kill:"; find "$S/.home-summary-stage" -type f -name '.home-*' -printf '    %f\n'
find "$S/.home-summary-stage" -type f -name '.home-*' -printf '%f\n' > /tmp/leaked
check "kill left staging files" '[ -s /tmp/leaked ]'
for _ in 1 2 3 4 5 6; do refresh && break; sleep 5; done
echo "  stage after next refresh: $(ls -A "$S/.home-summary-stage" | tr '\n' ' ')"
check "leaked files swept" 'ok=0; while read -r f; do [ -e "$S/.home-summary-stage/$f" ] && ok=1; done < /tmp/leaked; [ $ok = 0 ]'
check "state/ look-alikes, published files, stage symlink and unrelated dotfile preserved" '[ -f $S/.home-input.json.backup ] && [ -f $S/.home-summary.json.unrelated ] && [ -f $S/.home-summary-error.old ] && [ -f $S/home-summary.json ] && [ -f $S/.home-input.json ] && [ -f $S/.home-summary-stage/.keepme ] && [ -L $S/.home-summary-stage/.home-input.json.link ] && [ -s /tmp/good.json ]'

echo "== E. hostile paths"
mkhome /tmp/h3; mkdir /tmp/victim; : > /tmp/victim/.home-input.json.precious; ln -s /tmp/victim "$S/.home-summary-stage"
refresh; rc=$?; echo "  symlinked stage dir: rc=$rc"
check "refuses, victim untouched" '[ $rc != 0 ] && [ -f /tmp/victim/.home-input.json.precious ] && [ ! -e $S/home-summary.json ]'
rm "$S/.home-summary-stage"; echo untouched > /tmp/target; ln -s /tmp/target "$S/.home-input.json"
refresh; rc=$?; echo "  symlinked .home-input.json: rc=$rc"
check "summary published, symlink target untouched, no strays" '[ $rc = 0 ] && [ -s $S/home-summary.json ] && [ "$(cat /tmp/target)" = untouched ] && [ -z "$(ls -A $S/.home-summary-stage)" ]'
"$R/bin/fm-fleet-snapshot.sh" --secondmate-home-summary --emit-home-input /tmp/h3/state/.home-input.json >/tmp/o 2>/tmp/err; rc=$?; echo "  emit to symlink rc=$rc: $(tail -n1 /tmp/err)"
check "snapshot refuses symlink target" '[ $rc != 0 ] && [ "$(cat /tmp/target)" = untouched ]'
"$R/bin/fm-fleet-snapshot.sh" --secondmate-home-summary --emit-home-input /tmp >/tmp/o 2>/tmp/err; rc=$?; check "refuses directory target" '[ $rc != 0 ]'
"$R/bin/fm-fleet-snapshot.sh" --home-input --emit-home-input /tmp/no.json >/tmp/o 2>/tmp/err; rc=$?; echo "  emit without summary mode rc=$rc: $(head -n1 /tmp/err)"
check "flag refused outside summary mode" '[ $rc != 0 ] && [ ! -e /tmp/no.json ]'
"$R/bin/fm-fleet-snapshot.sh" --secondmate-home-summary --emit-home-input /tmp/nodir/x.json >/tmp/o 2>/tmp/err; rc=$?; echo "  unwritable cache parent rc=$rc"
check "exit 6 with summary still on stdout" '[ $rc = 6 ] && jq -e .schema /tmp/o'

echo "== F. real full filesystem: cache cannot be written"
mkhome /tmp/h4 /small
{ printf '## In flight\n\n## Queued\n\n## Done\n'; for i in $(seq 1 600); do printf -- '- [x] done-%s - %0200d (repo: demo)\n' "$i" 0; done; } > "$FM_DATA_OVERRIDE/backlog.md"
"$R/bin/fm-fleet-snapshot.sh" --secondmate-home-summary --emit-home-input /tmp/size.json > /tmp/sum.json
echo "  sizes: summary=$(wc -c </tmp/sum.json) home-input=$(wc -c </tmp/size.json)"
df -k /small | tail -1 | sed 's/^/  tmpfs: /'
printf '{"schema":"fm-fleet-home-input.v1","prior":true}\n' > /small/.home-input.json
refresh 2>/tmp/err; rc=$?; echo "  refresh on small fs rc=$rc $(tail -n1 /tmp/err)"
check "summary published, prior cache untouched, no strays" '[ $rc = 0 ] && jq -e .schema /small/home-summary.json && jq -e .prior /small/.home-input.json && [ -z "$(ls -A /small/.home-summary-stage)" ]'

echo "== G. python3 probe cache across child shells"
REALPY=$(command -v python3)
for d in /tmp/pa /tmp/pb /tmp/rel1/tools /tmp/rel2/tools; do mkdir -p $d; printf '#!/bin/sh\necho "%s $*" >> /tmp/probes\nexec %s "$@"\n' "$d" "$REALPY" > $d/python3; chmod +x $d/python3; done
printf '#!/bin/sh\necho "rel2 nonposix" >> /tmp/probes\nexit 1\n' > /tmp/rel2/tools/python3
probe() { : > /tmp/probes; env -u _FM_POSIX_PYTHON -u _FM_POSIX_PYTHON_BIN bash -c ". $R/bin/fm-timeout-lib.sh; $1"; }
n() { wc -l < /tmp/probes; }
C="bash -c '. $R/bin/fm-timeout-lib.sh; fm_posix_python; echo rc=\$?'"
probe "export PATH=/tmp/pa:\$PATH; fm_posix_python; $C; $C" > /tmp/g; echo "  same PATH, parent+2 children probes=$(n)"; check "one probe" '[ $(n) = 1 ]'
probe "P=\$PATH; export PATH=/tmp/pa:\$P; fm_posix_python; export PATH=/tmp/pb:\$P; $C" >/tmp/g; echo "  PATH change probes=$(n)"; check "re-probed" '[ $(n) = 2 ]'
probe "export PATH=tools:\$PATH; cd /tmp/rel1; fm_posix_python; cd /tmp/rel2; $C" >/tmp/g; echo "  relative PATH, new cwd probes=$(n) $(cat /tmp/g)"; check "re-probed and second verdict is 'no'" '[ $(n) = 2 ] && grep -qx rc=1 /tmp/g'
probe "export PATH=/tmp/pa:\$PATH; export _FM_POSIX_PYTHON=1 _FM_POSIX_PYTHON_BIN=/tmp/pa/python3; fm_posix_python" >/tmp/g; echo "  junk verdict probes=$(n)"; check "junk value re-probed" '[ $(n) = 1 ]'
