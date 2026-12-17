# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Apply managed OpenCode 2 defaults without overriding operator preferences."""

import os
from pathlib import Path
import re


def enable_subagent_join(config, version):
    """Return whether we enabled joined reports on a supported stable V2."""
    release = re.fullmatch(r'2\.([0-9]+)\.[0-9]+', version)
    if not release or int(release[1]) < 6:
        return False
    options = config.setdefault('experimental', {})
    if not isinstance(options, dict) or 'subagent_join' in options or options.get('codemode_wait') is True:
        return False
    options['subagent_join'] = True
    return True


def seed_compaction_buffer(v2, load_dict):
    """Keep the managed model cap and the V2 trigger aligned (GH#42812)."""
    compaction = v2.get('compaction', {})
    if not isinstance(compaction, dict) or 'buffer' in compaction or 'reserved' in compaction:
        return False
    settings = os.environ.get('AIDEVOPS_SETTINGS_FILE') or Path.home() / '.config/aidevops/settings.json'
    runtime = (load_dict(settings) or {}).get('runtime', {})
    options = runtime.get('opencode', {}) if isinstance(runtime, dict) else {}
    if not isinstance(options, dict) or options.get('v2_compaction_target', 240000) != 240000:
        return False
    buffer = options.get('v2_compaction_buffer', 32000)
    if type(buffer) is not int or not 0 <= buffer <= 100000:
        return False
    v2['compaction'] = {**compaction, 'buffer': buffer}
    return True
