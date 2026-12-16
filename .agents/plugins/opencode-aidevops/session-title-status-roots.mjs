// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

const MAX_TRACKED_SESSIONS = 128;

function rememberBounded(set, value) {
  if (!value || set.has(value)) return;
  set.add(value);
  while (set.size > MAX_TRACKED_SESSIONS) set.delete(set.values().next().value);
}

export function createRootSessionTracker() {
  const roots = new Set();
  const children = new Set();
  const pendingUsers = new Map();

  return {
    classify(sessionID, info) {
      if (!sessionID || !info) return false;
      if (info.parentID) {
        roots.delete(sessionID);
        pendingUsers.delete(sessionID);
        rememberBounded(children, sessionID);
        return false;
      }
      children.delete(sessionID);
      rememberBounded(roots, sessionID);
      return true;
    },
    forget(sessionID) {
      roots.delete(sessionID);
      children.delete(sessionID);
      pendingUsers.delete(sessionID);
    },
    isChild: (sessionID) => children.has(sessionID),
    isRoot: (sessionID) => roots.has(sessionID),
    queuePendingUser(sessionID, info) {
      if (!sessionID || !info?.id) return;
      pendingUsers.delete(sessionID);
      pendingUsers.set(sessionID, info);
      while (pendingUsers.size > MAX_TRACKED_SESSIONS) {
        pendingUsers.delete(pendingUsers.keys().next().value);
      }
    },
    takePendingUser(sessionID) {
      const pending = pendingUsers.get(sessionID);
      pendingUsers.delete(sessionID);
      return pending;
    },
  };
}
