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


def provider_event_record(error_name, error):
    """Return {"event_result": tuple} for a provider.* event, else None."""
    prefix, _, kind = str(error_name).lower().partition(".")
    message = str(error.get("message")).lower()
    result = ("provider_error", "api_error", "none", f"structured_provider_event|{kind}")
    if kind == "no-route" or message.startswith("model unavailable:"):
        result = ("model_unavailable", "model_unavailable", "404", "structured_provider_event|no_route")
    elif kind == "auth" and any(
        marker in message
        for marker in ("missing scope", "insufficient permission", "permission denied", "permission_denied")
    ):
        result = ("auth_error", "auth_error", "401", "structured_provider_event|auth")
    return {"event_result": result} if prefix == "provider" and kind else None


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
