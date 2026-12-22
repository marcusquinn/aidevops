// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
const ui = require("@opencode/ui");
const anchorKey = "aidevops-nav";

module.exports = (ctx, { local, open, app, layout, text, identity, changed }) => {
  const menu = ctx.GetService("Menu");
  function deviceLabel(prefix) {
    changed.Version();
    const device = identity();
    return local() && device ? text(prefix + device) : null;
  }
  ctx.AddSettingsPage({ id: "local-device", title: "AI DevOps", page: "servers",
    render: () => deviceLabel("Local device · ") });
  ctx.AddSlot({ id: "device", at: "session.header", render: () => deviceLabel("") });

  async function navigate() {
    if (!local()) return;
    const session = Boolean(app.Route().sessionId);
    const choice = await menu.OpenAsync({
      anchorKey, label: "AIDevOps", minWidth: 220,
      items: [
        { id: "Projects", title: "Projects" },
        ...["Antigravity", "Pulse"].map(title => ({
          id: title, title, enabled: session, detail: session ? "" : "Open a session",
        })),
        { id: "local-secrets", title: "Secrets" },
        { id: "device", title: "This device" },
        { id: "workflow-settings", title: "Preferences" },
      ],
    });
    if (!choice || !local()) return;
    if (["local-secrets", "device", "workflow-settings"].includes(choice)) layout.OpenSettings(choice);
    else if (choice === "Projects" || app.Route().sessionId) open(choice);
  }

  ctx.AddSlot({ id: "machine", at: "sidebar.section", render(view) {
    if (!local()) return null;
    // Desktop replaces the slot root's key. Anchor the menu to the child instead.
    return ui.col({ w: "full" }, [
      ui.row({
        key: anchorKey, role: "button", label: "AIDevOps", focusable: true,
        w: "full", h: 28, px: 8, gap: 8, align: "center", justify: "start",
        radius: 6, hover: "surface-hover", menuTrigger: true,
        onPress: view.Handler(() => task.spawn(navigate)),
      }, [ui.icon("aidevops", { size: 16 }), ui.text("AIDevOps", { size: 13, color: "text-muted" })]),
    ]);
  } });
};
