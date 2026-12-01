<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# dev-browser Benchmark Scripts

> **Historical 0.2 only (marked 2026-12-01):** this archived Playwright/client API script does not run on dev-browser v1. Its measurements must not be presented as v1 performance. For current Puppeteer/CLI usage see `dev-browser.md`; no replacement v1 benchmark has been measured here.

Same tests as Playwright, adapted for persistent Chrome via CDP: `connect("http://localhost:9222")` instead of `chromium.launch()`, `waitForPageLoad(page)` after every `goto()`, `client.disconnect()` for cleanup, no per-run `page.close()`, multiStep omits title assertion.

```typescript
import { connect, waitForPageLoad } from "@/client.js";
import type { Page } from "playwright";
// TESTS: same as Playwright + waitForPageLoad(page) after each goto(), typed Page params.
async function run() {
  const client = await connect("http://localhost:9222");
  const results: Record<string, string[]> = {};
  for (const [name, fn] of Object.entries(TESTS)) {
    const times: string[] = [];
    for (let i = 0; i < 3; i++) {
      const page = await client.page("bench");
      const start = performance.now();
      try { await fn(page); times.push(((performance.now() - start) / 1000).toFixed(2)); }
      catch (e: any) { times.push(`ERR: ${e.message}`); }
    }
    results[name] = times;
  }
  await client.disconnect();
  console.log(JSON.stringify(results, null, 2));
}
run();
```
