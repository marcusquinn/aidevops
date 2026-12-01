# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Small POSIX remote protocol: never change remote configuration or kill work."""

import re
import shlex
import subprocess
import time

from tabby_session_config import SessionError, ssh_argv
from tabby_session_errors import TransientSSHError, probe_error
from tabby_session_protocol import extract_response, framed_command


class CreationCollision(SessionError):
    """Only a verified tmux duplicate-name response authorizes a new attempt."""


INVENTORY = r"""
command -v tmux >/dev/null 2>&1 || exit 127
export LC_ALL=C
out=$(tmux list-sessions -F 'S|#{session_id}|#{session_created}|#{pid}|#{session_name}' 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
    case "$out" in
        *'no server running'*|*'no sessions'*|*'No such file or directory'*) exit 0 ;;
        *) exit 71 ;;
    esac
fi
printf '%s\n' "$out"
tmux list-clients -F 'C|#{client_pid}|#{session_id}' || exit 71
"""


def remote(host, script):
    begin, end, wrapped = framed_command(script)
    try:
        result = subprocess.run(  # nosec B603 - validated SSH argv, remote POSIX script quoted once
                                ssh_argv(host) + [host["sshHost"], "sh -c " + shlex.quote(wrapped)],
                                stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                timeout=45, check=False)
    except subprocess.TimeoutExpired:
        raise TransientSSHError("SSH probe timed out (no authentication logs retained)") from None
    except OSError:
        raise SessionError("Cannot start local SSH probe") from None
    if result.returncode == 127:
        raise SessionError("Remote tmux is unavailable")
    if result.returncode == 75:
        extract_response(result.stdout, begin, end)
        raise CreationCollision("Concurrent tmux creation collision")
    if result.returncode:
        raise probe_error(result.returncode, result.stderr)
    return extract_response(result.stdout, begin, end)


def inventory_response(host):
    # Tab restoration may overlap SSH handshakes/channel creation. Retry only
    # read-only probes: retrying an uncertain new-session command can create work twice.
    for attempt in range(4):
        try:
            return remote(host, INVENTORY)
        except TransientSSHError as exc:
            if attempt == 3:
                raise SessionError(str(exc) + "; inventory failed after 4 attempts") from None
            time.sleep(2 ** (attempt + 1))


def natural_key(name, prefix):
    suffix = name[len(prefix):]
    return (0, int(suffix), name) if suffix.isascii() and suffix.isdigit() else (1, 0, name)


def parse_session(fields, host):
    _, sid, created, server, name = fields
    if not re.fullmatch(r"\$[0-9]+", sid) or not created.isdigit() or not server.isdigit():
        raise SessionError("Invalid tmux session identity")
    if not name.startswith(host["sessionPrefix"]):
        return None
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", name):
        raise SessionError("Unsupported tmux session name; use letters, digits, dot, dash, underscore")
    return {"sid": sid, "created": created, "server": server, "name": name}


def inventory(host):
    sessions, clients = [], set()
    for line in inventory_response(host).splitlines():
        # Keep the complete name for filtering/validation, even if an unrelated
        # session contains the delimiter. Managed names cannot contain pipes.
        fields = line.split("|", 4)
        if len(fields) == 5 and fields[0] == "S":
            session = parse_session(fields, host)
            if session:
                sessions.append(session)
        elif len(fields) == 3 and fields[0] == "C" and fields[1].isdigit():
            clients.add((fields[1], fields[2]))
        elif line:
            raise SessionError("Unexpected tmux inventory response")
    return sorted(sessions, key=lambda s: natural_key(s["name"], host["sessionPrefix"])), clients


def numeric_suffix(name, prefix):
    suffix = name[len(prefix):]
    return int(suffix) if suffix.isascii() and suffix.isdigit() else None


def requested_name(host, value):
    """Canonical explicit name: `10`, `010` or `oc-10` -> `oc-010`; `review` -> `oc-review`."""
    prefix = host["sessionPrefix"]
    suffix = value[len(prefix):] if value.startswith(prefix) else value
    # tmux rewrites '.' and ':' in names, so explicit names exclude them.
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", suffix):
        raise SessionError("Invalid --name; use letters, digits, dash, underscore after prefix " + prefix)
    if suffix.isascii() and suffix.isdigit():
        number = int(suffix)
        if not 0 < number <= 999999999:
            raise SessionError("Numbered --name must be between 1 and 999999999")
        return prefix + format(number, "03d")
    return prefix + suffix


def existing_conflict(sessions, name, prefix):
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
    if number > 999999999:
        raise SessionError("Numbered session range exhausted")
    return prefix + format(number, "03d")


def create_once(host, name):
    """One atomic tmux creation; CreationCollision means tmux saw a duplicate name."""
    script = "command -v tmux >/dev/null 2>&1 || exit 127\nexport LC_ALL=C\n" + (
        "out=$(tmux new-session -d -s " + shlex.quote(name) + " -P -F '#{session_id}' 2>&1)\n"
        "rc=$?\n"
        "if [ \"$rc\" -eq 0 ]; then printf '%s\\n' \"$out\"; else\n"
        "case \"$out\" in 'duplicate session:'*) exit 75 ;; *) exit 71 ;; esac\nfi")
    # tmux itself arbitrates creation: never attach to a colliding name.
    try:
        sid = remote(host, script).strip()
    except CreationCollision:
        raise
    except SessionError as exc:
        # A lost reply may hide successful creation. Never allocate another
        # session merely because a subsequent inventory contains that name.
        raise SessionError("Creation failed/uncertain for " + name + ": " + str(exc)
                           + "; use list/restore before retrying new") from None
    try:
        current, clients = inventory(host)
    except SessionError:
        raise SessionError("Created " + name + "; refresh failed; use list/restore to recover") from None
    for session in current:
        if session["sid"] == sid:
            return session, clients
    raise SessionError("Session created but refresh failed; list/restore to recover remote work")


def create(host, name=None):
    """Create the next numbered session, or exactly `name` (canonical) when given."""
    # Explicit names are never retried: a collision means that session exists.
    for _ in range(1 if name else 5):
        target = next_name(host, inventory(host)[0], name)
        try:
            return create_once(host, target)
        except CreationCollision:
            if name:
                raise SessionError("Session " + name + " was created concurrently; attach with restore "
                                   + host["id"]) from None
    raise SessionError("Concurrent creation collisions; retry new (existing work preserved)")


def attach_command(host, session, marker):
    # Explicit POSIX shell even when the account's login shell is fish/csh.
    # Evaluate identity and queue attachment within the same tmux server. A
    # separate SSH inventory check cannot prevent ID reuse after a restart.
    identity = "#{&&:#{==:#{session_created}," + session["created"] + "},#{==:#{pid}," + session["server"] + "}}"
    condition = "#{&&:" + identity + ",#{m:" + host["sessionPrefix"] + "*,#{session_name}}}"
    attach = "attach-session -t " + shlex.quote(session["sid"])
    reject = "display-message -p 'Session identity changed; no replacement attached; run restore again'"
    script = "printf '%s%s\\n' " + shlex.quote(marker) + ' "$$" >&2\n'
    script += "exec tmux if-shell -F -t " + shlex.quote(session["sid"]) + " " + shlex.quote(condition)
    script += " " + shlex.quote(attach) + " " + shlex.quote(reject)
    return ssh_argv(host, probe=False) + [host["sshHost"], "sh -c " + shlex.quote(script)]
