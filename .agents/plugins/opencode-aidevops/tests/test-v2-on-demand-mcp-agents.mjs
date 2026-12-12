// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import { test } from "node:test";
import { getOnDemandMcpAgents, registerMcpServers } from "../mcp-registry.mjs";
import { registerV2OnDemandMcpAgents } from "../v2-on-demand-mcp-agents.mjs";
import { createV2McpActivationTool, createV2McpRuntime } from "../v2-mcp-adapter.mjs";

const AGENTS_DIR = new URL("../../../", import.meta.url).pathname;

function editor(initial = []) {
  const agents = new Map(initial.map((agent) => [agent.id, agent]));
  return {
    agents,
    list: () => [...agents.values()],
    get: (id) => agents.get(id),
    update(id, change) {
      if (!agents.has(id)) agents.set(id, { id, mode: "subagent", hidden: false, permissions: [] });
      change(agents.get(id));
    },
  };
}

// Mirrors OpenCode V2 PermissionV2.evaluate: last matching rule wins, else "ask".
const match = (value, pattern) => new RegExp(`^${pattern.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*")}$`).test(value);
function effect(agent, action, resource = "x") {
  return agent.permissions.findLast((rule) => match(action, rule.action) && match(resource, rule.resource))?.effect ?? "ask";
}

function setup(initial) {
  const tools = {};
  registerMcpServers({ mcp: {}, tools }, { runtime: { platform: process.platform } });
  const host = editor(initial ?? [
    { id: "general", mode: "subagent", permissions: [{ action: "*", resource: "*", effect: "allow" }] },
    { id: "Build+", mode: "primary", permissions: [{ action: "*", resource: "*", effect: "allow" }] },
  ]);
  const created = registerV2OnDemandMcpAgents(host, { agentsDir: AGENTS_DIR, toolPolicy: tools });
  return { host, created, tools };
}

test("V2 registers every on-demand MCP activation agent with its activation prompt", () => {
  const { host, created } = setup();
  const mcps = getOnDemandMcpAgents();
  assert.equal(created, mcps.length);
  for (const mcp of mcps) {
    const agent = host.get(mcp.agentName);
    assert.equal(agent.mode, "subagent", mcp.agentName);
    assert.match(agent.system, new RegExp(`name \\"${mcp.name}\\"`));
    assert.equal(effect(agent, "aidevops_mcp"), "allow", mcp.agentName);
  }
  // GH#34219 reproducer: the activation tool requires the caller to be the
  // registry's activation agent, which must now exist and be selectable.
  const seoUtils = mcps.find((mcp) => mcp.name === "seo-utils");
  assert.equal(host.get(seoUtils.agentName).hidden, false);
  assert.equal(effect(host.get(seoUtils.agentName), "seo-utils_query"), "allow");
  assert.equal(effect(host.get("Build+"), "seo-utils_query"), "deny");
});

test("V2 scopes MCP tools and activation to the owning agent", () => {
  const { host } = setup();
  const build = host.get("Build+");
  assert.equal(effect(build, "aidevops_mcp"), "deny");
  assert.equal(effect(build, "context7_resolve-library-id"), "deny");
  assert.equal(effect(build, "read"), "allow");
  const context7 = host.get("context7");
  assert.equal(effect(context7, "context7_resolve-library-id"), "allow");
  assert.equal(effect(context7, "sentry_search_issues"), "deny");
  assert.equal(effect(context7, "bash"), "deny");
  assert.equal(effect(context7, "edit"), "deny");
});

test("V2 activation agents keep authored restrictions and exact tool allowlists", () => {
  const { host } = setup();
  const blender = host.get("blender");
  assert.equal(effect(blender, "bash"), "deny");
  assert.equal(effect(blender, "glob"), "deny");
  assert.equal(effect(blender, "grep"), "allow");
  assert.equal(effect(blender, "blender-lab_execute"), "allow");
  const mobile = getOnDemandMcpAgents().find((mcp) => mcp.allowedTools);
  const agent = host.get(mobile.agentName);
  assert.equal(effect(agent, mobile.allowedTools[0]), mobile.approvalRequiredTools?.includes(mobile.allowedTools[0]) ? "ask" : "allow");
  assert.equal(effect(agent, `${mobile.toolPattern.slice(0, -1)}unlisted_tool`), "deny");
});

test("V2 operator activation agents keep their prompt and explicit activation rule", () => {
  const operator = {
    id: "context7", mode: "subagent", system: "Operator prompt",
    permissions: [{ action: "aidevops_mcp", resource: "*", effect: "ask" }],
  };
  const { host, created } = setup([operator]);
  assert.equal(created, getOnDemandMcpAgents().length - 1);
  assert.equal(host.get("context7").system, "Operator prompt");
  assert.equal(effect(host.get("context7"), "aidevops_mcp"), "ask");
  assert.equal(effect(host.get("context7"), "context7_query-docs"), "allow");
});

test("V2 configured MCPs start disabled, activate only as their agent and track reload/removal", async () => {
  const configured = new Map([
    ["custom.server", { type: "remote", url: "https://example.invalid/mcp", disabled: false }],
    ["another-mcp", { type: "local", command: ["not-executed"], disabled: false }],
  ]);
  const original = JSON.stringify([...configured]);
  let transformed;
  let transform;
  let reloads = 0;
  let host;
  const apply = () => {
    transformed = new Map(structuredClone([...configured]));
    transform({
      list: () => [...transformed], get: (name) => transformed.get(name),
      set: (name, value) => transformed.set(name, value),
      update: (name, change) => change(transformed.get(name)),
    });
  };
  const runtime = createV2McpRuntime({ mcp: {
    async transform(callback) { transform = callback; apply(); return { async dispose() {} }; },
    async reload() { reloads++; apply(); },
    async list() { return { data: [...transformed].map(([name, value]) => ({ name, status: { status: value.disabled ? "disabled" : "connected" } })) }; },
  } }, process.cwd(), { onUserMcpsChanged() {
    host = editor([{ id: "general", permissions: [] }, { id: "build", permissions: [] }]);
    registerV2OnDemandMcpAgents(host, { agentsDir: AGENTS_DIR, toolPolicy: runtime.toolPolicy(), userMcps: runtime.userMcps });
  } });
  await runtime.initialize();
  await runtime.client.status();
  // Use the existing activation factory's schema seam, without host packages.
  const schema = { describe() { return this; } };
  const tool = Object.assign((definition) => definition, { schema: { enum: () => schema, string: () => schema } });
  const activation = createV2McpActivationTool(tool, runtime, process.cwd());
  assert.equal(transformed.get("custom.server").disabled, true);
  assert.ok(host.get("another-mcp"));
  assert.equal(effect(host.get("build"), "custom_server_query"), "deny");
  assert.equal(effect(host.get("custom.server-mcp"), "custom_server_query"), "allow");
  assert.equal(effect(host.get("another-mcp"), "custom_server_query"), "deny");
  const args = { action: "connect", name: "custom.server" };
  assert.match(await activation.execute(args, { agent: "build" }), /scoped to/);
  assert.equal(reloads, 0);
  assert.match(await activation.execute(args, { agent: "custom.server-mcp" }), /^Connected/);
  assert.equal(transformed.get("custom.server").disabled, false);
  assert.match(await activation.execute({ ...args, action: "disconnect" }, { agent: "custom.server-mcp" }), /^Disconnected/);
  assert.equal(transformed.get("custom.server").disabled, true);
  assert.equal(JSON.stringify([...configured]), original, "never rewrite persisted user config");
  assert.match(await activation.execute({ action: "connect", name: "unknown" }, { agent: "unknown-mcp" }), /Error:/);
  configured.delete("custom.server");
  apply();
  await runtime.client.status();
  assert.equal(runtime.userMcps.has("custom.server"), false);
  assert.match(await activation.execute(args, { agent: "custom.server-mcp" }), /Error:/);
  configured.set("custom.server", { type: "remote", url: "https://example.invalid/mcp" });
  apply();
  await runtime.client.status();
  assert.equal(transformed.get("custom.server").disabled, true);
  assert.ok(host.get("custom.server-mcp"));
  assert.match(await activation.execute(args, { agent: "custom.server-mcp" }), /^Connected/);
  await runtime.dispose();
});

test("GH#42799: an ACP reply-channel MCP stays enabled and directly callable", async () => {
  const configured = new Map([
    ["buzz", { type: "remote", url: "http://127.0.0.1:9/mcp", headers: {} }],
    ["custom.server", { type: "remote", url: "https://example.invalid/mcp" }],
  ]);
  let transformed;
  let transform;
  const apply = () => {
    transformed = new Map(structuredClone([...configured]));
    transform({
      list: () => [...transformed], get: (name) => transformed.get(name),
      set: (name, value) => transformed.set(name, value),
      update: (name, change) => change(transformed.get(name)),
    });
  };
  const ctx = { mcp: {
    async transform(callback) { transform = callback; apply(); return { async dispose() {} }; },
    async reload() { apply(); },
    async list() { return { data: [] }; },
  } };
  const runtime = createV2McpRuntime(ctx, process.cwd(), { sessionMcpNames: ["buzz"] });
  await runtime.initialize();
  assert.equal(transformed.get("buzz").disabled, undefined, "never disable the session reply channel");
  assert.equal(runtime.userMcps.has("buzz"), false, "no on-demand activation agent");
  assert.equal(runtime.toolPolicy()["buzz_*"], undefined, "no global tool deny");
  assert.equal(runtime.hasSessionMcp("buzz"), true);
  assert.equal(transformed.get("custom.server").disabled, true, "other servers stay on demand");
  configured.delete("buzz");
  apply();
  assert.equal(runtime.hasSessionMcp("buzz"), false, "absence is observable for the blocker guidance");
  configured.set("buzz", { type: "remote", url: "http://127.0.0.1:9/mcp", disabled: true });
  apply();
  assert.equal(runtime.hasSessionMcp("buzz"), false, "a disabled reply server is not callable");
  // A user MCP overlapping the session namespace must not deny session tools.
  configured.set("buzz", { type: "remote", url: "http://127.0.0.1:9/mcp" });
  configured.set("buzz_watch", { type: "remote", url: "https://example.invalid/mcp" });
  apply();
  assert.equal(runtime.userMcps.get("buzz_watch").namespaceConflict, true);
  assert.equal(runtime.toolPolicy()["buzz_watch_*"], undefined, "no deny that matches session tools");
  assert.equal(transformed.get("buzz_watch").disabled, true);
  configured.delete("buzz_watch");
  await runtime.dispose();

  // Without the reply-channel binding, a same-named server is an ordinary user MCP.
  configured.set("buzz", { type: "remote", url: "http://127.0.0.1:9/mcp" });
  const ordinary = createV2McpRuntime(ctx, process.cwd());
  await ordinary.initialize();
  assert.equal(transformed.get("buzz").disabled, true);
  assert.equal(ordinary.userMcps.has("buzz"), true);
  assert.equal(ordinary.hasSessionMcp("buzz"), false);
  await ordinary.dispose();
});

test("V2 user activation never takes over an existing agent or colliding namespace", () => {
  const host = editor([{ id: "custom-mcp", system: "operator", permissions: [] }]);
  const userMcps = new Map([
    ["custom", { name: "custom", agentName: "custom-mcp", toolPattern: "custom_*" }],
    ["collision", { name: "collision", agentName: "collision-mcp", toolPattern: "collision_*", namespaceConflict: true }],
  ]);
  registerV2OnDemandMcpAgents(host, { agentsDir: AGENTS_DIR, userMcps, toolPolicy: { "custom_*": false, "collision_*": false } });
  assert.equal(host.get("custom-mcp").system, "operator");
  assert.equal(effect(host.get("custom-mcp"), "aidevops_mcp"), "deny");
  assert.equal(userMcps.get("custom").activationEnabled, false);
  assert.equal(userMcps.get("collision").activationEnabled, false);
  assert.equal(host.get("collision-mcp"), undefined);
});
