#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Check whether the isolated OpenCode V2 runtime has usable auth and a model (GH#42406, GH#42535)."""

import json
import os
from pathlib import Path
import sqlite3
import sys

_DIRECT_API_KEY_VARS = {
    'ANTHROPIC_API_KEY': 'anthropic',
    'OPENAI_API_KEY': 'openai',
    'OPENROUTER_API_KEY': 'openrouter',
    'GEMINI_API_KEY': 'google',
    'GOOGLE_GENERATIVE_AI_API_KEY': 'google',
    'XAI_API_KEY': 'xai',
    'DEEPSEEK_API_KEY': 'deepseek',
}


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


def _pool_providers(pool_path):
    data = _read_regular_json(pool_path) or {}
    providers = data.get('providers') if isinstance(data.get('providers'), dict) else data
    return {
        name for name in ('anthropic', 'openai', 'xai')
        for acct in _pool_accounts(providers, name)
        if isinstance(acct, dict) and acct.get('enabled', True) is not False and acct.get('status') != 'disabled'
    }


def _native_providers(path):
    """Read V2 integration IDs only, never credential values."""
    if path.is_symlink() or not path.is_file():
        return set()
    try:
        db = sqlite3.connect(path.absolute().as_uri() + '?mode=ro', uri=True, timeout=1)
        try:
            return {row[0] for row in db.execute(
                'SELECT DISTINCT integration_id FROM credential WHERE active=1 AND integration_id IS NOT NULL'
            )}
        finally:
            db.close()
    except sqlite3.Error:
        return set()


def _authenticated_providers(data_home, pool_path, acp):
    root = Path(data_home) / 'opencode'
    auth = _read_regular_json(root / 'auth.json') or {}
    providers = {name for name, entry in auth.items() if isinstance(entry, dict)
                 and any(_non_empty(entry.get(field)) for field in ('key', 'access', 'refresh', 'token'))}
    # The Buzz proxy deliberately strips direct API keys from the child.
    if not acp:
        providers.update(name for var, name in _DIRECT_API_KEY_VARS.items()
                         if _non_empty(os.getenv(var)) not in (None, 'aidevops-oauth-pool'))
    return providers | _pool_providers(pool_path) | _native_providers(root / 'opencode.db')


def _allowlist(key):
    return {item.strip() for item in os.getenv(key, '').split(',') if item.strip()}


def _allowed(config, provider, model, headless):
    enabled = config.get('enabled_providers')
    disabled = config.get('disabled_providers', [])
    if not isinstance(disabled, list) or provider in disabled:
        return False
    if enabled is not None and (not isinstance(enabled, list) or provider not in enabled):
        return False
    providers = _allowlist('AIDEVOPS_PROVIDER_ALLOWLIST')
    models = _allowlist('AIDEVOPS_MODEL_ALLOWLIST')
    workers = _allowlist('AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST') if headless else set()
    if (providers and provider not in providers) or (workers and provider not in workers):
        return False
    if models and not any(item == model if model else item.startswith(provider + '/') for item in models):
        return False
    return provider not in ('opencode', 'openrouter') or bool(providers or workers or models or enabled)


def _is_non_free_model(provider_id, model_id):
    prov = _non_empty(provider_id)
    mod = _non_empty(model_id)
    return bool(prov and mod and prov != 'opencode' and not mod.endswith('-free'))


def _state_model(state_home):
    """State can seed the TUI, but isn't a configured ACP route."""
    data = _read_regular_json(os.path.join(state_home, 'opencode', 'model.json')) or {}
    recent = data.get('recent') if isinstance(data.get('recent'), list) else []
    for entry in recent:
        if isinstance(entry, dict) and _is_non_free_model(entry.get('providerID'), entry.get('modelID')):
            return entry['providerID'] + '/' + entry['modelID']
    return None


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


def _v2_route(headless=False, acp=False):
    v2_root = os.environ.get('AIDEVOPS_OPENCODE_V2_ROOT') or os.path.expanduser('~/.aidevops/runtimes/opencode-v2')
    v2_pool = resolve_v2_oauth_pool(v2_root)
    v2_config_home = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG_HOME') or os.path.join(v2_root, 'config')
    v2_config_dir = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG_DIR') or os.path.join(v2_config_home, 'opencode')
    v2_config = os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG') or os.path.join(v2_config_dir, 'opencode.json')
    v2_data_home = os.environ.get('AIDEVOPS_OPENCODE_V2_DATA_HOME') or os.path.join(v2_root, 'data')
    v2_state_home = os.environ.get('AIDEVOPS_OPENCODE_V2_STATE_HOME') or os.path.join(v2_root, 'state')

    config = _read_regular_json(v2_config) or {}
    agent = _non_empty(config.get('default_agent')) or 'Build+'
    agents = config.get('agents')
    profile = agents.get(agent) if isinstance(agents, dict) else None
    model = _non_empty(config.get('model'))
    if not model and isinstance(profile, dict):
        model = _non_empty(profile.get('model'))
    if not model and not headless and not acp:
        model = _state_model(v2_state_home)
    authenticated = _authenticated_providers(v2_data_home, v2_pool, acp)
    reasons = []
    if model:
        provider, _, name = model.partition('/')
        if not provider or not name:
            reasons.append('V2 model must be provider/model')
        elif not _allowed(config, provider, model, headless):
            reasons.append(f'V2 provider/model not allowed: {model}')
        elif provider not in authenticated:
            reasons.append(f'no V2 auth configured for {provider}')
    else:
        if not any(_allowed(config, p, None, headless) for p in authenticated):
            reasons.append('no V2 auth configured for an allowed provider')
        if acp or not headless:
            reasons.append('no model in V2 opencode.json' + ('' if acp else ' or state/opencode/model.json'))
    return {'agent': agent, 'model': model}, reasons


def check_v2_readiness(headless=False):
    """Return (ready_bool, reasons_list) for the isolated OpenCode V2 runtime."""
    _, reasons = _v2_route(headless)
    return not reasons, reasons


def is_v2_tui_ready():
    """Return True when V2 is explicitly requested or passes TUI readiness."""
    return os.environ.get('AIDEVOPS_OPENCODE_PROFILE', '').strip() == 'v2' or check_v2_readiness(headless=False)[0]


def v2_runtime_readiness(headless=False, acp=False):
    """ACP receives the exact route checked, not a second config snapshot."""
    route, reasons = _v2_route(headless, acp)
    if not reasons:
        return json.dumps(route) if acp else 'ready'
    print('; '.join(reasons))
    raise SystemExit(1)


if __name__ == '__main__':
    print(v2_runtime_readiness(headless='--headless' in sys.argv[1:]))
    sys.exit(0)
