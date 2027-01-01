#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""Classify trusted provider failures from one OpenCode output file."""

import json
import re
import sys
from pathlib import Path

from headless_runtime_provider_events import (
    QUOTA_EVENT_MARKERS,
    agy_stream_error_record,
    plaintext_model_unavailable,
    provider_event_record,
    structured_model_not_found,
    structured_model_unavailable,
    structured_quota_error,
    trusted_legacy_record,
    trusted_plaintext,
)

STRUCTURED_STANDARD_RESULTS = {
    401: ("auth_error", "auth_error", "401", "structured_api_error|401"),
    403: ("access_denied", "access_denied", "403", "structured_api_error|403"),
    429: ("rate_limit", "rate_limit", "429", "structured_api_error|429"),
}


def structured_api_error(obj):
    error = obj.get("error")
    if obj.get("type") != "error" or not isinstance(error, dict):
        return None
    error_name = error.get("name") or error.get("type")
    direct = (
        {"credential_missing": True}
        if error_name == "ProviderAuthError"
        else provider_event_record(error_name, error)
        or structured_model_not_found(error_name, error)
        or structured_quota_error(error_name, error)
    )
    if direct:
        return direct
    data = error.get("data") if isinstance(error.get("data"), dict) else {}
    status = data.get("statusCode")
    if error_name != "APIError" or not isinstance(status, int) or isinstance(status, bool):
        return None
    body = data.get("responseBody")
    stripped = body.lstrip().lower() if isinstance(body, str) else ""
    body_kind = "unavailable" if not isinstance(body, str) else ("html" if stripped.startswith(("<!doctype", "<html")) else "other")
    return {
        "status": status,
        "message": data.get("message", "") if isinstance(data.get("message"), str) else "",
        "body": body if isinstance(body, str) else "",
        "body_kind": body_kind,
    }


def classify_line(line):
    if not line.startswith("{"):
        return ("plaintext", line) if trusted_plaintext(line) else None
    try:
        obj = json.loads(line)
    except Exception:
        return None
    if not isinstance(obj, dict):
        return None
    structured = structured_api_error(obj) or agy_stream_error_record(obj)
    if structured:
        return "structured", structured
    return ("plaintext", line) if trusted_legacy_record(obj) else None


def collect(path):
    trusted_chunks = []
    structured_errors = []
    for raw_line in path.read_text(errors="ignore").splitlines():
        line = raw_line.strip()
        classified = classify_line(line) if line else None
        if classified:
            (structured_errors if classified[0] == "structured" else trusted_chunks).append(classified[1])
    return trusted_chunks, structured_errors


def emit(reason, provider_type, status, pattern, source="trusted_provider"):
    print("\t".join([reason, provider_type, status, source, pattern]))


# local_error never records provider backoff; the lib maps the type field to
# the runtime error type and discards the persisted session.
CREDENTIAL_MISSING_RESULT = (
    "local_error", "provider_credential_missing", "none",
    "structured_provider_auth_error|credential_missing", "local_runtime",
)


INVALID_REQUEST_CONTENT_RESULT = (
    "local_error", "invalid_request_content", "none",
    "structured_api_error|invalid_request_content", "local_runtime",
)
INVALID_REQUEST_STATUSES = (400, 413, 422)
INVALID_REQUEST_TOKENS = (
    "invalid_request_error", "media_processing_failed", "invalid_request",
)


def invalid_request_content(status, details):
    # GH#42842: a non-retryable 4xx rejecting the session's own content (for
    # example a corrupt attachment) fails identically on resume or fallback.
    return status in INVALID_REQUEST_STATUSES and any(t in details for t in INVALID_REQUEST_TOKENS)


def _classify_http_record(record, status, details):
    if structured_model_unavailable(record, details):
        return "model_unavailable", "model_unavailable", str(status), "structured_api_error|model_unavailable"
    if invalid_request_content(status, details):
        return INVALID_REQUEST_CONTENT_RESULT
    if status in (403, 429) and any(token in details for token in QUOTA_EVENT_MARKERS):
        return "quota_exceeded", "quota_exceeded", str(status), "structured_api_error|quota"
    if status == 403 and (record["body_kind"] == "html" or any(t in details for t in ("gateway", "proxy"))):
        return "provider_error", "gateway_denied", "403", "structured_api_error|html_403"
    fallback = (
        ("provider_error", "server_error", str(status), "structured_api_error|5xx")
        if 500 <= status <= 599
        else ("provider_error", "api_error", str(status), "structured_api_error|http_status")
    )
    return STRUCTURED_STANDARD_RESULTS.get(status, fallback)


def classify_structured(record):
    if record.get("credential_missing"):
        return CREDENTIAL_MISSING_RESULT
    if "event_result" in record:
        return record["event_result"]
    details = f"{record['message']}\n{record['body']}".lower()
    return _classify_http_record(record, record["status"], details)


# Ordered: the first matching status wins, else 500.
SERVER_STATUS_WORDS = (
    ("504", ("504", "gateway timeout")),
    ("503", ("503", "service unavailable")),
    ("502", ("502", "bad gateway")),
)


def classify_plaintext(text):
    unavail = plaintext_model_unavailable(text)
    if unavail is not None:
        return unavail
    if any(token in text for token in QUOTA_EVENT_MARKERS):
        result = "quota_exceeded", "quota_exceeded", "429", "trusted_quota|insufficient_quota|quota_exceeded|credit_exhausted"
    elif any(token in text for token in ("rate limit", "rate_limit", "too many requests")) or re.search(r"\b429\b", text):
        result = "rate_limit", "rate_limit", "429", "trusted_rate_limit|429|too_many_requests"
    elif any(token in text for token in ("blocked by a gateway or proxy", "html gateway response")):
        result = "provider_error", "gateway_denied", "403", "trusted_gateway_denied|html_403"
    elif re.search(r"\b403\b", text) or any(token in text for token in ("forbidden", "access_denied", "access denied")):
        result = "access_denied", "access_denied", "403", "trusted_access_denied|403|forbidden"
    elif re.search(r"\b(500|502|503|504)\b", text) or any(token in text for token in ("server_error", "internal server error", "service unavailable", "bad gateway", "gateway timeout", "connection refused", "connection reset", "overloaded")):
        status = next((code for code, words in SERVER_STATUS_WORDS if any(word in text for word in words)), "500")
        result = "provider_error", "server_error", status, "trusted_server_error|5xx|connection_failure|overloaded"
    elif any(token in text for token in ("provider.auth", "invalid x-api-key")):
        result = "auth_error", "auth_error", "401", "trusted_auth_error|401|invalid_api_key"
    elif re.search(r"\b401\b", text) or any(token in text for token in (
        "unauthorized", "invalid api key", "authentication failed", "token refresh failed",
        "invalid_grant", "invalid refresh token",
    )) or ("auth" in text and "failed" in text):
        result = "auth_error", "auth_error", "401", "trusted_auth_error|401|token_refresh|invalid_grant"
    else:
        result = None
    return result


def main(argv):
    if len(argv) != 2:
        return 2
    trusted_chunks, structured_errors = collect(Path(argv[1]))
    result = classify_structured(structured_errors[-1]) if structured_errors else classify_plaintext("\n".join(trusted_chunks).lower())
    if result:
        emit(*result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
