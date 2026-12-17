#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared-config OpenCode V1/V2 isolation guards (GH#42542).

Keeps ~/.config/opencode/opencode.json aligned with the global `opencode`
binary while ignoring isolated `~/.aidevops/runtimes/opencode-v2/` shims,
PATH entries, and session overrides.
"""

import os
import sys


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


def path_is_v2_owned(path):
    """Return True when path (or its realpath) lies inside an isolated V2 runtime."""
    if not path:
        return False
    marker = os.path.join('.aidevops', 'runtimes', 'opencode-v2')
    expanded = os.path.normpath(os.path.expanduser(path))
    roots = _v2_runtime_roots()
    for form in (expanded, os.path.realpath(expanded)):
        if any(_path_is_within(form, root) for root in roots):
            return True
        if form.endswith(os.sep + marker) or (os.sep + marker + os.sep) in form:
            return True
    return False


RETIRED_V1_SHIM_MARKER = b'# aidevops-opencode-v1-retired-shim'


def is_retired_v1_shim(path):
    """Return True when path is an aidevops-managed retired-V1 opencode -> opencode2 shim (GH#43206)."""
    if not path or not os.path.isfile(path):
        return False
    try:
        with open(path, 'rb') as handle:
            return RETIRED_V1_SHIM_MARKER in handle.read(512)
    except OSError:
        return False


def find_global_opencode_binary():
    """Find the first global `opencode` on PATH, skipping isolated V2 and retired-V1 shims."""
    path_env = os.environ.get('PATH', '')
    for entry in path_env.split(os.pathsep):
        if not entry:
            continue
        candidate = os.path.join(entry, 'opencode')
        if (
            os.path.isfile(candidate)
            and os.access(candidate, os.X_OK)
            and not path_is_v2_owned(candidate)
            and not is_retired_v1_shim(candidate)
        ):
            return candidate
    return None


def _isolated_session_reason():
    """Return a non-empty reason when ambient env marks an isolated runtime session."""
    session_config = os.environ.get('OPENCODE_CONFIG')
    if session_config:
        shared_config = os.path.expanduser('~/.config/opencode/opencode.json')
        if os.path.realpath(os.path.expanduser(session_config)) != os.path.realpath(shared_config):
            return 'OPENCODE_CONFIG targets another file'
    if path_is_v2_owned(os.environ.get('OPENCODE_CONFIG_DIR')):
        return 'OPENCODE_CONFIG_DIR targets isolated V2 runtime'
    if path_is_v2_owned(os.environ.get('XDG_CONFIG_HOME')):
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


def resolve_shared_config_profile(document, installed):
    """Return the profile governing ~/.config/opencode/opencode.json."""
    override = os.environ.get('AIDEVOPS_OPENCODE_PROFILE')
    if override:
        reason = _isolated_session_reason()
        if reason:
            print(f'  Ignoring AIDEVOPS_OPENCODE_PROFILE={override} from isolated runtime session '
                  f'({reason})', file=sys.stderr)
        elif override == 'v2':
            return _resolve_v2_shared_override(installed)
        elif override in document['profiles']:
            return override
    return installed or 'v1'
