// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import {
  loadV2PrimaryProfiles,
  registerV2ManagedDirectoryPermissions,
  registerV2PrimaryProfiles,
} from "../v2-agent-profiles.mjs";
import {
  loadV2CustomPrimaryProfiles,
  registerV2CustomPrimaryProfiles,
} from "../v2-custom-primary-profiles.mjs";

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

function lastExternalDirectoryEffect(permissions, targetPath) {
  let effect = "allow";
  for (const rule of permissions) {
    if (rule.action !== "external_directory") continue;
    const matched = rule.resource === "*"
      || rule.resource === targetPath
      || (rule.resource.endsWith("/**") && targetPath.startsWith(`${rule.resource.slice(0, -3)}/`));
    if (matched) effect = rule.effect;
  }
  return effect;
}

test("V2 configured external-directory denies precede managed allows and preserve repos (GH#43530)", (t) => {
  const root = realpathSync(mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "v2-deny-vols-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const volumes = join(root, "volumes");
  const worktreeBase = join(volumes, "_worktrees");
  const ownRepo = join(volumes, "own");
  const otherRepo = join(volumes, "other");
  const homeRepo = join(home, "Git", "local");
  for (const dir of [join(home, ".config", "aidevops"), worktreeBase, ownRepo, otherRepo, homeRepo]) {
    mkdirSync(dir, { recursive: true });
  }
  execFileSync("git", ["init", "-q", ownRepo]);
  execFileSync("git", ["-C", ownRepo, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "init"]);
  const worktree = join(worktreeBase, "own-feature");
  execFileSync("git", ["-C", ownRepo, "worktree", "add", "-q", "--detach", worktree, "HEAD"]);

  const settingsFile = join(home, ".config", "aidevops", "settings.json");
  const reposFile = join(home, ".config", "aidevops", "repos.json");
  writeFileSync(settingsFile, JSON.stringify({
    runtime: { opencode: { denied_external_directories: [`${volumes}/*`] } },
  }));
  writeFileSync(reposFile, JSON.stringify({
    worktree_base_dir: worktreeBase,
    initialized_repos: [{ path: ownRepo }, { path: otherRepo }, { path: homeRepo }],
  }));

  const target = editor([
    { id: "Build+", permissions: [{ action: "*", resource: "*", effect: "allow" }] },
    { id: "research-only", permissions: [{ action: "external_directory", resource: "*", effect: "deny" }] },
  ]);
  const env = { AIDEVOPS_SETTINGS_FILE: settingsFile, AIDEVOPS_REPOS_JSON: reposFile };
  assert.equal(registerV2ManagedDirectoryPermissions(target, env, home, { repositoryDir: worktree }), 2);

  const buildPerms = target.get("Build+").permissions;
  const denyIndex = buildPerms.findIndex((r) => r.action === "external_directory" && r.resource === `${volumes}/**` && r.effect === "deny");
  const wtAllowIndex = buildPerms.findIndex((r) => r.action === "external_directory" && r.resource === `${worktreeBase}/**` && r.effect === "allow");
  const repoAllowIndex = buildPerms.findIndex((r) => r.action === "external_directory" && r.resource === `${ownRepo}/**` && r.effect === "allow");
  assert.ok(denyIndex >= 0 && wtAllowIndex > denyIndex && repoAllowIndex > denyIndex);
  assert.equal(lastExternalDirectoryEffect(buildPerms, volumes), "deny");
  assert.equal(lastExternalDirectoryEffect(buildPerms, join(volumes, "backup", "secret.txt")), "deny");
  assert.equal(lastExternalDirectoryEffect(buildPerms, join(worktreeBase, "own-feature", "file.js")), "allow");
  assert.equal(lastExternalDirectoryEffect(buildPerms, join(ownRepo, "README.md")), "allow");
  assert.equal(lastExternalDirectoryEffect(buildPerms, join(otherRepo, "README.md")), "allow");
  assert.equal(lastExternalDirectoryEffect(buildPerms, join(home, ".aidevops", "agents", "AGENTS.md")), "allow");
  assert.equal(buildPerms.some((r) => r.resource === homeRepo || r.resource === `${homeRepo}/**`), false);

  const researchPerms = target.get("research-only").permissions;
  assert.equal(researchPerms.some((r) => r.resource === `${ownRepo}/**` || r.resource === `${otherRepo}/**`), false);
});

test("V2 configured denies honour isolate_external_reads, env overrides, and reject unsafe roots (GH#43530)", (t) => {
  const root = realpathSync(mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "v2-deny-iso-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const volumes = join(root, "volumes");
  const volLink = join(root, "volumes-link");
  const worktreeBase = join(volumes, "_worktrees");
  const ownRepo = join(volumes, "own");
  const collidingRepo = join(volumes, "own-extra");
  const otherRepo = join(volumes, "other");
  for (const dir of [join(home, ".config", "aidevops"), worktreeBase, ownRepo, collidingRepo, otherRepo]) {
    mkdirSync(dir, { recursive: true });
  }
  symlinkSync(volumes, volLink);
  execFileSync("git", ["init", "-q", ownRepo]);
  execFileSync("git", ["-C", ownRepo, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "init"]);
  const worktree = join(worktreeBase, "own-feature");
  execFileSync("git", ["-C", ownRepo, "worktree", "add", "-q", "--detach", worktree, "HEAD"]);

  const settingsFile = join(home, ".config", "aidevops", "settings.json");
  const reposFile = join(home, ".config", "aidevops", "repos.json");
  writeFileSync(settingsFile, JSON.stringify({
    runtime: { opencode: { denied_external_directories: [volLink] } },
  }));
  writeFileSync(reposFile, JSON.stringify({
    worktree_base_dir: worktreeBase,
    initialized_repos: [
      { path: ownRepo, isolate_external_reads: true },
      { path: collidingRepo },
      { path: otherRepo },
    ],
  }));

  const env = { AIDEVOPS_SETTINGS_FILE: settingsFile, AIDEVOPS_REPOS_JSON: reposFile };
  const isolated = editor([{ id: "Build+", permissions: [] }]);
  registerV2ManagedDirectoryPermissions(isolated, env, home, { repositoryDir: worktree });
  const perms = isolated.get("Build+").permissions;
  assert.equal(lastExternalDirectoryEffect(perms, join(volLink, "backup", "x")), "deny");
  assert.equal(lastExternalDirectoryEffect(perms, join(volumes, "backup", "x")), "deny");
  assert.equal(lastExternalDirectoryEffect(perms, join(ownRepo, "README.md")), "allow");
  assert.equal(lastExternalDirectoryEffect(perms, join(otherRepo, "README.md")), "deny");
  assert.equal(perms.some((r) => r.resource === `${worktreeBase}/own-extra-*/**` && r.effect === "deny"), true);

  // Empty env override disables configured denies from settings.json.
  const disabled = editor([{ id: "Build+", permissions: [] }]);
  registerV2ManagedDirectoryPermissions(
    disabled,
    { ...env, AIDEVOPS_OPENCODE_DENIED_EXTERNAL_DIRECTORIES: "" },
    home,
    { repositoryDir: worktree },
  );
  assert.equal(disabled.get("Build+").permissions.some((r) => r.resource === `${volumes}/**`), false);

  // Unsafe roots and malformed settings fail safely without emitting denies.
  const unsafe = editor([{ id: "Build+", permissions: [] }]);
  registerV2ManagedDirectoryPermissions(
    unsafe,
    {
      ...env,
      AIDEVOPS_OPENCODE_DENIED_EXTERNAL_DIRECTORIES: JSON.stringify([
        "/", "~", home, dirname(home), "relative/dir", "/tmp/../etc", "/Volumes/*/bad", 42,
      ]),
    },
    home,
    { repositoryDir: worktree },
  );
  assert.equal(
    unsafe.get("Build+").permissions.some((r) => r.effect === "deny" && !r.resource.includes("own-extra-")),
    false,
  );

  writeFileSync(settingsFile, "{invalid");
  const malformed = editor([{ id: "Build+", permissions: [] }]);
  registerV2ManagedDirectoryPermissions(malformed, env, home, { repositoryDir: worktree });
  assert.equal(malformed.get("Build+").permissions.some((r) => r.resource === `${volumes}/**`), false);
});

test("V2 loads and registers synced custom primary profiles while rejecting symlink escapes (GH#43753)", (t) => {
  const root = realpathSync(mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "v2-custom-primary-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const agentsDir = join(root, "agents");
  const userCustom = join(root, "user-custom");
  const packDir = join(userCustom, "team-pack", "domain-ops");
  const outsideDir = join(root, "outside");
  for (const dir of [agentsDir, packDir, outsideDir]) mkdirSync(dir, { recursive: true });
  symlinkSync(userCustom, join(agentsDir, "custom"));
  writeFileSync(
    join(agentsDir, "subagent-index.toon"),
    "<!--TOON:agents[2]{name,file,purpose,model_tier,triggers}:\nBuild+,build-plus.md,Build,thinking,code\nPR,pr.md,PR,standard,pr\n-->",
  );
  writeFileSync(join(agentsDir, "build-plus.md"), "---\ndescription: Build\nmode: primary\n---\nCore Build");
  writeFileSync(join(agentsDir, "pr.md"), "---\ndescription: PR\nmode: primary\n---\nCore PR");
  writeFileSync(
    join(packDir, "domain-ops.md"),
    "---\ndescription: Domain operations primary\nmode: primary\ntools:\n  read: true\n  bash: false\n---\nDomain Ops Prompt",
  );
  symlinkSync(join(packDir, "domain-ops.md"), join(agentsDir, "domain-ops.md"));
  // Non-primary file in custom/ should be ignored.
  writeFileSync(join(packDir, "helper-sub.md"), "---\ndescription: Sub\nmode: subagent\n---\nSub");
  symlinkSync(join(packDir, "helper-sub.md"), join(agentsDir, "helper-sub.md"));
  // Symlink escaping outside custom/ or draft/ must be rejected.
  writeFileSync(join(outsideDir, "escape.md"), "---\ndescription: Escape\nmode: primary\n---\nEscaped");
  symlinkSync(join(outsideDir, "escape.md"), join(agentsDir, "escape.md"));

  const core = loadV2PrimaryProfiles(agentsDir);
  const custom = loadV2CustomPrimaryProfiles(agentsDir, new Set(core.map((p) => p.name)));
  assert.deepEqual(custom.map((p) => p.name), ["Domain-Ops"]);
  assert.equal(custom[0].description, "Domain operations primary");
  assert.deepEqual(custom[0].denied, [
    { action: "shell", resource: "*", effect: "deny" },
    { action: "bash", resource: "*", effect: "deny" },
  ]);

  const target = editor([{ id: "build", mode: "primary", permissions: [] }]);
  registerV2PrimaryProfiles(target, core, {}, undefined, { settingsFile: join(root, "absent.json") });
  assert.equal(registerV2CustomPrimaryProfiles(target, custom), 1);
  const registered = target.get("Domain-Ops");
  assert.equal(registered.mode, "primary");
  assert.equal(registered.hidden, false);
  assert.deepEqual(registered.permissions, custom[0].denied);
  assert.equal(target.get("Escape"), undefined);
  assert.equal(target.get("Pr"), undefined);
});
