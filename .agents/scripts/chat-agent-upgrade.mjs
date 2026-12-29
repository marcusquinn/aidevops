// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Cooperative maintenance for persistent, profile-owned chat services. Transports
// provide admission control, server probes and replacement, not a session reset.
import { join } from "node:path";
import { acquireStateLock, releaseStateLock } from "./team-interface-lock.mjs";

export function idle(state) {
  return Object.keys(state.turns).length === 0 &&
    Object.values(state.queue).every((q) => Array.isArray(q) && !q.length);
}

export function planUpgrade(loaded, server, target, adapter) {
  if (loaded.identity !== target.identity || (server && server.identity !== target.identity)) {
    return { manual: true };
  }
  // Missing telemetry is NOT proof of a stale plugin. Do not cycle on a
  // version bump alone, or repeatedly for a deployment already attempted.
  const stalePlugin = adapter === "stale" && server?.plugin !== target.plugin;
  return { server: server?.server !== target.server || stalePlugin, bridge: loaded.bridge !== target.bridge };
}

export async function serverIdle(client) {
  if (!(await client.healthy())) return false;
  const result = await client.call("GET", client.v2 ? "/api/session/active" : "/session/status", { timeoutMs: 5000 });
  const statuses = client.v2 ? result?.data : result;
  if (!statuses || typeof statuses !== "object" || Array.isArray(statuses)) return false;
  return Object.values(statuses).every((status) => !client.v2 && status?.type === "idle");
}

async function replaceRoles(host, plan) {
  if (plan.server) {
    host.beforeRestart();
    if (!(await host.replaceServer())) return "failed:server";
  }
  if (!plan.bridge) return "current";
  if (!(await host.client.healthy()) || !host.current()) return "deferred:health";
  return "replacing:bridge";
}

// No await between checking for an in-progress poll and closing admission.
// Mentions arriving during maintenance remain behind the saved inbox cursor.
export async function applyUpgrade(host, plan) {
  if (!host.ready()) return "deferred:busy";
  host.pause(true);
  try {
    if (!(await serverIdle(host.client))) return "deferred:server";
    if (!host.ready() || !host.current()) return "deferred:changed";
    host.save();
    return await replaceRoles(host, plan);
  } finally {
    host.pause(false);
  }
}

export async function serializedUpgrade(directory, host, plan) {
  let lock;
  try {
    lock = acquireStateLock({ directory, lockPath: join(directory, "roll.lock") }, { timeoutMs: 0 });
    return await applyUpgrade(host, plan);
  } catch (error) {
    if (error.code === "lock_timeout") return "deferred:other-profile";
    throw error;
  } finally {
    if (lock) releaseStateLock(lock);
  }
}
