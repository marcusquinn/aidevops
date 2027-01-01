// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

// Input policy for blood-browser-helper.mjs: value validators, URL and origin
// rules, output-path boundaries and the JIT opt-in rule. Pure, no I/O except
// filesystem checks for output paths.
import { existsSync, lstatSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, extname, isAbsolute, join, relative, resolve } from "node:path";

export const hostPlatform = `${process.platform}-${process.arch}`;
export const media = { screenshot: { ".png": "png", ".jpg": "jpeg", ".jpeg": "jpeg" }, pdf: { ".pdf": "pdf" } };

export function fail(message) {
  throw new Error(message);
}

export function choice(list, label) {
  return (value) => (list.includes(value) ? value : fail(`${label} must be one of: ${list.join(", ")}.`));
}

const inRange = (value, min, max) => value >= min && value <= max;

export function integer(min, max, label) {
  return (value) => {
    const number = /^\d{1,6}$/.test(value) ? Number(value) : Number.NaN;
    return inRange(number, min, max) ? String(number) : fail(`${label} must be an integer ${min}..${max}.`);
  };
}

export function text(label, max = 500) {
  const valid = (value) => value.length > 0 && value.length <= max && !/[\0-\x1f\x7f]/.test(value);
  return (value) => (valid(value) ? value : fail(`${label} needs a short single-line value.`));
}

export const selector = text("CSS selector");

export function viewport(value) {
  const [, width, height] = /^(\d{2,4})x(\d{2,5})$/.exec(value) ?? [];
  const ok = inRange(Number(width), 100, 4096) && inRange(Number(height), 100, 16384);
  return ok ? value : fail("--viewport must be WIDTHxHEIGHT within 100x100..4096x16384.");
}

const length = "\\d{1,3}(\\.\\d{1,2})?(pt|px|in|mm|cm)?";
const margins = new RegExp(`^${length}( ${length}){0,3}$`);

export function margin(value) {
  return margins.test(value) ? value : fail("--margin takes 1 to 4 CSS lengths.");
}

function parseJson(value) {
  try {
    return JSON.parse(value);
  } catch {
    return fail("--spec requires inline JSON, not a file or URL.");
  }
}

export function inlineSpec(value) {
  const spec = parseJson(value);
  const isObject = spec !== null && typeof spec === "object" && !Array.isArray(spec);
  if (!isObject || Object.keys(spec).length === 0) fail("--spec requires a non-empty JSON object.");
  return JSON.stringify(spec);
}

const isLoopback = (url) => ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname);
// HTTPS anywhere; plain HTTP only for a loopback host in a loopback job.
const allowedScheme = (url, local) => url.protocol === "https:" || (local && url.protocol === "http:" && isLoopback(url));

function parseUrl(input, message, credentialMessage) {
  if (!URL.canParse(input)) fail(message);
  const url = new URL(input);
  if (url.username || url.password) fail(credentialMessage);
  return url;
}

export function pageUrl(input) {
  const url = parseUrl(input, "Expected an absolute URL.", "Expected a URL without credentials.");
  const local = isLoopback(url);
  if (!allowedScheme(url, local)) fail("Expected HTTPS or loopback HTTP.");
  return { href: url.href, origin: url.origin, local };
}

export function extraOrigin(input, local) {
  const exact = "--allow-origin takes an exact origin: scheme, host and optional port only.";
  const url = parseUrl(input, "--allow-origin expects an origin such as https://cdn.example.", exact);
  if (url.origin !== input.replace(/\/$/, "")) fail(exact);
  if (!allowedScheme(url, local)) fail("--allow-origin must be HTTPS (or loopback HTTP for a loopback target).");
  return url.origin;
}

export function defaultTempDir() {
  return process.env.AIDEVOPS_TEMP_DIR || join(homedir(), ".aidevops", ".agent-workspace", "tmp");
}

function within(dir, realTarget) {
  if (!dir || !existsSync(dir)) return false;
  const rel = relative(realpathSync(dir), realTarget);
  return !rel.startsWith("..") && !isAbsolute(rel);
}

function occupied(path) {
  try {
    lstatSync(path);
    return true;
  } catch {
    return false;
  }
}

// Output files are written by the helper, never by the browser: the job streams
// to stdout and the helper creates a new file inside an allowed directory.
export function safeOutputPath(value, command, { cwd = process.cwd(), tempDir = defaultTempDir() } = {}) {
  const kinds = media[command] ?? {};
  const format = kinds[extname(value).toLowerCase()];
  if (!format) fail(`${command} output must end in ${Object.keys(kinds).join(", ")}.`);
  const target = resolve(cwd, value);
  if (!existsSync(dirname(target))) fail("Output directory does not exist.");
  const realParent = realpathSync(dirname(target));
  if (!within(cwd, realParent) && !within(tempDir, realParent)) fail("Output must be under the current directory or AIDEVOPS_TEMP_DIR.");
  if (occupied(target)) fail("Output already exists (files and links are never overwritten).");
  return { path: join(realParent, basename(target)), format };
}

export function checkJit({ jit, sandbox }, { env = process.env, platform = hostPlatform } = {}) {
  const disposableCi = platform === "linux-x64" && env.CI === "true";
  if (jit && !sandbox && !disposableCi) fail("--jit needs --sandbox docker, or a disposable Linux x86-64 CI host (CI=true).");
}
