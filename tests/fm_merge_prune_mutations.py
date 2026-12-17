"""Source mutations that prove the ported custody proofs stay 1-to-1 with the retired shell library.

Each entry names a bin/ file below the copied bin directory, the exact source text
to replace, its replacement, the scenario that must fail, and what the mutation
breaks. tests/fm-merge-prune.test.sh applies every entry to a private copy of
bin/, syntax-checks the mutant (py_compile for .py, bash -n for .sh), and runs
the named scenario against it.
"""

GP = "fm_workspace_custody_git_proof.py"
HY = "fm_workspace_custody_hygiene.py"
TH = "fm_workspace_custody_treehouse.py"
MP = "fm-merge-prune.sh"
IR = "fm-idle-reap-lib.sh"
SI = "fm_core/safe_io.py"

_DIRTY = (GP, "    if dirty:\n", "    if False:\n")
_STATUS = '"status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"'
_LANDED = (
    GP,
    "        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):\n",
    "        if True:\n",
)
_CLAIM = (
    MP,
    '  if [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] && ! same_home "$FM_TREEHOUSE_SLOT_OWNER_HOME"; then\n',
    '  if false; then\n',
)
_NESTED_PROVE = (
    MP,
    '    fm_mp_prove_git "$n" "" "$1" "$(proof_scope "$n" "$project")" || return 1\n',
    "    :\n",
)
_SCOPE_ALL = (GP, '    if scope == "all":\n        refs = subprocess.run(', '    if False:\n        refs = subprocess.run(')
_STASH_ALL = (
    GP,
    '        if scope == "all":\n            count += 1\n            continue\n',
    '        if False:\n            count += 1\n            continue\n',
)
_STASH_OWN = (
    GP,
    '        if not branch or not name or name == "(no branch)" or name == branch:\n            count += 1\n',
    '        if False:\n            count += 1\n',
)
_ANY_DEFAULT_ACCEPT = (MP, "      *) return 1 ;;\n", "      *) seen=1 ;;\n")
_PANE_AGENT_CONTINUE = (
    TH,
    '        if classify_process(comm, argv0, args) != "agent":\n            continue\n',
    '        if False:\n            continue\n',
)
_SIGHUP = (TH, "        os.kill(shell_pid, signal.SIGHUP)\n", "        os.kill(shell_pid, signal.SIGKILL)\n")
_INTENT_SPENT = (HY, '        if spent:\n            return True, ""\n', '        if False:\n            return True, ""\n')
_INTENT_BRANCH = (
    HY,
    '        if task_branch and doc["branch"] == task_branch:\n            return True, ""\n',
    '        if False:\n            return True, ""\n',
)
_SCRATCH = (HY, "    if is_scratch_basename(name):\n", "    if False:\n")
_CLAUDE_SCRATCH = (
    HY,
    '    if rel in (".claude/settings.local.json", ".opencode/plugins/fm-busy-state.js"):\n',
    '    if rel == ".opencode/plugins/fm-busy-state.js":\n',
)
_TAC_SCRATCH = (
    HY,
    '    if rel in (".tac/tmp", ".tac/uv-cache") or rel.startswith((".tac/tmp/", ".tac/uv-cache/")):\n',
    '    if rel == ".tac/NEVER":\n',
)
_MANIFEST = (HY, '    if rel == "scripts/hooks/_conformance_manifest.json":\n', '    if rel == "scripts/hooks/NEVER":\n')
_SCRATCH_DROP = (HY, '    "graphify-out",\n', "")
_OPEN_DATA = (HY, '    ".tac",\n    "data",\n    "state",\n', '    ".tac",\n')
_OPEN_TAC = (HY, '    ".tac",\n    "data",\n    "state",\n', '    "data",\n    "state",\n')
_TOOLING_FILE = (HY, "        return target.is_file() and not target.is_symlink()\n", "        return False\n")
_EXIT_GATE = (IR, '  [ "${FM_IDLE_REAP_MERGE_PRUNE:-0}" = 1 ] || return 1\n', "  :\n")
_IGNORED_LISTING = (
    HY,
    '    if proc.returncode != 0:\n        return HygieneAudit(verdict="keep", reason=f"cannot list ignored files in {copy_root}")\n',
    '    if False:\n        return HygieneAudit(verdict="keep", reason=f"cannot list ignored files in {copy_root}")\n',
)
_PROBE_FAILED = (TH, "    if proc.returncode > 1 or err_first:\n", "    if False:\n")

# name -> (section, spec, scenario, description)
CONTROLS = {
    "no-dirty-check": ("unsafe", _DIRTY, "scn_changed_file_is_kept", "changed-file proof"),
    "no-untracked-check": ("unsafe", _DIRTY, "scn_untracked_file_is_kept", "untracked-file proof"),
    "status-flags-removed": (
        "unsafe",
        (GP, _STATUS, '"status", "--porcelain"'),
        "scn_hidden_untracked_file_is_kept_in_the_copy",
        "dirty-file status flags",
    ),
    "status-untracked-all-removed": (
        "unsafe",
        (GP, _STATUS, '"status", "--porcelain", "--ignore-submodules=none"'),
        "scn_hidden_untracked_file_is_kept_in_a_nested_copy",
        "dirty-file status flag --untracked-files=all",
    ),
    "status-ignore-submodules-removed": (
        "unsafe",
        (GP, _STATUS, '"status", "--porcelain", "--untracked-files=all"'),
        "scn_hidden_submodule_change_is_kept",
        "dirty-file status flag --ignore-submodules=none",
    ),
    "no-landed-check": ("unsafe", _LANDED, "scn_unpushed_commit_is_kept", "landed-commit proof"),
    "no-stash-check": ("unsafe", (GP, "    if stashes != 0:\n", "    if False:\n"), "scn_stash_is_kept", "stash proof"),
    "scratch-dirs-not-searched": (
        "unsafe",
        (HY, "        cur = Path(root_s)\n", "        dirs[:] = [d for d in dirs if d not in _SCRATCH_BASENAMES]\n        cur = Path(root_s)\n"),
        "scn_clone_inside_a_scratch_directory_keeps_the_slot",
        "search of dependency and environment trees",
    ),
    "claude-wildcard-is-scratch": (
        "unsafe",
        (HY, '    if rel in (".claude/settings.local.json", ".opencode/plugins/fm-busy-state.js"):\n', '    if rel.startswith(".claude/") or rel.startswith(".opencode/"):\n'),
        "scn_unique_data_under_claude_or_opencode_is_kept",
        "unique data under .claude or .opencode",
    ),
    "failed-probe-is-all-clear": ("unsafe", _PROBE_FAILED, "scn_failed_process_probe_keeps_the_copy", "failed process probe"),
    "partial-probe-is-all-clear": (
        "unsafe",
        (TH, "    if proc.returncode > 1 or err_first:\n", "    if not proc.stdout.strip() and (proc.returncode > 1 or err_first):\n"),
        "scn_partial_process_probe_keeps_the_copy",
        "a probe that failed after listing a process",
    ),
    "claim-of-another-home-passes": ("unsafe", _CLAIM, "scn_slot_claimed_by_the_same_task_id_of_another_home_is_kept", "home check of the slot claim"),
    "no-process-check": (
        "unsafe",
        (TH, "    pids = sorted({int(tok) for tok in proc.stdout.split() if tok.isdigit()})\n", "    pids = []\n"),
        "scn_live_process_is_kept",
        "live-process proof",
    ),
    "no-nested-check": (
        "unsafe",
        (HY, "                nested.append(str(cur))\n", "                pass\n"),
        "scn_nested_unpushed_commit_keeps_the_slot",
        "nested-copy proof",
    ),
    "no-nested-proof-before-teardown": ("unsafe", (MP, "  prove_nested_first || return 0\n", "  :\n"), "scn_nested_clone_unpushed_commit_keeps_the_slot_before_teardown", "nested-copy proof before teardown"),
    "no-pane-job-proof-before-teardown": (
        "unsafe",
        (MP, '  fm_mp_prove_pane_idle "$real" "$(fm_mp_pane_pid "$META")" || { record_verdict "$real"; return 1; }\n', "  :\n"),
        "scn_pane_job_keeps_the_copy_before_teardown",
        "pane-job proof before teardown",
    ),
    "unique-is-scratch": ("unsafe", (HY, "    if is_scratch_basename(name):\n", "    if True:\n"), "scn_unique_ignored_file_is_kept", "unique-ignored-file proof"),
    "opened-directory-children-unchecked": (
        "unsafe",
        (HY, "            if not ok:\n                return False, reason\n", "            if False:\n                return False, reason\n"),
        "scn_wholly_ignored_tac_caches_are_the_named_exception",
        "proof of each child of an opened ignored directory",
    ),
    "every-claude-untracked-line-skipped": (
        "unsafe",
        (GP, "    dirty = [ln for ln in st.stdout.splitlines() if ln and ln not in ignored_nested_lines]\n", '    dirty = [ln for ln in st.stdout.splitlines() if ln and ln not in ignored_nested_lines and not ln[3:].startswith(".claude/")]\n'),
        "scn_unignored_nested_clone_does_not_hide_an_untracked_file",
        "skipping only a nested copy's own untracked line",
    ),
    "nested-clone-not-proved-once-its-line-is-skipped": ("unsafe", _NESTED_PROVE, "scn_unignored_nested_clone_with_unpushed_work_is_kept", "own git proof of a nested clone whose untracked line is skipped"),
    "conformance-manifest-by-path-suffix": (
        "unsafe",
        (HY, '    if rel == "scripts/hooks/_conformance_manifest.json":\n', '    if rel.endswith("scripts/hooks/_conformance_manifest.json"):\n'),
        "scn_ignored_entries_get_teardowns_verdict",
        "exact path of the conformance manifest",
    ),
    "conformance-manifest-by-name-prefix": (
        "unsafe",
        (HY, '    if rel == "scripts/hooks/_conformance_manifest.json":\n', '    if rel.startswith("scripts/hooks/_conformance_manifest.json"):\n'),
        "scn_ignored_entries_get_teardowns_verdict",
        "exact name of the conformance manifest",
    ),
    "scratch-list-adds-a-name-teardown-lacks": (
        "unsafe",
        (HY, '    ".next",\n', '    ".next",\n    "build",\n'),
        "scn_ignored_entries_get_teardowns_verdict",
        "scratch list kept equal to teardown's",
    ),
    "no-pool-slot-check": (
        "unsafe",
        (MP, '  if ! real=$(fm_mp_real "$wt") || ! fm_treehouse_pool_slot "$project" "$real"; then\n', '  if ! real=$(fm_mp_real "$wt"); then\n'),
        "scn_plain_git_tree_is_not_a_pool_copy",
        "pool-slot proof",
    ),
    "no-pool-slot-check-outside-the-pool": (
        "unsafe",
        (MP, '  if ! real=$(fm_mp_real "$wt") || ! fm_treehouse_pool_slot "$project" "$real"; then\n', '  if ! real=$(fm_mp_real "$wt"); then\n'),
        "scn_non_pool_copy_is_kept",
        "pool-slot proof (outside the pool)",
    ),
    "empty-head-dropped-for-any-branch": (
        "unsafe",
        (GP, "            ).returncode != 0:\n                with_head = False\n", "            ).returncode != -1:\n                with_head = False\n"),
        "scn_nested_worktree_unpushed_commit_keeps_the_slot_before_teardown",
        "HEAD dropped only when its branch is unborn",
    ),
    "tooling-path-check-always-passes": (
        "unsafe",
        (HY, "        if is_tooling_scratch_path(copy_root, rel):\n", "        if True:\n"),
        "scn_nothing_outside_the_tooling_list_is_scratch",
        "exact-path check under data and state",
    ),
    "tooling-scratch-name-bypass-removed": (
        "unsafe",
        (HY, "        if from_opened:\n            return False, f\"{copy_root} holds an ignored file that is neither scratch nor on the preserve list: {rel}\"\n", "        if False:\n            return False, f\"{copy_root} holds an ignored file that is neither scratch nor on the preserve list: {rel}\"\n"),
        "scn_nothing_outside_the_tooling_list_is_scratch",
        "bypass of the scratch-name rule under an opened data and state",
    ),
    "opened-flag-never-set": (
        "unsafe",
        (HY, '        child_opened = rel in ("data", "state", "state/extensions")\n', "        child_opened = False\n"),
        "scn_nothing_outside_the_tooling_list_is_scratch",
        "flag for children of an opened data and state",
    ),
    "omp-watch-file-passes": (
        "unsafe",
        (HY, '    if rel_path == "state/extensions/omp-primary-watch":\n        return omp_watch.is_dir() and not omp_watch.is_symlink()\n', '    if rel_path == "state/extensions/omp-primary-watch":\n        return True\n'),
        "scn_omp_watch_extension_must_be_a_directory",
        "directory check of the omp-primary-watch extension",
    ),
    "tooling-file-type-unchecked": (
        "unsafe",
        (HY, "        return target.is_file() and not target.is_symlink()\n", "        return True\n"),
        "scn_nothing_outside_the_tooling_list_is_scratch",
        "regular-file check of the tooling files",
    ),
    "ignored-listing-status-is-tr": ("unsafe", _IGNORED_LISTING, "scn_failing_ignored_listing_keeps_the_copy", "checked ignored-file listing"),
    "tracked-listing-status-is-sed": (
        "unsafe",
        (HY, '    if ls_proc.returncode != 0:\n        return "keep", f"cannot list the tracked files of {copy_root}", []\n', '    if False:\n        return "keep", f"cannot list the tracked files of {copy_root}", []\n'),
        "scn_failing_tracked_listing_keeps_the_copy",
        "checked tracked-file listing",
    ),
    "stash-listing-failure-is-nothing": (
        "unsafe",
        (GP, "    if st.returncode != 0:\n        return None\n", "    if False:\n        return None\n"),
        "scn_failing_stash_listing_is_retried",
        "checked stash listing",
    ),
    "find-status-is-tr": (
        "unsafe",
        (HY, "    if walk_errors:\n", "    if False:\n"),
        "scn_unreadable_scratch_subtree_keeps_the_copy",
        "checked nested-copy search",
    ),
    "claude-listing-failure-is-empty": (
        "unsafe",
        (HY, '        except OSError:\n            return False, f"cannot list {rel} in {copy_root}"\n', "        except OSError:\n            children = []\n"),
        "scn_claude_listing_failure_is_refused_by_audit",
        "checked .claude listing",
    ),
    "allow-leaked-worktree": ("unsafe", (MP, "      *) return 1 ;;\n", '      *"leaked worktree processes"*) seen=1 ;;\n      *) return 1 ;;\n'), "scn_leaked_worktree_keeps_the_copy", "leaked-worktree refusal"),
    "allow-leaked-tasktmp": ("unsafe", (MP, "      *) return 1 ;;\n", '      *"leaked tasktmp processes"*) seen=1 ;;\n      *) return 1 ;;\n'), "scn_leaked_tasktmp_keeps_the_copy", "leaked-tasktmp refusal"),
    "allow-launchd-loaded": ("unsafe", (MP, "      *) return 1 ;;\n", '      *"still loaded after launchctl bootout"*) seen=1 ;;\n      *) return 1 ;;\n'), "scn_launchd_loaded_keeps_the_copy", "launch-agent refusal"),
    "allow-ownership-unproven": ("unsafe", (MP, "      *) return 1 ;;\n", '      *"whose ownership by"*) seen=1 ;;\n      *) return 1 ;;\n'), "scn_ownership_unproven_keeps_the_copy", "process-ownership refusal"),
    "allow-pipeline": ("unsafe", (MP, "      *) return 1 ;;\n", '      *"no-mistakes run"*) seen=1 ;;\n      *) return 1 ;;\n'), "scn_pipeline_refusal_never_falls_back", "live-pipeline refusal"),
    "allow-orphan-nested-copy-refusals": ("unsafe", (MP, "      *) return 1 ;;\n", '      *"stays in pool slot"*|*"contains registered copy"*) seen=1 ;;\n      *) return 1 ;;\n'), "scn_orphan_nested_copy_refusal_keeps_the_copy", "orphan-nested-copy refusal"),
    "allow-unknown-text": ("unsafe", _ANY_DEFAULT_ACCEPT, "scn_unknown_refusal_keeps_the_copy", "unknown refusal text"),
    "allow-when-any-line-is-landing": ("unsafe", (MP, "      *) return 1 ;;\n", "      *) ;;\n"), "scn_mixed_refusals_keep_the_copy", "every-line rule"),
    "pane-exempts-any-process": (
        "unsafe",
        (TH, '    if classify_process_name(comm) != "shell":\n        return False\n', "    if False:\n        return False\n"),
        "scn_pane_agent_left_running_keeps_the_copy",
        "shell-only pane exemption",
    ),
    "pane-exempts-busy-shell": ("unsafe", (TH, "        if pp_i == pid:\n            return False\n", "        if False:\n            return False\n"), "scn_pane_busy_shell_keeps_the_copy", "idle-shell-only pane exemption"),
    "pane-exempts-any-shell": ("unsafe", (TH, "        if cur == pane_pid:\n            return True\n", "        if True:\n            return True\n"), "scn_stray_shell_keeps_the_copy", "pane-ancestry pane exemption"),
    "independent-clone-proved-as-linked": ("unsafe", (MP, '  if fm_task_copy_same_repository "$1" "$2"; then\n', "  if true; then\n"), "scn_independent_clone_side_branch_and_stash_is_kept", "full proof of an independent clone"),
    "independent-clone-branches-ignored": ("unsafe", _SCOPE_ALL, "scn_independent_clone_side_branch_is_kept", "every-local-branch proof of an independent clone"),
    "independent-clone-pushed-branch-ignored": ("unsafe", _SCOPE_ALL, "scn_nested_clone_pushed_unmerged_branch_keeps_the_slot", "every-local-branch proof of an independent clone, pushed branch"),
    "independent-clone-stashes-filtered": ("unsafe", _STASH_ALL, "scn_independent_clone_side_stash_is_kept", "every-stash proof of an independent clone"),
    "own-branch-stash-ignored": ("unsafe", _STASH_OWN, "scn_linked_slot_own_branch_stash_is_kept", "own-branch stash proof"),
    "detached-copy-ignores-stashes": (
        "unsafe",
        (GP, '        if not branch or not name or name == "(no branch)" or name == branch:\n            count += 1\n', "        if not name:\n            count += 1\n"),
        "scn_linked_detached_slot_keeps_every_stash",
        "detached-copy stash proof",
    ),
    "linked-own-unlanded-ignored": ("unsafe", _LANDED, "scn_linked_slot_own_unpushed_commit_is_kept", "own landed-commit proof in a linked slot"),
    "pushed-follow-up-counts-as-landed": (
        "unsafe",
        (GP, "        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):\n", '        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip) or not subprocess.run(["git", "-C", str(copy_root), "rev-list", "-n", "1", tip, "--not", "--remotes"], stdin=subprocess.DEVNULL, capture_output=True, check=False).stdout.strip():\n'),
        "scn_pushed_but_unmerged_copy_is_kept",
        "a remote branch is no landing proof",
    ),
    "nested-pushed-head-counts-as-landed": (
        "unsafe",
        (GP, "        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):\n", '        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip) or not subprocess.run(["git", "-C", str(copy_root), "rev-list", "-n", "1", tip, "--not", "--remotes"], stdin=subprocess.DEVNULL, capture_output=True, check=False).stdout.strip():\n'),
        "scn_nested_clone_pushed_unmerged_head_keeps_the_slot",
        "a remote branch is no landing proof for a nested HEAD",
    ),
    "nested-pushed-branch-counts-as-landed": (
        "unsafe",
        (GP, "        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):\n", '        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip) or not subprocess.run(["git", "-C", str(copy_root), "rev-list", "-n", "1", tip, "--not", "--remotes"], stdin=subprocess.DEVNULL, capture_output=True, check=False).stdout.strip():\n'),
        "scn_nested_clone_pushed_unmerged_branch_keeps_the_slot",
        "a remote branch is no landing proof for a nested branch",
    ),
    "non-github-guard-removed": ("unsafe", (MP, '  if [[ ! "$R_PR" =~ ^https://github[.]com/[^/]+/[^/]+/pull/[0-9]+$ ]]; then\n', "  if false; then\n"), "scn_enterprise_pr_keeps_the_copy", "github.com-only guard"),
    "non-github-guard-removed-forgejo": ("unsafe", (MP, '  if [[ ! "$R_PR" =~ ^https://github[.]com/[^/]+/[^/]+/pull/[0-9]+$ ]]; then\n', "  if false; then\n"), "scn_forgejo_pr_keeps_the_copy", "github.com-only guard (Forgejo)"),
    "fetch-back-in-the-lock": ("unsafe", (MP, '  if ! prove_all "$real" "$pr_number" nofetch; then\n', '  if ! prove_all "$real" "$pr_number"; then\n'), "scn_hung_remote_never_holds_the_project_lock", "no-fetch re-proof under the locks"),
    "nested-fetch-back-in-the-lock": ("unsafe", (MP, '  prove_nested_git "$mode" || { record_verdict "$real"; return 1; }\n', '  prove_nested_git fetch || { record_verdict "$real"; return 1; }\n'), "scn_hung_remote_never_holds_the_project_lock", "no-fetch nested re-proof under the locks"),
    "bare-pane-shell-exempt": ("unsafe", (TH, "    cur = parent.get(pid, 0)\n", "    cur = pid\n"), "scn_bare_pane_shell_keeps_the_copy", "strict-descendant rule"),
    "pane-shell-cwd-not-required": ("unsafe", (TH, "    if not _cwd_inside(_pid_cwd(pid), copy_real):\n        return False\n", "    if False:\n        return False\n"), "scn_pane_shell_working_elsewhere_keeps_the_copy", "pane-shell working-directory proof"),
    "sigkill-instead-of-sighup": ("unsafe", _SIGHUP, "scn_stubborn_pane_shell_keeps_the_copy", "SIGHUP-only rule"),
    "no-stop-confirmation": ("unsafe", (MP, '    if [ "$WORKER_STOPPED" != 1 ]; then\n', "    if false; then\n"), "scn_unconfirmed_stop_leaves_the_pane_shell", "agent-stopped proof"),
    "exit-accepted-outside-the-prune": ("unsafe", _EXIT_GATE, "scn_deliberately_exited_worker_reads_as_stopped_only_for_the_prune", "merge-prune-only rule"),
    "exit-accepted-without-marker": ("unsafe", (IR, '  [ -f "$1/$2.control-exit" ] && [ ! -L "$1/$2.control-exit" ] || return 1\n', "  :\n"), "scn_deliberately_exited_worker_reads_as_stopped_only_for_the_prune", "deliberate-exit marker rule"),
    "exit-accepted-with-a-busy-record": ("unsafe", (IR, '  [ "$(fm_busy_record_read "$1" "$2")" = missing ] || return 1\n', "  :\n"), "scn_deliberately_exited_worker_reads_as_stopped_only_for_the_prune", "retired-busy-record rule"),
    "exit-marker-lifts-a-busy-verdict": (
        "unsafe",
        (IR, '    && { [ "${busy%% *}" = busy ] || ! fm_idle_reap_exited_by_control "$state" "$id"; }; then\n', '    && ! fm_idle_reap_exited_by_control "$state" "$id"; then\n'),
        "scn_busy_worker_with_an_old_exit_marker_is_not_reapable",
        "never lifting a positive busy verdict",
    ),
    "exit-accepted-with-a-live-pane-agent": (
        "unsafe",
        (IR, '  out=$(python3 "$FM_IDLE_REAP_LIB_DIR/fm_workspace_custody.py" pane-agent-gone --lines --meta "$1/$2.meta" 2>/dev/null) || return 1\n', '  out="gone"$\'\\n\\n\'"END_FRAME:2"\n'),
        "scn_relaunched_agent_with_an_old_exit_marker_is_kept",
        "positive proof that no agent is left in the pane",
    ),
    "pane-accepts-any-process": ("unsafe", (TH, '        if classify_process(comm, argv0, args) != "shell":\n            return False\n', "        if False:\n            return False\n"), "scn_deliberately_exited_worker_reads_as_stopped_only_for_the_prune", "accepting only shells in the pane"),
    "exit-accepted-with-an-unreadable-pane": ("unsafe", (TH, "    if pane_pid is None or pane_pid <= 1:\n        return False\n", "    if pane_pid is None or pane_pid <= 1:\n        return True\n"), "scn_deliberately_exited_worker_reads_as_stopped_only_for_the_prune", "failing closed on a pane that cannot be read"),
    "partial-process-table-is-accepted": (
        "unsafe",
        (TH, "    if proc.returncode != 0 or not proc.stdout.strip():\n        return None\n", "    if False:\n        return None\n"),
        "scn_partial_process_table_proves_no_agent_gone",
        "a partly read process table",
    ),
    "failed-wake-is-sent": (
        "unsafe",
        (MP, '  if fm_wake_append check "merge-prune:$ID" "$1"; then\n', '  fm_wake_append check "merge-prune:$ID" "$1" || true\n  if true; then\n'),
        "scn_failed_wake_append_is_not_recorded_as_sent",
        "recording a wake as sent only when appended",
    ),
    "no-second-classification": (
        "unsafe",
        (MP, '  if ! reapable; then\n    fm_project_lock_release "$plock" || true\n', '  if false; then\n    fm_project_lock_release "$plock" || true\n'),
        "scn_worker_steered_after_the_first_verdict",
        "second idle classification under the project lock",
    ),
    "no-second-classification-busy": (
        "unsafe",
        (MP, '  if ! reapable; then\n    fm_project_lock_release "$plock" || true\n', '  if false; then\n    fm_project_lock_release "$plock" || true\n'),
        "scn_worker_busy_after_the_first_verdict",
        "second idle classification under the project lock (busy)",
    ),
    "no-slot-owner-check": ("unsafe", (MP, "    mine|absent) ;;\n", "    mine|absent|other) ;;\n"), "scn_reassigned_slot_is_never_destroyed", "slot-owner re-read"),
    "no-project-lock": ("unsafe", (MP, '  fm_project_lock_try "$plock" "merge-prune $ID" >/dev/null 2>&1 || rc=$?\n', "  :\n"), "scn_project_lock_busy_backs_off", "project lock"),
    "returned-lease-not-read": ("unsafe", (MP, '  case "$FM_TASK_COPY_SLOT_STATE" in\n', "  case unleased in\n"), "scn_slot_teardown_keeps_leased_is_left_alone", "lease proof of a returned slot"),
    "unread-lease-is-kept": ("unsafe", (MP, '  if [ "$RETURNED_STATE" = kept ]; then\n', "  if true; then\n"), "scn_unread_lease_after_teardown_retries_quietly", "a lease read that failed after teardown"),
    "returned-lease-not-reread": ("unsafe", (MP, '  if returned_slot "$copy" "$project"; then\n', "  if RETURNED_REAL=$copy; then\n"), "scn_returned_copy_leased_again_before_the_retry_is_left", "lease re-read under the project lock"),
    "returned-ignored-not-proved": ("unsafe", (MP, '  preserve_all "$real" "$dest" || return 1\n', "  :\n"), "scn_returned_copy_with_unique_ignored_file_is_kept", "ignored-file proof of a returned copy"),
    "returned-records-not-preserved": ("unsafe", (MP, '  preserve_all "$real" "$dest" || return 1\n', "  :\n"), "scn_returned_copy_preserves_bug_evidence_first", "preserve-list copy of a returned copy"),
    "no-project-lock-for-the-returned-copy": ("unsafe", (MP, '  if ! fm_project_lock_try "$plock" "merge-prune $ID" >/dev/null 2>&1; then\n', "  if false; then\n"), "scn_project_lock_busy_backs_off_for_the_returned_copy", "project lock for the returned copy"),
    "intent-expiry-not-checked": ("unsafe", (HY, "        if expires.astimezone(datetime.timezone.utc) <= ref_now:\n", "        if True:\n"), "scn_unspent_intent_is_kept", "expiry check of a CommitIntent"),
    "intent-artifact-type-not-checked": ("unsafe", (HY, '        if not isinstance(doc, dict) or doc.get("artifacttype") != "CommitIntent":\n', "        if not isinstance(doc, dict):\n"), "scn_invalid_intent_is_kept", "artifact-type check of a CommitIntent"),
    "intent-timezone-not-required": ("unsafe", (HY, "        if expires.tzinfo is None:\n            return False, \"\"\n", "        pass\n"), "scn_invalid_intent_is_kept", "timezone requirement of a CommitIntent expiry"),
    "intent-symlink-followed": ("unsafe", (SI, '    flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)\n', "    flags = os.O_RDONLY | os.O_NONBLOCK\n"), "scn_symlinked_intent_is_refused_by_the_predicate", "no-follow open of a CommitIntent"),
    "intent-non-regular-file-read": ("unsafe", (SI, "        if not stat.S_ISREG(st.st_mode):\n", "        if False:\n"), "scn_fifo_intent_is_refused_by_the_predicate", "regular-file check of a CommitIntent"),
    "intent-branch-compared-by-prefix": ("unsafe", (HY, '        if task_branch and doc["branch"] == task_branch:\n', '        if task_branch and doc["branch"].startswith(task_branch):\n'), "scn_unspent_intent_is_kept", "exact branch comparison of a CommitIntent"),
    "intent-list-and-path-not-validated": (
        "unsafe",
        (
            HY,
            '        for key in ("owned_paths", "validators"):\n            val = doc.get(key)\n            if not isinstance(val, list) or not val or not all(isinstance(x, str) and x.strip() for x in val):\n                return False, ""\n        for item in doc["owned_paths"]:\n            rel = item.strip()\n            if rel.startswith("./"):\n                rel = rel[2:]\n            pure = PurePosixPath(rel)\n            if pure.is_absolute() or ".." in pure.parts or pure.as_posix() in ("", "."):\n                return False, ""\n',
            '        for key in ("owned_paths", "validators"):\n            val = doc.get(key)\n            if not isinstance(val, list) or not all(isinstance(x, str) for x in val):\n                return False, ""\n',
        ),
        "scn_invalid_intent_is_kept",
        "non-empty list, non-blank item and repo-relative path checks of a CommitIntent",
    ),
    "intent-shape-not-validated": ("unsafe", (HY, '            if not isinstance(val, str) or not val.strip():\n                return False, ""\n', '            if False:\n                return False, ""\n'), "scn_invalid_intent_is_kept", "string-field checks of a CommitIntent"),
    "intent-allowance-for-any-claude-name": (
        "unsafe",
        (HY, '    if rel == ".claude/commit-intent.json":\n        spent, why = check_commit_intent_spent(full, task_branch)\n', '    if rel.startswith(".claude/commit-intent.json"):\n        return True, ""\n        spent, why = check_commit_intent_spent(full, task_branch)\n'),
        "scn_lookalike_intent_paths_are_kept",
        "exact-path rule of the CommitIntent allowance",
    ),
    "intent-python-version-not-checked": (
        "unsafe",
        (HY, '    if tuple(sys.version_info[:2]) < (3, 11):\n        return False, "the prune\'s python3 is older than 3.11, so it does not judge the expiry"\n', '    if False:\n        return False, "the prune\'s python3 is older than 3.11, so it does not judge the expiry"\n'),
        "scn_older_python_keeps_an_expired_intent",
        "python3 version check before the CommitIntent expiry is judged",
    ),
    "wake-every-time": ("unsafe", (MP, '  [ "$R_WAKE" = 0 ] || return 0\n', "  :\n"), "scn_changed_file_is_kept", "one-wake rule"),
    "intent-date-form-restricted": (
        "over",
        (HY, '        expires = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))\n', '        expires = datetime.datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%S%z")\n'),
        "scn_spent_intent_alternate_date_forms_are_removed",
        "reader-parity date parsing of a CommitIntent expiry",
    ),
    "intent-date-form-restricted-parity": (
        "over",
        (HY, '        expires = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))\n', '        expires = datetime.datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%S%z")\n'),
        "scn_commit_intent_expiry_parity_with_the_owner_reader",
        "two-way parity with the owner reader",
    ),
    "intent-allowance-removed": ("over", _INTENT_SPENT, "scn_spent_intent_is_removed_by_the_fallback", "spent-intent allowance"),
    "intent-allowance-removed-for-a-returned-slot": ("over", _INTENT_SPENT, "scn_spent_intent_is_removed_with_a_returned_slot", "spent-intent allowance for a returned slot"),
    "intent-branch-rule-removed": ("over", _INTENT_BRANCH, "scn_intent_naming_the_task_branch_is_removed_with_a_returned_slot", "naming-the-task-branch rule"),
    "intent-branch-not-saved-in-the-prune-record": (
        "over",
        (MP, '"$R_PR" "$R_ATTEMPTS" "$R_NEXT" "$R_STATE" "$(clean_detail "$R_REASON")" "$R_WAKE" "$(clean_detail "$R_COPY")" "$R_ARMED" "$(clean_detail "$R_PROJECT")" "$R_RETURNED" "$(clean_detail "$R_BRANCH")" > "$tmp" \\\n', '"$R_PR" "$R_ATTEMPTS" "$R_NEXT" "$R_STATE" "$(clean_detail "$R_REASON")" "$R_WAKE" "$(clean_detail "$R_COPY")" "$R_ARMED" "$(clean_detail "$R_PROJECT")" "$R_RETURNED" "" > "$tmp" \\\n'),
        "scn_intent_naming_the_task_branch_is_removed_after_the_task_record_is_gone",
        "task branch kept in the prune record",
    ),
    "intent-branch-not-handed-to-the-proof": ("over", (MP, '--task-branch "${R_BRANCH:-}" 2>/dev/null', '--task-branch "" 2>/dev/null'), "scn_intent_naming_the_task_branch_is_removed_with_a_returned_slot", "task branch handed to the proof"),
    "no-scratch-names": ("over", _SCRATCH, "scn_scratch_copy_is_removed", "scratch patterns"),
    "no-claude-scratch": ("over", _CLAUDE_SCRATCH, "scn_scratch_copy_is_removed", ".claude hook-file rule"),
    "no-tac-scratch": ("over", _TAC_SCRATCH, "scn_scratch_copy_is_removed", ".tac scratch rule"),
    "nested-clone-line-counts": ("over", (GP, '            ignored_nested_lines.add(f"?? {rel_n}/")\n', "            pass\n"), "scn_unignored_nested_clone_goes_with_the_slot", "skipping a nested copy's untracked directory"),
    "unignored-nested-clone-left-for-the-destroy": ("over", (MP, '  if ! fm_mp_remove_unignored_nested "$real"; then\n', "  if false; then\n"), "scn_unignored_nested_clone_goes_with_the_slot", "removing an unignored nested clone before the destroy"),
    "unignored-nested-worktree-left-for-the-destroy": ("over", (TH, '                    ["git", f"--git-dir={cm.stdout.strip()}", "worktree", "remove", str(n_path)],\n', '                    ["git", "rev-parse"],\n'), "scn_unignored_nested_worktree_goes_with_the_slot", "removing an unignored nested linked worktree before the destroy"),
    "no-conformance-manifest-scratch": ("over", _MANIFEST, "scn_ignored_entries_get_teardowns_verdict", "conformance manifest rule"),
    "scratch-list-drops-a-name-teardown-has": ("over", _SCRATCH_DROP, "scn_ignored_entries_get_teardowns_verdict", "scratch list kept equal to teardown's"),
    "empty-head-always-compared": ("over", (GP, "                with_head = False\n", "                pass\n"), "scn_empty_nested_repo_goes_with_the_slot", "dropping an unborn HEAD from the compared refs"),
    "data-and-state-not-opened": ("over", _OPEN_DATA, "scn_copy_with_only_tooling_files_is_removed", "opening data and state one level at a time"),
    "tracked-data-children-always-unique": ("over", (HY, "        if from_opened:\n", "        if True:\n"), "scn_tracked_data_and_state_children_get_the_base_rules", "base rules for entries listed one by one under a tracked data and state"),
    "tooling-paths-never-scratch": ("over", _TOOLING_FILE, "scn_copy_with_only_tooling_files_is_removed", "the exact tooling file paths"),
    "omp-watch-children-never-scratch": (
        "over",
        (HY, '    if rel_path.startswith("state/extensions/omp-primary-watch/"):\n        return omp_watch.is_dir() and not omp_watch.is_symlink()\n', '    if rel_path.startswith("state/extensions/omp-primary-watch/"):\n        return False\n'),
        "scn_omp_watch_extension_must_be_a_directory",
        "children of the omp-primary-watch extension",
    ),
    "wholly-ignored-tac-not-opened": ("over", _OPEN_TAC, "scn_wholly_ignored_tac_caches_are_the_named_exception", "opening a wholly ignored .tac/ one level at a time"),
    "no-preserve-list": (
        "over",
        (HY, '    if rel in (".claude/bug-evidence", ".claude/channel-outbox") or rel.startswith(\n        (".claude/bug-evidence/", ".claude/channel-outbox/")\n    ):\n', '    if rel == ".claude/NEVER-MATCHES":\n'),
        "scn_scratch_copy_is_removed",
        "preserve list",
    ),
    "pane-agent-not-exempt": ("over", (TH, '        if classify_process(comm, argv0, args) != "agent":\n            continue\n', '        if True:\n            continue\n'), "scn_pane_agent_does_not_block_teardown", "worker-agent exemption before teardown"),
    "pane-shell-not-exempt": ("over", (TH, "        if pane_shell is None and is_idle_pane_shell(pid, pane_pid, copy_real):\n", "        if False:\n"), "scn_lingering_pane_shell_on_tmux", "pane-shell exemption"),
    "nofetch-forgets-pr-head": ("over", (GP, '    pr_sha = cached_pr_head if not fetch else ""\n', '    pr_sha = ""\n'), "scn_pr_head_alone_proves_a_commit_the_default_branch_lacks", "reuse of the merged PR head"),
    "linked-slot-stashes-all-count": (
        "over",
        (GP, '        if scope == "all":\n            count += 1\n            continue\n', '        if True:\n            count += 1\n            continue\n'),
        "scn_linked_slot_ignores_other_tasks_work",
        "own-work-only stash proof (every stash counts)",
    ),
    "other-branches-count-again": ("over", (GP, '    if scope == "all":\n        refs = subprocess.run(', '    if True:\n        refs = subprocess.run('), "scn_linked_slot_ignores_other_tasks_work", "own-work-only branch proof"),
    "other-branch-stash-counts": ("over", (GP, '        if not branch or not name or name == "(no branch)" or name == branch:\n            count += 1\n', "        if True:\n            count += 1\n"), "scn_linked_slot_ignores_other_tasks_work", "own-work-only stash proof"),
    "pane-shell-never-signaled": ("over", (TH, "        os.kill(shell_pid, signal.SIGHUP)\n", "        return True\n"), "scn_lingering_pane_shell_on_herdr", "SIGHUP step"),
    "exit-never-accepted": ("over", (IR, '  [ "${FM_IDLE_REAP_MERGE_PRUNE:-0}" = 1 ] || return 1\n', "  return 1\n"), "scn_deliberately_exited_worker_reads_as_stopped_only_for_the_prune", "stopped-worker acceptance"),
    "empty-checksums-fail": (
        "over",
        (HY, '    except (OSError, SafeIOError) as exc:\n        return False, str(exc)\n    return True, ""\n', '    except (OSError, SafeIOError) as exc:\n        return False, str(exc)\n    if not sums_lines:\n        return False, "empty checksum manifest"\n    return True, ""\n'),
        "scn_empty_preserve_paths_do_not_keep_the_copy",
        "empty-manifest rule",
    ),
    "long-reason-relogs": ("over", (MP, '  [ "$R_STATE" = retained ] && [ "$R_REASON" = "$(clean_detail "$reason")" ] && changed=0\n', '  [ "$R_STATE" = retained ] && [ "$R_REASON" = "$reason" ] && changed=0\n'), "scn_long_reason_is_logged_once", "saved-reason comparison"),
    "ship-not-landed-not-allowed": ("over", (MP, '      "REFUSED: the ship deliverable is not landed; a pushed branch alone is not completion.") seen=1 ;;\n', '      "REFUSED: never") seen=1 ;;\n'), "scn_ship_not_landed_is_settled", "ship-deliverable landing refusal"),
    "closeout-foreign-not-allowed": (
        "over",
        (MP, '      "REFUSED: Vernant\'s closeout driver did not release foreign copy "*" (exit "*"): "*"exact tree not covered"*) seen=1 ;;\n', '      "REFUSED: never") seen=1 ;;\n'),
        "scn_landing_refusal_via_closeout_foreign",
        "foreign-copy closeout refusal",
    ),
    "closeout-own-not-allowed": (
        "over",
        (MP, '      "REFUSED: Vernant\'s closeout driver did not release own nested copy "*" (exit "*"): "*"exact tree not covered"*) seen=1 ;;\n', '      "REFUSED: never") seen=1 ;;\n'),
        "scn_closeout_own_is_settled",
        "own-nested-copy closeout refusal",
    ),
    "no-checksums": ("over", (HY, "        sums.append((digest, src.relative_to(copy_root).as_posix()))\n", "        pass\n"), "scn_scratch_copy_is_removed", "checksum manifest"),
    "indexer-counts-as-use": ("over", (TH, "        if _is_spotlight_indexer(pid):\n            continue\n", "        if False:\n            continue\n"), "scn_search_indexer_does_not_keep_the_copy", "search-indexer exemption"),
    "landed-proof-needs-the-pr-head": ("over", (GP, "        if pr_sha and subprocess.run(\n", "        if False and subprocess.run(\n"), "scn_pr_head_alone_proves_a_commit_the_default_branch_lacks", "merged-PR-head landing rule"),
    "landed-proof-needs-the-default-branch": ("over", (GP, "        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):\n", "        if False:\n"), "scn_squash_merged_copy_after_the_default_branch_moved_on", "default-branch content landing rule"),
    "nested-landed-proof-needs-the-default-branch": ("over", (GP, "        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):\n", "        if False:\n"), "scn_nested_clone_commit_with_landed_content_goes_with_the_slot", "default-branch content landing rule for a nested copy"),
    "probe-error-on-silent-exit-1": ("over", (TH, "    if proc.returncode > 1 or err_first:\n", "    if proc.returncode != 0 or err_first:\n"), "scn_failed_process_probe_keeps_the_copy", "silent exit 1 means nothing is open"),
    "every-claim-is-another-home": (
        "over",
        (MP, '  if [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] && ! same_home "$FM_TREEHOUSE_SLOT_OWNER_HOME"; then\n', '  if [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ]; then\n'),
        "scn_scratch_copy_is_removed",
        "own-home slot claim",
    ),
    "clone-under-claude-worktrees-kept": ("over", (HY, '        if os.path.lexists(str(full / ".git")):\n            return True, ""\n', '        if False:\n            return True, ""\n'), "scn_unique_data_under_claude_or_opencode_is_kept", "clone under .claude/worktrees"),
    "nested-never-passes": ("over", (MP, '    fm_mp_prove_git "$n" "" "$1" "$(proof_scope "$n" "$project")" || return 1\n', "    false || return 1\n"), "scn_clean_nested_copy_goes_with_the_slot", "nested-copy removal"),
}

UNSAFE = [name for name, value in CONTROLS.items() if value[0] == "unsafe"]
OVER = [name for name, value in CONTROLS.items() if value[0] == "over"]
