// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
//
// Prompt-cache stability diagnostics (GH#32744).
//   node --test .agents/plugins/opencode-aidevops/tests/test-cache-stability.mjs

import { test, describe } from "node:test";
import assert from "node:assert/strict";

import { createCacheStabilityMonitor } from "../cache-stability.mjs";
import { createOpenAICacheMonitor } from "../openai-cache-stability.mjs";
import { createV2Observer } from "../v2-events.mjs";

const marker = { type: "ephemeral" };

function body({ tools = ["read", "edit"], prefix = "framework v1", turns = 1, billing = "cch=1;" } = {}) {
  const messages = [{ role: "user", content: [{ type: "text", text: prefix, cache_control: marker }, { type: "text", text: "task" }] }];
  for (let turn = 0; turn < turns; turn += 1) {
    messages.push({ role: "assistant", content: [{ type: "tool_use", id: `t${turn}`, name: "read", input: {} }] });
    messages.push({ role: "user", content: [{ type: "tool_result", tool_use_id: `t${turn}`, content: `out ${turn}` }] });
  }
  messages.at(-1).content.at(-1).cache_control = marker;
  return {
    tools: tools.map((name) => ({ name, description: name, input_schema: { type: "object" } })),
    system: [{ type: "text", text: `x-anthropic-billing-header: ${billing}` }, { type: "text", text: "identity" }],
    messages,
  };
}

function monitor() {
  const lines = [];
  return { lines, observe: createCacheStabilityMonitor({ log: (line) => lines.push(line), enabled: () => true }).observe };
}

describe("cache stability monitor", () => {
  test("ordinary growth, moving cache markers and the billing header are silent", () => {
    const { lines, observe } = monitor();
    observe(body({ turns: 1, billing: "cch=a;" }), { sessionID: "s" });
    observe(body({ turns: 2, billing: "cch=b;" }), { sessionID: "s" });
    observe(body({ turns: 3, billing: "cch=c;" }), { sessionID: "s" });
    assert.deepEqual(lines, []);
  });

  test("attributes tool, prefix, history and account changes", () => {
    const { lines, observe } = monitor();
    observe(body({ turns: 1 }), { sessionID: "s", account: "a@example.test" });
    observe(body({ turns: 2, tools: ["read", "edit", "mcp_x"] }), { sessionID: "s", account: "a@example.test" });
    assert.match(lines.at(-1), /family=agent segment=tools added=\[mcp_x\]/);

    observe(body({ turns: 3, tools: ["read", "edit", "mcp_x"], prefix: "framework v1\nWe're running v2" }), { sessionID: "s", account: "a@example.test" });
    assert.match(lines.at(-1), /segment=prefix .*line=2 was="" now="We're running v2"/);

    const mutated = body({ turns: 4, tools: ["read", "edit", "mcp_x"], prefix: "framework v1\nWe're running v2" });
    mutated.messages[2].content[0].content = "[pruned tool output]";
    observe(mutated, { sessionID: "s", account: "a@example.test" });
    assert.match(lines.at(-1), /segment=history index=2\/7 role=user block=0\/1 type=tool_result change=modified chars=5->20 now="\[pruned tool output\]"$/);

    observe(body({ turns: 5, tools: ["read", "edit", "mcp_x"], prefix: "framework v1\nWe're running v2" }), { sessionID: "s", account: "b@example.test" });
    assert.match(lines.at(-1), /segment=account from=\w+ to=\w+$/);
    assert.ok(!lines.join("\n").includes("example.test"), "account identities are hashed, never logged");
  });

  test("ignores requests without a session and fails closed to silence when disabled", () => {
    const lines = [];
    const off = createCacheStabilityMonitor({ log: (line) => lines.push(line), enabled: () => false });
    off.observe(body(), { sessionID: "s" });
    off.observe(body({ tools: ["other"] }), { sessionID: "s" });
    const on = createCacheStabilityMonitor({ log: (line) => lines.push(line), enabled: () => true });
    on.observe(body(), {});
    on.observe(body({ tools: ["other"] }), {});
    assert.deepEqual(lines, []);
  });

  test("separates auxiliary requests and attributes block removals", () => {
    const { lines, observe } = monitor();
    observe(body({ tools: [], turns: 1 }), { sessionID: "s" });
    observe(body({ turns: 1 }), { sessionID: "s" });
    observe(body({ tools: [], turns: 2 }), { sessionID: "s" });
    assert.deepEqual(lines, []);

    const first = body({ turns: 2 });
    first.messages[1].content.push({ type: "thinking", thinking: "private thought" });
    observe(first, { sessionID: "thinking" });
    const second = body({ turns: 3 });
    observe(second, { sessionID: "thinking" });
    assert.match(lines.at(-1), /family=agent segment=history index=1\/5 role=assistant block=1\/2 type=thinking change=removed chars=48->0/);
  });
});

test("OpenAI context evidence follows normalized steps, not auxiliary calls or replayed ends", () => {
  const cacheMonitor = createOpenAICacheMonitor();
  const model = { providerID: "openai", id: "gpt-6.3-astra" };
  const event = {
    sessionID: "private-session", model, tools: { private_tool: { description: "private" } },
    system: [{ text: "private instructions" }], messages: [{ role: "user", content: "private prompt" }],
  };
  const evidence = [];
  const observe = createV2Observer({
    cacheMonitor, childLineage: () => undefined,
    handleEvent: ({ event }, meta) => {
      if (event.type === "message.updated") evidence.push(meta.cachePrefix);
    },
  });
  function complete(assistantMessageID) {
    const created = Date.now();
    const data = { sessionID: event.sessionID, assistantMessageID };
    observe({ type: "session.step.started", created, data: { ...data, model } });
    const end = { type: "session.step.ended", created, data: { ...data, tokens: { input: 70000, cache: { read: 18304 } } } };
    observe(end);
    observe(end);
  }
  const original = structuredClone(event);
  cacheMonitor.capture(event);
  const headers = { "session-id": "private-key", "chatgpt-account-id": "private-account" };
  const request = new Request("https://example.test/", { headers, method: "POST", body: "private" });
  cacheMonitor.route({ ...event, kind: "primary", request });
  assert.deepEqual(event, original);
  assert.equal(request.bodyUsed, false);
  complete("first");
  event.messages[0].metadata = { internal: "ignored" };
  event.messages.push({ role: "tool", content: "private" });
  cacheMonitor.capture(event);
  cacheMonitor.route({ ...event, kind: "primary", headers: { ...headers, "session-id": "changed-key" } });
  cacheMonitor.route({ ...event, kind: "compaction", headers });
  complete("second");
  assert.equal(evidence.length, 2);
  assert.deepEqual(evidence[0], { segment: "baseline" });
  assert.deepEqual(evidence[1], {
    segment: "append", account: "same", affinity: "changed", host_affinity: "absent",
    compacted: false, gap_ms: evidence[1].gap_ms,
  });
  assert.ok(evidence[1].gap_ms >= 0);
  event.messages[1].content = "different private result";
  cacheMonitor.capture(event);
  complete("third");
  const edit = evidence[2];
  assert.deepEqual([edit.segment, edit.role, edit.index, edit.prior_messages], ["history", "tool", 1, 2]);
  assert.ok(!JSON.stringify(evidence).includes("private"));
});

test("OpenAI cache monitor discards failed, disabled, oversized and mismatched captures", () => {
  const monitor = createOpenAICacheMonitor();
  const event = {
    sessionID: "session", model: { providerID: "openai", id: "astra" },
    tools: {}, system: [], messages: [{ role: "user", content: "input" }],
  };
  const complete = (sessionID = event.sessionID, time = Date.now()) => monitor.complete({
    sessionID, providerID: "openai", modelID: "astra", time: { created: time, completed: time },
  });
  monitor.capture(event);
  assert.equal(complete("other"), undefined);
  assert.equal(complete(event.sessionID, 1), undefined);
  assert.equal(complete().segment, "baseline");
  monitor.capture(event);
  monitor.lifecycle({ type: "session.step.failed", data: event, created: Date.now() });
  assert.equal(complete(), undefined);
  monitor.capture({ ...event, messages: Array(2049).fill(event.messages[0]) });
  assert.equal(complete(), undefined);
  const previous = process.env.AIDEVOPS_CACHE_STABILITY_LOG;
  try {
    process.env.AIDEVOPS_CACHE_STABILITY_LOG = "0";
    monitor.capture(event);
    assert.equal(complete(), undefined);
  } finally {
    if (previous === undefined) delete process.env.AIDEVOPS_CACHE_STABILITY_LOG;
    else process.env.AIDEVOPS_CACHE_STABILITY_LOG = previous;
  }
});

test("V2 observer preserves retry/failure data, normalizes failed steps, and clears cache pending state (GH#43348)", () => {
  const cacheMonitor = createOpenAICacheMonitor();
  const captured = [];
  const model = { providerID: "openai", id: "gpt-6.3-astra", variant: "high" };
  const observe = createV2Observer({
    cacheMonitor,
    childLineage: () => undefined,
    resolveSessionModel: () => "openai/gpt-6.3-astra",
    handleEvent: (input, meta) => captured.push({ event: input.event, meta }),
  });

  cacheMonitor.capture({
    sessionID: "ses_fail", model, tools: {}, system: [], messages: [{ role: "user", content: "hi" }],
  });
  const t0 = Date.now();
  observe({
    id: "evt_start_1", type: "session.step.started", created: t0,
    data: { sessionID: "ses_fail", assistantMessageID: "msg_fail_1", agent: "Build+", model },
  });
  observe({
    id: "evt_retry_1", type: "session.retry.scheduled", created: t0 + 1000,
    data: {
      sessionID: "ses_fail", assistantMessageID: "msg_fail_1", attempt: 1, at: t0 + 901_000,
      error: { type: "provider.rate_limit", status: 429, message: "rate limited", retryAfterMs: 900_000 },
    },
  });
  observe({
    id: "evt_failed_1", type: "session.step.failed", created: t0 + 901_300,
    data: {
      sessionID: "ses_fail", assistantMessageID: "msg_fail_1",
      error: { type: "provider.auth", status: 401, message: "invalid x-api-key" },
    },
  });

  assert.equal(captured.length, 3);
  assert.equal(captured[0].event.type, "session.retry.scheduled");
  assert.equal(captured[0].event.properties.attempt, 1);
  assert.equal(captured[0].event.properties.at, t0 + 901_000);
  assert.equal(captured[0].event.properties.error.status, 429);
  assert.equal(captured[0].event.properties.model.providerID, "openai");

  assert.equal(captured[1].event.type, "session.step.failed");
  assert.equal(captured[1].event.properties.error.type, "provider.auth");
  assert.equal(captured[1].event.properties.error.status, 401);

  assert.equal(captured[2].event.type, "message.updated");
  assert.equal(captured[2].meta.skipRuntimeEvent, true);
  assert.equal(captured[2].event.properties.info.finish, "error");
  assert.equal(captured[2].event.properties.info.providerID, "openai");
  assert.equal(captured[2].event.properties.info.modelID, "gpt-6.3-astra");
  assert.equal(captured[2].event.properties.info.error.type, "provider.auth");

  // Pending OpenAI cache capture must be discarded by cacheMonitor.lifecycle on session.step.failed.
  assert.equal(cacheMonitor.complete({
    sessionID: "ses_fail", providerID: "openai", modelID: "gpt-6.3-astra",
    time: { created: t0, completed: t0 + 902_000 },
  }), undefined);
});
