#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Runner-local source refusal evidence. No network requests or GitHub writes.
# record <repo> <issue> <hostname> <429|403> [retry-after-seconds, default 86400]
# check <repo> <issue>: for state results (exit 0 or 1) prints exactly one line, so callers that
# cannot read $? can tell the state. Invalid arguments exit 2 without a state line.
#   0 = active: "runner_capability_unmet reason=source_cooldown until=<epoch>" (private-host-free)
#   1 = absent/expired: "runner_source_cooldown state=absent"

runner_source_cooldown() {
	local action="${1:-}" repo="${2:-}" issue="${3:-}"
	local host="${4:-}" status="${5:-}" duration="${6:-86400}" runner=""
	# shellcheck source=./shared-runner-identity.sh
	source "${BASH_SOURCE[0]%/*}/shared-runner-identity.sh"
	runner=$(runner_identity_key) || return 2
	python3 - "$action" "$repo" "$issue" "$runner" "$host" "$status" "$duration" <<'PY'
import fcntl
import hashlib
import json
import os
import re
import sys
import tempfile
import time
from pathlib import Path

action, repo, issue, runner, host, status, duration = sys.argv[1:]
if (action not in ('record', 'check') or not re.fullmatch(r'[\w.-]+/[\w.-]+', repo, re.ASCII)
        or not re.fullmatch(r'[1-9][0-9]*', issue) or not runner):
    sys.exit(2)
if action == 'record':
    # A host only, never a URL, userinfo, path, token, or arbitrary log excerpt.
    host = host.lower().rstrip('.')
    if (len(host) > 253 or not all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', p)
                                 for p in host.split('.'))
            or status not in ('429', '403') or not re.fullmatch(r'[0-9]{1,6}', duration)
            or not 1 <= int(duration) <= 604800):
        sys.exit(2)
    # Workers cannot record an exclusion for an unrelated issue.
    if (os.environ.get('WORKER_ISSUE_NUMBER', issue) != issue
            or os.environ.get('WORKER_REPO_SLUG', repo) != repo):
        sys.exit(2)
key = hashlib.sha256(f'{repo.lower()}\n{issue}\n{runner}'.encode()).hexdigest()
directory = Path.home() / '.aidevops' / 'logs' / 'dispatch-source-cooldown'
path = directory / (key + '.json')
now = int(time.time())

def read_record():
    try:
        if path.is_symlink():
            return {}
        data = json.loads(path.read_text())
        if (data.get('schema') != 1 or data.get('runner') != runner
                or data.get('repo') != repo.lower() or data.get('issue') != int(issue)
                or type(data.get('until')) is not int or type(data.get('observed')) is not int
                or not data['observed'] <= now < data['until'] <= data['observed'] + 604800):
            return {}
        return data
    except (OSError, ValueError, TypeError, AttributeError):
        return {}

try:
    if action == 'check':
        data = read_record()
        if not data:
            print('runner_source_cooldown state=absent')
            sys.exit(1)
        print(f"runner_capability_unmet reason=source_cooldown until={data['until']}")
    else:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        # Serialize writers and atomically publish; readers never see partial JSON.
        with (directory / (key + '.lock')).open('a') as lock:
            os.chmod(lock.name, 0o600)
            fcntl.flock(lock, fcntl.LOCK_EX)
            data = read_record()
            until = now + int(duration)
            if data.get('until', 0) < until:
                clearing = dict(schema='aidevops-hold-clearing/v1', hold_kind='source_cooldown',
                                automated=True, trigger='time_expiry', value=host,
                                recorded_at=now, expires_at=until)
                data = dict(schema=1, repo=repo.lower(), issue=int(issue), runner=runner,
                            host=host, status=int(status), observed=now, until=until,
                            clearing_condition=clearing)
                fd, name = tempfile.mkstemp(prefix=key + '.', dir=directory)
                try:
                    with os.fdopen(fd, 'w') as output:
                        json.dump(data, output)
                    os.replace(name, path)
                finally:
                    if os.path.exists(name):
                        os.unlink(name)
            print(f"SOURCE_COOLDOWN_RECORDED until={data['until']}")
except OSError:
    # Unreadable evidence must not become an indefinite dispatch hold.
    sys.exit(1 if action == 'check' else 2)
PY
	local rc=$?
	[[ "$rc" -eq 0 ]] && return 0
	return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	runner_source_cooldown "$@"
	exit $?
fi
