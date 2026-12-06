// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-access.mjs — who may ask the chat agent for work. A sender's groups come from
// the provisioner's roles, the profile's static users map and (when the agent account may list
// them) live Nextcloud group membership; allowGroups (if set) must include one of them.

const CACHE_MS = 10 * 60000;

export class Access {
  constructor(ctx) {
    this.ctx = ctx;
    this.cache = new Map(); // group -> {at, members:Set|null}
  }

  async groupMembers(group) {
    const entry = this.cache.get(group);
    if (entry && Date.now() - entry.at <= CACHE_MS) return entry.members;
    // Listing members needs admin rights; without them rely on provisioner roles.
    const members = await this.ctx.nc.groupMembers(group).then((m) => new Set(m), () => null);
    this.cache.set(group, { at: Date.now(), members });
    return members;
  }

  async groupsOf(user) {
    const { state, cfg } = this.ctx;
    const groups = new Set([...(state.roles?.[user] || []), ...(cfg.users?.[user] || [])]);
    for (const g of cfg.allowGroups || []) {
      if ((await this.groupMembers(g))?.has(user)) groups.add(g);
    }
    return [...groups];
  }

  /** {ok, groups} for a Talk message's sender; only user accounts can be authorised. */
  async check(msg) {
    if (msg.actorType !== "users") return { ok: false, groups: [] };
    const allow = this.ctx.cfg.allowGroups || [];
    const groups = await this.groupsOf(msg.actorId);
    return { ok: !allow.length || groups.some((g) => allow.includes(g)), groups };
  }
}
