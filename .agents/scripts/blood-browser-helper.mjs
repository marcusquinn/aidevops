#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

// Opt-in, one-shot jobs only. Never attach to a profile or start a listener.
// Playwright use goes through `path --json`: Playwright owns an ephemeral
// profile and its pipe transport; this helper never opens a DevTools port.
// Input policy lives in blood-browser-policy.mjs, argument allowlists in
// blood-browser-request.mjs and Docker hardening in blood-browser-sandbox.mjs.
import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { fail } from "./blood-browser-validation.mjs";
import {
  blocks, buildPageRequest, hostPlatform, MAX_JOBS, MAX_URLS, PAGE_TIMEOUT_MS, pageCommands, parseUtility, waitUntil,
} from "./blood-browser-request.mjs";
import { assertHardened, docker, dockerClientEnv, dockerRunArgs, image } from "./blood-browser-sandbox.mjs";
import { isDirectEntrypoint } from "./entrypoint-guard.mjs";
import { fail, hostPlatform } from "./blood-browser-policy.mjs";
import {
  MAX_JOBS, MAX_URLS, PAGE_TIMEOUT_MS, blocks, buildPageRequest, jobEnv, launchConfig, pageCommands, parseUtility,
  pkg, root, version, waitUntil,
} from "./blood-browser-request.mjs";
import { assertHardened, docker, dockerClientEnv, dockerRunArgs, image } from "./blood-browser-sandbox.mjs";

export { checkJit, pageUrl, safeOutputPath } from "./blood-browser-policy.mjs";
export { buildPageRequest, launchConfig, pageCommands, parseUtility, version } from "./blood-browser-request.mjs";
export { assertHardened, dockerRunArgs, image, sandboxFlags } from "./blood-browser-sandbox.mjs";

export { pageUrl, safeOutputPath } from "./blood-browser-validation.mjs";
export { checkJit } from "./blood-browser-request.mjs";
export { buildPageRequest, pageCommands, parseUtility };
export { sandboxFlags } from "./blood-browser-sandbox.mjs";
export { assertHardened, dockerRunArgs, image };

export const version = "0.1.14";
const pkg = "@context-dot-dev/blood-browser";
const root = join(homedir(), ".aidevops", "blood-browser", version);
const launcher = join(root, "node_modules", pkg, "launcher.cjs");
const supported = ["darwin-arm64", "linux-x64", "linux-arm64"];

const magic = { png: [0x89, 0x50, 0x4e, 0x47], jpeg: [0xff, 0xd8, 0xff], pdf: [0x25, 0x50, 0x44, 0x46] };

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
  const result = spawnSync("docker", argv, { env: dockerClientEnv(), ...options });
  if (result.error || result.signal) {
    docker(["rm", "-f", name]);
    fail(`Sandboxed browser job failed: ${result.error?.code ?? result.signal}`);
  }
  return result;
}

function runJob(args, { sandbox = null, jit = false, timeout = PAGE_TIMEOUT_MS + 5000, binary = false } = {}) {
  const options = spawnOptions(timeout, binary);
  return sandbox ? runSandboxed(args, jit, options) : runHost(args, jit, options);
}

function ensureImage() {
  const inspected = docker(["image", "inspect", "--format", "{{.Id}}", image]);
  if (inspected.status !== 0) fail("Pinned sandbox image missing. Run: aidevops blood-browser setup --sandbox docker");
}

function ensureReady(sandbox) {
  if (sandbox) return ensureImage();
  if (!supported.includes(hostPlatform)) fail("Use Apple silicon macOS or supported x64/Arm64 Linux, --sandbox docker, or Playwright.");
  const ready = existsSync(launcher) && String(runJob(["--version"]).stdout).trim() === `blood-browser ${version}`;
  if (!ready) fail(`Blood Browser ${version} not ready. Run: aidevops blood-browser setup`);
  return undefined;
}

function setupSandbox(sandbox) {
  const pulled = docker(["pull", image], { stdio: ["ignore", "inherit", "inherit"], timeout: 600000 });
  if (pulled.status !== 0) fail("Pulling the pinned sandbox image failed.");
  const check = runJob(["--version"], { sandbox });
  if (String(check.stdout).trim() !== `blood-browser ${version}`) fail("Sandbox image version mismatch.");
}

function setupHost() {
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
  const job = (args, label) => expectOk(runJob([...args, ...base], { sandbox, jit }), label);
  const html = `<input><button onclick="const p=document.querySelector('p');
    p.textContent=document.querySelector('input').value; p.id='done'">Apply</button><p>Idle</p>`;
  const actions = [{ fill: "input", value: "Ready" }, { click: "button" }, { wait_for: "#done" }];
  const extracted = job(["extract", "--html", html, "--spec", '{"result":"p"}', "--actions", JSON.stringify(actions)], "extract");
  if (JSON.parse(extracted).result !== "Ready") fail("Unexpected post-click value.");
  const table = "<title>Smoke</title><h1>Rows</h1><table><tr><th>k</th><th>v</th></tr><tr><td>a</td><td>1</td></tr></table>";
  const rendered = JSON.parse(job(["render", "--html", table, "--outputs", "markdown,text"], "render"));
  if (!rendered.markdown?.includes("| a | 1 |") || !rendered.text?.includes("Rows")) fail("Unexpected render output.");
  const csv = job(["tables", "--html", table, "--format", "csv"], "tables");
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
  return undefined;
}

function passThrough(result) {
  process.stdout.write(result.stdout);
  if (result.status !== 0) process.exitCode = result.status ?? 1;
}

function runPage(command, args) {
  const request = buildPageRequest(command, args);
  ensureReady(request.sandbox);
  const result = runJob(request.args, { ...request, binary: Boolean(request.output) });
  return request.output ? writeMedia(result, request.output) : passThrough(result);
}

function printPath(options) {
  const config = launchConfig(options);
  if (!existsSync(config.executablePath)) fail("Pinned executable missing. Run: aidevops blood-browser setup");
  console.log(options.json ? JSON.stringify(config) : config.executablePath);
}

function printStatus({ sandbox }) {
  const where = sandbox ? `Sandbox image ${image}` : `Blood Browser ${version}`;
  console.log(`${where} ready. Check: aidevops blood-browser smoke${sandbox ? " --sandbox docker" : ""}`);
}

// Utility handlers run after ensureReady; setup prepares the runtime first.
const utilityHandlers = {
  smoke: (options) => smoke(options),
  doctor: ({ sandbox }) => passThrough(runJob(["doctor"], { sandbox })),
  reference: ({ sandbox }) => passThrough(runJob(["reference"], { sandbox })),
  path: printPath,
  status: printStatus,
  setup: printStatus,
};

function runUtility(command, args) {
  const options = parseUtility(command, args);
  const sandbox = options.sandbox ?? null;
  if (command === "setup") (sandbox ? setupSandbox : setupHost)(sandbox);
  ensureReady(sandbox);
  utilityHandlers[command]({ ...options, sandbox });
}

function writeResult(result) {
  process.stdout.write(result.stdout);
  if (result.status !== 0) process.exitCode = result.status ?? 1;
}

function runPage(command, args) {
  const request = buildPageRequest(command, args);
  ensureReady(request.sandbox);
  const result = runJob(request.args, { ...request, binary: Boolean(request.output) });
  if (request.output) return writeMedia(result, request.output);
  return writeResult(result);
}

function printPath(options) {
  const config = launchConfig(options);
  if (!existsSync(config.executablePath)) fail("Pinned executable missing. Run: aidevops blood-browser setup");
  return console.log(options.json ? JSON.stringify(config) : config.executablePath);
}

function runUtility(command, args) {
  const options = parseUtility(command, args);
  const sandbox = options.sandbox ?? null;
  if (command === "setup") setup(sandbox);
  ensureReady(sandbox);
  if (command === "smoke") return smoke({ sandbox, jit: options.jit });
  if (command === "doctor" || command === "reference") {
    return writeResult(runJob([command], { sandbox }));
  }
  if (command === "path") return printPath(options);
  const where = sandbox ? `Sandbox image ${image}` : `Blood Browser ${version}`;
  return console.log(`${where} ready. Check: aidevops blood-browser smoke${sandbox ? " --sandbox docker" : ""}`);
}

function main([command = "status", ...args]) {
  if (["help", "--help", "-h"].includes(command)) return console.log(help);
  if (Number.parseInt(process.versions.node, 10) < 20) fail("Node.js 20+ required.");
  if (pageCommands.includes(command)) return runPage(command, args);
  return runUtility(command, args);
}

if (isDirectEntrypoint(import.meta.url)) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`blood-browser: ${error.message}`);
    process.exitCode = 1;
  }
}
