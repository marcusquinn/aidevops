// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import "./auth-fixture.mjs";
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

const ORG_BLOCKED_BODY = JSON.stringify({
  type: "error",
  error: {
    type: "permission_error",
    message: "OAuth authentication is currently not allowed for this organization.",
    details: { error_code: "oauth_not_allowed_for_organization" },
  },
});

function createPoolFixture(t, accounts, refreshResponse = null) {
  const home = mkdtempSync(join(tmpdir(), "aidevops-provider-auth-403-"));
  const aidevopsDir = join(home, ".aidevops");
  const binDir = join(home, "bin");
  const poolPath = join(aidevopsDir, "oauth-pool.json");
  const refreshLogPath = join(home, "refresh-calls.log");
  mkdirSync(aidevopsDir, { recursive: true });
  mkdirSync(binDir, { recursive: true });
  writeFileSync(poolPath, JSON.stringify({ anthropic: accounts }, null, 2), { mode: 0o600 });

  // Fake curl ensures no test can hit the live token endpoint and records every refresh attempt.
  const payload = refreshResponse
    ? JSON.stringify(refreshResponse.body)
    : JSON.stringify({ error: "unexpected_refresh" });
  const status = refreshResponse ? refreshResponse.status : 500;
  const curlPath = join(binDir, "curl");
  writeFileSync(curlPath, [
    "#!/usr/bin/env node",
    "const fs = require('node:fs');",
    `fs.appendFileSync(${JSON.stringify(refreshLogPath)}, 'refresh\\n');`,
    `process.stdout.write('HTTP/1.1 ${status} OK\\r\\ncontent-type: application/json\\r\\n\\r\\n' + ${JSON.stringify(payload)} + '\\n${status}');`,
  ].join("\n"));
  chmodSync(curlPath, 0o755);

  const prevHome = process.env.HOME;
  const prevPool = process.env.AIDEVOPS_OAUTH_POOL_FILE;
  const prevPath = process.env.PATH;
  const prevFetch = globalThis.fetch;
  process.env.HOME = home;
  process.env.AIDEVOPS_OAUTH_POOL_FILE = poolPath;
  process.env.PATH = `${binDir}:${prevPath || ""}`;

  t.after(() => {
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevPool === undefined) delete process.env.AIDEVOPS_OAUTH_POOL_FILE;
    else process.env.AIDEVOPS_OAUTH_POOL_FILE = prevPool;
    if (prevPath === undefined) delete process.env.PATH;
    else process.env.PATH = prevPath;
    globalThis.fetch = prevFetch;
    rmSync(home, { recursive: true, force: true });
  });

  return {
    poolPath,
    readPool: () => JSON.parse(readFileSync(poolPath, "utf8")).anthropic,
    refreshCount: () => {
      try {
        return readFileSync(refreshLogPath, "utf8").trim().split("\n").filter(Boolean).length;
      } catch {
        return 0;
      }
    },
  };
}

async function loadHook(authSetCalls) {
  const { createProviderAuthHook } = await import(`../provider-auth.mjs?case=${Date.now()}-${Math.random()}`);
  return createProviderAuthHook({
    auth: {
      async set(payload) { authSetCalls.push(payload); },
    },
  });
}

function makeAccount(email, access, overrides = {}) {
  return {
    email,
    orgId: `${email}-org`,
    orgName: `${email}'s Organization`,
    access,
    refresh: `${access}-refresh`,
    expires: Date.now() + 3600_000,
    status: "idle",
    cooldownUntil: null,
    lastUsed: "2026-01-01T00:00:00.000Z",
    ...overrides,
  };
}

test("a Claude Code version gate is not a third-party billing failure (GH#43745)", async (t) => {
  const active = makeAccount("first@example.com", "first-token", { status: "active" });
  const fixture = createPoolFixture(t, [active, makeAccount("second@example.com", "second-token")]);
  const authSetCalls = [];
  let requests = 0;
  globalThis.fetch = async () => {
    requests++;
    return Response.json({
      error: {
        type: "invalid_request_error",
        message: "This third-party client needs Claude Code 2.1.290 or newer.",
        details: { error_code: "claude_code_version_too_old" },
      },
    }, { status: 400 });
  };
  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({ ...active, type: "oauth" }), { models: {} });
  const result = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(result.status, 400);
  assert.match((await result.json()).error.message, /2\.1\.290 or newer\. (Install|Update) Claude Code/);
  assert.equal(requests, 1);
  assert.equal(fixture.refreshCount(), 0);
  assert.deepEqual(authSetCalls, []);
  assert.equal(fixture.readPool()[0].status, "active");
});

test("403 oauth_not_allowed_for_organization skips refresh, marks seat auth-error, and rotates", async (t) => {
  const blocked = makeAccount("blocked@example.com", "blocked-token", { status: "active" });
  const healthy = makeAccount("healthy@example.com", "healthy-token");
  const fixture = createPoolFixture(t, [blocked, healthy]);
  const authSetCalls = [];
  const calls = [];

  globalThis.fetch = async (_input, init) => {
    const authHeader = init.headers.get("authorization");
    calls.push({ kind: "messages", authHeader });
    if (authHeader === "Bearer blocked-token") {
      return new Response(ORG_BLOCKED_BODY, { status: 403, headers: { "content-type": "application/json" } });
    }
    return new Response("ok", { status: 200 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: blocked.access,
    refresh: blocked.refresh,
    expires: blocked.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const first = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(first.status, 200);
  assert.equal(fixture.refreshCount(), 0);
  assert.deepEqual(calls, [
    { kind: "messages", authHeader: "Bearer blocked-token" },
    { kind: "messages", authHeader: "Bearer healthy-token" },
  ]);
  assert.equal(authSetCalls.length, 1);
  assert.equal(authSetCalls[0].body.access, "healthy-token");

  const pool = fixture.readPool();
  const storedBlocked = pool.find((a) => a.email === "blocked@example.com");
  const storedHealthy = pool.find((a) => a.email === "healthy@example.com");
  assert.equal(storedBlocked.status, "auth-error");
  assert.ok(storedBlocked.cooldownUntil > Date.now());
  assert.equal(storedHealthy.status, "active");

  // Session affinity stays on the rotated healthy seat on the next request.
  calls.length = 0;
  const second = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(second.status, 200);
  assert.deepEqual(calls, [{ kind: "messages", authHeader: "Bearer healthy-token" }]);
});

test("post-refresh persistent 403 marks seat auth-error and rotates instead of looping on refreshed token", async (t) => {
  const broken = makeAccount("broken@example.com", "broken-token", { status: "active" });
  const healthy = makeAccount("healthy@example.com", "healthy-token");
  const fixture = createPoolFixture(t, [broken, healthy], {
    status: 200,
    body: { access_token: "broken-token-refreshed", refresh_token: "broken-refresh-2", expires_in: 3600 },
  });
  const authSetCalls = [];
  const calls = [];

  globalThis.fetch = async (_input, init) => {
    const authHeader = init.headers.get("authorization");
    calls.push({ kind: "messages", authHeader });
    if (authHeader === "Bearer broken-token" || authHeader === "Bearer broken-token-refreshed") {
      return Response.json({ type: "error", error: { type: "permission_error", message: "Forbidden" } }, { status: 403 });
    }
    return new Response("ok", { status: 200 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: broken.access,
    refresh: broken.refresh,
    expires: broken.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const response = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(response.status, 200);
  assert.equal(fixture.refreshCount(), 1);
  assert.deepEqual(calls, [
    { kind: "messages", authHeader: "Bearer broken-token" },
    { kind: "messages", authHeader: "Bearer broken-token-refreshed" },
    { kind: "messages", authHeader: "Bearer healthy-token" },
  ]);

  const pool = fixture.readPool();
  assert.equal(pool.find((a) => a.email === "broken@example.com").status, "auth-error");
  assert.equal(pool.find((a) => a.email === "healthy@example.com").status, "active");
});

test("cascades across multiple 403 org-blocked seats until a healthy seat succeeds", async (t) => {
  const seat1 = makeAccount("seat1@example.com", "token-1", { status: "active" });
  const seat2 = makeAccount("seat2@example.com", "token-2");
  const seat3 = makeAccount("seat3@example.com", "token-3");
  const fixture = createPoolFixture(t, [seat1, seat2, seat3]);
  const authSetCalls = [];
  const seenTokens = [];

  globalThis.fetch = async (_input, init) => {
    const authHeader = init.headers.get("authorization");
    seenTokens.push(authHeader);
    if (authHeader === "Bearer token-1" || authHeader === "Bearer token-2") {
      return new Response(ORG_BLOCKED_BODY, { status: 403, headers: { "content-type": "application/json" } });
    }
    return new Response("ok", { status: 200 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: seat1.access,
    refresh: seat1.refresh,
    expires: seat1.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const response = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(response.status, 200);
  assert.equal(fixture.refreshCount(), 0);
  assert.deepEqual(seenTokens, ["Bearer token-1", "Bearer token-2", "Bearer token-3"]);

  const pool = fixture.readPool();
  assert.equal(pool.find((a) => a.email === "seat1@example.com").status, "auth-error");
  assert.equal(pool.find((a) => a.email === "seat2@example.com").status, "auth-error");
  assert.equal(pool.find((a) => a.email === "seat3@example.com").status, "active");
});

test("pre-request resolution skips a seat already marked auth-error in pool metadata", async (t) => {
  const blocked = makeAccount("blocked@example.com", "blocked-token", {
    status: "auth-error",
    cooldownUntil: Date.now() + 60_000,
  });
  const healthy = makeAccount("healthy@example.com", "healthy-token");
  const fixture = createPoolFixture(t, [blocked, healthy]);
  const authSetCalls = [];
  const seenTokens = [];

  globalThis.fetch = async (_input, init) => {
    seenTokens.push(init.headers.get("authorization"));
    return new Response("ok", { status: 200 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: blocked.access,
    refresh: blocked.refresh,
    expires: blocked.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const response = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(response.status, 200);
  assert.equal(fixture.refreshCount(), 0);
  assert.deepEqual(seenTokens, ["Bearer healthy-token"]);
});

test("returns readable 403 without stalling when all seats are org-blocked", async (t) => {
  const seat1 = makeAccount("only@example.com", "only-token", { status: "active" });
  const fixture = createPoolFixture(t, [seat1]);
  const authSetCalls = [];
  let apiCalls = 0;

  globalThis.fetch = async () => {
    apiCalls += 1;
    return new Response(ORG_BLOCKED_BODY, { status: 403, headers: { "content-type": "application/json" } });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: seat1.access,
    refresh: seat1.refresh,
    expires: seat1.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const started = Date.now();
  const response = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(response.status, 403);
  assert.equal(apiCalls, 1);
  assert.equal(fixture.refreshCount(), 0);
  const body = await response.json();
  assert.equal(body.error.details.error_code, "oauth_not_allowed_for_organization");
  assert.equal(fixture.readPool()[0].status, "auth-error");

  // Follow-up request while every seat is auth-error returns immediately without a 15s wait.
  const second = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(second.status, 403);
  assert.ok(Date.now() - started < 5_000, "all-auth-error path must not stall in exhaustion wait");
});

test("standard 401 still succeeds via in-place token refresh without rotating away", async (t) => {
  const seat1 = makeAccount("seat1@example.com", "stale-token", { status: "active" });
  const seat2 = makeAccount("seat2@example.com", "backup-token");
  const fixture = createPoolFixture(t, [seat1, seat2], {
    status: 200,
    body: { access_token: "fresh-token", refresh_token: "fresh-refresh", expires_in: 3600 },
  });
  const authSetCalls = [];
  const seenTokens = [];

  globalThis.fetch = async (_input, init) => {
    const authHeader = init.headers.get("authorization");
    seenTokens.push(authHeader);
    if (authHeader === "Bearer stale-token") {
      return Response.json({ type: "error", error: { type: "authentication_error", message: "expired" } }, { status: 401 });
    }
    return new Response("ok", { status: 200 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: seat1.access,
    refresh: seat1.refresh,
    expires: seat1.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const response = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(response.status, 200);
  assert.equal(fixture.refreshCount(), 1);
  assert.deepEqual(seenTokens, ["Bearer stale-token", "Bearer fresh-token"]);
  assert.equal(authSetCalls.length, 1);
  assert.equal(authSetCalls[0].body.access, "fresh-token");
  assert.equal(fixture.readPool().find((a) => a.email === "seat1@example.com").status, "active");
});

test("follow-up request while sole seat is auth-error from generic 403 does not re-refresh or reset backoff", async (t) => {
  const broken = makeAccount("only@example.com", "only-token", { status: "active" });
  const fixture = createPoolFixture(t, [broken], {
    status: 200,
    body: { access_token: "only-token-refreshed", refresh_token: "only-refresh-2", expires_in: 3600 },
  });
  const authSetCalls = [];
  let apiCalls = 0;

  globalThis.fetch = async () => {
    apiCalls += 1;
    return Response.json({ type: "error", error: { type: "permission_error", message: "Forbidden" } }, { status: 403 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: broken.access,
    refresh: broken.refresh,
    expires: broken.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const first = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(first.status, 403);
  assert.equal(fixture.refreshCount(), 1);
  assert.equal(apiCalls, 2);
  const cooldownAfterFirst = fixture.readPool()[0].cooldownUntil;
  assert.equal(fixture.readPool()[0].status, "auth-error");

  // Follow-up request during cooldown must not re-refresh or resurrect the seat.
  const second = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(second.status, 403);
  assert.equal(fixture.refreshCount(), 1);
  assert.equal(apiCalls, 3);
  assert.equal(fixture.readPool()[0].status, "auth-error");
  assert.equal(fixture.readPool()[0].cooldownUntil, cooldownAfterFirst);
});

test("concurrent persistent 403 does not re-refresh or clobber rotated healthy seat", async (t) => {
  const broken = makeAccount("broken@example.com", "broken-token", { status: "active" });
  const healthy = makeAccount("healthy@example.com", "healthy-token");
  const fixture = createPoolFixture(t, [broken, healthy], {
    status: 200,
    body: { access_token: "broken-token-refreshed", refresh_token: "broken-refresh-2", expires_in: 3600 },
  });
  const authSetCalls = [];
  let releaseSecond;
  const secondGate = new Promise((resolve) => { releaseSecond = resolve; });
  let initialBrokenCalls = 0;

  globalThis.fetch = async (_input, init) => {
    const authHeader = init.headers.get("authorization");
    if (authHeader === "Bearer broken-token") {
      initialBrokenCalls += 1;
      if (initialBrokenCalls === 2) await secondGate;
      return Response.json({ type: "error", error: { type: "permission_error", message: "Forbidden" } }, { status: 403 });
    }
    if (authHeader === "Bearer broken-token-refreshed") {
      return Response.json({ type: "error", error: { type: "permission_error", message: "Forbidden" } }, { status: 403 });
    }
    return new Response("ok", { status: 200 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: broken.access,
    refresh: broken.refresh,
    expires: broken.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const req1 = auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  const req2 = auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });

  const res1 = await req1;
  assert.equal(res1.status, 200);
  releaseSecond();
  const res2 = await req2;
  assert.equal(res2.status, 200);

  assert.equal(fixture.refreshCount(), 1);
  const pool = fixture.readPool();
  assert.equal(pool.find((a) => a.email === "broken@example.com").status, "auth-error");
  assert.equal(pool.find((a) => a.email === "healthy@example.com").status, "active");
  assert.equal(authSetCalls.at(-1).body.access, "healthy-token");
});

test("forceClearAllCooldowns preserves auth-error quarantine while clearing rate-limited seats", async (t) => {
  const blockedCooldown = Date.now() + 300_000;
  const blocked = makeAccount("blocked@example.com", "blocked-token", {
    status: "auth-error",
    cooldownUntil: blockedCooldown,
  });
  const limited = makeAccount("limited@example.com", "limited-token", {
    status: "rate-limited",
    cooldownUntil: Date.now() + 60_000,
  });
  const fixture = createPoolFixture(t, [blocked, limited]);

  const { forceClearAllCooldowns } = await import(`../provider-auth-pool-recovery.mjs?case=${Date.now()}-${Math.random()}`);
  forceClearAllCooldowns("exhaustion");

  const pool = fixture.readPool();
  const storedBlocked = pool.find((a) => a.email === "blocked@example.com");
  const storedLimited = pool.find((a) => a.email === "limited@example.com");
  assert.equal(storedBlocked.status, "auth-error");
  assert.equal(storedBlocked.cooldownUntil, blockedCooldown);
  assert.equal(storedLimited.status, "idle");
  assert.equal(storedLimited.cooldownUntil, 0);
});

test("rotated alternate with stale cached token recovers via one refresh instead of false auth-error", async (t) => {
  const blocked = makeAccount("blocked@example.com", "blocked-token", { status: "active" });
  const backup = makeAccount("backup@example.com", "backup-stale-token");
  const fixture = createPoolFixture(t, [blocked, backup], {
    status: 200,
    body: { access_token: "backup-fresh-token", refresh_token: "backup-refresh-2", expires_in: 3600 },
  });
  const authSetCalls = [];
  const seenTokens = [];

  globalThis.fetch = async (_input, init) => {
    const authHeader = init.headers.get("authorization");
    seenTokens.push(authHeader);
    if (authHeader === "Bearer blocked-token") {
      return new Response(ORG_BLOCKED_BODY, { status: 403, headers: { "content-type": "application/json" } });
    }
    if (authHeader === "Bearer backup-stale-token") {
      return Response.json({ type: "error", error: { type: "authentication_error", message: "expired" } }, { status: 401 });
    }
    return new Response("ok", { status: 200 });
  };

  const hook = await loadHook(authSetCalls);
  const auth = await hook.loader(async () => ({
    type: "oauth",
    access: blocked.access,
    refresh: blocked.refresh,
    expires: blocked.expires,
  }), { models: { "claude-haiku-5-5": {} } });

  const response = await auth.fetch("https://api.anthropic.com/v1/messages", { method: "POST", body: "{}" });
  assert.equal(response.status, 200);
  assert.equal(fixture.refreshCount(), 1);
  assert.deepEqual(seenTokens, ["Bearer blocked-token", "Bearer backup-stale-token", "Bearer backup-fresh-token"]);
  const pool = fixture.readPool();
  assert.equal(pool.find((a) => a.email === "blocked@example.com").status, "auth-error");
  assert.equal(pool.find((a) => a.email === "backup@example.com").status, "active");
});
