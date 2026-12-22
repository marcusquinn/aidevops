"""Archive-backed preservation for Codex worktree administration identity."""

from __future__ import annotations

import hashlib
import json
import subprocess
from pathlib import Path
from uuid import UUID, uuid5

from .cleanup_plan import prepare_cleanup
from .preservation import _helper, _retain_base, _run, _verify, snapshot_matches
from .storage import LifecycleRegistry, StoreConflict, encode
from .wip_ref import native_git


def preserve_codex_archive(
    store: LifecycleRegistry, path: Path, source: tuple[str, str, Path],
    generation: str, snapshot: dict,
) -> dict[str, object]:
    """Preserve private administration bytes before creating a retirement plan.

    An archive is verified against the source before its receipt is recorded.
    A retry verifies an existing receipt instead of replacing its archive.
    A crash before the receipt can leave an unused archive, never lost work.
    """
    repo, base_branch, root = source
    operation = str(uuid5(UUID(generation), encode({
        "type": "preserve-codex-archive", "snapshot": snapshot,
        "repo": repo, "base_branch": base_branch,
    })))
    with store.connection() as connection:
        row = connection.execute(
            "SELECT payload FROM events WHERE event_id=?", (operation,),
        ).fetchone()
    receipt = json.loads(row["payload"]) if row else None
    if receipt is not None and not isinstance(receipt, dict):
        raise StoreConflict("preservation-receipt-invalid")
    if receipt is None:
        archive = Path(_helper(
            "archive", str(path), "--repo", repo, "--unattributed",
            "--reason", "unattributed-worktree", "--base-branch", base_branch,
            "--output-root", str(root), "--bundle-commits",
        ))
        manifest = _verify(archive, path, root, snapshot)
        if manifest.get("source_worktree") != str(path):
            raise StoreConflict("archive-source-changed")
        base_sha = manifest["base_sha"]
        base_ref = _retain_base(path, operation, base_sha)
        receipt = {
            "type": "wip-preserved", "generation_id": generation,
            "source": str(path), "repo": repo, "archive": str(archive),
            "snapshot": snapshot,
            "manifest_sha256": hashlib.sha256(
                (archive / "manifest.json").read_bytes()).hexdigest(),
            "base_sha": base_sha, "base_ref": base_ref,
            "common_repository_required": True,
        }
    else:
        expected = {
            "type": "wip-preserved", "generation_id": generation,
            "source": str(path), "repo": repo, "snapshot": snapshot,
            "base_ref": f"refs/aidevops/wip-base/{operation}",
            "common_repository_required": True,
        }
        if any(receipt.get(key) != value for key, value in expected.items()):
            raise StoreConflict("preservation-receipt-invalid")
        archive = Path(receipt["archive"])
        manifest = _verify(archive, path, root, snapshot)
        if (manifest.get("source_worktree") != str(path)
                or manifest.get("base_sha") != receipt.get("base_sha")
                or hashlib.sha256((archive / "manifest.json").read_bytes()).hexdigest()
                != receipt.get("manifest_sha256")
                or _run([native_git(), "-C", str(path), "rev-parse", "--verify",
                         receipt["base_ref"]]) != receipt.get("base_sha")):
            raise StoreConflict("preservation-receipt-changed")
    current = prepare_cleanup(store, path)
    if (current["generation_id"] != generation
            or current["status"] != "registered-runs-ended"):
        raise StoreConflict("registered-runs-changed-during-preservation")
    if not snapshot_matches(path, snapshot):
        raise StoreConflict("source-changed-during-preservation")
    with store.connection(write=True) as connection:
        store._event(connection, operation, receipt)
    return dict(current, status="archive-verified", archive=receipt["archive"],
                common_repository_required=True, operation_id=operation)


def archive_identity_matches(receipt: dict, plan: dict, root: Path) -> bool:
    """Verify identity artifacts before accepting archive preservation proof."""
    snapshot = receipt.get("snapshot")
    if not isinstance(snapshot, dict) or "codex_archive_config_sha256" not in snapshot:
        return True
    from .retirement import _archive_preserved
    try:
        _archive_preserved(receipt, plan, root)
    except (ValueError, OSError, subprocess.SubprocessError, KeyError, TypeError):
        return False
    return True
