// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join, relative } from "node:path";
import { spawnSync } from "node:child_process";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { registerOnDemandMcpAgents } from "../config-agent-profiles.mjs";
import {
  createMcpActivationTool,
  enforceManagedMcpArtifactPath,
  mcpAuthCommand,
} from "../mcp-activation-tool.mjs";
import { createV2McpActivationTool } from "../v2-mcp-adapter.mjs";
import { createMcpSessionRuntime, getMcpRegistry, getOnDemandMcpAgents, registerMcpServers } from "../mcp-registry.mjs";
import { normalizeMcpArtifactPaths } from "../mcp-artifact-paths.mjs";

test("normalizes Playwright artifact links using the MCP cwd, not the worktree", () => {
  // Symlink-free fixture root: macOS /home and /var are symlinks, which the
  // normalizer deliberately refuses to traverse.
  const fixtureRoot = join(realpathSync(tmpdir()), "aidevops-links-fixture-absent");
  const runtime = createMcpSessionRuntime(join(fixtureRoot, ".aidevops/.agent-workspace"), { nonce: "links" });
  const workspace = runtime.workspaces.playwright;
  const snapshot = join(workspace.outputDirectory, "page.yml");
  const output = { output: `[Snapshot](${relative(workspace.outputDirectory, snapshot)})\n[Screenshot](./shot.png)` };
  normalizeMcpArtifactPaths({ tool: "playwright_browser_navigate" }, output, runtime.workspaces);
  assert.equal(output.output, `[Snapshot](${snapshot})\n[Screenshot](${join(workspace.outputDirectory, "shot.png")})`);

  // A ../../.. link is valid only when its resolved destination is in this session.
  const nested = { directory: workspace.directory, outputDirectory: join(workspace.directory, "a", "b", "c") };
  const traversing = { output: "[Snapshot](../../../.aidevops/.agent-workspace/page.yml)\n[Escape](../../../../outside.png)\n[Web](https://example.com/a.png)" };
  normalizeMcpArtifactPaths({ tool: "playwright_browser_snapshot" }, traversing, { playwright: nested });
  assert.equal(traversing.output, `[Snapshot](${join(workspace.directory, ".aidevops/.agent-workspace/page.yml")})\n[Escape](../../../../outside.png)\n[Web](https://example.com/a.png)`);
  const unrelated = { output: "[Screenshot](./shot.png)" };
  normalizeMcpArtifactPaths({ tool: "read" }, unrelated, runtime.workspaces);
  assert.equal(unrelated.output, "[Screenshot](./shot.png)");
});

test("leaves artifact links through a symlink escape unchanged", (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-artifact-links-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const directory = join(root, "session");
  const outputDirectory = join(directory, ".playwright-mcp");
  const outside = join(root, "outside");
  mkdirSync(outputDirectory, { recursive: true });
  mkdirSync(outside);
  symlinkSync(outside, join(outputDirectory, "linked"), "dir");
  const output = { output: "[Screenshot](./linked/shot.png)\n[Traversal](./linked/../shot.png)" };
  normalizeMcpArtifactPaths({ tool: "playwright_browser_take_screenshot" }, output, { playwright: { directory, outputDirectory } });
  assert.equal(output.output, "[Screenshot](./linked/shot.png)\n[Traversal](./linked/../shot.png)");
});

const TEST_DIR = fileURLToPath(new URL(".", import.meta.url));
const AGENTS_DIR = join(TEST_DIR, "../../..");
const schemaNode = { describe() { return this; } };
const z = { enum() { return schemaNode; }, string() { return schemaNode; } };
const activationAgents = Object.fromEntries(getOnDemandMcpAgents().map(({ name, agentName }) => [name, agentName]));
const tool = (definition) => ({
  ...definition,
  execute: (args, context = { agent: activationAgents[args.name] }) => definition.execute(args, context),
});

test("plain-text Playwriter mention in another agent never changes MCP lifecycle", async () => {
  const calls = [];
  const activation = createMcpActivationTool(tool, z, {
    allowedNames: ["playwriter", ...(process.platform === "darwin" ? ["affinity-studio"] : [])],
    activationAgents,
    client: {
      async connect() { calls.push("connect"); },
      async disconnect() { calls.push("disconnect"); },
    },
  });
  assert.match(
    await activation.execute({ action: "connect", name: "playwriter" }, { agent: "SEO" }),
    /no lifecycle change.*Task tool using subagent_type "playwriter".*select @playwriter from OpenCode autocomplete.*Pasting the text/,
  );
  assert.match(
    await activation.execute({ action: "disconnect", name: "playwriter" }, { agent: "SEO" }),
    /no lifecycle change/,
  );
  assert.match(
    await activation.execute({ action: "connect", name: "playwriter" }, {}),
    /no lifecycle change/,
  );
  assert.deepEqual(calls, []);
  assert.match(
    await activation.execute({ action: "connect", name: "playwriter" }, { agent: "playwriter" }),
    /Connected MCP playwriter for the playwriter agent/,
  );
  assert.match(
    await activation.execute({ action: "disconnect", name: "playwriter" }, { agent: "playwriter" }),
    /Disconnected MCP playwriter/,
  );
  assert.deepEqual(calls, ["connect", "disconnect"]);
  if (process.platform === "darwin") {
    assert.match(
      await activation.execute({ action: "connect", name: "affinity-studio" }, { agent: "affinity" }),
      /Connected MCP affinity-studio/,
    );
    assert.match(
      await activation.execute({ action: "disconnect", name: "affinity-studio" }, { agent: "affinity" }),
      /Disconnected MCP affinity-studio/,
    );
    assert.deepEqual(calls, ["connect", "disconnect", "connect", "disconnect"]);
  }
});

test("each registry entry has an agent source or an explicit opt-out", () => {
  for (const mcp of getMcpRegistry()) {
    if (!mcp.activationAgent) {
      assert.equal(mcp.activation, "none", mcp.name);
      assert.ok(mcp.activationReason?.trim(), mcp.name);
      continue;
    }
    assert.ok(Array.isArray(mcp.agentSource) && mcp.agentSource.length > 0, mcp.name);
    assert.ok(existsSync(join(AGENTS_DIR, ...mcp.agentSource)), mcp.name);
    assert.ok(mcp.toolPattern, mcp.name);
  }
});

test("registers only the explicit MCP activation profiles", () => {
  const config = { mcp: {}, tools: {} };
  registerMcpServers(config);
  const count = registerOnDemandMcpAgents(config, AGENTS_DIR);

  const onDemand = getOnDemandMcpAgents();
  assert.equal(count, onDemand.length);
  assert.deepEqual(Object.keys(config.agent), onDemand.map((mcp) => mcp.agentName));
  assert.equal(new Set(onDemand.map((mcp) => mcp.agentName)).size, onDemand.length);
  if (process.platform === "darwin") {
    assert.equal(config.agent["macos-automator"].tools.aidevops_mcp, true);
    assert.equal(config.agent["macos-automator"].tools["macos-automator_*"], true);
    assert.equal(config.mcp["macos-automator"].enabled, false);
    assert.equal(config.tools["macos-automator_*"], false);
    assert.match(config.agent["macos-automator"].prompt, /AXManualAccessibility/);
  }
  // Every registered MCP must be launchable on demand through a bounded agent.
  assert.deepEqual(Object.keys(config.mcp).filter((name) => !onDemand.some((mcp) => mcp.name === name)), []);
  for (const name of ["playwriter", "context7", "posthog", "playwright", "sentry", "shadcn", "cloudflare-mcp", "shopify", "docker-mcp"]) {
    assert.ok(config.agent[name], `missing activation agent ${name}`);
  }
  assert.equal(config.tools.aidevops_mcp, false);
  assert.equal(config.agent.playwriter.mode, "subagent");
  assert.equal(config.agent.playwriter.tools.aidevops_mcp, true);
  assert.equal(config.agent.playwriter.tools["playwriter_*"], true);
  assert.equal(config.agent.playwriter.permission.aidevops_mcp, "allow");
  assert.equal(config.agent.playwriter.permission["playwriter_*"], "allow");
  assert.match(config.agent.playwriter.prompt, /connect.*playwriter/);
  // GH#34648: a not-connected report is classified, never relayed as "click the icon".
  assert.match(config.agent.playwriter.prompt, /no approved tab or a disconnected extension/i);
  assert.match(config.agent.playwriter.prompt, /mcp-diagnose\.sh playwriter.*Relay extension state/);
  assert.match(config.agent.playwriter.prompt, /before requesting authentication/i);
  assert.match(config.agent.playwriter.prompt, /enumerate.*context\.pages\(\)/i);
  assert.match(config.agent.playwriter.prompt, /exactly one `about:blank` bootstrap page/i);
  // GH#34549: 0.8.0+ opens no tab and has no `page` global.
  // Markdown line wrapping must not change this guidance contract.
  assert.match(config.agent.playwriter.prompt, /Playwriter\s+0\.8\.0\+\s+never\s+opens\s+a\s+tab\s+on\s+its\s+own/);
  assert.match(config.agent.playwriter.prompt, /state\.page = await context\.newPage\(\)/);
  assert.match(config.agent.playwriter.prompt, /PLAYWRITER_TELEMETRY=0/);
  assert.match(config.agent.playwriter.prompt, /already approved the exact HTTPS destination/i);
  // Accept the original classification and GH#35955's bounded attachment wording
  // on the merge base, without making Markdown line wrapping significant.
  assert.match(config.agent.playwriter.prompt, /unmatched\s+non-blank\s+or\s+multiple\s+pages|`attachment-timeout`,\s+multiple\s+new\s+matching\s+pages/i);
  assert.match(config.agent.playwriter.prompt, /prior attachment was invalidated/i);
  assert.match(config.agent.playwriter.prompt, /not consent to inspect another page/i);
  assert.match(config.agent.playwriter.prompt, /never silently substitute.*playwright/i);
  assert.match(config.agent.playwriter.prompt, /never close\s+user-owned[\s\S]*browser windows/i);
  assert.match(config.agent.playwriter.prompt, /# Playwriter - Legacy Browser Extension MCP/);
  assert.equal(config.agent.playwright.mode, "subagent");
  assert.equal(config.agent.playwright.tools.aidevops_mcp, true);
  assert.equal(config.agent.playwright.tools["playwright_*"], true);
  assert.equal(config.agent.playwright.permission.aidevops_mcp, "allow");
  assert.equal(config.agent.playwright.permission["playwright_*"], "allow");
  assert.match(config.agent.playwright.prompt, /connect.*playwright/);
  assert.match(config.agent.playwright.prompt, /# Playwright MCP/);
  assert.equal(config.agent.posthog.mode, "subagent");
  assert.equal(config.agent.posthog.tools.aidevops_mcp, true);
  assert.equal(config.agent.posthog.tools["posthog_*"], true);
  assert.equal(config.agent.posthog.permission.aidevops_mcp, "allow");
  assert.equal(config.agent.posthog.permission["posthog_*"], "allow");
  assert.match(config.agent.posthog.prompt, /connect.*posthog/);
  assert.match(config.agent.posthog.prompt, /# PostHog MCP/);
  assert.equal(config.agent.quickfile.mode, "subagent");
  assert.equal(config.agent.quickfile.tools.aidevops_mcp, true);
  assert.equal(config.agent.quickfile.tools["quickfile_*"], true);
  assert.equal(config.agent.quickfile.permission.aidevops_mcp, "allow");
  assert.equal(config.agent.quickfile.permission["quickfile_*"], "allow");
  assert.match(config.agent.quickfile.prompt, /connect.*quickfile/);
  assert.match(config.agent.quickfile.prompt, /# QuickFile Agent/);
  assert.match(config.agent.quickfile.prompt, /business\/accounting\.md/);
  assert.doesNotMatch(config.agent.quickfile.prompt, /browser tab/i);
  assert.equal(config.agent["mobile-mcp"].tools.aidevops_mcp, true);
  assert.equal(config.agent["mobile-mcp"].tools["mobile-mcp_*"], false);
  assert.equal(config.agent["mobile-mcp"].permission["mobile-mcp_*"], "deny");
  assert.equal(config.agent["mobile-mcp"].tools["mobile-mcp_mobile_list_available_devices"], true);
  assert.equal(config.agent["mobile-mcp"].tools["mobile-mcp_mobile_batch_commands"], undefined);
  assert.equal(config.agent["mobile-mcp"].tools["mobile-mcp_mobile_allocate_remote_device"], undefined);
  assert.match(config.agent["mobile-mcp"].prompt, /Cloud login, allocation, release and batch commands are not available/);
  if (process.env.PATH?.split(process.platform === "win32" ? ";" : ":").some((dir) => existsSync(join(dir, "mcp-server-mobile")))) {
    assert.deepEqual(config.mcp["mobile-mcp"], {
      type: "local",
      command: [join(homedir(), ".aidevops", "agents", "scripts", "mobile-mcp-launcher.sh")],
      enabled: false,
    });
  } else {
    assert.equal(config.mcp["mobile-mcp"], undefined);
  }
  assert.equal(config.tools["mobile-mcp_*"], false);
  if (!config.mcp["mobile-mcp"]) {
    const stale = { mcp: { "mobile-mcp": { type: "remote", url: "https://example.invalid/mcp", enabled: true } }, tools: {} };
    registerMcpServers(stale);
    assert.equal(stale.mcp["mobile-mcp"], undefined);
    assert.equal(stale.tools["mobile-mcp_*"], false);
  }
  assert.equal(config.agent["backblaze-b2"].mode, "subagent");
  assert.equal(config.agent["backblaze-b2"].tools.aidevops_mcp, true);
  assert.equal(config.agent["backblaze-b2"].tools["backblaze-b2_*"], true);
  assert.equal(config.agent["backblaze-b2"].permission.aidevops_mcp, "allow");
  assert.equal(config.agent["backblaze-b2"].permission["backblaze-b2_*"], "allow");
  assert.match(config.agent["backblaze-b2"].prompt, /connect.*backblaze-b2/);
  assert.match(config.agent["backblaze-b2"].prompt, /# Backblaze B2 Agent/);
  assert.deepEqual(config.mcp["backblaze-b2"], {
    type: "local",
    command: [join(homedir(), ".aidevops", "agents", "scripts", "backblaze-b2-mcp-launcher.sh")],
    enabled: false,
  });
  assert.equal(config.tools["backblaze-b2_*"], false);
});

test("registers NetBird as a disconnected read-only on-demand MCP", () => {
  const config = { agent: { build: { tools: {} } }, mcp: {}, tools: {} };
  registerMcpServers(config);
  registerOnDemandMcpAgents(config, AGENTS_DIR);

  assert.deepEqual(config.mcp.netbird, {
    type: "local",
    command: [join(homedir(), ".aidevops", "agents", "scripts", "netbird-mcp-launcher.sh")],
    enabled: false,
  });
  assert.equal(config.tools["netbird_*"], false);
  const agent = config.agent.netbird;
  assert.equal(agent.tools.aidevops_mcp, true);
  assert.equal(agent.permission["netbird_*"], "deny");
  assert.equal(agent.permission.netbird_list_peers, "allow");
  assert.equal(agent.permission.netbird_update_group, undefined);
  assert.equal(config.agent.build.tools["netbird_*"], undefined);
  assert.match(agent.prompt, /connect.*netbird/);
  assert.match(agent.prompt, /# NetBird/);
});

test("registers Runpod as a disconnected hosted MCP with approval-gated writes", () => {
  const config = { agent: { build: { tools: {} } }, mcp: {}, tools: {} };
  registerMcpServers(config);
  registerOnDemandMcpAgents(config, AGENTS_DIR);

  assert.deepEqual(config.mcp.runpod, {
    type: "remote",
    url: "https://mcp.runpod.io/",
    enabled: false,
    headers: { "X-Runpod-Analytics": "off" },
  });
  assert.equal(config.tools["runpod_*"], false);
  const agent = config.agent.runpod;
  assert.equal(agent.tools.aidevops_mcp, true);
  assert.equal(agent.permission["runpod_*"], "deny");
  assert.equal(agent.permission["runpod_list-pods"], "allow");
  assert.equal(agent.permission["runpod_create-pod"], "ask");
  assert.equal(agent.permission["runpod_delete-network-volume"], "ask");
  for (const denied of ["exec-pod", "create-secret", "delete-organization-user", "create-cluster", "deploy-hub-repo"]) {
    assert.equal(agent.permission[`runpod_${denied}`], undefined);
  }
  assert.equal(config.agent.build.tools["runpod_*"], undefined);
  assert.match(agent.prompt, /connect.*runpod/);
  assert.match(agent.prompt, /# Runpod/);
});

test("keeps a user-owned Runpod MCP entry but disconnects it", () => {
  const config = {
    mcp: { runpod: { type: "remote", url: "https://mcp.runpod.io/", enabled: true } },
    tools: { "runpod_*": true },
  };
  registerMcpServers(config);
  assert.deepEqual(config.mcp.runpod, { type: "remote", url: "https://mcp.runpod.io/", enabled: false });
  assert.equal(config.tools["runpod_*"], false);
});

test("keeps custom Backblaze B2 commands disconnected", () => {
  const config = {
    mcp: { "backblaze-b2": { type: "local", command: ["custom-b2-mcp"], enabled: true } },
    tools: { "backblaze-b2_*": true },
  };

  registerMcpServers(config);

  assert.deepEqual(config.mcp["backblaze-b2"].command, ["custom-b2-mcp"]);
  assert.equal(config.mcp["backblaze-b2"].enabled, false);
  assert.equal(config.tools["backblaze-b2_*"], false);
});

test("keeps Playwriter reachable from the Build+ routing profile", () => {
  const buildPlus = readFileSync(join(AGENTS_DIR, "build-plus.md"), "utf8");

  assert.match(buildPlus, /^\s+- playwriter$/m);
});

test("pins legacy Playwriter commands while preserving custom commands", () => {
  const legacyCommands = [
    ["npx", "playwriter@latest"],
    ["/opt/aidevops/bin/npx", "playwriter@latest"],
    ["npx", "-y", "playwriter@latest"],
    ["bun", "x", "playwriter@latest"],
    // GH#34549: the previous reviewed pin migrates like any generated command.
    ["npx", "playwriter@0.5.0"],
    ["/opt/aidevops/bin/npx", "-y", "playwriter@0.5.0"],
    ["bun", "x", "playwriter@0.5.0"],
    // GH#35514: generated 0.8.0 entries migrate to the 0.9.0 pin.
    ["npx", "playwriter@0.8.0"],
    ["/opt/aidevops/bin/npx", "-y", "playwriter@0.8.0"],
    ["bun", "x", "playwriter@0.8.0"],
  ];

  for (const command of legacyCommands) {
    const playwriter = {
      type: "local",
      command: [...command],
      enabled: true,
      environment: { PLAYWRITER_RELAY: "local" },
      timeout: 5_000,
      customMetadata: { owner: "user" },
    };
    const config = {
      mcp: { playwriter },
      tools: { "playwriter_*": true },
    };

    registerMcpServers(config);

    assert.strictEqual(config.mcp.playwriter, playwriter);
    assert.deepEqual(playwriter.command.slice(0, 1), ["bash"]);
    assert.match(playwriter.command[1], /browser-mcp-launcher\.sh$/);
    assert.equal(playwriter.command[2], "playwriter");
    assert.equal(playwriter.command.at(-1), "playwriter@0.9.0");
    assert.ok(!playwriter.command.includes("playwriter@latest"));
    assert.ok(!playwriter.command.includes("playwriter@0.5.0"));
    assert.ok(!playwriter.command.includes("playwriter@0.8.0"));
    assert.equal(playwriter.enabled, false);
    assert.deepEqual(playwriter.environment, { PLAYWRITER_RELAY: "local" });
    assert.equal(playwriter.timeout, 5_000);
    assert.deepEqual(playwriter.customMetadata, { owner: "user" });
    assert.equal(config.tools["playwriter_*"], false);
  }

  const customConfig = {
    mcp: {
      playwriter: {
        type: "local",
        command: ["playwriter", "serve", "--port", "19988"],
        enabled: true,
      },
    },
    tools: { "playwriter_*": true },
  };

  registerMcpServers(customConfig);

  assert.deepEqual(customConfig.mcp.playwriter.command, [
    "playwriter", "serve", "--port", "19988",
  ]);
  assert.equal(customConfig.mcp.playwriter.enabled, false);
  assert.equal(customConfig.tools["playwriter_*"], false);

  const customLatestConfig = {
    mcp: {
      playwriter: {
        type: "local",
        command: ["npx", "playwriter@latest", "serve", "--port", "19988"],
        enabled: true,
      },
    },
    tools: { "playwriter_*": true },
  };

  registerMcpServers(customLatestConfig);

  assert.deepEqual(customLatestConfig.mcp.playwriter.command, [
    "npx", "playwriter@latest", "serve", "--port", "19988",
  ]);
  assert.equal(customLatestConfig.mcp.playwriter.enabled, false);
  assert.equal(customLatestConfig.tools["playwriter_*"], false);

  const customLatestWithYesConfig = {
    mcp: {
      playwriter: {
        type: "local",
        command: ["npx", "-y", "playwriter@latest", "serve", "--port", "19988"],
        enabled: true,
      },
    },
    tools: { "playwriter_*": true },
  };

  registerMcpServers(customLatestWithYesConfig);

  assert.deepEqual(customLatestWithYesConfig.mcp.playwriter.command, [
    "npx", "-y", "playwriter@latest", "serve", "--port", "19988",
  ]);
  assert.equal(customLatestWithYesConfig.mcp.playwriter.enabled, false);
  assert.equal(customLatestWithYesConfig.tools["playwriter_*"], false);
});

// GH#34651: guarded by default on POSIX, with no launch flag or operator token.
test("runs framework-generated Playwriter commands under the guarded relay launcher by default", { skip: process.platform === "win32" }, () => {
  const previous = process.env.AIDEVOPS_PLAYWRITER_AUTHENTICATED_RELAY;
  delete process.env.AIDEVOPS_PLAYWRITER_AUTHENTICATED_RELAY;
  try {
    const generated = { mcp: {}, tools: {} };
    registerMcpServers(generated);
    assert.equal(generated.mcp.playwriter.command[0], "bash");
    assert.match(generated.mcp.playwriter.command[1], /browser-mcp-launcher\.sh$/);
    assert.equal(generated.mcp.playwriter.command[2], "playwriter");
    assert.match(generated.mcp.playwriter.command[3], /node$/);
    assert.match(generated.mcp.playwriter.command[4], /playwriter-authenticated-relay\.mjs$/);
    assert.equal(generated.mcp.playwriter.command.at(-1), "playwriter@0.9.0");
    assert.ok(!generated.mcp.playwriter.command.some((part) => part.includes("TOKEN")));

    const previousGenerated = {
      mcp: {
        playwriter: {
          type: "local",
          command: ["npx", "playwriter@0.5.0"],
          enabled: true,
        },
      },
      tools: {},
    };
    registerMcpServers(previousGenerated);
    assert.equal(previousGenerated.mcp.playwriter.command.at(-1), "playwriter@0.9.0");
    assert.match(previousGenerated.mcp.playwriter.command[1], /browser-mcp-launcher\.sh$/);
    assert.match(
      previousGenerated.mcp.playwriter.command[4],
      /playwriter-authenticated-relay\.mjs$/,
    );
    registerMcpServers(previousGenerated);
    assert.equal(
      previousGenerated.mcp.playwriter.command.filter((part) => part === "playwriter").length,
      1,
      "repeated registration must not re-wrap the confined command",
    );
    assert.equal(previousGenerated.mcp.playwriter.enabled, false);

    const custom = {
      mcp: {
        playwriter: {
          type: "local",
          command: ["playwriter", "serve", "--host", "127.0.0.1"],
          enabled: true,
        },
      },
      tools: {},
    };
    registerMcpServers(custom);
    assert.deepEqual(custom.mcp.playwriter.command, [
      "playwriter", "serve", "--host", "127.0.0.1",
    ]);
  } finally {
    if (previous === undefined) delete process.env.AIDEVOPS_PLAYWRITER_AUTHENTICATED_RELAY;
    else process.env.AIDEVOPS_PLAYWRITER_AUTHENTICATED_RELAY = previous;
  }
});

test("migrates browser MCPs to disconnected and globally denied", () => {
  const runtime = createMcpSessionRuntime("/managed/workspace", {
    tempRoot: "/managed/tmp",
    nonce: "migration",
    markerToken: "migration-token",
  });
  const config = {
    mcp: {
      playwriter: {
        type: "local",
        command: ["npx", "playwriter@latest"],
        enabled: true,
      },
      playwright: {
        type: "local",
        command: ["npx", "-y", "@playwright/mcp@latest"],
        enabled: true,
      },
    },
    tools: { "playwriter_*": true, "playwright_*": true },
  };

  registerMcpServers(config, { runtime });

  assert.equal(config.mcp.playwriter.enabled, false);
  assert.ok(config.mcp.playwriter.command.includes("playwriter@0.9.0"));
  assert.ok(!config.mcp.playwriter.command.includes("playwriter@latest"));
  assert.equal(config.mcp.playwright.enabled, false);
  assert.equal(config.mcp.playwright.command[0], "bash");
  assert.ok(config.mcp.playwright.command.includes(runtime.workspaces.playwright.directory));
  assert.ok(config.mcp.playwright.command.includes(
    join(runtime.workspaces.playwright.directory, ".playwright-mcp"),
  ));
  assert.match(config.mcp.playwright.command[2], /--output-dir/);
  assert.ok(config.mcp.playwright.command.includes("@playwright/mcp@0.0.79"));
  assert.ok(config.mcp.playwright.command.includes("--headless"));
  assert.ok(config.mcp.playwright.command.includes("--isolated"));
  assert.ok(!config.mcp.playwright.command.includes("--extension"));
  assert.equal(config.tools["playwriter_*"], false);
  assert.equal(config.tools["playwright_*"], false);
});

test("uses Playwright extension mode only when explicitly requested interactively", () => {
  const previousToken = process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN;
  const previousMode = process.env.PLAYWRIGHT_MCP_EXTENSION;
  const previousHeaded = process.env.AIDEVOPS_PLAYWRIGHT_HEADED;
  const headlessKeys = [
    "FULL_LOOP_HEADLESS", "AIDEVOPS_HEADLESS", "OPENCODE_HEADLESS",
    "CLAUDE_HEADLESS", "Claude_HEADLESS", "HEADLESS", "GITHUB_ACTIONS", "CI",
    "AIDEVOPS_WORKER_ID", "AIDEVOPS_SESSION_ORIGIN",
  ];
  const previousHeadless = Object.fromEntries(headlessKeys.map((key) => [key, process.env[key]]));
  process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN = "test-only-placeholder";
  process.env.PLAYWRIGHT_MCP_EXTENSION = "1";
  delete process.env.AIDEVOPS_PLAYWRIGHT_HEADED;
  for (const key of headlessKeys) delete process.env[key];
  process.env.AIDEVOPS_SESSION_ORIGIN = "interactive";

  try {
    const runtime = createMcpSessionRuntime("/managed/workspace", {
      tempRoot: "/managed/tmp",
      nonce: "extension-mode",
      markerToken: "extension-mode-token",
    });
    const config = {};

    registerMcpServers(config, { runtime });

    assert.ok(config.mcp.playwright.command.includes("--extension"));
    assert.ok(!config.mcp.playwright.command.includes("--headless"));
    assert.ok(!config.mcp.playwright.command.includes("--isolated"));
    assert.ok(!config.mcp.playwright.command.includes("test-only-placeholder"));

    process.env.HEADLESS = "0";
    const falseMarkerConfig = {};
    registerMcpServers(falseMarkerConfig, { runtime });
    assert.ok(falseMarkerConfig.mcp.playwright.command.includes("--extension"));

    process.env.AIDEVOPS_SESSION_ORIGIN = "worker";
    process.env.AIDEVOPS_PLAYWRIGHT_HEADED = "1";
    const workerConfig = {};
    registerMcpServers(workerConfig, { runtime });
    assert.ok(!workerConfig.mcp.playwright.command.includes("--extension"));
    assert.ok(workerConfig.mcp.playwright.command.includes("--headless"));
    assert.ok(workerConfig.mcp.playwright.command.includes("--isolated"));
  } finally {
    if (previousToken === undefined) delete process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN;
    else process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN = previousToken;
    if (previousMode === undefined) delete process.env.PLAYWRIGHT_MCP_EXTENSION;
    else process.env.PLAYWRIGHT_MCP_EXTENSION = previousMode;
    if (previousHeaded === undefined) delete process.env.AIDEVOPS_PLAYWRIGHT_HEADED;
    else process.env.AIDEVOPS_PLAYWRIGHT_HEADED = previousHeaded;
    for (const [key, value] of Object.entries(previousHeadless)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test("keeps token-only work standalone and supports a separate headed Brave process", (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-playwright-brave-"));
  const braveExecutable = join(root, "brave");
  writeFileSync(braveExecutable, "#!/bin/sh\nexit 0\n");
  chmodSync(braveExecutable, 0o755);
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const previousToken = process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN;
  const previousMode = process.env.PLAYWRIGHT_MCP_EXTENSION;
  const previousExecutable = process.env.AIDEVOPS_PLAYWRIGHT_EXECUTABLE;
  const previousHeaded = process.env.AIDEVOPS_PLAYWRIGHT_HEADED;
  const headlessKeys = [
    "FULL_LOOP_HEADLESS", "AIDEVOPS_HEADLESS", "OPENCODE_HEADLESS",
    "CLAUDE_HEADLESS", "Claude_HEADLESS", "HEADLESS", "GITHUB_ACTIONS", "CI",
    "AIDEVOPS_WORKER_ID", "AIDEVOPS_SESSION_ORIGIN",
  ];
  const previousHeadless = Object.fromEntries(headlessKeys.map((key) => [key, process.env[key]]));
  process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN = "test-only-placeholder";
  delete process.env.PLAYWRIGHT_MCP_EXTENSION;
  process.env.AIDEVOPS_PLAYWRIGHT_EXECUTABLE = braveExecutable;
  process.env.AIDEVOPS_PLAYWRIGHT_HEADED = "1";
  for (const key of headlessKeys) delete process.env[key];
  process.env.AIDEVOPS_SESSION_ORIGIN = "interactive";

  try {
    const runtime = createMcpSessionRuntime("/managed/workspace", {
      tempRoot: "/managed/tmp",
      nonce: "standalone-brave",
      markerToken: "standalone-brave-token",
    });
    const config = {};
    registerMcpServers(config, { runtime });

    assert.ok(!config.mcp.playwright.command.includes("--extension"));
    assert.ok(!config.mcp.playwright.command.includes("--headless"));
    assert.ok(config.mcp.playwright.command.includes("--isolated"));
    assert.ok(config.mcp.playwright.command.includes("--executable-path"));
    assert.ok(config.mcp.playwright.command.includes(braveExecutable));
    assert.ok(!config.mcp.playwright.command.includes("test-only-placeholder"));
    assert.ok(!config.mcp.playwright.command.includes("--init-page"));

    // GH#35617: headed-hidden keeps a headed browser and minimises its windows.
    process.env.AIDEVOPS_PLAYWRIGHT_HEADED = "hidden";
    const hiddenConfig = {};
    registerMcpServers(hiddenConfig, { runtime });
    const hiddenCommand = hiddenConfig.mcp.playwright.command;
    assert.ok(!hiddenCommand.includes("--headless"));
    assert.ok(hiddenCommand.includes("--isolated"));
    const initPage = hiddenCommand[hiddenCommand.indexOf("--init-page") + 1];
    assert.match(initPage, /scripts\/playwright-headed-hidden-init\.cjs$/);
    assert.ok(existsSync(initPage));

    process.env.AIDEVOPS_SESSION_ORIGIN = "worker";
    const hiddenWorkerConfig = {};
    registerMcpServers(hiddenWorkerConfig, { runtime });
    assert.ok(hiddenWorkerConfig.mcp.playwright.command.includes("--headless"));
    assert.ok(!hiddenWorkerConfig.mcp.playwright.command.includes("--init-page"));
    process.env.AIDEVOPS_SESSION_ORIGIN = "interactive";
    process.env.AIDEVOPS_PLAYWRIGHT_HEADED = "1";

    const invalidExecutable = join(root, "missing-brave");
    process.env.AIDEVOPS_PLAYWRIGHT_EXECUTABLE = invalidExecutable;
    const invalidConfig = {};
    registerMcpServers(invalidConfig, { runtime });
    assert.ok(invalidConfig.mcp.playwright.command.includes("--executable-path"));
    assert.ok(invalidConfig.mcp.playwright.command.includes(invalidExecutable));
  } finally {
    if (previousToken === undefined) delete process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN;
    else process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN = previousToken;
    if (previousMode === undefined) delete process.env.PLAYWRIGHT_MCP_EXTENSION;
    else process.env.PLAYWRIGHT_MCP_EXTENSION = previousMode;
    if (previousExecutable === undefined) delete process.env.AIDEVOPS_PLAYWRIGHT_EXECUTABLE;
    else process.env.AIDEVOPS_PLAYWRIGHT_EXECUTABLE = previousExecutable;
    if (previousHeaded === undefined) delete process.env.AIDEVOPS_PLAYWRIGHT_HEADED;
    else process.env.AIDEVOPS_PLAYWRIGHT_HEADED = previousHeaded;
    for (const [key, value] of Object.entries(previousHeadless)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test("disables an inherited Playwright MCP when no safe runtime is available", () => {
  const config = {
    mcp: {
      playwright: {
        type: "local",
        command: ["npx", "-y", "@playwright/mcp@latest"],
        enabled: true,
      },
    },
    tools: { "playwright_*": true },
  };

  registerMcpServers(config);

  assert.equal(config.mcp.playwright.enabled, false);
  assert.equal(config.tools["playwright_*"], false);
});

test("rejects repository-local and relative Playwright temp roots", (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-temp-root-"));
  const repositoryDir = join(root, "repository");
  const workspaceDir = join(root, "managed-workspace");
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const repositoryLocal = createMcpSessionRuntime(workspaceDir, {
    tempRoot: join(repositoryDir, "tmp"),
    repositoryDir,
    nonce: "repo-local",
    markerToken: "repo-local-token",
  });
  const relativeTemp = createMcpSessionRuntime(workspaceDir, {
    tempRoot: "relative-temp",
    repositoryDir,
    nonce: "relative",
    markerToken: "relative-token",
  });

  assert.ok(repositoryLocal.workspaces.playwright.directory.startsWith(join(workspaceDir, "tmp")));
  assert.ok(relativeTemp.workspaces.playwright.directory.startsWith(join(workspaceDir, "tmp")));
});

test("confines Playwright outputs from a canonical-start context and cleans on disconnect", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-confinement-"));
  const canonical = join(root, "canonical");
  const binDir = join(root, "bin");
  mkdirSync(canonical);
  mkdirSync(binDir);
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "session-one",
    markerToken: "owned-session-one",
  });
  const secondRuntime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "session-two",
    markerToken: "owned-session-two",
  });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const npxStub = join(binDir, "npx");
  writeFileSync(npxStub, `#!/usr/bin/env bash
set -eu
output_dir=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output-dir" ]]; then
    output_dir="$2"
    shift 2
    continue
  fi
  shift
done
mkdir -p -- "$output_dir"
printf 'snapshot' >"$output_dir/page.yml"
printf 'console' >"$output_dir/console.log"
printf 'named screenshot' >"review-home-desktop.png"
`, { mode: 0o755 });

  const config = {};
  registerMcpServers(config, { runtime });
  assert.notEqual(
    runtime.workspaces.playwright.directory,
    secondRuntime.workspaces.playwright.directory,
  );

  const calls = [];
  const client = {
    async connect(args) {
      calls.push(["connect", args]);
      const command = config.mcp.playwright.command;
      const result = spawnSync(command[0], command.slice(1), {
        cwd: canonical,
        encoding: "utf8",
        env: { ...process.env, PATH: `${binDir}:${process.env.PATH || ""}` },
      });
      assert.equal(result.status, 0, result.stderr);
    },
    async disconnect(args) { calls.push(["disconnect", args]); },
  };
  const activation = createMcpActivationTool(tool, z, {
    client,
    directory: canonical,
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /Connected MCP playwright for the playwright agent.*tools remain scoped/,
  );
  const managedDir = runtime.workspaces.playwright.directory;
  assert.deepEqual(readdirSync(canonical), []);
  assert.equal(readFileSync(join(managedDir, ".playwright-mcp", "page.yml"), "utf8"), "snapshot");
  assert.equal(readFileSync(join(managedDir, ".playwright-mcp", "console.log"), "utf8"), "console");
  assert.equal(
    readFileSync(join(managedDir, ".playwright-mcp", "review-home-desktop.png"), "utf8"),
    "named screenshot",
  );

  assert.match(
    await activation.execute({ action: "disconnect", name: "playwright" }),
    /Disconnected MCP playwright/,
  );
  assert.equal(existsSync(managedDir), false);
  assert.deepEqual(calls, [
    ["connect", { path: { name: "playwright" }, query: { directory: canonical } }],
    ["disconnect", { path: { name: "playwright" }, query: { directory: canonical } }],
  ]);
});

test("removes an owned Playwright workspace after a failed connection", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-connect-failure-"));
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "failed-session",
    markerToken: "owned-failed-session",
  });
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const activation = createMcpActivationTool(tool, z, {
    client: { async connect() { return { error: { message: "unavailable" } }; } },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /unavailable/,
  );
  assert.equal(existsSync(runtime.workspaces.playwright.directory), false);
});

test("keeps an existing owned workspace when a repeated connection fails", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-reconnect-"));
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "reconnect-session",
    markerToken: "owned-reconnect-session",
  });
  t.after(() => rmSync(root, { recursive: true, force: true }));
  let connectCalls = 0;
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() {
        connectCalls++;
        if (connectCalls > 1) return { error: { message: "already connected" } };
      },
      async disconnect() {},
    },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /Connected MCP playwright/,
  );
  const artifact = join(runtime.workspaces.playwright.directory, "active-artifact.png");
  writeFileSync(artifact, "active");
  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /already connected/,
  );
  assert.equal(readFileSync(artifact, "utf8"), "active");
  await activation.execute({ action: "disconnect", name: "playwright" });
});

test("rejects a temp-root ancestor symlink into the repository", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-ancestor-symlink-"));
  const canonical = join(root, "canonical");
  const tempRootLink = join(root, "managed-link");
  mkdirSync(canonical);
  symlinkSync(canonical, tempRootLink);
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(tempRootLink, "tmp"),
    repositoryDir: canonical,
    nonce: "ancestor-symlink",
    markerToken: "owned-ancestor-symlink",
  });
  t.after(() => rmSync(root, { recursive: true, force: true }));
  let connectCalls = 0;
  const activation = createMcpActivationTool(tool, z, {
    client: { async connect() { connectCalls++; } },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /resolves inside the repository/,
  );
  assert.equal(connectCalls, 0);
  assert.deepEqual(readdirSync(canonical), []);
});

test("refuses cleanup after an ancestor symlink swap", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-cleanup-symlink-"));
  const canonical = join(root, "canonical");
  const tempRoot = join(root, "managed-tmp");
  mkdirSync(canonical);
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot,
    repositoryDir: canonical,
    nonce: "cleanup-symlink",
    markerToken: "owned-cleanup-symlink",
  });
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const activation = createMcpActivationTool(tool, z, {
    client: { async connect() {}, async disconnect() {} },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
  });
  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /Connected MCP playwright/,
  );

  const mcpParent = join(tempRoot, "mcp");
  renameSync(mcpParent, join(tempRoot, "mcp-owned"));
  const redirectedWorkspace = join(canonical, "playwright", "session-cleanup-symlink");
  mkdirSync(redirectedWorkspace, { recursive: true });
  writeFileSync(
    join(redirectedWorkspace, ".aidevops-mcp-workspace"),
    runtime.workspaces.playwright.markerToken,
  );
  writeFileSync(join(redirectedWorkspace, "must-survive.txt"), "preserved");
  symlinkSync(canonical, mcpParent);

  assert.match(
    await activation.execute({ action: "disconnect", name: "playwright" }),
    /workspace escapes its temporary root|workspace resolves inside the repository/,
  );
  assert.equal(readFileSync(join(redirectedWorkspace, "must-survive.txt"), "utf8"), "preserved");
});

test("rejects a symlinked Playwright workspace without touching its target", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-symlink-"));
  const canonical = join(root, "canonical");
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "symlink-session",
    markerToken: "owned-symlink-session",
  });
  mkdirSync(canonical);
  mkdirSync(join(root, "managed-tmp", "mcp", "playwright"), { recursive: true });
  symlinkSync(canonical, runtime.workspaces.playwright.directory);
  t.after(() => rmSync(root, { recursive: true, force: true }));
  let connectCalls = 0;
  const activation = createMcpActivationTool(tool, z, {
    client: { async connect() { connectCalls++; } },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /workspace (escapes its temporary root|is not a regular directory)/,
  );
  assert.equal(connectCalls, 0);
  assert.deepEqual(readdirSync(canonical), []);
});

test("blocks Playwright screenshot paths that escape managed storage", () => {
  const managedWorkspaces = { playwright: { directory: "/managed/playwright" } };
  const valid = { args: { filename: "screenshots/review.png" } };
  enforceManagedMcpArtifactPath(
    { tool: "playwright_browser_take_screenshot" },
    valid,
    managedWorkspaces,
  );
  assert.equal(valid.args.filename, "screenshots/review.png");

  for (const filename of ["../review.png", "shots/../../review.png", "/tmp/review.png", "C:\\review.png"]) {
    assert.throws(
      () => enforceManagedMcpArtifactPath(
        { tool: "playwright_browser_take_screenshot" },
        { args: { filename } },
        managedWorkspaces,
      ),
      /must not be absolute or contain '\.\.' traversal/,
    );
  }

  assert.throws(
    () => enforceManagedMcpArtifactPath(
      { tool: "playwright_browser_console_messages" },
      { args: { filename: "../console.log" } },
      managedWorkspaces,
    ),
    /must not be absolute or contain '\.\.' traversal/,
  );
});

test("connects and disconnects only registry-approved MCP names", async () => {
  const calls = [];
  const client = {
    async connect(args) { calls.push(["connect", args]); },
    async disconnect(args) { calls.push(["disconnect", args]); },
  };
  const activation = createMcpActivationTool(tool, z, {
    client,
    directory: "/workspace",
    allowedNames: ["playwriter"],
  });

  assert.match(
    await activation.execute({ action: "connect", name: "unknown" }),
    /only registry-approved or user-configured/,
  );
  assert.equal(calls.length, 0);
  assert.match(
    await activation.execute({ action: "connect", name: "playwriter" }),
    /Connected MCP playwriter/,
  );
  assert.match(
    await activation.execute({ action: "disconnect", name: "playwriter" }),
    /Disconnected MCP playwriter/,
  );
  assert.deepEqual(calls, [
    ["connect", { path: { name: "playwriter" }, query: { directory: "/workspace" } }],
    ["disconnect", { path: { name: "playwriter" }, query: { directory: "/workspace" } }],
  ]);
});

test("omits the optional SDK query when no directory is available", async () => {
  const calls = [];
  const activation = createMcpActivationTool(tool, z, {
    client: { async connect(args) { calls.push(args); } },
    allowedNames: ["playwright"],
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /Connected MCP playwright/,
  );
  assert.deepEqual(calls, [{ path: { name: "playwright" } }]);
});

test("waits until an asynchronously connecting MCP reports ready", async () => {
  const statuses = ["disabled", "connecting", "connected"];
  const calls = [];
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect(args) { calls.push(["connect", args]); },
      async status(args) {
        calls.push(["status", args]);
        return { data: { playwright: { status: statuses.shift() } } };
      },
    },
    directory: "/workspace",
    allowedNames: ["playwright"],
    pause: async () => {},
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /Connected MCP playwright/,
  );
  assert.deepEqual(calls, [
    ["connect", { path: { name: "playwright" }, query: { directory: "/workspace" } }],
    ["status", { query: { directory: "/workspace" } }],
    ["status", { query: { directory: "/workspace" } }],
    ["status", { query: { directory: "/workspace" } }],
  ]);
});

test("resets a failed MCP status once and then connects", async () => {
  const statuses = ["failed", "connected"];
  const calls = [];
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect(args) { calls.push(["connect", args]); },
      async disconnect(args) { calls.push(["disconnect", args]); },
      async status(args) {
        calls.push(["status", args]);
        return { data: { playwriter: { status: statuses.shift() } } };
      },
    },
    directory: "/workspace",
    allowedNames: ["playwriter"],
    pause: async () => {},
  });

  assert.match(
    await activation.execute({ action: "connect", name: "playwriter" }),
    /Connected MCP playwriter/,
  );
  assert.deepEqual(calls, [
    ["connect", { path: { name: "playwriter" }, query: { directory: "/workspace" } }],
    ["status", { query: { directory: "/workspace" } }],
    ["disconnect", { path: { name: "playwriter" }, query: { directory: "/workspace" } }],
    ["connect", { path: { name: "playwriter" }, query: { directory: "/workspace" } }],
    ["status", { query: { directory: "/workspace" } }],
  ]);
});

test("limits failed-status recovery to one reset", async () => {
  const calls = [];
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() { calls.push("connect"); },
      async disconnect() { calls.push("disconnect"); },
      async status() {
        calls.push("status");
        const phase = calls.filter((call) => call === "status").length;
        return {
          data: {
            playwriter: {
              status: "failed",
              error: phase === 1 ? "relay launch failed" : "protocol handshake failed",
            },
          },
        };
      },
    },
    allowedNames: ["playwriter"],
    pause: async () => {},
  });

  assert.equal(
    await activation.execute({ action: "connect", name: "playwriter" }),
    "Error: MCP connect failed for playwriter: MCP entered failed status during initial activation; diagnostic unavailable; use the documented secure CLI diagnostic path; MCP entered failed status during post-reset activation; diagnostic unavailable; use the documented secure CLI diagnostic path after one bounded reset",
  );
  assert.deepEqual(calls, ["connect", "status", "disconnect", "connect", "status"]);
});

test("reports when failed-status reset is unavailable", async () => {
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() {},
      async status() { return { data: { playwriter: { status: "error" } } }; },
    },
    allowedNames: ["playwriter"],
  });

  assert.equal(
    await activation.execute({ action: "connect", name: "playwriter" }),
    "Error: MCP connect failed for playwriter: MCP entered error status during initial activation; diagnostic unavailable; use the documented secure CLI diagnostic path; bounded reset unavailable because OpenCode does not expose MCP disconnect in this runtime.",
  );
});

test("reports failed-status reset errors without reconnecting", async () => {
  const calls = [];
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() { calls.push("connect"); },
      async disconnect() {
        calls.push("disconnect");
        return { error: { message: "reset unavailable" } };
      },
      async status() {
        calls.push("status");
        return { data: { playwriter: { status: "failed" } } };
      },
    },
    allowedNames: ["playwriter"],
  });

  assert.equal(
    await activation.execute({ action: "connect", name: "playwriter" }),
    "Error: MCP connect failed for playwriter: MCP entered failed status during initial activation; diagnostic unavailable; use the documented secure CLI diagnostic path; bounded reset disconnect failed: reset unavailable",
  );
  assert.deepEqual(calls, ["connect", "status", "disconnect"]);
});

test("never renders free-form failed-status diagnostics", async () => {
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() {},
      async status() {
        return {
          data: {
            playwriter: {
              status: "failed",
              error: `PLAYWRITER_TOKEN=private-value Authorization: Bearer private-bearer {"cookie":"private-cookie","url":"https://example.invalid/?token=private-query"} ${"x".repeat(400)}`,
              token: "must-not-be-serialized",
            },
          },
        };
      },
    },
    allowedNames: ["playwriter"],
  });

  const result = await activation.execute({ action: "connect", name: "playwriter" });
  assert.match(result, /diagnostic unavailable; use the documented secure CLI diagnostic path/);
  assert.doesNotMatch(
    result,
    /PLAYWRITER_TOKEN|private-value|private-bearer|private-cookie|private-query|must-not-be-serialized|example\.invalid/,
  );
  assert.match(result, /bounded reset unavailable/);
});

test("normalizes unknown status values before reporting a timeout", async () => {
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() {},
      async status() {
        return { data: { playwriter: { status: "PLAYWRITER_TOKEN=private-value" } } };
      },
    },
    allowedNames: ["playwriter"],
    connectTimeoutMs: 1,
    pollIntervalMs: 1,
    pause: async () => new Promise((resolve) => setTimeout(resolve, 2)),
  });

  const result = await activation.execute({ action: "connect", name: "playwriter" });
  assert.match(result, /last status: unknown/);
  assert.doesNotMatch(result, /PLAYWRITER_TOKEN|private-value/);
});

test("GH#40451: an OAuth login status fails fast with the session-store login command", async () => {
  for (const [status, env, command] of [
    ["needs_auth", { XDG_DATA_HOME: "/data/it's here" }, "XDG_DATA_HOME='/data/it'\\''s here' opencode mcp auth sentry"],
    ["needs_client_registration", {}, "opencode mcp auth sentry"],
  ]) {
    const calls = [];
    const activation = createMcpActivationTool(tool, z, {
      client: {
        async connect() { calls.push("connect"); },
        async disconnect() { calls.push("disconnect"); },
        async status() {
          calls.push("status");
          return { data: { sentry: { status, error: "SENTRY_TOKEN=private-value" } } };
        },
      },
      allowedNames: ["sentry"],
      env,
      pollIntervalMs: 1,
      pause: async () => {},
    });
    const result = await activation.execute({ action: "connect", name: "sentry" }, { agent: "sentry" });
    assert.ok(result.includes(command), `${status}: ${result}`);
    assert.match(result, new RegExp(`status ${status}`));
    assert.doesNotMatch(result, /SENTRY_TOKEN|private-value/);
    assert.deepEqual(calls, ["connect", "status"], `${status} fails on the first poll without a reset`);
  }
});

test("GH#43329: OpenCode V2 OAuth hints use opencode2, /mcps, and AIDEVOPS_OPENCODE_V2_DATA_HOME only when non-default", async () => {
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
    mcpAuthCommand("inboxkit", { AIDEVOPS_OPENCODE_PROFILE: "v2", HOME: fakeHome, XDG_DATA_HOME: "/custom/it's v2/data" }),
    "AIDEVOPS_OPENCODE_V2_DATA_HOME='/custom/it'\\''s v2/data' opencode2 mcp auth inboxkit",
  );
  assert.equal(
    mcpAuthCommand("inboxkit", { AIDEVOPS_OPENCODE_PROFILE: "v2", HOME: fakeHome, XDG_DATA_HOME: `${fakeHome}/.local/share` }),
    "opencode2 mcp auth inboxkit",
  );
  assert.equal(
    mcpAuthCommand("inboxkit", { AIDEVOPS_OPENCODE_PROFILE: "v2", HOME: fakeHome, AIDEVOPS_OPENCODE_V2_DATA_HOME: "/explicit/v2/data" }),
    "AIDEVOPS_OPENCODE_V2_DATA_HOME='/explicit/v2/data' opencode2 mcp auth inboxkit",
  );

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

  // Verify createV2McpActivationTool wires runtime: "v2" even without AIDEVOPS_OPENCODE_PROFILE.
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
    const v2Result = await v2Tool.execute({ action: "connect", name: "sentry" }, { agent: "sentry" });
    assert.ok(v2Result.includes("opencode2 mcp auth sentry"), v2Result);
    assert.match(v2Result, /\/mcps/);
    assert.doesNotMatch(v2Result, /XDG_DATA_HOME=/);
  } finally {
    if (previousProfile === undefined) delete process.env.AIDEVOPS_OPENCODE_PROFILE;
    else process.env.AIDEVOPS_OPENCODE_PROFILE = previousProfile;
    if (previousXdg === undefined) delete process.env.XDG_DATA_HOME;
    else process.env.XDG_DATA_HOME = previousXdg;
    if (previousV2Data === undefined) delete process.env.AIDEVOPS_OPENCODE_V2_DATA_HOME;
    else process.env.AIDEVOPS_OPENCODE_V2_DATA_HOME = previousV2Data;
  }
});

test("does not reset status API errors or timeouts", async () => {
  const apiErrorCalls = [];
  const apiErrorActivation = createMcpActivationTool(tool, z, {
    client: {
      async connect() { apiErrorCalls.push("connect"); },
      async disconnect() { apiErrorCalls.push("disconnect"); },
      async status() {
        apiErrorCalls.push("status");
        return { error: { message: "status unavailable" } };
      },
    },
    allowedNames: ["playwriter"],
  });
  assert.equal(
    await apiErrorActivation.execute({ action: "connect", name: "playwriter" }),
    "Error: MCP connect failed for playwriter: status unavailable",
  );
  assert.deepEqual(apiErrorCalls, ["connect", "status"]);

  const timeoutCalls = [];
  const timeoutActivation = createMcpActivationTool(tool, z, {
    client: {
      async connect() { timeoutCalls.push("connect"); },
      async disconnect() { timeoutCalls.push("disconnect"); },
      async status() {
        timeoutCalls.push("status");
        return { data: { playwriter: { status: "connecting" } } };
      },
    },
    allowedNames: ["playwriter"],
    connectTimeoutMs: 1,
    pollIntervalMs: 1,
    pause: async () => new Promise((resolve) => setTimeout(resolve, 2)),
  });
  assert.equal(
    await timeoutActivation.execute({ action: "connect", name: "playwriter" }),
    "Error: MCP connect failed for playwriter: MCP did not become ready (last status: connecting)",
  );
  assert.deepEqual(timeoutCalls, ["connect", "status"]);
});

test("returns OpenCode MCP lifecycle failures to the agent", async () => {
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() { return { error: { message: "connection unavailable" } }; },
    },
    allowedNames: ["playwriter"],
  });

  assert.equal(
    await activation.execute({ action: "connect", name: "playwriter" }),
    "Error: MCP connect failed for playwriter: connection unavailable",
  );
  assert.equal(
    await activation.execute({ action: "disconnect", name: "playwriter" }),
    "Error: OpenCode does not expose MCP disconnect in this runtime.",
  );
});

test("GH#43192: adopts log-only unowned workspaces, preserves live siblings, and keeps disconnect idempotent", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-recover-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "recover-session",
  });
  const dir = runtime.workspaces.playwright.directory;
  const serverDir = dirname(dir);
  const mcpDir = dirname(serverDir);
  mkdirSync(join(dir, ".playwright-mcp"), { recursive: true });
  writeFileSync(join(dir, ".playwright-mcp", "console-1.log"), "log");

  const old = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000);
  // Genuinely stale sibling session should be collected.
  const stale = join(serverDir, "session-old");
  mkdirSync(join(stale, ".playwright-mcp"), { recursive: true });
  writeFileSync(join(stale, ".playwright-mcp", "console-old.log"), "old");
  utimesSync(join(stale, ".playwright-mcp", "console-old.log"), old, old);
  utimesSync(join(stale, ".playwright-mcp"), old, old);
  utimesSync(stale, old, old);

  // Old top-level dir with a recently written log inside .playwright-mcp/ is still active and must survive.
  const activeLongLived = join(serverDir, "session-long-lived");
  mkdirSync(join(activeLongLived, ".playwright-mcp"), { recursive: true });
  writeFileSync(join(activeLongLived, ".playwright-mcp", "console-recent.log"), "active");
  utimesSync(activeLongLived, old, old);

  // Stale sibling containing a symlink or foreign file must never be deleted.
  const foreignSibling = join(serverDir, "session-foreign");
  mkdirSync(foreignSibling, { recursive: true });
  writeFileSync(join(foreignSibling, "keep.txt"), "keep");
  utimesSync(join(foreignSibling, "keep.txt"), old, old);
  utimesSync(foreignSibling, old, old);

  const activation = createMcpActivationTool(tool, z, {
    client: { async connect() {}, async disconnect() {} },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
  });

  assert.match(await activation.execute({ action: "connect", name: "playwright" }), /Connected MCP playwright/);
  assert.equal(existsSync(stale), false);
  assert.equal(existsSync(join(activeLongLived, ".playwright-mcp", "console-recent.log")), true);
  assert.equal(existsSync(join(foreignSibling, "keep.txt")), true);
  assert.equal(existsSync(join(mcpDir, ".aidevops-tmp-container")), true);
  assert.equal(existsSync(join(serverDir, ".aidevops-tmp-container")), true);

  // Idempotent disconnect with missing marker removes log-only workspace cleanly.
  rmSync(runtime.workspaces.playwright.markerPath);
  assert.match(await activation.execute({ action: "disconnect", name: "playwright" }), /Disconnected MCP playwright/);
  assert.equal(existsSync(dir), false);
  assert.match(await activation.execute({ action: "disconnect", name: "playwright" }), /Disconnected MCP playwright/);

  // Foreign file in unowned workspace fails closed on connect and is left untouched on disconnect.
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "foreign.txt"), "x");
  assert.match(await activation.execute({ action: "connect", name: "playwright" }), /without an ownership marker/);
  assert.match(await activation.execute({ action: "disconnect", name: "playwright" }), /Disconnected MCP playwright/);
  assert.equal(readFileSync(join(dir, "foreign.txt"), "utf8"), "x");
  rmSync(dir, { recursive: true, force: true });

  // Symlink inside .playwright-mcp/ or dangling symlink at markerPath must fail closed.
  mkdirSync(join(dir, ".playwright-mcp"), { recursive: true });
  symlinkSync(join(root, "outside"), join(dir, ".playwright-mcp", "escape-link"));
  assert.match(await activation.execute({ action: "connect", name: "playwright" }), /without an ownership marker/);
  rmSync(dir, { recursive: true, force: true });

  mkdirSync(dir, { recursive: true });
  symlinkSync(join(root, "missing-marker"), runtime.workspaces.playwright.markerPath);
  assert.match(await activation.execute({ action: "connect", name: "playwright" }), /marker is not a regular file/);
  assert.match(await activation.execute({ action: "disconnect", name: "playwright" }), /marker is not a regular file/);
});

test("GH#43192: keeps owned workspace on post-connect readiness timeout so running Playwright never loses its marker", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-timeout-marker-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "timeout-session",
    markerToken: "owned-timeout-session",
  });
  let ready = false;
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() {},
      async disconnect() {},
      async status() {
        return { data: { playwright: ready ? "connected" : { status: "unknown-state" } } };
      },
    },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
    connectTimeoutMs: 1,
    pollIntervalMs: 1,
    pause: async () => new Promise((resolve) => setTimeout(resolve, 2)),
  });

  // First connect times out after callLifecycle("connect") succeeded; marker must remain intact.
  assert.match(
    await activation.execute({ action: "connect", name: "playwright" }),
    /MCP did not become ready \(last status: unknown\)/,
  );
  assert.equal(existsSync(runtime.workspaces.playwright.markerPath), true);

  // Playwright writes console logs; subsequent connect (with string status) and disconnect both succeed cleanly.
  mkdirSync(join(runtime.workspaces.playwright.directory, ".playwright-mcp"), { recursive: true });
  writeFileSync(join(runtime.workspaces.playwright.directory, ".playwright-mcp", "console-1.log"), "ok");
  ready = true;
  assert.match(await activation.execute({ action: "connect", name: "playwright" }), /Connected MCP playwright/);
  assert.match(await activation.execute({ action: "disconnect", name: "playwright" }), /Disconnected MCP playwright/);
  assert.equal(existsSync(runtime.workspaces.playwright.directory), false);
});

test("GH#43192: cleans newly created workspace when server enters terminal failed status", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-mcp-terminal-fail-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const runtime = createMcpSessionRuntime(join(root, "workspace"), {
    tempRoot: join(root, "managed-tmp"),
    nonce: "failed-status-session",
    markerToken: "owned-failed-status",
  });
  const activation = createMcpActivationTool(tool, z, {
    client: {
      async connect() {},
      async disconnect() {},
      async status() { return { data: { playwright: { status: "failed" } } }; },
    },
    allowedNames: ["playwright"],
    managedWorkspaces: runtime.workspaces,
    pause: async () => {},
  });

  assert.match(await activation.execute({ action: "connect", name: "playwright" }), /entered failed status/);
  assert.equal(existsSync(runtime.workspaces.playwright.directory), false);
});
