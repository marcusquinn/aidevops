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
"""

import time

import worktree_lifetime_owner as owner

STABLE_FIELDS = ("path", "admin", "common")
INODE_FIELDS = ("source_inode", "admin_inode")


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


def require_identity(record, observed, boot_reader=owner.boot_id):
    """Shared admission check: same generation, or a proven device re-bind."""
    if record.get("identity") == observed:
        return
    owner.require(rebind(record, observed, boot_reader), "worktree generation changed")
