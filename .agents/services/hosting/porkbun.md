---
description: Porkbun domain registrar and DNS integration
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: false
  glob: true
  grep: true
  webfetch: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Porkbun Domain Registrar Guide

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Type**: Domain registrar + DNS hosting (API v3.121)
- **Base URL**: `https://api.porkbun.com/api/json/v3` (all calls `POST`)
- **Auth**: `X-API-Key` (`pk1_...`) + `X-Secret-API-Key` (`sk1_...`) headers, or JSON-body `apikey` + `secretapikey` (not `secretkey`); sandbox keys use `pk1_sb_` / `sk1_sb_`
- **Credentials**: `aidevops secret` names `PORKBUN_API_KEY` + `PORKBUN_SECRET_API_KEY` (matches `@porkbunllc/cli`; add `PORKBUN_<ACCOUNT>_API_KEY` / `PORKBUN_<ACCOUNT>_SECRET_API_KEY` if separating multiple accounts)
- **CLI**: Official `@porkbunllc/cli` (generated from Porkbun's OpenAPI spec) reads `PORKBUN_API_KEY` / `PORKBUN_SECRET_API_KEY` from the environment and composes directly with `aidevops secret ... --` — no bespoke helper script needed; pin an explicit version rather than `npx @porkbunllc/cli@latest`
- **Key scoping**: Presets **Read-only** / **Manage** (no purchases or funding) or custom scopes (`read`, `dns`, `domains`, `email`, `hosting`, `purchase`, `funding`, `account`, `site`), with per-domain and IP restrictions; start with **Read-only** and never grant `purchase` (or `funding`) by default
- **API opt-in**: Domains must be opted in per domain or via account-level **Opt In All Domains**; `/domain/listAll` still reports per-domain `apiAccess: 0` when account-level opt-in is active — pass `{"api_access":"yes"}` to list/count reachable domains
- **Safety & rate limits**: `/ping` returns active `scopes`; out-of-scope writes return HTTP `403` `INSUFFICIENT_SCOPE` and change nothing; writes support `dryRun: true` and `Idempotency-Key`; run `/domain/getNs/<domain>` sequentially (4 parallel calls hit rate limits and return non-JSON bodies)
- **Registrar vs DNS split**: Check `/domain/getNs/<domain>` first — Cloudflare nameservers mean DNS is managed in Cloudflare (`services/hosting/cloudflare.md`, `dns-helper.sh`), not Porkbun `dns/*`
- **API key storage**: `aidevops secret set PORKBUN_API_KEY` and `aidevops secret set PORKBUN_SECRET_API_KEY` (prompts; never paste values in chat)

<!-- AI-CONTEXT-END -->

## Setup

In Porkbun Dashboard → **Account** → **API Access**, create an API key:

1. Start with the **Read-only** preset (`["read"]`). Escalate to **Manage** (everything except `purchase` and `funding`) or specific custom scopes (`dns`, `domains`) only when writes are needed; never grant `purchase` by default.
2. Restrict keys by domain and source IP where possible. Use sandbox keys (`pk1_sb_` / `sk1_sb_`) for end-to-end testing without charges or live DNS changes.
3. Enable API access per domain (domain **Details** dropdown) or account-wide via **Opt In All Domains**.
4. Store both keys in the aidevops secret store (never in repository files or chat):

```bash
aidevops secret set PORKBUN_API_KEY
aidevops secret set PORKBUN_SECRET_API_KEY
```

## Usage

Inject keys per command via `aidevops secret` so values stay out of shell history and output is redacted (`reference/secret-handling.md`).

### Direct API v3 (`curl`)

Pass auth headers to `curl` via stdin (`-K -`) instead of `-H` command-line arguments so keys do not appear in process listings (`ps`):

```bash
# Verify credentials and inspect active key scopes
aidevops secret PORKBUN_API_KEY PORKBUN_SECRET_API_KEY -- sh -c '
  printf "header = \"X-API-Key: %s\"\nheader = \"X-Secret-API-Key: %s\"\n" \
    "$PORKBUN_API_KEY" "$PORKBUN_SECRET_API_KEY" \
  | curl -sS -X POST https://api.porkbun.com/api/json/v3/ping \
      -H "Content-Type: application/json" -d "{}" -K -
'

# List reachable domains (required when account-level "Opt In All Domains" is on,
# because /domain/listAll still reports per-domain apiAccess: 0)
aidevops secret PORKBUN_API_KEY PORKBUN_SECRET_API_KEY -- sh -c '
  printf "header = \"X-API-Key: %s\"\nheader = \"X-Secret-API-Key: %s\"\n" \
    "$PORKBUN_API_KEY" "$PORKBUN_SECRET_API_KEY" \
  | curl -sS -X POST https://api.porkbun.com/api/json/v3/domain/listAll \
      -H "Content-Type: application/json" -d "{\"api_access\":\"yes\"}" -K -
'

# Check authoritative nameservers BEFORE touching Porkbun dns/* endpoints
aidevops secret PORKBUN_API_KEY PORKBUN_SECRET_API_KEY -- sh -c '
  printf "header = \"X-API-Key: %s\"\nheader = \"X-Secret-API-Key: %s\"\n" \
    "$PORKBUN_API_KEY" "$PORKBUN_SECRET_API_KEY" \
  | curl -sS -X POST https://api.porkbun.com/api/json/v3/domain/getNs/example.com \
      -H "Content-Type: application/json" -d "{}" -K -
'

# Preview a write without mutating state (read-only keys return HTTP 403 INSUFFICIENT_SCOPE)
aidevops secret PORKBUN_API_KEY PORKBUN_SECRET_API_KEY -- sh -c '
  printf "header = \"X-API-Key: %s\"\nheader = \"X-Secret-API-Key: %s\"\n" \
    "$PORKBUN_API_KEY" "$PORKBUN_SECRET_API_KEY" \
  | curl -sS -i -X POST https://api.porkbun.com/api/json/v3/dns/create/example.com \
      -H "Content-Type: application/json" \
      -d "{\"name\":\"test\",\"type\":\"TXT\",\"content\":\"dry-run-check\",\"dryRun\":true}" \
      -K -
'
```

Notes for API v3 calls:

- If sending credentials in the JSON body instead of headers, the field names are `apikey` and `secretapikey` (not `secretkey`).
- All `POST` endpoints accept an optional `Idempotency-Key` header (up to 255 characters, 24-hour replay window) to make retries safe.
- Keep portfolio loops sequential — 4 parallel `/domain/getNs/<domain>` requests hit rate limits and returned non-JSON bodies; sequential calls succeeded.

### Official CLI (`@porkbunllc/cli`)

`@porkbunllc/cli` is generated from Porkbun's OpenAPI spec and reads `PORKBUN_API_KEY` and `PORKBUN_SECRET_API_KEY` directly from the environment. Because it runs with API keys in the environment, **pin an exact version** instead of running `npx @porkbunllc/cli@latest`:

```bash
# Install a pinned version once (replace <version> with an audited release)
npm install --global @porkbunllc/cli@<version>

# Run through aidevops secret injection
aidevops secret PORKBUN_API_KEY PORKBUN_SECRET_API_KEY -- porkbun --help
```

Alternatively, pass an explicit pinned version to `npx --yes @porkbunllc/cli@<version>` inside `aidevops secret PORKBUN_API_KEY PORKBUN_SECRET_API_KEY -- ...`. Avoid unpinned `@latest` invocations when credentials are in the environment.

### Registrar vs DNS Split

Always check `/domain/getNs/<domain>` before calling Porkbun `dns/*` endpoints:

- If nameservers point to Cloudflare (for example `*.ns.cloudflare.com`), Porkbun is the registrar only — manage DNS records via Cloudflare (`services/hosting/cloudflare.md`, `dns-helper.sh`, or `cf` CLI), not Porkbun `dns/*`.
- If nameservers point to Porkbun (`*.ns.porkbun.com`), DNS records live at Porkbun.

## Security

- Default to **Read-only** keys (`["read"]`); only add `dns` or `domains` scopes when mutating records or registrar settings, and never grant `purchase` or `funding` by default.
- Scope keys to specific domains and source IPs where supported; test destructive or billing flows with sandbox keys (`pk1_sb_` / `sk1_sb_`) and `dryRun: true`.
- Store credentials with `aidevops secret set` (encrypted store, `0600` fallback); never commit keys to repository files or paste them in chat.
- Pin `@porkbunllc/cli@<version>` rather than `@latest` because the process inherits API keys in its environment.
- Enable 2FA and registrar domain lock on the Porkbun account; rotate API keys every 6–12 months.

## Troubleshooting

| Issue | Cause / Resolution |
|-------|--------------------|
| HTTP `403` `INSUFFICIENT_SCOPE` | Key lacks the required scope (`requiredScope`); call `/ping` to inspect active `scopes` — nothing was changed on the account |
| `/domain/listAll` shows `apiAccess: 0` on opted-in domains | Account-level **Opt In All Domains** does not flip the per-domain `apiAccess` flag; send `{"api_access":"yes"}` in the POST body to list/count reachable domains |
| Non-JSON response body during batch queries | Rate limit hit by concurrent requests (observed at 4 parallel `/domain/getNs/<domain>` calls); serialize requests sequentially |
| Auth fails with JSON-body credentials | Body field is `secretapikey` (not `secretkey`), or use `X-API-Key` + `X-Secret-API-Key` headers |
| Porkbun `dns/*` changes do not resolve publicly | Domain delegates DNS elsewhere; run `/domain/getNs/<domain>` first (if Cloudflare NS, update DNS in Cloudflare) |
