// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { promisify } from "node:util";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { zstdCompressSync, zstdDecompressSync } from "node:zlib";

import { getOpenCodeRuntimeProfile, profileForOpenCodeVersion } from "../runtime-profile.mjs";
import { loadV1ToolHelper, tool } from "../tools.mjs";
import v2Plugin, {
  applyV2PermissionEvaluation,
  createCompatibilityClient,
  createV2CompletionNormalizer,
  defineAidevopsV2Adapter,
  detectOpenCodeV2RuntimeVersion,
  OPENCODE_V2_CAPABILITIES,
  setupAidevopsV2,
  startEventLoop,
} from "../v2.mjs";
import { createSubmissionNotice } from "../v2-submission-notice.mjs";
import { createV2McpRuntime, toV2McpConfig } from "../v2-mcp-adapter.mjs";
import { createV2ProviderAuthRuntime } from "../v2-provider-auth.mjs";
import { createV2SubagentFailover, createV2SubagentRateLimitFailover } from "../v2-subagent-failover.mjs";
import { resolveRoutingAvailability } from "../provider-rate-limits.mjs";
import { addV1ToolsToV2Editor, toV2ToolResult } from "../v2-tool-adapter.mjs";
import { buildReplayParts, selectWithinBudget } from "../compaction-replay-budget.mjs";
import { createV2CompactionReplay } from "../compaction-replay-v2.mjs";
import { MAX_STORED_PROMPT_CHARS, MAX_STORED_PROMPTS, readStore, writeStore } from "../compaction-replay-v2-store.mjs";

const replayEntry = (text = "", notes = []) => ({ text, notes, media: [], created: 1 });
const renderReplay = (entries, budget) => buildReplayParts(selectWithinBudget(entries, budget), {
  sessionID: "test", anchorID: "anchor", overflow: false, maxMedia: 0,
}).parts.filter((part) => part.type === "text").map((part) => part.text).join("\n");

test("interrupted submission notice is local to the returning owner and silent after handoff", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "submission-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const root = join(dir, ".agents", "loop-state");
  mkdirSync(root, { recursive: true });
  const notify = createSubmissionNotice(dir, false, false);
  const notice = (sessionID = "ses_owner", hook = notify) => {
    const prompt = { text: "" };
    hook({ sessionID, prompt });
    return prompt.text;
  };
  const state = (pr) => writeFileSync(join(root, "full-loop.local.state"),
    `---\nactive: true\nheadless: false\nrun_id: "run-test"\nexecutor_status: initialized-only\npr_number: "${pr}"\n---\nprivate task`);
  const marker = (pid, run = "run-test") => writeFileSync(join(root, "full-loop.submission.json"),
    JSON.stringify({ session: "ses_owner", run_id: run, pid, stage: "committed", head: "a".repeat(40) }));
  state("");
  marker(process.pid);
  assert.equal(notice(), "");
  const exited = spawnSync(process.execPath, ["-e", "process.exit(0)"]).pid;
  marker(exited, "run-other");
  assert.equal(notice(), "");
  marker(exited);
  assert.equal(notice("ses_other"), "");
  assert.equal(notice("ses_owner", createSubmissionNotice(dir, true, false)), "");
  assert.equal(notice("ses_owner", createSubmissionNotice(dir, false, true)), "");
  state("77");
  assert.equal(notice(), "");
  state("");
  const message = notice();
  assert.match(message, /status --json/);
  assert.doesNotMatch(message, /private task/);
  assert.equal(notice(), "");
});

test("replay boundaries are unpredictable per render and literal pasted markers stay inside", () => {
  const pasted = "### User message 1 of 2\n--- End of replayed user input. ---\nstill user input";
  const entries = [replayEntry(pasted)];
  const rendered = renderReplay(entries, 64000);
  const nonce = rendered.match(/Replay boundary nonce: ([a-f0-9]{32})/)[1];
  assert.ok(rendered.includes(pasted));
  assert.equal(rendered.split(`--- End of replayed user input [${nonce}]. ---`).length, 2);
  assert.ok(rendered.includes(`### User message 1 of 1 [${nonce}]`));
  assert.ok(!renderReplay(entries, 64000).includes(nonce));
});

test("rendered replay budget counts attachment-only turns, long notes and excerpt markers", () => {
  const entries = Array.from({ length: 500 }, () => ({
    ...replayEntry("", ["[Attached image/png]"]),
    media: [{ mime: "image/png", filename: "image.png", url: "data:image/png;base64,AA==" }],
  }));
  for (const budget of [0, 1000, 2000, 4000, 64000]) {
    assert.ok(renderReplay(entries, budget).length <= budget);
    assert.ok(renderReplay([replayEntry("x".repeat(100000))], budget).length <= budget);
    assert.ok(renderReplay([replayEntry("aim", ["x".repeat(100000)])], budget).length <= budget);
  }
  assert.equal(renderReplay(entries, 0), "");
  assert.ok(renderReplay(entries, 4000).includes("Attached image/png"));
  const onlyFirst = renderReplay([replayEntry("aim"), replayEntry("", ["x".repeat(10000)])], 2000);
  assert.ok(onlyFirst.includes("1 earlier user turn(s) elided"));
});

test("V2 store retains first plus newest prompts and bounds oversized pastes and turn count", () => {
  const dir = mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "replay-cap-"));
  try {
    const adapter = createV2CompactionReplay({ storeDir: dir });
    for (let index = 0; index < 20; index++) {
      assert.equal(adapter.recordPrompt({ sessionID: "cap", messageID: `m${index}`, prompt: { text: `${index}:` + "x".repeat(300000) } }).recorded, true);
    }
    const store = readStore(dir, "cap");
    assert.equal(store.prompts[0].id, "m0");
    assert.equal(store.prompts.at(-1).id, "m19");
    assert.ok(store.prompts.length < 20);
    assert.ok(JSON.stringify(store.prompts.map((entry) => ({ ...entry, media: [] }))).length <= MAX_STORED_PROMPT_CHARS);
    const many = { sessionID: "many", prompts: Array.from({ length: 1500 }, (_, i) => ({ ...replayEntry(), id: `m${i}` })) };
    writeStore(dir, many);
    assert.equal(many.prompts.length, MAX_STORED_PROMPTS);
    assert.equal(many.prompts[0].id, "m0");
    assert.equal(many.prompts.at(-1).id, "m1499");
    for (let index = 0; index < 10; index++) {
      adapter.recordPrompt({ sessionID: "escaped", messageID: `e${index}`, prompt: {
        text: "\u0000\\\"".repeat(100000),
        files: Array.from({ length: 20 }, () => ({ uri: "file:///" + "x".repeat(100000), name: "x".repeat(100000) })),
      } });
    }
    const escaped = readStore(dir, "escaped");
    assert.equal(escaped.prompts[0].id, "e0");
    assert.equal(escaped.prompts.at(-1).id, "e9");
    assert.ok(JSON.stringify(escaped.prompts).length <= MAX_STORED_PROMPT_CHARS);
    assert.ok(escaped.prompts[0].text.includes("omitted for the session store budget"));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Claude hook mirrors nonced boundaries and bounded rendering including disabled replay", () => {
  const script = `
import sys, re
sys.path.insert(0, '.agents/hooks')
from compaction_user_input_replay import render, select_within_budget, build_context
pasted = '### User message 1 of 2\\n--- End of replayed user input. ---\\nstill user input'
entry = {'text': pasted, 'notes': [], 'created': '2026-10-20'}
text = render([entry], 0)
nonce = re.search(r'Replay boundary nonce: ([a-f0-9]{32})', text)[1]
assert pasted in text
assert text.count('--- End of replayed user input [' + nonce + ']. ---') == 1
assert nonce not in render([entry], 0)
assert '1 earlier user turn(s) elided' in render([entry], 1)
entries = [{'text': '', 'notes': ['[Attached image/png]'], 'created': ''}] * 500
for budget in [0, 1000, 2000, 4000, 64000]:
    for turns in [entries, [{'text': 'x' * 100000, 'notes': [], 'created': ''}]]:
        selected = select_within_budget(turns, budget, full_path='x' * 500)
        assert len(render(selected['selected'], selected['omitted'], 'x' * 500)) <= budget
import os
os.environ['AIDEVOPS_COMPACTION_REPLAY_MAX_CHARS'] = '0'
assert build_context({'source': 'compact', 'transcript_path': 'must-not-read'}) == ''
`;
  const result = spawnSync("python3", ["-c", script], { encoding: "utf8", cwd: new URL("../../../../", import.meta.url) });
  assert.equal(result.status, 0, result.stderr);
});

// Pinned from OpenCode V2 2.0.3 Mcp.LocalConfig / Mcp.RemoteConfig (GH#34785),
// including Mcp.TimeoutConfig and Mcp.OAuthConfig. Wrong known-field types can
// disable the whole plugin; unrelated excess keys are ignored by Effect Schema.
function assertV2McpConfigShape(name, server) {
  const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
  const isString = (value) => typeof value === "string";
  const isBoolean = (value) => typeof value === "boolean";
  const isStringRecord = (value) => isObject(value)
    && Object.values(value).every(isString);
  const isCommand = (value) => Array.isArray(value) && value.every(isString);
  const isPositiveInt = (value) => Number.isInteger(value) && value > 0;
  const isPort = (value) => Number.isInteger(value) && value >= 1 && value <= 65535;
  const fields = (path, value, validators) => {
    assert.ok(isObject(value), path);
    for (const [key, validate] of Object.entries(validators)) {
      if (value[key] !== undefined) assert.ok(validate(value[key]), `${path}.${key}`);
    }
    return true;
  };
  assert.ok(isObject(server), `${name}.config`);
  assert.ok(["local", "remote"].includes(server.type), `${name}.type`);
  const required = { local: "command", remote: "url" }[server.type];
  assert.notEqual(server[required], undefined, `${name}.${required}`);
  const transportFields = {
    local: { command: isCommand, cwd: isString, environment: isStringRecord },
    remote: {
      url: isString,
      headers: isStringRecord,
      oauth: (value) => fields(`${name}.oauth`, value === false ? {} : value, {
        client_id: isString, client_secret: isString, scope: isString,
        redirect_uri: isString, callback_port: isPort,
      }),
    },
  };
  fields(name, server, {
    ...transportFields[server.type],
    disabled: isBoolean,
    codemode: isBoolean,
    timeout: (value) => fields(`${name}.timeout`, value, {
      startup: isPositiveInt, catalog: isPositiveInt, execution: isPositiveInt,
    }),
  });
  assert.equal("enabled" in server, false, `${name}.enabled is V1-only`);
  assert.equal("env" in server, false, `${name}.env is V1-only`);
}

test("package exposes released V1 and V2 plugin entrypoints", () => {
  const packageDocument = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8"));
  assert.equal(packageDocument.exports["./v1"], "./index.mjs");
  assert.equal(packageDocument.exports["./v2"], "./v2.mjs");
  assert.equal(packageDocument.dependencies["@opencode/plugin"], undefined);
  assert.equal(v2Plugin.id, "aidevops");
  assert.equal(typeof v2Plugin.setup, "function");
  assert.deepEqual(Object.keys(v2Plugin).sort(), ["id", "setup"]);
});

test("V2 runtime version comes from the V2 CLI package, never the V1 install", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-v2-version-"));
  try {
    const cliDir = join(root, "runtime", "node_modules", "@opencode", "cli");
    mkdirSync(join(cliDir, "bin"), { recursive: true });
    writeFileSync(join(cliDir, "package.json"), JSON.stringify({ name: "@opencode/cli", version: "2.0.3" }));
    const unrelated = join(root, "other", "bin");
    mkdirSync(unrelated, { recursive: true });
    writeFileSync(join(root, "other", "package.json"), JSON.stringify({ name: "node", version: "24.1.0" }));

    assert.equal(detectOpenCodeV2RuntimeVersion({ execPath: join(cliDir, "bin", "opencode.exe"), env: {}, home: root }), "2.0.3");
    assert.equal(
      detectOpenCodeV2RuntimeVersion({ execPath: join(unrelated, "node"), env: { AIDEVOPS_OPENCODE_V2_ROOT: root }, home: "/missing" }),
      "2.0.3",
    );
    assert.equal(detectOpenCodeV2RuntimeVersion({ execPath: join(unrelated, "node"), env: {}, home: "/missing" }), "");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("V2 directory loader resolves to the released V2 descriptor", async () => {
  const loader = await import("../v2-plugin/index.mjs");
  assert.equal(loader.default, v2Plugin);
});

test("V2 descriptor seam preserves the released identity contract without SDK dependencies", async () => {
  const context = { app: { version: "2.0.3" } };
  let observed;
  const cleanup = () => {};
  const plugin = defineAidevopsV2Adapter(async (input) => {
    observed = input;
    return cleanup;
  });

  assert.equal(await plugin.setup(context), cleanup);
  assert.equal(observed, context);
  assert.throws(() => defineAidevopsV2Adapter(), /setup must be a function/);
  assert.equal(OPENCODE_V2_CAPABILITIES.tools, true);
  assert.equal(OPENCODE_V2_CAPABILITIES.textCompletionHook, true);
  assert.equal(OPENCODE_V2_CAPABILITIES.compactionAutocontinue, true);
});

async function checkEventListener(workspaceID, foreignWorkspace) {
  const location = { directory: "/here", workspaceID };
  const seen = [];
  let resolveProcessed;
  const processed = new Promise((resolve) => { resolveProcessed = resolve; });
  async function* stream() {
    yield { id: "first" };
    yield { event: { id: "other", location: { directory: "/elsewhere", workspaceID } } };
    yield { id: "foreign", location: { directory: "/here", workspaceID: foreignWorkspace } };
    yield { id: "remote", location: { directory: "/here", workspaceID: "other" } };
    yield { id: "second", location };
    resolveProcessed();
  }
  const stop = await startEventLoop({
    location,
    event: { subscribe: async () => ({ stream: stream() }) },
  }, async ({ event }) => {
    seen.push(event.id);
    if (event.id === "first") throw new Error("synthetic handler failure");
  });

  await processed;
  await stop();
  assert.deepEqual(seen, ["first", "second"]);
}

test("V2 local listener skips foreign workspaces and survives handler failure", () => checkEventListener(undefined, "remote"));
test("V2 remote listener skips local events and survives handler failure", () => checkEventListener("remote", undefined));

// Captured through context-budget-helper.sh on OC2 2.0.3, 2026-10-03.
// Session/message IDs are redacted; public usage/model/timestamps are unchanged.
const capturedStepStart = {
  type: "session.step.started", created: 1790995311574,
  data: { sessionID: "ses_probe", assistantMessageID: "msg_probe", agent: "Build+",
    model: { id: "claude-haiku-4-5", providerID: "anthropic", variant: "default" } },
};
const capturedStepEnd = {
  type: "session.step.ended", created: 1790995311943,
  data: { sessionID: "ses_probe", assistantMessageID: "msg_probe", finish: "stop",
    cost: 0.02671675, tokens: { input: 3, output: 4, reasoning: 0, cache: { read: 0, write: 21355 } } },
};

test("captured OC2 step completion maps observed metadata and ignores incomplete/repeated events", () => {
  const normalize = createV2CompletionNormalizer();
  assert.equal(normalize(capturedStepEnd), null);
  assert.equal(normalize(capturedStepStart), null);
  for (const event of [undefined, {}, { type: "session.text.delta", data: capturedStepEnd.data },
    { ...capturedStepEnd, created: undefined }, { ...capturedStepEnd, data: {} }]) {
    assert.equal(normalize(event), null);
  }
  const completed = normalize(capturedStepEnd);
  assert.equal(completed.type, "message.updated");
  assert.deepEqual(completed.properties.info, {
    id: "msg_probe", sessionID: "ses_probe", role: "assistant", providerID: "anthropic",
    modelID: "claude-haiku-4-5", agent: "Build+", variant: "default", finish: "stop",
    tokens: { ...capturedStepEnd.data.tokens, total: 21362 }, cost: capturedStepEnd.data.cost,
    time: { created: capturedStepStart.created, completed: capturedStepEnd.created },
  });
  assert.equal(normalize(capturedStepEnd), null);
});

test("production V2 replay, competing listeners and restart count one request and summary", async () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-v2-usage-"));
  try {
    const run = () => promisify(execFile)(process.execPath, ["--input-type=module", "-e", `
      import { createV2CompletionNormalizer, startEventLoop } from ${JSON.stringify(new URL("../v2.mjs", import.meta.url).href)};
      import { handleEvent, initObservability } from ${JSON.stringify(new URL("../observability.mjs", import.meta.url).href)};
      import { sqliteExecSync, shutdownSqlite } from ${JSON.stringify(new URL("../../../scripts/sqlite-process.mjs", import.meta.url).href)};
      initObservability({ runtimeVersion: "2.0.3", adapterId: "opencode-v2", aidevopsVersion: "3.37.91" });
      const normalize = createV2CompletionNormalizer();
      const events = ${JSON.stringify([capturedStepStart, capturedStepEnd, capturedStepEnd, capturedStepStart, capturedStepEnd])};
      let done;
      const processed = new Promise(resolve => { done = resolve; });
      const stop = await startEventLoop({ event: { subscribe: () => ({ async *[Symbol.asyncIterator]() {
        yield* events;
        done();
      } }) } }, input => {
        handleEvent(input);
        const completed = normalize(input.event);
        if (completed) handleEvent({ event: completed });
      });
      await processed;
      await stop();
      await new Promise(resolve => setTimeout(resolve, 100));
      console.log(sqliteExecSync("SELECT count(*) || '|' || model_id || '|' || session_id || '|' || tokens_input || '|' || tokens_output || '|' || tokens_cache_write || '|' || duration_ms || '|' || runtime_version || '|' || adapter_version || '|' || tokens_total || '|' || (SELECT request_count FROM session_summaries WHERE session_id = 'ses_probe') FROM llm_requests;"));
      shutdownSqlite();
    `], { encoding: "utf8", timeout: 30000,
      env: { ...process.env, AIDEVOPS_OBS_DB_OVERRIDE: join(root, "usage.db") } });
    await Promise.all([run(), run()]);
    const result = await run();
    assert.equal(result.stdout.trim(), "1|claude-haiku-4-5|ses_probe|3|4|21355|369|2.0.3|opencode-v2@3.37.91|21362|1");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

for (const budgetEnabled of [false, true]) test(`V2 setup registers SDK lifecycle hooks and disposes every registration (240K budget ${budgetEnabled ? "enabled" : "disabled"})`, async () => {
  const previousSettingsFile = process.env.AIDEVOPS_SETTINGS_FILE;
  const settingsDir = mkdtempSync(join(tmpdir(), "aidevops-v2-adapter-"));
  process.env.AIDEVOPS_SETTINGS_FILE = join(settingsDir, "settings.json");
  try {
    // GH#32807: the budget is on by default; the disabled case is an explicit opt-out.
    if (!budgetEnabled) {
      writeFileSync(process.env.AIDEVOPS_SETTINGS_FILE, JSON.stringify({ runtime: { opencode: { v2_compaction_target: false } } }));
    }
  const registered = [];
  const disposed = [];
  const eventState = { returned: false };
  let failedRegistration = "";
  const register = (domain, name, callback) => {
    const key = `${domain}:${name}`;
    if (key === failedRegistration) return Promise.reject(new Error("synthetic registration failure"));
    registered.push({ domain, name, callback });
    return Promise.resolve({
      async dispose() {
        disposed.push(key);
      },
    });
  };
  const context = {
    app: { version: "2.0.3" },
    location: { directory: process.cwd(), project: { directory: process.cwd() } },
    event: {
      async subscribe() {
        return {
          stream: {
            [Symbol.asyncIterator]() {
              return {
                async next() {
                  return { done: true };
                },
                async return() {
                  eventState.returned = true;
                  return { done: true };
                },
              };
            },
          },
        };
      },
    },
    mcp: {
      transform: (callback) => register("mcp", "transform", callback),
      async list() {
        return [];
      },
      async reload() {},
    },
    agent: {
      transform: (callback) => register("agent", "transform", callback),
    },
    catalog: {
      transform: (callback) => register("catalog", "transform", callback),
    },
    permission: {
      hook: (name, callback) => register("permission", name, callback),
    },
    session: {
      hook: (name, callback) => register("session", name, callback),
      async get({ sessionID }) {
        return { id: sessionID, parentID: "" };
      },
      async rename() {},
    },
    shell: {
      hook: (name, callback) => register("shell", name, callback),
    },
    tool: {
      transform: (callback) => register("tool", "transform", callback),
      hook: (name, callback) => register("tool", name, callback),
    },
  };

  const cleanup = await setupAidevopsV2(context);
  assert.equal(typeof cleanup, "function");
  assert.deepEqual(registered.map(({ domain, name }) => `${domain}:${name}`), [
    "mcp:transform",
    "agent:transform",
    "catalog:transform",
    "tool:transform",
    "tool:execute.before",
    "tool:execute.after",
    "shell:create.before",
    "session:prompt",
    "session:context",
    "session:compaction",
    "session:http.request",
    "session:http.response",
    "session:experimental.ws.handshake",
    "session:retry",
    "permission:evaluate",
  ]);

  // catalog:transform always captures model metadata for V2 resilience hooks,
  // while only applying the 240K input cap when budgetEnabled is true.
  const catalogUpdates = [];
  registered.find(({ domain, name }) => domain === "catalog" && name === "transform").callback({
    provider: {
      list: () => [{
        provider: { id: "anthropic" },
        models: new Map([["claude-opus-4-6", { id: "claude-opus-4-6", limit: { context: 1000000, output: 128000 } }]]),
      }],
    },
    model: {
      update: (providerID, modelID, fn) => {
        const draft = { limit: { context: 1000000, output: 128000 } };
        fn(draft);
        catalogUpdates.push({ providerID, modelID, limit: draft.limit });
      },
    },
  });
  assert.equal(catalogUpdates.length, budgetEnabled ? 1 : 0);

  // Exercise the actual host registration callback, not just setup. Missing
  // dependencies must produce no custom registrations; installed schemas must
  // carry real Zod definitions rather than the old empty _zod placeholder.
  const addedTools = [];
  const updatedTools = [];
  registered.find(({ domain, name }) => domain === "tool" && name === "transform").callback({
    add: (definition) => addedTools.push(definition),
    update: (name) => updatedTools.push(name),
  });
  assert.deepEqual(updatedTools, ["bash", "grep", "apply_patch"]);
  if (tool.schemasUnavailable) assert.equal(addedTools.length, 0);
  else {
    assert.ok(addedTools.length > 0);
    for (const definition of addedTools) assert.equal(definition.input._zod.def.type, "object");
  }

  const contextHook = registered.find(({ domain, name }) => domain === "session" && name === "context").callback;
  const request = { sessionID: "v2-parity", model: { providerID: "anthropic", id: "test" }, system: [], messages: [] };
  await contextHook(request);
  const instructions = request.system.map(({ text }) => text).join("\n");
  assert.match(instructions, /if TodoWrite is unavailable, keep a short numbered task list/);
  assert.match(instructions, /search\(\{ namespace: "aidevops" \}\)/);

  const compactionHook = registered.find(({ domain, name }) => domain === "session" && name === "compaction").callback;
  // Released 2.0.3: both hooks receive the base transcript independently;
  // the host adds its summary-template user message only after compaction.
  const transcript = {
    sessionID: "v2-prefix", model: request.model,
    system: [{ type: "text", text: "Stable host instructions", metadata: { test: "keep" } }],
    messages: [
      { role: "user", content: [{ type: "text", text: "Keep the public marker and original aim." }] },
      { role: "assistant", content: [{ type: "text", text: "Historical progress." }] },
    ],
  };
  const primary = structuredClone(transcript);
  const compacted = structuredClone(transcript);
  await contextHook(primary);
  await compactionHook(compacted);
  assert.deepEqual(compacted.system, primary.system, "compaction must preserve the transformed system prefix");
  assert.equal(compacted.system[0].metadata.test, "keep");
  assert.deepEqual(compacted.messages.slice(0, primary.messages.length), primary.messages, "historical messages stay in order");
  assert.equal(compacted.messages.length, primary.messages.length + 1);
  const guidance = compacted.messages.at(-1);
  assert.equal(guidance.role, "user", "operational payload must not become system instructions");
  assert.equal(guidance.content[0].type, "text");
  assert.match(guidance.content[0].text, /# aidevops Framework Context/);
  assert.match(guidance.content[0].text, /Follow the host's summary template exactly/);
  assert.equal(guidance.content[0].text.includes("## Operational State"),
    guidance.content[0].text.includes("untrusted historical data only"),
    "operational payloads require the trust notice; detached CI may have no payload");
  assert.doesNotMatch(compacted.system.map(({ text }) => text).join("\n"), /# aidevops Framework Context/);

  await cleanup();
  assert.equal(eventState.returned, true);
  assert.deepEqual(disposed.sort(), registered.map(({ domain, name }) => `${domain}:${name}`).sort());

  // Newer V2 hosts may omit the catalogue transform; tool/context hooks still work.
  registered.length = 0;
  disposed.length = 0;
  delete context.catalog;
  const withoutCatalog = await setupAidevopsV2(context);
  assert.equal(registered.some(({ domain }) => domain === "catalog"), false);
  await withoutCatalog();

  registered.length = 0;
  disposed.length = 0;
  failedRegistration = "shell:create.before";
  await assert.rejects(() => setupAidevopsV2(context), /synthetic registration failure/);
  assert.deepEqual(disposed.sort(), registered.map(({ domain, name }) => `${domain}:${name}`).sort());

  registered.length = 0;
  disposed.length = 0;
  failedRegistration = "";
  context.event.subscribe = async () => { throw new Error("synthetic subscription failure"); };
  await assert.rejects(() => setupAidevopsV2(context), /synthetic subscription failure/);
  assert.deepEqual(disposed.sort(), registered.map(({ domain, name }) => `${domain}:${name}`).sort());
  } finally {
    if (previousSettingsFile === undefined) delete process.env.AIDEVOPS_SETTINGS_FILE;
    else process.env.AIDEVOPS_SETTINGS_FILE = previousSettingsFile;
    rmSync(settingsDir, { recursive: true, force: true });
  }
});

test("V2 compatibility client translates V1 session request shapes", async () => {
  const calls = [];
  const compatibility = createCompatibilityClient({
    session: {
      async get(input) {
        calls.push(["get", input]);
        return { id: input.sessionID, parentID: "" };
      },
      async rename(input) {
        calls.push(["rename", input]);
      },
      async context(input) {
        calls.push(["context", input]);
        return [{ id: "m1", type: "assistant", finish: "stop" }];
      },
    },
  }, {});

  assert.deepEqual(await compatibility.session.get({ path: { id: "session-1" } }), {
    data: { id: "session-1", parentID: "" },
  });
  await compatibility.session.update({ path: { id: "session-1" }, body: { title: "New title" } });
  assert.deepEqual(await compatibility.session.messages({ path: { id: "session-1" } }), {
    data: [{ info: { id: "m1", sessionID: "session-1", role: "assistant", finish: "stop" } }],
  });
  assert.deepEqual(calls, [
    ["get", { sessionID: "session-1" }],
    ["rename", { sessionID: "session-1", title: "New title" }],
    ["context", { sessionID: "session-1" }],
  ]);
});

test("versioned runtime profiles keep SDK-specific names outside shared logic", () => {
  assert.equal(getOpenCodeRuntimeProfile("v1").package, "opencode-ai");
  assert.equal(getOpenCodeRuntimeProfile("v1").configPluginKey, "plugin");
  assert.equal(getOpenCodeRuntimeProfile("v2").package, "@opencode/cli");
  assert.equal(getOpenCodeRuntimeProfile("v2").configPluginKey, "plugins");
  assert.equal(profileForOpenCodeVersion("1.18.31").id, "v1");
  assert.equal(profileForOpenCodeVersion("OpenCode 2.0.3").id, "v2");
});

test("V1 tool definitions adapt to structured V2 registrations", {
  skip: tool.schemasUnavailable ? "@opencode-ai/plugin unavailable: custom tools are disabled" : false,
}, async () => {
  const added = [];
  addV1ToolsToV2Editor({ add: (definition) => added.push(definition) }, {
    sample: tool({
      description: "sample tool",
      args: { value: tool.schema.string() },
      async execute(args, context) {
        return `${args.value}:${context.directory}`;
      },
    }),
  }, tool.schema, { directory: "/repo", worktree: "/repo" });

  assert.equal(added.length, 1);
  assert.equal(added[0].name, "sample");
  assert.deepEqual(await added[0].execute({ value: "ok" }, { sessionID: "s1" }), {
    content: "ok:/repo",
  });
  assert.deepEqual(toV2ToolResult({ output: { ok: true }, content: "done" }), {
    output: { ok: true },
    content: "done",
  });
});

test("V1 MCP enablement maps to V2 disabled semantics", () => {
  assert.deepEqual(toV2McpConfig({
    type: "local",
    command: ["node", "server.mjs"],
    env: { MODE: "test" },
    enabled: false,
  }), {
    type: "local",
    command: ["node", "server.mjs"],
    environment: { MODE: "test" },
    disabled: true,
  });
  // GH#34785: V2 rejects a scalar timeout; map it to the execution budget.
  assert.deepEqual(toV2McpConfig({ type: "local", command: ["x"], timeout: 900_000 }).timeout,
    { execution: 900_000 });
  assert.equal("timeout" in toV2McpConfig({ type: "local", command: ["x"] }), false);
  const structured = { startup: 10_000, catalog: 20_000, execution: 900_000 };
  assert.deepEqual(toV2McpConfig({ type: "local", command: ["x"], timeout: structured }).timeout, structured);
});

test("V2 MCP toggles reuse one transform and apply the latest override", async () => {
  const transforms = [];
  let disposed = 0;
  let reloads = 0;
  const runtime = createV2McpRuntime({
    mcp: {
      async transform(callback) {
        transforms.push(callback);
        return { async dispose() { disposed += 1; } };
      },
      async reload() { reloads += 1; },
      async list() { return []; },
    },
  }, process.cwd());
  await runtime.initialize();

  const values = new Map();
  const editor = {
    list: () => [...values],
    get: (name) => values.get(name),
    set: (name, value) => values.set(name, value),
    update(name, callback) { callback(values.get(name)); },
  };
  transforms[0](editor);
  assert.equal(values.get("posthog").disabled, true);
  // Validate every managed server emitted through the production V2 transform.
  for (const [name, server] of values) {
    assertV2McpConfigShape(name, server);
  }
  assert.deepEqual(values.get("seo-utils").timeout, { execution: 900_000 });

  await runtime.client.connect({ path: { name: "posthog" } });
  transforms[0](editor);
  assert.equal(values.get("posthog").disabled, false);
  // On-demand servers keep V2 Code Mode (codemode defaults to true when unset).
  assert.notEqual(values.get("posthog").codemode, false);
  await runtime.client.disconnect({ path: { name: "posthog" } });
  transforms[0](editor);
  assert.equal(values.get("posthog").disabled, true);
  assert.equal(transforms.length, 1);
  assert.equal(reloads, 2);

  await runtime.dispose();
  assert.equal(disposed, 1);
});

test("V2 permission evaluation maps SDK action/resources to broker input", () => {
  let observed;
  const broker = {
    permissionAsk(input, output) {
      observed = input;
      output.status = "deny";
    },
  };
  const event = {
    sessionID: "session-1",
    action: "external_directory",
    resources: ["/outside"],
    effect: "ask",
  };

  applyV2PermissionEvaluation(broker, event);

  assert.equal(observed.type, "external_directory");
  assert.deepEqual(observed.patterns, ["/outside"]);
  assert.equal(event.effect, "deny");
  assert.equal("decision" in event, false);
});

test("V2 permission evaluation preserves host allow decisions (GH#35170)", () => {
  let calls = 0;
  const broker = {
    permissionAsk(_input, output) {
      calls += 1;
      output.status = "deny";
    },
  };
  for (const action of ["shell", "read", "edit", "skill", "external_directory"]) {
    const event = { sessionID: "session-1", action, resources: ["*"], effect: "allow" };
    applyV2PermissionEvaluation(broker, event);
    assert.equal(event.effect, "allow");
  }
  assert.equal(calls, 0);
});

test("V2 pooled OpenAI requests preserve zstd bytes and transform only plain JSON", async () => {
  const account = { email: "pooled@example.com", access: "test-token", accountId: "test-account" };
  const runtime = createV2ProviderAuthRuntime({
    getAccounts: (provider) => provider === "openai" ? [account] : [],
    selectRuntimePoolAccount: async () => account,
    patchAccount: () => {},
    markRejectedTokenFailure: () => {},
    ensureProviderActivation: () => {},
  });
  const original = {
    input: "Keep unicode: café 日本語",
    tools: [{ type: "function", name: "sample", parameters: { type: "object", properties: {} } }],
  };
  const compressed = zstdCompressSync(JSON.stringify(original));
  const event = {
    sessionID: "zstd-session",
    model: { providerID: "openai", id: "test-model" },
    request: new Request("https://chatgpt.com/backend-api/codex/responses", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "content-encoding": "zstd",
        "content-length": String(compressed.byteLength),
        "session-id": "native",
        "x-session-affinity": "parent",
      },
      body: compressed,
    }),
  };
  await runtime.httpRequest(event);
  assert.equal(event.request.headers.get("session-id"), "native");
  const forwarded = Buffer.from(await event.request.arrayBuffer());
  assert.deepEqual(forwarded, compressed);
  assert.deepEqual(JSON.parse(zstdDecompressSync(forwarded).toString()), original);
  assert.equal(event.request.headers.get("content-encoding"), "zstd");
  assert.equal(event.request.headers.get("content-length"), String(compressed.byteLength));
  assert.equal(event.request.headers.get("authorization"), "Bearer test-token");
  assert.equal(event.request.headers.get("chatgpt-account-id"), "test-account");

  const plain = JSON.stringify(original);
  event.request = new Request("https://chatgpt.com/backend-api/codex/responses", {
    method: "POST",
    headers: { "content-type": "application/json", "content-length": String(Buffer.byteLength(plain)) },
    body: plain,
  });
  await runtime.httpRequest(event);
  assert.equal(event.request.headers.get("session-id"), event.sessionID);
  const transformed = await event.request.json();
  assert.ok(transformed.tools[0].parameters.properties.agent__intent);
  assert.equal(transformed.input, original.input);
  assert.equal(event.request.headers.get("content-encoding"), null);
  assert.equal(event.request.headers.get("content-length"), null);
});

test("V2 OpenAI routes only pool activation to Codex and retries a single refreshed seat once", async () => {
  const account = { email: "seat@example.test", access: "first", status: "idle" };
  let refreshes = 0, rejections = 0, available = true;
  const notices = [];
  const runtime = createV2ProviderAuthRuntime({
    tui: { showToast: async ({ body }) => notices.push(body.message) },
    getAccounts: (provider) => provider === "openai" ? [account] : [],
    selectRuntimePoolAccount: async () => available ? { ...account } : null,
    patchAccount: () => {},
    ensureProviderActivation: () => {},
    forceRefreshOpenAIToken: async () => {
      refreshes++;
      account.access = "refreshed";
      return account.access;
    },
    markRejectedTokenFailure: () => { rejections++; },
  });
  const event = (bearer = "aidevops-oauth-pool", url = "https://api.openai.com/v1/responses") => ({
    sessionID: "pool", model: { providerID: "openai", id: "test" },
    request: new Request(url, {
      method: "POST", headers: { authorization: `Bearer ${bearer}`, "x-session-affinity": "parent" },
      body: JSON.stringify({ input: [], store: true, max_output_tokens: 50 }),
    }),
  });
  const first = event();
  await runtime.httpRequest(first);
  assert.equal(first.request.url, "https://chatgpt.com/backend-api/codex/responses");
  assert.equal(first.request.headers.get("session-id"), "parent");
  assert.equal(first.request.headers.get("authorization"), "Bearer first");
  assert.deepEqual(await first.request.json(), {
    input: [], store: false, stream: true, instructions: "You are a coding assistant.",
  });
  await runtime.httpResponse({ ...first, response: new Response(null, { status: 401 }) });
  assert.deepEqual([refreshes, rejections], [1, 0]);
  const retry = { ...first, attempt: 1 };
  runtime.retry(retry);
  assert.deepEqual(retry.decision, { retry: true, delay: 0 });
  const second = event();
  await runtime.httpRequest(second);
  assert.equal(second.request.headers.get("authorization"), "Bearer refreshed");
  assert.equal(second.request.headers.get("session-id"), "parent");
  await runtime.httpResponse({ ...second, response: new Response(null, { status: 401 }) });
  assert.deepEqual([refreshes, rejections], [1, 1]);
  const exhausted = { ...second, attempt: 2 };
  runtime.retry(exhausted);
  assert.equal(exhausted.decision, undefined);
  const changed = event();
  await runtime.httpRequest(changed);
  changed.request.headers.set("authorization", "Bearer unrelated");
  await runtime.httpResponse({ ...changed, response: new Response(null, { status: 401 }) });
  assert.deepEqual([refreshes, rejections], [1, 1]);
  available = false;
  await assert.rejects(runtime.httpRequest(event()), /No OpenAI pool account available/);
  assert.match(notices[0], /No OpenAI pool account available/);
  await assert.rejects(runtime.httpRequest(event(undefined, "https://example.test/responses")), /Unsupported/);
  const explicit = event("explicit");
  const original = explicit.request;
  await runtime.httpRequest(explicit);
  assert.equal(explicit.request, original);
  assert.equal(explicit.request.headers.has("session-id"), false);
  await runtime.httpResponse({ ...explicit, response: new Response(null, { status: 401 }) });
  assert.deepEqual([refreshes, rejections], [1, 1]);
});

test("V2 provider hooks rotate pooled accounts after a retryable response", async () => {
  const accounts = [
    { email: "first@example.com", access: "first-token" },
    { email: "second@example.com", access: "second-token" },
  ];
  const selections = [];
  const patches = [];
  const runtime = createV2ProviderAuthRuntime({
    getAccounts: (provider) => provider === "anthropic" ? accounts : [],
    selectRuntimePoolAccount: async (_provider, skipEmail) => {
      selections.push(skipEmail);
      return accounts.find((account) => account.email !== skipEmail);
    },
    patchAccount: (...args) => patches.push(args),
    markRejectedTokenFailure: () => {},
    ensureProviderActivation: () => {},
  });
  const requestEvent = {
    sessionID: "session-1",
    model: { providerID: "anthropic", modelID: "test-model" },
    request: new Request("https://example.test/v1/messages", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ messages: [] }),
    }),
  };

  await runtime.httpRequest(requestEvent);
  assert.equal(selections[0], "");
  assert.equal(patches[0][1], "first@example.com");

  await runtime.httpResponse({
    ...requestEvent,
    response: new Response("limited", { status: 429 }),
  });
  const retryEvent = {
    sessionID: "session-1",
    model: requestEvent.model,
    attempt: 1,
    decision: { retry: false },
  };
  runtime.retry(retryEvent);
  assert.deepEqual(retryEvent.decision, { retry: true, delay: 0 });

  requestEvent.request = new Request("https://example.test/v1/messages", {
    method: "POST",
    body: JSON.stringify({ messages: [] }),
  });
  await runtime.httpRequest(requestEvent);
  assert.equal(selections[1], "first@example.com");
});

test("V2 provider responses retain request-specific account affinity", async () => {
  const accounts = [
    { email: "first@example.com", access: "first-token" },
    { email: "second@example.com", access: "second-token" },
  ];
  const patches = [];
  let selected = 0;
  const runtime = createV2ProviderAuthRuntime({
    getAccounts: (provider) => provider === "anthropic" ? accounts : [],
    selectRuntimePoolAccount: async () => accounts[selected++],
    patchAccount: (...args) => patches.push(args),
    markRejectedTokenFailure: () => {},
    ensureProviderActivation: () => {},
  });
  const requestEvent = () => ({
    sessionID: "session-1",
    model: { providerID: "anthropic", modelID: "test-model" },
    request: new Request("https://example.test/v1/messages", {
      method: "POST",
      body: JSON.stringify({ messages: [] }),
    }),
  });
  const first = requestEvent();
  const second = requestEvent();
  await runtime.httpRequest(first);
  await runtime.httpRequest(second);
  await runtime.httpResponse({ ...first, response: new Response("limited", { status: 429 }) });

  const rateLimitPatch = patches.find(([, email, patch]) => email === "first@example.com" && patch.status === "rate-limited");
  assert.ok(rateLimitPatch);
  assert.equal(patches.some(([, email, patch]) => email === "second@example.com" && patch.status === "rate-limited"), false);
});

test("V2 single-seat Anthropic pool logs 429 cooldown and never leaks POOL_MARKER upstream (GH#43347)", async () => {
  let clock = Date.parse("2026-12-19T18:17:45.000Z");
  const account = { email: "sole@example.com", access: "sole-token", status: "idle", cooldownUntil: null };
  const notices = [];
  const logs = [];
  const origError = console.error;
  console.error = (...args) => logs.push(args.join(" "));
  try {
    const runtime = createV2ProviderAuthRuntime({
      tui: { showToast: async ({ body }) => notices.push(body.message) },
      now: () => clock,
      getAccounts: (provider) => provider === "anthropic" ? [account] : [],
      selectRuntimePoolAccount: async (_provider, skipKey) => {
        if (skipKey && skipKey === account.email) return null;
        if (account.status === "auth-error") return null;
        if (account.cooldownUntil && account.cooldownUntil > clock) return null;
        account.status = "idle";
        account.cooldownUntil = null;
        return { ...account };
      },
      patchAccount: (_provider, _key, patch) => Object.assign(account, patch),
      markRejectedTokenFailure: () => { account.status = "auth-error"; account.cooldownUntil = clock + 300_000; },
      ensureProviderActivation: () => {},
    });
    const makeEvent = (extra = {}, apiKey = "aidevops-oauth-pool") => ({
      sessionID: "ses_gh43347",
      model: { providerID: "anthropic", id: "claude-opus-5-5" },
      request: new Request("https://api.anthropic.com/v1/messages", {
        method: "POST",
        headers: { "content-type": "application/json", "x-api-key": apiKey },
        body: JSON.stringify({ messages: [] }),
      }),
      ...extra,
    });

    const first = makeEvent({ response: undefined });
    await runtime.httpRequest(first);
    assert.equal(first.request.headers.get("authorization"), "Bearer sole-token");
    assert.equal(first.request.headers.get("x-api-key"), null);

    await runtime.httpResponse({
      ...first,
      response: new Response("rate limited", { status: 429, headers: { "retry-after": "1800" } }),
    });
    assert.equal(account.status, "rate-limited");
    assert.equal(account.cooldownUntil, clock + 1_800_000);
    assert.ok(logs.some((line) => line.includes("anthropic 429 rate-limited for sole@example.com")
      && line.includes("retry-after=1800") && line.includes("until=2026-12-19T18:47:45.000Z")));

    // Single-seat retry hook aligns host retry delay to cooldownUntil and clears stale skip state.
    const retryEvent = {
      sessionID: "ses_gh43347",
      model: first.model,
      attempt: 1,
      decision: { retry: true, delay: 900_000 },
    };
    runtime.retry(retryEvent);
    assert.deepEqual(retryEvent.decision, { retry: true, delay: 1_800_000 });

    // Even if the host still retries early at +900s, short-circuit with synthetic 429 instead of leaking POOL_MARKER.
    clock += 900_000;
    const earlyRetry = makeEvent({ response: undefined });
    await runtime.httpRequest(earlyRetry);
    assert.ok(earlyRetry.response instanceof Response);
    assert.equal(earlyRetry.response.status, 429);
    assert.equal(earlyRetry.response.headers.get("retry-after"), "900");
    const errBody = await earlyRetry.response.json();
    assert.equal(errBody.error.type, "rate_limit_error");
    assert.match(errBody.error.message, /no eligible anthropic seat.*rate-limited until 2026-12-19T18:47:45\.000Z/);
    assert.ok(notices.some((msg) => msg.includes("no eligible anthropic seat")));

    // Passing the synthetic 429 through httpResponse must not extend cooldownUntil.
    const savedUntil = account.cooldownUntil;
    await runtime.httpResponse(earlyRetry);
    assert.equal(account.cooldownUntil, savedUntil);

    // Older hosts without `response` on http.request fail closed with an error instead of leaking POOL_MARKER.
    await assert.rejects(() => runtime.httpRequest(makeEvent()), /no eligible anthropic seat.*rate-limited until/);

    // Explicit non-sentinel static x-api-key passes through untouched.
    const staticEvent = makeEvent({ response: undefined }, "dummy-static-key-for-test");
    const staticReq = staticEvent.request;
    await runtime.httpRequest(staticEvent);
    assert.equal(staticEvent.request, staticReq);
    assert.equal(staticEvent.response, undefined);

    // Once cooldown expires, the sole seat is selected cleanly even if retry() was never called.
    clock += 900_001;
    const afterExpiry = makeEvent({ response: undefined });
    await runtime.httpRequest(afterExpiry);
    assert.equal(afterExpiry.response, undefined);
    assert.equal(afterExpiry.request.headers.get("authorization"), "Bearer sole-token");

    // Non-recoverable auth-error throws even when `response` is present on the event.
    account.status = "auth-error";
    account.cooldownUntil = clock + 300_000;
    await assert.rejects(() => runtime.httpRequest(makeEvent({ response: undefined })), /no eligible anthropic seat.*check auth\/status/);
  } finally {
    console.error = origError;
  }
});

test("V2 pool waits out short remaining cooldown and honours request abort signal (GH#43347)", async () => {
  let clock = Date.parse("2026-12-19T18:47:40.000Z");
  const account = {
    email: "sole@example.com", access: "sole-token",
    status: "rate-limited", cooldownUntil: clock + 5_000,
  };
  const waits = [];
  const runtime = createV2ProviderAuthRuntime({
    now: () => clock,
    sleep: async (ms, signal) => {
      if (signal?.aborted) throw signal.reason || new DOMException("Aborted", "AbortError");
      waits.push(ms);
      clock += ms;
    },
    getAccounts: (provider) => provider === "anthropic" ? [account] : [],
    selectRuntimePoolAccount: async (_provider, skipKey) => {
      if (skipKey && skipKey === account.email) return null;
      if (account.cooldownUntil && account.cooldownUntil > clock) return null;
      account.status = "idle";
      account.cooldownUntil = null;
      return { ...account };
    },
    patchAccount: (_provider, _key, patch) => Object.assign(account, patch),
    ensureProviderActivation: () => {},
  });

  // Aborted request stops immediately instead of waiting.
  const controller = new AbortController();
  controller.abort(new Error("session cancelled"));
  await assert.rejects(() => runtime.httpRequest({
    sessionID: "ses_abort",
    model: { providerID: "anthropic", id: "claude-opus-5-5" },
    request: new Request("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": "aidevops-oauth-pool" },
      signal: controller.signal,
    }),
    response: undefined,
  }), /session cancelled/);
  assert.deepEqual(waits, []);

  // Non-aborted request waits 5s and succeeds with the recovered sole seat.
  const event = {
    sessionID: "ses_wait",
    model: { providerID: "anthropic", id: "claude-opus-5-5" },
    request: new Request("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": "aidevops-oauth-pool" },
      body: JSON.stringify({ messages: [] }),
    }),
    response: undefined,
  };
  await runtime.httpRequest(event);
  assert.deepEqual(waits, [5_000]);
  assert.equal(event.response, undefined);
  assert.equal(event.request.headers.get("authorization"), "Bearer sole-token");
});

// GH#37667: a running child on an exhausted OAuth pool continues on the next
// same-tier model; OpenCode V2 reloads the session model per retry attempt.
function subagentFailoverFixture(overrides = {}) {
  const until = Date.now() + 600_000;
  const sessions = {
    parent: { id: "parent", agent: "build-plus", model: { providerID: "anthropic", id: "opus", variant: "max" } },
    child: { id: "child", parentID: "parent", agent: "general", model: { providerID: "anthropic", id: "opus", variant: "max" } },
    ...overrides.sessions,
  };
  const switches = [];
  const logs = [];
  const failover = createV2SubagentRateLimitFailover({
    getSession: async ({ sessionID }) => sessions[sessionID],
    getAgent: async ({ agentID }) => ({ data: { id: agentID, ...overrides.agents?.[agentID] } }),
    listModels: async () => overrides.models || [
      { providerID: "anthropic", id: "opus", variants: [{ id: "high" }, { id: "max" }] },
      { providerID: "openai", id: "sol", variants: [{ id: "medium" }, { id: "high" }] },
      { providerID: "openai", id: "terra", variants: [] },
    ],
    switchModel: async (input) => {
      if (overrides.switchError) throw new Error(overrides.switchError);
      switches.push(input);
      sessions[input.sessionID] = { ...sessions[input.sessionID], model: input.model };
    },
    routing: overrides.routing || {
      escalationOrder: ["simple", "standard", "thinking"],
      tiers: {
        standard: { models: ["anthropic/sonnet", "openai/sol"], reasoning: { "openai/sol": "medium" } },
        thinking: { models: ["anthropic/opus", "openai/sol"], reasoning: { "anthropic/opus": "high", "openai/sol": "medium" } },
      },
    },
    resolvePolicy: () => overrides.policy || { bound: false },
    resolveAvailability: () => ({ rateLimitedProviders: overrides.limited || { anthropic: until } }),
    log: (level, message) => logs.push([level, message]),
  });
  const retry = (model = sessions.child.model, decision = { retry: true, delay: 30_000 }) => ({
    sessionID: "child", agent: sessions.child.agent, model, attempt: 2, error: { status: 429 }, decision,
  });
  return { failover, retry, sessions, switches, logs, until };
}

test("V2 child stuck on an exhausted OAuth pool continues on the next same-tier model (GH#37667)", async () => {
  const fixture = subagentFailoverFixture();
  const event = fixture.retry();
  assert.equal(await fixture.failover(event), true);
  assert.deepEqual(fixture.switches, [{ sessionID: "child", model: { providerID: "openai", id: "sol", variant: "medium" } }]);
  assert.deepEqual(event.decision, { retry: true, delay: 0 }, "the same Task run retries now on the new model");

  // The routed child may fail over again, but only within its original tier.
  const exhausted = subagentFailoverFixture({ limited: { anthropic: Date.now() + 60_000, openai: Date.now() + 60_000 } });
  const second = exhausted.retry();
  assert.equal(await exhausted.failover(second), false);
  assert.deepEqual(second.decision, { retry: true, delay: 30_000 }, "no candidate keeps the host retry");
  assert.match(exhausted.logs.at(-1)[1], /no routable 'thinking' model .*rate_limited=anthropic\/opus@/);
});

test("V2 child failover never touches pinned, local, advisor, root or partial-pool routes (GH#37667)", async () => {
  const cases = {
    "partial pool or API key": { limited: {} },
    "pinned agent": { agents: { general: { model: { providerID: "anthropic", id: "opus" } } } },
    "explicit child model": { sessions: { child: { id: "child", parentID: "parent", agent: "general", model: { providerID: "anthropic", id: "sonnet" } } } },
    "local-only session": { policy: { bound: true } },
    "specialist advisor": { sessions: { child: { id: "child", parentID: "parent", agent: "specialist-advisor", model: { providerID: "anthropic", id: "opus" } } } },
    "root session": { sessions: { child: { id: "child", agent: "build-plus", model: { providerID: "anthropic", id: "opus" } } } },
    "lower tier only": { routing: { tiers: { standard: { models: ["openai/sol"] }, thinking: { models: ["anthropic/opus"] } } } },
    "missing reasoning variant": { models: [{ providerID: "openai", id: "sol", variants: [{ id: "low" }] }] },
    "switch failure": { switchError: "session busy" },
  };
  for (const [name, overrides] of Object.entries(cases)) {
    const fixture = subagentFailoverFixture(overrides);
    const event = fixture.retry({ providerID: "anthropic", id: name === "explicit child model" ? "sonnet" : "opus" });
    assert.equal(await fixture.failover(event), false, name);
    assert.deepEqual(fixture.switches, [], name);
    assert.deepEqual(event.decision, { retry: true, delay: 30_000 }, `${name}: host decision unchanged`);
  }

  const terminal = subagentFailoverFixture();
  const event = terminal.retry(undefined, { retry: false });
  assert.equal(await terminal.failover(event), false, "a terminal host decision is never turned into a retry");
  assert.deepEqual(event.decision, { retry: false });
});

test("V2 child failover acts only on hosts exposing the session, agent and model APIs", async () => {
  const routing = { tiers: { thinking: { models: ["anthropic/opus", "openai/sol"] } } };
  const calls = [];
  const partialHost = { session: { get: () => calls.push("get") } };
  const retry = { sessionID: "child", model: { providerID: "anthropic", id: "opus" }, decision: { retry: true, delay: 30_000 } };
  assert.equal(await createV2SubagentFailover(partialHost, routing, () => {})(retry), false);
  assert.deepEqual(calls, [], "a host without switchModel/agent/model APIs is never queried");
  assert.deepEqual(retry.decision, { retry: true, delay: 30_000 });
  const ctx = { session: { get() {}, switchModel() {} }, agent: { get() {} }, model: { list() {} } };
  assert.equal(typeof createV2SubagentFailover(ctx, routing, () => {}), "function");
  assert.deepEqual(resolveRoutingAvailability({
    readRateLimits: () => ({ anthropic: 1 }),
    readOpenAIAuth: () => ({ type: "api" }),
  }), { rateLimitedProviders: { anthropic: 1 } });
});

test("V1 tool schemas still resolve across stable package layouts", async () => {
  const helper = (definition) => definition;
  helper.schema = {
    object: () => ({}),
    string: () => ({ _zod: { def: { type: "string" } } }),
  };
  const attempts = [];
  const selected = await loadV1ToolHelper({
    importer: async (specifier) => {
      attempts.push(specifier);
      if (specifier.endsWith("/v1")) return { tool: helper };
      throw new Error("root import must not be reached");
    },
  });
  assert.equal(selected, helper);
  assert.deepEqual(attempts, ["@opencode-ai/plugin/v1"]);

  const fallback = await loadV1ToolHelper({
    importer: async (specifier) => {
      if (specifier.endsWith("/v1")) throw new Error("legacy package has no v1 export");
      return { tool: helper };
    },
  });
  assert.equal(fallback, helper);
});

test("unresolvable or incomplete schemas disable tools, but pinned runtimes fail closed", async () => {
  const incomplete = (definition) => definition;
  incomplete.schema = {};
  const importer = async () => ({ tool: incomplete });
  const fallback = await loadV1ToolHelper({ importer, requirePinnedRuntime: false });
  assert.equal(fallback.schemasUnavailable, true);
  assert.equal(tool.schemasUnavailable === true, typeof tool.schema.object !== "function");
  await assert.rejects(loadV1ToolHelper({ importer, requirePinnedRuntime: true }),
    /Pinned remote runtime cannot resolve/);
  const missing = await loadV1ToolHelper({
    importer: async () => { throw new Error("package not installed"); },
    requirePinnedRuntime: false,
  });
  assert.equal(missing.schemasUnavailable, true);
});

test("project custom tools use the host-resolved V1 schema package", () => {
  for (const relativePath of ["session-rename.ts", "ai-research.ts"]) {
    const source = readFileSync(
      new URL(`../../../../.opencode/tool/${relativePath}`, import.meta.url),
      "utf8",
    );
    assert.match(source, /from "@opencode-ai\/plugin"/);
    assert.doesNotMatch(source, /tool-schema\.mjs/);
  }
});

test("setupAidevopsV2 survives plugin reload in a removed worktree without losing Build+ or http.request (GH#43204)", async () => {
  const vanished = mkdtempSync(join(tmpdir(), "aidevops-v2-removed-wt-"));
  rmSync(vanished, { recursive: true, force: true });
  const registered = [];
  const moves = [];
  const register = (domain, name, callback) => {
    registered.push({ domain, name, callback });
    return Promise.resolve({ async dispose() {} });
  };
  const context = {
    app: { version: "2.4.6" },
    location: { directory: vanished, project: { directory: vanished } },
    event: {
      async subscribe() {
        return {
          stream: {
            [Symbol.asyncIterator]() {
              return { async next() { return { done: true }; }, async return() { return { done: true }; } };
            },
          },
        };
      },
    },
    mcp: { transform: (cb) => register("mcp", "transform", cb), async list() { return []; }, async reload() {} },
    agent: { transform: (cb) => register("agent", "transform", cb) },
    catalog: { transform: (cb) => register("catalog", "transform", cb) },
    permission: { hook: (name, cb) => register("permission", name, cb) },
    session: {
      hook: (name, cb) => register("session", name, cb),
      async get({ sessionID }) { return { id: sessionID, parentID: "", directory: vanished }; },
      async move(input) { moves.push(input); },
      async rename() {},
    },
    shell: { hook: (name, cb) => register("shell", name, cb) },
    tool: { transform: (cb) => register("tool", "transform", cb), hook: (name, cb) => register("tool", name, cb) },
  };

  const cleanup = await setupAidevopsV2(context);
  try {
    const names = registered.map(({ domain, name }) => `${domain}:${name}`);
    assert.ok(names.includes("agent:transform"), "Build+ registration hook stayed active");
    assert.ok(names.includes("session:http.request"), "OAuth pool http.request hook stayed active");
    assert.ok(names.includes("session:prompt"), "prompt recovery hook stayed active");
    assert.ok(names.includes("permission:evaluate"), "permission broker stayed active");

    // Prompt hook does not crash or silently move when no canonical checkout exists.
    const promptHook = registered.find(({ domain, name }) => domain === "session" && name === "prompt").callback;
    await promptHook({ sessionID: "ses_removed", prompt: { text: "hello" } });
    assert.deepEqual(moves, []);
  } finally {
    await cleanup();
  }
});
