// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// The system clipboard receives a literal command with an identifier, never a value.
const valid = name => typeof name === "string" && /^[A-Z_][A-Z0-9_]{0,127}$/.test(name);

function inventory(stdout) {
  const data = JSON.parse(stdout);
  if (data.version !== 1 || !Array.isArray(data.secrets)) throw new Error("Unknown inventory");
  return data.secrets.filter(item => valid(item.name)).map(item => ({
    name: item.name, status: item.status === "configured" ? "configured" : "check locally",
  }));
}

function copy(panel, name, action) {
  if (!panel.host.local() || panel.tab !== "Secrets" || !valid(name)) return;
  if (action !== "set" && action !== "rm") return;
  panel.system.CopyText("aidevops secret " + action + " " + name);
  panel.reset("Command copied. Review and run in your own terminal, then refresh here.");
}

function instructions(panel, view) {
  const { text, button } = panel.host;
  const rows = [text("Names only. Never type values here. Copy a command and use a private terminal for hidden input or removal confirmation.")];
  const name = panel.search.Text().trim();
  if (valid(name) && !panel.items.some(item => item.name === name)) {
    rows.push(button(view, "Copy set command for " + name, () => copy(panel, name, "set")));
  }
  return rows;
}

function row(panel, view, item) {
  const { text, button, row: actions } = panel.host;
  return require("@opencode/ui").col({ gap: 4 }, [text(item.name + " · " + item.status), actions([
    button(view, "Copy update command", () => copy(panel, item.name, "set")),
    button(view, "Copy removal command", () => copy(panel, item.name, "rm")),
  ])]);
}

module.exports = { inventory, instructions, row };
