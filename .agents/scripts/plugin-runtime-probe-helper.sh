#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Bash 3.2 entry point; Python owns private artifacts and child process cleanup.
# Requires python3, jq and opencode. No packages are installed by this helper.
set -euo pipefail
exec python3 - "$@" <<'PY'
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def interrupted(signum, frame):
    raise InterruptedError("probe interrupted")


class AuthUnavailable(Exception):
    pass


V2_ROOT_MARKER = '/.aidevops/runtimes/opencode-v2'
V2_MINIMUM_FALLBACK = (2, 0, 3)


def v2_owned(path):
    # True when a path belongs to the isolated OpenCode 2 runtime or to its explicit roots.
    if not path:
        return False
    normal = os.path.normpath(os.path.expanduser(path))
    forms = {normal, os.path.realpath(normal)}
    roots = [os.environ.get(name, '') for name in (
        'AIDEVOPS_OPENCODE_V2_ROOT', 'AIDEVOPS_OPENCODE_V2_CONFIG_HOME',
        'AIDEVOPS_OPENCODE_V2_DATA_HOME', 'AIDEVOPS_OPENCODE_V2_STATE_HOME',
        'AIDEVOPS_OPENCODE_V2_CACHE_HOME')]
    for form in forms:
        if V2_ROOT_MARKER in form + '/':
            return True
        for root in filter(None, roots):
            root = os.path.normpath(os.path.expanduser(root))
            if form == root or form.startswith(root + os.sep):
                return True
    return False


def resolve_root(override_name, inherited_name, default):
    # Explicit probe override wins; inherited roots are honored unless they belong to
    # the other generation, in which case the caller-profile default applies.
    override = os.environ.get(override_name)
    if override:
        return Path(override), 'override'
    inherited = os.environ.get(inherited_name)
    if inherited and not v2_owned(inherited):
        return Path(inherited), 'inherited'
    return default, 'default'


def binary_version(path):
    # Parsed (major, minor, patch) from the binary's own --version, or None.
    try:
        done = subprocess.run([str(path), '--version'], stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=30, text=True,
                              env={'PATH': os.environ.get('PATH', ''), 'HOME': str(Path.home())})
    except (OSError, subprocess.SubprocessError):
        return None
    match = re.search(r'(\d+)\.(\d+)\.(\d+)', done.stdout + done.stderr)
    return tuple(int(part) for part in match.groups()) if match else None


def find_binary(names, major, override_name):
    # First executable whose reported major matches; v1 lookups skip v2-owned directories.
    override = os.environ.get(override_name)
    candidates = [override] if override else []
    if not override:
        for entry in os.environ.get('PATH', '').split(os.pathsep):
            if not entry or (major == 1 and v2_owned(entry)):
                continue
            for name in names:
                candidate = os.path.join(entry, name)
                if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                    candidates.append(candidate)
    for candidate in candidates:
        if candidate and not (major == 1 and v2_owned(candidate)):
            version = binary_version(candidate)
            if version and version[0] == major:
                return candidate, version
    return None, None


def classify_tool_error(text):
    # Fixed labels from known prefixes only; raw error text is never emitted.
    text = text if isinstance(text, str) else ''
    if text.startswith('BLOCKED by shared command policy'):
        return 'command_policy'
    if text.startswith('The user rejected permission'):
        return 'permission_rejected'
    return 'tool_error'


def run(command, cwd, env, timeout):
    # Kill the entire owned process group, including model/MCP descendants.
    # Regular files avoid OpenCode truncating large debug output at process.exit.
    with tempfile.TemporaryFile(dir=str(cwd)) as stdout, tempfile.TemporaryFile(dir=str(cwd)) as stderr:
        child = subprocess.Popen(command, cwd=str(cwd), env=env,
                                 stdin=subprocess.DEVNULL, stdout=stdout,
                                 stderr=stderr, start_new_session=True)
        try:
            child.wait(timeout=timeout)
            stdout.seek(0)
            stderr.seek(0)
            return child.returncode, stdout.read(), stderr.read()
        finally:
            # Ignore further interrupts while killing and reaping the child.
            previous = {sig: signal.signal(sig, signal.SIG_IGN)
                        for sig in (signal.SIGINT, signal.SIGTERM)}
            try:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    # macOS returns EPERM when the group holds only zombies.
                    pass
                child.wait()
            finally:
                for sig, handler in previous.items():
                    signal.signal(sig, handler)


class Unsupported(Exception):
    pass


def make_root(args, parser, home):
    if args.out:
        root = args.out.absolute()
        if not root.parent.is_dir():
            parser.error('--out parent must exist')
        root.mkdir(mode=0o700)  # Never delete or reuse caller-owned directories.
        return root
    parent = Path(os.environ.get('AIDEVOPS_TEMP_DIR', str(home / '.aidevops/.agent-workspace/tmp')))
    if not parent.is_dir():
        parser.error('private temporary parent must exist')
    return Path(tempfile.mkdtemp(prefix='plugin-runtime-probe-', dir=str(parent)))


def make_emitter(root):
    def emit(record):
        line = json.dumps(record, ensure_ascii=True)
        with (root / 'report.jsonl').open('a') as report:
            report.write(line + '\n')
        print(line, flush=True)

    def safe_label(value):
        # Labels, not arbitrary provider messages, paths, commands or payloads.
        return value if isinstance(value, str) and re.fullmatch(r'[a-zA-Z0-9_.:-]{1,80}', value) else 'redacted'

    return emit, safe_label


def scrub_root(root, emit):
    # Keep only the sanitized report and event files; remove every private artifact.
    ok = True
    for entry in root.iterdir():
        if entry.name == 'report.jsonl' or entry.name.endswith('.events.jsonl'):
            continue
        try:
            if entry.is_dir() and not entry.is_symlink():
                shutil.rmtree(str(entry))
            else:
                entry.unlink()
        except OSError:
            ok = False
            emit({'harness': 'failed', 'reason': 'private artifact cleanup failed'})
    return ok


def stop_service(server, emit):
    # Terminate only the owned process group and prove it is gone.
    if server is None:
        return True
    for _ in range(50):
        try:
            os.killpg(server.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            # macOS reports EPERM for a group holding only zombies.
            break
        time.sleep(0.1)
    server.wait()
    for _ in range(50):
        try:
            os.killpg(server.pid, 0)
        except (ProcessLookupError, PermissionError):
            emit({'service': 'terminated'})
            return True
        time.sleep(0.1)
    emit({'service': 'termination_unverified'})
    emit({'harness': 'failed', 'reason': 'private service process group still present'})
    return False


def v2_minimum(worktree, home):
    for base in (worktree / '.agents', home / '.aidevops/agents'):
        document = base / 'configs/opencode-runtime-profiles.json'
        try:
            value = json.loads(document.read_text())['profiles']['v2']['minimumVersion']
            return tuple(int(part) for part in value.split('.')[:3])
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return V2_MINIMUM_FALLBACK


def main_v2(args, parser):
    import secrets
    import socket
    import urllib.error
    import urllib.request

    home = Path.home()
    worktree = (args.worktree or Path(os.environ.get('WORKER_WORKTREE_PATH', os.getcwd()))).resolve()
    if args.worktree:
        candidates = [worktree / '.agents/plugins/opencode-aidevops/v2-plugin']
    else:
        candidates = [home / '.aidevops/plugins/opencode-aidevops/v2-plugin',
                      home / '.aidevops/agents/plugins/opencode-aidevops/v2-plugin']
    plugin_dir = next((item for item in candidates if (item / 'index.mjs').is_file()), None)
    if not worktree.is_dir() or plugin_dir is None:
        parser.error('worktree or selected v2 plugin is unavailable')
    plugin_url = plugin_dir.resolve().as_uri()
    binary, version = find_binary(['opencode2', 'opencode'], 2, 'AIDEVOPS_PLUGIN_PROBE_V2_BIN')
    minimum = v2_minimum(worktree, home)
    os.umask(0o077)
    root = make_root(args, parser, home)
    emit, safe_label = make_emitter(root)
    result = 1
    server = None
    try:
        emit({'report': str(root / 'report.jsonl')})
        if not binary:
            raise Unsupported('opencode_2_unavailable')
        if version < minimum:
            raise Unsupported('version_below_minimum')
        emit({'profile': 'v2-plugin', 'opencode_version': '.'.join(map(str, version)),
              'minimum_version': '.'.join(map(str, minimum)),
              'mode': 'head' if args.worktree else 'baseline'})
        project = root / 'project'
        for name in ('home', 'cfg/opencode', 'data', 'state', 'cache', 'project'):
            (root / name).mkdir(parents=True)
        # Private config: keep the caller's v2 settings but load only the selected plugin.
        document = {}
        shared = Path(os.environ.get('AIDEVOPS_OPENCODE_V2_CONFIG_HOME') or
                      home / '.aidevops/runtimes/opencode-v2/config') / 'opencode/opencode.json'
        try:
            loaded = json.loads(shared.read_text())
            document = loaded if isinstance(loaded, dict) else {}
        except (OSError, ValueError):
            document = {}
        document['plugins'] = [plugin_url]
        (root / 'cfg/opencode/opencode.json').write_text(json.dumps(document))
        health = root / 'plugin-health.json'
        nonce = 'probe-' + secrets.token_hex(12)
        health.write_text(json.dumps({'nonce': nonce, 'stages': []}))
        health.chmod(0o600)
        password = secrets.token_urlsafe(24)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        url = 'http://127.0.0.1:{}'.format(port)
        env = {'PATH': os.environ.get('PATH', ''), 'HOME': str(root / 'home'),
               'LANG': os.environ.get('LANG', 'C.UTF-8'),
               'XDG_CONFIG_HOME': str(root / 'cfg'), 'XDG_DATA_HOME': str(root / 'data'),
               'XDG_STATE_HOME': str(root / 'state'), 'XDG_CACHE_HOME': str(root / 'cache'),
               'AIDEVOPS_OPENCODE_PROFILE': 'v2',
               'AIDEVOPS_OPENCODE_V2_CONFIG_HOME': str(root / 'cfg'),
               'AIDEVOPS_OPENCODE_V2_DATA_HOME': str(root / 'data'),
               'AIDEVOPS_OPENCODE_V2_STATE_HOME': str(root / 'state'),
               'AIDEVOPS_OPENCODE_V2_CACHE_HOME': str(root / 'cache'),
               'AIDEVOPS_OAUTH_POOL_FILE': str(root / 'oauth-pool.json'),
               'OPENCODE_DB_ACTIVITY_DIR': str(root / 'activity'),
               'AIDEVOPS_SESSION_BUS_DIR': str(root / 'session-bus'),
               'AIDEVOPS_WORK_DIR': str(root / 'work'),
               'AIDEVOPS_TEMP_DIR': str(root), 'AIDEVOPS_HEADLESS': '1',
               'AIDEVOPS_PLUGIN_HEALTH_PROBE_FILE': str(health),
               'AIDEVOPS_PLUGIN_HEALTH_PROBE_NONCE': nonce,
               'OPENCODE_PASSWORD': password, 'OPENCODE_SERVER_PASSWORD': password}
        log = open(str(root / 'service.log'), 'wb')
        # Loopback only, never the shared background service: every native operation
        # names this private --server URL.
        server = subprocess.Popen([binary, 'serve', '--hostname', '127.0.0.1', '--port', str(port)],
                                  cwd=str(project), env=env, stdin=subprocess.DEVNULL,
                                  stdout=log, stderr=log, start_new_session=True)
        log.close()
        step_timeout = max(5, min(args.timeout, 60))

        def api(method, path, body=None):
            command = [binary, '--server', url, 'api', method, path]
            if body is not None:
                command += ['-d', json.dumps(body)]
            try:
                code, output, _ = run(command, project, env, step_timeout)
            except subprocess.TimeoutExpired:
                raise RuntimeError('native api call timed out')
            if code:
                raise RuntimeError('native api call failed')
            text = output.decode('utf-8', 'replace').strip()
            try:
                return json.loads(text) if text else {}
            except ValueError:
                raise RuntimeError('native api response was not JSON')

        deadline = time.time() + step_timeout
        while True:
            if server.poll() is not None:
                raise RuntimeError('private service exited before readiness')
            try:
                api('GET', '/api/info')
                break
            except RuntimeError:
                if time.time() > deadline:
                    raise RuntimeError('private service did not become ready')
                time.sleep(0.5)
        try:
            urllib.request.urlopen(url + '/api/info', timeout=10)
            raise RuntimeError('private service accepted an unauthenticated request')
        except urllib.error.HTTPError as error:
            if error.code != 401:
                raise RuntimeError('private service authentication check inconclusive')
        emit({'service': 'ready', 'loopback': True, 'authenticated': True})
        api('GET', '/api/plugin')  # Activates the location, and with it the plugin lifecycle.
        deadline = time.time() + step_timeout
        stages = []
        while 'factory_initialized' not in stages:
            if server.poll() is not None:
                raise RuntimeError('private service exited during plugin activation')
            try:
                current = json.loads(health.read_text())
                stages = [item for item in current.get('stages', []) if isinstance(item, str)]
            except (OSError, ValueError):
                stages = []
            if time.time() > deadline:
                emit({'plugin': 'not_initialized', 'stages': [safe_label(item) for item in stages]})
                raise RuntimeError('plugin did not report factory_initialized')
            time.sleep(0.5)
        emit({'plugin': 'initialized', 'stages': [safe_label(item) for item in stages]})
        failures = 0
        parent_id = None
        for label in ('named', 'untitled', 'child'):
            body = {'title': 'probe-named'} if label == 'named' else {}
            if label == 'child':
                body['parentID'] = parent_id
            created = (api('POST', '/api/session', body).get('data') or {})
            session_id = created.get('id')
            if not isinstance(session_id, str):
                raise RuntimeError('session create returned no id')
            if label == 'untitled':
                parent_id = session_id
            subject = 'probe-renamed'
            api('PATCH', '/api/session/' + session_id, {'title': subject})
            fetched = (api('GET', '/api/session/' + session_id).get('data') or {})
            # GET can race the root-only address write (addressedRootTitle).
            # Accept only the exact subject or that root's own decoration.
            expected = [subject]
            if label != 'child' and re.fullmatch(r'ses_[A-Za-z0-9]{6,}', session_id):
                expected.append(f'{subject} · @{session_id[-6:].lower()}')
            renamed = fetched.get('title') in expected
            failures += 0 if renamed else 1
            emit({'probe': 'v2-' + label, 'created_title': 'set' if created.get('title') else 'absent',
                  'child': label == 'child', 'renamed': renamed})
            if label != 'untitled':
                api('DELETE', '/api/session/' + session_id)
        api('DELETE', '/api/session/' + parent_id)
        if failures:
            raise RuntimeError('session rename did not reach the stored title')
        result = 0
    except Unsupported as error:
        emit({'harness': 'unsupported', 'reason': str(error)})
    except (Exception, KeyboardInterrupt) as error:
        emit({'harness': 'failed', 'error_type': type(error).__name__,
              'reason': str(error) if isinstance(error, RuntimeError) else 'details suppressed'})
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        if not stop_service(server, emit):
            result = 1
        if not scrub_root(root, emit):
            result = 1
    if result == 0:
        emit({'harness': 'complete'})
    return result


def main():
    parser = argparse.ArgumentParser(description=(
        "Run trusted TSV permission probes in isolated OpenCode sessions. "
        "TSV: id<TAB>step|step. Each row gets a fresh session. "
        "Outputs are content-free: arbitrary tool input/output may contain secrets. "
        "Only report.jsonl and sanitized probe events survive, including on failure. "
        "Tool errors carry error_class: command_policy, permission_rejected or tool_error. "
        "The shared command policy rejects shell-redirection probes (for example '> /dev/tty') "
        "before the permission broker, so they prove nothing: use operand forms "
        "such as 'cat /dev/null' and 'cat /dev/tty'. "
        "The sandbox never receives the shared OAuth pool (no rotation or writes); "
        "hosts whose auth comes only from that pool report harness=auth_unavailable on HTTP 401."))
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--worktree', type=Path)
    mode.add_argument('--baseline', action='store_true')
    parser.add_argument('--probes', type=Path, help='TSV probes (required for --profile v1)')
    parser.add_argument('--profile', choices=['v1', 'v2-plugin'], default='v1', help=(
        'v1 (default): TSV permission probes through an OpenCode 1.x CLI, resolved against '
        'v1 roots even when launched from OpenCode 2 (overrides: AIDEVOPS_PLUGIN_PROBE_V1_BIN, '
        '_V1_CONFIG_HOME, _V1_DATA_HOME). v2-plugin: no-model lifecycle check on a private '
        'authenticated loopback OpenCode 2 service (override: AIDEVOPS_PLUGIN_PROBE_V2_BIN) '
        'that activates the plugin, then runs create/update/get for named, untitled and '
        'child sessions; --probes is not used.'))
    parser.add_argument('--model', help='defaults to routed worker model, then configured model')
    parser.add_argument('--out', type=Path, help='new private directory (must not exist)')
    parser.add_argument('--timeout', type=int, default=180, help='seconds per session')
    parser.add_argument('--config-query', action='append', choices=[
        '.plugin', '.permission.external_directory | keys'],
        help='repeatable safe resolved-config selector; default: .plugin')
    args = parser.parse_args()
    if args.timeout < 1:
        parser.error('--timeout must be positive')
    if not shutil.which('jq') and args.profile == 'v1':
        parser.error('required executable unavailable: jq')
    if args.profile == 'v2-plugin':
        return main_v2(args, parser)
    if not args.probes:
        parser.error('--probes is required for --profile v1')
    v1_bin, v1_version = find_binary(['opencode'], 1, 'AIDEVOPS_PLUGIN_PROBE_V1_BIN')
    if not v1_bin:
        parser.error('no OpenCode 1.x executable found outside the OpenCode 2 runtime '
                     '(set AIDEVOPS_PLUGIN_PROBE_V1_BIN)')
    probes = []
    for line in args.probes.read_text().splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        probe_id, separator, steps = line.partition('\t')
        if not separator or not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', probe_id) or not steps.strip():
            parser.error('expected id<TAB>step|step with safe unique id')
        if any(item[0] == probe_id for item in probes):
            parser.error('duplicate probe id')
        probes.append((probe_id, steps))
    if not probes:
        parser.error('probe file is empty')

    home = Path.home()
    worktree = (args.worktree or Path(os.environ.get('WORKER_WORKTREE_PATH', os.getcwd()))).resolve()
    plugin = ((worktree / '.agents/plugins/opencode-aidevops/index.mjs') if args.worktree else
              home / '.aidevops/agents/plugins/opencode-aidevops/index.mjs')
    if not worktree.is_dir() or not plugin.is_file():
        parser.error('worktree or selected plugin is unavailable')
    plugin_url = plugin.resolve().as_uri()
    # Inherited OpenCode 2 roots must never configure a v1 probe (GH#42696).
    config_home, config_source = resolve_root(
        'AIDEVOPS_PLUGIN_PROBE_V1_CONFIG_HOME', 'XDG_CONFIG_HOME', home / '.config')
    data_home, data_source = resolve_root(
        'AIDEVOPS_PLUGIN_PROBE_V1_DATA_HOME', 'XDG_DATA_HOME', home / '.local/share')
    config = config_home / 'opencode/opencode.json'
    if not config.is_file():
        parser.error('global opencode.json is required (JSON; convert JSONC before probing)')
    os.umask(0o077)
    root = make_root(args, parser, home)
    emit, safe_label = make_emitter(root)

    result = 1
    try:
        emit({'report': str(root / 'report.jsonl')})
        emit({'profile': 'v1', 'opencode_major': v1_version[0],
              'config_root': config_source, 'data_root': data_source,
              'auth_file': 'present' if (data_home / 'opencode/auth.json').is_file() else 'absent'})
        cfg = root / 'cfg/opencode'
        cfg.mkdir(parents=True)
        data = root / 'data/opencode'
        data.mkdir(parents=True)
        cwd = root / 'project'
        cwd.mkdir()
        for name in ('agent', 'command', 'tool', 'skills', 'themes', 'node_modules',
                     'bun.lock', 'AGENTS.md', 'tui.json'):
            source = config_home / 'opencode' / name
            if source.exists():
                (cfg / name).symlink_to(source.resolve(), target_is_directory=source.is_dir())
        # Private manifest copy: dependency installs must never write the shared file.
        manifest = config_home / 'opencode' / 'package.json'
        if manifest.is_file():
            shutil.copyfile(str(manifest), str(cfg / 'package.json'))
        (root / 'cfg/aidevops').symlink_to(config_home / 'aidevops', target_is_directory=True)
        # jq preserves all existing provider and permission settings, replacing plugins only.
        code, output, _ = run(['jq', '--arg', 'p', plugin_url, '.plugin = [$p]', str(config)],
                              cwd, os.environ.copy(), 30)
        if code:
            raise RuntimeError('global configuration is not valid JSON')
        base_dir = config.resolve().parent

        def absolutize(match):
            ref = match.group(1)
            if ref.startswith(('/', '~')):
                return match.group(0)
            return '{file:' + str(base_dir / ref) + '}'

        # Relative {file:...} references resolve beside the config; keep them pointing at the original.
        text = re.sub(r'\{file:([^}]+)\}', absolutize, output.decode('utf-8'))
        (cfg / 'opencode.json').write_bytes(text.encode('utf-8'))
        auth = data_home / 'opencode/auth.json'
        if auth.is_file():
            shutil.copyfile(str(auth), str(data / 'auth.json'))
            (data / 'auth.json').chmod(0o600)
        env = os.environ.copy()
        for key in list(env):
            if key.startswith(('WORKER_', 'DISPATCH_', 'AIDEVOPS_FULL_LOOP_', 'AIDEVOPS_ATTEMPT_',
                               'AIDEVOPS_SESSION_', 'AIDEVOPS_OPENCODE_SESSION_', 'OPENCODE_SESSION_',
                               'AIDEVOPS_OPENCODE_V2_', 'OPENCODE_SERVER_')):
                env.pop(key, None)
        env['AIDEVOPS_OPENCODE_PROFILE'] = 'v1'
        for key in ('OPENCODE_PASSWORD', 'OPENCODE_CONFIG', 'OPENCODE_CONFIG_CONTENT', 'OPENCODE_CONFIG_DIR',
                    'OPENCODE_PURE', 'OPENCODE_ATTACH', 'AIDEVOPS_SESSION_ORIGIN',
                    'AIDEVOPS_WORKER_ID', 'AIDEVOPS_PARENT_WORKER_ID', 'AIDEVOPS_ROOT_WORKER_ID',
                    'AIDEVOPS_CORRELATION_ID', 'AIDEVOPS_CAUSATION_ID',
                    'AIDEVOPS_PARENT_EVENT_ID', 'AIDEVOPS_ROOT_EVENT_ID'):
            env.pop(key, None)
        env.update(XDG_CONFIG_HOME=str(root / 'cfg'), XDG_DATA_HOME=str(root / 'data'),
                   XDG_CACHE_HOME=str(root / 'cache'), XDG_STATE_HOME=str(root / 'state'),
                   AIDEVOPS_OAUTH_POOL_FILE=str(root / 'oauth-pool.json'),
                   OPENCODE_DB_ACTIVITY_DIR=str(root / 'activity'),
                   AIDEVOPS_SESSION_BUS_DIR=str(root / 'session-bus'),
                   AIDEVOPS_WORK_DIR=str(root / 'work'),
                   OPENCODE_DISABLE_PROJECT_CONFIG='1', AIDEVOPS_HEADLESS='true',
                   WORKER_WORKTREE_PATH=str(worktree), WORKER_ISSUE_NUMBER='0',
                   WORKER_SESSION_KEY='plugin-probe-' + root.name,
                   AIDEVOPS_WORKER_BLOCKER_LOG_FILE=str(root / 'blockers.raw.jsonl'),
                   AIDEVOPS_PERMISSION_REQUEST_FILE=str(root / 'request.raw.json'))
        code, output, _ = run([v1_bin, 'debug', 'config'], cwd, env, args.timeout)
        if code:
            raise RuntimeError('opencode debug config failed (details suppressed)')
        # Some plugins print startup notices before the pretty-printed config.
        text = re.sub(r'\x1b\[[0-9;]*m', '', output.decode('utf-8'))
        resolved = None
        for match in re.finditer(r'^\s*\{', text, re.MULTILINE):
            try:
                candidate, _ = json.JSONDecoder().raw_decode(text[match.end() - 1:])
            except ValueError:
                continue
            if isinstance(candidate, dict) and 'plugin' in candidate:
                resolved = candidate
                break
        if resolved is None:
            raise RuntimeError('resolved configuration JSON unavailable')
        if resolved.get('plugin') != [plugin_url]:
            raise RuntimeError('resolved plugin list is not exactly the selected plugin')
        for query in args.config_query or ['.plugin']:
            value = [plugin_url] if query == '.plugin' else sorted(
                (resolved.get('permission', {}).get('external_directory') or {}).keys())
            # These explicitly selected paths are the only resolved config disclosed.
            emit({'config_query': query, 'value': value})
        model = (args.model or env.get('AIDEVOPS_ROUTING_MODEL') or
                 os.environ.get('WORKER_MODEL') or resolved.get('model'))
        if not model or '/' not in model:
            raise RuntimeError('no provider/model configured; use --model')
        del resolved, output
        emit({'mode': 'head' if args.worktree else 'baseline', 'plugin_count': 1,
              'payload_policy': 'arbitrary input and output suppressed'})
        for probe_id, steps in probes:
            prompt = ('This is a bounded runtime permission probe, not an implementation task. '
                      'Execute only the following tool steps in order, once each. '
                      'Do not delegate, seek approval, retry a denied step, or modify files. '
                      'Stop after the steps or the first denial. Steps:\n' +
                      '\n'.join(steps.split('|')))
            code, output, _ = run([v1_bin, 'run', '--format', 'json', '--model', model, prompt],
                                  cwd, env, args.timeout)
            tools = 0
            errors = 0
            auth_failed = False
            for line in output.splitlines():
                try:
                    event = json.loads(line)
                except (ValueError, UnicodeDecodeError):
                    continue
                if event.get('type') == 'error':
                    errors += 1
                    err = event.get('error') or {}
                    emit({'probe': probe_id, 'session_error': safe_label(err.get('name'))})
                    err_data = err.get('data') if isinstance(err.get('data'), dict) else {}
                    if 401 in (err.get('statusCode'), err.get('status'),
                               err_data.get('statusCode'), err_data.get('status')):
                        auth_failed = True
                part = event.get('part') or {}
                if part.get('type') != 'tool':
                    continue
                tools += 1
                state = part.get('state') or {}
                payload = state.get('output', state.get('error', ''))
                tool_input = state.get('input') or {}
                input_kind = ('filePath' if 'filePath' in tool_input else
                              'command' if 'command' in tool_input else 'other')
                status = safe_label(state.get('status'))
                extra = ({'error_class': classify_tool_error(state.get('error'))}
                         if status == 'error' else {})
                emit({'probe': probe_id, 'tool': safe_label(part.get('tool')),
                      'status': status, **extra,
                      'input': input_kind + ': [content suppressed]',
                      'output': '[content suppressed; {} characters]'.format(len(str(payload)))})
            emit({'probe': probe_id, 'exit_code': code, 'tool_events': tools, 'errors': errors})
            raw_events = root / 'blockers.raw.jsonl'
            if raw_events.exists():
                for line in raw_events.read_text().splitlines():
                    event = json.loads(line)
                    record = {'probe': probe_id, 'event': safe_label(event.get('event')),
                              'permission': safe_label(event.get('permission')),
                              'tool': safe_label(event.get('tool')),
                              'grantable': event.get('grantable') is True}
                    with (root / (probe_id + '.events.jsonl')).open('a') as target:
                        target.write(json.dumps(record) + '\n')
                    emit(record)
                raw_events.unlink()
            if auth_failed:
                raise AuthUnavailable()
            if errors or code != 0 or tools == 0:
                raise RuntimeError('probe session failed without usable tool evidence')
        result = 0
    except AuthUnavailable:
        emit({'harness': 'auth_unavailable', 'http_status': 401,
              'remediation': 'sandbox has only auth.json credentials; the shared OAuth pool is '
                             'deliberately not exposed. Add a provider key to auth.json or probe '
                             'with a --model whose credentials live there'})
    except (Exception, KeyboardInterrupt) as error:
        # Never echo provider errors, credentials, config, prompts or raw stderr.
        emit({'harness': 'failed', 'error_type': type(error).__name__,
              'reason': str(error) if isinstance(error, RuntimeError) else 'details suppressed'})
    finally:
        # Do not let a second interrupt strand the auth/config copies mid-cleanup.
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        if not scrub_root(root, emit):
            result = 1
    if result == 0:
        emit({'harness': 'complete'})
    return result


signal.signal(signal.SIGTERM, interrupted)
signal.signal(signal.SIGINT, interrupted)
sys.exit(main())
PY
