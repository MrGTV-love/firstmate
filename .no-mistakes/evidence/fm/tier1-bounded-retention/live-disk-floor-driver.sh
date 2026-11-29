#!/usr/bin/env bash
# Live driver: runs the real bin/fm-disk-floor-lib.sh CLI with the REAL df.
# Volumes with 20-49 GiB and <20 GiB free are built as disposable sparse disk
# images mounted at private mount points inside a temp dir, then detached.
set -u
REPO=$1
LIB="$REPO/bin/fm-disk-floor-lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-diskwarn-live.XXXXXX"); T=$(cd -P "$T" && pwd -P)
cleanup() { [ -f "$T/mounts" ] && while IFS= read -r m; do hdiutil detach -force "$m" >/dev/null 2>&1; done < "$T/mounts"; rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/home/state" "$T/home/config"
export FM_HOME="$T/home"
unset FM_CONFIG_OVERRIDE FM_GUARD_EVENT_LOG
EV="$FM_HOME/state/guard-events.jsonl"
sect() { printf '\n===== %s =====\n' "$1"; }
admit() { # <path> [<task>]
  : > "$EV"
  printf '$ fm-disk-floor-lib.sh admit spawn %s %s %s\n' "${1/#$T/<T>}" "<T>/home/config" "${2:-}"
  "$LIB" admit spawn "$1" "$FM_HOME/config" ${2:+"$2"} 2> "$T/err"; rc=$?
  sed "s#$T#<T>#g" "$T/err" | sed 's/^/  stderr: /'
  echo "  exit=$rc"
  if [ -s "$EV" ]; then
    python3 -c 'import json,sys
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print("  guard events: %d -> %s" % (len(rows), [(r.get("guard"), r.get("decision") or r.get("verdict") or r.get("outcome")) for r in rows]))' "$EV"
  else echo "  guard events: 0"; fi
}
mkvol() { # <name> <size>
  local img="$T/$1.sparseimage" mp="$T/mnt-$1"
  mkdir -p "$mp"
  hdiutil create -quiet -size "$2" -type SPARSE -fs APFS -volname "$1" "$T/$1" >/dev/null || return 1
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$mp" "$img" >/dev/null || return 1
  printf '%s\n' "$mp" >> "$T/mounts"
  printf '%s\n' "$mp"
}

sect "D1 real boot volume, no config: default warn floor is 50, plenty of space -> silent admit"
df -Pk "$T" | tail -1 | awk '{printf "  real df free: %d GiB\n", $4/1048576}'
"$LIB" warn-floor "$FM_HOME/config" | sed 's/^/  warn-floor default: /'
"$LIB" floor "$FM_HOME/config" | sed 's/^/  hard floor default: /'
admit "$T" task-d1

sect "D2 config/disk-warn-floor raised above real free space -> admit with one warning + one warn event"
echo 999999 > "$FM_HOME/config/disk-warn-floor"
admit "$T" task-d2
rm -f "$FM_HOME/config/disk-warn-floor"

sect "D3 malformed config/disk-warn-floor -> exit 2, start refused"
for v in "050" "abc" "0" "1234567" $'60\n70'; do
  printf '%s\n' "$v" > "$FM_HOME/config/disk-warn-floor"
  printf -- '-- disk-warn-floor content: %q\n' "$v"
  admit "$T"
  "$LIB" warn-floor "$FM_HOME/config" >/dev/null 2>&1; echo "  warn-floor subcommand exit=$?"
done
rm -f "$FM_HOME/config/disk-warn-floor"; mkdir "$FM_HOME/config/disk-warn-floor"
echo "-- disk-warn-floor is a directory"; admit "$T"; rmdir "$FM_HOME/config/disk-warn-floor"

sect "D4 hard floor still wins: config/disk-free-floor above real free -> deferred 75"
echo 999999 > "$FM_HOME/config/disk-free-floor"
admit "$T" task-d4
rm -f "$FM_HOME/config/disk-free-floor"

sect "D5 real 40 GiB volume (sparse image), default config -> 20 <= free < 50 -> warn but admit"
if mp=$(mkvol warn40 40g); then
  df -Pk "$mp" | tail -1 | awk '{printf "  real df free on the image: %d GiB\n", $4/1048576}'
  admit "$mp/new-worktree" task-d5
else echo "  could not create/attach sparse image"; fi

sect "D6 real 10 GiB volume (sparse image), default config -> below 20 hard floor -> deferred 75"
if mp=$(mkvol hard10 10g); then
  df -Pk "$mp" | tail -1 | awk '{printf "  real df free on the image: %d GiB\n", $4/1048576}'
  admit "$mp" task-d6
else echo "  could not create/attach sparse image"; fi

sect "D7 real 60 GiB volume (sparse image), default config -> above 50 -> silent admit"
if mp=$(mkvol ok60 60g); then
  df -Pk "$mp" | tail -1 | awk '{printf "  real df free on the image: %d GiB\n", $4/1048576}'
  admit "$mp" task-d7
else echo "  could not create/attach sparse image"; fi

sect "teardown"
cleanup; trap - EXIT
echo "  mounted images left: $(mount | grep -c fm-diskwarn-live)"
