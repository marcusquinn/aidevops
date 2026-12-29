// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import { canonicalDigest } from "./team-interface-common.mjs";
import { codeAt, desiredGeneration, generation, readReceipt, writeReceipt } from "./chat-agent-generation.mjs";
import { observeAdapter } from "./chat-agent-adapter.mjs";
import { profileJobs } from "./chat-agent-launchd.mjs";
import { idle, planUpgrade, serializedUpgrade } from "./chat-agent-upgrade.mjs";

// Avoid phase locking to the 5s inbox or 10s watchdog timers.
const interval = 31000;

// Require two consistent observations. Retain a failed replacement across
// bridge crashes; repeated ticks must not become a server restart loop.
export function decision(plan, key, prior) {
  if (plan.manual) return "manual:identity";
  if (!plan.bridge && !plan.server) return "current";
  if (prior?.key !== key) return "pending:stable";
  if (plan.server && prior.attempt === key) return "failed:server";
  return plan.bridge && prior.bridgeAttempt === key ? "failed:bridge" : "apply";
}

function managedHost(ctx, jobs, gate, { record, desired, target }) {
  const previous = jobs.serverPid();
  const client = ctx.oc;
  return {
    client, pause: gate.pause, save: ctx.saveNow,
    ready: () => gate.ready() && idle(ctx.state),
    current: () => jobs.owned() && canonicalDigest(desired()) === canonicalDigest(target),
    beforeRestart: () => record("replacing:server", true),
    replaceServer: () => jobs.replace(client, previous, target),
  };
}

export function evidenceStart(target, prior) {
  return prior?.target === target.version && prior.plugin === target.plugin &&
    Number.isFinite(prior.since) ? prior.since : Date.now();
}

function observations(ctx, target, server, prior) {
  const since = evidenceStart(target, prior);
  const after = Math.max(since, server?.started || 0);
  const evidence = ctx.oc.v2 ? observeAdapter(ctx.state.rooms, target.version, after) : { adapter: "not-v2" };
  return { since, plugin: target.plugin, ...evidence };
}

export function monitorProfile(ctx, profileFile, runtime, gate) {
  const { profile, opencode } = ctx.cfg;
  const root = join(homedir(), ".aidevops/.agent-workspace/chat-agent");
  if (ctx.stateDir !== join(root, profile)) throw new Error("unmanaged state");
  const jobs = profileJobs(profile, ctx.stateDir);
  if (!jobs.owned()) throw new Error("unmanaged bridge");
  const loaded = generation(codeAt(dirname(import.meta.dirname)), runtime, opencode.runtime, ctx.basePrompt);
  const desired = () => desiredGeneration(profileFile, jobs.pinnedRuntime());
  const monitor = new ProfileMonitor({ ctx, jobs, gate, loaded, desired, root });
  setInterval(() => monitor.tick(), interval);
  void monitor.tick();
}

class ProfileMonitor {
  constructor(options) {
    Object.assign(this, options);
    this.file = join(this.ctx.stateDir, "upgrade.json");
    this.prior = readReceipt(this.file);
  }

  save(next) {
    const row = { ...next, pid: process.pid, loaded: this.loaded.version };
    if (JSON.stringify(row) === JSON.stringify(this.prior)) return;
    writeReceipt(this.file, row);
    this.prior = row;
    this.ctx.log(`runtime ${row.status} target=${row.target || "unknown"} adapter=${row.adapter || "unknown"}`);
  }

  async check() {
    const { ctx, jobs, gate, desired, loaded, root, prior } = this;
    const target = desired();
    const server = jobs.receipt();
    if (server && jobs.serverPid() !== server.pid) throw new Error("unconfirmed server generation");
    const evidence = observations(ctx, target, server, prior);
    const plan = planUpgrade(loaded, server, target, evidence.adapter);
    const key = canonicalDigest(target);
    const record = (status, starting = false) =>
      this.recordAction({ status, key, target: target.version, serverPid: server?.pid, ...evidence }, starting);
    const status = decision(plan, key, prior);
    if (status === "current" && !(await ctx.oc.healthy())) return record("deferred:health");
    if (status !== "apply") return record(status);
    const host = managedHost(ctx, jobs, gate, { record, desired, target });
    const result = await serializedUpgrade(join(root, ".maintenance"), host, plan);
    if (plan.server && result === "current") {
      this.recordAction({ status: result, key, target: target.version, serverPid: jobs.serverPid(),
        adapter: "pending", plugin: target.plugin, since: Date.now() });
    } else record(result);
    if (result === "replacing:bridge") gate.exit();
  }

  recordAction(row, starting) {
    this.save({
      ...row,
      attempt: starting ? row.key : this.prior?.attempt,
      bridgeAttempt: row.status === "replacing:bridge" ? row.key : this.prior?.bridgeAttempt,
    });
  }

  async tick() {
    if (this.running) return;
    this.running = true;
    try {
      await this.check();
    } catch {
      // Keep delivering chat when deployment stamps, permissions, the
      // authenticated service or the supervisor cannot be established.
      this.save({ ...this.prior, status: "deferred:unavailable", adapter: "unknown", observed: undefined });
    } finally {
      this.running = false;
    }
  }
}
