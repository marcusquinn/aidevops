"""Terminal path retirement verification for reconstructible and reclaim records."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import sqlite3

from .storage import LifecycleRegistry, StoreConflict

RECONSTRUCTIBLE_TYPE = "reconstructible-worktree-retired"
RECLAIM_TYPE = "reclaim-removed"


@dataclass(frozen=True)
class ReceiptClaim:
    receipt_path: str
    path: Path
    path_str: str
    repository: str
    branch: str
    created_at: str
    created: datetime


def utc_timestamp(value: str) -> datetime:
    if not isinstance(value, str) or not value.endswith("Z"):
        raise ValueError("utc-receipt-timestamp-required")
    return datetime.fromisoformat(value[:-1] + "+00:00")


def valid_absent_path(path: Path, repository: str, branch: str) -> bool:
    if not repository or not branch or not path.is_absolute():
        return False
    try:
        if path.parent.resolve(strict=True) != path.parent:
            return False
    except OSError:
        return False
    return not os.path.lexists(path)


def _archive_digest_matches(archive: object) -> bool:
    if archive is None:
        return True
    if not isinstance(archive, dict):
        return False
    archive_path = archive.get("path")
    expected = archive.get("manifest_sha256")
    if not isinstance(archive_path, str) or not isinstance(expected, str) or not expected:
        return False
    try:
        data = (Path(archive_path) / "manifest.json").read_bytes()
    except OSError:
        return False
    return hashlib.sha256(data).hexdigest() == expected


def _window_allows(open_times: list[datetime], created: datetime, ended: datetime) -> bool:
    if created > ended:
        return False
    return not open_times or any(opened <= created for opened in open_times)


def match_reconstructible(
    rows: list[tuple[str, str, dict]], claim: ReceiptClaim, open_times: list[datetime],
) -> list[dict[str, object]]:
    accepted = {claim.branch, f"refs/heads/{claim.branch}"}
    matches = []
    for ev_id, recorded_at, payload in rows:
        if (payload.get("source") == claim.path_str
                and payload.get("repo") == claim.repository
                and payload.get("branch") in accepted
                and _window_allows(open_times, claim.created, utc_timestamp(recorded_at))):
            matches.append({
                "status": "retirement-verified",
                "event_id": ev_id,
                "proof_kind": RECONSTRUCTIBLE_TYPE,
                "cleanup_authorized": False,
            })
    return matches


def match_reclaim(
    rows: list[tuple[str, str, dict]], claim: ReceiptClaim, open_times: list[datetime],
) -> list[dict[str, object]]:
    matches = []
    for ev_id, recorded_at, payload in rows:
        if (payload.get("path") == claim.path_str
                and payload.get("repository") == claim.repository
                and _window_allows(open_times, claim.created, utc_timestamp(recorded_at))
                and _archive_digest_matches(payload.get("archive"))):
            matches.append({
                "status": "retirement-verified",
                "event_id": ev_id,
                "proof_kind": RECLAIM_TYPE,
                "cleanup_authorized": False,
            })
    return matches


_EVENT_QUERIES = {
    "source": (
        "SELECT event_id, recorded_at, payload FROM events "
        "WHERE json_extract(payload,'$.type')=? AND json_extract(payload,'$.source')=?"
    ),
    "path": (
        "SELECT event_id, recorded_at, payload FROM events "
        "WHERE json_extract(payload,'$.type')=? AND json_extract(payload,'$.path')=?"
    ),
}


def _query_events(
    connection: sqlite3.Connection, event_type: str, field: str, path_str: str,
) -> list[tuple[str, str, dict]]:
    query = _EVENT_QUERIES[field]
    return [
        (row[0], row[1], json.loads(row[2]))
        for row in connection.execute(query, (event_type, path_str))
    ]


def verify_terminal_path_retirement(
    store: LifecycleRegistry, path: Path, repository: str, branch: str,
    receipt_created_at: str,
) -> dict[str, object]:
    """Verify reconstructible-worktree-retired or reclaim-removed journal proof."""
    created = utc_timestamp(receipt_created_at)
    if not valid_absent_path(path, repository, branch):
        raise StoreConflict("retirement-proof-path-or-identity-invalid")
    path_str = str(path)
    claim = ReceiptClaim("", path, path_str, repository, branch, receipt_created_at, created)
    with store.connection() as connection:
        if connection.execute(
            "SELECT 1 FROM generation_admissions WHERE path=?", (path_str,),
        ).fetchone():
            raise StoreConflict("retirement-proof-admission-remains")
        open_times = [
            utc_timestamp(row[0])
            for row in connection.execute(
                "SELECT recorded_at FROM events WHERE json_extract(payload,'$.type')='open-admission' "
                "AND json_extract(payload,'$.path')=?",
                (path_str,),
            )
        ]
        matches = match_reconstructible(
            _query_events(connection, RECONSTRUCTIBLE_TYPE, "source", path_str),
            claim, open_times,
        ) or match_reclaim(
            _query_events(connection, RECLAIM_TYPE, "path", path_str),
            claim, open_times,
        )
        if len(matches) != 1 or os.path.lexists(path):
            raise StoreConflict("retirement-proof-missing-or-ambiguous")
        if connection.execute(
            "SELECT 1 FROM generation_admissions WHERE path=?", (path_str,),
        ).fetchone():
            raise StoreConflict("retirement-proof-admission-remains")
        return matches[0]
