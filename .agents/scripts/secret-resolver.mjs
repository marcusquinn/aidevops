// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
//
// Shared secret resolver for Node callers (GH#34892); shell twin: secret-resolver.sh.
// Lookup order: environment → credential files → gopass `aidevops/NAME`.
// Credential files are parsed as text (never executed). In tenant-loader mode
// the active tenant's credentials.sh wins, then the loader's own exports.
// Values are returned, never logged; gopass stderr is discarded.

import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const NAME_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
const TENANT_RE = /^[A-Za-z0-9][A-Za-z0-9_-]*$/;
const GOPASS_TIMEOUT_MS = 10_000;

function readText(file) {
  try {
    return existsSync(file) ? readFileSync(file, 'utf-8') : '';
  } catch {
    return '';
  }
}

function activeTenant(configDir, loaderText) {
  const marker = loaderText.match(/^(?:export\s+)?AIDEVOPS_ACTIVE_TENANT="?([A-Za-z0-9][A-Za-z0-9_-]*)"?\s*$/m)?.[1];
  if (marker) return marker;
  const fromFile = readText(join(configDir, 'active-tenant')).trim();
  return TENANT_RE.test(fromFile) ? fromFile : 'default';
}

function credentialTexts(home) {
  const configDir = join(home, '.config', 'aidevops');
  const loaderText = readText(join(configDir, 'credentials.sh'));
  if (!/^(?:export\s+)?AIDEVOPS_ACTIVE_TENANT=/m.test(loaderText)) return [loaderText];
  const tenant = activeTenant(configDir, loaderText);
  return [readText(join(configDir, 'tenants', tenant, 'credentials.sh')), loaderText];
}

// Parse `[export] NAME=value` (double-quoted, single-quoted or bare word) the
// way bash assigns it; last assignment wins. Unterminated quotes are skipped.
function parseAssignment(text, name) {
  const lineRe = new RegExp(`^[ \\t]*(?:export[ \\t]+)?${name}=(.*)$`, 'gm');
  let value = '';
  for (const match of text.matchAll(lineRe)) {
    const raw = match[1];
    let parsed;
    if (raw.startsWith('"')) {
      parsed = raw.match(/^"((?:[^"\\]|\\.)*)"/)?.[1]?.replace(/\\(["\\$`])/g, '$1');
    } else if (raw.startsWith("'")) {
      parsed = raw.match(/^'([^']*)'/)?.[1];
    } else {
      // A bare word ends at unescaped whitespace or `;`; `#` mid-word is literal.
      parsed = raw.match(/^((?:[^\s;\\]|\\.)*)/)?.[1]?.replace(/\\(.)/g, '$1');
    }
    if (parsed !== undefined) value = parsed;
  }
  return value;
}

export function credentialFileSecret(name, { home = homedir() } = {}) {
  if (!NAME_RE.test(name)) return '';
  for (const text of credentialTexts(home)) {
    const value = text ? parseAssignment(text, name) : '';
    if (value) return value;
  }
  return '';
}

function isV2RuntimePath(candidate, env, home) {
  if (!candidate) return false;
  const v2Root = (env.AIDEVOPS_OPENCODE_V2_ROOT || join(home, '.aidevops', 'runtimes', 'opencode-v2')).replace(/\/+$/, '');
  return (
    candidate === v2Root
    || candidate.startsWith(`${v2Root}/`)
    || candidate.endsWith('/runtimes/opencode-v2')
    || candidate.includes('/runtimes/opencode-v2/')
  );
}

function hasDivergentCallerXdg(env) {
  const norm = (value) => (typeof value === 'string' ? value.replace(/\/+$/, '') : '');
  const cfg = norm(env.XDG_CONFIG_HOME);
  const data = norm(env.XDG_DATA_HOME);
  const callerCfg = norm(env.AIDEVOPS_CALLER_XDG_CONFIG_HOME);
  const callerData = norm(env.AIDEVOPS_CALLER_XDG_DATA_HOME);
  return (
    (Boolean(cfg) && callerCfg.startsWith('/') && cfg !== callerCfg)
    || (Boolean(data) && callerData.startsWith('/') && data !== callerData)
  );
}

function v2GopassFallbackEnv(env, home) {
  // #aidevops:trust-boundary: never escape pure/sandboxed/private isolation or override explicit GOPASS_HOMEDIR.
  if (
    env.OPENCODE_PURE === '1'
    || env.AIDEVOPS_SANDBOXED === 'true'
    || env.AIDEVOPS_PRIVATE_WORKLOAD === '1'
    || env.GOPASS_HOMEDIR
  ) return null;
  if (
    !isV2RuntimePath(env.XDG_CONFIG_HOME, env, home)
    && !isV2RuntimePath(env.XDG_DATA_HOME, env, home)
    && !hasDivergentCallerXdg(env)
  ) return null;
  const defaultCfg = join(home, '.config');
  const defaultData = join(home, '.local', 'share');
  let callerCfg = env.AIDEVOPS_CALLER_XDG_CONFIG_HOME || defaultCfg;
  let callerData = env.AIDEVOPS_CALLER_XDG_DATA_HOME || defaultData;
  if (isV2RuntimePath(callerCfg, env, home)) callerCfg = defaultCfg;
  if (isV2RuntimePath(callerData, env, home)) callerData = defaultData;
  const fallback = { ...env, XDG_CONFIG_HOME: callerCfg, XDG_DATA_HOME: callerData };
  if (callerCfg.replace(/\/+$/, '') === defaultCfg && callerData.replace(/\/+$/, '') === defaultData) {
    fallback.GOPASS_HOMEDIR = home;
  }
  return fallback;
}

export function gopassSecret(name, { env = process.env, home = homedir(), timeoutMs = GOPASS_TIMEOUT_MS } = {}) {
  if (!NAME_RE.test(name)) return '';
  const run = (runEnv) => execFileSync('gopass', ['show', '-o', `aidevops/${name}`], {
    encoding: 'utf-8',
    stdio: ['ignore', 'pipe', 'ignore'],
    timeout: timeoutMs,
    env: runEnv,
  }).replace(/\r?\n$/, '');
  try {
    return run(env);
  } catch {
    const fallbackEnv = v2GopassFallbackEnv(env, home);
    if (!fallbackEnv) return '';
    try {
      return run(fallbackEnv);
    } catch {
      return '';
    }
  }
}

export function resolveSecret(name, { env = process.env, home = homedir(), timeoutMs } = {}) {
  if (!NAME_RE.test(name)) return '';
  return env[name] || credentialFileSecret(name, { home }) || gopassSecret(name, { env, home, timeoutMs });
}
