# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Native V2 archive API. No proxies, redirects, session deletion or DB fallback."""

from __future__ import annotations

from http.client import HTTPConnection
import json
from pathlib import Path
import re
from urllib.parse import quote, urlparse

from lib.opencode_v2_service_io import (
    diagnose_loopback_service_error,
    load_loopback_service,
    read_regular_json,
)

SESSION = re.compile(r"ses_[A-Za-z0-9_-]{1,120}")

_SERVICE_ERROR_MESSAGES = {
    "service_missing": "managed V2 service registration missing",
    "service_symlink": "managed V2 service registration symlink",
    "service_not_file": "managed V2 service registration not a regular file",
    "service_invalid_json": "managed V2 service registration invalid json",
    "service_url_missing": "managed V2 service url missing",
    "service_non_loopback": "managed V2 service bound off loopback",
    "service_invalid_url": "managed V2 service url invalid",
}

DEFER_REASON_CODES = {
    "unsafe archive evidence": "unsafe_archive_evidence",
    "managed V2 loopback service unavailable": "service_unavailable",
    "managed V2 service registration missing": "service_missing",
    "managed V2 service registration symlink": "service_symlink",
    "managed V2 service registration not a regular file": "service_not_file",
    "managed V2 service registration invalid json": "service_invalid_json",
    "managed V2 service url missing": "service_url_missing",
    "managed V2 service bound off loopback": "service_non_loopback",
    "managed V2 service url invalid": "service_invalid_url",
    "managed V2 service url not ipv4 loopback": "service_non_ipv4_loopback",
    "managed service identity changed": "service_identity_changed",
    "unavailable or oversized V2 response": "service_response_invalid",
    "session identity changed": "session_identity_changed",
    "archive request not accepted": "archive_request_rejected",
    "archive not confirmed by service": "archive_not_confirmed",
    "invalid session identity": "invalid_session_id",
    "unknown archive hook": "unknown_archive_hook",
    "expected managed root and limit 1..1000": "invalid_root_or_limit",
    "unsafe archive state directory": "unsafe_state_dir",
    "archive preview exceeds 8000 sessions": "preview_limit_exceeded",
    "unknown V2 activity shape": "unknown_activity_shape",
    "unknown V2 pending work shape": "unknown_pending_shape",
}


def deferral_reason_code(error: Exception) -> str | None:
    """Return a fixed static deferral reason code for known archive errors."""
    if isinstance(error, ValueError):
        return DEFER_REASON_CODES.get(str(error))
    return None


def session_id(value: object) -> str:
    if not isinstance(value, str) or not SESSION.fullmatch(value):
        raise ValueError("invalid session identity")
    return value


class ArchiveAPI:
    def __init__(self, registration: Path):
        record = read_regular_json(registration) or {}
        endpoint = load_loopback_service(registration)
        if not endpoint:
            code = diagnose_loopback_service_error(registration)
            raise ValueError(_SERVICE_ERROR_MESSAGES.get(code, "managed V2 loopback service unavailable"))
        if not re.fullmatch(r"http://127\.0\.0\.1:\d+", endpoint[0]):
            raise ValueError("managed V2 service url not ipv4 loopback")
        self.url, self.headers = endpoint
        self.pid = record.get("pid")
        self.parents: dict[str, str | None] = {}
        # One bounded direct connection; no proxies or redirect handler.
        self.conn = HTTPConnection("127.0.0.1", urlparse(self.url).port, timeout=15)
        info = self.get("/api/info")
        if not self.pid or info.get("pid") != self.pid or info.get("version") != record.get("version"):
            raise ValueError("managed service identity changed")

    def get(self, path: str) -> dict:
        self.conn.request("GET", path, headers=self.headers)
        response = self.conn.getresponse()
        body = response.read(1048577)
        if response.status != 200 or len(body) > 1048576:
            raise ValueError("unavailable or oversized V2 response")
        return json.loads(body)

    def data(self, path: str):
        return self.get(path)["data"]

    def session(self, sid: str) -> dict:
        row = self.data("/api/session/" + session_id(sid))
        if not isinstance(row, dict) or row.get("id") != sid:
            raise ValueError("session identity changed")
        return row

    def roots(self):
        route = "/api/session?parentID=null&archived=false&limit=200"
        for _ in range(40):
            page = self.get(route)
            yield from page["data"]
            cursor = (page.get("cursor") or {}).get("next")
            if not cursor:
                return
            route = "/api/session?limit=200&cursor=" + quote(cursor, safe="")
        raise ValueError("archive preview exceeds 8000 sessions")

    def pending(self) -> set[str]:
        active = self.data("/api/session/active")
        if not isinstance(active, dict):
            raise ValueError("unknown V2 activity shape")
        pending = {session_id(key) for key in active}
        for route in ("/api/experimental/job", "/api/permission/request", "/api/form"):
            rows = self.data(route)
            if not isinstance(rows, list):
                raise ValueError("unknown V2 pending work shape")
            for row in rows:
                if route.endswith("/job") and row["status"] in ("completed", "cancelled", "error"):
                    continue
                pending.add(session_id(row["sessionID"]))
        return pending

    def protected(self) -> set[str]:
        # A busy child protects every ancestor even if its parent is currently idle.
        protected: set[str] = set()
        for pending in self.pending():
            sid: str | None = pending
            while sid and sid not in protected:
                protected.add(sid)
                # Parentage is immutable. Never cache activity or eligibility.
                if sid not in self.parents:
                    self.parents[sid] = self.session(sid).get("parentID")
                sid = self.parents[sid]
        return protected

    def archive(self, sid: str) -> None:
        # #aidevops:trust-boundary: use the same numeric loopback and no redirect handler.
        self.conn.request("PATCH", "/api/session/" + session_id(sid), b'{"archived":true}',
                          {**self.headers, "Content-Type": "application/json"})
        response = self.conn.getresponse()
        if response.status != 204 or response.read(1):
            raise ValueError("archive request not accepted")
        if not self.session(sid)["time"].get("archived"):
            raise ValueError("archive not confirmed by service")
