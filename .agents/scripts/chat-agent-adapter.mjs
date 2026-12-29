// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Use only the latest matching ordinary request receipt, not the binary
// version, generated prompts, or activity from a different chat profile.
import { join } from "node:path";
import { homedir } from "node:os";

const ledger = join(homedir(), ".aidevops/.agent-workspace/observability/llm-requests.db");

export function observeAdapter(rooms, version, since, path = ledger) {
  const sessions = Object.values(rooms).map((room) => room.sessionId).filter(Boolean);
  if (!sessions.length) return { adapter: "pending" };
  let db;
  try {
    const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
    db = new DatabaseSync(path, { readOnly: true });
    const row = db.prepare(`
      SELECT adapter_version, timestamp FROM llm_requests
      WHERE session_id IN (SELECT value FROM json_each(?))
        AND timestamp >= ? AND adapter_version LIKE 'opencode-v2@%'
      ORDER BY timestamp DESC LIMIT 1
    `).get(JSON.stringify(sessions), new Date(since).toISOString());
    const observed = /^opencode-v2@(\d+\.\d+\.\d+)$/.exec(row?.adapter_version)?.[1];
    if (!observed) return { adapter: "pending" };
    return { adapter: observed === version ? "verified" : "stale", observed };
  } catch {
    return { adapter: "unavailable" };
  } finally {
    db?.close();
  }
}
