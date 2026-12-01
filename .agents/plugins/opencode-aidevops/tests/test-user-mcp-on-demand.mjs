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
