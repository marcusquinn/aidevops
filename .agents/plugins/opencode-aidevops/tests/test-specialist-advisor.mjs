// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { execFileSync } from "node:child_process";
import { readFileSync, mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { loadModelRouting, mergeModelRouting, nextRoutingTier, routingProfile } from "../model-routing.mjs";
import { markModelUnavailable, openAIAuthSignature } from "../model-unavailability.mjs";
import { registerAgents } from "../config-agent-profiles.mjs";
import { createSubagentEffortHooks, loadTierReasoningPolicies } from "../subagent-effort.mjs";
import { registerSpecialistAdvisor, validateSpecialistRequest, applyDailyDriverDefaults } from "../specialist-advisor.mjs";

const agentsDir = fileURLToPath(new URL("../../../", import.meta.url));
const table = fileURLToPath(new URL("../../../configs/model-routing-table.json", import.meta.url));
const routing = loadModelRouting([table]);
const agentRoutingPolicy = readFileSync(new URL("../../../reference/agent-routing.md", import.meta.url), "utf8");
const selfImprovementPolicy = readFileSync(new URL("../../../reference/self-improvement.md", import.meta.url), "utf8");
const workerProtocol = readFileSync(new URL("../../../prompts/worker-efficiency-protocol.md", import.meta.url), "utf8");
const envelope = JSON.stringify({
  objective: "Resolve a supplied ordering failure", scope: "Advice only; no tools",
  evidence: "Two concurrent updates overwrite each other; current check fails",
  escalation_reason: "Cheaper analysis did not resolve the supplied failing interleaving",
  output: "Propose an invariant and parent-verifiable check",
});

test("shipped routes prefer Luna for simple and Astra at distinct standard and thinking efforts", () => {
  assert.deepEqual(routingProfile(routing, "simple"), { tier: "simple", model: "openai/gpt-6-luna", variant: "high" });
  assert.deepEqual(routingProfile(routing, "standard"), { tier: "standard", model: "openai/gpt-6.3-astra", variant: "medium" });
  assert.deepEqual(routingProfile(routing, "thinking"), { tier: "thinking", model: "openai/gpt-6.3-astra", variant: "high" });
  assert.equal(nextRoutingTier(routing, "thinking"), "");
  assert.deepEqual(routing.specialistAdvisor, { model: "openai/gpt-6.3-astra", variant: "medium" });
  assert.deepEqual(
    mergeModelRouting(routing, { specialist_advisor: { model: "anthropic/claude-opus-5-5", variant: "xhigh" } }).specialistAdvisor,
    { model: "anthropic/claude-opus-5-5", variant: "xhigh" },
  );
  assert.deepEqual(
    mergeModelRouting(routing, { specialist_advisor: { model: "anthropic/claude-opus-5-5", variant: "max" } }).specialistAdvisor,
    { model: "anthropic/claude-opus-5-5", variant: "max" },
  );
  assert.deepEqual(
    mergeModelRouting(routing, { specialist_advisor: { model: "anthropic/claude-opus-5-5", variant: "low" } }).specialistAdvisor,
    { model: "anthropic/claude-opus-5-5", variant: "medium" },
  );
  assert.equal(mergeModelRouting(routing, { specialist_advisor: { model: "anthropic/claude-opus-5-5", variant: "ultra" } }).specialistAdvisor, null);
  assert.equal(mergeModelRouting(routing, { specialist_advisor: null }).specialistAdvisor, null);
  assert.equal(mergeModelRouting(routing, { specialist_advisor: { model: "invalid", variant: "low" } }).specialistAdvisor, null);
  assert.deepEqual(mergeModelRouting(routing, { tiers: {} }).specialistAdvisor, routing.specialistAdvisor);
  const partial = mergeModelRouting(routing, { tiers: { standard: { models: ["openai/gpt-6.3-astra"], reasoning: {} } } });
  assert.deepEqual(routingProfile(partial, "standard"), {
    tier: "standard", model: "openai/gpt-6.3-astra", variant: "medium",
  });
  assert.deepEqual(routingProfile(routing, "simple"), { tier: "simple", model: "openai/gpt-6-luna", variant: "high" });
});

test("policy requires one bounded highest-capability consultation before an avoidable user decision", () => {
  assert.match(agentRoutingPolicy, /highest-\s*capability configured and authorized advisory route/);
  assert.match(agentRoutingPolicy, /validates the result once/);
  assert.match(selfImprovementPolicy, /highest configured and authorized capable advisory route\s+once/);
  assert.match(workerProtocol, /consult the highest configured and\s+authorized capable advisory route once/);
  assert.match(workerProtocol, /do not repeat an unchanged\s+consultation/);
});

test("decision advice preserves human, route, and failure boundaries", () => {
  assert.match(agentRoutingPolicy, /Advice cannot supply authority, consent, taste or values/);
  assert.match(agentRoutingPolicy, /missing\/disabled profile is\s+unavailable; never silently switch providers/);
  assert.match(workerProtocol, /privacy\/locality, billing and explicit model\s+pins outside model escalation/);
  assert.match(workerProtocol, /provider, authentication, rate-limit or tool failures use their own recovery path/);
});

test("registration supplies canonical tool-free adviser and defaults without replacing user pins", () => {
  const state = { tiers: new Map(), pinned: new Set() };
  const config = { agent: { "Build+": { mode: "primary" } } };
  registerAgents(config, agentsDir, routing, state);
  assert.equal(config.model, "openai/gpt-6.3-astra");
  assert.equal(config.agent["Build+"].variant, "high");
  const advisor = config.agent["specialist-advisor"];
  assert.equal(advisor.model, "openai/gpt-6.3-astra");
  assert.equal(advisor.variant, "medium");
  assert.deepEqual(advisor.tools, { "*": false });
  assert.deepEqual(advisor.permission, { "*": "deny" });
  assert.match(advisor.prompt, /no tools, network, credentials/);
  assert.ok(state.pinned.has("specialist-advisor"));
  assert.equal(registerSpecialistAdvisor(config, agentsDir, routing, state), 0);
  const custom = { model: "other/model", agent: {
    "Build+": { mode: "primary", variant: "high" },
    "specialist-advisor": { disable: true },
  } };
  const before = structuredClone(custom);
  applyDailyDriverDefaults(custom, routing);
  registerSpecialistAdvisor(custom, agentsDir, routing, state);
  assert.deepEqual(custom, before);
  assert.equal(registerSpecialistAdvisor({ agent: {} }, "/nonexistent", routing, state), 0);
});

test("local interactive default can use medium while the thinking tier stays xhigh", () => {
  const customized = mergeModelRouting(routing, {
    interactive_default: { model: "anthropic/claude-opus-5-5", variant: "medium" },
    tiers: { thinking: {
      models: ["anthropic/claude-opus-5-5", "openai/gpt-6-sol"],
      reasoning: { "anthropic/claude-opus-5-5": "xhigh" },
    } },
  });
  const config = { agent: { "Build+": { mode: "primary" } } };
  applyDailyDriverDefaults(config, customized);
  assert.equal(config.model, "anthropic/claude-opus-5-5");
  assert.equal(config.agent["Build+"].variant, "medium");
  assert.deepEqual(routingProfile(customized, "thinking"), {
    tier: "thinking", model: "anthropic/claude-opus-5-5", variant: "xhigh",
  });

  const pinned = { model: "openai/gpt-6-sol", agent: { "Build+": { mode: "primary", variant: "high" } } };
  applyDailyDriverDefaults(pinned, customized);
  assert.deepEqual(pinned, { model: "openai/gpt-6-sol", agent: { "Build+": { mode: "primary", variant: "high" } } });
  assert.equal(mergeModelRouting(customized, { interactive_default: null }).interactiveDefault, null);
  assert.equal(mergeModelRouting(customized, { interactive_default: { model: "invalid", variant: "medium" } }).interactiveDefault, null);
});

test("specialist request requires evidence and an explicit escalation reason", () => {
  assert.doesNotThrow(() => validateSpecialistRequest(`[effort:thinking] ${envelope}`));
  assert.throws(() => validateSpecialistRequest("audit everything"), /JSON evidence envelope/);
  const invalid = JSON.parse(envelope);
  delete invalid.escalation_reason;
  assert.throws(() => validateSpecialistRequest(JSON.stringify(invalid)), /escalation_reason/);
  assert.throws(() => validateSpecialistRequest("null"), /requires objective/);
});

test("unreadable provider state reports a read failure without substituting the specialist", async () => {
  const state = { tiers: new Map(), pinned: new Set() };
  registerAgents({ agent: {} }, agentsDir, routing, state);
  for (const client of [{}, { provider: { list: async () => { throw new Error("offline"); } } }]) {
    const hooks = createSubagentEffortHooks(client, {
      modelRouting: routing, agentRoutingState: state,
    });
    const output = {
      message: { sessionID: "child", agent: "specialist-advisor",
        model: { providerID: "openai", modelID: "gpt-6.3-astra" } },
      parts: [{ type: "text", text: envelope }],
    };
    await assert.rejects(hooks.chatMessage({}, output),
      /Specialist advisory route unavailable: unable to read provider state for openai\/gpt-6\.3-astra.*No automatic substitute/);
    assert.equal(output.message.model.modelID, "gpt-6.3-astra");
  }
});

test("Sol parent can explicitly request Astra advice in interactive and headless hooks", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "advisor-auth-"));
  const previous = process.env.XDG_DATA_HOME;
  process.env.XDG_DATA_HOME = root;
  t.after(() => {
    if (previous === undefined) delete process.env.XDG_DATA_HOME;
    else process.env.XDG_DATA_HOME = previous;
    rmSync(root, { recursive: true, force: true });
  });
  mkdirSync(join(root, "opencode"));
  const authPath = join(root, "opencode", "auth.json");
  const providers = { connected: ["openai"], all: [{ id: "openai", models: {
    "gpt-6-astra": { id: "gpt-6-astra" }, "gpt-6.1-sol": { id: "gpt-6.1-sol" },
  } }] };
  // Pin ChatGPT-OAuth-denylisted routes so OAuth refusal stays covered after
  // the shipped defaults moved to OAuth-supported gpt-6.3-astra (GH#42711).
  const legacy = mergeModelRouting(routing, {
    specialist_advisor: { model: "openai/gpt-6-astra", variant: "medium" },
    tiers: { standard: { models: ["anthropic/claude-sonnet-5-5", "openai/gpt-6.1-sol"],
      reasoning: { "anthropic/claude-sonnet-5-5": "medium", "openai/gpt-6.1-sol": "medium" } } },
  });
  for (const isHeadless of [false, true]) {
    writeFileSync(authPath, JSON.stringify({ openai: { type: "api", key: "test-only" } }));
    const state = { tiers: new Map(), pinned: new Set() };
    const config = { agent: {} };
    registerAgents(config, agentsDir, legacy, state);
    const client = { provider: { list: async () => ({ data: providers }) }, session: {
      get: async ({ path }) => ({ data: path.id === "child"
        ? { id: "child", parentID: "parent" }
        : { id: "parent", model: { providerID: "openai", modelID: "gpt-5.6-sol" }, variant: "medium" } }),
    } };
    const hooks = createSubagentEffortHooks(client, {
      modelRouting: legacy, tierReasoning: loadTierReasoningPolicies([table]), agentRoutingState: state,
      isHeadless: () => isHeadless,
    });
    const output = {
      message: { sessionID: "child", agent: "specialist-advisor", variant: "low",
        model: { providerID: "openai", modelID: "gpt-6-astra" } },
      parts: [{ type: "text", text: envelope }],
    };
    await hooks.chatMessage({}, output);
    assert.equal(output.message.model.modelID, "gpt-6-astra");
    const params = { options: {} };
    await hooks.chatParams({ message: output.message, provider: { id: "openai" }, model: { id: "gpt-6-astra" } }, params);
    assert.equal(params.options.reasoningEffort, "medium");
    writeFileSync(authPath, JSON.stringify({ openai: { type: "oauth", access: "test-only" } }));
    await assert.rejects(hooks.chatMessage({}, output), /Specialist advisory route unavailable.*No automatic substitute/);
    assert.equal(output.message.model.modelID, "gpt-6-astra");
    const research = { message: { sessionID: "child", agent: "research-only" },
      parts: [{ type: "text", text: "[effort:standard] Read README.md and return its first heading" }] };
    await assert.rejects(hooks.chatMessage({}, research), /No connected model is available/);
    writeFileSync(authPath, JSON.stringify({ openai: { type: "api", key: "test-only" } }));
    await hooks.chatMessage({}, research);
    assert.equal(research.message.model.modelID, "gpt-6.1-sol");
    output.parts[0].text = "Use Astra for no stated reason";
    await assert.rejects(hooks.chatMessage({}, output), /JSON evidence envelope/);
  }
});

test("same-model specialist advisor keeps configured max effort while ordinary children stay clamped (GH#42426)", async () => {
  const opus = "anthropic/claude-opus-5-5";
  const customized = mergeModelRouting(routing, {
    specialist_advisor: { model: opus, variant: "max" },
  });
  const state = { tiers: new Map(), pinned: new Set() };
  const config = { agent: { "Build+": { mode: "primary" } } };
  registerAgents(config, agentsDir, customized, state);
  assert.equal(config.agent["specialist-advisor"].model, opus);
  assert.equal(config.agent["specialist-advisor"].variant, "max");

  const providers = { connected: ["anthropic"], all: [{ id: "anthropic", models: {
    "claude-opus-5-5": { id: "claude-opus-5-5" },
  } }] };
  const client = {
    provider: { list: async () => ({ data: providers }) },
    session: {
      get: async ({ path }) => ({ data: path.id === "parent"
        ? { id: "parent", model: { providerID: "anthropic", modelID: "claude-opus-5-5" }, variant: "medium" }
        : { id: path.id, parentID: "parent" } }),
    },
  };
  const hooks = createSubagentEffortHooks(client, {
    modelRouting: customized,
    tierReasoning: loadTierReasoningPolicies([table]),
    agentRoutingState: state,
    isHeadless: () => false,
  });

  const advisorMsg = {
    message: {
      sessionID: "child-advisor", agent: "specialist-advisor", variant: "max",
      model: { providerID: "anthropic", modelID: "claude-opus-5-5" },
    },
    parts: [{ type: "text", text: envelope }],
  };
  await hooks.chatMessage({}, advisorMsg);
  const advisorParams = { options: { reasoning_effort: "medium" } };
  await hooks.chatParams(
    { message: advisorMsg.message, provider: { id: "anthropic" }, model: { id: "claude-opus-5-5" } },
    advisorParams,
  );
  assert.equal(advisorParams.options.reasoningEffort, "max");
  assert.equal(advisorParams.options.reasoning_effort, "max");

  const ordinaryMsg = {
    message: {
      sessionID: "child-ordinary", agent: "research-only",
      model: { providerID: "anthropic", modelID: "claude-opus-5-5" },
    },
    parts: [{ type: "text", text: "[effort:thinking] Inspect the retry boundary" }],
  };
  await hooks.chatMessage({}, ordinaryMsg);
  const ordinaryParams = { options: {} };
  await hooks.chatParams(
    { message: ordinaryMsg.message, provider: { id: "anthropic" }, model: { id: "claude-opus-5-5" } },
    ordinaryParams,
  );
  assert.equal(ordinaryParams.options.reasoningEffort, "medium");
});

test("missing specialist model reports catalogue gap with available names and override guidance (GH#43965)", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "advisor-catalogue-"));
  const previous = process.env.XDG_DATA_HOME;
  process.env.XDG_DATA_HOME = root;
  t.after(() => {
    if (previous === undefined) delete process.env.XDG_DATA_HOME;
    else process.env.XDG_DATA_HOME = previous;
    rmSync(root, { recursive: true, force: true });
  });
  mkdirSync(join(root, "opencode"));
  const authPath = join(root, "opencode", "auth.json");
  const providers = {
    connected: ["openai"],
    all: [{
      id: "openai",
      models: {
        "gpt-6.1-sol": { id: "gpt-6.1-sol" },
        "gpt-6-astra": { id: "gpt-6-astra" },
        "gpt-6-luna": { id: "gpt-6-luna" },
      },
    }],
  };
  const state = { tiers: new Map(), pinned: new Set() };
  registerAgents({ agent: {} }, agentsDir, routing, state);
  const hooksFor = (providerState, extraOptions = {}) => createSubagentEffortHooks(
    { provider: { list: async () => ({ data: providerState }) } },
    { modelRouting: routing, agentRoutingState: state, ...extraOptions },
  );
  const output = {
    message: {
      sessionID: "child-missing",
      agent: "specialist-advisor",
      model: { providerID: "openai", modelID: "gpt-6.3-astra" },
    },
    parts: [{ type: "text", text: envelope }],
  };

  writeFileSync(authPath, JSON.stringify({ openai: { type: "api", key: "test-only" } }));
  await assert.rejects(
    hooksFor(providers).chatMessage({}, output),
    /Specialist advisory route unavailable: openai\/gpt-6\.3-astra is not in the 'openai' provider catalogue \(available: gpt-6-astra, gpt-6-luna, gpt-6\.1-sol\)\. No automatic substitute is authorized; upgrade OpenCode or choose a model under specialist_advisor in ~\/\.aidevops\/agents\/custom\/configs\/model-routing-table\.json\./,
  );

  // ChatGPT OAuth excludes OAuth-denylisted models from the suggested catalogue names.
  writeFileSync(authPath, JSON.stringify({ openai: { type: "oauth", access: "test-only" } }));
  await assert.rejects(
    hooksFor(providers).chatMessage({}, output),
    /Specialist advisory route unavailable: openai\/gpt-6\.3-astra is not in the 'openai' provider catalogue \(available: gpt-6-luna\)\. No automatic substitute is authorized/,
  );

  // Active entitlement rejections and provider cooldowns are also excluded from catalogue hints.
  writeFileSync(authPath, JSON.stringify({ openai: { type: "oauth", access: "rejected-token-43965" } }));
  markModelUnavailable("openai/gpt-6-luna", openAIAuthSignature("rejected-token-43965"));
  await assert.rejects(
    hooksFor(providers).chatMessage({}, output),
    /not in the 'openai' provider catalogue \(no routable models listed\)/,
  );
  writeFileSync(authPath, JSON.stringify({ openai: { type: "api", key: "test-only" } }));
  await assert.rejects(
    hooksFor(providers, {
      resolveRateLimits: () => ({ openai: Date.now() + 60_000 }),
    }).chatMessage({}, output),
    /not in the 'openai' provider catalogue \(no routable models listed\)/,
  );

  // Truncates long catalogues to 12 names with an overflow count, and handles empty catalogues.
  writeFileSync(authPath, JSON.stringify({ openai: { type: "api", key: "test-only" } }));
  const manyModels = Object.fromEntries(Array.from({ length: 14 }, (_, i) => [`m-${String(i).padStart(2, "0")}`, { id: `m-${String(i).padStart(2, "0")}` }]));
  await assert.rejects(
    hooksFor({ connected: ["openai"], all: [{ id: "openai", models: manyModels }] }).chatMessage({}, output),
    /available: m-00, m-01, m-02, m-03, m-04, m-05, m-06, m-07, m-08, m-09, m-10, m-11, \+2 more\)/,
  );
  await assert.rejects(
    hooksFor({ connected: ["openai"], all: [{ id: "openai", models: {} }] }).chatMessage({}, output),
    /not in the 'openai' provider catalogue \(no routable models listed\)/,
  );

  // Disconnected or credential-less config providers must keep generic unavailability (no unroutable suggestions).
  const singleModel = [{ id: "openai", models: { "gpt-6-luna": { id: "gpt-6-luna" } } }];
  await assert.rejects(
    hooksFor({ connected: ["anthropic"], all: singleModel }).chatMessage({}, output),
    /not available for the connected account or locality policy/,
  );
  await assert.rejects(
    hooksFor({ connected: ["openai"], all: [{ id: "openai", source: "config", models: { "gpt-6-luna": { id: "gpt-6-luna" } } }] }).chatMessage({}, output),
    /not available for the connected account or locality policy/,
  );

  // Local-only bound sessions must never recommend remote models in a catalogue-gap error.
  // initLocalOnlyPolicy is write-once per process, so verify in a fresh subprocess.
  const localOnlyProbe = [
    `import assert from "node:assert/strict";`,
    `import { loadModelRouting } from ${JSON.stringify(new URL("../model-routing.mjs", import.meta.url).href)};`,
    `import { registerAgents } from ${JSON.stringify(new URL("../config-agent-profiles.mjs", import.meta.url).href)};`,
    `import { createSubagentEffortHooks } from ${JSON.stringify(new URL("../subagent-effort.mjs", import.meta.url).href)};`,
    `const routing = loadModelRouting([${JSON.stringify(table)}]);`,
    `const state = { tiers: new Map(), pinned: new Set() };`,
    `registerAgents({ agent: {} }, ${JSON.stringify(agentsDir)}, routing, state);`,
    `const hooks = createSubagentEffortHooks({ provider: { list: async () => ({ data: { connected: ["openai"], all: [{ id: "openai", models: { "gpt-6-luna": { id: "gpt-6-luna" } } }] } }) } }, { modelRouting: routing, agentRoutingState: state });`,
    `await assert.rejects(hooks.chatMessage({}, { message: { sessionID: "child-local", agent: "specialist-advisor", model: { providerID: "openai", modelID: "gpt-6.3-astra" } }, parts: [{ type: "text", text: ${JSON.stringify(envelope)} }] }), /not available for the connected account or locality policy/);`,
  ].join("\n");
  execFileSync(process.execPath, ["--input-type=module", "-e", localOnlyProbe], {
    env: { ...process.env, AIDEVOPS_RUNTIME_POLICY: "local-only", XDG_DATA_HOME: root },
    stdio: "pipe",
  });
  assert.equal(output.message.model.modelID, "gpt-6.3-astra");
});
