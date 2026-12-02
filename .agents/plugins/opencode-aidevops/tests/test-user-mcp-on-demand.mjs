// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { createMcpActivationTool } from "../mcp-activation-tool.mjs";
import { registerMcpServers } from "../mcp-registry.mjs";
import { applyUserOnDemandMcps, getUserOnDemandMcps } from "../user-mcp-on-demand.mjs";

const AGENTS_DIR = join(fileURLToPath(new URL(".", import.meta.url)), "../../..");
const schemaNode = { describe() { return this; } };
const z = { enum: () => schemaNode, string: () => schemaNode };
const tool = (definition) => definition;

const EXPECTED = [
  { name: "stitch", pattern: "stitch_*", agentName: "stitch-mcp" },
  { name: "re.tools", pattern: "re_tools_*", agentName: "re_tools-mcp" },
  { name: "foo-mcp", pattern: "foo-mcp_*", agentName: "foo-mcp" },
];

function loadUserConfig(directory, logs) {
  const config = {
    mcp: {
      stitch: { type: "remote", url: "https://example.invalid/mcp", enabled: true },
      "re.tools": { type: "local", command: ["re-mcp"] },
      "foo-mcp": { type: "local", command: ["foo"], enabled: false },
    },
    tools: {},
    agent: {},
  };
  registerMcpServers(config);
  applyUserOnDemandMcps(config, { agentsDir: AGENTS_DIR, directory, log: (line) => logs.push(line) });
  return config;
}

test("GH#40958: no configured MCP starts enabled, including user-added servers", () => {
  const logs = [];
  const config = loadUserConfig("/nonexistent/gh40958-config", logs);
  const enabled = Object.entries(config.mcp).filter(([, entry]) => entry.enabled !== false);
  assert.deepEqual(enabled, []);
  assert.deepEqual(logs, [
    "[aidevops] User MCPs load on demand via their activation agents: "
      + "stitch → @stitch-mcp, re.tools → @re_tools-mcp, foo-mcp → @foo-mcp",
  ]);
});

test("GH#40958: each user MCP gets a scoped activation agent and a global tool deny", () => {
  const config = loadUserConfig("/nonexistent/gh40958-agents", []);
  EXPECTED.forEach(({ name, pattern, agentName }) => {
    const agent = config.agent[agentName];
    assert.equal(config.tools[pattern], false, name);
    assert.equal(agent.mode, "subagent", name);
    assert.equal(agent.tools[pattern], true, name);
    assert.equal(agent.tools.aidevops_mcp, true, name);
    assert.ok(agent.prompt.includes(`name "${name}"`), name);
    assert.match(agent.prompt, /untrusted data/);
  });
});

test("GH#40958: aidevops_mcp connects a user MCP only from its activation agent", async () => {
  const directory = "/nonexistent/gh40958-activation";
  loadUserConfig(directory, []);
  const calls = [];
  const activation = createMcpActivationTool(tool, z, {
    client: { async connect(args) { calls.push(args.path.name); } },
    allowedNames: ["playwriter"],
    userMcps: () => getUserOnDemandMcps(directory),
  });
  assert.match(await activation.execute({ action: "connect", name: "stitch" }, { agent: "build" }),
    /scoped to the stitch-mcp agent; no lifecycle change/);
  assert.match(await activation.execute({ action: "connect", name: "unconfigured" }, { agent: "stitch-mcp" }),
    /only registry-approved or user-configured/);
  assert.deepEqual(calls, []);
  assert.match(await activation.execute({ action: "connect", name: "stitch" }, { agent: "stitch-mcp" }),
    /Connected MCP stitch for the stitch-mcp agent/);
  assert.deepEqual(calls, ["stitch"]);
});

test("GH#41121: eligible primaries can delegate to user MCP activation agents", () => {
  const local = (command) => ({ type: "local", command: [command] });
  const config = {
    mcp: { slack: { type: "remote", url: "https://example.invalid/mcp" }, "acme.db": local("a"), acme_db: local("b") },
    agent: {
      "Build+": { mode: "primary", permission: { task: { "*": "deny", general: "allow", "slack-mcp": "deny" } } },
      Research: { mode: "primary", permission: { task: { "*": "deny", "research-only": "allow" } } },
      Locked: { mode: "primary", permission: { task: "deny" } },
      Shadowed: { mode: "primary", permission: { task: { general: "allow", "*": "deny" } } },
      Wildcard: { mode: "primary", permission: { task: { "*": "deny", "gen*": "allow" } } },
      helper: { mode: "subagent", permission: { task: { "*": "deny", general: "allow" } } },
    },
  };
  registerMcpServers(config);
  applyUserOnDemandMcps(config, { agentsDir: AGENTS_DIR, directory: "/nonexistent/gh41121", log: () => {} });

  const build = config.agent["Build+"].permission.task;
  assert.equal(build["slack-mcp"], "allow");
  assert.equal(build["acme_db-mcp"], "allow");
  assert.equal(Object.keys(build).at(-1), "acme_db-mcp", "grants must follow the wildcard deny");
  assert.ok(Object.keys(build).indexOf("slack-mcp") > Object.keys(build).indexOf("*"));
  assert.equal(build["acme_db-mcp-user"], undefined, "collision-skipped MCPs get no grant");
  assert.equal(config.agent.Research.permission.task["slack-mcp"], undefined);
  assert.equal(config.agent.Locked.permission.task, "deny");
  assert.equal(config.agent.Shadowed.permission.task["slack-mcp"], undefined, "a later '*' deny overrides general");
  assert.equal(config.agent.Wildcard.permission.task["slack-mcp"], "allow", "a wildcard allow covers general");
  assert.equal(config.agent.helper.permission.task["slack-mcp"], undefined);
});

test("GH#40958: activation grants never reach another MCP and user allows cannot re-enable tools", () => {
  const directory = "/nonexistent/gh40958-isolation";
  const logs = [];
  const local = (command) => ({ type: "local", command: [command] });
  const config = {
    mcp: {
      sales: local("s"), sales_admin: local("sa"), "acme.db": local("a"), acme_db: local("b"),
      foo: local("f"), "foo-mcp": local("fm"),
    },
    permission: { "sales_*": "allow", "*": "allow" },
    agent: {},
  };
  registerMcpServers(config);
  applyUserOnDemandMcps(config, { agentsDir: AGENTS_DIR, directory, log: (line) => logs.push(line) });
  const keys = Object.keys(config.permission);

  assert.equal(config.permission["sales_*"], "deny");
  assert.ok(keys.indexOf("sales_*") > keys.indexOf("*"), "global deny must be the last matching rule");
  const sales = Object.keys(config.agent["sales-mcp"].permission);
  assert.equal(config.agent["sales-mcp"].permission["sales_admin_*"], "deny");
  assert.ok(sales.indexOf("sales_admin_*") > sales.indexOf("sales_*"));
  assert.equal(config.agent["sales_admin-mcp"].permission["sales_admin_*"], "allow");
  assert.equal(config.agent["sales_admin-mcp"].permission["sales_*"], undefined);

  assert.deepEqual(getUserOnDemandMcps(directory).map(({ name, agentName }) => [name, agentName]), [
    ["sales", "sales-mcp"], ["sales_admin", "sales_admin-mcp"], ["acme.db", "acme_db-mcp"],
    ["foo", "foo-mcp"], ["foo-mcp", "foo-mcp-user"],
  ]);
  assert.equal(config.mcp.acme_db.enabled, false);
  assert.equal(config.agent["acme_db-mcp-user"], undefined);
  assert.match(logs.at(-1), /User MCP acme_db stays disconnected: its tools \(acme_db_\*\) collide/);
});

test("GH#41146: user MCP activation agents never adopt non-subagent profiles", () => {
  const directory = "/nonexistent/gh41146";
  const remote = { type: "remote", url: "https://example.invalid/mcp" };
  const primary = { mode: "primary", prompt: "unrelated", permission: { edit: "allow" } };
  const config = {
    mcp: { slack: { ...remote }, jira: { ...remote }, notion: { ...remote } },
    agent: {
      "slack-mcp": structuredClone(primary),
      "jira-mcp": { prompt: "no mode means all" },
      "notion-mcp": { mode: "subagent", model: "custom/model" },
      "Build+": { mode: "primary", permission: { task: { "*": "deny", general: "allow" } } },
    },
  };
  registerMcpServers(config);
  applyUserOnDemandMcps(config, { agentsDir: AGENTS_DIR, directory, log: () => {} });

  assert.deepEqual(getUserOnDemandMcps(directory).map(({ name, agentName }) => [name, agentName]), [
    ["slack", "slack-mcp-user"], ["jira", "jira-mcp-user"], ["notion", "notion-mcp"],
  ]);
  assert.deepEqual(config.agent["slack-mcp"], primary, "an existing primary stays unchanged");
  const task = config.agent["Build+"].permission.task;
  assert.equal(task["slack-mcp"], undefined, "Task delegation never targets the unrelated primary");
  assert.equal(task["slack-mcp-user"], "allow");
  assert.equal(task["notion-mcp"], "allow");
  assert.deepEqual(config.agent["jira-mcp"], { prompt: "no mode means all" });
  assert.equal(config.agent["slack-mcp-user"].tools["slack_*"], true);
  assert.equal(config.agent["notion-mcp"].model, "custom/model", "subagent customizations are still adopted");
  assert.equal(config.agent["notion-mcp"].tools["notion_*"], true);
});
