#!/usr/bin/env python3
"""Retire Vernant slot declarations through Vernant's slot_custody entry point.

Usage: fm-slot-manifest-retire.py --project PATH --firstmate-state PATH
       [--state-dir PATH] [--apply]
Report-only by default. Enumerates registered worktrees of --project and queries
`python3 -m scripts.git_management.slot_custody status --json` to report owner
and landing status. --apply retires a record only when its owner has no live
Firstmate task record (state/<owner>.meta), this home's backlog Done entry for
the owner records a PR (read through bin/fm-tasks-axi.sh show), the forge
reports that PR merged from the record's branch, and the slot's HEAD has no
commit outside origin/main; every other record is listed and kept.
When --project lacks scripts/git_management/slot_custody.py, --slot --apply
falls back to legacy scripts/git-stability/retire_slot_manifest.py if present,
and fails closed naming the missing module otherwise; fleet-sweep mode fails
closed when scripts/git_management/slot_custody.py is absent.
For teardown: --slot PATH --owner-id ID --owner-branch BRANCH --prove-to FILE
builds the forge proof before project custody; then --apply --proof-file FILE
runs only the local entry point with that file. Under --apply, a refused or
unattested Vernant retirement exits 1 so teardown preserves the slot branch.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


class Refusal(Exception):
    pass


def run(args, project):
    result = subprocess.run(args, cwd=project, text=True, capture_output=True, check=False)
    if result.returncode:
        raise Refusal(f"command failed: {' '.join(args[:3])}: {result.stderr.strip()}")
    return result.stdout.strip()


def sweep_deny_event(owner=""):
    writer = Path(__file__).resolve().parent / "fm-guard-event.sh"
    subprocess.run([str(writer), "teardown-unlanded", "deny", "--rule", "landed-work",
                    "--task", owner, "--source-ok", "true"],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def owner_meta(state, owner):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", owner):
        raise Refusal("invalid owner identity")
    return state / (owner + ".meta")


def recorded_pr(state, owner):
    meta = owner_meta(state, owner)
    if meta.is_file():
        urls = [line[3:] for line in meta.read_text().splitlines() if line.startswith("pr=")]
        if urls:
            return urls[-1]
    raise Refusal("no Firstmate-recorded PR; landing unproven")


def done_pr(owner):
    show = Path(__file__).resolve().parent / "fm-tasks-axi.sh"
    result = subprocess.run([str(show), "show", owner], text=True, capture_output=True, check=False)
    if result.returncode:
        raise Refusal("no live backlog Done entry for the owner (an entry pruned by done_keep is not readable); record kept; landing unproven")
    fields = {}
    for line in result.stdout.splitlines():
        if line.startswith("  ") and not line.startswith("   ") and ": " in line:
            key, value = line[2:].split(": ", 1)
            fields[key] = json.loads(value) if value.startswith('"') else value
    if fields.get("state") != "done":
        raise Refusal("the owner's backlog entry is not Done; landing unproven")
    urls = [link[3:] for link in str(fields.get("links", "none")).split(",") if link.startswith("pr:")]
    if len(urls) != 1:
        raise Refusal("the owner's backlog Done entry records no single PR; landing unproven")
    return urls[0]


def landing_proof(project, url, fetch=False):
    match = re.fullmatch(r"https://github.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)", url)
    if not match:
        raise Refusal("invalid Firstmate-recorded PR URL")
    raw = run(["gh-axi", "api", f"/repos/{match[1]}/pulls/{match[2]}", "--jq",
               '{merged: .merged, head: .head.sha, merge: .merge_commit_sha, branch: .head.ref}'], project)
    lines = raw.splitlines()
    if len(lines) != 4 or any(": " not in line for line in lines):
        raise Refusal("unexpected merged-PR response shape")
    data = {k: json.loads(v) if v.startswith('"') else v for k, v in (line.split(": ", 1) for line in lines)}
    if set(data) != {"merged", "head", "merge", "branch"}:
        raise Refusal("unexpected merged-PR response fields")
    if data["merged"] != "true":
        raise Refusal("recorded PR is not MERGED; landing unproven")
    proof = {"pr_url": url, "merged_pr_head_sha": data.get("head"), "merge_commit_sha": data.get("merge")}
    for sha in (proof["merged_pr_head_sha"], proof["merge_commit_sha"]):
        if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise Refusal("merged PR lacks valid immutable SHAs")
        try:
            run(["git", "cat-file", "-e", sha + "^{commit}"], project)
        except Refusal:
            if not fetch:
                raise Refusal("merged PR commit is not present locally; report mode will not fetch") from None
            run(["git", "fetch", "--quiet", "--no-tags", "origin", sha], project)
            run(["git", "cat-file", "-e", sha + "^{commit}"], project)
    return proof, data["branch"]


def project_python(project):
    override = os.environ.get("FM_TEARDOWN_VERNANT_PYTHON")
    if override:
        return override
    python = project / ".venv/bin/python"
    return str(python) if python.is_file() else sys.executable


def slot_custody_module(project):
    return project / "scripts/git_management/slot_custody.py"


def legacy_entry_point(project, slot):
    script = project / "scripts/git-stability/retire_slot_manifest.py"
    copy = slot / "scripts/git-stability/retire_slot_manifest.py"
    return copy if not script.is_file() and copy.is_file() else script


def is_governed_checkout(project, slot):
    return any((base / rel).is_file() for base, rel in (
        (project, "scripts/git_management/slot_custody.py"), (project, "scripts/git-stability/retire_slot_manifest.py"),
        (project, "scripts/git-stability/provision_existing_slot.py"), (project, "scripts/git-stability/closeout_pr.py"),
        (slot, "scripts/git-stability/retire_slot_manifest.py"), (slot, "scripts/git-stability/provision_existing_slot.py"),
    ))


def parse_json_dict(raw):
    try:
        obj = json.loads(raw.strip()) if raw.strip() else None
    except ValueError:
        return None
    return obj if isinstance(obj, dict) else None


def run_slot_custody(project, subcommand, extra_args, state_dir=None):
    env = os.environ.copy()
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["PYTHONPATH"] = f"{project}{os.pathsep}{env['PYTHONPATH']}" if env.get("PYTHONPATH") else str(project)
    if state_dir is not None:
        env["CODEX_HOOK_STATE_DIR"] = str(state_dir)
    cmd = [project_python(project), "-m", "scripts.git_management.slot_custody", subcommand, *extra_args, "--json"]
    result = subprocess.run(cmd, cwd=project, env=env, text=True, capture_output=True, check=False)
    return result, parse_json_dict(result.stdout)


def inspect_slot_status(project, slot, state_dir=None):
    result, data = run_slot_custody(
        project, "status", ["--slot", str(slot.resolve()), "--repo-root", str(project)], state_dir=state_dir,
    )
    if result.returncode != 0 or data is None:
        detail = (result.stderr or result.stdout).strip() or f"exit {result.returncode}"
        raise Refusal(f"Vernant slot_custody status failed ({detail})")
    return data


def active_manifest_for(project, slot, state_dir=None):
    status = inspect_slot_status(project, slot, state_dir=state_dir)
    mstate = status.get("manifest_state")
    if mstate in ("absent", "retired"):
        return status, None
    if mstate != "active" or not isinstance(status.get("active_manifest"), dict):
        raise Refusal(f"slot manifest state is {mstate}; refusing unverified retirement")
    return status, status["active_manifest"]


def legacy_active_records(project, slot, state_dir=None):
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import fm_copy_custody

    try:
        paths = fm_copy_custody.VernantGovernanceAdapter.slot_record_paths(project, slot, state_dir)
    except fm_copy_custody.CustodyUnaskedError as exc:
        raise Refusal(f"lifecycle record stores cannot be read ({exc})") from exc
    return [str(p) for p in paths if os.path.lexists(p)]


def legacy_manifest(project, slot, state_dir=None):
    records = legacy_active_records(project, slot, state_dir)
    if not records:
        return None
    try:
        data = json.loads(Path(records[0]).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise Refusal(f"slot manifest {records[0]} cannot be parsed ({exc})") from exc
    if not isinstance(data, dict):
        raise Refusal(f"slot manifest {records[0]} is not a record")
    return data


def retire_record(args, slot, owner, branch, proof_file, use_custody):
    if use_custody:
        result, report = run_slot_custody(
            args.project, "retire",
            ["--slot", str(slot.resolve()), "--repo-root", str(args.project),
             "--owner-id", owner, "--owner-branch", branch, "--proof-file", str(proof_file)],
            state_dir=args.state_dir,
        )
    else:
        script = legacy_entry_point(args.project, slot)
        if not script.is_file():
            raise Refusal(f"missing {slot_custody_module(args.project)} and legacy {script}; update the primary Vernant checkout")
        cmd = [project_python(args.project), str(script), "retire", "--slot-path", str(slot.resolve()),
               "--repo-root", str(args.project), "--owner-id", owner, "--owner-branch", branch, "--proof-file", str(proof_file),
               "--state-dir", str(args.state_dir or os.environ.get("CODEX_HOOK_STATE_DIR")
                                  or f"/tmp/vernant-codex-hooks-{os.getuid()}")]
        result = subprocess.run(cmd, cwd=script.parents[2], text=True, capture_output=True, check=False)
        report = parse_json_dict(result.stdout)
    if result.stdout:
        print(result.stdout, end="" if result.stdout.endswith("\n") else "\n")
    if result.stderr:
        print(result.stderr, file=sys.stderr, end="")
    if result.returncode != 0:
        detail = (report.get("reason") or report.get("detail")) if isinstance(report, dict) else ""
        raise Refusal(f"Vernant retirement exited {result.returncode}{f' ({detail})' if detail else ''}; resolve reason/next_step above")
    if report is None or report.get("status") not in ("retired", "already_retired", "absent"):
        raise Refusal("entry point did not attest retirement")
    if use_custody:
        post = inspect_slot_status(args.project, slot, state_dir=args.state_dir)
        if post.get("manifest_state") not in ("absent", "retired"):
            raise Refusal(f"entry point returned success but manifest_state is {post.get('manifest_state')}")
    else:
        still = legacy_active_records(args.project, slot, args.state_dir)
        if still:
            raise Refusal(f"entry point returned success but active record remains ({', '.join(still)})")


def prove_slot(args):
    try:
        slot = args.slot.resolve()
        if slot_custody_module(args.project).is_file():
            _, manifest = active_manifest_for(args.project, slot, state_dir=args.state_dir)
            if manifest is None or args.keep or manifest.get("branch") != args.owner_branch:
                return 0
        elif not legacy_entry_point(args.project, slot).is_file() or args.keep:
            return 0
        else:
            manifest = legacy_manifest(args.project, slot, args.state_dir)
            if manifest is None or manifest.get("branch") != args.owner_branch:
                return 0
        outcome, _ = landing_proof(args.project, recorded_pr(args.firstmate_state, args.owner_id), fetch=True)
    except (Refusal, OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        outcome = {"kept_reason": str(exc)}
    args.prove_to.write_text(json.dumps(outcome) + "\n")
    return 0


def retire_slot(args):
    slot = args.slot.resolve()
    use_custody = slot_custody_module(args.project).is_file()
    if use_custody:
        _, manifest = active_manifest_for(args.project, slot, state_dir=args.state_dir)
        if manifest is None:
            return 0
    else:
        if not legacy_entry_point(args.project, slot).is_file():
            if is_governed_checkout(args.project, slot):
                raise Refusal(f"missing {slot_custody_module(args.project)} in governed checkout; branch preserved")
            print(f"missing entry point: {slot_custody_module(args.project)}; lifecycle records unchanged")
            return 0
        manifest = legacy_manifest(args.project, slot, args.state_dir)
        if manifest is None:
            return 0
    try:
        if args.keep:
            raise Refusal(args.keep)
        if manifest is not None and manifest.get("branch") != args.owner_branch:
            raise Refusal(f"record names branch {manifest.get('branch')}; task records branch {args.owner_branch}")
        try:
            proof = json.loads(args.proof_file.read_text())
        except (OSError, ValueError):
            raise Refusal("no landing proof was built before project custody") from None
        if not isinstance(proof, dict):
            raise Refusal("no landing proof was built before project custody")
        if "kept_reason" in proof:
            raise Refusal(proof["kept_reason"])
    except (Refusal, OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        print(f"lifecycle record of {slot} stayed: {exc}")
        return 0
    try:
        retire_record(args, slot, args.owner_id, args.owner_branch, args.proof_file, use_custody)
    except Refusal as exc:
        raise Refusal(f"{exc}; branch preserved") from None
    return 0


def sweep_project_slots(args):
    if not slot_custody_module(args.project).is_file():
        raise Refusal(f"missing {slot_custody_module(args.project)}; fleet manifest sweep requires a C09a+ primary Vernant checkout")
    listed = subprocess.run(["git", "-C", str(args.project), "worktree", "list", "--porcelain", "-z"],
                            text=False, capture_output=True, check=False)
    if listed.returncode != 0:
        raise Refusal(f"git worktree list failed: {listed.stderr.decode('utf-8', 'replace').strip()}")
    worktrees = [Path(os.fsdecode(tok[9:])) for tok in listed.stdout.split(b"\0") if tok.startswith(b"worktree ")]
    failed = False
    for slot in worktrees:
        label, record = str(slot), {}
        try:
            status, record = active_manifest_for(args.project, slot, state_dir=args.state_dir)
            if record is None:
                continue
            label = f"{status.get('slot_id_hash16') or slot.name}.json"
            owner, branch = record["owner_id"], record["branch"]
            if os.path.lexists(owner_meta(args.firstmate_state, owner)):
                print(f"{label} owner={owner} slot={slot} landing=LIVE: {owner}.meta is a live Firstmate task record; record kept")
                continue
            proof, pr_branch = landing_proof(args.project, done_pr(owner), fetch=args.apply)
            if pr_branch != branch:
                print(f"{label} owner={owner} slot={slot} landing=MERGED stayed: branch differs (PR head {pr_branch}, record {branch}); record kept")
                continue
            outside = run(["git", "-C", str(slot), "rev-list", "--count", "HEAD", "--not", "refs/remotes/origin/main"], args.project)
            if outside != "0":
                print(f"{label} owner={owner} slot={slot} landing=UNLANDED: slot HEAD has {outside} commit(s) outside origin/main; record kept")
                continue
            print(f"{label} owner={owner} slot={slot} landing=MERGED recorded_pr={proof['pr_url']}")
            if args.apply:
                with tempfile.TemporaryDirectory(prefix="fm-slot-proof-") as temp:
                    proof_file = Path(temp) / "proof.json"
                    proof_file.write_text(json.dumps(proof) + "\n")
                    try:
                        retire_record(args, slot, owner, branch, proof_file, True)
                    except (Refusal, OSError, ValueError, KeyError, TypeError) as exc:
                        print(f"{label} owner={owner} slot={slot} landing=MERGED retire=REFUSED: {exc}")
                        sweep_deny_event(owner)
                        failed = True
        except (Refusal, OSError, ValueError, KeyError, TypeError) as exc:
            print(f"{label} owner={record.get('owner_id', 'unknown') if isinstance(record, dict) else 'unknown'} landing=UNPROVEN: {exc}")
            failed = failed or args.apply
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--project", type=Path, required=True)
    parser.add_argument("--firstmate-state", type=Path, required=True)
    parser.add_argument("--state-dir", type=lambda v: Path(v).resolve(), default=None)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--slot", type=Path)
    parser.add_argument("--owner-id")
    parser.add_argument("--owner-branch")
    parser.add_argument("--keep")
    parser.add_argument("--prove-to", type=Path)
    parser.add_argument("--proof-file", type=Path)
    args = parser.parse_args()
    args.project = args.project.resolve()
    if args.slot and not (args.owner_id and args.owner_branch is not None
                          and (args.prove_to and not args.apply and not args.proof_file
                               or args.apply and args.proof_file and not args.prove_to)):
        parser.error("--slot requires --owner-id, --owner-branch and either --prove-to or --apply --proof-file")
    if (args.keep or args.prove_to or args.proof_file) and not args.slot:
        parser.error("--keep, --prove-to and --proof-file require --slot")
    try:
        if args.slot and args.prove_to:
            return prove_slot(args)
        if args.slot:
            return retire_slot(args)
        return sweep_project_slots(args)
    except (Refusal, OSError, ValueError, KeyError, TypeError) as exc:
        print(f"REFUSED: {exc}; next_step: verify Firstmate landing record and Vernant slot_custody output", file=sys.stderr)
        if not args.slot:
            sweep_deny_event()
        return 1


if __name__ == "__main__":
    sys.exit(main())
