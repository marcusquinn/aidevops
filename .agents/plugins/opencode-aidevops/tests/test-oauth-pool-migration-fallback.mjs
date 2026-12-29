// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import "./auth-fixture.mjs";
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { resolvePoolFile } from "../oauth-pool-constants.mjs";
import { createV2ProviderAuthRuntime } from "../v2-provider-auth.mjs";

function makeTempHome() {
  return mkdtempSync(join(tmpdir(), "aidevops-gh42588-"));
}

test("resolvePoolFile redirects archived default legacy V2 path to unified pool (GH#42588)", () => {
  const home = makeTempHome();
  try {
    const legacyDir = join(home, ".aidevops", "runtimes", "opencode-v2", "auth");
    const legacyPath = join(legacyDir, "oauth-pool.json");
    const unifiedPath = join(home, ".aidevops", "oauth-pool.json");
    mkdirSync(legacyDir, { recursive: true });
    writeFileSync(unifiedPath, JSON.stringify({ anthropic: [] }));
    writeFileSync(`${legacyPath}.migrated`, JSON.stringify({ anthropic: [] }));

    assert.equal(resolvePoolFile({ AIDEVOPS_OAUTH_POOL_FILE: legacyPath }, { home }), unifiedPath);

    // When legacy still exists (deferred archive), stay on legacy until restart/archive.
    writeFileSync(legacyPath, JSON.stringify({ anthropic: [] }));
    assert.equal(resolvePoolFile({ AIDEVOPS_OAUTH_POOL_FILE: legacyPath }, { home }), legacyPath);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("resolvePoolFile refuses symlink fallback and preserves explicit custom overrides (GH#42588)", () => {
  const home = makeTempHome();
  try {
    const legacyDir = join(home, ".aidevops", "runtimes", "opencode-v2", "auth");
    const legacyPath = join(legacyDir, "oauth-pool.json");
    const unifiedPath = join(home, ".aidevops", "oauth-pool.json");
    const targetPath = join(home, "outside.json");
    const customPath = join(home, "custom", "oauth-pool.json");
    mkdirSync(legacyDir, { recursive: true });
    writeFileSync(targetPath, "{}");
    symlinkSync(targetPath, unifiedPath);
    writeFileSync(`${legacyPath}.migrated`, "{}");

    assert.equal(resolvePoolFile({ AIDEVOPS_OAUTH_POOL_FILE: legacyPath }, { home }), legacyPath);

    // Explicit non-legacy custom path is never redirected even if .migrated exists.
    assert.equal(resolvePoolFile({ AIDEVOPS_OAUTH_POOL_FILE: customPath }, { home }), customPath);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("v2-provider-auth throws actionable diagnostic instead of leaking sentinel API key (GH#42588)", async () => {
  const home = makeTempHome();
  const prevKey = process.env.ANTHROPIC_API_KEY;
  const prevSource = process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE;
  const prevPool = process.env.AIDEVOPS_OAUTH_POOL_FILE;
  try {
    const legacyPath = join(home, "legacy-pool.json");
    const unifiedPath = join(home, "unified-pool.json");
    writeFileSync(`${legacyPath}.migrated`, "{}");
    process.env.ANTHROPIC_API_KEY = "aidevops-oauth-pool";
    process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE = "oauth-pool";
    process.env.AIDEVOPS_OAUTH_POOL_FILE = legacyPath;

    const runtime = createV2ProviderAuthRuntime({
      getAccounts: () => [],
      getPoolFilePath: () => unifiedPath,
    });
    const event = {
      sessionID: "ses_test",
      model: { providerID: "anthropic", id: "claude-opus-5-5" },
      request: new Request("https://api.anthropic.com/v1/messages", { method: "POST" }),
    };
    await assert.rejects(
      () => runtime.httpRequest(event),
      /OAuth pool for anthropic moved.*opencode2 service restart/,
    );

    // Without sentinel key, empty pool remains a pass-through for static-key users.
    process.env.ANTHROPIC_API_KEY = "dummy-static-key-for-test";
    delete process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE;
    await runtime.httpRequest(event);
  } finally {
    if (prevKey === undefined) delete process.env.ANTHROPIC_API_KEY;
    else process.env.ANTHROPIC_API_KEY = prevKey;
    if (prevSource === undefined) delete process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE;
    else process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE = prevSource;
    if (prevPool === undefined) delete process.env.AIDEVOPS_OAUTH_POOL_FILE;
    else process.env.AIDEVOPS_OAUTH_POOL_FILE = prevPool;
    rmSync(home, { recursive: true, force: true });
  }
});
