// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

import { existsSync, lstatSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, extname, isAbsolute, join, relative, resolve, sep } from "node:path";

export const media = { screenshot: { ".png": "png", ".jpg": "jpeg", ".jpeg": "jpeg" }, pdf: { ".pdf": "pdf" } };

export function fail(message) {
  throw new Error(message);
}

export function choice(list, label) {
  return (value) => (list.includes(value) ? value : fail(`${label} must be one of: ${list.join(", ")}.`));
}

export function integer(min, max, label) {
  return (value) => {
    const number = /^\d{1,6}$/.test(value) ? Number(value) : Number.NaN;
    return number >= min && number <= max ? String(number) : fail(`${label} must be an integer ${min}..${max}.`);
  };
}

export function text(label, max = 500) {
  return (value) => (value && value.length <= max && !/[\0-\x1f\x7f]/.test(value) ? value : fail(`${label} needs a short single-line value.`));
}

export function viewport(value) {
  const match = /^(\d{2,4})x(\d{2,5})$/.exec(value);
  const width = Number(match?.[1]);
  const height = Number(match?.[2]);
  const validWidth = width >= 100 && width <= 4096;
  const validHeight = height >= 100 && height <= 16384;
  if (!validWidth || !validHeight) {
    fail("--viewport must be WIDTHxHEIGHT within 100x100..4096x16384.");
  }
  return value;
}

export function margin(value) {
  const length = "\\d{1,3}(\\.\\d{1,2})?(pt|px|in|mm|cm)?";
  return new RegExp(`^${length}( ${length}){0,3}$`).test(value) ? value : fail("--margin takes 1 to 4 CSS lengths.");
}

export function inlineSpec(value) {
  let spec;
  try {
    spec = JSON.parse(value);
  } catch {
    fail("--spec requires inline JSON, not a file or URL.");
  }
  if (!spec || typeof spec !== "object" || Array.isArray(spec) || !Object.keys(spec).length) {
    fail("--spec requires a non-empty JSON object.");
  }
  return JSON.stringify(spec);
}

const isLoopback = (url) => ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname);

export function pageUrl(input) {
  if (!URL.canParse(input)) fail("Expected an absolute URL.");
  const url = new URL(input);
  if (url.username || url.password) fail("Expected a URL without credentials.");
  const local = isLoopback(url);
  if (url.protocol !== "https:" && !(local && url.protocol === "http:")) fail("Expected HTTPS or loopback HTTP.");
  return { href: url.href, origin: url.origin, local };
}

export function extraOrigin(input, local) {
  if (!URL.canParse(input)) fail("--allow-origin expects an origin such as https://cdn.example.");
  const url = new URL(input);
  if (url.username || url.password || url.origin !== input.replace(/\/$/, "")) {
    fail("--allow-origin takes an exact origin: scheme, host and optional port only.");
  }
  if (url.protocol !== "https:" && !(local && isLoopback(url) && url.protocol === "http:")) {
    fail("--allow-origin must be HTTPS (or loopback HTTP for a loopback target).");
  }
  return url.origin;
}

// Output files are written by this helper, never by the browser: the job streams
// to stdout and the helper creates a new file inside an allowed directory.
export function safeOutputPath(value, command, { cwd = process.cwd(), tempDir = defaultTempDir() } = {}) {
  const kinds = media[command];
  const format = kinds?.[extname(value).toLowerCase()];
  if (!format) fail(`${command} output must end in ${Object.keys(kinds ?? {}).join(", ")}.`);
  const target = resolve(cwd, value);
  const parent = dirname(target);
  if (!existsSync(parent)) fail("Output directory does not exist.");
  const realParent = realpathSync(parent);
  const inside = [cwd, tempDir].filter((dir) => dir && existsSync(dir)).some((dir) => {
    const rel = relative(realpathSync(dir), realParent);
    return rel !== ".." && !rel.startsWith(`..${sep}`) && !isAbsolute(rel);
  });
  if (!inside) fail("Output must be under the current directory or AIDEVOPS_TEMP_DIR.");
  let exists = true;
  try {
    lstatSync(target);
  } catch {
    exists = false;
  }
  if (exists) fail("Output already exists (files and links are never overwritten).");
  return { path: join(realParent, basename(target)), format };
}

function defaultTempDir() {
  return process.env.AIDEVOPS_TEMP_DIR || join(homedir(), ".aidevops", ".agent-workspace", "tmp");
}
