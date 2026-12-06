// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import assert from "node:assert/strict";
import {spawn, spawnSync} from "node:child_process";
import {once} from "node:events";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {fileURLToPath} from "node:url";

const testDirectory = path.dirname(fileURLToPath(import.meta.url));
const repositoryRoot = fs.realpathSync(path.resolve(testDirectory, "../../..")); // nosemgrep
const agentsDirectory = path.join(repositoryRoot, ".agents");
const runtimeHelper = path.join(agentsDirectory, "scripts/team-interface-buzz-runtime.py");
const privateTempParent = process.env.AIDEVOPS_TEMP_DIR
  || path.join(os.homedir(), ".aidevops/.agent-workspace/tmp");
// Child processes belong to the fixture, not the invoking runtime's registry.
// Apply deliberate fixture overrides after filtering, without mutating the parent.
const fixtureEnvironment = {...process.env};
const inheritedExactKeys = new Set([
  "OPENCODE_SESSION_ID",
  "AIDEVOPS_OPENCODE_SESSION_ID",
  // Remote interactive mode rejects inherited inline config injected by a host OpenCode session.
  "OPENCODE_CONFIG_CONTENT",
]);
const inheritedKeyPrefixes = ["AIDEVOPS_LIFECYCLE_", "OPENCODE_PID"];
for (const key of Object.keys(fixtureEnvironment)) {
  if (inheritedExactKeys.has(key) || inheritedKeyPrefixes.some((prefix) => key.startsWith(prefix))) {
    delete fixtureEnvironment[key];
  }
}

// Resolve native Git from the system default PATH (portable to non-FHS hosts).
const nativeGitLookup = spawnSync("/bin/sh", ["-c", "command -p -v git"], {encoding: "utf8"});
const NATIVE_GIT = nativeGitLookup.stdout.trim();
assert.ok(nativeGitLookup.status === 0 && NATIVE_GIT, "Native Git is unavailable on the system PATH");

// Explicit env override wins; otherwise scale 60s by 1-minute load per CPU (idle hosts
// keep 60s), capped at 10x. Installed OpenCode startup is slow under load.
function resolveAcpTimeoutMs() {
  const override = Number(process.env.AIDEVOPS_TEST_ACP_TIMEOUT_MS);
  if (Number.isFinite(override) && override > 0) return override;
  const loadPerCpu = os.loadavg()[0] / Math.max(1, os.cpus().length);
  return Math.round(60000 * Math.min(10, Math.max(1, Math.ceil(loadPerCpu))));
}
const acpTimeoutMs = resolveAcpTimeoutMs();

function requireSuccess(result, label) {
  assert.equal(result.status, 0, `${label} failed:\n${result.stderr || result.error || "unknown error"}`);
  return result;
}

function git(cwd, argumentsList, label) {
  return requireSuccess(spawnSync(NATIVE_GIT, ["-C", cwd, ...argumentsList], {
    encoding: "utf8",
    env: fixtureEnvironment,
  }), label);
}

// "close" fires after stdout/stderr drain; bound the wait in case a grandchild holds the pipes.
function exitAfterDrain(child) {
  const exitedRaw = once(child, "exit");
  const closed = once(child, "close");
  return exitedRaw.then(async (result) => {
    await Promise.race([
      closed,
      new Promise((resolveDrain) => setTimeout(resolveDrain, 2000).unref()),
    ]);
    return result;
  });
}

function captureStderr(child, tail) {
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk) => {
    tail.stderr = `${tail.stderr}${chunk}`.slice(-(8 * 1024 * 1024));
  });
}

function parseJsonLines(stream, onMessage) {
  let buffer = "";
  stream.setEncoding("utf8");
  stream.on("data", (chunk) => {
    buffer += chunk;
    let newline = buffer.indexOf("\n");
    while (newline !== -1) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line) onMessage(JSON.parse(line));
      newline = buffer.indexOf("\n");
    }
  });
}

function timeoutError(id, stderr) {
  return new Error(
    `ACP response ${id} timed out after ${acpTimeoutMs}ms `
    + `(override with AIDEVOPS_TEST_ACP_TIMEOUT_MS; loadavg=${os.loadavg()[0].toFixed(1)}, `
    + `cpus=${os.cpus().length}); stderr tail:\n${stderr.slice(-4000)}`,
  );
}

function createResponseTracker(child, tail, exited) {
  const responses = [];
  const waiters = new Map();
  let exitFailure;
  parseJsonLines(child.stdout, (message) => {
    responses.push(message);
    waiters.get(message.id)?.(message);
    waiters.delete(message.id);
  });
  // Fail fast with the child's stderr if it exits before answering, instead of waiting out the budget.
  const exitWatcher = exited.then(([code, signal]) => {
    exitFailure = `ACP child exited (code=${code}, signal=${signal}) before responding; stderr tail:\n${tail.stderr.slice(-4000)}`;
    for (const waiter of [...waiters.values()]) waiter({error: {message: exitFailure}});
    waiters.clear();
  });
  const findSettled = (id) => {
    const existing = responses.find((message) => message.id === id);
    if (existing) return existing;
    return exitFailure ? {error: {message: exitFailure}} : undefined;
  };
  const waitForResponse = (id) => new Promise((resolveResponse, rejectResponse) => {
    const settled = findSettled(id);
    if (settled) {
      resolveResponse(settled);
      return;
    }
    const timer = setTimeout(() => {
      waiters.delete(id);
      child.kill("SIGKILL");
      rejectResponse(timeoutError(id, tail.stderr));
    }, acpTimeoutMs);
    waiters.set(id, (message) => {
      clearTimeout(timer);
      resolveResponse(message);
    });
  });
  return {exitWatcher, responses, waitForResponse};
}

async function exchangeAcpStartup({command, cwd, environment, initialize, sessionNew, sessionPrompt}) {
  const child = spawn(command, [], {
    cwd,
    env: environment,
    stdio: ["pipe", "pipe", "pipe"],
  });
  const tail = {stderr: ""};
  captureStderr(child, tail);
  const exited = exitAfterDrain(child);
  const {exitWatcher, responses, waitForResponse} = createResponseTracker(child, tail, exited);
  child.stdin.write(`${JSON.stringify(initialize)}\n`);
  const initializeResponse = await waitForResponse(initialize.id);
  child.stdin.write(`${JSON.stringify(sessionNew)}\n`);
  const sessionResponse = await waitForResponse(sessionNew.id);
  const sessionId = sessionResponse?.result?.sessionId;
  assert.ok(sessionId, `ACP session/new omitted sessionId: ${JSON.stringify(sessionResponse)}`);
  const boundPrompt = structuredClone(sessionPrompt);
  boundPrompt.params.sessionId = sessionId;
  child.stdin.write(`${JSON.stringify(boundPrompt)}\n`);
  const promptResponse = await waitForResponse(boundPrompt.id);
  child.stdin.end();
  const killTimer = setTimeout(() => child.kill("SIGTERM"), 5000);
  await exitWatcher;
  clearTimeout(killTimer);
  return {initializeResponse, promptResponse, responses, sessionResponse, stderr: tail.stderr};
}

const version = spawnSync("opencode", ["--version"], {
  encoding: "utf8", env: fixtureEnvironment, timeout: 10000,
});
if (version.error?.code === "ENOENT") {
  process.stdout.write("Buzz installed startup canary skipped: opencode is unavailable\n");
  process.exit(0);
}
requireSuccess(version, "installed OpenCode version check");
assert.ok(fs.existsSync(path.join(os.homedir(), ".config/opencode/opencode.json")),
  "normal OpenCode config is required for the pinned runtime canary");

fs.mkdirSync(privateTempParent, {recursive: true, mode: 0o700}); // nosemgrep
const fixtureRoot = fs.realpathSync( // nosemgrep
  fs.mkdtempSync(path.join(privateTempParent, "buzz-installed-startup-")),
);
try {
  const appDataDirectory = path.join(fixtureRoot, "buzz-data");
  const callerDirectory = path.join(fixtureRoot, "non-git-caller");
  const canonicalRepository = path.join(fixtureRoot, "canonical-project");
  const fixtureHome = path.join(fixtureRoot, "home");
  const privateRuntimeTemp = path.join(fixtureRoot, "private-runtime-tmp");
  const workDirectory = path.join(fixtureRoot, "work");
  const worktreeBase = path.join(fixtureRoot, "worktrees");
  // GH#41521: persistent agent homes use their own base, kept beside the
  // generic base here so both stay inside the trusted fixture layout.
  const buzzWorktreeBase = path.join(worktreeBase, "buzz");
  const reposPath = path.join(fixtureRoot, "repos.json");
  fixtureEnvironment.AIDEVOPS_LIFECYCLE_STATE_DIR = path.join(fixtureRoot, "lifecycle-state");
  for (const directory of [
    appDataDirectory,
    callerDirectory,
    canonicalRepository,
    path.join(fixtureHome, ".config/aidevops"),
    privateRuntimeTemp,
    workDirectory,
    worktreeBase,
  ]) {
    fs.mkdirSync(directory, {recursive: true, mode: 0o700}); // nosemgrep
  }
  git(canonicalRepository, ["init", "--quiet", "--initial-branch=main"], "canonical repository initialization");
  fs.writeFileSync(path.join(canonicalRepository, "README.md"), "# Buzz startup canary\n", {mode: 0o600}); // nosemgrep
  git(canonicalRepository, ["add", "README.md"], "canonical repository staging");
  git(canonicalRepository, [
    "-c", "user.name=Aidevops Canary",
    "-c", "user.email=canary@example.invalid",
    "commit", "--quiet", "-m", "test: initialize Buzz startup canary",
  ], "canonical repository commit");
  fs.writeFileSync(reposPath, `${JSON.stringify({ // nosemgrep
    git_parent_dirs: [],
    initialized_repos: [{path: canonicalRepository, slug: "fixture/buzz-startup"}],
  })}\n`, {mode: 0o600});
  fs.copyFileSync(reposPath, path.join(fixtureHome, ".config/aidevops/repos.json")); // nosemgrep

  requireSuccess(spawnSync("python3", [
    runtimeHelper,
    "install",
    "--runtime", "interactive",
    "--project-root", canonicalRepository,
    "--repos", reposPath,
    "--app-data-dir", appDataDirectory,
  ], {
    encoding: "utf8",
    env: {...fixtureEnvironment, AIDEVOPS_BUZZ_RUNNING_OVERRIDE: "false"},
    timeout: 120000,
  }), "pinned Buzz runtime installation");

  const manifestPath = path.join(
    appDataDirectory,
    "custom_harnesses/aidevops-interactive-v1.json",
  );
  const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8")); // nosemgrep
  assert.equal(fs.realpathSync(manifest.command), manifest.command); // nosemgrep
  assert.equal(manifest.env.AIDEVOPS_REMOTE_REQUIRE_PINNED_RUNTIME, "1");
  const pinnedAgents = fs.realpathSync(manifest.env.AIDEVOPS_BUZZ_AGENTS_DIR); // nosemgrep
  assert.ok(manifest.command.startsWith(`${pinnedAgents}${path.sep}`));

  const hostSlug = `canary-${process.pid}`;
  const snapshot = requireSuccess(spawnSync("python3", [
    path.join(pinnedAgents, "scripts/team-interface-buzz-team-snapshot.py"),
    "generate",
    "--agents-dir", pinnedAgents,
  ], {
    encoding: "utf8",
    env: {...fixtureEnvironment, AIDEVOPS_BUZZ_HOST_SLUG: hostSlug},
    timeout: 60000,
  }), "pinned Buzz team snapshot generation");
  const buildMember = JSON.parse(snapshot.stdout).members.find(
    ({profile}) => profile.displayName === `build-plus-${hostSlug}`,
  );
  assert.ok(buildMember, "pinned Buzz snapshot must include Build+");

  const initialize = {
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: {
      protocolVersion: 1,
      clientCapabilities: {
        fs: {readTextFile: true, writeTextFile: true},
        terminal: true,
      },
    },
  };
  const sessionNew = {
    jsonrpc: "2.0",
    id: 2,
    method: "session/new",
    params: {cwd: callerDirectory, mcpServers: []},
  };
  const sessionPrompt = {
    jsonrpc: "2.0",
    id: 3,
    method: "session/prompt",
    params: {
      sessionId: "replaced-after-session-new",
      prompt: [{type: "text", text: "Reply with the word canary."}],
    },
  };
  const startupEnvironment = {
    ...fixtureEnvironment,
    ...manifest.env,
    AIDEVOPS_BUZZ_CLI: "/usr/bin/true",
    AIDEVOPS_BUZZ_HOST_SLUG: hostSlug,
    AIDEVOPS_BUZZ_TEMP_DIR: privateRuntimeTemp,
    AIDEVOPS_WORK_DIR: workDirectory,
    AIDEVOPS_WORKTREE_BASE_DIR: worktreeBase,
    AIDEVOPS_BUZZ_WORKTREE_BASE_DIR: buzzWorktreeBase,
    BUZZ_ACP_AGENT_OWNER: "installed-canary-owner",
    BUZZ_ACP_ALLOWED_RESPOND_TO: "owner-only",
    BUZZ_ACP_DISPLAY_NAME: buildMember.profile.displayName,
    BUZZ_ACP_RESPOND_TO: "owner-only",
    BUZZ_ACP_SYSTEM_PROMPT: buildMember.definition.systemPrompt,
    BUZZ_MANAGED_AGENT: "xyz.block.buzz.app:installed-startup-canary",
    BUZZ_MANAGED_AGENT_START_NONCE: "0123456789abcdef0123456789abcdef",
    BUZZ_RELAY_URL: "wss://relay.invalid",
    HOME: fixtureHome,
  };
  const startup = await exchangeAcpStartup({
    command: manifest.command,
    cwd: callerDirectory,
    environment: startupEnvironment,
    initialize,
    sessionNew,
    sessionPrompt,
  });
  assert.ok(startup.initializeResponse?.result && !startup.initializeResponse.error,
    `ACP initialize failed: ${JSON.stringify(startup.initializeResponse)}`);
  assert.ok(startup.sessionResponse?.result && !startup.sessionResponse.error,
    `ACP session/new failed: ${JSON.stringify(startup.sessionResponse)}`);
  const promptEvidence = `${JSON.stringify(startup.promptResponse)}\n${startup.stderr}`;
  assert.doesNotMatch(
    promptEvidence,
    /SessionTools\.resolve|ToolRegistry|g\.type|_zod|cannot resolve @opencode-ai\/plugin schemas/i,
    `ACP session/prompt encountered an invalid plugin tool schema: ${promptEvidence}`,
  );
  assert.ok(startup.promptResponse?.result && !startup.promptResponse.error,
    `ACP session/prompt failed: ${promptEvidence}`);

  const expectedWorktree = path.join(
    buzzWorktreeBase,
    `canonical-project-buzz-${hostSlug}-build-plus`,
  );
  assert.equal(fs.realpathSync(expectedWorktree), expectedWorktree); // nosemgrep
  assert.equal(
    git(expectedWorktree, ["branch", "--show-current"], "Buzz worktree branch verification").stdout.trim(),
    `buzz/${hostSlug}/build-plus`,
  );
  process.stdout.write(
    `Buzz pinned ${version.stdout.trim()} wrapper startup canary passed from a non-Git cwd\n`,
  );
} finally {
  fs.rmSync(fixtureRoot, {recursive: true, force: true, maxRetries: 10, retryDelay: 100}); // nosemgrep
}
