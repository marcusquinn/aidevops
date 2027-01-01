// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import "./auth-fixture.mjs";
import assert from "node:assert/strict";
import test from "node:test";

import { createV2ProviderAuthRuntime } from "../v2-provider-auth.mjs";

function makeAnthropicEvent(sessionID, extra = {}, apiKey = "aidevops-oauth-pool") {
  return {
    sessionID,
    model: { providerID: "anthropic", id: "claude-opus-5-5" },
    request: new Request("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "content-type": "application/json", "x-api-key": apiKey },
      body: JSON.stringify({ messages: [] }),
    }),
    ...extra,
  };
}

function makeSingleSeatSelector(account, getClock) {
  return async (_provider, skipKey) => {
    if (skipKey && skipKey === account.email) return null;
    if (account.status === "auth-error") return null;
    if (account.cooldownUntil && account.cooldownUntil > getClock()) return null;
    account.status = "idle";
    account.cooldownUntil = null;
    return { ...account };
  };
}

test("V2 gives installation or update guidance only for Anthropic client version errors (GH#43745)", async () => {
  const { DETECTED_CLAUDE_VERSION } = await import("../oauth-pool-token-endpoint.mjs");
  const account = { email: "client@example.com", access: "fixture", status: "idle" };
  const runtime = createV2ProviderAuthRuntime({
    getAccounts: () => [account],
    selectRuntimePoolAccount: makeSingleSeatSelector(account, Date.now),
    markRejectedTokenFailure: () => assert.fail("client version must not reject a seat"),
    ensureProviderActivation: () => {},
  });
  const error = { message: "Version 2.1.290 or newer required.", details: { error_code: "claude_code_version_too_old" } };
  const event = makeAnthropicEvent("ses_gh43745");
  await runtime.httpRequest(event);
  const upstream = Response.json({ type: "error", error }, {
    status: 400, headers: { "request-id": "original", "content-length": "55", "content-encoding": "gzip" },
  });
  event.response = upstream;
  await runtime.httpResponse(event);
  assert.equal(upstream.bodyUsed, false);
  assert.equal(event.response.status, 400);
  assert.equal(event.response.headers.get("request-id"), "original");
  assert.equal(event.response.headers.get("content-length"), null);
  assert.equal(event.response.headers.get("content-encoding"), null);
  const body = await event.response.json();
  assert.deepEqual(body.error.details, error.details);
  const action = DETECTED_CLAUDE_VERSION ? `Update Claude Code (detected ${DETECTED_CLAUDE_VERSION})` : "Install Claude Code";
  assert.ok(body.error.message.startsWith(`${error.message} ${action}`));
  if (!DETECTED_CLAUDE_VERSION) assert.match(body.error.message, /PATH/);
  const retry = { ...event, attempt: 1, decision: { retry: false } };
  runtime.retry(retry);
  assert.deepEqual(retry.decision, { retry: false });

  const other = makeAnthropicEvent("ses_other");
  await runtime.httpRequest(other);
  other.response = Response.json({ error: { message: error.message } }, { status: 400 });
  await runtime.httpResponse(other);
  assert.deepEqual(await other.response.json(), { error: { message: error.message } });
});

test("V2 single-seat Anthropic pool logs 429 cooldown and never leaks POOL_MARKER upstream (GH#43347)", async () => {
  let clock = Date.parse("2026-12-19T18:17:45.000Z");
  const account = { email: "sole@example.com", access: "sole-token", status: "idle", cooldownUntil: null };
  const notices = [];
  const logs = [];
  const origError = console.error;
  console.error = (...args) => logs.push(args.join(" "));
  try {
    const runtime = createV2ProviderAuthRuntime({
      tui: { showToast: async ({ body }) => notices.push(body.message) },
      now: () => clock,
      getAccounts: (provider) => provider === "anthropic" ? [account] : [],
      selectRuntimePoolAccount: makeSingleSeatSelector(account, () => clock),
      patchAccount: (_provider, _key, patch) => Object.assign(account, patch),
      markRejectedTokenFailure: () => {
        account.status = "auth-error";
        account.cooldownUntil = clock + 300_000;
      },
      ensureProviderActivation: () => {},
    });

    const first = makeAnthropicEvent("ses_gh43347", { response: undefined });
    await runtime.httpRequest(first);
    assert.equal(first.request.headers.get("authorization"), "Bearer sole-token");
    assert.equal(first.request.headers.get("x-api-key"), null);

    await runtime.httpResponse({
      ...first,
      response: new Response("rate limited", { status: 429, headers: { "retry-after": "1800" } }),
    });
    assert.equal(account.status, "rate-limited");
    assert.equal(account.cooldownUntil, clock + 1_800_000);
    assert.ok(logs.some((line) => line.includes("anthropic 429 rate-limited for sole@example.com")
      && line.includes("retry-after=1800") && line.includes("until=2026-12-19T18:47:45.000Z")));

    const retryEvent = {
      sessionID: "ses_gh43347",
      model: first.model,
      attempt: 1,
      decision: { retry: true, delay: 900_000 },
    };
    runtime.retry(retryEvent);
    assert.deepEqual(retryEvent.decision, { retry: true, delay: 1_800_000 });

    clock += 900_000;
    const earlyRetry = makeAnthropicEvent("ses_gh43347", { response: undefined });
    await runtime.httpRequest(earlyRetry);
    assert.ok(earlyRetry.response instanceof Response);
    assert.equal(earlyRetry.response.status, 429);
    assert.equal(earlyRetry.response.headers.get("retry-after"), "900");
    const errBody = await earlyRetry.response.json();
    assert.equal(errBody.error.type, "rate_limit_error");
    assert.match(errBody.error.message, /no eligible anthropic seat.*rate-limited until 2026-12-19T18:47:45\.000Z/);
    assert.ok(notices.some((msg) => msg.includes("no eligible anthropic seat")));

    const savedUntil = account.cooldownUntil;
    await runtime.httpResponse(earlyRetry);
    assert.equal(account.cooldownUntil, savedUntil);

    await assert.rejects(
      () => runtime.httpRequest(makeAnthropicEvent("ses_gh43347")),
      /no eligible anthropic seat.*rate-limited until/,
    );

    const staticEvent = makeAnthropicEvent("ses_gh43347", { response: undefined }, "dummy-static-key-for-test");
    const staticReq = staticEvent.request;
    await runtime.httpRequest(staticEvent);
    assert.equal(staticEvent.request, staticReq);
    assert.equal(staticEvent.response, undefined);

    clock += 900_001;
    const afterExpiry = makeAnthropicEvent("ses_gh43347", { response: undefined });
    await runtime.httpRequest(afterExpiry);
    assert.equal(afterExpiry.response, undefined);
    assert.equal(afterExpiry.request.headers.get("authorization"), "Bearer sole-token");

    account.status = "auth-error";
    account.cooldownUntil = clock + 300_000;
    await assert.rejects(
      () => runtime.httpRequest(makeAnthropicEvent("ses_gh43347", { response: undefined })),
      /no eligible anthropic seat.*check auth\/status/,
    );
  } finally {
    console.error = origError;
  }
});

test("V2 pool waits out short remaining cooldown and honours request abort signal (GH#43347)", async () => {
  let clock = Date.parse("2026-12-19T18:47:40.000Z");
  const account = {
    email: "sole@example.com",
    access: "sole-token",
    status: "rate-limited",
    cooldownUntil: clock + 5_000,
  };
  const waits = [];
  const runtime = createV2ProviderAuthRuntime({
    now: () => clock,
    sleep: async (ms, signal) => {
      if (signal?.aborted) throw signal.reason || new DOMException("Aborted", "AbortError");
      waits.push(ms);
      clock += ms;
    },
    getAccounts: (provider) => provider === "anthropic" ? [account] : [],
    selectRuntimePoolAccount: makeSingleSeatSelector(account, () => clock),
    patchAccount: (_provider, _key, patch) => Object.assign(account, patch),
    ensureProviderActivation: () => {},
  });

  const controller = new AbortController();
  controller.abort(new Error("session cancelled"));
  await assert.rejects(() => runtime.httpRequest({
    sessionID: "ses_abort",
    model: { providerID: "anthropic", id: "claude-opus-5-5" },
    request: new Request("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": "aidevops-oauth-pool" },
      signal: controller.signal,
    }),
    response: undefined,
  }), /session cancelled/);
  assert.deepEqual(waits, []);

  const event = makeAnthropicEvent("ses_wait", { response: undefined });
  await runtime.httpRequest(event);
  assert.deepEqual(waits, [5_000]);
  assert.equal(event.response, undefined);
  assert.equal(event.request.headers.get("authorization"), "Bearer sole-token");
});

test("V2 replaces inherited V1 oauth-pool env tokens while preserving explicit static keys (GH#43943)", async () => {
  const saved = {
    ANTHROPIC_API_KEY: process.env.ANTHROPIC_API_KEY,
    AIDEVOPS_ANTHROPIC_API_KEY_SOURCE: process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE,
    OPENAI_API_KEY: process.env.OPENAI_API_KEY,
    AIDEVOPS_OPENAI_API_KEY_SOURCE: process.env.AIDEVOPS_OPENAI_API_KEY_SOURCE,
  };
  try {
    process.env.ANTHROPIC_API_KEY = "v1-anthropic-oauth-inherited-fixture";
    process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE = "oauth-pool";
    process.env.OPENAI_API_KEY = "v1-openai-oauth-inherited-fixture";
    process.env.AIDEVOPS_OPENAI_API_KEY_SOURCE = "oauth-pool";

    const anthropicSeat = { email: "v2@example.com", access: "v2-fresh-anthropic", status: "idle" };
    const openaiSeat = { email: "codex@example.com", access: "v2-fresh-openai", accountId: "acct-1", status: "idle" };
    const runtime = createV2ProviderAuthRuntime({
      getAccounts: (provider) => {
        if (provider === "anthropic") return [anthropicSeat];
        if (provider === "openai") return [openaiSeat];
        return [];
      },
      selectRuntimePoolAccount: async (provider) => (provider === "anthropic" ? anthropicSeat : openaiSeat),
      patchAccount: () => {},
    });

    assert.equal(process.env.ANTHROPIC_API_KEY, "aidevops-oauth-pool");
    assert.equal(process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE, "oauth-pool");
    assert.equal(process.env.OPENAI_API_KEY, "aidevops-oauth-pool");
    assert.equal(process.env.AIDEVOPS_OPENAI_API_KEY_SOURCE, "oauth-pool");

    // Host that read ANTHROPIC_API_KEY before plugin init still routes through pool.
    const inheritedAnthropic = makeAnthropicEvent("ses_gh43943", { response: undefined }, "v1-anthropic-oauth-inherited-fixture");
    await runtime.httpRequest(inheritedAnthropic);
    assert.equal(inheritedAnthropic.request.headers.get("authorization"), "Bearer v2-fresh-anthropic");
    assert.equal(inheritedAnthropic.request.headers.get("x-api-key"), null);

    // Unrelated static key (e.g. from auth.json) is still untouched.
    const authJsonStatic = makeAnthropicEvent("ses_gh43943", { response: undefined }, "dummy-static-auth-json-key");
    const authJsonReq = authJsonStatic.request;
    await runtime.httpRequest(authJsonStatic);
    assert.equal(authJsonStatic.request, authJsonReq);

    // Host that read inherited OpenAI oauth-pool token before init still routes to Codex.
    const inheritedOpenAI = {
      sessionID: "ses_gh43943_oai",
      model: { providerID: "openai", id: "gpt-5.4" },
      request: new Request("https://api.openai.com/v1/responses", {
        method: "POST",
        headers: { "content-type": "application/json", authorization: "Bearer v1-openai-oauth-inherited-fixture" },
        body: JSON.stringify({ model: "gpt-5.4", input: "hi" }),
      }),
    };
    await runtime.httpRequest(inheritedOpenAI);
    assert.equal(inheritedOpenAI.request.url, "https://chatgpt.com/backend-api/codex/responses");
    assert.equal(inheritedOpenAI.request.headers.get("authorization"), "Bearer v2-fresh-openai");

    // Explicit static env key without oauth-pool source is never overwritten at activation.
    process.env.ANTHROPIC_API_KEY = "dummy-explicit-static-env-key";
    delete process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE;
    const staticRuntime = createV2ProviderAuthRuntime({
      getAccounts: (provider) => (provider === "anthropic" ? [anthropicSeat] : []),
      selectRuntimePoolAccount: async () => anthropicSeat,
      patchAccount: () => {},
    });
    assert.equal(process.env.ANTHROPIC_API_KEY, "dummy-explicit-static-env-key");
    assert.equal(process.env.AIDEVOPS_ANTHROPIC_API_KEY_SOURCE, undefined);
    const explicitStatic = makeAnthropicEvent("ses_gh43943_static", { response: undefined }, "dummy-explicit-static-env-key");
    const explicitReq = explicitStatic.request;
    await staticRuntime.httpRequest(explicitStatic);
    assert.equal(explicitStatic.request, explicitReq);
  } finally {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  }
});
