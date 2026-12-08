# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Private state storage and milestone emission for Buzz handoff watches (GH#42091)."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import stat
from typing import Any

REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
KEY_RE = re.compile(r"^[A-Za-z0-9_.:/@-]{1,200}$")
LABEL_RE = re.compile(r"^[a-z0-9:_-]{1,40}$")
ALLOWED_EVENTS = frozenset(
    {"in_progress", "pr_opened", "pr_merged", "issue_closed", "blocked", "status_changed"}
)
TERMINAL_EVENTS = frozenset({"pr_merged", "issue_closed"})
NOTIFY_EVENTS = frozenset({"pr_merged", "issue_closed", "blocked"})
ALLOWED_STATES = frozenset({"open", "closed"})
DEFAULT_TTL_DAYS = 7
MAX_OUTBOX_LINES = 200


def state_dir() -> Path:
    raw = os.environ.get(
        "AIDEVOPS_BUZZ_HANDOFF_STATE_DIR",
        str(Path.home() / ".aidevops" / ".agent-workspace" / "state" / "buzz-issue-watches"),
    )
    return Path(os.path.expanduser(raw))


def _ensure_private_dir(path: Path) -> None:
    if path.is_symlink():
        raise ValueError("handoff state directory must not be a symlink")
    path.mkdir(parents=True, exist_ok=True)
    os.chmod(str(path), 0o700)


def _atomic_write_private(path: Path, text: str) -> None:
    _ensure_private_dir(path.parent)
    if path.is_symlink():
        raise ValueError(f"refusing to write symlink: {path}")
    tmp = path.with_suffix(f"{path.suffix}.tmp.{os.getpid()}")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, text.encode("utf-8"))
    finally:
        os.close(fd)
    os.chmod(str(tmp), stat.S_IRUSR | stat.S_IWUSR)
    os.replace(str(tmp), str(path))


def load_watches(path: Path) -> list[dict[str, Any]]:
    if not path.is_file() or path.is_symlink():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return []
    return [row for row in data if isinstance(row, dict)] if isinstance(data, list) else []


def save_watches(path: Path, watches: list[dict[str, Any]]) -> None:
    _atomic_write_private(path, json.dumps(watches, indent=2, sort_keys=True) + "\n")


def load_outbox(path: Path) -> list[dict[str, Any]]:
    if not path.is_file() or path.is_symlink():
        return []
    records: list[dict[str, Any]] = []
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            trimmed = line.strip()
            if not trimmed:
                continue
            item = json.loads(trimmed)
            if isinstance(item, dict):
                records.append(item)
    except (OSError, json.JSONDecodeError):
        return records
    return records


def save_outbox(path: Path, records: list[dict[str, Any]]) -> None:
    bounded = records[-MAX_OUTBOX_LINES:]
    body = "".join(json.dumps(item, sort_keys=True) + "\n" for item in bounded)
    _atomic_write_private(path, body)


def validate_repo(repo: str) -> str:
    if not REPO_RE.fullmatch(repo):
        raise ValueError(f"invalid repository slug: {repo!r}")
    return repo


def validate_issue(number: int) -> int:
    if number <= 0:
        raise ValueError("issue number must be positive")
    return number


def validate_key(value: str, label: str) -> str:
    if not KEY_RE.fullmatch(value):
        raise ValueError(f"invalid {label}")
    return value


def clean_labels(raw: str) -> list[str]:
    if not raw:
        return []
    labels = [
        part.strip().lower()
        for part in raw.split(",")
        if part.strip() and LABEL_RE.fullmatch(part.strip().lower())
    ]
    return sorted(set(labels))


def prune_records(watches: list[dict[str, Any]], now: int) -> tuple[list[dict[str, Any]], int]:
    kept: list[dict[str, Any]] = []
    removed = 0
    for row in watches:
        if int(row.get("expires_at") or 0) > now and not row.get("closed"):
            kept.append(row)
        else:
            removed += 1
    return kept, removed


def _build_milestone_record(watch: dict[str, Any], spec: dict[str, Any], milestone_id: str) -> dict[str, Any]:
    repo = spec["repo"]
    issue = spec["issue"]
    pr_number = spec["pr_number"]
    event = spec["event"]
    now = spec["now"]
    return {
        "schema_version": 1,
        "id": milestone_id,
        "repo": repo,
        "issue": issue,
        "agent_key": watch["agent_key"],
        "conversation_key": watch["conversation_key"],
        "event": event,
        "state": spec["state"],
        "labels": spec["labels"],
        "issue_url": f"https://github.com/{repo}/issues/{issue}",
        "pr_number": pr_number if pr_number > 0 else None,
        "pr_url": f"https://github.com/{repo}/pull/{pr_number}" if pr_number > 0 else None,
        "notify_owner": event in NOTIFY_EVENTS,
        "ts": now,
        "expires_at": int(watch.get("expires_at") or (now + DEFAULT_TTL_DAYS * 86400)),
    }


def _validate_milestone_spec(spec: dict[str, Any]) -> None:
    if spec["event"] not in ALLOWED_EVENTS:
        raise ValueError(f"unsupported milestone event: {spec['event']!r}")
    if spec["state"] not in ALLOWED_STATES:
        raise ValueError(f"unsupported state: {spec['state']!r}")
    if spec["pr_number"] < 0:
        raise ValueError("pr_number must be non-negative")


def emit_milestone_for_watches(spec: dict[str, Any]) -> int:
    _validate_milestone_spec(spec)
    state_root = state_dir()
    watches_path = state_root / "watches.json"
    outbox_path = state_root / "outbox.jsonl"
    watches, _ = prune_records(load_watches(watches_path), spec["now"])
    outbox = load_outbox(outbox_path)
    seen_ids = {str(row.get("id") or "") for row in outbox}

    emitted = 0
    for watch in watches:
        if watch.get("repo") != spec["repo"] or int(watch.get("issue") or 0) != spec["issue"]:
            continue
        digest_input = (
            f"{watch['agent_key']}|{watch['conversation_key']}|{spec['repo']}|{spec['issue']}|"
            f"{spec['event']}|{spec['state']}|{spec['pr_number']}|{','.join(spec['labels'])}"
        )
        milestone_id = hashlib.sha256(digest_input.encode("utf-8")).hexdigest()[:16]
        if milestone_id not in seen_ids:
            outbox.append(_build_milestone_record(watch, spec, milestone_id))
            seen_ids.add(milestone_id)
            emitted += 1
        watch["last_state"] = spec["state"]
        watch["last_labels"] = spec["labels"]
        if spec["event"] in TERMINAL_EVENTS:
            watch["closed"] = True

    save_watches(watches_path, watches)
    if emitted > 0:
        save_outbox(outbox_path, outbox)
    return emitted
