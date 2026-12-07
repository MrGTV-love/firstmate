#!/usr/bin/env bash
# Behavior tests for bin/fm-keeper.sh and bin/fm-keeper-install.sh.
#
# The keeper is the one OS-scheduled tick per home. Cases run the job exactly as
# the installer renders it (the launchd ProgramArguments and EnvironmentVariables)
# against temp homes, so the boundary is what the OS scheduler would execute.
# launchctl and systemctl are recorders wired through the installer's
# FM_TEST_SEAM overrides; no real job is loaded.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found (plist and ledger fixtures)"; exit 0; }
TMP_ROOT=$(fm_test_tmproot fm-keeper)
INSTALL="$ROOT/bin/fm-keeper-install.sh"
unset TMUX FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE NM_HOME \
  FM_KEEPER_STEP_SECS FM_SUPERVISION_MODEL FM_KEEPER_INTERVAL_SECS

home_sum() { printf '%s' "$1" | cksum | cut -d' ' -f1; }

# A launchctl recorder: print reports a label loaded only after its bootstrap and until its bootout.
fake_launchctl() {  # <dir>
  cat > "$1/launchctl" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$1/launchctl.calls"
case "\$1" in
  print) [ -e "$1/loaded.\${2##*/}" ] && exit 0; exit 113 ;;
  bootstrap) label=\$(basename "\$3" .plist); : > "$1/loaded.\$label"; exit 0 ;;
  bootout) rm -f "$1/loaded.\${2##*/}"; exit 0 ;;
esac
exit 0
STUB
  chmod +x "$1/launchctl"
}

fake_systemctl() {  # <dir>
  cat > "$1/systemctl" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$1/systemctl.calls"
case "\$*" in
  *is-active*) [ -e "$1/active" ] && exit 0; exit 3 ;;
  *is-enabled*) [ -e "$1/active" ] && { echo enabled; exit 0; }; echo disabled; exit 1 ;;
  *LoadState*) [ -e "$1/active" ] && echo loaded || echo not-found; exit 0 ;;
  *ActiveState*) [ -e "$1/active" ] && echo active || echo inactive; exit 0 ;;
  *NeedDaemonReload*) echo no; exit 0 ;;
  *enable*) : > "$1/active"; exit 0 ;;
  *disable*) rm -f "$1/active"; exit 0 ;;
esac
exit 0
STUB
  chmod +x "$1/systemctl"
}

# installer <dir> <home> [args...]: run the installer with both backends' seams.
installer() {
  local dir=$1 home=$2
  shift 2
  env FM_HOME="$home" FM_TEST_SEAM=1 FM_KEEPER_AGENT_DIR="$dir/agents" FM_KEEPER_LAUNCHCTL="$dir/launchctl" \
    FM_KEEPER_UNIT_DIR="$dir/units" FM_KEEPER_SYSTEMCTL="$dir/systemctl" "$INSTALL" "$@"
}

# The rendered launchd job, run the way launchd runs it: its program, its
# working directory, and its baked environment over this suite's own.
run_launchd_job() {  # <plist> [NAME=value...]
  python3 - "$@" <<'PY'
import os, plistlib, subprocess, sys
with open(sys.argv[1], "rb") as stream:
    job = plistlib.load(stream)
env = dict(os.environ)
env.update(job["EnvironmentVariables"])
if os.environ.get("FM_TEST_KEEP_RENDERED_DETACH") != "1":
    env["FM_KEEPER_DETACH_REFRESH"] = "0"
for item in sys.argv[2:]:
    name, value = item.split("=", 1)
    env[name] = value
sys.exit(subprocess.run(job["ProgramArguments"], cwd=job["WorkingDirectory"], env=env).returncode)
PY
}

run_systemd_job() {  # <rendered-units> [NAME=value...]
  python3 - "$@" <<'PY'
import os, shlex, subprocess, sys
service, in_service = {}, False
for line in open(sys.argv[1]).read().splitlines():
    if line.startswith("# "):
        in_service = line.endswith(".service")
    elif in_service and "=" in line and not line.startswith("["):
        key, value = line.split("=", 1)
        service.setdefault(key, []).append(value)
env = dict(os.environ)
for value in service.get("Environment", []):
    name, _, setting = shlex.split(value.replace("%%", "%"))[0].partition("=")
    env[name] = setting
if os.environ.get("FM_TEST_KEEP_RENDERED_DETACH") != "1":
    env["FM_KEEPER_DETACH_REFRESH"] = "0"
for item in sys.argv[2:]:
    name, value = item.split("=", 1)
    env[name] = value
argv = [w.replace("%%", "%") for w in shlex.split(service["ExecStart"][0])]
cwd = service["WorkingDirectory"][0].replace("%%", "%").strip('"')
sys.exit(subprocess.run(argv, cwd=cwd, env=env).returncode)
PY
}

# A code root whose named bin/ entries are replaced by recorders; the rest is real.
make_code() {  # <dir>
  mkdir -p "$1/code/docs"
  cp -R "$ROOT/bin" "$1/code/bin"
  cp -R "$ROOT/docs/examples" "$1/code/docs/examples"
}

recorder() {  # <path> <log> [exit-status]
  cat > "$1" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$2"
if [ -n "\${FM_KEEPER_TEST_HOLD:-}" ]; then
  : > "\$FM_KEEPER_TEST_HOLD.started"
  for _ in \$(seq 1 600); do [ -e "\$FM_KEEPER_TEST_HOLD" ] && break; sleep 0.1; done
fi
exit ${3:-0}
STUB
  chmod +x "$1"
}

test_installer_renders_both_backends() {
  local dir home out
  dir="$TMP_ROOT/render"
  home="$dir/home 100% & <main>"
  mkdir -p "$home/state"
  out=$(installer "$dir" "$home" install --print --backend launchd)
  expect_code 0 "$?" "launchd render exit"
  out=$(TMUX_TMPDIR=/tmp/fm-keeper-sock installer "$dir" "$home" install --print --backend launchd --interval 90)
  expect_code 0 "$?" "launchd render with an interval"
  printf '%s\n' "$out" > "$dir/keeper.plist"
  python3 - "$dir/keeper.plist" "$home" "$ROOT" "com.firstmate.keeper.$(home_sum "$home")" "$PATH" <<'PY' \
    || fail "the rendered launchd job violates its contract"
import plistlib, sys
path, home, root, label, search = sys.argv[1:]
with open(path, "rb") as stream:
    job = plistlib.load(stream)
assert job["Label"] == label, job["Label"]
assert job["ProgramArguments"] == ["/bin/bash", root + "/bin/fm-keeper.sh"], job["ProgramArguments"]
assert job["StartInterval"] == 90 and job["RunAtLoad"] is True, job
assert job["WorkingDirectory"] == home, job["WorkingDirectory"]
assert job.get("AbandonProcessGroup") is True, "launchd would reap what the tick leaves in its process group"
assert job.get("ProcessType") == "Interactive", "launchd throttles the tick and what it relaunches unless the job is Interactive: %r" % job.get("ProcessType")
env = job["EnvironmentVariables"]
assert env == {"FM_HOME": home, "PATH": search, "FM_KEEPER_INTERVAL_SECS": "90",
               "TMUX_TMPDIR": "/tmp/fm-keeper-sock", "FM_KEEPER_DETACH_REFRESH": "1"}, env
PY
  out=$(env -u TMUX_TMPDIR FM_HOME="$home" "$INSTALL" install --print --backend launchd)
  printf '%s\n' "$out" > "$dir/plain.plist"
  python3 - "$dir/plain.plist" <<'PY' || fail "an unset TMUX_TMPDIR must not be baked into the job"
import plistlib, sys
with open(sys.argv[1], "rb") as stream:
    env = plistlib.load(stream)["EnvironmentVariables"]
assert "TMUX_TMPDIR" not in env and env["FM_KEEPER_INTERVAL_SECS"] == "120", env
PY
  out=$(TMUX_TMPDIR=/tmp/fm-keeper-sock installer "$dir" "$home" install --print --backend systemd)
  expect_code 0 "$?" "systemd render exit"
  printf '%s\n' "$out" > "$dir/units.txt"
  python3 - "$dir/units.txt" "$home" "$ROOT" "firstmate-keeper-$(home_sum "$home")" "$dir/units" <<'PY' \
    || fail "the rendered systemd units violate their contract"
import shlex, sys
path, home, root, name, unit_dir = sys.argv[1:]
units, current = {}, None
for line in open(path).read().splitlines():
    if line.startswith("# " + unit_dir + "/"):
        current = line[2:]
        units[current] = []
    elif current:
        units[current].append(line)
service, timer = unit_dir + "/" + name + ".service", unit_dir + "/" + name + ".timer"
assert sorted(units) == sorted([service, timer]), sorted(units)
def entries(lines):
    found = {}
    for line in lines:
        if "=" in line and not line.startswith(("#", "[")):
            key, value = line.split("=", 1)
            found.setdefault(key, []).append(value)
    return found
svc, tim = entries(units[service]), entries(units[timer])
assert svc["Type"] == ["oneshot"], svc
assert svc.get("KillMode") == ["process"], "systemd would kill every process the tick started"
assert svc.get("WorkingDirectory") == [home.replace("%", "%%")], svc.get("WorkingDirectory")
def unescape(word):
    return word.replace("%%", "%")
assert [unescape(w) for w in shlex.split(svc["ExecStart"][0])] == ["/bin/bash", root + "/bin/fm-keeper.sh"], svc["ExecStart"]
env = dict(unescape(shlex.split(value)[0]).split("=", 1) for value in svc["Environment"])
assert env["FM_HOME"] == home and env["FM_KEEPER_INTERVAL_SECS"] == "120" and env["TMUX_TMPDIR"] == "/tmp/fm-keeper-sock", env
assert env["FM_KEEPER_DETACH_REFRESH"] == "1", env
assert tim["OnUnitActiveSec"] == ["120s"] and tim["Unit"] == [name + ".service"], tim
assert tim["WantedBy"] == ["timers.target"], tim
PY
  out=$(installer "$dir" "$home" install --print --interval 5 2>&1)
  expect_code 1 "$?" "a too-short interval must be refused"
  out=$(installer "$dir" "$home" install --print --backend cron 2>&1)
  expect_code 1 "$?" "an unknown backend must be refused"
  pass "the installer renders the keeper as a launchd job and as a systemd user timer"
}

test_job_identity_and_environment() {
  local dir home out plain spelled
  dir="$TMP_ROOT/identity"
  home="$dir/home"
  mkdir -p "$home/state"
  plain=$(installer "$dir" "$home" install --print --backend launchd | sed -n 's/.*<string>\(com\.firstmate\.keeper\.[0-9]*\)<\/string>.*/\1/p')
  spelled=$(installer "$dir" "$home/./" install --print --backend launchd | sed -n 's/.*<string>\(com\.firstmate\.keeper\.[0-9]*\)<\/string>.*/\1/p')
  [ -n "$plain" ] || fail "no launchd label rendered"
  assert_equals "$plain" "$spelled" "one home has one job whatever its spelling"
  ln -s "$home" "$dir/link"
  spelled=$(installer "$dir" "$dir/link/../home" install --print --backend launchd | sed -n 's/.*<string>\(com\.firstmate\.keeper\.[0-9]*\)<\/string>.*/\1/p')
  assert_equals "$plain" "$spelled" "a symlink to the home is the same home"
  mkdir -p "$dir/agents"
  fake_launchctl "$dir"
  installer "$dir" "$home" install --print --backend launchd > "$dir/agents/com.firstmate.keeper.1.plist"
  out=$(installer "$dir" "$home" ensure --check --backend launchd)
  assert_equals missing "$out" "another job of the same home is not current"
  out=$(installer "$dir" "$home" ensure --backend launchd 2>&1)
  expect_code 0 "$?" "ensure retires the duplicate job: $out"
  assert_absent "$dir/agents/com.firstmate.keeper.1.plist" "the duplicate job is removed"
  assert_present "$dir/agents/$plain.plist" "one job remains for the home"
  out=$(NM_HOME=rel/nm FM_KEEPER_STEP_SECS=77 FM_SUPERVISION_MODEL=persistent installer "$dir" "$home" install --print --backend systemd)
  case "$out" in
    *'"FM_KEEPER_STEP_SECS=77"'*'"FM_SUPERVISION_MODEL=persistent"'*'"NM_HOME=rel/nm"'*) pass "the job keeps the watcher's settings" ;;
    *) fail "the job dropped NM_HOME, FM_KEEPER_STEP_SECS, or FM_SUPERVISION_MODEL: $out" ;;
  esac
}

test_job_keeps_tmux_server_and_freshness_but_no_tokens() {
  local dir home out
  dir="$TMP_ROOT/inputs"
  home="$dir/home"
  mkdir -p "$home/state"
  out=$(TMUX=/tmp/fleet,1,0 FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE=10 GH_TOKEN=secret GITHUB_TOKEN=secret installer "$dir" "$home" install --print --backend launchd)
  printf '%s\n' "$out" > "$dir/inputs.plist"
  python3 - "$dir/inputs.plist" <<'PY' || fail "the job lost TMUX or the freshness limit, or baked a token"
import plistlib, sys
env = plistlib.load(open(sys.argv[1], "rb"))["EnvironmentVariables"]
assert env["TMUX"] == "/tmp/fleet,1,0" and env["FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE"] == "10", env
assert "GH_TOKEN" not in env and "GITHUB_TOKEN" not in env, env
PY
  pass "the job keeps TMUX and the freshness limit and never bakes a token"
}

test_launchd_install_status_uninstall() {
  local dir home plist label out
  dir="$TMP_ROOT/launchd"
  home="$dir/home"
  mkdir -p "$home/state"
  fake_launchctl "$dir"
  fake_systemctl "$dir"
  label="com.firstmate.keeper.$(home_sum "$home")"
  plist="$dir/agents/$label.plist"
  out=$(installer "$dir" "$home" install --backend launchd)
  expect_code 0 "$?" "launchd install exit: $out"
  assert_present "$plist" "install writes the job"
  assert_contains "$(cat "$dir/launchctl.calls")" "bootstrap gui/$(id -u) $plist" "install loads the job into the user domain"
  out=$(installer "$dir" "$home" status --backend launchd)
  assert_equals "$label backend=launchd job=present loaded=yes" "$out" "status reports the loaded job"
  out=$(installer "$dir" "$home" uninstall --backend launchd)
  expect_code 0 "$?" "launchd uninstall exit"
  assert_absent "$plist" "uninstall removes the job"
  assert_contains "$(cat "$dir/launchctl.calls")" "bootout gui/$(id -u)/$label" "uninstall unloads the job"
  out=$(installer "$dir" "$home" status --backend launchd)
  assert_equals "$label backend=launchd job=absent loaded=no" "$out" "status after uninstall"
  pass "the launchd backend installs, reports, and removes one job per home"
}

# launchd's bootout returns before the job is gone; a reinstall waits it out, and
# one that never unloads is refused before the installed job is touched.
test_launchd_reinstall_waits_out_bootout_and_refuses_a_stuck_job() {
  local dir home plist label out before
  dir="$TMP_ROOT/launchd-stuck"
  home="$dir/home"
  mkdir -p "$home/state"
  fake_systemctl "$dir"
  label="com.firstmate.keeper.$(home_sum "$home")"
  plist="$dir/agents/$label.plist"
  cat > "$dir/launchctl" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$dir/launchctl.calls"
case "\$2" in */com.firstmate.keeper.*) ;; */com.firstmate.*) exit 113 ;; esac
case "\$1" in
  print)
    if [ -e "$dir/unload-pending" ]; then
      n=\$(cat "$dir/unload-pending"); [ "\$n" -gt 0 ] && { echo \$((n - 1)) > "$dir/unload-pending"; exit 0; }
      rm -f "$dir/unload-pending" "$dir/loaded"
    fi
    [ -e "$dir/loaded" ] && exit 0; exit 113 ;;
  bootstrap) [ -e "$dir/loaded" ] && exit 37; : > "$dir/loaded"; exit 0 ;;
  bootout) [ -e "$dir/bootout-stuck" ] || echo 2 > "$dir/unload-pending"; exit 0 ;;
esac
exit 0
STUB
  chmod +x "$dir/launchctl"
  out=$(installer "$dir" "$home" install --backend launchd --interval 60)
  expect_code 0 "$?" "first install: $out"
  out=$(installer "$dir" "$home" install --backend launchd --interval 90)
  expect_code 0 "$?" "a reinstall waits out an asynchronous bootout: $out"
  assert_contains "$(cat "$plist")" "<integer>90</integer>" "the reinstall wrote the new interval"
  : > "$dir/bootout-stuck"
  before=$(cat "$plist")
  out=$(installer "$dir" "$home" install --backend launchd --interval 120 2>&1)
  expect_code 1 "$?" "a reinstall whose old job never unloads must refuse"
  assert_contains "$out" "still has $label loaded" "the refusal names the stuck job"
  assert_equals "$before" "$(cat "$plist")" "a refused reinstall leaves the installed job untouched"
  if env FM_TEST_SEAM=1 FM_HOME="$home" FM_KEEPER_AGENT_DIR= FM_KEEPER_LAUNCHCTL= \
    "$INSTALL" status --backend launchd >/dev/null 2>&1; then
    fail "FM_TEST_SEAM=1 without the launchd seams must refuse"
  fi
  pass "a reinstall waits out launchd's asynchronous bootout, refuses a job that never unloads, and the test seam fails closed"
}

test_systemd_install_status_uninstall() {
  local dir home name out
  dir="$TMP_ROOT/systemd"
  home="$dir/home"
  mkdir -p "$home/state"
  fake_launchctl "$dir"
  fake_systemctl "$dir"
  name="firstmate-keeper-$(home_sum "$home")"
  out=$(installer "$dir" "$home" install --backend systemd)
  expect_code 0 "$?" "systemd install exit: $out"
  assert_present "$dir/units/$name.service" "install writes the service"
  assert_present "$dir/units/$name.timer" "install writes the timer"
  assert_contains "$(cat "$dir/systemctl.calls")" "--user daemon-reload" "install reloads the user manager"
  assert_contains "$(cat "$dir/systemctl.calls")" "--user enable --now $name.timer" "install starts the timer"
  out=$(installer "$dir" "$home" status --backend systemd)
  assert_equals "$name backend=systemd job=present loaded=yes" "$out" "status reports the active timer"
  out=$(installer "$dir" "$home" uninstall --backend systemd)
  expect_code 0 "$?" "systemd uninstall exit"
  assert_absent "$dir/units/$name.service" "uninstall removes the service"
  assert_absent "$dir/units/$name.timer" "uninstall removes the timer"
  assert_contains "$(cat "$dir/systemctl.calls")" "--user disable --now $name.timer" "uninstall stops the timer"
  pass "the systemd backend installs, reports, and removes one timer per home"
}

test_install_retires_this_homes_legacy_agents() {
  local dir home other sum other_sum out
  dir="$TMP_ROOT/legacy"
  home="$dir/home"
  other="$dir/other"
  mkdir -p "$home/state" "$home/config" "$dir/agents"
  fake_launchctl "$dir"
  fake_systemctl "$dir"
  sum=$(home_sum "$home")
  other_sum=$(home_sum "$other")
  : > "$dir/agents/com.firstmate.watchdog.$sum.plist"
  : > "$dir/agents/com.firstmate.landing-loop.$sum.plist"
  : > "$dir/loaded.com.firstmate.watchdog.$sum"
  : > "$dir/agents/com.firstmate.landing-loop.$other_sum.plist"
  out=$(installer "$dir" "$home" install --backend launchd)
  expect_code 0 "$?" "install over legacy agents: $out"
  assert_absent "$dir/agents/com.firstmate.watchdog.$sum.plist" "the legacy watchdog agent is removed"
  assert_absent "$dir/agents/com.firstmate.landing-loop.$sum.plist" "the legacy landing agent is removed"
  assert_present "$dir/agents/com.firstmate.landing-loop.$other_sum.plist" "another home's agent is untouched"
  assert_contains "$(cat "$dir/launchctl.calls")" "bootout gui/$(id -u)/com.firstmate.watchdog.$sum" "the legacy watchdog is unloaded"
  assert_equals on "$(cat "$home/config/landing-loop")" "a home that ran the landing agent keeps landing in the keeper"
  pass "installing the keeper retires this home's legacy watchdog and landing agents and keeps landing on"
}

# A legacy agent that survives one install must be retired by a later ensure,
# and landing must already be on before its agent is touched.
test_ensure_finishes_an_interrupted_legacy_retirement() {
  local dir home label legacy out
  dir="$TMP_ROOT/legacy-retry"
  home="$dir/home"
  mkdir -p "$home/state" "$dir/agents"
  fake_systemctl "$dir"
  fake_launchctl "$dir"
  mv "$dir/launchctl" "$dir/launchctl.real"
  label="com.firstmate.landing-loop.$(home_sum "$home")"
  legacy="$dir/agents/$label.plist"
  cat > "$dir/launchctl" <<STUB
#!/bin/sh
[ -e "$dir/legacy-stuck" ] && [ "\$1" = bootout ] && case "\$2" in */$label) exit 5 ;; esac
exec "$dir/launchctl.real" "\$@"
STUB
  chmod +x "$dir/launchctl"
  : > "$legacy"
  : > "$dir/loaded.$label"
  : > "$home/config"
  out=$(installer "$dir" "$home" install --backend launchd 2>&1)
  expect_code 1 "$?" "an unwritable landing config must fail the install: $out"
  assert_present "$legacy" "the landing agent stays until its replacement is configured"
  assert_present "$dir/loaded.$label" "the landing agent stays loaded until its replacement is configured"
  rm -f "$home/config"
  out=$(
    # shellcheck disable=SC2059,SC2329 # The installer's bash imports and calls this stand-in.
    printf() { [ "$1" != 'on\n' ] || return 1; builtin printf "$@"; }
    export -f printf
    installer "$dir" "$home" ensure --backend launchd 2>&1
  )
  expect_code 1 "$?" "a landing config write that fails part way must fail ensure: $out"
  assert_absent "$home/config/landing-loop" "a failed write leaves nothing that reads as an operator choice"
  assert_present "$legacy" "the landing agent stays after a failed write"
  : > "$dir/legacy-stuck"
  out=$(installer "$dir" "$home" ensure --backend launchd 2>&1)
  expect_code 1 "$?" "a legacy agent that will not unload must fail ensure: $out"
  out=$(installer "$dir" "$home" ensure --check --backend launchd)
  assert_equals stale "$out" "a remaining legacy agent is not current"
  rm -f "$dir/legacy-stuck"
  out=$(installer "$dir" "$home" ensure --backend launchd 2>&1)
  expect_code 0 "$?" "ensure retries the retirement: $out"
  assert_absent "$legacy" "the retried ensure removes the legacy agent"
  assert_absent "$dir/loaded.$label" "the retried ensure unloads the legacy agent"
  assert_equals on "$(cat "$home/config/landing-loop")" "landing stays on"
  assert_equals current "$(installer "$dir" "$home" ensure --backend launchd)" "the finished migration is current"
  pass "ensure finishes an interrupted legacy retirement without ever dropping landing"
}

test_scheduled_tick_uses_the_installers_directory_overrides() {
  local dir home code backend
  for backend in launchd systemd; do
    dir="$TMP_ROOT/overrides-$backend"
    home="$dir/home"
    mkdir -p "$home" "$dir/state" "$dir/config"
    make_code "$dir"
    code="$dir/code"
    recorder "$code/bin/fm-watchdog-check.sh" "$dir/watchdog.log"
    # shellcheck disable=SC2016 # The generated script expands its own variables.
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$FM_DATA_OVERRIDE" "$FM_PROJECTS_OVERRIDE" > "%s"\n' "$dir/seen" \
      > "$code/bin/fm-open-loops.sh"
    printf 'on\n' > "$dir/config/landing-loop"
    printf 'open(__file__ + ".log", "w").write("ran")\n' > "$code/bin/fm-landing-loop.py"
    (cd "$dir" && FM_HOME="$home" FM_STATE_OVERRIDE=state FM_CONFIG_OVERRIDE="$dir/config" \
      FM_DATA_OVERRIDE="$dir/data" FM_PROJECTS_OVERRIDE="$dir/projects" \
      "$code/bin/fm-keeper-install.sh" install --print --backend "$backend") > "$dir/job" \
      || fail "could not render the $backend job"
    run_scheduled_job "$backend" "$dir/job" /dev/null
    assert_present "$dir/state/.keeper-beat" "the $backend tick uses the overridden state directory"
    assert_present "$code/bin/fm-landing-loop.py.log" "the $backend tick reads the overridden config directory"
    assert_equals "$dir/data
$dir/projects" "$(cat "$dir/seen")" "the $backend tick keeps the data and projects overrides"
  done
  pass "a scheduled tick uses the directory overrides its installer ran with, on launchd and on systemd"
}

test_ensure_converges_and_honors_the_opt_out() {
  local dir home out before
  dir="$TMP_ROOT/ensure"
  home="$dir/home"
  mkdir -p "$home/state" "$home/config"
  fake_launchctl "$dir"
  fake_systemctl "$dir"
  out=$(installer "$dir" "$home" ensure --backend launchd)
  expect_code 0 "$?" "first ensure exit"
  assert_contains "$out" "installed com.firstmate.keeper.$(home_sum "$home")" "ensure installs a missing keeper"
  before=$(grep -c '^bootstrap' "$dir/launchctl.calls")
  out=$(installer "$dir" "$home" ensure --backend launchd)
  expect_code 0 "$?" "second ensure exit"
  assert_equals current "$out" "ensure leaves a loaded, current keeper alone"
  assert_equals "$before" "$(grep -c '^bootstrap' "$dir/launchctl.calls")" "a current keeper is not reloaded"
  rm -f "$dir/loaded.com.firstmate.keeper.$(home_sum "$home")"
  out=$(installer "$dir" "$home" ensure --backend launchd)
  assert_contains "$out" "installed" "ensure reloads a keeper launchd no longer has"
  printf 'off\n' > "$home/config/keeper"
  before=$(wc -l < "$dir/launchctl.calls")
  out=$(installer "$dir" "$home" ensure --backend launchd)
  expect_code 0 "$?" "opted-out ensure exit"
  assert_equals off "$out" "config/keeper off opts the home out"
  assert_equals "$before" "$(wc -l < "$dir/launchctl.calls")" "an opted-out ensure touches nothing"
  pass "ensure installs, leaves a current keeper alone, reloads a lost one, and honors config/keeper off"
}

# The red-on-trunk unit: with no watcher anywhere, each scheduled tick at an
# injected clock past the silence limit publishes the ledger for that clock.
test_each_tick_refreshes_the_ledger_with_no_watcher() {
  local dir home code plist now ledger
  dir="$TMP_ROOT/tick-ledger"
  home="$dir/home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fakebin" "$dir/nm"
  make_code "$dir"
  code="$dir/code"
  printf '#!/usr/bin/env bash\nprintf "state: working · source: pane · building\\n"\n' > "$code/bin/fm-crew-state.sh"
  printf '\nfm_backend_agent_state() { printf alive; }\n' >> "$code/bin/fm-backend.sh"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$1" in list-windows) printf 'fm-worker\n' ;; esac
exit 0
SH
  chmod +x "$dir/fakebin/tmux"
  now=$(date +%s)
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf 'kind=ship\nbackend=tmux\nwindow=sess:fm-worker\nharness=claude\n' > "$home/state/worker.meta"
  printf 'working [at=%s]: building\n' "$((now - 901))" > "$home/state/worker.status"
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" "$code/bin/fm-keeper-install.sh" install --print --backend launchd \
    > "$dir/keeper.plist" || fail "could not render the keeper job"
  plist="$dir/keeper.plist"
  ledger="$home/state/open-loops.json"
  run_launchd_job "$plist" FM_OPEN_LOOPS_NOW="$now" NM_HOME="$dir/nm" FM_WATCHDOG_VERIFY_SECS=1 >/dev/null 2>&1
  python3 - "$ledger" "$now" 901 <<'PY' || fail "the first tick did not publish the ledger for its clock"
import json, sys
report = json.load(open(sys.argv[1]))
assert report["generated_epoch"] == int(sys.argv[2]), report["generated_epoch"]
rows = [r for r in report["rows"] if r["category"] == "silent_report" and r["subject"] == "worker"]
assert rows and rows[0]["overdue"] and rows[0]["age_seconds"] == int(sys.argv[3]), report["rows"]
PY
  run_launchd_job "$plist" FM_OPEN_LOOPS_NOW="$((now + 120))" NM_HOME="$dir/nm" FM_WATCHDOG_VERIFY_SECS=1 >/dev/null 2>&1
  python3 - "$ledger" "$((now + 120))" 1021 <<'PY' || fail "the second tick did not publish the ledger for its clock"
import json, sys
report = json.load(open(sys.argv[1]))
assert report["generated_epoch"] == int(sys.argv[2]), report["generated_epoch"]
rows = [r for r in report["rows"] if r["category"] == "silent_report" and r["subject"] == "worker"]
assert rows and rows[0]["overdue"] and rows[0]["age_seconds"] == int(sys.argv[3]), report["rows"]
PY
  assert_absent "$home/state/.watch.lock" "no watcher ran"
  assert_equals interval=120 "$(cat "$home/state/.keeper-beat")" "each tick stamps its interval for the watcher"
  assert_present "$home/state/.watchdog.log" "each tick runs the supervision check"
  pass "with no watcher, every scheduled tick publishes the ledger for its own clock"
}

test_concurrent_ticks_refresh_once() {
  local dir home code plist pid rc out
  dir="$TMP_ROOT/concurrent"
  home="$dir/home"
  mkdir -p "$home/state"
  make_code "$dir"
  code="$dir/code"
  recorder "$code/bin/fm-open-loops.sh" "$dir/refresh.log"
  recorder "$code/bin/fm-watchdog-check.sh" "$dir/watchdog.log"
  FM_HOME="$home" "$code/bin/fm-keeper-install.sh" install --print --backend launchd > "$dir/keeper.plist" \
    || fail "could not render the keeper job"
  plist="$dir/keeper.plist"
  run_launchd_job "$plist" FM_KEEPER_TEST_HOLD="$dir/release" > "$dir/first.out" 2>&1 &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -e "$dir/release.started" || fail "the first tick never reached its refresh"
  out=$(run_launchd_job "$plist" 2>&1)
  rc=$?
  : > "$dir/release"
  wait "$pid" || fail "the first tick failed: $(cat "$dir/first.out")"
  expect_code 0 "$rc" "an overlapping tick exits cleanly"
  assert_contains "$out" "another tick is running" "an overlapping tick says why it did nothing"
  assert_equals 1 "$(wc -l < "$dir/refresh.log" | tr -d ' ')" "two concurrent ticks refresh the ledger once"
  assert_equals 1 "$(wc -l < "$dir/watchdog.log" | tr -d ' ')" "two concurrent ticks run the supervision check once"
  out=$(run_launchd_job "$plist" 2>&1)
  expect_code 0 "$?" "a later tick exit: $out"
  assert_equals 2 "$(wc -l < "$dir/refresh.log" | tr -d ' ')" "the next tick acquires after release"
  pass "two concurrent ticks produce one refresh, and the next tick runs normally"
}

test_landing_step_runs_only_when_enabled_and_steps_are_independent() {
  local dir home code plist out rc
  dir="$TMP_ROOT/landing"
  home="$dir/home"
  mkdir -p "$home/state" "$home/config"
  make_code "$dir"
  code="$dir/code"
  recorder "$code/bin/fm-open-loops.sh" "$dir/refresh.log" 1
  recorder "$code/bin/fm-watchdog-check.sh" "$dir/watchdog.log"
  printf '#!/usr/bin/env python3\nimport sys\nopen(sys.argv[0] + ".log", "a").write(" ".join(sys.argv[1:]) + "\\n")\n' \
    > "$code/bin/fm-landing-loop.py"
  FM_HOME="$home" "$code/bin/fm-keeper-install.sh" install --print --backend launchd > "$dir/keeper.plist" \
    || fail "could not render the keeper job"
  plist="$dir/keeper.plist"
  out=$(run_launchd_job "$plist" 2>&1)
  rc=$?
  assert_absent "$code/bin/fm-landing-loop.py.log" "the landing step is off by default"
  assert_equals 1 "$(wc -l < "$dir/watchdog.log" | tr -d ' ')" "a failed refresh does not skip the supervision check"
  expect_code 1 "$rc" "a tick with a failed step reports failure: $out"
  printf 'on\n' > "$home/config/landing-loop"
  run_launchd_job "$plist" >/dev/null 2>&1
  assert_equals step "$(cat "$code/bin/fm-landing-loop.py.log")" "config/landing-loop on runs one landing step per tick"
  pass "the landing step runs only when config/landing-loop is on, and one failing step does not skip the rest"
}

# The scheduler's end-of-job reaping, as each backend documents it: launchd
# kills what is left in the job's process group unless the job sets
# AbandonProcessGroup; systemd kills every process the unit started, whatever
# its group or session, unless KillMode=process. The fixture's resume command
# records the pid it starts, which stands in for the unit's control group.
run_scheduled_job() {  # <launchd|systemd> <rendered-job> <started-pids>
  python3 - "$@" <<'PY'
import os, plistlib, shlex, signal, subprocess, sys
backend, rendered, started = sys.argv[1:]
env = dict(os.environ)
if backend == "launchd":
    with open(rendered, "rb") as stream:
        job = plistlib.load(stream)
    env.update(job["EnvironmentVariables"])
    argv, cwd = job["ProgramArguments"], job["WorkingDirectory"]
    keep = job.get("AbandonProcessGroup") is True
else:
    service, in_service = {}, False
    for line in open(rendered).read().splitlines():
        if line.startswith("# "):
            in_service = line.endswith(".service")
        elif in_service and "=" in line and not line.startswith("["):
            key, value = line.split("=", 1)
            service.setdefault(key, []).append(value)
    for value in service.get("Environment", []):
        name, _, setting = shlex.split(value.replace("%%", "%"))[0].partition("=")
        env[name] = setting
    argv, cwd = [w.replace("%%", "%") for w in shlex.split(service["ExecStart"][0])], "/"
    keep = service.get("KillMode", ["control-group"])[-1] in ("process", "none")
env["FM_KEEPER_DETACH_REFRESH"] = "0"
tick = subprocess.Popen(argv, cwd=cwd, env=env, start_new_session=True,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
tick.wait()
if not keep:
    if backend == "launchd":
        victims = [(os.killpg, tick.pid)]
    else:
        victims = [(os.kill, int(pid)) for pid in open(started).read().split()]
    for kill, pid in victims:
        try:
            kill(pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
PY
}

# The gate's failure: the tick relaunched the session, the scheduler killed it
# as the tick exited, and the next tick found the session missing again.
test_a_session_the_resume_command_starts_outlives_the_tick() {
  local dir home code backend pid
  for backend in launchd systemd; do
    dir="$TMP_ROOT/resume-$backend"
    home="$dir/home"
    mkdir -p "$home/state" "$home/config"
    make_code "$dir"
    code="$dir/code"
    recorder "$code/bin/fm-open-loops.sh" "$dir/refresh.log"
    fm_write_meta "$home/state/task.meta" "window=firstmate:fm-task" "kind=ship"
    printf 'sleep 300 </dev/null >/dev/null 2>&1 & echo $! >> %s\n' "$dir/started.pids" > "$home/config/watchdog-resume"
    FM_HOME="$home" "$code/bin/fm-keeper-install.sh" install --print --backend "$backend" > "$dir/job" \
      || fail "could not render the $backend job"
    FM_WATCHDOG_VERIFY_SECS=1 run_scheduled_job "$backend" "$dir/job" "$dir/started.pids"
    pid=$(cat "$dir/started.pids" 2>/dev/null)
    [ -n "$pid" ] || fail "the $backend tick never ran config/watchdog-resume: $(cat "$home/state/.watchdog.log" 2>/dev/null)"
    if kill -0 "$pid" 2>/dev/null; then
      out=$(FM_HOME="$home" FM_WATCHDOG_VERIFY_SECS=1 "$code/bin/fm-keeper.sh" 2>&1)
      assert_not_contains "$out" "another tick is running" "the $backend session config/watchdog-resume started must not hold the tick lock"
      kill "$pid" 2>/dev/null
    else
      fail "the $backend scheduler killed the session config/watchdog-resume started when the tick exited"
    fi
  done
  pass "a session config/watchdog-resume starts outlives the keeper tick on launchd and on systemd"
}

test_scheduled_tick_leaves_the_refresh_running_and_the_next_tick_supervises() {
  local dir home code job out backend
  for backend in launchd systemd; do
    dir="$TMP_ROOT/detached-$backend"
    home="$dir/home"
    mkdir -p "$home/state"
    make_code "$dir"
    code="$dir/code"
    recorder "$code/bin/fm-open-loops.sh" "$dir/refresh.log"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$dir/watchdog.log" > "$code/bin/fm-watchdog-check.sh"
    chmod +x "$code/bin/fm-watchdog-check.sh"
    FM_HOME="$home" "$code/bin/fm-keeper-install.sh" install --print --backend "$backend" > "$dir/job" \
      || fail "could not render the $backend job"
    job="run_${backend}_job"
    export FM_TEST_KEEP_RENDERED_DETACH=1
    "$job" "$dir/job" FM_KEEPER_TEST_HOLD="$dir/release" > "$dir/first.out" 2>&1
    expect_code 0 "$?" "a scheduled $backend tick exits while its refresh runs"
    fm_test_wait_until --progress-file "$home/state/.keeper.log" -- test -e "$dir/release.started" \
      || fail "the detached $backend refresh never started: $(cat "$dir/first.out" "$home/state/.keeper.log" 2>&1)"
    "$job" "$dir/job" > "$dir/second.out" 2>&1
    expect_code 0 "$?" "the next $backend tick runs while the refresh is in flight"
    unset FM_TEST_KEEP_RENDERED_DETACH
    assert_equals 2 "$(wc -l < "$dir/watchdog.log" | tr -d ' ')" "$backend supervision runs on every tick while a refresh is in flight"
    assert_contains "$(cat "$home/state/.keeper.log")" "open-loops: skipped" "the second $backend tick declined the held refresh lock"
    assert_equals 1 "$(wc -l < "$dir/refresh.log" | tr -d ' ')" "an in-flight $backend refresh is not overlapped"
    fake_launchctl "$dir"
    fake_systemctl "$dir"
    out=$(installer "$dir" "$home" uninstall --backend "$backend" 2>&1)
    expect_code 0 "$?" "uninstall asks the in-flight $backend refresh to finish and waits for it: $out"
    python3 "$ROOT/bin/fm-keeper-lock.py" wait "$home/state/.keeper-refresh.flock" 5 \
      || fail "the $backend refresh still holds its lock after uninstall"
    : > "$dir/release"
  done
  pass "a scheduled tick leaves the refresh running, and the next tick supervises without overlapping it, on launchd and on systemd"
}

test_missing_home_is_idle() {
  local dir out
  dir="$TMP_ROOT/missing-home"
  mkdir -p "$dir"
  out=$(env FM_HOME="$dir/gone" "$ROOT/bin/fm-keeper.sh" 2>&1)
  expect_code 0 "$?" "a missing home exits cleanly"
  assert_contains "$out" "idle" "a missing home is idle"
  assert_absent "$dir/gone" "a tick never creates a missing home"
  pass "a tick for a missing home is idle and creates nothing"
}

fm_test_run_cases \
  test_installer_renders_both_backends \
  test_job_identity_and_environment \
  test_job_keeps_tmux_server_and_freshness_but_no_tokens \
  test_launchd_install_status_uninstall \
  test_launchd_reinstall_waits_out_bootout_and_refuses_a_stuck_job \
  test_systemd_install_status_uninstall \
  test_install_retires_this_homes_legacy_agents \
  test_ensure_finishes_an_interrupted_legacy_retirement \
  test_scheduled_tick_uses_the_installers_directory_overrides \
  test_ensure_converges_and_honors_the_opt_out \
  test_each_tick_refreshes_the_ledger_with_no_watcher \
  test_concurrent_ticks_refresh_once \
  test_landing_step_runs_only_when_enabled_and_steps_are_independent \
  test_a_session_the_resume_command_starts_outlives_the_tick \
  test_scheduled_tick_leaves_the_refresh_running_and_the_next_tick_supervises \
  test_missing_home_is_idle \
  -- "$@"
