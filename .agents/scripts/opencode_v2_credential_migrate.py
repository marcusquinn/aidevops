#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Audit V1->V2 provider credential parity and migrate V1 API keys into V2 (GH#42529)."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import sys
from typing import Any

_LIB_DIR = str(Path(__file__).resolve().parent / "lib")
if _LIB_DIR not in sys.path:
    sys.path.insert(0, _LIB_DIR)

from opencode_v2_credential_io import (  # noqa: E402
    CredentialPaths,
    connect_api_key,
    fetch_v2_integrations,
    load_loopback_service,
    load_v1_api_key,
)
from opencode_v2_jsonc import resolve_v1_opencode_config  # noqa: E402
from opencode_v2_credential_parity import (  # noqa: E402
    compute_parity,
    oauth_enrol_hint,
    partition_requested,
    print_audit,
)


def _v2_root() -> Path:
    return Path(
        os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
        or str(Path.home() / ".aidevops" / "runtimes" / "opencode-v2")
    ).expanduser()


def _resolve_v2_config() -> Path:
    for env_name, suffix in (
        ("AIDEVOPS_OPENCODE_V2_CONFIG", ()),
        ("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", ("opencode.json",)),
        ("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", ("opencode", "opencode.json")),
    ):
        val = os.environ.get(env_name, "").strip()
        if val:
            return Path(val).expanduser().joinpath(*suffix)
    return _v2_root() / "config" / "opencode" / "opencode.json"


def _pick_path(override: str, env_var: str, suffix: tuple[str, ...], fallback: Path) -> Path:
    if override:
        return Path(override).expanduser()
    env_val = os.environ.get(env_var, "").strip()
    return Path(env_val).expanduser().joinpath(*suffix) if env_val else fallback


def _resolve_v2_pool(override: str, root: Path) -> Path:
    if override:
        return Path(override).expanduser()
    explicit_pool = os.environ.get("AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE", "").strip()
    if explicit_pool:
        return Path(explicit_pool).expanduser()
    auth_home = os.environ.get("AIDEVOPS_OPENCODE_V2_AUTH_HOME", "").strip()
    if auth_home:
        return Path(auth_home).expanduser() / "oauth-pool.json"
    legacy = root / "auth" / "oauth-pool.json"
    if os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip():
        return legacy
    unified = Path(os.environ.get("AIDEVOPS_OAUTH_POOL_FILE", "").strip() or str(Path.home() / ".aidevops" / "oauth-pool.json")).expanduser()
    return unified if (unified.is_file() or not legacy.is_file()) else legacy


def _resolve_paths(args: argparse.Namespace) -> CredentialPaths:
    root = _v2_root()
    return CredentialPaths(
        v1_auth=_pick_path(args.v1_auth, "", (), Path.home() / ".local" / "share" / "opencode" / "auth.json"),
        v1_config=resolve_v1_opencode_config(args.v1_config),
        v2_config=_pick_path(args.v2_config, "", (), _resolve_v2_config()),
        v2_pool=_resolve_v2_pool(args.v2_pool, root),
        service_json=_pick_path(args.service_json, "AIDEVOPS_OPENCODE_V2_STATE_HOME", ("opencode", "service.json"), root / "state" / "opencode" / "service.json"),
    )


def _confirm_migration(provider_ids: list[str]) -> bool:
    if not sys.stdin.isatty():
        print("No interactive terminal to confirm; rerun with --yes to migrate API keys.", file=sys.stderr)
        return False
    prompt = f"Migrate {len(provider_ids)} API key(s) from V1 auth.json into V2 ({', '.join(provider_ids)})? [y/N] "
    try:
        return input(prompt).strip().lower() in ("y", "yes")
    except EOFError:
        return False


def _print_missing_oauth_hints(report: dict[str, Any]) -> None:
    if not report["missing_oauth"]:
        return
    print("OAuth providers require independent V2 enrolment (never copied from V1):")
    for item in report["missing_oauth"]:
        print(f"  - {item['id']}: {item['hint']}")


def _print_missing_custom_providers(report: dict[str, Any]) -> None:
    custom = report.get("missing_custom_providers") or []
    if not custom:
        return
    print(
        f"Custom V1 provider configs absent from V2 providers ({len(custom)} — "
        "V2 uses `providers` with `package`/`settings.baseURL`):"
    )
    for pid in custom:
        print(f"  - {pid} [custom-config]")


def _dry_run_note(supports_key: bool | None, service_online: bool) -> str:
    if supports_key is True:
        return "ready"
    if supports_key is False:
        return "unsupported-key-method"
    return "unlisted-in-v2" if service_online else "service-offline"


def _print_dry_run(
    api_targets: list[str], missing_by_id: dict[str, dict[str, Any]], report: dict[str, Any]
) -> int:
    print(f"Dry run: {len(api_targets)} V1 API-key provider(s) would be migrated to V2:")
    service_online = bool(report.get("service_online"))
    for pid in api_targets:
        note = _dry_run_note(missing_by_id[pid]["supports_key"], service_online)
        print(f"  + {pid} [api] ({note})")
    _print_missing_oauth_hints(report)
    _print_missing_custom_providers(report)
    return 0


def _submit_api_keys(
    migratable: list[str], paths: CredentialPaths, service: tuple[str, dict[str, str]]
) -> int:
    base_url, headers = service
    failures = 0
    for pid in migratable:
        api_key = load_v1_api_key(paths.v1_auth, pid)
        if not api_key:
            print(f"  - {pid}: skipped (no V1 API key)")
            failures += 1
            continue
        ok, detail = connect_api_key(base_url, headers, pid, api_key)
        del api_key
        print(
            f"  {'+' if ok else '!'} {pid}: {'migrated' if ok else 'migration failed'} ({detail})",
            file=sys.stdout if ok else sys.stderr,
        )
        failures += int(not ok)

    refreshed = fetch_v2_integrations(base_url, headers) or {}
    verified = [pid for pid in migratable if refreshed.get(pid, {}).get("connections")]
    if verified:
        print(f"Verified connected in V2 /api/integration: {', '.join(verified)}")
    return 1 if failures else 0


def _run_live_migrate(
    args: argparse.Namespace,
    paths: CredentialPaths,
    api_targets: list[str],
    report: dict[str, Any],
) -> int:
    missing_by_id = {item["id"]: item for item in report["missing_api"]}
    if args.dry_run:
        return _print_dry_run(api_targets, missing_by_id, report)
    service = load_loopback_service(paths.service_json)
    if service is None or not report["service_online"]:
        print("V2 service is offline or not on loopback; start opencode2 before migrating API keys.", file=sys.stderr)
        return 1
    migratable = [pid for pid in api_targets if missing_by_id[pid]["supports_key"] is not False]
    if not migratable or (not args.yes and not _confirm_migration(migratable)):
        return 1
    rc = _submit_api_keys(migratable, paths, service)
    _print_missing_oauth_hints(report)
    return rc


def _cmd_migrate(args: argparse.Namespace, paths: CredentialPaths) -> int:
    if paths.v1_auth.is_symlink() or paths.service_json.is_symlink():
        print("Refusing symlink V1 auth or V2 service file.", file=sys.stderr)
        return 1
    report = compute_parity(paths)
    api_targets, oauth_req, present, unknown = partition_requested(
        list(dict.fromkeys(args.provider)), report
    )
    if oauth_req:
        print("Refusing to copy OAuth tokens from V1 into V2; enrol independently:")
        for pid in oauth_req:
            print(f"  - {pid}: {oauth_enrol_hint(pid, paths.v2_pool)}")
    if present:
        print(f"Already configured in V2: {', '.join(present)}")
    if unknown:
        print(f"No V1 API key found for provider(s): {', '.join(unknown)}", file=sys.stderr)
    if api_targets:
        return _run_live_migrate(args, paths, api_targets, report)
    if (oauth_req and not args.dry_run) or unknown:
        return 1
    if not oauth_req:
        print("0 V1 API-key providers need migration into V2.")
        _print_missing_oauth_hints(report)
        _print_missing_custom_providers(report)
    return 0


def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Audit V1->V2 provider credential parity and migrate V1 API keys into V2"
    )
    parser.add_argument("--v1-auth", default="", help="Path to V1 auth.json")
    parser.add_argument("--v1-config", default="", help="Path to V1 opencode.json")
    parser.add_argument("--v2-config", default="", help="Path to V2 opencode.json")
    parser.add_argument("--v2-pool", default="", help="Path to V2 oauth-pool.json")
    parser.add_argument("--service-json", default="", help="Path to V2 service.json")
    sub = parser.add_subparsers(dest="command", required=True)
    p_audit = sub.add_parser("audit", help="Report V1 provider credentials missing in V2")
    p_audit.add_argument("--format", choices=("text", "summary", "json"), default="text")
    p_mig = sub.add_parser("migrate", help="Migrate V1 API-key credentials into V2 via loopback API")
    p_mig.add_argument("--provider", action="append", default=[], help="Migrate only specific provider ID(s)")
    p_mig.add_argument("--dry-run", action="store_true", help="Preview without modifying V2 credentials")
    p_mig.add_argument("--yes", "-y", action="store_true", help="Skip interactive confirmation prompt")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = _parse_args(argv)
    paths = _resolve_paths(args)
    if args.command == "audit":
        print_audit(compute_parity(paths), args.format)
        return 0
    return _cmd_migrate(args, paths)


if __name__ == "__main__":
    sys.exit(main())
