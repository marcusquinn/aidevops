// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#40688: refusal guidance for a delegated child of a worktree's owner.
// pre-edit-check.sh refuses every non-owner session (GH#14413) and tells it to
// create a worktree and retry. A delegated child can do neither usefully: the
// parent owns the worktree and applies child output. This module only words
// that refusal; it never admits a write or changes the ownership decision.

// Bounds the parentID walk; delegated children may not nest further anyway.
const MAX_SESSION_ANCESTRY = 8;

function outputLines(result) {
  return `${result.stdout || ""}\n${result.stderr || ""}`.split(/\r?\n/);
}

function ownershipConflictOwner(result) {
  if (result.code !== 2 || result.timedOut || result.error) return null;
  const lines = outputLines(result);
  if (!lines.includes("WORKTREE_OWNERSHIP_CONFLICT=true")) return null;
  const value = (key) => lines.find((line) => line.startsWith(`${key}=`))?.slice(key.length + 1) || "";
  const session = value("WORKTREE_OWNER_SESSION");
  return session ? { session, path: value("WORKTREE_PATH") } : null;
}

// Host APIs return either the record or a `{ data }` envelope.
function unwrapSession(record) {
  return record && typeof record === "object" && "data" in record ? record.data : record;
}

/**
 * Whether the calling session descends from the owner session. Reads runtime
 * session metadata only; any lookup failure answers false, so the ordinary
 * refusal stands.
 */
async function descendsFromOwner(getSession, sessionID, ownerSession) {
  if (typeof getSession !== "function" || !sessionID || sessionID === ownerSession) return false;
  const seen = new Set([sessionID]);
  let current = sessionID;
  try {
    for (let depth = 0; depth < MAX_SESSION_ANCESTRY; depth += 1) {
      const parentID = unwrapSession(await getSession(current))?.parentID;
      if (typeof parentID !== "string" || !parentID || seen.has(parentID)) return false;
      if (parentID === ownerSession) return true;
      seen.add(parentID);
      current = parentID;
    }
  } catch {
    return false;
  }
  return false;
}

function delegatedChildRefusal(owner) {
  return [
    "Pre-edit check exit 2: STOP — delegated child sessions never write their parent session's worktree.",
    "DELEGATED_CHILD_WRITE_REFUSED=true",
    "WORKTREE_OWNERSHIP_CONFLICT=true",
    "ACTION_REQUIRED=return_patch_to_parent",
    ...(owner.path ? [`WORKTREE_PATH=${owner.path}`] : []),
    `WORKTREE_OWNER_SESSION=${owner.session}`,
    "Do not retry this check and do not create a worktree: neither can succeed for a delegated child.",
    "Return an exact unified diff with its target paths and the checks to run. The parent session applies it after its own pre-edit check.",
  ].join("\n");
}

/**
 * The terminal refusal for a delegated child of the recorded worktree owner,
 * or "" when the result is not such a refusal.
 * @param {{code: number|null, stdout: string, stderr: string, timedOut: boolean, error?: Error}} result
 * @param {{ sessionID?: string } | undefined} context - Tool context; its sessionID is authoritative
 * @param {(sessionID: string) => Promise<{ parentID?: string } | undefined>} [getSession]
 * @returns {Promise<string>}
 */
export async function delegatedChildResponse(result, context, getSession) {
  const owner = ownershipConflictOwner(result);
  if (!owner) return "";
  const sessionID = String(context?.sessionID || "");
  return await descendsFromOwner(getSession, sessionID, owner.session) ? delegatedChildRefusal(owner) : "";
}
