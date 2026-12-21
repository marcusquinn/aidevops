// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
const plugin = require("@opencode/plugin");
const ui = require("@opencode/ui");
const antigravity = require("./acp.js");

module.exports = plugin.defineWindow(ctx => {
  const processService = ctx.GetService("Process");
  const layout = ctx.GetService("Layout");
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
    const out = await processService.RunAsync({ ...spec(args), timeout: 45 });
    if (!out.ok) throw new Error("Check aidevops on PATH, the local service and project eligibility.");
    return JSON.parse(out.stdout);
  }

  function load(tab, mutation) {
    const request = ++serial;
    const dir = directory();
    message = "Loading…";
    confirm = "";
    refresh();
    task.spawn(async () => {
      try {
        if (mutation) await invoke(mutation);
        if (tab === "Projects") {
          projects = await invoke(["projects"]);
        } else if (tab === "Pulse") {
          const result = await invoke(["routines", dir]);
          if (request !== serial) return;
          jobs = result;
          jobRoot = dir;
        } else {
          const result = await invoke(["quota", dir]);
          quota = Object.keys(result).map(key => key + ": " + (result[key] == null ? "unknown" :
            Math.round(result[key] * 100) + "%")).join(" · ");
        }
        if (request === serial) message = mutation ? "Request completed. List refreshed." : "";
      } catch (error) {
        if (request === serial) message = error.message;
      }
      refresh();
    });
  }

  function open(tab) {
    if (!local()) return;
    page = tab;
    message = "";
    confirm = "";
    layout.OpenPanel("desk");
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

  function projectRows(view, limit) {
    const q = search.Text().toLowerCase();
    return projects.filter(p => p.name.toLowerCase().includes(q)).slice(0, limit).map(p =>
      row([ui.frame({ w: 3, h: 20, fill: ui.hex(p.colour) }, []),
        button(view, (p.pinned ? "Pinned · " : "") + p.name, () => {
          if (local()) layout.OpenDraft({ directory: p.directory });
        })]));
  }

  function pulseRows(view) {
    if (jobRoot !== directory()) return [text("Refresh in a registered Pulse project.")];
    if (!jobs.length) return [text("No enabled routines in this project.")];
    return jobs.map(job => {
      const action = (label, cmd) => mutate(view, label + " " + job.id,
        [cmd, jobRoot, job.id, ...(cmd === "sync" ? ["--session", app.Route().sessionId] : [])]);
      const controls = [action("Run", "run")];
      if (["available", "drift"].includes(job.mirror)) controls.push(action("Sync receipt", "sync"));
      if (job.mirror === "active") controls.push(action("Pause receipt", "pause"));
      if (job.mirror === "paused") controls.push(action("Resume receipt", "resume"));
      return ui.col({ pad: 10, gap: 5, fill: "surface-1" }, [
        text(job.id + " · " + job.repeat + " " + job.timezone),
        text((job.last_status || "No result") + " " + (job.last_attempt || "")),
        text("Automation: " + job.mirror + (job.next ? " · next " + job.next : "")), row(controls),
      ]);
    });
  }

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
      text("Workflow · AMOLED, sessions by project, pin and snooze actions, hide forever, bottom terminal, wrapping, file manager and agent notifications."),
      row([profile(view, "workflow", "Review"), profile(view, "workflow", "Restore")]),
      text("Experimental · Readability, tiles, media, model roles, snooze, sources and rewind."),
      row([profile(view, "experimental", "Review"), profile(view, "experimental", "Restore")]),
      text("Antigravity · Disable data collection in Antigravity settings. ACP uses the official CLI with telemetry disabled; cloud processing still applies."),
    ]);
  }
  ctx.AddSettingsPage({ id: "preferences", title: "AI DevOps", render: settings });
  ctx.AddSettingsPage({ id: "local-device", title: "AI DevOps", page: "servers", render() {
    changed.Version();
    return local() && device ? text("Local device · " + device) : null;
  } });
  ctx.AddSlot({ id: "machine", at: "sidebar.section", render(view) {
    changed.Version();
    if (!local()) return null;
    return ui.col({ gap: 5, pad: 6 }, [text(device || "AI DevOps"),
      row([button(view, "Projects", () => open("Projects")), button(view, "agy", () => open("Antigravity"))]),
      ...projectRows(view, 3)]);
  } });
  ctx.AddSlot({ id: "device", at: "session.header", render() {
    changed.Version();
    return local() && device ? text(device) : null;
  } });
  ctx.AddPanel({ id: "desk", title: "AI DevOps", width: 440,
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
        const missing = projects.filter(p => p.status === "pending").length;
        items.push(ui.field({ editor: search, placeholder: "Search " + projects.length + " projects", clearable: true }),
          row([button(view, "Refresh", () => load(page)), button(view, "Preferences", () => layout.OpenSettings("preferences"))]));
        if (missing) items.push(mutate(view, "Fill " + missing + " missing colours", ["colours"]));
        items.push(ui.col({ scrollY: true, grow: 1, gap: 4 }, projectRows(view, projects.length)));
      } else {
        items.push(text("Only Pulse runs routines. Automations sample the latest result."),
          button(view, "Refresh", () => load(page)), ui.col({ scrollY: true, grow: 1, gap: 10 }, pulseRows(view)));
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
        projects = await invoke(["projects"]);
      } catch { message = "Local companion unavailable. Check aidevops on PATH."; }
      refresh();
    });
  }
  app.RouteChanged.Connect(() => {
    confirm = "";
    if (!device && local()) connect();
  });
  connect();
});
