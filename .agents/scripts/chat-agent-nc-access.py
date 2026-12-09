#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""chat-agent-nc-access.py: chat agent provisioner that prints the broker's access map.

For a Cloudron-hosted Nextcloud, reads (read-only) each user's mounts from `oc_mounts` and the
group membership, then prints the provisioner JSON `chat-agent-bridge.mjs` expects:

    {"roles": {"<user>": ["<group>", ...]},
     "access": {"<user>": ["<path relative to the sync user's files root>", ...]},
     "rooms": [],
     "joined": ["<room token>", ...]}   # only with --agent-user and --auto-join-group

`access` says which parts of the sync user's tree (the desktop-synced folder the broker serves)
each user can open: a user's home or share mount on the same storage as one of the sync
user's mounts maps onto the sync user's mount point. "" means the whole tree.

Usage: chat-agent-nc-access.py --ssh root@host --app <cloudron-app-id> --sync-user <uid>
               [--exclude-user <uid> ...]
        [--agent-user <uid> --auto-join-group <group> ... [--auto-join-exclude <token> ...] [--dry-run]]

Auto-join: adds the agent user (`occ talk:room:add`) to every group conversation (Talk type 2)
whose participants are all users or groups within the listed Nextcloud groups. Rooms with guests,
e-mail, federated or other participants, excluded tokens and one-to-one rooms are never joined.
Already-joined rooms are skipped, so `joined` lists only new joins. With --dry-run,
`would_join` lists candidates and nobody is added. Optional discovery or join failures
are reported under `auto_join_errors` without dropping the base access plan.
"""

import argparse
import json
import re
import shlex
import subprocess  # nosec B404 -- fixed ssh argv only, never a local shell
import sys

APP_ID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
SSH_TARGET = re.compile(r"^[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+$")
SQL = (
    "select m.user_id, m.mount_point, s.id, coalesce(f.path, ''), m.mount_provider_class "
    "from oc_mounts m join oc_storages s on s.numeric_id = m.storage_id "
    "left join oc_filecache f on f.fileid = m.root_id"
)


def remote(ssh, app, script):
    """Run a bash script inside the Nextcloud app container; return stdout."""
    if not SSH_TARGET.match(ssh) or not APP_ID.match(app):
        raise SystemExit("--ssh must be user@host and --app a Cloudron app id (UUID)")
    cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", ssh,
           f"docker exec -i -u www-data {app} bash -s"]
    # The script is fixed SQL/occ text on stdin; ssh target and app id are validated above.
    out = subprocess.run(cmd, input=script, capture_output=True, text=True, timeout=300)  # nosec B603 B607
    if out.returncode != 0:
        raise SystemExit(f"remote command failed: {out.stderr.strip()[-300:]}")
    return out.stdout


ROOM_SQL = (
    "select json_build_array(r.token, coalesce(r.object_type, ''), a.actor_type, a.actor_id) "
    "from oc_talk_rooms r join oc_talk_attendees a on a.room_id = r.id where r.type = 2"
)
TOKEN = re.compile(r"^[A-Za-z0-9]+$")
UID = re.compile(r"^[A-Za-z0-9._@-]+$")


def group_rooms(ssh, app):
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


def join_room(ssh, app, agent, token):
    """Add the agent to one room; return a diagnostic only on failure."""
    script = f"php /app/code/occ talk:room:add --user {shlex.quote(agent)} {shlex.quote(token)}\n"
    try:
        remote(ssh, app, script)
    except (SystemExit, subprocess.TimeoutExpired) as err:
        return f"auto-join {token[:6]} failed: {remote_error(err)}"
    return None


def auto_join(args, user_groups, errors):
    """Add the agent to eligible rooms, or return candidates in dry-run mode."""
    try:
        rooms = group_rooms(args.ssh, args.app)
    except (SystemExit, subprocess.TimeoutExpired) as err:
        errors.append(f"auto-join discovery failed: {remote_error(err)}")
        return []
    tokens = eligible_rooms(rooms, user_groups, args)
    if args.dry_run:
        return tokens
    joined = []
    for token in tokens:
        failure = join_room(args.ssh, args.app, args.agent_user, token)
        if failure is None:
            joined.append(token)
        else:
            errors.append(failure)
    return joined


def mounts(ssh, app):
    script = f'psql "$CLOUDRON_POSTGRESQL_URL" -At -F "\x1f" -c "{SQL}"\n'
    rows = []
    for line in remote(ssh, app, script).splitlines():
        parts = line.split("\x1f")
        if len(parts) != 5:
            continue
        user, point, storage, root, provider = parts
        if provider.endswith("LocalHomeMountProvider") or root == "":
            root = "files"  # a home mount: the files tree of that storage
        mount_rel = point.strip("/").split("/", 2)
        local = mount_rel[2] if len(mount_rel) > 2 and mount_rel[1] == "files" else ""
        rows.append({"user": user, "storage": storage, "root": root.strip("/"), "local": local.strip("/")})
    return rows


def roles(ssh, app):
    out = remote(ssh, app, "php /app/code/occ group:list --output=json\n")
    result = {}
    for group, users in json.loads(out).items():
        for user in users:
            result.setdefault(user, []).append(group)
    return {u: sorted(g) for u, g in result.items()}


def under(path, root):
    return root == "" or path == root or path.startswith(root + "/")


def join(*parts):
    return "/".join(p for p in parts if p)


def access_map(rows, sync_user, exclude):
    mine = [r for r in rows if r["user"] == sync_user]
    if not mine:
        raise SystemExit(f"no mounts for sync user {sync_user}")
    result = {}
    for user in sorted({r["user"] for r in rows} - set(exclude)):
        paths = set()
        for theirs in (r for r in rows if r["user"] == user):
            for m in (x for x in mine if x["storage"] == theirs["storage"]):
                if under(theirs["root"], m["root"]):
                    paths.add(join(m["local"], theirs["root"][len(m["root"]):].strip("/")))
                elif under(m["root"], theirs["root"]):
                    paths.add(m["local"])
        # Minimise: drop paths inside another listed path.
        result[user] = sorted(p for p in paths if not any(o != p and under(p, o) for o in paths))
    return result


def parse_args():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--ssh", required=True, help="ssh target of the Cloudron host, e.g. root@host")
    ap.add_argument("--app", required=True, help="Cloudron app id (the container name)")
    ap.add_argument("--sync-user", required=True, help="Nextcloud user whose files are synced locally")
    ap.add_argument("--exclude-user", action="append", default=[], help="user to leave out (e.g. the agent)")
    ap.add_argument("--agent-user", help="Nextcloud user of the chat agent (required for auto-join)")
    ap.add_argument("--auto-join-group", action="append", default=[], help="group whose rooms the agent joins")
    ap.add_argument("--auto-join-exclude", action="append", default=[], help="room token never to join")
    ap.add_argument("--dry-run", action="store_true", help="list the rooms it would join; join none")
    args = ap.parse_args()
    if args.auto_join_group and not args.agent_user:
        ap.error("--auto-join-group needs --agent-user")
    if args.agent_user is not None and not UID.fullmatch(args.agent_user):
        ap.error("invalid --agent-user value")
    if not all(TOKEN.fullmatch(token) for token in args.auto_join_exclude):
        ap.error("invalid --auto-join-exclude value")
    return args


def main():
    args = parse_args()
    rows = mounts(args.ssh, args.app)
    user_groups = roles(args.ssh, args.app)
    plan = {"roles": user_groups, "access": access_map(rows, args.sync_user, args.exclude_user), "rooms": []}
    if args.auto_join_group:
        errors = []
        plan["would_join" if args.dry_run else "joined"] = auto_join(args, user_groups, errors)
        if errors:
            plan["auto_join_errors"] = errors
    json.dump(plan, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
