---
name: cloudron-app-packaging
description: "Official Cloudron app packaging skill - Dockerfile patterns, manifest, addons, build methods"
mode: subagent
imported_from: external
tools:
  read: true
  write: true
  edit: true
  bash: true
  webfetch: true
  task: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Cloudron App Packaging (Official Skill)

Cloudron apps are Docker images plus `CloudronManifest.json`. The platform provides a readonly filesystem, addon services, and a managed backup/restore lifecycle.

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Upstream**: [git.cloudron.io/docs/skills](https://git.cloudron.io/docs/skills) (`cloudron-app-packaging`) | [docs.cloudron.io/packaging](https://docs.cloudron.io/packaging/)
- **Reference files**: `cloudron-app-packaging-skill/manifest-ref.md`, `cloudron-app-packaging-skill/addons-ref.md`
- **Also see**: `cloudron-app-packaging.md` (native aidevops guide: helpers, local dev, Dockerfile/start.sh patterns, pre-packaging checks) and `cloudron-app-publishing-skill.md` (required version catalog, public metadata, keyless image/catalog provenance, visual assets, and publication lifecycle)
- **Last upstream review**: `74e455bd03f5` ("Document cloudron/base 6.0.0, node-base, and python-base."); adopted the `cloudron builder` command migration and runtime guidance while retaining the reviewed image allowlist below. Python child images need a separate policy review before helper-managed use.

```bash
npm install -g cloudron
cloudron login my.example.com
cloudron init                    # creates CloudronManifest.json and Dockerfile
cloudron install                 # on-server build, or last cloudron builder image
cloudron update                  # same image selection for an existing app
# For any independently distributed package, initialize and maintain
# CloudronVersions.json and keyless release provenance using
# cloudron-app-publishing-skill.md.
```

<!-- AI-CONTEXT-END -->

## Key Constraints

| Constraint | Detail |
|------------|--------|
| Filesystem readonly | Writable: `/tmp`, `/run` (ephemeral), `/app/data` (persisted, requires `localstorage` addon) |
| Addons for services | Databases, caching, email, auth via addons — env vars injected at runtime, re-read every start |
| Manifest declares all | `CloudronManifest.json`: metadata, ports, addon requirements |
| Web traffic | App listens HTTP — platform handles ordinary web TLS |
| Memory default | 256 MB (RAM + swap). Set `memoryLimit` in manifest |

For a protocol requiring native TLS, a separately manifest-declared TCP listener
can use the `tls` addon. Document and qualify that exception; never replace the
platform's normal HTTPS path. Keep human/operator guides under `docs/` and
AI-only context under `.agents/`, with conventional root entrypoints linking
them. See the native packaging guide's **Managed Package Lifecycle** section.

## Build Methods (9.1+)

| Method | Command | Notes |
|--------|---------|-------|
| On-server (default) | `cloudron install` / `cloudron update` | Uploads source, builds on server, and rebuilds from backed-up source on restore |
| Registry builder | `cloudron builder login` → `cloudron builder build` → `cloudron install` / `cloudron update` | Builds via the Container registry app and remembers the last image |

The current CLI uses `cloudron builder`, not the removed `cloudron build` command.
Run `cloudron builder build` from the package directory. `cloudron builder reset`
clears the remembered repository. Install/update can use the last builder image
(with a confirmation prompt on a TTY); use an explicit `--image` in automation.
Private images require the registry in the server's private-registry settings,
unless the repository is public. Registry pushes require publication authority.

## Dockerfile & `start.sh`

Use `Dockerfile`, `Dockerfile.cloudron`, or `cloudron/Dockerfile`. See `cloudron-app-packaging.md` "Dockerfile Patterns" for stack-specific variants.

### Base images

| App type | Image | Notes |
|----------|-------|-------|
| General | `cloudron/base:6.0.2@sha256:3b2c72e405f6e04abd52d22fc285e08710df9e6bdaef3c1850b0c27f00d5bc7b` | Ubuntu 26.04; includes `shared-mime-info` and the patched CA bundle. No PHP, Node, Apache, pip/venv, or mongosh. |
| Node 24 | `cloudron/node-base:24-20260920@sha256:d984683ec59bf2379130bf41cf3c2b6bc0453f327297d7183525cb05424e7b34` | Node at `/usr/local/node/bin`, already on `PATH`. |
| PHP 8.5 | `cloudron/php-base:8.5-20260920@sha256:a59a4334fbf50ebfdf8f6cc5527e099e4586349a1aefc546e85f7401ea366d65` | Prefer when the app supports PHP 8.5. |
| PHP 8.4 | `cloudron/php-base:8.4-20260920@sha256:e9352b5fba7ad0a231b8a9e454034400a3a34a7fe1800425f634d32ffcae4a52` | Use when the app is not ready for PHP 8.5. |

Reviewed 2026-10-08 against the official [base-image source](https://git.cloudron.io/platform/docker-base-image) and Docker Hub. Runtime child images now use immutable series-date tags; do not reuse the stale floating PHP `8.4`/`8.5` tags. Review the tags and verify digests periodically rather than silently floating to a newer image.

General base re-reviewed 2026-10-21 at upstream `v6.0.1` (`d52c466b6e11`): adopts Ubuntu `resolute-20261006`, `shared-mime-info`, and the `ca-certificates >= 20260816ubuntu0.26.04.1` build requirement (USN-8944-1, emSign removal). Docker Hub and `docker manifest inspect` verify the Linux amd64 digest above. The helper pin and existing release/monitor fixtures are aligned; this does not upgrade the separately reviewed dated Node/PHP images.

General base 6.0.2 adopted 2026-12-13 (Docker Hub tag pushed 2026-12-02): Docker Hub and `docker buildx imagetools inspect` confirm the Linux amd64 digest above. The upstream source host was bot-protected during review, so the `v6.0.1..v6.0.2` changelog was not read; the patch-level bump keeps the runtime exclusions unchanged.

Upstream also documents dated `cloudron/python-base` images for Python 3.11–3.14.
These are not yet in the helper's reviewed image allowlist; do not substitute
them without an explicit policy review. For uv/conda applications, upstream uses
`cloudron/base` with an application-managed interpreter. Node/PHP apps needing a
Python sidecar can install `python3-venv` in their runtime image (not reinstall it).
Apps needing a Node major other than 24 install their own runtime on the base image.

Apache is supplied by `php-base`, not the general base; static Apache apps must
install it. For PHP-FPM, disable the Apache PHP module with `a2dismod php8.5` and
enable `php8.5-fpm` with `a2enconf` (use 8.4 paths on that series). Ghostscript for
Imagick PDF is supplied by `php-base`; other images must install it if needed.
No base image includes `mongosh`: packages requiring it must install a reviewed
official tarball rather than copying from `cloudron/mongotools`.

Official 6.0.0 packages (RustFS and SeaweedFS) declare `minBoxVersion: "9.1.0"`; qualify migrations on that recommended baseline and check package-specific platform requirements. This observation does not establish a universal technical minimum for every base-image consumer. During transition the exact legacy 5.1.0 digest is release-compatible, but compatibility audits produce one upgrade finding. See the native guide's **Base Image** section.

For Node apps, switch to the pinned Node image and remove the old `/usr/local/node-24.19.0/bin` PATH override:

```dockerfile
FROM cloudron/node-base:24-20260920@sha256:d984683ec59bf2379130bf41cf3c2b6bc0453f327297d7183525cb05424e7b34
```

### Redis APT source on `cloudron/base:6.0.x`

Before the first `apt-get update`, handle the inherited `packages.redis.io`
source to avoid `NO_PUBKEY 1DAFBC586C45B649`. If the build needs no packages
from that repository, remove only its source file (verified on 6.0.2).
Using Cloudron's Redis addon at runtime does not require the APT source.

```dockerfile
RUN rm -f /etc/apt/sources.list.d/redis.list
```

Otherwise, keep `redis.list`. Verify Redis's current signing key against its
published full fingerprint and install it in dearmored form at the `signed-by`
path `/usr/share/keyrings/redis-archive-keyring.gpg` before updating.
Never use `trusted=yes` or `--allow-unauthenticated`.

### Non-PHP structure

```dockerfile
FROM cloudron/base:6.0.2@sha256:3b2c72e405f6e04abd52d22fc285e08710df9e6bdaef3c1850b0c27f00d5bc7b
RUN mkdir -p /app/code
WORKDIR /app/code
COPY . /app/code/
RUN ln -sf /run/app/config.json /app/code/config.json
RUN chmod +x /app/code/start.sh
CMD [ "/app/code/start.sh" ]
```

### PHP structure

```dockerfile
FROM cloudron/php-base:8.5-20260920@sha256:a59a4334fbf50ebfdf8f6cc5527e099e4586349a1aefc546e85f7401ea366d65
RUN mkdir -p /app/code
WORKDIR /app/code
RUN a2enmod rewrite php8.5
CMD [ "/app/code/start.sh" ]
```

**Base image requirement:** the final stage MUST use the applicable reviewed SHA-pinned Cloudron base/runtime image. The helper accepts the current base, Node and PHP pins above, plus the exact legacy 5.1.0 pin during transition. Platform tooling (file manager, web terminal, log viewer) depends on their utilities. Other runtime variants require an explicit policy review, not a wildcard digest exemption. Current non-PHP SHA is tracked at [hub.docker.com/r/cloudron/base/tags](https://hub.docker.com/r/cloudron/base/tags).

Multi-stage builds are acceptable for compilation, asset bundling, or other build-time work. Only the final stage must use the applicable pinned Cloudron base image.

```dockerfile
FROM cloudron/node-base:24-20260920@sha256:d984683ec59bf2379130bf41cf3c2b6bc0453f327297d7183525cb05424e7b34 AS build
WORKDIR /build
COPY . .
RUN npm ci && npm run build

FROM cloudron/node-base:24-20260920@sha256:d984683ec59bf2379130bf41cf3c2b6bc0453f327297d7183525cb05424e7b34
RUN mkdir -p /app/code
WORKDIR /app/code
COPY --from=build /build/dist /app/code/dist
COPY start.sh /app/code/
RUN chmod +x /app/code/start.sh
CMD [ "/app/code/start.sh" ]
```

### `start.sh` Conventions

- Drop privileges: `exec gosu cloudron:cloudron <cmd>` (e.g. `exec gosu cloudron:cloudron node /app/code/server.js`)
- Reset ownership on every start: `chown -R cloudron:cloudron /app/data`
- Gate first-run setup: `if [[ ! -f /app/data/.initialized ]]; then ...; touch /app/data/.initialized; fi`
- Log to stdout/stderr; fallback logs: `/run/<subdir>/*.log` (two levels deep, autorotated)
- Multiple processes: use `supervisor` or `pm2`; see `cloudron-app-packaging.md` "start.sh Architecture"
- Run database migrations on each start; addon env vars can change across restarts.

### Writable directories

| Path | Persists across restarts | Backed up |
|------|--------------------------|-----------|
| `/tmp` | No | No |
| `/run` | No | No |
| `/app/data` | Yes | Yes (requires `localstorage` addon) |

Put generated runtime config in `/run`. Put persistent user/app data in `/app/data`.

### Memory-aware worker count

```bash
if [[ -f /sys/fs/cgroup/cgroup.controllers ]]; then
    memory_limit=$(cat /sys/fs/cgroup/memory.max)
    [[ "${memory_limit}" == "max" ]] && memory_limit=$((2 * 1024 * 1024 * 1024))
else
    memory_limit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
fi
worker_count=$((memory_limit / 1024 / 1024 / 150))
worker_count=$((worker_count > 8 ? 8 : worker_count))
worker_count=$((worker_count < 1 ? 1 : worker_count))
```

## Manifest Essentials

```json
{
  "id": "com.example.myapp",
  "title": "My App",
  "author": "Jane Developer <jane@example.com>",
  "version": "1.0.0",
  "healthCheckPath": "/",
  "httpPort": 8000,
  "addons": { "localstorage": {} },
  "manifestVersion": 2
}
```

Common fields beyond the minimum:

| Field | Purpose |
|-------|---------|
| `memoryLimit` | Max memory in bytes (default 256 MB) |
| `tcpPorts` / `udpPorts` | Non-HTTP port bindings exposed to the user |
| `httpPorts` | Additional HTTP services on secondary domains |
| `multiDomain` | Enable alias domains |
| `optionalSso` | Allow install without user management |
| `configurePath` | Admin panel path shown in dashboard |
| `postInstallMessage` | Markdown shown after install (supports `<sso>`/`<nosso>` tags) |
| `minBoxVersion` | Minimum platform version required |
| `runtimeDirs` | Writable subdirs of `/app/code` (not backed up, not persisted across updates) |
| `persistentDirs` | Writable dirs persisted across updates but not in filesystem backup; pair with `backupCommand` |
| `backupCommand` / `restoreCommand` | Dump/restore `persistentDirs` into/from `/app/data` during backup/restore |

Full field reference: [manifest-ref.md](cloudron-app-packaging-skill/manifest-ref.md).

## Addons

| Addon | Provides | Key env var |
|-------|----------|-------------|
| `localstorage` | Writable `/app/data` + backup | -- |
| `mysql` | MySQL 8.0 | `CLOUDRON_MYSQL_URL` |
| `postgresql` | PostgreSQL 14.9 | `CLOUDRON_POSTGRESQL_URL` |
| `mongodb` | MongoDB 8.0 | `CLOUDRON_MONGODB_URL` |
| `redis` | Redis 8.4 (persistent) | `CLOUDRON_REDIS_URL` |
| `ldap` / `oidc` | LDAP v3 / OpenID Connect auth | `CLOUDRON_LDAP_URL` / `CLOUDRON_OIDC_DISCOVERY_URL` |
| `sendmail` / `recvmail` | Outgoing SMTP / Incoming IMAP | `CLOUDRON_MAIL_SMTP_SERVER` / `CLOUDRON_MAIL_IMAP_SERVER` |
| `email` | Full SMTP + IMAP + ManageSieve | multiple |
| `proxyAuth` | Auth wall | -- |
| `scheduler` | Cron tasks | -- |
| `tls` | App certificate files | `/etc/certs/tls_cert.pem` |
| `turn` | STUN/TURN service | `CLOUDRON_TURN_SERVER` |
| `docker` | Create containers (restricted) | `CLOUDRON_DOCKER_HOST` |

Adding `oidc`, `ldap` or `proxyAuth` in an update does not enable SSO for existing installs whose `sso` flag is `false` (the flag is fixed at install). Installs with `sso: true` receive the new addon's variables. See [Adding an auth addon in an update](cloudron-app-packaging-skill/manifest-ref/05-behavior.md#adding-an-auth-addon-in-an-update).

Full env var lists and options: [addons-ref.md](cloudron-app-packaging-skill/addons-ref.md).

## Stack Notes

| Stack | Notes |
|-------|-------|
| Apache | Disable default sites, `Listen 8000`, send errors to stderr, `exec /usr/sbin/apache2 -DFOREGROUND` |
| Nginx | Put temp paths in `/run/` (`client_body_temp_path`, `proxy_temp_path`) and run with supervisor |
| PHP | Symlink sessions to `/run/php/sessions` |
| Java | Read the cgroup memory limit and set `-XX:MaxRAM` |

## Debugging

```bash
cloudron logs [-f]       # view/follow logs
cloudron exec            # shell into app
cloudron debug           # pause app (read-write fs)
cloudron debug --disable # exit debug mode
```

## Build Methods

- **On-server (default)**: `cloudron install` and `cloudron update` upload source and build on the server. No local Docker required; simplest workflow, but it uses server CPU/RAM.
- **Registry builder**: `cloudron builder login` and `cloudron builder build` build and push via a [Container registry](https://docs.cloudron.io/packages/container-registry/) app (requires a Cloudron 10 host); install or update using the resulting image. Without a Cloudron 10 registry (e.g. Cloudron 9.1), build and push with Docker (`docker build` / `docker push`) to a registry you control, then install or update with that image.

Use `cloudron builder reset` to clear the remembered repository. The old `cloudron build` commands no longer exist in the current CLI; check the installed builder's help for supported flags.

## Examples

Published apps are open source: https://git.cloudron.io/packages. Browse by framework: [PHP](https://git.cloudron.io/explore/projects?tag=php) | [Node](https://git.cloudron.io/explore/projects?tag=node) | [Python](https://git.cloudron.io/explore/projects?tag=python) | [Ruby/Rails](https://git.cloudron.io/explore/projects?tag=rails) | [Java](https://git.cloudron.io/explore/projects?tag=java) | [Go](https://git.cloudron.io/explore/projects?tag=go) | [Rust](https://git.cloudron.io/explore/projects?tag=rust)
