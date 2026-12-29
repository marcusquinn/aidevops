// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import "./auth-fixture.mjs";
import assert from "node:assert/strict";
import test from "node:test";

import { createV2ProviderAuthRuntime } from "../v2-provider-auth.mjs";

function withCleanXAIEnv(fn) {
  const prevKey = process.env.XAI_API_KEY;
  const prevSrc = process.env.AIDEVOPS_XAI_API_KEY_SOURCE;
  delete process.env.XAI_API_KEY;
  delete process.env.AIDEVOPS_XAI_API_KEY_SOURCE;
  return Promise.resolve().then(fn).finally(() => {
    if (prevKey === undefined) delete process.env.XAI_API_KEY;
    else process.env.XAI_API_KEY = prevKey;
    if (prevSrc === undefined) delete process.env.AIDEVOPS_XAI_API_KEY_SOURCE;
    else process.env.AIDEVOPS_XAI_API_KEY_SOURCE = prevSrc;
  });
}

function makeXAIRequest(sessionID, authHeader, body) {
  return {
    sessionID,
    model: { providerID: "xai", modelID: "grok-4" },
    request: new Request("https://api.x.ai/v1/responses", {
      method: "POST",
      headers: { "content-type": "application/json", authorization: authHeader },
      body,
    }),
  };
}

test("V2 pooled xAI requests inject Bearer token without body mutation and preserve static XAI_API_KEY (GH#42547)", async () => {
  await withCleanXAIEnv(async () => {
    const account = { email: "grok1@example.com", access: "xai-pool-token-1" };
    const activations = [];
    const runtime = createV2ProviderAuthRuntime({
      getAccounts: (provider) => provider === "xai" ? [account] : [],
      selectRuntimePoolAccount: async () => account,
      patchAccount: () => {},
      markRejectedTokenFailure: () => {},
      ensureProviderActivation: (provider) => activations.push(provider),
    });
    const originalBody = JSON.stringify({ model: "grok-4", input: "hello xai" });
    const event = makeXAIRequest("xai-session", "Bearer aidevops-oauth-pool", originalBody);
    await runtime.httpRequest(event);
    assert.ok(activations.includes("xai"));
    assert.equal(event.request.headers.get("authorization"), "Bearer xai-pool-token-1");
    assert.equal(await event.request.text(), originalBody);

    // Default ensureProviderActivation sets activation sentinel only when XAI_API_KEY is unset.
    createV2ProviderAuthRuntime({
      getAccounts: (provider) => provider === "xai" ? [account] : [],
      selectRuntimePoolAccount: async () => account,
      patchAccount: () => {},
      markRejectedTokenFailure: () => {},
    });
    assert.equal(process.env.XAI_API_KEY, "aidevops-oauth-pool");
    assert.equal(process.env.AIDEVOPS_XAI_API_KEY_SOURCE, "oauth-pool");

    // Explicit user-supplied static XAI_API_KEY must never be overwritten by the pool.
    process.env.XAI_API_KEY = "xai-explicit-static-key";
    delete process.env.AIDEVOPS_XAI_API_KEY_SOURCE;
    const staticEvent = makeXAIRequest("xai-static", "Bearer xai-explicit-static-key", originalBody);
    await runtime.httpRequest(staticEvent);
    assert.equal(staticEvent.request.headers.get("authorization"), "Bearer xai-explicit-static-key");
  });
});

test("V2 xAI adapter rotates seats on entitlement-403 and marks 401 as auth-error (GH#42547)", async () => {
  await withCleanXAIEnv(async () => {
    const accounts = [
      { email: "grok1@example.com", access: "xai-tok-1" },
      { email: "grok2@example.com", access: "xai-tok-2" },
    ];
    const selections = [];
    const patches = [];
    const rejected = [];
    const runtime = createV2ProviderAuthRuntime({
      getAccounts: (provider) => provider === "xai" ? accounts : [],
      selectRuntimePoolAccount: async (_provider, skipEmail) => {
        selections.push(skipEmail);
        return accounts.find((a) => a.email !== skipEmail);
      },
      patchAccount: (...args) => patches.push(args),
      markRejectedTokenFailure: (...args) => rejected.push(args),
      ensureProviderActivation: () => {},
    });

    const e1 = makeXAIRequest("xai-rotate", "Bearer aidevops-oauth-pool", JSON.stringify({ input: "ping" }));
    await runtime.httpRequest(e1);
    await runtime.httpResponse({
      ...e1,
      response: new Response(JSON.stringify({ error: "SuperGrok subscription quota exceeded" }), { status: 403 }),
    });
    const retry1 = { sessionID: "xai-rotate", model: e1.model, attempt: 1, decision: { retry: false } };
    runtime.retry(retry1);
    assert.deepEqual(retry1.decision, { retry: true, delay: 0 });
    assert.ok(patches.some(([prov, email, patch]) => prov === "xai" && email === "grok1@example.com" && patch.status === "rate-limited"));
    assert.equal(rejected.length, 0);

    const e2 = makeXAIRequest("xai-rotate", "Bearer aidevops-oauth-pool", JSON.stringify({ input: "ping" }));
    await runtime.httpRequest(e2);
    assert.equal(selections[1], "grok1@example.com");
    assert.equal(e2.request.headers.get("authorization"), "Bearer xai-tok-2");
    await runtime.httpResponse({
      ...e2,
      response: new Response(JSON.stringify({ error: "invalid_token" }), { status: 401 }),
    });
    assert.equal(rejected.length, 1);
    assert.equal(rejected[0][0], "xai");
    assert.equal(rejected[0][1].email, "grok2@example.com");
  });
});

test("V2 single-seat xAI pool never leaks POOL_MARKER when cooling down (GH#43347)", async () => {
  await withCleanXAIEnv(async () => {
    const clock = Date.parse("2026-12-19T18:30:00.000Z");
    const account = {
      email: "grok1@example.com",
      access: "xai-tok-1",
      status: "rate-limited",
      cooldownUntil: clock + 600_000,
    };
    const runtime = createV2ProviderAuthRuntime({
      now: () => clock,
      getAccounts: (provider) => provider === "xai" ? [account] : [],
      selectRuntimePoolAccount: async () => null,
      patchAccount: () => {},
      markRejectedTokenFailure: () => {},
      ensureProviderActivation: () => {},
    });
    const event = {
      ...makeXAIRequest("xai-cooldown", "Bearer aidevops-oauth-pool", JSON.stringify({ input: "ping" })),
      response: undefined,
    };
    await runtime.httpRequest(event);
    assert.ok(event.response instanceof Response);
    assert.equal(event.response.status, 429);
    assert.equal(event.response.headers.get("retry-after"), "600");

    await assert.rejects(
      () => runtime.httpRequest(makeXAIRequest("xai-cooldown-legacy", "Bearer aidevops-oauth-pool", JSON.stringify({ input: "ping" }))),
      /no eligible xai seat.*rate-limited until/,
    );
  });
});
