---
description: Run browser tool benchmarks to compare performance across all installed tools
mode: subagent
tools:
  read: true
  write: true
  edit: true
  bash: true
  glob: true
  grep: true
  task: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Browser Tool Benchmarking Agent

Runs standardised benchmarks across all browser automation tools and updates `browser-automation.md` with results. Scripts in `browser-benchmark-scripts.md`.

```bash
/browser-benchmark              # Run all benchmarks
/browser-benchmark playwright   # Run specific tool only
/browser-benchmark --test navigate
/browser-benchmark --update-docs
```

## Test Matrix

Target: `https://the-internet.herokuapp.com`. 3 runs per tool, report median. Network variance ~0.2-0.5s.

| Test | Measures |
|------|----------|
| Navigate + Screenshot | Cold page load + render capture |
| Form Fill (4 fields) | Input interaction + submit + navigation |
| Data Extraction (5 rows) | DOM query + structured data return |
| Multi-step (click + nav) | Sequential interaction + URL change |
| Reliability (3 runs) | Variance across repeated Navigate runs |

## Tool Coverage

Stagehand is not recommended; it is available only when the user explicitly asks to try it. These benchmark results are historical evidence, not routing guidance (maintainer decision 2026-11-11; #32446).

| Tool | Scope | Setup |
|------|-------|-------|
| Playwright | Full | `npm init -y && npm i playwright` in `~/.aidevops/playwright-bench/` |
| dev-browser 0.2 (historical) | Full | Archived client scripts only; current v1 uses `dev-browser-helper.sh setup` then `dev-browser --headless run FILE` with the Puppeteer API |
| agent-browser | Full | `agent-browser-helper.sh setup` (first run slower — discard or note) |
| Crawl4AI | Navigate + extract only | `python3 -m venv ~/.aidevops/crawl4ai-venv && pip install crawl4ai` |
| Stagehand v3 (historical script) | Full (AI-dependent latency) | Existing `bench-stagehand.mjs` targets the older SDK; keep its result separate from v4. |
| Stagehand v4.1.0 | Opt-in isolated local browser; AI extraction needs explicit model/key | `bash .agents/scripts/stagehand-v4-helper.sh setup`; a deterministic like-for-like page-extraction comparison is below; the full test matrix is not yet run on v4. |
| Blood Browser `0.1.14` (opt-in candidate) | Extraction CLI + Playwright `executablePath` drop-in; not visual QA | `aidevops blood-browser setup` (host) or `setup --sandbox docker` (pinned image for public pages); see below and the dated [Blood Browser v0.1.14 vs Playwright Chromium benchmark](../../../todo/research/2027-01-01-blood-browser-v0.1.14-benchmark.md) (2027-01-01) |
| Playwriter (legacy, not recommended) | Full | Retained only for historical comparison; skip unless explicitly benchmarking an existing setup |

### Blood Browser opt-in candidate

Benchmark only when explicitly requested; it never replaces the Playwright
default. Run two workloads and keep them separate:

- **Light extraction:** the same URL list via `aidevops blood-browser render URL... --outputs markdown,text -j 4 --block image,font,media --timings` vs sequential Playwright `chromium-headless-shell`. Use `--sandbox docker` for any third-party page; loopback fixtures run on the host.
- **JS-heavy SPA / E2E:** the same Playwright suite launched with `executablePath`, `args` and `env` from `aidevops blood-browser path --json` vs stock Chromium. Keep `workers` identical.

Report wall time, peak RSS and process count (e.g. `/usr/bin/time -v` or
`ps` sampling), plus **extraction parity**: per-URL text/markdown equality
or row counts against Playwright, and the pass/fail set per test. A faster run
with missing content is a failure. JIT is off by default; Linux x86-64 JIT
results need `--jit` with `--sandbox docker` or `CI=true` on a disposable runner
and must be labelled as such. Apple silicon has no JS JIT.

Recorded results: see "Blood Browser v0.1.14 vs Playwright Chromium (2027-01-01)"
below. On streamed SSR routes use `--wait-until settled --settle-ms 8000` or more.

## Running Benchmarks

The existing Stagehand script is v3-only. Do not run it against the isolated v4
project or report its historical measurements as v4. The v4 route has a verified
local-browser smoke test, narrow billed AI extraction probes and one
deterministic like-for-like page-extraction comparison; none is a run of the
full benchmark matrix.

### Blood Browser v0.1.14 vs Playwright Chromium (2027-01-01)

Full project-anonymised results across macOS arm64 and Linux x86-64 (AVX2) live in [todo/research/2027-01-01-blood-browser-v0.1.14-benchmark.md](../../../todo/research/2027-01-01-blood-browser-v0.1.14-benchmark.md). Summary: Blood Browser `0.1.14` has a `17.3x–20.3x` smaller container image (`148–200 MB` vs `3.01–3.85 GB`) and `3x–8.8x` lower peak RAM, and is `2.67x–12.5x` faster on light JS extraction, but is `~1.5x` slower in wall time (`1.48x` macOS arm64 B2 wall time / `2.46x` on summed durations of the 19 common tests; `1.52x` Linux x86-64 L3) on React/Next.js hydration (Linux `BLOOD_JS_JIT=1` does not accelerate framework code), requires `--wait-until settled` on streamed SSR routes, and missed `23–27%` of visible text on 2 of 6 complex CMS sites. Keep Playwright/Chromium as the default; see [blood-browser.md](blood-browser.md) for usage boundaries.

### Stagehand v4 deterministic page extraction vs Playwright (2026-09-27)

This comparison asks whether Stagehand v4.1.0 is more efficient than plain
Playwright for **deterministic** multi-page content extraction. It used no AI
calls and no model spend. Method:

- five public award-programme pages from five different sites (events, winners,
  about and programme pages);
- three rounds, with engine order alternating each round so neither engine
  always benefits from warm DNS or CDN caches;
- a fresh headless Chromium per engine per round: Playwright `chromium.launch`,
  and for Stagehand the same local browser attached through
  `await Stagehand.create({ browser })`;
- identical steps for every visit: `goto` with `domcontentloaded`, a bounded
  `networkidle` wait, then one identical in-page payload collecting text length,
  links, images, headings and title.

| Metric (median of 3) | Playwright | Stagehand v4.1.0 |
|----------------------|-----------:|-----------------:|
| Launch (plus attach) | **72 ms** | 692 ms |
| Summed per-page totals, 5 pages | **9.95 s** | 10.35 s |
| Content parity (text length, link count per page) | 15/15 visits | 15/15 visits, identical to Playwright |
| Failed visits | 0 | 0 |

Per-page medians favoured different engines on different pages (Stagehand was
faster on two, Playwright on three). The consistent differences were the
~620 ms extra launch/attach cost and ~1 ms extra evaluate overhead per page.
Stagehand adds no deterministic extraction capability over the page object it
wraps, so it is about 4% slower here with identical output.

Keep Playwright as the default for exhaustive deterministic extraction (for
example winner and finalist lists), where the AI probes above also showed
latency and accuracy risk. Stagehand is not recommended; only use it when the user explicitly asks to try it. Single environment (one macOS workstation and network),
public pages only; the v3 table is not comparable.

### Stagehand v4 public-page probe (2026-09-26; not a full benchmark)

On the public `https://example.com` page, one isolated Stagehand v4.1.0 browser
run returned `Example Domain` from `page.locator('h1').textContent()` in 9 ms
**after navigation**. A separate direct OpenCode CLI inference over a short
excerpt of that page's accessibility snapshot returned `{"heading":"Example Domain"}`. Its bounded
process ran for 19.5 s and reported $0 in provider cost (27,755 total tokens,
including 27,648 input tokens). These are single observations, not medians;
the CLI's large ambient prompt makes its duration
unsuitable as a Stagehand inference-latency estimate.

Two attempts to route this free model through Stagehand's client-side `generate`
callback timed out at 90 s and 120 s, respectively. A standalone Node child
process invoking the same OpenCode CLI also timed out at 60 s, while the direct
CLI call succeeded. This **free-tier callback path** is not verified and the attempted
calls have no terminal cost receipts. No inference cache/recovery result or
Stagehand AI success rate can be inferred from these failed attempts. An
authenticated Playwriter lane was not exercised: no selected existing tab or
profile-consent boundary was established. Keep Playwright as the deterministic
default and Playwriter as explicit-only legacy. Do not compare this probe to
the v3 benchmark table.

A follow-up client-side `generate` probe through the installed OpenCode SDK
reached the provider but returned HTTP 403 `FreeTierError`: the free tier is
restricted to use within OpenCode. A separate direct SDK prompt without the
Stagehand callback succeeded, but that does **not** authorize using the free
tier as an embedded model provider. Do not work around this restriction or
count the denied callback as an inference result. The later paid NanoGPT probe
below used the authorized provider instead; it did not bypass the free-tier rule.

### Stagehand v4 NanoGPT public-page AI extraction (2026-09-27; partial comparison)

The reviewed opt-in **offline** harness is
`STAGEHAND_PROBE_MAX_USD=0.05 bash .agents/scripts/stagehand-v4-helper.sh probe offline two-call`.
Run `bash .agents/scripts/tests/test-stagehand-v4-route.sh` for missing-cap,
over-projection, malformed-format, HTTP 403, excess-request and timeout
fixtures. Its JSON receipt uses synthetic token/cost values and null timings:
it does **not** navigate, contact NanoGPT, or measure extraction. `probe live`
is deliberately disabled. The isolated Stagehand project and the configured
OpenCode NanoGPT SDK transport are not installed/verified in this worker
worktree; the historical input/output prices are not a proof of a worst-case
USD ceiling including retries, billing increments and provider overhead.
Neither a 150 s process timeout nor a post-call provider receipt is a hard
spend cap. Do not export credentials to work around this fuse or run the
existing OpenAI `run-example` as a fallback. The live acceptance criterion
remains open pending a verified pre-inference provider-enforced ceiling (or a
trusted bounded transport), current SDK response exports and separate trusted
billing authorization; the offline harness is not a live benchmark.

With the operator's NanoGPT credential already configured in OpenCode (no key
exported or logged), a local Stagehand v4.1.0 browser used a client-side
`generate` callback through the OpenCode SDK. The explicit model was
`nano-gpt/openai/gpt-4o-mini` (provider metadata: $0.15/million input tokens,
$0.60/million output tokens). The callback capped requests at three and each
serialized input at 200,000 characters; the bounded process had a 150 s limit.
The earlier $2 test cap remained in force despite the larger account credit.
This is a probe, not a persistent provider integration or a provider-enforced
spend limit.

All three **corrected** runs on `https://example.com` returned `Example Domain`
from both the deterministic `h1` locator and Stagehand's structured AI
`extract('Extract the heading of this page', ...)`. Each extraction needed two
model calls. Timings exclude page navigation; usage/cost below is the OpenCode
provider's reported sum for those two calls, not an independent account bill.

| Corrected run | Locator after navigation | Stagehand extract after navigation | Model input/output tokens | Reported model cost |
|---------------|--------------------------|-----------------------------------|---------------------------|---------------------|
| 1 | 8 ms | 14,307 ms | 395 / 27 | $0.003954 |
| 2 | 8 ms | 10,021 ms | 399 / 27 | $0.003954 |
| 3 | 10 ms | 12,978 ms | 655 / 27 | $0.003974 |
| **Median** | **8 ms** | **12,978 ms** | — | **$0.003954** |

The three successful extractions total $0.011882 reported model cost. A
separate NanoGPT transport smoke call cost $0.003822. Two earlier callback
attempts failed before producing a Stagehand result: the first returned text
instead of the SDK-required `json_schema`/`structuredContent`; the second
returned fenced JSON and required fence normalization. One of those failures
did not print a terminal cost receipt. A third diagnostic run succeeded at
inference but hit an overly strict one-request guard before extraction
completed ($0.001956 reported). Do not present the successful 3/3 as an
unqualified success rate across all attempts, or report an exact aggregate
provider bill from these partial receipts.

This single stable public page tests heading extraction only. OpenCode's
ambient prompt and caching affect measured model cost and latency; no v4
act/observe, multi-step workflow, alternate model, or authenticated existing
tab was compared. The `h1` locator remains much faster for known structure.
Keep Playwright as the default; Stagehand is not recommended and is available only when the user explicitly asks to try it,
and do not promote Playwriter beyond explicit legacy compatibility. A
selected existing tab plus consent-safe profile isolation is still needed to
evaluate the *existing-tab* lane; the isolated authenticated case is below.

### Stagehand v4 NanoGPT isolated authenticated probe (2026-09-27; not a benchmark)

With explicit operator consent for the private page and a $2 test ceiling,
three fresh, separate **headless Brave** contexts logged into an authenticated
dashboard using scoped injected secrets, then compared `main h1` with a v4.1.0
structured `extract` result. The site, heading text, credentials, browser
profile and model prompts are not retained in this document. No user-owned
browser profile was attached; only the required login submission was performed.
The one-shot script was removed after use. NanoGPT's OpenAI-compatible API was
called by a v4 client-side `generate` callback (not OAuth-pool tokens); the
explicit model was `openai/gpt-4o-mini`. Each run allowed up to three calls,
200,000 serialized input characters in total, 512 output tokens per call,
and a 155 s process budget. This is a client-side usage bound, **not** a
provider-enforced $2 limit. Catalog prices were $0.15/million input and
$0.60/million output tokens at test time.

| Run | DOM heading match | Locator after login | AI extract after login | Model input/output tokens | Catalog-price estimate |
|-----|-------------------|--------------------|------------------------|---------------------------|------------------------|
| 1 | No | 12 ms | 2,843 ms | 581 / 31 | $0.000106 |
| 2 | No, even after case/whitespace normalization | 11 ms | 3,427 ms | 581 / 33 | $0.000107 |
| 3 | Yes | 9 ms | 2,764 ms | 1,290 / 21 | $0.000206 |

All three extractions returned structured data and used two model calls each,
but only **1/3 matched** the contemporaneous DOM heading. The AI text on the
second run did not match any `h1`. In the matching run both model requests
included the DOM heading; the serialized requests were ~5,908 characters,
versus ~3,078 on each mismatch. This suggests snapshot/timing differences,
but does not establish a root cause. Extract timing excludes login/navigation;
the three catalog-price estimates total **$0.000419**, not an independently
verified provider bill. Together with the public-page result, this supports
keeping deterministic Playwright as default, not promoting a success-rate or broad v4 benchmark claim. Stagehand is not recommended and is available only when the user explicitly asks to try it.

```bash
cd ~/.aidevops/.agent-workspace/work/browser-bench/
node bench-playwright.mjs | tee results-playwright.json
bash bench-agent-browser.sh | tee results-agent-browser.txt
source ~/.aidevops/crawl4ai-venv/bin/activate && python bench-crawl4ai.py | tee results-crawl4ai.json
OPENAI_API_KEY=... node bench-stagehand.mjs | tee results-stagehand.json
# dev-browser: archived 0.2 script only; port to the v1 Puppeteer API before rerunning (see dev-browser.md)
```

## Updating Documentation

Update the Performance Benchmarks table in `browser-automation.md`:

1. Median of 3 runs per test; bold fastest time per row; label the Stagehand SDK major version
2. Update "Key insight" section if relative performance changed
3. Record environment, model/token spend, cache hits and failures; request explicit model-billing consent before running AI benchmarks

## Adding New Tools

1. Add benchmark script per patterns in `browser-benchmark-scripts.md`
2. Add tool to Tool Coverage table; run full suite
3. Update `browser-automation.md` tables (Performance, Feature Matrix, Parallel, Extensions)
