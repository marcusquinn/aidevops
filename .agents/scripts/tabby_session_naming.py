# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Managed tmux session naming: next numbered slot or a validated explicit name."""

import re

from tabby_session_config import SessionError

MAX_NUMBER = 999999999


def numeric_suffix(name, prefix):
    suffix = name[len(prefix):]
    return int(suffix) if suffix.isascii() and suffix.isdigit() else None


def requested_name(host, value):
    """Canonical explicit name: `10`, `010` or `oc-10` -> `oc-010`; `review` -> `oc-review`.

    An all-digit value is always a slot number, even when the prefix is numeric.
    """
    prefix = host["sessionPrefix"]
    suffix = value[len(prefix):] if value.startswith(prefix) and not value.isdigit() else value
    # tmux rewrites '.' and ':' in names, so explicit names exclude them.
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", suffix):
        raise SessionError("Invalid --name; use letters, digits, dash, underscore after prefix " + prefix)
    number = numeric_suffix(suffix, "")
    if number is None:
        return prefix + suffix
    if not 0 < number <= MAX_NUMBER:
        raise SessionError("Numbered --name must be between 1 and " + str(MAX_NUMBER))
    return prefix + format(number, "03d")


def existing_conflict(sessions, name, prefix):
    """Existing session with the same name, or the same numeric slot (oc-10 vs oc-010)."""
    number = numeric_suffix(name, prefix)
    for session in sessions:
        if session["name"] == name or (number is not None and numeric_suffix(session["name"], prefix) == number):
            return session["name"]
    return None


def next_name(host, sessions, explicit=None):
    """Explicit canonical name if free, else the next numbered name."""
    prefix = host["sessionPrefix"]
    if explicit:
        conflict = existing_conflict(sessions, explicit, prefix)
        if conflict:
            raise SessionError("Session " + conflict + " already exists; attach with restore " + host["id"])
        return explicit
    number = max((n for n in (numeric_suffix(s["name"], prefix) for s in sessions) if n is not None),
                 default=0) + 1
    if number > MAX_NUMBER:
        raise SessionError("Numbered session range exhausted")
    return prefix + format(number, "03d")


def planned_creation(host, sessions, name):
    """Dry-run plan; an explicit name fails on the same conflicts as a real new."""
    return ("would-create " + next_name(host, sessions, name)) if name else "would-create-next-numbered-session"


def canonical_name(args, selected):
    """Validate --name before any SSH probe or Tabby launch."""
    if args.name is None:
        return None
    if args.action != "new":
        raise SessionError("--name is only valid with new")
    return requested_name(selected[0], args.name)
