// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-inbox.mjs — finds new @mentions (and direct messages) across the agent's
// channels, checks the sender's groups, runs !commands and queues requests for a turn.

import { mentionsUser } from "./chat-agent-talk.mjs";
import { isContent, commandName } from "./chat-agent-text.mjs";
import { short } from "./chat-agent-context.mjs";
import { Access } from "./chat-agent-access.mjs";

const EYES = "👀";

/** Message id to scan after; on first sight only still-unread mentions count, never old history. */
function scanFrom(rs, room) {
  if (rs.seenId) return rs.seenId;
  // A zero read cursor is valid: scan after it so an unread mention in a never-read room is found.
  return room.unreadMention && Number.isFinite(room.lastReadMessage) ? room.lastReadMessage : room.lastMessage?.id || 0;
}

export class Inbox {
  /** turns: {schedule()}; commands: Map<name, (token) => reply> */
  constructor(ctx, turns, commands) {
    this.ctx = ctx;
    this.turns = turns;
    this.commands = commands;
    this.access = new Access(ctx);
    this.polling = false;
    this.pollAgain = false;
    this.lastPoll = 0;
    this.poll = this.poll.bind(this);
  }

  sinceLastPoll() {
    return Date.now() - this.lastPoll;
  }

  /** Scan every channel; a call during a running poll makes it run once more afterwards. */
  async poll() {
    if (this.polling) {
      this.pollAgain = true;
      return;
    }
    this.polling = true;
    try {
      do await this.pollOnce(); while (this.pollAgain);
    } catch (err) {
      this.ctx.log(`poll failed: ${err.message}`);
    } finally {
      this.polling = false;
    }
  }

  async pollOnce() {
    const { nc, log } = this.ctx;
    this.pollAgain = false;
    this.lastPoll = Date.now();
    for (const room of await nc.rooms()) {
      await this.scanRoom(room).catch((e) => log(`scan ${short(room.token)} failed: ${e.message}`));
    }
    await nc.deleteAllNotifications();
    this.ctx.save();
    this.turns.schedule();
  }

  syncRoomMeta(rs, room) {
    if (rs.name !== room.displayName) {
      if (rs.name && rs.sessionId) this.ctx.oc.renameSession(rs.sessionId, this.ctx.cfg.sessionTitlePrefix + room.displayName);
      rs.name = room.displayName;
    }
    rs.type = room.type;
    rs.readOnly = room.readOnly;
  }

  wanted(room, msg) {
    const { ctx } = this;
    if (ctx.isOwn(msg) || !isContent(msg)) return false;
    return (room.type === 1 && ctx.cfg.directMessages) || mentionsUser(msg, ctx.uid);
  }

  async scanRoom(room) {
    const rs = this.ctx.roomState(room.token);
    this.syncRoomMeta(rs, room);
    rs.seenId = scanFrom(rs, room);
    if ((room.lastMessage?.id || 0) <= rs.seenId) return;
    let after = rs.seenId;
    for (let page = 0; page < 20; page++) {
      const msgs = await this.ctx.nc.messagesAfter(room.token, after);
      for (const msg of msgs) {
        if (this.wanted(room, msg)) await this.onMention(room.token, msg);
        // Checkpoint per handled message so a later failure never re-queues an earlier one.
        after = Math.max(after, msg.id);
        rs.seenId = after;
      }
      if (msgs.length < 200) break;
    }
    rs.seenId = after;
    this.ctx.nc.setReadMarker(room.token, after);
  }

  async onMention(token, msg) {
    const { ctx } = this;
    const auth = await this.access.check(msg);
    if (!auth.ok) {
      ctx.log(`mention ${short(token)}#${msg.id} from unauthorised actor ignored`);
      await ctx.post(token, `Sorry @${msg.actorId}, I can only take requests from: ${(ctx.cfg.allowGroups || []).join(", ")}.`, { replyTo: msg.id });
      return;
    }
    const command = this.commands.get(commandName(msg));
    if (command) {
      await ctx.post(token, await command(token), { replyTo: msg.id });
      ctx.save();
      return;
    }
    ctx.nc.react(token, msg.id, EYES);
    const q = (ctx.state.queue[token] ||= []);
    if (!q.some((m) => m.id === msg.id)) q.push({ id: msg.id, actorId: msg.actorId, name: msg.actorDisplayName, groups: auth.groups, at: Date.now() });
    ctx.log(`mention queued ${short(token)}#${msg.id}`);
  }
}
