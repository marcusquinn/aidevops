// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";

import { createReasoningOutputBudget } from "../reasoning-output-budget.mjs";
import { OPENCODE_V2_CAPABILITIES } from "../v2.mjs";
import {
  applyV2CompactionEffort,
  applyV2OverloadRetry,
  applyV2ReasoningOutputBudget,
  createV2CatalogSnapshot,
  normalizeV2RetryError,
} from "../v2-resilience.mjs";
import { showTuiToast } from "../v2-plugin/tui.mjs";

function makeEditor(models) {
  return {
    provider: {
      list() {
        return [{ provider: { id: "anthropic" }, models: new Map(models.map((m) => [m.id, m])) }];
      },
    },
  };
}

test("OPENCODE_V2_CAPABILITIES advertises newly wired V2 resilience capabilities", () => {
  assert.equal(OPENCODE_V2_CAPABILITIES.compactionEffort, true);
  assert.equal(OPENCODE_V2_CAPABILITIES.reasoningOutputBudget, true);
  assert.equal(OPENCODE_V2_CAPABILITIES.providerOverloadRetry, true);
  assert.equal(OPENCODE_V2_CAPABILITIES.textCompletionHook, true);
  assert.equal(OPENCODE_V2_CAPABILITIES.compactionAutocontinue, true);
  assert.equal(OPENCODE_V2_CAPABILITIES.tuiToast, true);
});

test("applyV2CompactionEffort applies catalogued compaction effort and clamps fallback", () => {
  const catalog = createV2CatalogSnapshot();
  catalog.capture(makeEditor([{
    id: "claude-opus-4-6",
    limit: { context: 200000, output: 64000, input: 136000 },
    variants: {
      low: { output_config: { effort: "low" } },
      medium: { output_config: { effort: "medium" } },
      high: { output_config: { effort: "high" } },
    },
  }]));
  const event = {
    model: { providerID: "anthropic", id: "claude-opus-4-6" },
    options: { output_config: { effort: "max" } },
  };
  const change = applyV2CompactionEffort(event, { compactionReasoning: "medium" }, catalog, { env: {} });
  assert.deepEqual(change, { from: "max", to: "medium" });
  assert.equal(event.options.output_config.effort, "medium");

  const uncatalogued = {
    model: { providerID: "openai", id: "gpt-5.4" },
    options: { reasoningEffort: "xhigh" },
  };
  const clamped = applyV2CompactionEffort(uncatalogued, { compactionReasoning: "medium" }, catalog, { env: {} });
  assert.deepEqual(clamped, { from: "xhigh", to: "medium" });
  assert.equal(uncatalogued.options.reasoningEffort, "medium");
});

test("applyV2ReasoningOutputBudget raises maxOutputTokens for high-effort adaptive thinking", () => {
  const catalog = createV2CatalogSnapshot();
  catalog.capture(makeEditor([{
    id: "claude-sonnet-4-6",
    limit: { context: 200000, output: 64000, input: 136000 },
  }]));
  const guard = createReasoningOutputBudget({ env: {} });
  const event = {
    sessionID: "ses_v2_budget",
    agent: "build",
    model: { providerID: "anthropic", id: "claude-sonnet-4-6" },
    options: {
      maxOutputTokens: 32000,
      thinking: { type: "adaptive" },
      output_config: { effort: "high" },
    },
  };
  const change = applyV2ReasoningOutputBudget(event, guard, catalog);
  assert.deepEqual(change, { from: 32000, to: 64000 });
  assert.equal(event.options.maxOutputTokens, 64000);

  const compactionEvent = { ...event, agent: "compaction", options: { ...event.options, maxOutputTokens: 32000 } };
  assert.equal(applyV2ReasoningOutputBudget(compactionEvent, guard, catalog), null);
  assert.equal(compactionEvent.options.maxOutputTokens, 32000);
});

test("applyV2OverloadRetry extends bounded retries on HTTP 529 in interactive sessions only", () => {
  const logs = [];
  const log = (level, msg) => logs.push([level, msg]);

  const toasts = [];
  const client = { tui: { showToast: async (t) => toasts.push(t) } };
  const overloadEvent = {
    sessionID: "ses_v2_overload",
    attempt: 6,
    error: { _tag: "APIError", statusCode: 529, message: "Overloaded" },
    decision: { retry: false },
  };
  assert.equal(applyV2OverloadRetry(overloadEvent, { isHeadless: () => false, env: {}, log, client }), true);
  assert.deepEqual(overloadEvent.decision, { retry: true, delay: 60000 });
  assert.equal(logs.length, 1);
  assert.equal(toasts.length, 1);
  assert.equal(toasts[0].body.title, "Provider overloaded");
  assert.equal(toasts[0].body.variant, "warning");

  const headlessEvent = { ...overloadEvent, decision: { retry: false } };
  assert.equal(applyV2OverloadRetry(headlessEvent, { isHeadless: () => true, env: {}, client }), false);
  assert.deepEqual(headlessEvent.decision, { retry: false });
  assert.equal(toasts.length, 1);

  const disabledEvent = { ...overloadEvent, decision: { retry: false } };
  assert.equal(applyV2OverloadRetry(disabledEvent, { env: { AIDEVOPS_OVERLOAD_RETRY: "0" }, client }), false);

  const authEvent = {
    sessionID: "ses_v2_auth",
    attempt: 6,
    error: { name: "APIError", data: { statusCode: 401, message: "Unauthorized" } },
    decision: { retry: false },
  };
  assert.equal(applyV2OverloadRetry(authEvent, { env: {}, client }), false);
  assert.equal(normalizeV2RetryError(authEvent.error)?.data?.statusCode, 401);

  const exhaustedEvent = { ...overloadEvent, attempt: 11, decision: { retry: false } };
  assert.equal(applyV2OverloadRetry(exhaustedEvent, { env: {}, client }), false);
  assert.equal(toasts.length, 2);
  assert.equal(toasts[1].body.variant, "error");
});

test("showTuiToast safely invokes api.ui.toast.show when available", () => {
  const shown = [];
  assert.equal(showTuiToast({ ui: { toast: { show: (t) => shown.push(t) } } }, { message: "Ready", variant: "info" }), true);
  assert.equal(shown.length, 1);
  assert.equal(showTuiToast({}, { message: "No toast API" }), false);
  assert.equal(showTuiToast({ ui: { toast: { show: () => { throw new Error("boom"); } } } }, { message: "Fail" }), false);
});
