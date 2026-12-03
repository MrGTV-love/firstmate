# re-attach to the lab minted by s1.sh
ROOT=$PWD
unset TMUX TMUX_PANE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE HERDR_ENV HERDR_SESSION HERDR_PANE_ID
export FM_HOME=$(cat /tmp/r5-labhome) TMUX_TMPDIR=$(cat /tmp/r5-tmuxdir)
case $FM_HOME in */fm-lab.*) ;; *) echo "not a lab"; exit 1;; esac
export TREEHOUSE_ROOT=$FM_HOME/work/th-root FM_BACKEND=tmux GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid
PROJ=$FM_HOME/projects/proj
mkbrief() { # id
  mkdir -p "$FM_HOME/data/$1"
  "$ROOT/bin/fm-brief.sh" "$1" proj --mode local-only >/dev/null 2>"/tmp/r5-brief-$1.err" || cat "/tmp/r5-brief-$1.err"
  python3 - "$FM_HOME/data/$1/brief.md" <<'PY'
import sys,re
p=sys.argv[1]; s=open(p).read()
s=s.replace('{TASK}','Add a feature file to the lab project so the copy custody flow can be exercised end to end.')
s=s.replace('{FIRSTMATE_SPEC}','Create feature.txt with one line and commit it.')
s=re.sub(r'\{[A-Z_]{4,}\}','Lab acceptance: feature.txt exists.',s)
s=s.replace('## Definition Of Done (task)\n','## Definition Of Done (task)\n\nDoD file: '+p.rsplit('/',1)[0]+'/dod.md\n',1)
open(p.rsplit('/',1)[0]+'/dod.md','w').write('## Definition Of Done (task)\nCapability in plain words: the feature file exists.\n### Mandatory items\nD1 Source: brief. Expected: feature.txt committed. Verify: git log. Edge/negative: none beyond absence. Evidence place: branch. Authority: agent\n')
open(p,'w').write(s)
PY
}
spawn() { "$ROOT/bin/fm-spawn.sh" "$1" "$PROJ" --mode local-only --yolo off --harness 'sleep 900; true' "${@:2}"; }
metaget() { sed -n "s/^$2=//p" "$FM_HOME/state/$1.meta" | tail -1; }
poolstate() { cat "$TREEHOUSE_ROOT"/.treehouse/*/treehouse-state.json | jq -c '.worktrees[]|{name,leased,lease_holder}'; }
custody() { python3 "$ROOT/bin/fm_copy_custody.py" "$@"; }
lab_down() { tmux kill-server 2>/dev/null; "$ROOT/bin/fm-lab-home.sh" teardown "$FM_HOME" && rm -rf "$FM_HOME"; }
