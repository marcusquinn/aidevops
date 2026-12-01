---
description: Persistent Chrome automation with the dev-browser v1 CLI and Puppeteer script API
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: true
  grep: true
  webfetch: true
  task: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Dev-Browser - Stateful Browser Automation

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Purpose**: Persistent named pages and Chrome profiles for repeatable workflows
- **Runtime**: v1 release binary embeds Bun and Puppeteer; no standalone Bun or Node required after installation
- **Install**: `bash ~/.aidevops/agents/scripts/dev-browser-helper.sh setup` (npm + Node needed only to install)
- **State**: `~/.dev-browser/v1`; profiles under `browsers/NAME/profile` (headed) or `profile-headless`
- **Lifecycle**: `dev-browser status`, `pages`, `browsers`, `stop [NAME]`; daemon starts automatically on script execution
- **API**: `browser.getPage("main")`, `page.snapshot()`, `page.click("ref/e6")`, `page.shot()`
- **Help**: `dev-browser --help` is the authoritative installed-version guide

Use for local dev servers, multi-step workflows and persistent logins. Use standalone Playwright for isolated cross-browser tests. For interactive existing tabs, choose via `tools/browser/browser-automation.md` first.

<!-- AI-CONTEXT-END -->

## Security

Scripts run in a fresh `node:vm` context, **not a security sandbox**. Run only trusted scripts; do not dump private page content or credentials.

**Screenshot size limit (session-crashing):** never use `fullPage: true` for AI vision review. Full-page captures can exceed the 8000px provider hard limit. Use `await page.shot({ maxEdge: 1568 })` for viewport-sized, downscaled images; inspect its returned path with Read. Keep `maxEdge` at or below 1568. For human-only full captures, resize before sharing with AI. See `reference/screenshot-limits.md`.

## Setup

```bash
bash ~/.aidevops/agents/scripts/dev-browser-helper.sh setup
dev-browser --version
dev-browser status
dev-browser install                 # only if Chrome is missing or snap-packaged
dev-browser install-skill --agents   # optional bundled skill for local discovery
```

The helper installs the v1 npm major (`dev-browser@1`), not an unpinned Git clone. macOS and glibc Linux are supported upstream; Windows and musl Linux are not. Without npm/Node, setup defers with install guidance; an already installed binary does not need them. Optional helper flags: `setup --install-chrome --install-skill`.

The old `~/.aidevops/dev-browser` checkout, old Claude skill copies and existing Bun PATH additions are left untouched on every run. Old 0.2 profiles/scripts are incompatible; no automatic deletion or profile migration is attempted. Install the upstream skill explicitly to the desired location (`--agents`, `--claude` or `--codex`). Repository development still requires Bun. Manual package rollback: `npm uninstall -g dev-browser`.

## Usage Pattern

Run JavaScript directly through the CLI; no imports, working-directory change, explicit server start or disconnect is needed. Top-level await works; the last expression is returned.

```bash
dev-browser --headless <<'EOF'
const page = await browser.getPage("main");
await page.goto("https://example.com");
console.log({ title: await page.title(), url: page.url() });
await page.snapshot({ interactive: true });
EOF
```

Equivalent entry points: `dev-browser -e 'code'` or `dev-browser run FILE`. Headed is the default; `--headless` is suitable for unattended work. Named tabs persist across calls, so resume with `getPage` rather than navigating again. Do not run concurrent scripts on the same named page.

## Look → Act → Verify

1. Look: `await page.snapshot({ interactive: true })` returns an accessibility tree with refs such as `e6`.
2. Act on a ref actually observed: `await page.click("ref/e6")` or `await page.fill("ref/e7", "text")`.
3. Verify with URL/title, a tracked incremental snapshot, or a viewport screenshot only if needed.

```javascript
const page = await browser.getPage("main");
console.log((await page.snapshot({ interactive: true, track: "main" })).full);
// After inspecting the snapshot, use its actual refs in a subsequent call.
```

```javascript
const page = await browser.getPage("main");
await page.click("ref/e6"); // replace with an observed ref
await page.waitForLoad();
console.log(page.url());
(await page.snapshot({ interactive: true, track: "main" })).incremental;
```

Re-snapshot after navigation or a major DOM change; refs from the previous document are stale. `page.ref("e6")` returns a Puppeteer ElementHandle. Known CSS selectors also work. Actions do not implicitly wait: use a bounded `page.waitForSelector(selector, { visible: true, timeout: 3000 })` first when necessary.

## Common Operations

```javascript
await page.fill('input[name="email"]', 'test@example.com');
await page.click('button[type="submit"]');
await page.waitForLoad();
console.log(await page.$eval('h1', el => el.textContent));
console.log(await page.$$eval('.item', els => els.map(el => el.textContent)));
(await page.shot({ name: "verification.jpg", maxEdge: 1568 })).path;
```

`page.evaluate()` accepts plain browser JavaScript, not TypeScript or script-global closures. `saveFile(name, data)` and `readFile(name)` are restricted to the v1 temporary directory. Page console errors are reported by the CLI automatically.

## Profiles and Browser Selection

`dev-browser -b work -e 'await browser.listPages()'` uses a separate durable profile. Headed and headless instances have separate profiles and cookies. Use a new `-b NAME` for a clean workflow instead of deleting existing data. Launched browsers idle-close after 30 minutes by default; profiles remain on disk.

Set `DEV_BROWSER_CHROME` to a supported Chrome-family executable if needed. For user-assisted login, `dev-browser chrome` launches a dedicated debug profile; subsequent scripts use `dev-browser --connect`. This is explicit attach, not a fixed port exposed by the default daemon. Attached browsers remain user-owned; never stop unrelated sessions.

## Troubleshooting

| Problem | Recovery |
|---------|----------|
| CLI not on PATH | Check npm's global bin PATH, then rerun the helper |
| Package installed but binary missing | `npm rebuild -g dev-browser`; pnpm users: `pnpm approve-builds -g dev-browser`; Bun users: `bun pm -g trust dev-browser` |
| Private download mirror | Set `DEV_BROWSER_DOWNLOAD_BASE`; `DEV_BROWSER_SKIP_DOWNLOAD=1` requires a separately provisioned binary |
| Chrome missing or Ubuntu snap Chromium fails | `dev-browser install` or set `DEV_BROWSER_CHROME` to a non-snap browser |
| Daemon trouble | `dev-browser status` shows diagnostics; stop only owned browsers with `dev-browser stop NAME`, then retry |
| Retired helper command | The helper prints its v1 replacement; use the CLI directly |

Historical 0.2 benchmark figures are not v1 measurements. See `browser-benchmark-scripts-02-dev-browser.md` for the archived comparison.

## Resources

- **GitHub**: https://github.com/SawyerHood/dev-browser
- **License**: MIT
