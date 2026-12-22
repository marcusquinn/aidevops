// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
// Secret/private-key pre-read guard for OpenCode file-read tools.

import { execFileSync } from "child_process";
import { lstatSync, realpathSync } from "fs";
import { homedir } from "os";
import { basename, dirname, normalize, resolve } from "path";

const SECRET_BASENAME_RE = /^(id_(rsa|dsa|ecdsa|ed25519)|\.env(\..*)?|credentials(\.sh|\.json|\.ya?ml)?|service-account(\.json)?|kubeconfig|config\.json|op-vault-export.*|.*password.*|.*passwd.*|.*secret.*)$/i;
const SECRET_EXTENSION_RE = /\.(pem|key|p12|pfx|kdbx|age|asc|gpg)$/i;
const PUBLIC_KEY_RE = /\.pub$/i;
const HOST_RUNTIME_CONFIG_RE = /(^|[/\\])\.config[/\\]opencode[/\\]opencode\.jsonc?$/i;
const HOST_CREDENTIAL_FILE_RE = /(^|[/\\])(\.config[/\\]aidevops[/\\]credentials\.sh|\.config[/\\]gh[/\\]hosts\.ya?ml|\.netrc|\.git-credentials)$/i;
const SECRET_PATH_RE = /(^|[/\\])(\.ssh|\.gnupg|\.aws|\.azure|\.config[/\\]gcloud|\.kube|1password|op-vault|password-store)([/\\]|$)/i;
// GH#32526: loose name hints (secret/password/passwd) are routine in framework
// source and docs. Tracked code/doc files carrying only these hints are
// readable; strong credential names and every other extension stay blocked.
// GH#37601: the allowlist covers common code languages (managed repos are not
// all shell/JS/Python). Data, config and template formats (json, yaml, toml,
// ini, env, conf, cfg, properties, txt, xml, html) stay excluded. Keep this
// list identical to TRACKED_SOURCE_EXTENSION_RE in secret_file_read_guard.py.
const LOOSE_SECRET_BASENAME_RE = /(secret|password|passwd)/i;
const STRONG_SECRET_HINT_RE = /(^\.env|^id_(rsa|dsa|ecdsa|ed25519)|credential|service-account|kubeconfig|op-vault)/i;
const TRACKED_SOURCE_EXTENSION_RE = /\.(sh|bash|zsh|mjs|cjs|js|jsx|ts|tsx|mts|cts|py|md|php|rb|go|rs|java|kt|swift|c|h|cc|cpp|hpp|cs|lua|pl|vue|svelte)$/i;
// GH#41860: secretlint's own scanner config/ignore files contain "secret" in
// the tool name, not credentials. Keep identical to secret_file_read_guard.py.
const TRACKED_SCANNER_CONFIG_BASENAME_RE = /^\.secretlint(rc(\.(json|ya?ml|c?js|mjs))?|ignore)$/i;
const READ_PATH_KEYS = ["filePath", "file_path", "path", "directory", "pattern"];
const GREP_FILTER_KEYS = ["include", "glob"];
const PATH_ONLY_KEYS = ["filePath", "file_path", "path", "directory"];
const READ_TOOLS = new Set([
  "Read", "read", "Glob", "glob", "Grep", "grep", "List", "list", "LS", "ls",
  "NotebookRead", "notebook_read",
]);
const GREP_TOOLS = new Set(["Grep", "grep"]);
const GLOB_TOOLS = new Set(["Glob", "glob"]);
const GIT_ENV_OVERRIDES = ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_CEILING_DIRECTORIES"];

function gitEnvironment() {
  const env = { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_TERMINAL_PROMPT: "0" };
  for (const name of GIT_ENV_OVERRIDES) delete env[name];
  return env;
}

/**
 * True when a path is a regular, single-link, git-tracked code/doc file whose
 * basename carries only loose secret hints.
 * #aidevops:trust-boundary — tracked status comes from git in the file's own
 * repository, never from path text; symlinks and hard links are refused.
 * @param {string} filePath
 * @returns {boolean}
 */
export function isTrackedSourceWithLooseSecretName(filePath) {
  let tracked = false;
  try {
    const absolute = typeof filePath === "string" && filePath ? resolve(normalize(filePath)) : "";
    tracked = Boolean(absolute) && hasLooseSecretSourceName(absolute) && isGitTrackedRegularFile(absolute);
  } catch {
    tracked = false;
  }
  return tracked;
}

function hasLooseSecretSourceName(absolute) {
  const base = basename(absolute);
  const looseOnly = LOOSE_SECRET_BASENAME_RE.test(base) && !STRONG_SECRET_HINT_RE.test(base);
  const allowedName = TRACKED_SOURCE_EXTENSION_RE.test(base) || TRACKED_SCANNER_CONFIG_BASENAME_RE.test(base);
  const sourceOutsideStores = allowedName && !SECRET_PATH_RE.test(absolute);
  return looseOnly && sourceOutsideStores;
}

// Throws when git does not list the file; callers treat any error as untracked.
function isGitTrackedRegularFile(absolute) {
  const stat = lstatSync(absolute);
  const directory = realpathSync(dirname(absolute));
  const eligible = stat.isFile() && stat.nlink === 1 && !SECRET_PATH_RE.test(directory);
  if (eligible) {
    execFileSync("git", ["--literal-pathspecs", "-c", "core.fsmonitor=false", "-C", directory, "ls-files", "--error-unmatch", "--",
      basename(absolute)], { stdio: "ignore", timeout: 3000, env: gitEnvironment() });
  }
  return eligible;
}

function expandTilde(filePath) {
  if (filePath === "~") return homedir();
  if (filePath.startsWith("~/") || filePath.startsWith("~\\")) {
    return `${homedir()}${filePath.slice(1)}`;
  }
  return filePath;
}

function resolveRealTarget(filePath) {
  const expanded = expandTilde(filePath);
  const nativeRealpath = realpathSync.native || realpathSync;
  try {
    return nativeRealpath(expanded);
  } catch {
    const slash = Math.max(expanded.lastIndexOf("/"), expanded.lastIndexOf("\\"));
    if (slash <= 0) return "";
    try {
      return `${nativeRealpath(expanded.slice(0, slash))}/${expanded.slice(slash + 1)}`;
    } catch {
      return "";
    }
  }
}

/**
 * Check if a tool name is a file read or search operation.
 * @param {string} tool
 * @returns {boolean}
 */
export function isReadTool(tool) {
  return READ_TOOLS.has(tool || "");
}

/**
 * Extract the first path-like argument from a file-read tool payload.
 * @param {object} args
 * @returns {string}
 */
export function extractReadPath(args = {}) {
  const key = READ_PATH_KEYS.find((name) => args?.[name]);
  return key ? args[key] : "";
}

const ABSOLUTE_OR_TILDE_RE = /^([/\\~]|[A-Za-z]:[/\\])/;

function resolveFilterAgainstRoot(root, filter) {
  if (!root || ABSOLUTE_OR_TILDE_RE.test(filter)) return filter;
  return `${root.replace(/[/\\]+$/, "")}/${filter}`;
}

/**
 * Extract all path-bearing arguments for a read/search tool call.
 * For grep, inspect path/include/glob only — never the search regex `pattern`.
 * Relative include/glob filters are resolved against the search root so tracked
 * source basenames are checked at their real repository path.
 * @param {string} tool
 * @param {object} args
 * @returns {string[]}
 */
export function extractReadPaths(tool, args = {}) {
  const basePaths = PATH_ONLY_KEYS
    .map((name) => args?.[name])
    .filter((value) => typeof value === "string" && value.trim() !== "");
  const filterKeys = GREP_TOOLS.has(tool || "")
    ? GREP_FILTER_KEYS
    : (GLOB_TOOLS.has(tool || "") ? ["pattern"] : []);
  const root = basePaths[0] || "";
  const filterPaths = filterKeys
    .map((name) => args?.[name])
    .filter((value) => typeof value === "string" && value.trim() !== "")
    .map((value) => resolveFilterAgainstRoot(root, value));
  return [...basePaths, ...filterPaths];
}

/**
 * Return a block reason for high-risk secret paths, or empty string when safe.
 * Pure path-text check with no tracked-source exemption; use it where git
 * lookups are unwanted (tree walks, untrusted conversation scopes).
 * @param {string} filePath
 * @returns {string}
 */
export function secretPathBlockReason(filePath) {
  return blockReason(filePath, false);
}

/**
 * Return a block reason for a file read, or empty string when safe. Tracked
 * code/doc files whose basename carries only loose secret hints are allowed.
 * @param {string} filePath
 * @returns {string}
 */
export function secretReadBlockReason(filePath) {
  return blockReason(filePath, true);
}

function singlePathBlockReason(normalized, allowTrackedSource) {
  const base = basename(normalized);
  if (!normalized || PUBLIC_KEY_RE.test(base)) return "";
  const exemptSource = () => allowTrackedSource && isTrackedSourceWithLooseSecretName(normalized);
  const rules = [
    ["secret-bearing basename", () => SECRET_BASENAME_RE.test(base) && !exemptSource()],
    ["secret-bearing file extension", () => SECRET_EXTENSION_RE.test(base)],
    ["host runtime config path", () => HOST_RUNTIME_CONFIG_RE.test(normalized)],
    ["credential-store path", () => SECRET_PATH_RE.test(normalized) || HOST_CREDENTIAL_FILE_RE.test(normalized)],
  ];
  const match = rules.find(([, test]) => test());
  return match ? match[0] : "";
}

function blockReason(filePath, allowTrackedSource) {
  if (typeof filePath !== "string" || !filePath) return "";
  const expanded = normalize(expandTilde(filePath));
  const directReason = singlePathBlockReason(expanded, allowTrackedSource);
  if (directReason) return directReason;
  const realTarget = resolveRealTarget(filePath);
  if (realTarget && realTarget !== expanded) {
    return singlePathBlockReason(normalize(realTarget), allowTrackedSource);
  }
  return "";
}

/**
 * Block OpenCode file-read and search tools before secret content enters model context.
 * @param {string} tool
 * @param {object} args
 * @param {Function} log
 */
export function checkSecretReadGate(tool, args, log = () => {}) {
  if (!isReadTool(tool)) return;
  for (const filePath of extractReadPaths(tool, args)) {
    const reason = secretReadBlockReason(filePath);
    if (!reason) continue;
    const message = `[secret-read-guard] blocked ${tool} of ${filePath}: ${reason}`;
    log("WARN", message);
    throw new Error(`${message}\n\nUse a non-secret fixture or ask the user to inspect the file locally. Public key files ending .pub are allowed.`);
  }
}
