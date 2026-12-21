// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// A single explicit, sandboxed agent, never a model endpoint. No access to the
// OpenCode transcript, editor selection, terminal, environment or folder contents.
const ui = require("@opencode/ui");

module.exports = function antigravity(ctx, repaint, launch, button, text) {
  const saved = ctx.GetService("Store").SessionValue("conversations", []);
  const input = ctx.CreateEditor();
  const app = ctx.GetService("App");
  let active = null;
  let notice = "";

  function stop(message) {
    const old = active;
    active = null;
    if (old) old.proc.Kill();
    notice = message || "";
    input.SetText("");
    repaint();
  }

  function append(a, chunk) {
    a.log = (a.log + chunk).slice(-48000);
    repaint();
  }

  function write(a, fields) {
    if (a !== active) return;
    if (!a.proc.Write(JSON.stringify({ jsonrpc: "2.0", ...fields }) + "\n")) {
      stop("Connection closed. Resume to reconnect.");
    }
  }

  function request(a, method, params, callback) {
    const id = ++a.counter;
    a.pending[id] = callback;
    write(a, { id, method, params });
  }

  function begin(a, workspace) {
    request(a, "initialize", { protocolVersion: 1, clientCapabilities: {} }, init => {
      if (init.protocolVersion !== 1) return stop("Unsupported ACP protocol.");
      const params = { cwd: workspace, mcpServers: [] };
      if (a.resume) params.sessionId = a.resume;
      request(a, a.resume ? "session/load" : "session/new", params, result => {
        a.id = result.sessionId || a.resume;
        if (!a.id) return stop("No Antigravity session returned.");
        const recent = saved.Get(a.owner).filter(item => item.id !== a.id);
        saved.Set(a.owner, [{ id: a.id, time: new Date().toISOString() }, ...recent].slice(0, 6));
        a.options = result.configOptions || [];
        a.busy = false;
        repaint();
      });
    });
  }

  function receive(a, msg) {
    if (msg.workspace && !a.initialized) {
      a.initialized = true;
      begin(a, msg.workspace);
      return;
    }
    if (!msg.method) {
      const callback = a.pending[msg.id];
      delete a.pending[msg.id];
      if (!callback) return;
      if (msg.error) {
        if (!a.id) return stop("Cannot open ACP conversation. Check agy login or start a new one.");
        a.busy = false;
        a.permission = null;
        return append(a, "\nRequest rejected by Antigravity (" + msg.error.code + ").\n");
      }
      callback(msg.result || {});
      return;
    }
    const params = msg.params || {};
    if (msg.method === "session/update" && params.sessionId === (a.id || a.resume)) {
      const change = params.update || {};
      const kind = change.sessionUpdate;
      if (kind === "agent_message_chunk" || kind === "user_message_chunk") {
        if (change.content && change.content.type === "text") append(a, change.content.text);
      } else if (kind === "config_option_update") {
        a.options = change.configOptions || [];
        repaint();
      } else if (kind === "tool_call") append(a, "\nTool: " + change.title + "\n");
      return;
    }
    if (msg.id == null) return;
    if (msg.method === "session/request_permission") {
      const once = (params.options || []).find(o => o.kind === "allow_once");
      if (!a.permission && a.id && params.sessionId === a.id && once && params.toolCall) {
        a.permission = { id: msg.id, option: once.optionId, call: params.toolCall };
        repaint();
      } else write(a, { id: msg.id, result: { outcome: { outcome: "cancelled" } } });
    } else {
      // Never service filesystem, terminal or unknown client requests.
      write(a, { id: msg.id, error: { code: -32601, message: "Unsupported client request" } });
    }
  }

  function start(owner, directory, resume) {
    if (app.Route().sessionId !== owner) return;
    stop();
    const proc = launch(directory);
    const a = { proc, owner, directory, resume, counter: 0, pending: {}, options: [], busy: true, log: "" };
    active = a;
    proc.Output.Connect((stream, chunk) => {
      if (a !== active || stream !== "stdout") return;
      // Process.Output is line buffered. Do not echo stderr, JSON-RPC envelopes or credentials.
      for (const line of chunk.split("\n")) {
        if (!line.trim() || a !== active) continue;
        try { receive(a, JSON.parse(line)); }
        catch { stop("Invalid ACP response. Connection closed."); }
      }
    });
    proc.Exited.Connect(() => {
      if (active === a) {
        active = null;
        notice = "Disconnected. Check local policy, agy login and sandbox availability.";
        repaint();
      }
    });
    repaint();
  }

  function send(a) {
    const prompt = input.Text().trim();
    if (!prompt || a !== active || a.busy || !a.id || app.Route().sessionId !== a.owner) return;
    const model = a.options.find(o => o.id === "model");
    if (!model || !/^gemini-/i.test(model.currentValue)) {
      return append(a, "\nChoose a Gemini model first. No prompt sent.\n");
    }
    input.SetText("");
    a.busy = true;
    append(a, "\nYou: " + prompt + "\n\nAntigravity: ");
    request(a, "session/prompt", { sessionId: a.id, prompt: [{ type: "text", text: prompt }] }, result => {
      a.busy = false;
      a.permission = null;
      append(a, "\n" + (result.stopReason === "end_turn" ? "" : result.stopReason || "Stopped") + "\n");
    });
  }

  function configure(a, option, value) {
    if (a !== active || a.busy) return;
    a.busy = true;
    repaint();
    request(a, "session/set_config_option", { sessionId: a.id, configId: option.id, value }, result => {
      a.options = result.configOptions || [];
      a.busy = false;
      repaint();
    });
  }

  function cancel(a) {
    if (active !== a) return;
    if (a.permission) {
      write(a, { id: a.permission.id, result: { outcome: { outcome: "cancelled" } } });
    }
    if (a.id) write(a, { method: "session/cancel", params: { sessionId: a.id } });
    stop("Cancelled and disconnected. Resume to continue.");
  }

  function controls(view, a) {
    if (a.permission) {
      const p = a.permission;
      const answer = accept => {
        if (a !== active || p !== a.permission) return;
        a.permission = null;
        const outcome = accept ? { outcome: "selected", optionId: p.option } : { outcome: "cancelled" };
        write(a, { id: p.id, result: { outcome } });
        repaint();
      };
      const raw = p.call.rawInput;
      const detail = raw ? JSON.stringify(raw) : "Arguments unavailable";
      const complete = raw && typeof raw === "object" && Object.keys(raw).length && detail.length <= 1200;
      return [text("Permission requested: " + p.call.title), text(detail.slice(0, 1200)),
        button(view, "Deny", () => answer(false)),
        button(view, "Cancel", () => cancel(a)),
        ...(complete ? [button(view, "Allow once", () => answer(true))] : [])];
    }
    if (a.busy) return [button(view, "Cancel", () => cancel(a))];
    const rows = [];
    for (const option of a.options.filter(o => o.id === "model" || o.id === "thought_level")) {
      const choices = (option.options || []).filter(o => typeof o.value === "string" &&
        (option.id !== "model" || /^gemini-/i.test(o.value)));
      if (!choices.length) continue;
      const next = choices[(choices.findIndex(o => o.value === option.currentValue) + 1) % choices.length];
      rows.push(button(view, (option.name || option.id) + ": " + option.currentValue + " ›",
        () => configure(a, option, next.value)));
    }
    rows.push(ui.field({ editor: input, multiline: true, placeholder: "Only this text goes to agy",
      onSubmit: view.Handler(() => send(a)) }), button(view, "Send to Gemini", () => send(a)));
    return rows;
  }

  app.RouteChanged.Connect(route => {
    if (active && (route.sessionId !== active.owner || route.directory !== active.directory)) stop();
  });
  return {
    stop,
    render(view, owner, directory) {
      const a = active;
      if (a && a.owner === owner && a.directory === directory) {
        return [button(view, "Disconnect", () => stop()),
          ui.col({ grow: 1, scrollY: true, stickBottom: true }, [text(a.log || (a.busy ? "Connecting…" : "Ready"))]),
          ...controls(view, a)];
      }
      return [text("Cloud agent · separate workspace · telemetry off"),
        text("No chat or project is attached. Google processes what you send. Do not paste private material."),
        text(notice), button(view, "New Antigravity conversation", () => start(owner, directory)),
        ...saved.Get(owner).map(item => button(view, "Resume · " + item.time.slice(0, 16).replace("T", " ") + " UTC",
          () => start(owner, directory, item.id)))];
    },
  };
};
