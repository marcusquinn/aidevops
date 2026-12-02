// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#41002: adaptive-thinking output budget and bounded length continuation.

import assert from "node:assert/strict";
import test from "node:test";

import { applyReasoningOutputBudget, reasoningOutputTokens } from "../reasoning-output-budget.mjs";
import { createReasoningLengthContinue, isEmptyOutput } from "../reasoning-length-continue.mjs";

const fable = (limit = { context: 388000, input: 260000, output: 128000 }) => ({
  agent: "build-plus",
  sessionID: "s1",
  model: { id: "claude-fable-5-2", providerID: "anthropic", limit },
});
const adaptive = (effort) => ({ maxOutputTokens: 32000, options: { thinking: { type: "adaptive", display: "summarized" }, effort } });

test("high-effort adaptive requests get the larger output budget", () => {
  for (const effort of ["high", "xhigh", "max"]) {
    const output = adaptive(effort);
    assert.deepEqual(applyReasoningOutputBudget(fable(), output, { env: {} }), { from: 32000, to: 64000 });
    assert.equal(output.maxOutputTokens, 64000);
  }
  const nested = { maxOutputTokens: 32000, options: { thinking: { type: "adaptive" }, output_config: { effort: "xhigh" } } };
  assert.equal(applyReasoningOutputBudget(fable(), nested, { env: {} })?.to, 64000);
});

test("low effort, budget thinking, compaction and disabled settings are untouched", () => {
  const cases = [
    [fable(), adaptive("medium"), {}],
    [fable(), { maxOutputTokens: 32000, options: { thinking: { type: "enabled", budgetTokens: 16000 } } }, {}],
    [{ ...fable(), agent: "compaction" }, adaptive("xhigh"), {}],
    [fable(), adaptive("xhigh"), { AIDEVOPS_REASONING_OUTPUT_TOKENS: "0" }],
  ];
  for (const [input, output, env] of cases) {
    assert.equal(applyReasoningOutputBudget(input, output, { env }), null);
    assert.equal(output.maxOutputTokens, 32000);
  }
});

test("the raise stays inside the model output limit and the window headroom", () => {
  // Uncapped 200K window: OpenCode compacts at context - 32K, so no headroom.
  assert.equal(applyReasoningOutputBudget(fable({ context: 200000, output: 128000 }), adaptive("xhigh"), { env: {} }), null);
  const small = adaptive("xhigh");
  applyReasoningOutputBudget(fable({ context: 388000, input: 260000, output: 48000 }), small, { env: {} });
  assert.equal(small.maxOutputTokens, 48000);
  assert.equal(reasoningOutputTokens({ AIDEVOPS_REASONING_OUTPUT_TOKENS: "96000" }), 96000);
  assert.equal(reasoningOutputTokens({ AIDEVOPS_REASONING_OUTPUT_TOKENS: "off" }), 0);
});

function continueFixture({ env = {}, parentID = "", status = "idle", parts = [], onStatus = null, promptError = false } = {}) {
  let now = 1_000_000;
  const timers = [];
  const prompts = [];
  const toasts = [];
  const messages = [
    { info: { id: "u1", role: "user", agent: "build-plus", model: { providerID: "anthropic", modelID: "claude-fable-5-2" }, variant: "xhigh" }, parts: [] },
  ];
  const client = {
    session: {
      get: async () => ({ data: { id: "s1", parentID } }),
      status: async () => {
        if (onStatus) await onStatus();
        if (status === "error") throw new Error("status unavailable");
        return { data: status === "idle" ? {} : { s1: { type: status } } };
      },
      messages: async () => ({ data: messages }),
      promptAsync: async (request) => {
        if (promptError) throw new Error("prompt rejected");
        prompts.push(request);
        return { data: true };
      },
    },
    tui: { showToast: async (toast) => { toasts.push(toast); } },
  };
  const runner = createReasoningLengthContinue({
    client,
    env,
    now: () => now,
    setTimer: (callback) => { timers.push(callback); return timers.length; },
    clearTimer: (handle) => { timers[handle - 1] = null; },
  });
  return {
    prompts,
    toasts,
    advance: (milliseconds) => { now += milliseconds; },
    async stop(id) {
      messages.push({ info: { id, role: "assistant" }, parts });
      await runner.handleEvent({ event: { type: "message.updated", properties: { info: { id, sessionID: "s1", role: "assistant", finish: "length", time: { completed: now } } } } });
    },
    async user(id) {
      await runner.handleEvent({ event: { type: "message.updated", properties: { info: { id, sessionID: "s1", role: "user", time: { created: now + 1 } } } } });
    },
    async flush() {
      const pending = timers.splice(0).filter(Boolean);
      for (const callback of pending) callback();
      await new Promise((resolve) => setTimeout(resolve, 0));
    },
  };
}

test("a reasoning-only length stop is continued once with the same agent, model and variant", async () => {
  const f = continueFixture({ parts: [{ type: "reasoning", text: "x" }] });
  await f.stop("a1");
  await f.stop("a1");
  await f.flush();
  assert.equal(f.prompts.length, 1);
  const body = f.prompts[0].body;
  assert.deepEqual(body.model, { providerID: "anthropic", modelID: "claude-fable-5-2" });
  assert.equal(body.agent, "build-plus");
  assert.equal(body.variant, "xhigh");
  assert.equal(body.parts[0].synthetic, true);
});

test("continuations stop at the hourly cap and resume after an hour", async () => {
  const f = continueFixture();
  for (const id of ["a1", "a2", "a3", "a4"]) {
    await f.stop(id);
    await f.flush();
  }
  assert.equal(f.prompts.length, 3);
  assert.equal(f.toasts.at(-1).body.variant, "warning");
  f.advance(60 * 60_000 + 1);
  await f.stop("a5");
  await f.flush();
  assert.equal(f.prompts.length, 4);
});

test("no continuation for visible output, a new user message, a busy, child or disabled session", async () => {
  const cases = [
    [{ parts: [{ type: "text", text: "partial reply" }] }, null],
    [{}, "user"],
    [{ status: "busy" }, null],
    [{ parentID: "ses_parent" }, null],
    [{ env: { AIDEVOPS_LENGTH_CONTINUE: "0" } }, null],
  ];
  for (const [options, interrupt] of cases) {
    const f = continueFixture(options);
    await f.stop("a1");
    if (interrupt) await f.user("u2");
    await f.flush();
    assert.equal(f.prompts.length, 0, JSON.stringify(options));
  }
  assert.equal(isEmptyOutput([{ type: "tool", state: { status: "completed" } }]), false);
  assert.equal(isEmptyOutput([{ type: "tool", state: { status: "error" } }, { type: "text", text: "x", synthetic: true }]), true);
});

test("a user message during the pre-send lookups cancels the continuation", async () => {
  let f = null;
  f = continueFixture({ onStatus: async () => { await f.user("u2"); } });
  await f.stop("a1");
  await f.flush();
  assert.equal(f.prompts.length, 0);
  assert.equal(f.toasts.length, 0);
});

test("a failed status lookup or prompt still warns instead of stopping silently", async () => {
  for (const options of [{ status: "error" }, { promptError: true }]) {
    const f = continueFixture(options);
    await f.stop("a1");
    await f.flush();
    assert.equal(f.prompts.length, 0, JSON.stringify(options));
    assert.equal(f.toasts.at(-1)?.body.variant, "warning", JSON.stringify(options));
  }
});
