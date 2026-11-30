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

### New plan: get the server IP before DNS cutover

Every cutover step needs the origin IP: the DNS-only A record for the first Lifetime SSL issue (below) and private `--resolve` tests before the switch. Operators report (2026-11-25) that hPanel shows no server IP for a new Web or Cloud plan until a website exists, and `GET /api/hosting/v1/websites` has no IP field for these plans. Create a first website on a temporary domain to get it, without touching live DNS:

1. **Buy the plan.** If hPanel's purchase flow asks for a website, choose skip or a temporary domain, never a live domain.
2. **Pick the datacenter, then start the first setup without a domain.** List the order's datacenters with `hostinger-helper.sh api GET '/api/hosting/v1/datacenters?order_id=<id>'` and confirm one with the owner. **The first setup fixes the account's datacenter:** `datacenter_code` is ignored once the order has a hosting account. Then run `hostinger-helper.sh api POST '/api/hosting/v1/orders/<id>/onboardings' '{"datacenter_code":"<code>"}'`. Omitting `domain` creates the hosting account on a generated temporary free subdomain, returned as `domain`. Poll `GET /api/hosting/v1/onboardings?domain=<temp-domain>` every 10–15 s until `status` is `completed`; while it is `running`, other website endpoints can return 404 or 409. A not-yet-launched site is a good first tenant. `POST /api/hosting/v1/websites` is deprecated in favour of onboardings.
3. **Read the server IP in hPanel** (website dashboard or plan details). Do not take it from the temporary domain's public DNS (it may point at Hostinger's CDN), from `hostname -I` (empty on the host), or from the server's outgoing address.
4. **Verify it privately over port 80.** Upload a short-lived marker file with a random name to the temporary site. Do not test over HTTPS: observed 2026-11-30, `curl -sk --resolve <temp-domain>:443:<IP> https://<temp-domain>/<marker>` failed with TLS `alert internal error` (status `000`) although `hostinger-helper.sh ssl-status <temp-domain>` read `active`, because the temporary domain's certificate is served by Hostinger's CDN, not by the origin (see "Origin TLS before cutover" below). Turn the HTTPS redirect off with `PATCH /api/hosting/v1/accounts/{username}/websites/<temp-domain>/ssl/https-redirect/toggle` and `{"is_enabled":false}`, check that `curl -s --resolve <temp-domain>:80:<IP> http://<temp-domain>/<marker>` returns the marker, then **always** turn the redirect back on (`{"is_enabled":true}`) and delete the marker, even when the check fails. Keep the IP out of notes, issues and PRs.

### Origin TLS before cutover

Observed **2026-11-30** on shared Web Hosting (LiteSpeed): the origin presents no certificate for a website with no SSL of its own (`ssl-status` reads `not_installed`, CDN disabled). HTTPS handshakes end in `alert internal error`, and `openssl s_client` shows no certificate. Consequences before DNS cutover:

- Private `curl -k --resolve <domain>:443:<IP>` checks and browser checks with a host-resolver override cannot work.
- Plain HTTP checks reach WordPress, which answers with its own `301` to `https://` (`X-Redirect-By: WordPress`, also when `X-Forwarded-Proto: https` or `CF-Visitor` is sent). Hostinger's redirect toggle does not change that.
- A Cloudflare **Full (not strict)** fallback during cutover returns `525`: Full skips certificate validation but still needs a TLS handshake with the origin.

So give the origin a certificate before cutover. The clean route is a Cloudflare Origin CA certificate imported through hPanel; the Hosting API has no custom-certificate endpoint for Web hosting (only Agency hosting has `CustomSslCert` resources):

1. Create the Origin CA certificate for the apex and `www`. The Cloudflare token needs Zone → SSL and Certificates: Edit. Without it, `GET /certificates?zone_id=<id>` returns an empty list rather than an error, and `POST /certificates` returns `1016`, so an empty list may only mean a missing permission.
2. In hPanel → Websites → the site's Dashboard → Security → SSL, **Import SSL** is shown only while no SSL install is in progress. **Install SSL** starts Hostinger's free certificate at once (`ssl-status`: `installing`, provider `hssl`), with no choice dialog, and that install cannot finish while DNS points elsewhere. **Cancel** returns it to `not_installed` and shows **Import SSL** again.
3. Paste the certificate and private key (no CA bundle). Observed result: `status: active`, `provider: custom`, and `expires_at: 2038-01-19T03:14:07Z` (an API display cap; the certificate itself runs 15 years). The origin then served it for the apex and `www`, and private `--resolve` checks and screenshots worked before any DNS change.

The alternative is an owner-approved DNS-only window for Hostinger's free certificate ("Lifetime SSL behind Cloudflare" below).

### Lifetime SSL behind Cloudflare

Observed **2026-10-25/26**: a new site behind a proxied Cloudflare wildcard stayed at `waiting_for_retry` with `last_error: "Domain challenge failed"`; Full (strict) returned 525. Even a reachable HTTP challenge token did not prove Hostinger could issue the certificate. Hostinger's challenge checks expect the hostname to resolve to the hosting origin IP, not Cloudflare's proxy IPs.

For a new multisite child site, `hostinger-helper.sh subdomain-ssl` automates this (see below). Otherwise, for an authorised manual DNS recovery:

1. Record the existing DNS state and privately verify the Hostinger origin IP (new plan with no website yet: "New plan: get the server IP before DNS cutover" above). Add temporary **DNS-only** A records for the exact site hostname (for example `site.example.com`) and its `www` name (`www.site.example.com`), pointing at that origin. Use TTL 60 where supported and a unique comment identifying this SSL recovery. Do not replace an existing explicit record without a separately reviewed restoration plan; exposing the origin bypasses Cloudflare protection during this interval.
2. Wait for DNS propagation and Hostinger's automatic retry; inspect `hostinger-helper.sh ssl-status site.example.com`. Certificates issued within 2–15 minutes in these observations, not a guaranteed retry interval. `POST .../ssl/setup` returns 422 while status is `installing` or `waiting_for_retry`: it cannot force a retry. Use the retry timer or hPanel **Cancel → Install SSL**, not DELETE or repeated setup calls.
3. Before restoring the proxy, verify the origin certificate privately with `openssl s_client -connect <origin-IP>:443 -servername site.example.com -verify_hostname site.example.com -verify_return_error </dev/null`. Check successful chain/hostname verification, issuer and expiry; do not publish the origin IP or raw output.
4. Delete **only** the temporary records identified by their saved IDs and recovery comment, restoring the original wildcard/proxy behaviour. Do not delete or change the wildcard. Verify HTTPS through Cloudflare returns the expected site under Full (strict). If issuance is still pending, keep an explicit recovery checkpoint rather than silently leaving DNS-only records behind.

### Subdomain multisite behind Cloudflare without a wildcard

Observed **2026-11-19** on a subdomain network (Ultimate Multisite, Cloudflare Free, SSL mode Full (strict)). A proxied `*.<apex>` wildcard sends every invented hostname (scanner probes such as `zabbix.<apex>`) to the shared origin, where it costs PHP workers and returns 525 or a sign-up redirect. Removing the wildcard and keeping one proxied record per site makes unknown names fail at DNS instead. Cloudflare's side (records per site, created and removed by the network) is in `../../tools/wordpress/ultimate-multisite.md` "Subdomain networks behind Cloudflare". Hostinger's side is below.

- **Hostinger serves only hostnames it knows.** Each child site must be a Hostinger *website subdomain* of the network's website, with its root at the network's `public_html`. A hostname with only a DNS record gets no origin certificate (525 through Cloudflare) and 403 on port 80. A wildcard does not change this: new sign-ups behind the wildcard returned 525 too.
- **Add it over the API.** Take `{username}` from `GET /api/hosting/v1/websites?domain=<apex>` (`.data[0].username`), then `hostinger-helper.sh api GET /api/hosting/v1/accounts/{username}/websites/<apex>/subdomains` to list and `hostinger-helper.sh api POST /api/hosting/v1/accounts/{username}/websites/<apex>/subdomains '{"subdomain":"<name>","is_using_public_directory":true}'` to add. `is_using_public_directory: true` roots it at the network's `public_html`, which is what every existing child site used; the other setting was not tested.
- **First certificate needs DNS-only.** While the record was proxied, issuance failed twice with `Domain challenge failed`, even though `/.well-known/acme-challenge/` reached the origin through Cloudflare (200). Replace the site's record with a **DNS-only** A record to the origin IP (the network's own CNAME to the apex would still resolve to Cloudflare), with a comment naming the recovery. `hostinger-helper.sh ssl-status <name>.<apex>` read `active` within about a minute. Verify the origin certificate privately as in step 3 above, then restore the proxied record in the shape the network created (Ultimate Multisite: `CNAME <name> → @`, proxied), so the network can still find and delete it. Check HTTPS through Cloudflare returns 200 in strict mode.
- **Renewals work while proxied.** All 11 origin certificates on that network renewed together on 2026-11-05 with no DNS change, so the DNS-only window is needed only for the first issue.
- **`www.<site>.<apex>` cannot work** on Universal SSL, which covers one level of subdomain. Do not create those records (Ultimate Multisite: `auto_create_www_subdomain` = `main_only`).
- **Who runs this step.** Hostinger API tokens carry the whole account's permissions; no per-domain or permission-limited tokens were found (2026-11-19). Do not give one to WordPress or a plugin to automate this. Until Hostinger offers limited tokens, the operator's aidevops session runs these steps for each new child site, with the token from the secret store. Give WordPress only the zone-limited Cloudflare token.
- **Check for new sites without an origin certificate** after sign-ups: compare `wp site list --field=domain` with the API's subdomain list, and probe each site through Cloudflare for 525.

**Command.** `hostinger-helper.sh subdomain-ssl` runs the Hostinger and Cloudflare steps above for one new child site, with both tokens kept in the secret store (the Cloudflare token is selected by secret name and never printed):

```bash
hostinger-helper.sh subdomain-ssl <name>.<apex> --zone-token-secret CLOUDFLARE_<ACCOUNT>_API_TOKEN          # preview, read-only
hostinger-helper.sh subdomain-ssl <name>.<apex> --zone-token-secret CLOUDFLARE_<ACCOUNT>_API_TOKEN --apply
hostinger-helper.sh subdomain-ssl --restore <snapshot> --zone-token-secret CLOUDFLARE_<ACCOUNT>_API_TOKEN
hostinger-helper.sh subdomain-ssl --audit <apex> --ssh <alias>
```

`--apply` runs: (1) resolve `{username}` from `GET /api/hosting/v1/websites?domain=<apex>` and add the subdomain (`{"subdomain":"<name>","is_using_public_directory":true}`) if missing; (2) save the Cloudflare record for the child host to a 0600 snapshot in `~/.aidevops/.agent-workspace/work/hostinger-subdomain-ssl/` and replace it with a DNS-only A record (TTL 60, recovery comment) to the origin; (3) poll `ssl-status` up to 15 times, 60 s apart (`HOSTINGER_SDS_POLL_ATTEMPTS`, `HOSTINGER_SDS_POLL_INTERVAL`) until `active`; (4) verify the origin certificate privately with `openssl s_client -verify_hostname`, restore the saved record (for example proxied `CNAME <name> → @`; a temporary record is deleted when none existed) and check HTTPS 200 through Cloudflare. If the SSL poll or origin verification fails, the DNS-only record stays as a checkpoint and the command prints the `--restore` command. If restoration itself fails, the snapshot is kept and the error names it. If the final HTTPS check fails, the saved record is already restored (no `--restore` is printed); investigate Cloudflare/origin. Preflight requires `timeout`/`gtimeout`, and a child with no record needs an existing wildcard (otherwise nothing is changed); an unfinished recovery record blocks a second `--apply` until restored. The origin IP is read from the Cloudflare A record of `--origin-host` (default: the apex). The IP, account username and tokens are never printed. The Cloudflare token needs Zone → DNS: Edit and Zone: Read for the zone ([token setup](cloudflare.md)).

`--audit` compares `wp site list --field=domain` (over SSH) with the Hostinger subdomain list and probes each child for 525; it exits non-zero on any finding.

### Detect copied or restored WordPress sites

hPanel can report `website_type: other` and omit WordPress tools/WP Admin until a detection scan runs. `hostinger-helper.sh wordpress-detect example.com` resolves the account from the exact website, queues the non-destructive, idempotent `POST /api/hosting/v1/accounts/{username}/wordpress/installations/detect`, then polls `GET /api/hosting/v1/wordpress/installations` filtered by account/domain. This scans the **whole account**, not only that domain; it does not install, import or overwrite WordPress. Stdout contains only matching `id`, `domain`, `is_valid` metadata (the API's `valid` field is normalised to `is_valid`). An existing installation may return immediately; that is not proof the new scan finished. Polling stops after 12 checks spaced 5 seconds apart, with each request limited to 10 seconds; timeout/API errors exit nonzero. If absent, inspect hPanel or query again with `api`; never reinstall as a fallback.

### Fleet inventory and drift

`hostinger-helper.sh fleet` is read-only except for explicitly applied provisioning and layout moves: it never changes hosting. It writes private (0600) JSON to `~/.aidevops/.agent-workspace/work/hostinger-fleet/`, and the API token is injected from the secret store automatically.

```bash
hostinger-helper.sh fleet inventory --discover-networks --ssh <account-alias>
hostinger-helper.sh fleet drift --owner <org> --owner-exception <domain>=<personal-login> \
  --site-repo <review-host>=<production-domain>
hostinger-helper.sh fleet plan  --owner <org>   # content-hashed plan for onboarding
hostinger-helper.sh fleet ready [--worker-evidence] [--fail-on-not-ready]
hostinger-helper.sh fleet provision [--site <domain>]   # read-only preview of the saved plan
hostinger-helper.sh fleet provision --apply --plan-sha256 <hash>
hostinger-helper.sh fleet move --site <domain>          # read-only preview of a layout move
hostinger-helper.sh fleet move --site <domain> --apply --confirm <fleet-plan-hash>
hostinger-helper.sh fleet privacy-sync        # offline sync from the saved inventory
```

- **Inventory** fetches every page of `GET /api/hosting/v1/websites` and refuses a partial result. Sites that share an account document root form one codebase: the primary holds the shared code, and the other sites are `network-member` (WordPress) or `alias`.
- **`--discover-networks`** runs a fixed, read-only SSH probe (`wp core is-installed --network`, `wp site list`) on every `domains/*/public_html` root. It adds multisite blogs that have no panel entry. The panel's `website_type` is not reliable: a live multisite network was reported as `other`. Use `--network-map FILE` (blog → primary JSON) when SSH is unavailable.
- **Plan and drift** compare each site, using `<owner>/<domain>` repository names, against `repos.json` and the owner layout in `reference/repo-organization.md`. Results: `ok`, `ok-exception`, `new`, `unregistered-clone`, `missing-clone`, `misplaced`, `transferred`, `owner-mismatch`, `collision`, `ambiguous` and `not-in-hosting`. `drift --fail-on-drift` exits 3 when there is drift.
- **Fleet config** (optional) lives in `~/.config/aidevops/hosting-fleet.json`. It must be a regular 0600 file. It stores `owner`, `owner_exceptions` (`{domain: owner}`), `site_repos` (`{hosted-domain: repo}`) and `ignore` (`[domain]`); command-line flags add to it, and `--owner` overrides it. Use `--site-repo HOST=REPO` when a hosted site is served by a repository with a different name, for example a pre-launch review subdomain whose future production domain names the repository. Several hosts may share one mapped repository, and their clean state is `ok-exception`.
- **Privacy sync** runs automatically after inventory (including offline `--api-response` and custom `--output` inventories). Run `fleet privacy-sync [--inventory FILE] [--config FILE]` to protect an existing inventory without API access. It adds `client:` entries for fleet domains and configured site-repo names, plus `repo:owner/name` entries when the config supplies an owner, to `~/.aidevops/configs/privacy-guard-private-entities.txt` (0600). Configured `ignore` and `owner_exceptions` domains and their mapped repository names are excluded. Missing config still protects inventory domains; it only omits repo slugs. Existing manual entries and comments are preserved, colon/tab entries are deduplicated, concurrent syncs are serialized, and output contains counts only. Sync is additive: exclusions do not remove previously recorded or manual entries. Invalid config or an unsafe destination fails the command rather than silently skipping protection.
- **Readiness** (`fleet ready`, same options as `plan`) checks each plan repository once, even when several hosts share it. Problems block readiness: a non-clean plan state; a remote that is missing, public, archived, under another owner or lacks push permission; a missing remote or local `origin/<default>` ref; a missing clone or wrong `origin`; an invalid project config or a required feature (`planning`, `git_workflow`, `code_quality`) explicitly `false`; and Pulse off or maintenance `false`. Warnings do not block: no admin permission, a stale local default ref, no `origin/HEAD`, registry feature labels that are not effective, and a missing local `.aidevops.json`. Native gates then use defaults, so a missing config is not an opt-out; `aidevops project-config restore <slug>` previews the repair. `all_ready` is true only when every repository is ready and `gh` is authenticated. The result is *configured* readiness, and `--worker-evidence` adds each repository's latest merged `origin:worker` PR as separate evidence. The receipt is written to `readiness.json`. `--fail-on-not-ready` exits 4.
- **Provisioning** (`fleet provision`) reads the saved `plan.json` and acts only on `new` (remote, clone, init, deliver), `unregistered-clone` (init, deliver) and `missing-clone` (clone) repositories. Without `--apply` it is a read-only preview and writes nothing. `--apply` is account mutation and needs operator authority for each run: it requires the exact `--plan-sha256` you reviewed, and it refuses a plan older than 24 hours or one that the current fleet config contradicts (owner, ignore, site repos or owner exceptions changed). Each step re-reads live state, so a repeat run resumes and adopts finished work. **Remote** adopts an existing private repository under the expected owner, refuses a public or foreign one, and otherwise runs `gh repo create <owner>/<repo> --private --add-readme` in the workspace. **Clone** runs `gh repo clone` and refuses a destination with a different `origin`. **Init** runs native `aidevops init planning,git-workflow,code-quality`, which commits in a linked `chore/aidevops-init` worktree and registers the canonical path; init refuses a slug registered elsewhere. **Deliver** pushes that branch and opens an issue and linked PR through `gh-write-helper.sh`, then reports `pending`. It never merges: merge with `full-loop-helper.sh merge`, then re-run to record `complete`. A closed, unmerged init PR is a failure that needs a decision. Steps stop at the first failure or pending PR, the result is per repository (`complete`, `pending`, `planned`, `failed`) and never summarised as success, and `--apply` appends each step to `provision-<plan-hash>.jsonl` (0600). Any failure exits 5. Then run `fleet ready`.
- **Layout moves** (`fleet move`) repair `misplaced` and `transferred` sites. For a transfer or rename, configure the owner exception and site-repo override first; drift verifies both GitHub names resolve to the same repository ID. Readiness reports `remote-transferred` and a repair hint when the registered name redirects. Every site must be named with `--site`. The preview is read-only and prints each move, the current maintenance/Pulse flags and the fleet plan hash. `--apply --confirm <hash>` needs fresh operator authority each time. It recomputes the plan and refuses a different hash. It records each repository's flags in an owner-private snapshot (`move-automation-*.json`) and pauses each one with `aidevops repos maintenance off`. For transfers it then invokes the audited `canonical-recovery-helper.sh follow-transfer` to verify identity and update origin and registration. Next it writes a scoped native `migrate-layout plan --source ... --include-registered-paths` and refuses it unless its moves match exactly. Planning happens after the pause because the native plan records `repos.json` as a consumer before-state. Native `migrate-layout apply` streams progress, with no wrapper timeout, and both flags are restored under the current slug with `maintenance on` and then `aidevops repos pulse on`, since `maintenance on` leaves Pulse off. The flags are read back as proof. A refusal or failure before anything moved restores automation and exits 6. A partial move stays paused: finish it with the printed native resume command, then run `fleet move --restore <snapshot>`, which refuses unless every move or none happened. A new apply is refused while an unfinished snapshot covers the same repositories, so paused flags are never recorded as the originals.
- **Repairs** are separate, explicitly authorised steps.

### PHP runtime

Read-only observations from one managed-hosting account on **2026-10-05**, not universal plan defaults: LiteSpeed Enterprise with persistent `lsphp` workers (some alive for over a day), `LSPHP_ProcessGroup=on`, `LSAPI_CHILDREN=180`, `LSAPI_MAX_IDLE_CHILDREN=90`, `LSAPI_MAX_IDLE=600`, and `LSAPI_MAX_PROCESS_TIME=300`; CloudLinux LVE cgroup membership. Web SAPI and effective account limits still require per-site verification.

The observed OPcache configuration was 1024M memory, 130,987 maximum accelerated files, and 64M interned strings; JIT was off and preload unset. PHP 8.5 **CLI** reported `memory_limit=12288M`: this is not evidence of the web limit or available account RAM. Verify web settings in the application's status page and hPanel → PHP Configuration. Worker counts and OPcache size are host-controlled on managed hosting; do not replace working LSAPI with FPM or attempt pool edits.

Supported per-site overrides can use `.htaccess` `php_value` inside `<IfModule lsapi_module>`; confirm the directive is allowed before proposing a change. Really Simple Security was observed writing `auto_prepend_file` into both that block and `.user.ini`; a migrated site retained a stale `.user.ini` path from its previous account. Inspect only authorized site files and preserve security-plugin ownership when proposing a backed-up repair.

**CA trust stores (observed 2026-10-21, during a CA-compromise response).** Shared-hosting PHP has three separate trust paths.

- **WordPress HTTP API:** uses each install's `wp-includes/certificates/ca-bundle.crt`. The account can edit this file, but a core update replaces it.
- **Raw PHP `curl_init` without `CURLOPT_CAINFO`:** uses the host bundle, `/opt/alt/openssl11/etc/pki/tls/cert.pem`. `curl.cainfo` is `PHP_INI_SYSTEM` (access level 4 from `ini_get_all()`), so only Hostinger can fix this path. Report it as host-controlled and ask support to escalate to a server administrator.
- **PHP HTTPS streams (`file_get_contents`, `fopen`):** honour `openssl.cafile`, which is `PHP_INI_PERDIR`. LiteSpeed web PHP ignored it in `.user.ini`, even after the 300 s cache TTL. It took effect as `php_value openssl.cafile "<absolute path>"` inside `<IfModule LiteSpeed>` in `.htaccess`, verified through a temporary web PHP probe.

Pin a copy stored outside `wp-includes`, add the block between marker comments so it can be removed exactly, and record a task to remove it once the host is patched. A frozen bundle misses future root changes.

#### Security releases

Observed on **2026-10-21** during the PHP RCE release (advisory `php-rce-2026-10`); recheck per account. Playbook: `tools/runtime/php-server-admin.md` "Security Releases".

- **Builds are host-controlled.** Every site on a PHP version runs the shared `/opt/alt/phpXX` build; the account cannot update it. Check each version with `/opt/alt/php85/usr/bin/php -r 'echo PHP_VERSION, " upload_progress=", ini_get("session.upload_progress.enabled"), PHP_EOL;'` (repeat for 82–84). Patched builds had not shipped hours after the upstream release, so ask support for an ETA.
- **The host may mitigate first.** Hostinger set `session.upload_progress.enabled = Off` in each `/opt/alt/php8x/etc/php.ini` the same morning, before patched builds. Read the setting before adding a per-site override.
- **Per-site overrides that took effect** for web PHP, verified with a temporary probe: `php_value post_max_size`, `upload_max_filesize` and `fatal_error_backtraces` inside `<IfModule LiteSpeed>` in the site's `.htaccess`, prepended between BEGIN/END markers with a backup of each file. The default 12288M limits otherwise stay in force.
- **Check uploads before lowering limits.** Sites holding legitimate uploads above the new limit (videos, large images) keep their limit and receive only the non-upload settings.
- **Per-site PHP version over the API.** Read `GET /api/hosting/v1/accounts/{username}/websites/{domain}/php/details` (`php_version`, `php_version_full` is the exact shared build, `php_versions.supported`). Change it with `PATCH .../php/version` and `{"version":"8.5"}`. Take `{username}` from `GET /api/hosting/v1/websites?domain=<domain>` in the same command. `hostinger-helper.sh api [METHOD] ENDPOINT [JSON]` injects the token from the secret store. Observed: switching five WordPress sites from 8.3 to 8.5 kept status codes and response sizes, and per-site `.htaccess` mitigations stayed in force. Switching does not patch anything while every build on the host is unpatched; compare `php_version_full` with the fixed versions. Before switching, back up `.htaccess`, record status and size for representative pages, then check them and `error_log` afterwards. The PATCH can fail transiently: switching 18 multisite stacks from 8.3 to 8.5 on 2026-11-17 returned `{"message":"[Hosting:9999] Request failed"}` on the first attempt for 6 of 19 requests, changing nothing (`php/details` still read 8.3), and a retry about 20 seconds later returned `Request accepted` every time. On `[Hosting:9999]`, re-read `php/details`, wait briefly and retry (up to 3 attempts); count only `Request accepted` plus the new `php_version` as success. To prove the version the web server serves, do not rely on `X-Powered-By`, because security-header plugins remove it even when `expose_php=On`. Write a short-lived file with a random name in the site root containing `<?php echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;`, fetch it over HTTPS, and delete it in a `trap`; the new version was served 5-10 seconds after `Request accepted`. `hostname -I` was empty on the host, so take the origin IP for `--resolve` checks from elsewhere. After each switch `.htaccess` was byte-identical, status codes and page sizes stayed within 0% (home, directory, `wp-login.php`), and the API listed the same 62 enabled extensions as an existing 8.5 site (8.5 adds `lexbor` and `uri`; `opcache` shows as `zend_opcache`).
- **SSL status over the API.** Run `hostinger-helper.sh ssl-status <domain>`: it resolves `{username}` from `GET /api/hosting/v1/websites?domain=<domain>` (`.data[0].username`), then prints the JSON from `GET /api/hosting/v1/accounts/{username}/websites/{domain}/ssl/status`. Both requests are GET-only; caller-side command substitution is unnecessary. Observed on **2026-10-25**: fields include `status` (`active`, `waiting_for_retry`), `provider` (`hssl`), `is_lifetime`, `is_https_redirect_enabled`, `expires_at` and `last_error` (for example `Domain challenge failed`). The sibling `/ssl` route is DELETE-only; GET is rejected with `Supported methods: DELETE`. Do not use DELETE to diagnose or guess an SSL setup/retry route. An addon domain behind a proxied Cloudflare wildcard returned `waiting_for_retry` while siblings on the same proxied IPs had active Let's Encrypt (`hssl`) certificates; the missing plain-HTTP `/.well-known/acme-challenge/<missing>` path returned 404 without a redirect, so this alone does not identify the challenge failure. To inspect the origin certificate for a Cloudflare 525 without publishing the origin IP, run from the server: `curl -skv --resolve <host>:443:<own-public-IP> https://<host>/` and read `subject`, `issuer` and `expire date`. Keep the IP and raw verbose output private; `-k` permits inspection but does not prove certificate trust.

Dated uploads directories returned 403 in this observation. Verify directory-listing protection per site rather than assuming it applies to every account. For the read-only baseline, worker/memory sizing, OPcache assessment, host boundaries, and safe directory-listing remediation, read `tools/runtime/php-server-admin.md`.

### Read-only audit notes

Observed on shared hosting from **2026-10-14** (later observations are dated); recheck per account rather than treating these as universal plan defaults.

- **Jailed shell**: No `/dev/fd`; Bash process substitution (`< <(...)`) fails with `/dev/fd/62: No such file or directory`. Use pipes or variables in scripts copied to the host.
- **Image-library evidence command**: Run `hostinger-helper.sh image-libs --ssh ALIAS [--vendor]` before the manual shared-image-library checks below. It uses one read-only SSH session, with UTC time, kernel, commands, debug links, file times, PHP/Imagick versions, package `policy.xml` rules and Ghostscript delegates, and account-local worker counts (including deleted Imagick mappings). It needs only an existing SSH alias, not legacy config or an API token, and masks account home paths and SSH account diagnostics. `--vendor` adds CloudLinux's newest stable/beta `alt-ImageMagick` builds for the kernel's EL release; lookup failure is non-fatal. Missing host tools print diagnostics and do not stop later checks. The command neither updates packages nor changes policy. Ghostscript fix status still needs the manual Red Hat VEX comparison below.
- **Missing commands**: `crontab` and `rpm` are unavailable; `convert` and `magick` are not on PATH, and there are no `phpX.Y` commands. `ldd` was missing on 2026-10-14 but present on 2026-11-02, with `readelf`, `objdump`, `strings` and `file`. `/etc/os-release` is not readable. Cron jobs live in hPanel. The default `php` is the account's PHP; every available build (5.2–8.5 observed) is at `/opt/alt/phpXX/usr/bin/php`. Answer support's Imagick version check with those paths, for example `/opt/alt/php83/usr/bin/php -r 'echo Imagick::getVersion()["versionString"], PHP_EOL;'`. PHP 5.2 and 5.3 cannot run this one-liner because they lack function array dereferencing.
- **Disabled PHP functions**: The list differs by plan, account and PHP version, so never assume a version has `proc_open()`; check every build before choosing one: `for v in 82 83 84 85; do echo "$v $(/opt/alt/php$v/usr/bin/php -r 'var_dump(function_exists("proc_open"));')"; done` (PHP 8 removes disabled functions, so `false` means disabled; print the whole list with `ini_get("disable_functions")`). It comes from the account's PHP Selector file `/opt/alt/phpXX/link/conf/alt_php.ini`; the `php.ini` beside each build leaves it empty. Observed 2026-11-17 on a Cloud account: PHP 8.2, 8.3 and 8.5 disabled `shell_exec()`, `exec()`, `popen()` and others, only 8.5 (the shell default) also disabled `proc_open()`, and 8.1 and 8.4 disabled nothing. A Cloud Startup account reported `proc_open()` disabled on its default PHP 8.3 and available on 8.4. Without `proc_open()`, `wp --info` prints most of its report and then exits 1 (`Cannot do 'Process::run'`), and `wp db query`, `check`, `import`, `export` and `wp plugin delete` fail (`Cannot do 'Process::run'` / `'launch'`; if no build has it, use `mysql`/`mysqldump --defaults-extra-file=...` directly; `perl` is not installed, use `php -r` or `sed`); calling a disabled function in `wp eval` ends in WordPress's “critical error” message. Run WP-CLI with a build that has it for those commands only: `/opt/alt/php84/usr/bin/php /usr/local/bin/wp db query "SELECT 1"` (WP-CLI is a PHAR at `/usr/local/bin/wp`). Prefer the newest such build, at or near the site's own version: `wp --info` runs before WordPress loads, so also check one that loads the site (`wp option get home`), since plugins may need newer PHP syntax. The SSH default PHP is the account default (`~/.cl.selector/defaults.cfg`, `[versions] php`), not the website's, so this changes nothing the site serves. `wp eval-file` and the aidevops change-plan and Fluent Boards helpers run in-process and work either way.
- **Website PHP version**: run each website on the newest PHP version the host lists (`php_versions.supported` from the API, or hPanel → website → Advanced → PHP Configuration) that its WordPress core version, plugins and theme support (update an older core first, as each core release lists the PHP versions it supports); newer branches are faster and get security fixes for longer. Switch with "Per-site PHP version over the API" above and its checks, and recommend it whenever an audit or setup finds an older branch.
- **Other PHP options**: the same files held `expose_php=On`, so every PHP response's `X-Powered-By` header names the exact PHP version, and `upload_max_filesize` and `post_max_size` of `12288M`, which WordPress uses as its upload limit unless something lowers it (`upload_size_limit` filter).
- **Shared image library**: Every available PHP build (5.2–8.5) loads the same ImageMagick library (7.1.2-31 observed, then 7.1.2-34 from 2026-10-25). Switching PHP does not change it; only Hostinger can update it. Chat support first said it could not be updated on a Cloud plan and suggested a VPS. After a written security escalation listing the advisories, Hostinger installed 7.1.2-34 nine days later; on 2026-10-29 CloudLinux's changelog still listed that build (`alt-ImageMagick` 7.1.2-34.1) as beta. On 2026-11-06 Hostinger declined the 7.1.2-35.1 beta, saying it installs `alt-ImageMagick` once CloudLinux releases a build as a regular (stable) update, and Ghostscript fixes in its regular package update runs; by that rule the later 7.1.2-35.2 beta, which CloudLinux marked as a security update, waits too. Red Hat's Ghostscript fix of 2026-10-15 reached the host on 2026-10-31, and CloudLinux's stable 7.1.2-34.2 of 2026-10-27 on 2026-11-01 (the `changed` times that `image-libs` prints; RPM keeps each file's build time, shown as `built`). So check a build's `channels` before asking for it: `hostinger-helper.sh image-libs --vendor` prints the newest stable and beta builds. To see which fixed builds exist, read CloudLinux's package changelog, for example `curl -sS https://changelog.cloudlinux.com/api/packages/alt-ImageMagick | jq -r '.versions[:3][] | "\(.released_at) \(.version) \(.channels)"'` (JSON; the same API answers for `alt-openssl11`, `alt-libxml2` and `alt-curlssl11`). Turning `imagick` off is not per website, whether in hPanel's PHP Configuration or with `PATCH /api/hosting/v1/accounts/{username}/websites/{domain}/php/extensions` and `{"disable":["imagick"]}`: observed extension changes applied to every website on the account using the same PHP version, and those websites read the same `php.ini`. Once, a website that had just changed PHP version lacked an extension that the others on that version had. So list the websites on that version and decide for all of them, then check each one (`GET .../websites/{domain}/php/details`, or a temporary web PHP file). WordPress then uses GD; the observed GD builds on PHP 8.1+ support WebP and AVIF. To keep one WordPress site off ImageMagick without touching the others, filter `wp_image_editors` to GD editors only, optionally only for users who cannot `upload_files`; direct `new Imagick()` calls in plugins are not covered. Ghostscript is `/usr/bin/gs` (9.27 observed, unchanged by the ImageMagick update) and used through Imagick for PDF thumbnails; check with `/usr/bin/gs --version`. Without `rpm`, read the installed release from the binary's debug link (below) and compare it with the vendor's fixed release; ask the host only when that check finds nothing. Checks (observed, recheck per account; all read-only):
  - **Ghostscript fix status**: the same CloudLinux changelog API answers for `ghostscript`, but on 2026-10-30 listed only el7/TuxCare ELS builds, not el8. Its CVE-2026-101258 fix in `ghostscript-9.25-5.0.1.el7.tuxcare.els3` (2026-10-21) does not establish CloudLinux 8's fix status. For Red Hat's fixed release, read its VEX file rather than the [CVE page](https://access.redhat.com/security/cve/CVE-2026-101258), whose package table needs JavaScript and whose Statement still said RHEL 8 was under analysis on 2026-11-01: `curl -sS https://security.access.redhat.com/data/csaf/v2/vex/2026/cve-2026-101258.json | jq -r '.vulnerabilities[0].remediations[] | select(.category == "vendor_fix") | .url + " " + ([.product_ids[] | select(test(":ghostscript-[0-9].*x86_64$"))] | join(" "))'` (one file per CVE; change the year and ID in the path). It lists RHEL 8 `ghostscript-9.27-19.el8_10` as fixed by RHSA-2026:83552 (2026-10-15). Then compare the installed release from the debug link: on 2026-11-02 the host had `9.27-19.el8_10`, installed 2026-10-31, so it carried the fix. Recheck the API and vendor status for each advisory.
  - **Which ImageMagick**: `/opt/alt/php85/usr/bin/php -r 'print_r(Imagick::getConfigureOptions("CONFIGURE_PATH"));'` prints its configuration folder (observed `/opt/alt/alt-ImageMagick/etc/ImageMagick-7/`, the `alt-ImageMagick` package). Older `imagick` builds lack `getConfigureOptions()`.
  - **Which advisories apply**: ImageMagick's own advisories give each affected range; compare it with `Imagick::getVersion()`: `gh api --paginate '/repos/ImageMagick/ImageMagick/security-advisories?per_page=100' --jq '.[] | .published_at[0:10] as $d | .severity as $s | .summary as $t | .vulnerabilities[] | "\($d) \($s) \(.vulnerable_version_range) \($t)"'` prints every range, newest first (advisories list 7.x and 6.9.x ranges separately). Observed 2026-11-02: 21 advisories published 2026-11-01 (8 medium, 13 low: decoder denial of service, memory over-reads and policy bypasses) affect every 7.x release before 7.1.2-35 (released 2026-10-31). The host's `alt-ImageMagick` 7.1.2-34.2, CloudLinux's newest build, was still below that release, so all 21 applied.
  - **Security policy**: read `policy.xml` in that folder. Observed: no active rules, only `<policy domain="Undefined" rights="none"/>` (ImageMagick's open policy), so PDF, PS, EPS, XPS, MVG and MSL are all enabled and PDFs go to Ghostscript. Ask the host whether a restrictive policy can cover the time before an update. The 7.1.2-34 update kept the same open policy. Support would not change the shared file for one account and suggested an account policy through `MAGICK_CONFIGURE_PATH`. Tested 2026-11-01 on PHP 8.3 and 8.5 CLI: a `policy.xml` denying the PS, EPS and XPS coders, found through `MAGICK_CONFIGURE_PATH` or `$HOME/.config/ImageMagick/` when PHP starts, refused PostScript, but PostScript read with a `PDF:` prefix still reached Ghostscript. Checking that a PDF starts with `%PDF-` keeps plain PostScript off that path, but it is a format sanity check, not a security boundary: Ghostscript renders real PDFs too, so untrusted uploads need real format validation or a type allowlist, and coder and delegate policies remain ImageMagick's own controls. `putenv()` in the script had no effect, as ImageMagick reads its policy when PHP loads the extension. The websites' `lsphp` workers had no `HOME`, `XDG_CONFIG_HOME` or `MAGICK_*` variable (`tr '\0' '\n' < /proc/PID/environ`), so an account policy did not reach them; WordPress core's upload and image-editor checks remain the protection (see **Who can reach it** below).
  - **Package file timestamps without `rpm`**: `stat -c '%n built %y ctime %z' /usr/bin/gs /opt/alt/alt-ImageMagick/etc/ImageMagick-7/policy.xml`. rpm keeps each file's build-time date as its modification time; `ctime` is the last status change, so treat it as approximate installation evidence only (a later permission or ownership change updates it). Observed: Ghostscript 9.27 built 2026-10-06 and installed 2026-10-13, then a build dated 2026-10-15 installed 2026-10-31; ImageMagick 7.1.2-34's `policy.xml` built 2026-10-20 and installed 2026-10-25 18:54 UTC, three minutes before the `lsphp` builds with PHP 8.3.36 and 8.5.12. A recent build date suggests a rebuild with backported fixes; the debug link (next) names the release. For a symlink such as `/usr/lib64/libgs.so.9`, `stat` describes the link itself; add `-L` for its target.
  - **Installed package release without `rpm`**: where the build names debug files uniquely (RHEL 8 and later), each binary's debug link carries its package's version and release: `readelf --string-dump=.gnu_debuglink /usr/bin/gs`. Where `readelf` is missing, `grep -ao '[A-Za-z0-9._+~-]*\.debug' /usr/bin/gs | sort -u` is a heuristic: it scans the whole file rather than that section, so trust it only when it prints one name that matches the file and package. Observed 2026-11-02 (both methods agreed): `gs-9.27-19.el8_10.x86_64.debug` (Ghostscript `9.27-19.el8_10`), `libMagickCore-7.Q16HDRI.so.10.0.3-7.1.2-34.2.el8.x86_64.debug` (`alt-ImageMagick` 7.1.2-34.2) and `imagick.so-3.8.1-40.el8.x86_64.debug`. Compare the release with the vendor's fixed release.
  - **Libraries without `ldd`**: in PHP, read `/proc/self/maps` and keep paths matching `libgd|libavif|libwebp|libMagick`, for example `/opt/alt/php85/usr/bin/php -r 'preg_match_all("~/\S*(?:libgd|libavif|libwebp|libMagick)\S*~", file_get_contents("/proc/self/maps"), $m); print_r(array_unique($m[0]));'`. Observed GD libraries were under `/opt/alt/libgd` and `/opt/alt/libwebp`. CloudLinux's `imagick.so` (about 20 MB) contains ImageMagick itself, so no `libMagick` path appears, even after `new Imagick()`, and `ldd` lists no `libMagick` dependency; match `imagick.so` instead. After an ImageMagick update, a web worker still using the replaced build shows `imagick.so (deleted)` in `/proc/PID/maps`. `imagick.so` links some delegate libraries dynamically: with 7.1.2-34.2, `ldd` on PHP 8.5's `imagick.so` lists the system `libtiff`, `libraw_r`, `libwmflite` and `libgdk_pixbuf` in `/lib64`, and CloudLinux's 7.1.2-35.2 (beta on 2026-11-02) links its own `alt-*` packages instead (`alt-libheif`, `alt-libwebp`, `alt-libtiff`, `alt-liblqr-1`, `alt-libraqm`, `alt-LibRaw` and `alt-libwmf`). Fixes to those libraries can arrive without a new `imagick.so`, so after such an update look for any deleted library in worker maps (`grep '\.so.* (deleted)$' /proc/PID/maps`): `hostinger-helper.sh image-libs` matches only `imagick.so`.
  - **Ghostscript library versus delegate**: observed 2026-11-04, `ldd` on PHP 8.5's `imagick.so` matched `libc.so` but not `libgs`. The active `delegates.xml` entries for EPS, PDF and PS variants invoke `'gs'`, and `command -v gs` resolves to `/usr/bin/gs`. Compare that binary's debug-link release as well as the `/usr/lib64/libgs.so.9` target; the delegate uses the executable, not a linked `libgs`.
  - **Who can reach it**: audit public sign-ups and front-end uploads with [Image-library advisories: who can reach it](../../tools/wordpress/wp-admin.md#image-library-advisories-who-can-reach-it) before choosing a targeted mitigation.
  - **GD trade-off**: with `imagick` disabled, WordPress (7.1 observed) still makes JPEG, PNG, GIF, WebP and AVIF sizes on GD 2.3.3. It stops making PDF thumbnails and converting HEIC uploads, and GD drops embedded colour profiles.
- **Libraries linked into PHP**: `/opt/alt/php85/usr/bin/php -r 'echo OPENSSL_VERSION_TEXT, " | curl ", curl_version()["version"], " | libxml ", LIBXML_DOTTED_VERSION, PHP_EOL;'`, and the same for each PHP version in use. Observed on PHP 8.3 and 8.5: OpenSSL 1.1.1w (the last public 1.1.1 release; upstream support ended in September 2023), curl 8.22.0 linked to it, libxml2 2.10.2, ICU 71.1 and zlib 1.2.11. A version string does not show backported fixes. PHP loads them from CloudLinux's maintained `alt-openssl11`, `alt-curlssl11` and `alt-libxml2` packages (`/opt/alt/openssl11`, `/opt/alt/curlssl11` and `/opt/alt/libxml2`; match `libssl|libcurl|libxml2` in the "Libraries without `ldd`" check above). The `alt-openssl11` changelog lists backported CVE fixes, for example CVE-2026-45447 in 1.1.1w-3.4 (2026-06-12), so read it before treating 1.1.1w as unpatched. The changelog can lag: on 2026-10-29 the host's libxml2 was built 2026-10-20, but the latest `alt-libxml2` build listed was from 2025-01-30. When they differ, ask the host which release is installed. WPVulnerability's server checks cover PHP, the web server, the database, ImageMagick, curl, Memcached, Redis and SQLite, not OpenSSL, libxml2 or Ghostscript. Hiding a component in its settings, or with a `WPVULNERABILITY_HIDE_*` constant, also stops WPVulnerability checking it (5.1.6, `wpvulnerability_get_vulnerabilities_clean()`), so the stored count keeps its value from when it was hidden: ImageMagick still read 35 after the host moved to 7.1.2-34. Judge a hidden component by its version and the advisories.
- **Site PHP builds**: hPanel's per-website PHP version is not readable from the shell. To see the builds serving sites right now, run `pgrep lsphp | xargs -r -I{} readlink /proc/{}/exe | sort | uniq -c`, which counts the `lsphp` workers per executable (for example `/opt/alt/php85/usr/bin/lsphp`), and `/opt/alt/php85/usr/bin/lsphp -v` for that build's version. After a host update, a worker still running the replaced build shows `(deleted)` after the path; none did on 2026-10-29, four days after the 2026-10-25 update. Idle sites may have no worker at that moment.
- **CLI versus web PHP**: WP-CLI uses PHP CLI with `memory_limit=12288M`, no time limit and OPcache off; it cannot report web-request OPcache use. Read stored web-request data from options with `wp eval-file --skip-plugins --skip-themes`, or inspect an admin page.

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

`api`, `ssl-status`, `wordpress-detect`, `fleet inventory` and `cron` need no config file: they inject the token from the secret store. Store it under an account-specific name and declare it the Hostinger default (a bare `HOSTINGER_API_TOKEN` name breaks the naming rule in `tools/credentials/credential-inventory.md`):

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
- Port 65002 (non-standard); be aware of concurrent connection limits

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
automatically. Remote Python 3.9+ is required. The dump uses `--single-transaction`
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
