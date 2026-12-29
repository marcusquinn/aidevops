/**
 * OAuth Pool — Shared Constants (t2128)
 *
 * Single source of truth for all OAuth endpoints, client IDs, scopes,
 * redirect URIs, file paths, and timing constants used across the
 * oauth-pool module cluster.
 *
 * Extracted to eliminate constant duplication between oauth-pool.mjs
 * and oauth-pool-auth.mjs.
 *
 * @module oauth-pool-constants
 */

import { existsSync, lstatSync } from "fs";
import { isAbsolute, join, relative, sep } from "path";
import { homedir, platform } from "os";

// ---------------------------------------------------------------------------
// File paths
// ---------------------------------------------------------------------------

const HOME = homedir();

// Enforce the boundary at I/O, not when formatting a hypothetical pool path.
// Pin it before a fixture or subprocess can replace HOME or an XDG override.
const validationRoot = process.env.AIDEVOPS_VALIDATION_ROOT;
const rootIdentity = validationRoot && lstatSync(validationRoot, { bigint: true });

function validationRootIntact() {
  const now = lstatSync(validationRoot, { bigint: true, throwIfNoEntry: false });
  return now?.isDirectory() && now.dev === rootIdentity.dev && now.ino === rootIdentity.ino;
}

export function credentialStorePath(path) {
  if (!validationRoot) return path;
  const parts = relative(validationRoot, path).split(sep);
  const refused = new Error("Credential store outside validation sandbox");
  if (!validationRootIntact()) throw refused;
  if (!isAbsolute(validationRoot) || !isAbsolute(path) || !parts[0] || parts[0] === "..") throw refused;
  let current = validationRoot;
  for (const part of parts) {
    current = join(current, part);
    if (lstatSync(current, { throwIfNoEntry: false })?.isSymbolicLink()) throw refused;
  }
  return current;
}

function isRegularNonSymlinkFile(path) {
  try {
    const stat = lstatSync(path);
    return stat.isFile() && !stat.isSymbolicLink();
  } catch {
    return false;
  }
}

/**
 * Resolve the active OAuth pool file path dynamically (GH#42588).
 *
 * Pre-unification OpenCode V2 services pin AIDEVOPS_OAUTH_POOL_FILE to the
 * legacy isolated path in process.env. Once setup migrates that file to
 * `<legacy>.migrated` and populates `~/.aidevops/oauth-pool.json`, transparently
 * redirect that exact default legacy path to the unified pool so hot-reloaded
 * or running V2 services do not lose provider auth. Explicit custom
 * AIDEVOPS_OAUTH_POOL_FILE overrides (tests/custom roots) remain unchanged.
 *
 * @param {NodeJS.ProcessEnv} [env]
 * @param {{ home?: string }} [options]
 * @returns {string}
 */
export function resolvePoolFile(env = process.env, { home = HOME } = {}) {
  const defaultUnified = join(home, ".aidevops", "oauth-pool.json");
  const defaultLegacy = join(home, ".aidevops", "runtimes", "opencode-v2", "auth", "oauth-pool.json");
  const configured = env?.AIDEVOPS_OAUTH_POOL_FILE || "";
  if (!configured) return defaultUnified;
  // #aidevops:trust-boundary — only follow an archived default legacy V2 pool
  // into a regular non-symlink unified pool; never redirect custom overrides.
  if (
    configured === defaultLegacy
    && !existsSync(configured)
    && isRegularNonSymlinkFile(`${defaultLegacy}.migrated`)
    && isRegularNonSymlinkFile(defaultUnified)
  ) {
    return defaultUnified;
  }
  return configured;
}

/** Pool credential file path (module-load snapshot; storage calls resolvePoolFile() dynamically) */
export const POOL_FILE = resolvePoolFile();

/** Advisory lock identity shared with oauth-pool-helper.sh (`.lock.d` protocol) */
export const POOL_LOCK_FILE = POOL_FILE + ".lock";

// ---------------------------------------------------------------------------
// Anthropic OAuth constants
// ---------------------------------------------------------------------------

export const ANTHROPIC_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
export const ANTHROPIC_TOKEN_ENDPOINT = "https://platform.claude.com/v1/oauth/token";
export const ANTHROPIC_OAUTH_AUTHORIZE_URL = "https://claude.ai/oauth/authorize";
export const ANTHROPIC_REDIRECT_URI = "https://console.anthropic.com/oauth/code/callback";
export const ANTHROPIC_OAUTH_SCOPES = "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload";
// Profile endpoint the Claude CLI reads after token exchange (see the alignment
// note in oauth-pool-add.sh). Used only to resolve a seat's organization when
// the token response omits it (GH#38959).
export const ANTHROPIC_PROFILE_URL = "https://api.anthropic.com/api/oauth/profile";

// ---------------------------------------------------------------------------
// OpenAI OAuth constants (t1548)
// ---------------------------------------------------------------------------

export const OPENAI_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann";
export const OPENAI_ISSUER = "https://auth.openai.com";
export const OPENAI_TOKEN_ENDPOINT = `${OPENAI_ISSUER}/oauth/token`;
export const OPENAI_OAUTH_AUTHORIZE_URL = `${OPENAI_ISSUER}/oauth/authorize`;
export const OPENAI_REDIRECT_URI = "http://localhost:1455/auth/callback";
export const OPENAI_OAUTH_SCOPES = "openid profile email offline_access";

// ---------------------------------------------------------------------------
// Legacy Google accounts: refresh and health only, no enrollment (GH#43765)
// ---------------------------------------------------------------------------

export const GOOGLE_POOL_HINT = [
  "Google pool enrollment is retired. The Google pool is not connected to provider requests in OpenCode V2.",
  "Use agy or a billing-backed Gemini API key. Eligible personal subscribers can use OpenCode /connect → Google AI Ultra plan.",
  "On that plan Google may review submitted prompts, code, tool calls and responses for model training. Do not send confidential data.",
].join(" ");

export const GOOGLE_CLIENT_ID = "681255809395-oo8ft6t5t0rnmhfqgpnkqtev5b9a2i5j.apps.googleusercontent.com";
export const GOOGLE_TOKEN_ENDPOINT = "https://oauth2.googleapis.com/token";
export const GOOGLE_HEALTH_CHECK_URL = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1";

// ---------------------------------------------------------------------------
// xAI SuperGrok Subscription OAuth constants (GH#42547, aligned with @opencode/cli 2.4.6)
// ---------------------------------------------------------------------------

export const XAI_CLIENT_ID = "b1a00492-073a-47ea-816f-4c329264a828";
export const XAI_OAUTH_BASE = "https://auth.x.ai/oauth2";
export const XAI_DEVICE_CODE_ENDPOINT = `${XAI_OAUTH_BASE}/device/code`;
export const XAI_TOKEN_ENDPOINT = `${XAI_OAUTH_BASE}/token`;
export const XAI_REVOKE_ENDPOINT = `${XAI_OAUTH_BASE}/revoke`;
export const XAI_DEVICE_GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code";
export const XAI_OAUTH_SCOPES = "openid profile email offline_access grok-cli:access api:access";
export const XAI_HEALTH_CHECK_URL = "https://api.x.ai/v1/models";

// ---------------------------------------------------------------------------
// Cursor constants (t1549)
// ---------------------------------------------------------------------------

export const CURSOR_PROVIDER_ID = "cursor";
export const CURSOR_PROXY_HOST = "127.0.0.1";
export const CURSOR_PROXY_DEFAULT_PORT = 32123;
export const CURSOR_PROXY_BASE_URL = `http://${CURSOR_PROXY_HOST}:${CURSOR_PROXY_DEFAULT_PORT}/v1`;

/** Platform-specific path resolution for Cursor directories. */
const CURSOR_PATHS = (() => {
  const plat = platform();
  if (plat === "darwin") {
    return {
      auth: join(HOME, ".cursor", "auth.json"),
      db: join(HOME, "Library", "Application Support", "Cursor", "User", "globalStorage", "state.vscdb"),
    };
  }
  if (plat === "win32") {
    const ad = process.env.APPDATA || join(HOME, "AppData", "Roaming");
    return {
      auth: join(ad, "Cursor", "auth.json"),
      db: join(ad, "Cursor", "User", "globalStorage", "state.vscdb"),
    };
  }
  const cd = process.env.XDG_CONFIG_HOME || join(HOME, ".config");
  return {
    auth: join(cd, "cursor", "auth.json"),
    db: join(cd, "Cursor", "User", "globalStorage", "state.vscdb"),
  };
})();

export function getCursorAgentAuthPath() { return CURSOR_PATHS.auth; }
export function getCursorStateDbPath() { return CURSOR_PATHS.db; }

// ---------------------------------------------------------------------------
// Shared cooldown / timing constants
// ---------------------------------------------------------------------------

/** Initial cooldown after an OAuth refresh/auth failure (ms) */
export const AUTH_FAILURE_INITIAL_COOLDOWN_MS = 60_000;

/** Maximum cooldown after repeated OAuth refresh/auth failures (ms) */
export const AUTH_FAILURE_MAX_COOLDOWN_MS = 600_000;

/** Backward-compatible default cooldown on auth failure (ms) */
export const AUTH_FAILURE_COOLDOWN_MS = AUTH_FAILURE_INITIAL_COOLDOWN_MS;

/** Cooldown after a 429 on the token endpoint (ms) — 5 minutes */
export const TOKEN_ENDPOINT_COOLDOWN_MS = 300_000;

/** Port for the local OAuth callback server */
export const OAUTH_CALLBACK_PORT = 1455;

/** Timeout for OAuth callback server (ms) */
export const OAUTH_CALLBACK_TIMEOUT_MS = 300_000;
