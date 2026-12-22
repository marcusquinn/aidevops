// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Only names may enter UI state. A new value goes from the masked dialog to stdin.
const valid = name => typeof name === "string" && /^[A-Z][A-Z0-9_]{0,127}$/.test(name);

function names(data) {
  if (data.version !== 1 || !Array.isArray(data.secrets)) throw new Error("Unknown inventory");
  return data.secrets.filter(item => valid(item.name)).map(item => ({
    name: item.name, status: item.status === "configured" ? "configured" : "check locally",
  }));
}

function inventory(stdout) {
  return names(JSON.parse(stdout));
}

function creationProblem(data, name) {
  if (data.backends?.gopass !== "available") return "Set up gopass before creating a secret. No plaintext fallback is used.";
  if (names(data).some(item => item.name === name)) return "That name already exists. Nothing was changed.";
  return "";
}

function copyUpdate(panel, item) {
  if (!panel.host.local() || !panel.items.includes(item) || !valid(item.name)) return;
  panel.system.CopyText("aidevops secret set " + item.name);
  panel.reset("Command copied. Check aidevops secret status before running it in a private terminal: set can fall back to plaintext.");
}

async function create(panel, active, initial) {
  const name = await panel.dialog.PromptAsync({
    title: initial === undefined ? "New secret" : "Save Secret", initial,
    body: "Review or edit the name only. You’ll enter its value next.",
    placeholder: "SERVICE_API_KEY", confirmLabel: "Next",
  });
  if (name == null || !active()) return "";
  if (!valid(name) || name === "AIDEVOPS_ACTIVE_TENANT") return "Use a non-reserved name starting with A–Z, then uppercase letters, numbers or underscores (128 characters maximum).";
  const inventoryText = await panel.run(["secret", "inventory"]);
  if (!active()) return "";
  return creationProblem(JSON.parse(inventoryText), name) || storeNew(panel, active, name);
}

async function storeNew(panel, active, name) {
  const value = await panel.dialog.PromptAsync({
    title: "Save Secret",
    body: "Enter a single-line value for " + panel.host.wrapName(name) + ". It will be saved in gopass on this device.",
    secret: true, confirmLabel: "Create secret",
  });
  if (value == null || !active()) return "";
  if (!value.trim() || /[\r\n\0]/.test(value)) return "Enter one non-empty line. Nothing was stored.";
  panel.message = "Saving…";
  panel.host.changed.Fire();
  const result = await panel.process.RunAsync({
    program: "aidevops", args: ["secret", "create", name], stdin: value, timeout: 60,
  });
  if (!result.ok) throw new Error("Creation not verified");
  return "Created " + panel.host.wrapName(name) + ".";
}

async function remove(panel, active, item) {
  if (!panel.items.includes(item) || !valid(item.name) || item.status !== "configured") return "";
  const confirmed = await panel.dialog.ConfirmAsync({
    title: "Delete secret?",
    body: "Remove " + panel.host.wrapName(item.name) + " from local stores, the active credentials file and the registry? Services using it may stop working. This does not revoke the provider key.",
    confirmLabel: "Delete secret", cancelLabel: "Cancel", destructive: true,
  });
  if (!confirmed || !active() || !panel.items.includes(item)) return "";
  panel.message = "Deleting…";
  panel.host.changed.Fire();
  await panel.run(["secret", "rm", item.name, "--yes"]);
  return "Deleted " + panel.host.wrapName(item.name) + ".";
}

function change(panel, item, session) {
  if (panel.busy || !panel.host.local()) return;
  const generation = ++panel.generation;
  const active = () => generation === panel.generation && panel.host.local() && (!session || session.current());
  const report = message => {
    panel.reset(message);
    if (session) session.notify(message);
  };
  panel.busy = true;
  panel.message = "";
  panel.host.changed.Fire();
  task.spawn(async () => {
    try {
      if (!active()) return;
      const message = item ? await remove(panel, active, item) : await create(panel, active, session?.name);
      if (!active() || !message) return;
      if (panel.tab === "Secrets") {
        const items = inventory(await panel.run(["secret", "inventory"]));
        if (!active()) return;
        panel.items = items;
      }
      report(message);
    } catch {
      if (active()) {
        panel.items = [];
        report("Could not verify the change. Check the local store and refresh before retrying.");
      }
    } finally {
      if (generation === panel.generation) {
        panel.busy = false;
        panel.host.changed.Fire();
      }
    }
  });
}

function createButton(panel, view) {
  return require("@opencode/ui").button({
    key: "new-secret", text: "New secret", variant: "primary", size: "small",
    disabled: panel.busy, onPress: view.Handler(() => change(panel)),
  });
}

function row(panel, view, item) {
  const ui = require("@opencode/ui");
  const { button, row: actions } = panel.host;
  const controls = [button(view, "Copy update command", () => copyUpdate(panel, item))];
  if (item.status === "configured" && item.name !== "AIDEVOPS_ACTIVE_TENANT") {
    controls.push(ui.button({
      key: "delete-" + item.name, text: "Delete", label: "Delete " + item.name, variant: "danger", size: "small",
      disabled: panel.busy, onPress: view.Handler(() => change(panel, item)),
    }));
  }
  const name = panel.host.wrapName(item.name);
  const label = item.status === "configured" ? name : name + " · Check locally";
  return ui.row({ key: "entry-" + item.name, gap: 8, align: "center", wrap: true }, [
    ui.text(label, { w: 170, grow: 1, wrap: true, size: 13 }),
    actions(controls),
  ]);
}

module.exports = { inventory, createButton, row, change };
