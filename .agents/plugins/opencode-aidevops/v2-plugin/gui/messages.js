// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Inbound ACP. Never service filesystem, terminal or unknown client requests.
function reply(a, msg, { stop, append }) {
  const callback = a.pending[msg.id];
  delete a.pending[msg.id];
  if (!callback) return;
  if (!msg.error) return callback(msg.result || {});
  if (!a.id) return stop("Cannot open ACP conversation. Check agy login or start a new one.");
  a.busy = false;
  a.permission = null;
  append(a, "\nRequest rejected by Antigravity (" + msg.error.code + ").\n");
}

function update(a, params, { append, repaint }) {
  if (params.sessionId !== (a.id || a.resume)) return;
  const change = params.update || {};
  const kind = change.sessionUpdate;
  if (kind === "agent_message_chunk" || kind === "user_message_chunk") {
    if (change.content?.type === "text") append(a, change.content.text);
  } else if (kind === "config_option_update") {
    a.options = change.configOptions || [];
    repaint();
  } else if (kind === "tool_call") append(a, "\nTool: " + change.title + "\n");
}

function permission(a, id, params, { write, repaint }) {
  const once = (params.options || []).find(o => o.kind === "allow_once");
  const current = a.id && params.sessionId === a.id && !a.permission;
  if (current && once && params.toolCall) {
    a.permission = { id, option: once.optionId, call: params.toolCall };
    repaint();
  } else write(a, { id, result: { outcome: { outcome: "cancelled" } } });
}

module.exports = (a, msg, protocol) => {
  const params = msg.params || {};
  if (msg.workspace && !a.initialized) {
    a.initialized = true;
    protocol.begin(a, msg.workspace);
  } else if (!msg.method) reply(a, msg, protocol);
  else if (msg.method === "session/update") update(a, params, protocol);
  else if (msg.id != null) {
    if (msg.method === "session/request_permission") permission(a, msg.id, params, protocol);
    else protocol.write(a, { id: msg.id, error: { code: -32601, message: "Unsupported client request" } });
  }
};
