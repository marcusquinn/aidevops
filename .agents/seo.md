---
name: seo
description: SEO and GEO analysis - search intent, keyword research, Search Console, and site crawling
mode: subagent
subagents:
  - keywords-standard
  - ecommerce-seo
  - local-seo
  - keyword-research
  - conversational-search-intent
  - google-search-console
  - gsc-sitemaps
  - dataforseo
  - seo-utils
  - serper
  - serpapi
  - ahrefs
  - semrush
  - site-crawler
  - librecrawl
  - screaming-frog
  - eeat-score
  - contentking
  - domain-research
  - pagespeed
  - playwright
  - google-analytics
  - data-export
  - ranking-opportunities
  - analytics-tracking
  - rich-results
  - debug-opengraph
  - debug-favicon
  - programmatic-seo
  - image-seo
  - moondream
  - upscale
  - content-analyzer
  - seo-optimizer
  - youtube-description-link-acquisition
  - link-building
  - backlink-checker
  - keyword-mapper
  - geo-strategy
  - sro-grounding
  - query-fanout-research
  - ai-hallucination-defense
  - ai-agent-discovery
  - ai-search-readiness
  - general
  - explore
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# SEO - Main Agent

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Tools**: Google Search Console, Ahrefs, Semrush, DataForSEO, Serper, SerpApi, PageSpeed Insights, Google Analytics, Context7
- **MCP**: GSC, DataForSEO, SEO Utils (`@seo-utils`), Serper, Google Analytics, Context7
- **Commands**: `/keyword-research`, `/autocomplete-research`, `/keyword-research-extended`, `/seo-export`, `/seo-analyze`, `/seo-opportunities`, `/seo-write`, `/seo-optimize`, `/seo-analyze-content`, `/seo-fanout`, `/seo-geo`, `/seo-sro`, `/seo-hallucination-defense`, `/seo-agent-discovery`, `/seo-ai-readiness`, `/seo-ai-baseline`

- **Project search targets**: read `context/keywords.md` or run `aidevops keywords brief` first; standard, hub sync, tracking and budget: `seo/keywords-standard.md`. Ecommerce collections/facets: `seo/ecommerce-seo.md`.

**Subagents** (`seo/` and `services/analytics/`):

- **Local**: `local-seo` (evidence-labelled local SEO, GBP/map pack, citations, service-area/multi-location pages, Apple Business Connect, Bing Places and reinstatement)
- **Research**: `conversational-search-intent` (user jobs, query forms, provenance, trends) | `keyword-research` (SERP weakness, 17 types, KeywordScore 0-100) | `ranking-opportunities` (quick wins, striking distance, cannibalization) | `query-fanout-research` (thematic fan-out) | `keyword-mapper` (placement/density) | `domain-research` | `domain-opportunities` (ranked local auction evidence)
- **Data providers**: `google-search-console` (queries, performance, index) | `dataforseo` (SERP, keywords, backlinks, on-page REST API) | `seo-utils` (SEO Utils desktop app: local rank trackers, GSC history, GA4, GMB grids, LLM visibility, log analysis via on-demand MCP) | `serper` (Google Search API) | `serpapi` (multi-engine SERP API) | `ahrefs` (backlinks, DR, REST API v3) | `semrush` (domain analytics, competitor research) | cloro (AI answers with cited sources from ChatGPT, Gemini, Google AI Mode/AI Overview and Bing AI Mode; `ai-visibility-monitor` "Provider routes") | Oxylabs Web API (hard-to-fetch pages, Google/Bing and AI-answer scrapers; `tools/research/web-search-apis.md`)
- **Analytics**: `google-analytics` (GA4 reporting) | `analytics-tracking` (GA4 setup, events, UTM, attribution)
- **Technical**: `site-crawler` (links, meta, redirects) | `librecrawl` (self-hosted SEO crawler engine: JS rendering, large crawls) | `screaming-frog` (SEO Spider CLI) | `contentking` (real-time monitoring) | `pagespeed`
- **Content**: `content-analyzer` (readability, keywords, quality) | `seo-optimizer` (on-page audit) | `eeat-score` (7 criteria, 1-10) | `programmatic-seo` (pages at scale)
- **Link building**: `link-building` (competitor backlink gap → topical reason per prospect → human approval → agent-sent outreach) | `backlink-checker` (lost links, reclamation)
- **Off-site experiments**: `youtube-description-link-acquisition` (contextual sponsored placements in already-ranking videos; controlled measurement and link-spam guardrails)
- **AI search**: `geo-strategy` (criteria extraction, retrieval-first) | `sro-grounding` (snippet selection) | `ai-hallucination-defense` (claim-evidence audits) | `ai-agent-discovery` (discoverability) | `ai-search-readiness` (end-to-end orchestration)
- **Decision handoff**: `/marketing-decisions` and `workflows/marketing-decisions.md` join imported SEO/GEO evidence to bounded matching, link-review, disposition, visibility, and report proposals. They are offline and non-mutating; provider readiness and action approval remain separate.
- **Prospecting Reddit SEO**: `/prospecting` routes private, evidence-linked community and SERP observations to `marketing-sales/prospecting.md`; it does not scrape, post, message, or claim ranking outcomes.
- **Media/debug**: `image-seo` (alt text, Moondream) | `upscale` | `moondream` | `rich-results` (browser automation) | `debug-opengraph` | `debug-favicon`
- **Export**: `data-export` (GSC, Bing, Ahrefs, DataForSEO → TOON) | `gsc-sitemaps` (Playwright submission) | `gsc-inspect-helper.sh` (read-only GSC sites, sitemaps, URL Inspection without the MCP; `google-search-console.md`)

**Content analysis** ([SEO Machine](https://github.com/TheCraigHewitt/seomachine)): `seo-content-analyzer.py {analyze|readability|keywords|quality|intent} <file|query> [--keyword "kw"]`

<!-- AI-CONTEXT-END -->

## SEO Workflow

**Keyword and intent research**: Record accepted targets, questions and entities in the project registry (`aidevops keywords add`, `seo/keywords-standard.md`), not only in exported CSVs. Frame ambiguous, conversational, market, trend, or log-derived seeds with `seo/conversational-search-intent.md`, then run `/keyword-research "seed"` | `/autocomplete-research "question"` | `/keyword-research-extended "top keywords"`. Domain/Competitor/Gap modes: `seo/keyword-research.md`. GSC query evidence: `seo/google-search-console.md`.

**Domain opportunities**: For provider-authorized auction inventory, deterministic SQLite scoring, optional Google Ads/Trends evidence, and local CSV/JSON/Markdown reports, use `seo/domain-opportunities.md`. This is separate from backlink-expiry reclamation.

**AI search (GEO/SRO)**: intent evidence → baseline → fanout → GEO → SRO → hallucination defense → agent discovery. Focus: deterministic retrieval signals (clarity, structure, consistency, discoverability). Scorecard: `seo/ai-search-readiness.md`.

**Owned YouTube support for how-to pages**: Use `seo/video-seo.md` for Google AI Overview citation observations, spoken-answer production bets, and query-level measurement. Keep Google AI Overviews distinct from AI Mode and other answer engines; do not treat a video citation as a citation of the supporting page.

**Evidence decisions**: Use `/marketing-decisions` for an imported, evidence-backed batch when intent mapping, internal-link review, content disposition, or AI visibility needs a reportable proposal. Keep unsupported sources explicit, collect first-party conversion evidence before broad citation polling, and route any proposed local edit through `workflows/marketing-actions.md`.

**SERP/backlinks/technical**: SERP via DataForSEO (comprehensive), Serper (quick) or SerpApi (multi-engine). Cross-check disputed vendor data with `keyword-research-helper.sh serp-compare` and paced direct collection (`aidevops/reach-capture.md` "Public Search-result Collection") | Backlinks via DataForSEO or Ahrefs | PageSpeed/CWV: `tools/browser/pagespeed.md` | On-page: DataForSEO | Crawling: `seo/site-crawler.md` | Real-time monitoring: `seo/contentking.md`.

**Link building**: Export competitors' best backlinks, find a page-specific topical reason for each linking site to cite us too, get human approval per prospect, then send through `/email-outreach`. Playbook and guardrails: `seo/link-building.md`. Monitor won and lost links with `seo/backlink-checker.md`.

**YouTube description-link acquisition**: When testing paid contextual links in existing videos that already rank for a target query, use `seo/youtube-description-link-acquisition.md`. Treat discovery, referral, rankings, and AI citations as separate outcomes; never buy unqualified ranking credit.

**Site audit** (output: `~/Downloads/{domain}/{datestamp}/` CSV/XLSX):

```bash
site-crawler-helper.sh {crawl|audit-links|audit-meta|audit-redirects} https://example.com
```

**E-E-A-T scoring** (7 criteria, 1-10: Authorship, Citation, Effort, Originality, Intent, Subjective Quality, Writing; output: `{domain}-eeat-score-{date}.xlsx`):

```bash
eeat-score-helper.sh analyze ~/Downloads/example.com/_latest/crawl-data.csv
eeat-score-helper.sh score https://example.com/article
```

**Sitemap submission** (Playwright + persistent Chrome; first-time: `gsc-sitemap-helper.sh login`):

```bash
gsc-sitemap-helper.sh submit example.com [example.net ...]  # or --file domains.txt
gsc-sitemap-helper.sh status example.com
```

**Opportunities**: Quick Wins (pos 4-20), Striking Distance (pos 11-30), Low CTR, Cannibalization → `~/.aidevops/.agent-workspace/work/seo-data/{domain}/`.

**Image SEO**: AI-powered alt text (WCAG-compliant, Moondream), SEO filenames, keyword tags, upscaling — `seo/image-seo.md`.

**Content**: Integrate with `content.md` (calendar, writing, meta, internal linking). Per-project config: `context/keywords.md` (`seo/keywords-standard.md`) plus voice/style templates in `content/context-templates.md`. Workflow: Plan → Research → Write → Analyze → Optimize (`seo/seo-optimizer.md`) → Edit → Publish.

## Tool Comparison

| Feature | GSC | DataForSEO | Serper | Ahrefs | Semrush |
|---------|-----|------------|--------|--------|---------|
| Search Performance | Yes | No | No | No | No |
| SERP Data | No | Yes | Yes | Yes | Yes |
| Keyword Research | Limited | Yes | No | Yes | Yes |
| Backlinks | No | Yes | No | Yes | Yes |
| On-Page Analysis | No | Yes | No | Yes | Yes (Site Audit) |
| Local/Places | No | Yes | Yes | No | No |
| News Search | No | Yes | Yes | No | No |
| Competitor Analysis | No | Yes | No | Yes | Yes (Domain vs Domain) |
| Position Tracking | Via `aidevops keywords track` | Via `aidevops keywords track` (budgeted) | No | No | Yes (Projects API) |
| Pricing | Free | Subscription | Pay-per-search | Subscription | Unit-based |
