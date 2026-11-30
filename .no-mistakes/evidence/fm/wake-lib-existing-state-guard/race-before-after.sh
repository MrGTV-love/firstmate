#!/usr/bin/env bash
# Mid-startup race: a uname shim deletes the home right before the state gate.
# Runs the real refresh worker from the base commit (6adf2475a) and from the change (2ade19dd3).
set -u
REPO=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-race-lab.XXXXXX"); trap 'rm -rf "$LAB"' EXIT
mkdir -p "$LAB/shim"; REAL_UNAME=$(command -v uname)
cat > "$LAB/shim/uname" <<'U'
#!/usr/bin/env bash
if [ -n "${DEL:-}" ] && [ -e "$DEL" ]; then rm -rf -- "$DEL"; echo fired > "$FIRED"; fi
exec "$REAL_UNAME" "$@"
U
chmod +x "$LAB/shim/uname"; printf '#!/usr/bin/env bash\nexit 1\n' > "$LAB/shim/tmux"; chmod +x "$LAB/shim/tmux"
for rev in 6adf2475a 2ade19dd3; do
  R="$LAB/root-$rev"; mkdir -p "$R"; git -C "$REPO" archive "$rev" bin | tar -x -C "$R"
  H="$LAB/home-$rev"; mkdir -p "$H"/{state,data,config,projects}; printf '## In flight\n\n## Queued\n\n## Done\n' > "$H/data/backlog.md"
  echo "== $rev: refresh --_worker, home deleted mid-startup =="
  env PATH="$LAB/shim:$PATH" REAL_UNAME="$REAL_UNAME" DEL="$H" FIRED="$LAB/fired-$rev" FM_ROOT_OVERRIDE="$R" FM_HOME="$H" \
    FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" \
    FM_HOME_SUMMARY_TIMEOUT=30 "$R/bin/fm-home-summary-refresh.sh" --_worker </dev/null >/dev/null 2>"$LAB/err-$rev"
  echo "  rc=$?  shim fired: $([ -e "$LAB/fired-$rev" ] && echo yes || echo no)"
  echo "  stderr: $(head -c 300 "$LAB/err-$rev")"
  if [ -e "$H/state" ]; then echo "  RESULT: removed state dir was RESURRECTED: $(ls -A "$H/state" | tr '\n' ' ')"; else echo "  RESULT: removed home stays removed"; fi
done
