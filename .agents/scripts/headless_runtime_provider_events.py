# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""OpenCode v2 top-level `provider.<kind>` error events and model-unavailable
classification helpers (GH#42641 / GH#42649).
"""

import re

CODEX_ENTITLEMENT_TEXT = "is not supported when using codex with a chatgpt account"
MODEL_UNAVAILABLE_TOKENS = (
    "model_not_found",
    "model_unavailable",
    "model unavailable",
    CODEX_ENTITLEMENT_TEXT,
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
    re.compile(r"\[(worker_exit_diagnostics|provider_error|runtime_error)\]", re.I),
    re.compile(r"\b(token refresh failed|invalid_grant|invalid refresh token)\b", re.I),
    re.compile(
        r"^(?:(?:openai|anthropic|claude) (?:provider )?(?:error|authentication failed)|provider returned http \d{3}:)",
        re.I,
    ),
    re.compile(
        r"^(?:openai|anthropic|claude)\s+(?:http\s+)?(?:429|5\d\d)\b.*(?:rate limit|service unavailable|server error|overloaded)",
        re.I,
    ),
    re.compile(
        r"^timestamp=.*\blevel=error\b.*(?:\bproviderid=|\bprovider\.quota\b|\bai\.error\.quotaexceeded\b)",
        re.I,
    ),
    re.compile(r"^forbidden: request was blocked by a gateway or proxy\.?", re.I),
)


def trusted_plaintext(line):
    """Return True when a non-JSON line matches a trusted runtime/provider error format."""
    return any(pattern.search(line) for pattern in TRUSTED_PLAINTEXT_PATTERNS)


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
    elif kind == "auth" and any(
        marker in message
        for marker in ("missing scope", "insufficient permission", "permission denied", "permission_denied")
    ):
        result = ("auth_error", "auth_error", "401", "structured_provider_event|auth")
    return {"event_result": result}


def structured_quota_error(error_name, error):
    """GH#42875: recognize direct Codex/OpenCode structured quota error events
    such as error.type=usage_limit_reached or error.name=AI.Error.QuotaExceeded.
    """
    data = error.get("data") if isinstance(error.get("data"), dict) else {}
    candidates = (
        str(error_name or "").lower(),
        str(error.get("code") or "").lower(),
        str(error.get("type") or "").lower(),
        str(data.get("code") or "").lower(),
        str(data.get("type") or "").lower(),
    )
    if any(candidate in QUOTA_EVENT_NAMES for candidate in candidates):
        return {"event_result": _QUOTA_EVENT_RESULT}
    return None


def structured_model_unavailable(record, details):
    """GH#36698 / GH#42649: a definite pre-generation entitlement or gateway 404
    model-unavailable rejection is model-scoped.

    Only 400/404 qualify; a 403 stays access_denied even when it names the model.
    """
    return record["status"] in (400, 404) and any(token in details for token in MODEL_UNAVAILABLE_TOKENS)


_MODEL_UNAVAILABLE_PLAIN_TOKENS = ("model_not_found", "model_unavailable", "model unavailable")


def plaintext_model_unavailable(text):
    """GH#36698 / GH#42649: recognize Codex entitlement and trusted runtime/canary
    plaintext 404/400 model-unavailable or provider.no-route lines while keeping
    403 as access_denied.
    """
    if CODEX_ENTITLEMENT_TEXT in text:
        return "model_unavailable", "model_unavailable", "400", "trusted_model_unavailable|codex_entitlement"
    status = None
    if not re.search(r"\b403\b", text):
        has_token = any(token in text for token in _MODEL_UNAVAILABLE_PLAIN_TOKENS)
        is_404 = bool(re.search(r"\b404\b", text)) or "model unavailable:" in text
        if "provider.no-route" in text:
            status = "404"
        elif has_token and is_404:
            status = "404"
        elif has_token and re.search(r"\b400\b", text):
            status = "400"
    return ("model_unavailable", "model_unavailable", status, "trusted_model_unavailable|gateway_404") if status else None
