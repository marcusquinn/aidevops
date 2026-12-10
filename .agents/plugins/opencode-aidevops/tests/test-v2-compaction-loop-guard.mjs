// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";

import { createCompactionAutoContinueGuard } from "../compaction-lifecycle.mjs";
import { CONTINUE_TEXT } from "../compaction-loop-recovery.mjs";
import { createSessionContinuationGuard } from "../session-continuation-guard.mjs";
import { createTtsrHooks } from "../ttsr.mjs";
import { setupAidevopsV2 } from "../v2.mjs";
import {
  collapseV2CheckpointRepetitions,
  createV2CompactionLoopGuard,
  createV2TextCompletionHandler,
} from "../v2-compaction-loop-guard.mjs";

const PREFIX = "## Objective\n- **active** — “complete OpenCode 2 migration checks, verify live runtime";
const UNIT = " and continue refining the shared parity checks without losing track";
const looping = (repeats) => PREFIX + UNIT.repeat(repeats);
const CLEAN = "## Objective\n- **active** — ship V2 parity.\n\n## Next Move\n1. Run tests.";

const settle = () => new Promise((resolve) => setImmediate(resolve));

function makeV2Context({ sessions = {}, contexts = {}, calls = [] } = {}) {
  return {
    session: {
      async get({ sessionID }) {
        return sessions[sessionID] || { id: sessionID, parentID: "" };
      },
      async context({ sessionID }) {
        return contexts[sessionID] || [];
      },
      async interrupt(input) {
        calls.push({ name: "interrupt", input });
        return { interrupted: true };
      },
      async compact(input) {
        calls.push({ name: "compact", input });
        return { id: "comp-rerun" };
      },
      async synthetic(input) {
        calls.push({ name: "synthetic", input });
        return { id: "syn-1" };
      },
    },
  };
}

function makeToastClient(calls) {
  return {
    tui: {
      async showToast(input) {
        calls.push({ name: "toast", input });
        return true;
      },
    },
  };
}

function makeCompatClient(ctx, calls) {
  return {
    ...makeToastClient(calls),
    session: {
      async get({ path }) {
        return { data: await ctx.session.get({ sessionID: path.id }) };
      },
      async messages({ path }) {
        return { data: await ctx.session.context({ sessionID: path.id }) };
      },
    },
  };
}

async function streamV2Compaction(guard, sessionID, text, { reason = "auto", id = "evt_c1" } = {}) {
  await guard.handleEvent({ event: { id, type: "session.compaction.started", data: { sessionID, reason } } });
  for (let index = 0; index < text.length; index += 48) {
    await guard.handleEvent({
      event: { type: "session.compaction.delta", data: { sessionID, text: text.slice(index, index + 48) } },
    });
  }
}

async function finishAbortedV2Compaction(guard, sessionID, reason = "auto") {
  await guard.handleEvent({
    event: {
      type: "session.compaction.failed",
      data: { sessionID, reason, error: { type: "compaction.interrupted", message: "interrupted" } },
    },
  });
  await guard.handleEvent({
    event: { type: "session.execution.interrupted", data: { sessionID, reason: "user" } },
  });
}

test("collapseV2CheckpointRepetitions collapses repeated checkpoint summaries only", () => {
  const checkpoint = `<conversation-checkpoint>\n<summary>\n${looping(60)}\n\n## Next Move\nACTIVE\n</summary>\n</conversation-checkpoint>`;
  const messages = [
    { role: "user", content: [{ type: "text", text: checkpoint }] },
    { role: "user", content: [{ type: "text", text: looping(60) }] },
    { role: "assistant", content: [{ type: "text", text: "Acknowledged." }] },
  ];
  const result = collapseV2CheckpointRepetitions(messages);
  assert.equal(result.collapsedMessages, 1);
  assert.equal(result.runs, 1);
  assert.ok(result.removed > 1000);
  assert.match(messages[0].content[0].text, /\[aidevops: removed \d+ chars of repeated summarizer text\]/);
  assert.match(messages[0].content[0].text, /## Next Move\nACTIVE\n<\/summary>/);
  assert.equal(messages[1].content[0].text, looping(60), "non-checkpoint user messages stay untouched");
  assert.equal(collapseV2CheckpointRepetitions(messages).runs, 0, "collapse is idempotent");
});

test("interactive V2 auto compaction loop interrupts, toasts, reruns, and continues primary session", async () => {
  const calls = [];
  const logs = [];
  const ctx = makeV2Context({ sessions: { s1: { id: "s1", parentID: "" } }, calls });
  const client = makeCompatClient(ctx, calls);
  const continuation = createCompactionAutoContinueGuard(client);
  const guard = createV2CompactionLoopGuard({
    ctx,
    client,
    continuation,
    qualityLog: (level, message) => logs.push(`${level} ${message}`),
  });

  await streamV2Compaction(guard, "s1", looping(80), { reason: "auto" });
  await settle();
  assert.deepEqual(calls.filter((c) => c.name === "interrupt").map((c) => c.input), [{ sessionID: "s1" }]);
  assert.equal(calls.filter((c) => c.name === "toast").length, 1);
  assert.equal(calls.find((c) => c.name === "toast").input.body.variant, "warning");
  assert.equal(calls.filter((c) => c.name === "compact").length, 0, "no rerun before failed compaction settles");

  await finishAbortedV2Compaction(guard, "s1", "auto");
  await settle();
  assert.deepEqual(calls.filter((c) => c.name === "compact").map((c) => c.input), [{ sessionID: "s1" }]);
  assert.equal(calls.filter((c) => c.name === "synthetic").length, 0, "continuation waits for rerun completion");

  await guard.handleEvent({ event: { id: "evt_c2", type: "session.compaction.started", data: { sessionID: "s1", reason: "manual" } } });
  await guard.handleEvent({ event: { type: "session.compaction.ended", data: { sessionID: "s1", reason: "manual", text: CLEAN } } });
  await settle();

  const synthetics = calls.filter((c) => c.name === "synthetic");
  assert.equal(synthetics.length, 1);
  assert.equal(synthetics[0].input.sessionID, "s1");
  assert.equal(synthetics[0].input.text, CONTINUE_TEXT);
  assert.equal(synthetics[0].input.resume, true);
  assert.ok(logs.every((line) => !line.includes("continue refining")), "logs never carry summary text");
});

test("V2 compaction loop recovery respects completed-child autocontinue guard", async () => {
  const calls = [];
  const ctx = makeV2Context({
    sessions: {
      childDone: { id: "childDone", parentID: "root" },
      childActive: { id: "childActive", parentID: "root" },
    },
    contexts: {
      childDone: [{ id: "m1", type: "assistant", finish: "stop" }],
      childActive: [{ id: "m2", type: "assistant", finish: "tool-calls" }],
    },
    calls,
  });
  const client = makeCompatClient(ctx, calls);
  const continuation = createCompactionAutoContinueGuard(client);
  const guard = createV2CompactionLoopGuard({ ctx, client, continuation });

  // Completed child: reruns compaction but NEVER resumes.
  await streamV2Compaction(guard, "childDone", looping(80), { reason: "auto", id: "evt_cd1" });
  await finishAbortedV2Compaction(guard, "childDone", "auto");
  await guard.handleEvent({ event: { id: "evt_cd2", type: "session.compaction.started", data: { sessionID: "childDone", reason: "manual" } } });
  await guard.handleEvent({ event: { type: "session.compaction.ended", data: { sessionID: "childDone", reason: "manual", text: CLEAN } } });
  await settle();
  assert.equal(calls.filter((c) => c.name === "compact" && c.input.sessionID === "childDone").length, 1);
  assert.equal(calls.filter((c) => c.name === "synthetic" && c.input.sessionID === "childDone").length, 0);

  // Incomplete child: reruns compaction and resumes via synthetic message.
  await streamV2Compaction(guard, "childActive", looping(80), { reason: "auto", id: "evt_ca1" });
  await finishAbortedV2Compaction(guard, "childActive", "auto");
  await guard.handleEvent({ event: { id: "evt_ca2", type: "session.compaction.started", data: { sessionID: "childActive", reason: "manual" } } });
  await guard.handleEvent({ event: { type: "session.compaction.ended", data: { sessionID: "childActive", reason: "manual", text: CLEAN } } });
  await settle();
  assert.equal(calls.filter((c) => c.name === "synthetic" && c.input.sessionID === "childActive").length, 1);
});

test("V2 compaction lifecycle event fallback tracks V2 session.created and session.step.ended", async () => {
  const failingClient = {
    session: {
      get: async () => { throw new Error("unavailable"); },
      messages: async () => { throw new Error("unavailable"); },
    },
  };
  const guard = createCompactionAutoContinueGuard(failingClient);
  guard.handleEvent({ event: { type: "session.created", data: { sessionID: "c-v2", parentID: "p-v2" } } });
  guard.handleEvent({ event: { type: "session.step.ended", data: { sessionID: "c-v2", finish: "stop" } } });
  const output = { enabled: true };
  assert.deepEqual(await guard.autoContinue({ sessionID: "c-v2" }, output), {
    enabled: false,
    reason: "child_terminal",
    finish: "stop",
  });
  assert.equal(output.enabled, false);
});

test("V2 manual compaction reruns without continuation and enforces retry limit", async () => {
  const calls = [];
  const ctx = makeV2Context({ sessions: { s1: { id: "s1", parentID: "" } }, calls });
  const guard = createV2CompactionLoopGuard({ ctx, client: makeToastClient(calls), shouldContinue: async () => true });

  for (const id of ["e1", "e2", "e3"]) {
    await streamV2Compaction(guard, "s1", looping(80), { reason: "manual", id });
    await settle();
    await finishAbortedV2Compaction(guard, "s1", "manual");
    await settle();
  }
  assert.equal(calls.filter((c) => c.name === "interrupt").length, 3);
  assert.equal(calls.filter((c) => c.name === "compact").length, 2);
  assert.equal(calls.filter((c) => c.name === "synthetic").length, 0);
  assert.equal(calls.filter((c) => c.name === "toast").at(-1).input.body.variant, "error");
});

test("headless V2 compaction loop never interrupts and collapses checkpoint in context", async () => {
  const calls = [];
  const ctx = makeV2Context({ calls });
  const guard = createV2CompactionLoopGuard({ ctx, client: makeToastClient(calls), isHeadless: () => true });

  await streamV2Compaction(guard, "h1", looping(80), { reason: "auto" });
  await settle();
  assert.equal(calls.length, 0);

  const event = {
    sessionID: "h1",
    messages: [{ role: "user", content: [{ type: "text", text: `<conversation-checkpoint>\n<summary>\n${looping(60)}\n</summary>\n</conversation-checkpoint>` }] }],
  };
  const repaired = guard.repairContext(event);
  assert.equal(repaired.runs, 1);
  assert.ok(event.messages[0].content[0].text.length < 600);
});

test("AIDEVOPS_COMPACTION_LOOP_GUARD=0 disables V2 guard completely", async () => {
  const calls = [];
  const ctx = makeV2Context({ calls });
  const guard = createV2CompactionLoopGuard({ ctx, client: makeToastClient(calls), env: { AIDEVOPS_COMPACTION_LOOP_GUARD: "0" } });
  await streamV2Compaction(guard, "s1", looping(80), { reason: "auto" });
  await finishAbortedV2Compaction(guard, "s1", "auto");
  assert.equal(calls.length, 0);
  const event = { messages: [{ role: "user", content: `<conversation-checkpoint>\n${looping(60)}\n</conversation-checkpoint>` }] };
  assert.equal(guard.repairContext(event).runs, 0);
});

test("V2 text completion handler bridges session.text.ended to TTSR and continuation steering", async () => {
  const seenTtsr = [];
  const logs = [];
  const continuationGuard = createSessionContinuationGuard({
    repository: process.cwd(),
    checkpointAdapter: { load: () => null, save: () => {}, resolve: () => {} },
    dirtyEdits: () => [],
    qualityLog: (level, message) => logs.push(`${level} ${message}`),
  });
  // Seed two active todos so a path-blocker yield triggers continuation steering.
  continuationGuard.beforeTool(
    { sessionID: "s-v2", callID: "c1", tool: "todowrite" },
    { args: { todos: [{ id: "1", content: "Fix A", status: "in_progress" }, { id: "2", content: "Fix B", status: "pending" }] } },
  );
  continuationGuard.afterTool({ sessionID: "s-v2", callID: "c1", tool: "todowrite" }, { output: "ok" });

  const handler = createV2TextCompletionHandler({
    textCompleteHook: async (input, output) => { seenTtsr.push({ input, text: output.text }); },
    continuationGuard,
    qualityLog: (level, message) => logs.push(`${level} ${message}`),
  });

  await handler({
    event: {
      type: "session.text.ended",
      data: {
        sessionID: "s-v2",
        assistantMessageID: "msg_1",
        ordinal: 0,
        text: "I am blocked on Fix A because the external API returned 503. Please advise.",
      },
    },
  });
  assert.equal(seenTtsr.length, 1);
  assert.equal(seenTtsr[0].input.sessionID, "s-v2");
  assert.equal(seenTtsr[0].input.messageID, "msg_1");

  // Deliver steering in V2 message shape.
  const v2Output = {
    messageFormat: "v2",
    messages: [{ role: "user", content: [{ type: "text", text: "Continue." }] }],
  };
  const delivered = continuationGuard.injectSteering({ sessionID: "s-v2" }, v2Output);
  assert.equal(delivered.injected, true);
  assert.equal(v2Output.messages.length, 2);
  assert.equal(v2Output.messages[1].role, "user");
  assert.equal(v2Output.messages[1].content[0].type, "text");
  assert.match(v2Output.messages[1].content[0].text, /\[aidevops continuation guard\]/);

  // User stop request in V2 shape drops ask steering undelivered.
  await handler({
    event: {
      type: "session.text.ended",
      data: {
        sessionID: "s-v2",
        assistantMessageID: "msg_2",
        ordinal: 0,
        text: "Should I proceed with Fix B?",
      },
    },
  });
  const stopOutput = {
    messageFormat: "v2",
    messages: [{ role: "user", content: [{ type: "text", text: "Stop here, that is enough for now." }] }],
  };
  assert.equal(continuationGuard.injectSteering({ sessionID: "s-v2" }, stopOutput).injected, false);
  assert.equal(stopOutput.messages.length, 1);
});

test("TTSR messagesTransformHook detects violations and injects V2 user messages", async () => {
  const logs = [];
  const { messagesTransformHook } = createTtsrHooks({
    agentsDir: "/nonexistent",
    scriptsDir: "/nonexistent",
    readIfExists: () => "",
    qualityLog: (level, message) => logs.push(`${level} ${message}`),
    run: () => "",
    intentField: "agent__intent",
    isHeadless: () => true,
  });

  const output = {
    messageFormat: "v2",
    messages: [
      { role: "user", content: [{ type: "text", text: "Find all scripts." }] },
      { role: "assistant", id: "msg_v2_1", content: [{ type: "text", text: "I'll use Glob to find the scripts." }] },
    ],
  };
  await messagesTransformHook({ sessionID: "s-ttsr-v2" }, output);
  assert.equal(output.messages.length, 3);
  assert.equal(output.messages[2].role, "user");
  assert.equal(output.messages[2].content[0].type, "text");
  assert.match(output.messages[2].content[0].text, /\[aidevops TTSR\].*no-glob-for-discovery/s);

  // Second pass deduplicates the same V2 assistant message.
  await messagesTransformHook({ sessionID: "s-ttsr-v2" }, output);
  assert.equal(output.messages.length, 3);
});

function createAsyncEventStream() {
  const queue = [];
  let waitNext = null;
  let closed = false;
  const resolveWaiter = (result) => {
    const resolve = waitNext;
    waitNext = null;
    resolve?.(result);
  };
  const emit = (event) => (waitNext ? resolveWaiter({ value: event, done: false }) : queue.push(event));
  const next = () => (queue.length > 0
    ? Promise.resolve({ value: queue.shift(), done: false })
    : closed ? Promise.resolve({ done: true }) : new Promise((resolve) => { waitNext = resolve; }));
  const close = () => {
    closed = true;
    resolveWaiter({ done: true });
    return Promise.resolve({ done: true });
  };
  return { emit, stream: { [Symbol.asyncIterator]: () => ({ next, return: close }) } };
}

function createSetupHarness() {
  const hooks = new Map();
  const { emit, stream } = createAsyncEventStream();
  const register = (domain, name, cb) => {
    hooks.set(`${domain}:${name}`, cb);
    return Promise.resolve({ dispose: async () => {} });
  };
  const context = {
    app: { version: "2.4.6" },
    location: { directory: process.cwd(), project: { directory: process.cwd() } },
    event: { subscribe: async () => ({ stream }) },
    mcp: { transform: (cb) => register("mcp", "transform", cb), list: async () => [], reload: async () => {} },
    agent: { transform: (cb) => register("agent", "transform", cb) },
    catalog: { transform: (cb) => register("catalog", "transform", cb) },
    permission: { hook: (name, cb) => register("permission", name, cb) },
    session: {
      hook: (name, cb) => register("session", name, cb),
      get: async ({ sessionID }) => ({ id: sessionID, parentID: "" }),
      context: async () => [],
      rename: async () => {},
    },
    shell: { hook: (name, cb) => register("shell", name, cb) },
    tool: { transform: (cb) => register("tool", "transform", cb), hook: (name, cb) => register("tool", name, cb) },
  };
  return { hooks, emit, context };
}

test("setupAidevopsV2 wires V2 text completion steering and checkpoint loop collapse end to end", async () => {
  const { hooks, emit, context } = createSetupHarness();
  const cleanup = await setupAidevopsV2(context);
  try {
    await hooks.get("tool:execute.before")({
      sessionID: "v2-e2e",
      id: "call-todo",
      tool: "todowrite",
      input: { todos: [{ id: "1", content: "Task A", status: "in_progress" }, { id: "2", content: "Task B", status: "pending" }] },
    });
    await hooks.get("tool:execute.after")({
      sessionID: "v2-e2e",
      id: "call-todo",
      tool: "todowrite",
      status: "completed",
      result: { content: "ok" },
    });
    emit({
      type: "session.text.ended",
      data: {
        sessionID: "v2-e2e",
        assistantMessageID: "msg-e2e-1",
        ordinal: 0,
        text: "I am blocked on Task A due to an upstream error. Please advise.",
      },
    });
    await new Promise((resolve) => setTimeout(resolve, 25));

    const loopingCheckpoint = `<conversation-checkpoint>\n<summary>\n${looping(50)}\n</summary>\n</conversation-checkpoint>`;
    const compactionEvent = {
      sessionID: "v2-e2e",
      model: { providerID: "anthropic", id: "test" },
      system: [],
      messages: [{ role: "user", content: [{ type: "text", text: loopingCheckpoint }] }],
    };
    await hooks.get("session:compaction")(compactionEvent);
    assert.match(compactionEvent.messages[0].content[0].text, /\[aidevops: removed \d+ chars of repeated summarizer text\]/);
    const stolen = compactionEvent.messages.some((m) => Array.isArray(m.content) && m.content.some((p) => String(p.text || "").includes("[aidevops continuation guard]")));
    assert.equal(stolen, false, "compaction hook must not steal queued continuation steering");

    const contextEvent = {
      sessionID: "v2-e2e",
      model: { providerID: "anthropic", id: "test" },
      system: [],
      messages: [{ role: "user", content: [{ type: "text", text: "Continue" }] }],
    };
    await hooks.get("session:context")(contextEvent);
    const steering = contextEvent.messages.at(-1);
    assert.equal(steering.role, "user");
    assert.equal(steering.content[0].type, "text");
    assert.match(steering.content[0].text, /\[aidevops continuation guard\]/);
  } finally {
    await cleanup();
  }
});
