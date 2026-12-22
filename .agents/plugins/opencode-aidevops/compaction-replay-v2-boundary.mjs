// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { createHmac, randomBytes } from "node:crypto";
import { readStore, writeStore } from "./compaction-replay-v2-store.mjs";

const hasKey = ({ boundaryKey }) => typeof boundaryKey === "string" && /^[a-f0-9]{64}$/.test(boundaryKey);

// Private to the existing 0600 store. New stores commit the key with their
// first prompt. Retry failed upgrades against the latest on-disk prompt list.
export function prepareBoundary(dir, store, stamp) {
  const retry = stamp.retryMigrationAt !== undefined;
  if (retry && Date.now() < stamp.retryMigrationAt) return true;
  if (!retry && hasKey(store)) return true;
  if (!retry) store.boundaryKey = randomBytes(32).toString("hex");
  if (!store.prompts.length) return true;
  return migrateBoundary(dir, store, stamp, retry);
}

function migrateBoundary(dir, store, stamp, retry) {
  const latest = retry ? readStore(dir, store.sessionID) : store;
  stamp.retryMigrationAt = retry ? Date.now() + 30_000 : 0;
  if (!latest.prompts.length) return false;
  try {
    if (retry && hasKey(latest)) {
      store.boundaryKey = latest.boundaryKey;
    } else {
      latest.boundaryKey = store.boundaryKey;
      writeStore(dir, latest);
    }
    stamp.version++;
    delete stamp.retryMigrationAt;
    return true;
  } catch {
    return false;
  }
}

// A visible follow-up changes the store, not the hidden replay. Keep the
// delimiter stable across reloads but unpredictable to new input even when
// it quotes an earlier delimiter. Never send or log the private key.
export function replayBoundary(store, context, selection) {
  return createHmac("sha256", Buffer.from(store.boundaryKey, "hex"))
    .update(JSON.stringify([context, selection.selected, selection.omitted]))
    .digest("hex").slice(0, 32);
}
