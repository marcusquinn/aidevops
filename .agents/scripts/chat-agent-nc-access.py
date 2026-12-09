#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""chat-agent-nc-access.py: chat agent provisioner that prints the broker's access map.

For a Cloudron-hosted Nextcloud, reads (read-only) each user's mounts from `oc_mounts` and the
group membership, then prints the provisioner JSON `chat-agent-bridge.mjs` expects:

    {"roles": {"<user>": ["<group>", ...]},
     "access": {"<user>": ["<path relative to the sync user's files root>", ...]},
     "rooms": []}

`access` says which parts of the sync user's tree (the desktop-synced folder the broker serves)
each user can open: a user's home or share mount on the same storage as one of the sync
user's mounts maps onto the sync user's mount point. "" means the whole tree.

Usage: chat-agent-nc-access.py --ssh root@host --app <cloudron-app-id> --sync-user <uid>
       [--exclude-user <uid> ...]
"""

import argparse
import json
import re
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


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--ssh", required=True, help="ssh target of the Cloudron host, e.g. root@host")
    ap.add_argument("--app", required=True, help="Cloudron app id (the container name)")
    ap.add_argument("--sync-user", required=True, help="Nextcloud user whose files are synced locally")
    ap.add_argument("--exclude-user", action="append", default=[], help="user to leave out (e.g. the agent)")
    args = ap.parse_args()
    rows = mounts(args.ssh, args.app)
    plan = {"roles": roles(args.ssh, args.app), "access": access_map(rows, args.sync_user, args.exclude_user), "rooms": []}
    json.dump(plan, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
