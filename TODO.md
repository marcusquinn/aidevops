<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->
<!-- markdownlint-disable-file -->

# TODO

Project task tracking for aidevops framework.

Compatible with [todo-md](https://github.com/todo-md/todo-md), [todomd](https://github.com/todomd/todo.md), [taskell](https://github.com/smallhadroncollider/taskell), [Beads](https://github.com/steveyegge/beads), and TOON-enhanced parsing.

## Format

**Human-readable:**

```markdown
- [ ] tXXX Task description @owner #tag ~4h (ai:2h test:1h read:30m) logged:2025-01-15
  - [ ] tXXX.1 Subtask ~2h blocked-by:tYYY
    - [ ] tXXX.1.1 Sub-subtask ~1h
  - [ ] tXXX.2 Another subtask ~1h blocks:tZZZ
- [x] tYYY Completed task ~2h actual:1.5h logged:2025-01-10 completed:2025-01-15
- [-] tZZZ Declined task
```

**Recurring routines:**

```markdown
## Routines

- [x] r001 Weekly SEO rankings export repeat:weekly(mon@09:00) ~30m run:custom/scripts/seo-export.sh
- [x] r002 Daily health check repeat:daily(@06:00) ~2m run:custom/scripts/health-check.sh
- [ ] r003 Monthly content calendar review repeat:monthly(1@09:00) ~15m agent:Content
- [x] r004 Nightly repo triage repeat:cron(15 2 * * *) ~20m agent:Build+
- [x] r005 Daily worktree cleanup repeat:daily(@03:00) ~5m run:scripts/worktree-helper.sh clean --auto --force-merged
- [x] r006 Hourly stub-title issue scanner repeat:cron(15 * * * *) ~2m run:custom/scripts/r-stub-title-scan.sh
```

**Task ID format:**

- `t001` - Top-level task
- `t001.1` - Subtask of t001
- `t001.1.1` - Sub-subtask of t001.1
- IDs are stable and never reused

**Routine ID format:**

- `r001` - Top-level recurring routine definition
- `r002` - Another recurring routine definition
- `r`-prefix IDs distinguish routines from `t`-prefix tasks
- IDs are stable and never reused

**Dependency fields:**

- `blocked-by:t001,t002` - This task cannot start until t001 and t002 are done
- `blocks:t003,t004` - Completing this task unblocks t003 and t004
- `parent:t001` - This is a child of t001 (implicit from indentation)

**Time fields:**

- `~estimate` - Total time estimate with optional breakdown `(ai:Xh test:Xh read:Xm research:Xm)`
- `actual:` - Actual time spent (recorded at commit/release)
- `logged:` - When task was added
- `started:` - When branch was created (work began)
- `completed:` - When task was marked done

**Routine fields:**

- `[x]` - Routine enabled; pulse/schedulers may dispatch it
- `[ ]` - Routine disabled or paused; pulse skips it
- `repeat:` - Human-readable schedule: `daily(@HH:MM)`, `weekly(day@HH:MM)`, `monthly(N@HH:MM)`, or `cron(expr)`
- `run:` - Script path relative to `~/.aidevops/agents/` for pure-script routines that should run without LLM tokens
- `agent:` - Agent name for LLM-backed routines dispatched via `headless-runtime-helper.sh`
- Dispatch rule: `run:` wins over `agent:` when both are present
- Default dispatch: if neither field is set, use `run:custom/scripts/{routine-name}.sh` when that script exists, otherwise `agent:Build+`

**Assignment fields:**

- `assignee:identity` - Who claimed the task (set by `supervisor-helper.sh claim`, identity = `AIDEVOPS_IDENTITY` or `user@host`)
- `@owner` - Who is responsible for the task (separate from assignee — future feature)

**Machine data:** TOON blocks in HTML comments (invisible when rendered).

<!--TOON:meta{version,format,updated}:
2.0,todo-md+toon+beads,2025-12-21T16:00:00Z
-->

## Routines

- [x] r-gh-audit-scan Scan gh-audit.log for anomalies repeat:daily(@09:00) run:scripts/gh-audit-anomaly-helper.sh scan
- [x] r040 Knowledge review gate — classify inbox items by trust, auto-promote or review-file repeat:cron(*/15 * * * *) ~1m run:scripts/knowledge-review-helper.sh tick
- [x] r041 Knowledge enrichment — extract structured fields from freshly-promoted sources repeat:cron(*/30 * * * *) ~2m run:scripts/document-enrich-helper.sh tick
- [x] r042 Knowledge index build — incremental PageIndex tree across corpus repeat:cron(*/60 * * * *) ~2m run:scripts/knowledge-index-helper.sh build
- [x] r044 IMAP mailbox polling — fetch new emails to _knowledge/inbox/ repeat:cron(*/10 * * * *) ~1m run:scripts/email-poll-helper.sh tick
- [x] r043 Case deadline alarming — classify open-case deadlines, fire gh-issue + ntfy alarms by stage repeat:cron(*/15 * * * *) ~1m run:scripts/case-alarm-helper.sh tick
- [x] r045 Email filter tick: auto-attach matched email sources to cases repeat:cron(*/15 * * * *) run:scripts/email-filter-helper.sh tick
- [x] r046 Canonical-recovery sweep — re-attempt failed git pull/stash for repos with active advisory files (t3027) repeat:cron(*/10 * * * *) ~1m run:scripts/canonical-recovery-routine.sh tick
- [ ] r047 Knowledge collector freshness — execute due read-only sources and emit content-free health repeat:cron(*/10 * * * *) ~2m run:scripts/knowledge-collector-routine.sh run
- [ ] r-runtime-audit Runtime health audit — surface operational regressions invisible to the supervisor LLM (counter trends, process leaks, deploy mtime drift, log novelty, stuck pulse state) (t3072) repeat:cron(*/30 * * * *) ~2m run:scripts/runtime-health-audit-helper.sh --apply
- [x] r-buzz-worktrees Buzz agent-home maintenance — relock persistent Buzz worktrees in the _worktrees-buzz base and report orphan, missing, legacy-location or unpublished-commit homes (GH#41521) repeat:daily(@03:30) ~1m run:scripts/team-interface-buzz-worktree.sh maintain
- [ ] r-php-cve-watch PHP CVE-2026-109618/109619 patch watch — read-only 2-hourly check of owner hosting PHP builds and app packages; private status in the agent workspace; disabled 2026-10-29: all hosts patched repeat:cron(0 */2 * * *) timezone:UTC ~3m run:custom/scripts/r-php-cve-watch.sh

## Ready

Tasks with no open blockers - ready to work on. Use `/ready` to refresh this list.

<!-- This section is MANUALLY MAINTAINED, not auto-generated. todo-ready.sh
     (the /ready command) is read-only — it queries this file, never writes.
     Completed entries here ([x] tNNN) are an intentional in-place convention
     pending t2060 (move-on-completion). Bot reviewers: please don't flag the
     "auto-generated, may be overwritten" pattern — it does not apply. -->

<!--TOON:ready[0]{id,desc,owner,tags,est,logged}:
-->

- [x] t19539 Stop git worktree list consumers from fetching, gc-ing or removing relocated private retirement trees #type:bug tier:standard assignee:alex-solovyev ref:GH#41503 logged:2026-12-05 -> [todo/tasks/t19539-brief.md] pr:#41538 completed:2026-12-05

- [x] t19535 Write guard ignores local_only and tells operators to use a route that cannot complete #auto-dispatch #priority:medium #type:bug tier:standard ref:GH#41475 logged:2026-12-05 -> [todo/tasks/t19535-brief.md] pr:#41891 completed:2026-12-07

- [x] t19519 worker-watchdog still picks its scheduler backend from a systemctl --user exit code #auto-dispatch #priority:medium #type:bug tier:standard ref:GH#41361 logged:2026-12-04 -> [todo/tasks/t19519-brief.md] pr:#41363 completed:2026-12-05

- [x] t19500 Follow-up to PR #41257: scheduler enable failure can abort setup.sh, and the shared systemd host check is unused #auto-dispatch #priority:high #type:bug tier:standard ref:GH#41260 logged:2026-12-03 -> [todo/tasks/t19500-brief.md] pr:#41269 completed:2026-12-03

- [x] t19501 Pre-push typecheck blocks instead of deferring when the JS package manager itself is absent #auto-dispatch #priority:medium #type:bug tier:standard ref:GH#41261 pr:#41265 logged:2026-12-03 -> [todo/tasks/t19501-brief.md] completed:2026-12-03

- [x] t19502 AIDEVOPS_SCHEDULER overrides the backend only in three helpers, not in setup, migrations, pulse or deferred jobs #auto-dispatch #priority:medium #type:bug tier:thinking ref:GH#41262 logged:2026-12-03 -> [todo/tasks/t19502-brief.md] pr:#41289 completed:2026-12-03

- [x] t19498 Linux scheduler detection must read the host, not one systemctl --user status call #auto-dispatch #priority:high #type:bug tier:standard ref:GH#41251 logged:2026-12-03 -> [todo/tasks/t19498-brief.md] pr:#41257 completed:2026-12-03







- [x] t18783 OpenCode 2.x migration-readiness checks (V2 parity tracker) #feat #parent-task ref:GH#35902 logged:2026-10-29 -> [todo/tasks/t18783-brief.md] verified:2026-12-10 completed:2026-12-10










































<!-- t2189 follow-ups (filed 2026-04-18 from PR #19682 session) -->



















<!-- t2207 / PR #19821 follow-ups (filed 2026-04-19 from simplification-gate session) -->




















- [-] t2103 feat(pulse): pre-dispatch no-op validator for auto-generated issues — new `pre-dispatch-validator-helper.sh` with a `validate <issue> <slug>` subcommand that runs a registered validator for the issue's generator type in a fresh checkout before spawning a worker. Exit 0=dispatch, 10=falsified+close, 20=validator-error+warn+dispatch. First validator: ratchet-down (runs `complexity-scan-helper.sh ratchet-check . 5`, returns 10 on "No ratchet-down available"). Generator identification via hidden body marker `<!-- aidevops:generator=ratchet-down -->`. Defense-in-depth layer — workers ignored "Worker triage responsibility" prompt rule on #19024, so moving the check before dispatch makes it deterministic. Extensible to quality-debt, review-followup, contribution-watch as follow-ups. Requires research to find the right dispatch hook point. New helper + new test harness + docs in `reference/pre-dispatch-validators.md`. #enhancement #pulse #auto-dispatch #interactive ~3h tier:standard ref:GH#19038 logged:2026-04-15 -> [todo/tasks/t2103-brief.md] declined:2026-07-06






































































## Backlog


- [ ] Reusable protected repository metrics rollout checklist and live validation #docs #plan #deferred #interactive logged:2026-10-12 -> [todo/tasks/tasks-protected-metrics-rollout.md] — Saved brief only; no worker dispatch or downstream changes authorized.












- [ ] GH#17804 fix(upgrade-planning): extracts template placeholders (tXXX/tYYY/tZZZ) from ## Format section as real tasks — discovered during webapp upgrade 2026-04-08, upgrade reverted. Fix: section-aware parser or numeric-ID filter. #bug #planning #tooling #regression #auto-dispatch ~1h ref:GH#17804 logged:2026-04-08 tier:simple
- [ ] GH#17806 fix(upgrade-planning): loses ### subsection headers in Backlog — semantic data loss, flattens all groups into one pile. Fix: preserve ### headers verbatim OR make upgrade minimal (only add TOON header, skip body rewrite). #bug #planning #tooling #data-loss #auto-dispatch ~2h ref:GH#17806 logged:2026-04-08 tier:standard
- [ ] GH#17807 fix(schedulers): `aidevops update` exits 1 due to unbound variable at schedulers.sh line 613 — update succeeds but exit code breaks CI/automation wrappers. Fix: add ${VAR:-default} or fix typo. #bug #tooling #shell #ci #auto-dispatch ~30m ref:GH#17807 logged:2026-04-08 tier:simple










### Windows Platform Support


### Repo Hygiene


### Setup/Update Bugs


### Context Token Optimization

Session baseline grew from ~9.5k tokens (Mar 1) to ~21.8k tokens (Mar 27) in prompt files alone. Total session cost ~39k tokens before first user message. Target: reduce back toward ~25k total baseline.






### Runtime Parity (Claude Code CLI + OpenCode)


### SEO/GEO Agent Intelligence


### Native Prospecting and Reddit SEO Workbench


### Product Agent Refactoring


### Email System — Phase 1: Foundation (IMAP/SMTP + Composition)


### Email System — Phase 2: Intelligence + Actions


### Email System — Phase 3: Cold Outreach (API Platforms)


### Email System — Phase 4: Polish + Advanced


### Email System — Phase 5: Email Address Verification


### Runtime Testing Setup


### Hosting Platform Agents




























































































<!--TOON:backlog[90]{id,desc,owner,tags,est,est_ai,est_test,logged,status,blocked_by,blocks,parent}:
t215,Accessibility & contrast testing — WCAG compliance for websites + emails,,accessibility|testing|wcag|plan,2.5h,2h,25m,2026-02-10T00:00Z,pending,,,
t215.1,Create services/accessibility/accessibility-audit.md,,accessibility|testing|wcag,15m,12m,3m,2026-02-10T00:00Z,pending,,,t215
t215.2,Create accessibility-audit-helper.sh,,accessibility|testing|shell,25m,20m,5m,2026-02-10T00:00Z,pending,,,t215
t215.3,Playwright contrast extraction — computed style analysis,,accessibility|contrast|playwright,20m,15m,5m,2026-02-10T00:00Z,pending,,,t215
t215.4,WAVE API integration — comprehensive accessibility analysis,,accessibility|wave|api,15m,12m,3m,2026-02-10T00:00Z,pending,,,t215
t215.5,Enhance pagespeed.md — surface Lighthouse accessibility,,accessibility|pagespeed|lighthouse,15m,12m,3m,2026-02-10T00:00Z,pending,,,t215
t215.6,Email accessibility checks — integrate into email agents,,accessibility|email|wcag,15m,12m,3m,2026-02-10T00:00Z,pending,,,t215
t215.7,Update AGENTS.md subagent-index.toon cross-references,,accessibility|docs,10m,8m,2m,2026-02-10T00:00Z,pending,,,t215
t216,Orphaned PR scanner — run eagerly after worker evaluation,,bugfix|supervisor|self-improvement,1.5h,1h,30m,2026-02-10T00:00Z,pending,,,
t217,Worker prompt — enforce Task tool parallelism for independent subtasks,,enhancement|supervisor|efficiency,1h,45m,15m,2026-02-10T00:00Z,pending,,,
t218,Verification proof-logs — structured audit trail for task completion trust,,enhancement|supervisor|verification,2h,1.5h,30m,2026-02-10T00:00Z,pending,,,
t219,PR lifecycle — faster merge pipeline with parallel CI + review triage,,enhancement|supervisor|throughput,1.5h,1h,30m,2026-02-10T00:00Z,pending,t218,,
t137,Test Matrix bot end-to-end with matrix.marcusquinn.com,,testing|matrix|agents,30m,20m,10m,2026-02-07T00:00Z,pending,,,
t104,Install script integrity hardening (replace curl|sh with verified downloads),,security|supply-chain|plan,1.5h,45m,30m,2026-02-03T00:00Z,pending,,,
t105,Remove eval in ampcode-cli.sh (use arrays + whitelist formats),,security|shell,15m,10m,5m,2026-02-03T00:00Z,pending,,,
t106,Replace eval in system-cleanup.sh find command construction with safe args,,security|shell,1h,45m,15m,2026-02-03T00:00Z,pending,,,
t107,Avoid eval-based export in credential-helper.sh; use safe output/quoting,,security|shell,1h,45m,15m,2026-02-03T00:00Z,pending,,,
t108,Dashboard token storage hardening (avoid localStorage; add reset/clear flow),,security|dashboard|plan,1h,30m,20m,2026-02-03T00:00Z,pending,,,
t121,Fix template deploy head usage error (invalid option -z),,setup|deploy|bugfix,30m,0m,0m,2026-02-03T00:00Z,completed,2026-02-06T00:00Z,,
t122,Resolve awk newline warnings during setup deploy (system-reminder),,setup|deploy|bugfix,45m,30m,15m,2026-02-03T00:00Z,pending,,,
t123,Resolve DSPy dependency conflict (gepa) in setup flow,,python|dspy|deps,45m,0m,0m,2026-02-03T00:00Z,completed,,,
t109,Parallel Agents & Headless Dispatch,,plan|agents|parallel|headless|dispatch|matrix|memory,3d,1.5d,1d,2026-02-03T00:00Z,in_progress,,,
t109.1,Document headless dispatch patterns,,agents|headless|dispatch,4h,4h,,2026-02-03T00:00Z,completed,,,t109
t109.2,Create runner-helper.sh,,agents|scripts|dispatch,4h,4h,,2026-02-03T00:00Z,completed,,,t109
t109.3,Memory namespace integration,,memory|agents,3h,3h,,2026-02-03T00:00Z,completed,t109.2,,t109
t109.4,Matrix bot integration (optional),,matrix|chat|dispatch,6h,6h,,2026-02-03T00:00Z,pending,t109.2,,t109
t109.5,Documentation & examples,,docs|agents,3h,3h,,2026-02-03T00:00Z,completed,t109.1|t109.2|t109.3,,t109
t110,Cron agent for scheduled task management,,tools|automation|agents,3h,2h,45m,2026-02-04T00:00Z,done,,,
t111,Objective runner with safety guardrails,,tools|automation|agents,1.5h,1h,20m,2026-02-04T00:00Z,pending,,,
t112,VoiceInk to OpenCode via macOS Shortcut,,tools|voice|automation,15m,10m,5m,2026-02-04T00:00Z,in_progress,,,
t113,iPhone Shortcut for voice dispatch to OpenCode,,tools|voice|mobile,15m,10m,5m,2026-02-04T00:00Z,pending,,,
t114,Pipecat STS integration with OpenCode,,tools|voice|ai,30m,20m,5m,2026-02-04T00:00Z,pending,,,
t115,OpenCode server subagent documentation,,docs|tools|ai-assistants,2h,1.5h,20m,2026-02-04T00:00Z,done,,,
t116,Self-improving agent system,,plan|agents|self-improvement|automation,6h,4h,1.5h,2026-02-04T00:00Z,done,,,
t116.1,Review phase - pattern analysis from memory,,agents|memory|analysis,1.5h,1.5h,,2026-02-04T00:00Z,done,,,t116
t116.2,Refine phase - generate and apply improvements,,agents|refactor,2h,2h,,2026-02-04T00:00Z,done,t116.1,,t116
t116.3,Test phase - isolated OpenCode sessions,,agents|testing,1.5h,1.5h,,2026-02-04T00:00Z,done,t116.2,,t116
t116.4,PR phase - privacy-filtered contributions,,agents|git|privacy,1h,1h,,2026-02-04T00:00Z,done,t116.3|t117,,t116
t117,Privacy filter for public PRs,,security|tools|privacy,3h,2h,45m,2026-02-04T00:00Z,done,,t116.4,
t118,Agent testing framework with OpenCode sessions,,tools|testing|agents,1.5h,1h,20m,2026-02-04T00:00Z,pending,,,
t124,Add Tirith terminal security guard for homograph/injection attacks,,security|tools|terminal,20m,15m,3m,2026-02-03T00:00Z,pending,,,
t073,Document Extraction Subagent & Workflow,,plan|document-extraction|docling|extractthinker|presidio|pii|local-llm|privacy,1h,30m,20m,2026-01-25T01:00Z,pending,,,
t073.1,Implementation (all subagents + scripts),,document-extraction,30m,30m,,2026-01-25T01:00Z,pending,,,t073
t073.2,Integration Testing,,document-extraction|testing,30m,,30m,2026-01-25T01:00Z,pending,t073.1,,t073
t068,Multi-Agent Orchestration & Token Efficiency,,plan|orchestration|tokens|agents|mailbox|toon|compaction,5d,3d,1d,2026-01-23T00:00Z,in_progress,,,
t068.1,Custom System Prompt (prompts/build.txt),,orchestration|tokens,2h,1.5h,30m,,2026-01-23T00:00Z,completed,,,t068
t068.2,Compaction Plugin (opencode-aidevops-plugin),,orchestration|plugin|compaction,4h,3h,1h,,2026-01-23T00:00Z,completed,t068.1,,t068
t068.3,Lossless AGENTS.md Compression,,tokens|compression|toon,3h,2h,30m,30m,2026-01-23T00:00Z,completed,t068.1,,t068
t068.4,TOON Mailbox System (mail-helper.sh),,orchestration|mailbox|toon,4h,3h,1h,,2026-01-23T00:00Z,completed,,,t068
t068.5,Agent Registry & Worker Mailbox Awareness,,orchestration|agents|mailbox,3h,2h,30m,30m,2026-01-23T00:00Z,completed,t068.4,,t068
t068.6,Stateless Coordinator (coordinator-helper.sh),,orchestration|coordinator,4h,3h,30m,30m,2026-01-23T00:00Z,completed,t068.4|t068.5,,t068
t068.7,Model Routing (subagent YAML frontmatter),,agents|models|optimization,2h,1.5h,30m,,2026-01-23T00:00Z,completed,t068.3,,t068
t068.8,TUI Dashboard (extend bdui or new Ink app),,tui|monitoring|visualization,1h,40m,10m,10m,2026-01-23T00:00Z,pending,t068.4|t068.5,,t068
t010,Evaluate Merging build-agent and build-mcp into aidevops,,plan|architecture|agents,4h,2h,1h,1h,2025-12-21T14:00Z,pending,,,
t009,Claude Code Destructive Command Hooks,,plan|claude|git|security,30m,15m,10m,5m,2025-12-21T12:00Z,pending,,,
t008,aidevops-opencode Plugin,,plan,1.5h,45m,30m,15m,2025-12-21T01:50Z,pending,,,
t004,Add Ahrefs MCP server integration,,seo,2d,1d,0.5d,0.5d,2025-12-20T00:00Z,pending,,,
t005,Implement multi-tenant credential storage,,security,5d,3d,1.5d,0.5d,2025-12-20T00:00Z,done,2026-01-24,,
t006,Add Playwright MCP auto-setup to setup.sh,,browser,1d,0.5d,0.5d,,2025-12-20T00:00Z,done,,,
t007,Create MCP server for QuickFile accounting API,,accounting,2h,1h,40m,20m,2025-12-20T00:00Z,pending,,,
t012,OCR Invoice/Receipt Extraction Pipeline,,plan|accounting|ocr|automation,3h,1.5h,1h,30m,2025-12-21T22:00Z,pending,,,
t013,Image SEO Enhancement with AI Vision,,plan|seo|images|ai|accessibility,45m,25m,10m,10m,2025-12-21T23:30Z,pending,,,
t014,Document RapidFuzz library for fuzzy string matching,,tools|context,5m,4m,,1m,2025-12-21T12:00Z,done,,,
t015,Add MinerU subagent as alternative to Pandoc for PDF conversion,,tools|conversion,1h,30m,,30m,2025-12-21T15:00Z,pending,,,
t016,Uncloud Integration for aidevops,,plan|deployment|docker|orchestration,45m,25m,10m,10m,2025-12-21T04:00Z,pending,,,
t017,SEO Machine Integration for aidevops,,plan|seo|content|agents,1.5h,45m,30m,15m,2025-12-21T15:00Z,pending,,,
t018,Enhance Plan+ and Build+ with OpenCode's Latest Features,,plan|opencode|agents|enhancement,3h,1.5h,1h,30m,2025-12-21T04:30Z,pending,,,
t020,Git Issues Bi-directional Sync (GitHub GitLab Gitea),,plan|git|sync,3h,1.5h,1h,30m,2025-12-21T16:30Z,completed,2026-02-08T00:00Z,2026-02-08T00:00Z,
t021,Auto-mark tasks complete from commit messages in release,,workflow|automation,2h,1h,30m,30m,2025-12-22T05:00Z,pending,,,
t023,Integrate Shannon AI pentester for security testing,,security|tools,2h,1h,30m,30m,2025-01-03T00:00Z,pending,,,
t024,Evaluate Dexter autonomous financial research agent,,research|finance|agents,10m,8m,,2m,2025-01-03T00:00Z,pending,,,
t025,Create terminal optimization /command and @subagent using Claude,,tools|terminal|productivity,20m,15m,3m,2m,2025-01-03T00:00Z,pending,,,
t026,Create subscription audit /command and @subagent for accounts agent,,accounts|subscriptions|automation,30m,20m,5m,5m,2025-01-03T00:00Z,pending,,,
t027,Add hyprwhspr speech-to-text support (Arch/Omarchy Linux only),,tools|accessibility|linux,10m,8m,,2m,2025-01-03T00:00Z,completed,2026-02-08,,
t028,Setup sisyphus-dev-ai style GitHub collaborator for autonomous issue resolution,,git|automation|agents,1d,4h,4h,2h,2025-01-03T00:00Z,pending,,,
t029,Review @penberg post for aidevops inclusion or similar approach,,research|tools,10m,8m,,2m,2025-01-03T00:00Z,pending,,,
t030,Evaluate @irl_danB post for useful advantages,,research|tools,10m,8m,,2m,2025-01-03T00:00Z,pending,,,
t031,Company orchestration agent/workflow inspired by @DanielleMorrill,,plan|agents|business,20m,15m,3m,2m,2025-01-03T00:00Z,pending,,,
t032,Create performance skill/subagent/command inspired by @elithrar,,tools|performance,30m,20m,5m,5m,2025-01-03T00:00Z,done,,,
t033,Add X/Twitter fetching via fxtwitter API (x.sh script),,tools|browser,10m,8m,2m,,2025-01-03T00:00Z,done,,,
t034,Add steipete/summarize for URL/YouTube/podcast summarization,,tools|content,2h,1h,30m,30m,2025-01-03T00:00Z,done,,,
t035,Add steipete/bird CLI for X/Twitter reading and posting,,tools|social-media,2h,1h,30m,30m,2025-01-03T00:00Z,done,,,
t036,Verify CodeRabbit CLI usage in code-review agents (coderabbit review --plain),,tools|code-review,1h,30m,15m,15m,2025-01-03T00:00Z,done,,,
t037,Review ALwrity for SEO/marketing capabilities or inspiration,,research|seo|marketing,3h,1.5h,30m,1h,2025-01-03T00:00Z,pending,,,
t038,Add CDN origin IP leak detection subagent (Cloudmare-inspired),,security|dns|hosting,15m,10m,3m,2m,2025-01-03T00:00Z,pending,,,
t039,Add anti-detect browser subagent for multi-account automation,,tools|browser|privacy,2h,1h,30m,30m,2025-01-03T00:00Z,done,,,
t040,Add Reddit CLI/API integration for reading and posting,,tools|social-media,15m,10m,3m,2m,2025-01-05T00:00Z,pending,,,
t041,Document curl-copy authenticated scraping workflow,,tools|browser|scraping,1h,30m,15m,15m,2025-01-05T00:00Z,pending,,,
t042,Create email-health-check /command and @subagent,,services|email|deliverability,1h,40m,10m,10m,2025-01-05T00:00Z,done,2026-01-25T15:02Z,2026-01-25,30m
t043,Create Bitwarden agent using official Bitwarden CLI,,tools|credentials|security,10m,8m,1m,1m,2025-01-08T00:00Z,pending,,,
t044,Enhance Vaultwarden agent with bitwarden-cli MCP integration,,tools|credentials|security,10m,8m,,2m,2025-01-08T00:00Z,pending,,,
t045,Create Enpass agent using enpass-cli,,tools|credentials|security,15m,10m,3m,2m,2025-01-08T00:00Z,pending,,,
t046,Review Moltbot (formerly Clawdbot) for inspiration and incorporation into aidevops,,research|agents|messaging,4h,2h,1h,1h,2025-01-09T00:00Z,completed,2026-01-18T10:00Z,2026-01-18,2h
t047,TODO/PLANS sync with GitHub/GitLab/Gitea issues + cross-platform tools research,,git|sync|planning,45m,25m,10m,10m,2025-01-09T00:00Z,declined,,,
t048,Add worktree cleanup reminder to postflight workflow,,workflow|git,30m,0m,10m,5m,2025-01-10T00:00Z,done,,,2026-01-25
t049,Add timing analysis commands to ralph-loop workflow,,workflow|automation,5m,4m,1m,,2025-01-10T00:00Z,pending,,,
t050,Move SonarCloud hotspot patterns from AGENTS.md to code-review subagent,,refactor|docs,30m,15m,10m,5m,2025-01-11T00:00Z,pending,,,
t052,Agent Design Pattern Improvements,,plan|architecture|agents|context|optimization,1d,6h,4h,2h,2025-01-11T00:00Z,pending,,,
t053,Add YAML frontmatter to source subagents,,architecture|agents,2h,1.5h,30m,,2025-01-11T00:00Z,done,t052,,
t059,Review and merge unmerged feature branches,,git|cleanup,2h,1h,30m,30m,2026-01-11T00:00Z,pending,,,
t054,Automatic session reflection to memory,,workflow|memory,4h,2.5h,1h,30m,2025-01-11T00:00Z,done,t052,,
t055,Document cache-aware prompt patterns,,docs|optimization,1h,30m,15m,15m,2025-01-11T00:00Z,done,t052,,
t056,Tool description indexing for on-demand MCP discovery,,tools|context,3h,2h,45m,15m,2025-01-11T00:00Z,done,t052,t067,
t057,Memory consolidation and pruning,,memory|optimization,2h,1h,45m,15m,2025-01-11T00:00Z,done,t052,,
t058,Memory Auto-Capture,,plan|memory|automation|context,1d,6h,4h,2h,2026-01-11T12:00Z,pending,,,
t060,Research jj (Jujutsu) VCS for aidevops advantages,,research|git|tools,15m,10m,,5m,2026-01-13T00:00Z,done,,,
t061,Create debug-opengraph and debug-favicon subagents,,tools|seo|browser,10m,8m,1m,1m,2026-01-14T00:00Z,done,,,
t062,Research vercel-labs/agent-skills for inclusion in aidevops,,research|tools|deployment,10m,8m,,2m,2026-01-14T00:00Z,done,,,
t064,Add seo-regex subagent with Search Console regex workflow,,seo|tools,5m,4m,,1m,2026-01-15T00:00Z,pending,,,
t067,Optimise OpenCode MCP loading with on-demand activation,,opencode|performance|mcp,4h,2h,1h,1h,2026-01-21T00:00Z,done,t056,,
t069,Fix toon-helper.sh validate command,,bugfix,15m,10m,2026-01-24T00:00Z,,2026-01-25,done
t078,Add Lumen subagent for AI-powered git diffs and commit generation,,tools|git|code-review,10m,8m,,2m,2026-01-23T00:00Z,pending,,,
t071,Voice AI models for speech generation and transcription,,tools|voice|ai,30m,20m,5m,5m,2026-01-24T00:00Z,pending,,,
t072,Audio/Video Transcription subagent,,tools|voice|transcription|ai,1.5h,45m,30m,15m,2026-01-24T00:00Z,pending,,,
t080,Set up cloud voice agents and S2S models,,tools|voice|ai|agents,2h,1h,40m,20m,2026-01-26T00:00Z,completed,2026-02-09,PR#713,
t081,Set up Pipecat local voice agent with Soniox STT + Cartesia TTS + OpenAI/Anthropic LLM,,tools|voice|ai|agents|pipecat|soniox|cartesia,1.5h,45m,30m,15m,2026-01-26T00:00Z,pending,,,
t125,Add browser-use subagent for AI-native browser automation,,tools|browser|ai|automation,15m,10m,3m,2m,2026-02-05T00:00Z,pending,,,
t126,Add Skyvern subagent for computer vision browser automation,,tools|browser|ai|automation,15m,10m,3m,2m,2026-02-05T00:00Z,pending,,,
t127,Add Buzz offline transcription support,,tools|voice|transcription,15m,10m,3m,2m,2026-02-06T00:00Z,pending,,,
t131,Create tools/vision/ category for visual AI models,,tools|vision|ai,30m,20m,5m,5m,2026-02-06T00:00Z,completed,2026-02-09,PR#710,
t132,Evaluate tools/multimodal/ vs cross-references for models spanning voice+vision,,architecture|tools|ai,15m,10m,,5m,2026-02-06T00:00Z,completed,2026-02-09,PR#708,
t133,Cloud GPU deployment guide for AI model hosting,,tools|infrastructure|gpu,45m,30m,10m,5m,2026-02-06T00:00Z,pending,,,
t134,SOPS + gocryptfs encryption stack,,tools|security|encryption,4h,3h,45m,15m,2026-02-06T00:00Z,pending,,,
t191,Fix secretlint-helper.sh install and scan in git worktrees,,bugfix|tools|secretlint,1h,40m,15m,5m,2026-02-09T00:00Z,pending,,,
t192,Supervisor evaluates successful workers as clean_exit_no_signal,,bugfix|supervisor,2h,1.5h,30m,,2026-02-09T00:00Z,done,PR#750,,
t193,setup.sh fails in non-interactive supervisor deploy step,,bugfix|setup,1h,45m,15m,,2026-02-09T00:00Z,done,PR#749,,
-->

<!--TOON:subtasks[0]{id,desc,est,status,blocked_by,parent}:
-->

<!--TOON:dependencies[0]{from_id,to_id,type}:
-->
































































































































































































































































































































































































































































































































































































































































































- [-] t19189 Run SRT synthetic qualification on NixOS arm64 and Intel macOS hosts #feat #no-auto-dispatch ref:GH#39363 declined:2026-12-11































































































































- [x] t19449 feat: automatic stranded-heading page breaks in document-creation-helper.sh PDF conversion #auto-dispatch #feat ref:GH#40863 pr:#40865 completed:2026-12-01

- [x] t19453 Approval final-state check rejects concurrent status:claimed interactive claim and re-applies needs-maintainer-review #auto-dispatch #bug ref:GH#40878 pr:#40881 completed:2026-12-01

- [x] t19454 fix(full-loop): commit-and-pr validator must not block on test failures that reproduce on the PR base #auto-dispatch #feat ref:GH#40892 pr:#40895 completed:2026-12-01

- [x] t19460 Compaction rotates off a usage-exhausted OpenAI pool and tells the user to restart #bug #interactive ref:GH#40921 assignee:marcusquinn pr:#40923 logged:2026-12-01 started:2026-12-01 completed:2026-12-01

- [x] t19461 Compaction entitlement rejection (t18957) cannot switch the running window and is forgotten on restart #auto-dispatch #bug ref:GH#40922 pr:#40940 logged:2026-12-01 -> [todo/tasks/t19461-brief.md] completed:2026-12-01

- [x] t19462 fix(tests): scratch-worktree fresh-base fetch fails in two worktree suites from interactive macOS sessions (error hidden) #auto-dispatch #bug ref:GH#40942 pr:#40943 completed:2026-12-01

- [x] t19463 fix(mcp): load every MCP on demand, including user-added servers #auto-dispatch #bug ref:GH#40958 assignee:marcusquinn logged:2026-12-01 started:2026-12-01 -> [todo/tasks/t19463-brief.md] pr:#40964 completed:2026-12-01

- [x] t19464 fix(mcp): load user-added MCPs on demand in OpenCode V2 and Codex #auto-dispatch #bug ref:GH#40962 logged:2026-12-01 -> [todo/tasks/t19464-brief.md] pr:#40965 completed:2026-12-09

- [x] t19465 dirty-worktree-backup-helper: hard-link unchanged untracked payload files across consecutive backups #auto-dispatch #feat ref:GH#40967 pr:#40975 completed:2026-12-01

- [x] t19466 fix(interactive-start): starting an issue from a sibling issue's linked worktree reuses that worktree #auto-dispatch #bug ref:GH#40979 assignee:marcusquinn logged:2026-12-01 started:2026-12-01 -> [todo/tasks/t19466-brief.md] pr:#40981 completed:2026-12-01

- [x] t19467 docs(testing): add a disposable cross-filesystem verification recipe (hdiutil APFS image / rootless Linux) #auto-dispatch #documentation ref:GH#40983 logged:2026-12-01 -> [todo/tasks/t19467-brief.md] pr:#40985 completed:2026-12-01

- [x] t19468 fix(release): classify post-release deploy setup-lock contention (exit 75) as deferred, not PARTIAL RELEASE SUCCESS failure #auto-dispatch #bug ref:GH#40992 logged:2026-12-01 -> [todo/tasks/t19468-brief.md] pr:#40994 completed:2026-12-01

- [x] t19469 fix(setup): incremental/scoped agent deploys drop agent-source primary symlinks, OpenCode refuses to start #bug #interactive #priority:high ref:GH#41001 assignee:marcusquinn logged:2026-12-01 started:2026-12-02 -> [todo/tasks/t19469-brief.md] pr:#41011 completed:2026-12-02

- [x] t19470 fix(opencode-plugin): adaptive-thinking steps exhaust 32K output on reasoning and silently stop interactive sessions #bug #interactive #priority:high ref:GH#41002 assignee:marcusquinn pr:#41009 logged:2026-12-01 started:2026-12-02 -> [todo/tasks/t19470-brief.md] completed:2026-12-02

- [x] t19482 fix(release): release status signature verification runs git fetch in the canonical checkout #auto-dispatch #bug ref:GH#41151 pr:#41165 completed:2026-12-02

- [x] t19485 perf: session-miner extraction scans whole part table for changed stores #auto-dispatch #performance ref:GH#41198 pr:#41199 completed:2026-12-03

- [x] t19486 security-audit: pinned checksum-verified gitleaks, trivy, zizmor and osv-scanner #auto-dispatch #enhancement #interactive tier:standard ~3h ref:GH#41211 logged:2026-12-03 -> [todo/tasks/t19486-brief.md] pr:#41219 completed:2026-12-03

- [x] t19487 security-audit: JSON schema for security findings and audit reports #auto-dispatch #enhancement #interactive tier:standard ~2h ref:GH#41212 pr:#41215 logged:2026-12-03 -> [todo/tasks/t19487-brief.md] completed:2026-12-03

- [x] t19488 security-audit: import getsentry gha-security-review skill (Apache-2.0) and wire it into /security-audit #auto-dispatch #enhancement #interactive tier:standard ~2h ref:GH#41213 logged:2026-12-03 -> [todo/tasks/t19488-brief.md] pr:#41220 completed:2026-12-03

- [x] t19489 PQC audit Phase 1: read-only deployment cryptographic inventory and threat model (held, planning only) #hold-for-review #no-auto-dispatch #security-review ref:GH#41227 verified:2026-12-03 completed:2026-12-03

- [x] t19490 PQC audit Phase 2: strengthen present-day security #no-auto-dispatch #security-review ref:GH#41228 verified:2026-12-10 completed:2026-12-10

- [x] t19540 PQC Phase 2 batch 1: keyed-hash credential comparison and PQ-hybrid SSH KEX guidance #auto-dispatch #enhancement #interactive tier:standard ~25m ref:GH#41505 logged:2026-12-05 -> [todo/tasks/t19540-brief.md] pr:#41507 completed:2026-12-05

- [x] t19491 PQC audit Phase 3: protect long-lived confidential data with ML-KEM hybrid envelopes #no-auto-dispatch #security-review ref:GH#41229 verified:2026-12-10 completed:2026-12-10

- [x] t19492 PQC audit Phase 4: protect approvals and software updates with ML-DSA signatures #no-auto-dispatch #security-review ref:GH#41230 verified:2026-12-10 completed:2026-12-10

- [x] t19493 PQC audit Phase 5: external constraints and lower-priority cleanup #no-auto-dispatch #security-review ref:GH#41231 verified:2026-12-10 completed:2026-12-10

- [x] t19497 Convert remaining short origin/<branch> consumers to full refnames (GH#41208 follow-up) #auto-dispatch #bug ref:GH#41243 pr:#41254 completed:2026-12-03

- [x] t19499 GH#41204 phase 2: opt-in headless macOS LaunchDaemon (UserName) schedulers when gui/<uid> is unavailable #feat ref:GH#41252 pr:#41297 completed:2026-12-10

- [x] t19505 fix: PR CI ShellCheck severity diverges from release preflight, so warnings block releases after merge #auto-dispatch #bug ref:GH#41271 pr:#41276 completed:2026-12-03

- [x] t19508 fix: repo-verify pre-push tests 13b2-13b4 fail when bun is installed on host #auto-dispatch #bug ref:GH#41287 pr:#41290 completed:2026-12-03

- [-] t19507 fix: test fixtures omit launchd-domain-lib.sh, blocking release PR import-check #bug ref:GH#41284 cancelled:2026-12-04 cancel-reason:superseded-by-GH#41281-pr#41286

- [x] t19509 fix: SC2337 in agent-deploy.sh mail check blocks v3.39.332 release preflight #bug ref:GH#41299 pr:#41300 completed:2026-12-03

- [x] t19522 issue-sync drops wrapped acceptance-criteria lines when promoting them to Done when #auto-dispatch #bug ref:GH#41386 pr:#41389 completed:2026-12-04

- [x] t19523 Dispatch-intent labels: adding auto-dispatch or no-auto-dispatch removes the opposite for every writer; approval keeps an existing hold #bug ref:GH#41393 pr:#41396 completed:2026-12-04

- [x] t19524 Approval continuity: dependency-pass label transitions (needs-dependency) make signed issue approvals STALE #auto-dispatch #bug ref:GH#41394 pr:#41397 completed:2026-12-04

- [x] t19528 issue-sync enrich replaces full issue titles with its 80-char truncation #auto-dispatch #bug ref:GH#41447 pr:#41448 completed:2026-12-05

- [x] t19552 Clear SC2120 release-preflight blockers in headless-runtime-lib and worktree-recovery-lifecycle-helper #bug ref:GH#41541 pr:#41542 completed:2026-12-05

- [x] t19554 Staging sweep re-reports empty or unverifiable retirement containers every pass #auto-dispatch #bug ref:GH#41545 pr:#41550 completed:2026-12-05

- [x] t19555 privacy guard: match private entity names case-insensitively in public GitHub writes #auto-dispatch #bug #security ref:GH#41552 pr:#41554 completed:2026-12-05

- [x] t19564 fix(release): recover stale foreign reserved lanes with a verified failed pre-publication record #bug ref:GH#41598 -> [todo/tasks/t19564-brief.md] pr:#41604 completed:2026-12-06

- [x] t19567 test-agent-auto-sync resolves fixture git by enumerating FHS directories and fails where git lives elsewhere #priority:medium #type:bug ref:GH#41601 pr:#41606 completed:2026-12-06

- [x] t19570 fix: portable PATH sandbox for tool-absence test fixtures on NixOS and macOS #bug #priority:medium #type:bug ref:GH#41609 pr:#41611 completed:2026-12-06

- [x] t19579 Reclaim orphaned canonical restore-proof scratch slots (.restore-*) under producer transactions whose proof is never retried #bug #worktree ref:GH#41661 pr:#41665 completed:2026-12-06

- [x] t19583 fix(worktree): prune legacy creation-backend rows of removed worktrees (unbounded registry growth on macOS) #bug ref:GH#41680 -> [todo/tasks/t19583-brief.md] pr:#41689 completed:2026-12-06

- [x] t19585 fix(reclaim): age out any worktree idle 30+ days (aged-idle), archiving local work first #bug ref:GH#41686 -> [todo/tasks/t19585-brief.md] pr:#41693 completed:2026-12-06

- [x] t19602 fix(chat-agent): install races launchctl bootout and leaves jobs unloaded #bug ref:GH#41748 pr:#41750 completed:2026-12-06

- [x] t19604 fix(guard): canonical git init guard refuses GIT_CONFIG_GLOBAL=/dev/null, breaking model-replay qualification and the macOS local gate #auto-dispatch #bug #priority:high ref:GH#41755 pr:#41757 completed:2026-12-06

- [x] t19605 fix(guard): canonical shell parser ignores newline command separators, hiding later git invocations from the command guard #auto-dispatch #bug #priority:medium ref:GH#41764 pr:#41767 completed:2026-12-06

- [x] t19606 fix(test): maintenance-incremental apply test calls the real git maintenance scheduler and fails with launchctl unavailable #auto-dispatch #bug #priority:medium ref:GH#41765 pr:#41776 completed:2026-12-07

- [x] t19618 fix(reclaim): trash reaper killed by cleanup unit cgroup teardown; .reclaim-trash grows #bug ref:GH#41907 pr:#41909 completed:2026-12-07

- [x] t19640 repo-activity-digest: wait out gh-transport local deferrals and list every people's issue #bug ref:GH#42282 pr:#42283 completed:2026-12-09

- [x] t19641 release-lane-helper: treat gh-transport local-admission deferrals as retryable reads #auto-dispatch #bug ref:GH#42284 pr:#42285 completed:2026-12-09

- [x] t19642 gh shim local jq offload breaks @base64d on wrapped contents API base64, blocking every release-lane read #bug ref:GH#42286 pr:#42287 completed:2026-12-09

- [x] t19651 repo-activity-digest: group people's issues by person with per-person counts #feat ref:GH#42347 pr:#42349 completed:2026-12-09

- [x] t19652 feat(chat-agent): broker named read-only data queries #feat ref:GH#42352 pr:#42353 completed:2026-12-09

- [x] t19653 feat(chat-agent): maintainers file chat issues without the review hold #feat ref:GH#42365 pr:#42368 completed:2026-12-09

- [x] t19654 feat(chat-agent): optionally auto-join the agent to team group channels #auto-dispatch #feat ref:GH#42367 pr:#42373 completed:2026-12-10

- [x] t19655 GH#42309 follow-up: never-bound trees in grace are held a day as pull-request-not-found #bug ref:GH#42370 pr:#42374 completed:2026-12-09

- [x] t19656 lifecycle cleanup: review every ready row each pass, retire from a separate queue (one slow retirement no longer ends the review) #bug ref:GH#42463 pr:#42468 logged:2026-12-10 completed:2026-12-10

- [x] t19657 dispatch: a worker that aborts at prelaunch should release its own never-bound worktree generation instead of leaving it for the 6 h never-bound closure #auto-dispatch #bug tier:thinking ref:GH#42465 pr:#42470 logged:2026-12-10 completed:2026-12-10

- [x] t19665 Chat-agent broker prompt: describe group-restricted data query refusals #bug ref:GH#42686 pr:#42689 completed:2026-12-12

- [x] t19667 Chat-agent docs: new deployment checklist, secret scope, restarts, prompt checklist and provider-API data adapters #documentation ref:GH#42724 pr:#42726 completed:2026-12-12

- [x] t19668 red-main: test-canonical-model-tiers.sh #bug ref:GH#42728 pr:#42732 completed:2026-12-12

- [x] t19669 red-main: test-terminal-blocker-circuit.sh #bug ref:GH#42729 pr:#42733 completed:2026-12-12

- [x] t19670 Fix OpenCode 2 harness efficiency, trustworthy usage and learning feedback #auto-dispatch #bug ref:GH#42792 pr:#42797 completed:2026-12-12

- [x] t19671 feat(cleanup): diagnose rapid disk space loss across operating systems with bounded read-only growth sampling #auto-dispatch #feat ref:GH#43103 pr:#43106 completed:2026-12-16

- [x] t19672 Keep OpenCode 2 sessions out of disposable worktrees and return them to the repo root after cleanup #bug ref:GH#43224 pr:#43227 completed:2026-12-17

- [x] t19674 fix(runtime-env): restore aidevops-owned PATH dirs after the scheduler login profile #bug #framework ref:GH#43436 pr:#43437 completed:2026-12-21

- [x] t19675 test: keep four shell suites hermetic to the host PATH, Git shim and XDG cache #bug #testing ref:GH#43438 pr:#43440 completed:2026-12-21

- [-] t19676 fix(git-guard): snapshot capture refuses a skipHash index rewritten by Git 2.54 #bug #framework ref:GH#43439 declined:2026-12-21

- [x] t19677 fix: resolve bash from PATH in three Python helpers instead of hardcoding /bin/bash #bug #framework ref:GH#43441 pr:#43442 completed:2026-12-21

## In Progress



























<!--TOON:in_progress[1]{id,desc,owner,tags,est,est_ai,est_test,est_read,logged,started,status}:
t165,Provider-agnostic task claiming via TODO.md,marcusquinn,orchestration architecture,2h,1h30m,30m,,2026-02-08,2026-02-09,completed
-->

## In Review

<!-- Tasks with open PRs awaiting merge -->


<!--TOON:in_review[0]{id,desc,owner,tags,est,pr_url,started,pr_created,status}:
-->

## Done
<!-- todo-archive: high-water=t19448; older done/declined entries are in todo/done/YYYY-MM.md (GH#41532) -->

### Qlty Maintainability Recovery (A→C regression)


<!--TOON:done[24]{id,desc,owner,tags,est,actual,logged,started,completed,status}:
t022,Move wordpress from root to tools/wordpress,,refactor,30m,25m,2025-12-22T05:15Z,2025-12-22T05:15Z,2025-12-22T05:40Z,done
t011,Demote wordpress.md from main agent to subagent,,architecture,1h,45m,2025-12-21T14:30Z,2025-12-22T04:10Z,2025-12-22T04:45Z,done
t001,Add TODO.md and planning workflow,,workflow,2h,1.5h,2025-12-18T00:00Z,2025-12-18T10:00Z,2025-12-20T00:00Z,done
t002,Add shadcn/ui MCP support,,tools,1h,45m,2025-12-18T00:00Z,2025-12-18T08:00Z,2025-12-18T09:00Z,done
t003,Add oh-my-opencode integration,,tools,30m,25m,2025-12-18T00:00Z,2025-12-18T09:00Z,2025-12-18T10:00Z,done
t019,Beads Integration for aidevops,,plan|beads|tasks|sync,2d,1.5d,2025-12-21T16:00Z,2025-12-21T16:00Z,2025-12-22T00:00Z,done
t019.1,Phase 1: Enhanced TODO.md format,,beads,4h,3h,2025-12-21T16:00Z,2025-12-21T16:00Z,2025-12-22T00:00Z,done
t019.1.1,Add blocked-by and blocks syntax,,beads,1h,1h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.1.2,Add hierarchical IDs (t001.1.1),,beads,1h,1h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.1.3,Update TOON dependencies block schema,,beads,30m,30m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.1.4,Add /ready command,,beads,1h,1h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.1.5,Update workflows/plans.md documentation,,beads,30m,30m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2,Phase 2: Bi-directional sync script,,beads,8h,6h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2.1,Create beads-sync-helper.sh with lock file,,beads,1h,1h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2.2,Implement TODO.md to Beads sync,,beads,2h,1.5h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2.3,Implement Beads to TODO.md sync,,beads,2h,1.5h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2.4,Add checksum verification,,beads,1h,45m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2.5,Add conflict detection and resolution,,beads,1h,45m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2.6,Add audit logging,,beads,30m,30m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.2.7,Comprehensive testing,,beads,30m,30m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.3,Phase 3: Default installation,,beads,4h,3h,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.3.1,Add Beads installation to setup.sh,,beads,1h,45m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.3.2,Add aidevops init beads feature,,beads,1h,45m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.3.3,Create tools/task-management/beads.md subagent,,beads,1h,45m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
t019.3.4,Update AGENTS.md with Beads integration docs,,beads,1h,45m,2025-12-21T16:00Z,,2025-12-22T00:00Z,done
-->

## Declined

<!-- Tasks that were considered but decided against -->

<!--TOON:declined[0]{id,desc,reason,logged,status}:
-->

<!--TOON:summary{total,pending,in_progress,in_review,done,declined,total_est,total_actual,blocked_count,ready_count}:
184,98,2,0,84,2,~5d,~24h,5,86
-->








































































































































































































































































































































































































































































































































































































































































































































































































































































































## Evidence-based model effort and delegation optimisation



## Production outcome and repair recording












- [ ] to1js8zy8ag99c0gfcn6b16zqrqa-50 Add blind reviewer packets and final requirements acceptance review #auto-dispatch #enhancement ref:GH#33459































- [x] t19503 perf(setup): deploy_aidevops_agents stage intermittently takes 10-38 min and holds the setup lock, timing out concurrent deploys and release reconcile #auto-dispatch #bug ref:GH#41263 verified:2026-12-03 completed:2026-12-07

- [x] t19517 External outcome classifier: one transient-vs-terminal decision and a re-arm invariant #enhancement ref:GH#41329 pr:#42432,#42436 completed:2026-12-10

- [x] t19516 Gate parity and generated fixtures: one gate definition for local and CI, with generated copy sets #enhancement ref:GH#41328 pr:#42425 completed:2026-12-10

- [x] t19515 Capability resolution: one layer for host and runtime capabilities, with re-derivation validation #enhancement ref:GH#41327 pr:#42423 completed:2026-12-10

- [x] t19514 Ownership authority: one record and one resolver for who owns this unit of work #enhancement ref:GH#41326 pr:#42430 completed:2026-12-10

- [x] t19513 Systemic design: make ownership, capability, gate and outcome state structural #enhancement #parent ref:GH#41325 pr:#41390 completed:2026-12-10

- [x] t19527 worktree cleanup: delete process census providers, root cwd inspector and census docs (#41439 part 3, final) #auto-dispatch #bug ref:GH#41445 pr:#41492 completed:2026-12-05

- [x] t19525 worktree cleanup: remove process cwd census from the shell removal guard and its callers (#41439 part 2a) #auto-dispatch #bug #fix-the-fixer ref:GH#41443 pr:#41449 completed:2026-12-05

- [x] t19544 feat(triage): label not-posted-with-aidevops on unsigned external framework issues, ask for /log-issue-aidevops, skip pulse triage #feat ref:GH#41527 -> [todo/tasks/t19544-brief.md] pr:#41533 completed:2026-12-05

- [x] t19550 feat(full-loop): workflow-script-probe-helper replays github-script steps against live payloads with writes captured for runtime-verified evidence #auto-dispatch #feat ref:GH#41536 -> [todo/tasks/t19550-brief.md] pr:#41623 completed:2026-12-06

- [x] t19545 parent: space- and file-efficient worktree lifecycle (task-scoped checkouts, O(1) retirement, warm pools, snapshot-free placement, done archive) #parent-task #performance #interactive tier:thinking ref:GH#41528 logged:2026-12-05 verified:2026-12-15 completed:2026-12-15
  - [x] t19546 worktrees: task-scoped sparse checkouts for declared bulk-data paths (Files Scope re-includes, fail-open) #performance #interactive tier:standard parent:t19545 ref:GH#41529 logged:2026-12-05 pr:#41539 completed:2026-12-05
  - [x] t19529 worktree retirement too slow to drain merged backlog; scope widened to O(1) retirement (same-filesystem trash rename + background reaper, delta-only orphan refs with 30-day expiry) #bug #interactive parent:t19545 ref:GH#41452 pr:#41582 completed:2026-12-06
  - [x] t19571 worktrees: O(1) reclaim retirement via same-filesystem trash rename and background reaper #bug #interactive parent:t19545 ref:GH#41612 logged:2026-12-06 pr:#41618 completed:2026-12-06
  - [x] t19547 worktrees: warm worktree pool for high-volume dispatch classes (reuse across issues) #performance #interactive tier:thinking parent:t19545 ref:GH#41530 logged:2026-12-05 pr:#42179 completed:2026-12-08
  - [x] t19548 worktrees: opt-in macOS worktree volume outside Time Machine local snapshots, with same-volume dependency seed #performance #interactive tier:standard parent:t19545 blocked-by:t19546,t19571,t19547 ref:GH#41531 logged:2026-12-05 pr:#42252 completed:2026-12-09
  - [x] t19549 planning: monthly todo/done archive for completed TODO entries and pruning of finished-task briefs #enhancement #interactive tier:standard parent:t19545 ref:GH#41532 logged:2026-12-05 pr:#41659 completed:2026-12-06

- [x] t19551 worktree-add test suites fail on macOS with state-parent-must-be-canonical (pre-existing on main) #bug #auto-dispatch tier:standard ref:GH#41540 pr:#41548 logged:2026-12-05 completed:2026-12-05

- [x] t19557 session-miner: file-path disqualifier suppresses explicit 'update AGENTS.md' instruction signal #auto-dispatch #bug ref:GH#41558 pr:#41562 completed:2026-12-07

- [x] t19573 quality: fix ShellCheck 0.12 SC2337 pipefail grep -q races blocking the v3.39.339 release preflight #bug #interactive tier:simple ref:GH#41625 -> [todo/tasks/t19573-brief.md] pr:#41627 logged:2026-12-06 completed:2026-12-06

- [-] t19561 release-lane: bind release preparation worktrees to the executor so dead preparing lanes recover while the parent session lives #auto-dispatch #bug #fix-the-fixer ref:GH#41581 declined:2026-12-07

- [x] t19568 Canonical Git guard classifies by $PWD, so it refuses operations whose target is not canonical #bug #type:bug ref:GH#41602 pr:#41705 completed:2026-12-06
- [x] t19566 Chat agent: @mention-driven OpenCode sessions per Nextcloud Talk channel #enhancement ref:GH#41600 pr:#41614 completed:2026-12-06
- [x] t19563 Release lane dead end: recovered tagless reserved lane with dead own-host executor cannot be resumed, recovered or reconciled #auto-dispatch #bug #fix-the-fixer ref:GH#41597 pr:#41785 completed:2026-12-07
- [x] t19592 fix(opencode-db-archive): idle-event expiry runs 7-10x slower than event inflow on 100 GB DBs under the scheduled Background QoS window #bug ref:GH#41712 pr:#42214 completed:2026-12-08

- [x] t19597 fix(dispatch): retire a delivered previous-attempt worktree when the continuation selector skips it #auto-dispatch #bug ref:GH#41730 pr:#41918 completed:2026-12-07

- [x] t19596 fix(reclaim): treat a merged PR as a finished attempt even when its issue stays open #auto-dispatch #bug ref:GH#41729 pr:#41740 completed:2026-12-07

- [x] t19595 fix(reclaim): shrink worker idle windows under disk/quota pressure #auto-dispatch #bug ref:GH#41728 pr:#41869 completed:2026-12-07

- [x] t19594 fix(disk): honour quota soft limit and reserve per-worktree footprint in dispatch admission #auto-dispatch #bug ref:GH#41726 pr:#41735 completed:2026-12-07

- [x] t19601 fix(guard): canonical git init guard refuses test repos created under GIT_DIR/GIT_WORK_TREE, failing project validators #auto-dispatch #bug ref:GH#41744 pr:#41914 completed:2026-12-07

- [x] t19600 fix: supervisor circuit breaker OPEN does not block dispatch (disk-quota incident 2026-12-06) #auto-dispatch #bug #fix-the-fixer ref:GH#41743 pr:#41863 completed:2026-12-07
- [x] t19612 Memory audit: 114 memories have no tags #auto-dispatch #bug #self-improvement ref:GH#41872 pr:#41976 completed:2026-12-07

- [x] t19621 parent: make the lifecycle registry the single worktree cleanup authority #parent-task #refactor tier:thinking ref:GH#41956 logged:2026-12-07 verified:2026-12-15 completed:2026-12-15
  - [x] t19622 lifecycle: enroll framework-created PR worktrees (review-thread scanner, CI repair) in the registry at creation #bug #auto-dispatch parent:t19621 ref:GH#41957 logged:2026-12-07 pr:#41970 completed:2026-12-07
  - [x] t19623 lifecycle: registry converges its own interrupted retirements (.lifecycle-retire-* containers) #bug parent:t19621 ref:GH#41958 logged:2026-12-07 pr:#42067 completed:2026-12-08
  - [x] t19625 lifecycle: registry retires finished PR-bound worktrees and adopts the unenrolled backlog #enhancement #auto-dispatch parent:t19621 ref:GH#41980 logged:2026-12-07 pr:#42154 completed:2026-12-08
  - [x] t19626 lifecycle: delete legacy cleanup pass and reclaim/Bash removal decisions (registry is the only authority) #enhancement #parent-task parent:t19621 ref:GH#41982 logged:2026-12-07 verified:2026-12-15 completed:2026-12-15
    - [x] t19632 lifecycle: release registry admission and Git registration when restore-proof slots are cleaned #auto-dispatch #feat parent:t19626 ref:GH#42173 logged:2026-12-08 pr:#42182 completed:2026-12-08
    - [x] t19633 lifecycle: reconcile junk registry admissions and add per-reason hold policy (recheck, TTL, needs-attention) #auto-dispatch #feat parent:t19626 ref:GH#42174 pr:#42222 logged:2026-12-08 completed:2026-12-09
    - [x] t19634 lifecycle: add read-only worktree removal attribution report to worker-registry.py #auto-dispatch #feat parent:t19626 ref:GH#42175 logged:2026-12-08 pr:#42177 completed:2026-12-08
    - [x] t19644 lifecycle: terminally reconcile planned retirements whose source, container and Git admin dir are all gone #auto-dispatch #bug tier:thinking parent:t19626 ref:GH#42299 pr:#42305 logged:2026-12-09 completed:2026-12-09
    - [x] t19645 dispatch: worker that fails prelaunch lease renewal leaves a never-bound worktree and open lifecycle admission #auto-dispatch #bug tier:thinking parent:t19626 ref:GH#42301 pr:#42313 logged:2026-12-09 completed:2026-12-09
    - [x] t19646 lifecycle remediation: per-defect rules that repair registry state left by known bugs #feat #parent-task tier:thinking parent:t19626 ref:GH#42308 logged:2026-12-09 verified:2026-12-09 completed:2026-12-09
    - [x] t19647 lifecycle: registry cleanup pass closes never-bound generations that have nothing to lose #auto-dispatch #feat tier:thinking parent:t19626 ref:GH#42309 logged:2026-12-09 pr:#42343 completed:2026-12-09
    - [x] t19649 docs: worktree removal triage (registry core vs producer fix vs remediation) and registry reliability checklist #documentation tier:standard parent:t19626 ref:GH#42312 pr:#42314 logged:2026-12-09 completed:2026-12-09
  - [x] t19631 pulse cleanup: run the lifecycle registry pass before reclaim and observation-era passes #feat parent:t19621 ref:GH#42164 logged:2026-12-08 pr:#42165 completed:2026-12-08

- [x] t19624 fix(worktree-sparse): sparse config read from stale canonical working tree; worker trees silently get full checkouts #auto-dispatch #bug ref:GH#41959 pr:#42129 completed:2026-12-08

- [x] t19537 Scheduler setup-failure suite claims macOS executability but dies in its second test there #auto-dispatch #bug #type:bug ref:GH#41482 pr:#42280 completed:2026-12-09

- [x] t19637 fix(worktree-archive): sparse-checkout worktrees fail archive snapshot with git_admin:unknown_entry:info and are never retired #bug ref:GH#42213 pr:#42219 completed:2026-12-09

- [x] t19639 repo-activity-digest: daily repository digest for chat-agent update channels #feat ref:GH#42276 logged:2026-12-09 pr:#42278 completed:2026-12-09

- [x] t19650 dispatch: claim-ready abort under GitHub core pressure wastes the launch and blocks redispatch for 2 h #auto-dispatch #bug tier:thinking ref:GH#42340 logged:2026-12-09 pr:#42344 completed:2026-12-09

- [x] t19661 lifecycle(4e): delete legacy cleanup pass and reclaim/Bash removal decisions (Start-Gated) #auto-dispatch #enhancement #fix-the-fixer ref:GH#42505 pr:#43007 completed:2026-12-15
