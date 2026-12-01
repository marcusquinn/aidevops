#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""MCP credential discovery and revision-checked Outscraper migration."""
import fcntl
import json
import os
import re
import stat
import tempfile
from pathlib import Path

from credential_literals import SECRET_NAME, finding, read_source
from credential_process import run


def migrate_outscraper(path, scripts, confirm):
    # Serialize cooperating fix invocations. Other config writers may not honor
    # this lock, so retain the revision check and require the runtime be closed.
    print('Close the runtime/config editors before migrating its configuration.')
    if not confirm('Outscraper migration with runtime/config editors closed'):
        return False
    lock_path = str(path) + '.security-fix.lock'
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError('unsafe lock')
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return _migrate_outscraper_locked(path, scripts)
    finally:
        os.close(fd)


def _migrate_outscraper_locked(path, scripts):
    from lib.mcp_outscraper import register_outscraper

    original, info = read_source(path)
    if info.st_uid != os.getuid():
        return False
    config = json.loads(original)
    entry = config.get('mcp', {}).get('outscraper')
    if not isinstance(entry, dict):
        return False  # Other runtime schemas need their own launcher adaptation.
    values = [entry[key]['OUTSCRAPER_API_KEY'] for key in ('env', 'environment')
              if isinstance(entry.get(key), dict) and 'OUTSCRAPER_API_KEY' in entry[key]]
    if not values:
        return False
    stored = run(['gopass', 'show', '-n', 'aidevops/OUTSCRAPER_API_KEY'])
    if (stored.returncode or any(not isinstance(value, str) or
                                stored.stdout.rstrip(b'\n') != value.encode() for value in values)
            or run(['bash', str(scripts / 'secret-helper.sh'), 'check', 'OUTSCRAPER_API_KEY']).returncode):
        print('Retained MCP literals: store/choose the matching OUTSCRAPER_API_KEY with aidevops secret set first.')
        return False
    # Reuse the setup migration; do not build a second launcher implementation.
    register_outscraper({'mcp': config['mcp'], 'tools': config.setdefault('tools', {})})
    fd, temporary = tempfile.mkstemp(prefix='.mcp-migrate-', dir=str(Path(path).parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as output:
            json.dump(config, output, indent=2)
            output.write('\n')
            output.flush()
            os.fsync(output.fileno())
        current = os.stat(path, follow_symlinks=False)
        if (current.st_dev, current.st_ino, current.st_mtime_ns, current.st_size) != (
                info.st_dev, info.st_ino, info.st_mtime_ns, info.st_size):
            raise ValueError('config changed')
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return True


# GH#39412: same remedy wording as setup's Codex migration (setup/modules/config.sh).
TOML_PARSER_REMEDY = 'needs Python 3.11+ or tomli (python3 -m pip install --user tomli, or install Python 3.11+)'


class TomlParserMissing(Exception):
    """The source is readable, but this interpreter has neither tomllib nor tomli."""


def toml_loads():
    # Codex CLI uses TOML; tomllib is stdlib from Python 3.11. Stock macOS
    # python3 is 3.9, so accept tomli like lib/codex_mcp_toml.py does.
    try:
        import tomllib
    except ImportError:
        try:
            import tomli as tomllib
        except ImportError:
            return None
    return tomllib.loads


def parse_config(path, original):
    if str(path).endswith('.toml'):
        loads = toml_loads()
        if loads is None:
            raise TomlParserMissing(str(path))
        return loads(original)  # TOMLDecodeError subclasses ValueError.
    return json.loads(original)


def mcp_findings(path):
    try:
        original, _ = read_source(path)
        config = parse_config(path, original)
        # OpenCode: mcp; Claude/Cursor: mcpServers; Codex: mcp_servers.
        for key in ('mcp', 'mcpServers', 'mcp_servers'):
            yield from mcp_servers(path, config.get(key, {}))
    except TomlParserMissing:
        # Distinct from mcp-unreadable: the cause is the interpreter, not the file.
        yield finding(path, 0, '', 'mcp-toml-parser-missing')
    except (OSError, ValueError, UnicodeError, AttributeError, ImportError):
        yield finding(path, 0, '', 'mcp-unreadable')


def mcp_servers(path, servers):
    if isinstance(servers, dict):
        for server, entry in servers.items():
            if isinstance(entry, dict):
                yield from mcp_entry(path, server, entry)


def mcp_entry(path, server, entry):
    for block in ('env', 'environment'):
        env = entry.get(block, {})
        if not isinstance(env, dict):
            continue
        for name, value in env.items():
            if is_credential_file_reference(name, value):
                if unsafe_credential_file(name, value):
                    yield finding(path, 0, name, 'mcp-credential-file', server=server, block=block)
            elif is_mcp_literal(name, value):
                yield finding(path, 0, name, 'mcp-literal', server=server, block=block)


def is_credential_file_reference(name, value):
    return (name.endswith(('_CREDENTIALS', '_FILE', '_PATH'))
            and isinstance(value, str) and (os.path.isabs(value) or value.startswith('~/')))


# GH#40976: a credential word anywhere in a *_PATH name keeps the strict check.
CREDENTIAL_PATH_NAME = re.compile(r'(?:^|_)(?:KEY|TOKEN|SECRET|PASSWORD|PASS|CREDENTIALS?)(?:_|$)')


def program_or_location_path(name, info):
    """A *_PATH naming an executable or directory, e.g. Codex's
    NODE_REPL_NODE_PATH or CODEX_CLI_PATH, is not a credential file. Such
    targets are world-readable by design, so the permission test would flag
    every one. Names carrying a credential word stay strict."""
    if not name.endswith('_PATH') or CREDENTIAL_PATH_NAME.search(name[:-len('_PATH')]):
        return False
    return stat.S_ISDIR(info.st_mode) or (
        stat.S_ISREG(info.st_mode) and bool(info.st_mode & 0o111))


def unsafe_credential_file(name, value):
    # Metadata only: never read the credential or include its path in findings.
    try:
        info = os.lstat(os.path.expanduser(value))
    except FileNotFoundError:
        return False  # A missing reference is not a secret leak.
    except (OSError, ValueError):
        return True  # Uninspectable references must not silently pass.
    if program_or_location_path(name, info):
        return False
    return (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
            or bool(info.st_mode & 0o077))


def is_mcp_literal(name, value):
    if is_credential_file_reference(name, value):
        return False
    return bool(SECRET_NAME.search(name) and isinstance(value, str) and value
                and not re.fullmatch(r'\{(?:env|file):[^{}]+\}', value))
