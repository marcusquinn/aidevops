import "./auth-fixture.mjs";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

test("provider auth recovers when getAuth throws Token refresh failed: 401", async () => {
  const home = mkdtempSync(join(tmpdir(), "aidevops-provider-auth-401-"));
  const aidevopsDir = join(home, ".aidevops");
  mkdirSync(aidevopsDir, { recursive: true });
  writeFileSync(join(aidevopsDir, "oauth-pool.json"), JSON.stringify({
    anthropic: [{
      email: "pool@example.com",
      access: "valid-pool-access",
      refresh: "valid-pool-refresh",
      expires: Date.now() + 3600_000,
      status: "idle",
      cooldownUntil: 0,
      lastUsed: "2026-01-01T00:00:00.000Z",
    }],
  }));

  const previousHome = process.env.HOME;
  const previousFetch = globalThis.fetch;
  process.env.HOME = home;
  const authSetCalls = [];
  globalThis.fetch = async (_input, init) => {
    assert.ok(init.headers.get("authorization") === "Bearer valid-pool-access", "unexpected authorization");
    return new Response("ok", { status: 200 });
  };

  try {
    const { createProviderAuthHook } = await import(`../provider-auth.mjs?case=${Date.now()}-${Math.random()}`);
    const hook = createProviderAuthHook({
      auth: {
        async set(payload) { authSetCalls.push(payload); },
      },
    });
    const provider = { models: { test: {} } };
    const auth = await hook.loader(async () => {
      throw new Error("Token refresh failed: 401");
    }, provider);

    const response = await auth.fetch("http://127.0.0.1/v1/messages", { method: "POST", body: "{}" });

    assert.equal(response.status, 200);
    assert.equal(authSetCalls.length, 1);
    assert.ok(authSetCalls[0].body.access === "valid-pool-access", "unexpected access value");
  } finally {
    process.env.HOME = previousHome;
    globalThis.fetch = previousFetch;
  }
});

test("provider storage refuses paths outside fixtures, including symlink parents", async () => {
  const { getPoolFilePath } = await import("../oauth-pool-storage.mjs");
  const { readCurrentProviderAuth } = await import("../oauth-pool.mjs");
  const { symlinkSync } = await import("node:fs");
  const root = process.env.AIDEVOPS_VALIDATION_ROOT;
  const link = join(root, "escaped");
  symlinkSync(tmpdir() + "/..", link);
  try {
    process.env.AIDEVOPS_OAUTH_POOL_FILE = join(root, "..", "outside.json");
    assert.throws(getPoolFilePath, /outside validation sandbox/);
    process.env.XDG_DATA_HOME = link;
    assert.throws(() => readCurrentProviderAuth("anthropic"), /outside validation sandbox/);
  } finally {
    delete process.env.AIDEVOPS_OAUTH_POOL_FILE;
    delete process.env.XDG_DATA_HOME;
  }
});
