<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# WP-CLI Command Reference

Quick-reference for common WP-CLI commands, organized by domain. For site configuration, access patterns, and workflows, see `wp-admin.md`.

## Content Management

### Posts & Pages

```bash
wp post list --post_type=post --post_status=publish
wp post create --post_type=post --post_title="New Post" --post_status=draft
wp post update 123 --post_title="Updated Title"
wp post delete 123 --force
wp post meta get 123 _thumbnail_id
wp post meta update 123 custom_field "value"
```

### Custom Post Types

```bash
wp post-type list
wp post list --post_type=product --post_status=any
wp post create --post_type=product --post_title="New Product" --post_status=publish
```

### Media

```bash
wp media list
wp media import https://example.com/image.jpg
wp media regenerate --yes
wp post list --post_type=attachment --post_status=inherit --meta_key=_wp_attached_file --format=ids | xargs wp post delete
```

### Taxonomies

```bash
wp term list category
wp term create category "New Category" --description="Description"
wp term list post_tag
wp post term add 123 category "Category Name"
```

### Menus

```bash
wp menu list
wp menu create "Main Menu"
wp menu item add-post main-menu 123
wp menu item add-custom main-menu "Custom Link" https://example.com
wp menu location assign main-menu primary
```

## Plugin Management

```bash
wp plugin list [--status=active]
wp plugin install kadence-blocks --activate
wp plugin install antispam-bee fluent-smtp query-monitor --activate
wp plugin update kadence-blocks
wp plugin update --all [--dry-run]
wp plugin deactivate plugin-name [--all]
wp plugin delete plugin-name
wp plugin search "seo" --fields=name,slug,rating
```

### Fleet rollout of a self-hosted plugin release

#### Resumable command (operator-controlled)

`wp-fleet-helper.sh` coordinates `plan`, `backup`, `deploy`, `verify` and `report`.
It reads the allowlisted, tenant-aware `wp-helper.sh --export-sites` inventory;
shared server references and SSH aliases retain the existing authentication path.
When neither the active tenant nor global `wordpress-sites.json` exists, sites
come from `~/.config/aidevops/site-inventory.json` (WordPress platforms only).
This fallback is read-only and in memory; existing WordPress configs take precedence.
Ownership type (or environment) supplies the category, and hosting account references
supply SSH transport fields. `wp-helper.sh --config` reports the source in use.
Omit `--tenant` to use this global fallback; an explicit `--tenant` still requires
that tenant's WordPress config and never silently selects the global inventory.
Inventory, manifests, artifacts, backups and checkpoints are private: never attach
them to public issues. Python 3.6+ and WP-CLI must already exist on selected hosts;
the helper does not install dependencies or contact sites without explicit selection.

```bash
# Replace placeholders; use a private directory outside repository/web roots.
wp-fleet-helper.sh plan --run-dir "<private-run-directory>" \
  --tenant "<tenant>" --sites "<site-id>,<other-site-id>" \
  --scan-parent "<approved-host-parent>" --remote-storage "<private-host-backup-directory>" \
  --slug "<slug>" --repository "<owner/repository>" --tag "<published-tag>" \
  --asset "<published-asset.zip>" --version "X.Y.Z" --sha256 "<trusted-64-character-sha256>"
wp-fleet-helper.sh backup --run-dir "<private-run-directory>"
# Only after reviewing the exact plan, including every logical URL/health state:
wp-fleet-helper.sh deploy --run-dir "<private-run-directory>" \
  --apply --approve "<exact-plan-fingerprint>"
wp-fleet-helper.sh verify --run-dir "<private-run-directory>"
wp-fleet-helper.sh report --run-dir "<private-run-directory>"
```

Planning is read-only on the hosts (WP-CLI bootstrap can still run installed
plugin hooks). It pins a published asset ID, trusted SHA-256, annotated tag commit,
signature verification and successful exact-commit CI. An unverifiable annotated
tag requires an explicit `--trust-decision "<operator-reviewed-rationale>"` recorded
in the fingerprint; unsigned lightweight tags are refused. No release publication,
updater diagnostic, option write or persistent request-limiter bypass is performed.
The expected archive entry point is `<slug>/<slug>.php`; numeric versions only.
Custom plugin locations and symlinked config/plugin trees are refused during
planning rather than risking a different upgrader destination.

Select `--category "<category>"` instead of site IDs, or explicitly opt into bounded
read-only discovery with `--discover-ssh "<SSH-alias>" --scan-parent "<approved-parent>"`
instead of registry selection. Discovery never silently scans an account: depth is
limited to four levels/10,000 directories, symlink directories are not followed,
and canonical roots must remain under the approved parent. Registry aliases are
deduplicated by remote account/host identity plus canonical root; every multisite
URL and its original activation state is captured. All selected installations must
share the approved scan parent; use separate plans otherwise.

By default each URL must return 200 without fatal markers. Use
`--health "<private-expectations.json>"` during planning for explicit per-URL exceptions
(a JSON object mapping exact URLs to HTTP status integers, e.g. a protected staging
URL to 401). Redirect statuses are checked rather than silently following them.
Optional `--audit-argv '["<plugin-command>","audit"]' --audit-read-only` records an
operator-supplied read-only WP-CLI argv and runs it once per logical URL in `verify`.
This attestation is an authority boundary, not a sandbox for untrusted commands;
transport/path/bootstrap override flags and arbitrary shell strings are refused.

Backups contain a WP-CLI DB dump, config and plugin copies, with checksums, private
0700 directories/0600 files, outside the approved scan parent. WP-CLI owns database
authentication and temporary client configuration; control manifests never contain
credential values. Use a known non-web-served host location: the helper cannot
infer every unrelated web server alias. Deployment first checks the entire selected
inventory, every URL, activation/version/bytes and every complete backup. It uses
the normal WordPress upgrader without activation flags, stages one verified ZIP per
host/plan and skips an already-installed release only when **all** files match.

Repeat a phase with `--resume` to revalidate immutable release, scope, backups and
installed bytes; completion flags alone never authorize a reinstall. Checkpoints
are atomic and reports are sanitized counts. Fixed account/canonical-root locks
cover different run IDs and backup directories; they do not prevent native updates
or hosting operations. Lock contention, newer versions, retired roots, changed
inventory, altered bytes or failed health stop the run without shrinking scope.
An interrupted upgrader leaving partial bytes requires operator inspection, not
blind force reinstall. An orphaned published backup/checkpoint or lock also needs
inspection; there is no unsafe stale-lock takeover.

Backups and historical evidence are retained. Failure never automatically restores
plugin files or imports a DB, recreates retired roots, edits content/features or
changes unrelated plugins. Rollback is deliberately not implemented: schema
compatibility and separate authority must be established outside this helper.
Offline stub/filesystem verification is provided by
`bash .agents/scripts/tests/test-wp-fleet-helper.sh`; a real hosting/WordPress
rollout is **not** verified by those tests and requires separately authorized runtime
validation. The release builder remains build/check-only.

#### Explicit updater diagnostic and manual fallback

For a GitHub-updater release, use the GitHub-channel zip built by
[the plugin release workflow](wp-plugin-release.md#release-steps-github-channel).
Before updating the fleet, test one representative site's update check in cron
context (replace the plugin basename with its actual entry file):

```bash
wp eval 'if (!defined("DOING_CRON")) { define("DOING_CRON", true); } $updates = get_site_transient("update_plugins"); if (is_object($updates)) { $updates->last_checked = 0; set_site_transient("update_plugins", $updates); } wp_update_plugins(); $updates = get_site_transient("update_plugins"); $plugin = "<slug>/<slug>.php"; $offer = is_object($updates) ? ($updates->response[$plugin] ?? null) : null; echo $offer ? $offer->new_version . PHP_EOL : "No update offered; inspect updater diagnostics." . PHP_EOL;'
```

HTTP Requests Manager's smart mode can block outbound requests once PHP has run
for 3 seconds or made 3 requests, while exempting cron and `update-core.php`.
A heavy site's WP-CLI bootstrap can exhaust that budget before the updater runs.
Similar request limiters/firewalls may have different exemptions; inspect the
installed version and configuration. The cron constant here affects only this
CLI process, not the site's persistent firewall settings.

"Plugin already updated" is not proof the release is unavailable. Read the error
recorded in the updater's release cache/log before blaming a missing token or
private repository. A recorded `User has blocked requests through HTTP` or
`total_time_limit` error points to request blocking. Inspect only the relevant
error, not a full cache/config dump that might expose credentials. If credentials
need checking, compare SHA-256 fingerprints of the securely stored expected token
and the site's configured constant in a trusted process, reporting only
match/mismatch. Never print either token or put it in CLI arguments or logs.

If the updater remains blocked, use the checksum-verified release zip fallback:

1. Confirm a current backup and the intended version; verify the built release
   asset against its trusted `SHA256SUMS`. Copy it once per host, outside the web
   root, then verify the remote checksum before installing it on any site:

   ```bash
   scp "dist/<slug>-X.Y.Z.zip" "<ssh-host>:<private-release-directory>/"
   ssh "<ssh-host>" 'shasum -a 256 "<private-release-directory>/<slug>-X.Y.Z.zip"'
   ```

2. On the host, run the following for each site from its WordPress root (or use
   `--path`); `--force` replaces the installed plugin files. Preserve the existing
   activation state rather than adding `--activate`:

   ```bash
   wp plugin install "<private-release-directory>/<slug>-X.Y.Z.zip" --force
   wp plugin get "<slug>" --field=version
   curl --silent --show-error --output /dev/null --write-out '%{http_code}\n' "<home-url>"
   ```

3. Require the expected version and front-end status for each site; stop on an
   unexpected result and inspect site logs before continuing. Remove the exact
   copied zip after verification of all sites on that host.

Expected non-200 front ends (admin-only redirects, password-protected staging)
belong in the local site inventory, not shared docs. Compare each response with
that inventory; do not globally treat redirects or authentication errors as
successful health checks.

## WordPress Core

```bash
wp core version
wp core check-update
wp core update && wp core update-db
wp option get siteurl
wp option update blogname "My Site"
```

### Core minor releases across SSH installs

**False "latest" warning:** WP-CLI 2.12.0 can report success from both
`wp core update --minor` and `wp core check-update --force-check` while the
installed version is unchanged when WordPress HTTP is filtered (`pre_http_request`,
isolation mu-plugins, `WP_HTTP_BLOCK_EXTERNAL`). Mu-plugins still load with
`--skip-plugins`. Verify the actual version, not the success message.

Fallback: query `https://api.wordpress.org/core/version-check/1.7/?version=<cur>&locale=<loc>`
outside WordPress (shell HTTP), choose the newest offer on the **same X.Y branch**,
and only report newer branches. Download
`https://downloads.wordpress.org/release/[<locale>/]wordpress-<v>.zip`
(omit the locale directory for en_US), compare its SHA1 with `<url>.sha1`, then
run `wp core update <zip> --version=<v> --force`. First back up the database
outside every web root. Finish with `wp core update-db` (`--network` for
multisite), `wp core verify-checksums --version=<v> --locale=<loc>`, and home/login
HTTP probes. SHA1 here validates the official HTTPS package, not a separate
publisher signature. Do not automatically roll back to vulnerable core.

`wp-fleet-helper.sh core-minor` provides this fallback without changing plugin
fleet operations. It needs local Python 3.9+, SSH key/config authentication, and
remote `python3` 3.6+ on the non-interactive SSH `PATH`, WP-CLI and `mysqldump`.
An older remote interpreter holds the site at stage `python-version`. Use a
private JSON inventory (0600):

```json
[{"ssh_host":"hosting-alias","wp_path":"/srv/www/example","backup_dir":"/srv/private/core"}]
```

The SSH alias must already be configured; paths are absolute. The operator must
ensure `backup_dir` is outside **all** web roots, not merely this site's root.
Use a fresh run directory (0700); inventory, reports and journals are private:

```bash
wp-fleet-helper.sh core-minor plan --inventory /private/fleet.json --run-dir /private/core-run
wp-fleet-helper.sh core-minor report --run-dir /private/core-run
# Review each target, major offer and hold before approving the saved plan.
wp-fleet-helper.sh core-minor deploy --run-dir /private/core-run --approve
wp-fleet-helper.sh core-minor report --run-dir /private/core-run
```

`plan` is read-only on sites and prints a single `core-minor plan: sites=…
updates=… major-offers=… holds=… rollback=never` summary suitable for a routine
`run:` command. Deploy checks version/locale/config drift, locks each canonical
root, validates the locale ZIP, backs up with a temporary 0600 MySQL defaults
file, then updates and verifies. Dumps use `--single-transaction`, which needs
only per-database privileges (shared hosting lacks global `RELOAD`, so table-lock
dumps fail there); non-InnoDB plugin tables are not snapshot-consistent.
Credentials and raw subprocess stderr are never printed. A backup journal is
written before core mutation and retained for recovery; no restore is automatic.
Home/login HTTP 401/403 count as alive for Basic-Auth staging, not proof of a
working authenticated application. Multisite uses network DB migration; probes
cover the primary site's home/login, not every subsite. Held sites are skipped
on resume; investigate the recorded stage and journal, then explicitly add
`--retry-held` to `deploy --approve` to retry sites with saved plans. Plan failures
need a fresh run directory. Already-target resumes re-run DB migration only with
a matching saved backup and passing pre-migration core checksums.

## User Management

```bash
wp user list [--role=administrator]
wp user create john john@example.com --role=editor --user_pass=password
wp user update john --display_name="John Doe"
wp user delete john --reassign=1
wp user reset-password john
wp role list
wp cap add custom_role edit_posts
wp user list-caps john
```

## Backup & Restore

```bash
# Backup
wp db export backup-$(date +%Y%m%d).sql
tar -czf ~/backups/$(date +%Y%m%d)/wp-content.tar.gz wp-content/

# Restore
wp db import backup.sql
wp search-replace 'https://old.com' 'https://new.com' [--dry-run]
wp cache flush && wp rewrite flush
```

Multisite host changes need per-host dry runs, a folder-path repair and a plugins-loaded second pass: see `wp-multisite-domain-move.md`.

For reviewed field-level changes to posts and terms on live sites (titles, slugs, meta, ACF/SCF fields, terms, term deletions), use `wp-helper.sh --change-plan`. It does a dry run, a JSON backup, read-back and conditional restore: see `wp-change-plan.md`.

For Fluent Boards cards (list, show, add, move, comment, tick checklist items, assign/unassign members) over SSH or LocalWP, use `wp-helper.sh --fluent-boards`: see `fluent-mcp.md` "Work a setup board".

For FluentSMTP Amazon SES connections (list, move to a new sending domain or region with keys in `wp-config.php`, proof send, checksummed undo), use `wp-helper.sh --fluentsmtp`: see `services/email/ses.md` "FluentSMTP".

To write any other stored secret into a `wp-config.php` constant (value on stdin, backup, fresh-process check, undo), use `wp-helper.sh --config-secret`, not `wp config set`: see `wp-dev.md` "Secrets in wp-config.php".

## Security

```bash
# Checks
wp core verify-checksums
wp plugin verify-checksums --all
wp user list --role=administrator
find . -type f -perm 777

# Hardening
wp config set DISALLOW_FILE_EDIT true --raw
wp config set WP_DEBUG false --raw
# Keys/salts: never a routine step; see "Rotating keys and salts" below

# Spam
wp comment delete $(wp comment list --status=spam --format=ids) --force
wp comment list --status=hold
```

### Rotating keys and salts

`wp config shuffle-salts` signs everyone out, and it can also destroy plugin data. Some plugins encrypt stored connections with the `*_KEY`/`*_SALT` constants. After a key change they can't read those values, and some delete them on the next full WordPress load. That includes any WP-CLI command that loads plugins.

| Plugin | Stored value | After a key change |
|--------|--------------|--------------------|
| Rank Math | option `rank_math_connect_data` | Deleted on the next load ("Unable to validate Rank Math SEO registration data"); reconnect the account |
| Google Site Kit | option `googlesitekit_credentials`, per-user token meta (`LOGGED_IN_KEY`/`LOGGED_IN_SALT`) | Unreadable; reconnect, and its email-report cron events are dropped |
| MainWP Child | option `mainwp_child_server` | Unreadable; reconnect the child to the dashboard |
| Fluent Forms Pro | `_fluentform_auth_identity` (Google Sheets/Notion), stored Stripe keys | Unreadable; reconnect and re-enter the keys |

Before rotating:

1. Take a backup: `wp db export`.
2. Find other plugins that use the keys: `rg -l -e 'AUTH_KEY|SECURE_AUTH_KEY|LOGGED_IN_KEY|NONCE_KEY|_SALT\b|wp_salt\(|wp_hash\(' wp-content/plugins wp-content/mu-plugins`. Then check which of their options and user meta exist on this site. Add `--skip-plugins --skip-themes` to these checks.
3. For each store that exists, choose one approach. Either re-encrypt the value, or plan to reconnect that plugin and re-enter its keys afterwards. To re-encrypt: read the value with the old keys, then encrypt it with the new keys while plugins are skipped. Swap `wp-config.php` and write the new values in a short maintenance window. Hold the cron lock during the window, and roll back if any step fails.
4. Never test new keys with a scratch `wp-config.php` that points at the live database. One plugin-loading command such as `wp --path=<scratch> option get home` is enough to delete live data. Test against a separate copy of the database.
5. Tell users that everyone must sign in again.

## Site Health & Performance

```bash
# Diagnostics
wp site health status
wp cron event list
wp cron event run --due-now
wp transient delete --expired

# Performance
wp db optimize
wp db repair
wp post delete $(wp post list --post_type=revision --format=ids) --force
wp post delete $(wp post list --post_type=post --post_status=auto-draft --format=ids) --force

# Cache
wp cache flush
wp rewrite flush

# LiteSpeed page cache: prefer the narrowest purge
wp litespeed-purge url https://example.com/page/
wp litespeed-purge blog 3          # one multisite subsite
wp litespeed-purge all             # single site: that site; MULTISITE: Empty Entire Cache (*)
```

On a multisite, `wp litespeed-purge all` empties the whole LiteSpeed cache. On shared hosting that includes every other site on the account. Use `blog <id>` per changed subsite in deploy and development loops. Scope table: `services/hosting/hostinger.md` → "LiteSpeed page cache: purge scope on a shared account".

## Multisite

```bash
# Sites
wp site list
wp site create --slug=newsite --title="New Site"
wp site activate 2

# Network plugins
wp plugin list --network
wp plugin activate plugin-name --network

# Always use --url for per-site commands
wp post list --url=https://subsite.example.com
wp option get blogname --url=https://subsite.example.com
```

## SEO

```bash
wp plugin list | grep -E "seo|rank-math"
wp option get blogname
wp option update blogname "New Site Title"
wp rewrite structure && wp rewrite flush
wp option update rank_math_sitemap_last_modified $(date +%s)
```

## Disposable Docker-free fixture

Runtime-verify `wp-helper.sh` WP-CLI payloads (`wp-fluentsmtp.php`, `wp-config-secret.php`, `wp-fluent-boards*.php`, `wp-change-plan*.php`) without Docker or MySQL. The Docker + MariaDB stack in `wp-plugin-release.md` (`plugin-check`) does not exercise `wp-helper.sh` transports. Keep every file under one fixture directory and delete it afterwards.

```bash
T="${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}"
mkdir -p "$T"
FX="$(mktemp -d "$T/wp-fixture.XXXXXX")" || { echo "fixture creation failed" >&2; exit 1; }   # unique per run; stop on failure
export FX
ORIG_DIR="$PWD"
mkdir -p "$FX/site" "$FX/home" "$FX/bin" "$FX/tmp" "$FX/wpcache" "$FX/export"
export WP_CLI_CONFIG_PATH="$FX/wp-cli.yml"   # ignore ~/.wp-cli/config.yml (it could point at a real site)
: > "$WP_CLI_CONFIG_PATH"
export WP_CLI_CACHE_DIR="$FX/wpcache"   # keep the core download cache inside the fixture
export TMPDIR="$FX/tmp"                 # simulated remote temp dirs stay inside the fixture
```

### 1. WP-CLI with enough memory

Homebrew wp-cli on PHP 8.5 dies in `wp core download` at the 128 MB default `memory_limit`, and the Homebrew launcher ignores `WP_CLI_PHP_ARGS`. Put a `wp` shim first on `PATH`. Find the real script with `wp --info` (WP-CLI binary / PHP binary lines):

```bash
printf '#!/bin/sh\nexec php -d memory_limit=1G "%s" "$@"\n' "<real wp script or phar>" > "$FX/bin/wp"
chmod +x "$FX/bin/wp"
export PATH="$FX/bin:$PATH"
```

### 2. SQLite instead of MySQL

`wp plugin install` cannot fetch the SQLite plugin before a database exists, and the default branch of `WordPress/sqlite-database-integration` no longer carries the plugin tree, so build the `db.php` drop-in from the latest release asset (the release zip already contains the driver files under `wp-includes/database`):

```bash
cd "$FX/site" && wp core download
gh release download --repo WordPress/sqlite-database-integration \
  --pattern plugin-sqlite-database-integration.zip --dir "$FX"
mkdir "$FX/sqlite" && unzip -q "$FX/plugin-sqlite-database-integration.zip" -d "$FX/sqlite"
P=wp-content/mu-plugins/sqlite-database-integration
mkdir -p "$P" wp-content/database
cp -R "$FX/sqlite/plugin-sqlite-database-integration/." "$P/"
sed -e "s#{SQLITE_IMPLEMENTATION_FOLDER_PATH}#$PWD/$P#g" \
    -e 's#{SQLITE_PLUGIN}#sqlite-database-integration/load.php#g' \
    "$P/db.copy" > wp-content/db.php
wp config create --skip-check --dbname=wp --dbuser=x --dbpass=x
wp core install --url=http://localhost --title=Fixture --admin_user=admin \
  --admin_email=a@example.com --skip-email
wp plugin install fluent-smtp --activate   # any wordpress.org plugin
```

If the asset layout has moved, `ls "$FX/sqlite"` and locate `db.copy` and the driver directory (`database/version.php` must exist under `$P/wp-includes/`).

SQLite-only plugin bug (Fluent Boards 2.3.0): on SQLite, WPFluent's `addUpdatedAtColumn` in `vendor/wpfluent/framework/src/WPFluent/Database/Orm/Builder.php` drops `updated_at` when it is the only dirty column. The result is `update ... set  where` (a parse error) on timestamp-only saves such as `TaskService::updateAssignee`. MySQL is not affected because there the column is table-qualified. To exercise `assign`/`unassign` on the fixture, change that method's trailing `unset($values[$column]);` so it runs only when `$qualifiedColumn !== $column`. Patch only the disposable fixture copy.

### 3. Isolate the site registry

`wp-helper.sh` derives every config and payload-backup path from `HOME`. Run it with `HOME="$FX/home"` so the real registry is untouched. Run the helper from committed content, not the authoring worktree or the installed copy: a new payload that `.gitignore` skips (GH#39937) then fails here instead of after release. Register the fixture in `$FX/home/.config/aidevops/wordpress-sites.json` (format: `configs/wordpress-sites.json.txt`; confirm the directory via `WP_CONFIG_DIR` in `scripts/wp-helper.sh`), then:

```bash
mkdir -p "$FX/export"
git -C <worktree> archive HEAD .agents/scripts | tar -x -C "$FX/export"
H="$FX/export/.agents/scripts/wp-helper.sh"   # every later step calls "$H", never bare wp-helper.sh
HOME="$FX/home" "$H" --fluentsmtp <fixture-site> list
```

### 4. SSH transport without sshd

Register a second site of an SSH type (`hetzner`, `cloudways`) with `ssh_host: localhost`, `ssh_user: fixture` and `wp_path` set to `$FX/site`. Put `ssh` and `scp` shims in `$FX/bin` (already first on `PATH`). The argv shapes come from `_wpcp_prepare_ssh`, `_wpcp_ssh` and `_wpcp_scp` in `scripts/wp-helper-change-plan.sh`:

- `ssh [-n] -p PORT [-i KEY] user@host "<command>"`: run the last argument as a local command, keeping stdin.
- `scp -q -P PORT [-i KEY] SRC DEST`: skip flags and their values, strip a `host:` prefix from `SRC` or `DEST`, then `cp`.

```bash
printf '#!/bin/sh\nfor a; do c="$a"; done\nexec sh -c "$c"\n' > "$FX/bin/ssh"
cat > "$FX/bin/scp" <<'SH'
#!/bin/sh
src=""; dest=""
while [ $# -gt 0 ]; do
  case "$1" in
    -P|-i|-o) shift 2 ;;
    -*) shift ;;
    *) [ -z "$src" ] && src="${1#*:}" || dest="${1#*:}"; shift ;;
  esac
done
exec cp -p "$src" "$dest"
SH
chmod +x "$FX/bin/ssh" "$FX/bin/scp"
```

The `scp` shim strips `host:` from every path, so keep the fixture path free of `:`. Keep `AIDEVOPS_TEMP_DIR` free of spaces too: `_wpcp_remote_mktemp` rejects remote paths containing them. Re-run the same `wp-helper.sh` command through the SSH site and check upload, quoting and that the remote temp directory (`mktemp -d`, under `$TMPDIR`) is removed. `list` sends no keys on stdin; to check stdin key delivery, run a key-bearing operation of the payload under test with dummy keys only (never real credentials) and confirm the fixture site receives them.

### 5. Destroy

```bash
cd "$ORIG_DIR" && rm -rf "$FX" && unset FX TMPDIR WP_CLI_CACHE_DIR WP_CLI_CONFIG_PATH
```

Restore `PATH` (or close the shell) to drop the shims.

Confirm nothing remains outside `${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}`.
