/**
 * OAuth Pool — Display Formatting & Action Handlers (t2128)
 *
 * Read-only pool tool action handlers. Health checks and mutating account
 * actions live in focused modules and are re-exported here to preserve the
 * original public API.
 *
 * @module oauth-pool-display
 */

import { existsSync } from "fs";
import {
  getAccounts, getPendingToken, getPoolFilePath, poolAccountKey, poolAccountLabel,
} from "./oauth-pool-storage.mjs";
import { GOOGLE_POOL_HINT, resolvePoolFile } from "./oauth-pool-constants.mjs";
import { describeUsage } from "./oauth-pool-ordering.mjs";
import { getEndpointCooldownValue } from "./oauth-pool-token-endpoint.mjs";
export {
  formatDuration, formatAgo, poolActionCheck,
} from "./oauth-pool-health-check.mjs";
export {
  poolActionRemove, poolActionResetCooldowns,
  poolActionAssignPending, poolActionSetPriority,
} from "./oauth-pool-account-actions.mjs";

// ---------------------------------------------------------------------------
// Pool tool action handlers
// ---------------------------------------------------------------------------

const POOL_PROVIDERS = new Set(["anthropic", "openai", "xai", "cursor", "google"]);

export function assertNoSentinelWithoutPoolAccounts(provider, vars, poolPath, env = process.env) {
  if (!vars) return;
  if (env[vars[0]] !== "aidevops-oauth-pool" && env[vars[1]] !== "oauth-pool") return;
  if (provider === "google") throw new Error(GOOGLE_POOL_HINT);
  const configured = env.AIDEVOPS_OAUTH_POOL_FILE || "";
  if (configured && !existsSync(configured) && existsSync(`${configured}.migrated`)) {
    throw new Error(`[aidevops] OAuth pool for ${provider} moved (${configured}.migrated); run 'opencode2 service restart' to use ${poolPath}.`);
  }
  if (!existsSync(poolPath)) {
    throw new Error(`[aidevops] OAuth pool file missing for ${provider} (${poolPath}); run 'opencode2 service restart' or 'aidevops model-accounts-pool add ${provider}'.`);
  }
  throw new Error(`[aidevops] OAuth pool has no ${provider} accounts in ${poolPath}; run 'aidevops model-accounts-pool add ${provider}' (or 'opencode2 service restart' if recently migrated).`);
}

export function poolAccountAddCommand(provider) {
  if (provider === "google") return GOOGLE_POOL_HINT;
  const selected = POOL_PROVIDERS.has(provider) ? provider : "anthropic";
  if (process.env.AIDEVOPS_OPENCODE_PROFILE === "v2") {
    if (selected !== "anthropic" && selected !== "openai" && selected !== "xai") {
      return `the V2 ${selected} pool is not connected to provider requests`;
    }
    const configuredPool = process.env.AIDEVOPS_OAUTH_POOL_FILE;
    if (!configuredPool) return `the isolated V2 pool setup in .agents/tools/opencode/opencode.md`;
    const poolFile = resolvePoolFile(process.env);
    const quotedFile = `'${poolFile.replaceAll("'", "'\\''")}'`;
    const mode = selected === "openai" ? "AIDEVOPS_OPENAI_ADD_MODE=callback " : "";
    return `AIDEVOPS_OAUTH_POOL_FILE=${quotedFile} ${mode}aidevops model-accounts-pool add ${selected}`;
  }
  return `aidevops model-accounts-pool add ${selected}`;
}

export function poolAccountAddHint(provider) {
  const command = poolAccountAddCommand(provider);
  return provider === "google" ? command : `To add an account, run \`${command}\`.`;
}

function shouldShowSeatUsage(provider, account) {
  if (provider === "anthropic") return true;
  if (provider !== "openai") return false;
  return Boolean(account.usageResetAt || account.usage5hResetAt || account.usage7dResetAt);
}

export function poolActionList(provider, accounts, hint, now) {
  if (accounts.length === 0) return `No accounts in the ${provider} pool.\n\n${hint}`;
  const lines = accounts.map((a, i) => {
    const cd = (a.cooldownUntil && a.cooldownUntil > now)
      ? ` (cooldown: ${Math.ceil((a.cooldownUntil - now) / 60000)}m remaining)` : "";
    const lu = a.lastUsed ? ` | last used: ${new Date(a.lastUsed).toLocaleString()}` : "";
    const aid = a.accountId ? ` | id: ${a.accountId.slice(0, 8)}...` : "";
    const org = a.orgId ? ` | org: ${String(a.orgId).slice(0, 8)}` : "";
    const pri = a.priority ? ` | priority: ${a.priority}` : "";
    const usage = shouldShowSeatUsage(provider, a) ? ` | usage: ${describeUsage(a, now)}` : "";
    return `${i + 1}. ${poolAccountLabel(a)} [${a.status}]${cd}${lu}${aid}${org}${pri}${usage}`;
  });
  const pending = getPendingToken(provider);
  const pl = pending
    ? `\n\nPENDING: Unassigned token (added: ${pending.added}). Use assign-pending <email> [org] to assign it.`
    : "";
  return `${provider} pool (${accounts.length} account${accounts.length === 1 ? "" : "s"}):\n\n${lines.join("\n")}${pl}`;
}

export function poolActionStatus(provider, accounts, hint, now) {
  if (accounts.length === 0) return `No accounts in the ${provider} pool.\n\n${hint}`;
  const active = accounts.filter((a) => ["active", "idle"].includes(a.status)).length;
  const rl = accounts.filter((a) => a.status === "rate-limited" && a.cooldownUntil && a.cooldownUntil > now).length;
  const ae = accounts.filter((a) => a.status === "auth-error").length;
  // auth-error accounts are never dispatch-eligible, even after cooldown expiry
  // (matches rotation, recovery and Pulse capacity predicates; GH#34377).
  const avail = accounts.filter(
    (a) => a.status !== "auth-error" && (!a.cooldownUntil || a.cooldownUntil <= now),
  ).length;
  const epCd = getEndpointCooldownValue(provider);
  return [
    `${provider} pool status:`,
    `  Total accounts: ${accounts.length}`,
    `  Available now:  ${avail}`,
    `  Active/idle:    ${active}`,
    `  Rate limited:   ${rl}`,
    `  Auth errors:    ${ae}`,
    "",
    epCd > now
      ? `  TOKEN ENDPOINT: RATE LIMITED (${Math.ceil((epCd - now) / 60000)}m remaining)`
      : `  Token endpoint: OK`,
    `Pool file: ${getPoolFilePath()}`,
  ].join("\n");
}

export async function poolActionRotate(client, provider, accounts, resolveInjectFn) {
  if (accounts.length < 2) {
    return `Cannot rotate: only ${accounts.length} account(s). ${poolAccountAddHint(provider)}`;
  }
  const current = [...accounts].sort((a, b) => new Date(b.lastUsed || 0) - new Date(a.lastUsed || 0))[0];
  // Skip by seat key, not email, so same-email seats rotate (GH#38959).
  if (!(await resolveInjectFn(provider)(client, current ? poolAccountKey(current) : undefined))) {
    return `Rotation failed (${provider}) -- no other active accounts available.`;
  }
  const newest = [...getAccounts(provider)].sort((a, b) => new Date(b.lastUsed || 0) - new Date(a.lastUsed || 0))[0];
  return `Rotated (${provider}): now using ${newest ? poolAccountLabel(newest) : "unknown"}. Previous: ${current ? poolAccountLabel(current) : "unknown"}.`;
}
