"""Single-pass batch retirement proof verification for cleanup reconciliation."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess  # nosec B404 # classify verification failures, never execute error argv
import sys

from .retirement_proof_paths import (
    RECLAIM_TYPE,
    RECONSTRUCTIBLE_TYPE,
    ReceiptClaim,
    match_reclaim,
    match_reconstructible,
    utc_timestamp,
    valid_absent_path,
)
from .storage import LifecycleRegistry
from .wip_ref import PRESERVATION_MODE, verify_wip_ref


@dataclass(frozen=True)
class _BatchIndices:
    open_admissions: set[str]
    recon: dict[str, list[tuple[str, str, dict]]]
    reclaim: dict[str, list[tuple[str, str, dict]]]
    open_times: dict[str, list[datetime]]
    open_by_gen: dict[str, list[datetime]]
    planned: dict[str, dict]
    retired: dict[str, tuple[str, dict]]
    preserved: dict[str, dict]
    gens_by_path: dict[str, list[str]]


def _index_event_row(row: tuple[str, str, str], buckets: dict[str, dict]) -> None:
    ev_id, recorded_at, raw = row
    payload = json.loads(raw)
    kind = payload.get("type")
    if kind == RECONSTRUCTIBLE_TYPE and isinstance(payload.get("source"), str):
        buckets["recon"].setdefault(payload["source"], []).append((ev_id, recorded_at, payload))
    elif kind == RECLAIM_TYPE and isinstance(payload.get("path"), str):
        buckets["reclaim"].setdefault(payload["path"], []).append((ev_id, recorded_at, payload))
    elif kind == "open-admission":
        ts = utc_timestamp(recorded_at)
        if isinstance(payload.get("path"), str):
            buckets["open_times"].setdefault(payload["path"], []).append(ts)
        if isinstance(payload.get("generation_id"), str):
            buckets["open_by_gen"].setdefault(payload["generation_id"], []).append(ts)
    elif kind == "retirement-planned" and isinstance(payload.get("generation_id"), str):
        buckets["planned"][payload["generation_id"]] = payload
    elif kind == "worktree-retired" and isinstance(payload.get("generation_id"), str):
        buckets["retired"][payload["generation_id"]] = (recorded_at, payload)
    elif kind == "wip-preserved":
        buckets["preserved"][ev_id] = payload


def _load_batch_indices(connection: sqlite3.Connection) -> _BatchIndices:
    open_admissions = {
        row[0] for row in connection.execute("SELECT DISTINCT path FROM generation_admissions")
    }
    buckets: dict[str, dict] = {
        "recon": {}, "reclaim": {}, "open_times": {}, "open_by_gen": {},
        "planned": {}, "retired": {}, "preserved": {},
    }
    rows = connection.execute(
        "SELECT event_id, recorded_at, payload FROM events "
        "WHERE json_extract(payload,'$.type') IN ("
        "?,?,'open-admission','retirement-planned','worktree-retired','wip-preserved')",
        (RECONSTRUCTIBLE_TYPE, RECLAIM_TYPE),
    )
    for row in rows:
        _index_event_row(row, buckets)
    gens_by_path: dict[str, list[str]] = {}
    for gen_id, path_str in connection.execute("SELECT generation_id, path FROM generations"):
        if gen_id in buckets["retired"]:
            gens_by_path.setdefault(path_str, []).append(gen_id)
    return _BatchIndices(
        open_admissions, buckets["recon"], buckets["reclaim"], buckets["open_times"],
        buckets["open_by_gen"], buckets["planned"], buckets["retired"],
        buckets["preserved"], gens_by_path,
    )


def _parse_claim(raw_line: str) -> ReceiptClaim | None:
    parts = raw_line.split("\t")
    if len(parts) != 5 or not all(parts):
        return None
    path = Path(parts[1])
    if not valid_absent_path(path, parts[2], parts[3]):
        return None
    try:
        created = utc_timestamp(parts[4])
    except ValueError:
        return None
    return ReceiptClaim(parts[0], path, parts[1], parts[2], parts[3], parts[4], created)


def _wip_ref_matches_claim(plan: dict, receipt: dict, claim: ReceiptClaim) -> bool:
    """A git-ref receipt names the claim and its pinned commit still verifies (GH#42502)."""
    common = plan.get("common")
    if (not isinstance(common, str)
            or (receipt.get("repo"), receipt.get("branch"), receipt.get("source"))
            != (claim.repository, claim.branch, claim.path_str)
            or plan.get("source") != claim.path_str):
        return False
    try:
        verify_wip_ref(Path(common), receipt, claim.path_str)
    except (ValueError, OSError, subprocess.SubprocessError):
        return False
    return True


def _preservation_matches_claim(plan: dict, receipt: dict, claim: ReceiptClaim) -> bool:
    if receipt.get("preservation_mode") == PRESERVATION_MODE:
        return _wip_ref_matches_claim(plan, receipt, claim)
    return _archive_matches_claim(plan, receipt, claim)


def _archive_matches_claim(plan: dict, receipt: dict, claim: ReceiptClaim) -> bool:
    archive_raw = receipt.get("archive")
    output_raw = plan.get("output_root")
    expected_sha = receipt.get("manifest_sha256")
    if not (isinstance(archive_raw, str) and isinstance(output_raw, str) and isinstance(expected_sha, str)):
        return False
    try:
        archive = Path(archive_raw)
        root = Path(output_raw)
        if archive.resolve(strict=True) != archive or not archive.is_relative_to(root):
            return False
        data = (archive / "manifest.json").read_bytes()
    except OSError:
        return False
    if hashlib.sha256(data).hexdigest() != expected_sha:
        return False
    snapshot = receipt.get("snapshot")
    if isinstance(snapshot, dict) and "codex_archive_config_sha256" in snapshot:
        # A manifest alone cannot prove the separately stored Codex identity.
        from .retirement import _archive_preserved
        try:
            _archive_preserved(receipt, plan, root)
        except (ValueError, OSError, subprocess.SubprocessError, KeyError, TypeError):
            return False
    manifest = json.loads(data)
    return (
        manifest.get("repo") == claim.repository
        and manifest.get("branch") == claim.branch
        and manifest.get("source_worktree") == claim.path_str
    )


def _retired_generation_matches(indices: _BatchIndices, claim: ReceiptClaim) -> bool:
    matched = []
    for gen_id in indices.gens_by_path.get(claim.path_str, []):
        plan = indices.planned.get(gen_id)
        retired_entry = indices.retired.get(gen_id)
        if not plan or not retired_entry:
            continue
        ended_at, retired = retired_entry
        pres_id = plan.get("preservation_id")
        if (plan.get("source") != claim.path_str
                or plan.get("repo") != claim.repository
                or retired.get("preservation_id") != pres_id):
            continue
        opened = indices.open_by_gen.get(gen_id, [])
        if len(opened) == 1 and opened[0] <= claim.created <= utc_timestamp(ended_at):
            receipt = indices.preserved.get(str(pres_id))
            if receipt and receipt.get("generation_id") == gen_id:
                matched.append((plan, receipt))
    if len(matched) != 1:
        return False
    return _preservation_matches_claim(matched[0][0], matched[0][1], claim)


def _claim_verified(indices: _BatchIndices, claim: ReceiptClaim) -> bool:
    if claim.path_str in indices.open_admissions:
        return False
    open_times = indices.open_times.get(claim.path_str, [])
    direct = (
        len(match_reconstructible(indices.recon.get(claim.path_str, []), claim, open_times)) == 1
        or len(match_reclaim(indices.reclaim.get(claim.path_str, []), claim, open_times)) == 1
        or _retired_generation_matches(indices, claim)
    )
    return direct and not os.path.lexists(claim.path)


def verify_retirement_batch(
    store: LifecycleRegistry, input_text: str | None = None,
) -> dict[str, object]:
    """Verify many dated cleanup receipts in one SQLite pass; never deletes."""
    raw_text = sys.stdin.read() if input_text is None else input_text
    lines = [line for line in raw_text.splitlines() if line.strip()]
    claims = [claim for line in lines if (claim := _parse_claim(line)) is not None]
    if not claims:
        return {"status": "ok", "verified": [], "checked": len(lines), "cleanup_authorized": False}
    with store.connection() as connection:
        indices = _load_batch_indices(connection)
    candidates = [claim for claim in claims if _claim_verified(indices, claim)]
    with store.connection() as connection:
        live_admissions = {
            row[0] for row in connection.execute("SELECT DISTINCT path FROM generation_admissions")
        }
    verified = [
        claim.receipt_path for claim in candidates
        if claim.path_str not in live_admissions and not os.path.lexists(claim.path)
    ]
    return {
        "status": "ok",
        "verified": verified,
        "checked": len(lines),
        "cleanup_authorized": False,
    }
