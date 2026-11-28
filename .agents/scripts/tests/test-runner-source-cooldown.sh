#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$SCRIPT_DIR" <<'PY'
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

scripts = Path(sys.argv[1])
helper = scripts / 'runner-source-cooldown-helper.sh'
with tempfile.TemporaryDirectory(dir=os.environ.get('AIDEVOPS_TEMP_DIR'), prefix='source-cooldown-') as temp:
    root = Path(temp)
    env = dict(os.environ, HOME=temp, AIDEVOPS_RUNNER_IDENTITY_KEY='runner-A',
               WORKER_ISSUE_NUMBER='42', WORKER_REPO_SLUG='owner/repo')

    def run(*args, code=0, runner='runner-A'):
        result = subprocess.run(['bash', str(helper), *args],
                                env=dict(env, AIDEVOPS_RUNNER_IDENTITY_KEY=runner),
                                capture_output=True, text=True)
        assert result.returncode == code, (args, result)
        assert 'source.example' not in result.stdout + result.stderr, result
        assert not result.stderr, result
        return result.stdout

    run('check', 'owner/repo', '42', code=1)
    run('record', 'owner/repo', '42', 'source.example', '429')
    run('check', 'owner/repo', '42')
    run('check', 'owner/repo', '42', runner='runner-B', code=1)
    run('check', 'owner/repo', '43', code=1)
    run('check', 'other/repo', '42', code=1)
    records = list((root / '.aidevops/logs/dispatch-source-cooldown').glob('*.json'))
    assert len(records) == 1
    path = records[0]
    data = json.loads(path.read_text())
    assert data['until'] - data['observed'] == 86400
    assert data['status'] == 429 and data['host'] == 'source.example'
    assert path.stat().st_mode & 0o777 == 0o600
    run('record', 'owner/repo', '42', 'source.example', '403', '1')
    assert json.loads(path.read_text()) == data, 'shorter refusal must not shorten hold'
    for host, status, seconds in [('https://source.example/path', '429', '60'),
                                  ('user@source.example', '429', '60'),
                                  ('source.example', '200', '60'),
                                  ('source.example', '429', '0'),
                                  ('source.example', '429', '604801')]:
        run('record', 'owner/repo', '42', host, status, seconds, code=2)
    run('record', 'owner/repo', '43', 'source.example', '429', code=2)
    run('record', 'other/repo', '42', 'source.example', '429', code=2)
    run('record', '../repo', '../42', 'source.example', '429', code=2)

    # Exercise the actual fresh preclaim path, not just the record parser.
    # Later gates are isolated here: an active source hold must stop before any
    # health/API/secret probing; an eligible peer or expired hold reaches them.
    log = root / 'pulse.log'
    command = '''source "$1/runner-capability-helper.sh"
_runner_capability_host_ipc_verdict() { printf 'REACHED_HEALTH_GATE'; return 1; }
runner_capability_check_fresh "$2" 42 owner/repo "$3"
'''

    def gate(runner):
        log.write_text('')
        result = subprocess.run(['bash', '-c', command, 'fixture', str(scripts), temp, str(log)],
                                env=dict(env, AIDEVOPS_RUNNER_IDENTITY_KEY=runner),
                                capture_output=True, text=True)
        assert result.returncode == 1 and not result.stderr, result
        return log.read_text()

    assert 'source_cooldown' in gate('runner-A')
    assert 'REACHED_HEALTH_GATE' not in log.read_text()
    assert 'signal=source_cooldown cooldown=none' in gate('runner-A')
    assert 'REACHED_HEALTH_GATE' in gate('runner-B')
    # Expire deterministically, without sleeping or a test-only production clock.
    data.update(observed=int(time.time()) - 100, until=int(time.time()) - 1)
    path.write_text(json.dumps(data))
    run('check', 'owner/repo', '42', code=1)
    assert 'REACHED_HEALTH_GATE' in gate('runner-A')
    for malformed in ['{broken', '[]', '{"schema": 1}', json.dumps(dict(data, until='later'))]:
        path.write_text(malformed)
        run('check', 'owner/repo', '42', code=1)
    run('record', 'owner/repo', '42', 'source.example', '403', '60')
    assert json.loads(path.read_text())['status'] == 403
    run('check', 'owner/repo', '42')
    print('PASS: record/check, runner/repo/issue isolation, expiry, validation, private evidence, fresh preclaim enforcement')
PY
