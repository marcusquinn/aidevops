#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Candidate-local user-space observations, never historical completion evidence.

No service management, privileged inspector, session stops or receipt mutations.
A plan is not an idle receipt; no process enumeration is performed.
"""

import os
from pathlib import Path
import sys


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def observe():
    """Bind repeated checks to the current unprivileged Linux execution context."""
    require(sys.platform == "linux" and os.getuid() != 0,
            "maintenance:requires-unprivileged-linux")
    boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    require(bool(boot), "maintenance:boot-identity-unavailable")
    return {"uid": os.getuid(), "boot_id": boot, "mode": "user-space"}


def require_unused(path):
    """Check source ownership only; liveness comes from recorded identities."""
    require(path.stat().st_uid == os.getuid(), "maintenance:source-owner-mismatch")
