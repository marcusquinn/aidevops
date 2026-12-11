#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Check whether the isolated OpenCode V2 runtime has usable auth and a model (GH#42406, GH#42535)."""

import json
import os
import sys

_DIRECT_API_KEY_VARS = (
    'ANTHROPIC_API_KEY',
    'OPENAI_API_KEY',
    'OPENROUTER_API_KEY',
    'GEMINI_API_KEY',
    'GOOGLE_GENERATIVE_AI_API_KEY',
    'XAI_API_KEY',
    'DEEPSEEK_API_KEY',
)


def _non_empty(value):
    return value.strip() if isinstance(value, str) and value.strip() else None


def _read_regular_json(path):
    """Load a regular non-symlink JSON object, returning None if missing or invalid."""
    if not path or os.path.islink(path) or not os.path.isfile(path):
        return None
    try:
        with open(path, 'r', encoding='utf-8') as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _pool_accounts(providers, provider_name):
    entry = providers.get(provider_name)
    accounts = entry.get('accounts') if isinstance(entry, dict) else entry
    return accounts if isinstance(accounts, list) else []


def _v2_oauth_pool_has_usable_account(pool_path):
    data = _read_regular_json(pool_path) or {}
    providers = data.get('providers') if isinstance(data.get('providers'), dict) else data
    return any(
        isinstance(acct, dict) and acct.get('enabled', True) is not False and acct.get('status') != 'disabled'
        for name in ('anthropic', 'openai', 'xai')
        for acct in _pool_accounts(providers, name)
    )


def _v2_auth_json_has_credentials(auth_path):
    data = _read_regular_json(auth_path) or {}
    return any(isinstance(value, dict) and bool(value) for value in data.values())


def _has_direct_provider_api_key():
    return any((val := (os.environ.get(var) or '').strip()) and val != 'aidevops-oauth-pool' for var in _DIRECT_API_KEY_VARS)


def _v2_config_has_model(config_path):
    data = _read_regular_json(config_path) or {}
    if _non_empty(data.get('model')):
        return True
    agents = data.get('agents') if isinstance(data.get('agents'), dict) else {}
    return any(
        isinstance(agents.get(name), dict) and bool(_non_empty(agents[name].get('model')))
        for name in (data.get('default_agent'), 'Build+')
        if isinstance(name, str)
    )


def _is_non_free_model(provider_id, model_id):
    prov = _non_empty(provider_id)
    mod = _non_empty(model_id)
    return bool(prov and mod and prov != 'opencode' and not mod.endswith('-free'))


def _v2_state_has_model(state_home):
    """Return True when V2 state/opencode/model.json records a non-free recent model."""
    data = _read_regular_json(os.path.join(state_home, 'opencode', 'model.json')) or {}
    recent = data.get('recent') if isinstance(data.get('recent'), list) else []
    return any(
        isinstance(entry, dict) and _is_non_free_model(entry.get('providerID'), entry.get('modelID'))
        for entry in recent
    )


def resolve_v2_oauth_pool(v2_root):
    """Resolve the OAuth pool path for OpenCode V2 (unified ~/.aidevops/oauth-pool.json by default, GH#42570)."""
    explicit_pool = (os.environ.get('AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE') or '').strip()
    if explicit_pool:
        return explicit_pool
    if (os.environ.get('AIDEVOPS_OPENCODE_V2_ROOT') or '').strip():
        return os.path.join(v2_root, 'auth', 'oauth-pool.json')
    unified = (os.environ.get('AIDEVOPS_OAUTH_POOL_FILE') or '').strip() or os.path.expanduser('~/.aidevops/oauth-pool.json')
    legacy = os.path.join(v2_root, 'auth', 'oauth-pool.json')
    if os.path.isfile(unified) or not os.path.isfile(legacy):
        return unified
    return legacy


def _has_usable_v2_oauth_pool(v2_root, v2_pool):
    if _v2_oauth_pool_has_usable_account(v2_pool):
        return True
    if (os.environ.get('AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE') or '').strip():
        return False
    legacy_pool = os.path.join(v2_root, 'auth', 'oauth-pool.json')
    return v2_pool != legacy_pool and _v2_oauth_pool_has_usable_account(legacy_pool)


def check_v2_readiness(headless=False):
    """Return (ready_bool, reasons_list) for the isolated OpenCode V2 runtime."""
    v2_root = os.environ.get('AIDEVOPS_OPENCODE_V2_ROOT') or os.path.expanduser('~/.aidevops/runtimes/opencode-v2')
    v2_pool = resolve_v2_oauth_pool(v2_root)
    v2_config_home = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG_HOME') or os.path.join(v2_root, 'config')
    v2_config_dir = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG_DIR') or os.path.join(v2_config_home, 'opencode')
    v2_config = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG') or os.path.join(v2_config_dir, 'opencode.json')
    v2_data_home = os.environ.get('AIDEVOPS_OPENCODE_V2_DATA_HOME') or os.path.join(v2_root, 'data')
    v2_state_home = os.environ.get('AIDEVOPS_OPENCODE_V2_STATE_HOME') or os.path.join(v2_root, 'state')

    has_auth = (
        _has_usable_v2_oauth_pool(v2_root, v2_pool)
        or _v2_auth_json_has_credentials(os.path.join(v2_data_home, 'opencode', 'auth.json'))
        or _has_direct_provider_api_key()
    )
    has_model = headless or _v2_config_has_model(v2_config) or _v2_state_has_model(v2_state_home)
    reasons = [
        reason for ok, reason in (
            (has_auth, 'no V2 auth configured'),
            (has_model, 'no model in V2 opencode.json or state/opencode/model.json'),
        ) if not ok
    ]
    return not reasons, reasons


def is_v2_tui_ready():
    """Return True when V2 is explicitly requested or passes TUI readiness."""
    return os.environ.get('AIDEVOPS_OPENCODE_PROFILE', '').strip() == 'v2' or check_v2_readiness(headless=False)[0]


def v2_runtime_readiness(headless=False):
    """Return 'ready' when isolated V2 has usable auth (and a model for TUI), else exit 1."""
    ready, reasons = check_v2_readiness(headless=headless)
    if ready:
        return 'ready'
    print('; '.join(reasons))
    raise SystemExit(1)


if __name__ == '__main__':
    print(v2_runtime_readiness(headless='--headless' in sys.argv[1:]))
    sys.exit(0)
