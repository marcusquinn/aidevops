// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import {
  loadV2PrimaryProfiles,
  registerV2ManagedDirectoryPermissions,
  registerV2PrimaryProfiles,
} from "../v2-agent-profiles.mjs";

function editor(initial = []) {
  const agents = new Map(initial.map((agent) => [agent.id, agent]));
  let selected;
  return {
    agents,
    get selected() { return selected; },
    get: (id) => agents.get(id),
    list: () => [...agents.values()],
    update(id, change) {
      if (!agents.has(id)) agents.set(id, { id, mode: "primary", hidden: false, permissions: [] });
      change(agents.get(id));
    },
    default(id) { selected = id; },
    remove(id) { agents.delete(id); },
  };
}

test("V2 exposes one coordinator without removing indexed worker profiles", () => {
  const root = new URL("../../../", import.meta.url).pathname;
  const profiles = loadV2PrimaryProfiles(root);
  assert.equal(profiles.length, 18);
  const build = profiles.find((profile) => profile.name === "Build+");
  const source = readFileSync(join(root, "build-plus.md"), "utf8").trim();
  assert.ok(build.system.startsWith(source.slice(source.indexOf("<!-- SPDX-License-Identifier:"))));
  assert.doesNotMatch(build.system, /^subagents:$/m);
  for (const { name } of profiles) assert.ok(build.system.includes(name));
  assert.ok(build.system.length < source.length);
  const target = editor([{ id: "build", mode: "primary", permissions: [] }]);
  const absentSettings = { settingsFile: join(root, "absent-settings.json") };
  assert.equal(registerV2PrimaryProfiles(target, profiles, {}, undefined, absentSettings), true);
  assert.equal(target.selected, "Build+");
  assert.equal(target.get("build"), undefined);
  assert.deepEqual(target.list().filter((agent) => !agent.hidden).map((agent) => agent.id), ["Build+"]);
  assert.ok(target.list().every((agent) => agent.mode === "primary"));
  const expanded = editor();
  registerV2PrimaryProfiles(expanded, profiles, { AIDEVOPS_SPECIALIST_VISIBILITY: "show" }, undefined, absentSettings);
  assert.deepEqual(expanded.list(), target.list().map((agent) => ({ ...agent, hidden: false })));
  assert.equal(target.agents.size, profiles.length);
  assert.equal(target.get("PR").system, readFileSync(join(root, "pr.md"), "utf8").trim());
});

test("V2 specialist visibility persists via settings.json with env override (GH#43093)", () => {
  const dir = mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "v2-visibility-"));
  const root = new URL("../../../", import.meta.url).pathname;
  const profiles = loadV2PrimaryProfiles(root);
  try {
    const settingsFile = join(dir, "settings.json");
    writeFileSync(settingsFile, JSON.stringify({ runtime: { opencode: { specialist_visibility: "show" } } }));

    const fromSettings = editor([{ id: "build", mode: "primary", permissions: [] }]);
    assert.equal(registerV2PrimaryProfiles(fromSettings, profiles, { AIDEVOPS_SETTINGS_FILE: settingsFile }), true);
    assert.equal(fromSettings.selected, "Build+");
    assert.ok(fromSettings.list().every((agent) => agent.hidden === false && agent.mode === "primary"));

    // Explicit env hide overrides settings.json show.
    const envHide = editor();
    assert.equal(
      registerV2PrimaryProfiles(envHide, profiles, {
        AIDEVOPS_SETTINGS_FILE: settingsFile,
        AIDEVOPS_SPECIALIST_VISIBILITY: "hide",
      }),
      true,
    );
    assert.deepEqual(envHide.list().filter((agent) => !agent.hidden).map((agent) => agent.id), ["Build+"]);

    // Explicit settings.json hide keeps specialists hidden; env show overrides it.
    writeFileSync(settingsFile, JSON.stringify({ runtime: { opencode: { specialist_visibility: "hide" } } }));
    const fromHide = editor();
    assert.equal(registerV2PrimaryProfiles(fromHide, profiles, { AIDEVOPS_SETTINGS_FILE: settingsFile }), true);
    assert.deepEqual(fromHide.list().filter((agent) => !agent.hidden).map((agent) => agent.id), ["Build+"]);
    const envShow = editor();
    assert.equal(
      registerV2PrimaryProfiles(envShow, profiles, {
        AIDEVOPS_SETTINGS_FILE: settingsFile,
        AIDEVOPS_SPECIALIST_VISIBILITY: "show",
      }),
      true,
    );
    assert.ok(envShow.list().every((agent) => agent.hidden === false));

    // Malformed settings.json fails safely back to Build+-only default.
    writeFileSync(settingsFile, "{invalid");
    const malformed = editor();
    assert.equal(registerV2PrimaryProfiles(malformed, profiles, { AIDEVOPS_SETTINGS_FILE: settingsFile }), true);
    assert.deepEqual(malformed.list().filter((agent) => !agent.hidden).map((agent) => agent.id), ["Build+"]);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("V2 preserves operator agents and restrictive canonical tool rules", () => {
  const root = mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "v2-primary-"));
  try {
    writeFileSync(join(root, "subagent-index.toon"),
      "<!--TOON:agents[2]{name,file,purpose,model_tier,triggers}:\nBuild+,build-plus.md,Build,thinking,code\nReview,review.md,Review,standard,review\n-->");
    writeFileSync(join(root, "build-plus.md"), "---\ndescription: Build\n---\nCanonical Build");
    writeFileSync(join(root, "review.md"), "---\ntools:\n  bash: false\n  write: false\n---\nCanonical Review");
    const profiles = loadV2PrimaryProfiles(root);
    const custom = { id: "Review", mode: "primary", hidden: false, system: "Operator Review", permissions: [] };
    const target = editor([{ id: "build", mode: "primary", permissions: [] }, custom]);
    const isolated = { settingsFile: join(root, "absent-settings.json") };
    assert.equal(registerV2PrimaryProfiles(target, profiles, {}, undefined, isolated), true);
    assert.equal(target.get("Review"), custom);
    assert.equal(custom.hidden, false);
    const clean = editor();
    registerV2PrimaryProfiles(clean, profiles, {}, undefined, isolated);
    assert.deepEqual(clean.get("Review").permissions, [
      { action: "shell", resource: "*", effect: "deny" },
      { action: "bash", resource: "*", effect: "deny" },
      { action: "edit", resource: "*", effect: "deny" },
    ]);
    const invalid = profiles.filter(({ name }) => name !== "Build+");
    const fallback = editor([{ id: "build", mode: "primary", permissions: [] }]);
    assert.equal(registerV2PrimaryProfiles(fallback, invalid), false);
    assert.ok(fallback.get("build"));
    assert.equal(fallback.selected, undefined);
    const operator = editor([{ id: "Build+", mode: "subagent", hidden: true, system: "Custom", permissions: [] },
      { id: "build", mode: "primary", permissions: [] }]);
    assert.equal(registerV2PrimaryProfiles(operator, profiles), false);
    assert.ok(operator.get("build"));
    assert.equal(operator.get("Build+").system, "Custom");
    writeFileSync(join(root, "review.md"), "---\ntools:\n  shell: maybe\n---\nUnsafe");
    assert.deepEqual(loadV2PrimaryProfiles(root), []);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("V2 agents receive V1 managed external-directory allows after existing rules (GH#35170)", () => {
  const deny = { action: "*", resource: "*", effect: "deny" };
  const target = editor([
    { id: "Build+", permissions: [] },
    { id: "explore", permissions: [deny] },
  ]);
  const home = join(tmpdir(), "v2-managed-home");
  const env = { AIDEVOPS_WORKTREE_BASE_DIR: "/srv/worktrees" };
  assert.equal(registerV2ManagedDirectoryPermissions(target, env, home), 2);
  for (const id of ["Build+", "explore"]) {
    const rules = target.get(id).permissions.filter((rule) => rule.action === "external_directory");
    const resources = rules.map((rule) => rule.resource);
    assert.ok(rules.every((rule) => rule.effect === "allow"));
    assert.ok(resources.includes(join(home, ".aidevops/**")));
    assert.ok(resources.includes("/srv/worktrees/**"));
    assert.ok(resources.every((resource) => !resource.startsWith("~")));
  }
  assert.deepEqual(target.get("explore").permissions[0], deny);
});
