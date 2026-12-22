"""Read-only GitHub capability evidence scoped to one repository and action."""

from __future__ import annotations

import json
import re
import subprocess
from typing import Any

GITHUB_TARGET_PATTERN = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
GITHUB_ISSUE_QUERY = """query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    nameWithOwner hasIssuesEnabled isArchived isLocked viewerCanCreateIssues
  }
}"""


def validate_issue_scope(capability: str | None, target: str | None, fixture: bool) -> None:
    if capability != "github-operations" or not target or fixture:
        raise ValueError("issue_create_requires_live_github_target")


def _issue_authorization(payload: dict[str, Any], target: str) -> str:
    """A partial GraphQL response or a repository redirect cannot prove access."""
    data = payload.get("data")
    if payload.get("errors", []) != [] or not isinstance(data, dict):
        return "unknown"
    repo = data.get("repository")
    if not isinstance(repo, dict):
        return "unknown"
    name = repo.get("nameWithOwner")
    if not isinstance(name, str) or name.casefold() != target.casefold():
        return "unknown"
    required = {"hasIssuesEnabled": True, "isArchived": False, "isLocked": False, "viewerCanCreateIssues": True}
    if not all(isinstance(repo.get(key), bool) for key in required):
        return "unknown"
    return "true" if all(repo[key] is value for key, value in required.items()) else "false"


def _fetch_repository(target: str, operation: str) -> dict[str, Any] | None:
    command = ["gh", "api", f"repos/{target}"]
    if operation == "issue-create":
        owner, name = target.split("/")
        command = [
            "gh", "api", "graphql", "--hostname", "github.com",
            "-f", f"query={GITHUB_ISSUE_QUERY}", "-f", f"owner={owner}", "-f", f"name={name}",
        ]
    try:
        result = subprocess.run(command, capture_output=True, check=True, text=True, timeout=15)  # nosec B603
        payload = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, UnicodeError, json.JSONDecodeError):
        return None
    return payload if isinstance(payload, dict) else None


def github_live_evidence(target: str, operation: str) -> tuple[dict[str, str], dict[str, str]]:
    if not GITHUB_TARGET_PATTERN.fullmatch(target):
        raise ValueError("GitHub target must be OWNER/REPO")
    scope = {"target": target, "operation": operation}
    payload = _fetch_repository(target, operation)
    if payload is None:
        return {"reachable": "false", "authorized": "unknown"}, scope
    if operation == "issue-create":
        return {"reachable": "true", "authorized": _issue_authorization(payload, target)}, scope
    permissions = payload.get("permissions") or {}
    allowed = operation == "read"
    if operation == "write":
        allowed = bool(permissions.get("push") or permissions.get("maintain") or permissions.get("admin"))
    elif operation == "admin":
        allowed = bool(permissions.get("admin"))
    return {"reachable": "true", "authorized": "true" if allowed else "false"}, scope
