---
description: Mission-aware browser QA — Playwright-based visual testing for milestone validation, detecting layout bugs, broken links, missing content, and accessibility issues
mode: subagent
model: standard  # structured checking with coordinated judgment
tools:
  read: true
  write: true
  edit: false
  bash: true
  glob: true
  grep: true
  webfetch: false
  task: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Browser QA for Milestone Validation

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Purpose**: Visual and functional QA for mission milestones with UI components
- **CLI**: `browser-qa-helper.sh run|screenshot|links|a11y|smoke --url URL --pages "/ /about"`; authenticated read-only: `browser-qa-helper.sh journey --config journey.json --environment NAME`
- **Invoked by**: `workflows/milestone-validation.md` (Phase 3) during mission orchestration
- **Tool stack**: Playwright (primary) and DevTools (companion)
- **Output**: JSON/markdown reports with screenshots, broken links, accessibility issues, console errors
- **When to use**: Milestone has UI components and criteria mention pages, visual layout, responsive design, user flows, or frontend rendering

**Key files**:

| File | Purpose |
|------|---------|
| `scripts/browser-qa-helper.sh` | CLI for all browser QA operations |
| `scripts/accessibility/playwright-contrast.mjs` | WCAG contrast ratio checking |
| `tools/browser/browser-automation.md` | Tool selection guide (when to use what) |
| `tools/browser/playwright.md` | Playwright API reference |
| `workflows/milestone-validation.md` | Parent workflow that invokes browser QA |

<!-- AI-CONTEXT-END -->

## How to Think

- **Acceptance criteria drive everything.** Read the milestone's `Validation:` field. Each criterion becomes a specific check. "Homepage renders correctly" → navigate to `/`, verify no console errors, verify content present, screenshot at desktop and mobile.
- **Prefer lightweight checks.** ARIA snapshots (~50-200 tokens) tell you more about page structure than screenshots (~1K vision tokens). Use screenshots for visual regression; ARIA for functional checks (forms, navigation, interactive elements).
- **Report with evidence.** Every failure includes: what was expected, what was found, and a screenshot or ARIA snapshot proving it.

## QA Pipeline

### Held Navigation Transitions

`transition` measures the **source page while a matching main-frame document request is held**, using a capture-phase click listener installed before page scripts. Measurements are emitted through the console; the runner never uses `page.evaluate()` during pending navigation. The measurement file is trusted operator JavaScript containing a function expression (not an ES module), returning JSON-able data. Do not use untrusted page-provided code.

For a placeholder alignment check, save this function as `alignment.js`:

```javascript
() => {
  const text = document.querySelector('#tab-label');
  const dots = document.querySelector('#loading-dots');
  if (!text || !dots) return { missing: true };
  const range = document.createRange();
  range.selectNodeContents(text);
  const label = range.getBoundingClientRect();
  const placeholder = dots.getBoundingClientRect();
  const errorPx = Math.abs(label.y + label.height / 2 - placeholder.y - placeholder.height / 2);
  return { errorPx, aligned: errorPx < 1 };
}
```

```bash
browser-qa-helper.sh transition --url http://localhost:3000 --from /admin \
  --click '#next-tab' --hold '/admin/next' --hold-ms 4000 --at-ms 600,1200 \
  --measure-file alignment.js --screencast --output-dir ./transition-evidence
```

Optional: `--storage-state FILE`, `--format json|markdown`. Measurements must be scheduled below the hold duration; up to 50 unique times are allowed. Hold duration is capped at 60000 ms, with an additional 30000 ms navigation timeout. The report includes document requests (and prefetch/prerender purpose headers even when classified as other resource types), main-frame commits, held request/release times, measurements, and frame paths. Times are milliseconds relative to the captured click; negative request times show activity before the click. Missing measurements, measurement errors, no held document, measurements outside the hold, or no destination commit after release fail the command. Inspect measurement data separately for application-specific assertions such as `aligned`.

`--screencast` uses Chromium CDP frames, not screenshots during pending navigation. Frames are at most 1568px on either dimension. `framesDuringHold` counts frames received between interception and release (receipt time, not an exact compositor-paint timestamp); raw CDP timestamps are retained. Saving is capped at 500 frames and `frameLimitReached` flags truncation. Without this option the frame count is zero, not evidence of no paint. Browser frame delivery is not guaranteed to include every compositor paint.

Routing blocks service workers and disables the HTTP cache; it can change prefetch/speculation behavior. Request logs expose observed prefetches, not proof that unobserved prerenders did not occur. No matching hold fails instead of silently measuring a committed destination. This is an opt-in active click, **not** the authenticated read-only journey guard: only use authorized test navigation. Reports, frames and storage state can contain sensitive URLs/content; keep evidence private. The command uses the shared Playwright runtime and installs nothing.

### Frame-by-frame Load Recording

`frames` records the destination document from the first animation frame where
`--ready` exists until its `load` event + `--settle-ms`. Unlike `transition`, it
captures layout changes during parsing, deferred script execution and font loading.
It uses the shared Playwright runtime and installs nothing.

Every capture blocks service workers, including the warm visit and runs without
`--transform-file`. This can change content and cache behavior on pages controlled
by a service worker.

Save a trusted, synchronous function expression as `measure.js` (not an ES module):

```javascript
() => {
  const row = document.querySelector('#row');
  return { height: row.getBoundingClientRect().height, fitted: row.classList.contains('fit') };
}
```

```bash
browser-qa-helper.sh frames --url http://localhost:3000 --measure-file measure.js \
  --ready '#row' --widths 800,1280 --cpu 4 --settle-ms 1500 \
  --after-selector '#layout-script' --format markdown --output-dir ./frame-evidence
```

Options:

| Option | Behavior |
|--------|----------|
| `--url URL`, `--measure-file FILE` | Required HTTP(S) destination and regular file containing trusted operator measurement code returning JSON-able data. No promises or page-provided code. |
| `--ready SELECTOR` | Start sampling when the element exists (default `body`); no visibility/actionability wait. |
| `--widths LIST` | Comma-separated unique integer widths, 1–10000, at most 20 (default `1280`). Fresh isolated context per width, height 900. |
| `--cpu N` | CDP CPU throttle, 1–100 (default 1), applied before measured navigation. |
| `--from URL` | Visit this absolute HTTP(S) URL first in the same context, before throttling, to warm the HTTP cache. |
| `--after-selector SELECTOR` | Install the ResizeObserver sentinel once this element exists and `body` is available. Without this flag install once `body` exists. Presence of a script element does **not** prove its code has executed. |
| `--no-after` | Disable the sentinel; mutually exclusive with `--after-selector`. Use for an unmodified observer-error baseline. |
| `--transform-file FILE` | Trusted regular file containing `(html) => html`, applied only to main-frame document requests. Can inline a deferred fix before deployment. Routing disables HTTP cache on the measured page; this changes loading behavior. |
| `--settle-ms N` | Milliseconds after the document's own load event (default 1000, range 0–60000). |
| `--format json\|markdown` | Default JSON includes raw samples, runs and errors; Markdown prints consecutive-state runs, timing and frame/error counts. |
| `--output-dir DIR` | Save raw JSON in `frames.json`; new directories use mode 0700, existing directory permissions are preserved, file mode 0600. Rejects an existing report before capture and refuses to overwrite it at write time. URLs/content/errors are private evidence. |

**Painted-state sampling caveat:** rAF runs before layout and ResizeObserver
delivery. The optional sentinel is an invisible, absolutely positioned 1px-high
element whose width alternates between 1px and 2px every frame. Its observer is
created after the watched element exists, aiming to sample after the page's
observers. Raw frames retain `before` (rAF) and, when delivered, `painted`
(sentinel) samples. Runs prefer `painted`; early or missing callbacks are explicitly
labeled `raf`, never asserted to be post-observer. Runs also include font status,
and print `(before observers: …)` when the samples differ.

Observer creation order is **not a guarantee** that all page observers have
finished: depth-based delivery, later observers and callback mutations can change
ordering. The sentinel itself changes depth handling and may hide ResizeObserver
loop errors. Compare `--no-after` runs and inspect window error events (including
ResizeObserver errors), console errors and page errors. These are reported
separately; application errors do not automatically fail a successful capture.
Measurement failures, zero samples, a missing sentinel capture, or the 100000-frame
safety limit fail the command. Navigation is bounded to 30 seconds.

Times are `performance.now()` milliseconds since navigation. N samples at rAF
cadence provide evidence at rendering opportunities, **not compositor-exact paint
timestamps or proof of every physical display update**. A single-frame run has
equal start/end timestamps. Measurements must be read-only and cheap: layout
reads and instrumentation can affect timing. Optional mid-parse streaming
(`--split-at`/`--pause-ms`) is not implemented; use an authorized local fixture
server that streams the HTML to investigate that case.

### Authenticated Read-only Journeys (Opt-in)

Prefer a repository's existing E2E test when it already covers the authenticated path. Otherwise, `journey` runs a versioned JSON definition (`scripts/browser-qa-journey*.mjs`):

- **Credentials**: the config names environment variables, never values. Inject them from the secret store, e.g. `aidevops secret run browser-qa-helper.sh journey ...`. The runner removes them from its environment before launching the browser.
- **Lifecycle per viewport**: new isolated context (service workers and downloads blocked) → sign in via the form selectors → wait for the exact `successPath` → steps → sign out through the context's request client (`logout` endpoint, no redirects followed) → close. Sign-out runs after any step failure or timeout.
- **Logout request**: `logout` requires an exact same-origin `path` and a `method` (GET, POST, PUT, PATCH or DELETE). Non-GET methods send an empty JSON object with `Content-Type: application/json`, including better-auth's POST `/api/auth/sign-out`; GET remains bodyless. Sign-out failure still fails the viewport and stops later viewports.
- **Write boundary**: only the exact-origin `login` endpoint+method (POST, PUT or PATCH) may change state, and only while signing in; its redirects are checked so it cannot leave the origin. Every other non-GET/HEAD/OPTIONS request, including non-`/api/` paths, off-origin page navigation and credential-bearing third-party requests, is aborted and fails the run. WebSockets are never connected to the server (reported as `webSocketsBlocked`). No flag relaxes this; write tests need a separate, authorized workflow.
- **Output**: one JSON report on stdout: per viewport, sign-in/out status, per-step status with a coarse route pattern (`/items/:id`), console/page-error counts and guard counters. No screenshots, traces, recordings, storage state, cookies or page bodies are written; error text is truncated, query strings are stripped and credential values are masked.
- **Limits**: `timeoutMs` per action (default 15000, max 60000) and `runTimeoutMs` for the whole run (default 180000, max 600000). MFA, CAPTCHA, SSO off-origin sign-in and CSRF-token-protected sign-out are not supported; use the repository's E2E suite for them.

```json
{"version":1,"environments":{"staging":{"origin":"https://staging.example.invalid","credentials":{"usernameEnv":"QA_USER","passwordEnv":"QA_PASSWORD"},"login":{"pagePath":"/login","path":"/session","method":"POST","successPath":"/account","usernameSelector":"#email","passwordSelector":"#password","submitSelector":"button[type=submit]"},"logout":{"path":"/session","method":"DELETE"},"viewports":["desktop","mobile"]}},"steps":[{"type":"navigate","path":"/account"},{"type":"visible","selector":"[data-testid=account]"},{"name":"open media","type":"click","selector":"[data-testid=media-open]"},{"type":"text","selector":"[role=dialog] h2","includes":"Expected title"},{"type":"attribute","selector":"[role=dialog] video","name":"src","equals":"/media/expected.mp4"},{"type":"no-horizontal-overflow"}]}
```

```bash
browser-qa-helper.sh journey --config journey.json --environment staging
```

Steps: `navigate` (`path`), `click` (`selector`, strict single match), `visible` (`selector`), `count` (`selector`, `equals`), `text` (`selector`, `includes`), `attribute` (`selector`, `name`, `equals`), `layout` (`selector`, `compare`, `match`, optional `tolerancePx`), `no-horizontal-overflow`; each accepts an optional `name`. Assertions re-check until the action timeout. Unknown schema versions, unknown step types, off-origin or protocol-relative paths and missing credentials fail before the browser launches. Tests: `scripts/tests/test-browser-qa-journey.sh`.

`layout` compares rendered bounding boxes of the first match for each selector. `match` is a non-empty array of unique entries from `top`, `bottom`, `left`, `right`, `width`, `height`, `centerX`, `centerY`. Coordinates and centers are relative to the viewport. Each requested value must differ by no more than `tolerancePx` (integer 0–8, default 1 CSS pixel). Missing or hidden boxes fail after polling; mismatches report the edge and both measured values, e.g. `layout assertion failed: height 30 vs 40`, through the normal redactor. No config-supplied code is evaluated.

Journey `viewports` defaults to `["desktop", "mobile"]` (1440×900 and 375×667). Mix named strings with custom objects: width must be an integer 320–3840 and height 320–2160. Names must be unique across all entries, contain 1–64 ASCII letters, digits, hyphens or underscores, and begin with a letter or digit. There are at most eight entries. Invalid entries fail before browser launch or sign-in; each viewport result retains its `viewport` name and adds `width` and `height`. These additions retain schema version 1.

For a search field and button with matching top edges and heights at 1440, 782 and 375px, use these environment members and steps with the sign-in/out config above:

```json
{
  "viewports": ["desktop", {"name": "tablet-782", "width": 782, "height": 900}, "mobile"],
  "steps": [
    {"type": "navigate", "path": "/account"},
    {"type": "layout", "selector": "#search-field", "compare": "#search-button", "match": ["top", "height"], "tolerancePx": 1},
    {"type": "no-horizontal-overflow"}
  ]
}
```

Place `viewports` inside the selected environment and `steps` at the config root; the snippet is not a complete standalone config.

### Step 1: Start the Application

The milestone validation worker handles server startup (see `workflows/milestone-validation.md` "Dev Server Management"). If invoked directly:

```bash
if [[ -f "package.json" ]] && jq -e '.scripts.dev' package.json &>/dev/null; then
  npm run dev &
  DEV_PID=$!
fi
browser-qa-helper.sh smoke --url http://localhost:3000 --pages "/"
```

### Step 2: Smoke Test (Always First)

```bash
browser-qa-helper.sh smoke --url http://localhost:3000 --pages "/ /about /dashboard /login"
```

Checks: HTTP 2xx, console errors, failed network requests, body has text, page title exists.

- Console errors on load → React hydration failure, missing API, etc.
- Network errors → missing assets, broken API calls, CORS issues
- Empty body → rendering crash, blank page bug

### Step 3: Screenshot Capture

```bash
# Desktop + mobile (default)
browser-qa-helper.sh screenshot --url http://localhost:3000 \
  --pages "/ /about /dashboard" \
  --viewports desktop,mobile

# All viewports including tablet
browser-qa-helper.sh screenshot --url http://localhost:3000 \
  --pages "/ /about /dashboard" \
  --viewports desktop,tablet,mobile \
  --full-page \
  --max-dim 4000
```

**Viewport definitions**:

| Name | Width | Height |
|------|-------|--------|
| desktop | 1440 | 900 |
| tablet | 768 | 1024 |
| mobile | 375 | 667 |

**Size guardrails (GH#4213):** `browser-qa-helper.sh screenshot` is the ONLY path with automatic size guardrails. Default resize target: `4000px` max dimension; Anthropic hard limit: `8000px`. Other paths such as Playwright MCP `browser_screenshot` or raw Playwright code have zero automatic protection — use `fullPage: false` or manually resize before sending to vision API:

```bash
sips --resampleHeightWidthMax 1568 screenshot.png --out screenshot-resized.png  # macOS
magick screenshot.png -resize "1568x1568>" screenshot-resized.png               # ImageMagick
```

See `tools/vision/image-understanding.md` for per-provider limits.

**What to look for**: layout breaks, missing images/icons, text truncation, mobile hamburger menu, footer positioning, form alignment.

**Evidence options** (one page load per capture):

| Option | Effect |
|--------|--------|
| `--color-schemes light,dark` | One context per viewport and scheme (`light`, `dark`, `no-preference`). Adds the scheme to the filename and a `colorScheme` field. |
| `--scroll-to SELECTOR` | Centres the first match before capture, so below-the-fold elements need no `--full-page`. Adds `scrollTo`, `found`, and `scrollY`; no match still captures with `found: false` and emits a `[WARN]` line on `stderr`. |
| `--format json\|markdown` | Output format for screenshot results (default `json`; `markdown` renders a summary table and flags missed `--scroll-to` targets). |
| `--measure-file FILE` | A function expression (same contract as `transition`) run in the page after capture. Adds `measurement` or `measureError`. |
| `--label NAME` | Prefixes filenames (`[A-Za-z0-9._-]+`), e.g. `after-index-desktop-dark-1440x900.png`, and adds a `label` field. |

Every result also has `httpStatus` (`null` without a response) and `consoleErrors` (console errors as `{ text, location }` plus uncaught page errors). Invalid schemes, labels or measure files fail before the browser launches.

```javascript
// measure.js: computed-style evidence for a theme-sensitive border
() => {
  const el = document.querySelector('#pricing');
  const s = getComputedStyle(el);
  return { border: `${s.borderTopWidth} ${s.borderTopStyle} ${s.borderTopColor}`, radius: s.borderRadius,
    size: [el.offsetWidth, el.offsetHeight], background: getComputedStyle(document.body).backgroundColor };
}
```

### Step 4: Broken Link Detection

```bash
browser-qa-helper.sh links --url http://localhost:3000 --depth 2
```

Checks all `<a href>` internal links (same origin, depth 2). 2xx/3xx = ok, 4xx/5xx = broken. Common findings: 404s from renamed pages, API endpoints returning errors without auth.

> Crawler only follows absolute `http*` URLs. Placeholder links (`#`, `javascript:void(0)`) require regex scan or manual review.

### Step 5: Accessibility Checks

```bash
browser-qa-helper.sh a11y --url http://localhost:3000 --pages "/ /about" --level AA
```

Checks: contrast ratios (WCAG AA: 4.5:1 normal, 3:1 large), missing alt text, form labels, heading hierarchy, `lang` attribute, page title, empty buttons/links.

### Step 6: Content Verification (Mission-Aware)

Read acceptance criteria, then verify each with Playwright:

```javascript
// Example: "Homepage shows product name and pricing"
const page = await browser.newPage();
await page.goto('http://localhost:3000');
const bodyText = await page.evaluate(() => document.body.innerText);
const hasProductName = bodyText.includes('ProductName');
const heroExists = await page.locator('.hero, [data-testid="hero"]').count() > 0;
const ctaExists = await page.locator('a:has-text("Get Started"), button:has-text("Sign Up")').count() > 0;
```

For unknown structure, use bounded Playwright DOM/ARIA inspection to discover selectors. Turn vague criteria into observable checks; do not treat a subjective impression as a pass.

## Interpreting Results for the Orchestrator

| Finding | Severity | Blocks Milestone? |
|---------|----------|-------------------|
| Page returns 5xx | Critical | Yes |
| Console error on load | Critical | Yes |
| Blank page (no content) | Critical | Yes |
| Broken internal link (404) | Major | Yes |
| Layout break at required viewport | Major | Yes |
| Missing content from acceptance criteria | Major | Yes |
| Contrast ratio failure (AA) | Major | Yes (if a11y is in criteria) |
| Missing alt text | Minor | No (note in report) |
| Heading hierarchy skip | Minor | No (note in report) |
| Console warning (not error) | Minor | No (note in report) |
| Missing form label | Minor | No (unless forms are in criteria) |

## Advanced: Visual Regression

```bash
# Baseline (after Milestone 1 passes)
browser-qa-helper.sh screenshot --url http://localhost:3000 \
  --pages "/" --output-dir /path/to/mission/assets/baseline-m1

# After Milestone 2 features merge
browser-qa-helper.sh screenshot --url http://localhost:3000 \
  --pages "/" --output-dir /path/to/mission/assets/current-m2

# Compare (pixel diff — requires ImageMagick)
compare -metric RMSE baseline-m1/index-desktop-1440x900.png current-m2/index-desktop-1440x900.png diff.png
```

Pixel-perfect comparison is brittle (font rendering, animation timing). Use for detecting major layout shifts only. Diff > 5% RMSE warrants investigation.

Theme-sensitive change, before and after in one directory:

```bash
evidence=(--pages "/" --viewports desktop,mobile --color-schemes light,dark
  --scroll-to '#pricing' --measure-file measure.js --output-dir shots --max-dim 1568)
browser-qa-helper.sh screenshot --url "$DEV_URL" "${evidence[@]}" --label before
# ...deploy the change...
browser-qa-helper.sh screenshot --url "$DEV_URL" "${evidence[@]}" --label after
compare -metric RMSE shots/before-index-desktop-dark-1440x900.png shots/after-index-desktop-dark-1440x900.png diff.png
```

## Related

- `scripts/browser-qa-helper.sh` — CLI tool for all browser QA operations
- `workflows/milestone-validation.md` — Parent workflow (invokes this for UI milestones)
- `workflows/mission-orchestrator.md` — Mission orchestrator (Phase 4 triggers validation)
- `tools/browser/browser-automation.md` — Tool selection guide
- `tools/browser/playwright.md` — Playwright API reference
- `tools/browser/stagehand.md` — not recommended; only when the user explicitly asks to try Stagehand
- `scripts/accessibility/playwright-contrast.mjs` — WCAG contrast checking
- `tools/accessibility/accessibility-audit.md` — Full accessibility audit workflow
