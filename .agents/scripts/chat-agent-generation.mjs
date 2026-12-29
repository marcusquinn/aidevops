// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Content identity, not version numbers or bundle paths, determines what needs replacing.
import { createHash, randomUUID } from "node:crypto";
import { readFileSync, readdirSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import { canonicalDigest as digest } from "./team-interface-common.mjs";

const home = join(homedir(), ".aidevops");
const hash = (value) => createHash("sha256").update(value).digest("hex");
const text = (path) => readFileSync(path, "utf8");

export function readReceipt(path) {
  try {
    return JSON.parse(text(path));
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}

export function writeReceipt(path, record) {
  const temp = `${path}.${randomUUID()}`;
  writeFileSync(temp, JSON.stringify(record) + "\n", { mode: 0o600, flag: "wx" });
  renameSync(temp, path);
}

function sources(dir, pattern) {
  return digest(readdirSync(dir).filter((file) => pattern.test(file)).sort()
    .map((file) => [file, hash(readFileSync(join(dir, file)))]));
}

// The helper is shared by both roles. V2 plugins are live-reloadable; they
// are deliberately NOT part of either restart key.
let cache;
export function codeAt(root) {
  if (cache?.root === root) return cache;
  const dir = join(root, "scripts");
  cache = {
    root, version: text(join(root, "VERSION")).trim(),
    launcher: hash(text(join(dir, "chat-agent-helper.sh"))),
    modules: sources(dir, /^(chat-agent-.*|team-interface-(common|lock|lock-owner))\.mjs$/),
    plugin: sources(join(root, "plugins/opencode-aidevops"), /\.mjs$/),
  };
  return cache;
}

export function committedCode() {
  const root = realpathSync(join(home, "agents"));
  const manifest = text(join(dirname(root), "manifest"));
  const sha = text(join(home, ".deployed-sha")).trim();
  if (!/^[a-f0-9]{40}$/.test(sha) || !manifest.includes(`\ngit_sha=${sha}\n`) ||
      !manifest.includes("\nstatus=validated\n")) throw new Error("deployment pending");
  return codeAt(root);
}

export function generation(code, config, runtime, prompt) {
  const { sandbox, opencode, ...common } = config;
  const { env, ...client } = opencode;
  for (const key of ["url", "passwordFile", "restartCommand"]) delete client[key];
  client.runtime ??= runtime;
  const broker = common.broker;
  // Never follow a changed account, store, protocol, location or endpoint automatically.
  const identity = [common.profile, common.stateDir, common.nextcloud, client.runtime,
    client.port, client.workdir, client.permission, env?.XDG_DATA_HOME, env?.HOME,
    env?.AIDEVOPS_OPENCODE_V2_ROOT, env?.OPENCODE_DB, env?.AIDEVOPS_OPENCODE_PROFILE];
  const server = [sandbox, env, broker?.port, broker?.keyFile, broker?.files?.localRoot, !!broker];
  return {
    version: code.version, plugin: code.plugin, identity: digest(identity),
    bridge: digest([code.launcher, code.modules, common, client, prompt]),
    server: digest([code.launcher, ...server]),
  };
}

export function desiredGeneration(file, pinnedRuntime) {
  const config = JSON.parse(text(file));
  const prompt = config.systemPromptFile ? text(config.systemPromptFile) : "";
  // Match _runtime: an explicit profile pin wins, otherwise the loaded jobs'
  // next-launch environment decides (not the running bridge's last selection).
  return generation(committedCode(), config, pinnedRuntime, prompt);
}

// Before exec, record the inputs the launcher is about to use. This is NOT
// evidence of health: the supervisor also checks the launchd PID and HTTP API.
if (process.argv[2] === "--stamp-server" && realpathSync(process.argv[1]) === import.meta.filename) {
  const [, , , pid, file, directory, runtime] = process.argv;
  const code = codeAt(dirname(import.meta.dirname));
  const { server, plugin, identity, version } = generation(code, JSON.parse(text(file)), runtime, "");
  writeReceipt(join(directory, "server-generation.json"), {
    pid: Number(pid), started: Date.now(), server, plugin, identity, version,
  });
}
