// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createMcpActivationTool, mcpAuthCommand } from "../mcp-activation-tool.mjs";
import { createV2McpActivationTool } from "../v2-mcp-adapter.mjs";

const tool = (definition) => definition;
const z = {
  enum: (values) => ({ values, describe: () => ({ values }) }),
  string: () => ({ describe: () => ({ type: "string" }) }),
};

test("GH#43329: mcpAuthCommand uses opencode2 on V2 and AIDEVOPS_OPENCODE_V2_DATA_HOME only when non-default", () => {
  const fakeHome = "/srv/example-home";
  const defaultV2Data = `${fakeHome}/.aidevops/runtimes/opencode-v2/data`;

  assert.equal(
    mcpAuthCommand("inboxkit", { AIDEVOPS_OPENCODE_PROFILE: "v2", HOME: fakeHome, XDG_DATA_HOME: defaultV2Data }),
    "opencode2 mcp auth inboxkit",
  );
  assert.equal(
    mcpAuthCommand("inboxkit", { HOME: fakeHome, XDG_DATA_HOME: defaultV2Data }, { runtime: "v2" }),
    "opencode2 mcp auth inboxkit",
  );
  assert.equal(
    mcpAuthCommand("inboxkit", { AIDEVOPS_OPENCODE_PROFILE: "v2", HOME: fakeHome, XDG_DATA_HOME: `${fakeHome}/.local/share` }),
    "opencode2 mcp auth inboxkit",
  );
  assert.equal(
    mcpAuthCommand("inboxkit", { AIDEVOPS_OPENCODE_PROFILE: "v2", HOME: fakeHome, XDG_DATA_HOME: "/custom/it's v2/data" }),
    "AIDEVOPS_OPENCODE_V2_DATA_HOME='/custom/it'\\''s v2/data' opencode2 mcp auth inboxkit",
  );
  assert.equal(
    mcpAuthCommand("inboxkit", { AIDEVOPS_OPENCODE_PROFILE: "v2", HOME: fakeHome, AIDEVOPS_OPENCODE_V2_DATA_HOME: "/explicit/v2/data" }),
    "AIDEVOPS_OPENCODE_V2_DATA_HOME='/explicit/v2/data' opencode2 mcp auth inboxkit",
  );
  assert.equal(
    mcpAuthCommand("inboxkit", {
      AIDEVOPS_OPENCODE_PROFILE: "v2",
      HOME: fakeHome,
      AIDEVOPS_OPENCODE_V2_ROOT: "/srv/custom-v2",
      AIDEVOPS_OPENCODE_V2_DATA_HOME: defaultV2Data,
    }),
    `AIDEVOPS_OPENCODE_V2_DATA_HOME='${defaultV2Data}' opencode2 mcp auth inboxkit`,
  );
  assert.equal(
    mcpAuthCommand("sentry", { XDG_DATA_HOME: "/v1/data" }),
    "XDG_DATA_HOME='/v1/data' opencode mcp auth sentry",
  );
});

test("GH#43329: V2 activation tool emits /mcps and opencode2 hint without leaking status errors", async () => {
  const fakeHome = "/srv/example-home";
  const defaultV2Data = `${fakeHome}/.aidevops/runtimes/opencode-v2/data`;
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() {},
      async disconnect() {},
      async status() {
        return { data: { sentry: { status: "needs_auth", error: "SENTRY_TOKEN=private-value" } } };
      },
    },
    allowedNames: ["sentry"],
    runtime: "v2",
    env: { HOME: fakeHome, XDG_DATA_HOME: defaultV2Data },
    pollIntervalMs: 1,
    pause: async () => {},
  });

  const result = await activation.execute({ action: "connect", name: "sentry" }, { agent: "sentry" });
  assert.match(result, /Sign in via \/mcps in OpenCode/);
  assert.ok(result.includes("opencode2 mcp auth sentry"), result);
  assert.doesNotMatch(result, /XDG_DATA_HOME=|SENTRY_TOKEN|private-value/);
});

test("GH#43329: createV2McpActivationTool wires runtime v2 without AIDEVOPS_OPENCODE_PROFILE", async () => {
  const previousProfile = process.env.AIDEVOPS_OPENCODE_PROFILE;
  const previousXdg = process.env.XDG_DATA_HOME;
  const previousV2Data = process.env.AIDEVOPS_OPENCODE_V2_DATA_HOME;
  try {
    delete process.env.AIDEVOPS_OPENCODE_PROFILE;
    delete process.env.AIDEVOPS_OPENCODE_V2_DATA_HOME;
    process.env.XDG_DATA_HOME = join(homedir(), ".aidevops", "runtimes", "opencode-v2", "data");
    const v2Tool = createV2McpActivationTool(Object.assign((def) => def, { schema: z }), {
      client: {
        async connect() {},
        async disconnect() {},
        async status() { return { data: { sentry: { status: "needs_auth" } } }; },
      },
      userMcps: new Map(),
      workspaces: {},
    }, join(tmpdir(), "work"));
    const result = await v2Tool.execute({ action: "connect", name: "sentry" }, { agent: "sentry" });
    assert.ok(result.includes("opencode2 mcp auth sentry"), result);
    assert.match(result, /\/mcps/);
    assert.doesNotMatch(result, /XDG_DATA_HOME=/);
  } finally {
    if (previousProfile === undefined) delete process.env.AIDEVOPS_OPENCODE_PROFILE;
    else process.env.AIDEVOPS_OPENCODE_PROFILE = previousProfile;
    if (previousXdg === undefined) delete process.env.XDG_DATA_HOME;
    else process.env.XDG_DATA_HOME = previousXdg;
    if (previousV2Data === undefined) delete process.env.AIDEVOPS_OPENCODE_V2_DATA_HOME;
    else process.env.AIDEVOPS_OPENCODE_V2_DATA_HOME = previousV2Data;
  }
});
