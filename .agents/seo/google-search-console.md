---
description: Google Search Console via MCP (gsc_* tools) or the read-only gsc-inspect-helper.sh CLI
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

# Google Search Console Integration

<!-- AI-CONTEXT-START -->

## Quick Reference

| | |
|---|---|
| **Access** | MCP `gsc_*` tools (`gsc` agent only), `gsc-inspect-helper.sh` read-only CLI (any agent or runtime) |
| **API** | `https://searchconsole.googleapis.com/` (`webmasters/v3/…`, `v1/urlInspection/index:inspect`) |
| **Auth** | Keyless gcloud ADC (service-account impersonation, preferred) or `~/.config/aidevops/gsc-credentials.json` (JSON key, `chmod 600`) |
| **Metrics** | clicks, impressions, ctr, position |
| **Dimensions** | query, page, country, device, searchAppearance |

## Setup

Cloud project access, gcloud auth and OAuth consent/verification: `services/hosting/google-cloud.md`.

1. Google Cloud Console → enable **Search Console API** → create a service account.
2. GSC → Property → Settings → Users → add the service account email (or bulk-add via Playwright script below).
3. Credentials (aidevops helpers check `GSC_ACCESS_TOKEN`, then `GOOGLE_APPLICATION_CREDENTIALS`, then `gsc-credentials.json`, then gcloud's default ADC):
   - **Keyless (preferred)**: grant your user `roles/iam.serviceAccountTokenCreator` on the service account, then `gcloud auth application-default login --impersonate-service-account=SA_EMAIL`. No key file is stored.
   - **JSON key (fallback)**: download a key to `~/.config/aidevops/gsc-credentials.json` (`chmod 600`).
4. Verify: `gcloud auth application-default print-access-token --scopes=https://www.googleapis.com/auth/webmasters.readonly >/dev/null && echo ok`

Google Workspace "Google Cloud session control" can expire ADC and return "Reauthentication is needed". Re-run the login, or trust the Google Auth Library OAuth client in Admin console API controls and enable "Exempt Trusted apps".

## MCP Tools (`gsc_*`)

| Tool | Purpose | Key params |
|------|---------|------------|
| `gsc_list_sites` | List verified properties | — |
| `gsc_search_analytics` | Search performance | `siteUrl`, `startDate`, `endDate`, `dimensions[]`, `rowLimit` |
| `gsc_url_inspection` | URL indexing status | `inspectionUrl`, `siteUrl` |
| `gsc_submit_sitemap` | Submit sitemap | `siteUrl`, `feedpath` |
| `gsc_delete_sitemap` | Remove sitemap | `siteUrl`, `feedpath` |
| `gsc_list_sitemaps` | List sitemaps | `siteUrl` |

**Common patterns**: top queries (`dimensions: ["query"]`, `orderBy: impressions`), page performance (`dimensions: ["page"]`, `orderBy: clicks`), CTR opportunities (`impressions > 100`, `ctr < 0.05`), device/geo breakdown.

### Conversational Query Candidates

- Preserve raw query/page rows, then classify a derived copy with
  `conversational-search-intent.md`; use segmented RE2 discovery patterns from
  `seo-regex.md` rather than one catch-all expression.
- Keep raw rows only in an authorized private evidence location and assign a
  privacy status. Sanitize or aggregate query samples before reports, exports,
  comments, or public artifacts; never expose sensitive query text or paths.
- Prompt-shaped wording is a candidate signal, not proof of AI Mode or another
  answer-engine surface unless the source explicitly supplies that dimension.
- GSC query rows are not conversation sessions. Do not invent antecedents for
  refinements such as “more”, “those”, or “yes, pricing”.
- Keep query, page, date range, country/device where relevant, clicks,
  impressions, CTR, and position attached to each evidence cluster.

## MCP Configuration

> `@anthropic/google-search-console-mcp` is internal/unreleased. If unavailable via npm, use the read-only CLI below or check with aidevops maintainer.

```json
{
  "mcpServers": {
    "google-search-console": {
      "command": "npx",
      "args": ["-y", "@anthropic/google-search-console-mcp"],
      "env": { "GOOGLE_APPLICATION_CREDENTIALS": "~/.config/aidevops/gsc-credentials.json" }
    }
  }
}
```

## CLI Without the MCP (read-only)

The `gsc` MCP is scoped to the `gsc` agent and can also submit or delete sitemaps. Build+, headless workers and runtimes without the MCP use `gsc-inspect-helper.sh`. It resolves the credentials in Setup, requests only the `webmasters.readonly` scope, sends `x-goog-user-project` for user ADC (`quota_project_id` or `GSC_QUOTA_PROJECT`), and passes the token to curl on stdin, never argv.

```bash
gsc-inspect-helper.sh sites                            # siteUrl, permissionLevel
gsc-inspect-helper.sh sitemaps sc-domain:example.com   # path, lastSubmitted, lastDownloaded, isPending, warnings, errors, contents
gsc-inspect-helper.sh inspect sc-domain:example.com https://example.com/ https://example.com/about
```

Each command prints one JSON object per line. `inspect` adds `verdict`, `coverageState`, `robotsTxtState`, `pageFetchState`, `googleCanonical`, `userCanonical`, `lastCrawlTime`, `crawledAs` and `referringUrls` to each `inspectionUrl`. A failed URL prints an `error` line, the remaining URLs continue, and the command exits 1. Missing credentials and API errors exit 1 with the reason on stderr. Search Analytics exports: `seo-export-gsc.sh` (`seo/data-export.md`).

## New Property Setup

Create, verify and sitemap-submit a domain property without a browser. Needs two scopes beyond read-only: `https://www.googleapis.com/auth/siteverification` and `https://www.googleapis.com/auth/webmasters`. The Site Verification API must be enabled on the Cloud project.

1. Request the TXT value: `POST https://www.googleapis.com/siteVerification/v1/token` with `{"site":{"type":"INET_DOMAIN","identifier":"example.com"},"verificationMethod":"DNS_TXT"}`.
2. Add that TXT record at the DNS host (registrar, Cloudflare API, etc.).
3. Verify: `POST .../siteVerification/v1/webResource?verificationMethod=DNS_TXT` with the same `site` body. The caller becomes owner.
4. Add the property: `PUT https://searchconsole.googleapis.com/webmasters/v3/sites/sc-domain%3Aexample.com` (204).
5. Submit the sitemap: `PUT .../sites/sc-domain%3Aexample.com/sitemaps/<url-encoded sitemap URL>` (204).

Helper (steps 1, 3, 4, 5; step 2 stays yours):

```bash
gsc-property-setup-helper.sh txt example.com            # prints the TXT value
gsc-property-setup-helper.sh complete example.com --sitemap https://example.com/sitemap.xml --owner you@example.com
```

Add `--dry-run` to print the planned calls without sending them. Tokens come from `gsc_adc_access_token <cred-file> <scopes>` in `gsc-auth-lib.sh`; read-only remains the default.

Add a human owner afterwards by re-posting the `webResource` verification (or `PUT .../siteVerification/v1/webResource/<id>`) with `"owners": ["you@example.com", "<service-account-email>"]`. Check with `GET .../webmasters/v3/sites`: expect `permissionLevel: siteOwner`.

## Bulk Property Setup

Adds service account to all GSC properties via Playwright. Requires `npm install playwright`, Chrome logged into Google, Owner access.

```javascript
import { chromium } from 'playwright';
const SERVICE_ACCOUNT = "your-service-account@project.iam.gserviceaccount.com";
// Chrome profile: macOS ~/Library/Application Support/Google/Chrome/Default
//                 Linux ~/.config/google-chrome/Default

async function main() {
    const browser = await chromium.launchPersistentContext(
        '/Users/USERNAME/Library/Application Support/Google/Chrome/Default',
        { headless: false, channel: 'chrome' }
    );
    const page = await browser.newPage();
    await page.goto("https://search.google.com/search-console", { waitUntil: 'networkidle' });
    await page.waitForTimeout(2000);
    const domains = [...new Set([...((await page.content()).matchAll(/sc-domain:([a-z0-9.-]+)/g))].map(m => m[1]))];
    console.log(`Found ${domains.length} properties`);
    for (const domain of domains) {
        try {
            await page.goto(`https://search.google.com/search-console/users?resource_id=sc-domain:${domain}`, { waitUntil: 'networkidle' });
            await page.waitForTimeout(400);
            const content = await page.content();
            if (content.includes("don't have access") || content.includes(SERVICE_ACCOUNT)) continue;
            await page.click('text=ADD USER');
            await page.waitForTimeout(400);
            await page.keyboard.type(SERVICE_ACCOUNT, { delay: 5 });
            await page.keyboard.press('Enter');
            await page.waitForTimeout(1000);
            console.log(`  Added ${domain}`);
        } catch (e) { console.error(`  Error ${domain}: ${e.message}`); }
    }
    await browser.close();
}
main().catch(console.error);
```

## Troubleshooting

- **Empty results `{}`**: Service account not added to any GSC properties — use Playwright script above
- **"No access to property"**: Service account needs Full or Owner role; domain must be verified in GSC
- **"credentials found … token request failed"**: ADC exists but cannot refresh; re-run `gcloud auth application-default login` (see session-control note in Setup)
- **Connection issues**: `ls -la ~/.config/aidevops/gsc-credentials.json` · `opencode mcp list`

<!-- AI-CONTEXT-END -->
