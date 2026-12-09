// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-prompt.mjs — builds a turn's prompt: the channel messages not yet delivered to the
// session (each exactly once; an oversize chunk keeps its newest part inline and the whole
// chunk in a transcript file), the mention(s) to answer, and the per-channel system prompt.

import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { isContent, transcriptLine, fitToBudget, charCount } from "./chat-agent-text.mjs";
import { short } from "./chat-agent-context.mjs";

const RULES = [
  "Each turn delivers, once, every channel message since your previous turn, then names the mention(s) to answer.",
  "Your final message text is posted to the channel verbatim (Markdown renders). Keep it concise and actionable.",
  "Mention people with @userid and groups with @\"group/Name\" only when they need to act.",
  "Do not ask interactive questions (the question tool is disabled): state what you need from whom in your reply.",
];

export class PromptBuilder {
  constructor(ctx) {
    this.ctx = ctx;
  }

  /** Channel messages after afterId up to uptoId inclusive, oldest first, minus bridge posts. */
  async undelivered(token, afterId, uptoId) {
    const out = [];
    let after = afterId;
    // Cover the whole interval: the caller advances deliveredId to uptoId, so a capped scan would drop messages for good.
    while (after < uptoId) {
      const msgs = await this.ctx.nc.messagesAfter(token, after);
      const next = msgs.reduce((max, m) => Math.max(max, m.id), after);
      out.push(...msgs.filter((m) => m.id <= uptoId && isContent(m) && !this.ctx.isBridgePost(m)));
      if (msgs.length < 200 || next === after) break;
      after = next;
    }
    return out;
  }

  /** [preface, transcript]: the whole chunk inline when within budget, else its newest part + a file. */
  transcript(token, turnId, msgs, bootstrap) {
    const { cfg, fileLabel, stateDir } = this.ctx;
    const lines = msgs.map((m) => transcriptLine(m, fileLabel));
    const preface = bootstrap
      ? "This is your first turn in this channel. Full channel history so far (oldest first):"
      : "New channel messages since your previous turn (oldest first):";
    const budget = bootstrap ? cfg.bootstrapMaxChars : cfg.chunkMaxChars;
    if (charCount(lines) <= budget) return [preface, lines.join("\n") || "(no new messages)"];
    const file = join(stateDir, "transcripts", `${token}-${turnId}.md`);
    writeFileSync(file, lines.join("\n") + "\n", { mode: 0o600 });
    const kept = fitToBudget(lines, budget);
    return [`${preface}\n(${lines.length - kept.length} earlier messages omitted here; full transcript of this chunk: ${file})`, kept.join("\n")];
  }

  text(turn, msgs, bootstrap) {
    const asks = turn.mentions.map((m) => `#${m.id} from @${m.actorId} (${m.name}; groups: ${(m.groups || []).join(", ") || "none"})`);
    return [`[chat-agent turn:${turn.id}]`, ...this.transcript(turn.token, turn.id, msgs, bootstrap), "", `Answer the mention(s):\n${asks.join("\n")}`].join("\n");
  }

  async roomContext(token) {
    const { nc, uid, state, log } = this.ctx;
    const lines = [];
    try {
      const room = await nc.room(token);
      lines.push(room?.description && `Channel description: ${room.description}`);
      const all = await nc.participants(token);
      const people = all.filter((p) => p.actorType === "users" && p.actorId !== uid).map((p) => `@${p.actorId} (${p.displayName})`);
      const groups = all.filter((p) => p.actorType === "groups").map((p) => `@"group/${p.actorId}"`);
      lines.push(people.length && `Participants: ${people.join(", ")}`, groups.length && `Groups: ${groups.join(", ")}`);
    } catch (err) {
      log(`room context ${short(token)} unavailable: ${err.message}`);
    }
    lines.push(state.managedMeta?.[this.ctx.roomState(token).managedKey]?.context);
    return lines.filter(Boolean).join("\n");
  }

  async system(token, turn) {
    const { cfg, uid, basePrompt, broker } = this.ctx;
    const who = `You are ${cfg.displayName || uid} (Nextcloud user @${uid}), an AI team member answering in the Nextcloud Talk channel "${this.ctx.roomState(token).name}" (${cfg.nextcloud.url}/call/${token}).`;
    const brokerSection = broker && turn ? broker.promptSection(turn) : "";
    return [basePrompt.trim(), "## Chat channel", who, await this.roomContext(token), ...RULES, brokerSection].filter(Boolean).join("\n\n");
  }
}
