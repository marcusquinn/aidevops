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
























































<!-- t2189 follow-ups (filed 2026-04-18 from PR #19682 session) -->



















<!-- t2207 / PR #19821 follow-ups (filed 2026-04-19 from simplification-gate session) -->


























































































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





































































































































































































































































































































































































































































































































































































































































































































































































































































































## In Progress



























<!--TOON:in_progress[1]{id,desc,owner,tags,est,est_ai,est_test,est_read,logged,started,status}:
t165,Provider-agnostic task claiming via TODO.md,marcusquinn,orchestration architecture,2h,1h30m,30m,,2026-02-08,2026-02-09,completed
-->

## In Review

<!-- Tasks with open PRs awaiting merge -->


<!--TOON:in_review[0]{id,desc,owner,tags,est,pr_url,started,pr_created,status}:
-->

## Done
<!-- todo-archive: high-water=t19677; older done/declined entries are in todo/done/YYYY-MM.md (GH#41532) -->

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



























































