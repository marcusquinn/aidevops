// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Local inventory pages share filtering and virtual rows, never stored secret values.
const ui = require("@opencode/ui");
const secretRows = require("./secret-names.js");

class Device {
  constructor(ctx, host) {
    this.host = host;
    this.process = ctx.GetService("Process");
    this.dialog = ctx.GetService("Dialog");
    this.system = ctx.GetService("System");
    this.search = ctx.CreateEditor();
    this.search.Changed.Connect(() => this.reset());
    this.busy = false;
    this.clear();
    ctx.GetService("App").RouteChanged.Connect(() => this.clear());
  }

  clear() {
    this.generation = (this.generation || 0) + 1;
    this.busy = false;
    this.items = [];
    this.tab = "";
    this.search.SetText("");
    this.reset();
  }

  reset(message = "") {
    this.revision = (this.revision || 0) + 1;
    this.pending = "";
    this.message = message;
    this.host.changed.Fire();
  }

  async run(args) {
    if (!this.host.local()) throw new Error("Local only");
    const out = await this.process.RunAsync({ program: "aidevops", args, timeout: 45 });
    if (!out.ok) throw new Error("Local command failed");
    return out.stdout;
  }

  load(tab, change) {
    if (!this.host.local() || this.busy) return;
    const generation = ++this.generation;
    this.busy = true;
    this.items = [];
    if (this.tab !== tab) this.search.SetText("");
    this.tab = tab;
    this.reset("Loading…");
    task.spawn(async () => {
      try {
        if (change) await this.run(change);
        if (generation !== this.generation) return;
        const data = tab === "Projects"
          ? JSON.parse(await this.run(["opencode-desktop", "companion", "projects"]))
          : secretRows.inventory(await this.run(["secret", "inventory"]));
        if (generation !== this.generation) return;
        this.items = data;
        this.message = data.length + " on this device";
      } catch {
        if (generation === this.generation) this.message = "Could not confirm the local state. Refresh before retrying.";
      } finally {
        if (generation === this.generation) this.busy = false;
        this.host.changed.Fire();
      }
    });
  }

  toggle(view, item, setting) {
    const value = item[setting] ? "off" : "on";
    const label = setting + " " + value;
    const key = item.directory + ":" + label;
    const armed = this.pending === key;
    return this.host.button(view, (armed ? "Confirm " : "Turn ") + label, () => {
      if (!this.items.includes(item) || !this.host.local()) return;
      if (armed && this.pending === key) this.load("Projects", ["repos", setting, value, item.directory]);
      else {
        this.pending = key;
        this.message = "Confirm " + label + " for " + this.host.wrapName(item.name) + " on this device.";
        this.host.changed.Fire();
      }
    });
  }

  project(view, item) {
    const { text, row } = this.host;
    const controls = [this.toggle(view, item, "maintenance")];
    if (item.maintenance) controls.push(this.toggle(view, item, "pulse"));
    return ui.col({ gap: 4 }, [text(this.host.wrapName(item.name)),
      text("Maintenance " + (item.maintenance ? "on" : "off") + " · Pulse " + (item.pulse ? "on" : "off")),
      row(controls)]);
  }

  list(view, items) {
    const projects = this.tab === "Projects";
    return ui.virtualList({
      key: "inventory-rows", count: items.length, scrollY: false, gap: 10,
      estimatedRowHeight: projects ? 66 : 28,
      version: [this.revision, this.busy, this.pending].join(":"),
      rowKey: index => projects ? items[index].directory : items[index].name,
      renderRow: index => projects ? this.project(view, items[index]) : secretRows.row(this, view, items[index]),
    });
  }

  render(view, tab) {
    const { local, text, row, identity, changed } = this.host;
    changed.Version();
    if (!local()) return text("Select the local server.");
    const visible = this.tab === tab;
    const rows = [text(identity()), text("Local only · No cross-device sync")];
    const actions = [ui.button({
      key: "show-names", text: visible ? "Refresh" : "Show " + tab.toLowerCase(),
      size: "small", disabled: this.busy, onPress: view.Handler(() => this.load(tab)),
    })];
    if (visible) actions.push(ui.button({
      key: "hide-names", text: "Hide", size: "small", onPress: view.Handler(() => this.clear()),
    }));
    if (tab === "Secrets") {
      actions.unshift(secretRows.createButton(this, view));
      rows.push(text("New secrets go to gopass. Stored values are never displayed."));
    } else rows.push(text("Maintenance off also stops Pulse scheduling. Enabling Pulse allows automatic tasks."));
    rows.push(row(actions));
    if (this.message) rows.push(ui.text(this.message, { key: "inventory-status", wrap: true }));
    if (visible) {
      const query = this.search.Text().trim().toLowerCase();
      const items = this.items.filter(item => item.name.toLowerCase().includes(query));
      rows.push(ui.field({ key: "inventory-filter", editor: this.search, label: "Filter " + tab, placeholder: "Filter names only", clearable: true }));
      if (!items.length && !this.busy && query) rows.push(text("No matching names."));
      if (items.length) rows.push(this.list(view, items));
    }
    // Settings supplies the viewport. A nested unbounded scroller mounts every row.
    return ui.col({ pad: 12, gap: 10 }, rows);
  }
}

module.exports = (ctx, host) => {
  const panel = new Device(ctx, host);
  const secrets = new Device(ctx, host);
  ctx.AddSettingsPage({ id: "device", title: "AI DevOps · This device", icon: "aidevops", render: view => panel.render(view, "Projects") });
  ctx.AddSettingsPage({ id: "local-secrets", title: "AI DevOps · Secrets", icon: "aidevops", render: view => secrets.render(view, "Secrets") });
  require("./session-secret.js")(ctx, secrets, secretRows.change);
};
