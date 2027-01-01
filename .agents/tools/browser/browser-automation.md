---
description: Browser automation tool selection and usage guide
mode: subagent
tools:
  read: true
  bash: true
  grep: true
  task: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Browser Automation - Tool Selection Guide

<!-- AI-CONTEXT-START -->

## Playwright is not Playwriter

The names differ by a few letters, and models tend to auto-correct one into the other. Treat them as different tools (GH#35617):

| Name | What it is | When |
|------|------------|------|
| **Playwright** (`@playwright/mcp`, `playwright`, `playwright-cli`, `@playwright` agent) | Microsoft's browser automation, isolated browser | **Default for all browser work** |
| **Playwriter** (`playwriter@0.9.0`, `@playwriter` agent) | Third-party extension relay into the user's open tabs | **Only when the user's own words say "Playwriter"** |

Never select, suggest, or delegate to Playwriter because a request says "Playwright", "browser" or "test in the browser", and never "correct" the user's spelling. If unsure which they meant, use Playwright.

Stagehand is not recommended; use it only when the user explicitly asks to try it.

## Decision Tree

Default Playwright automation to a fresh, isolated **headless Brave** browser when installed (bundled Chromium otherwise), including authenticated flows when credentials or an approved session can be provided without using the user's profile. Do not ask for an existing tab just because a page requires login. Playwright has three window modes; choose the least visible one that works:

- **headless** (default): no window.
- **headed-hidden**: a real headed browser with every window minimised, for sites that challenge or render differently in headless mode while the user keeps working. On macOS, focus returns to the previous app when the browser takes it.
- **headed**: a visible separate window on the host, only when a local user must see or assist with the flow (for example, a passkey, MFA, or visual guidance), or when the task itself requires a visible browser. When the user is in an **OpenCode V2 Desktop** session (especially attached to a remote `opencode2` service), headed Playwright opens on the server host out of view — use OpenCode Desktop's built-in in-app `browser` tool instead (load the `browser` skill first; Code Mode `tools.browser.*`).

Selection details, including `AIDEVOPS_PLAYWRIGHT_HEADED`, are in `playwright.md` "Window modes". Microsoft's Playwright Extension is an interactive-only exception when an available user explicitly needs selected tabs from their existing Chrome/Edge/Chromium. Playwright-launched browsers announce automation (`navigator.webdriver`, `--enable-automation`), so social platforms such as X block them. When the user asks to "use my browser" or "use my logged-in tab" in an interactive session and `aidevops opencode-browse status` shows the extension connected, use the `@opencode-browse` agent: OpenCode browse drives the everyday Chrome, Edge, Brave, Arc, Vivaldi or Chromium through its extension in a task-scoped session (`opencode-browse.md`). Never use browse in headless or worker runtimes, or for work Playwright can do in isolation. Without a paired browse, say in one turn that the everyday tab cannot be driven, then offer `aidevops opencode-browse install` (or `pair` for another browser) or `chromium-debug-use-helper.sh launch <url>`: a plain-process Brave on a dedicated profile with one manual login, attached through CDP (`chromium-debug-use.md`). Do not try the extension with Brave, AppleScript JavaScript, or cookie extraction first. Prefer ARIA snapshots over screenshots (50-200 tokens vs ~1K); see `playwright.md` for runtime overrides.

For repeatable browser operations or web data mining that should learn, optimize,
persist profile state, or graduate into reusable private workflows, start with
`/auto-browse` and `auto-browse.md`; it orchestrates the tools below rather than
replacing them.

```text
EXTRACT?
  Web search + crawl → WaterCrawl | Bulk CSS/XPath → Crawl4AI | One-off authenticated → curl-copy
  Explicit Blood Browser request + trusted, non-sensitive JS test page → aidevops blood-browser (blood-browser.md; experimental, host runs not sandboxed)
    Untrusted public pages → only with --sandbox docker (pinned image, read-only, no mounts/env) | Disposable Playwright suites → blood-browser path --json
  Need login first → isolated headless Playwright then extract | Unknown structure → Playwright with bounded DOM/ARIA selector discovery

AUTOMATE?
  OpenCode V2 Desktop session where user wants to see or visually interact with the page (esp. remote opencode2 service):
    → OpenCode Desktop in-app browser tool (load `browser` skill; Code Mode `tools.browser.*`, e.g. `tools.browser.tabs.open({ url })`)
    Renders in the Desktop client; returns `[browser.disconnected]` in TUI/web/headless sessions; distinct from host-side Playwright and `@opencode-browse`
  Password manager/extensions:
    User present + current browser required → Playwright Extension | Unlock once → dev-browser | Programmatic → standalone Playwright + Bitwarden CLI
  User's own browser / everyday logged-in tab (interactive only):
    → browse installed + extension connected → @opencode-browse (opencode-browse.md); any Chromium-family browser, incl. Brave
    → not paired → offer aidevops opencode-browse install (or pair), else the dedicated-profile route below
  User's logged-in session / user-assisted login on a bot-defended site (X, social):
    → chromium-debug-use-helper.sh launch (dedicated profile, plain process) + connectOverCDP; launch-stop when done
    Everyday already-open tab: not drivable over CDP; use browse above, or Chrome/Edge/Chromium selected tabs → Playwright Extension (not Brave)
  Live Chromium session: inspect state first → chromium-debug-use | Repeatable isolated flow → standalone Playwright (headless Brave preferred) / dev-browser
  Parallel sessions: speed → Playwright | CLI → playwright-cli/agent-browser --session
  Persistent login: with extensions → dev-browser | without → playwright-cli/storageState
  Proxy: direct → standalone Playwright/Crawl4AI | interactive use of existing browser's proxy/VPN → Playwright Extension
  Changing selectors or unknown structure → Playwright with bounded selector discovery; if that fails, browser-use CLI 3.0 or Skyvern
  AI agent CLI-first → playwright-cli (Microsoft) or agent-browser (Vercel, Rust)
  Just fast → Playwright direct (0.9s form fill)

EXTENSION UI QA?
  chrome://extensions or arbitrary installed user extension → Stop before browser actions; use manual verification
  Project-owned unpacked extension with existing runner → Headed Chromium persistent-context runner → extension-dev/testing.md
  No existing extension runner → Manual verification; do not create one or launch a replacement profile

DEBUG/INSPECT → Chrome DevTools MCP (explicit debug endpoint or its own browser; dev-browser v1 has no fixed CDP port)

ANTI-DETECT?
  Quick stealth: Chromium → stealth-patches.md | Firefox → fingerprint-profiles.md
  Full stack → anti-detect-browser.md | Multi-account → browser-profiles.md | Proxy/geo → proxy-integration.md

TEST your app?
  QA pipeline → browser-qa-helper.sh | Mobile E2E → Maestro | Device emulation → playwright-emulation.md
  CI/CD → playwright-cli, agent-browser, or Playwright
```

## AI Page Understanding (ARIA preferred)

```javascript
const aria = await page.locator('body').ariaSnapshot();          // ~0.01s, 50-200 tokens
const text = await page.evaluate(() => document.body.innerText); // ~0.002s, text length
const elements = await page.evaluate(() =>
  [...document.querySelectorAll('input, select, button, a')].map(el => ({
    tag: el.tagName.toLowerCase(), type: el.type, name: el.name || el.id,
    text: el.textContent?.trim().substring(0, 50),
  }))
);
```

## Historical Benchmarks (2026-01-24, macOS ARM64, headless, warm daemon — reproduce: `browser-benchmark.md`)

These historical Stagehand v3 results predate v4 and are **not current routing guidance or a current v4 cost/latency comparison**. Dev-browser results and the historical feature matrix below describe **0.2, not v1** (version annotation added 2026-12-01). Overhead in that run: dev-browser +0.1-0.4s | agent-browser +0.5-1.5s (cold) | older Stagehand +1-5s (AI).

| Test | Playwright | dev-browser | agent-browser | Crawl4AI | Stagehand v3 (historical) |
|------|-----------|-------------|---------------|----------|-----------|
| Navigate + Screenshot | **1.43s** | 1.39s | 1.90s | 2.78s | 7.72s |
| Form Fill (4 fields) | **0.90s** | 1.34s | 1.37s | N/A | 2.58s |
| Data Extract (5 items) | 1.33s | **1.08s** | 1.53s | 2.53s | 3.48s |
| Multi-step (click+nav) | **1.49s** | 1.49s | 3.06s | N/A | 4.48s |

The later v4.1.0 **heading-only** probes are separate: three corrected public-page
extractions took 10.0–14.3s versus 8–10ms for a locator; on a private
authenticated dashboard, three extractions took 2.76–3.43s versus 9–12ms,
but only one matched the DOM. These are not full-flow or comparable Playwriter
benchmarks. No measured v4 result establishes an end-to-end win. Stagehand is
not recommended and is available only when the user explicitly asks to try it;
see `browser-benchmark.md` for samples and caveats.

## Feature Matrix (historical comparison, not routing guidance)

| Feature | Playwright | playwright-cli | dev-browser | agent-browser | Crawl4AI | Stagehand |
|---------|-----------|----------------|-------------|---------------|----------|-----------|
| Headless | Yes; extension mode is headed | Yes | Yes | Yes | Yes | Yes |
| Session persist | storageState/profile/existing tabs | Profile dir | Profile dir | state save/load | user_data_dir | Per-instance |
| Proxy | Full or existing browser | No | Via args | No | Full | Via args |
| Extensions | Persistent context or official existing-session extension | No | Yes | No | No | Possible |
| Self-healing/NL | No | No | No | No | LLM only | Yes |
| Setup | npm install; extension optional | npm install -g | Server running | npm install | pip/Docker | Opt-in v4 isolated SDK + local Chrome + model/API key |

## Inspect First, Then Formalize

Use `chromium-debug-use` for a dedicated debug-enabled profile, not an everyday browser. For explicitly requested everyday browser access, check `aidevops opencode-browse status` (`opencode-browse.md`, interactive only). Work in new tabs unless the user lends one.

| If you learned... | Stay or hand off to... | Why |
|-------------------|------------------------|-----|
| User is in an OpenCode V2 Desktop session and needs to see or interact with a page (without explicitly requesting an everyday logged-in tab) | OpenCode Desktop in-app `browser` tool (`browser` skill, `tools.browser.*`) | Renders directly in the Desktop client; when attached to a remote `opencode2` service, host-side headed Playwright and `@opencode-browse` open on the server host out of view. Keep `@opencode-browse` for explicit everyday-browser requests in local sessions, and Playwright as default for unattended/automated host checks |
| Inspect an existing dedicated CDP session, read DOM state, click lightly, or capture the current flow | `chromium-debug-use` | Reuse the authorized debug profile |
| The flow should become reproducible, isolated, parallel, or CI-friendly | `tools/browser/playwright.md` | Fresh contexts are better for repeatable automation |
| The flow needs a managed persistent profile that aidevops can keep reusing | `tools/browser/dev-browser.md` | Better long-lived state than a user-owned live browser |
| An available user explicitly wants selected-tab consent in their everyday browser instead of a separate profile | `tools/browser/playwright.md` extension mode | Official extension limits each interactive client to its selected tab group |
| The page structure is still fuzzy | `tools/browser/playwright.md`, then `tools/browser/browser-use.md` if needed | Discover selectors with bounded DOM/ARIA inspection before escalating |
| The goal is console, network, performance, or general DevTools inspection against the same live browser | `tools/browser/chrome-devtools.md` | Better debugging surface than automation-first CDP commands |

## Parallel Sessions

| Tool | Method | Speed | Isolation |
|------|--------|-------|-----------|
| Playwright | Contexts / browsers | **1.6-2.1s** (3-10 instances) | Context to full process |
| agent-browser | `--session s1/s2/s3` | 3 sessions: 2.0s | Per-session |
| Crawl4AI | `arun_many(urls)` | 5 pages: 3.0s (1.7x) | Shared or isolated |
| dev-browser v1 | `browser.getPage("name")` | Persistent daemon | Shared profile per `-b NAME` and headed/headless mode |

## Extensions (uBlock Origin example — Playwright)

```javascript
const context = await chromium.launchPersistentContext('/tmp/browser-profile', {
  headless: false,
  args: ['--load-extension=/path/to/ublock-origin-unpacked',
         '--disable-extensions-except=/path/to/ublock-origin-unpacked'],
});
```

## Custom Browsers

Standalone Playwright prefers Brave for headed and headless work, with bundled Chromium as fallback; it also supports Edge/Chrome/Mullvad. Its interactive-only existing-session extension documents Chrome, Edge, and Chromium, not Brave. Crawl4AI and Stagehand also support Chromium-family browsers. Bundled Chromium only: playwright-cli, agent-browser, WaterCrawl. macOS: `/Applications/{Brave Browser,Microsoft Edge,Google Chrome}.app/Contents/MacOS/{name}` · Mullvad: `/Applications/Mullvad Browser.app/Contents/MacOS/mullvadbrowser`. Persist a system browser (Chrome, Brave, Edge) across managed Playwright, Browser QA, Playwright MCP, and non-interactive processes with `settings-helper.sh set browser.playwright_executable "/path/to/browser"` (`~/.config/aidevops/settings.json`; no per-script `channel:` edits needed). Override per session with `AIDEVOPS_PLAYWRIGHT_EXECUTABLE=/path/to/browser` or force bundled Chromium with `AIDEVOPS_PLAYWRIGHT_BROWSER=chromium`.

## Debugging

```bash
# Chrome DevTools MCP (explicitly launched debug browser on 9222, or its own headless browser)
npx chrome-devtools-mcp@latest --browserUrl http://127.0.0.1:9222
npx chrome-devtools-mcp@latest --headless

agent-browser screenshot /tmp/debug.png && agent-browser errors && agent-browser snapshot -i
```

**NEVER use curl to verify frontend fixes** — server returns 200 even when React crashes client-side. Diagnose: screenshot → errors/console → snapshot/URL → analyze → retry → ask user if stuck.

## Completion Outcomes (any engine)

A browser check reports what the target did, not that the script ended. Exit 0 proves the observation command finished; it does not prove the application accepted the operation.

- **Wait for terminal states, not only success.** While waiting for success, also watch for visible, target-specific auth or permission prompts, error alerts, and challenges. Stop at the first one; never wait out the full budget once a terminal state has appeared.
- **Return one outcome.** `success` means the real expected result is visible. `blocked` means login, permission, CAPTCHA/MFA, or another external gate. `failed` means a visible error state. `timed-out` means nothing terminal appeared before the deadline. Loading or progress screens are not terminal; they become `timed-out` only at the deadline. Login, error, and progress pages never count as `success`.
- **Stop the unsafe route.** For `blocked` or `failed`, do not retry submissions, acquire credentials, bypass CAPTCHA/MFA, or switch to the user's profile automatically.
- **Hand off bounded evidence.** Return the outcome, the last URL with the query string and fragment removed, short visible state text, and the actions already taken. Redact tokens, cookies, and private content. Close owned browsers and contexts in `finally`. Verification scripts must exit non-zero unless the outcome is `success`.

The same contract applies to Stagehand's adaptive actions; it changes neither routing nor auth handling. Playwright recipe: `playwright.md` "Bounded Completion Checks".

> **Native tool `filename` (GH#35159)**: `@playwright/mcp@0.0.79` resolves `filename` against the MCP client root (the project directory, often a canonical checkout), not `--output-dir`. The aidevops launchers strip the roots capability so it falls back to the private artifact cwd. On a custom/older launcher, omit `filename` or pass an absolute path inside the reported output dir. After any browser child returns, compare `git status --porcelain` of the session directory before/after; a child that "cannot find" its screenshot must check the project directory first.
>
> **Screenshot limit**: Never `fullPage: true` for AI vision — can exceed 8000px (hard-rejected). Resize: `magick screenshot.png -resize "1568x1568>" out.png`. See `reference/screenshot-limits.md`.

<!-- AI-CONTEXT-END -->

Per-tool docs: `playwright.md` · `playwright-cli.md` · `chromium-debug-use.md` · `dev-browser.md` · `agent-browser.md` · `crawl4ai.md`. Stagehand: `stagehand.md` (not recommended; only when the user names it). Legacy explicit-only compatibility: `playwriter.md` (Playwriter, not Playwright; only when the user names it). Ethics: respect ToS, rate limit (2-5s delays), no spam, legitimate use only, no personal data without consent.
