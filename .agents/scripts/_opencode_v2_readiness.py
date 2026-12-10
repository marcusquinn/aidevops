#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Check whether the isolated OpenCode V2 runtime has usable auth and a model (GH#42406)."""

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


def _v2_oauth_pool_has_usable_account(pool_path):
    data = _read_regular_json(pool_path)
    if data is None:
        return False
    providers = data.get('providers')
    if not isinstance(providers, dict):
        providers = data
    for provider in ('anthropic', 'openai'):
        entry = providers.get(provider)
        accounts = entry.get('accounts') if isinstance(entry, dict) else (entry if isinstance(entry, list) else [])
        if not isinstance(accounts, list):
            continue
        for acct in accounts:
            if isinstance(acct, dict) and acct.get('enabled', True) is not False and acct.get('status') != 'disabled':
                return True
    return False


def _v2_auth_json_has_credentials(auth_path):
    data = _read_regular_json(auth_path)
    if not data:
        return False
    return any(isinstance(value, dict) and bool(value) for value in data.values())


def _has_direct_provider_api_key():
    for var in _DIRECT_API_KEY_VARS:
        val = (os.environ.get(var) or '').strip()
        if val and val != 'aidevops-oauth-pool':
            return True
    return False


def _v2_config_has_model(config_path):
    data = _read_regular_json(config_path)
    if not data:
        return False
    model = data.get('model')
    if isinstance(model, str) and model.strip():
        return True
    agents = data.get('agents')
    if isinstance(agents, dict):
        default_agent = data.get('default_agent')
        for name in (default_agent, 'Build+'):
            if isinstance(name, str) and isinstance(agents.get(name), dict):
                agent_model = agents[name].get('model')
                if isinstance(agent_model, str) and agent_model.strip():
                    return True
    return False


def v2_runtime_readiness():
    """Return 'ready' when isolated V2 has usable auth and a model, else exit 1 with reason."""
    v2_root = os.environ.get('AIDEVOPS_OPENCODE_V2_ROOT') or os.path.expanduser('~/.aidevops/runtimes/opencode-v2')
    v2_pool = os.environ.get('AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE') or os.path.join(v2_root, 'auth', 'oauth-pool.json')
    v2_config_home = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG_HOME') or os.path.join(v2_root, 'config')
    v2_config_dir = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG_DIR') or os.path.join(v2_config_home, 'opencode')
    v2_config = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG') or os.path.join(v2_config_dir, 'opencode.json')
    v2_data_home = os.environ.get('AIDEVOPS_OPENCODE_V2_DATA_HOME') or os.path.join(v2_root, 'data')
    v2_auth_json = os.path.join(v2_data_home, 'opencode', 'auth.json')

    has_auth = (
        _v2_oauth_pool_has_usable_account(v2_pool)
        or _v2_auth_json_has_credentials(v2_auth_json)
        or _has_direct_provider_api_key()
    )
    has_model = _v2_config_has_model(v2_config)
    if has_auth and has_model:
        return 'ready'
    reasons = []
    if not has_auth:
        reasons.append('no V2 auth configured')
    if not has_model:
        reasons.append('no model in V2 opencode.json')
    print('; '.join(reasons))
    raise SystemExit(1)


if __name__ == '__main__':
    print(v2_runtime_readiness())
    sys.exit(0)
