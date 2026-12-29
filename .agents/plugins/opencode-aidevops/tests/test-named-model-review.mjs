// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { loadModelRouting, mergeModelRouting } from "../model-routing.mjs";
import { registerAgents } from "../config-agent-profiles.mjs";
import { createSubagentEffortHooks, loadTierReasoningPolicies } from "../subagent-effort.mjs";
import { namedModelMetadata, parseNamedModelRequest, registerNamedModelReview } from "../named-model-review.mjs";

const agentsDir = fileURLToPath(new URL("../../../", import.meta.url));
const table = fileURLToPath(new URL("../../../configs/model-routing-table.json", import.meta.url));
const routing = loadModelRouting([table]);
const FABLE = "anthropic/claude-fable-5-2";
const request = (extra = {}) => JSON.stringify({
  model: FABLE, objective: "Check the supplied observations", scope: "Supplied evidence only",
  evidence: "Render A shows a gap at the seam", output: "Verdict and cited findings", ...extra,
});
const providers = { connected: ["anthropic", "openai"], all: [
  { id: "anthropic", models: { "claude-fable-5-2": { id: "claude-fable-5-2" },
    "claude-opus-5-5": { id: "claude-opus-5-5" } } },
  { id: "openai", models: { "gpt-6.1-sol": { id: "gpt-6.1-sol" }, "gpt-6.3-astra": { id: "gpt-6.3-astra" } } },
] };

function fixture(t, { providerState = providers, routingTable = routing } = {}) {
  const root = mkdtempSync(join(tmpdir(), "named-model-"));
  const previous = process.env.XDG_DATA_HOME;
  process.env.XDG_DATA_HOME = root;
  t.after(() => {
    if (previous === undefined) delete process.env.XDG_DATA_HOME;
    else process.env.XDG_DATA_HOME = previous;
    rmSync(root, { recursive: true, force: true });
  });
  mkdirSync(join(root, "opencode"));
  writeFileSync(join(root, "opencode", "auth.json"), JSON.stringify({
    anthropic: { type: "api", key: "test-only" }, openai: { type: "api", key: "test-only" },
    openrouter: { type: "api", key: "test-only" },
  }));
  const state = { tiers: new Map(), pinned: new Set() };
  registerAgents({ agent: {} }, agentsDir, routingTable, state);
  const client = { provider: { list: async () => ({ data: providerState }) }, session: {
    get: async ({ path }) => ({ data: path.id === "child"
      ? { id: "child", parentID: "parent" }
      : { id: "parent", model: { providerID: "anthropic", modelID: "claude-opus-5-5" }, variant: "xhigh" } }),
  } };
  const hooks = createSubagentEffortHooks(client, {
    modelRouting: routingTable, tierReasoning: loadTierReasoningPolicies([table]), agentRoutingState: state,
    onSubagentOutcome: () => {},
  });
  return { hooks, state };
}

const message = (text) => ({
  message: { sessionID: "child", agent: "named-model-review", variant: "xhigh",
    model: { providerID: "anthropic", modelID: "claude-opus-5-5" } },
  parts: [{ type: "text", text }],
});

test("registers a tool-free, pinned named-model profile once and respects user ownership", () => {
  const state = { tiers: new Map(), pinned: new Set() };
  const config = { agent: {} };
  registerAgents(config, agentsDir, routing, state);
  const profile = config.agent["named-model-review"];
  assert.deepEqual(profile.tools, { "*": false });
  assert.deepEqual(profile.permission, { "*": "deny" });
  assert.equal(profile.model, undefined);
  assert.match(profile.prompt, /no tools, network, credentials/);
  assert.ok(state.pinned.has("named-model-review"));
  assert.equal(registerNamedModelReview(config, agentsDir, state), 0);
  const custom = { agent: { "named-model-review": { disable: true } } };
  const before = structuredClone(custom);
  registerNamedModelReview(custom, agentsDir, {});
  assert.deepEqual(custom, before);
  assert.equal(registerNamedModelReview({ agent: {} }, "/nonexistent", {}), 0);
});

test("stale generated prompt readers cannot grant tools or bypass named routing", async (t) => {
  const { hooks, state } = fixture(t);
  const name = "named-model-review";
  const prompt = `<!-- aidevops:generated-subagent -->\n\n**MANDATORY**: Your first action MUST be to read ~/.aidevops/agents/prompts/${name}.md and follow ALL rules within it.`;
  const config = { agent: { [name]: { prompt, tools: { read: true, bash: true } } } };
  registerAgents(config, agentsDir, routing, state);
  assert.deepEqual(config.agent[name].tools, { "*": false });
  assert.deepEqual(config.agent[name].permission, { "*": "deny" });
  const output = message(request());
  await hooks.chatMessage({}, output);
  assert.equal(output.message.model.modelID, "claude-fable-5-2");
  registerNamedModelReview({ agent: {} }, "/nonexistent", state);
  await assert.rejects(hooks.chatMessage({}, message(request())), /Named model route unavailable/);
  const custom = { prompt: `${prompt}\nCustom instructions`, model: "example/personal" };
  config.agent[name] = custom;
  assert.equal(registerNamedModelReview(config, agentsDir, state), 0);
  assert.equal(config.agent[name], custom);
  await assert.rejects(hooks.chatMessage({}, message(request())), /Named model route unavailable/);
});

test("envelope requires model and evidence and rejects malformed pins", () => {
  assert.equal(parseNamedModelRequest(`[effort:standard] ${request({ variant: "high" })}`).variant, "high");
  assert.throws(() => parseNamedModelRequest("review it"), /JSON evidence envelope/);
  assert.throws(() => parseNamedModelRequest(request({ model: "" })), /requires model/);
  assert.throws(() => parseNamedModelRequest(request({ model: "fable" })), /provider\/model/);
  assert.throws(() => parseNamedModelRequest(request({ model: "a/b c" })), /provider\/model/);
  assert.throws(() => parseNamedModelRequest(request({ variant: "ultra" })), /variant must be one of/);
});

test("named model runs on the requested model with its own variant, never the parent's", async (t) => {
  const { hooks } = fixture(t);
  const output = message(request({ variant: "high" }));
  await hooks.chatMessage({}, output);
  assert.deepEqual(output.message.model, { providerID: "anthropic", modelID: "claude-fable-5-2" });
  assert.equal(output.message.variant, "high");
  const params = { options: {} };
  await hooks.chatParams({ message: output.message, provider: { id: "anthropic" }, model: { id: "claude-fable-5-2" } }, params);
  assert.equal(params.options.reasoningEffort, "high");

  const bare = message(request());
  await hooks.chatMessage({}, bare);
  assert.equal(bare.message.variant, undefined); // no inherited xhigh on another model
});

test("child result reports the resolved model and variant", async (t) => {
  const { hooks } = fixture(t);
  const output = message(request({ variant: "high" }));
  await hooks.chatMessage({}, output);
  await hooks.chatParams({ message: output.message, provider: { id: "anthropic" }, model: { id: "claude-fable-5-2" } }, { options: {} });
  const input = { tool: "task", callID: "call-named", sessionID: "parent" };
  hooks.beforeTool(input, { args: {} });
  hooks.handleEvent({ event: { type: "session.created", properties: { info: { id: "child", parentID: "parent" } } } });
  const result = { output: "Verdict: pass", metadata: { status: "completed" } };
  await hooks.afterTool(input, result);
  assert.deepEqual(result.metadata.aidevopsNamedModel, { childSessionID: "child", model: FABLE, variant: "high" });
  assert.match(result.output, /^\[AIDEvOps named model: model=anthropic\/claude-fable-5-2 variant=high\]\n\nVerdict: pass$/);
  assert.deepEqual(namedModelMetadata({ reason: "named_model", routedModel: FABLE, namedVariant: "low" }),
    { model: FABLE, variant: "low" });
  assert.equal(namedModelMetadata({ reason: "specialist_advice", routedModel: FABLE }), null);
});

test("host running a different model fails closed", async (t) => {
  const { hooks } = fixture(t);
  const output = message(request());
  await hooks.chatMessage({}, output);
  await assert.rejects(
    hooks.chatParams({ message: output.message, provider: { id: "anthropic" }, model: { id: "claude-opus-5-5" } }, { options: {} }),
    /Named model route unavailable: the host did not run anthropic\/claude-fable-5-2/);
});

test("a same-model pin is capped at the parent before native variant options are merged", async (t) => {
  const { hooks } = fixture(t);
  const output = message(request({ model: "anthropic/claude-opus-5-5", variant: "max" }));
  await hooks.chatMessage({}, output);
  assert.equal(output.message.variant, "xhigh"); // parent runs opus at xhigh
  const params = { options: {} };
  await hooks.chatParams({ message: output.message, provider: { id: "anthropic" }, model: { id: "claude-opus-5-5" } }, params);
  assert.equal(params.options.reasoningEffort, "xhigh");
});

test("a host model id containing a slash still matches its provider-qualified pin", async (t) => {
  const NESTED = "openrouter/anthropic/claude-sonnet-4";
  const providerState = { connected: [...providers.connected, "openrouter"], all: [...providers.all,
    { id: "openrouter", models: { "anthropic/claude-sonnet-4": { id: "anthropic/claude-sonnet-4" } } }] };
  const { hooks } = fixture(t, { providerState });
  const output = message(request({ model: NESTED }));
  await hooks.chatMessage({}, output);
  assert.deepEqual(output.message.model, { providerID: "openrouter", modelID: "anthropic/claude-sonnet-4" });
  await hooks.chatParams({ message: output.message, provider: { id: "openrouter" },
    model: { id: "anthropic/claude-sonnet-4" } }, { options: {} });
  await assert.rejects(
    hooks.chatParams({ message: output.message, provider: { id: "anthropic" }, model: { id: "claude-sonnet-4" } }, { options: {} }),
    /the host did not run openrouter\/anthropic\/claude-sonnet-4/);
});

test("uncatalogued, disconnected, unlisted or unreadable models fail closed before inference", async (t) => {
  const { hooks } = fixture(t);
  const cases = [
    [request({ model: "anthropic/claude-nonesuch-9" }), /not in the provider catalogue/],
    [request({ model: "mystery/model-1" }), /not in the provider catalogue/],
  ];
  for (const [text, pattern] of cases) {
    const output = message(text);
    await assert.rejects(hooks.chatMessage({}, output), pattern);
    assert.equal(output.message.model.modelID, "claude-opus-5-5"); // never switched
  }
  const offline = fixture(t, { providerState: { connected: ["openai"], all: providers.all } });
  await assert.rejects(offline.hooks.chatMessage({}, message(request())), /provider 'anthropic' is not connected/);
  const unreadable = createSubagentEffortHooks({}, { modelRouting: routing, agentRoutingState: fixture(t).state });
  await assert.rejects(unreadable.chatMessage({}, message(request())),
    /Named model route unavailable: unable to read provider state for anthropic\/claude-fable-5-2/);
});

test("optional named_model_pins.allowed restricts pins; absent means catalogue-wide", async (t) => {
  assert.equal(routing.namedModelPins, null);
  const restricted = mergeModelRouting(routing, { named_model_pins: { allowed: ["openai/gpt-6.1-sol", "bad", 3] } });
  assert.deepEqual(restricted.namedModelPins, ["openai/gpt-6.1-sol"]);
  assert.deepEqual(mergeModelRouting(restricted, { tiers: {} }).namedModelPins, ["openai/gpt-6.1-sol"]);
  assert.equal(mergeModelRouting(restricted, { named_model_pins: null }).namedModelPins, null);
  const { hooks } = fixture(t, { routingTable: restricted });
  await assert.rejects(hooks.chatMessage({}, message(request())), /not in the routing table's named_model_pins\.allowed/);
  const ok = message(request({ model: "openai/gpt-6.1-sol" }));
  await hooks.chatMessage({}, ok);
  assert.equal(ok.message.model.modelID, "gpt-6.1-sol");
});

test("OpenAI OAuth restrictions apply to named pins like tier routing", async (t) => {
  const restricted = mergeModelRouting(routing, { chatgpt_oauth_restrictions: { openai_unsupported: ["gpt-6.1-sol"] } });
  const { hooks } = fixture(t, { routingTable: restricted });
  const root = process.env.XDG_DATA_HOME;
  writeFileSync(join(root, "opencode", "auth.json"), JSON.stringify({
    anthropic: { type: "api", key: "test-only" }, openai: { type: "oauth", access: "test-only" },
  }));
  await assert.rejects(hooks.chatMessage({}, message(request({ model: "openai/gpt-6.1-sol" }))),
    /Named model route unavailable: openai\/gpt-6.1-sol is not usable for the connected account, auth type/);
});

test("tier routing and specialist-advisor are unchanged by the new profile", async (t) => {
  const { hooks } = fixture(t);
  const research = { message: { sessionID: "child", agent: "research-only" },
    parts: [{ type: "text", text: "[effort:standard] Read README.md and return its first heading" }] };
  await hooks.chatMessage({}, research);
  assert.equal(research.message.model.providerID.length > 0, true);
  const plain = message("not an envelope");
  plain.message.agent = "research-only";
  await hooks.chatMessage({}, plain);
  assert.notEqual(plain.message.model.modelID, "claude-fable-5-2");
});
