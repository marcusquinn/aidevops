// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Regression coverage for t19627/GH#42116: quota-aware agy consultant subagent
// tool in OpenCode V1/V2, agent/workdir forwarding, credential scrubbing, and
// local-only egress blocking.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { test } from "node:test";
import { createAgyConsultTool } from "../agy-consult-tool.mjs";
import { assertLocalOnlyToolCall } from "../local-only-tool-policy.mjs";
import { moveToolsOnDemand, ON_DEMAND_TOOL } from "../on-demand-tools.mjs";
import { tool } from "../tool-schema.mjs";
import { createTools } from "../tools.mjs";

const z = tool.schema;

test("aidevops_agy_consult forwards active OpenCode agent and workdir and strips OpenCode session env", async () => {
  const calls = [];
  const consultTool = createAgyConsultTool(tool, z, {
    scriptsDir: "/fake/scripts",
    projectRoot: "/fake/repo",
    env: { PATH: "/usr/bin", AIDEVOPS_OPENCODE_SESSION_ID: "ses_parent", OPENCODE_SESSION_ID: "ses_parent" },
    execFileAsync: async (bin, argv, opts) => {
      calls.push({ bin, argv, opts });
      return { ok: true, stdout: "[agy consultant: model=gemini-4-neon-xhigh | tier=thinking]\n\nAll good.", stderr: "" };
    },
  });

  const out = await consultTool.execute(
    { action: "consult", prompt: "Review strategy", tier: "thinking", resume: "conv-123" },
    { agent: "Aidevops", directory: "/fake/worktree" },
  );

  assert.match(out, /gemini-4-neon-xhigh/);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].bin, "python3");
  assert.deepEqual(calls[0].argv, [
    "/fake/scripts/agy_consultant.py",
    "consult",
    "--prompt",
    "-",
    "--tier",
    "thinking",
    "--agent",
    "Aidevops",
    "--cwd",
    "/fake/worktree",
    "--timeout",
    "180",
    "--resume",
    "conv-123",
  ]);
  assert.equal(calls[0].opts.input, "Review strategy");
  assert.equal(calls[0].opts.env.AIDEVOPS_OPENCODE_SESSION_ID, undefined);
  assert.equal(calls[0].opts.env.OPENCODE_SESSION_ID, undefined);
});

test("aidevops_agy_consult defaults to status when prompt is omitted and scrubs secrets", async () => {
  const calls = [];
  const syntheticToken = ["ghp", "_", "1234567890", "abcdefghijklmnop1234567890"].join("");
  const consultTool = createAgyConsultTool(tool, z, {
    scriptsDir: "/fake/scripts",
    execFileAsync: async (bin, argv) => {
      calls.push({ bin, argv });
      return { ok: true, stdout: `status ok token=${syntheticToken}`, stderr: "" };
    },
  });

  const out = await consultTool.execute({ refresh: true }, {});
  assert.deepEqual(calls[0].argv, ["/fake/scripts/agy_consultant.py", "status", "--refresh"]);
  assert.doesNotMatch(out, new RegExp(syntheticToken));
});

test("aidevops_agy_consult rejects invalid resume IDs and empty consult prompts", async () => {
  const consultTool = createAgyConsultTool(tool, z, {
    scriptsDir: "/fake/scripts",
    execFileAsync: async () => ({ ok: true, stdout: "ok", stderr: "" }),
  });

  await assert.rejects(
    consultTool.execute({ action: "consult", prompt: "   " }, {}),
    /non-empty prompt/,
  );
  await assert.rejects(
    consultTool.execute({ action: "consult", prompt: "hi", resume: "../bad id" }, {}),
    /Invalid resume conversation_id/,
  );
});

test("aidevops_agy_consult is blocked under local-only policy (tool policy and direct defense-in-depth)", () => {
  const localPolicy = { bound: true, directory: "/fake/repo" };
  assert.throws(
    () => assertLocalOnlyToolCall("aidevops_agy_consult", { action: "status" }, localPolicy),
    /local-only/,
  );

  const moduleUrl = new URL("../agy-consult-tool.mjs", import.meta.url).href;
  const schemaUrl = new URL("../tool-schema.mjs", import.meta.url).href;
  const probe = spawnSync(
    process.execPath,
    [
      "--input-type=module",
      "-e",
      `import { createAgyConsultTool } from ${JSON.stringify(moduleUrl)};` +
      `import { tool } from ${JSON.stringify(schemaUrl)};` +
      `let called = false;` +
      `const t = createAgyConsultTool(tool, tool.schema, { scriptsDir: "/fake/scripts", execFileAsync: async () => { called = true; return { ok: true, stdout: "bad" }; } });` +
      `try { await t.execute({ action: "status" }, {}); process.exit(2); } catch (e) { if (!/local-only/i.test(e.message) || called) process.exit(3); }`,
    ],
    {
      env: { ...process.env, AIDEVOPS_RUNTIME_POLICY: "local-only", AIDEVOPS_PLUGIN_HEALTH_PROBE_ONLY: "1" },
      encoding: "utf8",
    },
  );
  assert.equal(probe.status, 0, `expected local-only denial, got status=${probe.status} stderr=${probe.stderr}`);
});

test("aidevops_agy_consult forwards mode, provider_group, default_agent, and output_dir flags", async () => {
  const calls = [];
  const consultTool = createAgyConsultTool(tool, z, {
    scriptsDir: "/fake/scripts",
    projectRoot: "/fake/repo",
    execFileAsync: async (bin, argv, opts) => {
      calls.push({ bin, argv, opts });
      return { ok: true, stdout: "[agy consultant: model=gemini-4-carbon-high | mode=image]\n\nSaved /fake/assets/out.png", stderr: "" };
    },
  });

  const out = await consultTool.execute(
    {
      action: "consult",
      prompt: "Create diagram",
      mode: "image",
      provider_group: "auto",
      default_agent: true,
      output_dir: "/fake/assets",
    },
    { agent: "Content", directory: "/fake/worktree" },
  );

  assert.match(out, /mode=image/);
  assert.deepEqual(calls[0].argv, [
    "/fake/scripts/agy_consultant.py",
    "consult",
    "--prompt",
    "-",
    "--tier",
    "standard",
    "--agent",
    "Content",
    "--cwd",
    "/fake/worktree",
    "--timeout",
    "180",
    "--mode",
    "image",
    "--provider-group",
    "auto",
    "--default-agent",
    "--output-dir",
    "/fake/assets",
  ]);
});

test("aidevops_agy_consult is registered in createTools and moved behind aidevops_on_demand in V1", () => {
  const tools = createTools("/fake/scripts", () => "");
  assert.ok(tools.aidevops_agy_consult, "aidevops_agy_consult must be registered for V2 Code Mode");
  moveToolsOnDemand(tools, tool);
  assert.equal(tools.aidevops_agy_consult, undefined, "V1 must move aidevops_agy_consult behind aidevops_on_demand");
  assert.match(tools[ON_DEMAND_TOOL].description, /^- aidevops_agy_consult\(/m);
});
