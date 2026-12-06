// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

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

export function armCommandExitWatchdog(operation, child, exit, { setTimer, clearTimer }) {
  if (operation.exitWatchdog || operation.spawnFailed) return;
  const delay = (operation.killGraceMs || 0) + COMMAND_EXIT_DRAIN_GRACE_MS;
  const timer = setTimer(() => {
    if (operation.child !== child) return;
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
