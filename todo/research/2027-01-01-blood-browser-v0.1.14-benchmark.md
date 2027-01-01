<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2027 Marcus Quinn -->

# Blood Browser v0.1.14 vs Playwright Chromium Benchmark (2027-01-01)

Dated, version-pinned, project-anonymised benchmark evaluation comparing **Blood Browser `0.1.14`** against **Playwright Chromium (`1.61.1`, `chromium_headless_shell-1228`)** across macOS arm64 and Linux x86-64 hosts.

This note preserves a clean baseline for re-evaluating later Blood Browser releases (`0.2.x` / `1.0`) or comparing browser engines across developer workstations and Linux CI runners without re-running the full matrix or re-discovering the same parity and JIT caveats.

Related issues: `#43941` / `#43942` (opt-in Blood Browser integration), `#43952` (capability gap tracking), `#43954` (this benchmark record).

## Tested Versions & Environments

- **Blood Browser:** `@context-dot-dev/blood-browser@0.1.14` (native binary + `ghcr.io/context-dot-dev/blood-browser:latest` digest `sha256:12343a44e5bd7d149901e3797134084972164f31de98d83e900031ed81216e79`)
- **Playwright Chromium:** `@playwright/test@1.61.1` / `playwright-core@1.61.1` (`chromium-1228`, `chromium_headless_shell-1228`, `mcr.microsoft.com/playwright:v1.61.1-noble`)
- **Host A (macOS arm64):** Apple Silicon macOS, Node `24.22.0`, Docker `29.8.2`
- **Host B (Linux x86-64):** Ubuntu (Linux `6.8`), AMD Ryzen 9 3900 (12-core, AVX2), Docker `29.8.1`, Node `24.22.2` (containers capped at `--cpus=2 --memory=2g`)

## 1. Disk & Container Footprint

| Artifact | Blood Browser `0.1.14` | Chromium / Playwright | Ratio |
|---|---:|---:|---:|
| Local binary / browser cache (macOS arm64) | `25 MB` | `192 MB` (`chromium_headless_shell`) / `344 MB` (`chromium`) / `536 MB` combined | `7.7x–21.4x` smaller |
| Container image (linux/arm64) | `148 MB` | `3.01 GB` (Browserless Chromium `v2.54.1`) | `20.3x` smaller |
| Container image (linux/amd64) | `200 MB` | `3.45 GB` (`playwright:v1.61.1-noble`) / `3.85 GB` (Browserless) | `17.3x–19.3x` smaller |
| Idle resident memory (`doctor`) | `19.2 MiB` (macOS arm64) / `9.4 MiB` (Linux x86-64) | — | — |

## 2. Scraping & DOM Workloads (macOS arm64 + Hardened Docker)

### Isolation Methodology

All third-party public web runs executed Blood Browser strictly inside a hardened ephemeral Docker container with zero host mounts or secrets:

```text
--rm --read-only --tmpfs /tmp:rw,noexec,nosuid,size=64m --cap-drop=ALL --security-opt=no-new-privileges --memory=512m --block-private-networks
```

### Results

| Workload | Engine / Mode | Wall Time | Peak RSS | Completeness / Notes |
|---|---|---:|---:|---|
| **S1:** 12 synthetic JS-hydrated pages + interactive `Load more` click | Playwright Chromium | `1,213 ms` | `317.3 MiB` (4 procs) | `12/12` OK (12 items/page) |
| **S1:** same 12 pages | Playwright + Blood Browser CDP (`--disable-frame-rate-limit`) | `649 ms` (`1.87x` faster) | `56.2 MiB` (`5.6x` less, 2 procs) | `12/12` OK |
| **S1:** same 12 pages | Blood CLI `extract -j 1` | `305 ms` (`4.0x` faster) | `37.3 MiB` | `12/12` OK |
| **S1:** same 12 pages | Blood CLI `extract -j 4` | `97 ms` (`12.5x` faster) | `36.2 MiB` | `12/12` OK |
| **S1:** same 12 pages | Blood CLI `markdown -j 4` | `16 ms` (`76x` faster) | `22.2 MiB` | `12/12` OK |
| **S1b:** DOM arena churn (`150 x 200`-row `innerHTML` replacements = 30k rows) | Playwright Chromium | `360 ms` | `251.8 -> 323.6 MiB` | `200` final rows OK |
| **S1b:** same DOM churn | Playwright + Blood Browser CDP | `197 ms` (`1.83x` faster) | `25.7 -> 88.4 MiB` (`3.7x` less) | `200` final rows OK (`+62.7 MiB` arena growth) |
| **S3:** 6 public CMS/marketing event websites (logged-out) | Plain HTTP `fetch` | `2.46 s` | — | `6/6` HTTP 200; missed `32–43%` JS-rendered text on 2 sites |
| **S3:** same 6 public websites | Playwright Chromium (seq) | `18.05 s` | — | `6/6` OK (visible-text baseline) |
| **S3:** same 6 public websites | Blood Docker `render --outputs markdown,text -j 1` | `15.65 s` | capped `512 MiB` | `6/6` HTTP 200 |
| **S3:** same 6 public websites | Blood Docker `render --outputs markdown,text -j 3` | `9.64 s` (`1.87x` faster) | capped `512 MiB` | `6/6` HTTP 200 |
| **S3:** same 6 public websites | Blood Docker `-j 3 --block image,media,font` | `6.77 s` (`2.67x` faster) | capped `512 MiB` | `6/6` HTTP 200, byte-identical extracted text vs unblocked |

**S3 completeness caveat:** Blood Browser matched Chromium within `93–100%` visible text on 3 of 6 public sites, but missed `23–27%` of Chromium's visible text on 2 complex WordPress/JS sites even when re-tested with `--wait-until settled --settle-ms 8000`. Treat Blood Browser as a fast pre-crawl/triage tier rather than a guaranteed full-completeness replacement for Chromium without site-level verification.

## 3. Production Next.js 16 + React 19 + Tailwind v4 E2E & Preflight (Read-Only, Unauthenticated)

### Host A — macOS arm64 (no JS JIT)

| Suite | Engine | Pass Parity | Wall Time | Peak Browser RSS | Notes |
|---|---|---|---:|---:|---|
| **B1:** Preflight shell/assets + smoke (`6` tests, `w=1`) | Playwright Chromium | `6/6` | `32.8 s` | `945.1 MiB` (8 procs) | All passed |
| **B1:** same (`w=1`) | Playwright + Blood Browser CDP | `5/6` | `40.7 s` (`1.24x` slower) | `488.6 MiB` (`1.93x` less, 2 procs) | Smoke `4/4` passed; asset-quiet check failed when slower non-JIT hydration fired one lazy chunk after the 1.5 s quiet window |
| **B2:** Public E2E suite (smoke, i18n, docs, responsive/header, `22` read-only tests, `w=2`) | Playwright Chromium | `19/22` | `74.1 s` (`61.1 s` sum on 19 common passes) | `2,759 MiB` (12 procs) | 3 failed on un-dismissed consent banner |
| **B2:** same (`w=2`) | Playwright + Blood Browser CDP | `20/22` (**19/19** Chromium parity) | `109.8 s` (`150.5 s` sum on 19 common passes, **`2.46x` slower**) | `882.8 MiB` (`~3.1x` less, 4 procs) | Passed sticky headers, `document.styleSheets`, 1 px dialog bounding-box centering, ARIA locators, mobile overflow; faster (`0.62–0.85x`) on light routes, `3.5–9.9x` slower on multi-navigation React homepage hydration |

### Host B — Linux x86-64 AVX2 (Native JS JIT Evaluation: `BLOOD_JS_JIT=1` vs `0`)

| Workload | Engine / Mode | Wall Time | Result / Notes |
|---|---|---:|---|
| **L1 / L1b:** Offline JS loop microbenchmarks | Blood Docker `JIT=1` vs `JIT=0` | `165 ms` vs `136 ms` (top-level); `265 ms` vs `243 ms` (called fn) | No JIT speedup on these loops; `docs/JS-JIT.md` notes the native tier targets narrow counted arithmetic loops / array callbacks (`js native iterations #n`) |
| **L2:** 6 production Next.js routes (`--wait-until load`) | Blood Docker (`JIT=1` / `0`) | `6.28–12.68 s` | Only `3/6` had text; 3 streamed App Router routes returned `0` chars before hydration |
| **L2:** same 6 routes (`--wait-until settled --settle-ms 12000`) | Blood Docker `-j 3` (`JIT=1` / `0`) | `17.19 s` (`JIT=1`) / `13.53 s` (`JIT=0`) | **`6/6` OK**, `97.4–100%` text parity with Chromium; `jitTimings: {}` (zero framework JIT acceleration) |
| **L3:** Playwright 6-page load + 4-locale i18n + login->register click | Playwright Chromium Docker (`3.45 GB`) | **`25.83 s`** (`l2: 15.44 s`, `l3: 9.82 s`) | `5/5` passed |
| **L3:** same Playwright journey over loopback CDP | Blood Docker `JIT=1` (`200 MB`) | `39.17 s` (`l2: 21.84 s`, `l3: 17.26 s`, `1.52x` slower) | `5/5` passed; post-run container RSS `4.15 MiB` |
| **L3:** same Playwright journey over loopback CDP | Blood Docker `JIT=0` (`200 MB`) | `38.27 s` (`l2: 21.32 s`, `l3: 16.87 s`, `1.48x` slower; within `~2.3%` wall time of `JIT=1`) | `5/5` passed; post-run container RSS `3.20 MiB` (`~23%` lower than `JIT=1`) |

## Key Engineering Takeaways & Decision Guidance

1. **Use Blood Browser (sandboxed in Docker) when memory, image size, or multi-URL light JS extraction is the bottleneck:** `12.5x` faster and `8.8x` less RAM on light JS fixtures (`S1` `extract -j 4`), `2.67x` faster with `--block image,media,font -j 3` on public sites (`S3`), `~3x` lower peak RAM on real Next.js E2E workers (`B2`), and `17–20x` smaller container images.
2. **Expect `~1.5x` slower wall-clock time (`1.48x` macOS arm64 B2, `1.52x` Linux x86-64 L3) and up to `2.46x` slower summed per-test duration on JS-heavy React/Next.js hydration:** Blood Browser's Linux x86-64 native tier does not JIT general framework code (`JIT=1` vs `JIT=0` differed by `~2.3%` wall time on real Next.js E2E, with `jitTimings: {}`), and a real Next.js page worker still uses `~480 MiB` (not `29 MiB`).
3. **Always use `--wait-until settled` for streamed SSR/App Router pages:** `--wait-until load` can return empty bodies (`0` chars) on streamed routes before hydration finishes.
4. **Verify visible-text completeness on complex CMS sites:** Blood Browser missed `23–27%` of Chromium's visible text on 2 of 6 public WordPress/JS sites even with `--wait-until settled --settle-ms 8000`.
5. **Keep Playwright/Chromium as default for:** authenticated or credentialed flows (unaudited TLS stack + non-sandboxed workers), multi-tenant PDF/print fidelity (`66.6%` WPT reftests), visual regressions, bot-challenged sites (no stealth), and authoritative completeness crawls on complex CMS sites.

## Related Documentation

- [Blood Browser agent guide](../../.agents/tools/browser/blood-browser.md)
- [Browser Tool Benchmarking Agent](../../.agents/tools/browser/browser-benchmark.md)
