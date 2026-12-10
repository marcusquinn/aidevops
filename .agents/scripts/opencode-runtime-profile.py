#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read aidevops OpenCode runtime profiles for shell and setup adapters."""

import json
import os
import re
import shutil
import subprocess  # nosec B404 -- fixed `--version` argv probe only, never a shell
import sys
from pathlib import Path

# GH#38922: OpenCode 2 prints `opencode v2.3.0`; V1 prints a bare `1.19.6`.
# A word boundary cannot separate `v` from the major, so accept the prefix.
VERSION_PATTERN = re.compile(r'(?<![\w.])[vV]?(\d+)\.\d+\.\d+')


def profile_document():
    configured = os.environ.get('AIDEVOPS_OPENCODE_PROFILE_FILE')
    candidates = [
        Path(configured).expanduser() if configured else None,
        Path(__file__).resolve().parent.parent / 'configs' / 'opencode-runtime-profiles.json',
        Path.home() / '.aidevops' / 'agents' / 'configs' / 'opencode-runtime-profiles.json',
    ]
    for candidate in filter(None, candidates):
        try:
            with candidate.open('r', encoding='utf-8') as handle:
                document = json.load(handle)
            if document.get('schema') == 'aidevops-opencode-runtime-profiles/v1':
                return document
        except (FileNotFoundError, OSError, json.JSONDecodeError):
            continue
    raise SystemExit('OpenCode runtime profile document not found or invalid')


def selected_id(document):
    profile_id = os.environ.get('AIDEVOPS_OPENCODE_PROFILE', document['default'])
    if profile_id not in document['profiles']:
        raise SystemExit(f'Unknown OpenCode runtime profile: {profile_id}')
    return profile_id


def profile_for_version(document, version):
    match = re.search(r'\d+', version)
    if not match:
        return selected_id(document)
    profile_id = f'v{match.group(0)}'
    return profile_id if profile_id in document['profiles'] else selected_id(document)


def profile_for_major(document, major):
    """Map an OpenCode major to a known profile; newer majors use the newest contract."""
    known = {
        profile['major']: profile_id
        for profile_id, profile in document['profiles'].items()
        if isinstance(profile.get('major'), int)
    }
    if major in known:
        return known[major]
    if known and major > max(known):
        return known[max(known)]
    return ''


def installed_profile(document, binary=None):
    """Return the profile of the installed global OpenCode binary, or '' if unknown.

    This is the single installed-major detector shared by plugin setup, binary
    validation, agent config generation and the config verifier (GH#38922).
    """
    binary = binary or shutil.which('opencode')
    if not binary:
        return ''
    try:
        result = subprocess.run([binary, '--version'], capture_output=True, text=True,  # nosec B603
                                timeout=5, check=False)
    except (OSError, subprocess.SubprocessError):
        return ''
    output = f'{result.stdout}\n{result.stderr}'
    # t2891: a Claude CLI shadowing the `opencode` name is not an OpenCode major.
    if '(Claude Code)' in output:
        return ''
    match = VERSION_PATTERN.search(output)
    return profile_for_major(document, int(match.group(1))) if match else ''


def shared_config_profile(document):
    """Return the profile that governs the shared ~/.config/opencode config.

    An explicit AIDEVOPS_OPENCODE_PROFILE wins, except when it comes from an
    isolated runtime session whose OPENCODE_CONFIG targets another file. Then
    the installed global `opencode` decides, and the document default last.
    """
    override = os.environ.get('AIDEVOPS_OPENCODE_PROFILE')
    if override:
        session_config = os.environ.get('OPENCODE_CONFIG')
        shared_config = os.path.expanduser('~/.config/opencode/opencode.json')
        if not session_config or os.path.realpath(os.path.expanduser(session_config)) == os.path.realpath(
                shared_config):
            return override
        print(f'  Ignoring AIDEVOPS_OPENCODE_PROFILE={override} from isolated runtime session '
              f'(OPENCODE_CONFIG targets another file)', file=sys.stderr)
    return installed_profile(document) or document['default']


def format_value(value):
    """Render a profile field for shell consumers."""
    if isinstance(value, bool):
        return 'true' if value else 'false'
    if isinstance(value, (dict, list)):
        return json.dumps(value, separators=(',', ':'))
    return value


def profile_field(document, profile_id, field):
    try:
        return format_value(document['profiles'][profile_id][field])
    except KeyError as error:
        raise SystemExit(f'Unknown OpenCode profile field: {error.args[0]}') from error


def selected_command(document, args):
    profile_id = selected_id(document)
    return profile_field(document, profile_id, args[0]) if args else profile_id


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


def v2_runtime_readiness(_document, _args):
    """Check whether isolated OpenCode V2 has usable auth and a configured model (GH#42406)."""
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


USAGE = ('Usage: opencode-runtime-profile.py default | selected [FIELD] | detect VERSION | '
         'installed [BINARY] | shared | v2-readiness | get PROFILE FIELD')

# command -> (accepted argument counts, or None for any; handler(document, args))
COMMANDS = {
    'default': (None, lambda document, _args: document['default']),
    'selected': (None, selected_command),
    'detect': ((1,), lambda document, args: profile_for_version(document, args[0])),
    'installed': ((0, 1), lambda document, args: installed_profile(document, args[0] if args else None)),
    'shared': ((0,), lambda document, _args: shared_config_profile(document)),
    'v2-readiness': ((0,), v2_runtime_readiness),
    'get': ((2,), lambda document, args: profile_field(document, args[0], args[1])),
}


def main(argv):
    document = profile_document()
    command = argv[1] if len(argv) > 1 else 'selected'
    args = argv[2:]
    arities, handler = COMMANDS.get(command, ((), None))
    if handler is None or (arities is not None and len(args) not in arities):
        raise SystemExit(USAGE)
    print(handler(document, args))


if __name__ == '__main__':
    main(sys.argv)
