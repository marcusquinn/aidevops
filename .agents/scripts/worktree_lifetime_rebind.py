#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Re-bind a managed worktree identity whose device number changed across a reboot.

GH#41191: identities record ``st_dev:st_ino``. Block device numbering is not
stable across boots (virtio, NVMe or device-mapper reordering), so a reboot can
change ``st_dev`` while the disk, inodes and Git directories stay the same.
Without a re-bind every pre-reboot generation refuses cleanup and reuse forever.

The re-bind is deliberately narrow and fails closed otherwise:

- path, admin and common directories are unchanged;
- each recorded inode number is unchanged and at least one device differs;
- the record is unsealed, has no pending creation or archive operation, and
  every launch carries a valid boot ID different from the current boot, so
  the device change is explained by a reboot and no owner can survive it;
- no stored receipt binds the old worktree identity (those stay as evidence).

GH#41677: macOS also renumbers APFS ``st_dev`` at boot, but has no
``/proc`` boot ID, and legacy-guards creation records and producer journals
carry no launches. For those, "recorded in an earlier boot" is proven by
time: the record (or journal) predates the current boot's start time. The
same device-only rule applies, and an unreadable boot time keeps the refusal.
"""

import re
import subprocess  # nosec B404 -- fixed sysctl argv only, never a shell
import sys
import time

import worktree_lifetime_owner as owner

STABLE_FIELDS = ("path", "admin", "common")
INODE_FIELDS = ("source_inode", "admin_inode")
JOURNAL_FIELDS = ("directory_inode", "output_inode")
SYSCTL = "/usr/sbin/sysctl"


def boot_epoch():
    """Return the current boot's start time in epoch seconds.

    Linux reads ``/proc/stat`` ``btime``; macOS reads ``kern.boottime``
    ``sec = N`` (never the trailing ``usec``). Raises when unknown.
    """
    if sys.platform.startswith("linux"):
        with open("/proc/stat", encoding="ascii") as stream:
            for line in stream:
                if line.startswith("btime "):
                    return int(line.split()[1])
        raise ValueError("missing Linux boot time")
    if sys.platform != "darwin":
        raise OSError("boot time unsupported on this platform")
    output = subprocess.check_output([SYSCTL, "-n", "kern.boottime"], text=True,  # nosec B603
                                     stderr=subprocess.DEVNULL, timeout=5)
    match = re.search(r"\bsec = (\d+)", output)
    if match is None:
        raise ValueError("unparseable kern.boottime")
    return int(match.group(1))


def _epoch(reader):
    """Boot time from reader, or None so callers fail closed."""
    try:
        value = reader()
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else None


def _split_inode(value):
    if not isinstance(value, str) or value.count(":") != 1:
        return None
    device, number = value.split(":")
    if not (device.isdecimal() and number.isdecimal()):
        return None
    return device, number


def _device_only_change(recorded, observed):
    """Return True when only the device component of recorded inodes changed."""
    if not (isinstance(recorded, dict) and isinstance(observed, dict)):
        return False
    if set(recorded) != set(observed):
        return False
    if any(recorded.get(field) != observed.get(field) for field in STABLE_FIELDS):
        return False
    changed = False
    for field in INODE_FIELDS:
        old, new = _split_inode(recorded.get(field)), _split_inode(observed.get(field))
        if old is None or new is None or old[1] != new[1]:
            return False
        changed = changed or old[0] != new[0]
    return changed


def _binds_worktree_identity(launch):
    for key in ("quiescence", "observation_quiescence"):
        receipt = launch.get(key)
        if isinstance(receipt, dict) and "worktree_identity" in receipt:
            return True
    return False


def _previous_boot_only(record, current_boot):
    launches = record.get("launches")
    if not (isinstance(launches, list) and launches and owner.valid_boot_id(current_boot)):
        return False
    return all(isinstance(launch, dict) and owner.valid_boot_id(launch.get("boot_id"))
               and launch["boot_id"] != current_boot and not _binds_worktree_identity(launch)
               for launch in launches)


def rebind(record, observed, boot_reader=owner.boot_id):
    """Rewrite record identity in place when a reboot only renumbered the device.

    Returns True after a re-bind; False leaves the record untouched so the
    caller's "worktree generation changed" refusal still applies.
    """
    if record.get("state") == "sealed" or record.get("creation_pending") or "archive_operation" in record:
        return False
    if not _device_only_change(record.get("identity"), observed):
        return False
    try:
        current_boot = boot_reader()
    except OSError:
        return False
    if not _previous_boot_only(record, current_boot):
        return False
    history = record.setdefault("identity_rebinds", [])
    history.append({"from": dict(record["identity"]), "observed_boot": current_boot,
                    "reason": "device-renumbered-across-boot", "at": time.time()})
    record["identity"] = dict(observed)
    return True


def legacy_previous_boot(record, observed, epoch_reader=None):
    """GH#41677: accept a legacy-guards identity renumbered by a reboot.

    Legacy records (macOS creation) have no launches, so the boot-ID rule never
    applies. Accept only a device-only change of a record created before the
    current boot. The record is not mutated: sealed proofs compare it with the
    database row byte for byte.
    """
    if record.get("backend") != "legacy-guards" or "manager" in record or "launches" in record:
        return False
    created = record.get("created_at")
    if isinstance(created, bool) or not isinstance(created, (int, float)):
        return False
    if not _device_only_change(record.get("identity"), observed):
        return False
    epoch = _epoch(epoch_reader or boot_epoch)
    return epoch is not None and created < epoch


def rebind_journal_devices(directory, record, epoch_reader=None):
    """GH#41677: re-bind a producer journal written before a device renumbering.

    The caller holds the transaction's exclusive operation lock. The live
    transaction directory must keep its inode number on the device of its
    parent; the journal must predate the current boot; and every identity the
    restore sweep compares (``directory_inode``, ``output_inode`` and the
    pending ``canonical_restore`` ``*_inode`` fields) must name that one old
    device. Only the device component is rewritten, in memory: later checks
    still compare each inode number with the live object, and the record is
    persisted only by an existing reclaim transition. Returns True after a
    re-bind; otherwise the record is untouched.
    """
    recorded = _split_inode(record.get("directory_inode"))
    live = directory.lstat()
    if recorded is None or recorded[1] != str(live.st_ino) or recorded[0] == str(live.st_dev):
        return False
    if directory.parent.lstat().st_dev != live.st_dev:
        return False
    fields = [(record, key) for key in JOURNAL_FIELDS if key in record]
    receipt = record.get("canonical_restore")
    if isinstance(receipt, dict):
        fields += [(receipt, key) for key in sorted(receipt) if key.endswith("_inode")]
    values = [_split_inode(holder[key]) for holder, key in fields]
    if any(value is None or value[0] != recorded[0] for value in values):
        return False
    epoch = _epoch(epoch_reader or boot_epoch)
    if epoch is None or (directory / "journal.json").lstat().st_mtime >= epoch:
        return False
    for (holder, key), value in zip(fields, values):
        holder[key] = f"{live.st_dev}:{value[1]}"
    record.setdefault("identity_rebinds", []).append(
        {"reason": "device-renumbered-across-boot", "from_device": recorded[0],
         "to_device": str(live.st_dev), "boot_epoch": epoch, "at": time.time()})
    return True


def require_identity(record, observed, boot_reader=owner.boot_id, epoch_reader=None):
    """Shared admission check: same generation, or a proven device re-bind."""
    if record.get("identity") == observed:
        return
    if legacy_previous_boot(record, observed, epoch_reader):
        return
    owner.require(rebind(record, observed, boot_reader), "worktree generation changed")
