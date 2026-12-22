// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { managedExternalDirectories, registerManagedDirectoryPermissions } from "../config-hook.mjs";
import {
  configuredExternalDirectoryDenies,
  configuredExternalDirectoryDenyRoots,
  configuredExternalDirectoryRepoAllows,
  repoWorktreeName,
  resolveExternalReadIsolation,
} from "../config-safety-guards.mjs";

const tempDirectories = new Set();
function addTempDirectory(path) {
  const normalized = path.replace(/\/+$/, "");
  tempDirectories.add(normalized);
  tempDirectories.add(realpathSync(normalized));
}
addTempDirectory(tmpdir());
if (process.platform === "darwin") {
  const darwinTemp = execFileSync("/usr/bin/getconf", ["DARWIN_USER_TEMP_DIR"], { encoding: "utf8" }).trim();
  addTempDirectory(darwinTemp);
}
const defaultManagedEnvironment = { AIDEVOPS_REPOS_JSON: join(import.meta.filename, "missing.json") };
const managedRules = Object.fromEntries(
  managedExternalDirectories(defaultManagedEnvironment).map((path) => [path, "allow"]),
);
const managedRuleCount = Object.keys(managedRules).length;
const defaultBase = join("~", "Git", "_worktrees");

function fixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "managed-bases-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const registry = join(home, ".config", "aidevops", "repos.json");
  mkdirSync(join(home, ".config", "aidevops"), { recursive: true });
  mkdirSync(join(home, "Git"));
  return { root, home, registry, link: join(home, "Git", "_worktrees") };
}

test("registry and environment precedence replaces stale defaults for every agent", (t) => {
  const { root, home, registry } = fixture(t);
  const volume = join(root, "volume");
  const legacy = join(home, "legacy");
  writeFileSync(registry, JSON.stringify({ worktree_base_dir: volume, worktrees_dir: "~/legacy" }));
  const config = { permission: { external_directory: { [`${defaultBase}/**`]: "allow" } }, agent: { build: {} } };
  registerManagedDirectoryPermissions(config, {}, { home });
  for (const target of [config, config.agent.build]) {
    const rules = target.permission.external_directory;
    assert.equal(rules[`${volume}/**`], "allow");
    assert.equal(rules[`${defaultBase}/**`], undefined);
    assert.equal(rules[legacy], undefined);
  }
  const env = { AIDEVOPS_WORKTREES_DIR: legacy };
  assert.ok(managedExternalDirectories(env, null, home).includes(legacy));
  assert.throws(() => managedExternalDirectories({ AIDEVOPS_WORKTREES_DIR: "/" }), TypeError);
  env.AIDEVOPS_WORKTREE_BASE_DIR = volume;
  assert.ok(!managedExternalDirectories(env, null, home).includes(legacy));
  writeFileSync(registry, JSON.stringify({ worktrees_dir: "~/legacy" }));
  assert.ok(managedExternalDirectories({}, null, home).includes(legacy));
});

test("unsafe registry paths and links never grant access to home or ancestors", (t) => {
  const { root, home, registry, link } = fixture(t);
  const baseline = managedExternalDirectories({}, null, home);
  assert.ok(baseline.includes(defaultBase));
  for (const value of ["/", home, root, "relative", "~/..", `${home}/*`, `${home}/x\n`, 42]) {
    writeFileSync(registry, JSON.stringify({ worktree_base_dir: value }));
    assert.deepEqual(managedExternalDirectories({}, null, home), baseline);
  }
  for (const target of ["/", home, root]) {
    const alias = join(root, `alias-${target.length}`);
    symlinkSync(target, alias);
    writeFileSync(registry, JSON.stringify({ worktree_base_dir: alias }));
    assert.deepEqual(managedExternalDirectories({}, null, home), baseline);
  }
  writeFileSync(registry, "{");
  symlinkSync(home, link);
  assert.ok(!managedExternalDirectories({}, null, home).includes(defaultBase));
});

test("symlinked default applies isolation and prefix denies to both spellings", (t) => {
  const { root, home, link } = fixture(t);
  const volume = join(root, "volume");
  mkdirSync(volume);
  symlinkSync(volume, link);
  const config = {};
  registerManagedDirectoryPermissions(config, {}, { home });
  for (const base of [defaultBase, volume]) {
    assert.equal(config.permission.external_directory[`${base}/**`], "allow");
  }
  const isolation = { worktreeName: "foo", collidingNames: ["foo-bar"] };
  registerManagedDirectoryPermissions(config, {}, { home, isolation });
  const rules = config.permission.external_directory;
  for (const base of [defaultBase, volume]) {
    assert.equal(rules[`${base}/**`], undefined);
    assert.equal(rules[`${base}/foo-*/**`], "allow");
    assert.equal(rules[`${base}/foo-bar-*/**`], "deny");
  }
  assert.equal(registerManagedDirectoryPermissions(config, {}, { home, isolation }), 0);
});

test("uses the configured worktree base instead of hardcoding ~/Git", () => {
  assert.deepEqual(
    managedExternalDirectories({ AIDEVOPS_WORKTREE_BASE_DIR: "/Users/test/Projects/.worktrees/" })
      .filter((path) => path.includes("worktrees")),
    ["/Users/test/Projects/.worktrees", "/Users/test/Projects/.worktrees/**"],
  );
});

test("rejects unsafe configured worktree bases", () => {
  for (const value of ["", "/", "///", "relative/worktrees", "~"]) {
    assert.throws(
      () => managedExternalDirectories({ AIDEVOPS_WORKTREE_BASE_DIR: value }),
      /must be a non-root absolute path/,
    );
  }
});

test("registers the configured worktree base for global and agent permissions", () => {
  const config = {
    permission: { external_directory: { "*": "ask", "~/Git/_worktrees": "allow", "~/Git/_worktrees/**": "allow" } },
    agent: { "Build+": { permission: { external_directory: "ask" } } },
  };
  const env = { AIDEVOPS_WORKTREE_BASE_DIR: "/Users/test/Projects/.worktrees" };

  assert.ok(registerManagedDirectoryPermissions(config, env) > 0);
  for (const target of [config, config.agent["Build+"]]) {
    assert.equal(target.permission.external_directory["/Users/test/Projects/.worktrees"], "allow");
    assert.equal(target.permission.external_directory["/Users/test/Projects/.worktrees/**"], "allow");
    assert.equal(target.permission.external_directory["~/Git/_worktrees"], undefined);
    assert.equal(target.permission.external_directory["~/Git/_worktrees/**"], undefined);
  }
});

test("allows only the current headless prompt attachment directory", () => {
  const promptDir = "/managed-runtime/aidevops-headless-prompt.abc123";
  const rules = managedExternalDirectories({ ...defaultManagedEnvironment, AIDEVOPS_HEADLESS_PROMPT_DIR: `${promptDir}/` });

  assert.ok(rules.includes(promptDir));
  assert.ok(rules.includes(`${promptDir}/**`));
  assert.equal(rules.includes("/managed-runtime"), false);
  assert.equal(rules.includes("/managed-runtime/**"), false);
});

test("ignores unsafe headless prompt attachment directories", () => {
  for (const value of ["", "/", "relative/path", "/tmp/aidevops-*", "/tmp/aidevops\nnext"]) {
    assert.equal(
      managedExternalDirectories({ ...defaultManagedEnvironment, AIDEVOPS_HEADLESS_PROMPT_DIR: value })
        .some((path) => path.includes("aidevops-headless-prompt")),
      false,
    );
  }
});

test("adds narrow managed-directory exceptions after a broad ask rule", () => {
  const config = {
    permission: {
      external_directory: {
        "*": "ask",
        "~/Documents/**": "deny",
      },
    },
  };

  assert.equal(registerManagedDirectoryPermissions(config, defaultManagedEnvironment), managedRuleCount);
  assert.deepEqual(config.permission.external_directory, {
    "*": "ask",
    "~/Documents/**": "deny",
    ...managedRules,
  });
  assert.equal(config.permission.external_directory["~/.config/opencode/agent"], undefined);
  assert.equal(config.permission.external_directory["~/.config/opencode/agent/**"], undefined);
});

test("converts a top-level default without allowing unrelated directories", () => {
  const config = { permission: "ask" };

  assert.equal(registerManagedDirectoryPermissions(config, defaultManagedEnvironment), managedRuleCount);
  assert.equal(config.permission["*"], "ask");
  assert.deepEqual(config.permission.external_directory, {
    "*": "ask",
    ...managedRules,
  });
});

test("leaves an existing global external-directory allow unchanged", () => {
  const config = { permission: { external_directory: "allow", read: "ask" } };

  assert.equal(registerManagedDirectoryPermissions(config, defaultManagedEnvironment), 0);
  assert.deepEqual(config.permission, { external_directory: "allow", read: "ask" });
});

test("is idempotent and keeps managed rules last", () => {
  const config = { permission: { external_directory: { "*": "ask" } } };

  assert.equal(registerManagedDirectoryPermissions(config, defaultManagedEnvironment), managedRuleCount);
  assert.equal(registerManagedDirectoryPermissions(config, defaultManagedEnvironment), 0);
  assert.deepEqual(Object.keys(config.permission.external_directory).slice(-managedRuleCount), Object.keys(managedRules));
});

test("adds managed rules to per-agent permissions that override top-level defaults", () => {
  const config = {
    permission: { external_directory: { "*": "ask" } },
    agent: {
      "Build+": { permission: { external_directory: "ask", bash: "allow" } },
      review: { permission: { read: "allow" } },
    },
  };

  assert.equal(registerManagedDirectoryPermissions(config, defaultManagedEnvironment), managedRuleCount * 3);
  assert.deepEqual(config.agent["Build+"].permission.external_directory, {
    "*": "ask",
    ...managedRules,
  });
  assert.deepEqual(config.agent.review.permission.external_directory, managedRules);
});

// GH#41159: per-repository opt-in narrowing of the worktree-base allow.
function initialCommit(path) {
  execFileSync("git", ["-C", path, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "init"]);
}

test("flag off keeps the whole worktree base allowed", () => {
  for (const flag of [undefined, false, "true"]) {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "aidevops-isolation-")));
    const foo = join(home, "Git", "foo");
    mkdirSync(foo, { recursive: true });
    execFileSync("git", ["init", "-q", foo]);
    const reposFile = join(home, "repos.json");
    writeFileSync(reposFile, JSON.stringify({ initialized_repos: [{ path: foo, isolate_external_reads: flag }] }));
    assert.equal(resolveExternalReadIsolation(foo, { AIDEVOPS_REPOS_JSON: reposFile }, home), null);
    rmSync(home, { recursive: true, force: true });
  }
});

test("flag on narrows the allow to this repo's worktrees and denies prefix collisions", () => {
  const home = realpathSync(mkdtempSync(join(tmpdir(), "aidevops-isolation-")));
  try {
    const foo = join(home, "Git", "foo");
    for (const name of ["foo", "foo-bar", "other"]) {
      mkdirSync(join(home, "Git", name), { recursive: true });
      execFileSync("git", ["init", "-q", join(home, "Git", name)]);
    }
    initialCommit(foo);
    const worktree = join(home, "wt", "foo-feature");
    execFileSync("git", ["-C", foo, "worktree", "add", "-q", "--detach", worktree, "HEAD"]);
    const reposFile = join(home, "repos.json");
    // Home-relative registrations exercise `~` expansion.
    const homeRelative = (name) => `~/${join("Git", name)}`;
    writeFileSync(reposFile, JSON.stringify({
      initialized_repos: [
        { path: homeRelative("foo"), isolate_external_reads: true },
        { path: homeRelative("foo-bar") },
        { path: homeRelative("other") },
      ],
    }));
    const base = join(home, "wt");
    const env = { AIDEVOPS_REPOS_JSON: reposFile, AIDEVOPS_WORKTREE_BASE_DIR: base };

    // Resolved from a linked worktree, as a worker session would be.
    const isolation = resolveExternalReadIsolation(worktree, env, home);
    assert.deepEqual(isolation, { worktreeName: "foo", collidingNames: ["foo-bar"] });

    const config = {
      permission: { external_directory: { "*": "ask", [`${base}/**`]: "allow" } },
      agent: { "Build+": { permission: { external_directory: "ask" } } },
    };
    registerManagedDirectoryPermissions(config, env, { repositoryDir: worktree, home });
    for (const target of [config, config.agent["Build+"]]) {
      const rules = target.permission.external_directory;
      assert.equal(rules[base], undefined);
      assert.equal(rules[`${base}/**`], undefined);
      assert.equal(rules[`${base}/foo-*`], "allow");
      assert.equal(rules[`${base}/foo-*/**`], "allow");
      assert.equal(rules[`${base}/foo-bar-*`], "deny");
      assert.equal(rules[`${base}/foo-bar-*/**`], "deny");
      assert.equal(rules["~/.aidevops/**"], "allow");
      const keys = Object.keys(rules);
      assert.ok(keys.indexOf(`${base}/foo-bar-*/**`) > keys.indexOf(`${base}/foo-*/**`));
      assert.equal(keys.some((key) => key.includes("other")), false);
    }
    // Idempotent on a second pass.
    assert.equal(registerManagedDirectoryPermissions(config, env, { repositoryDir: worktree, home }), 0);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("unregistered or unresolvable repositories keep the default", () => {
  const home = realpathSync(mkdtempSync(join(tmpdir(), "aidevops-isolation-")));
  try {
    const reposFile = join(home, "repos.json");
    writeFileSync(reposFile, JSON.stringify({ initialized_repos: [{ path: join(home, "Git", "foo"), isolate_external_reads: true }] }));
    assert.equal(resolveExternalReadIsolation(home, { AIDEVOPS_REPOS_JSON: reposFile }, home), null);
    assert.equal(resolveExternalReadIsolation(undefined, { AIDEVOPS_REPOS_JSON: reposFile }, home), null);
    assert.equal(resolveExternalReadIsolation(home, { AIDEVOPS_REPOS_JSON: join(home, "missing.json") }, home), null);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("owner-nested clones use the owner-repo worktree name", () => {
  const gitDir = join("/h", "Git");
  assert.equal(repoWorktreeName(join(gitDir, "Example-Org", "Service"), {}, "/h"), "example-org-service");
  assert.equal(repoWorktreeName(join(gitDir, "project"), {}, "/h"), "project");
  assert.equal(repoWorktreeName("/srv/src/a/b/c", { git_parent_dirs: ["/srv/src"] }, "/h"), "c");
});

test("configured external-directory denies normalize wildcards, aliases, and repo exceptions (GH#43530)", (t) => {
  const { root, home, registry } = fixture(t);
  const volumes = join(root, "volumes");
  const alias = join(root, "volumes-alias");
  const repo = join(volumes, "app");
  mkdirSync(repo, { recursive: true });
  symlinkSync(volumes, alias);
  writeFileSync(registry, JSON.stringify({ initialized_repos: [{ path: repo }] }));

  const env = {
    AIDEVOPS_REPOS_JSON: registry,
    AIDEVOPS_OPENCODE_DENIED_EXTERNAL_DIRECTORIES: `${alias}/*, /media/**`,
  };
  const roots = configuredExternalDirectoryDenyRoots(env, home);
  assert.ok(roots.includes(alias));
  assert.ok(roots.includes(volumes));
  assert.ok(roots.includes("/media"));
  const denies = configuredExternalDirectoryDenies(env, home);
  assert.ok(denies.includes(volumes) && denies.includes(`${volumes}/**`));
  assert.ok(denies.includes("/media") && denies.includes("/media/**"));
  const repoAllows = configuredExternalDirectoryRepoAllows(roots, undefined, null, env, home);
  assert.deepEqual(repoAllows, [repo, `${repo}/**`]);
  assert.deepEqual(configuredExternalDirectoryRepoAllows([], repo, null, env, home), []);
});
