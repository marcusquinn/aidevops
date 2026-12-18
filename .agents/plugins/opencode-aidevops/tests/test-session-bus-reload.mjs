// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43281: OpenCode V2 plugin reload presence preservation & fail-closed keepalive rehydration.

import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";

import * as store from "../session-bus-store.mjs";
import { keepalivePass, setKeepalive } from "../session-bus-keepalive.mjs";
import { HANDOFF_TTL_MS, reloadHandoffKey, reloadHandoffStore } from "../session-bus-reload.mjs";
import { createV2SessionBusHooks } from "../session-bus-v2.mjs";
import { setupAidevopsV2 } from "../v2.mjs";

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
  root = mkdtempSync(join(tmpdir(), "session-bus-reload-test-"));
  savedEnv = Object.fromEntries(ENV_KEYS.map((key) => [key, process.env[key]]));
  for (const key of ENV_KEYS) delete process.env[key];
  process.env.AIDEVOPS_SESSION_BUS_DIR = root;
  reloadHandoffStore().clear();
});

afterEach(() => {
  for (const hooks of opened.splice(0)) hooks.dispose();
  reloadHandoffStore().clear();
  for (const [key, value] of Object.entries(savedEnv)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

function fakeCtx(sessions, { onGet } = {}) {
  const calls = { synthetic: [] };
  return {
    calls,
    session: {
      get: async ({ sessionID }) => {
        if (onGet) return onGet(sessionID, sessions[sessionID]);
        return sessions[sessionID];
      },
      synthetic: async (input) => {
        calls.synthetic.push(input);
        return { id: `syn_${calls.synthetic.length}` };
      },
    },
  };
}

function makeHooks(ctx, options = {}) {
  const hooks = createV2SessionBusHooks({
    ctx,
    directory: root,
    root,
    git: async () => ({ stdout: "" }),
    ...options,
  });
  opened.push(hooks);
  return hooks;
}

const v2Event = (type, data) => ({ event: { type, data } });

for (const kind of ["serve", "tui"]) {
  test(`V2 ${kind} reload preserves idle presence, last_activity_epoch, and wakes once via keepalivePass + synthetic`, async () => {
    let clock = 1_760_000_000_000;
    const t0 = clock;
    const id = `ses_reload_${kind}`;
    const ctx = fakeCtx({
      [id]: { id, title: "Issue #43281: long task", location: { directory: root } },
    });

    const exitCountBefore = process.listenerCount("exit");
    const first = makeHooks(ctx, { kind, now: () => clock });
    await first.handleEvent(v2Event("session.created", { sessionID: id, info: { id, title: "Issue #43281: long task", location: { directory: root } } }));
    await first.handleEvent(v2Event("session.execution.started", { sessionID: id }));
    await first.handleEvent(v2Event("session.execution.succeeded", { sessionID: id }));

    const [beforeRecord] = store.readPresence(root);
    assert.equal(beforeRecord.status, "idle");
    assert.equal(beforeRecord.kind, kind);
    assert.equal(beforeRecord.last_activity_epoch, Math.floor(t0 / 1000));
    setKeepalive(root, beforeRecord, true, { now: t0 });

    // Simulate plugin reload 500s later (still under 600s idle threshold).
    clock = t0 + 500_000;
    first.dispose({ handoff: true });
    assert.equal(store.readPresence(root).length, 0, "dispose removes presence file so real shutdown never leaves stale files");
    assert.equal(process.listenerCount("exit"), exitCountBefore, "dispose removes its exit listener");

    const reloaded = makeHooks(ctx, { kind, now: () => clock });
    const summary = await reloaded.rehydrate();
    assert.deepEqual(summary, { restored: 1, suspended: 0 });

    const [afterRecord] = store.readPresence(root);
    assert.ok(afterRecord, "reloaded V2 plugin immediately republishes presence");
    assert.equal(afterRecord.session_id, id);
    assert.equal(afterRecord.status, "idle");
    assert.equal(afterRecord.kind, kind);
    assert.equal(afterRecord.last_activity_epoch, Math.floor(t0 / 1000), "original idle timestamp is preserved, not reset to reload time");

    // 595s idle: still below 600s threshold.
    const dryBefore = keepalivePass(root, { now: t0 + 595_000, send: false });
    assert.equal(dryBefore[0].reason, "below-threshold");

    // 605s idle: eligible and wakes once.
    clock = t0 + 605_000;
    const firstPass = keepalivePass(root, { now: clock });
    assert.equal(firstPass.length, 1);
    assert.equal(firstPass[0].woke, true);
    assert.equal(store.pendingMessages(root, id).length, 1);

    // Repeat relay pass: zero duplicate wakes.
    const secondPass = keepalivePass(root, { now: clock + 120_000 });
    assert.equal(secondPass[0].reason, "wake-pending");
    assert.equal(store.pendingMessages(root, id).length, 1);

    // Reloaded V2 plugin delivers the keepalive wake via synthetic resume.
    await reloaded.bus.tick();
    assert.equal(ctx.calls.synthetic.length, 1);
    assert.equal(ctx.calls.synthetic[0].sessionID, id);
    assert.equal(ctx.calls.synthetic[0].resume, true);
    assert.equal(store.pendingMessages(root, id).length, 0);
  });
}

test("V2 reload preserves non-idle status and never wakes busy, permission, expired, opted-out, deleted, or subagent sessions", async () => {
  let clock = 1_760_100_000_000;
  const t0 = clock;
  const sessions = {
    ses_rBusy: { id: "ses_rBusy", title: "Busy", location: { directory: root } },
    ses_rPerm: { id: "ses_rPerm", title: "Perm", location: { directory: root } },
    ses_rExpd: { id: "ses_rExpd", title: "Expired", location: { directory: root } },
    ses_rOff1: { id: "ses_rOff1", title: "Off", location: { directory: root } },
    ses_rDel1: { id: "ses_rDel1", title: "Deleted", location: { directory: root } },
    ses_rSub1: { id: "ses_rSub1", parentID: "ses_rBusy", title: "Child", location: { directory: root } },
  };
  const ctx = fakeCtx(sessions);
  const first = makeHooks(ctx, { kind: "serve", now: () => clock, start: false });

  for (const id of ["ses_rBusy", "ses_rPerm", "ses_rExpd", "ses_rOff1", "ses_rDel1", "ses_rSub1"]) {
    await first.handleEvent(v2Event("session.created", { sessionID: id, info: sessions[id] }));
  }
  await first.handleEvent(v2Event("session.execution.started", { sessionID: "ses_rBusy" }));
  await first.handleEvent({ event: { type: "permission.asked", properties: { sessionID: "ses_rPerm" } } });

  const byId = new Map(store.readPresence(root).map((rec) => [rec.session_id, rec]));
  assert.equal(byId.has("ses_rSub1"), false, "subagent never gets presence");
  setKeepalive(root, byId.get("ses_rBusy"), true, { now: t0 });
  setKeepalive(root, byId.get("ses_rPerm"), true, { now: t0 });
  setKeepalive(root, byId.get("ses_rExpd"), true, { now: t0, hours: 1 });
  setKeepalive(root, byId.get("ses_rOff1"), true, { now: t0 });
  setKeepalive(root, byId.get("ses_rOff1"), false, { now: t0 });
  setKeepalive(root, byId.get("ses_rDel1"), true, { now: t0 });
  // Expire ses_rExpd before relay pass.
  store.writeJsonAtomic(join(root, "keepalive", "ses_rExpd.json"), {
    v: 1, on: true, set_at: t0, expires_at: t0 + 1000, idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });

  // Delete ses_rDel1 from host before reload completes.
  delete sessions.ses_rDel1;
  clock = t0 + 10_000;
  first.dispose({ handoff: true });

  const reloaded = makeHooks(ctx, { kind: "serve", now: () => clock, start: false });
  const summary = await reloaded.rehydrate();
  assert.deepEqual(summary, { restored: 4, suspended: 0 });

  const after = new Map(store.readPresence(root).map((rec) => [rec.session_id, rec]));
  assert.equal(after.get("ses_rBusy").status, "busy");
  assert.equal(after.get("ses_rPerm").status, "permission");
  assert.equal(after.has("ses_rDel1"), false, "deleted session is never resurrected");
  assert.equal(after.has("ses_rSub1"), false, "subagent is never restored");

  const passTime = t0 + 900_000;
  const rows = keepalivePass(root, { now: passTime });
  assert.deepEqual(Object.fromEntries(rows.map((row) => [row.session_id, row.reason])), {
    ses_rBusy: "busy",
    ses_rDel1: "not-live",
    ses_rExpd: "expired",
    ses_rPerm: "permission-pending",
  });
  for (const id of ["ses_rBusy", "ses_rPerm", "ses_rExpd", "ses_rOff1", "ses_rDel1", "ses_rSub1"]) {
    assert.equal(store.pendingMessages(root, id).length, 0, `${id} receives zero wakes`);
  }
  await reloaded.bus.tick();
  assert.equal(ctx.calls.synthetic.length, 0);
});

test("V2 reload fails closed to status=unknown with warning when opted-in session status is unverifiable", async () => {
  const clock = 1_760_200_000_000;
  const id = "ses_unver01";
  const logs = [];
  store.writeJsonAtomic(join(root, "keepalive", `${id}.json`), {
    v: 1, on: true, set_at: clock - 900_000, expires_at: clock + 3_600_000,
    idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });
  const ctx = fakeCtx({
    [id]: { id, title: "Orphaned opt-in", location: { directory: root } },
  });
  const hooks = makeHooks(ctx, {
    kind: "serve",
    now: () => clock,
    start: false,
    log: (level, message) => logs.push({ level, message }),
  });

  const summary = await hooks.rehydrate();
  assert.deepEqual(summary, { restored: 0, suspended: 1 });
  const [record] = store.readPresence(root);
  assert.equal(record.session_id, id);
  assert.equal(record.status, "unknown", "never synthesizes idle without verified status");
  assert.ok(logs.some((entry) => entry.level === "WARN" && entry.message.includes("keepalive suspended after reload") && entry.message.includes(id)));

  const rows = keepalivePass(root, { now: clock + 900_000 });
  assert.equal(rows[0].reason, "status-unknown");
  assert.equal(rows[0].wake, false);
  assert.equal(store.pendingMessages(root, id).length, 0);

  // Even if an ask message is queued externally, V2 tick() does not wake status=unknown.
  store.sendMessage(root, { from: { session_id: "ses_p1", handle: "peer", origin: "opencode" }, to: id, type: "ask", text: "ping?" });
  await hooks.bus.tick();
  assert.equal(ctx.calls.synthetic.length, 0);
});

test("V2 reload rejects foreign PID, mismatched start token, and expired handoff snapshots, and never steals another process's presence", async () => {
  const clock = 1_760_300_000_000;
  const id = "ses_forgn01";
  const otherId = "ses_other01";
  store.writeJsonAtomic(join(root, "keepalive", `${id}.json`), {
    v: 1, on: true, set_at: clock - 900_000, expires_at: clock + 3_600_000,
    idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });
  store.writeJsonAtomic(join(root, "keepalive", `${otherId}.json`), {
    v: 1, on: true, set_at: clock - 900_000, expires_at: clock + 3_600_000,
    idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });

  // Live presence owned by another process (same live PID check bypassed via different start_token? Use current PID + different token? No, use PID 1 or fake different token on live pid).
  // Wait: readPresence considers a live pid with mismatched start_token dead, so use a real live parent PID (process.ppid) with its real start token!
  const parentToken = store.startToken(process.ppid);
  const foreignPresence = {
    v: store.BUS_VERSION,
    session_id: otherId,
    title: "Other process",
    pid: process.ppid,
    start_token: parentToken,
    kind: "serve",
    messageable: true,
    repo: "",
    worktree: root,
    branch: "",
    directory: root,
    issue: null,
    pr: null,
    status: "idle",
    current_task: "",
    last_activity_epoch: Math.floor((clock - 10_000) / 1000),
    handle: "other-01",
    updated_epoch: Math.floor(clock / 1000),
  };
  store.writePresence(root, foreignPresence);

  const ctx = fakeCtx({
    [id]: { id, title: "Tainted", location: { directory: root } },
    [otherId]: { id: otherId, title: "Other process", location: { directory: root } },
  });

  const ownToken = store.startToken(process.pid);
  const badCases = [
    { name: "foreign pid", pid: process.pid + 99999, startToken: ownToken, capturedAtMs: clock - 1000 },
    { name: "foreign start token", pid: process.pid, startToken: "ps:Thu Jan 1 00:00:00 1970", capturedAtMs: clock - 1000 },
    { name: "expired ttl", pid: process.pid, startToken: ownToken, capturedAtMs: clock - HANDOFF_TTL_MS - 1000 },
  ];

  for (const bad of badCases) {
    const hooks = makeHooks(ctx, { kind: "serve", now: () => clock, start: false });
    const entries = new Map([[id, { sessionID: id, title: "Forged", directory: root, status: "idle", lastActivityMs: clock - 900_000, task: "", agent: "", model: null, turnHops: 0, wakePending: false, wakeHops: 0, wakeTimes: [], wakeFailures: 0, wakeRetryAt: 0, tool: null, toolCalls: 0, keepaliveWake: null }]]);
    reloadHandoffStore().set(reloadHandoffKey(hooks.bus), {
      pid: bad.pid,
      startToken: bad.startToken,
      capturedAtMs: bad.capturedAtMs,
      entries,
    });
    const summary = await hooks.rehydrate();
    assert.deepEqual(summary, { restored: 0, suspended: 1 }, `${bad.name} must not trust handoff`);
    const presence = new Map(store.readPresence(root).map((rec) => [rec.session_id, rec]));
    assert.equal(presence.get(id).status, "unknown", `${bad.name} fails closed to unknown`);
    assert.equal(presence.get(otherId).pid, process.ppid, `${bad.name} does not steal another live process's session`);
    hooks.dispose();
  }
});

test("live events arriving during async rehydrate win over stale handoff snapshots", async () => {
  const clock = 1_760_400_000_000;
  const sessions = {
    ses_race1: { id: "ses_race1", title: "Race busy", location: { directory: root } },
    ses_race2: { id: "ses_race2", title: "Race deleted", location: { directory: root } },
  };
  const ctx1 = fakeCtx(sessions);
  const first = makeHooks(ctx1, { kind: "serve", now: () => clock, start: false });
  await first.handleEvent(v2Event("session.created", { sessionID: "ses_race1", info: sessions.ses_race1 }));
  await first.handleEvent(v2Event("session.created", { sessionID: "ses_race2", info: sessions.ses_race2 }));
  first.dispose({ handoff: true });

  let releaseFirstLookup;
  let lookups = 0;
  const ctx2 = fakeCtx(sessions, {
    onGet: async (sessionID, info) => {
      lookups += 1;
      if (lookups === 1) {
        await new Promise((resolve) => { releaseFirstLookup = resolve; });
      }
      return info;
    },
  });
  const reloaded = makeHooks(ctx2, { kind: "serve", now: () => clock + 1000, start: false });
  const pending = reloaded.rehydrate();

  // Wait one microtask so ctx2.session.get is in flight for ses_race1.
  await Promise.resolve();
  await reloaded.handleEvent(v2Event("session.execution.started", { sessionID: "ses_race1" }));
  await reloaded.handleEvent(v2Event("session.deleted", { sessionID: "ses_race2" }));
  releaseFirstLookup();
  await pending;

  const after = new Map(store.readPresence(root).map((rec) => [rec.session_id, rec]));
  assert.equal(after.get("ses_race1").status, "busy", "live busy event beats stale idle handoff");
  assert.equal(after.has("ses_race2"), false, "live delete event beats stale handoff");
});

test("normal dispose() and headless/remote dispose keep exit notices and never stash handoffs; host status restores cleanly", async () => {
  const clock = 1_760_500_000_000;
  const id = "ses_exit01";
  const sub = "ses_sub001";
  const ctx = fakeCtx({
    [id]: { id, title: "Normal exit", location: { directory: root } },
  });
  const hooks = makeHooks(ctx, { kind: "serve", now: () => clock, start: false });
  await hooks.handleEvent(v2Event("session.created", { sessionID: id, info: { id, title: "Normal exit", location: { directory: root } } }));
  store.addIdleSubscription(root, id, { session_id: sub, handle: "watcher" });

  // Normal dispose (without handoff: true) emits exited notice and leaves handoff store empty.
  hooks.dispose();
  assert.equal(reloadHandoffStore().size, 0);
  const notices = store.pendingMessages(root, sub);
  assert.equal(notices.length, 1);
  assert.match(notices[0].message.text, /exited/);

  // Headless dispose even with { handoff: true } never stashes handoff and still emits exited notice.
  const workerCtx = fakeCtx({ ses_wrk01: { id: "ses_wrk01", title: "Worker", location: { directory: root } } });
  const workerHooks = makeHooks(workerCtx, { headless: true, now: () => clock, start: false });
  await workerHooks.handleEvent(v2Event("session.created", { sessionID: "ses_wrk01", info: { id: "ses_wrk01", location: { directory: root } } }));
  store.addIdleSubscription(root, "ses_wrk01", { session_id: "ses_sub002", handle: "watcher2" });
  workerHooks.dispose({ handoff: true });
  assert.equal(reloadHandoffStore().size, 0);
  assert.equal(store.pendingMessages(root, "ses_sub002").length, 1);

  // Host-supplied verified status restores without handoff.
  const hostId = "ses_host01";
  store.writeJsonAtomic(join(root, "keepalive", `${hostId}.json`), {
    v: 1, on: true, set_at: clock - 900_000, expires_at: clock + 3_600_000,
    idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });
  const hostCtx = fakeCtx({
    [hostId]: { id: hostId, title: "Host verified", location: { directory: root }, status: { type: "idle" }, time: { updated: clock - 700_000 } },
  });
  const hostHooks = makeHooks(hostCtx, { kind: "serve", now: () => clock, start: false });
  const summary = await hostHooks.rehydrate();
  assert.deepEqual(summary, { restored: 1, suspended: 0 });
  const [record] = store.readPresence(root);
  assert.equal(record.status, "idle");
  assert.equal(record.last_activity_epoch, Math.floor((clock - 700_000) / 1000));
});

test("setupAidevopsV2 reload round-trip preserves idle root session presence without losing keepalive state", async () => {
  const id = "ses_v2e2e01";
  const register = () => Promise.resolve({ async dispose() {} });
  const makeContext = (events) => ({
    app: { version: "2.6.4" },
    location: { directory: root, project: { directory: root } },
    event: {
      async subscribe() {
        let index = 0;
        return {
          stream: {
            [Symbol.asyncIterator]() {
              return {
                async next() {
                  if (index < events.length) return { done: false, value: events[index++] };
                  return { done: true };
                },
                async return() { return { done: true }; },
              };
            },
          },
        };
      },
    },
    mcp: { transform: register, async list() { return []; }, async reload() {} },
    agent: { transform: register },
    catalog: { transform: register },
    permission: { hook: register },
    session: {
      hook: register,
      async get({ sessionID }) {
        if (sessionID !== id) return null;
        return { id, parentID: "", title: "Issue #43281: e2e", location: { directory: root } };
      },
      async move() {},
      async rename() {},
      async update() {},
      async synthetic() { return { id: "syn_e2e" }; },
    },
    shell: { hook: register },
    tool: { transform: register, hook: register },
  });

  const dispose1 = await setupAidevopsV2(makeContext([
    { type: "session.created", data: { sessionID: id, info: { id, title: "Issue #43281: e2e", location: { directory: root } } } },
    { type: "session.execution.succeeded", data: { sessionID: id } },
  ]));
  try {
    // Wait for async event loop to flush both events to presence.
    for (let attempt = 0; attempt < 50 && store.readPresence(root).length === 0; attempt += 1) {
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    const [before] = store.readPresence(root);
    assert.ok(before, "initial V2 instance publishes presence");
    assert.equal(before.session_id, id);
    assert.equal(before.status, "idle");

    await dispose1();
    assert.equal(store.readPresence(root).length, 0, "disposer withdraws presence cleanly");

    const dispose2 = await setupAidevopsV2(makeContext([]));
    try {
      const [after] = store.readPresence(root);
      assert.ok(after, "reloaded V2 instance rehydrates presence before setupAidevopsV2 returns");
      assert.equal(after.session_id, id);
      assert.equal(after.status, "idle");
      assert.equal(after.last_activity_epoch, before.last_activity_epoch);
    } finally {
      await dispose2();
    }
  } finally {
    await dispose1().catch(() => {});
  }
});
