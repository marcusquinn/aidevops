# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""OpenCode v2 top-level `provider.<kind>` error events (GH#42641)."""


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
