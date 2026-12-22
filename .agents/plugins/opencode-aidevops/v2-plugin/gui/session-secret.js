// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
const ui = require("@opencode/ui");

// Assistant prose is untrusted. Recognise names only, never values or command arguments.
function suggestions(text) {
  const names = new Set();
  const pattern = /\baidevops secret (?:set|create)\s+([A-Z][A-Z0-9_]{0,127})|`([A-Z][A-Z0-9_]{0,120}_(?:KEY|TOKEN|SECRET|PASSWORD))`/g;
  for (const match of (text || "").matchAll(pattern)) {
    const name = match[1] || match[2];
    const after = text.slice(match.index + match[0].length);
    if (/^[\w=-]|^\s*=/.test(after) || name === "AIDEVOPS_ACTIVE_TENANT" || name === "NAME") continue;
    names.add(name);
  }
  return [...names];
}

module.exports = (ctx, panel, change) => {
  const app = ctx.GetService("App");
  const timeline = ctx.GetService("Timeline");
  const toast = ctx.GetService("Toast");
  const updated = ctx.CreateSignal();
  timeline.Changed.Connect(() => updated.Fire());
  const localSession = id => Boolean(id && panel.host.local() && id === app.Route().sessionId);

  function save(id, names) {
    if (!localSession(id)) return;
    change(panel, null, {
      name: names.length === 1 ? names[0] : "",
      current: () => localSession(id),
      notify: message => toast.Info("Save Secret", message),
    });
  }

  ctx.AddSlot({ id: "save-secret", at: "composer.before", render(view, props) {
    updated.Version();
    const id = props.sessionId;
    if (!localSession(id)) return null;
    const turns = timeline.Turns(id);
    const last = turns[turns.length - 1];
    if (last?.role !== "assistant" || !last.completed) return null;
    const names = suggestions(last.text);
    if (!names.length) return null;
    return ui.row({ gap: 8, align: "center" }, [
      ui.button({ key: "save-secret-action", text: "Save Secret", size: "small",
        onPress: view.Handler(() => save(id, names)) }),
      ui.text(names.length === 1 ? names[0] : "Choose a name", { truncate: true, shrink: true, color: "text-muted" }),
    ]);
  } });

  // The message menu supplies full text even when the host shortened the summary.
  const allowed = message => message?.role === "assistant" && localSession(message.sessionId);
  ctx.AddMenuItem({
    id: "save-message-secret", menu: "session.message", title: "Save Secret",
    when: (_, message) => allowed(message),
    run: (_, message) => {
      if (allowed(message)) save(message.sessionId, suggestions(message.text));
    },
  });
};
