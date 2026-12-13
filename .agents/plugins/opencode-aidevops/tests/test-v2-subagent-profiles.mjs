// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import { test } from "node:test";
import { registerV2SubagentProfiles } from "../v2-subagent-profiles.mjs";
import { annotateResearchLaunch, createChildLineage, routeV2Research } from "../v2-subagent-routing.mjs";
import { normalizeModelRouting } from "../model-routing.mjs";

const AGENTS_DIR = new URL("../../../", import.meta.url).pathname;
const ROUTING = { specialistAdvisor: { model: "openai/gpt-6-astra", variant: "medium" } };

test("a native launch offers attribution only, never a completion or acceptance", () => {
  const event = { tool: "subagent", status: "completed", input: { agent: "research-only" }, sessionID: "ses_parent" };
  const output = { output: "launched", metadata: { status: "running", sessionID: "ses_child" } };
  const context = () => ({ objectiveID: "objective:one", runID: "run:one" });
  annotateResearchLaunch({ ...event, status: "error" }, output, context);
  annotateResearchLaunch({ ...event, input: { ...event.input, sessionID: "ses_child" } }, output, context);
  annotateResearchLaunch(event, output, () => null);
  assert.equal(output.output, "launched");
  annotateResearchLaunch(event, output, context);
  assert.equal(output.metadata.aidevopsObjective.contributionID, "opencode-child:ses_child");
  assert.match(output.output, /After reviewing the background result/);
  assert.doesNotMatch(output.output, /outcome=|verified|accepted_unchanged/);
});

test("native research routing respects tier, permission, pins and parent ceiling", async () => {
  const routing = normalizeModelRouting({ tiers: {
    simple: { models: ["other/a", "local/small"], reasoning: { "local/small": "high" } },
    standard: { models: ["local/main"], reasoning: { "local/main": "medium" } },
  } });
  const parent = { providerID: "local", id: "main", variant: "max" };
  const models = ["main", "small"].map((id) => ({ id, providerID: "local",
    variants: [{ id: "high" }, { id: "medium" }] }));
  const ctx = {
    session: { get: () => ({ data: { model: parent } }) },
    agent: { get: () => ({ data: { id: "research-only" } }) },
    model: { list: () => ({ data: models }) },
  };
  async function run(overrides = {}, options = {}) {
    const input = { agent: "research-only", prompt: "[effort:simple] Find evidence", ...overrides };
    await routeV2Research({ tool: "subagent", sessionID: "root", input }, {
      ctx, managed: true, routing, policy: {}, availability: () => ({}), env: {}, assertRoute() {}, ...options,
    });
    return input.model;
  }
  assert.equal(await run(), "local/small#high");
  const standard = { prompt: "[effort:standard] Find evidence" };
  assert.equal(await run(standard), "local/main#medium");
  assert.equal(await run({ model: "explicit/pin" }), "explicit/pin");
  for (const args of [{ sessionID: "resume" }, { agent: "specialist-advisor" }, { prompt: "quote [effort:simple]" }]) {
    assert.equal(await run(args), undefined);
  }
  for (const opts of [{ managed: false }, { policy: { bound: true } }, { env: { AIDEVOPS_V2_RESEARCH_ROUTING: "0" } },
    { assertRoute() { throw new Error("not allowed"); } }]) assert.equal(await run({}, opts), undefined);
  for (const response of [{ data: null }, { data: { id: "research-only" }, error: {} },
    { data: { id: "other" } }, { id: "research-only", model: "operator/pin" }]) {
    assert.equal(await run({}, { ctx: { ...ctx, agent: { get: () => response } } }), undefined);
  }
  parent.variant = "low";
  assert.equal(await run(standard), undefined);
  assert.equal(await run(), "local/small#high", "different models have independent variant scales");
  parent.variant = "max";
  models.pop();
  assert.equal(await run(), undefined);
  const lineage = createChildLineage(routing);
  const data = { sessionID: "child", parentID: "root", model: parent };
  assert.equal(lineage({ type: "session.step.started", data }), undefined);
  lineage({ type: "session.created", data });
  assert.equal(lineage({ type: "session.step.started", data }).parentSessionID, "root");
  lineage({ type: "session.deleted", data });
  assert.equal(lineage({ type: "session.step.started", data }), undefined);
});

function editor(initial = []) {
  const agents = new Map(initial.map((agent) => [agent.id, agent]));
  return {
    agents,
    get: (id) => agents.get(id),
    update(id, change) {
      if (!agents.has(id)) agents.set(id, { id, mode: "subagent", hidden: false, permissions: [] });
      change(agents.get(id));
    },
  };
}

// Mirrors OpenCode V2 PermissionV2.evaluate: last matching rule wins, else "ask".
const match = (value, pattern) => new RegExp(`^${pattern.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*")}$`).test(value);
const effect = (agent, action, resource = "x") =>
  agent.permissions.findLast((rule) => match(action, rule.action) && match(resource, rule.resource))?.effect ?? "ask";

const general = { id: "general", mode: "subagent", permissions: [{ action: "*", resource: "*", effect: "allow" }] };

test("V2 registers research-only, specialist-advisor and domain roles", () => {
  const host = editor([general]);
  assert.equal(registerV2SubagentProfiles(host, { agentsDir: AGENTS_DIR, routing: ROUTING, env: {} }), 4);
  for (const name of ["research-only", "specialist-advisor", "domain-focused", "domain-light"]) {
    const agent = host.get(name);
    assert.equal(agent.mode, "subagent", name);
    assert.equal(agent.hidden, false, name);
    assert.ok(agent.system && agent.description, name);
  }
});

test("V2 delegated agents cannot edit; inference-only roles deny everything", () => {
  const host = editor([general]);
  registerV2SubagentProfiles(host, { agentsDir: AGENTS_DIR, routing: ROUTING, env: {} });
  assert.equal(effect(host.get("research-only"), "edit"), "deny");
  assert.equal(effect(host.get("research-only"), "shell"), "deny");
  for (const name of ["specialist-advisor", "domain-focused", "domain-light"]) {
    assert.equal(effect(host.get(name), "read"), "deny", name);
    assert.equal(effect(host.get(name), "edit"), "deny", name);
  }
});

test("AI research ceiling makes research-only inference-only", () => {
  const host = editor([general]);
  registerV2SubagentProfiles(host, { agentsDir: AGENTS_DIR, env: { AIDEVOPS_AI_RESEARCH_TOOL_CEILING: "1" } });
  assert.equal(effect(host.get("research-only"), "read"), "deny");
  assert.equal(host.get("specialist-advisor"), undefined); // no routing, no adviser
});

test("V2 keeps operator agents and fails closed on a missing source", () => {
  const custom = { id: "research-only", mode: "subagent", system: "Operator", permissions: [] };
  const host = editor([general, custom]);
  registerV2SubagentProfiles(host, { agentsDir: AGENTS_DIR, env: {} });
  assert.equal(host.get("research-only"), custom);
  const empty = editor([general]);
  registerV2SubagentProfiles(empty, { agentsDir: "/nonexistent-aidevops-agents", routing: ROUTING, env: {} });
  assert.equal(empty.get("research-only"), undefined);
  assert.equal(empty.get("specialist-advisor"), undefined);
});
