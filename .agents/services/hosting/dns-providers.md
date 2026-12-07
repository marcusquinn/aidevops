---
description: DNS provider configuration and management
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

# DNS Providers Configuration Guide

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Helper**: `dns-helper.sh <command> <provider> [account] <domain> [args] [options]`; `dns-helper.sh help` is authoritative
- **Cloudflare**: `records`, `add`, `delete`; token from `CLOUDFLARE_<ACCOUNT>_API_TOKEN` (secret store) or the JSON config
- **Namecheap**: `records` (read-only); **Route 53**: AWS CLI (`aws route53`); **Spaceship**: `spaceship-helper.sh`
- **Porkbun**: API v3 + pinned `@porkbunllc/cli` via `aidevops secret` (`services/hosting/porkbun.md`) — check `/domain/getNs/<domain>` first if DNS is delegated to Cloudflare
- **Everything else on Cloudflare** (update, proxy, DNSSEC, export/import, bulk): `cf` CLI (`tools/api/cloudflare-cf-cli.md`) or Code Mode MCP
- **Security**: API tokens minimal-permission, rotate 6-12 months; MFA; DNSSEC; CAA records

<!-- AI-CONTEXT-END -->

## Config

Cloudflare needs no config file when the token is in the secret store
(`services/hosting/cloudflare.md` "Token Setup"); its JSON config is an
optional fallback. Namecheap always needs `namecheap-dns-config.json`. Configs
resolve from the helper's own directory: repository `configs/`
(`~/.aidevops/configs/` when deployed), then `.agents/configs/`, or
`DNS_HELPER_CONFIG_DIR`. Copy a `.json.txt` template and `chmod 600` it:

```bash
cp configs/cloudflare-dns-config.json.txt configs/cloudflare-dns-config.json
# Cloudflare: .accounts.<account>.api_token, optional .accounts.<account>.zones
cp configs/namecheap-dns-config.json.txt configs/namecheap-dns-config.json
# Namecheap:  .api_credentials.{api_user,api_key,client_ip} (required)
```

## Commands

| Command | Providers | Notes |
|---------|-----------|-------|
| `list` | all | Configured providers and templates |
| `records` | cloudflare, namecheap | Cloudflare: all pages, with record IDs; `--type`, `--name`, `--json` |
| `add` | cloudflare | A, AAAA, CNAME, MX (`--priority`), TXT (auto-quoted), NS, PTR, CAA; `--ttl`, `--proxied`, `--dry-run` |
| `delete` | cloudflare | Exactly one record or nothing; `--type` (required unless `--id`), `--content`, `--priority`, `--dry-run` |

Names: `@` or the zone itself is the apex, `www` becomes `www.<domain>`, and an
FQDN inside the zone is used as given. `delete` never guesses: a name needs
`--type` (or use `--id`), and when several records match it lists them,
deletes nothing and exits 2.

## Usage

```bash
# Inspect
dns-helper.sh records cloudflare personal example.com
dns-helper.sh records cloudflare personal example.com --type MX --name @

# Add
dns-helper.sh add cloudflare personal example.com www A 192.0.2.10
dns-helper.sh add cloudflare personal example.com @ MX smtp.google.com --priority 1
dns-helper.sh add cloudflare personal example.com @ TXT 'v=spf1 include:_spf.google.com ~all'
dns-helper.sh add cloudflare personal example.com @ CAA "0 issue letsencrypt.org"

# Delete one record: preview by type/content/priority, then delete the ID it printed
dns-helper.sh delete cloudflare personal example.com @ --type MX --content mx-verification.google.com --dry-run
record_id='0123456789abcdef0123456789abcdef' # replace with an ID from the preview or `records`
dns-helper.sh delete cloudflare personal example.com --id "$record_id"

# Namecheap (read-only)
dns-helper.sh records namecheap example.com

# Propagation check
dig +short MX example.com @1.1.1.1
```
