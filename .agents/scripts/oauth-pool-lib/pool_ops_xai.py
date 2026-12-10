#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""
oauth-pool-lib/pool_ops_xai.py — xAI (SuperGrok subscription) OAuth2 device flow.

Implements the OAuth2 device authorization grant matching upstream
``@opencode/cli`` 2.4.6 ``opencode.provider.xai`` (GH#42547):
  * Device code request: POST https://auth.x.ai/oauth2/device/code
  * Token poll/refresh:  POST https://auth.x.ai/oauth2/token (form-encoded)
  * Health validation:   GET  https://api.x.ai/v1/models

Security: No token values or raw HTTP response bodies are ever logged to stderr.
Secrets flow strictly via environment variables or caller-captured stdout lines.
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

from ._common import (
    CLIENT_IDS,
    TOKEN_URLS,
    decode_jwt_claims,
    resolve_token_expires_ms,
)

XAI_CLIENT_ID = CLIENT_IDS["xai"]
XAI_DEVICE_CODE_URL = "https://auth.x.ai/oauth2/device/code"
XAI_TOKEN_URL = TOKEN_URLS["xai"]
XAI_DEVICE_GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code"
XAI_SCOPES = "openid profile email offline_access grok-cli:access api:access"
XAI_HEALTH_URL = "https://api.x.ai/v1/models"
_POLL_SAFETY_MARGIN_S = 3


def _post_form(url: str, fields: dict[str, str], ua: str, timeout: int = 15) -> tuple[int, dict[str, Any] | None]:
    """POST application/x-www-form-urlencoded payload and return (http_status, parsed_json)."""
    parsed = urllib.parse.urlparse(url)
    # #aidevops:trust-boundary: restrict OAuth device/token POSTs to https://auth.x.ai.
    if parsed.scheme != "https" or parsed.hostname != "auth.x.ai":
        return 0, None
    body = urllib.parse.urlencode(fields).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "Accept": "application/json",
            "User-Agent": ua or "aidevops/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:  # nosec B310 - https://auth.x.ai validated above
            status = int(getattr(resp, "status", 200))
            raw = resp.read()
    except urllib.error.HTTPError as exc:
        status = int(getattr(exc, "code", 0) or 0)
        try:
            raw = exc.read(4096)
        except OSError:
            return status, None
    except (urllib.error.URLError, OSError):
        return 0, None

    try:
        parsed = json.loads(raw.decode("utf-8", errors="replace"))
        return status, parsed if isinstance(parsed, dict) else None
    except (ValueError, TypeError):
        return status, None


def _sanitized_oauth_error(status: int, payload: dict[str, Any] | None) -> str:
    """Return a secret-free error summary from an OAuth error response."""
    if isinstance(payload, dict):
        code = payload.get("error")
        if isinstance(code, str) and code.strip():
            return code.strip()
    return f"http_{status}" if status else "network_error"


def cmd_xai_device_start() -> None:
    """xai-device-start: Start xAI OAuth2 device authorization grant.

    Prints 6 lines to stdout:
      1. device_code
      2. user_code
      3. verification_uri
      4. verification_uri_complete
      5. expires_in (seconds)
      6. interval (seconds)
    """
    client_id = os.environ.get("XAI_CLIENT_ID") or XAI_CLIENT_ID
    device_url = os.environ.get("XAI_DEVICE_CODE_URL") or XAI_DEVICE_CODE_URL
    scopes = os.environ.get("XAI_SCOPES") or XAI_SCOPES
    ua = os.environ.get("UA") or "aidevops/1.0"

    status, payload = _post_form(
        device_url,
        {"client_id": client_id, "scope": scopes, "referrer": "opencode"},
        ua,
    )
    if status < 200 or status >= 300 or not isinstance(payload, dict):
        err = _sanitized_oauth_error(status, payload)
        print(f"xAI device authorization start failed ({err})", file=sys.stderr)
        sys.exit(1)

    device_code = str(payload.get("device_code") or "").strip()
    user_code = str(payload.get("user_code") or "").strip()
    verification_uri = str(payload.get("verification_uri") or "").strip()
    verification_uri_complete = str(payload.get("verification_uri_complete") or verification_uri).strip()
    if not device_code or not user_code or not verification_uri:
        print("xAI device authorization response missing required fields", file=sys.stderr)
        sys.exit(1)

    try:
        expires_in = max(30, int(payload.get("expires_in") or 600))
    except (TypeError, ValueError):
        expires_in = 600
    try:
        interval = max(1, int(payload.get("interval") or 5))
    except (TypeError, ValueError):
        interval = 5

    for value in (device_code, user_code, verification_uri, verification_uri_complete, str(expires_in), str(interval)):
        print(value)


def _extract_jwt_email(token: str) -> str:
    claims = decode_jwt_claims(token)
    email = claims.get("email")
    return email.strip() if isinstance(email, str) and "@" in email else ""


def _parse_positive_int(raw: str, default: int, floor: int = 1) -> int:
    try:
        val = int(raw)
        return max(floor, val)
    except (TypeError, ValueError):
        return default


def _classify_device_poll_error(status: int, payload: dict[str, Any] | None) -> tuple[str, str]:
    """Return (action, reason) where action is 'pending', 'slow_down', or 'fail'."""
    err = payload.get("error") if isinstance(payload, dict) else None
    if err == "authorization_pending":
        return "pending", ""
    if err == "slow_down":
        return "slow_down", ""
    if err in ("access_denied", "authorization_denied"):
        return "fail", "xAI authorization was denied"
    if err == "expired_token":
        return "fail", "xAI device code expired before authorization completed"
    return "fail", f"xAI token poll failed ({_sanitized_oauth_error(status, payload)})"


def cmd_xai_device_poll() -> None:
    """xai-device-poll: Poll xAI token endpoint until device authorization completes.

    Env: DEVICE_CODE, optional POLL_INTERVAL, EXPIRES_IN, XAI_CLIENT_ID, XAI_TOKEN_URL, UA.
    Prints 4 lines to stdout on success:
      1. access_token
      2. refresh_token
      3. expires_ms
      4. email (from JWT claim if present, else empty)
    """
    device_code = (os.environ.get("DEVICE_CODE") or "").strip()
    if not device_code:
        print("Missing DEVICE_CODE for xAI device poll", file=sys.stderr)
        sys.exit(1)

    client_id = os.environ.get("XAI_CLIENT_ID") or XAI_CLIENT_ID
    token_url = os.environ.get("XAI_TOKEN_URL") or XAI_TOKEN_URL
    ua = os.environ.get("UA") or "aidevops/1.0"
    interval = _parse_positive_int(os.environ.get("POLL_INTERVAL", "5"), 5, 1)
    expires_in = _parse_positive_int(os.environ.get("EXPIRES_IN", "600"), 600, 10)
    margin_s = _parse_positive_int(os.environ.get("XAI_POLL_SAFETY_MARGIN_S", str(_POLL_SAFETY_MARGIN_S)), _POLL_SAFETY_MARGIN_S, 0)
    deadline = time.monotonic() + expires_in

    while time.monotonic() < deadline:
        status, payload = _post_form(
            token_url,
            {
                "grant_type": XAI_DEVICE_GRANT_TYPE,
                "client_id": client_id,
                "device_code": device_code,
            },
            ua,
        )
        if 200 <= status < 300 and isinstance(payload, dict) and payload.get("access_token"):
            access = str(payload["access_token"])
            refresh = str(payload.get("refresh_token") or "")
            now_ms = int(time.time() * 1000)
            expires_ms = resolve_token_expires_ms(payload, now_ms, access)
            print(access)
            print(refresh)
            print(str(expires_ms))
            print(_extract_jwt_email(access))
            return

        action, reason = _classify_device_poll_error(status, payload)
        if action == "slow_down":
            interval += 5
        elif action != "pending":
            print(reason, file=sys.stderr)
            sys.exit(1)

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(interval + margin_s, remaining))

    print("xAI device code expired before authorization completed", file=sys.stderr)
    sys.exit(1)


def cmd_xai_validate() -> None:
    """xai-validate: Validate an xAI OAuth access token against https://api.x.ai/v1/models."""
    token = os.environ.get("ACCESS", "")
    url = os.environ.get("HEALTH_URL") or XAI_HEALTH_URL
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.hostname != "api.x.ai":
        print("INVALID_URL")
        return
    try:
        req = urllib.request.Request(url, method="GET")
        req.add_header("Authorization", f"Bearer {token}")
        req.add_header("Accept", "application/json")
        urllib.request.urlopen(req, timeout=10)  # nosec B310 - https://api.x.ai validated above
        print("OK")
    except urllib.error.HTTPError as exc:
        print(f"HTTP_{exc.code}")
    except (urllib.error.URLError, OSError):
        print("NETWORK_ERROR")
    except Exception:
        print("ERROR")
