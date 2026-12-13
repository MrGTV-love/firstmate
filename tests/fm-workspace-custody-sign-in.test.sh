#!/usr/bin/env bash
# Behavior specification for bin/fm_workspace_custody_sign_in.py: a project whose
# only sign-in is the token in its origin address still gets working copies, and the
# token stays in the project. Runs the real acquire against a password-protected
# git server on this machine.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE CONFIG CONFIG_DIR
unset GIT_ASKPASS SSH_ASKPASS GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
TMP_ROOT=$(fm_test_tmproot fm-custody-sign-in)
fm_git_identity fmtest fmtest@example.invalid
# shellcheck source=bin/fm-workspace-custody-lib.sh
. "$ROOT/bin/fm-workspace-custody-lib.sh"

FIRST=first-not-a-real-token SECOND=second-not-a-real-token
export GIT_CONFIG_GLOBAL="$TMP_ROOT/gitconfig" GIT_TERMINAL_PROMPT=0
SERVED="$TMP_ROOT/served" SEED="$TMP_ROOT/seed"

# Serves $SERVED to anyone who sends the password now in $TMP_ROOT/password. The
# test library stops it with the test's other background jobs.
start_server() {
  cat > "$TMP_ROOT/server.py" <<'PY'
import base64, functools, http.server, os, sys
served, password_file, port_file = sys.argv[1:]
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        kind, _, value = self.headers.get("Authorization", "").partition(" ")
        sent = base64.b64decode(value).decode().partition(":")[2] if kind == "Basic" else None
        if sent == open(password_file).read().strip():
            return super().do_GET()
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="test"')
        self.send_header("Content-Length", "0")
        self.end_headers()
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=served))
with open(port_file + ".new", "w") as out: out.write(str(server.server_port))
os.replace(port_file + ".new", port_file)
server.serve_forever()
PY
  python3 "$TMP_ROOT/server.py" "$SERVED" "$TMP_ROOT/password" "$TMP_ROOT/port" &
  until [ -s "$TMP_ROOT/port" ]; do
    kill -0 "$!" 2>/dev/null || fail "fixture: the git server did not start"
    sleep 0.05
  done
  HOST="127.0.0.1:$(cat "$TMP_ROOT/port")"
}

publish() {  # <message>: one new commit on the server's main
  git -C "$SEED" commit -q --allow-empty -m "$1"
  git -C "$SEED" push -q "$SERVED/widgets.git" main
  git -C "$SERVED/widgets.git" update-server-info
  NEWEST=$(git -C "$SEED" rev-parse HEAD)
}

new_home() {  # <name> <origin>: a home, its custody root and one project
  FM_HOME="$TMP_ROOT/$1/home"; export FM_HOME
  CUSTODY="$TMP_ROOT/$1/custody" PROJECT="$TMP_ROOT/$1/it's widgets"
  mkdir -p "$FM_HOME/config" "$FM_HOME/state" "$CUSTODY"
  printf '%s\n' "$CUSTODY" > "$FM_HOME/config/workspace-custody-root"
  git init -q -b main "$PROJECT"
  git -C "$PROJECT" remote add origin "$2"
  printf '[credential]\n\thelper =\n' > "$GIT_CONFIG_GLOBAL"
}

acquire() {  # <task>
  fm_custody_spawn_acquire "$FM_HOME/state" "$FM_HOME/config" "$PROJECT" "$1" "fm/$1" main "" "" 2>"$TMP_ROOT/acquire.err"
}

machine_helper() {  # <password>: the machine's own sign-in, outside any project
  printf '[credential]\n\thelper =\n\thelper = "!f() { echo username=machine; echo password=%s; }; f"\n' "$1" > "$GIT_CONFIG_GLOBAL"
}

git init -q -b main "$SEED"
git init -q --bare -b main "$SERVED/widgets.git"
printf '%s\n' "$FIRST" > "$TMP_ROOT/password"
start_server
publish one
! git ls-remote "http://$HOST/widgets.git" >/dev/null 2>&1 || fail "fixture: the server answers without a password"

test_token_only_project_gets_a_working_copy() {
  new_home token "http://u:$FIRST@$HOST/widgets.git"
  acquire t1 || fail "a project whose only sign-in is its address gets no copy: $(cat "$TMP_ROOT/acquire.err")"
  [ "$(git -C "$CUSTODY_WT" rev-parse HEAD)" = "$NEWEST" ] || fail "the copy is not at the server's newest commit"
  publish two
  git -C "$CUSTODY_WT" fetch -q origin main || fail "the copy cannot reach its origin"
  [ "$(git -C "$CUSTODY_WT" rev-parse FETCH_HEAD)" = "$NEWEST" ] || fail "the copy fetched something else"
  ! grep -rqF "$FIRST" "$CUSTODY" "$FM_HOME" || fail "the token was written to $(grep -rlF "$FIRST" "$CUSTODY" "$FM_HOME")"
  pass "a project whose only sign-in is its address gets a working copy, and the token stays in the project"
}

test_replacing_the_token_reaches_existing_copies() {
  local copy=$CUSTODY_WT
  printf '%s\n' "$SECOND" > "$TMP_ROOT/password"
  ! git -C "$copy" fetch -q origin main 2>/dev/null || fail "fixture: the old token still works"
  git -C "$PROJECT" remote set-url origin "http://u:$SECOND@$HOST/widgets.git"
  git -C "$copy" fetch -q origin main || fail "a copy made before the token was replaced cannot fetch after it"
  acquire t2 || fail "a new copy is refused after the token was replaced: $(cat "$TMP_ROOT/acquire.err")"
  # Once the address is clean the machine's own sign-in is the project's sign-in.
  git -C "$PROJECT" remote set-url origin "http://$HOST/widgets.git"
  machine_helper "$SECOND"
  git -C "$copy" fetch -q origin main || fail "a copy cannot fetch once the project uses the machine's sign-in"
  printf '%s\n' "$FIRST" > "$TMP_ROOT/password"
  pass "replacing the token, or moving it to the machine's sign-in, reaches copies that already exist"
}

test_project_sign_in_wins_over_the_machine() {
  new_home both "http://u:$FIRST@$HOST/widgets.git"
  machine_helper another-account
  acquire t3 || fail "the machine's other account was used instead of the project's: $(cat "$TMP_ROOT/acquire.err")"
  git -C "$CUSTODY_WT" fetch -q origin main || fail "the copy used the machine's other account"
  pass "a project's own sign-in is used before the machine's"
}

test_sign_in_goes_only_to_the_projects_host() {
  local asked got
  for asked in "other.example" "$HOST"; do
    got=$(printf 'protocol=http\nhost=%s\n\n' "$asked" | git -C "$CUSTODY_WT" credential fill 2>/dev/null)
    case "$asked:$got" in
      "$HOST:"*"password=$FIRST"*) ;;
      "$HOST:"*) fail "the project's own host got no sign-in" ;;
      *"$FIRST"*) fail "the project's sign-in was given to $asked" ;;
    esac
  done
  git -C "$PROJECT" remote set-url origin "http://u:$FIRST@moved.example/widgets.git"
  got=$(printf 'protocol=http\nhost=%s\n\n' "$HOST" | git -C "$CUSTODY_WT" credential fill 2>/dev/null)
  case "$got" in *"$FIRST"*) fail "sign-in for the project's new host was given to its old one" ;; esac
  pass "the sign-in is given only to the host the project uses it for"
}

test_clean_address_changes_nothing() {
  new_home clean "http://$HOST/widgets.git"
  machine_helper "$FIRST"
  acquire t4 || fail "a project with a clean address gets no copy: $(cat "$TMP_ROOT/acquire.err")"
  ! git -C "$CUSTODY_WT" config --local --get-regexp '^(include|credential)\.' || fail "a clean address changed the store's sign-in"
  pass "a project with a clean address keeps the machine's sign-in and its store is unchanged"
}

test_a_swapped_store_writes_nothing_outside_the_custody_root() {
  new_home swapped "http://u:$FIRST@$HOST/widgets.git"
  python3 - "$ROOT/bin" "$CUSTODY" "$PROJECT" "http://$HOST/widgets.git" "$TMP_ROOT/outside" <<'PY' || fail "a path swapped after the store was checked was followed out of the custody root"
import os, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from fm_workspace_custody import WorkspaceCustody
from fm_workspace_custody_fs import WorkspaceRefusedError
from fm_workspace_custody_sign_in import lend
root, project, address, outside = Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4], Path(sys.argv[5])
repos, check = root / "repos", WorkspaceCustody.ensure_bare_cache
outside.mkdir()
(outside / "store").mkdir()
(outside / "store" / "config").write_text("[core]\n\tbare = true\n")
(outside / "config").write_text("[core]\n\tbare = true\n")
def seen(): return {str(p.relative_to(outside)): p.read_text() for p in sorted(outside.rglob("*")) if p.is_file()}
before, followed = seen(), []
for number, (inside, target) in enumerate(((".{}.init.lock", "lock"), ("{}.git", "store"), ("{}.git/config", "config"))):
    name = f"swapped{number}"
    def check_then_swap(self, **kwargs):
        check(self, **kwargs)
        path = repos / inside.format(name)
        path.rename(root / f"aside{number}")
        path.symlink_to(outside / target)
    WorkspaceCustody.ensure_bare_cache = check_then_swap
    try:
        lend(root, name, project, address, "main")
        followed.append(f"{target}: not refused")
    except (WorkspaceRefusedError, OSError):
        pass
    if seen() != before:
        followed.append(f"{target}: wrote outside the custody root")
        before = seen()
for line in followed: print(line, file=sys.stderr)
sys.exit(bool(followed))
PY
  pass "a lock, store or config swapped for a link after the check is refused, and nothing outside the custody root changes"
}

test_token_only_project_gets_a_working_copy
test_replacing_the_token_reaches_existing_copies
test_project_sign_in_wins_over_the_machine
test_sign_in_goes_only_to_the_projects_host
test_clean_address_changes_nothing
test_a_swapped_store_writes_nothing_outside_the_custody_root
