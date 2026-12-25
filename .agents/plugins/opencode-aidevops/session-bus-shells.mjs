// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43690: Background-shell reconciliation and on-demand timer management
// for non-wakeable SessionBus workers (t18905).

import { reconcileBackgroundShells } from "./session-bus-events.mjs";

export function hasBackgroundShells(sessions) {
  for (const state of sessions.values()) {
    if (state.backgroundShells?.size) return true;
  }
  return false;
}

// Non-wakeable workers run no inbox poll timer (t18905); only arm a
// lightweight shell-PID reconciliation interval while shells are tracked.
export function syncShellTimer(bus, pollMs) {
  if (bus.wakeable || bus.disposed || !bus.started) return;
  const needed = hasBackgroundShells(bus.sessions);
  if (needed && !bus.shellTimer) {
    bus.shellTimer = bus.timers.setInterval(() => bus.reconcileShells(), pollMs);
    bus.shellTimer?.unref?.();
  } else if (!needed && bus.shellTimer) {
    bus.timers.clearInterval(bus.shellTimer);
    bus.shellTimer = null;
  }
}

export function reconcileShells(bus, pollMs) {
  if (bus.disposed) return;
  for (const state of bus.sessions.values()) {
    if (reconcileBackgroundShells(state)) bus.writePresence(state);
  }
  syncShellTimer(bus, pollMs);
}
