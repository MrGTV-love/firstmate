#!/usr/bin/env bash
# Behavior tests for the tracked DoD skills: both discover through the
# workspace skill catalog and the Claude catalog, and the authoring skill's
# worked example remains a consumable contract whose pending exit is refused.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1

command -v node >/dev/null 2>&1 || { printf 'skip: node not found\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-dod-skills)


test_both_skills_discover_from_the_workspace_catalog() {
  local home fmhome out
  home="$TMP_ROOT/home"
  fmhome="$TMP_ROOT/fmhome"
  out="$TMP_ROOT/index.json"
  mkdir -p "$home" "$fmhome"
  node "$ROOT/bin/fm-skill-index.mjs" build \
    --workspace "$ROOT" --fm-root "$ROOT" --fm-home "$fmhome" --home "$home" \
    --no-cache --json >"$out" 2>"$TMP_ROOT/index.err" \
    || fail "the workspace skill index failed: $(cat "$TMP_ROOT/index.err")"
  python3 - "$out" <<'PY' || fail "the workspace skill index did not expose both DoD skills with their load triggers"
import json
import sys
from pathlib import Path

index = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
skills = {entry.get("name"): entry for entry in index.get("skills", [])}
for name in ("define-done-and-grading", "assess-done-and-grade"):
    entry = skills.get(name)
    assert entry, f"{name} is absent from the workspace skill catalog"
    assert str(entry.get("description") or "").strip(), f"{name} exposes no load trigger in the catalog"
    path = Path(entry["realpath"])
    assert not entry["disable_model_invocation"] and path.is_file()
    assert path.name == "SKILL.md" and path.parent.name == name, f"{name} resolves to an unexpected path: {path}"
PY
}

test_both_skills_resolve_from_the_claude_catalog() {
  local name
  for name in define-done-and-grading assess-done-and-grade; do
    [ -r "$ROOT/.claude/skills/$name/SKILL.md" ] \
      || fail "the Claude catalog does not resolve .claude/skills/$name/SKILL.md"
  done
}

test_worked_example_exports_and_pending_is_refused() {
  local contract bad
  contract="$TMP_ROOT/example.md"
  bad="$TMP_ROOT/pending.md"
  cp "$ROOT/skills/define-done-and-grading/CLI-EXAMPLE.md" "$contract"
  mkdir -p "$TMP_ROOT/fixtures"
  printf '{}\n' > "$TMP_ROOT/fixtures/tickets.json"
  python3 "$ROOT/skills/define-done-and-grading/scripts/check_contract.py" \
    "$contract" --repo-root "$TMP_ROOT" --stage export >"$TMP_ROOT/check.err" 2>&1 \
    || fail "the authoring skill's worked example did not export: $(cat "$TMP_ROOT/check.err")"
  awk '/^- Exit and basis:/ { print "- Exit and basis: pending"; next } { print }' "$contract" >"$bad"
  if python3 "$ROOT/skills/define-done-and-grading/scripts/check_contract.py" \
    "$bad" --repo-root "$TMP_ROOT" --stage export >/dev/null 2>&1; then
    fail "a pending exit exported as an adopted contract"
  fi
}


test_both_skills_discover_from_the_workspace_catalog
test_both_skills_resolve_from_the_claude_catalog
test_worked_example_exports_and_pending_is_refused

echo "all fm-dod-skills tests passed"
