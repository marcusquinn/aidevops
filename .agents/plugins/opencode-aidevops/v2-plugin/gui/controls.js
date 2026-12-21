// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
const ui = require("@opencode/ui");

function permissionButtons(view, a, actions) {
  const { button, text } = actions;
  const p = a.permission;
  const raw = p.call.rawInput;
  const detail = raw ? JSON.stringify(raw) : "Arguments unavailable";
  const complete = raw && typeof raw === "object" && Object.keys(raw).length && detail.length <= 1200;
  return [text("Permission requested: " + p.call.title), text(detail.slice(0, 1200)),
    button(view, "Deny", () => actions.answer(a, p, false)),
    button(view, "Cancel", () => actions.cancel(a)),
    ...(complete ? [button(view, "Allow once", () => actions.answer(a, p, true))] : [])];
}

module.exports = (view, a, actions) => {
  const { button, input } = actions;
  if (a.permission) return permissionButtons(view, a, actions);
  if (a.busy) return [button(view, "Cancel", () => actions.cancel(a))];
  const rows = [];
  for (const option of a.options.filter(o => o.id === "model" || o.id === "thought_level")) {
    const choices = (option.options || []).filter(o => typeof o.value === "string" &&
      (option.id !== "model" || /^gemini-/i.test(o.value)));
    if (!choices.length) continue;
    const next = choices[(choices.findIndex(o => o.value === option.currentValue) + 1) % choices.length];
    rows.push(button(view, (option.name || option.id) + ": " + option.currentValue + " ›",
      () => actions.configure(a, option, next.value)));
  }
  rows.push(ui.field({ editor: input, multiline: true, placeholder: "Only this text goes to agy",
    onSubmit: view.Handler(() => actions.send(a)) }), button(view, "Send to Gemini", () => actions.send(a)));
  return rows;
};

module.exports.quota = result => Object.keys(result).map(key => key + ": " +
  (result[key] == null ? "unknown" : Math.round(result[key] * 100) + "%")).join(" · ");
