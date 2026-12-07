// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {createHash} from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {fileURLToPath} from "node:url";

const testDirectory = path.dirname(fileURLToPath(import.meta.url));
const repositoryRoot = path.resolve(testDirectory, "../../..");
const agentsDirectory = path.join(repositoryRoot, ".agents");
const runtimeHelper = path.join(agentsDirectory, "scripts/team-interface-buzz-runtime.py");
const mediaStoreHelper = path.join(agentsDirectory, "scripts/team-interface-buzz-media-store.py");
const buzzHelper = path.join(agentsDirectory, "scripts/buzz-desktop-helper.sh");

const nativeGitLookup = spawnSync("/bin/sh", ["-c", "command -p -v git"], {encoding: "utf8"});
const NATIVE_GIT = nativeGitLookup.stdout.trim();
assert.ok(nativeGitLookup.status === 0 && NATIVE_GIT, "Native Git is unavailable");

function runGit(cwd, args) {
  const result = spawnSync(NATIVE_GIT, ["-C", cwd, ...args], {encoding: "utf8"});
  assert.equal(result.status, 0, `git ${args.join(" ")} failed:\n${result.stderr}`);
  return result;
}

const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "aidevops-buzz-media-store-")));
try {
  const home = path.join(root, "home");
  const repoA = path.join(home, "Git", "project-a");
  const repoB = path.join(home, "Git", "project-b");
  const worktreeA = path.join(home, "Git", "_worktrees", "project-a-buzz");
  const mediaRoot = path.join(home, "ProjectMedia");
  const mediaRootB = path.join(home, "OtherMedia");
  const symlinkRoot = path.join(home, "MediaSymlink");
  const buzzMediaDir = path.join(root, "buzz-agent-media");
  const outsideDir = path.join(root, "outside");
  const sshDir = path.join(home, ".ssh");
  const aidevopsDir = path.join(home, ".aidevops");
  const reposPath = path.join(home, ".config", "aidevops", "repos.json");
  const auditLog = path.join(root, "audit", "buzz-media-store.jsonl");
  const overlayPath = path.join(root, "overlay.json");

  for (const dir of [
    repoA, repoB, mediaRoot, mediaRootB, buzzMediaDir, outsideDir, sshDir, aidevopsDir,
    path.dirname(reposPath), path.dirname(worktreeA),
  ]) {
    fs.mkdirSync(dir, {recursive: true, mode: 0o700});
  }
  fs.symlinkSync(mediaRoot, symlinkRoot, "dir");

  for (const repo of [repoA, repoB]) {
    runGit(repo, ["init", "-q"]);
    runGit(repo, ["config", "user.email", "test@example.invalid"]);
    runGit(repo, ["config", "user.name", "Test"]);
    fs.writeFileSync(path.join(repo, "README.md"), "# fixture\n");
    runGit(repo, ["add", "README.md"]);
    runGit(repo, ["commit", "-qm", "init"]);
  }
  runGit(repoA, ["worktree", "add", "-q", "-b", "buzz-test", worktreeA]);

  fs.writeFileSync(overlayPath, JSON.stringify({
    agent: {agent_id: "agent.build-plus"},
    context: {
      conversation_ref: "conversation:buzz-runtime-fixture",
      correlation_ref: "correlation:buzz-runtime-fixture",
    },
  }));

  const homeRel = (...parts) => ["~", ...parts].join("/");
  const writeRepos = (entries) => {
    fs.writeFileSync(reposPath, `${JSON.stringify({initialized_repos: entries}, null, 2)}\n`, {mode: 0o600});
  };

  // 1. Launch-time prepare-desktop validation accepts safe buzz_media_roots.
  writeRepos([
    {slug: "owner/project-a", path: homeRel("Git", "project-a"), buzz_media_roots: [homeRel("ProjectMedia")]},
    {slug: "owner/project-b", path: homeRel("Git", "project-b"), buzz_media_roots: [homeRel("OtherMedia")]},
  ]);
  const desktopOut = path.join(root, "desktop-ok");
  fs.mkdirSync(desktopOut, {mode: 0o700});
  const okPrepare = spawnSync("python3", [
    runtimeHelper, "prepare-desktop",
    "--agents-dir", agentsDirectory,
    "--output-dir", desktopOut,
    "--member", "build-plus-test-host",
    "--project-root", repoA,
    "--repos", reposPath,
  ], {
    encoding: "utf8",
    env: {...process.env, HOME: home, AIDEVOPS_BUZZ_HOST_SLUG: "test-host"},
  });
  assert.equal(okPrepare.status, 0, okPrepare.stderr);

  // 2. Launch-time prepare-desktop rejects unsafe buzz_media_roots with clear errors.
  for (const [label, badRoots] of [
    ["symlink", [symlinkRoot]],
    ["ssh", ["~/.ssh"]],
    ["aidevops", ["~/.aidevops"]],
    ["other-repo", [homeRel("Git", "project-b")]],
    ["home", ["~"]],
    ["traversal", [homeRel("ProjectMedia", "..", ".ssh")]],
    ["too-many", Array.from({length: 6}, () => homeRel("ProjectMedia"))],
  ]) {
    writeRepos([
      {slug: "owner/project-a", path: homeRel("Git", "project-a"), buzz_media_roots: badRoots},
      {slug: "owner/project-b", path: homeRel("Git", "project-b")},
    ]);
    const badPrepare = spawnSync("python3", [
      runtimeHelper, "prepare-desktop",
      "--agents-dir", agentsDirectory,
      "--output-dir", desktopOut,
      "--member", "build-plus-test-host",
      "--project-root", repoA,
      "--repos", reposPath,
    ], {
      encoding: "utf8",
      env: {...process.env, HOME: home, AIDEVOPS_BUZZ_HOST_SLUG: "test-host"},
    });
    assert.notEqual(badPrepare.status, 0, `${label} must fail prepare-desktop`);
    assert.match(badPrepare.stderr, /buzz_media_roots/, `${label} must report clear buzz_media_roots error`);
  }

  // 3. Valid filing through buzz-desktop-helper.sh media-store from Buzz media dir into linked worktree's declared root.
  writeRepos([
    {slug: "owner/project-a", path: homeRel("Git", "project-a"), buzz_media_roots: [homeRel("ProjectMedia")]},
    {slug: "owner/project-b", path: homeRel("Git", "project-b"), buzz_media_roots: [homeRel("OtherMedia")]},
  ]);
  const pngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x01, 0x02, 0x03]);
  const expectedSha = createHash("sha256").update(pngBytes).digest("hex");
  const buzzImage = path.join(buzzMediaDir, `${expectedSha}.png`);
  fs.writeFileSync(buzzImage, pngBytes);

  const storeResult = spawnSync("bash", [
    buzzHelper, "media-store",
    "--source", buzzImage,
    "--dest", "refs/exterior/front.png",
    "--project", worktreeA,
    "--repos", reposPath,
    "--buzz-media-dir", buzzMediaDir,
    "--audit-log", auditLog,
    "--event-id", "buzz-evt-001",
  ], {
    encoding: "utf8",
    env: {
      ...process.env,
      HOME: home,
      AIDEVOPS_TEAM_INTERFACE_OVERLAY: overlayPath,
    },
  });
  assert.equal(storeResult.status, 0, storeResult.stderr);
  const payload = JSON.parse(storeResult.stdout);
  assert.equal(payload.sha256, expectedSha);
  assert.equal(payload.bytes, pngBytes.length);
  assert.equal(payload.relative_path, "refs/exterior/front.png");
  assert.deepEqual(fs.readFileSync(path.join(mediaRoot, "refs/exterior/front.png")), pngBytes);

  const auditLines = fs.readFileSync(auditLog, "utf8").trim().split("\n").map((line) => JSON.parse(line));
  assert.equal(auditLines.length, 1);
  assert.equal(auditLines[0].event_id, "buzz-evt-001");
  assert.equal(auditLines[0].sha256, expectedSha);
  assert.equal(auditLines[0].agent_id, "agent.build-plus");
  assert.equal(auditLines[0].correlation_ref, "correlation:buzz-runtime-fixture");

  // 4. Negative trust-boundary tests for media-store helper.
  const outsideFile = path.join(outsideDir, "secret.png");
  fs.writeFileSync(outsideFile, pngBytes);
  const symlinkInsideMedia = path.join(mediaRoot, "escape-dir");
  fs.symlinkSync(outsideDir, symlinkInsideMedia, "dir");
  const envFile = path.join(worktreeA, ".env");
  fs.writeFileSync(envFile, "SECRET=1\n");

  const runStore = (args) => spawnSync("python3", [
    mediaStoreHelper,
    "--project", worktreeA,
    "--repos", reposPath,
    "--buzz-media-dir", buzzMediaDir,
    "--audit-log", auditLog,
    ...args,
  ], {encoding: "utf8", env: {...process.env, HOME: home}});

  for (const [label, args] of [
    ["outside-source", ["--source", outsideFile, "--dest", "a.png"]],
    ["dotenv-source", ["--source", envFile, "--dest", "leak.txt"]],
    ["other-project-root", ["--source", buzzImage, "--dest", "a.png", "--root", mediaRootB]],
    ["dest-traversal", ["--source", buzzImage, "--dest", "../escape.png"]],
    ["dest-symlink-parent", ["--source", buzzImage, "--dest", "escape-dir/pwn.png"]],
    ["dest-dotenv", ["--source", buzzImage, "--dest", ".env"]],
    ["bad-event-id", ["--source", buzzImage, "--dest", "ok.png", "--event-id", "bad event\nid"]],
  ]) {
    const failed = runStore(args);
    assert.notEqual(failed.status, 0, `${label} must be rejected`);
  }

  // 5. Project without buzz_media_roots stays denied by default.
  writeRepos([{slug: "owner/project-a", path: homeRel("Git", "project-a")}]);
  const deniedDefault = runStore(["--source", buzzImage, "--dest", "a.png"]);
  assert.notEqual(deniedDefault.status, 0);
  assert.match(deniedDefault.stderr, /no buzz_media_roots declared/);
} finally {
  fs.rmSync(root, {recursive: true, force: true});
}

console.log("PASS: Buzz declared media roots validation and bounded media-store helper");
