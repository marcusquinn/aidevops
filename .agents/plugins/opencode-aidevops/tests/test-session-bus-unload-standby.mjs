// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43797: Keep idle OpenCode V2 `serve` sessions listed, addressable, and
// wakeable across idle project plugin unload, and fall back fail-closed for
// recent `@xxxxxx` addresses when waking is unavailable.

import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";

import * as store from "../session-bus-store.mjs";
import { sendCommand } from "../session-bus-cli-commands.mjs";
import {
  HANDOFF_TTL_MS,
  activeServeBuses,
  reloadHandoffStore,
  standbyStore,
} from "../session-bus-reload.mjs";
import { createV2SessionBusHooks } from "../session-bus-v2.mjs";

const ENV_KEYS = [
  "AIDEVOPS_SESSION_TITLE_ID",
  "AIDEVOPS_SESSION_BUS_DIR", "AIDEVOPS_WORKER_ID", "FULL_LOOP_HEADLESS", "AIDEVOPS_HEADLESS",
  "OPENCODE_HEADLESS", "CLAUDE_HEADLESS", "Claude_HEADLESS", "HEADLESS", "GITHUB_ACTIONS",
  "WORKER_ISSUE_NUMBER", "WORKER_REPO_SLUG", "AIDEVOPS_DISPATCH_TIER", "AIDEVOPS_ATTEMPT_ID", "AIDEVOPS_ATTEMPT_STARTED_AT",
];

let root;
let savedEnv;
const opened = [];

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "session-bus-unload-test-"));
  savedEnv = Object.fromEntries(ENV_KEYS.map((key) => [key, process.env[key]]));
  for (const key of ENV_KEYS) delete process.env[key];
  process.env.AIDEVOPS_SESSION_BUS_DIR = root;
  reloadHandoffStore().clear();
  standbyStore().clear();
  activeServeBuses().clear();
});

afterEach(() => {
  for (const hooks of opened.splice(0)) hooks.dispose();
  reloadHandoffStore().clear();
  standbyStore().clear();
  activeServeBuses().clear();
  for (const [key, value] of Object.entries(savedEnv)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

function fakeCtx(sessions, { failSynthetic = false } = {}) {
  const calls = { synthetic: [] };
  return {
    calls,
    session: {
      get: async ({ sessionID }) => sessions[sessionID] || null,
      synthetic: async (input) => {
        calls.synthetic.push(input);
        if (failSynthetic) throw new Error("project unloaded");
        return { id: `syn_${calls.synthetic.length}` };
      },
    },
  };
}

function makeServeHooks(ctx, directory, options = {}) {
  const hooks = createV2SessionBusHooks({
    ctx,
    directory,
    root,
    kind: "serve",
    start: false,
    git: async () => ({ stdout: "" }),
    ...options,
  });
  opened.push(hooks);
  return hooks;
}

const v2Event = (type, data) => ({ event: { type, data } });

test("archive withdraws idle roots, not active work, and unarchive restores parked presence", async () => {
  let clock = Date.now();
  const id = "ses_archive_abc123";
  const info = { id, title: "Archived project", time: { created: clock } };
  const ctx = fakeCtx({ [id]: info });
  const project = makeServeHooks(ctx, "a", { now: () => clock });
  const peer = makeServeHooks(ctx, "b", { now: () => clock });
  const event = (type, extra) => project.handleEvent(v2Event(type, { sessionID: id, ...extra }));
  const visible = () => store.readPresence(root).some((row) => row.session_id === id);
  await event("session.created", { info });
  await event("session.execution.started");
  info.time.archived = clock;
  await event("session.updated", { info });
  assert.ok(visible());
  await event("session.shell.started", { shellID: "work" });
  await event("session.execution.succeeded");
  assert.ok(visible());
  await event("session.shell.ended", { shellID: "work" });
  project.bus.republish("a");
  assert.ok(!visible());
  await event("session.execution.started");
  assert.ok(visible());
  await event("session.execution.succeeded");
  await event("session.updated", { info });
  project.dispose({ handoff: true });
  assert.ok(!visible());
  delete info.time.archived;
  await peer.bus.tick();
  assert.ok(visible());
  clock += 61_000;
  info.time.archived = clock;
  await peer.bus.tick();
  assert.ok(!visible());
});

function busTool(hooks) {
  const tools = {};
  const toolDef = (spec) => spec;
  toolDef.schema = {
    enum: () => ({ describe: () => ({}) }),
    string: () => ({ optional: () => ({ describe: () => ({}) }), describe: () => ({}) }),
    number: () => ({ int: () => ({ min: () => ({ max: () => ({ optional: () => ({ describe: () => ({}) }) }) }) }) }),
  };
  hooks.addTool(tools, toolDef);
  return tools.aidevops_sessions;
}

test("unloaded sibling project keeps idle session listed, answers @handle ask via peer wake, and reclaims past 60s TTL", async () => {
  let clock = Date.now();
  const dirA = join(root, "project-a");
  const dirB = join(root, "project-b");
  const mgrId = "ses_mgr_abc123";
  const bldId = "ses_bld_xyz789";
  const sessions = {
    [mgrId]: { id: mgrId, title: "Manager waiting", location: { directory: dirA } },
    [bldId]: { id: bldId, title: "Builder working", location: { directory: dirB } },
  };
  const ctxA = fakeCtx(sessions);
  const ctxB = fakeCtx(sessions);
  const hooksA = makeServeHooks(ctxA, dirA, { now: () => clock });
  const hooksB = makeServeHooks(ctxB, dirB, { now: () => clock });

  await hooksA.handleEvent(v2Event("session.created", { sessionID: mgrId, info: sessions[mgrId] }));
  await hooksA.handleEvent(v2Event("session.execution.succeeded", { sessionID: mgrId }));
  await hooksB.handleEvent(v2Event("session.created", { sessionID: bldId, info: sessions[bldId] }));
  await hooksB.handleEvent(v2Event("session.execution.started", { sessionID: bldId }));

  // Project A unloads while Project B stays active in the same serve process.
  clock += 10_000;
  hooksA.dispose({ handoff: true });

  // Advance 45 minutes — far past HANDOFF_TTL_MS (60s).
  clock += HANDOFF_TTL_MS * 45;

  const listed = store.readPresence(root);
  const mgrRecord = listed.find((rec) => rec.session_id === mgrId);
  assert.ok(mgrRecord, "unloaded sibling session remains listed in presence");
  assert.equal(mgrRecord.unloaded, true);
  assert.equal(mgrRecord.status, "idle");
  assert.match(store.formatPresenceRow(mgrRecord, clock), /idle \(project unloaded\)/);

  // Builder sends an ask to @abc123 through the session-bus tool.
  const toolB = busTool(hooksB);
  const askOut = await toolB.execute({ action: "ask", to: "@abc123", text: "Build finished; ready for review." }, { sessionID: bldId });
  assert.match(askOut, /Sent ask msg_/);
  assert.match(askOut, /project unloaded/);

  // Peer serve bus polls standby inboxes and wakes the unloaded idle manager.
  await hooksB.bus.tick();
  assert.equal(ctxB.calls.synthetic.length, 1);
  assert.equal(ctxB.calls.synthetic[0].sessionID, mgrId);
  assert.equal(ctxB.calls.synthetic[0].resume, true);
  assert.match(ctxB.calls.synthetic[0].text, /Build finished; ready for review/);
  assert.equal(store.pendingMessages(root, mgrId).length, 0);

  // When Project A reloads 45+ minutes later, it reclaims the session without losing state to the 60s TTL.
  const reloadedA = makeServeHooks(ctxA, dirA, { now: () => clock });
  const summary = await reloadedA.rehydrate();
  assert.deepEqual(summary, { restored: 1, suspended: 0 });
  const reclaimed = store.readPresence(root).find((rec) => rec.session_id === mgrId);
  assert.ok(reclaimed);
  assert.equal(Boolean(reclaimed.unloaded), false);
});

test("when peer wake fails, standby rolls back message cleanly and reports waiting", async () => {
  let clock = Date.now();
  const dirA = join(root, "project-a");
  const dirB = join(root, "project-b");
  const mgrId = "ses_fail_aa11bb";
  const bldId = "ses_bld_cc22dd";
  const sessions = {
    [mgrId]: { id: mgrId, title: "Manager", location: { directory: dirA } },
    [bldId]: { id: bldId, title: "Builder", location: { directory: dirB } },
  };
  const hooksA = makeServeHooks(fakeCtx(sessions), dirA, { now: () => clock });
  const ctxB = fakeCtx(sessions, { failSynthetic: true });
  const hooksB = makeServeHooks(ctxB, dirB, { now: () => clock });

  await hooksA.handleEvent(v2Event("session.created", { sessionID: mgrId, info: sessions[mgrId] }));
  await hooksA.handleEvent(v2Event("session.execution.succeeded", { sessionID: mgrId }));
  await hooksB.handleEvent(v2Event("session.created", { sessionID: bldId, info: sessions[bldId] }));

  hooksA.dispose({ handoff: true });
  const toolB = busTool(hooksB);
  await toolB.execute({ action: "ask", to: "@aa11bb", text: "Ping?" }, { sessionID: bldId });

  await hooksB.bus.tick();
  assert.equal(ctxB.calls.synthetic.length, 1);
  // Message rolled back to inbox — zero message loss.
  assert.equal(store.pendingMessages(root, mgrId).length, 1);
  const afterFail = store.readPresence(root).find((rec) => rec.session_id === mgrId);
  assert.equal(afterFail.status, "unknown");

  // Follow-up ask with wait_seconds does not hang and says the message is waiting.
  const second = await toolB.execute({ action: "ask", to: "@aa11bb", text: "Ping 2?", wait_seconds: 10 }, { sessionID: bldId });
  assert.match(second, /waiting/i);
  assert.match(second, /Not waiting/);
  assert.equal(store.pendingMessages(root, mgrId).length, 2);

  // Disposing the last serve bus withdraws all parked standby presence cleanly.
  hooksB.dispose({ handoff: true });
  assert.equal(store.readPresence(root).length, 0);
});

test("recent @handle fallback queues offline asks, fails closed on ambiguity, clears on delete, and prunes on retention", async () => {
  let clock = Date.now();
  const dirA = join(root, "solo-a");
  const soloId = "ses_solo_def456";
  const senderId = "ses_send_111222";
  const sessions = {
    [soloId]: { id: soloId, title: "Solo manager", location: { directory: dirA } },
    [senderId]: { id: senderId, title: "Sender", location: { directory: dirA } },
  };
  const hooks = makeServeHooks(fakeCtx(sessions), dirA, { now: () => clock });
  await hooks.handleEvent(v2Event("session.created", { sessionID: soloId, info: sessions[soloId] }));
  await hooks.handleEvent(v2Event("session.execution.succeeded", { sessionID: soloId }));

  // Solo serve bus unloads: presence clears (preserving GH#43281 shutdown invariant),
  // while recent address record persists for `@def456`.
  hooks.dispose({ handoff: true });
  assert.equal(store.readPresence(root).length, 0);

  // CLI ask to `@def456` queues message and reports it is waiting.
  let cliOut = "";
  sendCommand({
    root,
    options: { positional: ["ask", "@def456", "Finished", "the", "patch"] },
    out: { write(chunk) { cliOut += chunk; } },
    env: {},
  }, "ask");
  assert.match(cliOut, /Sent ask msg_/);
  assert.match(cliOut, /waiting/i);
  assert.equal(store.pendingMessages(root, soloId).length, 1);

  // Tool ask with wait_seconds to offline `@def456` returns immediately and says waiting.
  const senderHooks = makeServeHooks(fakeCtx(sessions), dirA, { now: () => clock });
  await senderHooks.handleEvent(v2Event("session.created", { sessionID: senderId, info: sessions[senderId] }));
  const senderTool = busTool(senderHooks);
  const toolOut = await senderTool.execute({ action: "ask", to: "@def456", text: "Any update?", wait_seconds: 30 }, { sessionID: senderId });
  assert.match(toolOut, /Sent ask msg_/);
  assert.match(toolOut, /waiting/i);
  assert.match(toolOut, /Not waiting/);
  assert.equal(store.pendingMessages(root, soloId).length, 2);

  // Ambiguous recent tail fails closed.
  store.writeRecentSession(root, { session_id: "ses_one_999aaa", handle: "one", kind: "serve", messageable: true, updated_epoch: Math.floor(clock / 1000) });
  store.writeRecentSession(root, { session_id: "ses_two_999aaa", handle: "two", kind: "serve", messageable: true, updated_epoch: Math.floor(clock / 1000) });
  const ambig = store.resolveTarget([], "@999aaa", senderId, { root });
  assert.match(ambig.error, /2 recent offline sessions/);

  // Explicit session deletion clears recent address too.
  await senderHooks.handleEvent(v2Event("session.deleted", { sessionID: soloId }));
  const afterDelete = store.resolveTarget([], "@def456", senderId, { root });
  assert.match(afterDelete.error, /no live session matches/);

  // Retention pruning cleans up expired recent files.
  store.pruneBus(root, clock + store.LIMITS.retentionMs + 60_000);
  assert.equal(store.readRecentSessions(root, { now: clock + store.LIMITS.retentionMs + 60_000 }).length, 0);
});
