// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-text.mjs — pure text helpers for chat-agent-bridge.mjs: transcript lines,
// file labels with local paths, chunk budgets, Talk message splitting, turn reply detection.

import { renderMessage } from "./chat-agent-talk.mjs";
import { messageText } from "./chat-agent-opencode.mjs";

export const TALK_MAX = 30000;
const CONTENT_TYPES = new Set(["comment", "voice-message", "record-audio", "record-video"]);

export function fmtTime(ts) {
  return new Date(ts * 1000).toISOString().replace("T", " ").slice(0, 16);
}

/** Local path for a path relative to the agent's Nextcloud files root, via config pathMap. */
export function localPathFor(pathMap, ncPath) {
  const p = String(ncPath || "").replace(/^\/+/, "");
  for (const m of pathMap || []) {
    const remote = m.remote.replace(/^\/+|\/+$/g, "");
    if (p === remote || p.startsWith(remote + "/")) return m.local + p.slice(remote.length);
  }
  return "";
}

/** fileLabel(param) for renderMessage: name plus local path and link when known. */
export function fileLabeller(pathMap) {
  return (p) => {
    const extra = [localPathFor(pathMap, p.path) && `local: ${localPathFor(pathMap, p.path)}`, p.link].filter(Boolean);
    return extra.length ? `📎 ${p.name} (${extra.join("; ")})` : `📎 ${p.name}`;
  };
}

export function isContent(msg) {
  return !msg.systemMessage && (!msg.messageType || CONTENT_TYPES.has(msg.messageType));
}

function actorLabel(msg) {
  if (msg.actorType === "users") return `${msg.actorDisplayName || msg.actorId} (@${msg.actorId})`;
  if (msg.actorType === "bots") return `${msg.actorDisplayName || "bot"} [bot]`;
  return `${msg.actorDisplayName || msg.actorId} [${msg.actorType}]`;
}

export function transcriptLine(msg, fileLabel) {
  const reply = msg.parent?.id ? ` ↩#${msg.parent.id}` : "";
  return `[#${msg.id} ${fmtTime(msg.timestamp)}${reply}] ${actorLabel(msg)}: ${renderMessage(msg, { fileLabel })}`;
}

/**
 * "!name" command after any leading mentions, lower-cased, or undefined. Uses the raw message,
 * where mentions are {mention-…} placeholders: rendered display names can contain spaces.
 */
export function commandName(msg) {
  const text = String(msg.message ?? "").replace(/^\s*(\{mention-[^}]+\}\s*)+/, "");
  return text.match(/^!(\w+)/)?.[1]?.toLowerCase();
}

export function splitForTalk(text) {
  const out = [];
  let rest = text;
  while (rest.length > TALK_MAX) {
    let cut = rest.lastIndexOf("\n\n", TALK_MAX);
    if (cut < TALK_MAX / 2) cut = rest.lastIndexOf("\n", TALK_MAX);
    if (cut < TALK_MAX / 2) cut = TALK_MAX;
    out.push(rest.slice(0, cut));
    rest = rest.slice(cut).trimStart();
  }
  if (rest) out.push(rest);
  return out;
}

/** Newest lines that fit within budget characters, oldest first. */
export function fitToBudget(lines, budget) {
  const kept = [];
  let size = 0;
  for (let i = lines.length - 1; i >= 0 && size + lines[i].length < budget; i--) {
    kept.unshift(lines[i]);
    size += lines[i].length + 1;
  }
  return kept;
}

export function charCount(lines) {
  return lines.reduce((n, l) => n + l.length + 1, 0);
}

/** Index of the user message that carried this turn's marker, newest first; -1 if absent. */
export function turnUserIndex(messages, turnId) {
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i];
    if (m.info?.role === "user" && messageText(m).includes(`[chat-agent turn:${turnId}`)) return i;
  }
  return -1;
}

/**
 * Outcome of an idle session for a turn whose prompt is at msgs[idx]:
 * {kind:"none"} no assistant reply yet, {kind:"error", name}, {kind:"empty"}, {kind:"answer", text}.
 */
export function idleOutcome(msgs, idx) {
  const after = msgs.slice(idx + 1).filter((m) => m.info?.role === "assistant");
  const last = after[after.length - 1];
  if (!last) return { kind: "none" };
  if (last.info?.error) return { kind: "error", name: last.info.error.name || "error" };
  const text = after.map(messageText).filter(Boolean).pop() || "";
  return text ? { kind: "answer", text } : { kind: "empty" };
}
