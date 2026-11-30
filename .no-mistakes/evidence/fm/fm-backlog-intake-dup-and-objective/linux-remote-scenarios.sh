#!/usr/bin/env bash
# Run as user ubuntu inside the disposable sshd lab container, after the root setup
# (sshd, key login for alias far-box, entrypoint on the SSH PATH, worker started
# with fm-remote-doctor.sh --fix). Usage: linux-remote-scenarios.sh <code-root>
set -u
SRC=$1
echo "bash: $BASH_VERSION   tasks-axi: $(tasks-axi --version)   code root: $SRC ($(git -C "$SRC" log -1 --format=%s | cut -c1-40))"
echo "transport: real OpenSSH to alias far-box -> localhost sshd -> fm-remote-entrypoint.sh -> remote job worker"
L=$(mktemp -d /tmp/lab-XXXX); H=$L/home; F=$L/far
for d in "$H" "$F"; do mkdir -p "$d/data" "$d/state" "$d/config"; printf '## In flight\n\n## Queued\n\n## Done\n' > "$d/data/backlog.md"; done
tasks-axi add far-open "Far open item zz" --file "$F/data/backlog.md" >/dev/null
tasks-axi add far-gone "Far gone item yy" --file "$F/data/backlog.md" >/dev/null
tasks-axi done far-gone --file "$F/data/backlog.md" >/dev/null
{
  printf -- '- sm-far - real ssh home (host: far-box; root: %s; home: %s; scope: s; projects: p; added 2026-11-01)\n' "$SRC" "$F"
  printf -- '- sm-loop - real ssh alias of THIS home (host: far-box; root: %s; home: %s; scope: s; projects: p; added 2026-11-01)\n' "$SRC" "$H"
  printf -- '- sm-dead - unreachable host (host: dead-box; root: %s; home: %s; scope: s; projects: p; added 2026-11-01)\n' "$SRC" "$F"
} > "$H/data/secondmates.md"
cd "$L"
run() { echo; echo "\$ fm-tasks-axi.sh $*"; FM_HOME="$H" "$SRC/bin/fm-tasks-axi.sh" "$@" 2>&1 | grep -v '^  \(blocked\|held\|hold_\|repo\|priority\|created\|deps\|links\|kind\|closed\|id\|state\|title\|body\)\|^help\|Run `tasks-axi\|^task:'; echo "[exit ${PIPESTATUS[0]}]"; }
st() { grep -E "^- \[.\] $1 " "$H/data/backlog.md" | cut -c1-5; }
for i in a b c; do FM_HOME="$H" "$SRC/bin/fm-tasks-axi.sh" add "rm-$i" "${i}aaa ${i}bbb ${i}ccc" --objective O7 --kind ship >/dev/null 2>&1; done
echo "filed: $(grep -c '^- \[ \] rm-' "$H/data/backlog.md") items"
cp "$F/data/backlog.md" "$L/far-before.md"
run done rm-a --moved-to sm-far far-absent
run done rm-a --moved-to sm-far far-gone
run done rm-a --moved-to sm-loop rm-b
run done rm-a --moved-to sm-dead far-open
echo "--- rm-a after refusals: $(st rm-a)"
run done rm-a --moved-to sm-far far-open
echo "--- rm-a: $(st rm-a)"; grep -A2 -E '^- \[.\] rm-a ' "$H/data/backlog.md"
echo "--- far backlog unchanged: $(cmp -s "$L/far-before.md" "$F/data/backlog.md" && echo yes || echo NO)"
echo "--- guard events for the accepted close:"; grep -h 'rm-a' "$H"/state/*guard* 2>/dev/null | grep -o '"guard":"[^"]*","decision":"[^"]*"' | tail -4
rm -rf "$L"
