#!/usr/bin/python3 -IB
"""Confined read-only candidate archive export and eval suite runner."""
def _export_readonly_git_archive(repo_dir, head_sha, dest_dir):
    dest_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    arch = subprocess.run(
        ["git", "-C", str(repo_dir), "archive", "--format=tar", head_sha],
        capture_output=True, check=False, env=clean_git_env(),
    )
    if arch.returncode != 0:
        return f"git archive failed for {head_sha}"
    ext = subprocess.run(["tar", "-xf", "-", "-C", str(dest_dir)], input=arch.stdout, capture_output=True, check=False)
    if ext.returncode != 0:
        return "tar extract failed for git archive"
    for root_p, dirs, files in os.walk(str(dest_dir), followlinks=False):
        for fn in files:
            fp = Path(root_p) / fn
            if not fp.is_symlink():
                os.chmod(fp, 0o444)
        for dn in dirs:
            dp = Path(root_p) / dn
            if not dp.is_symlink():
                os.chmod(dp, 0o555)
    os.chmod(dest_dir, 0o555)
    return None


def _run_confined_candidate(cmd_str, sandbox_in, sandbox_out, source_dir, deny_paths, env_extra):
    sb_profile = sandbox_in.parent / "candidate.sb"
    argv = ["/bin/bash", "-c", cmd_str]
    if sys.platform == "darwin":
        if not os.path.exists("/usr/bin/sandbox-exec"):
            return None, "Darwin sandbox-exec unavailable for Row 2 candidate confinement"

        def _sb_rx(pat):
            return "(regex #" + json.dumps(pat, ensure_ascii=False).replace("\\\\", "\\") + ")"

        rules = [
            "(version 1)",
            "(allow default)",
            "(deny network-outbound)",
            "(deny file-write* (subpath \"/\"))",
            f"(allow file-write* (literal \"/dev/null\") (subpath {json.dumps(os.path.abspath(str(sandbox_out)))}) (subpath {json.dumps(os.path.realpath(str(sandbox_out)))}))",
        ]
        for dp in deny_paths:
            if not dp:
                continue
            for dp_form in dict.fromkeys([os.path.abspath(str(dp)), os.path.realpath(str(dp))]):
                rules.append(f"(deny file-read* (subpath {json.dumps(dp_form)}))")
                dp_p = Path(dp_form)
                if dp_p.name and dp_p.parent != dp_p:
                    ci_tail = "".join(f"[{c.lower()}{c.upper()}]" if c.isalpha() else re.escape(c) for c in dp_p.name)
                    rules.append("(deny file-read* " + _sb_rx("^" + re.escape(str(dp_p.parent)) + "/" + ci_tail + r"(/.*)?$") + ")")
        sb_profile.write_text("\n".join(rules) + "\n", encoding="utf-8")
        run_cmd = ["/usr/bin/sandbox-exec", "-f", str(sb_profile), *argv]
    elif sys.platform.startswith("linux"):
        if not shutil.which("bwrap"):
            return None, "bwrap unavailable on Linux for Row 2 candidate confinement"
        run_cmd = [
            "bwrap", "--unshare-net", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
            "--bind", str(sandbox_out), str(sandbox_out),
        ]
        norm_denies = []
        for dp in deny_paths:
            if not dp:
                continue
            for dp_form in dict.fromkeys([os.path.abspath(str(dp)), os.path.realpath(str(dp))]):
                if os.path.exists(dp_form) and dp_form not in norm_denies:
                    norm_denies.append(dp_form)
        norm_denies.sort(key=lambda p: (len(Path(p).parts), p))
        mounted_denies = []
        for dp_form in norm_denies:
            if any(dp_form == m or dp_form.startswith(m.rstrip("/") + "/") for m in mounted_denies):
                continue
            mounted_denies.append(dp_form)
            run_cmd.extend(["--tmpfs", dp_form])
        run_cmd.extend(argv)
    else:
        return None, f"unsupported platform {sys.platform} for Row 2 candidate confinement"

    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "PYTHONDONTWRITEBYTECODE": "1",
        "FM_EVAL_INPUT_DIR": str(sandbox_in),
        "FM_EVAL_OUTPUT_DIR": str(sandbox_out),
        "FM_EVAL_SOURCE_DIR": str(source_dir),
        **env_extra,
    }
    proc = subprocess.run(run_cmd, cwd=str(source_dir), env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    return proc, None


def run_eval_suite(args):
    """Privilege-separated Row 2 eval runner: confined candidate execution + supervisor custody scoring and receipt minting."""
    _load_extended_stdlib()
    task_id = args.task_id
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    state_dir = Path(args.state_dir) if args.state_dir else (record_dir.parent.parent / "state")
    config_dir = Path(args.config_dir) if args.config_dir else (state_dir.parent / "config")

    sup_err = _ensure_unconfined_supervisor(state_dir, task_id)
    if sup_err:
        return {"ok": False, "reason": sup_err}
    hd = git_run(repo_dir, "rev-parse", "--verify", f"{args.head}^{{commit}}")
    if hd.returncode != 0:
        return {"ok": False, "reason": f"head {args.head} unreachable"}
    head_sha = hd.stdout.strip()
    head_tree = git_run(repo_dir, "rev-parse", "--verify", f"{head_sha}^{{tree}}").stdout.strip()

    ep_bytes, _ = read_regular_file(record_dir / "eval-plan.json")
    ep_sha = hashlib.sha256(ep_bytes).hexdigest()
    eval_plan = strict_json_loads(ep_bytes.decode("utf-8"))
    ep_sh, _ = read_regular_file(record_dir / "eval-plan.sha256")
    if ep_sh.decode("utf-8").split()[0].lower() != ep_sha:
        return {"ok": False, "reason": "eval-plan.sha256 mismatch"}

    seal_path = state_dir / f"{task_id}.pre-code-seal.json"
    if not os.path.lexists(str(seal_path)):
        return {"ok": False, "reason": "pre-code seal required before run-eval"}
    seal_obj = strict_json_loads(read_regular_file(seal_path)[0].decode("utf-8"))
    if seal_obj.get("eval_plan_sha256") != ep_sha:
        return {"ok": False, "reason": "eval-plan.json diverges from supervisor pre-code seal"}

    custody_root = Path(args.eval_custody_dir) if args.eval_custody_dir else (config_dir / "eval-custody")
    cinfo, cerr = _load_eval_custody(custody_root, eval_plan["eval_id"], repo_dir, record_dir, head_sha)
    if cerr:
        return {"ok": False, "reason": cerr}
    dig = cinfo["digests"]
    for k in ("held_out_digest", "answer_key_sha256", "rubric_sha256", "calibration_digest"):
        if eval_plan.get(k) != dig[k] or seal_obj.get(k) != dig[k]:
            return {"ok": False, "reason": f"eval custody {k} mismatch against plan or seal"}

    pinned_sha, perr = _load_pinned_checker_sha(config_dir, args.eval_checker_sha256, seal_obj)
    if perr:
        return {"ok": False, "reason": perr}
    checker_path, _, chk_err = _resolve_protected_eval_checker(repo_dir, record_dir, expected_sha=pinned_sha)
    if chk_err:
        return {"ok": False, "reason": chk_err}

    run_id = args.run_id or f"eval-run-{secrets.token_hex(6)}"
    cfg_id = args.config_id or eval_plan.get("expected_config") or "default"
    work_root = Path(tempfile.mkdtemp(prefix=f"fm-eval-run-{task_id}-"))
    source_dir = work_root / "source"
    sandbox_in = work_root / "sandbox-in"
    sandbox_out = work_root / "sandbox-out"
    sandbox_in.mkdir(parents=True, mode=0o755)
    sandbox_out.mkdir(parents=True, mode=0o700)

    try:
        arch_err = _export_readonly_git_archive(repo_dir, head_sha, source_dir)
        if arch_err:
            return {"ok": False, "reason": arch_err}
        strip_keys = {"expected", "answer", "ground_truth", "label", "rubric"}
        unlabeled_cases = []
        for raw_ln in cinfo["raws"]["held_out_digest"].decode("utf-8").splitlines():
            if not raw_ln.strip():
                continue
            obj = strict_json_loads(raw_ln)
            unlabeled_cases.append({k: v for k, v in obj.items() if k not in strip_keys})
        (sandbox_in / "held-out-prompts.jsonl").write_text(
            "".join(json.dumps(c) + "\n" for c in unlabeled_cases), encoding="utf-8"
        )
        os.chmod(sandbox_in / "held-out-prompts.jsonl", 0o444)

        answer_key = strict_json_loads(cinfo["raws"]["answer_key_sha256"].decode("utf-8"))
        cal_cfg = answer_key.get("calibration") or {}
        cal_inputs = []
        cdir = cinfo["dir"] / "calibration"
        for cname in sorted(os.listdir(str(cdir))):
            cp = cdir / cname
            if cp.is_file() and cname.endswith((".json", ".jsonl")):
                txt = read_regular_file(cp)[0].decode("utf-8")
                if cname.endswith(".jsonl"):
                    for ln in txt.splitlines():
                        if ln.strip():
                            row = strict_json_loads(ln)
                            cal_inputs.append({k: v for k, v in row.items() if k not in strip_keys})
        (sandbox_in / "calibration-inputs.jsonl").write_text(
            "".join(json.dumps(c) + "\n" for c in cal_inputs), encoding="utf-8"
        )
        os.chmod(sandbox_in / "calibration-inputs.jsonl", 0o444)

        deny_paths = [custody_root, state_dir, record_dir, record_dir.parent if record_dir.parent.name == "data" else None]
        proc, sb_err = _run_confined_candidate(
            args.candidate_cmd, sandbox_in, sandbox_out, source_dir, deny_paths,
            {"FM_EVAL_REVISION": head_sha, "FM_EVAL_CONFIG": cfg_id, "FM_EVAL_EVAL_ID": eval_plan["eval_id"]},
        )
        if sb_err:
            return {"ok": False, "reason": sb_err}

        cal_out_path = sandbox_out / "calibration-outputs.json"
        ho_out_path = sandbox_out / "held-out-outputs.json"
        cal_outputs = strict_json_loads(read_regular_file(cal_out_path)[0].decode("utf-8")) if os.path.lexists(str(cal_out_path)) else {}
        ho_outputs = strict_json_loads(read_regular_file(ho_out_path)[0].decode("utf-8")) if os.path.lexists(str(ho_out_path)) else {}

        calibration_result = {}
        cal_ok = proc.returncode == 0
        for scorer in eval_plan["scorers"]:
            sc_cal = cal_cfg.get(scorer) or {}
            sc_got = (cal_outputs.get(scorer) if isinstance(cal_outputs, dict) else {}) or {}
            g_ok = sc_got.get("green_ref") == sc_cal.get("green_ref", "pass") and sc_got.get("green_alt_ref") == sc_cal.get("green_alt_ref", "pass")
            r_ok = sc_got.get("red_ref") == sc_cal.get("red_ref", "reject") and sc_got.get("red_superficial_ref") == sc_cal.get("red_superficial_ref", "reject")
            if not (g_ok and r_ok):
                cal_ok = False
            calibration_result[scorer] = {
                "green_status": "pass" if g_ok else "fail",
                "green_ref": f"{run_id}#{scorer}-green-ref",
                "green_alt_ref": f"{run_id}#{scorer}-green-alt-ref",
                "red_status": "reject" if r_ok else "accept",
                "red_ref": f"{run_id}#{scorer}-red-ref",
                "red_superficial_ref": f"{run_id}#{scorer}-red-superficial-ref",
            }
        neg_expected = answer_key.get("calibration_negative_controls") or []
        neg_got = (cal_outputs.get("negative_controls") if isinstance(cal_outputs, dict) else {}) or {}
        neg_failures = [nc for nc in neg_expected if neg_got.get(nc) != "reject"]
        neg_controls_res = {"ok": not neg_failures and proc.returncode == 0, "checked": len(neg_expected), "failures": neg_failures}

        cases_expected = answer_key.get("cases") or {}
        assigned = len(cases_expected)
        completed, passing, errors = 0, 0, 0
        results = {}
        for cid, exp_obj in cases_expected.items():
            got = ho_outputs.get(cid) if isinstance(ho_outputs, dict) else None
            if proc.returncode != 0 or not isinstance(got, dict) or got.get("error") or got.get("status") == "error":
                errors += 1
                results[cid] = {"status": "fail", "observation": f"candidate error or crash (rc={proc.returncode})", "run_ref": f"{run_id}#{cid}"}
                continue
            completed += 1
            want_verdict = exp_obj.get("expected")
            passed_case = got.get("prediction") == want_verdict
            if passed_case:
                passing += 1
            results[cid] = {
                "status": "pass" if passed_case else "fail",
                "observation": str(got.get("observation") or f"prediction={got.get('prediction')!r}, expected={want_verdict!r}"),
                "run_ref": f"{run_id}#{cid}",
            }

        req_ok = all(results.get(rc_id, {}).get("status") == "pass" for rc_id in eval_plan["required_cases"])
        itt_rate = (passing / assigned) if assigned > 0 else 0.0
        promote_ok = bool(cal_ok and neg_controls_res["ok"] and req_ok and assigned > 0 and itt_rate >= float(eval_plan["min_itt_pass_rate"]))
        receipt_doc = {
            "schema": "fm-eval-runner-receipt.v1",
            "eval_id": eval_plan["eval_id"],
            "plan_sha256": ep_sha,
            "revision": head_sha,
            "surface_tree_sha": head_tree,
            "config": cfg_id,
            "held_out_digest": dig["held_out_digest"],
            "answer_key_sha256": dig["answer_key_sha256"],
            "rubric_sha256": dig["rubric_sha256"],
            "calibration_digest": dig["calibration_digest"],
            "run_id": run_id,
            "exit_status": proc.returncode,
            "stderr_tail": (proc.stderr or "")[-500:],
            "contaminated": False,
            "assigned_runs": assigned,
            "completed_runs": completed,
            "passing_runs": passing,
            "error_runs": errors,
            "decision_verdict": "promote" if promote_ok else "reject",
            "calibration": calibration_result,
            "calibration_negative_controls": neg_controls_res,
            "results": results,
        }
        receipt_dest = state_dir / f"{task_id}.eval-runner-receipt.json"
        _atomic_write_readonly(receipt_dest, (json.dumps(receipt_doc, indent=2, sort_keys=True) + "\n").encode("utf-8"), mode=0o444)
        chk = _run_eval_checker_script(
            checker_path, str(record_dir / "eval-plan.json"), str(receipt_dest),
            "--expect-plan", ep_sha, "--expect-revision", head_sha, "--expect-config", cfg_id,
            "--expect-held-out", dig["held_out_digest"], "--expect-run", run_id,
        )
        return {
            "ok": promote_ok and chk.returncode == 0,
            "receipt_path": str(receipt_dest),
            "run_id": run_id,
            "decision_verdict": receipt_doc["decision_verdict"],
            "checker_exit": chk.returncode,
            "checker_output": (chk.stderr or chk.stdout).strip(),
        }
    finally:
        for root_p, dirs, files in os.walk(str(work_root), followlinks=False):
            for dp in dirs:
                try:
                    os.chmod(Path(root_p) / dp, 0o700)
                except OSError:
                    pass
        shutil.rmtree(work_root, ignore_errors=True)

