---
description: Preferred conventional WordPress hosting and management via REST API and SSH
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: true
  grep: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Hostinger Provider Guide

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Recommendation**: Preferred starting point for conventional WordPress when managed convenience and value lead; verify current plan limits, regions, backups, and support against user priorities
- **Alternatives**: Prefer Hetzner for self-managed control/price-performance; prefer Cloudflare for edge/static/headless workloads or global delivery/security
- **Type**: Shared/VPS/Cloud hosting, budget-friendly
- **API**: REST at `https://developers.hostinger.com`
- **Auth**: Bearer token stored as `HOSTINGER_<ACCOUNT>_API_TOKEN --provider hostinger --account REF`, then `aidevops secret default hostinger HOSTINGER_<ACCOUNT>_API_TOKEN` so `HOSTINGER_API_TOKEN` resolves to it; `HOSTINGER_SECRET_NAME=HOSTINGER_<OTHER>_API_TOKEN` selects a second login per call
- **SSH**: Port 65002, key auth (recommended) or password auth; framework prefers key when `ssh_identity_file` is configured
- **Credential scope**: Hostinger SSH access is hosting-account scoped, not domain scoped; inventory and group sites before requesting credentials
- **Client accounts**: hPanel Account sharing (hPanel only, no API; the agency token does not reach the client's plan) → `hostinger-client-access.md`
- **Email**: Hostinger Email works with the domain and DNS kept at Cloudflare or elsewhere → `services/email/email-providers.md` "Hostinger Email"
- **Panel**: Custom hPanel
- **No MCP required** — uses curl for API, ssh for key auth or sshpass for password auth

<!-- AI-CONTEXT-END -->

## Configuration

### Discover account boundaries first

Before asking for SSH credentials, use the Hostinger API token to inventory websites and group them by account `username`. Domains with the same username share one SSH login and must reuse one server/account configuration. Do not request or store duplicate credentials per domain.

Connection metadata (`ssh_host`, `ssh_port`, `ssh_user`, and domain paths) belongs in configuration and is not a password. Store only the shared password or private key securely. For WordPress fleets, prefer `wordpress-sites.json` `servers` plus per-site `server_ref`; `wp-helper.sh` supports an account-level `ssh_password_env` reference.

Name secrets by account alias rather than site, for example `HOSTINGER_SSH_PASSWORD_ACCOUNT_1`. Run commands with the referenced secret injected:

```bash
aidevops secret set HOSTINGER_SSH_PASSWORD_ACCOUNT_1
aidevops secret HOSTINGER_SSH_PASSWORD_ACCOUNT_1 -- \
  wp-helper.sh example-site plugin list
```

Only request another SSH credential when API inventory, the hosting panel, or a failed authenticated probe shows a genuinely different account/server.

**Does the API have an endpoint for it?** Search the machine-readable spec rather than fetching the docs site's HTML or guessing routes. Match operation summaries and descriptions as well as paths, because a path need not name its capability (DNS records live under `/api/dns/v1/zones/{domain}`): `curl -sS https://developers.hostinger.com/openapi/openapi.json | jq -r '.paths | to_entries[] | .key as $p | .value | to_entries[] | "\(.key|ascii_upcase) \($p)  \(.value.summary // "") \(.value.description // "")" | gsub("\\s+"; " ")' | rg -i '<topic>'`. No match is not proof of absence; check the spec's tags and related sections before concluding.

**Sites answer `403` (or `408`) from this machine?** Run `hostinger-helper.sh origin-block <host> --ssh <account-alias>` once before reporting an outage or retrying. Usually LiteSpeed is refusing only this machine's address on every site on the server; see "One client address refused at the origin" under LiteSpeed cache.

### hPanel cron jobs

SSH on shared hosting has no `crontab`; that is expected, not a blocker. Use the API-backed helper:

```bash
hostinger-helper.sh cron list   --ssh <account-alias> [--json]
hostinger-helper.sh cron create --ssh <account-alias> --time '<cron>' --command '<cmd>' [--apply]
hostinger-helper.sh cron delete --ssh <account-alias> --uid <uid> [--apply]
hostinger-helper.sh cron output --ssh <account-alias> --uid <uid>
```

The account name comes from `ssh <alias> whoami` and the token is injected from the secret store. `create` and `delete` preview unless `--apply` is given. Each change first writes a 0600 snapshot of the job list to `~/.aidevops/.agent-workspace/work/hostinger-cron/` and then prints the list again. `delete` removes only the given UID. After a failed or partial response the live list is printed; inspect it before any retry. Home paths are masked in output. hPanel wraps each job in `flock` plus `timeout -s 9 1800`, so each job's process group is killed after 30 minutes (a child in its own process group can survive as an orphan); keep runs well under that. See `hostinger-wordpress-cron.md`.

### Chapters

Detailed procedures live in chapter files (progressive disclosure; read when the task matches):

- **DNS cutover and SSL** (`hostinger-ssl-cutover.md`): "New plan: get the server IP before DNS cutover", "Origin TLS before cutover", "Lifetime SSL behind Cloudflare", "Subdomain multisite behind Cloudflare without a wildcard" (`hostinger-helper.sh subdomain-ssl`).
- **Fleet and WordPress detection** (`hostinger-fleet.md`): "Detect copied or restored WordPress sites" (`wordpress-detect`), "Re-validate a WordPress installation" (`wordpress-validate`), "Fleet inventory and drift" (`hostinger-helper.sh fleet`).
- **PHP runtime and audit** (`hostinger-php-audit.md`): "PHP runtime" (CA trust stores, security releases, per-site PHP version, `ssl-status`), "Read-only audit notes" (image libraries, disabled functions, linked libraries).

### WordPress multisite cron and update readiness

During a WordPress multisite migration, setup, or health check, audit cron coverage
and automatic-update readiness before relying on traffic-triggered cron. Shared
plugin files and network-wide updates do not make child-site queues shared; confirm
each active child has scheduler coverage and preserve the existing update policy.
For the audit, safe rollout, verification, and targeted recovery procedure, read
[WordPress multisite cron and automatic-update readiness](hostinger-wordpress-cron.md).

### LiteSpeed page cache: purge scope on a shared account

Every WordPress site on one account can share a single LiteSpeed cache. Purges reach different amounts of it. The scope below comes from LiteSpeed Cache 7.9.3's `Purge::_append_prefix()`:

| Purge | Tags sent | Empties |
|-------|-----------|---------|
| Purge All on a single site (admin bar, `wp litespeed-purge all`) | the site's prefix | that site |
| Network Admin Purge All on a multisite | each blog's prefix | that network |
| **Empty Entire Cache**, and `wp litespeed-purge all` **on a multisite** (it sends `LSWCP_EMPTYCACHE`) | `*` | the whole cache, other sites on the account included |
| `wp litespeed-purge blog <id>`, `url <url>`, `post_id <id>` | those tags | that subsite, page or post |

- **During multisite development or deploys**, purge with `wp litespeed-purge blog <id>` for each changed subsite, or `url` for single pages. Do not use `all` or Empty Entire Cache unless every site on the account should go cold.
- **Observed 2026-11-04/05**: home pages of separate single sites and of another network's main site were all uncached at the same moment. None of those sites had run a purge in its own WordPress, and their last cache fills were hours old. Repeated cold caches on one site can come from purges on another site on the account. Check other sites' build or deploy activity before blaming that site's cache warming.
- **Diagnose** with response headers. `x-litespeed-cache: hit|miss` shows whether a page was served from the cache. On a cached page, `expires` minus the TTL gives when the copy was built. Sample several sites at once to separate an account-wide purge from a single site's TTL.
- **Timing dynamic requests:** The first uncached WordPress request after a quiet period took roughly 2–3 seconds longer on one Hostinger Cloud account (LSAPI, PHP 8.3, loopback first byte: static 0.017 s, minimal PHP 0.021 s, uncached WordPress home 3.2–4.2 s cold versus 0.64–0.76 s warm). Process start is negligible; the cost is recompiling code. Each site has its own LSAPI process group and OPcache, the group exits after `LSAPI_PGRP_MAX_IDLE` (300 s observed) without web PHP requests, and `opcache.file_cache` was empty, so the next uncached request recompiles core and plugins. Affected: `admin-ajax.php` form sends, wp-admin, pages not in the page cache. Not affected: page-cache hits; WP-CLI cron (CLI SAPI) does not keep the group alive. This is not a plan-wide baseline. Before comparing timings, send one read-only warm-up request to the same site and verify it reached PHP; a unique query string alone may not bypass the edge and page caches. Compare several warm samples, or measure PHP time separately from `$_SERVER['REQUEST_TIME_FLOAT']` to shutdown. One cold reading is not evidence of a plugin regression.
- **Refilling**: a purge from outside a site runs none of its code, so `litespeed_purged_all` hooks and LiteSpeed Cache's crawler do not refill it. The crawler waits for its next interval. SEO Pro Stack 1.3.151+ **Keep pages cached** checks the home page every five minutes and refills after an outside purge.
- **Server's own requests behind Cloudflare**: the origin can refuse requests from the hosting server that come back through Cloudflare (`403`, `x-turbo-charged-by: LiteSpeed`, "Access to this resource on the server is denied!"), for minutes at a time and for any user agent. Cache warmers, LiteSpeed Cache's crawler, WP-CLI purge delivery, loopback checks and WP-Cron self-requests then fail, and purged pages stay cold. Compare from the server: `curl -s -o /dev/null -w '%{http_code}' -A lscache_runner https://<host>/` against the same with `-k --resolve <host>:443:<own public IPv4>`. Fix: set LiteSpeed Cache → General → **Server IP** to the origin's IPv4, after a direct request reaches LiteSpeed. Saving it through `update_confs()` (admin screen, `wp litespeed-option set`) starts a QUIC.cloud REST echo; `\LiteSpeed\Conf::cls()->update('server_ip', '<ip>')` saves it alone. Keep the IP private.
- **One client address refused at the origin (LiteSpeed bot protection)**: the server's reCAPTCHA bot protection refuses **one client address at a time**, on every site on the server. LiteSpeed reads the visitor address from Cloudflare, so the block follows the real client address, not Cloudflare. From the blocked address every site on the account looks down, while other visitors get `200`. Seen 2026-11-05/06/09 on one shared account (about 40 WordPress installs behind Cloudflare). The 2026-11-06 entry formerly here ("refused every outside visitor") was measured from the operator workstation and was this per-address block.
  - **Stages**: (1) **challenge**: uncached dynamic requests (pages, `wp-login.php`, `admin-ajax.php`, `/wp-json/`) get `403` "Bot Verification" (`<form action="/.lsrecap/recaptcha">`, invisible reCAPTCHA, `cache-control: no-cache,no-store,private`); static files and Cloudflare edge hits (`cf-cache-status: HIT`) still load. (2) **deny**: every uncached request, static files included, gets the 787-byte `403` "Access to this resource on the server is denied!" (`x-turbo-charged-by: LiteSpeed`). (3) back to challenge, then clear. On 2026-11-09 the deny stage lasted about 22 minutes and the challenge stage continued for more than 20 minutes after that.
  - **It feeds itself**: clients without JavaScript (curl, WP-CLI HTTP, crawlers, PageSpeed/Lighthouse, cache warmers, many headless checks) never pass the challenge, and each failed request extends the block. A curl status loop used for diagnosis keeps the block in place.
  - **Who gets blocked**: the operator workstation is shared by the browser and every parallel AI session, and bursts of scripted HTTP from it (2026-11-09: up to about 1,000 requests in 5 minutes across sites on one server, much of it headless Chrome and curl verification) block the operator's own browser. The hosting server's address is also a client when its requests return through Cloudflare (cache warmers, purge delivery, loopbacks, plugin `admin-ajax.php` retries). On 2026-11-09, 80 stale LiteSpeed purge queues on sites with LiteSpeed Cache inactive made a plugin retry `admin-ajax.php` through Cloudflare after every cron run; see **Server's own requests behind Cloudflare** above. Account load matters: every observation came with heavy load (bulk WP-CLI imports, multisite cron runners, fleet deploys; load average 14–22 on 64 cores). The exact threshold is unknown.
  - **Quick human browsing re-trips it**: once an address has been flagged, a short burst is enough to block it again. On 2026-11-09 nine paced read-only checks did it (05:00 UTC), and so did one person clicking through about five fast, well-cached pages in a minute (14:03 UTC). The limit counts **origin requests per address**, not pages. Cloudflare showed 32 origin requests from those five page views: 15 `POST` analytics beacons to a PHP collector (three per page: the leaving click, the leaving page's engagement and the next pageview, nearly at once), 6 fetches of a PHP-served service worker (Tutor Pro Notifications' `/tutor-push-notification.js`, `no-store`, a full WordPress run of about 0.5 s, re-fetched on every navigation once registered), and the HTML. Fast pages make quick clicking easy and so raise the per-second rate. Being logged in adds more: those pages skip the page cache and add admin-bar and heartbeat requests.
  - **Audit the per-page origin cost**: query Cloudflare GraphQL `httpRequestsAdaptiveGroups` for the zone with `clientIP` set to the tester's address, ordered by `datetimeMinute_ASC`, with dimensions `clientRequestPath`, `clientRequestHTTPMethodName`, `cacheStatus` and `originResponseStatus`, after a few page views. Read nothing from the site itself while the address is blocked. Anything other than a Cloudflare `hit` is an origin request. Look for PHP-served files that do not exist on disk (`ls` in the web root: a service worker or `favicon.ico` handled by WordPress), several beacons per page, and `no-store` assets. Remove unused add-ons that register service workers. When removing one, leave a static script at the same path that calls `self.registration.unregister()` on `activate`, so browsers that registered it stop fetching it. Batch analytics hits into one request per page left.
  - **Diagnose**: run `hostinger-helper.sh origin-block <host> --ssh <alias>` once. It makes at most two public and two host-side direct requests, prints no addresses, and exits `0` ok, `10` refused-client (the site is up; only this address is refused), `11` refused-origin (the host is refused too; see the `408` entry below), `12` site-error or `13` inconclusive. To wait for recovery, use `--wait 900`, which checks at most once every 60 seconds; do not loop curl. To see who is refused, query Cloudflare GraphQL `httpRequestsAdaptiveGroups` for the zone, filtered to non-hit `cacheStatus` and grouped by `clientIP` and `originResponseStatus`. A blocked address shows many `403`s while other addresses get `200`. Keep addresses out of public notes.
  - **Prevent**: pace scripted HTTP per server, not per site: one checker at a time per account, with pauses between requests. Stop at the first block-page or `/.lsrecap/` response; scripts can match the strings "Access to this resource on the server is denied" and `/.lsrecap/`. Prefer WP-CLI (`wp eval`, `wp option get`) or `origin-block --ssh` for checks over public HTTP. Keep bulk WP-CLI jobs (imports, migrations, regenerations) to one or two workers per account. Clear stale purge or retry queues that call the site through Cloudflare. Cache HTML at Cloudflare's edge where safe so visitors keep pages during a challenge. For click-through testing of fast sites, pause between pages, test logged out where possible, and stop at the first `403`; an allowlist for the tester's address is the only way to test at full speed.
  - **Escalate** (owner decisions): ask Hostinger whether bot protection can be relaxed or an address allowlisted for the account; move heavy workloads to a separate account or server. If the block persists with no scripted traffic and no bulk jobs, ask Hostinger support whether reCAPTCHA protection is triggered for the account or the server.
  - **Cloudflare cache rules that skip every visitor with a cookie**: a rule that caches anonymous pages only when `http.cookie eq ""` sends every later click of a cookie visitor to the origin, where the per-address count above applies. Observed 2026-11-09 on one fleet site (LiteSpeed origin, Cloudflare Free): cookie consent and analytics set first-party cookies on the first page view, so every later click was `cf-cache-status: DYNAMIC`, and a few quick clicks got the address blocked. After the rule was narrowed to the cookies below, a cookie visitor's second fetch was a `HIT`.
    - **Check**: fetch one page twice with no cookie, then twice with a made-up cookie, reading headers only: `curl -s -o /dev/null -D - -H 'Cookie: probe=1' 'https://<host>/' | grep -iE '^HTTP/|^cf-cache-status:'`. Omit the `-H` option for the no-cookie runs. `HIT` without the cookie and `DYNAMIC` with it means the rule skips every visitor who has a cookie. The first fetch of a page can be a `MISS`; judge by the second. Pause between requests and stop at the first `403`, as above. The output has no addresses.
    - **Narrow cookie list**: bypass requests carrying `wordpress_logged_in_`, `wp-postpass_`, `comment_author_` and `_lscache_vary`; `woocommerce_items_in_cart`, `woocommerce_cart_hash` and `wp_woocommerce_session_`; and plugin bypass cookies such as `seoprostack_maintenance_bypass` and `seoprostack_view_as`. Before narrowing the rule, identify each site's other session and personalization cookies (for example, `PHPSESSID`) and bypass requests carrying those too. Match each by name (`http.cookie contains`), not by "any cookie".
    - **Keep dynamic routes excluded**: preserve or add cache bypasses for login (`/wp-login.php`), admin (`/wp-admin/`), cart, checkout, account and relevant API routes (including `/wp-json/` and `?wc-ajax=`), using each site's actual paths, including translated or customized slugs. These exclusions must apply independently of cookies, including requests with no cookies or only analytics/consent cookies. Ensure the final effective cache rules still bypass these routes after narrowing the cookie list; an Edge TTL override must not make login or personalized responses cacheable.
    - **Keep in the rule**: `bypass_by_default` for Browser TTL, so browsers do not keep HTML for the zone's Browser Cache TTL. Cloudflare's default status-code caching does not store `403` responses; explicit cache settings can override that default. Audit applicable status-code TTL overrides and configure `403` as `no-store`, so a wider rule cannot cache LiteSpeed's per-address challenge or deny pages for other visitors.
    - **Plugin side**: SEO Pro Stack work adds the same check to its Hosting needs (wpallstars/seoprostack#1461).
    - **Cloudflare Free Edge TTL during development**: Cache Rules cannot set an Edge TTL below two hours on Free. Set the rule's Edge TTL to `respect_origin`, then have a site mu-plugin send `Cloudflare-CDN-Cache-Control: max-age=300, stale-if-error=86400` only for anonymous front-end HTML. Exclude logged-in users, admin, previews, search, feeds and 404s; preserve the route and cookie bypasses above. Browsers and LiteSpeed ignore this Cloudflare-specific header. At launch, raise `max-age` to `7200` or more, or stop sending the header to use the rule's default. While the rule respects origin, changes can reach the edge within five minutes without a purge; `stale-if-error` lets Cloudflare serve the last good copy when the origin returns 5xx. See [Cloudflare token permissions and cache notes](cloudflare.md#cache-rules-and-purge-permissions).
    - **LiteSpeed Cache Cloudflare purge is zone-wide**: LiteSpeed Cache 7.9.3's “Clear Cloudflare cache” uses Purge All (`_purge_all()` → `CDN\Cloudflare::purge_all()`, sending `{"purge_everything":true}`). On a zone shared by several sites, including subdomain multisite networks, that makes every site's edge cache cold together. The shared origin then refills for all of them, potentially tripping hosting CPU or bot limits; keep this option off on shared zones. Purge only the intended host (`{"hosts":["<host>"]}`) or URL prefix (`{"prefixes":["<host>/<folder>/"]}`) instead; both were verified on Free on 2026-11-10. Free allows five purge requests per minute per zone. SEO Pro Stack 1.3.195's “Clear Cloudflare's copies of pages” purges per site.
    - **Smart Tiered Cache**: It is available on Free. Enable Smart Tiered Cache for WordPress zones that cache HTML to reduce origin refills after a purge (`argo/tiered_caching` and `cache/tiered_cache_smart_topology_enable`).
- **LiteSpeed `408 Request Time-out` variant**: observed **2026-11-06**, about 22:30–22:55 UTC, on the same shared account: for at least about 15 minutes, every checked uncached page, `wp-login.php` and upload (`cf-cache-status: DYNAMIC` / `BYPASS`) returned `408` in 0.15–0.4 s with `x-turbo-charged-by: LiteSpeed`. Headless Chromium also showed "408 Request Time-out"; pages cached at Cloudflare's edge (`cf-cache-status: HIT`) still returned `200`. Unlike the per-address `403` above, a direct request from the server to its own public IPv4 also returned `408`, identifying an origin refusal rather than Cloudflare or a workstation-address block. This does not establish that reCAPTCHA caused the `408`.
  - **Load correlation, not a confirmed cause**: about 30 bulk-import `wp eval-file` CLI processes across several queues and a site-by-site WP-CLI plugin deploy were running; host load average was about 15 on 64 cores. After the import owners stopped two queues, leaving about 14 import processes, uncached pages returned `200` in 2–9 s (slow, no longer refused). Bulk WP-CLI on a heavily loaded shared account is a suspected trigger, not proof of an entry-process or memory limit fault.
  - **Diagnose**: from outside, run `curl -s -o /dev/null -w '%{http_code}' 'https://<host>/?probe=<random>'`; from the server, run `curl -s -o /dev/null -w '%{http_code}' --resolve '<host>:443:<own public IPv4>' 'https://<host>/?probe=<random>'`. Replace placeholders and use a fresh probe value for each request; inspect headers separately to confirm cache status and LiteSpeed attribution. Count CLI PHP processes against `lsphp:` web workers with `ps -eo args`. CloudLinux LVE counters (`/proc/lve/*` and account cgroup files) were not readable from this account; check **hPanel → Resource usage** for limit faults rather than inferring them from load average alone. Keep the origin IP and raw diagnostics private.
  - **Prevent**: the same one-or-two bulk workers per account advice applies. Pause bulk queues with their owners when refusals appear. Cache warmers, deploy home-fetches and PageSpeed runs fail during this window; pause them rather than recording outage responses as valid results, and resume after uncached probes recover.

### New WordPress sites: Hostinger default plugins

On creation or first setup through hPanel, the Hostinger API, or an addon website, work over `ssh <alias>`, one site at a time (shared-account connection limits). Inventory installed plugins and all `hostinger*` plugin folders; report other matches without acting on them. Target only `hostinger-ai-assistant` (Hostinger AI) and `hostinger-easy-onboarding` (Hostinger Easy Onboarding); skip absent plugins on every run.

Deactivate the installed targets by default, without prompting; this is reversible and neither is needed to run the site. Leave Hostinger Tools (`hostinger`, maintenance mode/redirects) and the `hostinger-auto-updates.php` must-use plugin untouched.

Hostinger Smart Auto Updates 1.0.9's `hostinger-auto-updates.php` disables WordPress's
own background core updater and plugin/theme automatic updates. Hostinger applies
updates according to the individual site's hPanel auto-update setting instead. The
WP-CLI `auto_update=on` plugin column does not prove updates are being installed.
Compare `wp --path="<docroot>" plugin list --update=available` with sibling sites on
the same account, replacing `<docroot>` with each site's WordPress document root
for every check. Include the age of pending updates and check the site's setting
in hPanel. A backlog is a signal to investigate, not proof of a specific cause.

When creating WordPress sites through the hPanel API, configure and verify each
site's cron job. For auto-updates, configure and verify the setting through the
current documented API if it exposes it, and also verify it in hPanel where
available; if the API does not expose it, use hPanel. Do not infer
that updates work from WordPress's plugin column or remove the vendor safeguard.

On Agency plans, Hostinger's [Agency plugin documentation](https://docs.hostinger.com/wordpress/hostinger-plugins/must-use-plugins/agency.md)
says Hostinger manages core versions and its Agency must-use plugin runs background
updates twice daily for plugins and themes selected for auto-update in WordPress.
The plugin has no settings. Hostinger says [dashboard automatic WordPress
updates](https://www.hostinger.com/support/8409305-how-to-enable-automatic-wordpress-updates-in-hostinger/)
are unavailable on Agency Hosting plans. Check the installed must-use plugins and
configure plugin and theme auto-updates in WordPress; verify updates actually run. Smart Auto Updates can disable native
updates, so investigate conflicting controls or ask Hostinger rather than assuming
the WordPress selection alone is effective.

```bash
# Replace <domain>; pass only installed target slugs.
wp --path="$HOME/domains/<domain>/public_html" plugin deactivate hostinger-ai-assistant hostinger-easy-onboarding
```

On multisite, inspect `is_plugin_active_for_network()` and deactivate network-wide as well as on every affected child site. Re-read `active_plugins` for each site and network activation after deactivation: Freesoul Deactivate Plugins can revert WP-CLI writes. If either target remains active anywhere, stop before deletion and report it.

Ask once: “Delete these unused plugins after backing them up? Recommended: yes, unless you use Hostinger's AI writer or onboarding checklist.” No answer means no deletion; retain them if declined. On explicit yes, verify the account's `~/backups/` directory (create it if absent), then archive only installed target folders:

```bash
# Replace placeholders; omit absent folders and verify the archive before removal.
tar -czf "$HOME/backups/hostinger-plugins-<domain>-before-removal-<date>.tar.gz" -C "<plugins-dir>" hostinger-ai-assistant hostinger-easy-onboarding
```

Hostinger shared hosting can reject `wp plugin uninstall` with “Cannot do 'launch': proc_open() … disabled”. Instead, upload a small temporary PHP file with `scp` and run `wp --path="<docroot>" eval-file "<temporary-php-file>"`. Include `wp-admin/includes/plugin.php` and `wp-admin/includes/file.php`; derive installed plugin file basenames for only the two targets, call `deactivate_plugins($files, true)` (also with the network-wide argument where needed), verify inactivity again, then call `uninstall_plugin($file)` for each `is_uninstallable_plugin($file)`, followed by `delete_plugins($files)`. Check errors, verify removal, and delete the temporary PHP file afterwards; restore folders from the archive if recovery is needed.

Record discovery, deactivation, deletion consent/outcome, and backup location only in private site inventory notes (`~/.config/aidevops/site-inventory.json`), never public content. No site-plugin recommendation is required for this procedure.

### Retiring a website

`DELETE /api/hosting/v1/websites/{domain}` permanently removes a main or addon website with its files, databases and configuration; the plan stays. It rejects parked domains and subdomains, and it runs asynchronously (returns "Request accepted").

1. **Confirm the target**: `GET /api/hosting/v1/websites?domain=<domain>` must return `vhost_type` `main` or `addon`. Check that no other site's `wp-config.php` uses its database.
2. **Back up** files (`tar` of `~/domains/<domain>`) and the database (see "Database backups without WP-CLI"), then verify the archive file count and dump table count.
3. **Detach managers first**: remove the site from MainWP (`tools/wordpress/mainwp.md` "Removing a child site over SSH") while the child plugin can still respond.
4. **Delete**, wait about a minute, then verify: the website list returns no entry, `~/domains/<domain>` is gone, and `GET /api/hosting/v1/accounts/{username}/databases` no longer lists its database.
5. **Clean up leftovers the delete does not touch**: account cron jobs pointing at the old docroot (`GET`/`DELETE /api/hosting/v1/accounts/{username}/cron-jobs[/{uid}]`) and external DNS records (for example Cloudflare).

Take `{username}` from the website list response inside the same command; tool output may redact it, and a copied placeholder silently produces an empty response.

### Legacy Hostinger helper

`api`, `ssl-status`, `wordpress-detect`, `wordpress-validate`, `fleet inventory` and `cron` need no config file: they inject the token from the secret store. Store it under an account-specific name and declare it the Hostinger default (a bare `HOSTINGER_API_TOKEN` name breaks the naming rule in `tools/credentials/credential-inventory.md`):

```bash
aidevops secret set HOSTINGER_<ACCOUNT>_API_TOKEN --provider hostinger --account REF
aidevops secret default hostinger HOSTINGER_<ACCOUNT>_API_TOKEN
# Second login, one call only (the selected secret must be stored):
HOSTINGER_SECRET_NAME=HOSTINGER_<OTHER>_API_TOKEN hostinger-helper.sh api api/hosting/v1/orders
```

A `HOSTINGER_SECRET_NAME` other than the default wins over an exported `HOSTINGER_API_TOKEN`. Setting it to `HOSTINGER_API_TOKEN` (the default) behaves like leaving it unset: an exported token is used as is, and only without one does the provider default resolve. An invalid or unstored selector is refused before any request. The site commands (`list`, `connect`, `exec`) still need the legacy config, read from `configs/hostinger-config.json` beside the scripts directory or from `HOSTINGER_CONFIG_FILE`. Copy the template and edit it with server details:

```bash
cp configs/hostinger-config.json.txt configs/hostinger-config.json
```

Config structure:

```json
{
  "sites": {
    "example.com": {
      "server": "server-hostname-or-ip",
      "port": 65002,
      "username": "u123456789",
      "ssh_identity_file": "~/.ssh/hostinger_ed25519",
      "domain_path": "/domains/example.com/public_html",
      "description": "Main website"
    }
  },
  "default_settings": {
    "port": 65002,
    "username_pattern": "u[0-9]+"
  }
}
```

SSH key setup (recommended):

```bash
ssh-keygen -t ed25519 -f ~/.ssh/hostinger_ed25519
# Upload ~/.ssh/hostinger_ed25519.pub via hPanel → SSH Keys
```

Password file setup (fallback):

```bash
echo 'your-hostinger-password' > ~/.ssh/hostinger_password
chmod 600 ~/.ssh/hostinger_password
brew install sshpass   # macOS
sudo apt-get install sshpass  # Linux
```

## Commands

```bash
# Site management
./.agents/scripts/hostinger-helper.sh list
./.agents/scripts/hostinger-helper.sh connect example.com
./.agents/scripts/hostinger-helper.sh exec example.com 'ls -la'

# Read-only image-library evidence (no API token or legacy config)
./.agents/scripts/hostinger-helper.sh image-libs --ssh ALIAS --vendor

# Site 403/408 from this machine: per-address LiteSpeed refusal or real outage? (read-only)
./.agents/scripts/hostinger-helper.sh origin-block www.example.com --ssh ALIAS [--wait 900]

# Database
./.agents/scripts/hostinger-helper.sh exec example.com 'mysqldump -u username -p database_name > backup.sql'
```

## Security

- SSH key auth is recommended; set `ssh_identity_file` in site config (e.g. `~/.ssh/hostinger_ed25519`)
- Keep one credential per hosting account/server and reference it from every site on that account
- Do not put non-secret host, port, username, or domain-path metadata in the secret store
- Store passwords in files with 600 permissions; never commit them
- Port 65002 (non-standard); check both concurrent connections and new connections per second.

**Pace every database start, even read-only audits.** The shared account can refuse new
connections in a single second across unrelated domains. A serial loop is not a rate
limit. Use `wp-helper.sh` (Hostinger), `hostinger-helper.sh fleet inventory
--discover-networks`, its subdomain audit or `wp-fleet-helper.sh`. They share a
private `~/.aidevops-db-start` directory lock on the SSH account. Never remove it
between runs. The first and each subsequent admission wait 510 ms under the lock
(at most two starts per second); different accounts proceed independently.

For custom remote PHP loops copy `scripts/wp-db-pace.php` outside the document
root, `require_once` it and call `aidevops_db_start();` immediately before **each**
`mysqli`, PDO or other connect, not once before the loop. For CLI or dump loops,
run `php -r 'require getenv("HOME")."/wp-db-pace.php"; aidevops_db_start();'`
before each process and stop if it fails. Requires CLI PHP 7.3+ with POSIX and
directory flock support. Stop on a refused connection, report incomplete coverage
and check `~/.logs/mysql_connection_limit.log` before resuming. One WP-CLI
admission cannot limit multiple internal connections, unrelated shell commands,
web traffic or scheduled jobs. Do not install the gate in WordPress.

Set web file permissions:

```bash
./.agents/scripts/hostinger-helper.sh exec example.com 'chmod 644 /domains/example.com/public_html/*.html'
./.agents/scripts/hostinger-helper.sh exec example.com 'chmod 755 /domains/example.com/public_html/scripts/'
```

## Troubleshooting

### WP-CLI limits on shared hosting

Observed with WP-CLI 2.12.0 and PHP 8.x: Hostinger shared hosting can disable PHP CLI `proc_open()`/`proc_close()`, depending on the account and PHP version (see "Disabled PHP functions" above; another `/opt/alt/phpXX` build may have them). `wp plugin delete` calls `WP_CLI::launch()` to remove files through a subprocess, so it (and other commands that shell out) can fail with:

```text
Error: Cannot do 'launch': The PHP functions `proc_open()` and/or `proc_close()` are disabled. Please check your PHP ini directive `disable_functions` or suhosin settings.
```

`wp plugin deactivate` and `wp plugin install <zip> --force` can still work. For an authorized removal **keeping saved data**, back up first, verify the exact plugin folder and all plugin file basenames, and use WordPress's filesystem API without a subprocess. Replace `SLUG/SLUG.php` with the installed basename (check every plugin in the folder); never substitute an unchecked path. On multisite, verify inactivity on every child site and network-wide before deleting shared files; the guard below checks only the current site and network.

```bash
WP="$HOME/domains/<domain>/public_html"
wp --path="$WP" eval 'require_once ABSPATH . "wp-admin/includes/plugin.php";
require_once ABSPATH . "wp-admin/includes/file.php";
if (is_plugin_active("SLUG/SLUG.php") || is_plugin_active_for_network("SLUG/SLUG.php")) {
    WP_CLI::error("active, skipped");
}
if (!WP_Filesystem()) { WP_CLI::error("Filesystem initialization failed"); }
global $wp_filesystem;
if (!$wp_filesystem->delete(WP_PLUGIN_DIR . "/SLUG", true)) { WP_CLI::error("Deletion failed"); }
WP_CLI::success("Files deleted; uninstall routine not run");'
```

This bypasses uninstall hooks, preserving saved data rather than asking the plugin to erase it. When uninstall/data cleanup is explicitly wanted, use `delete_plugins(array("SLUG/SLUG.php"))` inside `wp eval` with the same includes and inactivity checks instead of `$wp_filesystem->delete(...)`. It runs registered uninstall routines, like the Plugins screen's Delete; inspect its return value with `is_wp_error()` and treat anything other than `true` as failure. Verify folder removal and site health afterwards. Plain `rm -rf` over SSH also works but bypasses WordPress and these guards; do not use it as an automatic fallback.

- **Account paths and logs**: One account SSH login covers its sites at `~/domains/<domain>/public_html`; inspect each site's `error_log` there.
- **Folder name is not the domain**: `~/domains/<preview-host>/public_html` stays when a site moves to another domain. After a host search-replace, repair stored absolute paths: `../../tools/wordpress/wp-multisite-domain-move.md`.
- **Release ZIP updates**: `scp` the ZIP once to the account, run `wp --path="$WP" plugin install ~/plugin.zip --force` per intended site, verify the update, then remove the uploaded ZIP.
- **PHAR autoloader warnings**: `include(...vendor/composer/../psr/container/...): Failed to open stream` can be WP-CLI autoloader noise with plugins shipping prefixed vendors (observed with Kadence Pro 1.2.5), not proof of a broken install. Check the plugin's `vendor/vendor-prefixed/` files and the site's `error_log`, and verify site behavior before attempting a repair.
- **SQL queries**: `wp db query` fails with `Cannot do 'Process::run'`; use `global $wpdb;` inside `wp eval` instead. `wp db size` still works.
- **Sites migrated from Cloudways flagged invalid**: Cloudways keeps the 8 salt defines in `wp-salt.php` and loads them from `wp-config.php` with a relative `require('wp-salt.php');`. WP-CLI runs `wp-config.php` through `eval` (it rewrites only `__FILE__`/`__DIR__`), so that relative `require` resolves only from the current folder. Hostinger's validator runs WP-CLI with `--path` from another folder, so the installation is recorded `is_valid: false` with `validation_error` "wp-cli plugin list: Command unexpectedly terminated without error message", and hPanel shows "critical error found on your site" with an empty WordPress → Updates screen. Visitors and tools that `cd` into the site are unaffected. Reproduce from the account home: `wp --path=domains/<domain>/public_html plugin list` exits `255` with no output, while the same command inside `public_html` exits `0`. Fix: replace the `require` line with the 8 defines, values unchanged (sessions and salt-encrypted data keep working), move `wp-salt.php` out of the web root, then run `hostinger-helper.sh wordpress-validate <domain>` (see `hostinger-fleet.md`). For Cloudways migrations, do this during the copy. `wp core verify-checksums` warns "File should not exist: wp-salt.php"; never rename or delete the file before the defines are inlined, as that takes the site down. `require __DIR__ . '/wp-salt.php';` is only a stopgap: it leaves the file and the warning in place.

### Database backups without WP-CLI

**Website backups are not in the API.** Checked against the OpenAPI spec on 2026-11-17: backup and snapshot endpoints exist only for VPS (`/api/vps/v1/virtual-machines/{id}/backups`, `.../snapshot`) and DNS (`/api/dns/v1/snapshots/{domain}`), not for shared or Cloud websites. To confirm or generate a website backup, the owner uses hPanel → the website's **Backups** page. Before a risky database change, an agent can take a database-only safety copy with the `mysqldump` procedure below into `~/backups/`. It cannot restore plugin, theme, upload or other website files; when a change touches files, also archive the affected paths (for example `tar -czf ~/backups/<slug>-$(date +%F).tar.gz -C ~/domains/<domain>/public_html/wp-content plugins/<slug>`) or have the owner confirm an hPanel backup first. Customers cannot delete hPanel automatic website backups in hPanel or over the API; they rotate out on Hostinger's schedule. When data must be purged from them (for example a removal or privacy request), the owner asks Hostinger support to delete them, after confirming a fresh own-account backup exists. Do not tell the owner to delete them in hPanel.

For fleet core minor releases, use the [core-minor workflow](../../tools/wordpress/wp-cli-reference.md#core-minor-releases-across-ssh-installs).
It calls `mysqldump` with a temporary 0600 defaults file and checks that backup
storage is separate from every same-SSH-alias inventory web root (including
resolved symlinks) before applying a SHA1-verified locale package. Inventory must
include all web roots on the account, using one SSH alias per account; unlisted
roots and different aliases for the same account cannot be inferred. Filtered WordPress
HTTP can make `wp core update --minor` falsely report "latest"; this workflow
queries the release API outside WordPress and verifies the installed version,
checksums and home/login probes. It never applies major releases or rolls back
automatically. Remote `python3` 3.6+ is required; the CloudLinux default
(3.6.8 on Hostinger web hosting) is sufficient. The dump uses `--single-transaction`
and `--no-tablespaces`, suitable for InnoDB without global table locks, but these
flags do not guarantee that per-database grants suffice. Hostinger's GTID mode
is not assumed: on MySQL 8.0.32+, `gtid_mode=ON` with the default
`--set-gtid-purged=AUTO` can require `RELOAD` or `FLUSH_TABLES`. Verify the server
and client configuration and backup privileges before deployment; a failed dump
holds the site without applying core updates. Do not disable GTID metadata merely
to bypass privileges: retain the backup/restore contract. Nontransactional tables
and concurrent DDL are not protected by the InnoDB snapshot.

`wp db export` also fails with `Cannot do 'Process::run'`. Call `mysqldump` directly with the site's own credentials, passed through the environment so the password never appears in output or the process list:

```bash
cd "$HOME/domains/<domain>/public_html"
export MYSQL_PWD="$(wp eval 'echo DB_PASSWORD;')"
mysqldump -h "$(wp eval 'echo DB_HOST;')" -u "$(wp eval 'echo DB_USER;')" \
  --single-transaction --no-tablespaces "$(wp eval 'echo DB_NAME;')" |
  gzip -c >"$HOME/backups/<domain>-db-<date>.sql.gz"
unset MYSQL_PWD
chmod 600 "$HOME/backups/<domain>-db-<date>.sql.gz"
zcat "$HOME/backups/<domain>-db-<date>.sql.gz" | grep -c 'CREATE TABLE'   # verify
```

**Connection refused**: Verify SSH is enabled on your plan, check hostname and port 65002, confirm password.

**Permission denied**: Username format is `u` followed by numbers (e.g. `u123456789`). Check password file has 600 perms and sshpass is installed.

**File upload issues**:

```bash
./.agents/scripts/hostinger-helper.sh exec example.com 'ls -la /domains/example.com/'
./.agents/scripts/hostinger-helper.sh exec example.com 'df -h'
```

## Deployment

```bash
# Build and deploy
npm run build
./.agents/scripts/hostinger-helper.sh upload example.com ./dist/ /domains/example.com/public_html/

# Verify
./.agents/scripts/hostinger-helper.sh exec example.com 'ls -la /domains/example.com/public_html/'
```

Backup before major changes:

```bash
DATE=$(date +%Y%m%d_%H%M%S)
./.agents/scripts/hostinger-helper.sh download example.com /domains/example.com/public_html/ ./backups/example.com_$DATE/
```
