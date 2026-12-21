// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
const ui = require("@opencode/ui");

module.exports = ({ app, mutate, text, row }) => (view, jobs, jobRoot, current) => {
  if (jobRoot !== current) return [text("Refresh in a registered Pulse project.")];
  if (!jobs.length) return [text("No enabled routines in this project.")];
  return jobs.map(job => {
    const action = (label, cmd) => mutate(view, label + " " + job.id,
      [cmd, jobRoot, job.id, ...(cmd === "sync" ? ["--session", app.Route().sessionId] : [])]);
    const controls = [action("Run", "run")];
    if (["available", "drift"].includes(job.mirror)) controls.push(action("Sync receipt", "sync"));
    if (job.mirror === "active") controls.push(action("Pause receipt", "pause"));
    if (job.mirror === "paused") controls.push(action("Resume receipt", "resume"));
    const next = job.next ? " · next " + new Date(job.next).toISOString().slice(0, 16).replace("T", " ") + " UTC" : "";
    return ui.col({ pad: 10, gap: 5, fill: "surface-1" }, [
      text(job.id + " · " + job.repeat + " " + job.timezone),
      text((job.last_status || "No result") + " " + (job.last_attempt || "")),
      text("Automation: " + job.mirror + next), row(controls),
    ]);
  });
};
