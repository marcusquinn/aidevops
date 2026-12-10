/**
 * OAuth Pool — Token Endpoint Fetch & Cooldown (t2128 hotfix)
 *
 * Contains: curl-based token endpoint fetch for all providers (Anthropic,
 * OpenAI, Google), per-provider cooldown state, rate-limit parsing,
 * User-Agent strings, and cooldown accessor functions.
 *
 * Extracted from the pre-decomposition oauth-pool.mjs. PR #19229 referenced
 * this file in imports but never created it, breaking all new sessions.
 *
 * @module oauth-pool-token-endpoint
 */

import { execFileSync } from "child_process";
import {
  ANTHROPIC_TOKEN_ENDPOINT, OPENAI_TOKEN_ENDPOINT, GOOGLE_TOKEN_ENDPOINT,
  XAI_TOKEN_ENDPOINT, TOKEN_ENDPOINT_COOLDOWN_MS,
} from "./oauth-pool-constants.mjs";

// ---------------------------------------------------------------------------
// CLI version detection (for User-Agent strings)
// ---------------------------------------------------------------------------

// Anthropic gates newer models on the advertised Claude Code client version:
// claude-opus-5-5 requires >= 2.1.280 and rejects older clients with
// "Claude Code <ver> does not support this model". Hosts without the `claude`
// CLI on PATH fall back to this constant, so it must stay at or above the
// highest gate currently enforced by the API.
const FALLBACK_CLAUDE_VERSION = "2.1.280";
const FALLBACK_OPENCODE_VERSION = "1.2.27";

function detectCliVersion(binaries, fallback) {
  for (const bin of binaries) {
    try {
      const raw = execFileSync(bin, ["--version"], { timeout: 3000, encoding: "utf-8", stdio: ["ignore", "pipe", "ignore"] }).trim();
      const match = raw.match(/^(\d+\.\d+\.\d+)/);
      if (match) return match[1];
    } catch { /* not installed */ }
  }
  return fallback;
}

const DETECTED_CLAUDE_VERSION = detectCliVersion(["claude"], FALLBACK_CLAUDE_VERSION);
/** Detected OpenCode 1 CLI version, or null; user-facing text must not show the UA fallback. */
export const DETECTED_OPENCODE_RUNTIME_VERSION = detectCliVersion(["opencode", "oc"], null);
const DETECTED_OPENCODE_VERSION = DETECTED_OPENCODE_RUNTIME_VERSION || FALLBACK_OPENCODE_VERSION;

/**
 * Auto-detect the @anthropic-ai/sdk package version embedded in the Claude CLI.
 * This is the value the real CLI sends as X-Stainless-Package-Version.
 * Falls back to a recent known version if detection fails.
 */
function detectStainlessPackageVersion() {
  const FALLBACK = "0.208.0";
  try {
    const { readFileSync } = require("fs");
    const { join } = require("path");
    const binPath = execFileSync("which", ["claude"], { timeout: 3000, encoding: "utf-8", stdio: ["ignore", "pipe", "ignore"] }).trim();
    // Resolve symlinks to find the actual binary/package
    const resolved = require("fs").realpathSync(binPath);
    // Check for package.json in the parent node_modules
    const pkgDir = resolved.replace(/\/bin\/claude(\.exe)?$/, "");
    try {
      const pkg = JSON.parse(readFileSync(join(pkgDir, "package.json"), "utf-8"));
      const sdkVer = pkg.dependencies?.["@anthropic-ai/sdk"]?.replace(/[\^~>=<]*/g, "");
      if (sdkVer && /^\d+\.\d+\.\d+/.test(sdkVer)) return sdkVer;
    } catch { /* not a node package */ }
    // For Bun binaries: extract version strings and find 0.2xx.x pattern
    const { execFileSync: ef } = require("child_process");
    const strings = ef("strings", [resolved], { timeout: 10000, encoding: "utf-8", maxBuffer: 50 * 1024 * 1024, stdio: ["ignore", "pipe", "ignore"] });
    const versions = [...strings.matchAll(/"(0\.\d{2,3}\.\d+)"/g)].map(m => m[1]);
    // Find the highest 0.2xx.x version (the SDK version is typically the highest)
    const sdkVersions = versions.filter(v => /^0\.(1\d{2}|2\d{2})\.\d+$/.test(v)).sort((a, b) => {
      const [, aMin, aPat] = a.match(/^0\.(\d+)\.(\d+)$/);
      const [, bMin, bPat] = b.match(/^0\.(\d+)\.(\d+)$/);
      return (+bMin - +aMin) || (+bPat - +aPat);
    });
    if (sdkVersions.length > 0) return sdkVersions[0];
  } catch { /* detection failed */ }
  return FALLBACK;
}

export const DETECTED_STAINLESS_PACKAGE_VERSION = detectStainlessPackageVersion();

export const ANTHROPIC_USER_AGENT = `claude-cli/${DETECTED_CLAUDE_VERSION} (external, cli)`;
export const OPENCODE_USER_AGENT = `opencode/${DETECTED_OPENCODE_VERSION}`;

export function getAnthropicUserAgent() {
  return ANTHROPIC_USER_AGENT;
}

// ---------------------------------------------------------------------------
// Per-provider cooldown state (in-memory, process-lifetime)
// ---------------------------------------------------------------------------

let tokenEndpointCooldownUntil = 0;
let openaiTokenEndpointCooldownUntil = 0;
let cursorProxyCooldownUntil = 0;
let googleTokenEndpointCooldownUntil = 0;
let xaiTokenEndpointCooldownUntil = 0;

// ---------------------------------------------------------------------------
// Cooldown accessors (exported for oauth-pool-display.mjs / oauth-pool.mjs)
// ---------------------------------------------------------------------------

export function getEndpointCooldownValue(prov) {
  const map = {
    anthropic: tokenEndpointCooldownUntil,
    openai: openaiTokenEndpointCooldownUntil,
    google: googleTokenEndpointCooldownUntil,
    xai: xaiTokenEndpointCooldownUntil,
  };
  return map[prov] ?? cursorProxyCooldownUntil;
}

export function resetEndpointCooldown(prov) {
  const setters = {
    cursor: () => { const g = cursorProxyCooldownUntil > Date.now(); cursorProxyCooldownUntil = 0; return g; },
    openai: () => { const g = openaiTokenEndpointCooldownUntil > Date.now(); openaiTokenEndpointCooldownUntil = 0; return g; },
    google: () => { const g = googleTokenEndpointCooldownUntil > Date.now(); googleTokenEndpointCooldownUntil = 0; return g; },
    xai: () => { const g = xaiTokenEndpointCooldownUntil > Date.now(); xaiTokenEndpointCooldownUntil = 0; return g; },
    anthropic: () => { const g = tokenEndpointCooldownUntil > Date.now(); tokenEndpointCooldownUntil = 0; return g; },
  };
  return (setters[prov] || setters.anthropic)();
}

// ---------------------------------------------------------------------------
// Rate-limit / cooldown helpers
// ---------------------------------------------------------------------------

function parseRetryAfterCooldown(retryAfter) {
  if (!retryAfter) return TOKEN_ENDPOINT_COOLDOWN_MS;
  const secs = Number.parseInt(retryAfter, 10);
  const ms = Number.isFinite(secs) ? secs * 1000 : Math.max((Date.parse(retryAfter) || 0) - Date.now(), 0);
  return Math.max(ms, TOKEN_ENDPOINT_COOLDOWN_MS);
}

const COOLDOWN_RESPONSE = {
  ok: false, status: 429, statusText: "Rate Limited (cooldown)",
  headers: { get() { return null; } },
  async json() { return { error: "Rate limited (cooldown)" }; },
  async text() { return "Rate limited (cooldown)"; },
};

function checkCooldownGate(cooldownUntil, context, providerLabel) {
  if (cooldownUntil <= Date.now()) return null;
  console.error(`[aidevops] OAuth pool: ${context} skipped — ${providerLabel} rate limited, ${Math.ceil((cooldownUntil - Date.now()) / 60000)}m remaining.`);
  return COOLDOWN_RESPONSE;
}

// ---------------------------------------------------------------------------
// Curl-based token endpoint fetch (avoids Bun's automatic header injection)
// ---------------------------------------------------------------------------

function parseCurlResponse(raw) {
  const lines = raw.trimEnd().split("\n");
  const statusCode = parseInt(lines.pop(), 10) || 500;
  const fullOutput = lines.join("\n");
  const splitIdx = fullOutput.indexOf("\r\n\r\n");
  const headers = {};
  let body = fullOutput;
  if (splitIdx !== -1) {
    for (const line of fullOutput.substring(0, splitIdx).split("\r\n")) {
      const ci = line.indexOf(":");
      if (ci > 0) headers[line.substring(0, ci).trim().toLowerCase()] = line.substring(ci + 1).trim();
    }
    body = fullOutput.substring(splitIdx + 4);
  }
  return { statusCode, headers, body };
}

const STATUS_TEXT_MAP = { 200: "OK", 400: "Bad Request", 401: "Unauthorized", 429: "Too Many Requests" };
function statusCodeToText(sc) { return STATUS_TEXT_MAP[sc] || `HTTP ${sc}`; }

function buildCurlResponseObject(p) {
  return {
    ok: p.statusCode >= 200 && p.statusCode < 300, status: p.statusCode, statusText: statusCodeToText(p.statusCode),
    headers: { get(k) { return p.headers[k.toLowerCase()] ?? null; } },
    async json() { return JSON.parse(p.body); }, async text() { return p.body; },
  };
}

function buildCurlErrorResponse(reason) {
  return {
    ok: false, status: 500, statusText: "curl failed",
    headers: { get() { return null; } },
    async json() { return { error: reason }; }, async text() { return reason; },
  };
}

function curlTokenEndpoint(url, options, context) {
  const args = ["-sS", "-i", "-w", "\n%{http_code}", "-X", "POST",
    "-H", `Content-Type: ${options.contentType || "application/json"}`,
    "-H", `User-Agent: ${options.headers["User-Agent"]}`];
  if (options.accept) args.push("-H", `Accept: ${options.accept}`);
  args.push("--data-binary", "@-", "--max-time", "15", url);
  try {
    const raw = execFileSync("curl", args, { encoding: "utf-8", timeout: 20_000, input: options.body });
    return buildCurlResponseObject(parseCurlResponse(raw));
  } catch (err) {
    const reason = err?.code || `exit ${err?.status ?? "unknown"}`;
    console.error(`[aidevops] OAuth pool: ${context} curl failed (${reason})`);
    return buildCurlErrorResponse(reason);
  }
}

// ---------------------------------------------------------------------------
// Generic provider fetch with cooldown gate + 429 handling
// ---------------------------------------------------------------------------

async function fetchProviderTokenEndpoint(opts, context) {
  const gated = checkCooldownGate(opts.cooldownUntil, context, opts.providerLabel);
  if (gated) return gated;

  const response = curlTokenEndpoint(opts.url, {
    headers: { "User-Agent": opts.userAgent },
    body: opts.body,
    contentType: opts.contentType,
    accept: opts.accept,
  }, context);

  if (response.status === 429) {
    const cdMs = parseRetryAfterCooldown(response.headers.get("retry-after"));
    opts.setCooldown(Date.now() + cdMs);
    console.error(`[aidevops] OAuth pool: ${context} rate limited by ${opts.providerLabel}. Cooldown ${Math.ceil(cdMs / 60000)}m.`);
  } else if (!response.ok) {
    console.error(`[aidevops] OAuth pool: ${context} failed: HTTP ${response.status}`);
  }

  return response;
}

// ---------------------------------------------------------------------------
// Per-provider fetch functions (public API)
// ---------------------------------------------------------------------------

export async function fetchTokenEndpoint(body, context) {
  return fetchProviderTokenEndpoint({
    url: ANTHROPIC_TOKEN_ENDPOINT,
    userAgent: ANTHROPIC_USER_AGENT,
    body,
    cooldownUntil: tokenEndpointCooldownUntil,
    providerLabel: "Anthropic",
    setCooldown: (until) => { tokenEndpointCooldownUntil = until; },
  }, context);
}

export async function fetchOpenAITokenEndpoint(params, context) {
  return fetchProviderTokenEndpoint({
    url: OPENAI_TOKEN_ENDPOINT,
    userAgent: OPENCODE_USER_AGENT,
    body: params.toString(),
    contentType: "application/x-www-form-urlencoded",
    cooldownUntil: openaiTokenEndpointCooldownUntil,
    providerLabel: "OpenAI",
    setCooldown: (until) => { openaiTokenEndpointCooldownUntil = until; },
  }, context);
}

export async function fetchGoogleTokenEndpoint(body, context) {
  return fetchProviderTokenEndpoint({
    url: GOOGLE_TOKEN_ENDPOINT,
    userAgent: ANTHROPIC_USER_AGENT,
    body,
    cooldownUntil: googleTokenEndpointCooldownUntil,
    providerLabel: "Google",
    setCooldown: (until) => { googleTokenEndpointCooldownUntil = until; },
  }, context);
}

export async function fetchXAITokenEndpoint(params, context) {
  return fetchProviderTokenEndpoint({
    url: XAI_TOKEN_ENDPOINT,
    userAgent: OPENCODE_USER_AGENT,
    body: params.toString(),
    contentType: "application/x-www-form-urlencoded",
    accept: "application/json",
    cooldownUntil: xaiTokenEndpointCooldownUntil,
    providerLabel: "xAI",
    setCooldown: (until) => { xaiTokenEndpointCooldownUntil = until; },
  }, context);
}
