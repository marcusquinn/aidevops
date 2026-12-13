// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import {randomUUID} from "node:crypto";
import {mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
import {join} from "node:path";

const OPEN = new Set(["session/new", "session/load", "session/resume"]);
// Request IDs this proxy uses to apply the configured model itself (GH#42798).
const APPLY_PREFIX = "aidevops-route-";

const selected = (options, id) => options?.find((option) => option.id === id)?.currentValue;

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
  const routeFile = join(directory, "route.json");
  const nonce = randomUUID();
  writeFileSync(file, JSON.stringify({nonce}), {mode: 0o600, flag: "wx"});
  writeFileSync(routeFile, JSON.stringify({nonce, agent, model}), {mode: 0o600, flag: "wx"});
  env.AIDEVOPS_PLUGIN_HEALTH_PROBE_FILE = file;
  env.AIDEVOPS_PLUGIN_HEALTH_PROBE_NONCE = nonce;
  return new RouteGuard({agent, model, directory, file, nonce});
}

/**
 * GH#42798: act on the guard's decision for one child message. Returns the
 * line to forward to the client, or null while a session-open response is held
 * for the proxy's own route request.
 */
export async function relayChildMessage(guard, message, line, childInput, write) {
  const action = guard?.response(message);
  if (action?.send) {
    if (childInput.writableEnded || childInput.destroyed) {
      throw new Error("Remote ACP refused: client closed before the route was applied");
    }
    await write(childInput, JSON.stringify(action.send));
    return null;
  }
  return action?.replace ? JSON.stringify(action.replace) : line;
}

class RouteGuard {
  pending = new Map();
  applying = new Map();
  verified = new Set();
  sequence = 0;

  constructor(binding) {
    this.binding = binding;
  }

  checkMode(options) {
    if (selected(options, "mode") !== this.binding.agent) {
      throw new Error(`Remote ACP refused: expected agent ${this.binding.agent} and model ${this.binding.model}`);
    }
  }

  // GH#42798: the configured model may be a per-member pin, and a resumed
  // session may carry an earlier model. Only this proxy may change it, never the
  // client; the result is verified like any other route before release.
  applyModel(original, session) {
    const id = `${APPLY_PREFIX}${++this.sequence}`;
    this.applying.set(id, {original, session});
    return {send: {jsonrpc: "2.0", id, method: "session/set_config_option",
      params: {sessionId: session, configId: "model", value: this.binding.model}}};
  }

  finishApply(message) {
    const {original, session} = this.applying.get(message.id);
    this.applying.delete(message.id);
    if (message.error) throw new Error(`Remote ACP refused: could not apply model ${this.binding.model}`);
    this.checkPlugin();
    const options = message.result?.configOptions;
    this.checkRoute(options);
    this.verified.add(session);
    return {replace: {...original, result: {...original.result, configOptions: options}}};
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
    if (selected(options, "mode") !== agent || selected(options, "model") !== model) {
      throw new Error(`Remote ACP refused: expected agent ${agent} and model ${model}`);
    }
  }

  request(message) {
    if (!message || Array.isArray(message)) throw new Error("Invalid ACP request");
    const {method, params, id} = message;
    if (typeof id === "string" && id.startsWith(APPLY_PREFIX)) throw new Error("Reserved ACP request ID");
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

  /**
   * Inspect one child message. Returns null to forward it unchanged,
   * `{send}` to write a proxy request to the child while holding this response,
   * or `{replace}` to forward the held open response with verified options.
   */
  response(message) {
    if (message?.method === "session/update" && this.verified.has(message.params?.sessionId)) {
      const update = message.params.update;
      if (update?.sessionUpdate === "config_option_update") this.checkRoute(update.configOptions);
    }
    if (!message?.method && this.applying.has(message?.id)) return this.finishApply(message);
    if (message?.method || !this.pending.has(message?.id)) return null;
    const existing = this.pending.get(message.id);
    this.pending.delete(message.id);
    if (message.error) return null;
    this.checkPlugin();
    const options = message.result?.configOptions;
    this.checkMode(options);
    const session = existing ?? message.result?.sessionId;
    if (typeof session !== "string" || !session) throw new Error("Missing ACP session ID");
    // GH#42863: V2 session/load and session/resume report the config default in
    // configOptions while executing the session's persisted prior model until
    // session/set_config_option binds the configured model explicitly.
    if (existing !== null || selected(options, "model") !== this.binding.model) {
      return this.applyModel(message, session);
    }
    this.verified.add(session);
    return null;
  }

  dispose() {
    rmSync(this.binding.directory, {recursive: true, force: true});
  }
}
