"""Pre-write backup snapshots for ~/.config/opencode/opencode.json (GH#42542).

Uses the ~/.aidevops/opencode-backups/YYYYMMDD_HHMMSS/opencode.json directory
contract enforced by setup/_backup.sh so incremental runtime-config updates
always retain a restorable snapshot before modifying the shared config.
"""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import json
import os
import re
import shutil
import tempfile
import time

_SNAPSHOT_DIR_PATTERN = re.compile(r'^20\d{6}_\d{6}$')


def _parse_backup_keep_count(keep_count):
    """Return a positive backup retention count matching _backup.sh defaults."""
    raw = keep_count if keep_count is not None else os.environ.get('BACKUP_KEEP_COUNT', '10')
    try:
        parsed = int(raw)
        return parsed if parsed >= 1 else 10
    except (TypeError, ValueError):
        return 10


def _valid_snapshot_dirs(backup_base):
    """Return sorted attributable YYYYMMDD_HHMMSS snapshot directories."""
    if not os.path.isdir(backup_base) or os.path.islink(backup_base):
        return []
    dirs = [
        os.path.join(backup_base, entry)
        for entry in os.listdir(backup_base)
        if _SNAPSHOT_DIR_PATTERN.match(entry)
    ]
    return sorted(path for path in dirs if os.path.isdir(path) and not os.path.islink(path))


def _latest_snapshot_matches(existing_bytes, leaf_name, snapshot_dirs):
    """Return True when the newest snapshot already holds identical bytes."""
    if not snapshot_dirs:
        return False
    try:
        with open(os.path.join(snapshot_dirs[-1], leaf_name), 'rb') as handle:
            return handle.read() == existing_bytes
    except OSError:
        return False


def _next_snapshot_dir(backup_base):
    """Allocate a fresh YYYYMMDD_HHMMSS snapshot directory name."""
    epoch = int(time.time())
    for offset in range(60):
        candidate = os.path.join(backup_base, time.strftime('%Y%m%d_%H%M%S', time.localtime(epoch + offset)))
        if not os.path.exists(candidate):
            return candidate
    return None


def _prune_old_snapshots(backup_base, keep_count):
    """Keep the newest keep_count attributable snapshot directories."""
    dirs = _valid_snapshot_dirs(backup_base)
    for old_dir in dirs[:-keep_count] if len(dirs) > keep_count else ():
        shutil.rmtree(old_dir, ignore_errors=True)


def _touch_no_index_marker(directory):
    """Write .metadata_never_index best-effort to match _backup.sh."""
    try:
        with open(os.path.join(directory, '.metadata_never_index'), 'a', encoding='utf-8'):
            pass
    except OSError:
        pass


def _json_content_unchanged(existing_bytes, new_content_bytes):
    """Return True when raw bytes or parsed JSON objects are identical."""
    if existing_bytes == new_content_bytes:
        return True
    try:
        return json.loads(existing_bytes.decode('utf-8')) == json.loads(new_content_bytes.decode('utf-8'))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return False


def _read_snapshot_source(config_path, new_content_bytes):
    """Return (existing_bytes, source_mode) when config_path exists and changes."""
    if not os.path.isfile(config_path) or os.path.islink(config_path):
        return None
    try:
        with open(config_path, 'rb') as handle:
            existing_bytes = handle.read()
        source_mode = os.stat(config_path).st_mode & 0o777
    except OSError:
        return None
    return None if _json_content_unchanged(existing_bytes, new_content_bytes) else (existing_bytes, source_mode)


def _write_snapshot_file(snapshot_dir, leaf_name, existing_bytes, source_mode):
    """Atomically persist existing_bytes inside snapshot_dir/leaf_name."""
    os.makedirs(snapshot_dir, exist_ok=True)
    _touch_no_index_marker(snapshot_dir)
    snapshot_file = os.path.join(snapshot_dir, leaf_name)
    fd, tmp_path = tempfile.mkstemp(dir=snapshot_dir, suffix='.tmp', prefix='.snap-')
    try:
        try:
            os.fchmod(fd, source_mode or 0o600)
        except OSError:
            pass
        with os.fdopen(fd, 'wb') as handle:
            handle.write(existing_bytes)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_path, snapshot_file)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        shutil.rmtree(snapshot_dir, ignore_errors=True)
        raise
    return snapshot_file


def snapshot_opencode_config(config_path, new_content_bytes, backup_base=None, keep_count=None):
    """Back up an existing opencode.json before rewriting it with changed content."""
    source = _read_snapshot_source(config_path, new_content_bytes)
    if source is None:
        return None
    existing_bytes, source_mode = source

    base = backup_base or os.path.expanduser('~/.aidevops/opencode-backups')
    os.makedirs(base, exist_ok=True)
    _touch_no_index_marker(base)
    leaf_name = os.path.basename(config_path)
    if _latest_snapshot_matches(existing_bytes, leaf_name, _valid_snapshot_dirs(base)):
        return None

    snapshot_dir = _next_snapshot_dir(base)
    if not snapshot_dir:
        return None
    snapshot_file = _write_snapshot_file(snapshot_dir, leaf_name, existing_bytes, source_mode)
    _prune_old_snapshots(base, _parse_backup_keep_count(keep_count))
    return snapshot_file
