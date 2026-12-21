// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// A single explicit, sandboxed agent, never a model endpoint. No access to the
// OpenCode transcript, editor selection, terminal, environment or folder contents.
const ui = require("@opencode/ui");
const receive = require("./messages.js");
const controls = require("./controls.js");

class Conversation {
  constructor(ctx, repaint, launch, button, text) {
    this.saved = ctx.GetService("Store").SessionValue("conversations", []);
    this.input = ctx.CreateEditor();
    this.app = ctx.GetService("App");
    this.active = null;
    this.notice = "";
    this.launch = launch;
    this.repaint = repaint;
    this.button = button;
    this.text = text;
    this.protocol = { repaint };
    for (const key of ["begin", "stop", "append", "write"]) this.protocol[key] = this[key].bind(this);
    this.app.RouteChanged.Connect(route => {
      const a = this.active;
      if (a && (route.sessionId !== a.owner || route.directory !== a.directory)) this.stop();
    });
  }

  stop(message) {
    const old = this.active;
    this.active = null;
    if (old) old.proc.Kill();
    this.notice = message || "";
    this.input.SetText("");
    this.repaint();
  }

  append(a, chunk) {
    a.log = (a.log + chunk).slice(-48000);
    this.repaint();
  }

  write(a, fields) {
    if (a !== this.active) return;
    if (!a.proc.Write(JSON.stringify({ jsonrpc: "2.0", ...fields }) + "\n")) {
      this.stop("Connection closed. Resume to reconnect.");
    }
  }

  request(a, method, params, callback) {
    const id = ++a.counter;
    a.pending[id] = callback;
    this.write(a, { id, method, params });
  }

  begin(a, workspace) {
    this.request(a, "initialize", { protocolVersion: 1, clientCapabilities: {} }, init => {
      if (init.protocolVersion !== 1) return this.stop("Unsupported ACP protocol.");
      const params = { cwd: workspace, mcpServers: [] };
      if (a.resume) params.sessionId = a.resume;
      this.request(a, a.resume ? "session/load" : "session/new", params, result => {
        a.id = result.sessionId || a.resume;
        if (!a.id) return this.stop("No Antigravity session returned.");
        const recent = this.saved.Get(a.owner).filter(item => item.id !== a.id);
        this.saved.Set(a.owner, [{ id: a.id, time: new Date().toISOString() }, ...recent].slice(0, 6));
        a.options = result.configOptions || [];
        a.busy = false;
        this.repaint();
      });
    });
  }

  start(owner, directory, resume) {
    if (this.app.Route().sessionId !== owner) return;
    this.stop();
    const proc = this.launch(directory);
    const a = { proc, owner, directory, resume, counter: 0, pending: Object.create(null), options: [], busy: true, log: "" };
    this.active = a;
    let partial = "";
    proc.Output.Connect((stream, chunk) => {
      if (a !== this.active || stream !== "stdout") return;
      // Desktop can split one ACP line over several reads, or batch many.
      const lines = (partial + chunk).split("\n");
      partial = lines.pop();
      if (partial.length > 4 * 1024 * 1024) return this.stop("ACP message too large.");
      for (const line of lines) {
        if (!line.trim() || a !== this.active) continue;
        try { receive(a, JSON.parse(line), this.protocol); }
        catch { this.stop("Invalid ACP response. Connection closed."); }
      }
    });
    proc.Exited.Connect(() => {
      if (this.active !== a) return;
      this.active = null;
      this.notice = "Disconnected. Check local policy, agy login and sandbox availability.";
      this.repaint();
    });
    this.repaint();
  }

  send(a) {
    const prompt = this.input.Text().trim();
    if (a !== this.active || this.app.Route().sessionId !== a.owner) return;
    if (!prompt || a.busy || !a.id) return;
    const model = a.options.find(o => o.id === "model");
    if (!model || !/^gemini-/i.test(model.currentValue)) {
      return this.append(a, "\nChoose a Gemini model first. No prompt sent.\n");
    }
    this.input.SetText("");
    a.busy = true;
    this.append(a, "\nYou: " + prompt + "\n\nAntigravity: ");
    this.request(a, "session/prompt", { sessionId: a.id, prompt: [{ type: "text", text: prompt }] }, result => {
      a.busy = false;
      a.permission = null;
      this.append(a, "\n" + (result.stopReason === "end_turn" ? "" : result.stopReason || "Stopped") + "\n");
    });
  }

  configure(a, option, value) {
    if (a !== this.active || a.busy) return;
    a.busy = true;
    this.repaint();
    this.request(a, "session/set_config_option", { sessionId: a.id, configId: option.id, value }, result => {
      a.options = result.configOptions || [];
      a.busy = false;
      this.repaint();
    });
  }

  cancel(a) {
    if (this.active !== a) return;
    if (a.permission) {
      this.write(a, { id: a.permission.id, result: { outcome: { outcome: "cancelled" } } });
    }
    if (a.id) this.write(a, { method: "session/cancel", params: { sessionId: a.id } });
    this.stop("Cancelled and disconnected. Resume to continue.");
  }

  answer(a, p, accept) {
    if (a !== this.active || p !== a.permission) return;
    a.permission = null;
    const outcome = accept ? { outcome: "selected", optionId: p.option } : { outcome: "cancelled" };
    this.write(a, { id: p.id, result: { outcome } });
    this.repaint();
  }

  render(view, owner, directory) {
    const { active: a, button, text } = this;
    if (a && a.owner === owner && a.directory === directory) {
      return [button(view, "Disconnect", () => this.stop()),
        ui.col({ grow: 1, scrollY: true, stickBottom: true }, [text(a.log || (a.busy ? "Connecting…" : "Ready"))]),
        ...controls(view, a, this)];
    }
    return [text("Cloud agent · separate workspace · telemetry off"),
      text("No chat or project is attached. Google processes what you send. Do not paste private material."),
      text(this.notice), button(view, "New Antigravity conversation", () => this.start(owner, directory)),
      ...this.saved.Get(owner).map(item => button(view, "Resume · " + item.time.slice(0, 16).replace("T", " ") + " UTC",
        () => this.start(owner, directory, item.id)))];
  }
}

module.exports = (...args) => new Conversation(...args);
