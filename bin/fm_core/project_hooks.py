"""Declarative per-project lifecycle hook seam for workspace provisioning and closeout."""

from __future__ import annotations

import dataclasses
import json
import os
from pathlib import Path

from fm_core.safe_io import SafeIOError, read_regular_text

_HOOK_FIELDS = ("slot_provisioner", "closeout_driver", "commit_intent_path")
_DEFAULT_COMMIT_INTENT = ".claude/commit-intent.json"


@dataclasses.dataclass(frozen=True)
class ProjectHooks:
    """Per-project hook paths resolved from .firstmate/project-hooks.json or legacy conventions."""

    slot_provisioner: str = ""
    closeout_driver: str = ""
    commit_intent_path: str = _DEFAULT_COMMIT_INTENT

    @classmethod
    def for_project(cls, project_dir: str | Path | None) -> ProjectHooks:
        if not project_dir:
            return cls()
        root = Path(project_dir)
        manifest = root / ".firstmate" / "project-hooks.json"
        if os.path.lexists(str(manifest)):
            if os.path.islink(str(manifest)) or not manifest.is_file():
                raise SafeIOError(
                    "non_regular_manifest_refused",
                    f"refusing to read a non-regular project hook manifest at {manifest}",
                )
            try:
                doc = json.loads(read_regular_text(manifest))
            except json.JSONDecodeError as exc:
                raise ValueError(f"malformed project hook manifest {manifest}: {exc}") from exc
            if not isinstance(doc, dict):
                raise ValueError(f"project hook manifest {manifest} is not a JSON object")
            fields: dict[str, str] = {}
            for key in _HOOK_FIELDS:
                if key not in doc:
                    continue
                value = doc[key]
                if not isinstance(value, str):
                    raise ValueError(
                        f"project hook manifest {manifest} field {key!r} must be a string"
                    )
                fields[key] = value
            return cls(
                slot_provisioner=fields.get("slot_provisioner", "").strip(),
                closeout_driver=fields.get("closeout_driver", "").strip(),
                commit_intent_path=fields.get("commit_intent_path", _DEFAULT_COMMIT_INTENT).strip()
                or _DEFAULT_COMMIT_INTENT,
            )
        # Compatible auto-detection for repositories carrying existing git-stability scripts.
        prov = "scripts/git-stability/provision_existing_slot.py"
        closeout = "scripts/git-stability/closeout_nested_worktree.py"
        return cls(
            slot_provisioner=prov if (root / prov).is_file() else "",
            closeout_driver=closeout if (root / closeout).is_file() else "",
            commit_intent_path=_DEFAULT_COMMIT_INTENT,
        )
