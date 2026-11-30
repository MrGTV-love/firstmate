CREATE TABLE repos (
    id             TEXT PRIMARY KEY,
    working_path   TEXT NOT NULL UNIQUE,
    upstream_url   TEXT NOT NULL,
    fork_url       TEXT,
    default_branch TEXT NOT NULL DEFAULT 'main',
    created_at     INTEGER NOT NULL
);
CREATE TABLE runs (
    id                   TEXT PRIMARY KEY,
    repo_id              TEXT NOT NULL REFERENCES repos(id) ON DELETE CASCADE,
    branch               TEXT NOT NULL,
    head_sha                TEXT NOT NULL,
    base_sha                TEXT NOT NULL,
    worktree_dir            TEXT,
    submitted_head_sha      TEXT,
    no_mistakes_version     TEXT,
    no_mistakes_build_sha   TEXT,
    review_approved_head_sha TEXT,
    status                  TEXT NOT NULL DEFAULT 'pending',
    pr_url                  TEXT,
    pr_state                TEXT,
    pr_state_observed_at    INTEGER,
    ci_ready_at             INTEGER,
    ci_ready_no_ci          INTEGER NOT NULL DEFAULT 0,
    last_pushed_sha         TEXT,
    push_target_kind        TEXT,
    push_target_fingerprint TEXT,
    push_ref                TEXT,
    last_pushed_at          INTEGER,
    push_generation         INTEGER,
    push_active             INTEGER NOT NULL DEFAULT 0,
    terminal_head_verified_at INTEGER,
    gates_json              TEXT,
    error                   TEXT,
    awaiting_agent_since INTEGER,
    parked_ms            INTEGER,
    launch_nonce         TEXT,
    launch_validation_generation TEXT,
    launch_intent_digest TEXT,
    launch_receipt_claimed_at INTEGER,
    pr_base_branch       TEXT,
    omit_intent          INTEGER NOT NULL DEFAULT 0,
    pi_profile           TEXT,
    verification_plan    TEXT,
    created_at           INTEGER NOT NULL,
    updated_at           INTEGER NOT NULL
, intent TEXT, intent_source TEXT, intent_session_id TEXT, intent_score REAL, ci_rerun_state TEXT, custody_returned_at INTEGER, recovered_from_run_id TEXT, checkpoint_digest TEXT);
CREATE TABLE step_results (
    id               TEXT PRIMARY KEY,
    run_id           TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
    step_name        TEXT NOT NULL,
    step_order       INTEGER NOT NULL,
    status           TEXT NOT NULL DEFAULT 'pending',
    exit_code        INTEGER,
    duration_ms      INTEGER,
    log_path         TEXT,
    findings_json    TEXT,
    error            TEXT,
    started_at       INTEGER,
    round_started_at INTEGER,
    completed_at     INTEGER,
    last_activity_at INTEGER,
    last_activity    TEXT,
    agent_pid        INTEGER,
    auto_fix_limit              INTEGER,
    ci_fix_attempts             INTEGER NOT NULL DEFAULT 0,
    override_reason             TEXT
, skip_reason TEXT, approval_reason TEXT);
CREATE TABLE step_rounds (
    id                   TEXT PRIMARY KEY,
    step_result_id       TEXT NOT NULL REFERENCES step_results(id) ON DELETE CASCADE,
    round                INTEGER NOT NULL,
    trigger_type         TEXT NOT NULL,
    findings_json        TEXT,
    reviewed_head_sha    TEXT,
    starting_head_sha    TEXT,
    trusted_config_sha   TEXT,
    global_config_yaml   BLOB,
    repo_config_yaml     BLOB,
    user_findings_json   TEXT,
    selected_finding_ids TEXT,
    selection_source     TEXT,
    fix_summary          TEXT,
    repair_published     INTEGER NOT NULL DEFAULT 0,
    duration_ms          INTEGER NOT NULL,
    created_at           INTEGER NOT NULL
);
CREATE INDEX idx_step_results_run_order
    ON step_results (run_id, step_order, id);
CREATE INDEX idx_step_rounds_step_round
    ON step_rounds (step_result_id, round);
CREATE INDEX idx_runs_repo_created
    ON runs (repo_id, created_at, id);
CREATE TABLE agent_invocations (
    id                    TEXT PRIMARY KEY,
    run_id                TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
    step_name             TEXT NOT NULL,
    round                 INTEGER NOT NULL,
    purpose               TEXT NOT NULL,
    agent                 TEXT NOT NULL,
    model                 TEXT,
    model_provider        TEXT,
    session_mode          TEXT NOT NULL,
    session_key           TEXT,
    fallback_reason       TEXT,
    started_at            INTEGER NOT NULL,
    completed_at          INTEGER NOT NULL,
    duration_ms           INTEGER NOT NULL,
    subprocess_wait_ms    INTEGER,
    exit_status           TEXT NOT NULL,
    failure_category      TEXT,
    input_tokens          INTEGER,
    output_tokens         INTEGER,
    cache_read_tokens     INTEGER,
    cache_creation_tokens INTEGER,
    fresh_input_tokens    INTEGER,
    reasoning_tokens      INTEGER,
    delta_input_tokens    INTEGER,
    delta_output_tokens   INTEGER,
    delta_cache_read_tokens INTEGER,
    model_roundtrips      INTEGER,
    tool_calls            INTEGER,
    tool_wait_calls       INTEGER,
    tool_test_lint_calls  INTEGER,
    tool_edit_calls       INTEGER,
    tool_read_calls       INTEGER,
    tool_git_calls        INTEGER,
    tool_other_calls      INTEGER,
    workload_files        INTEGER,
    workload_lines        INTEGER,
    finding_count         INTEGER
);
CREATE INDEX idx_agent_invocations_run_started_id
    ON agent_invocations (run_id, started_at, id);
CREATE TABLE recovery_archives (
    id                 TEXT PRIMARY KEY,
    owner_run_id       TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
    repo_id            TEXT NOT NULL REFERENCES repos(id) ON DELETE CASCADE,
    run_id             TEXT NOT NULL,
    branch             TEXT NOT NULL,
    required_head_sha  TEXT NOT NULL,
    preserved_head_sha TEXT NOT NULL,
    archive_ref        TEXT NOT NULL,
    created_at         INTEGER NOT NULL,
    UNIQUE (owner_run_id, archive_ref)
);
CREATE INDEX idx_recovery_archives_owner_created_id
    ON recovery_archives (owner_run_id, created_at, id);
CREATE TABLE run_agent_sessions (
    run_id     TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
    role       TEXT NOT NULL,
    agent      TEXT NOT NULL,
    session_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (run_id, role)
);
CREATE TABLE run_media_attachments (
    run_id    TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
    path      TEXT NOT NULL,
    digest    TEXT NOT NULL,
    url       TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (run_id, path)
);
CREATE TABLE intent_cache (
    cache_key   TEXT PRIMARY KEY,
    summary     TEXT NOT NULL,
    agent_name  TEXT NOT NULL,
    session_id  TEXT NOT NULL,
    created_at  INTEGER NOT NULL
);
CREATE TABLE review_questions (
    repo_id      TEXT NOT NULL REFERENCES repos(id) ON DELETE CASCADE,
    branch       TEXT NOT NULL,
    question_id  TEXT NOT NULL,
    run_id       TEXT NOT NULL,
    ask_ordinal  INTEGER NOT NULL,
    question     TEXT NOT NULL,
    options_json TEXT,
    file         TEXT,
    line         INTEGER,
    answer       TEXT NOT NULL,
    answered_by  TEXT,
    answered_at  TEXT,
    created_at   INTEGER NOT NULL,
    updated_at   INTEGER NOT NULL,
    PRIMARY KEY (repo_id, branch, question_id, run_id, ask_ordinal)
);
CREATE TABLE uncertified_pipeline_ranges (
    repo_id       TEXT NOT NULL REFERENCES repos(id) ON DELETE CASCADE,
    branch        TEXT NOT NULL,
    from_sha      TEXT NOT NULL,
    to_sha        TEXT NOT NULL,
    source_run_id TEXT NOT NULL,
    created_at    INTEGER NOT NULL,
    PRIMARY KEY (repo_id, branch)
);
CREATE TRIGGER runs_verification_plan_immutable BEFORE UPDATE OF verification_plan ON runs WHEN NEW.verification_plan IS NOT OLD.verification_plan BEGIN SELECT RAISE(ABORT, 'run verification plan is immutable'); END;
CREATE TRIGGER runs_pi_profile_immutable BEFORE UPDATE OF pi_profile ON runs WHEN NEW.pi_profile IS NOT OLD.pi_profile BEGIN SELECT RAISE(ABORT, 'run Pi profile is immutable'); END;
CREATE UNIQUE INDEX idx_runs_repo_branch_launch_nonce ON runs (repo_id, branch, launch_nonce) WHERE launch_nonce IS NOT NULL;
CREATE TRIGGER runs_recovery_origin_immutable BEFORE UPDATE OF recovered_from_run_id ON runs WHEN NEW.recovered_from_run_id IS NOT OLD.recovered_from_run_id BEGIN SELECT RAISE(ABORT, 'run recovery origin is immutable'); END;
CREATE TABLE run_stop_attempts (
		run_id TEXT PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE,
		attempt_id TEXT NOT NULL,
		confirmed_at INTEGER
	);
CREATE TRIGGER runs_stop_forget_reopened
		AFTER UPDATE OF status ON runs
		WHEN OLD.status = 'cancelled' AND NEW.status <> OLD.status
		BEGIN DELETE FROM run_stop_attempts WHERE run_id = NEW.id; END;
CREATE TABLE run_stop_requests (
		run_id TEXT PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE,
		attempt_id TEXT NOT NULL,
		requested_at INTEGER NOT NULL
	);
CREATE TABLE run_closure_identities (
		run_id TEXT PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE,
		markers_json TEXT NOT NULL DEFAULT '[]',
		groups_json TEXT NOT NULL DEFAULT '[]'
	);
