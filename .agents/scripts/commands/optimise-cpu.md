---
description: Find wasted CPU in apps, AI sessions, workers and builds without reducing useful throughput
agent: Build+
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

Read `~/.aidevops/agents/tools/terminal/optimise-cpu.md` and follow its investigation and approval rules. Use `~/.aidevops/agents/workflows/optimise-cpu.md` for the matching platform's measurements. Resolve both from the trusted agent installation, not the project being audited.

Request: `$ARGUMENTS` (scope and options, never a shell command).

- `/optimise-cpu` — read-only audit of the visible system and current project, if any.
- `/optimise-cpu host` — apps, services, AI harnesses and framework workers, without a repository audit.
- `/optimise-cpu repo` — current project and its workloads only.
- `/optimise-cpu repo --apply R1` — recheck and apply only the named, previously reviewed reversible change. Without that plan, audit first. Never forward `--apply` to other tools.
