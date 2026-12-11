"""Identify and verify WIP pinned as `refs/aidevops/wip/<generation>` (GH#42502).

Capture lives in `wip_capture`; this module only names, reads and proves a
pinned WIP commit, and never repairs or rewrites one.
"""

from __future__ import annotations

from functools import lru_cache
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import subprocess  # nosec B404 # fixed local Git, explicit argv
from uuid import UUID

from .enrollment import _directory_inode
from .preservation import SCRIPTS, _run
from .storage import StoreConflict, encode


WIP_REF_PREFIX = "refs/aidevops/wip/"
PRESERVATION_MODE = "git-ref"
WIP_METADATA = "aidevops-wip-v1 "
_OBJECT_ID = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")


@lru_cache(maxsize=1)
def native_git() -> str:
    """The framework's real Git, never a PATH shim or a second resolver policy.

    Resolved once per process; a failure raises and is not cached.
    """
    spec = importlib.util.spec_from_file_location(
        "lifecycle_native_git", SCRIPTS / "native_git.py",
    )
    if spec is None or spec.loader is None:
        raise ValueError("native-git-resolver-unavailable")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    try:
        return module.real_git()
    except RuntimeError as error:
        raise ValueError("native-git-unavailable") from error


def wip_reference(generation: str) -> str:
    """The common-repository ref that pins one generation's WIP commit."""
    return WIP_REF_PREFIX + str(UUID(generation))


def snapshot_digest(snapshot: dict) -> str:
    return hashlib.sha256(encode(snapshot).encode("utf-8")).hexdigest()


def resolve_commit(git: list[str], reference: str) -> str | None:
    try:
        return _run([*git, "rev-parse", "--verify", "--quiet", reference + "^{commit}"])
    except subprocess.CalledProcessError:
        return None


def git_ref_receipt(receipt: dict) -> bool:
    """True for a receipt pinned as `refs/aidevops/wip/<generation>`."""
    return receipt.get("preservation_mode") == PRESERVATION_MODE


def preservation_fields(receipt: dict) -> dict[str, object]:
    """Result metadata naming the verified preservation, by receipt mode."""
    if git_ref_receipt(receipt):
        return {"preservation_mode": PRESERVATION_MODE,
                "wip_ref": receipt["wip_ref"], "wip_sha": receipt["wip_sha"]}
    return {"archive": receipt["archive"]}


def _commit_fields(git: list[str], commit: str) -> tuple[str, list[str], str]:
    """(tree, parents, message) of one commit object."""
    header, _, message = _run([*git, "cat-file", "commit", commit]).partition("\n\n")
    fields = [line.split(" ", 1) for line in header.splitlines() if " " in line]
    tree = next((value for key, value in fields if key == "tree"), "")
    return tree, [value for key, value in fields if key == "parent"], message


def _wip_metadata(message: str) -> dict | None:
    lines = [line[len(WIP_METADATA):] for line in message.splitlines()
             if line.startswith(WIP_METADATA)]
    try:
        value = json.loads(lines[0]) if len(lines) == 1 else None
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def _expected_reference(receipt: dict) -> str | None:
    try:
        return wip_reference(str(receipt.get("generation_id")))
    except ValueError:
        return None


def _object_ids(*values: object) -> bool:
    return all(isinstance(value, str) and _OBJECT_ID.fullmatch(value) for value in values)


def _valid_wip_receipt(receipt: dict, source: str) -> bool:
    reference = _expected_reference(receipt)
    if reference is None or not git_ref_receipt(receipt):
        return False
    if receipt.get("wip_ref") != reference or receipt.get("source") != source:
        return False
    head, snapshot = receipt.get("head_sha"), receipt.get("snapshot")
    if not _object_ids(receipt.get("wip_sha"), head):
        return False
    return isinstance(snapshot, dict) and snapshot.get("head") == head


def verify_wip_ref(common: Path, receipt: dict, source: str) -> dict:
    """Prove a git-ref receipt still resolves in `common` for `source`.

    The ref must name the recorded commit, whose first parent is the recorded
    HEAD, whose second parent records the index tree on the same HEAD, and whose
    metadata binds generation, source, repository, branch and snapshot digest.
    Any difference is a refusal; nothing is repaired or rewritten here.
    """
    if not _valid_wip_receipt(receipt, source):
        raise StoreConflict("wip-ref-receipt-invalid")
    git = [native_git(), "--git-dir", str(common)]
    wip, head = receipt["wip_sha"], receipt["head_sha"]
    if resolve_commit(git, receipt["wip_ref"]) != wip:
        raise StoreConflict("wip-ref-missing-or-changed")
    tree, parents, message = _commit_fields(git, wip)
    metadata = _wip_metadata(message)
    expected = {
        "schema": 1, "generation_id": receipt["generation_id"], "source": source,
        "repo": receipt.get("repo"), "branch": receipt.get("branch"),
        "head_sha": head, "snapshot_sha256": snapshot_digest(receipt["snapshot"]),
        "working_tree": tree,
    }
    if (metadata is None or parents[:1] != [head] or len(parents) != 2
            or {key: metadata.get(key) for key in expected} != expected):
        raise StoreConflict("wip-ref-commit-mismatch")
    index_tree, index_parents, _ = _commit_fields(git, parents[1])
    if index_parents != [head] or index_tree != metadata.get("index_tree"):
        raise StoreConflict("wip-ref-commit-mismatch")
    return metadata


def verify_planned_wip_ref(receipt: dict, plan: dict) -> dict:
    """Re-verify a git-ref receipt in the retirement plan's common repository."""
    common = Path(plan["common"])
    if (common.resolve(strict=True) != common
            or _directory_inode(common) != plan["common_identity"]):
        raise StoreConflict("common-repository-or-wip-ref-changed")
    verify_wip_ref(common, receipt, plan["source"])
    return receipt
