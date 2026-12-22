// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
const plugin = require("@opencode/plugin");
const ui = require("@opencode/ui");
const antigravity = require("./acp.js");

module.exports = plugin.defineWindow(ctx => {
  const processService = ctx.GetService("Process");
  const layout = ctx.GetService("Layout");
  const dialog = ctx.GetService("Dialog");
  const server = ctx.GetService("Server");
  const app = ctx.GetService("App");
  const changed = ctx.CreateSignal();
  const search = ctx.CreateEditor();
  const refresh = () => changed.Fire();
  const text = value => ui.text(String(value), { size: 13, wrap: true });
  const button = (view, label, run) => ui.button({ text: label, size: "small", onPress: view.Handler(run) });
  const row = items => ui.row({ gap: 6, wrap: true, align: "center" }, items);
  const spec = args => ({ program: "aidevops", args: ["opencode-desktop", "companion", ...args] });
  const local = () => server.IsLocal() && app.Platform !== "windows";
  const directory = () => app.Route().directory || ctx.GetService("Composer").Directory();
  const acp = antigravity(ctx, refresh, dir => processService.Spawn({
    ...spec(["acp", dir]), keepStdin: true,
  }), button, text);
  let device = "";
  let projects = [];
  let jobs = [];
  let jobRoot = "";
  let quota = "";
  let message = "";
  let confirm = "";
  let page = "Projects";
  let serial = 0;
  search.Changed.Connect(refresh);

  async function invoke(args) {
    if (!local()) throw new Error("Select the local OpenCode server.");
    const out = await processService.RunAsync({ ...spec(args), timeout: args[0] === "run" ? 3660 : 45 });
    if (!out.ok) throw new Error("Check aidevops on PATH, the local service and project eligibility.");
    return JSON.parse(out.stdout);
  }

  function load(tab, mutation) {
    const request = ++serial;
    const dir = tab === "Projects" ? "" : directory();
    message = "Loading…";
    confirm = "";
    refresh();
    task.spawn(async () => {
      try {
        const change = mutation ? await invoke(mutation) : { outcome: "" };
        const args = { Projects: ["projects"], Pulse: ["routines", dir], Antigravity: ["quota", dir] };
        const result = await invoke(args[tab]);
        if (request !== serial) return;
        if (tab === "Projects") {
          projects = result;
        } else if (tab === "Pulse") {
          jobs = result;
          jobRoot = dir;
        } else {
          quota = require("./controls.js").quota(result);
        }
        message = change.outcome ?? "Request completed. List refreshed.";
      } catch (error) {
        if (request === serial) message = error.message;
      }
      refresh();
    });
  }

  function open(tab) {
    if (!local()) return;
    ++serial;
    page = tab;
    message = "";
    confirm = "";
    if (tab === "Projects" && !app.Route().sessionId) dialog.Open("projects");
    else layout.OpenPanel("desk");
    if (tab !== "Antigravity") load(tab);
    refresh();
  }

  function mutate(view, label, args) {
    const key = JSON.stringify(args);
    return button(view, confirm === key ? "Confirm: " + label : label, () => {
      if (confirm === key) load(page, [...args, "--apply"]);
      else { confirm = key; refresh(); }
    });
  }

  // Give Rune soft breaks without altering search, accessibility or actions.
  const wrapName = label => label.replace(/[-_./]|[A-Za-z0-9]{16}/g, "$&\u200b");

  function projectRows(view, picker) {
    const q = search.Text().toLowerCase();
    return projects.filter(p => p.name.toLowerCase().includes(q)).map(p => {
      const label = (p.pinned ? "Pinned · " : "") + p.name;
      return ui.row({
        role: "button", label, focusable: true, w: "full", gap: 9, py: 5, pr: 6,
        align: "stretch", radius: 5, hover: "surface-hover",
        onPress: view.Handler(() => {
          if (!local()) return;
          if (picker) dialog.Close();
          layout.OpenDraft({ directory: p.directory });
        }),
      }, [
        ui.frame({ w: 3, minH: 18, fill: ui.hex(p.colour) }, []),
        ui.text(wrapName(label), { grow: 1, shrink: true, minW: 0, wrap: true, size: 13, lineHeight: 18 }),
      ]);
    });
  }

  function projectList(view, picker = false) {
    const missing = projects.filter(p => p.status === "pending").length;
    const actions = [button(view, "Refresh", () => load("Projects"))];
    if (missing) actions.push(mutate(view, "Fill " + missing + " missing colours", ["colours"]));
    const rows = projectRows(view, picker);
    if (!rows.length && !message) rows.push(text(projects.length ? "No matching projects." : "No registered projects."));
    return [
      ui.field({ editor: search, label: "Search projects", placeholder: "Search " + projects.length + " projects", clearable: true }),
      row(actions),
      ui.col({ scrollY: true, grow: 1, gap: 4 }, rows),
    ];
  }

  const pulseRows = require("./pulse.js")({ app, mutate, text, row });

  function profile(view, group, verb) {
    return button(view, verb + " " + group, () => {
      if (!local()) return;
      layout.OpenDraft({ directory: directory(), prompt:
        "Use aidevops_desktop_profile with the " + group + " group and live rune.settings_get in Code Mode. " +
        (verb === "Restore" ? "Preview restore." : "Audit and show only the proposed changes.") +
        " Filter to the planner's fields in Code Mode. Never print or persist raw preferences. Ask before applying; " +
        "on approval re-check, use rune.settings_set with only the returned patch and read back. " +
        (verb === "Restore" ? "Verify restoration." : "Use record with filtered before and verified live after only on success.") });
    });
  }

  function settings(view) {
    changed.Version();
    return ui.col({ gap: 12, pad: 12 }, [
      text(device || "Local Desktop"), text("Review a preset in a new draft. No settings change until you approve."),
      text("Workflow · OpenMono interface, AMOLED, sessions by project, pin and snooze actions, hide forever, wrapping, file manager and agent notifications. Applying this preset leaves terminal placement unchanged."),
      row([profile(view, "workflow", "Review"), profile(view, "workflow", "Restore")]),
      text("Experimental · Readability, tiles, media, model roles, snooze, sources and rewind."),
      row([profile(view, "experimental", "Review"), profile(view, "experimental", "Restore")]),
      text("Antigravity · Disable data collection in Antigravity settings. ACP uses the official CLI with telemetry disabled; cloud processing still applies."),
    ]);
  }
  // "preferences" resolves to Desktop's own General page before plugin pages.
  ctx.AddSettingsPage({ id: "workflow-settings", title: "AI DevOps", icon: "aidevops", render: settings });
  require("./device.js")(ctx, { local, text, wrapName, button, row, identity: () => device, changed });
  require("./navigation.js")(ctx, { local, open, app, layout, text, identity: () => device, changed });
  ctx.AddDialog({ id: "projects", title: "Projects", size: "large", render(view) {
    changed.Version();
    if (!local()) return text("Select the local server.");
    const items = [ui.dialogHeader({ title: "Projects", description: device })];
    if (message) items.push(text(message));
    return ui.col({ h: "full", gap: 9, pad: 12 }, [...items, ...projectList(view, true)]);
  } });
  ctx.AddPanel({ id: "desk", title: "AIDevOps", icon: "aidevops", width: 440,
    onClose: () => acp.stop(),
    render(view, props) {
      changed.Version();
      if (!local()) return text("Select the local server.");
      const items = [row(["Projects", "Antigravity", "Pulse"].map(tab =>
        button(view, tab, () => open(tab)))), text(page + " · " + device)];
      if (message) items.push(text(message));
      if (page === "Antigravity") {
        items.push(button(view, "Check quota", () => load(page)), text(quota),
          ...acp.render(view, props.sessionId, directory()));
      } else if (page === "Projects") {
        items.push(...projectList(view));
      } else {
        items.push(text("Only Pulse runs routines. Automations sample the latest result."),
          button(view, "Refresh", () => load(page)), ui.col({ scrollY: true, grow: 1, gap: 10 },
            pulseRows(view, jobs, jobRoot, directory())));
      }
      return ui.col({ w: "full", h: "full", gap: 9, pad: 12 }, items);
    },
  });
  for (const [name, tab] of [["agy", "Antigravity"], ["projects", "Projects"], ["pulse", "Pulse"], ["quotas", "Antigravity"]]) {
    ctx.AddCommand({ id: name, title: "AI DevOps: " + (name === "quotas" ? "Antigravity quotas" : tab),
      slash: { name }, requiresSession: true, enabled: local, run: () => {
        open(tab);
        if (name === "quotas") load(tab);
      } });
  }
  function connect() {
    if (!local()) return;
    task.spawn(async () => {
      try {
        const info = await invoke(["device"]);
        device = info.name + " · " + info.version;
      } catch { device = ""; }
      refresh();
    });
  }
  app.RouteChanged.Connect(() => {
    confirm = "";
    if (!device && local()) connect();
  });
  connect();
});
