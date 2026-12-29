import "./auth-fixture.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { interpretOpenAIValidityStatus } from "../oauth-pool-health-check.mjs";

function loadModule() {
  return import(`../openai-provider-auth.mjs?test=${Date.now()}-${Math.random()}`);
}

function runProviderScript(prefix, script) {
  const home = mkdtempSync(join(tmpdir(), prefix));
  execFileSync(process.execPath, ["--input-type=module", "--eval", script], {
    cwd: join(import.meta.dirname, ".."),
    // The V2 launcher exports an absolute shared pool path that overrides HOME.
    env: {
      ...process.env, HOME: home, XDG_DATA_HOME: join(home, ".local", "share"),
      AIDEVOPS_OAUTH_POOL_FILE: join(home, ".aidevops", "oauth-pool.json"),
    },
    stdio: "pipe",
  });
}

test("installed guard records definite Codex model rejections without swapping workload models", () => {
  runProviderScript("openai-model-fallback-", String.raw`
    import assert from "node:assert/strict";
    const { installOpenAIProviderFetchRotation } = await import("./openai-provider-auth.mjs?fallback=" + Math.random());
    const { isModelUnavailable, authSignatureFromHeaders } = await import("./model-unavailability.mjs");
    const headers = { authorization: "Bearer test-secret", "chatgpt-account-id": "test-account", "content-type": "application/json" };
    let calls = 0;
    globalThis.fetch = async () => {
      calls++;
      return new Response(JSON.stringify({ error: { code: "model_not_found" }, detail: "preserve this body" }), {
        status: 400,
        headers: { "content-type": "application/json", "x-review": "keep" },
      });
    };
    installOpenAIProviderFetchRotation({});
    const logs = [];
    const consoleError = console.error;
    console.error = (...args) => logs.push(args.join(" "));
    const original = { model: "gpt-6.1-sol", input: "private prompt", stream: true, store: false };
    const response = await fetch("https://chatgpt.com/backend-api/codex/responses", {
      method: "POST", headers, body: JSON.stringify(original), credentials: "omit",
    });
    assert.equal(calls, 1);
    assert.equal(response.status, 400);
    assert.equal(response.headers.get("x-review"), "keep");
    assert.deepEqual(await response.json(), { error: { code: "model_not_found" }, detail: "preserve this body" });
    assert.equal(isModelUnavailable("openai/gpt-6.1-sol", authSignatureFromHeaders(new Headers(headers))), true);
    console.error = consoleError;
    const logged = logs.join("\n");
    assert.match(logged, /model unavailable for current auth requested=openai\/gpt-6\.1-sol/);
    for (const secret of ["test-secret", "test-account", "private prompt", authSignatureFromHeaders(new Headers(headers))]) {
      assert.equal(logged.includes(secret), false);
    }

    calls = 0;
    globalThis.fetch = async () => {
      calls++;
      return new Response(JSON.stringify({ error: { code: "permission_denied" } }), { status: 403 });
    };
    const permission = await fetch("https://chatgpt.com/backend-api/codex/responses", {
      method: "POST", headers, body: JSON.stringify(original), credentials: "omit",
    });
    assert.equal(calls, 1);
    assert.equal(permission.status, 403);
  `);
});

test("detects OpenAI provider requests only", async () => {
  const { isOpenAIProviderRequest, isOpenAITokenRefreshRequest } = await loadModule();
  assert.equal(isOpenAIProviderRequest("https://api.openai.com/v1/chat/completions"), true);
  assert.equal(isOpenAIProviderRequest("https://chatgpt.com/backend-api/codex/responses"), true);
  assert.equal(isOpenAIProviderRequest("https://api.openai.com/dashboard"), false);
  assert.equal(isOpenAIProviderRequest("https://chatgpt.com/backend-api/accounts"), false);
  assert.equal(isOpenAIProviderRequest("https://example.com/v1/chat/completions"), false);
  assert.equal(isOpenAITokenRefreshRequest("https://auth.openai.com/oauth/token"), true);
  assert.equal(isOpenAITokenRefreshRequest("https://api.openai.com/v1/responses"), false);
});

test("detects OpenAI usage-limit responses", async () => {
  const { isOpenAIAuthFailureResponse, isOpenAIUsageLimitResponse } = await loadModule();
  const quota = new Response(JSON.stringify({ error: { code: "insufficient_quota", message: "Usage limit reached" } }), {
    status: 403,
    headers: { "content-type": "application/json" },
  });
  assert.equal(await isOpenAIUsageLimitResponse(quota), true);
  assert.equal(await isOpenAIAuthFailureResponse(quota), false);
  assert.equal(await isOpenAIAuthFailureResponse(new Response("unauthorized", { status: 401 })), true);
  assert.equal(await isOpenAIAuthFailureResponse(new Response(JSON.stringify({
    error: { message: "Provided authentication token is expired. Please sign in again" },
  }), {
    status: 403,
    headers: { "content-type": "application/json" },
  })), true);
  assert.equal(await isOpenAIAuthFailureResponse(new Response(JSON.stringify({
    error: { message: "Access forbidden by workspace policy" },
  }), {
    status: 403,
    headers: { "content-type": "application/json" },
  })), false);
  assert.equal(await isOpenAIUsageLimitResponse(new Response("ok", { status: 200 })), false);
});

test("sizes usage-limit cooldowns from the ChatGPT reset and separates quota from rate limits (GH#40921)", async () => {
  const { openAIUsageLimitInfo } = await loadModule();
  const now = 1_800_000_000_000;
  const json = (error, status = 429) => new Response(JSON.stringify({ error }), {
    status, headers: { "content-type": "application/json" },
  });
  const reset = now / 1000 + 3 * 3600;
  assert.deepEqual(await openAIUsageLimitInfo(json({ type: "usage_limit_reached", resets_at: reset }), now),
    { quota: true, cooldownMs: 3 * 3600_000, resetAt: now + 3 * 3600_000 });
  // Untyped JSON text, relative reset: the cooldown is capped at 8 days, the
  // stated reset is reported as stated.
  assert.deepEqual(await openAIUsageLimitInfo(new Response(JSON.stringify({ error: {
    type: "usage_limit_reached", resets_in_seconds: 30 * 24 * 3600,
  } }), { status: 429 }), now), { quota: true, cooldownMs: 8 * 24 * 3600_000, resetAt: now + 30 * 24 * 3600_000 });
  const transient = await openAIUsageLimitInfo(json({ code: "rate_limit_exceeded", message: "Rate limit reached" }), now);
  assert.deepEqual(transient, { quota: false, cooldownMs: 300_000, resetAt: 0 });
  // A transient code wins over "quota" wording in its message.
  assert.equal((await openAIUsageLimitInfo(json({
    code: "rate_limit_exceeded", message: "Per-minute request quota exceeded",
  }), now)).quota, false);
  assert.equal((await openAIUsageLimitInfo(new Response("usage limit", { status: 429 }), now)).quota, true);
});

test("compaction exhaustion notice offers restart only when a usable model exists (GH#40921)", async () => {
  const { compactionExhaustedNotice } = await import("../compaction-route-notice.mjs");
  const routed = compactionExhaustedNotice({ from: "openai/gpt-6-luna", to: "anthropic/claude-haiku-5-5" });
  assert.match(routed.message, /Restart OpenCode and reopen the session to compact on anthropic\/claude-haiku-5-5/);
  const stranded = compactionExhaustedNotice({ from: "openai/gpt-6-luna", to: "", noFallback: true });
  assert.doesNotMatch(stranded.message, /Restart OpenCode/);
  assert.match(stranded.message, /Connect another provider/);
});

test("an exhausted single-account pool moves compaction off OpenAI and notifies once (GH#40921)", () => {
  runProviderScript("openai-compaction-quota-", String.raw`
    import assert from "node:assert/strict";
    import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
    import { join } from "node:path";

    const home = process.env.HOME;
    mkdirSync(join(home, ".aidevops"), { recursive: true });
    const poolPath = join(home, ".aidevops", "oauth-pool.json");
    writeFileSync(poolPath, JSON.stringify({ openai: [{
      email: "only@example.com", access: "only-token", refresh: "only-refresh",
      expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0,
    }] }));
    const authDir = join(process.env.XDG_DATA_HOME, "opencode");
    mkdirSync(authDir, { recursive: true });
    writeFileSync(join(authDir, "auth.json"), JSON.stringify({
      openai: { type: "oauth", access: "only-token", refresh: "only-refresh", expires: Date.now() + 3600_000 },
    }));

    const { applyCompactionRouting } = await import("./compaction-routing.mjs");
    const routing = { tiers: { simple: { models: ["openai/gpt-6-luna", "anthropic/claude-haiku-5-5"] } } };
    const provider = { openai: { models: { "gpt-6-luna": { limit: { input: 260000 } } } } };
    const opts = { policy: null, localProviders: [], hasCredentials: () => true, isUnavailable: () => false, workerSandbox: false };
    const running = { provider };
    assert.equal(applyCompactionRouting(running, routing, opts), true);
    assert.equal(running.agent.compaction.model, "openai/gpt-6-luna");

    const resetAt = Math.floor(Date.now() / 1000) + 2 * 3600;
    const toasts = [];
    const logs = [];
    console.error = (...args) => logs.push(args.map(String).join(" "));
    globalThis.fetch = async () => new Response(JSON.stringify({ error: {
      type: "usage_limit_reached", message: "The usage limit has been reached", resets_at: resetAt,
    } }), { status: 429, headers: { "content-type": "application/json" } });
    const { installOpenAIProviderFetchRotation } = await import("./openai-provider-auth.mjs?quota=" + Math.random());
    installOpenAIProviderFetchRotation({
      auth: { set: async () => ({}) },
      tui: { showToast: async ({ body }) => { toasts.push(body); } },
    });
    const request = () => fetch("https://chatgpt.com/backend-api/codex/responses", {
      method: "POST", headers: { authorization: "Bearer only-token" },
      body: JSON.stringify({ model: "gpt-6-luna", input: "summarize" }),
    });
    assert.equal((await request()).status, 429);
    for (let i = 0; i < 100 && toasts.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));

    const account = JSON.parse(readFileSync(poolPath, "utf-8")).openai[0];
    assert.equal(account.status, "rate-limited");
    assert.ok(Math.abs(account.cooldownUntil - resetAt * 1000) < 5000, "cooldown follows resets_at");
    assert.equal(account.usageResetAt, resetAt * 1000, "stated reset kept beside the cooldown");
    assert.equal(toasts.length, 1);
    assert.equal(toasts[0].variant, "warning");
    assert.match(toasts[0].message, /openai\/gpt-6-luna hit its usage limit \(resets /);
    assert.match(toasts[0].message, /Restart OpenCode and reopen the session to compact on anthropic\/claude-haiku-5-5/);
    assert.equal(running.agent.compaction.model, "anthropic/claude-haiku-5-5", "tracked config re-routed");
    assert.ok(logs.some((line) => line.includes("compaction: openai/gpt-6-luna usage-limited")));

    // A new instance reads the exhausted pool and starts on Haiku.
    const fresh = { provider };
    assert.equal(applyCompactionRouting(fresh, routing, opts), true);
    assert.equal(fresh.agent.compaction.model, "anthropic/claude-haiku-5-5");

    // Notified once per window model.
    assert.equal((await request()).status, 429);
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(toasts.length, 1);
  `);
});

test("describes the Platform API probe accurately for ChatGPT OAuth", () => {
  assert.equal(interpretOpenAIValidityStatus(200), "OK");
  assert.match(interpretOpenAIValidityStatus(401), /force refresh/);
  assert.match(interpretOpenAIValidityStatus(403), /does not validate ChatGPT OAuth/);
});

test("injects optional intent into OpenAI provider tool-schema variants", async () => {
  const { transformOpenAIRequestBody } = await loadModule();
  const source = JSON.stringify({
    tools: [
      {
        type: "function",
        name: "read_file",
        parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
      },
      {
        type: "function",
        function: {
          name: "run_command",
          parameters: { type: "object", properties: { command: { type: "string" } }, required: ["command"] },
        },
      },
      { type: "web_search_preview" },
    ],
  });

  const transformed = JSON.parse(transformOpenAIRequestBody(source));
  assert.equal(transformed.tools[0].parameters.properties.agent__intent.type, "string");
  assert.deepEqual(transformed.tools[0].parameters.required, ["path"]);
  assert.equal(transformed.tools[1].function.parameters.properties.agent__intent.type, "string");
  assert.deepEqual(transformed.tools[1].function.parameters.required, ["command"]);
  assert.deepEqual(transformed.tools[2], { type: "web_search_preview" });
  assert.equal(transformOpenAIRequestBody("not-json"), "not-json");
});

test("installed fetch guard rotates on response failures and pre-request cooldowns", async () => {
  const script = String.raw`
    import assert from "node:assert/strict";
    import { chmodSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
    import { join } from "node:path";
    import { zstdDecompressSync } from "node:zlib";

    const home = process.env.HOME;
    const aidevopsDir = join(home, ".aidevops");
    mkdirSync(aidevopsDir, { recursive: true });
    const poolPath = join(aidevopsDir, "oauth-pool.json");
    const binPath = join(home, "bin");
    const curlPath = join(binPath, "curl");
    mkdirSync(binPath, { recursive: true });
    writeFileSync(curlPath, "#!/usr/bin/env node\nprocess.stdout.write(process.env.AIDEVOPS_TEST_CURL_RESPONSE || '')\n");
    chmodSync(curlPath, 0o755);
    process.env.PATH = binPath + ":" + process.env.PATH;

    function setTokenEndpointResponse(status, payload) {
      process.env.AIDEVOPS_TEST_CURL_RESPONSE =
        "HTTP/1.1 " + status + " Test\r\ncontent-type: application/json\r\n\r\n" +
        JSON.stringify(payload) + "\n" + status;
    }

    const logs = [];
    console.error = (...args) => logs.push(args.map(String).join(" "));

    async function withInstalledGuard(pool, fetchImpl, request) {
      writeFileSync(poolPath, JSON.stringify(pool));
      logs.length = 0;
      const calls = [];
      globalThis.fetch = async (input, init) => fetchImpl(input, init, calls);
      const authWrites = [];
      const { installOpenAIProviderFetchRotation } = await import("./openai-provider-auth.mjs?case=" + Math.random());
      installOpenAIProviderFetchRotation({
        auth: { set: async (entry) => authWrites.push(entry) },
      }, { version: "9.9.9" });
      const response = await fetch(request.input ?? request.url, request.init);
      const codexLines = logs.filter((line) => line.includes("OpenAI provider: codex request"));
      return { response, calls, authWrites, logs: [...logs], codexLines, pool: JSON.parse(readFileSync(poolPath, "utf-8")) };
    }

    // GH#34562: diagnostic lines carry metadata only.
    function assertMetadataOnly(line) {
      for (const forbidden of ["@", "Bearer", "token", "acct_", "chatgpt.com", "backend-api", "xxxx"]) {
        assert.equal(line.includes(forbidden), false, "diagnostic leaked " + forbidden + ": " + line);
      }
    }

    const responseRotation = await withInstalledGuard({
      openai: [
        { email: "limited@example.com", access: "limited-token", refresh: "limited-refresh", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z" },
        { email: "healthy@example.com", access: "healthy-token", refresh: "healthy-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_healthy" },
      ],
    }, async (input, init, calls) => {
      calls.push({
        authorization: new Headers(init?.headers).get("authorization"),
        encoding: new Headers(init?.headers).get("content-encoding"),
        body: JSON.parse(String(init?.body || "{}")),
      });
      if (calls.length === 1) {
        return new Response(JSON.stringify({ error: { code: "insufficient_quota", message: "usage limit" } }), {
          status: 403,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response("ok", { status: 200 });
    }, {
      url: "https://api.openai.com/v1/chat/completions",
      init: {
        method: "POST",
        headers: { authorization: "Bearer limited-token" },
        body: JSON.stringify({ tools: [{
          type: "function",
          function: {
            name: "read_file",
            parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
          },
        }] }),
      },
    });

    assert.equal(responseRotation.response.status, 200);
    assert.deepEqual(responseRotation.calls.map((call) => call.authorization), ["Bearer limited-token", "Bearer healthy-token"]);
    for (const call of responseRotation.calls) {
      const parameters = call.body.tools[0].function.parameters;
      assert.equal(parameters.properties.agent__intent.type, "string");
      assert.deepEqual(parameters.required, ["path"]);
    }
    assert.equal(responseRotation.pool.openai[0].status, "rate-limited");
    assert.equal(responseRotation.pool.openai[1].status, "active");
    assert.equal(responseRotation.authWrites[0].path.id, "openai");
    assert.equal(responseRotation.authWrites[0].body.accountId, "acct_healthy");
    for (const call of responseRotation.calls) assert.equal(call.encoding, null);

    // GH#34414: Codex backend bodies are zstd-compressed on every attempt.
    const codexSource = JSON.stringify({ input: "x".repeat(1_100_000), tools: [{
      type: "function",
      name: "read_file",
      parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
    }] });
    const codexCompression = await withInstalledGuard({
      openai: [
        { email: "limited@example.com", access: "limited-token", refresh: "limited-refresh", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z" },
        { email: "healthy@example.com", access: "healthy-token", refresh: "healthy-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_healthy" },
      ],
    }, async (input, init, calls) => {
      const headers = new Headers(init?.headers);
      const bytes = init?.body instanceof Uint8Array ? init.body : null;
      calls.push({
        authorization: headers.get("authorization"),
        encoding: headers.get("content-encoding"),
        length: headers.get("content-length"),
        size: bytes?.byteLength ?? -1,
        body: bytes ? JSON.parse(zstdDecompressSync(bytes).toString("utf8")) : null,
      });
      if (calls.length === 1) return new Response("usage limit", { status: 429 });
      return new Response("ok", { status: 200 });
    }, {
      url: "https://chatgpt.com/backend-api/codex/responses",
      init: {
        method: "POST",
        headers: { authorization: "Bearer limited-token", "content-length": String(codexSource.length) },
        body: codexSource,
      },
    });
    assert.equal(codexCompression.response.status, 200);
    assert.deepEqual(codexCompression.calls.map((call) => call.authorization), ["Bearer limited-token", "Bearer healthy-token"]);
    for (const call of codexCompression.calls) {
      assert.equal(call.encoding, "zstd");
      assert.equal(call.length, null);
      assert.ok(call.size > 0 && call.size < 1_048_576, "compressed body stays below the 1 MiB proxy limit");
      assert.equal(call.body.input.length, 1_100_000);
      assert.equal(call.body.tools[0].parameters.properties.agent__intent.type, "string");
    }
    // Compressed requests that end without a 5xx stay out of the log.
    assert.deepEqual(codexCompression.codexLines, []);
    const installLine = codexCompression.logs.find((line) => line.includes("fetch guard installed"));
    assert.match(installLine, /version=9\.9\.9 runtime=(bun|node)-\S+ zstd=(bun|node|none) codex_compression=enabled/);

    // GH#34562: a Codex 5xx records the compression decision and every attempt.
    const codexUpstreamFailure = await withInstalledGuard({
      openai: [
        { email: "limited@example.com", access: "limited-token", refresh: "limited-refresh", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z", accountId: "acct_limited" },
        { email: "healthy@example.com", access: "healthy-token", refresh: "healthy-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_healthy" },
      ],
    }, async (input, init, calls) => {
      calls.push(new Headers(init?.headers).get("content-encoding"));
      if (calls.length === 1) return new Response("usage limit", { status: 429 });
      return new Response("upstream connect error or disconnect/reset before headers", {
        status: 503,
        headers: { "cf-ray": "8f00test-LHR" },
      });
    }, {
      url: "https://chatgpt.com/backend-api/codex/responses?client=test",
      init: { method: "POST", headers: { authorization: "Bearer limited-token", "chatgpt-account-id": "acct_limited" }, body: codexSource },
    });
    assert.equal(codexUpstreamFailure.response.status, 503);
    assert.deepEqual(codexUpstreamFailure.calls, ["zstd", "zstd"]);
    assert.equal(codexUpstreamFailure.codexLines.length, 1);
    const failureLine = codexUpstreamFailure.codexLines[0];
    assert.match(failureLine, /endpoint=responses reason=applied original_bytes=\d{7} encoded_bytes=\d+ encoding=zstd compressor=(bun|node)/);
    assert.match(failureLine, /attempts=initial:429,usage-rotate:503 request_id=8f00test-LHR$/);
    assertMetadataOnly(failureLine);

    // Transport errors are recorded with their code and still propagate.
    const codexTransportError = await withInstalledGuard({
      openai: [{ email: "healthy@example.com", access: "healthy-token", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0 }],
    }, async () => {
      throw Object.assign(new TypeError("fetch failed"), { cause: { code: "ECONNRESET" } });
    }, {
      url: "https://chatgpt.com/backend-api/codex/responses",
      init: { method: "POST", headers: { authorization: "Bearer healthy-token" }, body: "{}" },
    }).catch((error) => ({ error, codexLines: logs.filter((line) => line.includes("codex request")) }));
    assert.equal(codexTransportError.error?.message, "fetch failed");
    assert.equal(codexTransportError.codexLines.length, 1);
    assert.match(codexTransportError.codexLines[0], /reason=applied .*attempts=initial:fetch-error request_id=none error=ECONNRESET$/);

    process.env.AIDEVOPS_CODEX_REQUEST_COMPRESSION = "0";
    const codexOptOut = await withInstalledGuard({
      openai: [{ email: "healthy@example.com", access: "healthy-token", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0 }],
    }, async (input, init, calls) => {
      calls.push({ encoding: new Headers(init?.headers).get("content-encoding"), body: init?.body });
      return new Response("ok", { status: 200 });
    }, {
      url: "https://chatgpt.com/backend-api/codex/responses",
      init: { method: "POST", headers: { authorization: "Bearer healthy-token" }, body: "{}" },
    });
    assert.deepEqual(codexOptOut.calls, [{ encoding: null, body: "{}" }]);
    assert.deepEqual(codexOptOut.codexLines, []);

    // An uncompressed Codex body above 1 MiB is logged even when it succeeds.
    const codexOversizeOptOut = await withInstalledGuard({
      openai: [{ email: "healthy@example.com", access: "healthy-token", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0 }],
    }, async () => new Response("ok", { status: 200 }), {
      url: "https://chatgpt.com/backend-api/codex/responses",
      init: { method: "POST", headers: { authorization: "Bearer healthy-token" }, body: codexSource },
    });
    delete process.env.AIDEVOPS_CODEX_REQUEST_COMPRESSION;
    assert.equal(codexOversizeOptOut.codexLines.length, 1);
    assert.match(codexOversizeOptOut.codexLines[0], /reason=disabled original_bytes=(\d+) encoded_bytes=\1 encoding=identity .*attempts=initial:200/);
    assertMetadataOnly(codexOversizeOptOut.codexLines[0]);

    const requestSource = JSON.stringify({ tools: [{
      type: "function",
      name: "read_file",
      parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
    }] });
    const requestInput = new Request("https://api.openai.com/v1/responses", {
      method: "POST",
      headers: { authorization: "Bearer healthy-token" },
      body: requestSource,
    });
    const requestTransform = await withInstalledGuard({
      openai: [{ email: "healthy@example.com", access: "healthy-token", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0 }],
    }, async (input, init, calls) => {
      calls.push(await new Request(input, init).text());
      return new Response("ok", { status: 200 });
    }, { input: requestInput });
    assert.equal(JSON.parse(requestTransform.calls[0]).tools[0].parameters.properties.agent__intent.type, "string");

    const transformedInheritedInit = Object.create({
      body: requestSource,
      method: "PUT",
      headers: { authorization: "Bearer inherited-token", "x-request-source": "inherited" },
    });
    const inheritedTransform = await withInstalledGuard({
      openai: [{ email: "inherited@example.com", access: "inherited-token", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0 }],
    }, async (input, init, calls) => {
      const normalized = new Request(input, init);
      calls.push({
        method: normalized.method,
        authorization: normalized.headers.get("authorization"),
        source: normalized.headers.get("x-request-source"),
        body: await normalized.text(),
      });
      return new Response("ok", { status: 200 });
    }, { input: requestInput, init: transformedInheritedInit });
    assert.equal(inheritedTransform.calls[0].method, "PUT");
    assert.equal(inheritedTransform.calls[0].authorization, "Bearer inherited-token");
    assert.equal(inheritedTransform.calls[0].source, "inherited");
    assert.equal(JSON.parse(inheritedTransform.calls[0].body).tools[0].parameters.properties.agent__intent.type, "string");

    const inheritedInit = Object.create({ body: "inherited-override" });
    const overrideCases = [
      { init: { body: "" }, expected: "" },
      { init: { body: new URLSearchParams({ payload: "replacement" }) }, expected: "payload=replacement" },
      { init: inheritedInit, expected: "inherited-override" },
    ];
    for (const overrideCase of overrideCases) {
      const overrideInput = new Request("https://api.openai.com/v1/responses", {
        method: "POST",
        headers: { authorization: "Bearer healthy-token" },
        body: requestSource,
      });
      const overrideResult = await withInstalledGuard({
        openai: [{ email: "healthy@example.com", access: "healthy-token", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0 }],
      }, async (input, init, calls) => {
        calls.push(await new Request(input, init).text());
        return new Response("ok", { status: 200 });
      }, { input: overrideInput, init: overrideCase.init });
      assert.equal(overrideResult.calls[0], overrideCase.expected);
    }

    const tokenRefreshRecovery = await withInstalledGuard({
      openai: [
        { email: "expired@example.com", access: "expired-token", refresh: "expired-refresh", expires: 1, status: "active", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z" },
        { email: "fallback@example.com", access: "fallback-token", refresh: "fallback-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_fallback" },
      ],
    }, async (input, init, calls) => {
      calls.push({ url: String(input), body: String(init?.body || "") });
      return new Response(JSON.stringify({ error: "invalid_grant" }), {
        status: 401,
        headers: { "content-type": "application/json" },
      });
    }, {
      url: "https://auth.openai.com/oauth/token",
      init: {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({ grant_type: "refresh_token", refresh_token: "expired-refresh", client_id: "app_test" }).toString(),
      },
    });

    const recoveredTokenPayload = await tokenRefreshRecovery.response.json();
    assert.equal(tokenRefreshRecovery.response.status, 200);
    assert.equal(recoveredTokenPayload.access_token, "fallback-token");
    assert.equal(recoveredTokenPayload.refresh_token, "fallback-refresh");
    assert.equal(tokenRefreshRecovery.pool.openai[0].status, "auth-error");
    assert.equal(tokenRefreshRecovery.pool.openai[1].status, "active");
    assert.equal(tokenRefreshRecovery.authWrites[0].path.id, "openai");
    assert.equal(tokenRefreshRecovery.authWrites[0].body.access, "fallback-token");
    assert.equal(tokenRefreshRecovery.authWrites[0].body.accountId, "acct_fallback");

    const cooldownPreflight = await withInstalledGuard({
      openai: [
        { email: "cooldown@example.com", access: "cooldown-token", refresh: "cooldown-refresh", expires: Date.now() + 3600_000, status: "rate-limited", cooldownUntil: Date.now() + 4 * 86400_000, lastUsed: "2026-01-02T00:00:00Z" },
        { email: "fresh@example.com", access: "fresh-token", refresh: "fresh-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z" },
      ],
    }, async (input, init, calls) => {
      calls.push(new Headers(init?.headers).get("authorization"));
      return new Response("ok", { status: 200 });
    }, {
      url: "https://api.openai.com/v1/responses",
      init: { method: "POST", headers: { authorization: "Bearer cooldown-token" }, body: "{}" },
    });

    assert.equal(cooldownPreflight.response.status, 200);
    assert.deepEqual(cooldownPreflight.calls, ["Bearer fresh-token"]);

    setTokenEndpointResponse(200, {
      access_token: "refreshed-token",
      refresh_token: "refreshed-refresh",
      expires_in: 3600,
    });
    const rejectedFutureToken = await withInstalledGuard({
      openai: [
        { email: "future@example.com", access: "future-token", refresh: "future-refresh", expires: Date.now() + 9 * 86400_000, status: "active", cooldownUntil: 0 },
      ],
    }, async (input, init, calls) => {
      calls.push({
        authorization: new Headers(init?.headers).get("authorization"),
        accountId: new Headers(init?.headers).get("chatgpt-account-id"),
      });
      if (calls.length === 1) {
        return new Response(JSON.stringify({
          error: { message: "Provided authentication token is expired. Please sign in again" },
        }), { status: 403, headers: { "content-type": "application/json" } });
      }
      return new Response("ok", { status: 200 });
    }, {
      url: "https://chatgpt.com/backend-api/codex/responses",
      init: {
        method: "POST",
        headers: { authorization: "Bearer future-token", "chatgpt-account-id": "acct_future" },
        body: "{}",
      },
    });

    assert.equal(rejectedFutureToken.response.status, 200);
    assert.deepEqual(rejectedFutureToken.calls, [
      { authorization: "Bearer future-token", accountId: "acct_future" },
      { authorization: "Bearer refreshed-token", accountId: "acct_future" },
    ]);
    assert.equal(rejectedFutureToken.pool.openai[0].access, "refreshed-token");
    assert.equal(rejectedFutureToken.pool.openai[0].refresh, "refreshed-refresh");
    assert.equal(rejectedFutureToken.pool.openai[0].status, "active");
    assert.equal(rejectedFutureToken.pool.openai[0].accountId, "acct_future");
    assert.equal(rejectedFutureToken.authWrites.length, 1);

    setTokenEndpointResponse(401, { error: "invalid_grant" });
    const failedRefreshFallback = await withInstalledGuard({
      openai: [
        { email: "rejected@example.com", access: "rejected-token", refresh: "rejected-refresh", expires: Date.now() + 9 * 86400_000, status: "active", cooldownUntil: 0, accountId: "acct_rejected" },
        { email: "fallback@example.com", access: "fallback-token", refresh: "fallback-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, accountId: "acct_fallback" },
      ],
    }, async (input, init, calls) => {
      calls.push({
        authorization: new Headers(init?.headers).get("authorization"),
        accountId: new Headers(init?.headers).get("chatgpt-account-id"),
      });
      if (calls.length === 1) {
        return new Response(JSON.stringify({ error: { code: "invalid_token" } }), {
          status: 403,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response("ok", { status: 200 });
    }, {
      url: "https://chatgpt.com/backend-api/codex/responses",
      init: {
        method: "POST",
        headers: { authorization: "Bearer rejected-token", "chatgpt-account-id": "acct_rejected" },
        body: "{}",
      },
    });

    assert.equal(failedRefreshFallback.response.status, 200);
    assert.deepEqual(failedRefreshFallback.calls, [
      { authorization: "Bearer rejected-token", accountId: "acct_rejected" },
      { authorization: "Bearer fallback-token", accountId: "acct_fallback" },
    ]);
    assert.equal(failedRefreshFallback.pool.openai[0].status, "auth-error");
    assert.equal(failedRefreshFallback.pool.openai[1].status, "active");

    setTokenEndpointResponse(200, {
      access_token: "once-refreshed-token",
      refresh_token: "once-refreshed-refresh",
      expires_in: 3600,
    });
    const boundedRetry = await withInstalledGuard({
      openai: [
        { email: "bounded@example.com", access: "bounded-token", refresh: "bounded-refresh", expires: Date.now() + 9 * 86400_000, status: "active", cooldownUntil: 0, accountId: "acct_bounded" },
      ],
    }, async (input, init, calls) => {
      calls.push(new Headers(init?.headers).get("authorization"));
      return new Response(JSON.stringify({ error: { message: "authentication token is expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      });
    }, {
      url: "https://chatgpt.com/backend-api/codex/responses",
      init: { method: "POST", headers: { authorization: "Bearer bounded-token" }, body: "{}" },
    });

    assert.equal(boundedRetry.response.status, 401);
    assert.deepEqual(boundedRetry.calls, ["Bearer bounded-token", "Bearer once-refreshed-token"]);
    assert.equal(boundedRetry.pool.openai[0].status, "auth-error");

    const unrelatedApiKey = await withInstalledGuard({
      openai: [
        { email: "pool@example.com", access: "pool-token", refresh: "pool-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0 },
      ],
    }, async (input, init, calls) => {
      calls.push(new Headers(init?.headers).get("authorization"));
      return new Response("unauthorized", { status: 401 });
    }, {
      url: "https://api.openai.com/v1/responses",
      init: { method: "POST", headers: { authorization: "Bearer unrelated-api-key" }, body: "{}" },
    });

    assert.equal(unrelatedApiKey.response.status, 401);
    assert.deepEqual(unrelatedApiKey.calls, ["Bearer unrelated-api-key"]);
    assert.equal(unrelatedApiKey.authWrites.length, 0);
    assert.equal(unrelatedApiKey.pool.openai[0].status, "idle");

    const unrelatedLimitedApiKey = await withInstalledGuard({
      openai: [
        { email: "pool@example.com", access: "pool-token", refresh: "pool-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0 },
      ],
    }, async (input, init, calls) => {
      calls.push(new Headers(init?.headers).get("authorization"));
      return new Response(JSON.stringify({ error: { code: "insufficient_quota" } }), {
        status: 429,
        headers: { "content-type": "application/json" },
      });
    }, {
      url: "https://api.openai.com/v1/responses",
      init: { method: "POST", headers: { authorization: "Bearer unrelated-api-key" }, body: "{}" },
    });

    assert.equal(unrelatedLimitedApiKey.response.status, 429);
    assert.deepEqual(unrelatedLimitedApiKey.calls, ["Bearer unrelated-api-key"]);
    assert.equal(unrelatedLimitedApiKey.authWrites.length, 0);
    assert.equal(unrelatedLimitedApiKey.pool.openai[0].status, "idle");

    const genericServerFailure = await withInstalledGuard({
      openai: [
        { email: "active@example.com", access: "active-token", refresh: "active-refresh", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z" },
      ],
    }, async (input, init, calls) => {
      calls.push(new Headers(init?.headers).get("authorization"));
      return new Response(JSON.stringify({ error: { code: "server_is_overloaded" } }), {
        status: 503,
        headers: { "content-type": "application/json" },
      });
    }, {
      url: "https://api.openai.com/v1/responses",
      init: { method: "POST", headers: { authorization: "Bearer active-token" }, body: "{}" },
    });

    assert.equal(genericServerFailure.response.status, 503);
    assert.deepEqual(genericServerFailure.calls, ["Bearer active-token"]);
    assert.equal(genericServerFailure.authWrites.length, 0);
    assert.deepEqual(genericServerFailure.codexLines, [], "Platform API requests are not Codex diagnostics");

  `;
  runProviderScript("aidevops-openai-rotation-", script);
});

test("failed OpenAI auth adoption does not rotate requests or environment", () => {
  runProviderScript("openai-auth-adoption-", String.raw`
    import assert from "node:assert/strict";
    import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
    import { join } from "node:path";
    const dir = join(process.env.HOME, ".aidevops");
    mkdirSync(dir, { recursive: true });
    const path = join(dir, "oauth-pool.json");
    const old = { email: "old@example.com", access: "old-token", refresh: "old-refresh", expires: Date.now() + 3600000, status: "active" };
    const next = { email: "next@example.com", access: "next-token", refresh: "next-refresh", expires: Date.now() + 3600000, status: "idle" };
    writeFileSync(path, JSON.stringify({ openai: [old, next] }));
    process.env.OPENAI_API_KEY = "original";
    delete process.env.AIDEVOPS_OPENAI_API_KEY_SOURCE;
    const { applyOpenAIPoolAccount, injectOpenAIPoolToken } = await import("./oauth-pool.mjs");
    for (const set of [async () => { throw new Error("failed"); }, async () => ({ error: { message: "failed" } })]) {
      assert.equal(await applyOpenAIPoolAccount({ auth: { set } }, next), false);
      assert.equal(await injectOpenAIPoolToken({ auth: { set } }), false);
      assert.equal(process.env.OPENAI_API_KEY, "original");
      assert.equal(process.env.AIDEVOPS_OPENAI_API_KEY_SOURCE, undefined);
      assert.equal(JSON.parse(readFileSync(path)).openai[1].status, "idle");
    }
    const calls = [];
    globalThis.fetch = async (input, init) => {
      calls.push(new Headers(init.headers).get("authorization"));
      return new Response(JSON.stringify({ error: { code: "insufficient_quota" } }), { status: 429 });
    };
    const { installOpenAIProviderFetchRotation } = await import("./openai-provider-auth.mjs");
    installOpenAIProviderFetchRotation({ auth: { set: async () => { throw new Error("failed"); } } });
    const response = await fetch("https://api.openai.com/v1/responses", {
      method: "POST", headers: { authorization: "Bearer old-token" }, body: "{}",
    });
    assert.equal(response.status, 429);
    assert.deepEqual(calls, ["Bearer old-token"]);
  `);
});

test("OpenAI startup injection honors current auth availability", async () => {
  const script = String.raw`
    import assert from "node:assert/strict";
    import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
    import { join } from "node:path";

    const home = process.env.HOME;
    const aidevopsDir = join(home, ".aidevops");
    const opencodeDir = join(home, ".local", "share", "opencode");
    mkdirSync(aidevopsDir, { recursive: true });
    mkdirSync(opencodeDir, { recursive: true });
    const poolPath = join(aidevopsDir, "oauth-pool.json");
    const authPath = join(opencodeDir, "auth.json");

    async function injectWithPool(pool, auth, skipEmail) {
      writeFileSync(poolPath, JSON.stringify(pool));
      writeFileSync(authPath, JSON.stringify({ openai: auth }));
      const authWrites = [];
      const { injectOpenAIPoolToken } = await import("./oauth-pool.mjs?case=" + Math.random());
      const ok = await injectOpenAIPoolToken({ auth: { set: async (entry) => authWrites.push(entry) } }, skipEmail);
      return { ok, authWrites, pool: JSON.parse(readFileSync(poolPath, "utf-8")) };
    }

    const preserved = await injectWithPool({ openai: [
      { email: "old@example.com", access: "old-token", refresh: "old-refresh", expires: Date.now() + 3600_000, status: "active", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_old" },
      { email: "current@example.com", access: "current-token", refresh: "current-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z", accountId: "acct_current" },
    ] }, { type: "oauth", access: "current-token", refresh: "current-refresh", expires: Date.now() + 3600_000, accountId: "acct_current" });

    assert.equal(preserved.ok, true);
    assert.equal(preserved.authWrites[0].body.accountId, "acct_current");
    assert.equal(preserved.pool.openai[1].status, "active");

    const rotated = await injectWithPool({ openai: [
      { email: "cooldown@example.com", access: "cooldown-token", refresh: "cooldown-refresh", expires: Date.now() + 3600_000, status: "rate-limited", cooldownUntil: Date.now() + 86400_000, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_cooldown" },
      { email: "fresh@example.com", access: "fresh-token", refresh: "fresh-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z", accountId: "acct_fresh" },
    ] }, { type: "oauth", access: "cooldown-token", refresh: "cooldown-refresh", expires: Date.now() + 3600_000, accountId: "acct_cooldown" });

    assert.equal(rotated.ok, true);
    assert.equal(rotated.authWrites[0].body.accountId, "acct_fresh");

    const authErrorRotated = await injectWithPool({ openai: [
      { email: "auth-error@example.com", access: "auth-error-token", refresh: "auth-error-refresh", expires: Date.now() + 3600_000, status: "auth-error", cooldownUntil: Date.now() + 86400_000, lastUsed: "2026-01-03T00:00:00Z", accountId: "acct_auth_error" },
      { email: "fallback@example.com", access: "fallback-token", refresh: "fallback-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_fallback" },
    ] }, { type: "oauth", access: "auth-error-token", refresh: "auth-error-refresh", expires: Date.now() + 3600_000, accountId: "acct_auth_error" });

    assert.equal(authErrorRotated.ok, true);
    assert.equal(authErrorRotated.authWrites[0].body.accountId, "acct_fallback");

    const skippedAccountAvoided = await injectWithPool({ openai: [
      { email: "current@example.com", access: "current-token", refresh: "current-refresh", expires: Date.now() + 3600_000, status: "rate-limited", cooldownUntil: Date.now() + 86400_000, lastUsed: "2026-01-03T00:00:00Z", accountId: "acct_current" },
      { email: "skip@example.com", access: "skip-token", refresh: "skip-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-01T00:00:00Z", accountId: "acct_skip" },
      { email: "fallback@example.com", access: "fallback-token", refresh: "fallback-refresh", expires: Date.now() + 3600_000, status: "idle", cooldownUntil: 0, lastUsed: "2026-01-02T00:00:00Z", accountId: "acct_fallback" },
    ] }, { type: "oauth", access: "current-token", refresh: "current-refresh", expires: Date.now() + 3600_000, accountId: "acct_current" }, "skip@example.com");

    assert.equal(skippedAccountAvoided.ok, true);
    assert.equal(skippedAccountAvoided.authWrites[0].body.accountId, "acct_fallback");
  `;
  runProviderScript("aidevops-openai-startup-", script);
});
