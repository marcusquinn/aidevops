---
description: Hostinger cutover prerequisites: server IP, origin TLS, Lifetime SSL, multisite subdomain SSL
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

# Hostinger: DNS Cutover and SSL

Chapter of `hostinger.md` (parent index). Section headings are unchanged.

### New plan: get the server IP before DNS cutover

Every cutover step needs the origin IP: the DNS-only A record for the first Lifetime SSL issue (below) and private `--resolve` tests before the switch. Operators report (2026-11-25) that hPanel shows no server IP for a new Web or Cloud plan until a website exists, and `GET /api/hosting/v1/websites` has no IP field for these plans. Create a first website on a temporary domain to get it, without touching live DNS:

1. **Buy the plan.** If hPanel's purchase flow asks for a website, choose skip or a temporary domain, never a live domain.
2. **Pick the datacenter, then start the first setup without a domain.** List the order's datacenters with `hostinger-helper.sh api GET '/api/hosting/v1/datacenters?order_id=<id>'` and confirm one with the owner. **The first setup fixes the account's datacenter:** `datacenter_code` is ignored once the order has a hosting account. Then run `hostinger-helper.sh api POST '/api/hosting/v1/orders/<id>/onboardings' '{"datacenter_code":"<code>"}'`. Omitting `domain` creates the hosting account on a generated temporary free subdomain, returned as `domain`. Poll `GET /api/hosting/v1/onboardings?domain=<temp-domain>` every 10–15 s until `status` is `completed`; while it is `running`, other website endpoints can return 404 or 409. A not-yet-launched site is a good first tenant. `POST /api/hosting/v1/websites` is deprecated in favour of onboardings.
3. **Read the server IP in hPanel** (website dashboard or plan details). Do not take it from the temporary domain's public DNS (it may point at Hostinger's CDN), from `hostname -I` (empty on the host), or from the server's outgoing address.
4. **Verify it privately over port 80.** Upload a short-lived marker file with a random name to the temporary site. Do not test over HTTPS: observed 2026-11-30, `curl -sk --resolve <temp-domain>:443:<IP> https://<temp-domain>/<marker>` failed with TLS `alert internal error` (status `000`) although `hostinger-helper.sh ssl-status <temp-domain>` read `active`, because the temporary domain's certificate is served by Hostinger's CDN, not by the origin (see "Origin TLS before cutover" below). Turn the HTTPS redirect off with `PATCH /api/hosting/v1/accounts/{username}/websites/<temp-domain>/ssl/https-redirect/toggle` and `{"is_enabled":false}`, check that `curl -s --resolve <temp-domain>:80:<IP> http://<temp-domain>/<marker>` returns the marker, then **always** turn the redirect back on (`{"is_enabled":true}`) and delete the marker, even when the check fails. Keep the IP out of notes, issues and PRs.

### Origin TLS before cutover

Observed **2026-11-30** on shared Web Hosting (LiteSpeed): the origin presents no certificate for a website with no SSL of its own (`ssl-status` reads `not_installed`, CDN disabled); HTTPS handshakes end in `alert internal error` and `openssl s_client` shows no certificate. Before DNS cutover, private `curl -k --resolve <domain>:443:<IP>` and host-resolver browser checks therefore cannot work; plain HTTP checks reach WordPress's own `301` to `https://` (`X-Redirect-By: WordPress`, also with `X-Forwarded-Proto: https` or `CF-Visitor`), which Hostinger's redirect toggle does not change; and a Cloudflare **Full (not strict)** fallback returns `525`, because Full skips certificate validation but still needs a TLS handshake with the origin. Give the origin a certificate before cutover, or use an owner-approved DNS-only window for Hostinger's free certificate ("Lifetime SSL behind Cloudflare" below).

**Cloudflare Origin CA through hPanel** (the clean route; the Hosting API has no custom-certificate endpoint for Web hosting, only Agency hosting has `CustomSslCert` resources). Create the certificate for the apex and `www`; the Cloudflare token needs Zone → SSL and Certificates: Edit, and without it `GET /certificates?zone_id=<id>` returns an empty list rather than an error while `POST /certificates` returns `1016`, so an empty list may only mean a missing permission. In hPanel → Websites → site Dashboard → Security → SSL, **Import SSL** appears only while no SSL install is in progress: **Install SSL** starts Hostinger's free certificate at once (`installing`, provider `hssl`, no choice dialog), which cannot finish while DNS points elsewhere, and **Cancel** returns it to `not_installed` and reveals **Import SSL**. Paste the certificate and private key (no CA bundle). Observed: `status: active`, `provider: custom`, `expires_at: 2038-01-19T03:14:07Z` (an API display cap; the certificate runs 15 years); the origin then served it for the apex and `www`, and private `--resolve` checks and screenshots worked before any DNS change.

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
