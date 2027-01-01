// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

// Argument allowlists for blood-browser-helper.mjs. Turns user arguments into
// an upstream argv, a Playwright launch config or utility options. Anything not
// listed here (cookies, headers, proxies, scripts, files, --insecure, --html,
// --actions, --urls-file, serve/cdp/mcp) is rejected.
import { homedir } from "node:os";
import { join } from "node:path";
import {
  checkJit, choice, extraOrigin, fail, hostPlatform, inlineSpec, integer, margin, media, pageUrl,
  safeOutputPath, selector, text, viewport,
} from "./blood-browser-policy.mjs";

export const version = "0.1.14";
export const pkg = "@context-dot-dev/blood-browser";
export const root = join(homedir(), ".aidevops", "blood-browser", version);
export const pageCommands = ["text", "markdown", "html", "links", "extract", "metadata", "tables", "render", "screenshot", "pdf"];
const dataCommands = pageCommands.filter((command) => !media[command]);
export const MAX_URLS = 16;
export const MAX_JOBS = 8;
export const PAGE_TIMEOUT_MS = 30000;
export const blocks = ["image", "font", "style", "script", "media"];
export const waitUntil = ["settled", "load", "domcontentloaded", "networkidle0", "networkidle2"];
const renderOutputs = ["markdown", "html", "text"];

const flag = (name) => (state) => state.flags.push(name);
const valued = (name, check) => (state, [value]) => state.flags.push(name, check(value));
const store = (key) => (state, [value]) => { state[key] = value; };
const addBlocks = (state, [value]) => value.split(",").forEach((entry) => state.block.add(choice(blocks, "--block")(entry)));
const fill = (state, [target, value]) => state.actions.push({ fill: selector(target), value: text("--fill value", 2000)(value) });

const pageOptions = {
  "--wait-for": { arity: 1, repeat: true, apply: (s, [v]) => s.actions.push({ wait_for: selector(v) }) },
  "--click": { arity: 1, repeat: true, apply: (s, [v]) => s.actions.push({ click: selector(v) }) },
  "--fill": { arity: 2, repeat: true, apply: fill },
  "--spec": { arity: 1, on: ["extract"], apply: (s, [v]) => { s.spec = inlineSpec(v); } },
  "--wait-until": { arity: 1, apply: valued("--wait-until", choice(waitUntil, "--wait-until")) },
  "--settle-ms": { arity: 1, apply: valued("--settle-ms", integer(0, 30000, "--settle-ms")) },
  "--delay-ms": { arity: 1, apply: valued("--delay-ms", integer(0, 10000, "--delay-ms")) },
  "--viewport": { arity: 1, apply: valued("--viewport", viewport) },
  "--no-javascript": { arity: 0, apply: flag("--no-javascript") },
  "--block": { arity: 1, repeat: true, apply: addBlocks },
  "--allow-origin": { arity: 1, repeat: true, apply: (s, [v]) => s.extraOrigins.push(v) },
  "--concurrency": { arity: 1, apply: (s, [v]) => { s.concurrency = Number(integer(1, MAX_JOBS, "--concurrency")(v)); } },
  "--main-only": { arity: 0, on: ["text", "markdown", "html", "render"], apply: flag("--main-only") },
  "--prefer-markdown": { arity: 0, on: ["markdown"], apply: flag("--prefer-markdown") },
  "--json": { arity: 0, on: dataCommands, apply: flag("--json") },
  "--timings": { arity: 0, on: dataCommands, apply: flag("--timings") },
  "--format": { arity: 1, on: ["tables", "screenshot"], apply: store("format") },
  "--outputs": { arity: 1, on: ["render"], apply: store("outputs") },
  "--output": { arity: 1, on: ["screenshot", "pdf"], apply: store("output") },
  "--full-page": { arity: 0, on: ["screenshot"], apply: flag("--full-page") },
  "--selector": { arity: 1, on: ["screenshot"], apply: valued("--selector", selector) },
  "--paper": { arity: 1, on: ["pdf"], apply: valued("--paper", choice(["letter", "legal", "A4", "A3"], "--paper")) },
  "--margin": { arity: 1, on: ["pdf"], apply: valued("--margin", margin) },
  "--landscape": { arity: 0, on: ["pdf"], apply: flag("--landscape") },
  "--print-background": { arity: 0, on: ["pdf"], apply: flag("--print-background") },
  "--tagged-pdf": { arity: 0, on: ["pdf"], apply: flag("--tagged-pdf") },
  "--sandbox": { arity: 1, apply: (s, [v]) => { s.sandbox = choice(["docker"], "--sandbox")(v); } },
  "--jit": { arity: 0, apply: (s) => { s.jit = true; } },
};
const aliases = { "-j": "--concurrency", "-o": "--output", "--no-js": "--no-javascript" };

function lookup(table, token, command) {
  const name = aliases[token] ?? token;
  const option = table[name];
  const applies = option && (!option.on || option.on.includes(command));
  // Print only the option name: a rejected `--cookie=...` must not echo its value.
  if (!applies) fail(`Unsupported option for ${command}: ${token.split("=")[0]}. See blood-browser help.`);
  return { name, option };
}

function applyOption(state, rest, table, token, command) {
  const { name, option } = lookup(table, token, command);
  if (!option.repeat && state.seen.has(name)) fail(`${name} may only appear once.`);
  state.seen.add(name);
  const values = rest.splice(0, option.arity);
  const complete = values.length === option.arity && !values.some((value) => value.startsWith("--"));
  if (!complete) fail(`Missing value for ${name}.`);
  option.apply(state, values);
}

function parse(args, table, command) {
  const state = { urls: [], actions: [], flags: [], block: new Set(), extraOrigins: [], seen: new Set(), jit: false };
  const rest = [...args];
  while (rest.length) {
    const token = rest.shift();
    if (token.startsWith("-")) applyOption(state, rest, table, token, command);
    else state.urls.push(token);
  }
  return state;
}

function resolvePages(command, state) {
  const count = state.urls.length;
  if (count < 1 || count > MAX_URLS) fail(`Expected 1 to ${MAX_URLS} URLs.`);
  if (media[command] && count > 1) fail(`${command} takes one URL.`);
  const pages = state.urls.map(pageUrl);
  const local = pages.every((page) => page.local);
  if (!local && pages.some((page) => page.local)) fail("Do not mix loopback and public URLs in one job.");
  if (state.sandbox && local) fail("--sandbox docker is for public HTTPS pages; run loopback test servers on the host.");
  return { pages, local };
}

function renderArgs(outputs) {
  const list = (outputs ?? fail("render requires --outputs, e.g. markdown,text.")).split(",");
  list.forEach(choice(renderOutputs, "--outputs"));
  return ["--outputs", [...new Set(list)].join(",")];
}

const commandArgs = {
  extract: (s) => ["--spec", s.spec ?? fail("extract requires --spec JSON.")],
  render: (s) => renderArgs(s.outputs),
  tables: (s) => (s.format ? ["--format", choice(["json", "csv"], "tables --format")(s.format)] : []),
};

function screenshotFormat(requested, output) {
  const matches = !requested || choice(["png", "jpeg"], "screenshot --format")(requested) === output.format;
  if (!matches) fail("screenshot --format must match the output extension.");
  return ["--format", output.format];
}

// Media jobs stream to stdout; the helper writes the file after a signature check.
function mediaRequest(command, state, context) {
  if (!media[command]) return { output: null, args: [] };
  const output = safeOutputPath(state.output ?? fail(`${command} requires -o FILE.`), command, context);
  const format = command === "screenshot" ? screenshotFormat(state.format, output) : [];
  return { output, args: [...format, "-o", "-"] };
}

function pageAccess(state, pages, local) {
  const extras = state.extraOrigins.map((origin) => extraOrigin(origin, local));
  const origins = [...new Set([...pages.map((page) => page.origin), ...extras])];
  const args = origins.flatMap((origin) => ["--allow-origin", origin]);
  return local ? args : [...args, "--block-private-networks"];
}

function batchArgs(state, count) {
  const concurrency = Math.min(state.concurrency ?? 4, count);
  const args = count > 1 ? ["-j", String(concurrency)] : [];
  const waves = Math.ceil(count / concurrency);
  return { args: [...args, "--timeout-ms", String(PAGE_TIMEOUT_MS)], timeout: waves * (PAGE_TIMEOUT_MS + 5000) + 5000 };
}

export function buildPageRequest(command, args, context = {}) {
  if (!pageCommands.includes(command)) fail(`Unknown command: ${command}.`);
  const s = parse(args, pageOptions, command);
  checkJit(s, context);
  const { pages, local } = resolvePages(command, s);
  const blockArgs = s.block.size ? ["--block", [...s.block].join(",")] : [];
  const specific = commandArgs[command]?.(s) ?? [];
  const mediaPart = mediaRequest(command, s, context);
  const actions = s.actions.length ? ["--actions", JSON.stringify(s.actions)] : [];
  const batch = batchArgs(s, pages.length);
  const request = [command, ...pages.map((page) => page.href), ...s.flags, ...blockArgs, ...specific,
    ...mediaPart.args, ...actions, ...pageAccess(s, pages, local), ...batch.args];
  return { args: request, sandbox: s.sandbox ?? null, jit: s.jit, output: mediaPart.output, timeout: batch.timeout };
}

const utilityOptions = {
  "--sandbox": pageOptions["--sandbox"],
  "--jit": pageOptions["--jit"],
  "--json": { arity: 0, apply: (s) => { s.json = true; } },
  "--disable-frame-rate-limit": { arity: 0, apply: flag("--disable-frame-rate-limit") },
  "--process-per-page": { arity: 0, apply: flag("--process-per-page") },
  "--settle-ms": { arity: 1, apply: (s, [v]) => s.flags.push(`--settle-ms=${integer(0, 30000, "--settle-ms")(v)}`) },
};
// 0.1.14 accepts --page-memory-mb only with `serve --cdp` (a listener), so the
// pipe launch path deliberately omits it.
const utilities = {
  status: ["--sandbox"], setup: ["--sandbox"], doctor: ["--sandbox"], smoke: ["--sandbox", "--jit"], reference: [],
  path: ["--json", "--jit", "--disable-frame-rate-limit", "--process-per-page", "--settle-ms"],
};

export function parseUtility(command, args, context = {}) {
  const allowed = utilities[command] ?? fail("Unsupported command. See aidevops blood-browser help.");
  const table = Object.fromEntries(allowed.map((name) => [name, utilityOptions[name]]));
  const state = parse(args, table, command);
  if (state.urls.length) fail(`${command} takes no URL.`);
  checkJit(state, context);
  return state;
}

export function binaryPath() {
  return join(root, "node_modules", `${pkg}-${hostPlatform}`, "bin", "blood-browser");
}

// Environment for every browser process: no inherited credentials, profile
// paths, proxy settings, Node preload flags or update preferences.
export function jobEnv(jit) {
  return { BLOOD_BROWSER_NO_UPDATE_NOTIFIER: "1", ...(jit ? {} : { BLOOD_JS_JIT: "0" }) };
}

// Playwright `chromium.launch({ executablePath, args, env })` starts its own
// pipe-connected process with a throwaway profile. Never add DevTools ports,
// user-data-dir or connectOverCDP to a shared listener.
export function launchConfig(state, executablePath = binaryPath()) {
  return { executablePath, args: state.flags, env: jobEnv(state.jit) };
}
