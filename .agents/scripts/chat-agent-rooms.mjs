// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-rooms.mjs — managed rooms for chat-agent-bridge.mjs. A provisioner command prints
// JSON {rooms:[{key,name,state,description,participants,bots,context}], roles, access}; each room is
// created, renamed, populated, bot-enabled and archived (read-only) to match. Rooms are keyed
// on the provisioner's stable key, so renames and moves keep their channel and history.

import { execFile } from "node:child_process";
import { writeFileSync, renameSync } from "node:fs";
import { join } from "node:path";

const short = (token) => String(token).slice(0, 6);

export function runProvisioner(reconcileCfg) {
  const command = reconcileCfg.command;
  const opts = { maxBuffer: 16 * 1024 * 1024, timeout: 10 * 60000, cwd: reconcileCfg.cwd || undefined };
  return new Promise((resolve, reject) => {
    execFile(command[0], command.slice(1), opts, (err, stdout, stderr) => {
      if (err) return reject(new Error(`${err.message} ${String(stderr).slice(0, 300)}`));
      try {
        resolve(JSON.parse(stdout));
      } catch (e) {
        reject(new Error(`provisioner output is not JSON: ${e.message}`));
      }
    });
  });
}

export class RoomReconciler {
  /** ctx: {nc, state, roomState(token), log, saveNow, stateDir} */
  constructor(ctx) {
    Object.assign(this, ctx);
  }

  async apply(plan) {
    if (plan.roles && typeof plan.roles === "object") this.state.roles = plan.roles;
    // access: {user: [paths relative to the synced files root]} for the broker's file scope.
    if (plan.access && typeof plan.access === "object") {
      this.state.access = plan.access;
      this.state.accessAt = Date.now(); // the broker fails closed when this grows stale
    }
    if (Array.isArray(plan.joined) && plan.joined.length) {
      // The provisioner reports only rooms it newly added the agent to, so each is logged once.
      this.log(`auto-joined ${plan.joined.length} room(s): ${plan.joined.map(short).join(", ")}`);
    }
    if (Array.isArray(plan.would_join)) {
      const candidates = plan.would_join.map(short).join(", ");
      this.log(`auto-join dry run: ${plan.would_join.length} candidate room(s)${candidates ? `: ${candidates}` : ""}`);
    }
    if (Array.isArray(plan.auto_join_errors)) {
      for (const error of plan.auto_join_errors) {
        if (typeof error === "string") this.log(error.replace(/[\r\n]/g, " "));
      }
    }
    this.state.managedMeta ||= {};
    const mine = new Map((await this.nc.rooms()).map((r) => [r.token, r]));
    let changes = 0;
    for (const want of plan.rooms || []) {
      changes += await this.room(want, mine).catch((err) => {
        this.log(`reconcile ${want.key} failed: ${err.message}`);
        return 0;
      });
    }
    this.writeIndex(plan.rooms || []);
    return changes;
  }

  /** rooms-index.json: managed key -> room token, for other tools (e.g. per-room digests). */
  writeIndex(rooms) {
    const index = rooms
      .filter((r) => this.state.managed[r.key])
      .map((r) => ({ key: r.key, token: this.state.managed[r.key], name: r.name, state: r.state }));
    const file = join(this.stateDir, "rooms-index.json");
    writeFileSync(file + ".tmp", JSON.stringify(index, null, 1), { mode: 0o600 });
    renameSync(file + ".tmp", file);
  }

  async room(want, mine) {
    const found = await this.ensure(want, mine);
    if (!found) return 0;
    const { token, room, created } = found;
    this.roomState(token).managedKey = want.key;
    this.state.managedMeta[want.key] = { context: want.context || "", name: want.name };
    const steps = [
      () => this.syncName(token, room, want),
      () => this.syncDescription(token, room, want),
      () => this.syncParticipants(token, want),
      () => this.syncBots(token, want),
      () => this.syncArchive(token, room, want),
    ];
    let changes = created ? 1 : 0;
    for (const step of steps) changes += await step(); // sequential: one room write at a time
    return changes;
  }

  /** Existing room for want.key, or a newly created one; null when an archived room need not exist. */
  async ensure(want, mine) {
    const known = this.state.managed[want.key];
    const room = known ? mine.get(known) || (await this.nc.room(known).catch(() => null)) : null;
    if (room) return { token: known, room, created: false };
    if (known) this.log(`managed room for ${want.key} is gone; recreating`);
    if (want.state === "archived" && !want.createArchived) return null;
    // Record intent first: after a crash between creation and saving the token, adopt the
    // room the server already has instead of creating a duplicate.
    const pending = (this.state.managedPending ||= {});
    const taken = new Set(Object.values(this.state.managed));
    if (pending[want.key]) {
      // Only a room this account owns (participantType 1: it created it) with the planned
      // name; a same-named room a person created and added the agent to is never taken over.
      const orphan = [...mine.values()].find((r) => !taken.has(r.token) && r.participantType === 1
        && (r.displayName === want.name || r.name === want.name));
      if (orphan) {
        this.state.managed[want.key] = orphan.token;
        delete pending[want.key];
        this.saveNow();
        this.log(`adopted room ${short(orphan.token)} for ${want.key} after an interrupted create`);
        return { token: orphan.token, room: orphan, created: false };
      }
    }
    pending[want.key] = Date.now();
    this.saveNow();
    const created = await this.nc.createGroupRoom(want.name);
    delete pending[want.key];
    this.state.managed[want.key] = created.token;
    this.saveNow(); // never risk a duplicate room after a crash
    this.log(`created room ${short(created.token)} for ${want.key}`);
    return { token: created.token, room: created, created: true };
  }

  async syncName(token, room, want) {
    if (room.displayName === want.name || room.name === want.name) return 0;
    await this.nc.renameRoom(token, want.name);
    return 1;
  }

  async syncDescription(token, room, want) {
    if (want.description === undefined || (room.description || "") === want.description) return 0;
    await this.nc.setDescription(token, want.description);
    return 1;
  }

  async syncParticipants(token, want) {
    if (!want.participants?.length) return 0;
    const have = new Set((await this.nc.participants(token)).map((p) => `${p.actorType}:${p.actorId}`));
    const missing = want.participants
      .map((p) => ({ id: p.id, source: p.type === "group" ? "groups" : "users" }))
      .filter((p) => !have.has(`${p.source}:${p.id}`));
    for (const p of missing) {
      await this.nc.addParticipant(token, p.id, p.source)
        .catch((e) => this.log(`add ${p.source}:${p.id} to ${short(token)} failed: ${e.message}`));
    }
    return missing.length;
  }

  async syncBots(token, want) {
    if (!want.bots?.length) return 0;
    const bots = await this.nc.roomBots(token).catch(() => []);
    const disabled = bots.filter((b) => want.bots.includes(b.name) && b.state !== 1);
    for (const bot of disabled) {
      await this.nc.enableBot(token, bot.id).catch((e) => this.log(`enable bot on ${short(token)} failed: ${e.message}`));
    }
    return disabled.length;
  }

  async syncArchive(token, room, want) {
    const archived = want.state === "archived";
    let changes = 0;
    if (Boolean(room.readOnly) !== archived) {
      await this.nc.setReadOnly(token, archived);
      changes++;
    }
    if (Boolean(room.isArchived) !== archived) {
      await this.nc.setArchived(token, archived).catch((e) => this.log(`archive ${short(token)} failed: ${e.message}`));
      changes++;
    }
    return changes;
  }
}
