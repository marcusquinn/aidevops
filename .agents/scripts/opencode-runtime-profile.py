#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read aidevops OpenCode runtime profiles for shell and setup adapters."""

import importlib.util
import json
import os
import re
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


def _v2_runtime_roots():
    """Return normalized roots belonging to the isolated OpenCode V2 runtime."""
    roots = []
    for raw in (os.environ.get('AIDEVOPS_OPENCODE_V2_ROOT'), '~/.aidevops/runtimes/opencode-v2'):
        if not raw:
            continue
        expanded = os.path.normpath(os.path.expanduser(raw))
        roots.append(expanded)
        resolved = os.path.realpath(expanded)
        if resolved not in roots:
            roots.append(resolved)
    return roots


def _path_is_within(candidate, root):
    return candidate == root or candidate.startswith(root + os.sep)


def _path_is_v2_owned(path):
    """Return True when path (or its realpath) lies inside an isolated V2 runtime."""
    if not path:
        return False
    marker = os.path.join('.aidevops', 'runtimes', 'opencode-v2')
    expanded = os.path.normpath(os.path.expanduser(path))
    forms = (expanded, os.path.realpath(expanded))
    roots = _v2_runtime_roots()
    for form in forms:
        if any(_path_is_within(form, root) for root in roots):
            return True
        if form.endswith(os.sep + marker) or (os.sep + marker + os.sep) in form:
            return True
    return False


def _find_global_opencode_binary():
    """Find the first global `opencode` on PATH, skipping isolated V2 runtime bins."""
    path_env = os.environ.get('PATH', '')
    for entry in path_env.split(os.pathsep):
        if not entry:
            continue
        candidate = os.path.join(entry, 'opencode')
        if not (os.path.isfile(candidate) and os.access(candidate, os.X_OK)):
            continue
        if _path_is_v2_owned(candidate):
            continue
        return candidate
    return None


def installed_profile(document, binary=None):
    """Return the profile of the installed global OpenCode binary, or '' if unknown.

    This is the single installed-major detector shared by plugin setup, binary
    validation, agent config generation and the config verifier (GH#38922).
    """
    binary = binary or _find_global_opencode_binary()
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


def _isolated_session_reason():
    """Return a non-empty reason when ambient env marks an isolated runtime session."""
    session_config = os.environ.get('OPENCODE_CONFIG')
    if session_config:
        shared_config = os.path.expanduser('~/.config/opencode/opencode.json')
        if os.path.realpath(os.path.expanduser(session_config)) != os.path.realpath(shared_config):
            return 'OPENCODE_CONFIG targets another file'
    if _path_is_v2_owned(os.environ.get('OPENCODE_CONFIG_DIR')):
        return 'OPENCODE_CONFIG_DIR targets isolated V2 runtime'
    if _path_is_v2_owned(os.environ.get('XDG_CONFIG_HOME')):
        return 'XDG_CONFIG_HOME targets isolated V2 runtime'
    return ''


def _resolve_v2_shared_override(installed):
    """Evaluate AIDEVOPS_OPENCODE_PROFILE=v2 against the global opencode binary."""
    if installed == 'v1':
        print('  Ignoring AIDEVOPS_OPENCODE_PROFILE=v2 for shared ~/.config/opencode/opencode.json '
              '(global opencode is V1; isolated opencode2 uses its own config)', file=sys.stderr)
        return 'v1'
    if installed == 'v2' or os.environ.get('AIDEVOPS_OPENCODE_GLOBAL_V2') == '1':
        return 'v2'
    print('  Ignoring AIDEVOPS_OPENCODE_PROFILE=v2 for shared ~/.config/opencode/opencode.json '
          '(set AIDEVOPS_OPENCODE_GLOBAL_V2=1 to write V2 schema without a global V2 binary)',
          file=sys.stderr)
    return 'v1'


def _resolve_shared_override(document, override, installed):
    """Evaluate AIDEVOPS_OPENCODE_PROFILE for ~/.config/opencode/opencode.json."""
    reason = _isolated_session_reason()
    if reason:
        print(f'  Ignoring AIDEVOPS_OPENCODE_PROFILE={override} from isolated runtime session '
              f'({reason})', file=sys.stderr)
        return None
    if override == 'v2':
        return _resolve_v2_shared_override(installed)
    return override if override in document['profiles'] else None


def shared_config_profile(document):
    """Return the profile that governs the shared ~/.config/opencode config.

    Shared ~/.config/opencode/opencode.json belongs to the global `opencode`
    binary. Explicit AIDEVOPS_OPENCODE_PROFILE=v1 rollback always wins; V2 is
    emitted only when global `opencode` probes as 2.x, or when
    AIDEVOPS_OPENCODE_GLOBAL_V2=1 is explicitly set while global `opencode` is
    not 1.x. Missing/unparseable global binaries fail safe to v1 rather than
    inheriting document['default'] (GH#42542).
    """
    installed = installed_profile(document)
    override = os.environ.get('AIDEVOPS_OPENCODE_PROFILE')
    if override:
        resolved = _resolve_shared_override(document, override, installed)
        if resolved:
            return resolved
    return installed or 'v1'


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


def v2_runtime_readiness(_document, args):
    """Delegate isolated OpenCode V2 readiness checks to _opencode_v2_readiness.py (GH#42406, GH#42535)."""
    if args and args != ['--headless']:
        raise SystemExit(USAGE)
    helper_path = Path(__file__).resolve().parent / '_opencode_v2_readiness.py'
    spec = importlib.util.spec_from_file_location('_opencode_v2_readiness', helper_path)
    if spec is None or spec.loader is None:
        raise SystemExit(f'OpenCode V2 readiness helper not found: {helper_path}')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.v2_runtime_readiness(headless=bool(args))


USAGE = ('Usage: opencode-runtime-profile.py default | selected [FIELD] | detect VERSION | '
         'installed [BINARY] | shared | v2-readiness [--headless] | get PROFILE FIELD')

# command -> (accepted argument counts, or None for any; handler(document, args))
COMMANDS = {
    'default': (None, lambda document, _args: document['default']),
    'selected': (None, selected_command),
    'detect': ((1,), lambda document, args: profile_for_version(document, args[0])),
    'installed': ((0, 1), lambda document, args: installed_profile(document, args[0] if args else None)),
    'shared': ((0,), lambda document, _args: shared_config_profile(document)),
    'v2-readiness': ((0, 1), v2_runtime_readiness),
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
