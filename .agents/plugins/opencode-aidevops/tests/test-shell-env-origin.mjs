// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Regression coverage for t3538: interactive OpenCode shells must stamp
// AIDEVOPS_SESSION_ORIGIN=interactive even when a stale worker-origin value is
// inherited by the shell environment. Without this, gh_create_issue labels
// maintainer-created issues as origin:worker.

import { afterEach, beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { managedCliPath, runtimePath } from "../runtime-path.mjs";
import {
  createSessionModelStore,
  createShellEnvHook,
  sessionModelIdentity,
} from "../shell-env.mjs";

// Keep installed host CLIs out of deterministic PATH assertions.
let inheritedPath;
beforeEach(() => {
  inheritedPath = process.env.PATH;
  process.env.PATH = "/usr/bin:/bin";
});
afterEach(() => {
  if (inheritedPath === undefined) delete process.env.PATH;
  else process.env.PATH = inheritedPath;
});

function makeHook() {
  return createShellEnvHook({
    agentsDir: "/tmp/aidevops-agents",
    scriptsDir: "/tmp/aidevops-scripts",
    workspaceDir: "/tmp/aidevops-workspace",
  });
}

test("creator identity comes from the runtime and cannot inherit a stale owner", async () => {
  const hook = makeHook();
  const output = { env: {
    AIDEVOPS_LIFECYCLE_RUNTIME_PID: "1",
    AIDEVOPS_LIFECYCLE_SESSION_ID: "old-session",
  } };
  await hook({ sessionID: "native-session" }, output);
  assert.equal(output.env.AIDEVOPS_LIFECYCLE_RUNTIME_PID, String(process.pid));
  assert.equal(output.env.AIDEVOPS_LIFECYCLE_SESSION_ID, "native-session");
  await hook({}, output);
  assert.equal(output.env.AIDEVOPS_LIFECYCLE_RUNTIME_PID, "");
  assert.equal(output.env.AIDEVOPS_LIFECYCLE_SESSION_ID, "");
});

test("runtime PATH keeps inherited order, injects no distro roots, drops unsafe entries", () => {
  const path = runtimePath("/guard:/project/bin:/guard::relative:/opt/toolchain/bin:/usr/bin");
  assert.deepEqual(path.split(":"), ["/guard", "/project/bin", "/opt/toolchain/bin", "/usr/bin"]);
  assert.equal(runtimePath(path), path);
});

async function withManagedCliFixture(fn) {
  const root = mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "aidevops-cli-path-"));
  const keys = ["AIDEVOPS_TEMP_DIR", "AIDEVOPS_PROJECT_NODE_BIN", "PATH", "AIDEVOPS_TEST_UNRELATED"];
  const saved = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
  try {
    process.env.AIDEVOPS_TEMP_DIR = root;
    process.env.AIDEVOPS_TEST_UNRELATED = "not-projected";
    await fn(root);
  } finally {
    for (const key of keys) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
    rmSync(root, { recursive: true, force: true });
  }
}

test("worker projects only aidevops from inherited PATH after guards, Node and tool PATH (GH#35631)", async () => {
  await withManagedCliFixture(async (root) => {
    const scriptsDir = join(root, "scripts");
    const binDir = join(root, "bin");
    const nodeBin = join(root, "node-bin");
    const installBin = join(root, "user-local-bin");
    for (const dir of [scriptsDir, binDir, nodeBin, installBin]) mkdirSync(dir);
    writeFileSync(join(installBin, "aidevops"), "#!/bin/sh\nprintf 'managed-cli-version\\n'\n", { mode: 0o755 });
    writeFileSync(join(installBin, "unrelated-tool"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(join(nodeBin, "node"), "#!/bin/sh\n", { mode: 0o755 });
    process.env.PATH = `${installBin}:/usr/bin:/bin`;
    process.env.AIDEVOPS_PROJECT_NODE_BIN = nodeBin;
    const restricted = "/run/current-system/sw/bin:/usr/bin:/bin";
    const hook = createShellEnvHook({ agentsDir: root, scriptsDir, workspaceDir: root });
    const output = { env: { PATH: restricted, OPENCODE_HEADLESS: "true" } };
    assert.equal(spawnSync("aidevops", ["--version"], { env: { PATH: restricted } }).error?.code, "ENOENT");
    await hook({ sessionID: "worker-cli-test" }, output);
    const parts = output.env.PATH.split(":");
    assert.deepEqual(parts.slice(0, -1), [scriptsDir, binDir, nodeBin, ...restricted.split(":")]);
    const projection = parts.at(-1);
    assert.deepEqual(readdirSync(projection), ["aidevops"]);
    assert.equal(statSync(projection).mode & 0o777, 0o700);
    assert.ok(!parts.includes(installBin));
    assert.equal(output.env.AIDEVOPS_TEST_UNRELATED, undefined);
    const result = spawnSync("aidevops", ["--version"], { env: output.env, encoding: "utf8" });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout.trim(), "managed-cli-version");
    assert.equal(spawnSync("unrelated-tool", [], { env: output.env }).error?.code, "ENOENT");
    const repeated = { env: { PATH: restricted, OPENCODE_HEADLESS: "true" } };
    await hook({}, repeated);
    assert.equal(repeated.env.PATH, output.env.PATH);
    await hook({}, output);
    assert.equal(output.env.PATH, repeated.env.PATH);

    await withCleanHeadlessProcessEnv(async () => {
      const interactive = { env: { PATH: restricted } };
      await hook({}, interactive);
      assert.equal(interactive.env.PATH, `${scriptsDir}:${binDir}:${restricted}`);
    });
    // A final source-access projection remains authoritative over shell PATH.
    const sanitized = createShellEnvHook({
      agentsDir: root, scriptsDir,
      sourceAccessRuntime: { environment: async () => ({ PATH: "/sanitized/application/bin" }) },
    });
    const app = { env: { PATH: restricted, OPENCODE_HEADLESS: "true" } };
    await sanitized({}, app);
    assert.equal(app.env.PATH, "/sanitized/application/bin");
  });
});

test("managed CLI projection rejects absent, unsafe and non-executable candidates and keeps tool selection", async () => {
  await withManagedCliFixture(async (root) => {
    const installBin = join(root, "install");
    const toolBin = join(root, "tool");
    mkdirSync(installBin);
    mkdirSync(toolBin);
    assert.equal(managedCliPath("/usr/bin:/bin", installBin), "");
    symlinkSync(join(root, "absent"), join(installBin, "aidevops"));
    assert.equal(managedCliPath("/usr/bin:/bin", installBin), "");
    rmSync(join(installBin, "aidevops"));
    mkdirSync(join(installBin, "aidevops"));
    assert.equal(managedCliPath("/usr/bin:/bin", installBin), "");
    rmSync(join(installBin, "aidevops"), { recursive: true });
    writeFileSync(join(installBin, "aidevops"), "#!/bin/sh\n", { mode: 0o644 });
    assert.equal(managedCliPath("/usr/bin:/bin", installBin), "");
    writeFileSync(join(toolBin, "aidevops"), "#!/bin/sh\n", { mode: 0o755 });
    assert.equal(managedCliPath(toolBin, installBin), "");
    assert.equal(managedCliPath("/usr/bin:/bin", `relative::${root}\ninvalid`), "");
    process.env.PATH = installBin;
    const missing = { env: { PATH: "/usr/bin:/bin", OPENCODE_HEADLESS: "true" } };
    delete process.env.AIDEVOPS_PROJECT_NODE_BIN;
    await makeHook()({}, missing);
    assert.equal(missing.env.PATH, "/usr/bin:/bin");
    // An unwritable/unusable projection root must not break the shell hook.
    process.env.AIDEVOPS_TEMP_DIR = join(toolBin, "aidevops");
    assert.equal(managedCliPath("/usr/bin:/bin", toolBin), "");
  });
});

function withTempAgentsDir(fn) {
  const root = mkdtempSync(join(tmpdir(), "aidevops-shell-env-"));
  const dir = join(root, "agents");
  mkdirSync(dir);
  try {
    return fn(dir);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

function makeHookForAgentsDir(agentsDir) {
  return createShellEnvHook({
    agentsDir,
    scriptsDir: "/tmp/aidevops-scripts",
    workspaceDir: "/tmp/aidevops-workspace",
  });
}

function makeHookForAgentsDirAndVersion(agentsDir, version) {
  return createShellEnvHook({
    agentsDir,
    scriptsDir: "/tmp/aidevops-scripts",
    workspaceDir: "/tmp/aidevops-workspace",
    version,
  });
}

async function withCleanHeadlessProcessEnv(fn) {
  const keys = [
    "FULL_LOOP_HEADLESS", "AIDEVOPS_HEADLESS", "OPENCODE_HEADLESS", "GITHUB_ACTIONS",
    "AIDEVOPS_WORKTREE_OWNER_PID", "AIDEVOPS_WORKTREE_OWNER_SESSION",
    "AIDEVOPS_WORKTREE_OWNER_TASK", "AIDEVOPS_WORKTREE_OWNER_PATH",
  ];
  const saved = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
  try {
    for (const key of keys) delete process.env[key];
    await fn();
  } finally {
    for (const key of keys) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  }
}

for (const snapshot of [undefined, "stale", "false", "0"]) {
  test(`worker shell subprocess receives runtime ownership proof with snapshot ${snapshot} (GH#41221)`, async () => {
    await withCleanHeadlessProcessEnv(async () => {
      const proof = {
        AIDEVOPS_HEADLESS: "true",
        AIDEVOPS_WORKTREE_OWNER_PID: String(process.pid),
        AIDEVOPS_WORKTREE_OWNER_SESSION: "issue-41221",
        AIDEVOPS_WORKTREE_OWNER_TASK: "41221",
        AIDEVOPS_WORKTREE_OWNER_PATH: process.cwd(),
      };
      Object.assign(process.env, proof);
      const output = { env: snapshot === undefined ? {} : Object.fromEntries(
        Object.keys(proof).map((key) => [key, key === "AIDEVOPS_HEADLESS" ? snapshot : "stale"]),
      ) };
      await makeHook()({}, output);
      assert.equal(output.env.AIDEVOPS_SESSION_ORIGIN, "worker");
      for (const [key, value] of Object.entries(proof)) assert.equal(output.env[key], value);
      const child = spawnSync(process.execPath, ["-e", "console.log(JSON.stringify(process.env))"], {
        env: output.env, encoding: "utf8",
      });
      assert.equal(child.status, 0, child.stderr);
      const received = JSON.parse(child.stdout);
      for (const [key, value] of Object.entries(proof)) assert.equal(received[key], value);
    });
  });
}

test("worker shell cannot fill missing runtime ownership proof from stale shell values", async () => {
  await withCleanHeadlessProcessEnv(async () => {
    process.env.AIDEVOPS_HEADLESS = "1";
    const output = { env: {
      AIDEVOPS_WORKTREE_OWNER_PID: "123",
      AIDEVOPS_WORKTREE_OWNER_SESSION: "issue-other",
      AIDEVOPS_WORKTREE_OWNER_TASK: "123",
      AIDEVOPS_WORKTREE_OWNER_PATH: process.cwd(),
    } };
    await makeHook()({}, output);
    assert.equal(output.env.AIDEVOPS_HEADLESS, "1");
    assert.ok(!Object.keys(output.env).some((key) => key.startsWith("AIDEVOPS_WORKTREE_OWNER_")));
  });
});

test("interactive OpenCode shell overrides stale worker origin", async () => {
  await withCleanHeadlessProcessEnv(async () => {
    const hook = makeHook();
    const output = {
      env: {
        PATH: "/usr/bin:/bin",
        AIDEVOPS_SESSION_ORIGIN: "worker",
        AIDEVOPS_WORKER_ID: "worker:stale",
        AIDEVOPS_PARENT_WORKER_ID: "worker:stale-parent",
        AIDEVOPS_ROOT_WORKER_ID: "worker:stale-root",
        AIDEVOPS_CORRELATION_ID: "correlation:stale",
        AIDEVOPS_CAUSATION_ID: "event:stale",
        AIDEVOPS_PARENT_EVENT_ID: "event:stale",
        AIDEVOPS_ROOT_EVENT_ID: "event:stale-root",
        AIDEVOPS_WORKTREE_OWNER_PID: "123",
        AIDEVOPS_WORKTREE_OWNER_SESSION: "issue-stale",
        AIDEVOPS_WORKTREE_OWNER_TASK: "123",
        AIDEVOPS_WORKTREE_OWNER_PATH: process.cwd(),
      },
    };

    await hook({ sessionID: "interactive-session" }, output);

    assert.equal(output.env.AIDEVOPS_SESSION_ORIGIN, "interactive");
    assert.ok(!Object.keys(output.env).some((key) => key.startsWith("AIDEVOPS_WORKTREE_OWNER_")));
    for (const key of Object.keys(output.env).filter((key) => /WORKER_ID|EVENT_ID|CORRELATION_ID|CAUSATION_ID/.test(key))) {
      assert.fail(`interactive shell retained stale lineage key ${key}`);
    }
  });
});

test("shell env moves the Git guard scripts directory to PATH first", async () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-shell-path-"));
  const scriptsDir = join(root, "scripts");
  const binDir = join(root, "bin");
  mkdirSync(scriptsDir);
  mkdirSync(binDir);
  // Worker runners export AIDEVOPS_PROJECT_NODE_BIN, which the hook legitimately
  // prepends; isolate this ordering test from the ambient runner environment.
  const priorNodeBin = process.env.AIDEVOPS_PROJECT_NODE_BIN;
  delete process.env.AIDEVOPS_PROJECT_NODE_BIN;
  try {
    const hook = createShellEnvHook({ agentsDir: root, scriptsDir, workspaceDir: root });
    const output = { env: { PATH: `/usr/bin:${binDir}:${scriptsDir}:/bin` } };
    await hook({ sessionID: "path-test" }, output);
    assert.equal(output.env.PATH, `${scriptsDir}:${binDir}:/usr/bin:/bin`);
  } finally {
    if (priorNodeBin !== undefined) process.env.AIDEVOPS_PROJECT_NODE_BIN = priorNodeBin;
    rmSync(root, { recursive: true, force: true });
  }
});

test("headless OpenCode shell stamps worker origin", async () => {
  const hook = makeHook();
  const output = {
    env: {
      PATH: "/usr/bin:/bin",
      OPENCODE_HEADLESS: "true",
      AIDEVOPS_SESSION_ORIGIN: "interactive",
    },
  };

  await hook({ sessionID: "worker-session" }, output);

  assert.equal(output.env.AIDEVOPS_SESSION_ORIGIN, "worker");
});

test("shell env replaces stale OpenCode identity after a plugin update", async () => {
  const hook = makeHook();
  const output = {
    env: {
      PATH: "/usr/bin:/bin",
      OPENCODE_SESSION_ID: "stale-opencode-session",
      AIDEVOPS_OPENCODE_SESSION_ID: "stale-opencode-session",
    },
  };

  await hook({ sessionID: "current-opencode-session" }, output);

  assert.equal(output.env.OPENCODE_SESSION_ID, "current-opencode-session");
  assert.equal(output.env.AIDEVOPS_OPENCODE_SESSION_ID, "current-opencode-session");
});

test("shell env preserves framework identity and publishes its OpenCode mapping", async () => {
  const hook = makeHook();
  const output = {
    env: {
      PATH: "/usr/bin:/bin",
      AIDEVOPS_SESSION_ID: "framework-session",
    },
  };

  await hook({ sessionID: "opencode-session" }, output);

  assert.equal(output.env.AIDEVOPS_SESSION_ID, "framework-session");
  assert.equal(output.env.AIDEVOPS_OPENCODE_SESSION_ID, "opencode-session");
});

test("shell env derives the signature model without replacing an explicit value", async () => {
  const hook = makeHook();
  const derived = { env: { PATH: "/usr/bin:/bin" } };
  await hook({ model: { providerID: "openai", modelID: "gpt-5.6-sol" } }, derived);
  assert.equal(derived.env.AIDEVOPS_SIG_MODEL, "openai/gpt-5.6-sol");

  const explicit = { env: { PATH: "/usr/bin:/bin", AIDEVOPS_SIG_MODEL: "configured/model" } };
  await hook({ model: { providerID: "openai", modelID: "other-model" } }, explicit);
  assert.equal(explicit.env.AIDEVOPS_SIG_MODEL, "configured/model");
});

test("shell env records the effective model against only its session", async () => {
  const store = createSessionModelStore();
  const hook = createShellEnvHook({
    agentsDir: "/tmp/aidevops-agents",
    scriptsDir: "/tmp/aidevops-scripts",
    workspaceDir: "/tmp/aidevops-workspace",
    onSessionIdentity: (sessionId, modelId) => store.remember(sessionId, modelId),
  });

  await hook(
    { sessionID: "session-a", model: { providerID: "openai", modelID: "model-a" } },
    { env: { PATH: "/usr/bin:/bin" } },
  );
  await hook(
    { sessionID: "session-b", model: { providerID: "anthropic", modelID: "model-b" } },
    { env: { PATH: "/usr/bin:/bin" } },
  );

  assert.equal(store.resolve("session-a"), "openai/model-a");
  assert.equal(store.resolve("session-b"), "anthropic/model-b");
  assert.equal(store.resolve("session-missing"), "");
});

test("shell env uses the latest remembered model when tool input omits it", async () => {
  const store = createSessionModelStore();
  const hook = makeHook();
  store.remember("switched-session", "openai/first-model");
  store.remember("switched-session", "anthropic/current-model");
  const output = { env: { PATH: "/usr/bin:/bin" } };
  await hook({ sessionID: "switched-session" }, output);
  assert.equal(output.env.AIDEVOPS_SIG_MODEL, "anthropic/current-model");
  assert.equal(output.env.OPENCODE_SESSION_ID, "switched-session");
});

test("session model store evicts old entries at its bound", () => {
  const store = createSessionModelStore(2);
  store.remember("session-a", "model-a");
  store.remember("session-b", "model-b");
  store.remember("session-c", "model-c");
  assert.equal(store.resolve("session-a"), "");
  assert.equal(store.resolve("session-b"), "model-b");
  assert.equal(store.resolve("session-c"), "model-c");
});

test("chat params identity seeds the session model before tool execution", () => {
  assert.deepEqual(
    sessionModelIdentity({
      message: { sessionID: "chat-session" },
      provider: { id: "openai" },
      model: { id: "gpt-5.6-sol" },
    }),
    { sessionId: "chat-session", modelId: "openai/gpt-5.6-sol" },
  );
});

test("shell env forwards OTEL values without replacing shell-specific values", async () => {
  const keys = ["OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_SERVICE_NAME"];
  const saved = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
  try {
    process.env.OTEL_EXPORTER_OTLP_ENDPOINT = "test-endpoint";
    process.env.OTEL_SERVICE_NAME = "parent-service";
    const output = { env: { PATH: "/usr/bin:/bin", OTEL_SERVICE_NAME: "shell-service" } };

    await makeHook()({ sessionID: "otel-session" }, output);

    assert.equal(output.env.OTEL_EXPORTER_OTLP_ENDPOINT, "test-endpoint");
    assert.equal(output.env.OTEL_SERVICE_NAME, "shell-service");
  } finally {
    for (const key of keys) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  }
});

test("headless shell preserves explicit worker lineage", async () => {
  const keys = [
    "AIDEVOPS_WORKER_ID",
    "AIDEVOPS_PARENT_WORKER_ID",
    "AIDEVOPS_ROOT_WORKER_ID",
    "AIDEVOPS_CORRELATION_ID",
    "AIDEVOPS_CAUSATION_ID",
    "AIDEVOPS_PARENT_EVENT_ID",
    "AIDEVOPS_ROOT_EVENT_ID",
  ];
  const saved = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
  try {
    process.env.AIDEVOPS_WORKER_ID = "worker:child";
    process.env.AIDEVOPS_PARENT_WORKER_ID = "worker:parent";
    process.env.AIDEVOPS_ROOT_WORKER_ID = "worker:root";
    process.env.AIDEVOPS_CORRELATION_ID = "correlation:root";
    process.env.AIDEVOPS_CAUSATION_ID = "event:dispatch";
    process.env.AIDEVOPS_PARENT_EVENT_ID = "event:dispatch";
    process.env.AIDEVOPS_ROOT_EVENT_ID = "event:root";
    const output = { env: { PATH: "/usr/bin:/bin", OPENCODE_HEADLESS: "true" } };
    await makeHook()({ sessionID: "worker-session" }, output);
    assert.equal(output.env.AIDEVOPS_WORKER_ID, "worker:child");
    assert.equal(output.env.AIDEVOPS_PARENT_WORKER_ID, "worker:parent");
    assert.equal(output.env.AIDEVOPS_ROOT_WORKER_ID, "worker:root");
    assert.equal(output.env.AIDEVOPS_CORRELATION_ID, "correlation:root");
    assert.equal(output.env.AIDEVOPS_CAUSATION_ID, "event:dispatch");
    assert.equal(output.env.AIDEVOPS_PARENT_EVENT_ID, "event:dispatch");
    assert.equal(output.env.AIDEVOPS_ROOT_EVENT_ID, "event:root");
  } finally {
    for (const key of keys) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  }
});

test("worker shell PATH re-applies the selected project Node bin (GH#33290)", async () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-project-node-"));
  const nodeBin = join(root, "node24", "bin");
  mkdirSync(nodeBin, { recursive: true });
  writeFileSync(join(nodeBin, "node"), "#!/bin/sh\n", { mode: 0o755 });
  const saved = process.env.AIDEVOPS_PROJECT_NODE_BIN;
  try {
    process.env.AIDEVOPS_PROJECT_NODE_BIN = nodeBin;
    const worker = { env: { PATH: `/opt/homebrew/bin:${nodeBin}:/usr/bin`, OPENCODE_HEADLESS: "true" } };
    await makeHook()({ sessionID: "worker-session" }, worker);
    assert.equal(worker.env.PATH, `${nodeBin}:/opt/homebrew/bin:/usr/bin`);

    await withCleanHeadlessProcessEnv(async () => {
      const interactive = { env: { PATH: "/opt/homebrew/bin:/usr/bin" } };
      await makeHook()({ sessionID: "interactive-session" }, interactive);
      assert.equal(interactive.env.PATH, "/opt/homebrew/bin:/usr/bin");
    });

    process.env.AIDEVOPS_PROJECT_NODE_BIN = join(root, "missing");
    const invalid = { env: { PATH: "/opt/homebrew/bin:/usr/bin", OPENCODE_HEADLESS: "true" } };
    await makeHook()({ sessionID: "worker-session" }, invalid);
    assert.equal(invalid.env.PATH, "/opt/homebrew/bin:/usr/bin");
  } finally {
    if (saved === undefined) delete process.env.AIDEVOPS_PROJECT_NODE_BIN;
    else process.env.AIDEVOPS_PROJECT_NODE_BIN = saved;
    rmSync(root, { recursive: true, force: true });
  }
});

test("shell env version prefers deployed agents VERSION over legacy version", async () => {
  await withTempAgentsDir(async (agentsDir) => {
    writeFileSync(join(agentsDir, "VERSION"), "3.20.102\n");
    writeFileSync(join(agentsDir, "..", "version"), "2.44.2\n");

    const hook = makeHookForAgentsDir(agentsDir);
    const output = { env: { PATH: "/usr/bin:/bin" } };

    await hook({ sessionID: "interactive-session" }, output);

    assert.equal(output.env.AIDEVOPS_VERSION, "3.20.102");
  });
});

test("shell env version follows active deployment instead of pinned runtime bundle", async () => {
  await withTempAgentsDir(async (activeAgentsDir) => {
    const runtimeAgentsDir = join(activeAgentsDir, "..", "runtime-agents");
    mkdirSync(runtimeAgentsDir);
    writeFileSync(join(activeAgentsDir, "VERSION"), "3.20.103\n");
    writeFileSync(join(runtimeAgentsDir, "VERSION"), "3.20.102\n");

    const hook = createShellEnvHook({
      activeAgentsDir,
      agentsDir: runtimeAgentsDir,
      scriptsDir: join(runtimeAgentsDir, "scripts"),
      workspaceDir: "/tmp/aidevops-workspace",
    });
    const output = { env: { PATH: "/usr/bin:/bin", AIDEVOPS_VERSION: "3.20.101" } };

    await hook({ sessionID: "interactive-session" }, output);

    assert.equal(output.env.AIDEVOPS_ACTIVE_AGENTS_DIR, activeAgentsDir);
    assert.equal(output.env.AIDEVOPS_AGENTS_DIR, runtimeAgentsDir);
    assert.equal(output.env.AIDEVOPS_VERSION, "3.20.103");
  });
});

test("shell env version uses precomputed dependency before filesystem fallbacks", async () => {
  await withTempAgentsDir(async (agentsDir) => {
    writeFileSync(join(agentsDir, "VERSION"), "3.20.102\n");

    const hook = makeHookForAgentsDirAndVersion(agentsDir, "3.21.0\n");
    const output = { env: { PATH: "/usr/bin:/bin" } };

    await hook({ sessionID: "interactive-session" }, output);

    assert.equal(output.env.AIDEVOPS_VERSION, "3.21.0");
  });
});

test("shell env hook tolerates missing dependency object", async () => {
  await withCleanHeadlessProcessEnv(async () => {
    const hook = createShellEnvHook();
    const output = { env: { PATH: "/usr/bin:/bin" } };

    await hook({ sessionID: "interactive-session" }, output);

    assert.equal(output.env.AIDEVOPS_SESSION_ORIGIN, "interactive");
  });
});

test("shell env hook without agentsDir does not read VERSION from process cwd", async () => {
  await withCleanHeadlessProcessEnv(async () => {
    const root = mkdtempSync(join(tmpdir(), "aidevops-shell-env-cwd-"));
    const previousCwd = process.cwd();
    try {
      writeFileSync(join(root, "VERSION"), "9.9.9-cwd\n");
      process.chdir(root);

      const hook = createShellEnvHook();
      const output = { env: { PATH: "/usr/bin:/bin" } };

      await hook({ sessionID: "interactive-session" }, output);

      assert.equal(output.env.AIDEVOPS_VERSION, undefined);
    } finally {
      process.chdir(previousCwd);
      rmSync(root, { recursive: true, force: true });
    }
  });
});

test("shell env hook with blank agentsDir does not read VERSION from process cwd", async () => {
  await withCleanHeadlessProcessEnv(async () => {
    const root = mkdtempSync(join(tmpdir(), "aidevops-shell-env-blank-cwd-"));
    const previousCwd = process.cwd();
    try {
      writeFileSync(join(root, "VERSION"), "9.9.9-cwd\n");
      process.chdir(root);

      const hook = makeHookForAgentsDir("   ");
      const output = { env: { PATH: "/usr/bin:/bin" } };

      await hook({ sessionID: "interactive-session" }, output);

      assert.equal(output.env.AIDEVOPS_VERSION, undefined);
    } finally {
      process.chdir(previousCwd);
      rmSync(root, { recursive: true, force: true });
    }
  });
});

test("shell env hook stamps OpenCode 2 runtime version and profile over stale V1 version", async () => {
  await withCleanHeadlessProcessEnv(async () => {
    const hook = createShellEnvHook({
      agentsDir: "/tmp/aidevops-agents",
      scriptsDir: "/tmp/aidevops-scripts",
      workspaceDir: "/tmp/aidevops-workspace",
      runtimeVersion: "2.4.6",
      runtimeProfile: "v2",
    });
    const output = { env: { PATH: "/usr/bin:/bin", OPENCODE_VERSION: "1.4.8" } };

    await hook({ sessionID: "oc2-session" }, output);

    assert.equal(output.env.OPENCODE_VERSION, "2.4.6");
    assert.equal(output.env.AIDEVOPS_OPENCODE_PROFILE, "v2");
    assert.equal(output.env.OPENCODE, "1");
  });
});

test("shell env hook does not clobber explicit OPENCODE=false under v2 profile", async () => {
  await withCleanHeadlessProcessEnv(async () => {
    const hook = createShellEnvHook({
      agentsDir: "/tmp/aidevops-agents",
      scriptsDir: "/tmp/aidevops-scripts",
      workspaceDir: "/tmp/aidevops-workspace",
      runtimeVersion: "2.4.6",
      runtimeProfile: "v2",
    });
    const output = { env: { PATH: "/usr/bin:/bin", OPENCODE: "false" } };

    await hook({ sessionID: "oc2-session" }, output);

    assert.equal(output.env.OPENCODE, "false");
    assert.equal(output.env.OPENCODE_VERSION, "2.4.6");
  });
});
