// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { getDbPath, sqliteExec } from "../../scripts/sqlite-process.mjs";

/** Compatibility re-export for the runtime-neutral SQLite transport. */
export * from "../../scripts/sqlite-process.mjs";

// The CLI closes the connection on error with .bail on, rolling back both
// writes. The transport drains later work on a fresh connection. Keep only
// failed, bounded transactions for redelivery, never an automatic retry loop.
const failedRequests = new Map();

export function writeRequest(key, sql) {
  const path = getDbPath();
  failedRequests.delete(key);
  sqliteExec(sql, () => {
    if (sql.length > 65536) return;
    failedRequests.set(key, { path, sql });
    if (failedRequests.size > 64) failedRequests.delete(failedRequests.keys().next().value);
  });
}

export function retryFailedRequest(key) {
  const failed = failedRequests.get(key);
  if (failed && failed.path === getDbPath()) writeRequest(key, failed.sql);
}
