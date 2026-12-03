#!/usr/bin/env bash
# Watcher, supervision host, and healthy-watcher fixtures for tests/fm-agy-primary.test.sh.
# shellcheck disable=SC2016 # single quotes are deliberate: variables expand inside the generated fixtures
# shellcheck shell=bash

# An arm fixture standing in for bin/fm-watch-arm.sh, speaking its real output
# contract: a "watcher: ..." status line, then the watcher's reason line on an
# actionable close, or a FAILED line and a nonzero exit.
write_arm_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  case "$kind" in
    actionable)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
    failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    slow-failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
sleep 1.5
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    died)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'watcher: FAILED - watcher cycle exited 1 without an actionable reason\n'
exit 1
SH
      ;;
    attached-close)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: attached pid=%s (beacon 1s)\n' "$$"
exit 0
SH
      ;;
    slow)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
i=0
while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$i" -lt 600 ]; do
  sleep 0.05
  i=$((i + 1))
done
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# A supervision host fixture standing in for bin/fm-supervision-host.sh: it
# records its primary pin and arguments, then closes the way <kind> says.
write_host_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\t%%s\\n" "${FM_SUPERVISION_HOST_PRIMARY:-}" "$*" >> "$FM_HOME/state/host-ran"\n'
    case "$kind" in
      handback)
        printf 'printf "watcher: started pid=%%s (beacon fresh)\\n" "$$"\n'
        printf 'printf "stale: fixture-win needs a look\\n"\n'
        printf 'printf "supervision-host: the away session could not take this wake: fixture; this wake is yours\\n"\n'
        ;;
      stood-down)
        printf 'printf "supervision-host stood down: this session no longer owns supervision\\n"\n'
        ;;
    esac
    printf 'exit 0\n'
  } > "$dir/bin/fm-supervision-host.sh"
  chmod +x "$dir/bin/fm-supervision-host.sh"
}

make_healthy_watcher() {
  local dir=$1 pid=${2:-$$} identity
  mkdir -p "$dir/state/.watch.lock"
  [ -f "$dir/bin/fm-watch.sh" ] || {
    printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-watch.sh"
    chmod +x "$dir/bin/fm-watch.sh"
  }
  identity=$(fm_test_pid_identity "$pid")
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$dir/bin/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
  : > "$dir/state/.last-watcher-beat"
}

# An arm that verifies a healthy watcher while running: it waits for the spent
# budget to clear, then loses that watcher and closes without a wake.
write_recovering_arm_fixture() {  # <dir> <watcher-pid>
  local dir=$1 watcher=$2
  make_healthy_watcher "$dir" "$watcher"
  cat > "$dir/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
i=0
while [ -d "\$FM_HOME/state/.watch.lock" ] && [ -e "\$FM_HOME/state/.turnend-blocks" ] && [ "\$i" -lt 100 ]; do
  sleep 0.1
  i=\$((i + 1))
done
rm -rf "\$FM_HOME/state/.watch.lock"
printf 'watcher: FAILED - cycle ended without an actionable reason\\n'
exit 1
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}
