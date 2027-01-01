#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

// Opt-in, one-shot jobs only. Never attach to a profile or start a listener.
// Playwright use goes through `path --json`: Playwright owns an ephemeral
// profile and its pipe transport; this helper never opens a DevTools port.
import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, extname, isAbsolute, join, relative, resolve } from "node:path";
import { isDirectEntrypoint } from "./entrypoint-guard.mjs";

export const version = "0.1.14";
const pkg = "@context-dot-dev/blood-browser";
// Multi-arch index digest for ghcr.io/context-dot-dev/blood-browser:0.1.14.
export const image = "ghcr.io/context-dot-dev/blood-browser@sha256:12343a44e5bd7d149901e3797134084972164f31de98d83e900031ed81216e79";
const root = join(homedir(), ".aidevops", "blood-browser", version);
const launcher = join(root, "node_modules", pkg, "launcher.cjs");
const hostPlatform = `${process.platform}-${process.arch}`;
const supported = ["darwin-arm64", "linux-x64", "linux-arm64"];

export const pageCommands = ["text", "markdown", "html", "links", "extract", "metadata", "tables", "render", "screenshot", "pdf"];
const dataCommands = pageCommands.filter((command) => !["screenshot", "pdf"].includes(command));
const MAX_URLS = 16;
const MAX_JOBS = 8;
const PAGE_TIMEOUT_MS = 30000;
const blocks = ["image", "font", "style", "script", "media"];
const waitUntil = ["settled", "load", "domcontentloaded", "networkidle0", "networkidle2"];
const renderOutputs = ["markdown", "html", "text"];
const media = { screenshot: { ".png": "png", ".jpg": "jpeg", ".jpeg": "jpeg" }, pdf: { ".pdf": "pdf" } };
const magic = { png: [0x89, 0x50, 0x4e, 0x47], jpeg: [0xff, 0xd8, 0xff], pdf: [0x25, 0x50, 0x44, 0x46] };

// Hardening every sandbox run must carry; assertHardened re-checks the final argv.
export const sandboxFlags = [
  "--rm", "--pull=never", "--read-only", "--tmpfs", "/tmp:rw,noexec,nosuid,size=64m",
  "--cap-drop=ALL", "--security-opt=no-new-privileges", "--memory=512m", "--memory-swap=512m",
  "--pids-limit=256", "--user=65534:65534", "--network=bridge",
];
const sandboxEnv = ["BLOOD_BROWSER_NO_UPDATE_NOTIFIER=1", "BLOOD_JS_JIT=0"];
// Docker client settings only: they reach the docker CLI, never the container.
const dockerClientVars = ["PATH", "HOME", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG",
  "DOCKER_CERT_PATH", "DOCKER_TLS_VERIFY", "XDG_RUNTIME_DIR"];

const help = `Usage: aidevops blood-browser [status|setup|smoke|doctor] [--sandbox docker]
       aidevops blood-browser reference | path [--json] [launch options]
       aidevops blood-browser COMMAND URL... [options]

Experimental. Host runs: trusted, non-sensitive test pages only (not a sandbox).
Untrusted public pages: add --sandbox docker (pinned image, read-only, no
capabilities, no mounts, no host environment, private networks blocked).
setup [--sandbox docker] installs ${pkg}@${version} privately or pulls the
pinned image. No command installs implicitly; missing runtimes fail closed.
smoke checks a synthetic page offline. doctor checks host readiness.
reference prints upstream error codes as JSON.

Commands: text markdown html links metadata extract tables render screenshot pdf
Use HTTPS or loopback HTTP (host only). Only page origins are allowed unless
--allow-origin adds an exact trusted origin. Up to ${MAX_URLS} URLs give ordered JSON Lines.

Actions, applied in order before reading the page:
  --wait-for CSS | --fill CSS VALUE | --click CSS
Page options:
  --wait-until ${waitUntil.join("|")}
  --settle-ms 0..30000   --delay-ms 0..10000   --viewport WxH   --no-javascript
  --block ${blocks.join("|")} (repeatable or comma list)
  --allow-origin https://origin (repeatable)   -j, --concurrency 1..${MAX_JOBS}
  --main-only (text/markdown/html/render)   --prefer-markdown (markdown)
  --json, --timings (not screenshot/pdf)      --jit (see below)
Command options:
  extract     --spec JSON (inline, required)
  tables      --format json|csv
  render      --outputs markdown,html,text (required; one visit)
  screenshot  -o FILE.png|.jpg (required) --full-page --selector CSS --format png|jpeg
  pdf         -o FILE.pdf (required) --paper letter|legal|A4|A3 --margin CSS
              --landscape --print-background --tagged-pdf
  -o must be a new file under the current directory or AIDEVOPS_TEMP_DIR.
path prints the pinned executable for disposable Playwright launches; --json adds
args and env. Launch options: --disable-frame-rate-limit --settle-ms 0..30000
--process-per-page --jit. Playwright's own pipe transport is used; no port opens.
--jit enables native JavaScript JIT (Linux x86-64) only with --sandbox docker
or on a disposable CI host (CI=true); otherwise JIT stays off.`;

function fail(message) {
  throw new Error(message);
}

function choice(list, label) {
  return (value) => (list.includes(value) ? value : fail(`${label} must be one of: ${list.join(", ")}.`));
}

function integer(min, max, label) {
  return (value) => {
    const number = /^\d{1,6}$/.test(value) ? Number(value) : Number.NaN;
    return number >= min && number <= max ? String(number) : fail(`${label} must be an integer ${min}..${max}.`);
  };
}

function text(label, max = 500) {
  return (value) => (value && value.length <= max && !/[\0-\x1f\x7f]/.test(value) ? value : fail(`${label} needs a short single-line value.`));
}

const selector = text("CSS selector");

function viewport(value) {
  const match = /^(\d{2,4})x(\d{2,5})$/.exec(value);
  if (!match || +match[1] < 100 || +match[1] > 4096 || +match[2] < 100 || +match[2] > 16384) {
    fail("--viewport must be WIDTHxHEIGHT within 100x100..4096x16384.");
  }
  return value;
}

function margin(value) {
  const length = "\\d{1,3}(\\.\\d{1,2})?(pt|px|in|mm|cm)?";
  return new RegExp(`^${length}( ${length}){0,3}$`).test(value) ? value : fail("--margin takes 1 to 4 CSS lengths.");
}

function inlineSpec(value) {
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

function extraOrigin(input, local) {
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
    return rel === "" || (!rel.startsWith("..") && !isAbsolute(rel));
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

export function buildPageRequest(command, args, context = {}) {
  if (!pageCommands.includes(command)) fail(`Unknown command: ${command}.`);
  const s = parse(args, pageOptions, command);
  if (!s.urls.length || s.urls.length > MAX_URLS) fail(`Expected 1 to ${MAX_URLS} URLs.`);
  if (media[command] && s.urls.length > 1) fail(`${command} takes one URL.`);
  checkJit(s, context);
  const pages = s.urls.map(pageUrl);
  const local = pages.every((page) => page.local);
  if (!local && pages.some((page) => page.local)) fail("Do not mix loopback and public URLs in one job.");
  if (s.sandbox && local) fail("--sandbox docker is for public HTTPS pages; run loopback test servers on the host.");
  const origins = [...new Set([...pages.map((page) => page.origin), ...s.extraOrigins.map((o) => extraOrigin(o, local))])];
  const request = [command, ...pages.map((page) => page.href), ...s.flags];
  if (s.block.size) request.push("--block", [...s.block].join(","));
  if (command === "extract") request.push("--spec", s.spec ?? fail("extract requires --spec JSON."));
  if (command === "render") {
    const outputs = (s.outputs ?? fail("render requires --outputs, e.g. markdown,text.")).split(",");
    outputs.forEach(choice(renderOutputs, "--outputs"));
    request.push("--outputs", [...new Set(outputs)].join(","));
  }
  if (command === "tables" && s.format) request.push("--format", choice(["json", "csv"], "tables --format")(s.format));
  let output = null;
  if (media[command]) {
    output = safeOutputPath(s.output ?? fail(`${command} requires -o FILE.`), command, context);
    if (command === "screenshot") {
      if (s.format && choice(["png", "jpeg"], "screenshot --format")(s.format) !== output.format) {
        fail("screenshot --format must match the output extension.");
      }
      request.push("--format", output.format);
    }
    request.push("-o", "-");
  }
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

// Playwright `chromium.launch({ executablePath, args, env })` starts its own
// pipe-connected process with a throwaway profile. Never add DevTools ports,
// user-data-dir or connectOverCDP to a shared listener.
export function launchConfig(state, executablePath = binaryPath()) {
  return {
    executablePath,
    args: state.flags,
    env: { BLOOD_BROWSER_NO_UPDATE_NOTIFIER: "1", ...(state.jit ? {} : { BLOOD_JS_JIT: "0" }) },
  };
}

function binaryPath() {
  return join(root, "node_modules", `${pkg}-${hostPlatform}`, "bin", "blood-browser");
}

export function dockerRunArgs(bloodArgs, { jit = false, name } = {}) {
  const env = sandboxEnv.filter((entry) => !(jit && entry.startsWith("BLOOD_JS_JIT=")));
  return ["run", ...sandboxFlags, "--name", name, ...env.flatMap((entry) => ["--env", entry]), image, ...bloodArgs];
}

// Fail closed if the docker argv ever loses hardening or gains host access.
export function assertHardened(argv) {
  const at = argv.indexOf(image);
  if (argv[0] !== "run" || at < 0) fail("Sandbox must run the pinned image.");
  const options = argv.slice(1, at);
  for (let index = 0; index < sandboxFlags.length; index++) {
    if (options[index] !== sandboxFlags[index]) fail("Sandbox hardening flags are missing or reordered.");
  }
  const extra = options.slice(sandboxFlags.length);
  for (let index = 0; index < extra.length; index += 2) {
    const [key, value] = [extra[index], extra[index + 1]];
    const ok = (key === "--name" && /^aidevops-blood-[0-9a-f]{12}$/.test(value ?? ""))
      || (key === "--env" && sandboxEnv.includes(value));
    if (!ok) fail("Sandbox arguments may only add a generated name and allowlisted environment.");
  }
  return true;
}

function dockerClientEnv() {
  return Object.fromEntries(dockerClientVars.filter((key) => process.env[key]).map((key) => [key, process.env[key]]));
}

function docker(args, options = {}) {
  const result = spawnSync("docker", args, { env: dockerClientEnv(), encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 30000, ...options });
  if (result.error?.code === "ENOENT") fail("Docker is not available; --sandbox docker fails closed. Use a host with Docker.");
  return result;
}

function runJob(args, { sandbox = null, jit = false, timeout = PAGE_TIMEOUT_MS + 5000, binary = false } = {}) {
  const common = {
    timeout, killSignal: "SIGKILL", maxBuffer: 64 * 1024 * 1024, stdio: ["ignore", "pipe", "inherit"],
    ...(binary ? {} : { encoding: "utf8" }),
  };
  if (!sandbox) {
    // The launcher checks its platform package version. Do not inherit credentials,
    // profile paths, proxy settings, Node preload flags or update preferences.
    const env = { BLOOD_BROWSER_NO_UPDATE_NOTIFIER: "1", ...(jit ? {} : { BLOOD_JS_JIT: "0" }) };
    const result = spawnSync(process.execPath, [launcher, ...args], { cwd: root, env, ...common });
    if (result.error) fail(`Browser job failed: ${result.error.code}`);
    return result;
  }
  const name = `aidevops-blood-${randomBytes(6).toString("hex")}`;
  const argv = dockerRunArgs(args, { jit, name });
  assertHardened(argv);
  const result = spawnSync("docker", argv, { env: dockerClientEnv(), ...common });
  if (result.error || result.signal) {
    docker(["rm", "-f", name]);
    fail(`Sandboxed browser job failed: ${result.error?.code ?? result.signal}`);
  }
  return result;
}

function ensureReady(sandbox) {
  if (sandbox) {
    if (docker(["image", "inspect", "--format", "{{.Id}}", image]).status !== 0) {
      fail(`Pinned sandbox image missing. Run: aidevops blood-browser setup --sandbox docker`);
    }
    return;
  }
  if (!supported.includes(hostPlatform)) {
    fail("Use Apple silicon macOS or supported x64/Arm64 Linux, --sandbox docker, or Playwright.");
  }
  if (!existsSync(launcher) || String(runJob(["--version"]).stdout).trim() !== `blood-browser ${version}`) {
    fail(`Blood Browser ${version} not ready. Run: aidevops blood-browser setup`);
  }
}

function setup(sandbox) {
  if (sandbox) {
    if (docker(["pull", image], { stdio: ["ignore", "inherit", "inherit"], timeout: 600000 }).status !== 0) {
      fail("Pulling the pinned sandbox image failed.");
    }
    const check = runJob(["--version"], { sandbox });
    if (String(check.stdout).trim() !== `blood-browser ${version}`) fail("Sandbox image version mismatch.");
    return;
  }
  if (!supported.includes(hostPlatform)) fail("No host build for this platform. Use: setup --sandbox docker");
  mkdirSync(root, { recursive: true, mode: 0o700 });
  const result = spawnSync("npm", [
    "install", "--prefix", root, "--ignore-scripts", "--include=optional",
    "--no-audit", "--no-fund", "--save-exact", `${pkg}@${version}`,
  ], { cwd: root, stdio: "inherit" });
  if (result.error || result.status !== 0) fail("Setup failed. Check npm and platform support.");
}

function expectOk(result, label) {
  if (result.status !== 0) fail(`${label} exited ${result.status}.`);
  return result.stdout;
}

function smoke({ sandbox, jit }) {
  const base = ["--block-private-networks", "--timeout-ms", "5000"];
  const html = `<input><button onclick="const p=document.querySelector('p');
    p.textContent=document.querySelector('input').value; p.id='done'">Apply</button><p>Idle</p>`;
  const actions = [{ fill: "input", value: "Ready" }, { click: "button" }, { wait_for: "#done" }];
  const extracted = expectOk(runJob(["extract", "--html", html, "--spec", '{"result":"p"}',
    "--actions", JSON.stringify(actions), ...base], { sandbox, jit }), "extract");
  if (JSON.parse(extracted).result !== "Ready") fail("Unexpected post-click value.");
  const table = "<title>Smoke</title><h1>Rows</h1><table><tr><th>k</th><th>v</th></tr><tr><td>a</td><td>1</td></tr></table>";
  const rendered = JSON.parse(expectOk(runJob(["render", "--html", table, "--outputs", "markdown,text", ...base], { sandbox, jit }), "render"));
  if (!rendered.markdown?.includes("| a | 1 |") || !rendered.text?.includes("Rows")) fail("Unexpected render output.");
  const csv = expectOk(runJob(["tables", "--html", table, "--format", "csv", ...base], { sandbox, jit }), "tables");
  if (csv.trim().split(/\r?\n/).join("|") !== "k,v|a,1") fail("Unexpected table CSV.");
  const where = sandbox ? " in the hardened Docker sandbox" : "";
  console.log(`Passed${where}: fill, JavaScript click, wait, extract, render markdown+text and tables CSV.`);
}

function writeMedia(result, output) {
  if (result.status !== 0) return process.exit(result.status ?? 1);
  const bytes = result.stdout;
  if (!magic[output.format].every((byte, index) => bytes[index] === byte)) fail(`Browser did not return a ${output.format} file.`);
  writeFileSync(output.path, bytes, { flag: "wx", mode: 0o600 });
  console.log(`Saved ${bytes.length} bytes: ${output.path}`);
}

function main([command = "status", ...args]) {
  if (["help", "--help", "-h"].includes(command)) return console.log(help);
  if (Number.parseInt(process.versions.node, 10) < 20) fail("Node.js 20+ required.");
  if (pageCommands.includes(command)) {
    const request = buildPageRequest(command, args);
    ensureReady(request.sandbox);
    const result = runJob(request.args, { ...request, binary: Boolean(request.output) });
    if (request.output) return writeMedia(result, request.output);
    process.stdout.write(result.stdout);
    if (result.status !== 0) process.exitCode = result.status ?? 1;
    return undefined;
  }
  const options = parseUtility(command, args);
  const sandbox = options.sandbox ?? null;
  if (command === "setup") setup(sandbox);
  ensureReady(sandbox);
  if (command === "smoke") return smoke({ sandbox, jit: options.jit });
  if (command === "doctor" || command === "reference") {
    const result = runJob([command], { sandbox });
    process.stdout.write(result.stdout);
    if (result.status !== 0) process.exitCode = result.status ?? 1;
    return undefined;
  }
  if (command === "path") {
    const config = launchConfig(options);
    if (!existsSync(config.executablePath)) fail("Pinned executable missing. Run: aidevops blood-browser setup");
    return console.log(options.json ? JSON.stringify(config) : config.executablePath);
  }
  const where = sandbox ? `Sandbox image ${image}` : `Blood Browser ${version}`;
  return console.log(`${where} ready. Check: aidevops blood-browser smoke${sandbox ? " --sandbox docker" : ""}`);
}

if (isDirectEntrypoint(import.meta.url)) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`blood-browser: ${error.message}`);
    process.exitCode = 1;
  }
}
