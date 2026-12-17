#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Seed non-secret V1 OpenCode preferences into isolated V2 opencode.json (GH#42406, GH#42535)."""

import json
import os
from pathlib import Path
import sys
import tempfile

_LIB_DIR = str(Path(__file__).resolve().parent.parent / 'lib')
if _LIB_DIR not in sys.path:
    sys.path.insert(0, _LIB_DIR)

from _opencode_v2_service_port import seed_service_port  # noqa: E402 (script dir is sys.path[0])

try:
    from opencode_v2_jsonc import read_regular_jsonc as _read_jsonc
except ImportError:
    _read_jsonc = None


def _non_empty(value):
    return value.strip() if isinstance(value, str) and value.strip() else None


def _load_dict(path):
    if not path or os.path.islink(path) or not os.path.isfile(path):
        return None
    try:
        with open(path, 'r', encoding='utf-8') as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _non_free_model_id(entry):
    if not isinstance(entry, dict):
        return None
    prov, mod = _non_empty(entry.get('providerID')), _non_empty(entry.get('modelID'))
    if not prov or not mod or prov == 'opencode' or mod.endswith('-free'):
        return None
    return f'{prov}/{mod}'


def _first_non_free_state_model(state_dict):
    if not isinstance(state_dict, dict):
        return None, None
    variants = state_dict.get('variant') if isinstance(state_dict.get('variant'), dict) else {}
    recent = state_dict.get('recent') if isinstance(state_dict.get('recent'), list) else []
    full_id = next((mid for mid in map(_non_free_model_id, recent) if mid), None)
    var = _non_empty(variants.get(full_id)) if full_id else None
    return full_id, (var if var != 'default' else None)


def _seed_agent_entry(v2_agents, name, entry):
    seeded = {f: v for f in ('variant', 'model') if isinstance(entry, dict) and (v := _non_empty(entry.get(f)))}
    if not isinstance(name, str) or not seeded:
        return False
    target = v2_agents.setdefault(name, {})
    return isinstance(target, dict) and bool(
        [target.__setitem__(f, v) for f, v in seeded.items() if not _non_empty(target.get(f))]
    )


def _ensure_v2_agents(v2):
    current = v2.get('agents')
    return {} if current is None else (current if isinstance(current, dict) else None)


def _seed_from_v1_config(v1, v2):
    changed = bool([
        v2.__setitem__(key, val)
        for key in ('model', 'default_agent')
        if (val := _non_empty(v1.get(key))) and not _non_empty(v2.get(key))
    ])
    v1_agents = v1.get('agent') if isinstance(v1.get('agent'), dict) else v1.get('agents')
    v2_agents = _ensure_v2_agents(v2)
    if isinstance(v1_agents, dict) and v2_agents is not None:
        if any([_seed_agent_entry(v2_agents, name, entry) for name, entry in v1_agents.items()]):
            v2['agents'] = v2_agents
            changed = True
    return changed


def _seed_from_v1_state(v2, v1_state_path, v2_state_path):
    if _non_empty(v2.get('model')) or _first_non_free_state_model(_load_dict(v2_state_path))[0]:
        return False
    v1_model, v1_variant = _first_non_free_state_model(_load_dict(v1_state_path))
    if not v1_model:
        return False
    v2['model'] = v1_model
    v2_agents = _ensure_v2_agents(v2)
    agent_name = _non_empty(v2.get('default_agent')) or 'Build+'
    if v1_variant and v2_agents is not None and _seed_agent_entry(v2_agents, agent_name, {'variant': v1_variant}):
        v2['agents'] = v2_agents
    return True


def _write_json_atomic(path, payload):
    fd, tmp_path = tempfile.mkstemp(prefix='.opencode-v2-seed.', dir=os.path.dirname(path) or '.')
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as out:
            json.dump(payload, out, indent=2)
            out.write('\n')
        os.replace(tmp_path, path)
        return True
    except OSError:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        return False


def _load_v1_config(path):
    if not path:
        return None
    if _read_jsonc is not None:
        return _read_jsonc(Path(path))
    return _load_dict(path)


def _seed_compaction_buffer(v2):
    """Keep the managed model cap and the V2 trigger aligned (GH#42812)."""
    compaction = v2.get('compaction', {})
    if not isinstance(compaction, dict) or 'buffer' in compaction or 'reserved' in compaction:
        return False
    settings = os.environ.get('AIDEVOPS_SETTINGS_FILE') or Path.home() / '.config/aidevops/settings.json'
    runtime = (_load_dict(settings) or {}).get('runtime', {})
    options = runtime.get('opencode', {}) if isinstance(runtime, dict) else {}
    if not isinstance(options, dict) or options.get('v2_compaction_target', 240000) != 240000:
        return False
    buffer = options.get('v2_compaction_buffer', 32000)
    if type(buffer) is not int or not 0 <= buffer <= 100000:
        return False
    v2['compaction'] = {**compaction, 'buffer': buffer}
    return True


def seed_subagent_join(path, version):
    """Only offer join on supported V2 hosts. Never replace an explicit opt-out."""
    parts = version.split('.')
    if len(parts) != 3 or parts[0] != '2' or not all(p.isdecimal() for p in parts) or int(parts[1]) < 6:
        return True
    config = _load_dict(path)
    if config is None:  # User-managed JSONC or no config yet.
        return True
    options = config.setdefault('experimental', {})
    if not isinstance(options, dict) or 'subagent_join' in options or options.get('codemode_wait') is True:
        return True
    options['subagent_join'] = True
    return _write_json_atomic(path, config)


def main(argv):
    service_path = argv[5] if len(argv) > 5 else ''
    rc = 0
    v2 = _load_dict(argv[2]) if len(argv) >= 5 else None  # strict JSON only
    if v2 is not None:
        v1 = _load_v1_config(argv[1]) or {}
        changed = _seed_from_v1_config(v1, v2) | _seed_from_v1_state(v2, argv[3], argv[4])
        if (_seed_compaction_buffer(v2) or changed) and not _write_json_atomic(argv[2], v2):
            rc = 1
        root = Path(os.environ.get('AIDEVOPS_OPENCODE_V2_ROOT') or Path.home() / '.aidevops/runtimes/opencode-v2')
        package = _load_dict(root / 'runtime/node_modules/@opencode/cli/package.json') or {}
        if not seed_subagent_join(argv[2], str(package.get('version', ''))):
            rc = 1
    # Independent of opencode.json parsing (V2 accepts JSONC comments).
    if seed_service_port(service_path, _load_dict, _write_json_atomic) is False:
        rc = 1
    return rc


if __name__ == '__main__':
    sys.exit(main(sys.argv))
