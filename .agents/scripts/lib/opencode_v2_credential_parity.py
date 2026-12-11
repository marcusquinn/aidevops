# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Secret-free parity computation and report formatting for V1->V2 credentials (GH#42529)."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from opencode_v2_credential_io import (
    BRIDGED_OAUTH_PROVIDERS,
    CredentialPaths,
    fetch_v2_integrations,
    load_custom_providers,
    load_loopback_service,
    load_v1_auth_classification,
    load_v2_pool_providers,
)


def oauth_enrol_hint(provider_id: str, v2_pool_path: Path) -> str:
    """Return guided V2 OAuth enrollment command (never copies V1 tokens)."""
    if provider_id == "openai":
        return (
            f"AIDEVOPS_OAUTH_POOL_FILE={v2_pool_path} "
            "AIDEVOPS_OPENAI_ADD_MODE=callback aidevops model-accounts-pool add openai"
        )
    if provider_id in BRIDGED_OAUTH_PROVIDERS:
        return f"AIDEVOPS_OAUTH_POOL_FILE={v2_pool_path} aidevops model-accounts-pool add {provider_id}"
    return f"opencode2 auth login (native V2 integration; {provider_id} is not bridged by v2-provider-auth.mjs)"


def _integration_supports_key(item: dict[str, Any] | None) -> bool | None:
    if item is None:
        return None
    methods = item.get("methods")
    return isinstance(methods, list) and any(isinstance(m, dict) and m.get("type") == "key" for m in methods)


def _connected_integration_ids(integrations: dict[str, dict[str, Any]] | None) -> set[str]:
    if not integrations:
        return set()
    return {
        pid
        for pid, item in integrations.items()
        if isinstance(item.get("connections"), list) and len(item["connections"]) > 0
    }


def compute_parity(paths: CredentialPaths) -> dict[str, Any]:
    """Build secret-free provider credential parity report between V1 and V2."""
    v1_api, v1_oauth = load_v1_auth_classification(paths.v1_auth)
    v2_pool = load_v2_pool_providers(paths.v2_pool)
    custom_v1 = load_custom_providers(paths.v1_config, paths.v2_config)
    service = load_loopback_service(paths.service_json)
    integrations = fetch_v2_integrations(service[0], service[1]) if service else None
    v2_connected = v2_pool | _connected_integration_ids(integrations)

    missing_api = [
        {
            "id": pid,
            "type": "api",
            "supports_key": _integration_supports_key(integrations.get(pid) if integrations else None),
        }
        for pid in v1_api
        if pid not in v2_connected
    ]
    missing_oauth = [
        {
            "id": pid,
            "type": "oauth",
            "bridged": pid in BRIDGED_OAUTH_PROVIDERS,
            "hint": oauth_enrol_hint(pid, paths.v2_pool),
        }
        for pid in v1_oauth
        if pid not in v2_connected
    ]
    return {
        "service_online": integrations is not None,
        "v1_api_providers": v1_api,
        "v1_oauth_providers": v1_oauth,
        "v2_connected_providers": sorted(v2_connected),
        "missing_api": missing_api,
        "missing_oauth": missing_oauth,
        "missing_custom_providers": [pid for pid in custom_v1 if pid not in v2_connected],
    }


def _print_offline_summary(report: dict[str, Any]) -> None:
    parts = [
        label
        for cond, label in (
            (bool(report["v1_api_providers"]), f"V1 API keys: {', '.join(report['v1_api_providers'])}"),
            (bool(report["missing_oauth"]), f"V1 OAuth missing in V2 pool: {', '.join(x['id'] for x in report['missing_oauth'])}"),
            (bool(report["missing_custom_providers"]), f"V1 custom providers: {', '.join(report['missing_custom_providers'])}"),
        )
        if cond
    ]
    if parts:
        print(f"V2 service offline — start opencode2 for live integration parity ({'; '.join(parts)})")


def _print_online_summary(report: dict[str, Any]) -> None:
    notes = [
        label
        for cond, label in (
            (bool(report["missing_api"]), f"API keys missing: {', '.join(x['id'] for x in report['missing_api'])}"),
            (bool(report["missing_oauth"]), f"OAuth missing: {', '.join(x['id'] for x in report['missing_oauth'])}"),
            (bool(report["missing_custom_providers"]), f"custom V1 provider config: {', '.join(report['missing_custom_providers'])}"),
        )
        if cond
    ]
    if not notes:
        v1_total = len(report["v1_api_providers"]) + len(report["v1_oauth_providers"])
        if v1_total > 0:
            print(f"all {v1_total} V1 provider(s) covered in V2")
        return
    print("; ".join(notes))
    if report["missing_api"]:
        print("  Hint: aidevops opencode-runtime migrate-credentials --dry-run")


def _api_suffix(supports_key: bool | None, service_online: bool = False) -> str:
    if supports_key is True:
        return " (migratable via migrate-credentials)"
    if supports_key is False:
        return " (V2 integration does not advertise key method)"
    return " (not listed in V2 /api/integration)" if service_online else " (start opencode2 to verify V2 integration)"


def dry_run_note(supports_key: bool | None, service_online: bool) -> str:
    """Return short dry-run status tag for one V1 API-key provider."""
    if supports_key is True:
        return "ready"
    if supports_key is False:
        return "unsupported-key-method"
    return "unlisted-in-v2" if service_online else "service-offline"


def print_missing_custom_providers(report: dict[str, Any]) -> None:
    """Print V1 custom provider configs absent from V2 providers."""
    custom = report.get("missing_custom_providers") or []
    if not custom:
        return
    print(
        f"Custom V1 provider configs absent from V2 providers ({len(custom)} — "
        "V2 uses `providers` with `package`/`settings.baseURL`):"
    )
    for pid in custom:
        print(f"  - {pid} [custom-config]")


def _print_text_audit(report: dict[str, Any]) -> None:
    service_online = bool(report["service_online"])
    if not service_online:
        print("V2 service offline — live /api/integration parity unavailable.")
    missing_api = report["missing_api"]
    missing_oauth = report["missing_oauth"]
    missing_custom = report["missing_custom_providers"]
    if not (missing_api or missing_oauth or missing_custom):
        print("All V1 provider credentials are covered in V2.")
        return
    if missing_api:
        print(f"V1 API-key providers missing in V2 ({len(missing_api)}):")
        for item in missing_api:
            print(f"  - {item['id']} [api]{_api_suffix(item['supports_key'], service_online)}")
        print("  Hint: aidevops opencode-runtime migrate-credentials --dry-run")
    if missing_oauth:
        print(f"V1 OAuth providers missing in V2 ({len(missing_oauth)} — enrol independently, never copy tokens):")
        for item in missing_oauth:
            print(f"  - {item['id']} [oauth]: {item['hint']}")
    if missing_custom:
        print(
            f"V1 custom provider configs absent from V2 providers ({len(missing_custom)} — "
            "V2 uses `providers` with `package`/`settings.baseURL`):"
        )
        for pid in missing_custom:
            print(f"  - {pid} [custom-config]")


def print_audit(report: dict[str, Any], fmt: str) -> None:
    """Render parity audit report in json, summary, or text format."""
    if fmt == "json":
        print(json.dumps(report, indent=2))
    elif fmt == "summary":
        (_print_online_summary if report["service_online"] else _print_offline_summary)(report)
    else:
        _print_text_audit(report)


def partition_requested(
    requested: list[str], report: dict[str, Any]
) -> tuple[list[str], list[str], list[str], list[str]]:
    """Split requested provider IDs into (api_targets, oauth_req, present, unknown)."""
    if not requested:
        return [item["id"] for item in report["missing_api"]], [], [], []
    missing_ids = {item["id"] for item in report["missing_api"]}
    oauth_ids = set(report["v1_oauth_providers"])
    connected_ids = set(report["v2_connected_providers"])
    api_targets = [p for p in requested if p not in oauth_ids and p in missing_ids]
    oauth_req = [p for p in requested if p in oauth_ids]
    present = [p for p in requested if p not in oauth_ids and p not in missing_ids and p in connected_ids]
    unknown = [p for p in requested if p not in oauth_ids and p not in missing_ids and p not in connected_ids]
    return api_targets, oauth_req, present, unknown
