// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: OpenCode V2 post-restart session recovery, crash/reboot pre-sweep
// fallback, keepalive process-restart continuity, opt-in auto-resume, and
// strict idempotency.

import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";

import * as store from "../session-bus-store.mjs";
import { keepalivePass, setKeepalive } from "../session-bus-keepalive.mjs";
import { createV2SessionBusHooks } from "../session-bus-v2.mjs";
import {
  isAutoResumeInterruptedEnabled,
  recoverV2RestartSessions,
  restartRecoverySnapshotPath,
} from "../session-bus-restart-recovery.mjs";

const ENV_KEYS = [
  "AIDEVOPS_SESSION_TITLE_ID",
  "AIDEVOPS_SESSION_BUS_DIR",
  "AIDEVOPS_OPENCODE_V2_ROOT",
  "AIDEVOPS_OPENCODE_V2_STATE_HOME",
  "AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED",
  "AIDEVOPS_SETTINGS_FILE",
  "AIDEVOPS_WORKER_ID",
  "FULL_LOOP_HEADLESS",
  "AIDEVOPS_HEADLESS",
  "OPENCODE_HEADLESS",
  "CLAUDE_HEADLESS",
  "Claude_HEADLESS",
  "HEADLESS",
  "GITHUB_ACTIONS",
];

let root;
let stateHome;
let settingsFile;
let savedEnv;
const opened = [];

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "session-bus-restart-recovery-"));
  stateHome = join(root, "v2-state");
  settingsFile = join(root, "settings.json");
  mkdirSync(join(stateHome, "opencode"), { recursive: true, mode: 0o700 });
  savedEnv = Object.fromEntries(ENV_KEYS.map((key) => [key, process.env[key]]));
  for (const key of ENV_KEYS) delete process.env[key];
  process.env.AIDEVOPS_SESSION_BUS_DIR = root;
});

afterEach(() => {
  for (const hooks of opened.splice(0)) hooks.dispose();
  for (const [key, value] of Object.entries(savedEnv)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

function fakeCtx(sessions) {
  const calls = { synthetic: [] };
  return {
    calls,
    session: {
      get: async ({ sessionID }) => sessions[sessionID],
      synthetic: async (input) => {
        calls.synthetic.push(input);
        return { id: `syn_${calls.synthetic.length}` };
      },
    },
  };
}

function fakeTui() {
  const toasts = [];
  return {
    toasts,
    async showToast(input) {
      toasts.push(input);
      return true;
    },
  };
}

function makeHooks(ctx, options = {}) {
  const hooks = createV2SessionBusHooks({
    ctx,
    directory: root,
    root,
    kind: "serve",
    start: false,
    git: async () => ({ stdout: "" }),
    ...options,
  });
  opened.push(hooks);
  return hooks;
}

function writeSnapshot(payload) {
  const target = restartRecoverySnapshotPath(stateHome);
  mkdirSync(join(stateHome, "opencode"), { recursive: true, mode: 0o700 });
  writeFileSync(target, `${JSON.stringify(payload)}\n`, { mode: 0o600 });
  chmodSync(target, 0o600);
  return target;
}

test("GH#43709 default ON reporting notifies interrupted roots, emits one TUI toast, fires notify-when-idle, and never wakes without opt-in", async () => {
  const clock = 1_760_500_000_000;
  const sessions = {
    ses_busy01: { id: "ses_busy01", title: "Issue #43709: busy", location: { directory: root } },
    ses_bgsh01: { id: "ses_bgsh01", title: "Background build", location: { directory: root } },
    ses_perm01: { id: "ses_perm01", title: "Waiting permission", location: { directory: root } },
    ses_arch01: { id: "ses_arch01", title: "Archived", archived: true, location: { directory: root } },
    ses_sub001: { id: "ses_sub001", parentID: "ses_busy01", title: "Child", location: { directory: root } },
  };
  // Peer waiting for ses_busy01 to finish.
  store.addIdleSubscription(root, "ses_busy01", { session_id: "ses_peer01", handle: "peer-01" });

  writeSnapshot({
    version: 1,
    restart_id: "rst_default_01",
    reason: "agent_deploy",
    old_pid: 999_991,
    old_start_token: "ps:Fri Dec 25 10:00:00 2026",
    restarted_at: "2026-12-25T16:00:00Z",
    restarted_epoch: Math.floor(clock / 1000) - 5,
    interrupted_sessions: [
      { session_id: "ses_busy01", status: "busy", background_jobs: 0, was_permission: false },
      { session_id: "ses_bgsh01", status: "busy", background_jobs: 2, was_permission: false },
      { session_id: "ses_perm01", status: "permission", background_jobs: 0, was_permission: true },
      { session_id: "ses_arch01", status: "busy", background_jobs: 0, was_permission: false },
      { session_id: "ses_del001", status: "busy", background_jobs: 0, was_permission: false },
      { session_id: "ses_sub001", status: "busy", background_jobs: 0, was_permission: false },
    ],
    keepalive_sessions: [],
    consumed_by: null,
  });

  const ctx = fakeCtx(sessions);
  const tui = fakeTui();
  const hooks = makeHooks(ctx, { tui, stateHome, settingsFile, now: () => clock });
  await hooks.rehydrate();

  assert.equal(ctx.calls.synthetic.length, 0, "default mode never wakes sessions");
  assert.equal(tui.toasts.length, 1, "emits one summary V2 TUI toast");
  assert.match(tui.toasts[0].body.message, /3 interrupted session\(s\)/);

  for (const sid of ["ses_busy01", "ses_bgsh01", "ses_perm01"]) {
    const inbox = store.pendingMessages(root, sid);
    assert.equal(inbox.length, 1, `${sid} receives one non-waking restart notice`);
    assert.equal(inbox[0].message.type, "info");
    assert.equal(inbox[0].message.from.origin, "cli:opencode-restart");
    assert.match(inbox[0].message.text, /OpenCode V2 service restarted \(agent_deploy\)/);
    assert.match(inbox[0].message.text, /do not blindly replay mutating commands/);
  }
  for (const excluded of ["ses_arch01", "ses_del001", "ses_sub001"]) {
    assert.equal(store.pendingMessages(root, excluded).length, 0, `${excluded} is excluded`);
  }

  const peerInbox = store.pendingMessages(root, "ses_peer01");
  assert.equal(peerInbox.length, 1, "notify-when-idle subscriber notified on interruption");
  assert.equal(peerInbox[0].message.type, "idle-notice");

  const presenceById = new Map(store.readPresence(root).map((rec) => [rec.session_id, rec]));
  assert.equal(presenceById.get("ses_busy01")?.status, "idle", "interrupted root rehydrated to idle on new serve PID");
  assert.equal(presenceById.has("ses_arch01"), false);
  assert.equal(presenceById.has("ses_sub001"), false);

  const consumed = JSON.parse(readFileSync(restartRecoverySnapshotPath(stateHome), "utf8"));
  assert.equal(consumed.consumed_by?.pid, process.pid, "snapshot marked consumed");
});

test("GH#43709 keepalive sessions resume cleanly across V2 process restart without status=unknown stall", async () => {
  const t0 = 1_760_600_000_000;
  const sessions = {
    ses_kaBusy: { id: "ses_kaBusy", title: "Keepalive busy", location: { directory: root } },
    ses_kaIdle: { id: "ses_kaIdle", title: "Keepalive idle", time: { updated: Math.floor((t0 - 700_000) / 1000) }, location: { directory: root } },
  };
  store.writeJsonAtomic(join(root, "keepalive", "ses_kaBusy.json"), {
    v: 1, on: true, set_at: t0 - 1000, expires_at: t0 + 3_600_000,
    idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });
  store.writeJsonAtomic(join(root, "keepalive", "ses_kaIdle.json"), {
    v: 1, on: true, set_at: t0 - 900_000, expires_at: t0 + 3_600_000,
    idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });

  writeSnapshot({
    version: 1,
    restart_id: "rst_keepalive_01",
    reason: "runtime_upgrade",
    old_pid: 999_992,
    old_start_token: "ps:Fri Dec 25 10:05:00 2026",
    restarted_at: "2026-12-25T16:05:00Z",
    restarted_epoch: Math.floor(t0 / 1000) - 2,
    interrupted_sessions: [
      { session_id: "ses_kaBusy", status: "busy", background_jobs: 0, was_permission: false },
    ],
    keepalive_sessions: ["ses_kaBusy", "ses_kaIdle"],
    consumed_by: null,
  });

  const ctx = fakeCtx(sessions);
  const tui = fakeTui();
  const logs = [];
  const hooks = makeHooks(ctx, {
    tui,
    stateHome,
    settingsFile,
    now: () => t0,
    log: (level, message) => logs.push({ level, message }),
  });
  await hooks.rehydrate();

  assert.equal(ctx.calls.synthetic.length, 1, "interrupted keepalive session gets one synthetic wake");
  assert.equal(ctx.calls.synthetic[0].sessionID, "ses_kaBusy");
  assert.equal(ctx.calls.synthetic[0].resume, true);
  assert.match(ctx.calls.synthetic[0].text, /OpenCode V2 service restarted \(runtime_upgrade\)/);

  assert.equal(store.pendingMessages(root, "ses_kaIdle").length, 0, "idle keepalive session gets no spurious interrupted notice");
  assert.equal(
    logs.some((entry) => entry.message.includes("keepalive suspended after reload")),
    false,
    "verified process restart does not leave keepalive stuck in status=unknown",
  );

  const byId = new Map(store.readPresence(root).map((rec) => [rec.session_id, rec]));
  assert.equal(byId.get("ses_kaIdle")?.status, "idle", "idle keepalive session rehydrates to idle on new serve PID");

  // Confirm keepalivePass can now evaluate ses_kaIdle normally (not status-unknown).
  const rows = keepalivePass(root, { now: t0, send: false });
  const idleRow = rows.find((row) => row.session_id === "ses_kaIdle");
  assert.equal(idleRow?.reason, "eligible");
  assert.equal(idleRow?.wake, true);
});

test("GH#43709 opt-in auto_resume_interrupted respects settings/env precedence, excludes permission/remote/headless, and caps fan-out", async () => {
  const clock = 1_760_700_000_000;
  writeFileSync(settingsFile, `${JSON.stringify({ runtime: { opencode: { auto_resume_interrupted: true } } })}\n`);
  assert.equal(isAutoResumeInterruptedEnabled({}, root, { settingsFile }), true);
  assert.equal(
    isAutoResumeInterruptedEnabled({ AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED: "0" }, root, { settingsFile }),
    false,
    "explicit env=0 overrides settings.json true",
  );

  const sessions = {
    ses_permOnly: { id: "ses_permOnly", title: "Permission wait", location: { directory: root } },
  };
  const interrupted = [
    { session_id: "ses_permOnly", status: "permission", background_jobs: 0, was_permission: true },
  ];
  for (let i = 1; i <= 10; i += 1) {
    const id = `ses_fanout_${String(i).padStart(2, "0")}`;
    sessions[id] = { id, title: `Task ${i}`, location: { directory: root } };
    interrupted.push({ session_id: id, status: "busy", background_jobs: 0, was_permission: false });
  }

  writeSnapshot({
    version: 1,
    restart_id: "rst_optin_01",
    reason: "process_guard_rss",
    old_pid: 999_993,
    old_start_token: "ps:Fri Dec 25 10:10:00 2026",
    restarted_at: "2026-12-25T16:10:00Z",
    restarted_epoch: Math.floor(clock / 1000) - 1,
    interrupted_sessions: interrupted,
    keepalive_sessions: [],
    consumed_by: null,
  });

  const ctx = fakeCtx(sessions);
  const hooks = makeHooks(ctx, { stateHome, settingsFile, now: () => clock });
  await hooks.rehydrate();

  assert.equal(ctx.calls.synthetic.length, 8, "auto-resume fan-out capped at 8 per restart");
  assert.equal(
    ctx.calls.synthetic.some((call) => call.sessionID === "ses_permOnly"),
    false,
    "permission-waiting session is never auto-resumed",
  );
  // Sessions 9 and 10 still get their non-waking info notice.
  assert.equal(store.pendingMessages(root, "ses_fanout_09")[0]?.message.type, "info");
  assert.equal(store.pendingMessages(root, "ses_fanout_10")[0]?.message.type, "info");
  assert.equal(store.pendingMessages(root, "ses_permOnly")[0]?.message.type, "info");

  // Remote and headless processes never auto-resume or run recovery.
  const remoteCtx = fakeCtx({ ses_rem01: { id: "ses_rem01", title: "Remote", location: { directory: root } } });
  const remoteHooks = makeHooks(remoteCtx, {
    remote: { agent: "bot", context: { interface: "matrix" } },
    stateHome,
    settingsFile,
    now: () => clock,
  });
  await remoteHooks.rehydrate();
  assert.equal(remoteCtx.calls.synthetic.length, 0);
});

test("GH#43709 pre-sweep crash/reboot recovery captures dead serve presence and deduplicates repeat restarts", async () => {
  const clock = 1_760_800_000_000;
  const deadPid = 999_994;
  const deadToken = "ps:Fri Dec 25 09:00:00 2026";
  // Dead serve busy session + dead serve idle session + dead headless worker (excluded).
  store.writePresence(root, {
    v: 1, session_id: "ses_crash01", handle: "proj-crash01", pid: deadPid, start_token: deadToken,
    kind: "serve", messageable: true, status: "busy", background_jobs: 1,
    directory: root, last_activity_epoch: Math.floor(clock / 1000) - 30,
  });
  store.writePresence(root, {
    v: 1, session_id: "ses_idle01", handle: "proj-idle01", pid: deadPid, start_token: deadToken,
    kind: "serve", messageable: true, status: "idle", background_jobs: 0,
    directory: root, last_activity_epoch: Math.floor(clock / 1000) - 60,
  });
  store.writePresence(root, {
    v: 1, session_id: "ses_worker01", handle: "proj-worker", pid: deadPid, start_token: deadToken,
    kind: "headless", messageable: true, status: "busy", background_jobs: 0,
    directory: root, last_activity_epoch: Math.floor(clock / 1000) - 10,
  });

  const sessions = {
    ses_crash01: { id: "ses_crash01", title: "Crashed task", location: { directory: root } },
    ses_idle01: { id: "ses_idle01", title: "Idle task", location: { directory: root } },
    ses_worker01: { id: "ses_worker01", title: "Worker", location: { directory: root } },
  };
  const ctx = fakeCtx(sessions);
  const tui = fakeTui();
  const hooks = makeHooks(ctx, { tui, stateHome, settingsFile, now: () => clock });
  // Simulate sweep running BEFORE rehydrate — preSweep already captured the dead record!
  hooks.bus.sweep();
  await hooks.rehydrate();

  assert.equal(store.pendingMessages(root, "ses_crash01").length, 1, "crashed serve session reported even if sweep ran first");
  assert.match(store.pendingMessages(root, "ses_crash01")[0].message.text, /unexpected_exit_or_reboot/);
  assert.equal(store.pendingMessages(root, "ses_idle01").length, 0, "idle session not reported as interrupted");
  assert.equal(store.pendingMessages(root, "ses_worker01").length, 0, "headless worker excluded");
  assert.equal(tui.toasts.length, 1);

  // Repeat restart seeing the exact same dead PID/token produces zero duplicate messages.
  store.writePresence(root, {
    v: 1, session_id: "ses_crash01", handle: "proj-crash01", pid: deadPid, start_token: deadToken,
    kind: "serve", messageable: true, status: "busy", background_jobs: 1,
    directory: root, last_activity_epoch: Math.floor(clock / 1000) - 30,
  });
  const hooks2 = makeHooks(ctx, { tui, stateHome, settingsFile, now: () => clock + 30_000 });
  await hooks2.rehydrate();
  assert.equal(store.pendingMessages(root, "ses_crash01").length, 1, "idempotency marker blocks duplicate recovery");

  // A genuinely new restart (new restart_id) delivers once more.
  writeSnapshot({
    version: 1,
    restart_id: "rst_second_02",
    reason: "deferred_bundle_restart",
    old_pid: 999_995,
    old_start_token: "ps:Fri Dec 25 10:20:00 2026",
    restarted_at: "2026-12-25T16:20:00Z",
    restarted_epoch: Math.floor((clock + 60_000) / 1000),
    interrupted_sessions: [{ session_id: "ses_crash01", status: "busy", background_jobs: 0, was_permission: false }],
    keepalive_sessions: [],
    consumed_by: null,
  });
  const hooks3 = makeHooks(ctx, { tui, stateHome, settingsFile, now: () => clock + 60_000 });
  await hooks3.rehydrate();
  assert.equal(store.pendingMessages(root, "ses_crash01").length, 2, "distinct restart_id delivers cleanly once");
});

test("GH#43709 trust-boundary refuses symlinked snapshot and settings files", async () => {
  const clock = 1_760_900_000_000;
  const victim = join(root, "victim.json");
  writeFileSync(victim, JSON.stringify({
    version: 1,
    restart_id: "rst_sym_01",
    reason: "agent_deploy",
    old_pid: 999_996,
    restarted_at: "2026-12-25T16:30:00Z",
    restarted_epoch: Math.floor(clock / 1000),
    interrupted_sessions: [{ session_id: "ses_sym01", status: "busy", background_jobs: 0 }],
    keepalive_sessions: [],
    consumed_by: null,
    runtime: { opencode: { auto_resume_interrupted: true } },
  }));
  symlinkSync(victim, restartRecoverySnapshotPath(stateHome));
  symlinkSync(victim, settingsFile);

  assert.equal(isAutoResumeInterruptedEnabled({}, root, { settingsFile }), false, "symlinked settings.json ignored");
  const ctx = fakeCtx({ ses_sym01: { id: "ses_sym01", title: "Sym", location: { directory: root } } });
  const hooks = makeHooks(ctx, { stateHome, settingsFile, now: () => clock });
  const res = await recoverV2RestartSessions({ bus: hooks.bus, ctx, stateHome, settingsFile });
  assert.equal(res.reported, 0, "symlinked restart-recovery.json refused");
  assert.equal(store.pendingMessages(root, "ses_sym01").length, 0);
  // Confirm victim file was not overwritten.
  assert.equal(JSON.parse(readFileSync(victim, "utf8")).consumed_by, null);
});

test("GH#43709 preserves permission state, handles PID reuse via start_token, and retains transient lookup failures", async () => {
  const clock = 1_761_000_000_000;
  writeFileSync(settingsFile, `${JSON.stringify({ runtime: { opencode: { auto_resume_interrupted: true } } })}\n`);
  store.writeJsonAtomic(join(root, "keepalive", "ses_permKeep.json"), {
    v: 1, on: true, set_at: clock - 900_000, expires_at: clock + 3_600_000,
    idle_threshold_s: 600, base_idle_threshold_s: 600, consecutive_no_progress: 0, last_wake_ms: 0, wake_times: [],
  });
  // Snapshot shares process.pid (PID reuse after reboot) but has a distinct prior start_token.
  writeSnapshot({
    version: 1,
    restart_id: "rst_edge_01",
    reason: "reboot_pid_reuse",
    old_pid: process.pid,
    old_start_token: "ps:Thu Dec 24 00:00:00 2026",
    restarted_at: "2026-12-25T17:00:00Z",
    restarted_epoch: Math.floor(clock / 1000) - 2,
    interrupted_sessions: [
      { session_id: "ses_permKeep", status: "permission", background_jobs: 0, was_permission: true },
      { session_id: "ses_transient1", status: "busy", background_jobs: 0, was_permission: false },
    ],
    keepalive_sessions: ["ses_permKeep"],
    consumed_by: null,
  });

  let failTransient = true;
  const baseSessions = {
    ses_permKeep: { id: "ses_permKeep", title: "Perm KA", location: { directory: root } },
    ses_transient1: { id: "ses_transient1", title: "Transient", location: { directory: root } },
  };
  const ctx = fakeCtx(baseSessions);
  const origGet = ctx.session.get;
  ctx.session.get = async ({ sessionID }) => {
    if (sessionID === "ses_transient1" && failTransient) throw new Error("ECONNRESET");
    return origGet({ sessionID });
  };

  const hooks = makeHooks(ctx, { stateHome, settingsFile, now: () => clock });
  await hooks.rehydrate();

  // Permission session keeps status="permission" so keepalivePass skips it.
  const byId = new Map(store.readPresence(root).map((rec) => [rec.session_id, rec]));
  assert.equal(byId.get("ses_permKeep")?.status, "permission", "captured permission state preserved on rehydrate");
  const kaRow = keepalivePass(root, { now: clock, send: false }).find((row) => row.session_id === "ses_permKeep");
  assert.equal(kaRow?.reason, "permission-pending");
  assert.equal(ctx.calls.synthetic.length, 0, "permission session not woken and transient session deferred");

  // Snapshot remains unconsumed with only the unresolved transient candidate.
  const pendingSnap = JSON.parse(readFileSync(restartRecoverySnapshotPath(stateHome), "utf8"));
  assert.equal(pendingSnap.consumed_by, null);
  assert.deepEqual(pendingSnap.interrupted_sessions.map((item) => item.session_id), ["ses_transient1"]);

  // Once transient error clears, retry recovers ses_transient1 and consumes the snapshot.
  failTransient = false;
  await recoverV2RestartSessions({ bus: hooks.bus, ctx, stateHome, settingsFile });
  assert.equal(ctx.calls.synthetic.length, 1);
  assert.equal(ctx.calls.synthetic[0].sessionID, "ses_transient1");
  const finalSnap = JSON.parse(readFileSync(restartRecoverySnapshotPath(stateHome), "utf8"));
  assert.equal(finalSnap.consumed_by?.pid, process.pid);
});
