"""Talk auto-join helpers for chat-agent-nc-access.py (kept separate to bound file complexity)."""

import json
import re
import shlex
import subprocess  # nosec B404 -- only for TimeoutExpired; remote execution is injected by the caller
from time import monotonic

ROOM_SQL = (
    "select json_build_array(r.token, coalesce(r.object_type, ''), a.actor_type, a.actor_id) "
    "from oc_talk_rooms r join oc_talk_attendees a on a.room_id = r.id where r.type = 2"
)
TOKEN = re.compile(r"^[A-Za-z0-9]+$")
UID = re.compile(r"^[A-Za-z0-9._@-]+$")


def group_rooms(remote, ssh, app):
    """{token: {"object": str, "actors": set of (actor_type, actor_id)}} for group conversations."""
    script = f'psql "$CLOUDRON_POSTGRESQL_URL" -XAt -v ON_ERROR_STOP=1 -c "{ROOM_SQL}"\n'
    output = remote(ssh, app, script)
    if not output:
        return {}
    rooms = {}
    invalid = set()
    # JSON escapes embedded newlines; split only on psql's record separator, not Unicode line boundaries.
    for line in output.removesuffix("\n").split("\n"):
        token, fields = attendee_record(line)
        if fields is None:
            invalid.add(token)
            continue
        obj, kind, actor = fields
        room = rooms.setdefault(token, {"object": obj, "actors": set()})
        room["actors"].add((kind, actor))
    return {token: room for token, room in rooms.items() if token not in invalid}


def attendee_record(line):
    """Decode a record; bail out of discovery if it cannot be tied to a room."""
    try:
        row = json.loads(line)
    except ValueError as err:
        raise SystemExit("invalid JSON in Talk attendee records") from err
    if not isinstance(row, list) or not row or not isinstance(row[0], str) or not TOKEN.fullmatch(row[0]):
        raise SystemExit("missing or invalid room token in Talk attendee records")
    fields = row[1:]
    if len(fields) != 3 or not all(isinstance(value, str) for value in fields):
        return row[0], None
    if not fields[1] or not fields[2]:
        return row[0], None
    return row[0], fields


def actor_allowed(actor, user_groups, allowed):
    """True for a group in `allowed` or a user belonging to one; any other actor type is refused."""
    kind, name = actor
    if kind == "groups":
        return name in allowed
    return kind == "users" and bool(allowed & set(user_groups.get(name, [])))


def room_eligible(room, user_groups, allowed):
    """A plain group room (no attached object) whose every participant is allowed."""
    if room["object"] != "" or not room["actors"]:
        return False
    return all(actor_allowed(a, user_groups, allowed) for a in room["actors"])


def eligible_rooms(rooms, user_groups, args):
    """Tokens of rooms the agent should join, skipping excluded and already-joined rooms."""
    allowed = set(args.auto_join_group)
    skip = set(args.auto_join_exclude)
    return [t for t, room in sorted(rooms.items())
            if t not in skip and ("users", args.agent_user) not in room["actors"]
            and room_eligible(room, user_groups, allowed)]


def remote_error(err):
    if isinstance(err, subprocess.TimeoutExpired):
        return f"remote command timed out after {err.timeout}s"
    return str(err)


def join_room(remote, ssh, app, agent, token):
    """Add the agent to one room; return a diagnostic only on failure."""
    script = f"php /app/code/occ talk:room:add --user {shlex.quote(agent)} {shlex.quote(token)}\n"
    try:
        remote(ssh, app, script)
    except (SystemExit, subprocess.TimeoutExpired) as err:
        return f"auto-join {token[:6]} failed: {remote_error(err)}"
    return None


def auto_join(remote, args, user_groups, *, deadline):
    """Return joined rooms (candidates in dry-run mode) and any diagnostics."""
    try:
        rooms = group_rooms(remote, args.ssh, args.app)
    except (SystemExit, subprocess.TimeoutExpired) as err:
        return [], [f"auto-join discovery failed: {remote_error(err)}"]
    tokens = eligible_rooms(rooms, user_groups, args)
    if args.dry_run:
        return tokens, []
    joined = []
    errors = []
    for token in tokens:
        if monotonic() >= deadline:
            errors.append("auto-join stopped: provisioner remote work budget exhausted")
            break
        failure = join_room(remote, args.ssh, args.app, args.agent_user, token)
        if failure is None:
            joined.append(token)
        else:
            errors.append(failure)
    return joined, errors
