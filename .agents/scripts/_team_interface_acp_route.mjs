// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import {randomUUID} from "node:crypto";
import {mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
import {join} from "node:path";

const OPEN = new Set(["session/new", "session/load", "session/resume"]);

// OpenCode can continue serving ACP after a plugin setup error. Never forward a
// prompt based on configuration alone, or on a different process's probe.
export function createRouteGuard(env) {
  if (env.AIDEVOPS_REMOTE_INTERFACE !== "1" || !env.AIDEVOPS_REMOTE_ACP_ROUTE) return null;
  const {agent, model} = JSON.parse(env.AIDEVOPS_REMOTE_ACP_ROUTE);
  if (!agent || !model) throw new Error("Missing configured V2 ACP agent or model");
  delete env.AIDEVOPS_REMOTE_ACP_ROUTE;
  delete env.AIDEVOPS_PLUGIN_HEALTH_PROBE_ONLY;
  const directory = mkdtempSync(join(env.AIDEVOPS_TEMP_DIR, "acp-health-"));
  const file = join(directory, "health.json");
  const nonce = randomUUID();
  writeFileSync(file, JSON.stringify({nonce}), {mode: 0o600, flag: "wx"});
  env.AIDEVOPS_PLUGIN_HEALTH_PROBE_FILE = file;
  env.AIDEVOPS_PLUGIN_HEALTH_PROBE_NONCE = nonce;
  return new RouteGuard({agent, model, directory, file, nonce});
}

class RouteGuard {
  pending = new Map();
  verified = new Set();

  constructor(binding) {
    this.binding = binding;
  }

  checkPlugin() {
    const {file, nonce} = this.binding;
    const probe = JSON.parse(readFileSync(file, "utf8"));
    const ready = probe.details?.factory_initialized;
    if (probe.nonce !== nonce || ready?.runtime !== "v2" || ready.remoteInteractive !== true ||
        probe.details?.factory_disposed) {
      throw new Error("Remote ACP refused: aidevops V2 remote plugin did not initialize or was unloaded");
    }
  }

  checkRoute(options) {
    const {agent, model} = this.binding;
    const selected = (id) => options?.find((option) => option.id === id)?.currentValue;
    if (selected("mode") !== agent || selected("model") !== model) {
      throw new Error(`Remote ACP refused: expected agent ${agent} and model ${model}`);
    }
  }

  request(message) {
    if (!message || Array.isArray(message)) throw new Error("Invalid ACP request");
    const {method, params, id} = message;
    if (this.pending.has(id) && method) throw new Error("Duplicate ACP request ID");
    if (OPEN.has(method)) {
      if (id == null) throw new Error("Missing ACP session request ID");
      const existing = method === "session/new" ? null : params.sessionId;
      this.verified.delete(existing);
      this.pending.set(id, existing);
    } else if (method === "session/prompt") {
      this.checkPlugin();
      if (!this.verified.has(params?.sessionId)) throw new Error("Remote ACP session has no verified route");
    } else if (method?.startsWith("session/set") || method === "session/fork") {
      throw new Error("Remote ACP route changes are not permitted");
    }
  }

  response(message) {
    if (message?.method === "session/update" && this.verified.has(message.params?.sessionId)) {
      const update = message.params.update;
      if (update?.sessionUpdate === "config_option_update") this.checkRoute(update.configOptions);
    }
    if (message?.method || !this.pending.has(message?.id)) return;
    const existing = this.pending.get(message.id);
    this.pending.delete(message.id);
    if (message.error) return;
    this.checkPlugin();
    this.checkRoute(message.result?.configOptions);
    const session = existing ?? message.result?.sessionId;
    if (typeof session !== "string" || !session) throw new Error("Missing ACP session ID");
    this.verified.add(session);
  }

  dispose() {
    rmSync(this.binding.directory, {recursive: true, force: true});
  }
}
