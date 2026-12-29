<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# Checking a running session's instructions

Run `node ~/.aidevops/agents/scripts/opencode-harness-status.mjs` inside a V2
session, pass `ses_…` explicitly, or use `--room <profile> "Room name"` for a
managed Talk session. This local read-only check uses the managed V2 database
(`AIDEVOPS_OPENCODE_V2_DATA_HOME` can select another data home). No model call,
room message, compaction, prompt rewrite or session reset is needed.

`instructions` compares the latest assistant step's observed core prefix and
native system changes with OpenCode's current instruction epoch, then checks
the recorded local files. `primary` independently checks the managed agent's
observed prompt against the deployed definition. A version receipt alone never
counts. Only digests enter `llm_requests.policy_fingerprint`.

- `current`: the observed and expected instructions match.
- `pending`: a newer file or instruction update awaits a request.
- `stale`: a mismatch. Compare again after a normal turn.
- `unverifiable`: missing evidence, unsupported source or operator-owned agent.

OpenCode appends changed ambient guidance on the next request. At a prompt
boundary the plugin compares the session's managed primary with its validated
deployed definition. Only a change requests native agent reload; operator
overrides remain untouched. There is no duplicate injection, automatic service
restart or synthetic turn. If a primary is deleted or invalid, the plugin
cannot distinguish intentional removal from an incomplete deployment. It keeps
the current registration rather than silently switching agents or permissions.
Restore a valid definition or explicitly reload after confirming the removal.

Newly discovered files, nested read reminders, Talk's separate per-turn prompt,
and provider-side processing are outside this check. Use the bridge's `status`
for its profile prompt; see [native rules](https://opencode.ai/docs/instructions).
