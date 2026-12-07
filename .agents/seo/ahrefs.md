---
description: Ahrefs SEO data via REST API (no MCP needed)
mode: subagent
tools:
  read: true
  bash: true
  grep: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Ahrefs SEO Integration

<!-- AI-CONTEXT-START -->
- **API**: `https://api.ahrefs.com/v3/` | [Docs](https://docs.ahrefs.com/en/api/docs/introduction)
- **Auth**: `AHREFS_API_KEY` in `~/.config/aidevops/credentials.sh`
- **Setup**: `AHREFS_AUTH=(-H "Authorization: Bearer $AHREFS_API_KEY" -H "Accept: application/json")`
- **Workflow**: Fetch saved keyword lists and workspace usage first (both free, 0 API units), then call `keywords-explorer/overview` for that list rather than re-researching seeds.
<!-- AI-CONTEXT-END -->

## Common Parameters

| Param | Description | Values |
|-------|-------------|--------|
| `target` | Domain/URL | `example.com` |
| `date` | Snapshot | `YYYY-MM-DD` |
| `mode` | Scope | `domain`, `prefix`, `exact` |
| `select` | Fields | `keyword,volume,traffic` |
| `country` | Country | `us`, `gb`, etc. |

## Site Explorer

All require `date=$TODAY` and `select`.

### Domain Rating & Metrics

```bash
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/site-explorer/domain-rating?target=example.com&date=$TODAY"
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/site-explorer/metrics?target=example.com&mode=domain&date=$TODAY"
```

### Backlinks & Referring Domains

```bash
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/site-explorer/all-backlinks?target=example.com&mode=domain&date=$TODAY&limit=50&select=url_from,ahrefs_rank,anchor"
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/site-explorer/refdomains?target=example.com&mode=domain&date=$TODAY&limit=50&select=domain,domain_rating,backlinks"
```

### Organic Keywords & Top Pages

```bash
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/site-explorer/organic-keywords?target=example.com&mode=domain&country=us&date=$TODAY&limit=50&select=keyword,position,volume,traffic"
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/site-explorer/top-pages?target=example.com&mode=domain&country=us&date=$TODAY&limit=50&select=url,sum_traffic,keywords"
```

## Management: Saved Keyword Lists

`GET /v3/management/keyword-lists` is free (0 API units; [reference](https://docs.ahrefs.com/en/api/reference/management/get-keyword-lists)).

| Param | Description | Values |
|-------|-------------|--------|
| `name` | Exact list name (case-sensitive) | `My List` |
| `keyword_list_id` | Specific list ID | `123456` |
| `owned_by` | Owner email filter | `user@example.com` |
| `access` | Visibility filter | `private`, `shared` |

Response fields: `.keyword_lists[] | {name, keyword_list_id, keyword_count, keywords[], location, countries[], access, owned_by, folder_id}`.

```bash
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/management/keyword-lists" \
  | jq '.keyword_lists[] | {name, keyword_list_id, keyword_count, keywords, location, countries, access, owned_by, folder_id}'
```

## Keywords Explorer

Pass `keywords=<comma list>` (or `keyword_list_id=<id>` from Management). For long lists, use `curl -G --data-urlencode "keywords@file.txt"`.

### Overview & Matching Terms

```bash
# Keyword overview metrics (inline list; or pass --data-urlencode "keyword_list_id=123456")
curl -s -G "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/keywords-explorer/overview" \
  --data-urlencode "keywords=k1,k2" \
  --data-urlencode "country=us" \
  --data-urlencode "select=keyword,volume,difficulty,cpc,traffic_potential,parent_topic,global_volume"

# Keyword overview metrics for long lists from a comma-separated file
curl -s -G "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/keywords-explorer/overview" \
  --data-urlencode "keywords@file.txt" \
  --data-urlencode "country=us" \
  --data-urlencode "select=keyword,volume,difficulty,cpc,traffic_potential,parent_topic,global_volume"

# Matching terms (keyword ideas)
curl -s -G "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/keywords-explorer/matching-terms" \
  --data-urlencode "keywords=seed" \
  --data-urlencode "country=us" \
  --data-urlencode "limit=50" \
  --data-urlencode "order_by=volume:desc" \
  --data-urlencode "select=keyword,volume,difficulty,cpc,traffic_potential,parent_topic"
```

## SERP Overview

The `type` array exposes SERP features including `ai_overview`, `local_pack`, `question`, and `organic`.

```bash
curl -s -G "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/serp-overview/serp-overview" \
  --data-urlencode "keyword=seed" \
  --data-urlencode "country=us" \
  --data-urlencode "top_positions=10" \
  --data-urlencode "select=position,url,title,domain_rating,traffic,keywords,type"
```

## Subscription Info: Limits & Usage

`GET /v3/subscription-info/limits-and-usage` is free (0 API units); check workspace budget before running a research batch.

```bash
curl -s "${AHREFS_AUTH[@]}" "https://api.ahrefs.com/v3/subscription-info/limits-and-usage" \
  | jq '.limits_and_usage | {units_limit_workspace, units_usage_workspace}'
```
