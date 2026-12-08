// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import test from "node:test";
import assert from "node:assert/strict";
import {spawn, spawnSync} from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {fileURLToPath} from "node:url";

const testDirectory = path.dirname(fileURLToPath(import.meta.url));
const helper = path.resolve(testDirectory, "../team-interface-buzz-worktree.sh");

// Resolve native Git from the system default PATH (portable to non-FHS hosts).
const nativeGitLookup = spawnSync("/bin/sh", ["-c", "command -p -v git"], {encoding: "utf8"});
const NATIVE_GIT = nativeGitLookup.stdout.trim();
assert.ok(nativeGitLookup.status === 0 && NATIVE_GIT, "Native Git is unavailable on the system PATH");

function run(command, args, options = {}) {
  return spawnSync(command, args, {encoding: "utf8", ...options});
}

function requireSuccess(result, label) {
  assert.equal(result.status, 0, `${label} failed:\n${result.stderr}`);
  return result.stdout.trim();
}

function isLocked(worktree) {
  const gitDir = requireSuccess(
    run(NATIVE_GIT, ["-C", worktree, "rev-parse", "--path-format=absolute", "--git-dir"]),
    "git-dir read",
  );
  return fs.existsSync(path.join(gitDir, "locked"));
}

function fixture() {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "aidevops-buzz-worktree-")));
  const canonical = path.join(root, "project");
  const central = path.join(root, "worktrees");
  const buzzBase = path.join(root, "worktrees-buzz");
  const manager = path.join(root, "worktree-manager.sh");
  fs.mkdirSync(canonical, {mode: 0o700});
  fs.mkdirSync(central, {mode: 0o700});
  requireSuccess(run(NATIVE_GIT, ["-C", canonical, "init", "--quiet", "--initial-branch=main"]), "git init");
  fs.writeFileSync(path.join(canonical, "README.md"), "fixture\n");
  requireSuccess(run(NATIVE_GIT, ["-C", canonical, "add", "README.md"]), "git add");
  requireSuccess(run(NATIVE_GIT, [
    "-C", canonical,
    "-c", "user.name=Fixture",
    "-c", "user.email=fixture@example.invalid",
    "commit", "--quiet", "-m", "fixture",
  ]), "git commit");
  fs.writeFileSync(manager, `#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == "add" ]]
[[ "$PWD" == "${canonical}" ]]
if "${NATIVE_GIT}" -C "${canonical}" show-ref --verify --quiet "refs/heads/$2"; then
  "${NATIVE_GIT}" -C "${canonical}" worktree add -q "$3" "$2"
else
  "${NATIVE_GIT}" -C "${canonical}" worktree add -q -b "$2" "$3" main
fi
`);
  fs.chmodSync(manager, 0o700);
  const reposJson = path.join(root, "repos.json");
  fs.writeFileSync(reposJson, JSON.stringify({initialized_repos: [{path: canonical}]}));
  const environment = {
    ...process.env,
    AIDEVOPS_BUZZ_HOST_SLUG: "test-host",
    AIDEVOPS_BUZZ_WORKTREE_MANAGER: manager,
    AIDEVOPS_WORKTREE_BASE_DIR: central,
    AIDEVOPS_BUZZ_WORKTREE_BASE_DIR: buzzBase,
    AIDEVOPS_REPOS_JSON: reposJson,
  };
  return {root, canonical, central, buzzBase, environment};
}

test("Buzz worktree resolver creates locked agent homes in the Buzz base", () => {
  const {root, canonical, central, buzzBase, environment} = fixture();
  try {
    const resolved = requireSuccess(
      run(helper, ["resolve", canonical, "build-plus"], {env: environment}),
      "canonical project resolution",
    );
    assert.equal(resolved, path.join(buzzBase, "project-buzz-test-host-build-plus"));
    assert.ok(isLocked(resolved), "new agent home must carry a Git worktree lock");
    assert.equal(fs.readdirSync(central).length, 0, "generic worktree base stays untouched");

    // A lost lock is restored on the next resolve.
    requireSuccess(run(NATIVE_GIT, ["-C", canonical, "worktree", "unlock", resolved]), "unlock");
    requireSuccess(run(helper, ["resolve", canonical, "build-plus"], {env: environment}), "re-resolve");
    assert.ok(isLocked(resolved), "re-resolve restores the lock");

    const status = run(helper, ["status"], {env: environment});
    assert.equal(status.status, 0, status.stdout + status.stderr);
    assert.match(status.stdout, /^ok .*project-buzz-test-host-build-plus \[buzz\/test-host\/build-plus\] locked/m);

    fs.mkdirSync(path.join(buzzBase, "stray"));
    const orphan = run(helper, ["status"], {env: environment});
    assert.equal(orphan.status, 1);
    assert.match(orphan.stdout, /^attention .*stray \[unregistered\] orphan-directory/m);
  } finally {
    fs.rmSync(root, {recursive: true, force: true});
  }
});

test("Buzz worktree resolver reuses, relocks and migrates legacy agent homes", () => {
  const {root, canonical, central, buzzBase, environment} = fixture();
  const legacy = path.join(central, "project-buzz-test-host-aidevops");
  try {
    requireSuccess(
      run(NATIVE_GIT, ["-C", canonical, "worktree", "add", "-q", "-b", "buzz/test-host/aidevops", legacy, "main"]),
      "legacy worktree",
    );
    const status = run(helper, ["status"], {env: environment});
    assert.equal(status.status, 1);
    assert.match(status.stdout, /^attention .*project-buzz-test-host-aidevops .*legacy-location.* unlocked/m);

    const maintained = run(helper, ["maintain"], {env: environment});
    assert.equal(maintained.status, 1, "legacy location still needs attention");
    assert.ok(isLocked(legacy), "maintain relocks agent homes");

    const reused = requireSuccess(
      run(helper, ["resolve", canonical, "aidevops"], {env: environment}),
      "legacy reuse",
    );
    assert.equal(reused, legacy);

    const migrated = run(helper, ["maintain", "--migrate"], {env: environment, cwd: root});
    assert.equal(migrated.status, 0, migrated.stdout + migrated.stderr);
    const target = path.join(buzzBase, "project-buzz-test-host-aidevops");
    assert.ok(fs.existsSync(target) && !fs.existsSync(legacy));
    assert.ok(isLocked(target), "migrated home stays locked");
  } finally {
    fs.rmSync(root, {recursive: true, force: true});
  }
});

test("Buzz worktree resolver binds canonical projects per host-qualified agent", () => {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "aidevops-buzz-worktree-")));
  const canonical = path.join(root, "project");
  const central = path.join(root, "worktrees");
  const manager = path.join(root, "worktree-manager.sh");
  fs.mkdirSync(canonical, {mode: 0o700});
  fs.mkdirSync(central, {mode: 0o700});
  requireSuccess(run(NATIVE_GIT, ["-C", canonical, "init", "--quiet", "--initial-branch=main"]), "git init");
  fs.writeFileSync(path.join(canonical, "README.md"), "fixture\n");
  requireSuccess(run(NATIVE_GIT, ["-C", canonical, "add", "README.md"]), "git add");
  requireSuccess(run(NATIVE_GIT, [
    "-C", canonical,
    "-c", "user.name=Fixture",
    "-c", "user.email=fixture@example.invalid",
    "commit", "--quiet", "-m", "fixture",
  ]), "git commit");
  fs.writeFileSync(manager, `#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == "add" ]]
[[ "$PWD" == "${canonical}" ]]
if "${NATIVE_GIT}" -C "${canonical}" show-ref --verify --quiet "refs/heads/$2"; then
  "${NATIVE_GIT}" -C "${canonical}" worktree add -q "$3" "$2"
else
  "${NATIVE_GIT}" -C "${canonical}" worktree add -q -b "$2" "$3" main
fi
`);
  fs.chmodSync(manager, 0o700);
  const environment = {
    ...process.env,
    AIDEVOPS_BUZZ_HOST_SLUG: "test-host",
    AIDEVOPS_BUZZ_WORKTREE_MANAGER: manager,
    AIDEVOPS_WORKTREE_BASE_DIR: central,
    AIDEVOPS_BUZZ_WORKTREE_BASE_DIR: central,
  };
  try {
    const resolved = requireSuccess(
      run(helper, ["resolve", canonical, "build-plus"], {env: environment}),
      "canonical project resolution",
    );
    assert.equal(resolved, path.join(central, "project-buzz-test-host-build-plus"));
    assert.equal(
      requireSuccess(run(NATIVE_GIT, ["-C", resolved, "branch", "--show-current"]), "branch read"),
      "buzz/test-host/build-plus",
    );
    const reused = requireSuccess(
      run(helper, ["resolve", canonical, "build-plus"], {env: environment}),
      "existing worktree resolution",
    );
    assert.equal(reused, resolved);
    const linked = requireSuccess(
      run(helper, ["resolve", resolved, "build-plus"], {env: environment}),
      "explicit linked worktree resolution",
    );
    assert.equal(linked, resolved);

    const invalid = run(helper, ["resolve", canonical, "../escape"], {env: environment});
    assert.notEqual(invalid.status, 0);
    assert.match(invalid.stderr, /agent slug is invalid/);

    const secondAgent = requireSuccess(
      run(helper, ["resolve", canonical, "aidevops"], {
        cwd: root,
        env: environment,
      }),
      "non-repository caller resolution",
    );
    assert.equal(secondAgent, path.join(central, "project-buzz-test-host-aidevops"));
  } finally {
    fs.rmSync(root, {recursive: true, force: true});
  }
});

test("Buzz worktree status flags sealed homes and release unlocks and retires them (GH#42082)", async () => {
  const {root, canonical, central, buzzBase, environment} = fixture();
  const stateDir = path.join(root, "lifecycle-state");
  const archiveRoot = path.join(root, "archives");
  const reposJson = path.join(root, "repos.json");
  const workerLifecycleDir = path.resolve(testDirectory, "../../worker-lifecycle");
  const registryScript = path.join(workerLifecycleDir, "worker-registry.py");
  fs.writeFileSync(reposJson, JSON.stringify({
    initialized_repos: [{path: canonical, slug: "fixture/project"}],
  }));
  const env = {
    ...environment,
    AIDEVOPS_REPOS_JSON: reposJson,
    AIDEVOPS_LIFECYCLE_STATE_DIR: stateDir,
    AIDEVOPS_WORKTREE_ARCHIVE_ROOT: archiveRoot,
    AIDEVOPS_LIFECYCLE_DISABLED: "0",
  };
  try {
    const resolved = requireSuccess(
      run(helper, ["resolve", canonical, "build-plus"], {env}),
      "initial buzz home resolve",
    );
    assert.ok(isLocked(resolved), "buzz home is locked");

    // Create a non-Buzz linked worktree to verify release refuses non-Buzz paths.
    const ordinary = path.join(central, "project-feature-ordinary");
    requireSuccess(
      run(NATIVE_GIT, ["-C", canonical, "worktree", "add", "-q", "-b", "feature/ordinary", ordinary, "main"]),
      "ordinary worktree",
    );
    requireSuccess(run(NATIVE_GIT, ["-C", canonical, "worktree", "lock", ordinary]), "lock ordinary");
    const refuseOrdinary = run(helper, ["release", ordinary], {env, cwd: root});
    assert.notEqual(refuseOrdinary.status, 0);
    assert.match(refuseOrdinary.stderr, /refusing to release non-Buzz worktree/);
    assert.ok(isLocked(ordinary), "non-Buzz worktree stays locked");

    // Enroll and seal the Buzz home in the isolated registry, keeping one local commit on its branch.
    fs.writeFileSync(path.join(resolved, "agent-note.txt"), "keep on branch\n");
    requireSuccess(run(NATIVE_GIT, ["-C", resolved, "add", "agent-note.txt"]), "git add");
    requireSuccess(run(NATIVE_GIT, [
      "-C", resolved, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
      "commit", "--quiet", "-m", "agent wip commit",
    ]), "git commit");
    requireSuccess(run("python3", [
      "-E", "-s", "-B", "-c",
      "import os, sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); " +
      "from worker_lifecycle.launch import initialize_or_open; " +
      "from worker_lifecycle.session import admit_session; " +
      "store = initialize_or_open(Path(sys.argv[2])); " +
      "admit_session(store, Path(sys.argv[3]), os.getpid(), 'buzz-turn')",
      workerLifecycleDir, stateDir, resolved,
    ], {env}), "admit ended run");
    const prepared = JSON.parse(requireSuccess(run("python3", [
      "-E", "-s", "-B", registryScript, "--state-dir", stateDir,
      "prepare-cleanup", "--path", resolved,
    ], {env}), "seal generation"));
    assert.equal(prepared.admission, "closed");

    // Status surfaces the sealed lifecycle state as attention.
    const sealedStatus = run(helper, ["status"], {env, cwd: root});
    assert.equal(sealedStatus.status, 1);
    assert.match(sealedStatus.stdout, /^attention .*project-buzz-test-host-build-plus .*sealed\(run aidevops buzz worktrees release/m);

    // Release refuses while a live process has cwd inside the Buzz home and keeps the lock.
    const holder = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {cwd: resolved});
    try {
      await new Promise((r) => setTimeout(r, 150));
      const busyRelease = run(helper, ["release", resolved], {env, cwd: root});
      assert.notEqual(busyRelease.status, 0);
      assert.match(busyRelease.stderr, /Buzz agent worktree is in use/);
      assert.ok(isLocked(resolved), "busy home stays locked");
    } finally {
      holder.kill("SIGKILL");
      await new Promise((r) => holder.once("exit", r));
    }

    // With no process holding it, release unlocks, archives, retires, and preserves the branch.
    const released = run(helper, ["release", resolved], {env, cwd: root});
    assert.equal(released.status, 0, released.stdout + released.stderr);
    assert.match(released.stdout, /Released Buzz agent worktree:/);
    assert.ok(!fs.existsSync(resolved), "sealed buzz tree removed");

    // Next resolve recreates a fresh eligible worktree on the preserved branch with its commit intact.
    const recreated = requireSuccess(
      run(helper, ["resolve", canonical, "build-plus"], {env, cwd: root}),
      "recreate after release",
    );
    assert.equal(recreated, resolved);
    assert.ok(isLocked(recreated), "recreated home is locked");
    assert.equal(fs.readFileSync(path.join(recreated, "agent-note.txt"), "utf8"), "keep on branch\n");
    const reuse = JSON.parse(requireSuccess(run("python3", [
      "-E", "-s", "-B", registryScript, "--state-dir", stateDir,
      "reuse-status", "--path", recreated,
    ], {env}), "reuse-status after recreate"));
    assert.equal(reuse.reuse, "eligible");
  } finally {
    fs.rmSync(root, {recursive: true, force: true});
  }
});

test("Buzz worktree resolver prunes a locked missing prunable entry before recreating (GH#42087)", () => {
  const {root, canonical, buzzBase, environment} = fixture();
  const reusableManager = path.join(root, "reusable-worktree-manager.sh");
  fs.writeFileSync(reusableManager, `#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == "add" ]]
if "${NATIVE_GIT}" -C "${canonical}" show-ref --verify --quiet "refs/heads/$2"; then
  "${NATIVE_GIT}" -C "${canonical}" worktree add -q "$3" "$2"
else
  "${NATIVE_GIT}" -C "${canonical}" worktree add -q -b "$2" "$3" main
fi
`);
  fs.chmodSync(reusableManager, 0o700);
  const env = {...environment, AIDEVOPS_BUZZ_WORKTREE_MANAGER: reusableManager};
  try {
    const first = requireSuccess(
      run(helper, ["resolve", canonical, "build-plus"], {env}),
      "initial build-plus worktree",
    );
    const other = requireSuccess(
      run(helper, ["resolve", canonical, "aidevops"], {env}),
      "initial aidevops worktree",
    );
    assert.ok(isLocked(first));
    assert.ok(isLocked(other));

    // Delete build-plus directory on disk while Git still holds its locked registration.
    fs.rmSync(first, {recursive: true, force: true});
    const listBefore = requireSuccess(
      run(NATIVE_GIT, ["-C", canonical, "worktree", "list", "--porcelain"]),
      "worktree list before recovery",
    );
    assert.match(listBefore, /branch refs\/heads\/buzz\/test-host\/build-plus/);
    assert.match(listBefore, /locked/);

    const recreated = requireSuccess(
      run(helper, ["resolve", canonical, "build-plus"], {env}),
      "recreate after missing locked prunable entry",
    );
    assert.equal(recreated, path.join(buzzBase, "project-buzz-test-host-build-plus"));
    assert.ok(fs.existsSync(recreated));
    assert.ok(isLocked(recreated), "recreated home must be locked again");
    assert.ok(isLocked(other), "unrelated live locked home must remain locked");
  } finally {
    fs.rmSync(root, {recursive: true, force: true});
  }
});
