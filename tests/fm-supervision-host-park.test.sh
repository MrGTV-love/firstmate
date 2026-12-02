#!/usr/bin/env bash
# Behavior test for the parked supervision host's arm-identity refresh.
# shellcheck disable=SC2016 # fixture scripts expand in their own shells
set -u

# shellcheck source=tests/fm-supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-supervision-host-helpers.sh"

# A parked host refreshes its arm's recorded identity until the arm's status
# line is out, and then no more. Each refresh runs an awk over the host record
# with the identity it read (-v id=...); the rewrite that can follow also sets
# OFS and is not counted. The fake counts the refreshes of the whole run, to show
# it sees one at all, and those the host made as their parent after the probe
# file names it.
test_parked_host_stops_refreshing_a_settled_arm_identity() {
  local home host_pid real_awk refreshes
  home=$(make_home park-refresh attended)
  real_awk=$(command -v awk)
  cat > "$home/fakebin/awk" <<SH
#!/bin/bash
pid=''
case " \$* " in
  *' -v OFS='*) ;;
  *' -v id='*'.supervision-host '*)
    echo x >> "\$FM_HOME/refreshes-seen"
    if [ -f "\$FM_HOME/probe-host" ]; then
      IFS= read -r pid < "\$FM_HOME/probe-host" || true
      [ "\$PPID" != "\$pid" ] || echo x >> "\$FM_HOME/park-refreshes"
    fi
    ;;
esac
exec "$real_awk" "\$@"
SH
  chmod +x "$home/fakebin/awk"
  start_host "$home"
  wait_until 150 watcher_live "$home" || fail "park-refresh: no watcher started"
  wait_until 150 grep -q '^watcher: ' "$home/host.out" || fail "park-refresh: the host never printed the arm's status line"
  host_pid=$("$real_awk" -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
  [ -n "$host_pid" ] || fail "park-refresh: no recorded host"
  printf '%s\n' "$host_pid" > "$home/probe-host"
  # Six one-second passes of the park: the old loop refreshed on each of them.
  sleep 6
  kill -0 "$host_pid" 2>/dev/null || fail "park-refresh: the host ended during the park"
  [ -s "$home/refreshes-seen" ] \
    || fail "park-refresh: the counter saw no identity refresh at all, so it proves nothing"
  refreshes=$(wc -l < "$home/park-refreshes" 2>/dev/null | tr -d ' ')
  refreshes=${refreshes:-0}
  [ "$refreshes" -le 1 ] \
    || fail "park-refresh: a parked host refreshed its settled arm identity $refreshes times in 6 s; at most 1 is left after the status line"
  stop_home_processes "$home"
  pass "host: a parked host refreshed its settled arm identity $refreshes times in 6 s (at most 1)"
}

run_host_case test_parked_host_stops_refreshing_a_settled_arm_identity
