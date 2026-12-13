"""Declarative per-project lifecycle hook seam for workspace provisioning and closeout."""

from __future__ import annotations

import dataclasses
import json
from pathlib import Path

from fm_core.safe_io import SafeIOError, read_regular_text


@dataclasses.dataclass(frozen=True)
class ProjectHooks:
    """Per-project hook paths resolved from .firstmate/project-hooks.json or legacy conventions."""

    slot_provisioner: str = ""
    closeout_driver: str = ""
    commit_intent_path: str = ".claude/commit-intent.json"

    @classmethod
    def for_project(cls, project_dir: str | Path | None) -> ProjectHooks:
        if not project_dir:
            return cls()
        root = Path(project_dir)
        manifest = root / ".firstmate" / "project-hooks.json"
        if manifest.is_file() and not manifest.is_symlink():
            try:
                doc = json.loads(read_regular_text(manifest))
            except (SafeIOError, ValueError):
                doc = {}
            if isinstance(doc, dict):
                return cls(
                    slot_provisioner=str(doc.get("slot_provisioner", "") or "").strip(),
                    closeout_driver=str(doc.get("closeout_driver", "") or "").strip(),
                    commit_intent_path=str(doc.get("commit_intent_path", ".claude/commit-intent.json") or "").strip(),
                )
        # Compatible auto-detection for repositories carrying existing git-stability scripts.
        prov = "scripts/git-stability/provision_existing_slot.py"
        closeout = "scripts/git-stability/closeout_nested_worktree.py"
        return cls(
            slot_provisioner=prov if (root / prov).is_file() else "",
            closeout_driver=closeout if (root / closeout).is_file() else "",
            commit_intent_path=".claude/commit-intent.json",
        )
