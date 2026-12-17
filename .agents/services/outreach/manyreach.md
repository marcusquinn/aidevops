---
description: ManyReach cold outreach platform — senders, campaigns, prospects, sequences, and stats via API v2
mode: subagent
tools:
  read: true
  bash: true
  grep: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# ManyReach

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Script**: `scripts/manyreach-helper.sh [command] [subcommand] [options]`
- **API base**: `https://api.manyreach.com/api/v2` (schema: `https://api.manyreach.com/swagger/docs/v2`)
- **Authentication**: `X-API-Key` header (passed via `curl -K -` stdin config; never in `curl` argv or output)
- **Credential**: `MANYREACH_API_KEY` — set via `aidevops secret set MANYREACH_API_KEY`
- **Docs**: https://docs.manyreach.com
- **Strategy context**: `services/outreach/cold-outreach.md`
- **Verify connectivity**: `scripts/manyreach-helper.sh status` (read-only `GET /api/v2/senders?page=1&limit=1`)

## Core Commands

### Senders (`mailboxes` accepted as compatibility alias)

- `manyreach-helper.sh senders list [--page N] [--limit N] [--starting-after ID] [--folder F] [--status error|blacklisted] [--warmup true|false] [--search Q]`
- `manyreach-helper.sh senders get <sender_id>` — status, warmup toggle, `warmupDailyLimit`, `dailyLimit`
- `manyreach-helper.sh senders warmup-stats <sender_id> [--date-start YYYY-MM-DD] [--date-end YYYY-MM-DD]`
- `manyreach-helper.sh senders campaign-stats <sender_id> [--date-start YYYY-MM-DD] [--date-end YYYY-MM-DD]`

### Campaigns

- `manyreach-helper.sh campaigns list [--page N] [--limit N] [--starting-after ID] [--status running|paused|draft] [--include-archived]`
- `manyreach-helper.sh campaigns get <campaign_id>`
- `manyreach-helper.sh campaigns create --name "Q2 Outreach" [--from-email sender@yourdomain.com] [--subject S] [--body B]` (creates draft)
- `manyreach-helper.sh campaigns pause <campaign_id>` (`POST /campaigns/{id}/pause`)
- `manyreach-helper.sh campaigns start <campaign_id>` (`POST /campaigns/{id}/start`; `resume` accepted as alias)
- `manyreach-helper.sh campaigns delete <campaign_id>` (`DELETE /campaigns/{id}`)
- `manyreach-helper.sh stats campaign <campaign_id> [--date-start YYYY-MM-DD] [--date-end YYYY-MM-DD] [--refresh]`

### Prospects (`leads` accepted as compatibility alias)

- `manyreach-helper.sh prospects list [--campaign <campaign_id>] [--page N] [--limit N] [--starting-after ID] [--email E] [--status S] [--search Q]`
- `manyreach-helper.sh prospects get <prospect_id> [--campaign <campaign_id>]`
- `manyreach-helper.sh prospects unsubscribe <prospect_id> [--campaign <campaign_id>]` (`PATCH` `sendingStatus=Unsub`, `sendingActive=false`)
- `manyreach-helper.sh prospects import --file prospects.csv [--campaign <campaign_id>] [--list <list_id>] [--add-only-if-new]` (`POST /prospects/bulk`)

Add a single prospect:

```bash
manyreach-helper.sh prospects add \
  --campaign <campaign_id> \
  --email prospect@company.com \
  --first-name Jane \
  --last-name Smith \
  --company "Acme Corp"
```

### Sequences & Follow-ups

- `manyreach-helper.sh sequences list --campaign <campaign_id>` (`GET /campaigns/{id}/sequences`)
- `manyreach-helper.sh sequences followups <sequence_id>` (`GET /sequences/{id}/followups`; `get` accepted as alias)

```bash
manyreach-helper.sh sequences add-step \
  --sequence <sequence_id> \
  --subject "Following up on my last email" \
  --body "Hi {{first_name}}, just wanted to check in..." \
  --delay-days 3
```

All commands accept `--json` for raw API v2 output (paginated responses use `.items[]` and `.pagination`, e.g. `campaigns list --json | jq '.items[].campaignId'`).

## Operational Notes

### Sending Limits & Rate Limits

- Per-sender daily caps: inspect `senders get <id>` for `dailyLimit`, `warmup`, and `warmupDailyLimit`. Warmup ramp and hard cap (100/day): see `services/outreach/cold-outreach.md`.
- API v2 rate limits: 60 RPM standard (300 RPM elevated tiers), per organization. HTTP 429 includes `Retry-After`; wait before retrying.

### Personalisation & Replies

- Merge tags in subject/body: `{{first_name}}`, `{{last_name}}`, `{{company}}`, `{{email}}` plus `custom1`–`custom20`.
- Auto-stops sequences on reply. Classify replies (positive, neutral, objection, unsubscribe), route positive replies to a human owner, and feed objections back into copy.

### Compliance & CSV Import

- Include physical postal address and one-click unsubscribe in every campaign; honor opt-outs immediately via `prospects unsubscribe <prospect_id>`.
- EU/UK contacts require documented legitimate interest before sending.
- CSV import converts rows to ManyReach v2 JSON (`POST /api/v2/prospects/bulk`). Minimum column: `email`; optional columns include `first_name`/`firstName`, `last_name`/`lastName`, `company`, `website`, `phone`, `industry`, `city`, `state`, `country`, `job_position`, `custom1`–`custom20`.

<!-- AI-CONTEXT-END -->

For platform selection, warmup strategy, and compliance baseline: `services/outreach/cold-outreach.md`.
