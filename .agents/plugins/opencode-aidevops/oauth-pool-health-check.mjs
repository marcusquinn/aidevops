// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * OAuth Pool — Health Check Formatting
 *
 * Formats account health details and checks provider access-token validity.
 * Pool management action handlers remain in oauth-pool-display.mjs.
 *
 * @module oauth-pool-health-check
 */

import { getAccounts, getPendingToken, poolAccountLabel } from "./oauth-pool-storage.mjs";
import {
  ANTHROPIC_USER_AGENT, OPENCODE_USER_AGENT,
  getEndpointCooldownValue,
} from "./oauth-pool-token-endpoint.mjs";
import { GOOGLE_HEALTH_CHECK_URL, GOOGLE_POOL_HINT, XAI_HEALTH_CHECK_URL } from "./oauth-pool-constants.mjs";

export function formatDuration(ms) {
  const mins = Math.floor(ms / 60000);
  const hours = Math.floor(mins / 60);
  return hours > 0 ? `${hours}h ${mins % 60}m` : `${mins}m`;
}

export function formatAgo(ms) {
  const mins = Math.floor(ms / 60000);
  const hours = Math.floor(mins / 60);
  return hours > 0 ? `${hours}h ${mins % 60}m ago` : `${mins}m ago`;
}

function interpretValidityStatus(status, okOn403, on403msg) {
  if (status === 401) return "INVALID (401 -- needs refresh)";
  if (status === 403 && okOn403) return on403msg || "OK";
  if (status >= 200 && status < 300) return "OK";
  return `HTTP ${status}`;
}

export function interpretOpenAIValidityStatus(status) {
  if (status === 401) return "INVALID (401 -- will force refresh on next provider request)";
  if (status === 403) return "UNVERIFIED (403 -- Platform API probe does not validate ChatGPT OAuth)";
  return interpretValidityStatus(status, false);
}

const PROVIDER_HEALTH_PROBES = {
  anthropic: {
    url: "https://api.anthropic.com/v1/models",
    options: (token) => ({
      method: "GET",
      headers: {
        "Authorization": `Bearer ${token}`,
        "User-Agent": ANTHROPIC_USER_AGENT,
        "anthropic-version": "2023-06-01",
        "anthropic-beta": "oauth-2025-04-20",
      },
    }),
    interpret: (status) => interpretValidityStatus(status, true),
  },
  openai: {
    url: "https://api.openai.com/v1/models",
    options: (token) => ({
      headers: { "Authorization": `Bearer ${token}`, "User-Agent": OPENCODE_USER_AGENT },
    }),
    interpret: interpretOpenAIValidityStatus,
  },
  google: {
    url: GOOGLE_HEALTH_CHECK_URL,
    options: (token) => ({ headers: { "Authorization": `Bearer ${token}` } }),
    interpret: (status) => interpretValidityStatus(status, true, "OK (403 -- token valid, check AI Pro/Ultra subscription)"),
  },
  xai: {
    url: XAI_HEALTH_CHECK_URL,
    options: (token) => ({
      headers: { "Authorization": `Bearer ${token}`, "User-Agent": OPENCODE_USER_AGENT },
    }),
    interpret: (status) => interpretValidityStatus(status, true, "OK (403 -- token valid, check SuperGrok subscription/entitlement)"),
  },
};

async function checkAccountTokenValidity(prov, account) {
  const probe = PROVIDER_HEALTH_PROBES[prov];
  if (!probe) return `(skipped -- ${prov} uses proxy)`;
  try {
    const r = await fetch(probe.url, probe.options(account.access));
    return probe.interpret(r.status);
  } catch (err) {
    return `ERROR (${err.code || err.message})`;
  }
}

async function formatAccountCheckLines(prov, account, now) {
  const lines = [`  ${poolAccountLabel(account)}:`];
  const expiresIn = account.expires - now;
  lines.push(expiresIn <= 0
    ? `    Token: EXPIRED (${new Date(account.expires).toLocaleString()})`
    : `    Token: expires in ${formatDuration(expiresIn)}`);
  lines.push(`    Status: ${account.status}`);
  if (account.cooldownUntil && account.cooldownUntil > now) {
    lines.push(`    Cooldown: ${Math.ceil((account.cooldownUntil - now) / 60000)}m remaining`);
  }
  if (account.lastUsed) lines.push(`    Last used: ${formatAgo(now - new Date(account.lastUsed).getTime())}`);
  lines.push(`    Refresh token: ${account.refresh ? "present" : "MISSING"}`);
  if (account.access && expiresIn > 0) {
    lines.push(`    Validity: ${await checkAccountTokenValidity(prov, account)}`);
  } else if (expiresIn <= 0) {
    lines.push(`    Validity: EXPIRED -- will auto-refresh on next use`);
  } else {
    lines.push(`    Validity: no access token`);
  }
  return lines.join("\n");
}

export async function poolActionCheck(providerArg, now) {
  const provs = providerArg ? [providerArg] : ["anthropic", "openai", "xai", "cursor", "google"];
  const results = [];
  for (const prov of provs) {
    const accts = getAccounts(prov);
    if (accts.length === 0) continue;
    results.push(`\n## ${prov} (${accts.length} account${accts.length === 1 ? "" : "s"})`);
    for (const a of accts) results.push(await formatAccountCheckLines(prov, a, now));
    const epCd = getEndpointCooldownValue(prov);
    results.push(epCd > now
      ? `  Token endpoint: RATE LIMITED (${Math.ceil((epCd - now) / 60000)}m remaining)`
      : `  Token endpoint: OK`);
    const pending = getPendingToken(prov);
    if (pending) results.push(`  PENDING: Unassigned token (added: ${pending.added})`);
  }
  if (results.length === 0 && providerArg === "google") return GOOGLE_POOL_HINT;
  return results.length === 0
    ? `No accounts in any pool.\n\nTo add an account, run \`aidevops model-accounts-pool add <provider>\` with anthropic, openai, xai, or cursor.`
    : `OAuth Pool Health Check${results.join("\n")}`;
}
