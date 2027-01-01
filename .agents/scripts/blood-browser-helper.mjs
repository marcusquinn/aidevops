#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

// Opt-in, one-shot jobs only. Never attach to a profile or start a listener.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const version = "0.1.14";
const pkg = "@context-dot-dev/blood-browser";
const root = join(homedir(), ".aidevops", "blood-browser", version);
const launcher = join(root, "node_modules", pkg, "launcher.cjs");
const formats = ["text", "markdown", "html", "links", "extract"];
const help = `Usage: aidevops blood-browser [status|setup|smoke]
       aidevops blood-browser ${formats.join("|")} URL [options]

Experimental: trusted, non-sensitive test pages only. Not a sandbox.
setup installs ${pkg}@${version} privately (Node 20+ and npm).
smoke checks a synthetic page offline. No command installs implicitly.
Use HTTPS or a loopback HTTP URL. Only the page origin is allowed.
Options, applied in order before reading the page:
  --wait-for CSS       Wait for a matching element
  --fill CSS VALUE     Replace a test field's value
  --click CSS          Click a matching element
  --spec JSON          Inline object required for extract, e.g. '{"title":"h1"}'`;

function setup() {
  mkdirSync(root, { recursive: true, mode: 0o700 });
  const result = spawnSync("npm", [
    "install", "--prefix", root, "--ignore-scripts", "--include=optional",
    "--no-audit", "--no-fund", "--save-exact", `${pkg}@${version}`,
  ], { cwd: root, stdio: "inherit" });
  if (result.error || result.status !== 0) throw new Error("Setup failed. Check npm and platform support.");
}

function run(args) {
  // The launcher checks its platform package version. Do not inherit credentials,
  // profile paths, proxy settings, Node preload flags or update preferences.
  const result = spawnSync(process.execPath, [launcher, ...args], {
    cwd: root,
    env: { BLOOD_BROWSER_NO_UPDATE_NOTIFIER: "1", BLOOD_JS_JIT: "0" },
    encoding: "utf8", timeout: 35000, killSignal: "SIGKILL", maxBuffer: 8 * 1024 * 1024,
    stdio: ["ignore", "pipe", "inherit"],
  });
  if (result.error) throw new Error(`Browser job failed: ${result.error.code}`);
  if (result.status !== 0) process.exit(result.status ?? 1);
  return result.stdout;
}

function pageArgs(input) {
  if (!URL.canParse(input)) throw new Error("Expected an absolute URL.");
  const url = new URL(input);
  if (url.username || url.password) throw new Error("Expected a URL without credentials.");
  const local = ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname);
  if (url.protocol !== "https:" && !(local && url.protocol === "http:")) {
    throw new Error("Expected HTTPS or loopback HTTP.");
  }
  return [url.href, "--allow-origin", url.origin, ...(local ? [] : ["--block-private-networks"])];
}

function inlineSpec(value) {
  let spec;
  try {
    spec = JSON.parse(value);
  } catch {
    throw new Error("--spec requires inline JSON, not a file or URL.");
  }
  if (!spec || typeof spec !== "object" || Array.isArray(spec) || !Object.keys(spec).length) {
    throw new Error("--spec requires a non-empty JSON object.");
  }
  return JSON.stringify(spec);
}

function options(format, args) {
  const actions = [];
  let spec;
  while (args.length) {
    const flag = args.shift();
    const value = args.shift();
    if (!value || value.startsWith("--")) throw new Error("Missing option value. See blood-browser help.");
    if (flag === "--wait-for") {
      actions.push({ wait_for: value });
    } else if (flag === "--click") {
      actions.push({ click: value });
    } else if (flag === "--fill" && args.length && !args[0].startsWith("--")) {
      actions.push({ fill: value, value: args.shift() });
    } else if (flag === "--spec" && format === "extract" && !spec) {
      spec = inlineSpec(value);
    } else {
      throw new Error("Invalid or incomplete option. See blood-browser help.");
    }
  }
  if (format === "extract" && !spec) throw new Error("extract requires --spec JSON.");
  const flags = spec ? ["--spec", spec] : [];
  if (actions.length) flags.push("--actions", JSON.stringify(actions));
  return flags;
}

function smoke() {
  const html = `<input><button onclick="const p=document.querySelector('p');
    p.textContent=document.querySelector('input').value; p.id='done'">Apply</button><p>Idle</p>`;
  const flags = options("extract", ["--fill", "input", "Ready", "--click", "button",
    "--wait-for", "#done", "--spec", '{"result":"p"}']);
  const output = run(["extract", "--html", html, ...flags, "--block-private-networks", "--timeout-ms", "3000"]);
  if (JSON.parse(output).result !== "Ready") throw new Error("Unexpected post-click value.");
  console.log("Passed: fill, JavaScript click, wait and extraction.");
}

function main([command = "status", ...args]) {
  if (["help", "--help", "-h"].includes(command)) return console.log(help);
  if (Number.parseInt(process.versions.node, 10) < 20) throw new Error("Node.js 20+ required.");
  const request = formats.includes(command)
    ? [command, ...pageArgs(args.shift()), ...options(command, args), "--timeout-ms", "30000"]
    : null;
  if (!request && (args.length || !["setup", "status", "smoke"].includes(command))) {
    throw new Error("Unsupported command or arguments. See aidevops blood-browser help.");
  }
  if (!["darwin-arm64", "linux-x64", "linux-arm64"].includes(`${process.platform}-${process.arch}`)) {
    throw new Error("Use Apple silicon macOS or supported x64/Arm64 Linux; otherwise use Playwright.");
  }
  if (command === "setup") setup();
  if (!existsSync(launcher) || run(["--version"]).trim() !== `blood-browser ${version}`) {
    throw new Error(`Blood Browser ${version} not ready. Run: aidevops blood-browser setup`);
  }
  if (request) return process.stdout.write(run(request));
  if (command === "smoke") return smoke();
  console.log(`Blood Browser ${version} installed. Check: aidevops blood-browser smoke`);
}

try {
  main(process.argv.slice(2));
} catch (error) {
  console.error(`blood-browser: ${error.message}`);
  process.exitCode = 1;
}
