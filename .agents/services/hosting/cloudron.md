---
description: Cloudron self-hosted app platform
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: true
  grep: true
  webfetch: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Cloudron App Platform Guide

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Type**: Self-hosted app platform (100+ apps), auto-updates/backups/SSL
- **Host OS**: Vendor-required Ubuntu x64; verify the exact fresh-install release in [Cloudron requirements](https://docs.cloudron.io/installation/) and [OS selection](../../reference/os-selection.md). Do not substitute Rocky/Alpine or assume ARM support
- **NetBird / multiple brands**: [NetBird guidance](../networking/netbird.md) — private mesh apps share the primary IP with unique native/STUN ports; the optional second-IP public proxy helper is single-instance, not repeatable per app without further tooling
- **Optional GitHub ingress**: [Webhook onboarding](../../reference/github-webhook-onboarding.md) — use verified NetBird optional ingress, Cloudflare Tunnel or a separately reviewed gateway; preserve GitHub signatures and do not replace Cloudron's managed nginx
- **VPN-protected apps and ACL sync**: Read [NetBird integration boundaries](../networking/netbird.md#cloudron-identity-and-vpn-protected-apps); Cloudron 10.0.5 only accepts OpenVPN as its native VPN provider. Custom OIDC is not app user/group enforcement
- **Auth**: API token from Dashboard > Settings > API Access (9.1+: passkey/OIDC login); an expired CLI token is not proof that authorised server access is unavailable
- **Config**: `configs/cloudron-config.json`
- **Commands**: `cloudron-helper.sh [servers|connect|status|apps|install-app|update-app|restart-app|logs|backup-app|domains|add-domain|ssl-status|users|add-user|update-user|health|nginx-http2] [server] [args]`
- **CLI ops**: `cloudron-server-ops-skill.md` (full CLI reference)
- **Packaging**: `cloudron-app-packaging.md` (native), `cloudron-app-packaging-skill.md` (upstream)
- **Publishing**: `cloudron-app-publishing-skill.md` (community packages via CloudronVersions.json)
- **API test**: `curl -H "Authorization: Bearer TOKEN" https://cloudron.domain.com/api/v1/cloudron/status`
- **SSH**: `ssh root@cloudron.domain.com` for direct server diagnosis
- **Access recovery**: Before requesting `cloudron login`, preserve an existing valid scoped token and check authorised root SSH. On the server, inspect `cloudron-support --help` and the installed version/API paths; use only a documented, version-compatible owner recovery flow. Capture output privately, validate TLS origin and PKCE state, do not replace an active support/ghost login, and revoke any temporary session after use. If SSH, authority, or supported recovery semantics are absent, stop that route and use ordinary login. Never reset an owner password, insert tokens in storage, dump credentials, or weaken host-key checking.
- **Forum**: [forum.cloudron.io](https://forum.cloudron.io) — search error messages first
- **Docker**: `docker ps -a` (states), `docker logs <container>`, `docker exec -it <container> /bin/bash`
- **Secrets**: Inspect only needed metadata/key names; never dump container environment or credential values into agent output

<!-- AI-CONTEXT-END -->

## Configuration

```bash
cp configs/cloudron-config.json.txt configs/cloudron-config.json
```

```json
{
  "servers": {
    "production": {
      "hostname": "cloudron.yourdomain.com",
      "api_token": "YOUR_CLOUDRON_API_TOKEN_HERE"
    },
    "staging": {
      "hostname": "staging-cloudron.yourdomain.com",
      "api_token": "YOUR_STAGING_CLOUDRON_API_TOKEN_HERE"
    }
  }
}
```

API token: Dashboard > Settings > API Access > Generate.

## Mail filters (Sieve)

ManageSieve listens on port `4190` of the mail server host configured in Cloudron **Email → Settings** (default `my.<primary-domain>`). Authenticate with the full mailbox address and a Cloudron app password with the `mail` scope, stored with `aidevops secret set NAME`. Use `email-sieve-helper.sh copy-to --server my.example.com --user mailbox@example.com --secret NAME --target owner@example.net --dry-run` to preview a keep-and-copy filter; omit `--dry-run` to install and activate it. See [Sieve rules](../email/email-mailbox.md#sieve-rules) for deployment and safe removal.

Cloudron mailboxes also have native `forwards` / `skipInbox` settings in the dashboard. Prefer those when no Sieve logic is needed.

## Troubleshooting

**Always check [forum.cloudron.io](https://forum.cloudron.io) first** — most post-update issues have forum threads with official workarounds.

### Post-Reboot / Post-Update Diagnostic Playbook

Follow in order — each step narrows the diagnosis.

**Step 1: Context**

```bash
ssh root@my.cloudron.domain.com
uptime                                                          # <10 min = apps still starting
last reboot | head -5
journalctl -b -1 --no-pager | grep -i -E 'cloudron.*update|cloudron-updater'
cat /home/yellowtent/box/VERSION
```

**Step 2: Resources**

```bash
free -h && df -h / && uptime
```

**Step 3: Container states**

```bash
docker ps -a --format '{{.State}}' | sort | uniq -c | sort -rn
docker ps -a --filter 'status=exited' --format '{{.Names}}\t{{.Status}}' \
  | grep -v -E 'cleanup|archive|housekeeping|previewcleanup|jobs'
```

**Step 4: Box log** (primary diagnostic)

```bash
tail -100 /home/yellowtent/platformdata/logs/box.log
systemctl status box.service
grep 'app health:' /home/yellowtent/platformdata/logs/box.log | tail -5
```

**Step 5: Monitor** (run every 60s)

```bash
echo "=== $(date) ===" && \
docker ps -a --format '{{.State}}' | sort | uniq -c | sort -rn && \
tail -1 /home/yellowtent/platformdata/logs/box.log
```

### Startup Architecture

Startup sequence (prevents premature intervention):

| Phase | Duration | Details |
|-------|----------|---------|
| Infrastructure | 2-3 min | `box.service` → MySQL, PostgreSQL, MongoDB, mail, graphite, sftp, turn (sequential) |
| Redis sidecars | 3-5 min | One per app with Redis addon, started sequentially (~16s each). Initial `ECONNREFUSED` on attempt 1 is normal |
| App containers | 2-5 min | Concurrency limit (~15). `At concurrency limit, cannot drain anymore` and `N apptasks pending` are normal queuing |
| Health checks | 1-2 min | Apps `unresponsive` until HTTP endpoint responds |

**Expected recovery**: 8-15 min for 30+ apps. High load (5-15) and "restarting"/"not responding" in dashboard are normal during this window.

**When to intervene**: After 15 min if box.log shows same Redis container failing repeatedly (>5 attempts) or container state counts aren't changing.

### Normal Startup vs Stuck

| Symptom | Normal | Stuck |
|---------|--------|-------|
| `ECONNREFUSED` in box.log | Attempt 1-2 per Redis, moves on | Same container >5 attempts, never advances |
| `At concurrency limit` | Pending count decreasing | Pending count static >5 min |
| High load average | Decreasing over 5-10 min | Sustained >10 after 15 min |
| Exited containers | Count decreasing | Count static after 10 min |
| `created` state containers | Transitioning to `running` | Stuck >10 min |

### Known 9.x Post-Update Issues

**Redis not starting (9.1.3+)**: `Permission denied` writing PID to `/run/redis`. One stuck Redis blocks entire sequential chain. Forum: search "redis not starting 9.1".

**DB migration failures (8.x→9.x)**: `oidcClients` migration fails if app's `cloudronManifest.json` has no `addons` object. Symptoms: `Cannot read properties of undefined (reading 'oidc')` or `Unknown column 'pending'/'completed'`. Fix: add empty addons objects to MySQL `apps` table, then `cloudron-support --apply-db-migrations`. Forum: search "Error accessing Dashboard after update from 8.x to 9.x".

**Docker network removal failure**: Infrastructure upgrade 49.8.0→49.9.0 fails — "network has active endpoints". All apps stuck in "Configuring". Fix: disconnect endpoints, remove network, restart box service. Forum: search "Apps stuck in Configuring due to failed infrastructure upgrade".

**Services stuck in "Starting services"**: After 9.0.11, infinite `grep -q avx /proc/cpuinfo` loops on VMs without AVX. Forum: search "Update 9.0.11 Broke Services".

**Health monitor stuck**: Apps work but dashboard shows permanent "Starting...". Fix: `systemctl restart box`. Forum: search "apps responsive but showing a permanent Starting status".

### Container State Reference

| State | Meaning | Action |
|-------|---------|--------|
| `Up` | Healthy | Normal |
| `Restarting` | Crash loop | Check logs — likely app/db issue |
| `Exited (0)` | Clean shutdown | Not yet started (normal post-reboot) |
| `Exited (1)` | Error exit | `docker logs <container>` |
| `Exited (137)` | SIGKILL; possibly OOM | Check kernel logs; distinguish container-limit from host-wide OOM below |
| `Created` | Never started | Waiting in startup queue |

- **Stopped app**: No vhost under `platformdata/nginx/applications/<app-id>/`; the domain may serve the default certificate, potentially causing a TLS name mismatch. Check installed apps with `cloudron list` or the dashboard, not nginx configs or a TLS probe.

### OOM Triage

Cloudron's "Out of memory: mysql service" notification identifies the victim, not necessarily the cause. Exit 137 alone does not prove OOM. Before increasing any limit, inspect kernel evidence around the incident (use `-b -1` for the previous boot if needed):

```bash
journalctl -k --no-pager | grep -E 'oom-kill:constraint|global_oom'
```

- **Container-limit OOM**: `CONSTRAINT_MEMCG` with `oom_memcg=/docker/<id>` (or the equivalent systemd scope) identifies the cgroup that hit its limit. Consider raising that container's limit only after checking host headroom and abnormal workload growth.
- **Host-wide OOM**: `CONSTRAINT_NONE` / `global_oom` means the host exhausted available memory; mysqld may simply be the largest victim. Raising MySQL's limit does not add host RAM and can worsen overcommit. Check `free -h` and swap pressure; reduce aggregate demand, stagger heavy tasks, or add host capacity instead.

**Measure demand including swap**: `docker stats` excludes swap. On cgroup v2, read each running container's `memory.current` and `memory.swap.current` (bytes) and add them for its resident-plus-swapped demand. Resolve the actual cgroup from its host PID rather than assuming the Docker cgroup driver:

```bash
# Replace CONTAINER with a running container name or ID; run on the host.
pid=$(docker inspect --format '{{.State.Pid}}' CONTAINER)
cat "/proc/$pid/cgroup"  # cgroup v2 entry: 0::/docker/<id> or a systemd scope
# Append that entry's path to /sys/fs/cgroup, then read both files there:
cat /sys/fs/cgroup/docker/CONTAINER_ID/memory.current
cat /sys/fs/cgroup/docker/CONTAINER_ID/memory.swap.current
```

Repeat across containers, including shared services, and leave headroom for host processes and backup tasks outside those cgroups. These are current snapshots, not historical peak measurements. If the host uses cgroup v1, these v2 file names do not apply.

**Correlate with tasks and apps**: Using authorised, read-only access to the box database, first verify the installed schema and timestamp units. The Cloudron 10.0.5 audit used `tasks` entries of type `backup_*` with `creationTime` / `ts`, and `eventlog` entries with `action='app.oom'`, to align backup activity with kernel OOM times. Inspect the relevant `backupSites.limitsJson` memory limit without dumping backup credentials. A nightly `tgz` backup's heap and file I/O can push an already overcommitted host into OOM; increasing the victim service's limit will not fix that trigger.

Map container IDs using `docker ps --no-trunc` and the relevant app ID; map app IDs to domains with `apps` joined to `locations` (`type='primary'`). For a MySQL database ID, inspect only the `CLOUDRON_MYSQL_DATABASE` entry in `appAddonConfigs` and its app association. Do not dump full addon configs or container environments: they can contain credentials. Adapt joins and JSON extraction to the verified schema rather than assuming column names across versions.

### Key Log Files

| Log | Location | Purpose |
|-----|----------|---------|
| Box service | `/home/yellowtent/platformdata/logs/box.log` | Primary diagnostic |
| Box status | `systemctl status box.service` | Platform running? |
| App logs | `docker logs <container_name>` | Individual app errors |
| Previous boot | `journalctl -b -1 --no-pager -n 50 -p warning` | Pre-reboot events |
| Built-in diag | `cloudron-support --troubleshoot` | Diagnostic checks |
| Version | `cat /home/yellowtent/box/VERSION` | Installed box version; `package.json` can be stale |

### Database Troubleshooting (MySQL)

```bash
# Find MySQL credentials from app container
docker inspect <app_container> | grep CLOUDRON_MYSQL
# Reveals: CLOUDRON_MYSQL_HOST, PORT, USERNAME, PASSWORD, DATABASE (hex string)

# Connect via the mysql container
docker exec -it mysql mysql -u<username> -p<password> <database>
```

> **Security**: `docker inspect` reveals credentials. Redact passwords before sharing. The `-p$(cat ...)` pattern exposes password in process list — prefer env var injection (see `reference/secret-handling.md` §8.3).

**Charset/Collation Issues** (common after updates):

```sql
-- Check current charset
SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME
FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = 'your_db_hex';

-- Fix table charset (example for Vaultwarden SSO issue)
ALTER TABLE sso_nonce CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
ALTER TABLE sso_users CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
```

### App Recovery

**Recovery mode**: Apps > Select App > Advanced > Enable Recovery Mode. Starts with minimal config, bypassing startup scripts. Use for DB repairs, config fixes, manual migrations.

```bash
docker exec -it <app_container> /bin/bash
# Make fixes, then disable recovery mode via dashboard
```

**App startup failure checklist**:

1. Container state: `docker ps -a | grep <app_subdomain>`
2. Logs: `docker logs --tail 200 <container>`
3. Forum: copy error message to forum.cloudron.io search
4. Database: often charset/migration issues
5. Recovery mode if DB fix needed
6. Apply fix (usually SQL from forum)
7. Restart: dashboard or `docker restart <container>`

**App-specific**: Vaultwarden → `tools/credentials/vaultwarden.md` | WordPress → `tools/wordpress/`

### PHP and runtime security releases

Observed during the 2026-10-21 PHP RCE release (advisory `php-rce-2026-10`); the general playbook is `tools/runtime/php-server-admin.md` "Security Releases". Follow the pinned forum thread for that incident: package rollout takes days and staff post the order.

- **Find PHP apps by probing**, not by app name: forum lists were incomplete and missed LAMP and custom packages. On the host, `docker exec <container> php -r 'echo PHP_VERSION;'` for each running container. Official PHP apps ran Apache mod_php, the highest-risk SAPI in that release. A PHP binary is not proof PHP serves requests: one non-PHP app's old image shipped PHP 7.4 and Apache config with neither running, so confirm a running `apache2` or `php-fpm` process before counting an app as exposed.
- **Fixes arrive as package updates.** The update's changelog names the patched base image and CVE (for example `Update php-base | final to 8.5-20261021` and `security: fix RCEs CVE-…`). Read it from `cloudron inspect` → `apps[].updateInfo.manifest.changelog` before applying. Platform (box) releases are separate and may follow later.
- **Apply from the CLI** with `cloudron update --app <fqdn> --appstore-id <manifest-id>@<version>`. Without `--appstore-id`, the CLI tries to build the current directory and fails with `No CloudronManifest.json found`. Cloudron backs the app up first unless `--no-backup` is given.
- **Stopped apps cannot be updated.** Start one (access-restricted if possible) immediately before updating it, or leave it stopped until it is patched.
- **Interim mitigation:** add the advisory's settings to `/app/data/php.ini` for packages that read it, between marked BEGIN/END comments with a backup, then restart the app so every worker reloads. If `cloudron restart --app` keeps waiting after the container restarted, use the global `--no-wait` flag and confirm the container start time with `docker ps`. Verify the effective value from the web.
- **Mitigations survive the fix.** `/app/data` is app data, so the patched package update keeps the block (observed on Nextcloud 5.9.0 / PHP 8.5.12). Nothing needs undoing before the update. Afterwards, compare the file with its backup (`docker exec <container> diff /app/data/php.ini.bak-<date> /app/data/php.ini`) and decide each setting: remove the marked block exactly, or keep settings the app does not use (Nextcloud uploads in chunks and does not use PHP upload progress) as deliberate hardening, re-labelling the marker so it no longer reads "remove after update".
- **Contain unpatchable apps:** staff confirmed that restricting an app to the Cloudron VPN is a valid interim measure; otherwise stop it. EOL runtimes (PHP 7.x, 8.0, 8.1) get no upstream fix.
- **Host checks in the same incident:** confirm Ubuntu's `ca-certificates` update arrived (`dpkg-query -W ca-certificates` and `/var/log/apt/history.log`); see `tools/security/tls-trust.md`.

### nginx security releases

Observed while mitigating the 2026-11-18 nginx HTTP/2 CVEs (advisory `nginx2root-2026-11`) on three Cloudron 10.1.6 / Ubuntu 26.04 hosts. The reverse proxy is the host's Ubuntu `nginx` package, not an app image, so the fix arrives through Ubuntu security updates (unattended upgrades), not a Cloudron app update. Staff guidance is in the [forum thread](https://forum.cloudron.io/topic/16310/nginx-on-cloudron-and-the-nginx2root-cves-cve-2026-123007-et-al).

- **Scope by feature:** the stock configs had no `mail {}` block, no `quic`/`http3` and no `resolver`, so only the HTTP/2 CVEs applied. Confirm with `grep -rlE 'quic|http3|resolver |^\s*mail\s*\{' /etc/nginx`.
- **One command:** `cloudron-helper.sh nginx-http2 <off|on|status> <server> [--patched-marker CVE-2026-123007] [--force] [--sctp-block|--sctp-unblock]` implements the mitigation below over SSH. It installs `/usr/local/sbin/aidevops-nginx-http2` and `/etc/cron.d/aidevops-nginx-http2` (every 2 minutes). `status` is read-only and prints `h2_on_files`, `h2_off_files`, `legacy_listen_recorded`, `cron`, `sctp_blocked`, `sctp_loaded`, `running_new_binary` and `patched`. `off` applies and installs the cron. `on` reverts, refusing until the `--patched-marker` CVE appears in the changelog unless `--force`. The SCTP flags manage the modprobe block (reboot still needed).
- **Two HTTP/2 forms:** most generated vhosts in `/etc/nginx/applications/<app-id>/` use `http2 on;`, but some (seen on Collabora, Woodpecker and a Matrix admin UI) still use `listen 443 ssl http2;`. The listen form enables HTTP/2 for every vhost on that address:port, so the forum's `sed` of `http2 on` alone leaves HTTP/2 negotiable. Change both, then `nginx -t && systemctl restart nginx`.
- **Configs are regenerated:** about 2 minutes after a reboot, Cloudron rewrote 1–2 vhosts per host with `http2 on`. App changes may do the same. A one-off edit is not durable. Until the package is patched, run a guarded re-apply from `/etc/cron.d` (every 2 minutes was enough). It should:
  - edit only when `http2 on` or `listen ... http2` is present;
  - back up the config directory;
  - record which files used the legacy listen form, so the revert is exact;
  - roll back if `nginx -t` fails, otherwise reload;
  - log with `logger`;
  - do nothing once the changelog lists the CVE.
- **`/etc/nginx` is a symlink** into Cloudron's `platformdata/nginx` directory. `tar -C / etc/nginx` stores only the link, so back up the target (`readlink -f /etc/nginx`). Confirm a backup contains `applications/*.conf` before relying on it. `grep -r /etc/nginx` still works, because grep follows a symlink given on the command line.
- **Verify externally:** `curl -sI --http2 --resolve <app-fqdn>:443:<server-ip> https://<app-fqdn>/ | head -1` must show `HTTP/1.1`. Bypass any CDN, which terminates HTTP/2 itself. A clean `grep` immediately after boot is not proof: the regeneration comes later.
- **SCTP is in use:** Cloudron's `turn` service (coturn) holds kernel SCTP sockets, so `modprobe -r sctp` fails while it runs. Add `/etc/modprobe.d/disable-sctp.conf` (`install sctp /bin/false`, `install sctp_diag /bin/false`) and reboot. Afterwards `turn` started with its UDP/TCP listeners and no SCTP errors (`docker logs --since 10m turn`). Recheck WebRTC/TURN apps.
- **Rolling reboots:** reboot one host at a time, smallest first. Record `docker ps -q | wc -l` and the non-running list first, then wait for the count to return (see "Startup Architecture"). Containers started by hand without a restart policy (`docker inspect -f '{{.HostConfig.RestartPolicy.Name}}'` = `no`) stay stopped; start them again.
- **Revert after the fix** (automated by `nginx-http2 on <server> --patched-marker CVE-2026-123007`; manual steps):
  1. Confirm `zgrep CVE-2026-123007 /usr/share/doc/nginx-common/changelog.Debian.gz`. This changelog marker (also used by `--patched-marker`) suits Cloudron's Ubuntu-built `nginx`, where fixes are backported without an upstream version bump. Vendor or nginx.org builds may never name the CVE; on such non-Cloudron hosts use the advisory's upstream-version check instead.
  2. Check that nginx runs the new binary: `/proc/<master-pid>/exe` must not end in `(deleted)`.
  3. Remove the cron job.
  4. Turn HTTP/2 back on: change `http2 off;` back to `http2 on;`, and change the recorded legacy files' `listen ... 443 ssl;` lines back to `listen ... 443 ssl http2;`.
  5. Run `nginx -t && systemctl restart nginx`.
  6. Remove the SCTP block, then `modprobe sctp` and `docker restart turn`, or reboot.

  Do not count on `box` regenerating every vhost: after a reboot it rewrote only a few.

## Usage Examples

```bash
# Server management
cloudron-helper.sh servers
cloudron-helper.sh status production
cloudron-helper.sh apps production

# App management (install-app|update-app|restart-app|logs|backup-app)
cloudron-helper.sh install-app production wordpress blog.yourdomain.com
cloudron-helper.sh update-app production app-id

# Domain management (domains|add-domain|ssl-status)
cloudron-helper.sh domains production
cloudron-helper.sh add-domain production newdomain.com

# User management (users|add-user|update-user)
cloudron-helper.sh users production
cloudron-helper.sh add-user production newuser@domain.com
```

## Fleet Health Check

A Cloudron host can have `box`/`mysql` failed for weeks while the mail container runs and the dashboard serves an nginx error page. `health` probes each server over SSH and reports JSON:

```bash
cloudron-helper.sh health production                 # JSON, exit 0 ok/warn, 2 critical, 1 usage/config error
cloudron-helper.sh health production --format text --backup-max-hours 36 --disk-warn 80
cloudron-helper.sh health production --extra-unit cron   # drill: a stopped unit name forces a critical exit
```

Checks: `systemctl is-active` for box/mysql/docker/nginx/unbound plus `systemctl --failed`; root disk (warn 85%, critical 95%); `dpkg --audit` (warn); `cloudron-support --check-db-migrations` / `--check-services` (warn); newest `normal` backup age (critical above `--backup-max-hours`, default 48); local `/api/v1/cloudron/status` returns a version. Output never includes credentials.

Manual drill: in a maintenance window `systemctl stop box`, confirm exit 2, then `systemctl start box`.

Routine example (`TODO.md`, see `reference/routines.md`):

```text
- [x] r950 Cloudron fleet health repeat:daily(@06:00) ~2m run:scripts/cloudron-helper.sh health production
```

Complement, not replacement: add an external HTTP monitor on `https://my.<domain>/api/v1/cloudron/status` expecting JSON with a `version` field; an nginx error page then counts as down.

## What's New in 9.1

Source: [forum.cloudron.io/topic/14976](https://forum.cloudron.io/topic/14976/what-s-coming-in-9-1) (released to unstable 2026-03-01)

- **Custom app build/deploy**: `cloudron install` uploads source, builds on-server. Source backed up and rebuilt on restore.
- **Community packages**: Third-party apps via `CloudronVersions.json` URL in dashboard. Aidevops-packaged apps use keyless image/catalog provenance, while Cloudron currently does not enforce it client-side. See `cloudron-app-publishing-skill.md` and `reference/release-artifact-provenance.md`.
- **Passkey auth**: FIDO2/WebAuthn. Tested: Bitwarden, YubiKey 5, Nitrokey, native browser/OS.
- **OIDC CLI login**: Browser-based OIDC for CLI. Pre-obtained API tokens still work for CI/CD.
- **Addon upgrades**: MongoDB 8, Redis 8.4, Node.js 24.x
- **ACME ARI**: RFC 9773 certificate renewal information
- **Backup integrity verification UI** and improved progress reporting

## Related Skills and Subagents

| Resource | Path | Purpose |
|----------|------|---------|
| App packaging (native) | `tools/deployment/cloudron-app-packaging.md` | Packaging guide with aidevops helpers |
| App packaging (upstream) | `tools/deployment/cloudron-app-packaging-skill.md` | Official Cloudron skill with manifest/addon refs |
| App publishing | `tools/deployment/cloudron-app-publishing-skill.md` | CloudronVersions.json and community packages |
| Server ops | `tools/deployment/cloudron-server-ops-skill.md` | Full CLI reference for managing apps |
| Git reference | `tools/deployment/cloudron-git-reference.md` | git.cloudron.io packaging patterns |
| Helper script | `scripts/cloudron-helper.sh` | Multi-server management via API |
| Package helper | `scripts/cloudron-package-helper.sh` | Local packaging development workflow |
| Nextcloud notify_push | `scripts/cloudron-nextcloud-notify-push-heal.sh` | Self-healing push daemon sidecar + App Proxy for Cloudron Nextcloud (setup: `services/communications/chat-agent.md`) |
