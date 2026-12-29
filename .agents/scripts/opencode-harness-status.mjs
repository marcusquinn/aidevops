// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Local, read-only verification. Never open a session, call a provider, emit
// instruction text/paths, or treat an adapter version as policy delivery.
import { homedir } from "node:os";
import { join, isAbsolute } from "node:path";
import { readFileSync, statSync, realpathSync } from "node:fs";
import { instructionDigest, primaryDigest } from "../plugins/opencode-aidevops/v2-harness.mjs";
import { loadV2PrimaryProfiles } from "../plugins/opencode-aidevops/v2-agent-profiles.mjs";
import { loadV2CustomPrimaryProfiles } from "../plugins/opencode-aidevops/v2-custom-primary-profiles.mjs";

const home = homedir();
const root = join(home, ".aidevops");
const core = "core/instructions";
const unknown = "unverifiable";

function session(args) {
  if (!args.length) return process.env.OPENCODE_SESSION_ID;
  if (args.length === 1) return args[0];
  const [flag, profile, room] = args;
  if (args.length !== 3 || flag !== "--room" || !/^[a-z0-9][a-z0-9-]{0,40}$/.test(profile)) return;
  const file = join(root, ".agent-workspace/chat-agent", profile, "state.json");
  const rooms = Object.values(JSON.parse(readFileSync(file, "utf8")).rooms).filter(r => r.name === room);
  if (rooms.length === 1) return rooms[0].sessionId;
}

function documents(db, hash) {
  const row = db.prepare("SELECT value FROM instruction_blob WHERE hash=? AND length(value)<=2097152").get(hash);
  const docs = JSON.parse(row.value);
  if (!Array.isArray(docs) || !docs.length || docs.length > 64 ||
      !docs.every(d => typeof d.path === "string" && typeof d.content === "string")) throw Error("unsupported");
  return docs;
}

// Rebuild the exact native projection, including appended diffs rather than
// pretending the original prefix changed in place. Ignore earlier epochs.
function nativeProjection(db, sid, state, initial) {
  const docs = documents(db, initial);
  const prefix = docs.map(d => `Instructions from: ${d.path}\n${d.content}`).join("\n\n");
  const rows = db.prepare(`SELECT json_extract(data,'$.text') AS text,
    json_extract(data,'$.metadata.instructionDelta."core/instructions"') AS hash
    FROM session_message WHERE session_id=? AND type='system' AND seq BETWEEN ? AND ?
    AND json_type(data,'$.metadata.instructionDelta."core/instructions"') IS NOT NULL
    ORDER BY seq LIMIT 129`).all(sid, state.epoch_start, state.through_seq);
  if (rows.length > 128 || rows.some(r => !r.text || !r.hash)) return;
  if ((rows.at(-1)?.hash ?? initial) !== JSON.parse(state.current_values)[core]) return;
  return instructionDigest(prefix, rows.map(r => r.text));
}

export function sourceStatus(docs, started) {
  let result = "current";
  for (const { path, content } of docs) {
    // Only paths from native instruction blobs, never parsed chat headers.
    if (!isAbsolute(path)) return unknown;
    const stat = statSync(path);
    if (!stat.isFile() || stat.size > 2097152) return unknown;
    if (readFileSync(path, "utf8") === content) continue;
    if (stat.mtimeMs <= started) return "stale";
    result = "pending";
  }
  return result;
}

function primaryStatus(receipt, agentHash) {
  if (!agentHash || agentHash === "-") return unknown;
  const dir = join(root, "agents");
  const profiles = loadV2PrimaryProfiles(dir);
  const profile = profiles.find(p => p.name === receipt.agent) ||
    loadV2CustomPrimaryProfiles(dir, profiles).find(p => p.name === receipt.agent);
  if (!profile) return unknown;
  return primaryDigest(profile.system) === agentHash ? "current" : "stale";
}

function checkInstructions(db, sid, state, latest, digest) {
  const projected = nativeProjection(db, sid, state, JSON.parse(state.initial_values)[core]);
  if (!projected) return unknown;
  if (digest !== projected) return "stale";
  return sourceStatus(documents(db, JSON.parse(state.current_values)[core]), latest.time_created);
}

export function report(db, ledger, sid) {
  const result = { instructions: unknown, primary: unknown };
  const state = db.prepare("SELECT * FROM instruction_state WHERE session_id=?").get(sid);
  if (!state) return result;
  const latest = db.prepare(`SELECT id,seq,time_created FROM session_message
    WHERE session_id=? AND type='assistant' ORDER BY seq DESC LIMIT 1`).get(sid);
  if (!latest || latest.seq < state.through_seq || latest.seq < state.epoch_start) {
    return { ...result, instructions: "pending" };
  }
  const receipt = ledger.prepare(`SELECT policy_fingerprint,agent FROM llm_requests
    WHERE session_id=? AND message_id=? AND error_type IS NULL AND adapter_version LIKE 'opencode-v2@%'
    ORDER BY id DESC LIMIT 1`).get(sid, latest.id);
  const parsed = /^v2i1:([0-9a-f]{64}):([0-9a-f]{64}|-)$/.exec(receipt?.policy_fingerprint);
  if (!parsed) return result;
  result.primary = primaryStatus(receipt, parsed[2]);
  try {
    result.instructions = checkInstructions(db, sid, state, latest, parsed[1]);
  } catch { /* Unavailable source or unsupported epoch: preserve independent primary evidence. */ }
  return result;
}

function main() {
  let db, ledger;
  try {
    const sid = session(process.argv.slice(2));
    if (!/^ses_[A-Za-z0-9_-]+$/.test(sid)) throw Error("unknown session");
    const data = process.env.AIDEVOPS_OPENCODE_V2_DATA_HOME || join(root, "runtimes/opencode-v2/data");
    const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
    db = new DatabaseSync(join(data, "opencode/opencode.db"), { readOnly: true });
    ledger = new DatabaseSync(join(root, ".agent-workspace/observability/llm-requests.db"), { readOnly: true });
    db.exec("BEGIN");
    console.log(JSON.stringify(report(db, ledger, sid)));
  } catch {
    console.log(JSON.stringify({ instructions: unknown, primary: unknown }));
    process.exitCode = 1;
  } finally {
    db?.close();
    ledger?.close();
  }
}

if (process.argv[1] && realpathSync(process.argv[1]) === import.meta.filename) main();
