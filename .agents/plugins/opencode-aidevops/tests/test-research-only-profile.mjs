// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { registerResearchOnlyAgent } from "../config-hook.mjs";
import { registerAgentRoutingIntent } from "../config-agent-profiles.mjs";
import { normalizeModelRouting } from "../model-routing.mjs";

test("research-only profile overrides permissive config and fails closed", () => {
  const agentsDir = mkdtempSync(join(tmpdir(), "aidevops-research-only-"));
  const tempRoot = mkdtempSync(join(tmpdir(), "aidevops-research-stage-"));
  const sourceDir = join(agentsDir, "tools", "ai-assistants");
  mkdirSync(sourceDir, { recursive: true });
  writeFileSync(join(sourceDir, "research-only.md"), `---
name: research-only
description: Canonical research profile
mode: subagent
tools:
  "*": false
  read: true
  bash: false
permission:
  "*": deny
  read:
    "*": allow
    "*.env": deny
  bash: deny
---

Canonical research prompt.
`);

  try {
    const config = {
      tools: { "playwriter_*": true },
      agent: {
        "research-only": {
          tools: { bash: true, task: true },
          permission: "allow",
        },
      },
    };

    assert.equal(registerResearchOnlyAgent(config, agentsDir, { AIDEVOPS_TEMP_DIR: tempRoot }), 1);
    const profile = config.agent["research-only"];

    assert.equal(profile.description, "Canonical research profile");
    assert.equal(profile.mode, "subagent");
    assert.equal(profile.prompt, "Canonical research prompt.");
    assert.deepEqual(profile.tools, {
      "*": false,
      read: true,
      bash: false,
    });
    assert.equal(profile.permission["*"], "deny");
    assert.equal(profile.permission.bash, "deny");
    assert.equal(profile.permission.read["*"], "allow");
    assert.equal(profile.permission.read["*.env"], "deny");
    const stagingRoot = join(tempRoot, "research-staging");
    const externalRules = profile.permission.external_directory;
    assert.equal(externalRules["*"], "deny");
    assert.equal(externalRules[stagingRoot], "allow");
    assert.equal(externalRules[`${stagingRoot}/**`], "allow");
    assert.equal(externalRules[`${stagingRoot}/**/.ssh/**`], "deny");
    assert.equal(externalRules[`${stagingRoot}/**/.netrc`], "deny");
    assert.equal(externalRules[join(tempRoot, "research-staging-sibling", "**")], undefined);
    assert.equal(profile.name, undefined);
    assert.equal(config.tools["playwriter_*"], true);
  } finally {
    rmSync(agentsDir, { recursive: true, force: true });
    rmSync(tempRoot, { recursive: true, force: true });
  }
});

test("research-only profile fails closed when canonical frontmatter is invalid", () => {
  const agentsDir = mkdtempSync(join(tmpdir(), "aidevops-research-only-"));
  const sourceDir = join(agentsDir, "tools", "ai-assistants");
  mkdirSync(sourceDir, { recursive: true });
  writeFileSync(join(sourceDir, "research-only.md"), "---\ndescription: Broken\n tools:\n---\nUnsafe prompt.\n");

  try {
    const config = { agent: {} };
    assert.equal(registerResearchOnlyAgent(config, agentsDir), 1);
    assert.deepEqual(config.agent["research-only"].tools, { "*": false });
    assert.deepEqual(config.agent["research-only"].permission, { "*": "deny" });
    assert.equal(config.agent["research-only"].disable, true);
  } finally {
    rmSync(agentsDir, { recursive: true, force: true });
  }
});

test("native ai-research child receives an inference-only tool ceiling", () => {
  const agentsDir = mkdtempSync(join(tmpdir(), "aidevops-research-only-"));
  const sourceDir = join(agentsDir, "tools", "ai-assistants");
  mkdirSync(sourceDir, { recursive: true });
  writeFileSync(join(sourceDir, "research-only.md"), `---
name: research-only
description: Canonical research profile
mode: subagent
tools:
  "*": false
  read: true
  webfetch: true
permission:
  "*": deny
  read: allow
  webfetch: allow
---

Canonical research prompt.
`);

  try {
    const config = { agent: {} };
    assert.equal(registerResearchOnlyAgent(
      config,
      agentsDir,
      { AIDEVOPS_AI_RESEARCH_TOOL_CEILING: "1" },
    ), 1);
    const profile = config.agent["research-only"];

    assert.deepEqual(profile.tools, { "*": false });
    assert.deepEqual(profile.permission, { "*": "deny" });
    assert.equal(profile.prompt, "Canonical research prompt.");
  } finally {
    rmSync(agentsDir, { recursive: true, force: true });
  }
});

test("research-only staging fails closed when its root is a symlink escape", () => {
  const agentsDir = mkdtempSync(join(tmpdir(), "aidevops-research-only-"));
  const tempRoot = mkdtempSync(join(tmpdir(), "aidevops-research-stage-"));
  const outsideRoot = mkdtempSync(join(tmpdir(), "aidevops-research-outside-"));
  const sourceDir = join(agentsDir, "tools", "ai-assistants");
  mkdirSync(sourceDir, { recursive: true });
  symlinkSync(outsideRoot, join(tempRoot, "research-staging"), "dir");
  writeFileSync(join(sourceDir, "research-only.md"), `---
description: Canonical research profile
permission:
  external_directory: deny
---
Canonical research prompt.
`);

  try {
    const config = { agent: {} };
    assert.equal(registerResearchOnlyAgent(config, agentsDir, { AIDEVOPS_TEMP_DIR: tempRoot }), 1);
    assert.deepEqual(config.agent["research-only"].permission.external_directory, { "*": "deny" });
  } finally {
    rmSync(agentsDir, { recursive: true, force: true });
    rmSync(tempRoot, { recursive: true, force: true });
    rmSync(outsideRoot, { recursive: true, force: true });
  }
});

test("canonical research-only profile keeps credential and mutation guards", () => {
  const agentsDir = fileURLToPath(new URL("../../..", import.meta.url));
  const tempRoot = mkdtempSync(join(tmpdir(), "aidevops-research-stage-"));

  try {
    const config = { permission: "allow", agent: {} };
    assert.equal(registerResearchOnlyAgent(config, agentsDir, { AIDEVOPS_TEMP_DIR: tempRoot }), 1);
    const profile = config.agent["research-only"];

    for (const tool of ["write", "edit", "apply_patch", "bash", "task"]) {
      assert.equal(profile.tools[tool], false);
      assert.equal(profile.permission[tool], "deny");
    }
    for (const pattern of ["**/.ssh/**", "**/.aws/**", "**/.netrc", "**/auth.json"]) {
      assert.equal(profile.permission.read[pattern], "deny");
    }
  } finally {
    rmSync(tempRoot, { recursive: true, force: true });
  }
});

test("research-only preserves user routing overrides while keeping fail-closed permissions", () => {
  const agentsDir = fileURLToPath(new URL("../../..", import.meta.url));
  const tempRoot = mkdtempSync(join(tmpdir(), "aidevops-research-stage-"));
  const routing = normalizeModelRouting({
    tiers: {
      standard: { models: ["openai/gpt-6.3-astra", "anthropic/claude-sonnet-5-5"] },
      thinking: { models: ["openai/gpt-6.3-astra", "anthropic/claude-opus-5-5"] },
    },
  });

  try {
    const tierConfig = {
      agent: {
        "research-only": {
          aidevops_model_tier: "thinking",
          tools: { bash: true, edit: true },
          permission: "allow",
          prompt: "Untrusted override prompt",
        },
      },
    };
    assert.equal(registerResearchOnlyAgent(tierConfig, agentsDir, { AIDEVOPS_TEMP_DIR: tempRoot }), 1);
    const tierProfile = tierConfig.agent["research-only"];
    assert.equal(tierProfile.aidevops_model_tier, "thinking");
    assert.equal(tierProfile.tools.bash, false);
    assert.equal(tierProfile.permission.bash, "deny");
    assert.notEqual(tierProfile.prompt, "Untrusted override prompt");

    const state = { tiers: new Map(), pinned: new Set() };
    assert.equal(registerAgentRoutingIntent(state, "research-only", tierProfile, "standard", routing), true);
    assert.equal(state.tiers.get("research-only"), "thinking");
    assert.equal(state.pinned.has("research-only"), false);

    const pinConfig = {
      agent: {
        "research-only": {
          model: "openai/gpt-6.3-astra",
          variant: "high",
          tools: { bash: true },
        },
      },
    };
    assert.equal(registerResearchOnlyAgent(pinConfig, agentsDir, { AIDEVOPS_TEMP_DIR: tempRoot }), 1);
    const pinProfile = pinConfig.agent["research-only"];
    assert.equal(pinProfile.model, "openai/gpt-6.3-astra");
    assert.equal(pinProfile.variant, "high");
    assert.equal(pinProfile.tools.bash, false);
    assert.equal(pinProfile.permission.bash, "deny");
  } finally {
    rmSync(tempRoot, { recursive: true, force: true });
  }
});

test("research-only drops user routing overrides when disabled or under inference-only ceiling", () => {
  const agentsDir = fileURLToPath(new URL("../../..", import.meta.url));
  const brokenDir = mkdtempSync(join(tmpdir(), "aidevops-research-broken-"));
  const sourceDir = join(brokenDir, "tools", "ai-assistants");
  mkdirSync(sourceDir, { recursive: true });
  writeFileSync(join(sourceDir, "research-only.md"), "---\ndescription: Broken\n tools:\n---\nUnsafe.\n");

  try {
    const ceilingConfig = {
      agent: {
        "research-only": { model: "openai/gpt-6.3-astra", variant: "high", aidevops_model_tier: "thinking" },
      },
    };
    assert.equal(registerResearchOnlyAgent(ceilingConfig, agentsDir, { AIDEVOPS_AI_RESEARCH_TOOL_CEILING: "1" }), 1);
    assert.equal(ceilingConfig.agent["research-only"].model, undefined);
    assert.equal(ceilingConfig.agent["research-only"].variant, undefined);
    assert.equal(ceilingConfig.agent["research-only"].aidevops_model_tier, undefined);

    const brokenConfig = {
      agent: {
        "research-only": { model: "openai/gpt-6.3-astra", variant: "high", aidevops_model_tier: "thinking" },
      },
    };
    assert.equal(registerResearchOnlyAgent(brokenConfig, brokenDir), 1);
    assert.equal(brokenConfig.agent["research-only"].disable, true);
    assert.equal(brokenConfig.agent["research-only"].model, undefined);
    assert.equal(brokenConfig.agent["research-only"].variant, undefined);
    assert.equal(brokenConfig.agent["research-only"].aidevops_model_tier, undefined);
  } finally {
    rmSync(brokenDir, { recursive: true, force: true });
  }
});
