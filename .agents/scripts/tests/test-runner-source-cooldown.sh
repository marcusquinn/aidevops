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

    # Shared-host multi-account cooldown: two different HOME directories sharing
    # one host runner_identity_key observe each other's active holds through a
    # validated group-shared (non-world-writable) directory.
    home1 = root / 'home-user-1'
    home2 = root / 'home-user-2'
    shared = root / 'shared-cooldown'
    home1.mkdir(mode=0o700)
    home2.mkdir(mode=0o700)
    shared.mkdir(mode=0o770)
    os.chmod(shared, 0o770)

    def run_for(home_dir, *args, code=0, runner='host-shared-1', shared_dir=shared):
        sub_env = dict(
            env,
            HOME=str(home_dir),
            AIDEVOPS_RUNNER_IDENTITY_KEY=runner,
            AIDEVOPS_SOURCE_COOLDOWN_SHARED_DIR=str(shared_dir) if shared_dir is not None else '',
        )
        result = subprocess.run(['bash', str(helper), *args],
                                env=sub_env, capture_output=True, text=True)
        assert result.returncode == code, (args, result)
        assert 'source.example' not in result.stdout + result.stderr, result
        assert not result.stderr, result
        return result.stdout

    run_for(home2, 'check', 'owner/repo', '42', code=1)
    run_for(home1, 'record', 'owner/repo', '42', 'source.example', '403', '300')
    out_peer = run_for(home2, 'check', 'owner/repo', '42', code=0)
    assert 'reason=source_cooldown until=' in out_peer
    # Different host identity remains isolated even against the same directory.
    run_for(home2, 'check', 'owner/repo', '42', code=1, runner='other-host-2')
    shared_files = list(shared.glob('*.json'))
    assert len(shared_files) == 1
    assert shared_files[0].stat().st_mode & 0o777 == 0o660
    local_files = list((home1 / '.aidevops/logs/dispatch-source-cooldown').glob('*.json'))
    assert len(local_files) == 1
    assert local_files[0].stat().st_mode & 0o777 == 0o600

    # Security: world-writable and symlinked shared directories are ignored.
    world_dir = root / 'world-writable'
    world_dir.mkdir()
    os.chmod(world_dir, 0o777)
    home3 = root / 'home-user-3'
    home4 = root / 'home-user-4'
    home3.mkdir(mode=0o700)
    home4.mkdir(mode=0o700)
    run_for(home3, 'record', 'owner/repo', '42', 'source.example', '429', '300',
            runner='host-world', shared_dir=world_dir)
    assert list(world_dir.glob('*.json')) == [], 'world-writable shared dir must not be written'
    run_for(home4, 'check', 'owner/repo', '42', code=1,
            runner='host-world', shared_dir=world_dir)

    symlink_dir = root / 'symlink-shared'
    symlink_dir.symlink_to(shared)
    run_for(home4, 'check', 'owner/repo', '42', code=1,
            runner='host-shared-1', shared_dir=symlink_dir)

    print('PASS: record/check, runner/repo/issue isolation, shared-host store, security guards, expiry, validation, private evidence, fresh preclaim enforcement')
PY
