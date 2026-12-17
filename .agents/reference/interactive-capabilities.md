---
description: Portable on-demand capability discovery under the Build+ coordinator
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# Interactive capabilities

Build+ is the default interactive coordinator in every host. Start with the
user's objective, not an agent-selection question. Keep one owner for delivery,
verification and completion; consulting a guide does not transfer ownership.

## Portable catalogue

The canonical catalogue is `subagent-index.toon`: its root agent rows give names,
source files, purposes, workload tiers and triggers. `reference/domain-index.md`
maps task intent to deeper guidance. These files, not a host's picker, are the
discovery surface for Claude, OpenCode, Codex and Antigravity alike.

Use `scripts/subagent-index-helper.sh profiles` to list guides and worker
targets, or `profiles audio` to narrow the result and show declared routes.
The unfiltered view reads only the index; neither command activates tools.

1. Search the index by intent or name, then read the matching canonical root
   guide and its relevant specialist entry points before acting. Do not load
   every domain prompt into the initial conversation.
2. Reading guidance is always distinct from invocation. Invoke only a subagent
   actually listed by the current runtime, within `reference/agent-routing.md`.
   A catalogue name is not a callable Task type; a missing Task type does not
   make the underlying guidance unavailable.
3. Before relying on an external provider, use
   `scripts/capability-readiness-helper.py route` per its help and the matching
   service guide. Discovery is not installed tooling, authentication or readiness.
4. Direct headless execution requires a trusted dispatch brief and the existing
   worker guards. Hidden specialist primaries remain registered for that route;
   reading their guides grants no dispatch, publication or permission authority.

## Routes that stay narrow

Do not delegate ordinary work just to select a domain. Use the existing bounded
specialist routes when they improve evidence or supply tools. MCP activation,
operator allowlists, permission boundaries and single-owner full-loop delivery
are unchanged. For browsers follow `tools/browser/browser-automation.md`: prefer
API or bounded DOM/ARIA reads; otherwise isolated Playwright is the default.
When a user in an OpenCode V2 Desktop session (especially attached to a remote
`opencode2` service) wants to see or visually interact with the page, use
OpenCode Desktop's built-in in-app `browser` tool (load the `browser` skill;
Code Mode `tools.browser.*`), since host-side headed Playwright opens on the
host out of view. Everyday-browser pairing uses `opencode-browse` only when
explicitly requested; Playwriter is a separate route used only when named. Do
not add a catalogue or readiness round trip to every browser action.

## Reversible specialist visibility

OpenCode generations keep domain profiles in `primary` mode for direct workers,
but hide generated specialist profiles from the interactive picker by default.
Build+ remains visible and selected when a usable definition exists. To restore
the full specialist picker persistently across `aidevops update` and OpenCode V2
service restarts, set `runtime.opencode.specialist_visibility` to `"show"` in
`~/.config/aidevops/settings.json` (`settings-helper.sh set runtime.opencode.specialist_visibility show`),
then restart OpenCode (`opencode2 service restart` on V2) and regenerate V1
config when using V1; set it back to `"hide"` to return to the default.
`AIDEVOPS_SPECIALIST_VISIBILITY=show|hide` remains supported as an environment
override (`env > settings.json > hide`). No profiles or worker registrations are
deleted by this preference. Note: standalone specialist main agents may be
deprecated in future if Build+ proves capable enough of pulling domain guides on
demand for its tasks.

Both configuration writers refresh exact generated definitions, including older
definitions without a visibility field, but preserve same-name operator changes.
A local `opencode.json.aidevops-profiles.json` sidecar records the last generated
definitions, distinguishing preference changes from even visibility-only operator
edits. Missing or invalid sidecars never establish ownership of a customized
profile. Operator/project profiles take precedence in runtime registration too.
Customized profiles retain their own visibility and permissions; change them
explicitly rather than using the generated-profile preference. A hidden or
non-primary operator Build+ keeps the native fallback available.

Antigravity exposes Build+ as the default main agent and retains specialist
subagents. Codex and Claude follow shared guidance without requiring a profile
picker. Host adapters do not advertise catalogue entries as ready providers.
