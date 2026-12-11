// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// CLI parsing, URL validation, and candidate CSS resolution for playwright-css-trial.mjs.

import { readFileSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';

const ALLOWED_PROTOCOLS = new Set(['http:', 'https:', 'file:']);

export function printUsage() {
  console.log(`Usage: node playwright-css-trial.mjs [options] <url> [url ...]

Options:
  --width <px>            Viewport width in pixels (default: 1440)
  --height <px>           Viewport height in pixels (default: 900)
  --rules <comma-list>    Required axe rule IDs (e.g. color-contrast,target-size)
  --css <snippet|file>    Required candidate CSS snippet or path to a .css file
  --probe <selector>      CSS selector to inspect box and computed styles
  --shot <selector>       CSS selector to capture before/after PNGs and diff
  --out <dir>             Output directory for before/after PNG screenshots
  --delay <seconds>       Delay between URLs in seconds (default: 2)
  --timeout <ms>          Navigation timeout in milliseconds (default: 30000)
  --urls-file <file>      File with one URL per line (# comments allowed)
  --json                  Emit structured JSON output
  --help, -h              Show this help`);
}

function parsePositiveInt(raw, flagName) {
  const value = Number.parseInt(String(raw ?? ''), 10);
  if (!Number.isFinite(value) || value <= 0 || String(value) !== String(raw).trim()) {
    throw new Error(`${flagName} must be a positive integer`);
  }
  return value;
}

function parseNonNegativeNumber(raw, flagName) {
  const value = Number(raw);
  if (!Number.isFinite(value) || value < 0) {
    throw new Error(`${flagName} must be a non-negative number`);
  }
  return value;
}

function loadUrlsFile(filePath) {
  return readFileSync(filePath, 'utf8')
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !line.startsWith('#'));
}

function resolveCandidateCss(rawCss) {
  if (!rawCss || !rawCss.trim()) throw new Error('--css is required');
  let stats = null;
  try {
    stats = statSync(rawCss);
  } catch {
    stats = null;
  }
  if (stats?.isFile()) {
    return { source: 'file', path: resolve(rawCss), content: readFileSync(rawCss, 'utf8') };
  }
  if (/\.css$/i.test(rawCss.trim()) && !rawCss.includes('{')) {
    throw new Error(`CSS file not found: ${rawCss}`);
  }
  return { source: 'inline', path: null, content: rawCss };
}

function validateUrl(rawUrl) {
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    throw new Error(`Invalid URL: ${rawUrl}`);
  }
  if (!ALLOWED_PROTOCOLS.has(parsed.protocol)) {
    throw new Error(`Unsupported URL scheme (${parsed.protocol}): ${rawUrl}`);
  }
  return parsed.href;
}

function defaultOutDir() {
  const now = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  const stamp =
    `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}_` +
    `${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
  return join(homedir(), '.aidevops', 'reports', 'accessibility-audit', `css-trial_${stamp}`);
}

const VALUE_SETTERS = {
  '--width': (o, v) => { o.width = parsePositiveInt(v, '--width'); },
  '--height': (o, v) => { o.height = parsePositiveInt(v, '--height'); },
  '--rules': (o, v) => { o.rulesRaw = v; },
  '--css': (o, v) => { o.cssRaw = v; },
  '--probe': (o, v) => { o.probe = v; },
  '--shot': (o, v) => { o.shot = v; },
  '--out': (o, v) => { o.outDir = v; },
  '--delay': (o, v) => { o.delaySeconds = parseNonNegativeNumber(v, '--delay'); },
  '--timeout': (o, v) => { o.timeout = parsePositiveInt(v, '--timeout'); },
  '--urls-file': (o, v) => { o.urlsFile = v; },
};

const KNOWN_FLAGS = new Set([...Object.keys(VALUE_SETTERS), '--json', '--help', '-h']);

function applyFlagOption(options, args, index) {
  const flag = args[index];
  if (Object.hasOwn(VALUE_SETTERS, flag)) {
    const next = args[index + 1];
    if (next === undefined || KNOWN_FLAGS.has(next)) throw new Error(`${flag} requires a value`);
    VALUE_SETTERS[flag](options, next);
    return 1;
  }
  if (flag === '--json') { options.json = true; return 0; }
  if (flag === '--help' || flag === '-h') { options.help = true; return 0; }
  throw new Error(`Unknown option: ${flag}`);
}

export function parseArgs(argv) {
  const options = {
    width: 1440,
    height: 900,
    rulesRaw: '',
    cssRaw: '',
    probe: null,
    shot: null,
    outDir: null,
    delaySeconds: 2,
    timeout: 30000,
    urlsFile: null,
    json: false,
    help: false,
    urls: [],
  };

  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    if (token === '--') {
      options.urls.push(...argv.slice(i + 1));
      break;
    }
    if (token.startsWith('-')) {
      i += applyFlagOption(options, argv, i);
    } else {
      options.urls.push(token);
    }
  }

  if (options.help) return options;

  const rules = options.rulesRaw.split(',').map((r) => r.trim()).filter(Boolean);
  if (rules.length === 0) throw new Error('--rules is required (comma-separated axe rule IDs)');

  const css = resolveCandidateCss(options.cssRaw);
  const allUrls = [
    ...(options.urlsFile ? loadUrlsFile(options.urlsFile) : []),
    ...options.urls,
  ].map(validateUrl);
  if (allUrls.length === 0) throw new Error('At least one URL (or --urls-file) is required');

  return {
    ...options,
    rules,
    css,
    outDir: options.outDir ? resolve(options.outDir) : defaultOutDir(),
    urls: allUrls,
  };
}
