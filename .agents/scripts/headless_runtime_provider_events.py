# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""OpenCode v2 top-level `provider.<kind>` error events and model-unavailable
classification helpers (GH#42641 / GH#42649 / GH#43693 / GH#43919 / GH#43965).
"""

import re

_ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def strip_ansi(text):
    """Remove ANSI CSI escape sequences emitted by OpenCode V2 CLI stderr."""
    return _ANSI_ESCAPE_RE.sub("", text)


CODEX_ENTITLEMENT_TEXT = "is not supported when using codex with a chatgpt account"
MODEL_UNAVAILABLE_TOKENS = (
    "model_not_found",
    "model_unavailable",
    "model unavailable",
    CODEX_ENTITLEMENT_TEXT,
)
MODEL_NOT_FOUND_EVENT_NAMES = ("providermodelnotfounderror",)
_MODEL_NOT_FOUND_RESULT = (
    "model_unavailable",
    "model_unavailable",
    "404",
    "structured_provider_event|model_not_found",
)
_MODEL_NOT_FOUND_LINE_RE = re.compile(
    r"^model not found:\s+[a-z0-9._-]+/[a-z0-9._:/-]+(?:\.|\s|$)",
    re.I,
)
_MODEL_NOT_FOUND_PLAIN_RE = re.compile(
    r"(?:^|\n|message=[\"'])model not found:\s+[a-z0-9._-]+/[a-z0-9._:/-]+(?:\.|\s|[\"']|$)",
    re.I,
)
_MODEL_UNAVAILABLE_CLI_RE = re.compile(
    r"^(?:error:\s*)?model unavailable(?::\s+[a-z0-9._-]+/[a-z0-9._:/-]+|\s*)$",
    re.I,
)
QUOTA_EVENT_NAMES = (
    "usage_limit_reached",
    "usage_not_included",
    "insufficient_quota",
    "quota_exceeded",
    "quotaexceeded",
    "ai.error.quotaexceeded",
    "provider.quota",
)
QUOTA_EVENT_MARKERS = (
    "insufficient_quota",
    "insufficient quota",
    "quota_exceeded",
    "quota exceeded",
    "exceeded your current quota",
    "credit_exhausted",
    "credit exhausted",
    "exhausted your credit",
    "usage_limit_reached",
    "usage limit has been reached",
    "usage_not_included",
    "provider.quota",
    "quotaexceeded",
)
_QUOTA_EVENT_RESULT = (
    "quota_exceeded",
    "quota_exceeded",
    "429",
    "structured_provider_event|quota",
)

TRUSTED_PLAINTEXT_PATTERNS = (
    re.compile(r"\[(worker_exit_diagnostics|provider_error|runtime_error|agy-preflight)\]", re.I),
    re.compile(r"\b(token refresh failed|invalid_grant|invalid refresh token)\b", re.I),
    re.compile(
        r"^(?:(?:openai|anthropic|claude|agy|antigravity) (?:provider )?(?:error|authentication failed)|provider returned http \d{3}:)",
        re.I,
    ),
    re.compile(
        r"^(?:openai|anthropic|claude|agy)\s+(?:http\s+)?(?:429|5\d\d)\b.*(?:rate limit|service unavailable|server error|overloaded)",
        re.I,
    ),
    re.compile(
        r"^timestamp=.*\blevel=error\b.*(?:\bproviderid=|\bprovider\.(?:quota|auth)\b|\bai\.error\.quotaexceeded\b)",
        re.I,
    ),
    re.compile(r"^forbidden: request was blocked by a gateway or proxy\.?", re.I),
    _MODEL_NOT_FOUND_LINE_RE,
    _MODEL_UNAVAILABLE_CLI_RE,
    re.compile(r"^(?:error:\s*)?providermodelnotfounderror(?::|\s|$)", re.I),
    re.compile(r"^(?:error:\s*)?provider\.auth(?::|\s|$)", re.I),
)


_AGY_ERROR_RULES = (
    (QUOTA_EVENT_MARKERS + ("quota too low", "resource_exhausted"), _QUOTA_EVENT_RESULT),
    (("rate limit", "rate_limit", "too many requests", "429"), ("rate_limit", "rate_limit", "429", "structured_agy_error|rate_limit")),
    (("not authenticated", "unauthenticated", "invalid_grant", "unauthorized", "401"), ("auth_error", "auth_error", "401", "structured_agy_error|auth")),
    (MODEL_UNAVAILABLE_TOKENS + ("unknown model", "not listed by agy"), ("model_unavailable", "model_unavailable", "404", "structured_agy_error|model_unavailable")),
    (("500", "502", "503", "504", "unavailable", "overloaded", "deadline exceeded"), ("provider_error", "server_error", "503", "structured_agy_error|server_error")),
)
_AGY_DEFAULT_ERROR = ("provider_error", "api_error", "none", "structured_agy_error|error")


def _extract_agy_error_fields(obj):
    payload = obj.get("result") if obj.get("event") == "result" and isinstance(obj.get("result"), dict) else obj
    if not isinstance(payload, dict):
        return None
    if str(payload.get("status") or "").upper() != "ERROR" and obj.get("event") != "error":
        return None
    raw_err = payload.get("error") if payload.get("error") is not None else obj.get("error")
    if isinstance(raw_err, dict):
        msg = str(raw_err.get("message") or raw_err.get("detail") or raw_err.get("code") or "")
        code = str(raw_err.get("code") or raw_err.get("type") or "")
        http_status = raw_err.get("status") or raw_err.get("statusCode")
        return msg, code, http_status
    return str(raw_err or payload.get("message") or ""), "", payload.get("statusCode")


def agy_stream_error_record(obj):
    """Extract structured error payload from Antigravity (`agy`) stream-json output."""
    fields = _extract_agy_error_fields(obj)
    if fields is None:
        return None
    message, code, http_status = fields
    details = f"{code} {message}".strip().lower()
    if not details:
        return None
    if isinstance(http_status, int) and not isinstance(http_status, bool):
        return {"status": http_status, "message": message, "body": code, "body_kind": "other"}
    matched = next((res for tokens, res in _AGY_ERROR_RULES if any(t in details for t in tokens)), _AGY_DEFAULT_ERROR)
    return {"event_result": matched}


_LOGFMT_PAIR_RE = re.compile(
    r"""\s*([^\s=]+)=(?:"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'|([^\s"']*))(?=\s|$)"""
)


def _trusted_logfmt_model_not_found(line):
    """Match top-level logfmt error=ProviderModelNotFoundError:... on level=error lines."""
    stripped = line.strip()
    if not stripped.lower().startswith("timestamp="):
        return False
    fields = {}
    pos = 0
    while pos < len(stripped):
        match = _LOGFMT_PAIR_RE.match(stripped, pos)
        if match is None:
            return False
        fields[match.group(1).lower()] = next(val for val in match.groups()[1:] if val is not None)
        pos = match.end()
    return (
        fields.get("level", "").lower() == "error"
        and fields.get("error", "").lower().startswith("providermodelnotfounderror:")
    )


def trusted_plaintext(line):
    """Return True when a non-JSON line matches a trusted runtime/provider error format."""
    return _trusted_logfmt_model_not_found(line) or any(pattern.search(line) for pattern in TRUSTED_PLAINTEXT_PATTERNS)


def trusted_legacy_record(obj):
    """Return True for legacy JSON error objects emitted by older runtimes."""
    has_provider = bool(obj.get("provider") or obj.get("provider_error_type") or obj.get("provider_status"))
    has_error = any(key in obj for key in ("error", "status", "provider_error_type", "provider_status"))
    return has_provider and has_error


def provider_event_record(error_name, error):
    """Return {"event_result": tuple} for a provider.* event, else None."""
    prefix, _, kind = str(error_name).lower().partition(".")
    if prefix != "provider" or not kind:
        return None
    message = str(error.get("message") or "").lower()
    result = ("provider_error", "api_error", "none", f"structured_provider_event|{kind}")
    if kind == "no-route" or message.startswith("model unavailable:"):
        result = ("model_unavailable", "model_unavailable", "404", "structured_provider_event|no_route")
    elif kind == "quota" or any(marker in message for marker in QUOTA_EVENT_MARKERS):
        result = _QUOTA_EVENT_RESULT
    elif kind == "auth":
        result = ("auth_error", "auth_error", "401", "structured_provider_event|auth")
    return {"event_result": result}


def _match_structured_error_event(error_name, error, names, result):
    data = error.get("data") if isinstance(error.get("data"), dict) else {}
    candidates = (
        str(error_name or "").lower(),
        str(error.get("code") or "").lower(),
        str(error.get("type") or "").lower(),
        str(data.get("code") or "").lower(),
        str(data.get("type") or "").lower(),
    )
    return {"event_result": result} if any(candidate in names for candidate in candidates) else None


def structured_quota_error(error_name, error):
    """GH#42875: recognize direct Codex/OpenCode structured quota error events
    such as error.type=usage_limit_reached or error.name=AI.Error.QuotaExceeded.
    """
    return _match_structured_error_event(error_name, error, QUOTA_EVENT_NAMES, _QUOTA_EVENT_RESULT)


def structured_model_not_found(error_name, error):
    """GH#43693 / GH#43919: recognize OpenCode ProviderModelNotFoundError events,
    including UnknownError envelopes whose data.message starts with
    'Model not found: <provider>/<model>'.
    """
    matched = _match_structured_error_event(error_name, error, MODEL_NOT_FOUND_EVENT_NAMES, _MODEL_NOT_FOUND_RESULT)
    if matched:
        return matched
    data = error.get("data") if isinstance(error.get("data"), dict) else {}
    message = data.get("message")
    is_wrapped = (
        str(error_name or "").lower() == "unknownerror"
        and isinstance(message, str)
        and bool(_MODEL_NOT_FOUND_LINE_RE.match(message))
    )
    return {"event_result": _MODEL_NOT_FOUND_RESULT} if is_wrapped else None


def structured_model_unavailable(record, details):
    """GH#36698 / GH#42649: a definite pre-generation entitlement or gateway 404
    model-unavailable rejection is model-scoped.

    Only 400/404 qualify; a 403 stays access_denied even when it names the model.
    """
    return record["status"] in (400, 404) and any(token in details for token in MODEL_UNAVAILABLE_TOKENS)


_MODEL_UNAVAILABLE_PLAIN_TOKENS = ("model_not_found", "model_unavailable", "model unavailable")


def _plaintext_model_not_found_result(text):
    if _MODEL_NOT_FOUND_PLAIN_RE.search(text) or "providermodelnotfounderror" in text:
        return "model_unavailable", "model_unavailable", "404", "trusted_model_unavailable|provider_model_not_found"
    if any(_MODEL_UNAVAILABLE_CLI_RE.match(line.strip()) for line in text.splitlines()):
        return "model_unavailable", "model_unavailable", "404", "trusted_model_unavailable|opencode_v2_cli"
    return None


def plaintext_model_unavailable(text):
    """GH#36698 / GH#42649 / GH#43693 / GH#43965: recognize Codex entitlement,
    OpenCode ProviderModelNotFoundError / 'Model not found: provider/model',
    OpenCode V2 CLI 'Error: Model unavailable: provider/model', and trusted
    runtime/canary plaintext 404/400 model-unavailable or provider.no-route
    lines while keeping 403 as access_denied.
    """
    if CODEX_ENTITLEMENT_TEXT in text:
        return "model_unavailable", "model_unavailable", "400", "trusted_model_unavailable|codex_entitlement"
    if re.search(r"\b403\b", text):
        return None
    direct = _plaintext_model_not_found_result(text)
    if direct is not None:
        return direct
    status = None
    has_token = any(token in text for token in _MODEL_UNAVAILABLE_PLAIN_TOKENS)
    is_404 = bool(re.search(r"\b404\b", text)) or "model unavailable:" in text
    if "provider.no-route" in text:
        status = "404"
    elif has_token and is_404:
        status = "404"
    elif has_token and re.search(r"\b400\b", text):
        status = "400"
    return ("model_unavailable", "model_unavailable", status, "trusted_model_unavailable|gateway_404") if status else None


_AUTH_REJECT_PLAIN_TOKENS = ("provider.auth", "invalid x-api-key")
_AUTH_PLAIN_TOKENS = (
    "unauthorized",
    "invalid api key",
    "authentication failed",
    "token refresh failed",
    "invalid_grant",
    "invalid refresh token",
)


def plaintext_auth_error(text):
    """GH#43943: classify trusted plaintext auth rejections and token-refresh 401s."""
    if any(token in text for token in _AUTH_REJECT_PLAIN_TOKENS):
        return "auth_error", "auth_error", "401", "trusted_auth_error|401|invalid_api_key"
    if (
        re.search(r"\b401\b", text)
        or any(token in text for token in _AUTH_PLAIN_TOKENS)
        or ("auth" in text and "failed" in text)
    ):
        return "auth_error", "auth_error", "401", "trusted_auth_error|401|token_refresh|invalid_grant"
    return None
