// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

const GREETING_SKIP_LOG_LIMIT = 256;
const ROOT_LOOKUP_CACHE_LIMIT = 256;
const MAX_PINNED_GREETINGS = 500;

// Only silent V2 version pins survive same-process plugin reloads. Do not
// share custom greetings, mutable rules or the rest of the system prompt.
export function sessionGreetingPins({ versionOnly, runtimeName }) {
  if (!versionOnly || runtimeName !== "OpenCode") return new Map();
  const pins = Symbol.for("aidevops.opencode.versionPins.v1");
  if (!(globalThis[pins] instanceof Map)) globalThis[pins] = new Map();
  return globalThis[pins];
}

/**
 * Resolve the greeting block once per session and replay the same bytes on
 * every later request (GH#32744). The block sits inside the cached framework
 * prefix, so re-reading VERSION after a mid-session deploy would otherwise
 * rewrite that prefix for every open session. Requests without a session ID
 * are resolved fresh and never cached.
 * @param {Map<string, string>} pinned
 * @param {string | undefined} sessionID
 * @param {() => string} build
 * @returns {string}
 */
export function pinSessionGreeting(pinned, sessionID, build) {
  if (!sessionID) return build();
  const existing = pinned.get(sessionID);
  if (existing !== undefined) return existing;
  const greeting = build();
  pinned.set(sessionID, greeting);
  if (pinned.size > MAX_PINNED_GREETINGS) pinned.delete(pinned.keys().next().value);
  return greeting;
}

// The service has no tty. Retain version metadata for other clients;
// an explicit greeting preference or disabled slots keep the old path.
export function useV2VersionMetadata(env = process.env) {
  return !env.AIDEVOPS_PLUGIN_SESSION_GREETING
    && !["none", "false"].includes(env.AIDEVOPS_TUI_VERSION_SLOTS?.trim());
}

/**
 * Greeting gate for OpenCode 1 and 2: every request of a root interactive
 * session keeps the greeting block, so the redistributed prefix stays stable.
 * Child sessions are skipped silently. Unexpected skips (a headless service
 * environment or a failed session lookup) are logged once per session because
 * they are otherwise invisible (GH#32498). A session's parent never changes,
 * so successful lookups are memoised; failures are retried on the next request.
 *
 * @param {object} deps
 * @param {(sessionID: string) => Promise<{ parentID?: string } | undefined>} deps.getSession
 * @param {() => boolean} [deps.isHeadless]
 * @param {() => boolean} [deps.isAcpServer]
 * @param {object} [deps.env] - greeting override; does not bypass child/headless gates
 * @param {(level: string, message: string) => void} [deps.log]
 * @returns {(input: { sessionID?: string }) => Promise<boolean>}
 */
export function createRootSessionGreetingGate({
  getSession,
  isHeadless = () => false,
  isAcpServer = () => false,
  env = process.env,
  log = () => {},
} = {}) {
  const loggedSessions = new Set();
  const rootBySession = new Map();
  const skip = (sessionID, reason) => {
    if (!loggedSessions.has(sessionID)) {
      if (loggedSessions.size >= GREETING_SKIP_LOG_LIMIT) loggedSessions.clear();
      loggedSessions.add(sessionID);
      log("INFO", `Session greeting skipped for ${sessionID}: ${reason}`);
    }
    return false;
  };
  const resolveRoot = async (sessionID) => {
    if (!rootBySession.has(sessionID)) {
      const isRoot = !(await getSession(sessionID))?.parentID;
      if (rootBySession.size >= ROOT_LOOKUP_CACHE_LIMIT) rootBySession.clear();
      rootBySession.set(sessionID, isRoot);
    }
    return rootBySession.get(sessionID);
  };

  return async function shouldInjectRootSessionGreeting(input) {
    const sessionID = input?.sessionID;
    if (!sessionID) return false;
    const headless = isHeadless();
    const acpServer = isAcpServer() && env.AIDEVOPS_PLUGIN_SESSION_GREETING !== "1";
    if (headless || acpServer) return skip(sessionID, headless ? "headless environment" : "acp-server");
    if (typeof getSession !== "function") return skip(sessionID, "no session lookup");
    try {
      return await resolveRoot(sessionID);
    } catch (error) {
      return skip(sessionID, `session lookup failed (${error?.message || "unknown error"})`);
    }
  };
}

/**
 * Adapt the OpenCode 1 SDK client (`session.get({ path: { id } })`, which
 * reports failures as `{ error }` instead of throwing) to the gate's lookup.
 */
export function openCodeV1SessionLookup(client) {
  if (typeof client?.session?.get !== "function") return undefined;
  return async (sessionID) => {
    const response = await client.session.get({ path: { id: sessionID } });
    if (response?.error) throw new Error(response.error?.message || "session lookup error");
    return response?.data ?? response;
  };
}
