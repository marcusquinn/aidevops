// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { join } from "node:path";
import { readBoundedRegularFile } from "./team-interface-roster-binding.mjs";

// GH#42818: shutdown can interrupt delivery of session.shell.ended itself.
// No checkout text, shell arguments or authority enter the prompt.
const NOTICE = "Interactive full-loop submission stopped before handoff. Check full-loop-helper.sh status --json, local HEAD, remote branch and existing PRs before continuing. Do not replay a shell command or dispatch a worker.";

function belongsToSession(marker, sessionID) {
  const owner = marker.session === sessionID && Number.isSafeInteger(marker.pid) && marker.pid > 0;
  const identity = /^run-[\w-]+$/.test(marker.run_id) && /^[0-9a-f]{40}$/.test(marker.head);
  const knownStage = ["committed", "pushed"].includes(marker.stage) ||
    (marker.stage === "pr-observed" && /^[1-9]\d*$/.test(marker.pr));
  return owner && identity && knownStage;
}

function awaitingHandoff(root, run) {
  const state = readBoundedRegularFile(join(root, "full-loop.local.state"), 1024 * 1024, "loop").contents;
  const fields = new Set(state.split(/^---$/m, 2)[1]?.split("\n"));
  const required = [`run_id: "${run}"`, "active: true", "headless: false", 'pr_number: ""', "executor_status: initialized-only"];
  return required.every((line) => fields.has(line));
}

function processGone(pid) {
  try {
    process.kill(pid, 0);
    return false;
  } catch (error) {
    return error.code === "ESRCH";
  }
}

export function createSubmissionNotice(directory, headless, restricted) {
  if (headless || restricted) return () => {};
  const root = join(directory, ".agents", "loop-state");
  let notified;
  return ({ prompt, sessionID }) => {
    if (!sessionID || typeof prompt?.text !== "string") return;
    try {
      const marker = JSON.parse(readBoundedRegularFile(join(root, "full-loop.submission.json"), 2048, "submission").contents);
      if (!belongsToSession(marker, sessionID)) return;
      const key = `${marker.run_id}:${marker.pid}`;
      if (key !== notified && processGone(marker.pid) && awaitingHandoff(root, marker.run_id)) {
        prompt.text += `\n\n[${NOTICE}]`;
        notified = key;
      }
    } catch {
      // Missing, obsolete or malformed local evidence is not a restart signal.
    }
  };
}
