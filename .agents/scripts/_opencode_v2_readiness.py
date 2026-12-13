#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Check whether the isolated OpenCode V2 runtime has usable auth and a model (GH#42406, GH#42535)."""

import json
import os
from pathlib import Path
import sqlite3
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
from opencode_v2_route_policy import route_errors  # noqa: E402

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
    return value.strip() if isinstance(value, str) else ''


def _read_regular_json(path):
    """Load a regular non-symlink JSON object, treating missing inputs as empty."""
    if os.path.islink(path) or not os.path.isfile(path):
        return {}
    try:
        with open(path, 'r', encoding='utf-8') as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def _pool_accounts(providers, provider_name):
    entry = providers.get(provider_name)
    accounts = entry.get('accounts') if isinstance(entry, dict) else entry
    return accounts if isinstance(accounts, list) else []


def _pool_providers(pool_path):
    data = _read_regular_json(pool_path)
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
    auth = _read_regular_json(root / 'auth.json')
    providers = {name for name, entry in auth.items() if isinstance(entry, dict)
                 and any(_non_empty(entry.get(field)) for field in ('key', 'access', 'refresh', 'token'))}
    # The Buzz proxy deliberately strips direct API keys from the child.
    if not acp:
        providers.update(name for var, name in _DIRECT_API_KEY_VARS.items()
                         if _non_empty(os.getenv(var)) not in ('', 'aidevops-oauth-pool'))
    return providers | _pool_providers(pool_path) | _native_providers(root / 'opencode.db')


def _is_non_free_model(provider_id, model_id):
    prov = _non_empty(provider_id)
    mod = _non_empty(model_id)
    return all((prov, mod, prov != 'opencode', not mod.endswith('-free')))


def _state_model(state_home):
    """State can seed the TUI, but isn't a configured ACP route."""
    data = _read_regular_json(os.path.join(state_home, 'opencode', 'model.json'))
    recent = data.get('recent') if isinstance(data.get('recent'), list) else []
    for entry in recent:
        if isinstance(entry, dict) and _is_non_free_model(entry.get('providerID'), entry.get('modelID')):
            return entry['providerID'] + '/' + entry['modelID']
    return None


def resolve_v2_oauth_pool(v2_root):
    """Resolve the OAuth pool path for OpenCode V2 (unified ~/.aidevops/oauth-pool.json by default, GH#42570)."""
    explicit_pool = _non_empty(os.getenv('AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE'))
    if explicit_pool:
        return explicit_pool
    if _non_empty(os.getenv('AIDEVOPS_OPENCODE_V2_ROOT')):
        return os.path.join(v2_root, 'auth', 'oauth-pool.json')
    unified = _non_empty(os.getenv('AIDEVOPS_OAUTH_POOL_FILE')) or os.path.expanduser('~/.aidevops/oauth-pool.json')
    legacy = os.path.join(v2_root, 'auth', 'oauth-pool.json')
    if os.path.isfile(unified) or not os.path.isfile(legacy):
        return unified
    return legacy


def _v2_path(key, *default):
    return os.getenv('AIDEVOPS_OPENCODE_V2_' + key) or os.path.join(*default)


def _endpoint_providers(config):
    """Custom providers the operator declared with their own package and endpoint.

    For example, a local OpenAI-compatible server. Their authentication is the
    endpoint's concern; the route policy still applies. A built-in provider with
    only a base-URL override still needs credentials (GH#42798).
    """
    providers = config.get('provider')
    if not isinstance(providers, dict):
        return set()
    return {name for name, entry in providers.items()
            if isinstance(entry, dict) and _non_empty(entry.get('npm'))
            and isinstance(entry.get('options'), dict)
            and _non_empty(entry['options'].get('baseURL'))}


def _v2_route(headless=False, acp=False, model_override=None):
    root = _v2_path('ROOT', os.path.expanduser('~/.aidevops/runtimes/opencode-v2'))
    home = _v2_path('CONFIG_HOME', root, 'config')
    directory = _v2_path('CONFIG_DIR', home, 'opencode')
    config = _read_regular_json(_v2_path('CONFIG', directory, 'opencode.json'))
    agent = _non_empty(config.get('default_agent')) or 'Build+'
    agents = config.get('agents')
    profile = agents.get(agent) if isinstance(agents, dict) else None
    # A per-member pin replaces the shared default and passes the same checks.
    model = _non_empty(model_override) or _non_empty(config.get('model'))
    if not model and isinstance(profile, dict):
        model = _non_empty(profile.get('model'))
    if not any((model, headless, acp)):
        model = _state_model(_v2_path('STATE_HOME', root, 'state'))
    authenticated = _authenticated_providers(_v2_path('DATA_HOME', root, 'data'), resolve_v2_oauth_pool(root), acp)
    authenticated |= _endpoint_providers(config)
    return {'agent': agent, 'model': model}, route_errors(config, authenticated, model, headless, acp)


def check_v2_readiness(headless=False):
    """Return (ready_bool, reasons_list) for the isolated OpenCode V2 runtime."""
    _, reasons = _v2_route(headless)
    return not reasons, reasons


def is_v2_tui_ready():
    """Return True when V2 is explicitly requested or passes TUI readiness."""
    return os.environ.get('AIDEVOPS_OPENCODE_PROFILE', '').strip() == 'v2' or check_v2_readiness(headless=False)[0]


def v2_runtime_readiness(headless=False, acp=False, model_override=None):
    """ACP receives the exact route checked, not a second config snapshot."""
    route, reasons = _v2_route(headless, acp, model_override)
    if not reasons:
        return json.dumps(route) if acp else 'ready'
    print('; '.join(reasons))
    raise SystemExit(1)


if __name__ == '__main__':
    print(v2_runtime_readiness(headless='--headless' in sys.argv[1:]))
    sys.exit(0)
