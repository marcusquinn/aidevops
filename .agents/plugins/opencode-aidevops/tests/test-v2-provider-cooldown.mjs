// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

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
