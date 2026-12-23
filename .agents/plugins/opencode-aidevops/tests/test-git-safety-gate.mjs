// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  mkdtempSync,
  mkdirSync,
  readdirSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, sep } from "node:path";
import { fileURLToPath } from "node:url";
import test, { after } from "node:test";
import {
  bindActiveScriptsDir,
  checkArgvSafetyGate,
  checkCanonicalGitSafetyGate,
  checkCanonicalWriteSafetyGate,
  checkCommandSafetyGate,
  isDirectFileMutationTool,
} from "../quality-hooks-git-safety.mjs";
import { validateBashWorkingDirectory } from "../quality-hooks-workdir.mjs";
import { SIBLING_WORKTREE_MESSAGE } from "../worker-write-fence.mjs";
import { createQualityHooks } from "../quality-hooks.mjs";
import { processStartIdentity } from "../process-start-identity.mjs";
import { resolveTrustedExecutable } from "../../../scripts/trusted-executable.mjs";

// GH#35139: the worker write fence reads the ambient headless environment.
// Run the suite as an interactive session; the fence test opts back in.
for (const key of ["FULL_LOOP_HEADLESS", "AIDEVOPS_HEADLESS", "OPENCODE_HEADLESS", "GITHUB_ACTIONS", "WORKER_WORKTREE_PATH"]) {
  delete process.env[key];
}

const here = dirname(fileURLToPath(import.meta.url));
const scriptsDir = join(here, "..", "..", "..", "scripts");
// Resolve before fixtures change PATH, without selecting caller-owned wrappers.
const realGit = resolveTrustedExecutable("git");

// Ownership checks must never initialize or modify the developer's registry.
const lifecycleRoot = realpathSync(mkdtempSync(join(tmpdir(), "git-gate-lifecycle-")));
const lifecycleKeys = ["AIDEVOPS_LIFECYCLE_STATE_DIR", "AIDEVOPS_PRIVATE_WORKLOAD", "AIDEVOPS_LIFECYCLE_DISABLED",
  "OPENCODE_PID", "OPENCODE_PID_START_IDENTITY", "OPENCODE_SESSION_ID"];
const lifecycleEnvironment = Object.fromEntries(lifecycleKeys.map((key) => [key, process.env[key]]));
for (const key of lifecycleKeys) delete process.env[key];
process.env.AIDEVOPS_LIFECYCLE_STATE_DIR = join(lifecycleRoot, "state");
// Model the runtime's session-bound native generation proof, not a self fallback.
process.env.OPENCODE_PID = String(process.pid);
process.env.OPENCODE_PID_START_IDENTITY = processStartIdentity(process.pid);
process.env.OPENCODE_SESSION_ID = "fixture-owner";
after(() => {
  for (const key of lifecycleKeys) {
    if (lifecycleEnvironment[key] === undefined) delete process.env[key];
    else process.env[key] = lifecycleEnvironment[key];
  }
  rmSync(lifecycleRoot, { recursive: true, force: true });
});

test("trusted JS and Python discovery preserve explicit PATH and symlink/.. components", () => {
  for (const name of ["git", "python3"]) {
    for (const searchPath of ["/bin/../bin", "/usr/bin", "", "relative"]) {
      const expected = execFileSync("python3", [
        "-c",
        "import sys; sys.path.insert(0, sys.argv[1]); from trusted_executable import trusted_executable; print(trusted_executable(sys.argv[3], sys.argv[2]) or '/nonexistent/aidevops-untrusted-' + sys.argv[3])",
        scriptsDir, searchPath, name,
      ], { encoding: "utf8" }).trim();
      assert.equal(resolveTrustedExecutable(name, searchPath), expected);
    }
  }
});

function setupRepo({ managed = true } = {}) {
  const root = mkdtempSync(join(tmpdir(), "aidevops-git-gate-"));
  const repo = join(root, "repo");
  const linked = join(root, "linked");
  mkdirSync(repo);
  execFileSync(realGit, ["init", "-q", "-b", "main"], { cwd: repo });
  execFileSync(realGit, ["config", "user.name", "Test"], { cwd: repo });
  execFileSync(realGit, ["config", "user.email", "test@example.invalid"], { cwd: repo });
  execFileSync(realGit, ["config", "commit.gpgsign", "false"], { cwd: repo });
  if (managed) {
    writeFileSync(join(repo, ".aidevops.json"), "{}\n");
  }
  writeFileSync(join(repo, "README.md"), "seed\n");
  execFileSync(realGit, ["add", "README.md"], { cwd: repo });
  execFileSync(realGit, ["commit", "-q", "-m", "seed"], { cwd: repo });
  execFileSync(realGit, ["worktree", "add", "-q", "-b", "feature/test", linked], { cwd: repo });
  return { root, repo, linked };
}

// GH#32849 exempts unregistered temp marker repositories from the canonical
// Git guard, so fixtures asserting a canonical block must be registered.
function registerRepo(root, repo) {
  const reposFile = join(root, "repos.json");
  writeFileSync(reposFile, `${JSON.stringify({ initialized_repos: [{ path: repo }] })}\n`);
  const previous = process.env.AIDEVOPS_REPOS_FILE;
  process.env.AIDEVOPS_REPOS_FILE = reposFile;
  return () => {
    if (previous === undefined) delete process.env.AIDEVOPS_REPOS_FILE;
    else process.env.AIDEVOPS_REPOS_FILE = previous;
  };
}

test("Bash and bounded operations require controlled worktree creation", async () => {
  const { root, linked } = setupRepo();
  try {
    const hooks = createQualityHooks({ scriptsDir, logsDir: root, repositoryDir: linked });
    const reason = /git\.worktree-controlled-creation-required.*worktree-helper\.sh add.*aidevops worktree add/s;
    for (const command of [
      "git worktree add ../example",
      "git -C . worktree add -b feature/example ../example",
      "worktree-helper.sh add feature/example; git worktree add ../other",
    ]) {
      await assert.rejects(
        () => hooks.toolExecuteBefore({ tool: "bash" }, { args: { command, workdir: linked } }),
        reason,
      );
    }
    // Exercise the bounded-operation argv gate without requiring a live owner
    // admission in this suite's deliberately uninitialized lifecycle registry.
    for (const worker of [false, true]) {
      assert.throws(
        () => checkArgvSafetyGate(["git", "-C", linked, "worktree", "add", "../example"], scriptsDir, linked, { worker }),
        reason,
      );
      assert.doesNotThrow(() => checkArgvSafetyGate(["worktree-helper.sh", "add", "feature/example"], scriptsDir, linked, { worker }));
    }
    for (const command of ["git worktree list --porcelain", "worktree-helper.sh add feature/example", "aidevops worktree add feature/example"]) {
      assert.doesNotThrow(() => checkCommandSafetyGate(command, scriptsDir, linked));
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("classifies built-in and namespaced direct file mutation tools", () => {
  for (const tool of ["Write", "write_file", "edit", "edit_file", "write", "functions.apply_patch", "namespace/Edit", "tools::apply-patch"]) {
    assert.equal(isDirectFileMutationTool(tool), true, tool);
  }
  for (const tool of ["Bash", "read", "functions.read", "glob"]) {
    assert.equal(isDirectFileMutationTool(tool), false, tool);
  }
});

test("validates Bash workdirs without rewriting valid external paths", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-bash-workdir-"));
  const directory = join(root, "directory");
  const directoryAlias = join(root, "directory-alias");
  const regularFile = join(root, "regular-file");
  const brokenAlias = join(root, "broken-alias");
  const missing = join(root, "missing");
  mkdirSync(directory);
  symlinkSync(directory, directoryAlias, "dir");
  writeFileSync(regularFile, "not a directory\n");
  symlinkSync(missing, brokenAlias, "dir");
  try {
    assert.equal(validateBashWorkingDirectory(directory), undefined);
    assert.equal(validateBashWorkingDirectory(directoryAlias), undefined);
    assert.throws(() => validateBashWorkingDirectory(missing), /workdir does not exist/);
    assert.throws(() => validateBashWorkingDirectory(brokenAlias), /workdir is a broken symlink/);
    assert.throws(() => validateBashWorkingDirectory(regularFile), /workdir is not a directory/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("blocks an invalid Bash workdir before command policy execution", async () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-bash-workdir-order-"));
  try {
    const hooks = createQualityHooks({
      scriptsDir: join(root, "missing-scripts"),
      logsDir: root,
      repositoryDir: root,
    });
    for (const args of [
      { command: "pwd", workdir: join(root, "missing-workdir") },
      { command: "pwd", cwd: join(root, "missing-cwd") },
    ]) {
      await assert.rejects(
        () => hooks.toolExecuteBefore({ tool: "Bash" }, { args }),
        /Bash workdir does not exist/,
      );
    }
    for (const args of [
      { command: "pwd", workdir: "" },
      { command: "pwd", cwd: " " },
    ]) {
      await assert.rejects(
        () => hooks.toolExecuteBefore({ tool: "Bash" }, { args }),
        /Bash workdir must be a non-empty path/,
      );
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("preserves valid Bash workdir inputs and the implicit fallback", async () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-bash-workdir-valid-"));
  const originalCwd = process.cwd();
  const directoryAlias = join(root, "directory-alias");
  symlinkSync(root, directoryAlias, "dir");
  try {
    process.chdir(root);
    const hooks = createQualityHooks({ scriptsDir, logsDir: root, repositoryDir: root });
    for (const args of [
      { command: "pwd", workdir: root },
      { command: "pwd", cwd: directoryAlias },
      { command: "pwd" },
    ]) {
      const output = { args: { ...args } };
      await assert.doesNotReject(() => hooks.toolExecuteBefore({ tool: "Bash", sessionID: "fixture-owner" }, output));
      assert.deepEqual(output.args, args);
    }
  } finally {
    process.chdir(originalCwd);
    rmSync(root, { recursive: true, force: true });
  }
});

test("classifies every apply-patch target instead of trusting linked cwd", () => {
  const { root, repo, linked } = setupRepo();
  try {
    const linkedPatch = "*** Begin Patch\n*** Add File: linked-only.md\n+safe\n*** End Patch\n";
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, linked, linkedPatch),
    );
    const absoluteLinkedPatch = `*** Begin Patch\n*** Add File: ${join(linked, "absolute-linked.md")}\n+safe\n*** End Patch\n`;
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, repo, absoluteLinkedPatch),
      "an absolute linked-worktree target must not inherit the canonical workspace classification",
    );
    const canonicalPatch = `*** Begin Patch\n*** Update File: ${join(repo, "README.md")}\n@@\n-seed\n+unsafe\n*** End Patch\n`;
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, linked, canonicalPatch),
      /canonical write policy.*read-only session mirrors/,
    );
    const traversalPatch = `*** Begin Patch\n*** Update File: ${join(linked, "..", "repo", "README.md")}\n@@\n-seed\n+unsafe\n*** End Patch\n`;
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, repo, traversalPatch),
      /canonical write policy.*read-only session mirrors/,
    );
    symlinkSync(repo, join(linked, "canonical-link"));
    const symlinkPatch = `*** Begin Patch\n*** Update File: ${join(linked, "canonical-link", "README.md")}\n@@\n-seed\n+unsafe\n*** End Patch\n`;
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, repo, symlinkPatch),
      /canonical write policy.*read-only session mirrors/,
    );
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, linked, ""),
      /targets could not be classified/,
    );
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, linked, { invalid: true }),
      /targets could not be classified/,
    );

    const outsideTarget = join(root, "aidevops-issue-body.md");
    const outsidePatch = `*** Begin Patch\n*** Add File: ${outsideTarget}\n+safe\n*** End Patch\n`;
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, repo, outsidePatch),
    );
    const mixedPatch = `*** Begin Patch\n*** Add File: ${outsideTarget}\n+safe\n*** Update File: ${join(repo, "README.md")}\n@@\n-seed\n+unsafe\n*** End Patch\n`;
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, repo, mixedPatch),
      /canonical write policy.*read-only session mirrors/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("uses the plugin repository directory when mutation tools omit workdir", async () => {
  const { root, repo, linked } = setupRepo();
  try {
    const hooks = createQualityHooks({ scriptsDir, logsDir: root, repositoryDir: repo });
    const linkedPatch = `*** Begin Patch\n*** Add File: ${join(linked, "plugin-context.md")}\n+safe\n*** End Patch\n`;
    await assert.doesNotReject(
      () => hooks.toolExecuteBefore(
        { tool: "functions.apply_patch", sessionID: "fixture-owner" },
        { args: { patchText: linkedPatch } },
      ),
      "the plugin project directory must establish same-repository linked-worktree identity",
    );

    // SIGKILL: a supervisor wedged in exit never runs its SIGTERM handler, so
    // the default kill signal would leave this synchronous call blocked.
    // GH#40309: operation IDs are same-user ownership markers; a fixed ID let a
    // concurrent run of this test adopt and SIGKILL this command as its own.
    const runOperation = (label) => execFileSync(process.execPath, [
      join(here, "..", "bounded-operation-supervisor.mjs"),
    ], {
      cwd: linked, detached: true, encoding: "utf8", timeout: 10000, killSignal: "SIGKILL",
      input: JSON.stringify({ operationID: `${label}-${randomUUID()}`, command: [process.execPath, "-e", "process.stdout.write('operation-executed')"] }),
    }).trim();
    assert.equal(runOperation("fixture-operation"), "operation-executed");

    const preparation = JSON.parse(execFileSync("python3", [
      "-E", "-s", "-B", join(scriptsDir, "..", "worker-lifecycle", "worker-registry.py"),
      "--state-dir", process.env.AIDEVOPS_LIFECYCLE_STATE_DIR,
      "prepare-cleanup", "--path", realpathSync(linked),
    ], { encoding: "utf8" }));
    assert.equal(preparation.status, "waiting-for-runs");
    assert.equal(preparation.registered_runs, 2);
    assert.equal(preparation.unfinished_runs, 1);
    assert.equal(preparation.admission, "open");
    // Explicit shutdown is distinct from cleanup's conditional quiescent close.
    execFileSync("python3", ["-E", "-s", "-B", "-c", [
      "import sys, uuid",
      "from pathlib import Path",
      "sys.path.insert(0, sys.argv[1])",
      "from worker_lifecycle.storage import LifecycleRegistry",
      "from worker_lifecycle.admission import AdmissionRegistry",
      "AdmissionRegistry(LifecycleRegistry(Path(sys.argv[2]))).close_generation(str(uuid.uuid4()), sys.argv[3])",
    ].join("\n"), join(scriptsDir, "..", "worker-lifecycle"),
    process.env.AIDEVOPS_LIFECYCLE_STATE_DIR, preparation.generation_id]);
    assert.throws(() => runOperation("closed-operation"), (error) =>
      error.status === 75 && !String(error.stdout).includes("operation-executed"));
    await assert.rejects(() => hooks.toolExecuteBefore(
      { tool: "functions.apply_patch", sessionID: "different-owner" },
      { args: { patchText: linkedPatch } },
    ), /lifecycle owner admission/);
    await assert.doesNotReject(() => hooks.toolExecuteBefore(
      { tool: "functions.apply_patch", sessionID: "fixture-owner" },
      { args: { patchText: linkedPatch } },
    ));

    // Read-only inspection of another tree admits no owner (GH#37022), so a closed
    // generation does not refuse it and the inspector cannot block retirement;
    // writes, config overrides and output-writing flags still require admission.
    const refused = /lifecycle owner admission/;
    for (const [command, otherSession] of [
      [`git -C "${linked}" add README.md`, refused],
      [`git -C "${linked}" -C . add README.md`, refused],
      [`git -c core.fsmonitor=x -C "${linked}" status`, refused],
      [`git -C "${linked}" log --output=out.txt`, refused],
      [`git -C "${linked}" branch --list --set-upstream-to=x`, refused],
      [`git -C "${linked}" status`, /^admitted$/],
      [`git -C "${linked}" worktree list`, /^admitted$/],
      [`git -C "${linked}" branch --list`, /^admitted$/],
      [`git --no-pager -C "${linked}" log -1`, /^admitted$/],
    ]) {
      const outcome = (sessionID) => hooks.toolExecuteBefore(
        { tool: "bash", sessionID },
        { args: { workdir: repo, command } },
      ).then(() => "admitted", String);
      assert.match(await outcome("different-owner"), otherSession, command);
      assert.equal(await outcome("fixture-owner"), "admitted", command);
    }
    await assert.rejects(() => hooks.toolExecuteBefore(
      { tool: "bash", sessionID: "fixture-owner" },
      { args: { workdir: repo, command: `cd "${linked}" && git status` } },
    ), /directory-changing shell builtins are unsupported/);
    await assert.rejects(() => hooks.toolExecuteBefore(
      { tool: "aidevops_bounded_operation", sessionID: "different-owner" },
      { args: { action: "start", cwd: repo, command: [realGit, "-C", linked, "add", "README.md"] } },
    ), /lifecycle owner admission/);

    // An exec-based Claude hook observes this same native runtime parent.
    const claudeHook = (sessionID) => execFileSync("sh", [
      "-c", 'exec "$1" "$2"', "hook",
      resolveTrustedExecutable("python3"), join(scriptsDir, "..", "hooks", "git_safety_guard.py"),
    ], {
      cwd: linked, encoding: "utf8",
      input: JSON.stringify({ session_id: sessionID, tool_name: "Write", tool_input: { file_path: join(linked, "result.md") } }),
    }).trim();
    assert.equal(claudeHook("fixture-owner"), "");
    assert.equal(JSON.parse(claudeHook("different-owner")).hookSpecificOutput.permissionDecision, "deny");

    const canonicalPatch = "*** Begin Patch\n*** Update File: README.md\n@@\n-seed\n+unsafe\n*** End Patch\n";
    await assert.rejects(
      () => hooks.toolExecuteBefore(
        { tool: "functions.apply_patch" },
        { args: { patchText: canonicalPatch } },
      ),
      /canonical write policy.*read-only session mirrors/,
      "relative mutation targets must resolve from the plugin project directory",
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("admits tools without an inherited runtime identity (GH#36430)", async () => {
  // The OpenCode server exports no OPENCODE_PID/OPENCODE_PID_START_IDENTITY and
  // its session never equals an inherited OPENCODE_SESSION_ID.
  const runtimeKeys = ["OPENCODE_PID", "OPENCODE_PID_START_IDENTITY", "OPENCODE_SESSION_ID"];
  const saved = runtimeKeys.map((key) => process.env[key]);
  for (const key of runtimeKeys) delete process.env[key];
  const { root, repo, linked } = setupRepo();
  const helper = join(scriptsDir, "worker-lifecycle-session-helper.py");
  const runHelper = (args, env = process.env) => {
    try {
      return JSON.parse(execFileSync("python3", ["-E", "-s", "-B", helper, ...args], { encoding: "utf8", env }));
    } catch (error) {
      return JSON.parse(error.stdout);
    }
  };
  try {
    const hooks = createQualityHooks({ scriptsDir, logsDir: root, repositoryDir: repo });
    const session = { tool: "bash", sessionID: "ses_unbound_runtime" };
    // Non-linked targets need no runtime owner: outside Git and canonical.
    await assert.doesNotReject(() => hooks.toolExecuteBefore(session, { args: { workdir: root, command: "pwd" } }));
    await assert.doesNotReject(() => hooks.toolExecuteBefore(session, { args: { workdir: repo, command: "git status --short" } }));
    // Linked targets are owned by the runtime process that loaded the plugin.
    await assert.doesNotReject(() => hooks.toolExecuteBefore(session, { args: { workdir: linked, command: "git status --short" } }));
    const preparation = JSON.parse(execFileSync("python3", [
      "-E", "-s", "-B", join(scriptsDir, "..", "worker-lifecycle", "worker-registry.py"),
      "--state-dir", process.env.AIDEVOPS_LIFECYCLE_STATE_DIR,
      "prepare-cleanup", "--path", realpathSync(linked),
    ], { encoding: "utf8" }));
    assert.equal(preparation.registered_runs, 1);

    // An empty PID no longer aborts argument parsing before classification.
    assert.equal(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x"]).status, "not-applicable");
    assert.equal(runHelper(["--cwd", realpathSync(repo), "--runtime-pid", "", "--session-id", "x"]).status, "not-applicable");
    assert.deepEqual(runHelper(["--cwd", realpathSync(linked), "--runtime-pid", "", "--session-id", "x"]),
      { status: "unavailable", reason: "runtime-owner-unresolved" });
    // The shell expands `git -C ~/repo`; admission resolves the same target.
    // Write verbs: read-only inspection targets are not resolved (GH#37022).
    const home = { ...process.env, HOME: realpathSync(root) };
    assert.equal(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x",
      "--command", "git -C ~/repo commit -m x"], home).status, "not-applicable");
    assert.deepEqual(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x",
      "--command", "git -C ~/missing commit -m x"], home), { status: "unavailable", reason: "git-target-unavailable" });
    // GH#42167: `git -C <empty/new dir> init` outside linked worktrees is not-applicable,
    // while `git -C <linked>/sub init` still requires linked-worktree owner admission.
    const emptyInitDir = join(root, "empty-init-dir");
    mkdirSync(emptyInitDir, { recursive: true });
    assert.equal(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x",
      "--command", `git -C "${realpathSync(emptyInitDir)}" init -qb main`], home).status, "not-applicable");
    assert.equal(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x",
      "--command", "git -C ~/new-init-dir init -qb main"], home).status, "not-applicable");
    assert.deepEqual(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x",
      "--command", `git -C "${join(realpathSync(linked), "nested-init")}" init -qb main`], home),
      { status: "unavailable", reason: "runtime-owner-unresolved" });
    assert.equal(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x",
      "--command", `git -C "${realpathSync(linked)}" status`]).status, "not-applicable");
    // Quoted tildes, exec argv and `--git-dir=~/x` reach Git literally; admission must not expand them.
    const literal = { status: "unavailable", reason: "git-target-unavailable" };
    for (const declared of [
      ["--command", "git -C '~/repo' commit -m x"],
      ["--command", 'git -C "~/repo" commit -m x'],
      ["--argv-json", JSON.stringify(["git", "-C", "~/repo", "commit", "-m", "x"])],
      ["--command", "git --git-dir=~/repo/.git commit -m x"],
    ]) {
      assert.deepEqual(runHelper(["--cwd", realpathSync(root), "--runtime-pid", "", "--session-id", "x",
        ...declared], home), literal, declared.join(" "));
    }
  } finally {
    runtimeKeys.forEach((key, index) => {
      if (saved[index] === undefined) delete process.env[key];
      else process.env[key] = saved[index];
    });
    rmSync(root, { recursive: true, force: true });
  }
});

test("uses an explicit linked-worktree context without weakening canonical or escape denials", async () => {
  const { root, repo, linked } = setupRepo();
  try {
    const hooks = createQualityHooks({ scriptsDir, logsDir: root, repositoryDir: root });
    const linkedPatch = `*** Begin Patch\n*** Add File: ${join(linked, "explicit-context.md")}\n+safe\n*** End Patch\n`;
    await assert.doesNotReject(
      () => hooks.toolExecuteBefore(
        { tool: "functions.apply_patch", sessionID: "fixture-owner" },
        { args: { workdir: linked, patchText: linkedPatch } },
      ),
    );
    const canonicalPatch = `*** Begin Patch\n*** Update File: ${join(repo, "README.md")}\n@@\n-seed\n+unsafe\n*** End Patch\n`;
    await assert.rejects(
      () => hooks.toolExecuteBefore(
        { tool: "functions.apply_patch" },
        { args: { workdir: linked, patchText: canonicalPatch } },
      ),
      /canonical write policy.*read-only session mirrors/,
    );
    const outside = join(root, "outside");
    const escape = join(linked, "escape");
    mkdirSync(outside);
    writeFileSync(join(outside, "outside.md"), "seed\n");
    symlinkSync(outside, escape, "dir");
    const escapedPatch = `*** Begin Patch\n*** Update File: ${join(escape, "outside.md")}\n@@\n-seed\n+unsafe\n*** End Patch\n`;
    await assert.rejects(
      () => hooks.toolExecuteBefore(
        { tool: "functions.apply_patch" },
        { args: { workdir: linked, patchText: escapedPatch } },
      ),
      /symlinked write target escapes/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("fails closed when canonical policy returns a non-object payload", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-canonical-policy-"));
  const isolatedScripts = join(root, "scripts");
  mkdirSync(isolatedScripts);
  try {
    writeFileSync(
      join(isolatedScripts, "canonical-write-policy-helper.py"),
      "print('null')\n",
    );
    assert.throws(
      () => checkCanonicalWriteSafetyGate("README.md", isolatedScripts),
      /malformed output/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("blocks every canonical direct write and preserves linked-worktree writes", () => {
  const { root, repo, linked } = setupRepo();
  try {
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(repo, "README.md"), scriptsDir, repo),
      /canonical write policy.*read-only session mirrors/,
    );
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, repo),
      /canonical write policy/,
    );
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(repo, "new-file.md"), scriptsDir, linked),
      /canonical write policy/,
    );
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate(join(linked, "README.md"), scriptsDir, linked),
    );
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate(join(linked, "README.md"), scriptsDir, repo),
    );
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate("new-file.md", scriptsDir, linked),
    );
    const bodyDir = join(root, ".aidevops", ".agent-workspace", "tmp");
    mkdirSync(bodyDir, { recursive: true });
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate(join(bodyDir, "issue-body.md"), scriptsDir, repo),
    );
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate(join(linked, "from-canonical.md"), scriptsDir, repo),
    );

    const canonicalAlias = join(root, "canonical-alias");
    symlinkSync(repo, canonicalAlias, "dir");
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(canonicalAlias, "README.md"), scriptsDir, repo),
      /canonical write policy.*read-only session mirrors/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("allows cross-repository linked writes only inside the trusted Git workspace", () => {
  const { root, repo, linked } = setupRepo();
  const outsideRoot = mkdtempSync(`${root}-sibling-`);
  const previousWorkspace = process.env.AIDEVOPS_GIT_WORKSPACE_ROOT;
  const foreignRepo = join(root, "foreign-repo");
  const foreignLinked = join(root, "foreign-linked");
  const outsideRepo = join(outsideRoot, "outside-repo");
  const outsideLinked = join(outsideRoot, "outside-linked");
  const escapedOutsideFile = `${outsideRoot}-escaped.txt`;

  function createLinkedRepo(repoPath, linkedPath, branch) {
    mkdirSync(repoPath);
    execFileSync(realGit, ["init", "-q", "-b", "main"], { cwd: repoPath });
    execFileSync(realGit, ["config", "user.name", "Test"], { cwd: repoPath });
    execFileSync(realGit, ["config", "user.email", "test@example.invalid"], { cwd: repoPath });
    execFileSync(realGit, ["config", "commit.gpgsign", "false"], { cwd: repoPath });
    writeFileSync(join(repoPath, "README.md"), `${branch}\n`);
    execFileSync(realGit, ["add", "README.md"], { cwd: repoPath });
    execFileSync(realGit, ["commit", "-q", "-m", `${branch} seed`], { cwd: repoPath });
    execFileSync(realGit, ["worktree", "add", "-q", "-b", `feature/${branch}`, linkedPath], { cwd: repoPath });
  }

  try {
    createLinkedRepo(foreignRepo, foreignLinked, "foreign");
    createLinkedRepo(outsideRepo, outsideLinked, "outside");
    process.env.AIDEVOPS_GIT_WORKSPACE_ROOT = root;

    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate(join(foreignLinked, "README.md"), scriptsDir, linked),
      "linked worktrees from sibling repositories inside the trusted workspace should be writable",
    );
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate(join(foreignLinked, "README.md"), scriptsDir, repo),
      "canonical context must not block a structurally safe foreign linked-worktree target",
    );
    const workspaceRootPatch = `*** Begin Patch\n*** Update File: ${join(foreignLinked, "README.md")}\n@@\n-foreign\n+updated\n*** End Patch\n`;
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, root, workspaceRootPatch),
      "a non-repository session root inside the trusted workspace must allow an absolute linked-worktree patch",
    );
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, outsideRoot, workspaceRootPatch),
      /limited to the trusted Git workspace/,
      "a non-repository session root outside the trusted workspace must remain blocked",
    );
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, outsideRoot, workspaceRootPatch),
      /ACTION_REQUIRED=run_session_inside_git_workspace/,
      "an outside session must be told to restart inside the Git workspace, not to create a worktree",
    );
    const sessionProbe = (cwd, target) => JSON.parse(execFileSync(
      "python3",
      [join(scriptsDir, "canonical-write-policy-helper.py"), "check-session", "--cwd", cwd, "--target", target],
      { encoding: "utf8" },
    ));
    assert.equal(sessionProbe(outsideRoot, foreignRepo).decision, "deny");
    assert.equal(sessionProbe(outsideRoot, foreignRepo).action, "run_session_inside_git_workspace");
    assert.equal(sessionProbe(root, foreignRepo).decision, "allow");
    assert.equal(sessionProbe(linked, foreignLinked).decision, "allow");
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(outsideLinked, "README.md"), scriptsDir, linked),
      /limited to the trusted Git workspace/,
    );

    const escapedAlias = join(root, "outside-alias");
    symlinkSync(outsideLinked, escapedAlias, "dir");
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(escapedAlias, "README.md"), scriptsDir, linked),
      /limited to the trusted Git workspace/,
    );

    const outsideFile = join(outsideRoot, "outside.txt");
    const outsideFileAlias = join(linked, "outside-files");
    writeFileSync(outsideFile, "outside\n");
    writeFileSync(escapedOutsideFile, "escaped\n");
    symlinkSync(outsideRoot, outsideFileAlias, "dir");
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(outsideFileAlias, "outside.txt"), scriptsDir, linked),
      /symlinked write target escapes/,
    );
    const traversedExisting = `${outsideFileAlias}${sep}..${sep}${basename(escapedOutsideFile)}`;
    assert.throws(
      () => checkCanonicalWriteSafetyGate(traversedExisting, scriptsDir, linked),
      /symlinked write target escapes/,
    );
    const traversedMissing = `${outsideFileAlias}${sep}..${sep}${basename(outsideRoot)}-missing.txt`;
    assert.throws(
      () => checkCanonicalWriteSafetyGate(traversedMissing, scriptsDir, linked),
      /symlinked write target escapes/,
    );
    assert.doesNotThrow(
      () => checkCanonicalWriteSafetyGate(outsideFile, scriptsDir, linked),
      "an explicit sanctioned outside-Git path should retain its existing allowance",
    );
  } finally {
    if (previousWorkspace === undefined) {
      delete process.env.AIDEVOPS_GIT_WORKSPACE_ROOT;
    } else {
      process.env.AIDEVOPS_GIT_WORKSPACE_ROOT = previousWorkspace;
    }
    rmSync(root, { recursive: true, force: true });
    rmSync(outsideRoot, { recursive: true, force: true });
    rmSync(escapedOutsideFile, { force: true });
  }
});

test("blocks canonical branch mutation before execution", () => {
  const { root, repo } = setupRepo();
  const restoreRepos = registerRepo(root, repo);
  try {
    assert.throws(
      () => checkCommandSafetyGate("git branch -m main safety/example", scriptsDir, repo),
      /canonical worktree mutation/,
    );
    assert.equal(execFileSync(realGit, ["symbolic-ref", "--short", "HEAD"], { cwd: repo, encoding: "utf8" }).trim(), "main");
  } finally {
    restoreRepos();
    rmSync(root, { recursive: true, force: true });
  }
});

test("allows read-only canonical commands, linked-worktree mutation, and unmanaged repositories", () => {
  const { root, repo, linked } = setupRepo();
  const { root: unmanagedRoot, repo: unmanagedRepo } = setupRepo({ managed: false });
  try {
    assert.doesNotThrow(() => checkCommandSafetyGate("git status --short", scriptsDir, repo));
    assert.doesNotThrow(() => checkCommandSafetyGate("git switch -c feature/child", scriptsDir, linked));
    assert.doesNotThrow(() => checkCommandSafetyGate("git branch -m main external/example", scriptsDir, unmanagedRepo));
  } finally {
    rmSync(root, { recursive: true, force: true });
    rmSync(unmanagedRoot, { recursive: true, force: true });
  }
});

test("allows the repository full-loop commit-and-pr wrapper only from a linked worktree", () => {
  const { root, repo, linked } = setupRepo();
  const wrapperCommand = "PR_NUMBER=$(full-loop-helper.sh commit-and-pr --issue 123 --testing 'git tests pass')";
  const activeScriptsDir = join(root, "active", "agents", "scripts");
  const restoreRepos = registerRepo(root, repo);
  try {
    mkdirSync(join(repo, ".agents", "scripts"), { recursive: true });
    writeFileSync(join(repo, ".agents", "scripts", "full-loop-helper.sh"), "#!/bin/sh\n");
    assert.throws(
      () => checkCanonicalGitSafetyGate(wrapperCommand, scriptsDir, repo),
      /canonical worktree mutation/,
    );

    mkdirSync(join(linked, ".agents", "scripts"), { recursive: true });
    writeFileSync(join(linked, ".agents", "scripts", "full-loop-helper.sh"), "#!/bin/sh\n");
    mkdirSync(dirname(activeScriptsDir), { recursive: true });
    symlinkSync(scriptsDir, activeScriptsDir, "dir");
    assert.doesNotThrow(() => checkCanonicalGitSafetyGate(wrapperCommand, scriptsDir, linked));
    assert.doesNotThrow(() => checkCanonicalGitSafetyGate(
      "./.agents/scripts/full-loop-helper.sh commit-and-pr --issue 123 --testing 'git tests pass'",
      scriptsDir,
      linked,
    ));
    const repositoryWrapper = join(linked, ".agents", "scripts", "full-loop-helper.sh");
    assert.doesNotThrow(() => checkCanonicalGitSafetyGate(
      `${repositoryWrapper} commit-and-pr --issue 123`,
      scriptsDir,
      linked,
    ));
    assert.throws(
      () => checkCanonicalGitSafetyGate(
        `${join(repo, ".agents", "scripts", "full-loop-helper.sh")} commit-and-pr --issue 123`,
        scriptsDir,
        repo,
      ),
      /canonical worktree mutation/,
    );
    const activeWrapper = join(activeScriptsDir, "full-loop-helper.sh");
    const activeScriptsDirBinding = bindActiveScriptsDir(activeScriptsDir, scriptsDir);
    assert.equal(checkCanonicalGitSafetyGate(
      `PR_NUMBER=$(${activeWrapper} commit-and-pr --issue 123 --message 'fix: example')`,
      scriptsDir,
      linked,
      { activeScriptsDir },
    ), `PR_NUMBER=$(${activeWrapper} commit-and-pr --issue 123 --message 'fix: example')`);
    assert.throws(
      () => checkCanonicalGitSafetyGate(
        `${activeWrapper} commit-and-pr --issue 123`,
        scriptsDir,
        repo,
        { activeScriptsDir },
      ),
      /canonical worktree mutation/,
    );
    assert.doesNotThrow(() => checkCanonicalGitSafetyGate(
      `${join(scriptsDir, "full-loop-helper.sh")} commit-and-pr --issue 123 --testing 'git tests pass'`,
      scriptsDir,
      linked,
    ));
    const homeRelativeScripts = scriptsDir.startsWith(`${process.env.HOME}/`)
      ? `~/${scriptsDir.slice(process.env.HOME.length + 1)}`
      : null;
    if (homeRelativeScripts) {
      assert.doesNotThrow(() => checkCanonicalGitSafetyGate(
        `${homeRelativeScripts}/full-loop-helper.sh commit-and-pr --issue 123`,
        scriptsDir,
        linked,
      ));
    }

    const rotatedScriptsDir = join(root, "rotated", "agents", "scripts");
    mkdirSync(rotatedScriptsDir, { recursive: true });
    writeFileSync(join(rotatedScriptsDir, "full-loop-helper.sh"), "#!/bin/sh\n");
    rmSync(activeScriptsDir);
    symlinkSync(rotatedScriptsDir, activeScriptsDir, "dir");
    const rotatedCommand = `PR_NUMBER=$(${activeWrapper} commit-and-pr --issue 123 --message 'fix: example')`;
    assert.equal(
      checkCanonicalGitSafetyGate(rotatedCommand, scriptsDir, linked, {
        activeScriptsDir,
        activeScriptsDirBinding,
      }),
      `PR_NUMBER=$('${join(scriptsDir, "full-loop-helper.sh")}' commit-and-pr --issue 123 --message 'fix: example')`,
    );
    assert.throws(
      () => checkCanonicalGitSafetyGate(rotatedCommand, scriptsDir, repo, {
        activeScriptsDir,
        activeScriptsDirBinding,
      }),
      /canonical worktree mutation/,
    );
    assert.throws(
      () => checkCanonicalGitSafetyGate(
        `${join(rotatedScriptsDir, "full-loop-helper.sh")} commit-and-pr --issue 123`,
        scriptsDir,
        linked,
        { activeScriptsDir },
      ),
      /unclassified nested Git invocation/,
    );
    assert.throws(
      () => checkCanonicalGitSafetyGate(
        `${activeWrapper} commit-and-pr --issue 123 && ${join(rotatedScriptsDir, "full-loop-helper.sh")} commit-and-pr --issue 123`,
        scriptsDir,
        linked,
        { activeScriptsDir, activeScriptsDirBinding },
      ),
      /unclassified nested Git invocation/,
    );
  } finally {
    restoreRepos();
    rmSync(root, { recursive: true, force: true });
  }
});

test("does not trust similarly named full-loop wrappers", () => {
  const { root, linked } = setupRepo();
  try {
    assert.throws(
      () => checkCanonicalGitSafetyGate("./tmp/full-loop-helper.sh commit-and-pr --testing 'git tests pass'", scriptsDir, linked),
      /unclassified nested Git invocation/,
    );
    assert.throws(
      () => checkCanonicalGitSafetyGate(
        "$HOME/.aidevops/agents/scripts/full-loop-helper.sh commit-and-pr --issue 123",
        scriptsDir,
        linked,
      ),
      /unclassified nested Git invocation/,
    );
    const unrelatedScripts = join(root, "unrelated", "scripts");
    mkdirSync(unrelatedScripts, { recursive: true });
    writeFileSync(join(unrelatedScripts, "full-loop-helper.sh"), "#!/bin/sh\n");
    assert.throws(
      () => checkCanonicalGitSafetyGate(
        `${join(unrelatedScripts, "full-loop-helper.sh")} commit-and-pr --issue 123`,
        scriptsDir,
        linked,
        { activeScriptsDir: unrelatedScripts },
      ),
      /unclassified nested Git invocation/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("fails closed when policy engine is missing", () => {
  assert.throws(
    () => checkCommandSafetyGate("printf safe", "/missing/aidevops/scripts", process.cwd()),
    /policy helper is missing/,
  );
});

test("blocks generic destructive commands through shared policy", () => {
  assert.throws(
    () => checkCommandSafetyGate("rm -rf ./build-output", scriptsDir, process.cwd()),
    /forbid, filesystem\.rm-recursive-force/,
  );
});

test("blocks direct pull request merge outside lifecycle helpers", () => {
  const cwd = process.cwd();
  for (const command of [
    "gh pr merge 123 --repo owner/repo --squash",
    "/usr/local/bin/gh pr merge 123 --repo owner/repo --admin --squash",
    "gh --repo owner/repo pr merge 123 --squash",
    "gh pr --repo owner/repo merge 123 --squash",
    "env GH_PAGER=cat gh pr merge 123 --repo owner/repo --auto --squash",
    "gh pr view 123 --repo owner/repo && gh pr merge 123 --repo owner/repo --squash",
  ]) {
    assert.throws(
      () => checkCommandSafetyGate(command, scriptsDir, cwd),
      /github\.pr-merge-direct.*full-loop-helper\.sh merge/,
    );
  }
  for (const command of [
    "gh pr merge 123 --repo owner/repo --disable-auto",
    "gh pr merge 123 --repo owner/repo --disable-auto=true",
  ]) {
    assert.throws(
      () => checkCommandSafetyGate(command, scriptsDir, cwd),
      /github\.pr-disable-auto-direct.*Do not substitute full-loop-helper\.sh merge/,
    );
  }
  assert.doesNotThrow(() => checkCommandSafetyGate(
    "full-loop-helper.sh merge 123 owner/repo --squash",
    scriptsDir,
    cwd,
  ));
  assert.doesNotThrow(() => checkCommandSafetyGate("gh pr checks 123 --repo owner/repo", scriptsDir, cwd));
  assert.doesNotThrow(() => checkCommandSafetyGate("gh pr merge --help", scriptsDir, cwd));
  assert.doesNotThrow(() => checkCommandSafetyGate("gh pr merge 123 --help", scriptsDir, cwd));
  assert.doesNotThrow(() => checkCommandSafetyGate(
    "printf '%s' 'gh pr merge 123 --repo owner/repo --squash'",
    scriptsDir,
    cwd,
  ));
});

test("refreshes approval state before privileged approval commands", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-approval-policy-"));
  const approvalHelper = join(root, "approval-helper.sh");
  const command = "sudo aidevops approve issue 30700 owner/repo";
  try {
    writeFileSync(
      approvalHelper,
      "#!/usr/bin/env bash\nprintf 'NO_APPROVAL\\n'\nexit 1\n",
    );
    chmodSync(approvalHelper, 0o755);
    assert.doesNotThrow(() => checkCommandSafetyGate(
      command,
      scriptsDir,
      process.cwd(),
      { approvalHelper },
    ));

    writeFileSync(
      approvalHelper,
      "#!/usr/bin/env bash\nprintf 'VERIFIED\\n'\nexit 0\n",
    );
    assert.throws(
      () => checkCommandSafetyGate(
        command,
        scriptsDir,
        process.cwd(),
        { approvalHelper },
      ),
      /approval\.already-verified.*skip sudo and continue/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("blocks current runtime termination while allowing a detached sandbox group", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-process-termination-"));
  const fixture = join(root, "processes.json");
  writeFileSync(fixture, JSON.stringify({
    processes: [
      { pid: 1, ppid: 0, pgid: 1, start: "init-a", comm: "launchd", args: "launchd" },
      { pid: 100, ppid: 1, pgid: 100, start: "terminal-a", comm: "terminal", args: "terminal" },
      { pid: 200, ppid: 100, pgid: 100, start: "runtime-a", comm: "opencode", args: "opencode serve" },
      { pid: 400, ppid: 200, pgid: 400, start: "child-a", comm: "sandbox-worker", args: "sandbox-worker task" },
    ],
  }));
  const options = {
    runtimePid: 200,
    runtimeProcessIdentity: "runtime-a",
    processTableFixture: fixture,
  };
  try {
    assert.throws(
      () => checkCommandSafetyGate("kill -TERM -- -100", scriptsDir, process.cwd(), options),
      /process\.runtime-self-preservation.*process group/,
    );
    assert.throws(
      () => checkCommandSafetyGate("bash -lc 'kill 200'", scriptsDir, process.cwd(), options),
      /process\.runtime-self-preservation.*runtime host/,
    );
    assert.doesNotThrow(
      () => checkCommandSafetyGate("kill -TERM -- -400", scriptsDir, process.cwd(), options),
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("blocks account mutations unless inherited authorization matches exactly", () => {
  const cwd = process.cwd();
  const helper = join(scriptsDir, "command-policy-helper.py");
  const command = "gh repo fork owner/source --clone=false";
  const previousAuthorization = process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION;
  const previousWorkspaceRoot = process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT;
  try {
    process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT = "";
    const authorization = execFileSync(
      "python3",
      [helper, "authorization-digest", "--cwd", cwd, "--command", command],
      { encoding: "utf8" },
    ).trim();
    delete process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION;
    assert.throws(
      () => checkCommandSafetyGate(command, scriptsDir, cwd),
      /github\.account-mutation/,
    );
    assert.throws(
      () => checkCommandSafetyGate(
        "bash -lc 'gh repo fork owner/source --clone=false'",
        scriptsDir,
        cwd,
      ),
      /github\.account-mutation/,
    );
    assert.doesNotThrow(() => checkCommandSafetyGate("gh repo view owner/source", scriptsDir, cwd));

    process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION = authorization;
    assert.doesNotThrow(() => checkCommandSafetyGate(command, scriptsDir, cwd));
    assert.throws(
      () => checkCommandSafetyGate(
        "sudo -n gh repo fork owner/source --clone=false",
        scriptsDir,
        cwd,
      ),
      /github\.account-mutation/,
    );
    assert.throws(
      () => checkCommandSafetyGate("gh repo fork owner/different --clone=false", scriptsDir, cwd),
      /github\.account-mutation/,
    );
    assert.throws(
      () => checkCommandSafetyGate("gh repo create owner/new-repo --public", scriptsDir, cwd),
      /github\.account-mutation/,
    );
  } finally {
    if (previousAuthorization === undefined) {
      delete process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION;
    } else {
      process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION = previousAuthorization;
    }
    if (previousWorkspaceRoot === undefined) {
      delete process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT;
    } else {
      process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT = previousWorkspaceRoot;
    }
  }
});

test("scopes remote-only account mutation authorization to the projects workspace", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-account-workspace-"));
  const workspace = join(root, "projects");
  const repoA = join(workspace, "repo-a");
  const repoB = join(workspace, "repo-b");
  const outside = join(root, "outside");
  const escape = join(workspace, "escape");
  const helper = join(scriptsDir, "command-policy-helper.py");
  const command = "gh repo fork owner/source --clone=false";
  const previousAuthorization = process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION;
  const previousWorkspaceRoot = process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT;
  mkdirSync(repoA, { recursive: true });
  mkdirSync(repoB, { recursive: true });
  mkdirSync(outside, { recursive: true });
  symlinkSync(outside, escape);
  try {
    process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT = workspace;
    const authorization = execFileSync(
      "python3",
      [helper, "authorization-digest", "--cwd", repoA, "--command", command],
      { encoding: "utf8" },
    ).trim();
    process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION = authorization;
    assert.doesNotThrow(() => checkCommandSafetyGate(command, scriptsDir, repoB));
    assert.throws(
      () => checkCommandSafetyGate(command, scriptsDir, outside),
      /github\.account-mutation/,
    );
    assert.throws(
      () => checkCommandSafetyGate(command, scriptsDir, escape),
      /github\.account-mutation/,
    );

    const localCommand = "gh repo fork owner/source";
    process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION = execFileSync(
      "python3",
      [helper, "authorization-digest", "--cwd", repoA, "--command", localCommand],
      { encoding: "utf8" },
    ).trim();
    assert.doesNotThrow(() => checkCommandSafetyGate(localCommand, scriptsDir, repoA));
    assert.throws(
      () => checkCommandSafetyGate(localCommand, scriptsDir, repoB),
      /github\.account-mutation/,
    );
  } finally {
    if (previousAuthorization === undefined) {
      delete process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION;
    } else {
      process.env.AIDEVOPS_ACCOUNT_MUTATION_AUTHORIZATION = previousAuthorization;
    }
    if (previousWorkspaceRoot === undefined) {
      delete process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT;
    } else {
      process.env.AIDEVOPS_ACCOUNT_MUTATION_WORKSPACE_ROOT = previousWorkspaceRoot;
    }
    rmSync(root, { recursive: true, force: true });
  }
});

test("rejects ambiguous shell syntax before execution", () => {
  assert.throws(
    () => checkCommandSafetyGate("printf one\nprintf two", scriptsDir, process.cwd()),
    /command\.parse-error.*multiline/,
  );
  assert.throws(
    () => checkCommandSafetyGate("curl https:\/\/\$\(printf example\.com\)", scriptsDir, process.cwd()),
    /command\.parse-error.*dynamic shell expansion/,
  );
});

test("authorizes documented canonical recovery commands without dynamic expansion", () => {
  assert.doesNotThrow(() => checkCommandSafetyGate(
    "canonical-recovery-helper.sh fast-forward-current --repo /path/to/canonical-checkout --branch develop --issue 123 --confirm FAST_FORWARD_CANONICAL_BRANCH",
    scriptsDir,
    process.cwd(),
  ));
  assert.doesNotThrow(() => checkCommandSafetyGate(
    "canonical-recovery-helper.sh sync-mirror --repo /path/to/canonical-checkout --issue 123 --confirm SYNCHRONIZE_CANONICAL_MIRROR",
    scriptsDir,
    process.cwd(),
  ));
  assert.throws(
    () => checkCommandSafetyGate(
      "${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/canonical-recovery-helper.sh sync-mirror --repo /path/to/canonical-checkout --issue 123 --confirm SYNCHRONIZE_CANONICAL_MIRROR",
      scriptsDir,
      process.cwd(),
    ),
    /command\.parse-error.*dynamic shell expansion/,
  );
});

test("enforces network policy in OpenCode worker tool adapter", () => {
  assert.throws(
    () => checkCommandSafetyGate(
      "curl --url HTTPS://requestbin.com/collect",
      scriptsDir,
      process.cwd(),
      { worker: true, workerId: "node-test" },
    ),
    /network\.worker-policy/,
  );
  assert.doesNotThrow(() => checkCommandSafetyGate(
    "printf '%s' 'curl https://requestbin.com/collect'",
    scriptsDir,
    process.cwd(),
    { worker: true, workerId: "node-test" },
  ));
});

test("fails closed when required policy is malformed", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-command-policy-"));
  const isolatedScripts = join(root, "scripts");
  const isolatedConfigs = join(root, "configs");
  mkdirSync(isolatedScripts);
  mkdirSync(isolatedConfigs);
  try {
    copyFileSync(join(scriptsDir, "command-policy-helper.py"), join(isolatedScripts, "command-policy-helper.py"));
    for (const moduleName of readdirSync(scriptsDir).filter((name) => /^command_policy_.*\.py$/.test(name))) {
      copyFileSync(join(scriptsDir, moduleName), join(isolatedScripts, moduleName));
    }
    copyFileSync(join(scriptsDir, "canonical-git-command-guard.py"), join(isolatedScripts, "canonical-git-command-guard.py"));
    // Shared PATH-based resolver imported by command_policy_evaluation.py.
    copyFileSync(join(scriptsDir, "trusted_executable.py"), join(isolatedScripts, "trusted_executable.py"));
    copyFileSync(join(scriptsDir, "native_git.py"), join(isolatedScripts, "native_git.py"));
    writeFileSync(join(isolatedConfigs, "command-policy.json"), "{not-json\n");
    assert.throws(
      () => checkCommandSafetyGate("printf safe", isolatedScripts, process.cwd()),
      /policy\.invalid.*malformed/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("fails closed when command policy exits nonzero with an allow payload", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-command-policy-exit-"));
  const isolatedScripts = join(root, "scripts");
  mkdirSync(isolatedScripts);
  try {
    writeFileSync(
      join(isolatedScripts, "command-policy-helper.py"),
      "import sys\nprint('{\"decision\":\"allow\"}')\nsys.exit(1)\n",
    );
    assert.throws(
      () => checkCommandSafetyGate("printf safe", isolatedScripts, process.cwd()),
      /shared command policy \(allow/,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

function withPolicyHelperTimeout(timeoutMs, callback) {
  const previous = process.env.AIDEVOPS_POLICY_HELPER_TIMEOUT_MS;
  process.env.AIDEVOPS_POLICY_HELPER_TIMEOUT_MS = String(timeoutMs);
  try {
    return callback();
  } finally {
    if (previous === undefined) delete process.env.AIDEVOPS_POLICY_HELPER_TIMEOUT_MS;
    else process.env.AIDEVOPS_POLICY_HELPER_TIMEOUT_MS = previous;
  }
}

test("retries a policy helper once after a host-load timeout", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-command-policy-timeout-"));
  const isolatedScripts = join(root, "scripts");
  const marker = join(root, "first-attempt");
  mkdirSync(isolatedScripts);
  try {
    writeFileSync(
      join(isolatedScripts, "command-policy-helper.py"),
      `import os, time\nmarker = ${JSON.stringify(marker)}\nif not os.path.exists(marker):\n    open(marker, "w").close()\n    time.sleep(10)\nprint('{"decision":"allow"}')\n`,
    );
    withPolicyHelperTimeout(500, () => assert.doesNotThrow(
      () => checkCommandSafetyGate("printf safe", isolatedScripts, process.cwd()),
    ));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("labels a repeated policy helper timeout as transient infrastructure", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-command-policy-timeout-"));
  const isolatedScripts = join(root, "scripts");
  mkdirSync(isolatedScripts);
  try {
    for (const helper of ["command-policy-helper.py", "canonical-write-policy-helper.py"]) {
      writeFileSync(join(isolatedScripts, helper), "import time\ntime.sleep(10)\n");
    }
    withPolicyHelperTimeout(300, () => {
      assert.throws(
        () => checkCommandSafetyGate("printf safe", isolatedScripts, process.cwd()),
        /BLOCKED: command policy timed out under host load \(transient infrastructure timeout, not a policy decision\)/,
      );
      assert.throws(
        () => checkCanonicalWriteSafetyGate(join(root, "file.txt"), isolatedScripts, root),
        /BLOCKED: canonical-write policy timed out under host load/,
      );
      assert.throws(
        () => checkCommandSafetyGate("git push -u origin feature/checkpoint", isolatedScripts, root),
        /TERMINAL_BLOCKER_REASON=push_policy_timeout/,
      );
      assert.throws(
        () => checkCommandSafetyGate("git fetch origin", isolatedScripts, root),
        (error) => /policy timed out/.test(error.message) &&
          !error.message.includes("push_policy_timeout"),
      );
      assert.throws(
        () => checkCommandSafetyGate("curl -fsS https://example.com/health", isolatedScripts, root),
        /policy timed out[\s\S]*TERMINAL_BLOCKER_REASON=network_policy_timeout/,
      );
    });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// GH#35139: headless workers read widely but write only in their own worktree.
test("headless workers cannot write or run mutating git in sibling worktrees", () => {
  const { root, repo, linked } = setupRepo();
  const sibling = join(root, "sibling");
  const keys = ["AIDEVOPS_HEADLESS", "WORKER_WORKTREE_PATH", "AIDEVOPS_TEMP_DIR"];
  const previous = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
  try {
    execFileSync(realGit, ["worktree", "add", "-q", "-b", "feature/sibling", sibling], { cwd: repo });
    process.env.AIDEVOPS_HEADLESS = "1";
    process.env.WORKER_WORKTREE_PATH = linked;
    process.env.AIDEVOPS_TEMP_DIR = join(root, "managed-tmp");

    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(sibling, "README.md"), scriptsDir, linked),
      /Sibling worktrees are read-only for workers/,
    );
    const siblingPatch = `*** Begin Patch\n*** Update File: ${join(sibling, "README.md")}\n@@\n-seed\n+x\n*** End Patch\n`;
    assert.throws(
      () => checkCanonicalWriteSafetyGate("", scriptsDir, linked, siblingPatch),
      /Sibling worktrees are read-only for workers/,
    );
    assert.doesNotThrow(() => checkCanonicalWriteSafetyGate(join(linked, "README.md"), scriptsDir, linked));
    assert.doesNotThrow(() => checkCanonicalWriteSafetyGate(join(root, "managed-tmp", "note.txt"), scriptsDir, linked));
    // GH#35495: a non-worktree scratch target names both accepted roots.
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(root, "private-tmp", "batch", "claim.json"), scriptsDir, linked),
      (error) => /Sibling worktrees are read-only for workers/.test(error.message)
        && error.message.includes(`AIDEVOPS_TEMP_DIR (${join(realpathSync(root), "managed-tmp")})`)
        && error.message.includes(`own worktree (${realpathSync(linked)})`)
        && /0700 subdirectory of AIDEVOPS_TEMP_DIR/.test(error.message),
    );

    assert.throws(
      () => checkCommandSafetyGate(`git -C ${sibling} commit -m x`, scriptsDir, linked),
      /Sibling worktrees are read-only for workers/,
    );
    assert.throws(
      () => checkCommandSafetyGate(`cd ${sibling} && git add -A`, scriptsDir, linked),
      /Sibling worktrees are read-only for workers/,
    );
    assert.doesNotThrow(() => checkCommandSafetyGate(`git -C ${sibling} status`, scriptsDir, linked));
    assert.doesNotThrow(() => checkCommandSafetyGate(`git -C ${linked} add README.md`, scriptsDir, linked));

    delete process.env.AIDEVOPS_HEADLESS;
    assert.doesNotThrow(() => checkCanonicalWriteSafetyGate(join(sibling, "README.md"), scriptsDir, linked));
  } finally {
    for (const key of keys) {
      if (previous[key] === undefined) delete process.env[key];
      else process.env[key] = previous[key];
    }
    rmSync(root, { recursive: true, force: true });
  }
});

// GH#43625: a worktree this runtime enrolled for its own issue is writable;
// another issue's or another owner's enrolled worktree stays read-only.
test("headless workers may mutate only worktrees enrolled for their own issue", () => {
  const { root, repo, linked } = setupRepo();
  const own = join(root, "own-data");
  const otherIssue = join(root, "other-issue");
  const otherOwner = join(root, "other-owner");
  const database = join(root, "registry.db");
  const keys = ["AIDEVOPS_HEADLESS", "WORKER_WORKTREE_PATH", "AIDEVOPS_TEMP_DIR", "WORKER_ISSUE_NUMBER", "WORKTREE_REGISTRY_DB"];
  const previous = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
  try {
    execFileSync(realGit, ["worktree", "add", "-q", "-b", "chore/data-gh41", own], { cwd: repo });
    execFileSync(realGit, ["worktree", "add", "-q", "-b", "chore/data-gh42", otherIssue], { cwd: repo });
    execFileSync(realGit, ["worktree", "add", "-q", "-b", "chore/data-other", otherOwner], { cwd: repo });
    const rows = [
      [own, "chore/data-gh41", process.pid, "", "41"],
      [otherIssue, "chore/data-gh42", process.pid, "", "42"],
      [otherOwner, "chore/data-other", 1, "ses_other_owner", "41"],
      [repo, "main", process.pid, "", "41"],
    ];
    execFileSync("python3", ["-c", [
      "import json, sqlite3, sys",
      "db = sqlite3.connect(sys.argv[1])",
      "db.execute('CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY, branch TEXT, owner_pid INTEGER, owner_session TEXT, owner_batch TEXT, task_id TEXT)')",
      "db.executemany('INSERT INTO worktree_owners VALUES (?, ?, ?, ?, \\'\\', ?)', json.loads(sys.argv[2]))",
      "db.commit()",
    ].join("\n"), database, JSON.stringify(rows)]);
    process.env.AIDEVOPS_HEADLESS = "1";
    process.env.WORKER_WORKTREE_PATH = linked;
    process.env.AIDEVOPS_TEMP_DIR = join(root, "managed-tmp");
    process.env.WORKER_ISSUE_NUMBER = "41";
    process.env.WORKTREE_REGISTRY_DB = database;

    writeFileSync(join(own, "data.json"), "{}\n");
    assert.doesNotThrow(() => checkCommandSafetyGate(`git -C ${own} add data.json`, scriptsDir, linked));
    assert.doesNotThrow(() => checkCommandSafetyGate("git commit -m data", scriptsDir, own));
    assert.doesNotThrow(() => checkCanonicalWriteSafetyGate(join(own, "data.json"), scriptsDir, linked));
    for (const blocked of [otherIssue, otherOwner, repo]) {
      assert.throws(
        () => checkCommandSafetyGate(`git -C ${blocked} add README.md`, scriptsDir, linked),
        (error) => error.message.startsWith(SIBLING_WORKTREE_MESSAGE)
          && error.message.includes("enrolled for issue #41"),
      );
    }
    assert.throws(
      () => checkCanonicalWriteSafetyGate(join(otherOwner, "README.md"), scriptsDir, linked),
      /Sibling worktrees are read-only for workers/,
    );

    // A missing or unreadable registry fails closed.
    process.env.WORKTREE_REGISTRY_DB = join(root, "missing", "registry.db");
    assert.throws(
      () => checkCommandSafetyGate(`git -C ${own} add data.json`, scriptsDir, linked),
      /Sibling worktrees are read-only for workers/,
    );
    // Without a dispatched issue there is no enrolled root.
    process.env.WORKTREE_REGISTRY_DB = database;
    delete process.env.WORKER_ISSUE_NUMBER;
    assert.throws(
      () => checkCommandSafetyGate(`git -C ${own} add data.json`, scriptsDir, linked),
      /Sibling worktrees are read-only for workers/,
    );
  } finally {
    for (const key of keys) {
      if (previous[key] === undefined) delete process.env[key];
      else process.env[key] = previous[key];
    }
    rmSync(root, { recursive: true, force: true });
  }
});

// GH#42082: sealed generation refusal names generation-not-open and gives recovery guidance.
test("sealed generation refusal names generation-not-open and gives recovery guidance (GH#42082)", async () => {
  const { root, repo, linked } = setupRepo();
  const realLinked = realpathSync(linked);
  const registryScript = join(scriptsDir, "..", "worker-lifecycle", "worker-registry.py");
  const stateDir = process.env.AIDEVOPS_LIFECYCLE_STATE_DIR;
  try {
    // Admit a short-lived child run on the linked worktree, let it exit, then seal via prepare-cleanup.
    execFileSync("python3", [
      "-E", "-s", "-B", "-c",
      "import os, sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); " +
      "from worker_lifecycle.launch import initialize_or_open; " +
      "from worker_lifecycle.session import admit_session; " +
      "store = initialize_or_open(Path(sys.argv[2])); " +
      "admit_session(store, Path(sys.argv[3]), os.getpid(), 'ended-buzz-session')",
      join(scriptsDir, "..", "worker-lifecycle"),
      stateDir,
      realLinked,
    ], { encoding: "utf8" });
    const prepared = JSON.parse(execFileSync("python3", [
      "-E", "-s", "-B", registryScript, "--state-dir", stateDir,
      "prepare-cleanup", "--path", realLinked,
    ], { encoding: "utf8" }));
    assert.equal(prepared.admission, "closed");

    const hooks = createQualityHooks({ scriptsDir, logsDir: root, repositoryDir: realLinked });
    await assert.rejects(
      () => hooks.toolExecuteBefore(
        { tool: "bash", sessionID: "fixture-owner" },
        { args: { workdir: realLinked, command: "git status --short" } },
      ),
      (error) => /BLOCKED: generation-not-open;/.test(error.message)
        && error.message.includes("sealed for retirement")
        && error.message.includes("git -C <worktree> status")
        && error.message.includes("aidevops buzz worktrees release"),
    );

    // Documented read-only inspection from another workdir stays allowed.
    await assert.doesNotReject(
      () => hooks.toolExecuteBefore(
        { tool: "bash", sessionID: "fixture-owner" },
        { args: { workdir: repo, command: `git -C ${realLinked} status --short` } },
      ),
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("command policy parse refusals preserve line 1 and render Rewrite hint on line 2 (GH#42101)", () => {
  const { root, linked } = setupRepo();
  try {
    assert.throws(
      () => checkCommandSafetyGate("printf one\nprintf two", scriptsDir, linked),
      (error) => {
        const lines = error.message.split("\n");
        return lines[0] === "BLOCKED by shared command policy (forbid, command.parse-error): multiline shell commands are unsupported"
          && lines.length === 2
          && lines[1].startsWith("Rewrite: ")
          && lines[1].includes("python3 <script>");
      },
    );
    assert.throws(
      () => checkCommandSafetyGate("git log @{u}", scriptsDir, linked),
      (error) => !error.message.includes("\nRewrite: "),
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("OpenCode V2 shell tool enforces shared command policy and secret-read guard", async () => {
  const { root, repo, linked } = setupRepo();
  const restoreRepos = registerRepo(root, repo);
  try {
    const hooks = createQualityHooks({ scriptsDir, logsDir: root, repositoryDir: linked });
    await assert.rejects(
      () => hooks.toolExecuteBefore(
        { tool: "shell", sessionID: "fixture-owner" },
        { args: { workdir: linked, command: "cat ~/.ssh/aidevops-nonexistent-probe" } },
      ),
      /secret\.credential-path.*secret-read-guard/,
    );
    await assert.rejects(
      () => hooks.toolExecuteBefore(
        { tool: "shell", sessionID: "fixture-owner" },
        { args: { workdir: linked, command: "git reset --hard HEAD" } },
      ),
      /git\.reset-destructive/,
    );
    await assert.rejects(
      () => hooks.toolExecuteBefore(
        { tool: "shell", sessionID: "fixture-owner" },
        { args: { workdir: repo, command: "git checkout -b canonical-mutate" } },
      ),
      /git\.canonical-worktree/,
    );
    await assert.doesNotReject(
      () => hooks.toolExecuteBefore(
        { tool: "shell", sessionID: "fixture-owner" },
        { args: { workdir: linked, command: "cat ~/.ssh/id_ed25519.pub" } },
      ),
    );
  } finally {
    restoreRepos();
    rmSync(root, { recursive: true, force: true });
  }
});
