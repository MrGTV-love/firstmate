#!/usr/bin/env bash
# Render the full ship or scout worker contract from a compact task brief.
#
# bin/fm-brief.sh scaffolds only task-specific sections into data/<id>/brief.md
# (< 4 KB: dispatch project header, # Task, # Herdr gate or enabled marker,
# compact # Setup lines, ## Definition Of Done (task), ## How You're Graded, and
# optional # Home brief additions). Fixed worker rules, inbox/waiting protocols,
# project-memory bounds, and mode-specific # Definition of done blocks are
# rendered from this single owner into data/<id>/launch-brief.md by
# bin/fm-spawn.sh (and on stdout by `bin/fm-brief.sh --render-launch <brief>`).
# A brief whose unfenced `# Setup` lacks the `Brief format: compact-v1` line is a
# legacy pre-split brief and passes through unchanged.

_fm_brief_contract_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

FM_BRIEF_COMPACT_FORMAT_LINE='Brief format: compact-v1'
FM_BRIEF_PROMOTION_CONTRACT_HEADING='# Current delivery mode contract'
FM_BRIEF_SCOUT_LINE='This is a SCOUT task: the deliverable is a written report, not a PR.'

# Print one part of a compact brief, reading headings and Setup lines the way
# bin/fm-brief-heading-lib.sh does: CRLF as LF, and never inside a ``` or ~~~
# fenced block. Parts: task (unfenced `# Task` up to unfenced `# Setup`, minus
# the unenabled Herdr gate section), setup (Setup lines up to its first
# unfenced heading, minus the format marker), setup-unfenced (the same lines
# without fenced blocks, for metadata), tail (everything after them),
# promotion (the unfenced lines after the last generated promotion heading, for a promoted scout's
# appended ship contract), hidden-setup (output only when a fence still open at
# end of file holds a compact `# Setup`).
_fm_brief_contract_part() {  # <brief-path> <task|setup|setup-unfenced|setup-headings|setup-marker|tail|promotion|hidden-setup>
  awk -v part="$2" -v marker_line="$FM_BRIEF_COMPACT_FORMAT_LINE" -v promo_heading="$FM_BRIEF_PROMOTION_CONTRACT_HEADING" '
    BEGIN { sec = "pre"; promo = "" }
    {
      sub(/\r$/, "")
      line = $0
      scan = line
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      is_fence = marker_len >= 3
      was_fenced = fenced
      if (is_fence) {
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
          hidden_setup = hidden_marker = 0
        } else if (marker == fence_marker && marker_len >= fence_len && substr(scan, marker_len + 1) ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }
      plain = !is_fence && !was_fenced
      if (fenced && was_fenced && scan ~ /^#+([[:space:]]|$)/) hidden_setup = (line == "# Setup")
      if (fenced && was_fenced && hidden_setup && line == marker_line) hidden_marker = 1
      if (plain && scan ~ /^#+([[:space:]]|$)/) in_setup = (line == "# Setup")
      if (plain && line == "# Setup" && part == "setup-headings") print line
      if (plain && in_setup && line == marker_line && part == "setup-marker") print line
      if (plain && sec == "tail" && line == promo_heading) promo = ""
      else if (plain && sec == "tail" && part == "promotion" && promo_seen) promo = promo line "\n"
      if (plain && sec == "tail" && line == promo_heading) promo_seen = 1
      if (plain && sec != "setup" && sec != "tail" && scan ~ /^#([[:space:]]|$)/) {
        if (line == "# Setup") { sec = "setup"; next }
        if (line == "# Task" && sec == "pre") sec = "task"
        else if (sec != "pre") sec = (line == "# Herdr lifecycle declaration - NOT ENABLED") ? "gate" : "task"
      } else if (plain && sec == "setup" && scan ~ /^#+([[:space:]]|$)/) {
        sec = "tail"
      }
      if (sec == "setup") {
        if (plain && line == marker_line && part != "setup-unfenced") next
        if (part == "setup" || (part == "setup-unfenced" && plain)) print line
      } else if (sec == part) {
        print line
      }
    }
    END {
      if (part == "promotion") printf "%s", promo
      if (part == "hidden-setup" && fenced && hidden_marker) print "hidden"
    }
  ' < "$1"
}

fm_brief_is_compact_scaffold() {  # <brief-path>
  [ -f "$1" ] || return 1
  [ -n "$(_fm_brief_contract_part "$1" setup-marker 2>/dev/null)" ]
}

# Refuse a brief that would pass through as legacy only because an unclosed
# fence hides its compact Setup.
_fm_brief_hidden_setup_check() {  # <brief-path>
  [ -f "$1" ] || return 0
  fm_brief_is_compact_scaffold "$1" && return 0
  [ -n "$(_fm_brief_contract_part "$1" hidden-setup)" ] || return 0
  echo "error: unclosed Markdown fence hides compact # Setup in $1; close the fence before launch" >&2
  return 1
}

# The lines that carry a brief's delivery metadata, the one scope the render and
# bin/fm-spawn.sh admission both read: a compact brief's unfenced Setup lines; for
# a compact scout promoted in place (bin/fm-promote.sh keeps the scout Setup and
# appends the ship contract) the unfenced lines after Setup; a legacy brief whole.
fm_brief_delivery_meta() {  # <brief-path>
  local meta
  if ! fm_brief_is_compact_scaffold "$1"; then
    awk '{ sub(/\r$/, ""); print }' < "$1"
    return
  fi
  meta=$(_fm_brief_contract_part "$1" setup-unfenced)
  if printf '%s\n' "$meta" | grep -qxF -- "$FM_BRIEF_SCOUT_LINE"; then
    _fm_brief_contract_part "$1" promotion
  else
    printf '%s\n' "$meta"
  fi
}

fm_brief_contract_token() {  # <metadata-lines> <mode|forge|shape|upstream-consent|reconciled-source>
  if [ "$2" = mode ]; then
    printf '%s\n' "$1" | sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p'
  else
    printf '%s\n' "$1" | sed -n "s/^Delivery contract: mode=[^ ]*.*[[:space:]]$2=\\([^ ]*\\).*\$/\\1/p"
  fi | head -n 1
}

fm_brief_meta_value() {  # <metadata-lines> <label>
  printf '%s\n' "$1" | sed -n "s/^$2: //p" | head -n 1
}

# Base branches a brief records, read where the render reads them.
fm_brief_recorded_base_branches() {  # <brief-path>
  local values
  if ! fm_brief_is_compact_scaffold "$1"; then
    fm_brief_base_branches "$1"
    return
  fi
  values=$(_fm_brief_contract_part "$1" setup-unfenced | sed -n 's/^Base branch: //p')
  [ -n "$values" ] || return 1
  printf '%s\n' "$values"
}

# Refuse a Delivery contract line whose shape= tokens the render cannot honor:
# at most one, only shape=squash, and only beside forge=gerrit.
_fm_brief_contract_shape_check() {  # <brief-path> <brief-description> <contract-line>
  local brief=$1 what=$2 forge_tok='' shape_count=0 tok
  local -a contract_tokens=()
  IFS=$' \t' read -r -a contract_tokens <<< "${3#Delivery contract: }"
  for tok in ${contract_tokens[@]+"${contract_tokens[@]}"}; do
    case "$tok" in
      forge=*)
        if [ -z "${tok#forge=}" ]; then
          echo "error: $brief is a $what whose Delivery contract carries an empty forge= token; re-scaffold it with bin/fm-brief.sh" >&2
          return 1
        fi
        forge_tok=${tok#forge=}
        ;;
      shape=*)
        shape_count=$((shape_count + 1))
        if [ "$shape_count" -gt 1 ]; then
          echo "error: $brief is a $what whose Delivery contract carries multiple shape= tokens; only a single shape=squash is supported; re-scaffold it with bin/fm-brief.sh" >&2
          return 1
        fi
        if [ "${tok#shape=}" != squash ]; then
          echo "error: $brief is a $what whose Delivery contract carries $tok; only shape=squash is supported; re-scaffold it with bin/fm-brief.sh" >&2
          return 1
        fi
        ;;
    esac
  done
  if [ "$shape_count" -gt 0 ] && [ "$forge_tok" != gerrit ]; then
    echo "error: $brief is a $what whose Delivery contract carries shape= without forge=gerrit; shape applies only to forge=gerrit; re-scaffold it with bin/fm-brief.sh" >&2
    return 1
  fi
}

# Validate the Delivery contract values that render and spawn consume: a known
# delivery mode, a forge valid for that mode, any Setup base branch valid for
# both, and consent/reconciled-source tokens limited to the modes that honor
# them.
_fm_brief_contract_values_check() {  # <brief-path> <brief-description> <contract-line> <setup-meta>
  local brief=$1 what=$2 contract_line=$3 setup_meta=$4
  local mode forge base consent reconciled
  if ! declare -F fm_forge_valid_for_mode >/dev/null 2>&1; then
    # shellcheck source=bin/fm-dod-lib.sh
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-dod-lib.sh"
  fi
  mode=$(fm_brief_contract_token "$contract_line" mode)
  case "$mode" in
    no-mistakes|direct-PR|local-only) ;;
    *)
      echo "error: $brief is a $what whose Delivery contract carries unknown delivery mode '${mode:-none}' (expected no-mistakes, direct-PR, or local-only); re-scaffold it with bin/fm-brief.sh" >&2
      return 1
      ;;
  esac
  forge=$(fm_brief_contract_token "$contract_line" forge)
  [ -n "$forge" ] || forge=none
  fm_forge_valid_for_mode "$forge" "$mode" "$brief" || return 1
  base=$(fm_brief_meta_value "$setup_meta" 'Base branch')
  fm_base_branch_valid "$base" "$mode" "$forge" "$brief" || return 1
  consent=$(fm_brief_contract_token "$contract_line" upstream-consent)
  if [ -n "$consent" ] && [ "$mode" = local-only ]; then
    echo "error: $brief is a $what whose Delivery contract carries upstream-consent on local-only; re-scaffold it with bin/fm-brief.sh" >&2
    return 1
  fi
  reconciled=$(fm_brief_contract_token "$contract_line" reconciled-source)
  if [ -n "$reconciled" ] && { [ "$mode" != local-only ] || [ -n "$base" ]; }; then
    echo "error: $brief is a $what whose Delivery contract carries reconciled-source outside local-only without a base branch; re-scaffold it with bin/fm-brief.sh" >&2
    return 1
  fi
}

# Print a compact brief's kind after checking the Setup fields the render
# consumes: exactly one kind line (the scout line or a Delivery contract line),
# agreeing with the expected kind when one is given, one Herdr lifecycle value,
# for a ship one valid Ship branch, and valid delivery contract values and shape
# on the Delivery contract line fm_brief_delivery_meta reads (a ship's Setup
# line, or the ship contract a promoted scout carries after Setup).
fm_brief_compact_kind() {  # <brief-path> [expected-kind]
  local brief=$1 want=${2:-} meta contracts scouts kind herdr branch contract_line setups
  setups=$(_fm_brief_contract_part "$brief" setup-headings | grep -c . || true)
  if [ "$setups" -ne 1 ]; then
    echo "error: $brief is a compact brief with $setups unfenced '# Setup' sections; it must have exactly one, so re-scaffold it with bin/fm-brief.sh" >&2
    return 1
  fi
  meta=$(_fm_brief_contract_part "$brief" setup-unfenced) || return 1
  contracts=$(printf '%s\n' "$meta" | grep -c '^Delivery contract: ' || true)
  scouts=$(printf '%s\n' "$meta" | grep -cxF -- "$FM_BRIEF_SCOUT_LINE" || true)
  case "$contracts:$scouts" in
    1:0) kind=ship ;;
    0:1) kind=scout ;;
    *)
      echo "error: $brief is a compact brief whose # Setup must carry exactly one kind line - 'Delivery contract: mode=<mode>' for a ship or '$FM_BRIEF_SCOUT_LINE' for a scout (found $contracts and $scouts); re-scaffold it with bin/fm-brief.sh" >&2
      return 1 ;;
  esac
  if [ -n "$want" ] && [ "$want" != "$kind" ]; then
    echo "error: $brief is a compact $kind brief but this launch is a $want task; re-scaffold it with bin/fm-brief.sh as a $want brief" >&2
    return 1
  fi
  herdr=$(printf '%s\n' "$meta" | sed -n 's/^Herdr lifecycle: //p')
  case "$herdr" in
    enabled|disabled) ;;
    *)
      echo "error: $brief is a compact brief whose # Setup must carry exactly one 'Herdr lifecycle: enabled' or 'Herdr lifecycle: disabled' line; re-scaffold it with bin/fm-brief.sh" >&2
      return 1 ;;
  esac
  if [ "$kind" = ship ]; then
    branch=$(printf '%s\n' "$meta" | sed -n 's/^Ship branch: //p')
    case "$branch" in
      ''|-*|*$'\n'*) branch= ;;
    esac
    if [ -z "$branch" ] || ! git check-ref-format --branch "$branch" >/dev/null 2>&1; then
      echo "error: $brief is a compact ship brief whose # Setup must carry exactly one 'Ship branch: <valid git branch>' line; re-scaffold it with bin/fm-brief.sh" >&2
      return 1
    fi
    contract_line=$(printf '%s\n' "$meta" | sed -n '/^Delivery contract: /p' | head -n 1)
    _fm_brief_contract_shape_check "$brief" 'compact ship brief' "$contract_line" || return 1
    _fm_brief_contract_values_check "$brief" 'compact ship brief' "$contract_line" "$meta" || return 1
  else
    contract_line=$(_fm_brief_contract_part "$brief" promotion | sed -n '/^Delivery contract: mode=/p' | head -n 1)
    if [ -n "$contract_line" ]; then
      _fm_brief_contract_shape_check "$brief" 'promoted compact scout brief' "$contract_line" || return 1
      _fm_brief_contract_values_check "$brief" 'promoted compact scout brief' "$contract_line" "$meta" || return 1
    fi
  fi
  printf '%s\n' "$kind"
}

# Refuse a relaunch whose compact brief no longer agrees with the admitted
# task: its Setup and delivery-contract values must still be valid for the
# task's kind and must match the recorded base branch, ship branch, delivery
# mode, forge, upstream consent, and reconciled-source binding that
# bin/fm-spawn.sh enforces. Read-only, so bin/fm-control.sh runs it before it
# stops the live worker and bin/fm-spawn.sh --relaunch runs it again. A legacy
# brief is not checked here beyond the unclosed-fence refusal.
fm_brief_relaunch_admission() {  # <brief-path> <task-id> <task-kind> <meta-file> <fm-root> [data-dir]
  local brief=$1 id=$2 task_kind=$3 meta_file=$4 fm_root=$5 data_dir=${6:-}
  local brief_kind='' recorded_base actual_base brief_meta
  local brief_branch rec_branch brief_mode rec_mode brief_consent rec_consent
  local brief_reconciled rec_reconciled proj_path proj_name standing_forge brief_forge rec_yolo eff_data
  _fm_brief_hidden_setup_check "$brief" || return 1
  fm_brief_is_compact_scaffold "$brief" || return 0
  [ "$task_kind" = ship ] || brief_kind=$task_kind
  fm_brief_compact_kind "$brief" "$brief_kind" >/dev/null || return 1
  recorded_base=$(fm_meta_get "$meta_file" base_branch)
  actual_base=$(fm_brief_recorded_base_branches "$brief" 2>/dev/null | sort -u || true)
  if [ "$actual_base" != "$recorded_base" ]; then
    echo "error: $brief # Setup must record the base branch task $id was admitted on (${recorded_base:-none: no Base branch line}) and no other Base branch line; restore it before relaunch" >&2
    return 1
  fi
  if [ "$task_kind" = ship ]; then
    brief_meta=$(fm_brief_delivery_meta "$brief")
    brief_branch=$(fm_brief_meta_value "$brief_meta" 'Ship branch')
    rec_branch=$(fm_meta_get "$meta_file" branch)
    [ -n "$rec_branch" ] || rec_branch="fm/$id"
    if [ -n "$brief_branch" ] && [ "$brief_branch" != "$rec_branch" ]; then
      echo "error: branch mismatch for $id: the brief says branch=$brief_branch but task $id records branch=$rec_branch" >&2
      return 1
    fi
    brief_mode=$(fm_brief_contract_token "$brief_meta" mode)
    rec_mode=$(fm_meta_get "$meta_file" mode)
    if [ -z "$brief_mode" ]; then
      echo "error: $brief is a compact brief that records no ship delivery contract; a ship task cannot launch on it - re-scaffold it with bin/fm-brief.sh --mode ${rec_mode:-no-mistakes}" >&2
      return 1
    fi
    if [ -n "$rec_mode" ] && [ "$brief_mode" != "$rec_mode" ]; then
      echo "error: delivery mismatch for $id: the brief says mode=$brief_mode but task $id records mode=$rec_mode" >&2
      return 1
    fi
    brief_consent=$(fm_brief_contract_token "$brief_meta" upstream-consent)
    rec_consent=$(fm_meta_get "$meta_file" upstream_consent)
    if [ "$brief_consent" != "$rec_consent" ]; then
      echo "error: upstream-consent mismatch for $id: $brief records upstream-consent=${brief_consent:-none} but task $id records ${rec_consent:-none}" >&2
      return 1
    fi
    brief_reconciled=$(fm_brief_contract_token "$brief_meta" reconciled-source)
    rec_reconciled=''
    if [ "$(fm_meta_get "$meta_file" source_kind)" = reconciled-successor ]; then
      rec_reconciled=$(fm_meta_get "$meta_file" source_declaration_sha256)
    fi
    if [ "$brief_reconciled" != "$rec_reconciled" ]; then
      echo "error: reconciled-source mismatch for $id: $brief records reconciled-source=${brief_reconciled:-none} but task $id records ${rec_reconciled:-none}" >&2
      return 1
    fi
    proj_path=$(fm_meta_get "$meta_file" project)
    if [ -n "$proj_path" ] && [ -x "$fm_root/bin/fm-project-mode.sh" ]; then
      proj_name=$(basename "$proj_path")
      eff_data=${data_dir:-${FM_DATA_OVERRIDE:-${FM_HOME:-$fm_root}/data}}
      if ! standing_forge=$(FM_DATA_OVERRIDE="$eff_data" "$fm_root/bin/fm-project-mode.sh" --forge "$proj_name" 2>/dev/null); then
        FM_DATA_OVERRIDE="$eff_data" "$fm_root/bin/fm-project-mode.sh" --forge "$proj_name" >/dev/null || true
        echo "error: $id cannot relaunch: the registry entry for $proj_name does not resolve to a delivery posture (see the refusal above); correct data/projects.md and relaunch again" >&2
        return 1
      fi
      [ -n "$standing_forge" ] || standing_forge=none
      brief_forge=$(fm_brief_contract_token "$brief_meta" forge)
      [ -n "$brief_forge" ] || brief_forge=none
      if [ "$brief_forge" != "$standing_forge" ]; then
        echo "error: forge mismatch for $id: $proj_name is registered forge=$standing_forge but $brief records forge=$brief_forge" >&2
        return 1
      fi
      rec_yolo=$(fm_meta_get "$meta_file" yolo)
      if [ "$standing_forge" = gerrit ] && [ "$rec_yolo" = on ]; then
        echo "error: --yolo on is refused for $id: $proj_name is registered forge=gerrit; relaunch requires --yolo off" >&2
        return 1
      fi
    fi
  fi
}

# Print a promoted scout's tail with the drive guidance of its generated ship
# contract replaced. The contract is located the way _fm_brief_contract_part
# reads it: the last unfenced generated promotion boundary, then the span from
# that contract's Definition of done to the next unfenced heading.
_fm_brief_refresh_promoted_drive() {  # <tail> <drive-block>
  FM_PROMO_HEADING="$FM_BRIEF_PROMOTION_CONTRACT_HEADING" FM_PROMO_DRIVE=$2 \
    awk '
    BEGIN { n_drive = split(ENVIRON["FM_PROMO_DRIVE"], drive, "\n"); heading = ENVIRON["FM_PROMO_HEADING"] }
    {
      lines[NR] = $0
      scan = $0
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      is_fence = marker_len >= 3
      was_fenced = fenced
      if (is_fence) {
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && substr(scan, marker_len + 1) ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }
      plain[NR] = !is_fence && !was_fenced
    }
    END {
      start = dod = s = e = 0
      for (i = 1; i < NR; i++)
        if (plain[i] && lines[i] == heading && index(lines[i + 1], "This task is now kind=ship with mode=") == 1) start = i
      if (start) for (i = start + 1; i <= NR; i++) if (plain[i] && lines[i] == "# Definition of done") { dod = i; break }
      if (dod) {
        last = NR
        for (i = dod + 1; i <= NR; i++) if (plain[i] && substr(lines[i], 1, 1) == "#") { last = i - 1; break }
        for (i = dod + 1; i <= last; i++) if (lines[i] == drive[1]) { s = i; break }
        if (s) for (i = s + 1; i <= last; i++) if (lines[i] == drive[n_drive]) { e = i; break }
      }
      for (i = 1; i <= NR; i++) {
        if (s && e && i == s) {
          for (j = 1; j <= n_drive; j++) print drive[j]
          i = e
          continue
        }
        print lines[i]
      }
    }
  ' <<EOF
$1
EOF
}

fm_brief_render_worker_contract() {  # <brief-path> [id] [state] [data] [config] [fm-root] [expected-kind]
  local brief=$1 id=${2:-} state=${3:-} data=${4:-} config=${5:-} fm_root=${6:-}
  local script_dir paused_verb status_file status_append inbox_dir brief_dir
  local inbox_section wait_section wait_block ask_user_block
  local shared_infra_rule shared_proc_budget_rule private_service_rule docker_marker_rule
  local dispatch_line task_section setup_section setup_meta base_branch herdr_mode herdr_section herdr_helper
  local kind mode forge upstream_consent reconciled_sha branch branch_q
  local setup2 forge_rule_line rule1 dod lavish_line tail_section
  local promotion_meta drive CONFIG

  _fm_brief_hidden_setup_check "$brief" || return 1
  if ! fm_brief_is_compact_scaffold "$brief"; then
    cat -- "$brief"
    return
  fi
  kind=$(fm_brief_compact_kind "$brief" "${7:-}") || return 1

  brief_dir=$(CDPATH='' cd -- "$(dirname "$brief")" 2>/dev/null && pwd -P) || return 1
  brief="$brief_dir/$(basename "$brief")"
  if [ -z "$id" ]; then
    id=${brief_dir##*/}
  fi
  [ -n "$fm_root" ] || fm_root="${FM_ROOT_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
  script_dir="${FM_BRIEF_SCRIPT_DIR:-$fm_root/bin}"
  [ -n "$data" ] || data="${FM_DATA_OVERRIDE:-${FM_HOME:-$fm_root}/data}"
  [ -n "$state" ] || state="${FM_STATE_OVERRIDE:-${FM_HOME:-$fm_root}/state}"
  [ -n "$config" ] || config="${FM_CONFIG_OVERRIDE:-${FM_HOME:-$fm_root}/config}"
  case "$config" in /*) ;; *) config="$PWD/$config" ;; esac
  # shellcheck disable=SC2034
  CONFIG=$config

  paused_verb=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  local crewmate_pause_instructions
  IFS= read -r -d '' crewmate_pause_instructions <<EOF || true
   Use \`$paused_verb: {why}\` - distinct from \`blocked:\` - when deliberately waiting for work or an external condition expected to clear on its own, including your own validation round.
   Before ending your turn with your own background shell or monitor still running, or before waiting on your own pipeline run or a long foreground command, append \`$paused_verb [at=<epoch>]: {job and completion condition}\` to the status file.
   Name what you are waiting for and what will let you resume; do not repeat the declaration on every poll.
   Do not declare active implementation or reasoning as a wait.
   Firstmate may still raise one first-sight alert; the declared wait then uses the existing long recheck cadence instead of repeated possible-wedge alarms.
   When you know when the wait clears, include \`until <YYYY-MM-DDTHH:MMZ>\` (UTC) for a recheck at that time.
   Follow the resolution rule below when the wait clears, then resume the task.
   Use \`blocked:\` only for a concrete prerequisite firstmate must supply, never because a command or read wait exceeded your own time budget.
   Run long lint and test commands in the background through \`python3 $script_dir/fm-duration.py run <stable-command-key> -- <command...>\`, preserving stdout and stderr in task-local logs.
   Use stable keys: \`lint.full.whole\` for canonical lint, \`test.<script-path>\` for an individual suite, and \`no-mistakes.<step>\` for a wrapped pipeline drive call (the helper records imported per-step durations apart from it, under its own \`no-mistakes-step.<step>\` namespace, and they never set a limit); do not combine unrelated commands or scopes into one key.
   The helper scopes every key to the repository you run it in, so keep the short keys and never add a repository name yourself.
   The helper owns measured limits and explicit cold-start fallbacks; consult its \`--help\` rather than inventing a ceiling.
   Only that helper may append the owning home's duration table and file repeated-timeout work through its backlog wrapper outside your task directory; do not hand-write those records.
   Judge continued work by output growth and cumulative process-tree CPU time, not by how long your read waits.
   A self-imposed read wait ending is never a failure or stop reason: retain the running job and reattach until its actual result arrives.
   The helper stops a command only at a true extreme: 15 minutes with no output and no process-tree CPU progress, or 6 hours wall clock overall; a \`no-mistakes.<step>\` key is exempt from the no-progress stop, because its client waits quietly on the shared daemon, and keeps only the 6 hour stop. Measured p99 x 3 (once the helper holds five samples for that key on this host) is only a slower_than_usual report line and never stops work that keeps making progress; an explicit bound you set yourself stays authoritative.
   A command run under that helper records its own timeout automatically, so never record it again by hand; use \`python3 $script_dir/fm-duration.py timeout <stable-command-key> <elapsed-ms> --event-id <unique-occurrence-id>\` only for a real limit that stopped a command outside the helper; a read wait of your own that expired while the command continues is not a timeout, so record nothing for it.
   Reuse the occurrence id when retrying a recording and never change the running command's result to a failure.
   The second timeout for that key automatically files owned backlog work with its measured lower bounds (for the repository's registered project when it has one, else for firstmate), and a recurrence after that work closes files new work; an expired read wait of your own never files work. Report the concrete repair obligation, never a final \`blocked: timeout\`.
EOF
  crewmate_pause_instructions=${crewmate_pause_instructions%$'\n'}

  status_file=$(_fm_brief_contract_quote "$state/$id.status")
  status_append="$(_fm_brief_contract_quote "$fm_root/bin/fm-status-append.sh") $status_file \"{state} [at=<epoch>]: {one short line}\" && { [ ! -e $(_fm_brief_contract_quote "$config/fleet-ledger") ] || $(_fm_brief_contract_quote "$fm_root/bin/fm-fleet-ledger.sh") appended $(_fm_brief_contract_quote "$config") $status_file >/dev/null 2>&1 || true; }"
  inbox_dir=$(_fm_brief_contract_quote "$state/$id.inbox")

  IFS= read -r -d '' inbox_section <<EOF || true
# Firstmate instruction inbox
Firstmate steers you through durable message files in $inbox_dir.
When a terminal message names a record waiting there, list $inbox_dir/*.msg and read and act only on that announced record after earlier records have been handled, then acknowledge it by moving it: \`mv $inbox_dir/NNN.msg $inbox_dir/handled/\`. Wait for each earlier record's own doorbell before reading it. At any natural checkpoint when you are unsure, list the inbox and handle already announced records in numeric order; report any unannounced survivors to Firstmate for re-delivery rather than reading them without their doorbells.
The move IS the acknowledgement: without it firstmate rings again and eventually treats you as stuck. An empty or absent inbox needs no action.
EOF
  if [ -e "$config/wait-no-turns" ]; then
    inbox_section+="Do not poll or list the inbox while waiting; a waiting instruction rings."$'\n'
  fi
  inbox_section=${inbox_section%$'\n'}

  IFS= read -r -d '' wait_section <<'EOF' || true
# Waiting
Every turn you take resends your whole context, so a wait must cost no turns.
After you append `needs-decision:` or `blocked:`, end your turn at once: do not check the inbox, the status file, or anything else, because the answer arrives as a terminal message that starts your next turn.
Wait on anything external - a pipeline gate, PR checks, a heavy-test slot - with ONE blocking shell command that returns when the state changes: `no-mistakes axi run` or `respond` with `--wait`, `gh pr checks <pr> --watch`, or `until <condition>; do sleep 30; done` for anything else.
Never spend turns on `sleep` followed by a status check, and never background a command in order to poll it.
In Claude Code that `until` loop in a single Bash call is the sanctioned foreground wait: when the harness refuses a sleep-then-check command and points you at backgrounding instead, reissue the wait as the loop rather than accepting the background.
Bound that command by what your harness lets one command run: in Pi pass the bash tool a `timeout` of at most 2700 seconds, because Pi sets none by default; in Claude Code pass the Bash tool its maximum `timeout` of 600000 ms, because its default is 2 minutes; in Codex keep waiting on a still-running command with empty `write_stdin` polls of up to 300000 ms; elsewhere pass your shell tool its largest timeout and assume at most 10 minutes.
Give any `--wait` a duration a little under that bound.
When the bound passes with nothing changed, run the same blocking command again, with no status check in between.
Long lint and test commands still run in the background under the measured-command instructions above; reattaching to such a job with one blocking read is waiting, not polling, and this waiting mode does not override their progress-based lifetime.
When that bound or a tool's own read wait passes, the still-running job has not failed: reattach to it, never stop because of it, and never arm a guessed deadline as a substitute for observing completion.
The one exception is `respond`: it sent its answer before it began waiting, so reattach with `no-mistakes axi run --wait` instead, and never send the same `respond` again, because it would answer whichever gate parks next without you reading it.
A wait your shell can watch this way needs no `paused:` line, except your own pipeline run, a long foreground command, or your own validation round, which you declare once just before its blocking hold: append `paused:` once just before its first blocking command, then stay in the command, and never append it again as you reissue that command.
EOF
  wait_section=${wait_section%$'\n'}
  wait_block=
  if [ -e "$config/wait-no-turns" ]; then
    wait_block="$wait_section"$'\n\n'
  fi

  IFS= read -r -d '' shared_infra_rule <<'EOF' || true
7. Never administer infrastructure that every lane shares. Two things are shared:
   - The `no-mistakes` daemon - one instance serving every lane/home, so stopping, restarting, or
     updating it kills other lanes' in-flight pipeline runs; only firstmate manages the daemon.
     Before you append `blocked:` about the pipeline, run `no-mistakes daemon status` and
     `no-mistakes axi status`. If the daemon socket refuses connections or is missing, append
     `blocked [at=<epoch>]: {the daemon error}` and stop even when the local run record still says running or
     fixing, because that record can be stale after the daemon exits. A run record failed with a
     daemon error is also a real block.
     Only after ruling out socket refusal, if the run is still running or fixing, reattach and keep
     going. A drive-call error, timeout, slow read, or generic unreachability is NOT a daemon error:
     the daemon accepts `respond` immediately and runs the round in the background, so a killed or
     timed-out call was only waiting for a read while the run kept working.
   - The worktree pool your own worktree came from, and the repository every lane's worktree
     shares. Never create, remove, return, prune, move, or reassign a worktree or pool slot, and
     never write into a sibling slot's directory. Rule 2 does not cover this: removing a worktree
     is administration rather than an edit outside your directory, and it lands on lanes that are
     running right now. The act is the rule and commands are only examples of it - `treehouse`
     get/return/remove/prune, the equivalent operations on any other worktree provider or runtime
     backend, and `git worktree add|remove|move|prune`. A slot that looks unused is not evidence
     that it is free, and returning your own worktree is firstmate's job at cleanup, not yours.
   The task copy is the isolation: do not create a second worktree inside it; a project flow requiring its own task worktree must create it outside the slot.
   If you genuinely need a second checkout, another slot, or the daemon touched, append
   `blocked [at=<epoch>]: {what you need}` and stop; firstmate arranges it.
EOF
  shared_infra_rule=${shared_infra_rule%$'\n'}

  shared_proc_budget_rule="9. Run any shim, lab, or measurement script through \`$(_fm_brief_contract_quote "$fm_root/bin/fm-proc-budget.sh") -- <command...>\`: a runaway process tree then stops at its own limit instead of starving every lane of fork. When the task requires a memory stop, use \`$(_fm_brief_contract_quote "$fm_root/bin/fm-proc-budget.sh") --memory-kib <limit-in-KiB> -- <command...>\` (see the wrapper header for supported hosts and failure statuses)."

  IFS= read -r -d '' private_service_rule <<'EOF' || true
8. Stop every private service you start. A private service is any daemon, server, or watcher that
   only your task needs, including a `no-mistakes` home whose `NO_MISTAKES_HOME` sits inside your
   worktree: that home installs its own launchd agent that keeps running and restarts after a kill
   or a reboot. Before you append a `__PAUSED_VERB__`, `blocked`, `needs-decision`, `done`, or `failed`
   line that ends your turn, stop each one and name it in that status line. Stop a launchd agent
   with `launchctl bootout gui/$(id -u)/<label>` once its `--root` is confirmed to be inside your
   worktree. Never use `no-mistakes daemon stop` for this: it stops the shared daemon (rule 7).
EOF
  private_service_rule=${private_service_rule%$'\n'}
  private_service_rule=${private_service_rule//__PAUSED_VERB__/$paused_verb}

  IFS= read -r -d '' docker_marker_rule <<'EOF' || true
10. Mark every Docker object you start with your task id, so teardown removes it with your task:
   pass `--label fm.task=$FM_TASK_ID` to `docker run`, `docker create`, `docker network create`, and
   `docker volume create`. In Compose, add `fm.task: ${FM_TASK_ID}` to every service's labels and to
   the labels of every declared network and volume. Use `docker compose -p "$FM_TASK_ID"` only when
   the exact task id is a valid Compose project name: lowercase letters, digits, hyphens and
   underscores, starting with a lowercase letter or digit. Do not substitute a task-id prefix.
   For Supabase, use an isolated task-local `supabase/config.toml` with `project_id` set to the exact
   task id, then run `supabase start` from that task-local project. Never edit or start the shared
   project's Supabase configuration; configure the project id in the file, not a command-line flag.
   A container with no task marker, no name starting with your task id (followed by - or _), and no
   Compose project in your worktree cannot be attributed to you and outlives your task. Remove what
   you finish with as you go; teardown only catches what is left, and never touches another task's stacks.
EOF
  docker_marker_rule=${docker_marker_rule%$'\n'}
  docker_marker_rule+="
   Start the stack through \`$(_fm_brief_contract_quote "$fm_root/bin/fm-stack-start.sh") -- <start command...>\`, which refuses with exit 75 while the disk holds less than the free-disk floor; on 75 free space on the volume and start again, never loop on it."

  dispatch_line=$(awk '{ sub(/\r$/, ""); if (/^FIRSTMATE_DISPATCH: /) { print; exit } }' < "$brief")
  task_section=$(_fm_brief_contract_part "$brief" task)
  setup_section=$(_fm_brief_contract_part "$brief" setup)
  setup_meta=$(_fm_brief_contract_part "$brief" setup-unfenced)
  base_branch=$(fm_brief_meta_value "$setup_meta" 'Base branch')
  herdr_mode=$(fm_brief_meta_value "$setup_meta" 'Herdr lifecycle')

  if [ "$herdr_mode" = enabled ]; then
    herdr_helper=$(_fm_brief_contract_quote "$fm_root/bin/fm-herdr-lab.sh")
    # shellcheck disable=SC2016
    herdr_section=$(printf '%s\n' \
      '# Herdr isolation - HARD SAFETY CONTRACT' \
      'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
      'On Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.' \
      'A named non-`default` session plus an explicit `--session <name>` Herdr option on every call is the only viable local isolation.' \
      '' \
      'For tmux-based lab primaries, `bin/fm-lab-home.sh` owns the short private socket directory; do not place `TMUX_TMPDIR` under the lab home or worktree.' \
      'Use `LAB_HOME_HELPER='"$(_fm_brief_contract_quote "$fm_root/bin/fm-lab-home.sh")"'`, then `LAB_TMUX_DIR=$("$LAB_HOME_HELPER" tmux-dir "$FM_HOME")` and launch tmux with `TMUX_TMPDIR="$LAB_TMUX_DIR"`.' \
      'Your single EXIT cleanup trap must kill only the server addressed through that `TMUX_TMPDIR`, call `"$LAB_HOME_HELPER" teardown "$FM_HOME"`, and call the Herdr teardown below; do not install a second trap that replaces either cleanup.' \
      '' \
      '1. Set `HERDR_LAB_HELPER='"$herdr_helper"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$id"')`.' \
      '   Install the combined EXIT cleanup before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
      '2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
      '   The helper supplies the required `--session "$HERDR_LAB_SESSION"` as a Herdr option, before any `--` delimiter; `HERDR_SESSION` alone is never accepted as isolation.' \
      '3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
      '   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
      '4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
      '5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
      '6. The helper records the live default session before provisioning and verifies the identical fleet state after teardown.' \
      '   A missing, stopped, or changed default session is a hard tripwire failure, never a cleanup warning to ignore.' \
      '' \
      'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
      'The captain fleet uses the running `default` session.')
  else
    IFS= read -r -d '' herdr_section <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
    herdr_section=${herdr_section%$'\n'}
  fi

  tail_section=$(_fm_brief_contract_part "$brief" tail)

  if [ "$kind" = scout ]; then
    promotion_meta=$(fm_brief_delivery_meta "$brief")
    if [ "$(fm_brief_contract_token "$promotion_meta" mode)" = no-mistakes ]; then
      forge=$(fm_brief_contract_token "$promotion_meta" forge)
      drive=$(fm_nm_driving_block "${forge:-none}") || return 1
      tail_section=$(_fm_brief_refresh_promoted_drive "$tail_section" "$drive")
    fi
    if "$script_dir/fm-bootstrap.sh" lavish-compatible >/dev/null 2>&1; then
      lavish_line='If your deliverable is a visual artifact the captain will review and iterate on, use the lavish-axi rule: arm your board with bin/fm-procevent-lavish.sh arm <artifact.html> --for <task-id>; never run lavish-axi poll yourself. Re-arm with the reply after each nonterminal round to acknowledge it, route the board feedback through your steering inbox, write needs-decision [key=board-review] with the live board URL when the captain owes a decision, and stop at session_ended or an empty End without re-arming - acknowledge that final round with bin/fm-procevent.sh handled <source-id> <sequence> to conclude and retire your board.'
    else
      lavish_line='Lavish is unavailable (lavish-axi is missing or below its supported version floor), so deliver your findings as a text report without Lavish, even for a visual deliverable.'
    fi
    cat <<EOF
$dispatch_line

You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

$task_section

$herdr_section

# Setup
$setup_section
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report and the status file below.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Report status by appending one line:
   \`$status_append\`
   States: working, needs-decision, blocked, $paused_verb, done, failed.
   Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; firstmate reads your pane for that.
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; firstmate
   copies that URL from your line rather than assembling one.
$crewmate_pause_instructions
5. If you hit the same non-timeout prerequisite obstacle twice, append \`blocked [at=<epoch>]: {why}\` and stop; firstmate will help.
   Timeout and elapsed-read events follow the measured-command instructions above, not this stop rule.
6. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision [at=<epoch>]: {summary of options}\` and stop. Firstmate will reply with the decision.
   Report readiness while any choice or blocker key remains open through its keyed \`needs-decision\` or \`blocked\` line, including the report path and inventory. Never follow it with \`done:\` or \`failed:\`: terminal scout status retires open keys in the existing fold.
   Firstmate owns the durable hold/transfer or exact-key resolution. Its reply normally records that action; when an operational blocker or wait clears WITHOUT a firstmate reply, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
$shared_infra_rule
$private_service_rule
$shared_proc_budget_rule
$docker_marker_rule

$wait_block$inbox_section

# Definition of done
Write your findings to \`$data/$id/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
$lavish_line
Before reporting the findings ready, read \`$fm_root/.agents/skills/captain-hold-lifecycle/SKILL.md\` and inventory the whole report and any visual review for genuine unresolved captain choices. Include each choice and its options in the report, or explicitly state that none remain; route any unresolved choice or operational blocker through the existing keyed status protocol.
Do not invoke the captain-hold mutation commands or write protected task metadata from this worker. Send the report path and complete semantic inventory to the supervising firstmate through the status protocol.
When the report and inventory are ready and no choice or blocker keys remain open, append \`done [at=<epoch>]: report ready at $data/$id/report.md; {one-line conclusion and inventory}\` to the status file and stop. This is a report-ready signal for owner review, not self-certified task completion. Otherwise send the report path and inventory in the still-open keyed status and stop without a terminal status.
The supervising firstmate must review the complete report and visual surface, register any genuine captain calls through the existing hold path, and reconcile operational keys through their existing owner before attesting. The firstmate, in the authoritative \`FM_HOME\`, must run \`bin/fm-captain-hold.sh complete $id <captain-held-task-id>...\`, or \`bin/fm-captain-hold.sh complete $id --none\` only when its reviewed inventory is empty. This normal completion gate remains mandatory before treating the investigation as complete or tearing it down.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; firstmate may promote this task in place, and you would then receive mode-specific ship instructions as a follow-up message.
EOF
    if [ -n "$tail_section" ]; then
      printf '\n%s\n' "$tail_section"
    fi
    return 0
  fi

  mode=$(fm_brief_contract_token "$setup_meta" mode)
  forge=$(fm_brief_contract_token "$setup_meta" forge)
  [ -n "$forge" ] || forge=none
  upstream_consent=$(fm_brief_contract_token "$setup_meta" upstream-consent)
  reconciled_sha=$(fm_brief_contract_token "$setup_meta" reconciled-source)
  branch=$(fm_brief_meta_value "$setup_meta" 'Ship branch')
  printf -v branch_q '%q' "$branch"

  ask_user_block=
  if [ "$mode" = no-mistakes ]; then
    ask_user_block=$(fm_ask_user_escalation_block "$data" "$id")
  fi
  if [ "$forge" = forgejo ]; then
    forge_rule_line="Use tea for Forgejo operations and chrome-devtools-axi for browser operations."
  else
    forge_rule_line="Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations."
  fi
  case "$mode" in
    direct-PR|local-only) setup2="" ;;
    *) setup2="
2. Run \`no-mistakes doctor\`; if it reports the repo is not initialized here, run \`no-mistakes init\`." ;;
  esac

  rule1=$(fm_ship_rule_one "$mode" "$id" "$branch" "$forge" "$base_branch") || return 1
  dod=$(fm_dod_block "$mode" "$id" "$branch" "$forge" "$base_branch" "$upstream_consent" "$brief" "$reconciled_sha") || return 1

  cat <<EOF
$dispatch_line

You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

$task_section

$herdr_section

# Setup
$setup_section

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked [at=<epoch>]: launched in primary checkout, not an isolated worktree\` to the status file and stop.

1. First action: create your branch: \`git checkout -b $branch_q --\`
   You already sit in a pool slot, which is itself a worktree. Do not create a second tree with \`scripts/git-stability/start_task_worktree.py\` from inside this slot; that nested worktree has no owner.
   If a Vernant rule or guard demands a lifecycle manifest, or reports \`manifest_exists\` on a reused slot, do not create a second tree and do not wait without a route. Append exactly one blocked line: \`blocked [at=<epoch>] [key=slot-manifest]: firstmate, which route should this slot use - run the existing-slot provisioner, retire or replace the manifest, or accept the existing one?\` and stop. Never run start_task_worktree.py from this slot.$setup2

# Rules
$rule1
2. Keep project edits inside this worktree; keep proof and scratch output outside it, under \`$data/$id/\` or a temporary directory.
   Outside the worktree, write only that task material and the status and steering-inbox records authorized below.
   Leave the worktree clean before reporting done.
3. $forge_rule_line
4. Report status by appending one line:
   \`$status_append\`
   States: working, needs-decision, blocked, $paused_verb, done, failed.
   Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   firstmate reads your pane for that.
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; firstmate
   copies that URL from your line rather than assembling one.
   A mid-task \`working:\` line (including setup complete) is nonterminal: do not end the
   turn after it; continue the same stage until a defined \`done:\` gate under Definition of done.
$crewmate_pause_instructions
5. If you hit the same non-timeout prerequisite obstacle twice, append \`blocked [at=<epoch>]: {why}\` and stop; firstmate will help.
   Timeout and elapsed-read events follow the measured-command instructions above, not this stop rule.
6. If a decision belongs above the implementation worker (product choices, destructive actions),
   append \`needs-decision [at=<epoch>]: {summary of options}\` and stop. Firstmate will reply with the decision.
$ask_user_block
   Keep each unresolved choice or blocker on its keyed \`needs-decision\` or \`blocked\` status, including any ready-work pointer. Never follow it with \`done:\` or \`failed:\`: terminal ship status retires open keys in the existing fold.
   Firstmate owns the durable hold/transfer or exact-key resolution. Its reply normally records that action; when an operational blocker or wait clears WITHOUT a firstmate reply, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume. Report terminal completion only after the pending keys and the selected delivery gates are settled.
$shared_infra_rule
$private_service_rule
$shared_proc_budget_rule
$docker_marker_rule

$wait_block$inbox_section

# Project memory
A project's \`AGENTS.md\` or \`CLAUDE.md\` is loaded into every agent session in that project, so edit it only to correct information that is factually wrong - including information your own change made wrong - and never to add knowledge because it is missing.
A correction edits only the wrong text: do not run \`$fm_root/bin/fm-ensure-agents-md.sh\`, create either file, or add sections, headings, or pointers alongside it.

$dod
EOF
  if [ -n "$tail_section" ]; then
    printf '\n%s\n' "$tail_section"
  fi
}
