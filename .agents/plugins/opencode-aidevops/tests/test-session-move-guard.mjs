// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43224: sessions stay out of disposable linked worktrees and return to the
// canonical checkout when their worktree is removed.

import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  assertSessionMoveAllowed,
  linkedWorktreeInfo,
  rewriteSessionMoveHint,
  SESSION_ROOT_RULE,
} from "../session-move-guard.mjs";
import { createSessionRootRecovery, RECOVERY_RETRY_MS } from "../session-root-recovery.mjs";

const CODE_MODE_HINT = "When you create a worktree outside the current working directory and intend to use it as your primary working directory, consider using `execute` to call `tools.opencode.session.move` and make the worktree the session's working directory.";
const DIRECT_HINT = "When you create a worktree outside the current working directory and intend to use it as your primary working directory, consider calling `opencode_session_move` to make the worktree the session's working directory.";

function git(cwd, ...args) {
  execFileSync("git", ["-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args],
    { cwd, stdio: "ignore" });
}

function fixture(t) {
  const base = realpathSync(mkdtempSync(join(tmpdir(), "aidevops-session-move-")));
  t.after(() => rmSync(base, { recursive: true, force: true }));
  const canonical = join(base, "repo");
  const linked = join(base, "_worktrees", "repo-feature");
  const plain = join(base, "plain");
  mkdirSync(canonical);
  mkdirSync(plain);
  git(canonical, "init", "-q");
  git(canonical, "commit", "-q", "--allow-empty", "-m", "init");
  git(canonical, "worktree", "add", "-q", "-b", "feature", linked);
  mkdirSync(join(linked, "sub"));
  return { canonical, linked, plain };
}

const sessions = (map) => async (sessionID) => map[sessionID];

test("linkedWorktreeInfo distinguishes linked worktrees from canonical and non-Git directories", (t) => {
  const { canonical, linked, plain } = fixture(t);
  assert.deepEqual(linkedWorktreeInfo(join(linked, "sub")), { root: linked, canonical });
  assert.equal(linkedWorktreeInfo(canonical), null);
  assert.equal(linkedWorktreeInfo(plain), null);
  assert.equal(linkedWorktreeInfo(join(plain, "missing")), null);
});

test("session.move into a linked worktree is blocked; other moves pass", async (t) => {
  const { canonical, linked, plain } = fixture(t);
  const getSession = sessions({ root: { location: { directory: canonical } }, inside: { directory: linked } });
  const move = (directory, sessionID = "root", tool = "opencode_session_move") => assertSessionMoveAllowed(
    { tool, sessionID, input: { directory } }, { getSession });

  await assert.rejects(move(linked), /blocked moving this session into the linked worktree/);
  await assert.rejects(move("../_worktrees/repo-feature/sub"), /workdir/);
  await assert.rejects(move(linked, "root", "opencode.session.move"), /linked worktree/);
  await move(canonical);
  await move(plain);
  await move(join(linked, "sub"), "inside");
  await move(linked, "root", "shell");
});

test("the runtime move hint is replaced once and index positions are kept", () => {
  const system = ["base prompt", CODE_MODE_HINT, `env block\n${DIRECT_HINT}`, "tail"];
  assert.equal(rewriteSessionMoveHint(system), 2);
  assert.equal(system.length, 4);
  assert.equal(system[0], "base prompt");
  assert.equal(system[1], SESSION_ROOT_RULE);
  assert.equal(system[2], "env block");
  assert.equal(system[3], "tail");
  assert.equal(rewriteSessionMoveHint(system), 0);
});

test("a root session returns to the canonical checkout after its worktree is removed", async (t) => {
  const { canonical, linked } = fixture(t);
  const moves = [];
  const info = { root: { location: { directory: linked } } };
  const recovery = createSessionRootRecovery({
    getSession: sessions(info), moveSession: async (input) => moves.push(input),
  });

  await recovery.toolBefore({ tool: "shell", sessionID: "root" });
  assert.equal(moves.length, 0, "a live worktree is only remembered");
  git(canonical, "worktree", "remove", "--force", linked);
  await recovery.toolAfter({ tool: "shell", sessionID: "root" });
  assert.deepEqual(moves, [{ sessionID: "root", directory: canonical, delivery: "steer" }]);
  await recovery.prompt({ sessionID: "root" });
  assert.equal(moves.length, 1, "a successful recovery is not repeated");
});

test("a failed recovery is retried after the retry interval, then not repeated", async (t) => {
  const { canonical, linked } = fixture(t);
  git(canonical, "worktree", "remove", "--force", linked);
  let clock = 0;
  let failures = 1;
  const moves = [];
  const recovery = createSessionRootRecovery({
    getSession: sessions({ root: { location: { directory: linked } } }),
    moveSession: async (input) => {
      moves.push(input);
      if (failures-- > 0) throw new Error("move rejected");
    },
    projectDirectory: canonical,
    now: () => clock,
  });

  assert.equal(await recovery.sync("root", "prompt"), false);
  clock = RECOVERY_RETRY_MS - 1;
  assert.equal(await recovery.sync("root", "prompt"), false);
  assert.equal(moves.length, 1, "no retry inside the interval");
  clock = RECOVERY_RETRY_MS;
  assert.equal(await recovery.sync("root", "prompt"), true);
  clock += RECOVERY_RETRY_MS * 10;
  await recovery.sync("root", "prompt");
  assert.equal(moves.length, 2);
});

test("recovery falls back to the project directory and skips workers and child sessions", async (t) => {
  const { canonical, linked } = fixture(t);
  git(canonical, "worktree", "remove", "--force", linked);
  const info = {
    root: { location: { directory: linked } },
    child: { parentID: "root", location: { directory: linked } },
  };
  const moves = [];
  const recovery = createSessionRootRecovery({
    getSession: sessions(info), moveSession: async (input) => moves.push(input), projectDirectory: canonical,
  });
  await recovery.prompt({ sessionID: "child" });
  assert.equal(moves.length, 0);
  await recovery.prompt({ sessionID: "root" });
  assert.deepEqual(moves, [{ sessionID: "root", directory: canonical, delivery: "steer" }]);

  const workerMoves = [];
  const worker = createSessionRootRecovery({
    getSession: sessions(info), moveSession: async (input) => workerMoves.push(input),
    projectDirectory: canonical, isHeadless: () => true,
  });
  await worker.toolAfter({ tool: "shell", sessionID: "root" });
  assert.equal(workerMoves.length, 0);
});
