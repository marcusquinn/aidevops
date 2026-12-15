// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { after, test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { createTools } from "../tools.mjs";
import { processStartIdentity } from "../process-start-identity.mjs";
import { releasePreEditSessionOwnership, runPreEditCheck } from "../pre-edit-check-process.mjs";

const testDir = dirname(fileURLToPath(import.meta.url));
const scriptsDir = resolve(testDir, "../../../scripts");
// Native admission must never write fixture paths into the operator's registry.
const lifecycleRoot = realpathSync(mkdtempSync(join(tmpdir(), "pre-edit-native-state-")));
const lifecycleState = join(lifecycleRoot, "state");
const savedLifecycleState = process.env.AIDEVOPS_LIFECYCLE_STATE_DIR;
process.env.AIDEVOPS_LIFECYCLE_STATE_DIR = lifecycleState;
after(() => {
  if (savedLifecycleState === undefined) delete process.env.AIDEVOPS_LIFECYCLE_STATE_DIR;
  else process.env.AIDEVOPS_LIFECYCLE_STATE_DIR = savedLifecycleState;
  rmSync(lifecycleRoot, { recursive: true, force: true });
});

function git(cwd, args) {
  return execFileSync("git", args, {
    cwd,
    encoding: "utf-8",
    stdio: ["ignore", "pipe", "pipe"],
  });
}

test("caller context preserves its live runtime PID and fences other sessions", async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "gh36057-pre-edit-owner-")));
  const repo = join(root, "repo");
  const linked = join(root, "linked");
  const runtime = spawn("sleep", ["120"]);
  const overrides = {
    WORKTREE_REGISTRY_DIR: join(root, "registry"),
    WORKTREE_REGISTRY_DB: join(root, "registry", "owners.db"),
    OPENCODE: "1",
    OPENCODE_PID: String(runtime.pid),
    OPENCODE_PID_START_IDENTITY: processStartIdentity(runtime.pid),
    OPENCODE_SESSION_ID: "ses_caller_fixture",
    AIDEVOPS_OPENCODE_SESSION_ID: "ses_caller_fixture",
    FULL_LOOP_HEADLESS: "false",
    // Fixture repos live in tmp; the session must count as inside the Git workspace.
    AIDEVOPS_GIT_WORKSPACE_ROOT: root,
    AIDEVOPS_SESSION_PROJECT_DIR: root,
  };
  const saved = Object.fromEntries(Object.keys(overrides).map((key) => [key, process.env[key]]));
  Object.assign(process.env, overrides);
  try {
    mkdirSync(repo);
    git(repo, ["init", "--initial-branch=main"]);
    git(repo, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
      "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture"]);
    git(repo, ["worktree", "add", "-b", "bugfix/caller-fixture", linked]);
    const bashResult = execFileSync("bash", [join(scriptsDir, "pre-edit-check.sh")], {
      cwd: linked, encoding: "utf8", env: process.env,
    });
    assert.match(bashResult, /OK.*In linked worktree/);
    const tool = createTools(scriptsDir, () => "").aidevops_pre_edit_check;
    const result = await tool.execute({ workdir: linked }, { sessionID: "ses_caller_fixture" });
    assert.match(result, /Pre-edit check PASSED/);
    assert.doesNotMatch(result, /transaction unavailable|WORKTREE_OWNERSHIP_CONFLICT/);
    const owner = () => execFileSync("sqlite3", [overrides.WORKTREE_REGISTRY_DB,
      "SELECT owner_pid || '|' || owner_session FROM worktree_owners;"], { encoding: "utf8" }).trim();
    assert.equal(owner(), `${runtime.pid}|ses_caller_fixture`, "tool and Bash must retain the same runtime owner");

    // A pre-edit-only session must also bind the native lifecycle owner, not
    // merely the compatibility registry. The transport/test process is not it.
    const nativeOwner = execFileSync("python3", ["-E", "-s", "-B", "-c", [
      "import json, sqlite3, sys",
      "from pathlib import Path",
      "db = Path(sys.argv[1]) / 'registry.sqlite3'",
      "connection = sqlite3.connect(db)",
      "print(json.loads(connection.execute('SELECT identity FROM runs').fetchone()[0])['pid'])",
    ].join("; "), lifecycleState], { encoding: "utf8" }).trim();
    assert.equal(nativeOwner, String(runtime.pid));

    // Tool arguments cannot impersonate the caller; context is authoritative.
    const rejected = await tool.execute({ workdir: linked, sessionID: "ses_caller_fixture",
      OPENCODE_PID: String(runtime.pid) }, { sessionID: "ses_other_fixture" });
    assert.match(rejected, /WORKTREE_OWNERSHIP_CONFLICT=true/);
    assert.equal(owner(), `${runtime.pid}|ses_caller_fixture`);

    // GH#40688: a delegated descendant of the owner is still refused, but with
    // one terminal patch-returning outcome instead of create/retry guidance.
    // An unrelated session keeps the unchanged script refusal.
    const parents = { ses_child_fixture: "ses_caller_fixture", ses_grandchild_fixture: "ses_child_fixture",
      ses_other_child_fixture: "ses_other_fixture" };
    const lookups = [];
    const childTool = createTools(scriptsDir, () => "", {
      getSession: async (sessionID) => {
        lookups.push(sessionID);
        return { data: { id: sessionID, parentID: parents[sessionID] } };
      },
    }).aidevops_pre_edit_check;
    for (const sessionID of ["ses_child_fixture", "ses_grandchild_fixture"]) {
      const delegated = await childTool.execute({ workdir: linked, targetPaths: ["README.md"] }, { sessionID });
      assert.match(delegated, /^Pre-edit check exit 2: STOP/);
      assert.match(delegated, /^DELEGATED_CHILD_WRITE_REFUSED=true$/m);
      assert.match(delegated, /^ACTION_REQUIRED=return_patch_to_parent$/m);
      assert.match(delegated, /^WORKTREE_OWNER_SESSION=ses_caller_fixture$/m);
      assert.match(delegated, /unified diff/);
      assert.doesNotMatch(delegated, /create_worktree|and retry/);
      assert.equal(owner(), `${runtime.pid}|ses_caller_fixture`, "a delegated child must never take ownership");
    }
    for (const sessionID of ["ses_other_fixture", "ses_other_child_fixture"]) {
      const stranger = await childTool.execute({ workdir: linked }, { sessionID });
      assert.match(stranger, /ACTION_REQUIRED=create_worktree/);
      assert.doesNotMatch(stranger, /DELEGATED_CHILD_WRITE_REFUSED/);
    }
    const failingLookup = createTools(scriptsDir, () => "", {
      getSession: async () => { throw new Error("lookup fixture failure"); },
    }).aidevops_pre_edit_check;
    const unresolved = await failingLookup.execute({ workdir: linked }, { sessionID: "ses_child_fixture" });
    assert.match(unresolved, /WORKTREE_OWNERSHIP_CONFLICT=true/);
    assert.doesNotMatch(unresolved, /DELEGATED_CHILD_WRITE_REFUSED|lookup fixture failure/);
    // The owner's own check still passes and performs no ancestry lookup.
    lookups.length = 0;
    assert.match(await childTool.execute({ workdir: linked }, { sessionID: "ses_caller_fixture" }),
      /Pre-edit check PASSED/);
    assert.deepEqual(lookups, []);
    assert.equal(owner(), `${runtime.pid}|ses_caller_fixture`);

    // Multiple sessions can share one OpenCode server process. Equal PID alone
    // must not let another session rewrite the existing session stamp.
    const sharedPidResult = (() => {
      try {
        return execFileSync("bash", [join(scriptsDir, "pre-edit-check.sh")], {
          cwd: linked, encoding: "utf8", env: { ...process.env, OPENCODE_SESSION_ID: "ses_other_fixture" },
        });
      } catch (error) {
        return String(error.stdout) + String(error.stderr);
      }
    })();
    assert.match(sharedPidResult, /WORKTREE_OWNERSHIP_CONFLICT=true/);
    assert.equal(owner(), `${runtime.pid}|ses_caller_fixture`);

    // A transaction error must fail closed without asserting another live owner
    // or inviting the same session to create a duplicate worktree.
    execFileSync("sqlite3", [overrides.WORKTREE_REGISTRY_DB,
      "CREATE TRIGGER reject_write BEFORE UPDATE ON worktree_owners BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;"]);
    const unavailable = await tool.execute({ workdir: linked }, { sessionID: "ses_caller_fixture" });
    assert.match(unavailable, /WORKTREE_OWNERSHIP_UNAVAILABLE=true/);
    assert.match(unavailable, /WORKTREE_OWNERSHIP_ERROR_STAGE=write/);
    assert.doesNotMatch(unavailable, /WORKTREE_OWNERSHIP_CONFLICT=true|fixture failure/);
    assert.equal(owner(), `${runtime.pid}|ses_caller_fixture`);
  } finally {
    runtime.kill();
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    rmSync(root, { recursive: true, force: true });
  }
});

for (const [version, sessionEvent] of [
  ["V1 info", (sessionID) => ({ properties: { info: { id: sessionID } } })],
  ["V1 sessionID", (sessionID) => ({ properties: { sessionID } })],
  ["V2 data", (sessionID) => ({ data: { sessionID } })],
]) {
  test(`deleted session releases only its fallback server generation (${version})`,
    () => assertSessionOwnershipRelease(sessionEvent));
}

async function assertSessionOwnershipRelease(sessionEvent) {
  const root = mkdtempSync(join(tmpdir(), "gh36069-session-release-"));
  const repo = join(root, "repo");
  const linked = join(root, "linked");
  const database = join(root, "registry.db");
  const saved = process.env.WORKTREE_REGISTRY_DB;
  process.env.WORKTREE_REGISTRY_DB = database;
  const claim = (session) => execFileSync("bash", ["-c",
    'source "$1"; claim_worktree_ownership "$2" bugfix/session --owner-pid "$3" --session "$4"',
    "fixture", join(scriptsDir, "shared-constants.sh"), linked, String(process.pid), session,
  ], { encoding: "utf8", env: { ...process.env, OPENCODE_SESSION_ID: session } });
  const sql = (query) => execFileSync("sqlite3", [database, query], { encoding: "utf8" }).trim();
  try {
    mkdirSync(repo);
    git(repo, ["init", "--initial-branch=main"]);
    git(repo, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
      "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture"]);
    git(repo, ["worktree", "add", "-b", "bugfix/session", linked]);
    claim("ses_first");
    assert.throws(() => claim("ses_next"), "live session must fence the next session");
    await releasePreEditSessionOwnership({ event: {
      type: "session.idle", ...sessionEvent("ses_first"),
    } });
    assert.equal(sql("SELECT count(*) FROM worktree_owners;"), "1");
    await releasePreEditSessionOwnership({ event: {
      type: "session.deleted", ...sessionEvent("ses_other"),
    } });
    assert.equal(sql("SELECT count(*) FROM worktree_owners;"), "1");
    // Even an equal PID/session must not release a replacement generation.
    sql("UPDATE worktree_owners SET owner_process_start='stale-generation';");
    await releasePreEditSessionOwnership({ event: {
      type: "session.deleted", ...sessionEvent("ses_first"),
    } });
    assert.equal(sql("SELECT count(*) FROM worktree_owners;"), "1");
    claim("ses_first");
    // A row transferred to a different runtime PID must survive server cleanup.
    sql("INSERT INTO worktree_owners SELECT worktree_path || '-other', branch, 1, owner_session, owner_batch, task_id, owner_comm, created_at, owner_process_start, owner_dead_seen_at FROM worktree_owners;");
    await releasePreEditSessionOwnership({ event: {
      type: "session.deleted", ...sessionEvent("ses_first"),
    } });
    assert.equal(sql("SELECT count(*) FROM worktree_owners;"), "1");
    assert.equal(sql("SELECT owner_pid FROM worktree_owners;"), "1");
    claim("ses_next");
    assert.equal(sql(`SELECT owner_session FROM worktree_owners WHERE owner_pid=${process.pid};`), "ses_next");
  } finally {
    if (saved === undefined) delete process.env.WORKTREE_REGISTRY_DB;
    else process.env.WORKTREE_REGISTRY_DB = saved;
    rmSync(root, { recursive: true, force: true });
  }
}

test("inherited ownership requires matching generation evidence", async () => {
  const root = mkdtempSync(join(tmpdir(), "gh36068-owner-generation-"));
  const runtime = spawn("sleep", ["120"]);
  const keys = ["OPENCODE_PID", "OPENCODE_PID_START_IDENTITY", "OPENCODE_SESSION_ID"];
  const saved = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
  try {
    const script = join(root, "owner.sh");
    writeFileSync(script, 'printf "%s\\n%s\\n" "$OPENCODE_PID" "$OPENCODE_PID_START_IDENTITY"\n');
    process.env.OPENCODE_PID = String(runtime.pid);
    process.env.OPENCODE_SESSION_ID = "ses_generation_fixture";
    const identity = processStartIdentity(runtime.pid);
    assert.ok(identity, "fixture process must have generation evidence");
    for (const proof of [undefined, "", `${identity} stale`, identity]) {
      if (proof === undefined) delete process.env.OPENCODE_PID_START_IDENTITY;
      else process.env.OPENCODE_PID_START_IDENTITY = proof;
      const result = await runPreEditCheck(script, [], root, 5000,
        { sessionID: "ses_generation_fixture" });
      assert.equal(result.code, 0);
      // Unproven inherited identities fall back to the plugin's own runtime
      // generation, never to the inherited PID or an empty owner (GH#36430).
      const expected = proof === identity ? runtime.pid : process.pid;
      assert.equal(result.stdout.trim(), `${expected}\n${processStartIdentity(expected)}`);
    }
  } finally {
    runtime.kill();
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    rmSync(root, { recursive: true, force: true });
  }
});

test("pre-edit checks both repositories and trusts configured offloaded worktrees", async (t) => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "pre-edit-workspace-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const workspace = join(root, "Git");
  const session = join(workspace, "session");
  const repo = join(workspace, "target");
  const external = join(root, "external");
  const base = join(root, "volume");
  const linked = join(base, "linked");
  const foreign = join(base, "foreign");
  const config = join(root, "repos.json");
  for (const dir of [session, repo, external]) {
    mkdirSync(dir, { recursive: true });
    git(dir, ["init", "--initial-branch=main"]);
  }
  for (const [dir, target] of [[repo, linked], [external, foreign]]) {
    git(dir, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
      "commit", "--allow-empty", "-m", "fixture"]);
    git(dir, ["worktree", "add", "-b", "bugfix/workspace", target]);
  }

  const overrides = {
    HOME: root, AIDEVOPS_GIT_WORKSPACE_ROOT: workspace, AIDEVOPS_REPOS_JSON: config,
    AIDEVOPS_WORKTREE_BASE_DIR: "", AIDEVOPS_WORKTREES_DIR: "",
    WORKTREE_REGISTRY_DIR: join(root, "registry"),
    WORKTREE_REGISTRY_DB: join(root, "registry", "owners.db"),
    OPENCODE_PID: String(process.pid), OPENCODE_PID_START_IDENTITY: processStartIdentity(process.pid),
    OPENCODE_SESSION_ID: "ses_workspace_fixture", FULL_LOOP_HEADLESS: "false",
  };
  const saved = Object.keys(overrides).map(key => [key, process.env[key]]);
  t.after(() => {
    for (const [key, value] of saved) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
  Object.assign(process.env, overrides);
  const tool = createTools(scriptsDir, () => "").aidevops_pre_edit_check;
  const check = (workdir, directory = session) =>
    tool.execute({ workdir }, { directory, sessionID: overrides.OPENCODE_SESSION_ID });
  const assertTargetDenied = (output) => {
    assert.match(output, /Pre-edit check exit 1:/);
    assert.match(output, /BLOCKED/);
    assert.match(output, /ACTION_REQUIRED=include_worktree_in_git_workspace/);
    assert.match(output, /HINT: .*AIDEVOPS_GIT_WORKSPACE_ROOT.*worktree-helper\.sh/);
  };
  assertTargetDenied(await check(linked));
  process.env.AIDEVOPS_WORKTREE_BASE_DIR = base;
  assertTargetDenied(await check(foreign));
  assert.match(await check(linked, external), /ACTION_REQUIRED=run_session_inside_git_workspace/);
  const passed = /Pre-edit check PASSED \(exit 0\)/;
  assert.match(await check(linked), passed);
  delete process.env.AIDEVOPS_WORKTREE_BASE_DIR;
  assert.match(await check(linked, repo), passed);
  writeFileSync(config, JSON.stringify({ worktree_base_dir: base }));
  assert.match(await check(linked), passed);
  rmSync(config);
  symlinkSync(base, join(workspace, "_worktrees"), "dir");
  assert.match(await check(linked), passed);
});

test("pre-edit tool validates the explicitly targeted Git worktree", async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "t27909-pre-edit-tool-")));
  const repo = join(root, "repo");
  const linked = join(root, "linked");
  const otherLinked = join(root, "other-linked");
  const nonGit = join(root, "not-git");
  const injectionMarker = join(root, "injected");
  const keys = ["OPENCODE_PID", "OPENCODE_PID_START_IDENTITY", "OPENCODE_SESSION_ID",
    "AIDEVOPS_GIT_WORKSPACE_ROOT", "AIDEVOPS_SESSION_PROJECT_DIR"];
  const saved = keys.map(key => process.env[key]);

  try {
    process.env.OPENCODE_PID = String(process.pid);
    process.env.OPENCODE_PID_START_IDENTITY = processStartIdentity(process.pid);
    process.env.OPENCODE_SESSION_ID = "ses_target_fixture";
    process.env.AIDEVOPS_GIT_WORKSPACE_ROOT = root;
    process.env.AIDEVOPS_SESSION_PROJECT_DIR = root;
    mkdirSync(repo);
    mkdirSync(nonGit);
    git(repo, ["init", "--initial-branch=main"]);
    git(repo, ["config", "user.email", "test@example.invalid"]);
    git(repo, ["config", "user.name", "Test"]);
    git(repo, ["config", "commit.gpgsign", "false"]);
    writeFileSync(join(repo, "README.md"), "fixture\n");
    git(repo, ["add", "README.md"]);
    git(repo, ["commit", "--no-gpg-sign", "-m", "init"]);
    git(repo, ["worktree", "add", "-b", "bugfix/fixture", linked]);
    git(repo, ["worktree", "add", "-b", "bugfix/other-fixture", otherLinked]);

    const preEditTool = createTools(scriptsDir, () => "").aidevops_pre_edit_check;
    const canonicalResult = await preEditTool.execute({ workdir: repo });
    assert.match(canonicalResult, /Pre-edit check exit [12]:/);
    assert.match(canonicalResult, /create a worktree/i);

    const linkedResult = await preEditTool.execute({
      workdir: linked,
      task: `fix fixture '; touch ${injectionMarker}`,
    }, { sessionID: "ses_target_fixture" });
    assert.match(linkedResult, /Pre-edit check PASSED \(exit 0\)/);
    assert.equal(existsSync(injectionMarker), false, "task text must remain one argv value");

    const otherLinkedResult = await preEditTool.execute({
      workdir: linked,
      targetPaths: [join(otherLinked, "README.md")],
    }, { sessionID: "ses_target_fixture" });
    assert.match(otherLinkedResult, /Pre-edit check PASSED \(exit 0\)/);
    assert.match(otherLinkedResult, /bugfix\/other-fixture/);
    assert.doesNotMatch(otherLinkedResult, /bugfix\/fixture[^-]/);

    const multipleWorktreesResult = await preEditTool.execute({
      workdir: linked,
      targetPaths: [join(linked, "README.md"), join(otherLinked, "README.md")],
    });
    assert.match(multipleWorktreesResult, /explicit repository targets span multiple worktrees/);
    assert.doesNotMatch(multipleWorktreesResult, /Pre-edit check PASSED/);

    const invalidResult = await preEditTool.execute({ workdir: nonGit, task: "fix fixture" });
    assert.match(invalidResult, /target workdir must resolve to an existing Git worktree/);
    assert.match(invalidResult, /Do not retry with this workdir/);
    assert.match(invalidResult, /omit workdir .* and pass absolute targetPaths/);

    const worktreesBefore = git(repo, ["worktree", "list", "--porcelain"]);
    const externalResult = await preEditTool.execute({
      workdir: repo,
      task: "update personal configuration",
      targetPaths: [join(nonGit, "custom.sh"), join(root, "LaunchAgents", "fixture.plist")],
    });
    assert.match(externalResult, /Git isolation not applicable/);
    assert.match(externalResult, /does not authorize file writes/);
    assert.equal(git(repo, ["worktree", "list", "--porcelain"]), worktreesBefore);

    const repositoryResult = await preEditTool.execute({
      workdir: repo,
      targetPaths: [join(repo, "nested", "..", "README.md")],
    });
    assert.match(repositoryResult, /Pre-edit check exit [12]:/);
    assert.doesNotMatch(repositoryResult, /Git isolation not applicable/);

    const mixedResult = await preEditTool.execute({
      workdir: repo,
      targetPaths: [join(nonGit, "custom.sh"), join(repo, "README.md")],
    });
    assert.match(mixedResult, /Pre-edit check exit [12]:/);
    assert.doesNotMatch(mixedResult, /Git isolation not applicable/);

    const linkedToCanonicalResult = await preEditTool.execute({
      workdir: linked,
      targetPaths: [join(repo, "README.md")],
    });
    assert.match(linkedToCanonicalResult, /failed closed/);
    assert.doesNotMatch(linkedToCanonicalResult, /Pre-edit check PASSED/);

    const symlinkEscape = join(repo, "external-link");
    symlinkSync(nonGit, symlinkEscape);
    const symlinkResult = await preEditTool.execute({
      workdir: repo,
      targetPaths: [join(symlinkEscape, "custom.sh")],
    });
    assert.match(symlinkResult, /failed closed/);
    assert.doesNotMatch(symlinkResult, /Git isolation not applicable/);

    const traversalResult = await preEditTool.execute({
      workdir: repo,
      targetPaths: ["../not-git/custom.sh"],
    });
    assert.match(traversalResult, /parent traversal.*ambiguous/);
    assert.doesNotMatch(traversalResult, /Git isolation not applicable/);

    const repositoryLink = join(nonGit, "repository-link");
    symlinkSync(repo, repositoryLink);
    const repositorySymlinkResult = await preEditTool.execute({
      workdir: repo,
      targetPaths: [join(repositoryLink, "README.md")],
    });
    assert.match(repositorySymlinkResult, /Pre-edit check exit [12]:/);
    assert.doesNotMatch(repositorySymlinkResult, /Git isolation not applicable/);

    const malformedResult = await preEditTool.execute({ workdir: repo, targetPaths: [""] });
    assert.match(malformedResult, /failed closed/);
    const malformedArrayResult = await preEditTool.execute({ workdir: repo, targetPaths: {} });
    assert.match(malformedArrayResult, /targetPaths must be an array/);
  } finally {
    keys.forEach((key, index) => {
      if (saved[index] === undefined) delete process.env[key];
      else process.env[key] = saved[index];
    });
    rmSync(root, { recursive: true, force: true });
  }
});

test("slow loop-mode creation is reported exactly once beyond the former timeout", { timeout: 30000 }, async () => {
  const root = mkdtempSync(join(tmpdir(), "t28080-pre-edit-slow-"));
  const repo = join(root, "repo");
  const linked = join(root, "slow-linked");
  const fixtureScripts = join(root, "scripts");
  const keys = ["OPENCODE_PID", "OPENCODE_PID_START_IDENTITY", "OPENCODE_SESSION_ID"];
  const saved = keys.map(key => process.env[key]);

  try {
    process.env.OPENCODE_PID = String(process.pid);
    process.env.OPENCODE_PID_START_IDENTITY = processStartIdentity(process.pid);
    process.env.OPENCODE_SESSION_ID = "ses_pre_edit_fixture";
    mkdirSync(repo);
    mkdirSync(fixtureScripts);
    symlinkSync(join(scriptsDir, "worker-lifecycle-session-helper.py"),
      join(fixtureScripts, "worker-lifecycle-session-helper.py"));
    git(repo, ["init", "--initial-branch=main"]);
    git(repo, ["config", "user.email", "test@example.invalid"]);
    git(repo, ["config", "user.name", "Test"]);
    git(repo, ["config", "commit.gpgsign", "false"]);
    writeFileSync(join(repo, "README.md"), "fixture\n");
    git(repo, ["add", "README.md"]);
    git(repo, ["commit", "--no-gpg-sign", "-m", "init"]);
    writeFileSync(join(fixtureScripts, "pre-edit-check.sh"), `#!/usr/bin/env bash
set -eu
[[ "\${OPENCODE_SESSION_ID:-}" == "ses_pre_edit_fixture" ]] || exit 9
[[ "\${OPENCODE_PID:-}" =~ ^[0-9]+$ ]] || exit 10
linked=${JSON.stringify(linked)}
if ! git -C "$PWD" show-ref --verify --quiet refs/heads/bugfix/slow-fixture; then
  sleep 10.1
  git -C "$PWD" worktree add -q -b bugfix/slow-fixture "$linked"
fi
printf 'LOOP_DECISION=worktree_created\\nWORKTREE_PATH=%s\\nNEXT_STEP: cd to the worktree path and continue implementation there.\\n' "$linked"
`);

    const preEditTool = createTools(fixtureScripts, () => "").aidevops_pre_edit_check;
    const context = { sessionID: "ses_pre_edit_fixture" };
    const firstResult = await preEditTool.execute({ workdir: repo, task: "fix slow fixture" }, context);
    const secondResult = await preEditTool.execute({ workdir: repo, task: "fix slow fixture" }, context);

    assert.match(firstResult, /Pre-edit check PASSED \(exit 0\)/);
    assert.match(firstResult, new RegExp(`WORKTREE_PATH=${linked.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}`));
    assert.match(secondResult, /Pre-edit check PASSED \(exit 0\)/);
    const worktreeList = git(repo, ["worktree", "list", "--porcelain"]);
    assert.equal(worktreeList.split("branch refs/heads/bugfix/slow-fixture").length - 1, 1);
  } finally {
    keys.forEach((key, index) => {
      if (saved[index] === undefined) delete process.env[key];
      else process.env[key] = saved[index];
    });
    rmSync(root, { recursive: true, force: true });
  }
});

test("timeout is explicit and terminates the complete fixture process tree", async () => {
  const root = mkdtempSync(join(tmpdir(), "t28080-pre-edit-timeout-"));
  const repo = join(root, "repo");
  const fixtureScripts = join(root, "scripts");
  const lateMarker = join(root, "late-side-effect");

  try {
    mkdirSync(repo);
    mkdirSync(fixtureScripts);
    git(repo, ["init", "--initial-branch=main"]);
    writeFileSync(join(fixtureScripts, "pre-edit-check.sh"), `#!/usr/bin/env bash
sleep 0.2
touch ${JSON.stringify(lateMarker)}
`);
    const preEditTool = createTools(fixtureScripts, () => "", { preEditTimeoutMs: 25 }).aidevops_pre_edit_check;
    const result = await preEditTool.execute({ workdir: repo, task: "fix timeout fixture" });

    assert.match(result, /Pre-edit check TIMED OUT after 25ms/);
    await new Promise((resolvePromise) => setTimeout(resolvePromise, 300));
    assert.equal(existsSync(lateMarker), false, "timed-out descendants must not complete side effects");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
