#!/usr/bin/env bash
# fm-lint-status-verbs.sh - ratchet against new copies of the lifecycle phase
# derivation.
#
# bin/fm-crew-state.sh <id> --phase is the single derivation of a task's
# lifecycle phase, and bin/fm-status-event-lib.sh owns reading status events.
# In every other script under bin/ (*.sh and *.py), a line that parses status
# verbs counts as a site: a call to status_line_verb, status_current_line or
# last_status_line, or an alternation of two lifecycle verbs (done, blocked,
# needs-decision, paused, failed) such as a `done|failed)` case pattern.
# Comment lines do not count. A file with more sites than it had at the
# comparison base fails, so existing readers are grandfathered, only additions
# fail, and migrating a reader to the owner lowers its count. The check is a
# lexical tripwire: a reader that spells a verb test another way is not seen.
# bin/fm-lint.sh runs it beside its other repository policy checks.
#
# The base is --base, else the merge-base of HEAD with origin/main, else with
# main. A base that cannot be resolved fails closed.
#
# Usage:
#   fm-lint-status-verbs.sh [--root <dir>] [--base <ref>]
#
# Exit status: 0 no file grew, 1 a file grew (each named on stderr with its
# new lines), 2 a usage error or an unresolvable base.
set -u

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
BASE=

fm_lint_status_verbs_usage() {
  sed -n '/^# Usage:/,/^# Exit status/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --root) [ "$#" -ge 2 ] || { fm_lint_status_verbs_usage >&2; exit 2; }; ROOT=$2; shift 2 ;;
    --base) [ "$#" -ge 2 ] || { fm_lint_status_verbs_usage >&2; exit 2; }; BASE=$2; shift 2 ;;
    -h|--help) fm_lint_status_verbs_usage; exit 0 ;;
    *) fm_lint_status_verbs_usage >&2; exit 2 ;;
  esac
done

VERBS='(done|blocked|needs-decision|paused|failed)'
PATTERN="(^|[^A-Za-z0-9_])(status_line_verb|status_current_line|last_status_line)([^A-Za-z0-9_]|\$)"
PATTERN="$PATTERN|(^|[^A-Za-z0-9_-])\"?$VERBS\"?[[:space:]]*[|][[:space:]]*\"?$VERBS\"?([^A-Za-z0-9_-]|\$)"
OWNERS='bin/fm-crew-state.sh bin/fm-status-event-lib.sh bin/fm-lint-status-verbs.sh'

if [ -z "$BASE" ]; then
  for ref in origin/main main; do
    BASE=$(git -C "$ROOT" merge-base HEAD "$ref" 2>/dev/null) && break
    BASE=
  done
fi
if [ -z "$BASE" ] || ! BASE_REV=$(git -C "$ROOT" rev-parse --verify -q "$BASE^{commit}"); then
  printf 'fm-lint-status-verbs: cannot resolve the comparison base %s; pass --base <ref>\n' "${BASE:-(none)}" >&2
  exit 2
fi

# One "<path><TAB><line>" record per site, at <rev> or in the working tree.
fm_lint_status_verb_sites() {  # [<rev>]
  local rev=${1:-} out rc=0
  local -a stable=(--no-recurse-submodules --no-column --no-color)
  if [ -n "$rev" ]; then
    out=$(git -C "$ROOT" grep "${stable[@]}" -I -n -E -e "$PATTERN" "$rev" -- 'bin/*.sh' 'bin/*.py') || rc=$?
  else
    out=$(git -C "$ROOT" grep "${stable[@]}" --untracked -I -n -E -e "$PATTERN" -- 'bin/*.sh' 'bin/*.py') || rc=$?
  fi
  [ "$rc" -le 1 ] || return 2
  printf '%s\n' "$out" | awk -v rev="$rev" -v owners="$OWNERS" '
    BEGIN { n = split(owners, list, " "); for (i = 1; i <= n; i++) exempt[list[i]] = 1 }
    $0 == "" { next }
    {
      line = $0
      if (rev != "") {
        if (index(line, rev ":") != 1) next
        line = substr(line, length(rev) + 2)
      }
      p = index(line, ":"); path = substr(line, 1, p - 1); rest = substr(line, p + 1)
      q = index(rest, ":"); content = substr(rest, q + 1)
      if (path in exempt || content ~ /^[[:space:]]*#/) next
      gsub(/\t/, " ", content)
      print path "\t" content
    }'
}

base_sites=$(fm_lint_status_verb_sites "$BASE_REV") || {
  printf 'fm-lint-status-verbs: could not read sites at %s\n' "$BASE_REV" >&2
  exit 2
}
current_sites=$(fm_lint_status_verb_sites) || {
  printf 'fm-lint-status-verbs: could not read sites in the working tree\n' >&2
  exit 2
}

findings=$(
  {
    printf '%s\n' "$base_sites" | sed '/^$/d; s/^/B\t/'
    printf '%s\n' "$current_sites" | sed '/^$/d; s/^/C\t/'
  } | awk -F '\t' '
    $1 == "B" { base[$2]++; seen[$2 SUBSEP $3]++; next }
    $1 == "C" {
      now[$2]++
      if (seen[$2 SUBSEP $3] > 0) seen[$2 SUBSEP $3]--
      else added[$2] = added[$2] "\n    " $3
    }
    END {
      for (path in now) if (now[path] > base[path] + 0)
        printf "%s: status-verb parsing grew from %d to %d lines; derive the phase with bin/fm-crew-state.sh <id> --phase instead%s\n",
          path, base[path] + 0, now[path], added[path]
    }' | sort
)
[ -z "$findings" ] || {
  printf 'fm-lint-status-verbs: %s\n' "$findings" >&2
  exit 1
}
exit 0
