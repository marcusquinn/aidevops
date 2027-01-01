// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

import {
  choice, extraOrigin, fail, inlineSpec, integer, margin, media, pageUrl, safeOutputPath, text, viewport,
} from "./blood-browser-validation.mjs";

export const hostPlatform = `${process.platform}-${process.arch}`;
export const pageCommands = ["text", "markdown", "html", "links", "extract", "metadata", "tables", "render", "screenshot", "pdf"];
const dataCommands = pageCommands.filter((command) => !["screenshot", "pdf"].includes(command));
export const MAX_URLS = 16;
export const MAX_JOBS = 8;
export const PAGE_TIMEOUT_MS = 30000;
export const blocks = ["image", "font", "style", "script", "media"];
export const waitUntil = ["settled", "load", "domcontentloaded", "networkidle0", "networkidle2"];
const renderOutputs = ["markdown", "html", "text"];

const selector = text("CSS selector");

const flag = (name) => (state) => state.flags.push(name);
const valued = (name, check) => (state, [value]) => state.flags.push(name, check(value));

// Allowlist: anything absent (cookies, headers, proxies, scripts, files, --insecure,
// --html, --actions, --urls-file, serve/cdp/mcp) is rejected.
const pageOptions = {
  "--wait-for": { arity: 1, repeat: true, apply: (s, [v]) => s.actions.push({ wait_for: selector(v) }) },
  "--click": { arity: 1, repeat: true, apply: (s, [v]) => s.actions.push({ click: selector(v) }) },
  "--fill": { arity: 2, repeat: true, apply: (s, [v, value]) => s.actions.push({ fill: selector(v), value: text("--fill value", 2000)(value) }) },
  "--spec": { arity: 1, on: ["extract"], apply: (s, [v]) => { s.spec = inlineSpec(v); } },
  "--wait-until": { arity: 1, apply: valued("--wait-until", choice(waitUntil, "--wait-until")) },
  "--settle-ms": { arity: 1, apply: valued("--settle-ms", integer(0, 30000, "--settle-ms")) },
  "--delay-ms": { arity: 1, apply: valued("--delay-ms", integer(0, 10000, "--delay-ms")) },
  "--viewport": { arity: 1, apply: valued("--viewport", viewport) },
  "--no-javascript": { arity: 0, apply: flag("--no-javascript") },
  "--block": { arity: 1, repeat: true, apply: (s, [v]) => v.split(",").forEach((b) => s.block.add(choice(blocks, "--block")(b))) },
  "--allow-origin": { arity: 1, repeat: true, apply: (s, [v]) => s.extraOrigins.push(v) },
  "--concurrency": { arity: 1, apply: (s, [v]) => { s.concurrency = Number(integer(1, MAX_JOBS, "--concurrency")(v)); } },
  "--main-only": { arity: 0, on: ["text", "markdown", "html", "render"], apply: flag("--main-only") },
  "--prefer-markdown": { arity: 0, on: ["markdown"], apply: flag("--prefer-markdown") },
  "--json": { arity: 0, on: dataCommands, apply: flag("--json") },
  "--timings": { arity: 0, on: dataCommands, apply: flag("--timings") },
  "--format": { arity: 1, on: ["tables", "screenshot"], apply: (s, [v]) => { s.format = v; } },
  "--outputs": { arity: 1, on: ["render"], apply: (s, [v]) => { s.outputs = v; } },
  "--output": { arity: 1, on: ["screenshot", "pdf"], apply: (s, [v]) => { s.output = v; } },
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

function parse(args, table, command) {
  const state = { urls: [], actions: [], flags: [], block: new Set(), extraOrigins: [], seen: new Set(), jit: false };
  const rest = [...args];
  while (rest.length) {
    const token = rest.shift();
    if (!token.startsWith("-")) {
      state.urls.push(token);
      continue;
    }
    const name = aliases[token] ?? token;
    const option = table[name];
    // Print only the option name: a rejected `--cookie=...` must not echo its value.
    if (!option || (option.on && !option.on.includes(command))) fail(`Unsupported option for ${command}: ${token.split("=")[0]}. See blood-browser help.`);
    if (!option.repeat && state.seen.has(name)) fail(`${name} may only appear once.`);
    state.seen.add(name);
    const values = rest.splice(0, option.arity);
    if (values.length < option.arity || values.some((value) => value.startsWith("--"))) fail(`Missing value for ${name}.`);
    option.apply(state, values);
  }
  return state;
}

export function checkJit({ jit, sandbox }, { env = process.env, platform = hostPlatform } = {}) {
  if (jit && !sandbox && !(platform === "linux-x64" && env.CI === "true")) {
    fail("--jit needs --sandbox docker, or a disposable Linux x86-64 CI host (CI=true).");
  }
}

function pageTargets(command, s, context) {
  if (!s.urls.length || s.urls.length > MAX_URLS) fail(`Expected 1 to ${MAX_URLS} URLs.`);
  if (media[command] && s.urls.length > 1) fail(`${command} takes one URL.`);
  checkJit(s, context);
  const pages = s.urls.map(pageUrl);
  const local = pages.every((page) => page.local);
  if (!local && pages.some((page) => page.local)) fail("Do not mix loopback and public URLs in one job.");
  if (s.sandbox && local) fail("--sandbox docker is for public HTTPS pages; run loopback test servers on the host.");
  const origins = [...new Set([...pages.map((page) => page.origin), ...s.extraOrigins.map((o) => extraOrigin(o, local))])];
  return { pages, local, origins };
}

function appendDataOptions(request, command, s) {
  if (command === "extract") request.push("--spec", s.spec ?? fail("extract requires --spec JSON."));
  if (command === "render") {
    const outputs = (s.outputs ?? fail("render requires --outputs, e.g. markdown,text.")).split(",");
    outputs.forEach(choice(renderOutputs, "--outputs"));
    request.push("--outputs", [...new Set(outputs)].join(","));
  }
  if (command === "tables" && s.format) request.push("--format", choice(["json", "csv"], "tables --format")(s.format));
}

function appendMediaOptions(request, command, s, context) {
  if (!media[command]) return null;
  const output = safeOutputPath(s.output ?? fail(`${command} requires -o FILE.`), command, context);
  if (command === "screenshot") {
    if (s.format && choice(["png", "jpeg"], "screenshot --format")(s.format) !== output.format) {
      fail("screenshot --format must match the output extension.");
    }
    request.push("--format", output.format);
  }
  request.push("-o", "-");
  return output;
}

export function buildPageRequest(command, args, context = {}) {
  if (!pageCommands.includes(command)) fail(`Unknown command: ${command}.`);
  const s = parse(args, pageOptions, command);
  const { pages, local, origins } = pageTargets(command, s, context);
  const request = [command, ...pages.map((page) => page.href), ...s.flags];
  if (s.block.size) request.push("--block", [...s.block].join(","));
  appendDataOptions(request, command, s);
  const output = appendMediaOptions(request, command, s, context);
  if (s.actions.length) request.push("--actions", JSON.stringify(s.actions));
  for (const origin of origins) request.push("--allow-origin", origin);
  if (!local) request.push("--block-private-networks");
  const concurrency = Math.min(s.concurrency ?? 4, pages.length);
  if (pages.length > 1) request.push("-j", String(concurrency));
  request.push("--timeout-ms", String(PAGE_TIMEOUT_MS));
  const waves = Math.ceil(pages.length / concurrency);
  return { args: request, sandbox: s.sandbox ?? null, jit: s.jit, output, timeout: waves * (PAGE_TIMEOUT_MS + 5000) + 5000 };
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
