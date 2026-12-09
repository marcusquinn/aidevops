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
import subprocess  # nosec B404 -- fixed ssh argv only, never a local shell
import sys
from functools import partial
from time import monotonic

import chat_agent_nc_autojoin as autojoin

APP_ID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
SSH_TARGET = re.compile(r"^[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+$")
PLAN_BUDGET_SECONDS = 570  # Leave 30s to hand back JSON before runProvisioner's 600s timeout.
GROUP_PAGE_SIZE = 500
SQL = (
    "select m.user_id, m.mount_point, s.id, coalesce(f.path, ''), m.mount_provider_class "
    "from oc_mounts m join oc_storages s on s.numeric_id = m.storage_id "
    "left join oc_filecache f on f.fileid = m.root_id"
)


def remote(ssh, app, script, *, deadline):
    """Run a bash script inside the Nextcloud app container; return stdout."""
    if not SSH_TARGET.match(ssh) or not APP_ID.match(app):
        raise SystemExit("--ssh must be user@host and --app a Cloudron app id (UUID)")
    cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", ssh,
           f"docker exec -i -u www-data {app} bash -s"]
    timeout = min(300, deadline - monotonic())
    if timeout <= 0:
        raise SystemExit("provisioner remote work budget exhausted")
    # The script is fixed SQL/occ text on stdin; ssh target and app id are validated above.
    out = subprocess.run(cmd, input=script, capture_output=True, text=True, timeout=timeout)  # nosec B603 B607
    if out.returncode != 0:
        raise SystemExit(f"remote command failed: {out.stderr.strip()[-300:]}")
    return out.stdout


def mounts(run_remote, ssh, app):
    script = f'psql "$CLOUDRON_POSTGRESQL_URL" -At -F "\x1f" -c "{SQL}"\n'
    rows = []
    for line in run_remote(ssh, app, script).splitlines():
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


def roles(run_remote, ssh, app):
    result = {}
    offset = 0
    while True:
        script = f"php /app/code/occ group:list --output=json --limit={GROUP_PAGE_SIZE} --offset={offset}\n"
        groups = json.loads(run_remote(ssh, app, script))
        # Nextcloud merges group backends, so a nonempty page can be shorter than the requested limit.
        if groups == [] or groups == {}:
            break
        for group, users in groups.items():
            for user in users:
                result.setdefault(user, set()).add(group)
        offset += GROUP_PAGE_SIZE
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
    if args.agent_user is not None and not autojoin.UID.fullmatch(args.agent_user):
        ap.error("invalid --agent-user value")
    if not all(autojoin.TOKEN.fullmatch(token) for token in args.auto_join_exclude):
        ap.error("invalid --auto-join-exclude value")
    return args


def main():
    deadline = monotonic() + PLAN_BUDGET_SECONDS
    args = parse_args()
    run_remote = partial(remote, deadline=deadline)
    rows = mounts(run_remote, args.ssh, args.app)
    user_groups = roles(run_remote, args.ssh, args.app)
    plan = {"roles": user_groups, "access": access_map(rows, args.sync_user, args.exclude_user), "rooms": []}
    if args.auto_join_group:
        tokens, errors = autojoin.auto_join(run_remote, args, user_groups, deadline=deadline)
        plan["would_join" if args.dry_run else "joined"] = tokens
        if errors:
            plan["auto_join_errors"] = errors
    json.dump(plan, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
