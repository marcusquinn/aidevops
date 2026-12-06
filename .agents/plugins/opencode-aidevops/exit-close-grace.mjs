// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { markedProcesses, processSnapshot } from "./bounded-operation-process-snapshot.mjs";
import { recordOwnedDescendants, signalEach } from "./bounded-operation-process-tree.mjs";

export const EXIT_CLOSE_GRACE_MS = 2000;

// GH#39916: "close" waits for every holder of the supervisor's stdio pipes.
// An escaped descendant holding them would leave a failed command in
// running/timing_out with no output. After the supervisor itself has exited
// naturally, synthesize "close" with its real status once a short grace for
// trailing output passes. The caller's once("close") handler dedupes a later
// real close. Cancel/timeout paths (disposition !== "running") keep their
// own survivor cleanup.
// GH#41628: the supervisor can stall after its command exits (drain scan or a
// runtime hang) while staying alive, so "exit" never fires. The supervisor
// reports "command_exit" first; if it has not closed within the kill grace plus
// this drain allowance, kill its owned group and finalize with the command's
// real exit status instead of leaving the operation running with output lost.
export const COMMAND_EXIT_DRAIN_GRACE_MS = 5000;

// Manager-side cleanup that survives supervisor termination: SIGKILL owned
// descendants (parent-chain plus exact operation marker) with detached process
// groups before the supervisor's own group is killed. Identity-checked by start
// time so reused PIDs are never signalled. Returns true when any were signalled.
function killDetachedDescendants(operation, child, snapshotProcesses) {
  try {
    const snapshot = snapshotProcesses();
    if (!snapshot || !child.pid) return false;
    const owned = new Map();
    recordOwnedDescendants(snapshot.entries, child.pid, owned, snapshot.psPid);
    const candidates = snapshot.entries.filter((entry) => entry.pid !== child.pid && entry.pid !== snapshot.psPid);
    for (const entry of markedProcesses(candidates, operation.id) || []) {
      owned.set(entry.pid, { pgid: entry.pgid, started: entry.started });
    }
    recordOwnedDescendants(snapshot.entries, child.pid, owned, snapshot.psPid);
    const targets = snapshot.entries.filter((entry) => entry.pid !== child.pid
      && entry.pid !== snapshot.psPid && owned.get(entry.pid)?.started === entry.started);
    signalEach(targets.map((entry) => entry.pid), "SIGKILL", targets);
    return targets.length > 0;
  } catch {
    return false;
  }
}

export function armCommandExitWatchdog(operation, child, exit,
  { setTimer, clearTimer, snapshotProcesses = processSnapshot }) {
  if (operation.exitWatchdog || operation.spawnFailed) return;
  const delay = (operation.killGraceMs || 0) + COMMAND_EXIT_DRAIN_GRACE_MS;
  const timer = setTimer(() => {
    if (operation.child !== child) return;
    if (killDetachedDescendants(operation, child, snapshotProcesses)) operation.postExitDescendantsTerminated = true;
    try {
      if (child.pid) process.kill(-child.pid, "SIGKILL");
    } catch { /* group already gone */ }
    for (const stream of [child.stdout, child.stderr]) stream?.destroy?.();
    child.emit("close", Number.isInteger(exit) ? exit : null, null);
  }, delay);
  timer?.unref?.();
  operation.exitWatchdog = timer;
  child.once("close", () => clearTimer(timer));
}

export function watchSupervisorExit(operation, child, { setTimer, clearTimer }) {
  child.once("exit", (code, signal) => {
    operation.childExited = true;
    if (operation.disposition !== "running" || operation.spawnFailed) return;
    const timer = setTimer(() => {
      for (const stream of [child.stdout, child.stderr]) stream?.destroy?.();
      child.emit("close", code, signal);
    }, EXIT_CLOSE_GRACE_MS);
    timer?.unref?.();
    child.once("close", () => clearTimer(timer));
  });
}
