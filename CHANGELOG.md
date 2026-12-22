<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [3.39.466] - 2026-12-22

### Changed

- Version bump and maintenance updates

## [3.39.465] - 2026-12-22

### Added

- offer allowlisted display preference migration for isolated V2 in Tabby (#43509)
- Lazy Desktop inventories, prompt logo and session Save Secret (#43513)
- Add Desktop Secrets management and wrap long project names (#43506)

### Fixed

- support OpenCode 2.6.6 doorbell/session_asset and mixed V1+V2 databases (#43507)
- import V2 API-key credentials and seed models.dev catalog for workers and canary (#43514)
- recognize verified managed OpenCode V2 and V1 fallback pair (#43508)
- disable OpenCode V2 file watchers for headless runs and canary probes (#43512)
- preserve instruction_blob and sibling content-addressed blobs during worker DB merge and resume seed (#43510)
- ignore exited headless presence in V2 completion receipts and log skip reasons (#43504)
- ignore excluded interactive default model in headless v2-readiness (#43505)
- cold-start session/new timeout and missing working receipt (#43466)
- Fix inert AIDevOps sidebar menu and Preferences routing (#43501)
- Compact Desktop navigation and offer OpenMono in the workflow preset (#43499)
- reconcile signal-less merged partial PRs on partial-delivery/v1 issues (#43498)

## [3.39.464] - 2026-12-21

### Fixed

- fix Desktop GUI discovery and add local project and secret controls (#43494)

## [3.39.463] - 2026-12-21

### Fixed

- reclaim sealed restore-proof slots whose dead owner row was pruned (#43486)
- reconcile admissions below vanished headless auth scratch dirs (GH#43480) (#43484)

## [3.39.462] - 2026-12-21

### Changed

- Maintenance: pin litellm 1.109.0 and lock HTTP/2 dependencies (#43467)
- Maintenance: bump litellm to 1.109.0 and trust pip:litellm (#43465)

### Fixed

- avoid cold-start watchers, fail fast on mismatched cwd, and track V2 ACP latency in doctor (#43477)
- map Codex quota slots by window duration (#43476)
- coalesce connected-client bundle restarts and keep same-run deferrals final (#43475)
- recognize gh 2.108 refreshable keychain service on macOS (#43473)

## [3.39.461] - 2026-12-21

### Added

- Enable managed OpenCode V2 cleanup with exact worker completion receipts (#43455)
- opt into reversible retired-task and idle conversation cleanup (#43435)

### Changed

- Maintenance: sync GitHub issue state to TODO.md [skip ci] (#43443)
- Tests: keep four shell suites hermetic to the host PATH, Git shim and XDG cache (GH#43438) (#43440)

### Fixed

- recognize ended background runs in Desktop sidebar cleanup (#43453)
- seed V2 canary database like workers (GH#43450) (#43451)
- see through aidevops shims when detecting Nix-managed tools (#43448)
- resolve bash from PATH instead of hardcoding /bin/bash (GH#43441) (#43442)
- restore aidevops-owned PATH dirs after the scheduler login profile (GH#43436) (#43437)

## [3.39.460] - 2026-12-21

### Changed

- Version bump and maintenance updates

## [3.39.459] - 2026-12-21

### Added

- recognise agy-3p and agy-gemini virtual providers in model-availability-helper (#43431)

### Fixed

- honor repos.json worktree_base_dir in cleanup and restore owner-cgroup reconciliation (#43428)
- inspect active multi-tenant credentials.sh for AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST (#43429)

## [3.39.458] - 2026-12-21

### Fixed

- Sync finished workers and deliberate Tabby exits with OpenCode Desktop (#43421)
- align stock macOS Desktop with staged V2 updates (#43416)

## [3.39.457] - 2026-12-21

### Fixed

- Protect the shared OpenCode PTY daemon from two-hour age cleanup (#43419)

## [3.39.456] - 2026-12-21

### Added

- add pre-install static vetting for repos, MCP servers, and skills (#43411)

### Fixed

- exclude footprint-deferred, negative-cached, held, and non-task issues (#43412)
- use verified-public merge-base on rebased fork pushes (#43410)

## [3.39.455] - 2026-12-21

### Fixed

- Pace shared hosting database starts across WP-CLI and fleet discovery (#43408)

## [3.39.454] - 2026-12-20

### Added

- pin HF revisions, verify LFS SHA-256, and add static model artifact checker (#43405)

### Changed

- Tests: guard small-count suite-health signature (GH#43388) (#43389)
- Documentation: refresh static star history (#43384)

### Fixed

- persist and safely apply deferred V2 bundle restarts (#43403)
- track concurrent-skip scheduler ticks and self-heal daemon-disabled advisory (#43401)
- skip retired OpenCode V1 and pin V1 owner/upgrade lookups (#43400)
- emit stderr diagnostics for unknown args and failed preconditions (#43402)
- source shared-constants-tooling.sh in aidevops CLI update path (#43399)
- prevent V2 shim infinite loop with retired V1 shim (#43398)
- Check GitHub issue creation independently of push access (#43377)
- repair two red main-health shell suites (GH#43385) (#43387)
- reconcile a failed staged snapshot before protected PR creation (#43379)

## [3.39.453] - 2026-12-20

### Added

- recommend bounded operations for long shell jobs in OpenCode 2 (#43374)

### Fixed

- connect stock macOS Desktop to the managed V2 service (#43376)

## [3.39.452] - 2026-12-19

### Added

- add prompt cache hit rate stats to GitHub post signatures (#43370)

## [3.39.451] - 2026-12-19

### Fixed

- preserve allowlisted feature betas in anthropic-beta header (#43367)

## [3.39.450] - 2026-12-19

### Added

- add AI Model Usage (last 7 days) table above last 30 days (#43365)

## [3.39.449] - 2026-12-19

### Fixed

- set agy-gemini tiers to Helium xhigh (simple), Neon medium (standard), Neon xhigh (thinking) (#43362)

## [3.39.448] - 2026-12-19

### Fixed

- record V2 provider errors, retries, and failed steps (GH#43348) (#43357)
- prevent V2 OAuth pool placeholder leak on cooldown and log 429s (#43355)

## [3.39.447] - 2026-12-19

### Added

- first-class agy routing, dual-window OAuth pacing, Helium simple tier, and budget-paced scheduler (#43354)

### Changed

- Tests: verify named archive refusals and cleanup holds (GH#43349) (#43353)

### Fixed

- diagnose missing-.gitignore untracked payload limit (GH#43350) (#43351)

## [3.39.446] - 2026-12-19

### Added

- support settings.compaction_model override in model-routing-table.json (#43335)

### Fixed

- use opencode2 and V2 auth hints on OpenCode V2 needs_auth (#43336)
- honor AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 from credentials.sh across all worker paths (#43345)
- dedupe terminal-blocker renewals and skip no-auto-dispatch/parent-task loops (GH#43337) (#43344)
- protect manual-hold and leased interactive issues from stampless auto-unassign (GH#43338) (#43342)
- gh-failure-miner self-alerting suppression and parked-issue recurrence notes (GH#43339) (#43343)
- assign needs-dependency to blocked parent-tasks with open sub_issues (GH#43340) (#43341)
- allow index.sparse in worktree archive config.worktree allowlist (GH#43333) (#43334)
- reject Buffer media before toJSON in OpenAI cache diagnostics (GH#43330) (#43331)
- continue crash_during_startup drafts with proven progress (GH#43326) (#43327)
- log and age sealed-generation dispatch skips (GH#43323) (#43324)
- recover released worker drafts without terminal leases (#43322)
- use the active OpenCode database for worker exits (#43320)
- keep unchanged checkpoint replay stable across other sessions' prompt writes (#43318)

## [3.39.445] - 2026-12-19

### Fixed

- keep draft checkpoint handoffs retryable (#43309)

## [3.39.444] - 2026-12-18

### Added

- warn on outdated aidevops version and pin -R marcusquinn/aidevops in PR discovery (#43296)

### Changed

- Refactor: split test-precreation-failure-skip.sh into focused modules (#43287)

### Fixed

- keep orphan and stale-playwright checks for managed units (#43307)
- preserve V2 session presence and fail-closed keepalive across plugin reloads (GH#43281) (#43305)
- prevent group-writable repos.json writes under umask 0002 and accept verified UPG configs (#43301)
- detect missing-git canonical checkouts and add audited reclone (GH#43285) (#43304)
- route ai-research-helper, daemon version detection, and service PATH to OpenCode V2 (#43303)
- promote pr_review_thread_response to heavy slice, yield at deadline, and reclaim empty orphan locks (#43302)
- support OpenCode 2.6.4 blob_ref_v2 in archive, restore, and migration (#43300)
- recognise suffixed managed worker units (#43299)
- avoid heredoc in command substitution in test fixture (#43292)
- parse sealed dirt scan with NUL-delimited porcelain (GH#43290) (#43293)

## [3.39.443] - 2026-12-18

### Added

- add read action and CLI subcommand for full peer messages (#43282)
- sweep orphaned sensitive temp entries (#43278)
- prune superseded headless OpenCode runtime prefixes (GH#43275) (#43277)

### Fixed

- release superseded plugin bundle leases (GH#43272) (#43276)
- seal or defer owner-observed continuation worktrees before Pulse reserve (GH#43268) (#43271)
- trust write-authorized CONTRIBUTOR rolling closeouts under GitHub App tokens (#43270)
- validate cross-repo PR issue links (GH#43264) (#43265)

## [3.39.442] - 2026-12-18

### Fixed

- omit unsupported setCacheKey in V2 provider settings and sanitize existing configs (#43266)
- repair four red shell suites on main (GH#43262) (#43263)
- treat hard_kill_cap_active release as continuable stall-class (GH#43260) (#43261)
- classify headless input-request cancellation separately from missing runtime command (#43259)
- deduplicate checkpoint attention and blocker renewals across runners (#43256)

## [3.39.441] - 2026-12-18

### Fixed

- handle OAuth 401 refresh and rotation (#43252)
- support --format in screenshot and warn on --scroll-to miss (#43251)

## [3.39.440] - 2026-12-18

### Added

- add persistent opt-in to retire OpenCode V1 and shim opencode to opencode2 (#43245)
- run Buzz aidevops agent type on isolated OpenCode V2 (opencode2 acp) (#43244)
- add selective filters and category dry-run to migrate-history (GH#43211) (#43238)
- support private-workload mode on OpenCode V2 (#43241)
- reversibly archive finished OpenCode V2 headless sessions (GH#43212) (#43240)

### Fixed

- allow CI repair for release-held Cloudron bumps (#43243)
- detect and reconcile direct browse MCP overrides in V1 and isolated V2 configs (GH#43209) (#43239)
- allow project time_active/time_archived on non-V2 DBs and skip unsupported secondary shards (GH#43207) (#43237)
- deduplicate closed Dependabot intake without requiring solved:worker (GH#43221) (#43236)
- survive plugin reload in a removed worktree (#43234)
- enforce atomic cross-repo reservation for Opus concurrency cap (GH#43205) (#43235)

## [3.39.439] - 2026-12-17

### Fixed

- make pr-less completion post/locate/bind idempotent under API pressure (#43229)

## [3.39.438] - 2026-12-17

### Added

- follow stable releases, join subagents and connect Desktop locally (#43223)

## [3.39.437] - 2026-12-17

### Added

- add opt-in host firewall helper for 0.0.0.0 mesh binds (#43222)

### Changed

- Refactor: split shared-constants.sh into focused modules (#43203)

### Fixed

- unblock idle-client upgrade deferral with fail-closed probe and visibility (#43219)
- stampless release skips no-takeover claims (GH#43213) (#43215)
- export shared pnpm store paths from interactive v2 shim (GH#43202) (#43208)

## [3.39.436] - 2026-12-17

### Added

- apply retention to marked scratch container children (#43191)

### Fixed

- recover Playwright MCP workspace after failed disconnect (GH#43192) (#43193)
- retire sealed generations held by dead-owner cleanup marker or ignored .cache (GH#43194) (#43198)

## [3.39.435] - 2026-12-17

### Fixed

- show awaiting-input title status for pending question prompts (#43188)

## [3.39.434] - 2026-12-17

### Added

- support shared-host source refusal cooldown store (GH#43183) (#43184)

### Fixed

- support TS/JS import/export residue in file-split-verify and language-aware large-file gate briefs (#43181)
- never auto-close CONFLICTING PRs carrying hold-for-review or review-date holds (#43182)
- skip stacked PR retargeting when head is a kept integration or protected branch (#43180)

## [3.39.433] - 2026-12-17

### Fixed

- fail closed on rolling partial-parent closeout read and PATCH errors (GH#43176) (#43177)
- pass PNPM_HOME and npm_config_store_dir through trusted worker sandbox allowlist (#43175)
- restrict Close blocked-status check to status value (#43173)
- preserve shared pnpm store across worker XDG isolation (#43171)
- lower pressure-reap floor while admission is blocked (GH#43165) (#43168)
- exclude target's own parent from orphan remote-children check (#43167)
- exclude Pulse trackers from orphan child holds (#43164)
- align triage escalation test mock with paginated comments API (#43163)
- own lifecycle cannot cause snapshot_changed; unchanged continuation never releases worker_complete (#43160)

## [3.39.432] - 2026-12-17

### Fixed

- footprint gate no longer defers a candidate behind an in-review blocker natively blocked by it (#43153)

## [3.39.431] - 2026-12-17

### Fixed

- preserve gopass locations and caller-XDG fallback for trusted workers (#43150)
- stop comment storms from unpaginated dedup reads, verbose partial closeouts, and prelaunch lease jitter (#43144)
- latch exit-78 deploy refusals, fail fast before full setup, guard non-TTY spinner, and escalate refusal notice (#43137)

## [3.39.430] - 2026-12-17

### Fixed

- fix(outreach) ManyReach helper API v2 auth, sender routes, and stdin credentials (#43136)

## [3.39.429] - 2026-12-16

### Fixed

- restore session affinity for pooled Codex prompt caching (#43132)
- count replayed completions once in usage rollups (#43131)

## [3.39.428] - 2026-12-16

### Added

- add Grok Build and Devin Desktop launcher aliases (#43125)

### Fixed

- replace Docker Homebrew tap action with native gh api PUT (#43126)

## [3.39.427] - 2026-12-16

### Changed

- Version bump and maintenance updates

## [3.39.426] - 2026-12-16

### Added

- warn on rapid disk loss and diagnose duplicate installs (GH#43104) (#43113)
- add opt-in read-only efficiency report (#43110)
- add read-only cleanup diagnose for rapid disk loss (#43106)

### Changed

- Maintenance: mark t19671 complete (pr:#43106 completed:2026-12-16) (#43108)

### Fixed

- browser.playwright_executable guidance, contrast/journey runners, and decline self-serve check (#43115)
- retire sealed generations held only by verified nested trash (GH#43111) (#43112)
- verify read-only GET requests and incomplete seed cycles (#43100)
- reconcile managed worktree process evidence once before resume ready (#43101)

## [3.39.425] - 2026-12-16

### Changed

- Tests: name failing line when suites exit without FAIL (GH#43080) (#43081)
- Tests: GH#43078 regression for reap-gate unreadable mtime (#43079)

### Fixed

- class diverged worktree refusal as code so continuation escalates (#43096)
- re-target tab status dot on saved-session switch (#43094)
- persist runtime.opencode.specialist_visibility in settings.json (#43095)
- stamp terminal-blocker seed completion on cursor wrap (GH#43091) (#43092)
- share one comment-thread snapshot across dispatch dedup layers (GH#43085) (#43088)
- bound claim consensus comment reads with since cursor (GH#43089) (#43090)
- treat tracked deletions and regenerable dirs as nothing-to-lose (GH#43086) (#43087)
- collision-free branch cache key for required contexts (GH#43083) (#43084)

## [3.39.424] - 2026-12-16

### Changed

- Maintenance: promote OpenCode v2 pin to 2.5.1 after passing canary (GH#43072) (#43073)

### Fixed

- admit shared-registry worktree owners into lifecycle cleanup authority (#43071)
- align loading page layout placeholders with hydrated interface (#43070)

## [3.39.423] - 2026-12-15

### Changed

- Maintenance: bump @fontsource/source-serif-4 from 5.3.1 to 5.3.2 (#43060)
- Maintenance: bump hono from 4.13.23 to 4.13.24 (#43059)
- Maintenance: bump @fontsource/dm-mono from 5.3.0 to 5.3.1 (Supersedes #43029) (#43057)
- Maintenance: update actions/setup-node to v7.2.0 (#43049)
- Maintenance: bump @fontsource/ibm-plex-serif from 5.3.0 to 5.3.1 (#43047)
- Maintenance: bump @fontsource/poppins to 5.3.1 (#43048)

### Fixed

- use /api/v1/account/balance and add optional edit flags (#43066)
- retire terminal managed worktrees through registry cleanup (#43064)
- allow isolated triage-review runtime past subagent-only guard (#43058)

## [3.39.422] - 2026-12-15

### Fixed

- support OpenCode 2.4.6 V2 schema and V2 service idle gate (#43027)
- judge lease expiry at transition entry on long threads (GH#43024) (#43025)
- preserve live Antigravity claims (#43023)
- reap signal-immune dummy sleep holders (GH#43020) (#43022)
- close and verify non-default branch leaf issues (GH#43016) (#43017)

## [3.39.421] - 2026-12-15

### Changed

- Refactor: delegate Bash worktree cleanup to the lifecycle registry (#43014)
- Refactor: lifecycle(4g) extract shared registry helpers and delete reclaim decision tree (#43011)
- Tests: cover dispatch deferral for adopted worker PRs (#42991)
- Tests: exercise run_number ordering with workflow-run fixtures (#42988)

### Fixed

- keep nested retirement trash outside worktrees (GH#43004) (#43005)
- preserve live needs-maintainer-input escalations on status:available issues (#43009)
- honour registry and symlink bases for permissions and scratch fetches (GH#43000) (#43002)
- reserve retirement budget in review_then_retire and ignore completed aidevops-publisher admin dirs (#43006)
- enforce cross-repository workspace boundaries (#43001)
- back off and log unclassified triage-runtime-failed (GH#42997) (#42998)
- wait for local pacing retry_at in record policy read (GH#42995) (#42996)
- honour verified-writer dated renewals in intake (GH#42992) (#42994)
- stop runner-health reap-gate steal on unreadable mtime (#42986)
- reread lane head after successful fallback in release-lane read (GH#42984) (#42985)
- guard crontab probes so systemd-only hosts do not log exit 127 (#42983)
- retire expired prelaunch claims on late exact CLAIM_RELEASED (GH#42979) (#42980)
- reap grace-held trash oldest-first under capacity pressure (GH#42975) (#42976)

## [3.39.420] - 2026-12-14

### Fixed

- exempt parked hold-for-review README overlap and refine workflow-strategy liveness rule (#42973)

## [3.39.419] - 2026-12-14

### Fixed

- source CI-skip detector at module load (GH#42966) (#42968)
- checkpoint re-arm no longer requires auto-dispatch label and logs refusals (GH#42946) (#42963)

## [3.39.418] - 2026-12-14

### Changed

- Tests: make approval-prefix assertions hermetic (GH#42965) (#42969)

### Fixed

- reap stale control and verifier worktrees and guide --sync-only scope (#42967)
- guard squash merges against inherited CI-skip directives (GH#42957) (#42958)
- provider outage releases no longer count as checkpoint stalls (#42962)

## [3.39.417] - 2026-12-14

### Changed

- Documentation: verify photo privacy in exported documents (#42945)
- Documentation: catch repetitive contrast endings in factual prose (#42942)

### Fixed

- seed non-ephemeral default service port 4097 in isolated V2 service.json (#42960)
- reconcile exited owner processes in worktree cleanup and dispatch reuse (GH#42955) (#42956)
- post-terminal recovery PR targets the merged PR's base branch (#42951)
- honor unexpired terminal blocker renewals across runners (GH#42943) (#42944)

## [3.39.416] - 2026-12-14

### Added

- Detect Backblaze memory growth and guard macOS service recovery (#42937)

### Changed

- Documentation: proof public document privacy and exported page breaks (#42939)

## [3.39.415] - 2026-12-14

### Added

- add --proposal strategy route and underlying-friction checks (#42930)

### Fixed

- preserve user routing overrides in registerResearchOnlyAgent (#42927)
- don't reuse Ref'd parent-task as interactive PR work issue (GH#42928) (#42931)
- exempt hold-for-review PR evidence from persistent_exclusion escalation (#42929)
- wait for required CI and repair PR-caused failures before POST_PR_HANDOFF on PR-only tasks (#42925)

## [3.39.414] - 2026-12-13

### Added

- secondary upstream image monitoring and standing-policy support (GH#42909) (#42910)
- add opt-in one-shot login trigger for reboot recovery (#42912)
- add quota-aware --runtime agy and opt-in OpenCode exhaustion fallback (#42898)

### Changed

- Maintenance: adopt cloudron/base:6.0.2 pinned base image (#42906)

### Fixed

- prevent provider auth/quota failures from HARD STOPping issues (#42914)
- keep unsigned requests whose linked PR is merged (#42908)
- keep caller GH_CONFIG_DIR on Linux V2 direct-binary launch (GH#42902) (#42905)

## [3.39.413] - 2026-12-13

### Added

- lazy extras rule, Build+ interactive tools, dual-pool agy routing, and Nano Banana image mode (#42894)

### Fixed

- repair two red suites on main (GH#42896) (#42899)
- unblock Qlty quota checks and parked release-hold deadlocks (#42897)

## [3.39.412] - 2026-12-13

### Added

- support OpenCode Mobile wildcard binds and pairing docs (#42891)

### Changed

- Documentation: refresh static star history (#42884)

### Fixed

- align pulse-routine-run-now.sh ROUTINE_STATE_FILE with Pulse (#42889)
- add service, managed, and rune to OPENCODE_MODES (#42890)

## [3.39.411] - 2026-12-13

### Added

- eliminate duplicate skills context bloat and turn-1 session.md read (#42881)

### Fixed

- explain Critical runtime handoffs on assigned issues (GH#42878) (#42880)

## [3.39.410] - 2026-12-13

### Added

- scan shared OpenCode V2 DB telemetry and route drift (#42873)

### Fixed

- enforce configured model on resumed V2 ACP sessions (#42874)
- keep stable non-symlink V2 AGENTS.md across runtime-bundle swaps (#42872)
- gate release lane reconcile and worktree creation on repos.json scope (#42871)
- reuse legacy unmarked session-cap splits (GH#42846) (#42847)
- classify structured 400 invalid_request_error as local_error (GH#42842) (#42844)
- treat abandoned worker draft sets as releasable (GH#42868) (#42870)
- recover worker tool visibility when NixOS marker absent (GH#42867) (#42869)
- treat unverifiable PR-target lookup as transient pr_lookup_uncertain (GH#42859) (#42860)
- detect worker headless env in commit-and-pr base validation (GH#42857) (#42858)
- treat crash_during_execution as stall-class checkpoint release (GH#42854) (#42855)
- review-handoff accepts body closing reference for non-default PR base (GH#42852) (#42853)
- worker-shell parity probe reports skipped parent tool and marker presence (#42849)
- resolve required contexts against PR base in pending-notice and CI repair (GH#42841) (#42843)

## [3.39.409] - 2026-12-13

### Added

- classify OpenCode v2 disconnect bursts in incident report (GH#42835) (#42836)

### Changed

- Tests: stabilize atomic lease verification on macOS (#42840)

### Fixed

- isolate inherited pool env in V2 implicit fallback test (#42839)
- surface persistent auto-update deploy refusals in pulse-state (GH#42829) (#42830)

## [3.39.408] - 2026-12-13

### Added

- affected-tests-helper selects and runs Node .mjs suites (#42825)

### Fixed

- surface interrupted interactive submissions on return (#42828)
- keep the release publisher alive when its invoking process dies (#42827)
- Reconcile vanished private scratch parents without authorizing removal (#42826)
- Preserve registry ownership during the cleanup soak (#42814)
- reconcile a publication-committing lane whose publisher stopped before any push (#42810)
- isolate V2 lifecycle and model-routing tests from host state (GH#42806) (#42807)

## [3.39.407] - 2026-12-12

### Added

- per-member OpenCode V2 model pin for remote-interactive agents, including compaction (#42805)

### Fixed

- keep the ACP Buzz reply MCP callable and stop fast when it is missing (#42804)

## [3.39.406] - 2026-12-12

### Fixed

- t19670 reduce repeated context and account for research and learning (#42797)
- repair four red shell suites on main (GH#42795) (#42796)
- surface and release consolidated successors that inherit a stale-recovery hold (#42784)

## [3.39.405] - 2026-12-12

### Added

- migrate saved V1 conversations with verified V2 recovery (#42747)

### Changed

- Maintenance: sync GitHub issue state to TODO.md [skip ci] (#42777)

### Fixed

- accept bracketed routes and preserve patterns across marker changes (#42790)
- confine OpenCode v2 undo snapshot capture (#42716)
- prefix footprint helper locals to avoid result-var shadowing (#42787)
- isolate native guard, offline preclaim and installer fixtures on macOS (#42785)
- retain remote AI review holds without granting retry authority (#42782)
- exempt consolidation-task from footprint overlap gate (#42781)
- recover blocked scope checkpoints and published dead-session conflicts (#42776)
- verify contributor permissions for supersession markers (GH#42773) (#42774)
- exclude unenrolled sealed worktrees from reuse instead of refusing dispatch (GH#42771) (#42772)
- surface CommandParseError reason in lifecycle admission (GH#42769) (#42770)
- separate missing deliverables from zero runtime activity (#42768)
- resolve required checks against each verified PR base (GH#42763) (#42765)
- surface blocked entries without re-arm evidence (#42766)
- recover short local-admission preflight deferrals (GH#42756) (#42757)
- ignore narrative dependency mentions (#42753)

## [3.39.404] - 2026-12-12

### Added

- complete portable discovery and preserve personal profiles on upgrade (#42746)

### Fixed

- Recover the exact signed snapshot after protected branch interruption (#42748)
- Prefer OpenAI for Pulse, workers and unpinned primary sessions (#42740)

## [3.39.403] - 2026-12-12

### Added

- add bounded OpenCode v2 incident reporting (#42717)

### Changed

- Maintenance: mark t19669 complete (pr:#42733 completed:2026-12-12) (#42734)
- GH#42711 fix(headless): restore V2 OpenAI OAuth and route standard and thinking to GPT-6.3 Astra (#42713)
- Maintenance: track inherited CI failures t19668 and t19669 (#42730)

### Fixed

- preserve assistant completions and verify V1 transcript imports (#42722)
- Restore generated slash commands in isolated OpenCode 2 profiles (#42737)
- bound terminal blocker circuit fixtures (t19669, GH#42729) (#42733)
- install ripgrep for affected script suites (#42732)
- Clarify when it is safe to close a session (#42725)

## [3.39.402] - 2026-12-12

### Added

- Add /optimise-cpu for applications, repositories and framework workers (#42692)
- restrict named data queries to listed Nextcloud groups (GH#42682) (#42683)
- cover every repository of an organization (--org, repeatable --repo) (GH#42679) (#42680)
- add opt-in macOS spotlight and backup coverage report (#42676)

### Changed

- Refactor: split assignment normalization out of pulse-issue-reconcile.sh (GH#21376) (#42697)
- Maintenance: mark t19665 complete (pr:#42689 completed:2026-12-12) (#42690)
- Tests: isolate authority and release signing fixtures (#42675)

### Fixed

- include late-merged PRs in pulse issue reconciliation lookup (GH#42708) (#42710)
- recover interrupted command registrations (#42698)
- protect registered OpenCode v2 shared service (GH#42700) (#42704)
- isolate macOS hoisted restore locks by destination (#42684)
- diagnose busy broad-root OpenCode clients (GH#42677) (#42678)
- repair three scheduled shell suite regressions (#42673)
- preserve base-specific required checks (GH#42669) (#42670)

## [3.39.401] - 2026-12-11

### Added

- add OpenCode (Rune) launcher attaching to isolated opencode2 service (#42630)

### Fixed

- send opencode.variant so creative executors observe parent effort (#42667)

## [3.39.400] - 2026-12-11

### Added

- add css-trial subcommand to accessibility-audit-helper.sh (#42659)
- auto-relink data-only For #N PRs whose issue closed completed (GH#42651) (#42653)

### Changed

- Refactor: move provider event mapping to sibling module (GH#42641) (#42642)
- Refactor: split checkpoint continuation ownership and attention modules (#42637)

### Fixed

- prevent TTY prompts during atomic GitHub cache writes (#42664)
- trigger same-tier fallback on inference-time HTTP 404 Model unavailable (#42661)
- clamp product reservation target to max_workers - 1 when ordinary repos are active (#42663)
- preserve declared custom local provider definitions in isolated config (#42658)
- ignore gitignored Python/uv artifacts in sealed-worktree retirement (#42660)
- honor AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 for origin:worker-takeover PRs (#42656)
- reconcile session-cap parents after split closes (GH#42652) (#42654)
- use bounded-age transport evidence when REST-core gate probe is deferred (#42646)
- bound terminal action for exhausted checkpoint continuation attention (GH#42639) (#42640)

## [3.39.399] - 2026-12-11

### Added

- require report link, verdict, next steps in research closing comments (#42628)
- deterministic apply-split helper for session_cap_split (GH#42618) (#42619)

### Changed

- Documentation: OpenCode (Rune) compatibility assessment (GH#42622) (#42624)

### Fixed

- probe custom routing-table providers (#42634)
- allow configured secondary PR bases and exclude base-held worker PRs from backlog guardrail (#42633)

## [3.39.398] - 2026-12-11

### Added

- support date-gated review:YYYY-MM-DD hold labels across dispatch, recovery, and /decisions (#42616)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42614)
- Tests: assert two-session prose cap budget=2 in terminal-blocker-reopen (#42607)

### Fixed

- classify aidevops-recovery-hold as named refusal (GH#42613) (#42615)
- build squash merge body from PR closing intent only (GH#42536) (#42611)
- prevent debt-gate status clobber, open-PR unassign, comment session risk escalation, and worker lease-token vault test block (#42609)
- extract \_apply_pr_base_arg in closed-issue bookkeeping test (GH#42608) (#42610)
- resolve required checks for the PR base branch and add --pr-base (GH#42602) (#42605)
- harden message helper runtime gate, receive isolation, ML-KEM validation (#42564)

## [3.39.397] - 2026-12-10

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42594)
- Maintenance: sync ref:GH#42504 to TODO.md (#42585)

### Fixed

- preserve live V2 OAuth pool across migration and guard sentinel key (#42600)
- support V1 opencode.jsonc in credential/MCP migration and seed (#42599)
- check runtime match in tabby-open and launch claim resume (#42601)
- recognize OpenCode 2 opencode.exe owner PID (#42598)
- skip unresumable V2 sessions and retry failed resumes fresh (GH#42455) (#42596)

## [3.39.396] - 2026-12-10

### Added

- add xAI SuperGrok OAuth subscription support to unified OAuth pool and V2 adapter (#42586)

## [3.39.395] - 2026-12-10

### Added

- include multi-harness usage and session time (#42584)
- registry retirement renames into trash with generation_id; shared trash executor with 48h grace (GH#42504) (#42573)

### Changed

- Refactor: split pulse-merge-process.sh below 2000 lines (GH#27171) (#42574)

### Fixed

- reconcile signed source-access broker before deploy and distinguish unreleased main broker drift (#42587)
- fail closed on profile helper skew, verify startup readiness, and clean prelaunch orphans (#42582)
- route opencode-acp and Buzz ACP through V2 when active profile is v2 (#42581)
- repair five red shell suites on main (GH#42576) (#42579)

## [3.39.394] - 2026-12-10

### Added

- unify V1/V2 OAuth pool, auto-migrate V1 API keys, surface auto-update refusals, and add README Upgrading guide (#42575)

### Fixed

- reconcile upgraded owner PQ keys on shared-knowledge export/grant (#42572)
- prevent V2 rewrite of shared V1 opencode.json and snapshot before writes (#42569)

## [3.39.393] - 2026-12-10

### Added

- migrate V1 session history into isolated V2 (#42568)
- provider credential parity and guided API-key migration (#42565)
- onboard user-defined V1 MCP servers into isolated V2 config (#42563)
- GH#42552 multi-harness GitHub signatures, session stats, and OpenCode 2 detection (#42555)
- detect and migrate custom Tabby V1 launch profiles (#42551)
- preserve retirement WIP as refs/aidevops/wip/\<generation> Git refs (t19659) (#42543)
- add ML-DSA-65 dual signatures to approvals, source-access, bindings, and release manifests (t19492) (#42531)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42541)

### Fixed

- move sandbox location and run refresh out of complexity-limited files (#42559)
- read ShellCheck pin from gate definition in main-health scan (GH#42549) (#42557)
- systemic pulse and worker fixes for unattended issues (#42558)
- preserve gopass store resolution across V2 XDG isolation (#42550)
- serialize record-outcome state updates with per-runner lock (#42534)
- recognize state/opencode/model.json and headless mode in v2-readiness (#42545)
- filter \_fetch_child_pr to closing/targeted PRs (t19663) (#42533)

## [3.39.392] - 2026-12-10

### Added

- document Ubuntu AppArmor userns fix and add status advisory (#42524)

## [3.39.391] - 2026-12-10

### Added

- add ML-DSA-65 dual signatures to Vault and shared knowledge (t19492) (#42523)
- hybrid ML-KEM-768+X25519 key wrapping for shared knowledge (t19491) (#42511)

### Changed

- Documentation: refresh static star history (#42518)

### Fixed

- safely upgrade isolated OpenCode V2 runtime to testedVersion (#42525)
- stop unattributed registry absences (t19662) (#42516)
- prevent V1/V2 OPENCODE_BIN split-brain and trip runner-health on CLI flag errors (#42515)
- parse Markdown phase tables with alphanumeric IDs and Gate dependencies (t19658) (#42513)

## [3.39.390] - 2026-12-10

### Added

- support hybrid ML-KEM-768 age1pq1 recipients with live interop check (t19491) (#42503)
- harden local TLS defaults, wp-fleet checks, and PQC posture (t19490) (#42499)
- hybrid ML-KEM-768 + X25519 HPKE envelopes for Vault device messages (t19491) (#42462)

### Fixed

- admit star-history PRs by verified diff scope and retire persistent anchor (#42506)
- wire V2 text-completion, compaction loop guard, and autocontinue parity (For #35902) (#42512)
- parallelize batch/triage prefetch and canonicalize triage review shape (GH#42497) (#42508)
- prevent parent-task budget starvation, Stage 1 parent scans, and needs-decomposition dead ends (#42507)
- skip protected draft PRs in pulse-draft-checkpoint-unblock (#42510)

## [3.39.389] - 2026-12-10

### Added

- generate V2 runtime-parity view from live probes (#42460)
- automated-hold clearing conditions and negative-cache re-arm bound (t19517, GH#41329) (#42436)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42485)
- Maintenance: sync GitHub issue refs to TODO.md (#42473)
- Refactor: split sandbox-exec-helper.sh into focused modules (GH#42444) (#42469)

### Fixed

- handle 0-byte V2 shared opencode.db and watcher flood in headless workers (GH#42433) (#42494)
- resolve XDG_DATA_HOME symlinks for snapshot init (GH#42489) (#42492)
- resolve realpath in test-gpt-image-tool.mjs projectRoot for macOS (GH#42490) (#42491)
- wire V2 server-to-TUI toast bridge and notice emitters (#42487)
- credit people only for origin:interactive issues they created (GH#42486) (#42488)
- skip sealed dirty/unpublished generation on closed-unmerged PR head (#42482)
- probe secret readability in worker sandbox before claim (GH#42474) (#42479)
- authorize message senders against pinned descriptors (GH#42475) (#42476)
- delta issue fetch uses --state all so closed issues are evicted (GH#42477) (#42478)
- review every ready row, then retire from a queue (t19656) (#42468)
- render failed open-issue fetch as unavailable, not empty (GH#42459) (#42466)
- admit unblocked lease-only attempt-end drafts to checkpoint continuation (#42464)
- treat clean verification-deferred families as neutral in pulse-check (GH#42453) (#42456)
- allow OpenCode V2 snapshot git init (#42449)
- label REST-core launch refusal separately from GraphQL circuit trips (#42450)

## [3.39.388] - 2026-12-10

### Added

- unify ShellCheck gate definitions and add parity test (GH#41328) (#42425)
- allow xhigh/max specialist_advisor variants and exempt from same-model parent clamp (#42434)
- derive fixture copy sets from source graph (For #41328) (#42424)
- shared external-outcome classifier and completion/rate-limit routing (t19517, For #41329) (#42432)
- single ownership resolver and conflict reason tokens (GH#41326) (#42430)
- host-fact resolvers and re-derivation validator (GH#41327) (#42423)

### Changed

- Tests: pin V1 profile in test-tool-version-check-opencode.sh (#42439)
- Maintenance: mark t19516 complete (pr:#42425 completed:2026-12-10) (#42435)
- Maintenance: mark t19515 complete (pr:#42423 completed:2026-12-10) (#42407)

### Fixed

- fall back unconfigured V2 to V1, classify exit-86 guards, and trip runner-health (#42437)
- keep runtime-events emitter contract for merged_pr_reap (#42431)

## [3.39.387] - 2026-12-10

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42415)
- Refactor: split release projection out of headless-runtime-failure.sh (#42394)

### Fixed

- fall back to V1 when default V2 is unconfigured, seed non-secret V1 config, and fix status preview (#42416)
- handle reusable workflow caller prefixes and verified non-scan gate needs (#42420)
- rename readonly DEFAULT_TIMEOUT, add edit subcommand, and refresh video-muapi.md (#42419)
- default AIDEVOPS_GH_ADMISSION_CLASS=delivery across interactive delivery commands (#42422)
- rename readonly DEFAULT_TIMEOUT to avoid shared-constants.sh collision (#42417)
- unify idle available-work gate exclusions with candidate builder (#42414)

## [3.39.386] - 2026-12-10

### Fixed

- keep stable non-symlink V2 plugin wrapper across bundle swaps (For #35902) (#42412)

## [3.39.385] - 2026-12-10

### Added

- opt-in headless macOS LaunchDaemon scheduler mode (GH#41252) (#41297)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42405)

### Fixed

- preserve isolated worker XDG/DB and defer service restart for connected TUI clients (For #35902) (#42408)

## [3.39.384] - 2026-12-10

### Added

- add paypal-helper.sh read-only Transaction Search export (GH#40522) (#40525)
- add revolut-helper.sh and wise-helper.sh read-only statement export (GH#40523) (#40530)

### Fixed

- omit V1 --agent TUI flag when launching isolated opencode2 from Tabby (#42403)
- detect lost runner-pinned artifacts as artifact_lost (#42402)

## [3.39.383] - 2026-12-10

### Changed

- Maintenance: mark t19653 complete (pr:#42368 completed:2026-12-09) (#42391)

### Fixed

- resolve selected profile in launcher and bypass legacy V1 service under v2 default (#42398)

## [3.39.382] - 2026-12-09

### Added

- promote isolated opencode2 (v2.4.6) to default runtime profile (#42396)

## [3.39.381] - 2026-12-09

### Added

- maintainers file chat issues without the review hold (#42368)
- optionally auto-join the agent to team group channels (#42373)
- support V2 schema in DB archive, retention, headless workers, and watchdogs (For #35902) (#42384)
- add V2 Tabby launcher handoff, idle-deferred restart, and OAuth UX (For #35902) (#42385)
- wire V2 resilience hooks, TUI toast helper, and update stale docs (#42386)
- add V1+V2 dual-DB support across all DB interrogation scripts (For #35902) (#42383)

### Changed

- Maintenance: mark t19655 complete (pr:#42374 completed:2026-12-09) (#42376)

### Fixed

- classify and cross-cycle cache TERMINAL_BLOCKER_SESSION_CAP_HOLD (#42390)
- keep dormant repos asleep on local_admission deferral (#42382)
- tighten data_exfiltration_dns pattern to avoid Markdown prose backtick false positives (#42380)
- include opencode-server shard in DB inventory, align 30d retention, and allow V2 idle-gate holders (#42360) (#42381)
- resolve OpenCode 2 opencode-cli owner PID and isolate shared-service sessions (#42378)

## [3.39.380] - 2026-12-09

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42377)

### Fixed

- wait-checks refreshes stale PR head (GH#42366) (#42375)
- re-check in-grace never-bound trees hourly, not daily (#42374)
- install pinned osv-scanner before Dependency Security scan (#42371)
- share wall-clock deadline across wrapper, admission retry and governor (#42364)
- repair four red shell suites on main (#42362)

## [3.39.379] - 2026-12-09

### Changed

- Maintenance: mark t19647 complete (pr:#42343 completed:2026-12-09) (#42345)

### Fixed

- record boot_id early and admit unavailable observation launches in worktree maintenance (#42358)
- emit outcome=skipped on lock-held and cadence worktree cleanup skips (#42359)

## [3.39.378] - 2026-12-09

### Added

- broker named read-only data queries (#42353)
- group people's issues by person with per-person counts (#42349)

### Fixed

- resolve archived todo/done task refs in resolve_task_gh_number (#42354)
- resolve head commit date beyond 100-commit gh pr view cap (#42350)
- call \_pre_edit_caller_is_headless_worker on feature/auto-\* branches (#42348)
- stop reading undeclared ctx.storage during plugin apply (#42346)
- treat claim-ready read deferrals as deferred launches and drain their releases first (#42344)
- self-heal no_worker_process trips, preserve early-exit excerpts, align diagnose count (#42336)
- detect 'at most N sessions' prose session caps in terminal-blocker-reopen (#42334)
- keep merged-PR lookup bound at last numeric tick (#42329)

## [3.39.377] - 2026-12-09

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#42324)
- Documentation: worktree removal triage and registry reliability checklist (#42314)
- Maintenance: sync GitHub issue refs to TODO.md (#42319)
- Maintenance: sync GitHub issue refs to TODO.md (#42318)
- Maintenance: sync GitHub issue refs to TODO.md (#42307)
- Maintenance: sync GitHub issue refs to TODO.md (#42291)
- Maintenance: mark t19641 complete (pr:#42285 completed:2026-12-09) (#42279)

### Fixed

- wait bounded local-admission deferrals in terminal verification and clean consolidation scratch files (#42325)
- accept 0700 worktree root in snapshot (GH#42310) (#42321)
- surface worker prelaunch lease deny reason and wait bounded local-admission reads (#42313)
- terminally reconcile planned retirements whose paths are all gone (GH#42299) (#42305)
- accept dirty-pr-sweep owner token as runtime admin file (GH#42297) (#42298)
- require no release in current attempt for lease-only recovery (GH#42295) (#42296)
- retry release-lane reads on gh-transport local-admission deferral (GH#42284) (#42285)

## [3.39.376] - 2026-12-09

### Added

- opt-in macOS worktree volume helper with same-volume dependency seed (#42252)
- add claim-pr to adopt worker PRs so review-thread workers defer (#41150)
- per-turn capability broker for audience-scoped files and review-held issues (#42271)

### Fixed

- keep @base64d filters on native gh --jq so wrapped contents base64 decodes (t19642) (#42287)
- make scheduler setup-failure suite pass on macOS (GH#41482) (#42280)
- load user-added V2 MCP servers on demand (#40965)
- bind release worktree lifetimes to executor and recover dead preparing lanes (#41946)
- accept sparse-checkout admin state in archive snapshot (#42219)
- require What next asks to stand alone (GH#42108) (#42245)

## [3.39.375] - 2026-12-09

### Added

- add OSV MAL-\* lockfile scan and IOC freshness warnings (#42264)

### Fixed

- retire conflicting interactive planning PRs whose task issue closed (GH#42272) (#42274)
- treat marker-less parent-task as needs-decomposition (GH#42262) (#42268)

## [3.39.374] - 2026-12-09

### Added

- route owner turns by unambiguous bare repository name (#42254)

### Changed

- Maintenance: add t19632-t19634 lifecycle phase-4 children (GH#42173, GH#42174, GH#42175) (#42176)

### Fixed

- stop release_lane_reconcile worktree leaks and add failure backoff (#42253)
- kill full worker process tree on watchdog stall and add registry release (#42255)

## [3.39.373] - 2026-12-09

### Added

- suggest repo:\<slug> in blocked-path replies for registered repos (#42250)

### Changed

- Maintenance: sync ref:GH#41531 to TODO.md (#42217)

### Fixed

- create Camoufox venv when directory is empty or incomplete (#42256)
- pace idle-event expiry so OpenCode tab launches are not starved by 'database is locked' (#42248)

## [3.39.372] - 2026-12-08

### Added

- let owners explicitly start registered routines in background with factual receipts (#42243)
- run owner turns ahead of queued timer/Attention turns and report queue position (#42240)
- resume OpenCode sessions after ACP restart instead of starting fresh (#42239)
- warn on built-in buzz.acp OpenCode and document minBuzzVersion hold (#42234)
- add aidevops agy-serve local HTTP wake server (GH#42197) (#42201)
- add registry-wide buzz.cross_repo_default for maintained repos and locked CLI setter (#42199)

### Changed

- Maintenance: bump anomalyco/opencode/github from 2.4.1 to 2.4.3 (#42218)
- Maintenance: bump vite from 8.3.8 to 8.4.0 (#42230)
- Maintenance: sync GitHub issue refs to TODO.md (#42227)
- Maintenance: bump hono from 4.13.21 to 4.13.23 (#42228)
- Maintenance: promote OpenCode v2 pin to 2.4.6 after passing canary (GH#42225) (#42226)
- Maintenance: bump @types/react from 19.3.0 to 19.3.3 (#42209)

### Fixed

- refuse to mutate immutable runtime bundle when cli_sha256 differs (#42238)
- allow needs-secret:\* capability labels through needs-\* hold filters (#42232)
- skip rerun of concurrency-superseded cancelled runs (#42223)
- harden interactive signature boundary against child overlap and concurrent footers (GH#42215) (#42224)
- exclude HTML comments and fences from planning task manifest count (#42221)
- scope interactive new-artifact metrics to incremental session boundary (#42192)
- hourly all-day event expiry with larger budget on 50GB+ DBs (GH#41712) (#42214)
- allow safe git init bundled -qb flags and not-yet-created -C directories (#42195)

## [3.39.371] - 2026-12-08

### Added

- add session-bus-relay App sidecar and watch-inbox CLI wake (GH#42194) (#42196)
- opt-in warm worktree pool for high-volume dispatch classes (GH#41530) (#42179)
- run the lifecycle registry pass before reclaim and observation-era passes (#42165)
- registry decides PR-finished worktree retirement and adopts backlog (t19625) (#42154)
- normalized harness reader model for session-miner (GH#42118) (#42156)

### Changed

- Maintenance: mark t19547 complete (pr:#42179 completed:2026-12-08) (#42172)
- Refactor: keep registry.py complexity flat for attribution (GH#42175) (#42177)
- Documentation: qualify one-line check guarantee to exit 0/1 (#42171)
- Maintenance: mark t19625 complete (pr:#42154 completed:2026-12-08) (#42133)

### Fixed

- prune runtime bundles under disk pressure and scale default max_bytes to volume (#42191)
- resolve gitignored .aidevops.json in upgrade-planning and harden TODO completion validation (#42190)
- repair red main shell suites (GH#42184) (#42198)
- skip dependency-blocked parent-task issues during phase filing and reconciliation (#42189)
- release dead-owner interactive footprint claims with empty worktree_path (#42188)
- include shared OpenCode DB in sessions --text under launcher XDG_DATA_HOME (#42187)
- release lifecycle admission when restore-proof slots are cleaned (#42182)
- point star-history at open tracking issue and fail on closed one (#42163)

## [3.39.370] - 2026-12-08

### Changed

- Refactor: split release publication controls reference into chapters (#42150)

### Fixed

- enforce REST-core worker reserve and mid-loop break in actions-event-policy --all-managed (GH#42151) (#42152)
- enforce shared REST-core worker reserve and run caps in issue-archive and dashboard-freshness (GH#42142) (#42147)

## [3.39.369] - 2026-12-08

### Added

- add opt-in cross-repo router and bounded per-repo ACP runtime pool (#42145)
- add Antigravity session-bus presence and hook inbox delivery (GH#42138) (#42141)
- add explicit owner-requested Pulse handoff and thread milestone callbacks (#42140)
- add aidevops buzz doctor detection, safe self-repair, and status summary (#42127)
- add context-efficient agy consultant subagent tool (GH#42116) (#42125)

### Changed

- Refactor: split \_triage_write_prompt_file below 100 lines (GH#42079) (#42144)
- Refactor: split prefetch_state into focused helpers (GH#42077) (#42139)

### Fixed

- recover dead ACP cwd, roll over runtime bundles, and prune stale worktree entries (#42135)

## [3.39.368] - 2026-12-08

### Added

- ingest Antigravity transcripts into external-sessions.db mirror (GH#42117) (#42126)
- add command-policy refusal rewrite hints and call-time Bash guidance (GH#42101) (#42115)

### Changed

- Maintenance: wip extract interactive PR activity age check (GH#42078) (#42128)

### Fixed

- preserve merge admission deferral diagnostics and default delivery class (GH#42119) (#42122)
- report policy-blocked and all-failed silent turns once per failure (#42123)
- classify REST-backed gh subcommands and gate contribution-watch on worker reserve (GH#42120) (#42121)
- read sparse config from resolved checkout ref (GH#41959) (#42129)

## [3.39.367] - 2026-12-08

### Changed

- Refactor: split routine issue body rendering (GH#42076) (#42112)

### Fixed

- gate background monitors on worker reserve and add mid-loop checks (GH#42099) (#42104)
- support bun.lock and lockfile-less scopes in baseline validator reproduction (#42113)
- protect Buzz persistent homes from registry sealing and add worktrees release (#42110)
- allow legacy YYYYMMDD_HHMMSS.json snapshots in backup retention (GH#42100) (#42105)

## [3.39.366] - 2026-12-08

### Added

- unattended progression and dead-executor reconciliation for post-preparation release lanes (#42089)

### Fixed

- sweep orphaned pulse temp dotfiles and rotate oversized companion logs (#42107)

## [3.39.365] - 2026-12-08

### Fixed

- gate mid-tier REST pollers on worker reserve and short-circuit on denial (GH#42083) (#42086)
- refuse sudo in update/setup and fix non-repo CWD bugs (GH#42084) (#42085)

## [3.39.364] - 2026-12-08

### Fixed

- classify intact other-key permission grants/withdrawals as UNVERIFIABLE_SIGNER (#42073)

## [3.39.363] - 2026-12-08

### Fixed

- converge interrupted retirement containers (t19623) (#42067)
- prevent automated PTY sudo hang in tool-version-check, fix worktrunk core formula, and speed up no-op updates (#42066)
- enforce REST-core worker reserve on stats-health-dashboard and stats-quality-sweep (#42064) (#42065)
- accept protected-main descendant bundle in adopt-published (GH#42061) (#42062)

## [3.39.362] - 2026-12-07

### Fixed

- avoid hanging on sudo source-access prompt in automated PTY sessions (#42052)
- enforce REST-core worker reserve on background helpers and defer redirect_spam_sweep (#42055) (#42058)

## [3.39.361] - 2026-12-07

### Changed

- Version bump and maintenance updates

## [3.39.360] - 2026-12-07

### Added

- warn on unapproved external PR linked to issue at confirm (#42023)

### Changed

- Documentation: update seo/ahrefs.md docs link and v3 endpoints (#42053)
- Maintenance: sync GitHub issue refs to TODO.md (#42049)

### Fixed

- eliminate broad-home/NixOS permission holds, closed-child unchecked-criteria holds, and stale needs-dependency/ai-recovery mismatches (#42050)
- accept preservation-merge heads in protected release head binding (#42051)

## [3.39.359] - 2026-12-07

### Changed

- Documentation: add Porkbun registrar support (services/hosting/porkbun.md) (#42044)

## [3.39.358] - 2026-12-07

### Added

- support global -C / --worktree flag in full-loop, review-evidence, and affected-tests helpers (#42032)

### Changed

- Maintenance: decompose parent #41956 into lifecycle cleanup children (#42035)

### Fixed

- hold missing-checks remediation during Actions outages and auto-rerun startup_failure on protected release PRs (#42033)
- expand gh_sweep_orphan_temps to clean leaked wrapper and pulse-merge temp artifacts (#42021)
- hash skill content bytes instead of bundle mtimes in scan_imported_skills cache (#42024)
- classify Qlty new-file gate rejections as PR-specific (#42030)
- surface aidevops_memory failure reason, guard entity migration, and bound semantic dedup (#42029)
- enforce per-PR mutual exclusion across CI-repair SHAs and remediation lanes (#42017)
- classify Qlty smell rejections by signature across aggregate jobs (#42016)

## [3.39.357] - 2026-12-07

### Fixed

- pre-probe local tier model availability before parallel candidate waves (#42014)
- unfreeze daily Work with AI stats, single-pass pmset snapshot, and OpenCode usage upper bound (#42008)
- slow-poll closed watches, settle merged PRs, and back off failed subscriber sends (#42010)

## [3.39.356] - 2026-12-07

### Added

- support repos.json buzz_media_roots with read-only broker and audited media-store helper (#41996)

## [3.39.355] - 2026-12-07

### Fixed

- unblock multi-repo person-stats cache refresh and drop empty-target duplicate-close warnings (#42001)
- resolve cross-repo Blocked by owner/repo#N against target repo (#41998)
- treat i18n message-catalog prose values as non-critical in runtime risk (GH#41913) (#41967)
- support descriptive routine IDs and per-repo routines in routines-health-helper (#41994)
- match desktop member names case-insensitively with candidate hints (#41995)
- make interactive PR tracking linkage idempotent (#41992)
- gate burst capability releases on failed self-probe and escalate persistent exclusions (#41988)

## [3.39.354] - 2026-12-07

### Changed

- Version bump and maintenance updates

## [3.39.353] - 2026-12-07

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#41984)

### Fixed

- exclude policy-gate workflow runs from systemic failure mining (GH#41977) (#41986)
- enroll and report framework PR worktrees in the registry (#41970)
- converge untagged-memory audit debt with default tags and backfill (GH#41872) (#41976)

## [3.39.352] - 2026-12-07

### Fixed

- validate throttle-report requester login (#41963)

## [3.39.351] - 2026-12-07

### Changed

- Maintenance: mark t19601 complete (pr:#41914 completed:2026-12-07) (#41950)

### Fixed

- classify GIT_DIR/GIT_WORK_TREE as init targets (GH#41744) (#41914)
- re-arm elapsed aidevops timers with OnActiveSec (#41941)

## [3.39.350] - 2026-12-07

### Fixed

- name and recover stale Git locks blocking worktree retirement (#41938)

## [3.39.349] - 2026-12-07

### Changed

- Maintenance: mark t19597 complete (pr:#41918 completed:2026-12-07) (#41912)

### Fixed

- preserve lint-staged_unstaged.patch and diagnose git_admin refusals (GH#41924) (#41939)
- publish trusted renewal for expired external_trigger recheck dates (GH#41836) (#41867)

## [3.39.348] - 2026-12-07

### Added

- seed-empty-remote and unborn-HEAD fresh-base fetch for empty repos (GH#41512) (#41644)

### Changed

- Refactor: split tests/test-ai-actions.sh into focused modules (GH#41810) (#41928)

### Fixed

- isolate memory-consolidation integration test and compact opportunity task refs (t19613) (#41915)
- refresh stale archive copies via upsert (GH#41902) (#41917)
- retire a delivered previous-attempt worktree when the continuation selector skips it (GH#41730) (#41918)
- refresh the live budget before each removal-verifier command (t19610) (#41888)
- defer before claim when the worker shell loses tools the pulse PATH has (#41919)
- run trash reaper in its own systemd unit so cleanup teardown cannot kill it (GH#41907) (#41909)
- repair Shell Suite Main Health reds (GH#41692) (#41695)

## [3.39.347] - 2026-12-07

### Added

- daily full-repository ShellCheck warning scan and full scope on pin or .shellcheckrc changes (GH#41859) (#41908)

### Changed

- Maintenance: mark t19535 complete (pr:#41891 completed:2026-12-07) (#41879)
- Refactor: local_only guidance module (GH#41475) (#41891)

### Fixed

- exempt instruction files from session-miner file-path disqualifier (t19557) (#41562)
- keep the worker PATH on NixOS (#41901)
- recover own-host failed pre-publication reserved lane and explain retry refusals (GH#41597) (#41785)

## [3.39.346] - 2026-12-07

### Fixed

- clear ShellCheck 0.12 warnings, sweep batch 4 (#41889)
- clear ShellCheck 0.12 warnings, sweep batch 5 (#41885)
- clear ShellCheck 0.12 warnings, sweep batch 3 (#41884)
- add wall-clock timeout and hung-lock guard (GH#41803) (#41823)
- clear ShellCheck 0.12 warnings, sweep batch 2 (#41876)
- primary-core write failure no longer escalates to global cooldown (GH#41858) (#41873)

## [3.39.345] - 2026-12-07

### Changed

- Maintenance: mark t19596 complete (pr:#41740 completed:2026-12-07) (#41866)

### Fixed

- strip task/issue prefix from commit subject in commitlint repos (#41881)
- clear ShellCheck 0.12 warnings in .agents/scripts batch 1 (add-skill … matterbridge) (#41871)
- screen inherited git config env by key for git init (GH#41768) (#41771)
- shrink worker idle windows under disk/quota pressure (GH#41728) (#41869)

## [3.39.344] - 2026-12-07

### Changed

- Refactor: split aidevops-init-lib.sh into focused modules (GH#41813) (#41843)
- Maintenance: sync GitHub issue refs to TODO.md (#41852)
- Refactor: split test-gh-wrapper-rest-fallback.sh into focused modules (#41854)
- Maintenance: mark t19594 complete (pr:#41735 completed:2026-12-07) (#41844)

### Fixed

- don't gitignore registry without a hub; warn on add/set (GH#41820) (#41849)
- report which headless owner proof failed and admit a worker's own launcher by session identity (GH#41783) (#41788)
- clear CRITICAL skill-scan false positive in sentry-gha-security-review (#41857)
- treat a merged PR at HEAD as a finished attempt while its issue stays open (GH#41729) (#41740)
- supervisor circuit breaker OPEN pauses new worker launches (t19600) (#41863)
- allow git-tracked secretlint config files in secret read guards (#41861)
- skip canonical fetches in read-only release status (GH#41837) (#41846)
- report deferred status convergence readback as exit 75 (#41727)

## [3.39.343] - 2026-12-07

### Added

- support global --repo / -C flag in worktree-helper.sh (#41851)

### Changed

- Refactor: split test-supervisor-state-machine.sh into focused modules (GH#41815) (#41830)
- Refactor: split test-profile-readme-boundary.sh into section modules (GH#41811) (#41833)
- Refactor: split test-ai-supervisor-e2e.sh into section modules (GH#41814) (#41828)
- Refactor: split sync-workflows-helper.sh into focused modules (GH#41812) (#41827)

### Fixed

- isolate stdin in test-pre-edit-check.sh under PTYs (#41850)
- fall back to SCRIPT_DIR when sibling helpers are not on PATH (#41841)
- honour quota soft limit and reserve per-worktree footprint in dispatch admission (GH#41726) (#41735)
- wait bounded local-admission deferrals on ready transition and self-heal drifted lockfiles (#41839)
- treat TSV/CSV data tables as low-risk paths (GH#41763) (#41794)
- return explicit decision allow from PreToolUse lifecycle hook (#41831) (#41832)

## [3.39.342] - 2026-12-07

### Added

- install aidevops as a native Antigravity / agy plugin (#41816) (#41818)

### Changed

- Maintenance: sync ref:GH#41597 to TODO.md (#41784)
- Maintenance: sync ref:GH#41765 to TODO.md (#41779)

### Fixed

- omit bare #41532 linkage from TODO archive PRs in non-framework repos (#41796)
- launch worker observer units outside the managed-worktree path (GH#41772) (#41797)
- git shim accepts npm's --no-replace-objects for init/clone (#41798)
- allow safe stream-only redirections, trailing semicolon, and bare env (#41786) (#41787)
- normalize worktree project names and populate git_branch and repo_slug (#41789) (#41790)
- exclude synthetic file-read parts and doc excerpts, add command_policy rule breakdown (#41791) (#41792)
- restrict \_clean_repo_slug to github.com origins (GH#41719) (#41782)
- durable recovery hold for stranded post-terminal commits (GH#41651) (#41780)

## [3.39.341] - 2026-12-07

### Changed

- Maintenance: mark t19605 complete (pr:#41767 completed:2026-12-06) (#41773)
- Refactor: split worktree-clean-lib.sh into sub-libraries (GH#41654) (#41774)
- Maintenance: mark t19604 complete (pr:#41757 completed:2026-12-06) (#41747)

### Fixed

- stable macOS host identity and foreign untouched-reservation recovery (GH#41775) (#41778)
- stub every git maintenance scheduler in the hygiene test (GH#41765) (#41776)
- treat unquoted newlines as command separators in the canonical shell parser (#41767)
- admit a headless worker's live ancestor owner in pre-edit-check (GH#41760) (#41766)
- accept screened -c global options for git init (#41761)
- setup-backblaze emits valid excludefname_rule (t19598) (#41739)

## [3.39.340] - 2026-12-06

### Added

- Nextcloud Talk AI team member with per-channel OpenCode sessions (GH#41600) (#41614)
- run monthly TODO archive from Pulse TODO sync (GH#41658) (#41674)

### Changed

- Maintenance: move two stale prompt-guard warn expectations to block (#41758)
- Maintenance: mark t19568 complete (pr:#41705 completed:2026-12-06) (#41713)
- Maintenance: mark t19585 complete (pr:#41693 completed:2026-12-06) (#41691)
- Maintenance: mark t19550 complete (pr:#41623 completed:2026-12-06) (#41684)
- Maintenance: mark t19579 complete (pr:#41665 completed:2026-12-06) (#41676)
- Maintenance: archive done and declined tasks to todo/done/ (GH#41532) (#41679)
- Maintenance: sync ref:GH#41664 to TODO.md (#41662)
- Refactor: split full-loop-release-aggregate-recovery.sh into sub-libraries (GH#41585) (#41652)

### Fixed

- accept GIT_CONFIG_GLOBAL/SYSTEM=/dev/null for git init (#41757)
- split contribution chart GraphQL batches on GitHub 502 timeouts (t19599) (#41741)
- narrow prompt-guard no-rules pattern to request shapes (#41756)
- add maintenance-incremental recovery command (GH#41734) (#41742)
- accept title and For/Ref corroboration in the CI repair ownership fence (#41751)
- wait for launchctl bootout before bootstrapping on install (#41750)
- renew the ready dispatch lease while the worker is alive (#41746)
- order REST check runs by creation id so superseded runs never win (#41745)
- treat deferred origin readback after clean PR create as non-failure (#41738)
- retire merged worktrees via O(1) trash and scale capacity pass (GH#41717) (#41721)
- treat literals moved into new split files as pre-existing (GH#41718) (#41722)
- gh-failure-miner dedupe by run ID and non-identifying signature (GH#41720) (#41724)
- park orphan leftovers in \<base>/\_orphan and expire buckets after 30 days (GH#41708) (#41725)
- skip full re-read of dependency-blocked terminal-blocker entries (GH#41710) (#41714)
- recognize owner-prefixed orphan siblings and schedule Pass 4 again (#41711)
- judge git init by its destination, not the caller's cwd (GH#41602) (#41705)
- isolate test fixtures from host registry; summarise held source-absence diagnostics (GH#41703) (#41706)
- throttle dry-run archive retention and log one summary row (GH#41699) (#41709)
- unique cleanup unit names and skip launch when a cleanup unit is active (GH#41701) (#41707)
- clamp idle-event expiry to the outer deadline and select candidates outside writes (#41697)
- diagnose installed-runtime canary failures under load (#41588)
- age out any worktree idle 30+ days (aged-idle), archiving local work first (#41693)
- prune legacy creation-backend rows of removed worktrees (GH#41680) (#41689)
- supply empty privacy inventory in star-history CI workflow (GH#41688) (#41690)
- gate declared predecessors with native blockedBy edges and status:blocked (t19584) (#41687)
- reclaim restore slots whose st_dev a reboot renumbered (GH#41677) (#41678)
- let todo/done archive pass privacy and file-size pre-push guards (GH#41673) (#41675)
- archive-aware planning publication on protected defaults (GH#41664) (#41667)
- finalize bounded operation when supervisor stalls after command exit (#41632)
- CI repair capacity refusals keep budget; ci route honours runtime-pending hold bypass (GH#41476) (#41668)
- reclaim detached planning-publication worktrees via commit-keyed PR lookup (GH#41454) (#41647)
- publish commits made after PR merge or issue close (GH#41637) (#41642)
- defer release launch when GitHub REST core quota is low (GH#41648) (#41655)
- treat deferred verification as neutral in worker failure families (GH#41649) (#41653)
- ruleset default-branch matching honours exclude patterns and branch target (GH#41607) (#41610)

## [3.39.339] - 2026-12-06

### Added

- run CI-pinned ruff + mypy in linters-local (GH#41619) (#41622)
- exclude canonical .git/worktrees metadata from backups and indexing (t19556) (#41563)
- task-scoped sparse checkouts for declared bulk-data paths (#41539)
- label not-posted-with-aidevops on unsigned external framework issues (#41533)
- add aidevops check-routines (GH#41469) (#41472)

### Changed

- Maintenance: sync ref:GH#41619 to TODO.md (#41635)
- Maintenance: sync GitHub issue refs to TODO.md (#41641)
- Maintenance: mark t19570 complete (pr:#41611 completed:2026-12-06) (#41621)
- Refactor: split gh-failure-miner-helper.sh into focused modules (GH#41433) (#41624)
- Maintenance: sync ref:GH#41599 to TODO.md (#41608)
- Maintenance: mark t19529 complete (pr:#41582 completed:2026-12-06) (#41587)
- Documentation: explain cold uncached request as LSAPI group OPcache loss (#41591)
- Maintenance: sync GitHub issue refs to TODO.md (#41579)
- Maintenance: sync GitHub issue refs to TODO.md (#41561)
- Maintenance: mark t19552 complete (pr:#41542 completed:2026-12-05) (#41546)
- Maintenance: add t19545 worktree-efficiency parent + children (t19546 done, t19529 re-parented), t19551 (#41544)
- Maintenance: add t19550 workflow-script-probe helper; t19544 → done (#41537)
- Refactor: split test-consolidation-dispatch.sh into modules (GH#41518) (#41522)
- Refactor: split repo-aidevops-health-helper into focused modules (GH#41513) (#41520)
- Maintenance: mark t19540 complete (pr:#41507 completed:2026-12-05) (#41496)
- Documentation: keyed HMAC credential comparison and PQ-hybrid SSH KEX guidance (t19540) (#41507)
- Refactor: remove worktree process census (For #41439) (#41492)
- Tests: retire obsolete lifecycle process-census fixture (#41495)
- Maintenance: mark t19525 complete (pr:#41449 completed:2026-12-05) (#41488)
- Documentation: drop stale process-census wording from lifecycle docstrings (For #41439) (#41489)
- Refactor: remove process cwd census from shell worktree removal (#41449)
- Maintenance: sync ref:GH#41465 to TODO.md (#41485)
- Maintenance: mark t19519 complete (pr:#41363 completed:2026-12-05) (#41468)

### Fixed

- write observability/metrics.jsonl from plugin (GH#41457) (#41650)
- replay lost failure transitions for fenced release claims (GH#41643) (#41645)
- gh-failure-miner open-issue lookup fails closed (GH#41429) (#41630)
- tbr record fails on unreadable policy (GH#41634) (#41639)
- recover fenced publication claims that failed before tagging (#41638)
- fail closed when owner-check staging write fails (GH#41464) (#41633)
- portable PATH sandbox for tool-absence test fixtures (#41611)
- O(1) worktree retirement via same-filesystem trash and background reaper (#41618)
- key runner-capability readable cache to refill-only runs (#41620)
- consolidation child planning-only; classify scope refusal (GH#41590) (#41616)
- use portable native Git in all agent-sync fixtures (#41606)
- report helper-timeout as transient retryable refusal (GH#41594) (#41613)
- collision-free cache key and cached-ancestry test (#41605)
- read rulesets via GraphQL fallback and report unreadable protection as UNKNOWN (#41603)
- recover stale foreign reserved lanes with a verified failed pre-publication record (#41604)
- refuse lane reservation when account cannot create v\* tags or trust its signer (#41595)
- exempt gate-owned file-size-debt issues from consolidation (GH#41573) (#41596)
- paginate run jobs and accept quoted gate needs (GH#41490) (#41592)
- fence stale foreign preparing release recovery (GH#41580) (#41584)
- footprint ignores bare directory tokens in Files Scope (GH#41583) (#41586)
- size lifecycle helper and removal timeouts to the tree (#41582)
- skip admin/auto-merge cycle when base has update ruleset (GH#41502) (#41577)
- publish reconciled TODO snapshots from stale checkouts (GH#41560) (#41565)
- key consolidation lock to a per-process token (GH#41566) (#41571)
- classify configured human label-gate checks as approval-pending, not CI repair (GH#41491) (#41578)
- protect persistent Buzz agent worktrees and live runtime bundles from cleanup (#41575)
- escalate empty and unverifiable staging containers once (GH#41545) (#41550)
- follow setup modules in buzz helper wiring test (#41567)
- let full-loop validators check PR base for chained node --test scripts (GH#41568) (#41572)
- keep fresh readable entries on transient check_timeout (GH#41555) (#41556)
- match private entity names case-insensitively in public writes (t19555) (#41554)
- clear SC2120 release-preflight blockers (GH#41541) (#41542)
- wait out gh-transport local admission deferral in release reads (GH#41543) (#41547)
- canonicalise worktree-add test fixture roots for macOS (GH#41540) (#41548)
- align claudecli text-only capabilities (GH#41523) (#41535)
- report systemd timer in repo-aidevops-health status (t19542) (#41525)
- use installed aidevops-\* systemd unit names in Linux routine descriptions (GH#41509) (#41515)
- probe installed aidevops-supervisor-pulse unit on Linux (GH#41500) (#41508)
- classify blocked exit after source cooldown as runner_capability_unmet (#41498)
- resolve aidevops CLI in secret gates and log yield cause (GH#41486) (#41487)
- remove worktree-lifecycle process cwd/fd census (part 1, For #41439) (#41446)
- bound lifecycle fixture calls and load-tolerant launch waits (#41480)
- surface rejected routines registry with specific cause and align health tool (GH#41467) (#41478)
- stable host gate for transient offload (GH#41465) (#41484)
- worker-watchdog uses shared scheduler resolver, no systemctl probe (GH#41361) (#41363)
- write routines registry atomically and validate before publish (t19532) (#41471)
- drop path census from unloaded-unit quiescence class (#41463)
- rederive stale runtime-pending risk from exact-head paths (GH#41460) (#41461)
- replace worktree process census with recorded-identity evidence (#41451)
- retry unknown ownership reads and release orphaned issues on worker_ownership_lost (#41450)
- keep full issue title when enrich built title is its 80-char truncation (#41448)
- absorb lifecycle admission contention instead of counting a worker failure (#41352)

## [3.39.338] - 2026-12-05

### Changed

- Maintenance: bump filelock to 4.3.0 (#41440)

### Fixed

- reclaim removes delivered squash-merged and patch-equivalent worktrees without archive (#41434)

## [3.39.337] - 2026-12-05

### Added

- derive references from the head branch's merged PR (#41408)

### Changed

- Refactor: split scratch classification (#41416)
- Maintenance: sync GitHub issue refs to TODO.md (#41413)

### Fixed

- disk-pressure hint names large toolchain caches (#41432)
- complexity guard reads canonical untracked .aidevops.json in linked worktrees (#41428)
- published-branch dirty check honors runtime-path exclusions (#41430)
- privacy guard resolves dangling origin/HEAD to a verified default ref (#41427)
- paginate marker lookup and qualify High/Critical guidance (GH#41423) (#41424)
- clear two red shell suites on main (GH#41422) (#41425)
- retire sealed generations with merged-PR HEAD and ignored dependency caches (GH#41350) (#41351)

## [3.39.336] - 2026-12-04

### Changed

- Tests: declare a 600s suite budget for test-pulse-cleanup-worker-owned-no-pr.sh (#41410)
- Maintenance: mark t19523 complete (pr:#41396 completed:2026-12-04) (#41392)

### Fixed

- require a linking keyword for GH#N body references in has-open-pr (#41404)
- count registry refusals in the cleanup outcome and point to the inspector opt-in (#41403)
- accept official Actions bot dependency-pass removals (#41401)
- interchange auto-dispatch/no-auto-dispatch for every writer; approval keeps an existing hold (#41396)
- needs-dependency transitions no longer stale signed issue approvals (t19524) (#41397)
- keep wrapped acceptance criteria in Done when (t19522) (#41389)
- preserve reviewed snapshot on abandoned same-source retry (#41383)
- reconcile dead owners, escalate stuck staging containers, exclude retiring trees from reuse (#41382)

## [3.39.335] - 2026-12-04

### Added

- show macOS local snapshots in cleanup report (t19512) (#41320)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#41360)
- Performance: run event totals scan after batches so idle-event expiry commits on huge DBs (GH#41308) (#41309)

### Fixed

- here-string musl detection to clear SC2337 release preflight (#41381)
- stop pulse-merge update-branch SIGPIPE flake and flag piped awk exit (#41378)
- budgeted per-branch PR lookup for merged PRs beyond the 200-PR window (#41372)
- report isolated OpenCode XDG Trash separately (#41369)
- show runtime holds and OAuth capacity (#41371)
- exclude standing dashboards before ranking (#41368)
- keep gh config dir in prospective cache fetch (GH#41345) (#41349)
- clear two red shell suites on main (GH#41338) (#41340)
- avoid retention init write contention (GH#41353) (#41355)
- resume interrupted retirement and log staging outcomes (#41358)
- skip final-fence cost gate only after the dedup pipeline passed it (GH#41344) (#41348)
- resume OpenCode statement interruptions (GH#41341) (#41342)
- ignore OpenCode runtime artifacts when retiring empty sealed generations (GH#41335) (#41336)
- retry transient prospective fetch authentication (#41333)
- report raw df, measured important usage and snapshots on refusal (GH#41330) (#41331)
- pass merge-pass head pin to scoped trust predicates (GH#41322) (#41324)
- classify keyword registry .toon data as Low runtime risk (#41323)

## [3.39.334] - 2026-12-04

### Changed

- Maintenance: sync ref:GH#41306 to TODO.md (#41310)

### Fixed

- retry timed-out canonical Git probes once and name the probe (#41316)

## [3.39.333] - 2026-12-04

### Changed

- Maintenance: cancel as superseded by GH#41281 (PR #41286) (#41304)

## [3.39.332] - 2026-12-03

### Added

- wordpress-validate re-checks stale WordPress validity; document Cloudways wp-salt.php cause (#41273)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#41298)
- Maintenance: mark t19502 complete (pr:#41289 completed:2026-12-03) (#41282)
- Refactor: move retention store init out of retention.mjs to avoid file-complexity regression (GH#41266) (#41291)

### Fixed

- avoid SC2337 pipefail race in agent-deploy mailbox check (#41300)
- see through aidevops shim for Nix-managed ShellCheck (#41292)
- fresh partial-delivery continuation sessions and branches (GH#41294) (#41296)
- resolve nvm default Node in agent deployment (GH#41248) (#41293)
- stop stale canonical snapshot from rendering as idle cache hit (#41280)
- run changed-file ShellCheck at warning severity in PR CI (t19505) (#41276)
- honour AIDEVOPS_SCHEDULER through one shared resolver (GH#41262) (#41289)
- oauth-pool rotation probe fixture copies launchd-domain-lib.sh (#41286)
- make repo-verify pre-push tests 13b hermetic when bun is installed (GH#41287) (#41290)
- re-read transient zero-status during concurrent interactive claim (#41277)
- dead interactive claim stamps no longer block dispatch forever after registry prune (#41275)
- continue setup and share host detection (GH#41260) (#41269)
- defer typecheck to CI when JS package manager is absent (GH#41261) (#41265)

## [3.39.331] - 2026-12-03

### Fixed

- clear ShellCheck 0.12 SC2337 release-preflight warnings in 9 changed scripts (#41270)
- resolve default branch and worktree bases with full refnames; diagnose and recover shadowing local refs (#41245)
- GH#41204 resolve launchd domain, verify registration, report NOT RUNNING when headless (#41259)
- setup repairs legacy shellcheck-wrapper copies shadowing Homebrew binary (t19496) (#41256)
- use full refnames for remaining short origin/\<branch> consumers (GH#41243) (#41254)

## [3.39.330] - 2026-12-03

### Added

- import getsentry gha-security-review skill (Apache-2.0) (#41220)
- pinned checksum-verified gitleaks, trivy, zizmor, osv-scanner (#41219)
- security-audit JSON report schema (t19487) (#41215)

### Changed

- Maintenance: record held PQC audit phase trackers for parent 41209 (#41232)
- Maintenance: mark t19488 complete (pr:#41220 completed:2026-12-03) (#41222)
- Maintenance: mark t19486 complete (pr:#41219 completed:2026-12-03) (#41217)
- Maintenance: sync GitHub issue refs to TODO.md (#41218)
- Maintenance: sync GitHub issue refs to TODO.md (#41206)
- Performance: prune inactive sessions in miner extraction (GH#41198) (#41199)

### Fixed

- clear ShellCheck 0.12 release-preflight warnings (SC2337, SC2115) (#41240)
- shellcheck-wrapper finds the Homebrew opt keg binary after an upgrade (#41236)
- add pulse_elsewhere registry marker for repos another runner dispatches (#41234)
- re-bind managed worktree identity after reboot device renumbering (#41238)
- skip stampless interactive auto-release while a worker or dispatch lease owns the issue (#41233)
- order same-second observations by id (GH#41223) (#41225)
- propagate headless wrapper ownership to tool shells (#41224)
- accept period after Runtime Testing verification level (GH#41210) (#41216)
- keep ownerless young cleanup lock, isolate test interval (GH#41202) (#41203)

## [3.39.329] - 2026-12-03

### Fixed

- skip session-miner extraction for stores with no new data (#41200)
- clear two red shell suites on main (GH#41195) (#41197)
- repair shell suite main-health regressions (GH#41194) (#41196)
- session miner reads per-project interactive stores (#41184)
- explain invalid secret names (GH#41186) (#41189)

## [3.39.328] - 2026-12-03

### Changed

- Documentation: seo-audit LCP hero discovery check (#41172)
- Maintenance: mark t19482 complete (pr:#41165 completed:2026-12-02) (#41167)

### Fixed

- exempt declared PR replacements from in-review footprint reservation (#41188)
- steer once on question-stop with open todos (#41183)
- route scheduled stats and miner gh reads via Pulse auth resolver (#41181)
- restore sanctioned initializing worktree recovery (GH#41180) (#41182)
- same-boot unloaded-unit quiescence evidence (#41179)
- defer worker completion proof on GitHub rate-limit instead of premature_exit (#41170) (#41173)
- failure-miner cross-event supersession and scheduled-rule body (#41174)
- route research-only away from linked worktrees (#41171)
- report GitHub read deferral distinctly in t2449 trust check (#41169)
- skip git fetch in read-only release status verification (t19482) (#41165)

## [3.39.327] - 2026-12-02

### Changed

- CI: bound Framework Validation shard jobs with timeout-minutes (#41157)

## [3.39.326] - 2026-12-02

### Fixed

- keep status:done when unlock runs on a closed issue (GH#41153) (#41155)
- quote systemd HOME assignment (GH#41124) (#41147)
- scan only newly added body lines in issue edit privacy guard (GH#41040) (#41111)

## [3.39.325] - 2026-12-02

### Added

- re-sync humanise.md with upstream humanizer v4.0.0 (#41117)

### Fixed

- canonical recovery follows a remote default-branch rename (#41137)
- activate nvm after login in all systemd generators (#41119)
- harden tabby session tests and lease open under load (GH#41129) (#41140)
- update test-memory-mail semantic scoped-filter assertions (GH#41135) (#41141)
- make three shell suites hermetic on non-FHS runners with exported git config (#41133)
- stop gh wrapper nounset leak and fix --repo extraction under zsh (#41142)
- fix memory recall returning nothing for multi-word queries (#41136)
- fix tabby temporary-inventory detection on macOS (#41132)
- fix zsh source path for mkdir-exclusive.sh (#41128)
- verify dormancy entry against a live newest-open-issue probe (#41130)
- protect blocked-owned companion labels from enrich reconcile (#41127)
- classify transient GitHub transport and privacy-verification faults as transient, not capability blockers (#41116)
- align privacy-guard redaction with the scanner's match forms and boundaries (#41115)
- keep PR checkpoint continuation recovery bundles under the worker-writable temp root (#41113)
- restore terminal modes after the OpenCode TUI dies by a signal (#41112)
- prefer original-language YouTube captions over auto-translated tracks (#41105)

## [3.39.324] - 2026-12-02

### Changed

- Tests: split pipe-handling cases to keep test function under complexity limit (#41098)
- Maintenance: bump secretlint from 14.0.1 to 14.1.0 (Supersedes #40928) (#41097)

### Fixed

- stop supervisor lane killing the advisory job and leaking /tmp snapshots (#41110)
- admit repository-metrics routine PR in worker identity guard (#41109)
- create fresh Dependabot intake when PR is retargeted to a new head (GH#41092) (#41094)
- keep external_trigger_pending hold for CONTRIBUTOR observations with write permission (GH#41082) (#41090)
- add guarded recover-initializing for interrupted worktree add (GH#41088) (#41091)
- classify unlabeled worker draft by trusted lease provenance in dispatch dedup (GH#41084) (#41089)
- retire empty-diff worker PRs and stop treating them as PR evidence (GH#41083) (#41087)
- release burst capability holds after framework deploy (GH#41068) (#41080)
- bound hoisted reconcile portably, clean partial trees, probe clone support in tests (#41075)

## [3.39.323] - 2026-12-02

### Fixed

- guard empty probe passthrough on Bash 3.2 (GH#41061) (#41064)
- preserve published commit-and-pr history (GH#41052) (#41056)

## [3.39.322] - 2026-12-02

### Fixed

- let Seatbelt dispatch exec setuid /bin/ps so workers resolve their runtime owner (#41060)
- carry private primary-agent links into staged bundle before activation (#41058)
- resume transient resource contention (#41047)
- regenerate final runtime metadata (GH#41053) (#41055)
- isolate worker fixtures and reject empty handoffs (GH#41048) (#41049)
- peer-runner external_trigger_pending observation keeps reconciler hold (#41042)
- reconcile unlabeled merged partial continuations (#41046)
- contain macOS worker signal delivery (GH#41037) (#41045)

## [3.39.321] - 2026-12-02

### Changed

- Tests: guard empty unborn_dirty_args expansion for Bash 3.2 (#41039)

### Fixed

- load shared-constants before argv parsing and side effects (#41035)
- exclude dispatcher-held candidates from underfill availability (#41031)
- drop inherited opencode2 profile with its foreign OPENCODE_CONFIG (#41033)
- seed AGENTS.md, README.md and .gitignore only when absent (#41032)

## [3.39.320] - 2026-12-02

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#41027)
- Maintenance: promote OpenCode v2 pin to 2.4.3 after passing canary (GH#41022) (#41024)
- Maintenance: mark t19469 complete (pr:#41011 completed:2026-12-02) (#41015)

### Fixed

- torn shared ps-table rows can no longer make cleanup SIGTERM every macOS app (#41030)

## [3.39.319] - 2026-12-02

### Added

- support source-only releases in release-verify (GH#41010) (#41014)
- scripted-provider opencode serve harness for plugin runtime verification (#41017)

### Fixed

- classify read-ramp deferral in merge review-thread and closure-metadata gates (#40995)

## [3.39.318] - 2026-12-02

### Changed

- Documentation: document fd-3 pattern for interactive read in while-read loops (#41013)
- Maintenance: mark t19468 complete (pr:#40994 completed:2026-12-01) (#41000)

### Fixed

- sync private agent sources in incremental/scoped deploys and prune stale prompt refs (#41011)
- raise adaptive-thinking output budget and auto-continue reasoning-exhausted turns (#41009)
- address review on blocked-release recovery (GH#41004) (#41006)
- repair consolidation permission-history fixture (GH#40997) (#41003)

## [3.39.317] - 2026-12-02

### Changed

- Maintenance: mark t19466 complete (pr:#40981 completed:2026-12-01) (#40987)

### Fixed

- stop flagging executable/directory \*\_PATH MCP env references (#40999)
- recognise setup-managed launchers and never recommend removing every install (#40996)
- defer post-release deploy on setup-lock contention (t19468) (#40994)
- append linked-issue footer to commit-and-pr commits (#40973)

## [3.39.316] - 2026-12-01

### Added

- hard-link unchanged untracked payload files across dirty-worktree backups (#40975)

### Changed

- Refactor: split full-loop merge into focused modules (#40977)
- Maintenance: add t19466 interactive-start sibling worktree fix and t19467 cross-filesystem recipe (GH#40979, GH#40983) (#40984)
- Maintenance: mark t19465 complete (pr:#40975 completed:2026-12-01) (#40974)

### Fixed

- never reuse a sibling issue's linked worktree (#40981)

## [3.39.315] - 2026-12-01

### Fixed

- load every MCP on demand, including user-added servers (#40964)

## [3.39.314] - 2026-12-01

### Added

- add credential-argv-check guard for curl argv secrets (GH#40949) (#40950)

### Changed

- Maintenance: bump hono from 4.13.19 to 4.13.21 (#40960)
- Maintenance: bump secretlint from 13.1.0 to 14.0.1 (#40945)
- Maintenance: sync GitHub issue refs to TODO.md (#40956)

### Fixed

- dirty-worktree backups survive repo moves; protect and report the backup store (#40966)
- bump node-forge to 1.4.4 in worker-egress-srt lockfile (#40953)
- persist compaction entitlement rejections and notify once (GH#40922) (#40940)
- isolate fixture lifecycle identity and expose scratch errors (#40943)

## [3.39.313] - 2026-12-01

### Fixed

- send GSC bearer token through curl stdin, not argv (#40948)

## [3.39.312] - 2026-12-01

### Changed

- Maintenance: bump actions group with 3 updates (Supersedes #40929) (#40934)
- Maintenance: bump @types/bun from 1.4.4 to 1.4.5 (#40935)

### Fixed

- protect recovery publication from aggregate starvation and HUP (#40941)
- rotate off a usage-exhausted OpenAI pool (t19460) (#40923)

## [3.39.311] - 2026-12-01

### Changed

- Tests: cover post-login nvm activation and cron transport (#40918)

### Fixed

- recover from stale origin/HEAD naming a deleted branch (GH#40916) (#40924)
- exclude draft-PR failures from the systemic count (#40920)
- t19458 port dev-browser integration to upstream v1 (#40913) (#40915)
- let untried runner launch once through probe=falsified fleet hold (#40910)
- declare suite-timeout budget for test-full-loop-merge.sh (#40905)

## [3.39.310] - 2026-12-01

### Changed

- Maintenance: mark t19454 complete (pr:#40895 completed:2026-12-01) (#40897)

## [3.39.309] - 2026-12-01

### Changed

- Maintenance: project active permission-history holds back to labels (#40899)
- Maintenance: sync GitHub issue refs to TODO.md (#40898)
- Refactor: split hostinger.md into chapter files (GH#40891) (#40894)

### Fixed

- harden baseline reproduction per review (GH#40892) (#40895)
- dirty_pr_sweep resumes after last completed repo via per-repo cursor (GH#40884) (#40886)
- resolve cross-spawn to patched 7.1.2 (GH#40887) (#40889)
- stale-recovery merged lookup bound uses claim window, never now (GH#40882) (#40885)

## [3.39.308] - 2026-12-01

### Changed

- Maintenance: mark t19453 complete (pr:#40881 completed:2026-12-01) (#40876)

### Fixed

- approval final-state check accepts concurrent status:claimed interactive claim (#40881)

## [3.39.307] - 2026-12-01

### Added

- stranded-heading page breaks via document-creation-helper.sh paginate (t19449) (#40865)

### Fixed

- snapshot linked OpenCode commands into pinned runtime anchors; fix lost in-flight SQLite exit writes (GH#40877) (#40879)
- release footprint reservation for in-review issues no open PR references (#40880)
- report declined permissions and allow registered-repo reads in remote sessions (#40874)
- plugin sessions get Buzz-tools publication guidance (#40872)

## [3.39.306] - 2026-12-01

### Added

- allow worker --keep-issue-open with partial-delivery authorization (#40842)

### Fixed

- escape literal $XDG_RUNTIME_DIR in investigation body (#40870)
- normalise trailing whitespace on TERMINAL_BLOCKER\_\* lines (#40867)

## [3.39.305] - 2026-11-30

### Fixed

- clear orphan fast-fail lock with zero-byte owner.pid (#40856)
- stub uname in scheduler dedup test for host independence (#40857)
- run wp-fleet core-minor remote payload on Python 3.6 (#40854)

## [3.39.304] - 2026-11-30

### Changed

- Version bump and maintenance updates

## [3.39.303] - 2026-11-30

### Added

- named-model-review child profile for explicitly named models (GH#40771) (#40773)
- professional-document profile for statements, submissions and reports (GH#40845) (#40847)
- let a worker runtime-verify High-risk, credential-free runtime-pending PRs (GH#40607) (#40835)

### Changed

- Maintenance: mark t19448 complete (pr:#40851 completed:2026-11-30) (#40848)
- Maintenance: sync GitHub issue refs to TODO.md (#40849)
- Documentation: paged layout standard for structured documents (GH#40850) (#40851)

### Fixed

- pin planning PR decision for inner publisher (GH#40844) (#40846)
- persist registration and command links across updates (GH#40839) (#40841)

## [3.39.302] - 2026-11-30

### Changed

- Maintenance: park GH#40782 Linux keyring runtime probe under todo/research (GH#40806) (#40833)
- Refactor: use the auto-update scheduler module (#40832)
- Documentation: hostinger origin TLS before cutover, port-80 marker proof, WP-CLI limits (#40823)

### Fixed

- non-issue session signing failure is audit-only (#40811)
- read keyring Locked via Properties.GetAll to avoid gnome-keyring abort (GH#40814) (#40821)

## [3.39.301] - 2026-11-30

### Added

- add aidevops runtime-bundle prune and stale staging cleanup (#40826)
- add Apple Mail thread export to email-export-helper (GH#40803) (#40804)

### Fixed

- planning guard refusal caused by /dev/stderr redirect failure on socket stderr (#40828)
- refresh loaded auto-update LaunchAgent PATH and resolve keg-only node (GH#40815) (#40827)
- tolerate unrelated lsof stat warnings in macOS retirement census (GH#40813) (#40822)
- drop aggregator jobs failing only because upstream failed (GH#40812) (#40824)
- align shell suites with claim-task-id module split and uutils mkdir (#40819)

## [3.39.300] - 2026-11-30

### Changed

- Maintenance: mark t19441 complete (pr:#40793 completed:2026-11-30) (#40800)

### Fixed

- memoize CI-routed terminal-red PRs while the exact-head repair is live (#40802)

## [3.39.299] - 2026-11-30

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#40798)
- Maintenance: sync GitHub issue refs to TODO.md (#40795)
- Maintenance: fix dns-helper Cloudflare delete selecting the wrong same-name record (#40785)
- Refactor: split claim-task-id.sh and counter into \<=1200-line modules (#40781)

### Fixed

- stop scripts silencing their own stderr after the Bash 3.2 re-exec (#40793)
- report todo_commit_push failure reasons when no log file is set (#40796)
- parse bare NAME=value credential lines without losing BASH_REMATCH (#40790)
- read OpenCode 2 session_v2/session_message tables (#40786)
- defer external_trigger_pending release to the circuit hold authority (#40779)

## [3.39.298] - 2026-11-29

### Fixed

- restore pulse watchdog and stats-wrapper when the pulse resumes (#40772)
- tolerate killpg EPERM, report auth_unavailable, classify tool errors (GH#40664) (#40665)
- let conflict route proceed on runtime-pending-only worker holds (GH#40768) (#40770)
- skip or fall back when canary rejects model_unavailable instead of claiming (GH#40765) (#40766)
- release worker claim when own partial PR merges without CLAIM_RELEASED (GH#40762) (#40763)
- rescale legacy repository overrides against current tier defaults (GH#40761) (#40764)
- cross-check empty merged-PR lookup before t2008 stale escalation (#40760)
- log dependency_blocked signal in blocker re-arm (GH#40757) (#40758)

## [3.39.297] - 2026-11-29

### Fixed

- escape Markdown emphasis in generated CHANGELOG bullets (#40753)
- silence jq ambiguous check error in stale-pending probe (#40749)

## [3.39.296] - 2026-11-29

### Added

- system-wide resource hotspot report with session mapping (t19438) (#40709)

### Changed

- Tests: name the failing default-budget assertion in terminal-blocker tests (#40746)
- Performance: memoize consolidation-child dispatch deferrals and interactive-owned merge deferrals (#40743)
- Maintenance: mark t19438 complete (pr:#40709 completed:2026-11-29) (#40712)
- Maintenance: sync GitHub issue refs to TODO.md (#40708)
- Maintenance: mark t19439 complete (pr:#40705 completed:2026-11-29) (#40707)

### Fixed

- boost CI and conflict repair candidates in dispatch ranking (#40742)
- pair scan-pr preview entries with their thread IDs (#40741)
- hold zero-job startup_failure behind settle window in failure miner (GH#40695) (#40738)
- bound attention-only worker draft holds with terminal action (GH#40725) (#40740)
- accept colon and hyphen Verification separators (#40739)
- copy full-loop-helper-subject.sh into index test fixtures (GH#40733) (#40735)
- label star-history refresh PR origin to pass worker identity gate (#40732)
- accept viewerPermission when REST permissions all false (GH#40729) (#40730)
- allow count-only DESIGN.md edits in services-sync trust (GH#40723) (#40724)
- treat bash /dev/* and /proc/* permission captures as owned recovery (#40721)
- bound stale lease-lock reclaim failures (#40715)
- treat session_cap_split continuations as dispatchable specs in the consolidated gate (#40714)
- skip unchanged agents snapshots, exclude new ones from backup (t19439) (#40705)
- rank Backblaze upload churn and stop trusting Apple-exclusion inheritance (t19437) (#40702)

## [3.39.295] - 2026-11-29

### Fixed

- return patch-to-parent outcome for delegated child pre-edit refusals (#40698)
- reroute uncredentialed compaction pins in headless workers (#40697)
- share persistent ssh ControlMaster per destination in remote-sync (#40696)
- defer review routing for claimed issues and stale reviews (#40692)
- guard unset DEP_GRAPH_CACHE_FILE in pulse-dep-graph (GH#40689) (#40690)
- preserve cross-repo dispatch blockers (#40687)
- normalize invented task prefixes before merge (#40679)
- recommend incremental maintenance and report concurrent gc remediation (GH#40682) (#40683)
- label-invariant orphan repair covers needs-source-access (GH#40680) (#40681)
- apply consolidation protection guards on terminal-breaker route (GH#40676) (#40677)

## [3.39.294] - 2026-11-28

### Added

- expire runner-local source-host exclusions (#40671)

### Fixed

- protect dependency targets and recovery notes from consolidation (#40670)
- resolve superseded cancelled check suites by newest named check run (#40672)
- make consolidation task brief commands pass command policy (#40673)
- narrow homoglyph HIGH matches (GH#40666) (#40667)
- bound worker device access (GH#40602) (#40603)
- repair shell suite bootstrap fixtures for GH#40661 (#40662)
- count consecutive no_work failures, not cumulative fast-fail total (#40659)

## [3.39.293] - 2026-11-28

### Changed

- Maintenance: mark t19435 complete (pr:#40646 completed:2026-11-28) (#40648)

### Fixed

- repair gc.log stale-reflog warnings in maintenance-gc (#40653)
- cap prompt-guard file scans and skip base64 on oversize files (#40650)
- detect macOS fseventsd memory runaway (GH#40645) (#40647)
- keep release status read-only in canonical checkout (#40646)

## [3.39.292] - 2026-11-27

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#40640)
- Maintenance: mark t19433 complete (pr:#40631 completed:2026-11-27) (#40632)
- Maintenance: sync GitHub issue refs to TODO.md (#40633)
- Maintenance: sync GitHub issue refs to TODO.md (#40630)
- Maintenance: mark t19431 complete (pr:#40611 completed:2026-11-27) (#40614)

### Fixed

- wait-checks reads required contexts without admin rights (#40639)
- try local Linux/container/WordPress substitutes before runner_capability_unmet (#40637)
- share per-issue footprint rule between in-flight cache and defer wake (GH#40634) (#40635)
- emlx fallback and live-store index warning for Spotlight backend (#40619)
- split incremental session-time modules to clear Qlty smells (#40631)
- detect live repack processes before gc.pid-based cleanup (GH#40618) (#40624)
- reconcile stale PR body when open head PR exists (GH#40622) (#40625)
- preserve literal apostrophes in fallback redaction (#40623)
- keywords sweep treats scaffold-only registries as populated (#40621)
- decode quoted credential values consistently (GH#40613) (#40615)
- resolve wrapper symlink before sourcing mkdir-exclusive.sh (#40611)

## [3.39.291] - 2026-11-27

### Fixed

- serve AI Model Usage from an incremental rollup; keep published tables when observability is incomplete (#40610)

## [3.39.290] - 2026-11-27

### Added

- pass NPM_CONFIG_GLOBALCONFIG and DOCKER_HOST to worker sandbox (GH#40566) (#40567)

### Changed

- Maintenance: mark t19425 complete (pr:#40591 completed:2026-11-27) (#40601)
- Maintenance: sync GitHub issue refs to TODO.md (#40594)
- Maintenance: mark t19426 complete (pr:#40587 completed:2026-11-27) (#40592)
- Maintenance: sync GitHub issue refs to TODO.md (#40577)
- Maintenance: mark t19417 complete (pr:#40533 completed:2026-11-27) (#40563)

### Fixed

- preserve mkdir exclusivity under uutils (GH#40582) (#40591)
- skip orphan TODO seeding when an open PR adds the row (#40598)
- require explicit closure intent (#40593)
- start rerun marker on its own line (#40587)
- remove early-exit pipe readers from checkout-order suite (#40589)
- relationship-deadline suite tolerates 1-3s per-operation timing (#40588)
- treat NO_APPROVAL as expected approval state (#40576)
- resume half-removed worktrees instead of retaining them forever (#40570)
- audit comment on auto claim release and bind stamp PID to start time (GH#40572) (#40574)
- diagnose unreadable CWDs across UIDs and threads (GH#40571) (#40573)
- ignore bare 'session' noun in PR prose for risk classification (GH#40564) (#40565)
- surface and fix Linux-only red health suites (GH#40529) (#40533)
- explain planning publication merge conflicts from stale HEAD (GH#40552) (#40556)
- write decision-race fixture issue.json atomically (#40561)
- reclaim stale locks only against the judged instance (#40557)
- reap exhausted orphan supervisors (#40559)

## [3.39.289] - 2026-11-27

### Added

- warn when an auto-dispatch issue is filed in a pulse-off repo (#40531)

### Changed

- Maintenance: mark t19418 complete (pr:#40542 completed:2026-11-27) (#40546)
- Maintenance: mark t19404 complete (pr:#40531 completed:2026-11-27) (#40534)
- Maintenance: mark t19414 complete (pr:#40519 completed:2026-11-27) (#40526)
- Maintenance: mark t19413 complete (pr:#40514 completed:2026-11-26) (#40515)
- Maintenance: mark t19411 complete (pr:#40512 completed:2026-11-26) (#40510)
- Maintenance: sync GitHub issue refs to TODO.md (#40503)
- Maintenance: mark t19408 complete (pr:#40496 completed:2026-11-26) (#40500)

### Fixed

- repoint same-source command symlinks from stale bundles instead of suffixing (#40545)
- pin dep-graph refresh budget test to a virtual clock (#40540)
- accept -sN continuation branches in provenance gate (#40527)
- mark OpenCode runtime explicitly in gh-signature DB fixtures (#40420)
- run privacy guard before task-ID allocation (#40519)
- make quickfile Task-delegable from Build+ and fail fast on subagent-only headless --agent (#40520)
- skip live title check in todo-collision tests 5-8 (#40521)
- keywords issue sweep must not refile declined or upstream-resolved work (#40514)
- classify generated _reports artifacts as low runtime risk (#40512)
- render brand guideline swatches with DESIGN.md token colours (#40509)
- exclude archived repositories from autonomy report owner scopes (Resolves #40506) (#40507)
- restore archived worker sessions from monthly segments (Resolves #40419) (#40505)
- skip escaped quotes in string-literal ratchet extraction (GH#40502) (#40504)
- size retention physically, prune tool_calls, reclaim pages (GH#40498) (#40499)

## [3.39.288] - 2026-11-26

### Fixed

- point CodeFactor failure guidance at check-run annotations (#40496)

## [3.39.287] - 2026-11-26

### Added

- add orphan backup ref cleanup to dirty-worktree-backup-helper (#40488)

### Fixed

- scrub Google API keys (AIza prefix, keyString field) in credential scrubbers (#40484)
- use portable stat helper in launcher test (GH#40491) (#40494)
- report legacy worktree bases and size pack temporaries (#40492)
- calibrate cost-breaker budgets to measured single-attempt token tails (GH#40483) (#40486)

## [3.39.286] - 2026-11-26

### Added

- archive index with restored marks (For #40419) (#40480)
- migrate legacy archive into monthly segments (phase 3, For #40419) (#40478)
- monthly archive segments and sealing (phase 2, For #40419) (#40475)
- resolve archive segments in readers (phase 1, For #40419) (#40474)
- add --attention human-prompt section to autonomy report (#40472)
- add read-only autonomy outcome report (#40466)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#40477)

### Fixed

- parse credentials.sh instead of sourcing; add credentials-lint (GH#40479) (#40481)
- defer timed-out terminal-blocker entries (GH#40471) (#40473)
- create the worktree in the --repo target (GH#40463) (#40467)

## [3.39.285] - 2026-11-26

### Added

- share hardened ManageSieve client and keep-and-copy commands (#40433)

### Changed

- Tests: make deadline cases load-tolerant (GH#40452) (#40454)
- Maintenance: sync GitHub issue refs to TODO.md (#40446)

### Fixed

- OAuth MCP login reaches aidevops-launched OpenCode sessions (#40464)
- report-token-use reads per-project interactive OpenCode DBs (GH#40457) (#40458)
- catch-up budget after repeated deferrals (GH#40418) (#40436)
- size OpenCode DB VACUUM free-space gate from live pages (#40453)
- permission-broker proc read test passes on macOS (t19403) (#40456)
- scan recent pulse logs in one pass and treat Darwin killpg EPERM as an empty group
- stop rearm receipt replay re-releasing a newer status:blocked (GH#40445)
- let the elapsed cap wait for an in-flight tool's declared timeout (#40442)
- checkpoint triage can classify live lock contention as resource_contended (#40438)

## [3.39.284] - 2026-11-25

### Added

- support GPT Image 2.6 complexity and transparent background (GH#40135) (#40194)

### Fixed

- gate-blocked worktrees refuse edits/commits; retry author lookup without containment label (GH#40288) (#40434)
- seed worker DB from a cached schema template when the shared DB is locked (#40428)

## [3.39.283] - 2026-11-25

### Added

- keep v2 prompt cache warm during tools (#40274)
- isolate exact-head OpenCode plugin probes (#40401)
- opt-in nvm install of exact pinned Node for project selection

### Changed

- Maintenance: mark t19358 complete (pr:#40274 completed:2026-11-25) (#40408)
- Documentation: verify launchd routine privacy permissions (#40400)
- Maintenance: mark t19381 complete (pr:#40387 completed:2026-11-25) (#40396)

### Fixed

- never uninstall user-installed Beads binaries (#40430)
- skip Anthropic OAuth candidates in public-triage model selection (GH#40416) (#40426)
- repair Shell Suite Main Health regressions (GH#40417) (#40427)
- open read-only lookup helpers with mode=ro to avoid checkpoint-on-close lock (GH#40415) (#40421)
- scope in-review footprints to linked PR changed files (t19393) (#40412)
- resync PRs desynced from branch ref (GH#40405) (#40411)
- let a terminal failure beat absent downstream required contexts in the held runtime-pending CI gate (#40404)
- exclude terminal-blocker re-arm receipts from cost breaker spend (GH#40366) (#40371)
- narrow headless runtime access (GH#40255) (#40263)
- recover transient GraphQL create failures (#40381)
- fail fast on pnpm hoisted node-linker (#40387)
- discard feedback for merged partial PRs (#40392)
- map a login input owner through verified repo permission

## [3.39.282] - 2026-11-25

### Changed

- Maintenance: mark t19379 complete (pr:#40374 completed:2026-11-25) (#40375)
- Tests: honour gh --jq in checkpoint fixture so e2e tests reach the orphan-release path
- Refactor: split worker-lifecycle-common into 1200-line-headroom modules (#40355)
- Maintenance: mark t19374 complete (pr:#40357 completed:2026-11-25) (#40352)
- Maintenance: mark t19370 complete (pr:#40337 completed:2026-11-25) (#40343)

### Fixed

- recover squash merges with missing PR association via GH# task reference
- do not fail coordinator artifact cleanup on isolated delete failures (GH#40382)
- treat cancelled check with same-name pass on head as superseded (#40374)
- release own automatic orphans before claiming
- recover deleted working directory before forking
- explain refresh-body refusals
- raise tier3 full-loop-helper line cap to 650 (GH#40359)
- discover Nix-profile Node runtimes (GH#40354) (#40356)
- exclude PR metadata from regression rationale (#40346)
- finish OpenAI pool add routing and single email resolution (#40348)
- ignore multiline single-quoted positional fields (GH#40335) (#40337)
- propagate agent deployment failure on the new-commit path (GH#40333)
- repair signature, distill redaction and tier3 suite drift (GH#40286) (#40315)
- ignore cancelled check runs superseded by a later success (GH#40329)
- keep bounded-operation supervisor alive after an exited command and make load-flaky plugin tests deterministic (GH#40309) (#40319)

## [3.39.281] - 2026-11-25

### Added

- retry sessions stopped by provider Overloaded errors after 60 s (GH#40283)
- own Docker image and build cache lifecycle in aidevops cleanup; escalate npm cache advisory on low disk (GH#40282) (#40289)

### Changed

- Maintenance: mark t19367 complete (pr:#40325 completed:2026-11-25) (#40318)
- Maintenance: mark t19363 complete (pr:#40299 completed:2026-11-25) (#40300)
- Refactor: split opencode-db-maintenance-helper.sh into subcommand modules (GH#40304) (#40306)

### Fixed

- playwright-runtime reports not ready when a pin bump leaves browser builds missing (GH#40313) (#40314)
- wait for the SQLite lock in the sqliteExec exit test read
- rerun failed plugin validator tests serialized and report flaky passes
- repair pulse and worker lifecycle suite drift (GH#40285) (#40294)
- accept same-major Node patch in quickfile-mcp-launcher (#40311)
- avoid grep -q after pipe under pipefail (SC2337) in tests (#40301)
- give the serialized plugin test phase a timeout it can finish inside
- support the session_inbox schema generation (#40284)
- npm-cache-helper reports completed clean/verify outcomes (GH#40290) (#40292)
- index compaction reservation lookups so journal maintenance stops refusing hook admission with database-locked
- repair matterbridge stale assertions and duplicate GUI CSS selector

## [3.39.280] - 2026-11-25

### Added

- keep-and-copy Sieve filters (sieve-list, copy-to, copy-to-remove)
- clone pnpm workspace dependencies (GH#40257) (#40260)

### Changed

- Maintenance: mark t19357 complete (pr:#40260 completed:2026-11-25) (#40278)
- Maintenance: sync GitHub issue refs to TODO.md (#40275)
- Maintenance: mark t19356 complete (pr:#40256 completed:2026-11-25) (#40267)

### Fixed

- clean interrupted scans and reap stale clones (#40277)
- count APFS purgeable capacity toward the worktree percentage floor (GH#40266)
- distinguish Qlty rejections from tooling failures
- bound quarantine scans and prune historical copies
- use portable chmod option ordering (GH#40254) (#40261)

## [3.39.279] - 2026-11-25

### Added

- keep prompt cache warm during long tool calls; require repeated failure before Opus escalation

### Changed

- Documentation: clarify macOS keychain recovery safety (GH#40250) (#40252)
- Tests: repair residual runtime suite drift (GH#40235)
- Maintenance: sync GitHub issue refs to TODO.md (#40228)
- Maintenance: sync GitHub issue refs to TODO.md (#40222)

### Fixed

- report configured interval and live worker cap (GH#40198) (#40258)
- recover hermetic no-node fixture repair
- avoid early-exit grep pipelines (GH#40246) (#40249)
- fix purelymail-helper auth-results missing the newest message
- avoid early-exit pipe in dashboard maintenance assertion (#40240)
- repair setup, install and release suite drift (#40238)
- classify feature-auto worktree sessions as headless workers (#40245)
- require closed \<secret> wrapper for hidden-tag HIGH match (GH#40247) (#40248)
- trust scoped services-sync worker briefs at the worker-briefed gate (GH#40239) (#40242)
- repair residual GitHub mock and gate suite drift (GH#40233) (#40237)
- stale-assignment sweep discovers dead-worker claims with one search every normalize run
- point migration setup-call assertions at setup-execution module (GH#40041)
- recover orphaned self-device claims when exit-path CLAIM_RELEASED fails (GH#40204)
- capacity halving counts only host/provider pressure failures
- isolate portability PATH and interactive signing context (GH#40041) (#40053)
- throughput report counts running and unlogged workers, adds ps census
- block shared-metadata git worktree repair/move/prune/lock from linked worktrees (#40214)

## [3.39.278] - 2026-11-24

### Added

- defer dispatch without claiming on host IPC failure (#40192)

### Changed

- Maintenance: mark t19348 complete (pr:#40209 completed:2026-11-24) (#40210)
- Maintenance: promote OpenCode v2 pin to 2.4.1 (#40203)
- Maintenance: bump vite from 8.3.7 to 8.3.8
- Maintenance: bump hono from 4.13.17 to 4.13.19
- Maintenance: update SonarQube and OpenCode actions
- Maintenance: bump elysia from 1.4.31 to 1.4.32
- Performance: skip unchanged per-repo guard installers
- Tests: make authentication contention deterministic (#40146)
- Maintenance: mark t19329 complete (pr:#40141 completed:2026-11-24) (#40142)
- Documentation: document orchestration.pulse_interval_seconds as canonical pulse key (GH#40138) (#40139)
- Tests: tolerate host load in bounded-operation waits (#39984)
- Maintenance: mark t19327 complete (pr:#40128 completed:2026-11-24) (#40124)

### Fixed

- allow marker-carrying dependency clones nested in registered linked worktrees
- supervisor exits by natural drain to avoid Node 26 process.exit deadlock
- align shell-health assertions with current framework
- fingerprint error payloads without runner metadata
- recognise GH#N, issue N, PR N, phase N refs
- keep script output outside pulse.log
- use callback flow for OpenAI pool add on OpenCode 2 (GH#40134) (#40161)
- keep run output outside pulse.log
- route PR-required GH013 rejections to fallback (#40160)
- hand off lock timeouts to newer setup owners (#40156)
- extend elapsed cap for DB-proven progress
- skip deterministic deploy refusal retries
- source-access broker guard no longer freezes deploys when the active runtime already differs from the broker
- serialize SSH authentication during bulk restore
- explain per-candidate exclusion reasons when worker tier selection is unavailable
- preserve runtime when source-access broker files differ
- parenthesize batched issue jq key
- preserve AI ownership of blocked checkpoints
- reverify missing secret declarations before global holds (#40117)

## [3.39.277] - 2026-11-24

### Added

- read-only dispatch throughput report (#40113)
- add suite-health-repro-helper to classify shell suite health rows (GH#40105) (#40110)

### Changed

- Maintenance: mark t19323 complete (pr:#40113 completed:2026-11-24) (#40115)
- Maintenance: mark t19320 complete (pr:#40102 completed:2026-11-23) (#40089)

### Fixed

- normalise registry feature names so project-config restore works
- external_trigger decisions re-poll at recheck_after or a bounded default
- enrich preserves authored briefs on sentinel bodies (#40123)
- size worker prelaunch lease to cover the canary bound
- preclaim Node gate reads pin from remote default ref (GH#40104) (#40106)
- accept issue-prefixed completion proof titles (#40102)

## [3.39.276] - 2026-11-23

### Changed

- Tests: isolate capacity fixture from runner-salted ties

### Fixed

- give .agents/package.json a check script so validators own its JS files
- stage managed Vault crypto runtime in shell suite main health
- bound ACP turns and delegate proxy runtime to the plugin
- migrate-layout never moves the framework install checkout
- hold external_trigger_pending circuit comments against label churn

## [3.39.275] - 2026-11-23

### Changed

- Maintenance: mark t19315 complete (pr:#40070 completed:2026-11-23) (#40072)
- Maintenance: mark t19314 complete (pr:#40054 completed:2026-11-23) (#40057)

### Fixed

- part B - migrate-layout accepts registered outside-workspace and nested sources
- retry scoped gopass read timeouts
- check the repo Node pin in the preclaim runner-capability gate (t19318)
- rerun parallel-pass reds serially in shell suite main health (#40073)
- pass default branch arg in degraded terminal-PR-proof test (GH#40071)
- part A - migrate-layout tolerates prunable worktrees; audited prune-missing-worktrees
- zero-check PRs return terminal no-checks instead of hanging
- honor pinned base for successive publications
- defer a validator timeout to a matching required CI check (t19316)
- honor bounded supervisor runtime budgets (#40055)
- scale legacy-unit repository budget overrides

## [3.39.274] - 2026-11-23

### Changed

- Maintenance: mark t19313 complete (pr:#40036 completed:2026-11-23) (#40043)
- Tests: repair extracted-helper fixtures for GH#40037

### Fixed

- deterministic self-verifying PR-less completion receipts
- refresh stale structural contracts in shell-health suites (GH#40038) (#40052)
- hint correct worktree when finalize-receipt runs from another PR's worktree
- count never-launched attempts once per runner
- repair three red-on-main stats/health suites
- prevent duplicate inflight exit replay (#40024)
- project lifecycle state when replaying an already-published claim release
- stage ESM dependencies and suite tools (#40035)

## [3.39.273] - 2026-11-23

### Changed

- Maintenance: mark t19309 complete (pr:#40014 completed:2026-11-23) (#40022)

### Fixed

- require a declaration for closing keywords in PR body prose
- report unavailable ShellCheck as skipped instead of All clear

## [3.39.272] - 2026-11-23

### Changed

- Maintenance: mark t19310 complete (pr:#40010 completed:2026-11-23) (#40012)
- Maintenance: sync GitHub issue refs to TODO.md (#40013)
- Maintenance: mark t19307 complete (pr:#40001 completed:2026-11-23) (#40003)

### Fixed

- release the dispatch claim before the exit-trap terminal lease
- batch ignored source reference checks (#40020)
- recover missing GitHub HTTPS credential helpers
- stage checked-out framework for suite health
- pass generation identity when draining same-boot owner launches
- consolidate npm-owned MCP packages safely
- recover assigned worker draft checkpoints

## [3.39.271] - 2026-11-23

### Fixed

- name the real cause when worktree pre-creation fails

## [3.39.270] - 2026-11-23

### Added

- verify root suite split invocation coverage

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#39989)

### Fixed

- aborted pre-launch attempts hold only the device that made them
- stale sweep reads every comment page for the latest dispatch
- one failing secondary remote no longer disables remote-deleted cleanup
- ref-only remote prune stops tmp_pack_* leaks from capped fetches
- commit-and-pr skips other tasks' TODO.md lines (#39987)
- honour trusted terminal-blocker retries
- isolate implicit temp grants and validate invocation (#39911)

## [3.39.269] - 2026-11-23

### Changed

- Tests: split test-headless-runtime-helper.sh into five root suites under the 240s affected-tests timeout
- Maintenance: apply Haiku 5.5 100K context price tier to docs and cost estimates
- Maintenance: mark t19295 complete (pr:#39943 completed:2026-11-23) (#39950)
- Maintenance: mark t19296 complete (pr:#39938 completed:2026-11-23) (#39944)

### Fixed

- budget compaction replay by tokens and context share
- recognize merged URL reports as cost checkpoints
- stop manual-release-hold shadowing full-loop status and repair test-tier3-simplified
- name macOS process-census refusal causes
- refresh post-merge closing references (GH#39963)
- bound ignored payload filename matches (GH#39956) (#39957)
- account for full worker token usage in cost budgets (#39954)
- partial-continuation demand lane and in-review snapshot recover stranded merged partials (GH#39948)
- exhausted OAuth pools fail cleanly before a claim and recover when limits reset or accounts are added (GH#39936)
- count stored API credentials as static auth (GH#39947)
- finalize bounded operation when supervisor exits but stdio stays open

## [3.39.268] - 2026-11-23

### Changed

- Tests: cover secret-helper get trailing whitespace trim (GH#39932)

### Fixed

- ship missing wp-config-secret.php payload for --config-secret (gitignored *secret*.php)
- provision routine retirement label and report failures (GH#39935) (#39940)
- a trusted re-arm receipt continues a worker draft held only by its own earlier hold (GH#39919)
- pre-push check_secrets misreports secretlint config errors as secrets

## [3.39.267] - 2026-11-22

### Added

- wp-helper.sh --config-secret writes wp-config.php secret constants without argv exposure

### Changed

- Maintenance: mark t19294 complete (pr:#39923 completed:2026-11-22) (#39915)

### Fixed

- count never-launched continuations per runner and fence only the failing runner
- classify secretlint scanner errors separately from findings (#39927)
- repair Verification lines with no recognised level (#39925)
- a failed handover continuation launch no longer strands the interactive draft (GH#39920)
- hand over stale interactive drafts to a real continuation worker (GH#39908)
- starter-sync trust reads qualified Files Scope entries and names its refusal
- continuation workers integrate an advanced PR base before working
- resolve For #N work issue for held-PR supersession proof

## [3.39.266] - 2026-11-22

### Added

- answer repeated maintainer asks once — precedent check and sibling fan-out

### Changed

- Maintenance: mark t19285 complete (pr:#39895 completed:2026-11-22) (#39898)
- Maintenance: mark t19284 complete (pr:#39886 completed:2026-11-22) (#39892)

### Fixed

- close worker PRs superseded by a merged closer instead of holding them
- fix live lock contention recovery (GH#39887)

## [3.39.265] - 2026-11-22

### Added

- list t2449 linked-issue approval waits (GH#39881)

### Changed

- Maintenance: mark t19282 complete (pr:#39878 completed:2026-11-22) (#39882)

### Fixed

- warn when prework-discovery --files is not a comma-separated list
- parse three-column failure miner log payloads (GH#39884) (#39894)
- recover stale interactive orphan drafts (GH#39873)
- audit scanner accepts the runtime blocked-exit companion label
- credit same-runner audit alert report completion (GH#39876) (#39879)

## [3.39.264] - 2026-11-22

### Changed

- Refactor: split full-loop commit validation gates below 2000 lines
- Maintenance: sync GitHub issue refs to TODO.md (#39852)
- Maintenance: mark t19279 complete (pr:#39844 completed:2026-11-22) (#39847)

### Fixed

- fix GNU stat output contamination in shell suite health
- publish squash-merged continuation heads on fresh branches (#39870)
- propose Star History updates through PRs
- refresh star history through a pull request (#39869)
- revisit merged For-#N partial on ready-handoff release (GH#39857) (#39859)
- complete legacy Low/Medium runtime-pending holds

## [3.39.263] - 2026-11-22

### Added

- unify standing tracker labels on FFF59D light lemon (#39819)

### Changed

- Documentation: Blender delegation non-Git scratch rule and native 4K vs AI upscale finding
- Maintenance: mark t19275 complete (pr:#39833 completed:2026-11-22) (#39841)
- Maintenance: mark t19276 complete (pr:#39836 completed:2026-11-22) (#39839)
- Maintenance: mark t19274 complete (pr:#39829 completed:2026-11-22) (#39827)
- Maintenance: mark t19272 complete (pr:#39821 completed:2026-11-22) (#39813)

### Fixed

- commit-and-pr readies a continued draft PR on worker or --ready completion
- sync-workflows marker only for gate-admissible renders; keep anchors; refuse pin downgrade (GH#39830)
- make unsigned-request notice portable to macOS date and sed
- refuse runtime-pending below Critical/High runtime risk
- make dispatch-max-parallel timing cases deterministic under load
- admit sync-workflows PRs by exact trusted-ref re-render (GH#39793)
- APPLIED row shows PR URL, not gh stderr hint (GH#39818) (#39824)
- cache readable secret checks per pulse cycle

## [3.39.262] - 2026-11-22

### Changed

- Maintenance: isolate test-gh-wrapper-rest-fallback.sh from live gh admission state
- Documentation: cloudron optionalSso and sso flag when adding auth addon in update (#39806)

### Fixed

- verify deterministic badges-sync PR scope (GH#39785)
- badges-sync dry-run evaluates remote default branch (GH#39808) (#39812)
- repoint test-peer-quarantine 9d at dispatch-dedup-assignment.sh parser (#39811)

## [3.39.261] - 2026-11-22

### Added

- add --supersede to cloudron policy-request for signed standing policies
- notify maintainer when a non-routine release request waits unsigned

### Changed

- Maintenance: mark t19268 complete (pr:#39798 completed:2026-11-22) (#39800)

### Fixed

- bind queued launch-recovery CLAIM_RELEASED to the exact claim generation
- route held runtime-pending PRs whose body was rewritten to runtime-verified

## [3.39.260] - 2026-11-22

### Added

- signed opt-in for routine 0.x minor upstream bumps (#39791)
- record routine run outcome and alert on repeated no-ops

### Changed

- Maintenance: mark t19263 complete (pr:#39756 completed:2026-11-21) (#39757)
- Maintenance: mark t19260 complete (pr:#39744 completed:2026-11-21) (#39745)
- Maintenance: sync GitHub issue refs to TODO.md (#39732)
- Maintenance: mark t19255 complete (pr:#39721 completed:2026-11-21) (#39728)
- Documentation: CDN image gallery delivery and two-pass edge measurement guidance (#39712)

### Fixed

- fix stale test-counter-monotonic Layer 3 path after full-loop-helper split
- guard unscoped git stash pop/apply in linked worktrees
- validate PR Runtime Testing metadata before cloudron release approval request (GH#39786)
- distinguish unverifiable signers and cache dispatch blocks
- nginx2root advisory accepts fixed upstream nginx version as patched evidence
- stop transient capability-check errors cooling down as invalid_requirements
- pair brief-owner section markers (GH#39777)
- secret-starvation escalation reads requires-secrets: body lines (GH#39776)
- privacy-scan commit-and-pr text inputs before validators (#39771)
- reserve non-priority health window, retry launchd load, clarify aggregate-stop alert (GH#39772) (#39774)
- pre-kill WIP push counts commits against the resolved PR base, not hard-coded origin/main
- recover enrolled worktrees after canonical moves (#39766)
- repair test drift in three suites (#39758)
- declare suite-timeout budgets for three slow suites (#39756)
- count ready orphan-recovery PRs as in-flight work in has-open-pr
- repair MaintenancePreservationTests fixture for registry-owned removal (GH#39754) (#39759)
- guarded stale Git lock repair and sanctioned canonical gc
- keep host Git policy shim off archive lifecycle helper PATH
- add safety.actions_event_policy_auto_apply to the config schema (t19262)
- skip sourced case modules and install ajv in shell suite main health (GH#39718)
- list held-for-review PRs in the /decisions queue (t19260)
- ignore a cancelled re-run of a check that passed on the PR head (t19261)
- tell attached-prompt workers not to search sensitive temp (GH#39729) (#39734)
- isolate worktree lifetime fixture state (GH#39736) (#39738)
- record orphan-recovery gh pr create calls across subshell (GH#39731) (#39740)
- start every scheduled routine run in a fresh session

## [3.39.259] - 2026-11-21

### Changed

- Maintenance: mark t19254 complete (pr:#39719 completed:2026-11-21) (#39708)
- Maintenance: add t19254 suite-health failure logs, t19255 scratch-worktree Linux exit 128
- Maintenance: sync GitHub issue refs to TODO.md (#39705)

### Fixed

- ignore registry update stamps in the runner capability fingerprint
- align dispatch block-reason precedence (GH#39717) (#39720)
- finish interrupted blocker releases and restore statusless AI-owned holds (GH#39710)
- capture failing-suite output in Shell Suite Main Health artifact
- keep the interactive claim while another open PR still closes the issue (GH#39704)

## [3.39.258] - 2026-11-21

### Added

- external_trigger wake parks decided holds (t19249)

### Changed

- Maintenance: mark t19250 complete (pr:#39693 completed:2026-11-21) (#39695)
- Maintenance: mark t19247 complete (pr:#39684 completed:2026-11-21) (#39686)

### Fixed

- per-repo routine anchors for headless badge and workflow sync PRs (GH#39696)
- install ripgrep and git identity for shell suite main health (GH#39677)
- kill nested-process-group fixtures on interrupt (GH#39698)
- honour custom routing OAuth restrictions in dispatch availability (GH#39694)
- size retirement-retry bound above normal retirement time (GH#39691)

## [3.39.257] - 2026-11-21

### Changed

- Maintenance: mark t19246 complete (pr:#39678 completed:2026-11-21) (#39679)

### Fixed

- defer deploy reconciliation for supervising wrappers with a fresh LLM lock
- judge LLM-lock owner by lock hold age, not wrapper process age (t19248)
- restore auto-dispatch on consolidated rearm release and age stranded issues

## [3.39.256] - 2026-11-21

### Added

- wake external_trigger_pending holds when their named same-repo refs resolve

### Changed

- Maintenance: mark t19244 complete (pr:#39662 completed:2026-11-21) (#39665)
- Performance: drop redundant bundle verify before unbundle in local verify (GH#39560) (#39669)

### Fixed

- ignore concurrency-cancelled non-required forge-event recorder in merge gate (GH#39664) (#39668)
- retry git 'cannot lock ref ... but expected' ref-update race (GH#39663)

## [3.39.255] - 2026-11-21

### Added

- route held runtime-pending PRs to a live interactive verifier (t19241)

### Changed

- Performance: batch restore ref updates, fold legacy verify probes, native git for recovery plan reads
- Performance: read shallow marker from common dir in merge capture (#39649)
- Performance: native git for archive lifecycle test-side fixture calls

### Fixed

- classify held runtime-pending CI from one exact-head rollup read
- claim-task-id skips IDs used as PR/issue title prefixes (#39660)
- shim GNU base64 -w0 for cloudron package monitor on macOS (t19243)
- stop r924 release deadlock on review-bot threads and ARG_MAX proofs

## [3.39.254] - 2026-11-21

### Added

- verify-runtime verifier route for runtime-pending PRs

### Changed

- Performance: fold archive HEAD, shallow and identity probes into single rev-parse spawns (GH#39560)
- Maintenance: t19230 t19231 t19233 t19235 t19237 → done
- Maintenance: mark t19234 complete (pr:#39621 completed:2026-11-21) (#39631)
- Maintenance: mark t19229 complete (pr:#39596 completed:2026-11-21) (#39618)
- Maintenance: single rev-parse probe for unregistered archive admin dir (#39612)
- Maintenance: sync GitHub issue refs to TODO.md (#39616)

### Fixed

- public original repos read as private via jq // on false
- repo-layout prune dry-run waits out the apply second before retention-0 checks
- scope migrate-layout SQLite integrity checks to migration tables
- canonical guard allows read-only archive/stash list; add repair-worktrees recovery (#39634)
- name not-in-worktree cause in finalize-receipt (#39635)
- App-read routing advisory fires on REST saturation, refreshed each pulse cycle
- end early with rebase instruction on base conflict
- count HTTP 304 not-modified attempts as successful in usage aggregator
- anchor the /oc trigger gate and serialize only the agent job (GH#39594)

## [3.39.253] - 2026-11-21

### Added

- add paired base/head subprocess spawn profiler (#39610)
- add installed-runtime worktree lifecycle canary (GH#39530) (#39568)
- approval-bound account actions with validate-only plan, guarded apply and rollback (GH#39509)
- add per-test git-spawn attribution helper (GH#39545) (#39554)

### Changed

- Maintenance: mark t19228 complete (pr:#39591 completed:2026-11-21) (#39570)
- Maintenance: reuse restore-pass bundle import and share lifecycle fixture template
- Refactor: split terminal-blocker-recovery-helper.sh (GH#39539)
- Maintenance: fix test-interactive-start-helper.sh source-preflight fixture (GH#39581)
- Tests: resolve temp root in fixture (GH#39524) (#39562)
- Maintenance: mark t19217 complete (pr:#39515 completed:2026-11-20) (#39548)
- Refactor: split rearm cases out of test-terminal-blocker-circuit.sh (GH#36233) (#39542)

### Fixed

- persist agent-sources.json outside deployed tree; surface pull errors (GH#39608) (#39609)
- classify PR checks by newest run per check (#39600)
- wall-clock lock wait budget and stderr reason on drop (GH#39603) (#39604)
- non-required check snapshot uses the merge read timeout (GH#39590)
- suppress refiling of closed signals and cross-runner duplicates
- runtime-pending held-PR route and merge-time runtime evidence recheck
- note dead turns on next turn (#39559)
- blob-less isolated counter fetches
- reset stampless status:claimed and audit bare unassign (GH#39584) (#39585)
- parse OpenCode event stream in cross-review and name failure reasons (#39574)
- trigger revisit accepts exact-quote verdicts and sees PR merge state (GH#39572) (#39576)
- close duplicate orphan-recovery PR when worker PR create races it
- correct Bing credential name; add new-site setup and IndexNow (#39567)
- terminal-blocker circuit suite flakes on whole-second clock boundaries
- bound worker-lifecycle retirement retry so release status cannot hang (GH#39561) (#39563)
- guard empty archive path in recovery maintenance size fixture (GH#39550) (#39555)
- make Google Ads developer token optional (#39515)
- exclude PR references from child set (GH#39512) (#39520)
- spaceship-helper uses documented API host, X-API-Key/Secret auth and secret-store credentials (#39499)
- make round_topup gate=0 assertion tolerate intermediate grant
- fall back to update-branch when zero-job rerun failed or was already requested (GH#39533) (#39537)

## [3.39.252] - 2026-11-20

### Added

- per-repo file-size exemptions via .aidevops.json complexity.file_size_exclude
- root-owned operator approval records replace inherited-pipe HMAC (GH#39508)
- add Search Console new-property setup helper and docs (GH#39502) (#39507)

### Changed

- Maintenance: define macOS acceptance for the installed-runtime worktree lifecycle canary
- Performance: reuse in-pass git evidence in archive capture callers (partial)
- Maintenance: record macOS installed-runtime lifecycle canary in rollout matrix

### Fixed

- answer privacy-guard probe in framework-routing test gh stub (#39534)
- skip resume when the prior attempt head already merged

## [3.39.251] - 2026-11-20

### Added

- downstream fork-review caller template and workflow self-listen validator (t19204) (#39464)

### Changed

- Maintenance: mark t19213 complete (pr:#39498 completed:2026-11-20) (#39496)
- Documentation: document NanoGPT image generation route (GH#39501) (#39505)

### Fixed

- close measured-resolved file-size-debt held under consolidation (GH#39503) (#39506)
- hold dependants of blockers closed not planned without a successor (GH#39500)
- partial-continuation merged-PR lane prefilters list rows and walks incrementally (GH#39491)

## [3.39.250] - 2026-11-20

### Added

- add content-free secretlint summary mode (#39474)
- add WordPress delivery subagents

### Changed

- Maintenance: mark t19210 complete (pr:#39485 completed:2026-11-20) (#39486)
- Maintenance: sync GitHub issue refs to TODO.md (#39430)
- Documentation: adopt iris App Compliance guidance (GH#39435) (#39436)
- Maintenance: mark t19205 complete (pr:#39478 completed:2026-11-20) (#39479)
- Maintenance: sync ref:GH#39466 to TODO.md (#39459)

### Fixed

- credential audit TOML parser fallback on Python 3.9
- isolate scanner fixtures from continuation identity (GH#39450) (#39451)
- publish trigger guidance for external_trigger_pending holds
- routine-log-helper repair write avoids clobbering concurrent updates (#39434)
- trigger revisit reaches every hold instead of starving past the first ~20 search hits
- skip negative-verdict demotion during resumed walks (GH#39455) (#39456)
- order check-pr after protect-pr-labels in maintainer gate (#39428)
- fail procfs fixture run when denied/cwdmap observer exits nonzero (#39447)
- refuse intent-to-add on HEAD-empty files in supported_state (#39465)
- reinstall the systemic CI failure miner on pulse hosts and mine default-branch runs server-side
- shell-suite main health stops filing from Actions, bounds storms, uploads artifact (GH#39472) (#39476)
- share OAuth pool resolver and usability rule (GH#39475)
- retry worker DB schema init and stop worker-side writes taking the shared DB lock

## [3.39.249] - 2026-11-20

### Added

- attribute inherited macOS Mach send rights and fail closed on unknown ones
- target /ai/video with Unlimited guard, pick played output video, add paired-browser session mode (#39408)

### Changed

- Maintenance: mark t19188 complete (pr:#39415 completed:2026-11-20) (#39413)

### Fixed

- narrow terminal-blocker ACTION REQUIRED match (GH#39452) (#39454)
- move review-bot-gate fork-review listener out of the workflow it listens to
- re-evaluate gate when linked issue is reopened (#39426)
- clear strict status on fork PR review events
- traverse sourcers of deleted scripts in affected-test selection
- apply closed-issue completion rule to merged_missing_summary on failure recovery (t19201) (#39422)
- pin issue-triage-gate callers to one SHA
- match ACTION REQUIRED hold case-sensitively (#39409)

## [3.39.248] - 2026-11-20

### Added

- allowlist the SRT workload environment
- require split headroom in file-size-debt briefs (t19177) (#39368)
- persistent dispatch exclusions reach the AI brief owner (#39346)
- qualify macOS arm64 synthetic-only readiness
- hostinger-helper subdomain-ssl for multisite children behind Cloudflare (#39294)

### Changed

- Maintenance: add t19176 stale available assignees and t19177 split headroom
- Maintenance: mark t19187 complete (pr:#39389 completed:2026-11-20) (#39399)
- Refactor: split full-loop-helper-commit.sh below 2000 lines (#39388)
- Tests: qualify SRT proxy resolved-address, redirect and protocol handling (#39389)
- Refactor: split headless-runtime-worker finish/terminal helpers to 530 lines (t19180) (#39375)
- Tests: add security dismiss CLI routing regression (GH#39365) (#39372)
- Maintenance: add t19186-t19190 (GH#35043 SRT follow-ups)
- Documentation: SRT credential boundary design rev 2 (OAuth subscription relay, placement, allowance accounting)
- Maintenance: mark t19178 complete (pr:#39346 completed:2026-11-20) (#39384)
- Maintenance: mark t19181 complete (pr:#39345 completed:2026-11-20) (#39314)
- Refactor: split external terminal completion out of headless-runtime-worker.sh (GH#39320) (#39326)

### Fixed

- repair stale imports and init cycle that break every helper command
- raise commit-and-pr push timeout to 300s, configurable (GH#39356) (#39407)
- classify self-merged worker PRs without MERGE_SUMMARY as complete when the issue is closed
- keep external_trigger_pending holds when companion label lands (#39393)
- run merge-ready resume lane before CI-repair lane and exempt it from the per-repo slice
- treat a usable OAuth pool account as provider auth on OpenCode 2 (#39097)
- skip CI-drift update-branch on policy-gate failures and external PRs (#39386)
- orphan interactive PRs with unresolved review threads recover a tracking issue before handover
- make route-upstream issue titles finding-specific (#39342)
- schedule once --name docs example and allowed-character error (Ref #39321)
- release commands retire their own control and verifier trees at exit
- release orphaned active-status labels and resurface aged holds (#39347)
- duplicate PR consolidation scores only multi-PR groups

## [3.39.247] - 2026-11-20

### Added

- add --stage so closeout bundles are readable by sandboxed reviewers (#39322)
- schedule once recheck/snooze policy and failure advisories

### Fixed

- security dismiss tanstack-minishaihulud-2026-05 writes the requested ID
- strip consolidation labels when normalizing file-size-debt issues (#39318)
- release stale assignees from status:available auto-dispatch issues (t19176) (#39336)
- parallelise approval content-binding suite lanes (GH#39324)

## [3.39.246] - 2026-11-19

### Added

- scheduled main shell-suite health run files deduped red-main issues (t19150) (#39307)

### Changed

- Maintenance: mark t19172 complete (pr:#39305 completed:2026-11-19) (#39306)

### Fixed

- external check findings outside the PR diff no longer discard a green worker PR
- repair five pre-existing drifted test suites (GH#39309)
- circuit comment repeats the latest worker's input request

## [3.39.245] - 2026-11-19

### Added

- route configured dependency-bot (Renovate) PRs to worker intake instead of skipping

### Changed

- Tests: enrol recovery lifecycle fixtures in the worker registry (GH#39295) (#39303)
- Tests: make archive patch-capacity case independent of host free space (#39302)
- Maintenance: batch retirement guard evidence into one claim, registry, listing and process snapshot
- Maintenance: mark t19168 complete (pr:#39286 completed:2026-11-19) (#39288)

### Fixed

- trusted worker progress supersedes earlier zero-output hold evidence
- guarantee cursor progress and run a bounded CI-repair lane first

## [3.39.244] - 2026-11-19

### Changed

- Documentation: Hostinger + Ultimate Multisite subdomain SSL without a Cloudflare wildcard
- one-command switch from a global OpenCode 2 back to stable OpenCode 1
- Maintenance: mark t19167 complete (pr:#39277 completed:2026-11-19) (#39273)
- Maintenance: sync ref:GH#39266 to TODO.md (#39264)

### Fixed

- check queued holds with a fresh retry or reply before the rearm rotation
- refuse PR comment that would stale a verified approval
- pin brew metadata between major guard and upgrade (#39278)
- resolve OpenCode profile via profile document (GH#39276)
- show holds the recovery supervisor recorded as needing a human
- reject malformed refs before ranking and capping

## [3.39.243] - 2026-11-19

### Added

- issue watches relay worker/runner progress to interactive sessions; cross-runner who hint; worker pointers

### Changed

- Maintenance: mark t19161 complete (pr:#39259 completed:2026-11-19) (#39262)
- Maintenance: mark t19159 complete (pr:#39252 completed:2026-11-19) (#39256)
- Maintenance: recover dirty worker worktree checkpoint (#39252)
- Maintenance: add t19159 and t19161 backup entries (GH#39251, GH#39257)

### Fixed

- privacy pre-scan passes the hook's public head and target
- partial-continuation revisit walks past merged PRs that target a different issue

## [3.39.242] - 2026-11-19

### Changed

- Maintenance: clear the persisted worker session when a release ends the delivery
- Maintenance: sync GitHub issue refs to TODO.md (#39250)
- Maintenance: standing human_decision suspends the permission_required window re-arm
- Maintenance: triage keeps transient third-party rate limits out of permission_required
- Maintenance: mark t19158 complete (pr:#39245 completed:2026-11-19) (#39243)

### Fixed

- select shell suites for changed JS/TS scripts in affected-tests-helper

## [3.39.241] - 2026-11-19

### Added

- add --ready to commit-and-pr so verified interactive PRs open non-draft (#39211)

### Changed

- Maintenance: mark t19154 complete (pr:#39238 completed:2026-11-19) (#39239)
- CI: run browser QA helper regression in Framework Validation core (t19155). Resolves #39234 (#39237)
- Maintenance: sync GitHub issue refs to TODO.md (#39231)

### Fixed

- merge gate blocks unclassified terminal non-required check failures (GH#39227) (#39230)
- mine failed post-merge and repo-level workflow runs (GH#39228)
- enforce diff-scoped Pulse unbound-var scan in required Complexity Analysis
- declare primary For identity on TODO publication PR
- affected-test selection follows transitive production sourcers (GH#39221)
- initialise multi-var locals in stale non-closing PR retirement
- close non-closing PRs for completed issues with empty or stale planning diff (GH#39213)
- resolve sourced test modules to root suites in affected-tests-helper (GH#39212)
- restore leaked fixture workspace mode and tolerate fail-closed orphan PR base
- size the daily apply routine's collection budgets; drop duplicate r-pulse-check
- accept the merge closeout marker as MERGE_SUMMARY evidence
- flush queued writes on process exit instead of discarding them (#39203)

## [3.39.240] - 2026-11-19

### Added

- support anchored brief sections

### Changed

- Tests: stub _gh_with_timeout collaborators

### Fixed

- add gpt-6.1-terra to the ChatGPT OAuth unsupported list
- defer no-output kills while the worker's isolated DB shows live tool output
- tolerate corrupt metrics lines and write records atomically (GH#39185) (#39195)
- log settled worker PGID after setsid (GH#39194)
- parse macOS kern.boottime sec, not usec
- clarify consolidation worker completion contract (#39182)
- starved deferrable stages borrow the capped dispatch-reserve fuse so dirty_pr_sweep stops starving

## [3.39.239] - 2026-11-19

### Changed

- Maintenance: guard worker PR base branch (explicit base, stacked-parent validation, retarget fallbacks)
- Maintenance: sync GitHub issue refs to TODO.md (#39090)

### Fixed

- steer to sectioned writes after finish=length responses (#39154)
- isolate configured browser executable cases (#39175)

## [3.39.238] - 2026-11-19

### Added

- expose RAM_RESERVE_MB and RAM_PER_WORKER_MB as orchestration config keys

### Fixed

- treat temp_dir_recovery releases as stall-class (t19129) (#39165)
- discover system and unversioned Homebrew Node without returning shared bin dirs
- hand stale origin:interactive draft PRs to workers (GH#39158) (#39163)
- ignore stale non-required pending runs when required contexts are skipped (t19130)

## [3.39.237] - 2026-11-19

### Added

- capture anthropic usage headers on built-in provider path
- add --sudo-session fixture to linux-procfs-runtime-check.sh (#39134)

### Fixed

- r924 no-op when no cloudron-package repos are registered
- routine-log-helper persists multi-line issue_number
- create resync PRs ready with allow-auto-merge
- preserve core routine enabled state across TODO.md regeneration

## [3.39.236] - 2026-11-19

### Added

- check platform-fix regression evidence before push and accept --regression-evidence
- reset-aware oauth pool ordering (#39143)

### Fixed

- graduate plugin validator concurrency under load (#39135)
- signed license_commit_url opt-in for commits-mode standing policy (GH#39115)

## [3.39.235] - 2026-11-19

### Added

- delegable scope_acceptance action for source-exhausted phase holds

### Changed

- plan: add t19120 recovery-policy scope_acceptance action (#39114)

### Fixed

- Codex config must not abort setup without a TOML-capable Python
- gh_create_pr defers unprovisionable origin label like gh_create_issue
- add Claude Fable 5.2 rates; document delegated-run token cost
- kick the managed pulse with the user session bus after sudo approvals
- SHA-pin every fresh managed caller install to the latest release
- recover CLEAN PRs wedged behind an aged native auto-merge request
- merge planning PR fallback onto origin default and guard task regression
- skip worker dispatch for the cycle when systemd backend probe fails (#39119)
- Bash 3.2-safe tracked-PID capacity waits (#39111)
- record exact changed lines, keep cron until revert succeeds, serialize revert (GH#39098)
- framework-managed block in generated AGENTS.md keeps user content
- repair test-failure-family-remediation fixtures (GH#39105) (#39109)
- stub cmd_merge closing guards so trust-parity test runs to the end

## [3.39.234] - 2026-11-19

### Added

- DataForSEO SERP resolve_poisoned_results and resolve_goto_urls

### Fixed

- print sudo-resolvable approval commands on Linux user-local installs

## [3.39.233] - 2026-11-19

### Added

- add test-load-repro-helper for flaky tests

### Fixed

- route source_access_blocked to needs-source-access, not needs-credentials (GH#39091)

## [3.39.232] - 2026-11-18

### Added

- add Linux procfs runtime-evidence harness (GH#39057) (#39059)

### Fixed

- a trusted terminal-blocker re-arm releases a blocked worker draft
- detect_weaknesses reads DataForSEO envelope organic rows
- repair test-init-scope macOS path and metrics hook match (GH#39071) (#39073)
- prioritise failure records and retain the full validator log
- stop gh-checks-wait polling once PR is merged or closed (GH#39075) (#39078)
- restrict profiles to Git workspace and heal venv (#39047)

## [3.39.231] - 2026-11-18

### Fixed

- resume a continuation review worktree that is only ahead of the PR head
- preserve init project config written from a linked worktree
- key OAuth pool seats by email + Anthropic org (Team + Personal on one email)
- allow designed bounded-operation polls through OpenCode doom_loop
- pre-merge-gate prints the approval command when the NMR hold reports as maintainer-gate
- accept native OpenCode executable at its own launcher path (GH#39062) (#39063)

## [3.39.230] - 2026-11-18

### Changed

- Tests: point canary rotation test at headless-runtime-canary.sh (#39058)
- Tests: create bytecode parent dirs in source-access bootstrap fixture (GH#39051) (#39052)

### Fixed

- sort cached negative-verdict PRs after clean work (GH#39019) (#39053)
- skip contributed repos in event-policy --all-managed (t19112) (#39046)

## [3.39.229] - 2026-11-18

### Changed

- Refactor: split worker-discipline integration recovery into chapter file (GH#39024) (#39026)
- Maintenance: sync GitHub issue refs to TODO.md (#39022)
- GH#35043 GH#38701: feat(sandbox): opt-in SRT egress prototype, qualified on NixOS (#38859)
- Maintenance: add interactive-vs-worker throughput research note (2026-11-18)

### Fixed

- report outside-workspace sessions early with run_session_inside_git_workspace (GH#39033) (#39036)
- fix browser-qa screenshot without sips/magick and with long page URLs
- skip Spotlight marker and tool-cache entries at node_modules root instead of rejecting the restore
- exempt routines and profile repos from Missing-config onboarding audit
- drop prior-lifecycle assignees on reopen heal and keep passive assignees fresh
- strip whitespace from base64 contents for jq 1.8 (GH#39029) (#39032)
- reserve a queue share for decided holds so replies, policy changes and retries can wake them
- early blocker re-probe rechecks API pressure and follows only queue-side partial scans
- override zod to 4.6.6 in worker-egress-srt (GH#39020) (#39021)
- verify actual issue closure before superseding PR (#39018)
- restore age-first checks and diagnostics (#39015)
- re-probe blocker recovery after a partial zero-count scan instead of waiting the full interval
- name failing Git subcommand in retirement refusals and exempt root-forked sshd sessions (#38999)
- pending --count leaves the supervisor cursor before the first counted entry
- skip issues with blocked companion or hold labels
- refuse orchestrator overwrite in runtime bundle with different VERSION (#38996)
- restart stale-recovery tick count when partial PRs merged between ticks (#38986)

## [3.39.228] - 2026-11-18

### Changed

- Maintenance: batch planning updates — record t19092-t19102 refs, PRs and completion

### Fixed

- add Files Scope to large-file validator fixtures (t19100) (#38992)
- allow private-interface --health-url in localdev serve (#38984)
- warn at interactive filing when a Files Scope path is missing from the default branch and not declared NEW
- pause a runner on a runner_capability_unmet burst confirmed by a self-probe
- hide agent-detection env from native gh children
- skip gh-shim generations when resolving native gh (GH#38988)
- explain stale recovery release failures (#38970)
- recognize supervisor input requests (#38974)
- completion check instead of partial closeout when worker declared completion (GH#38971)
- strip agent-detection env from scripted gh calls

## [3.39.227] - 2026-11-18

### Added

- cross-repo maintainer decision queue and /decisions command (t19090)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#38958)
- Documentation: Docker-free disposable WordPress fixture recipe (GH#38882) (#38938)
- Maintenance: sync GitHub issue refs to TODO.md (#38949)

### Fixed

- rerun head-only suite failures and classify passing reruns as flaky, not regression
- remove SIGPIPE-prone early-exit pipes from test-enrich-dedup-guard.sh
- a re-armed permission_required hold gives other runners the first claim
- permission_required holds publish the named ask as input_required
- make WIP commit guidance commitlint-aware
- re-verify non-write permission for every interactive claim (GH#38946)
- set up finalized snapshot fixture before launch-confirmed assertion (GH#38943) (#38945)
- tolerate JSON spacing in stale reservation status check (GH#38940) (#38941)
- reconcile verifies tag provenance with the origin/main verifier

## [3.39.226] - 2026-11-18

### Added

- generate policy-aware upstream briefs (#38907)

### Changed

- Documentation: add Hostinger Email to email provider docs (#38903)

### Fixed

- resolve squash commits with a missing GitHub PR association via verified subject hint
- validate brief scope before readiness verdict (#38927)
- bulk close skips task-ID title collisions instead of falsely completing open issues
- report ambiguous explicit issue refs in merge verdict (t2449) (#38917)
- treat unreported required contexts as pending before merge
- apply the ChatGPT OAuth model denylist to worker same-tier fallback
- document scoped picomatch audit exception (#38897)
- inherit providers per key from framework routing table (GH#38872) (#38890)

## [3.39.225] - 2026-11-17

### Changed

- Maintenance: bump @vitejs/plugin-react from 6.2.1 to 6.3.0 (#38889)
- Documentation: Purelymail docs cover admin Users path, scoped app passwords and imap-check

### Fixed

- repo-sync wording and counters reflect read-only drift reporting
- remove stray grep escapes in GH wrapper guard (GH#38871) (#38891)
- fix onboarding-helper settings keys and silent save failures

## [3.39.224] - 2026-11-17

### Added

- verify catalog-baseline appends

### Changed

- Maintenance: bump hono from 4.13.16 to 4.13.17 (Supersedes #38836)
- Maintenance: bump vite from 8.3.5 to 8.3.7 (#38860)
- Maintenance: bump elysia from 1.4.30 to 1.4.31 (Supersedes #38838)
- Maintenance: bump actions group (codeql-action v4.39.3, opencode v2.2.7)

### Fixed

- release needs-dependency issues past superseded terminal-blocker comments (#38870)
- skip sibling-closing PRs in partial-continuation revisit (#38873)
- stage without chown on Runpod SECURE MooseFS; require teardown after fetch
- cheap macOS descendant snapshot + close two cleanup identity gaps
- report repo_path_missing for pulse repos with absent local path (GH#38825) (#38830)
- strip trailing whitespace in secret-helper credentials.sh fallback (GH#38844) (#38852)
- refuse worker summary For/Ref #N self-reference that would emit Resolves (GH#38823) (#38829)

## [3.39.223] - 2026-11-17

### Changed

- Performance: reuse resolved admin dir in archive restore (partial)
- Maintenance: promote OpenCode v2 pin to 2.3.0 (#38820)

### Fixed

- neutralise inlined requires-* directives in consolidation task bodies (GH#38827) (#38832)
- let starved critical stages borrow a bounded slice of the protected dispatch reserve
- bound stale non-required check waits (#38834)
- repair worktrees left half-deleted by interrupted cleanup before reusing them
- Runpod cloud type, capacity retry, verified Blender bootstrap, fetch-gated pod removal
- route hold-for-review blocked issues to needs-maintainer-input (GH#38821)
- protect automatic pruning

## [3.39.222] - 2026-11-17

### Added

- prove commit-tagged companion images

### Changed

- Maintenance: promote OpenCode v1 pin to 1.19.6 after passing canary (#38817)
- Performance: single rev-parse for admin and common dir in fetch_preservation (GH#38675)
- Performance: drop dirname forks in git shim and per-pid platform lookups in cwd capture

### Fixed

- create memory dir/DB/backups owner-only (700/600)
- fetch lagging canonical tip objects so the large-file gate stops deferring
- enrol worktree-cleanup test fixtures in the lifecycle registry (GH#38762) (#38801)
- re-verify non-write claim verdict and surface unapplied auto-dispatch claim

## [3.39.221] - 2026-11-17

### Added

- t19073 runpod and saladcloud conventional defaults (RUNPOD_API_KEY, SALAD_API_KEY)
- classify affected script test suites (#38772)
- auto-triage GH audit anomaly alerts on the producing runner (GH#38770) (#38784)
- standing policy proofs for registry digests, release checksums and version-tagged license URLs (#38746)

### Changed

- Performance: skip canonical probe for read-only git subcommands in shim policy
- Documentation: Hostinger PHP switch retry and served-version proof (GH#38771) (#38775)

### Fixed

- Buzz ACP runtime no longer inherits stale lifecycle identity
- bound locked secret test within watchdog (#38794)
- report aliases shadowing credential defaults
- make auto-recover PR titles pass squash-subject validation (#38786)
- aidevops_memory reports helper failures instead of success (#38766)
- reset collaborator permission memo between NMR authority test cases (GH#38761) (#38767)
- align pulse lease-recovery cases with t18978 contract (#38782)
- retry blocker recovery after failed supervisor attempts; fall back from backed-off thinking tier
- skip prune while Vault locked, keep accessed rows, cap bulk deletes (GH#38769)
- verify permission withdrawals in audit alerts (#38773)
- repair four pulse suites pointing at moved code (GH#38759)
- fold long-s in shell hold-marker parser to match jq reducer (#38765)

## [3.39.220] - 2026-11-17

### Changed

- Documentation: add WordPress multisite domain move procedure
- Tests: make plist PATH assertion portable (#38740)

### Fixed

- bounded stage starvation fuse
- update watchdog supervisor heartbeat stub (#38757)
- skip t2769 no_work breaker for completion-infrastructure failures (GH#38752) (#38754)
- report transient permission-lookup failures distinctly in interactive claim (#38749)
- allow test override of signature helper timeout (GH#38750) (#38751)
- bounded operation restoration_on mode for abort-only cleanup

## [3.39.219] - 2026-11-17

### Fixed

- fix worker_lifecycle TypeGuard import on Python 3.9; gate 3.10+ typing imports
- prospective TODO guard uses live base tip; Pulse merges run the guard
- gate r914 trust-workflow rollout on admin/maintain permission
- census carries fresh last-good candidates for repositories it did not reach
- unassigned active status label no longer holds idle interactive PRs forever

## [3.39.218] - 2026-11-17

### Fixed

- tier-aware worker canary hard-skips when no model is selectable

## [3.39.217] - 2026-11-17

### Changed

- Documentation: add Oxylabs Web API and cloro as data service options

### Fixed

- escalate repeated model_unavailable backoff instead of hourly re-probes
- bound image readiness waits and resolve companion source pins
- prevent idle dashboard recovery starvation (#38711)
- supervisor-phase active refill wakes a fresh-budget refill-only run

## [3.39.216] - 2026-11-17

### Fixed

- classify blueprints/\<app>/test.yml app-test definitions as low runtime risk
- honour AIDEVOPS_WORKER_BLOCKER_LOG_FILE in worker-activity-helper.sh (t19072) (#38698)
- keep a floor and fixed-cost guard on the repository enumeration limit
- decided human_decision holds no longer starve terminal-blocker pending queue
- retire provably complete stale lifetime rows so worktree add stops failing with bare ValueError
- match test-file Low globs on basename only (GH#38686) (#38688)

## [3.39.215] - 2026-11-16

### Changed

- Performance: single-pass procfs cwd scan in recovery process guard (GH#38675)

### Fixed

- stale-blocked sweep prefilters in jq, hands failed reads to retry, adds ready lane
- surface not-open non-closing refs and anchor For/Ref closure check
- continue partial-continuation reconcile across pages within the deadline (GH#38677) (#38679)
- fix-the-fixer detector caches verdicts, gates dispatch repos and stays inside its stage bound
- native systemd lifecycle fixtures match registry-authorised retirement (GH#38667) (#38671)
- clearer lifecycle admission and producer verify errors (GH#38668)

## [3.39.214] - 2026-11-16

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#38665)
- Documentation: correct host-B scheduler evidence in rollout matrix (For #35359)
- Documentation: map canary-1 to its host/account row with 2026-11-16 baseline
- Documentation: per-account rollout matrix for managed worktree lifecycle (For #35359)
- Maintenance: sync GitHub issue refs to TODO.md (#38650)

### Fixed

- plist env-override library changes regenerate installed scheduler plists
- classify and cool down NMR triage on Anthropic-OAuth-only runners (GH#38655) (#38657)
- a changed recovery policy ends human_decision suppression
- owner-aware lock with audited stale takeover (GH#38643) (#38652)

## [3.39.213] - 2026-11-16

### Changed

- Performance: expire active-DB events of all idle sessions (GH#38630)

### Fixed

- service PATH keeps aidevops gh/git shims ahead of npm global bin
- repo recovery policy survives the .aidevops.json untrack migration
- report detector authentication capability failures (#38623)
- escalate per-repo health dashboard budget after data-gather timeouts (GH#38631) (#38632)
- reopen PRs with no GitHub Actions check suite (GH#38624) (#38626)
- rotate worktree-recovery-timings and worker-progress-blockers jsonl
- wake worker-exit refills from the active bundle
- age out retired bindings and add quota owner surface
- validate arguments before control checkout (#38618)
- prevent stale task ID allocation (#38617)
- persist batch adaptation across runs (#38608)
- treat all TODO.md checkbox states as occupied in claim-task-id collision guard

## [3.39.212] - 2026-11-16

### Fixed

- ai-session deploy accepts a fast-forwarded checkout instead of rolling back into a full setup
- uv tools stay in user dirs under isolated runtimes; installs report and ShellCheck version fixes
- align test-deploy-mutex backup-restore case with runtime-bundle deploy
- OpenCode version reads the selected launcher again, restoring the GH#35461 stale-launcher repair
- planning publication worktree owned by helper; cleanup after PR is non-fatal
- accept labelled POST_PR_HANDOFF lines so verified handoffs do not loop as premature exits
- retire recovery entries for quality dashboards (#38598)

## [3.39.211] - 2026-11-16

### Added

- opt-in mission keepalive so idle unattended sessions resume (#38578)
- install record and cross-platform installs report (#38576)
- migrate Runpod adapter to runpodctl pod JSON commands (#38573)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#38591)
- Documentation: guide session host installs

### Fixed

- reject xdg-utils browse alias on PATH
- refuse ephemeral OpenCode targets in the Pulse direct shim writer
- keep drain starvation escape deferred across repeated drains (#38582)
- print exact sudo command instead of unmanaged mkcert download (GH#38528)
- let repo-rooted sessions run bounded operations in registered-repo worktrees

## [3.39.210] - 2026-11-16

### Added

- Runpod CLI-first guide and on-demand MCP, SaladCloud CLI guide
- add Grok X research helper (#38564)

### Fixed

- avoid permission holds from absolute system paths in bash commands
- accept ETag 304 when gh api -i prints headers
- reduce work after capped enumeration timeouts
- treat undecodable device file as device_unknown

## [3.39.209] - 2026-11-16

### Fixed

- detect Renovate dashboards for app/\<slug> and self-hosted app authors
- accept app/ bot logins in dispatch-dedup bump-PR exclusion
- read npm copy version; add npm global bin to service PATH (#38549)

## [3.39.208] - 2026-11-15

### Added

- add checkpoint-policy command (t19042) (#38540)

### Fixed

- default wait-checks to the 200s worker chunk in headless sessions
- keep a cancel-only failure pending while other checks are still pending
- escalate census budget above the cap for repos timing out at it
- isolate helper Python installs in venvs or uv tools (GH#38524) (#38531)
- merge reads use the intended 60s timeout instead of the shadowing 15s generic default

## [3.39.207] - 2026-11-15

### Added

- continuation workers route concrete code/infra blockers to a prerequisite issue

### Changed

- Refactor: split help and launch-worker out of aidevops.sh (GH#20287) (#38532)
- Refactor: split vault RFC phase 2/2.5 detail into chapter file (GH#38499) (#38500)

### Fixed

- restore metadata fixture in test-full-loop-runtime-risk.sh
- provisioning over-budget precheck works on macOS BSD du
- pass PR body via --body-file and bound the Files Changed list
- bound prefetch fan-out so concurrent dormancy reads stop timing out
- decision-policy tests fail on macOS from BSD wc -l padding
- drain guardrail-counted worker PRs ahead of the merge cursor (GH#38508) (#38510)
- trigger revisit completes — heavy slice, per-owner search, deadline-bounded AI

## [3.39.206] - 2026-11-15

### Fixed

- treat superseded coordinator checkpoint as cleanup no-op
- keep definitive ls-remote absence answer instead of SSH fallback rc
- exclude permanently trust-blocked worker PRs from the PR backlog guardrail
- disable worker snapshots and expire terminated worker events in the active DB
- correct IP reputation documentation (#38486)
- trip the zero-attempt breaker on deterministic runtime-binary-missing launches (#38482)
- shared-parent apexes, auto-known www SANs, caa-missing digest (#38480)
- ignore negated worker blocker signals (GH#38469)

## [3.39.205] - 2026-11-15

### Changed

- Refactor: split headless runtime completion tests into focused modules (GH#38472) (#38474)
- Maintenance: sync GitHub issue refs to TODO.md (#38470)
- Refactor: split checkpoint-revision-recovery history edge cases into sub-doc (GH#38463) (#38465)

### Fixed

- make t2119 plist drift detection converge instead of running full setup every 6 hours
- make stale scheduler test suites hermetic and passing on worker hosts

## [3.39.204] - 2026-11-15

### Fixed

- expect systemctl start --no-block in pulse defense revival assertions (t19027)
- run Pulse launchd jobs and workers at normal priority instead of launchd's throttled default
- stop the main-push shell portability scan failing with Argument list too long

## [3.39.203] - 2026-11-15

### Added

- session-greeting advisories ask only for real human action
- classify stale Codacy PR aggregation in checks gate (GH#38385) (#38391)
- detect Backblaze safety freeze or stale upload

### Changed

- Maintenance: t19016 done; add t19017-t19019 briefs (archive expiry coupling, Backblaze health, live-DB retention)

### Fixed

- publish the external trigger and revisit external_trigger_pending holds (#38449)
- refresh caller counter-branch tracking ref after CAS (#38448)
- sweep retirement locks of terminal generations on compaction (#38386)
- stop shim temp-file leaks that bloat agent tmp and slow dispatch
- status:blocked always carries a needs-* companion naming what unblocks it (#38377)
- expiry deferral must not skip live-DB session move (#38442)
- attest unforgeable session tasks, opt-in root census, refusal diagnostics

## [3.39.202] - 2026-11-15

### Added

- bidirectional remote-sync of a pool account to another host/user (#38374)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#38387)

### Fixed

- repair 7 failing local-only suite cases on main (#38416)
- paginate closed-checkpoint scan (GH#38396) (#38400)
- Reclaim never-owned refusal names a standing authorization; legacy recovery evidence no longer blocks Reclaim

## [3.39.201] - 2026-11-15

### Fixed

- _common.sh npm_global_install policy is canonical during setup.sh
- exclude full-loop runtime state from git (#38395)
- portable file mode check in test-opencode-runtime-profile.sh (GH#38401) (#38402)
- registry validation zipapp bundles its tests' full import closure
- npm global install no longer falls back to sudo for a fresh user prefix

## [3.39.200] - 2026-11-15

### Added

- auto-sweep stale research-staging children (GH#38366) (#38375)

### Changed

- Maintenance: complete t19009 (pr:#38367)

### Fixed

- quiet false-alarm setup warnings on fresh installs
- accept proven release-commit and image-digest pins in semver policy (#38384)
- supersede unsigned same-version cloudron release request bound to another PR (GH#38369) (#38373)
- derive decision-policy fixture timestamps from current time (GH#38365) (#38378)
- accept proven commit pins (#38363)
- preserve approvals for canonical blocker releases (#38357)

## [3.39.199] - 2026-11-14

### Fixed

- closed worker checkpoint draft no longer strands its issue or resumes rejected work
- GH#38358 fix(checkpoints): a failed continuation launch no longer holds a stalled draft for a maintainer

## [3.39.198] - 2026-11-14

### Changed

- Maintenance: add t19006 dispatch ceremony latency, t19007 external-trigger revisit, t19008 approval release reader drift (#38354)

### Fixed

- provision allow-auto-merge label before planning PR fallback
- resolve OAuth image router from live Codex models; add OpenRouter image route (#38346)
- Pulse files the next phase of an idle parent instead of holding it

## [3.39.197] - 2026-11-14

### Added

- one-command GitHub App setup (manifest create + bulk bind)

## [3.39.196] - 2026-11-14

### Fixed

- copy transitive shared-constants deps in test fixtures (GH#38342)
- fix hook self-test admission and keep git hooks installed on self-test failure
- file one Dependabot remediation issue per package

## [3.39.195] - 2026-11-14

### Added

- add on-demand NetBird MCP server (read-only allowlist, token from aidevops secrets)

### Changed

- Refactor: split full-loop-helper-commit.sh below 2000 lines

### Fixed

- treat ESRCH from exited /proc tasks as vanished in worker-lifecycle census
- reconcile release provenance readiness race (#38321)
- label normal-mode native REST attempts with method/class/family
- signal-less merged own-PR handoff ignores the post-merge cleanup-deferred marker
- skip nested gopass entries in secret inventory (#38324)
- give the priority health dashboard a recovery-sized refresh budget
- task-complete-helper completes indented subtasks in place (GH#37919) (#38294)
- resume blocker-recovery seed at the interrupted repo

## [3.39.194] - 2026-11-14

### Added

- maintainer replies on held issues wake the AI supervisor; unexplained holds get a stated why

### Changed

- Tests: supply GH#37708 launch evidence in finish-path fixtures (#38308)
- Tests: update scratch worktree git fixture (#38300)

### Fixed

- print CHANNEL_PENDING and RELEASE_WAIT when reconcile waits on channels (#38310)
- judge pushed refs, skip task-id-counter pushes (#38304)
- route signal-less exits after own PR handoff through the post-PR handoff gate

## [3.39.193] - 2026-11-14

### Added

- route-upstream for findings owned by another managed repo (#38293)
- surface App-read routing opportunity when PAT REST quota is the pulse ceiling

### Changed

- Maintenance: add t18993 t18994 scanner harness drift and complexity-guard counter-push scoping
- Tests: isolate standalone 6c from the macOS keychain gate
- Maintenance: sync GitHub issue refs to TODO.md (#38269)

### Fixed

- write-access probe and accurate admin wording
- do not quote WorkingDirectory in Linux unit
- finish interactive PRs left idle by a still-running session
- framework provenance labels no longer stale signed issue approvals
- reclaim stale empty receipt-lock owner and publish owner atomically

## [3.39.192] - 2026-11-14

### Changed

- Tests: cover cleanup receipt holder diagnostics (#38252)
- Maintenance: sync GitHub issue refs to TODO.md (#37768)
- Refactor: split checkpoint approval helpers (#38230)

### Fixed

- make negative-cache reuse work for body-less candidates
- stop human-gated retry hints starving merge-ready PRs
- torn audit line no longer blocks gh-audit anomaly scanning
- defer closed issue holds for TODO projections (#38254)
- exempt previously public privacy entities (#38231)
- recover orphaned checkpoint terminal leases (#38238)
- treat check runs with conclusion+completed_at as terminal
- stop spent approvals blocking checkpoint rearm (#38196)

## [3.39.191] - 2026-11-14

### Fixed

- name the malformed token and its source in block diagnostics (GH#38221)
- planning-publication PRs are not open-PR dedup evidence (GH#38217)
- release registry writer during legacy native removal; bounded admission waits out contention
- preserve stale scan cadence on denial (#38202) (#38206)
- detect Backblaze Time Machine inheritance portably (#38205)
- give post-merge review scanner the batch housekeeping slice and stop interrupted repos pinning the traversal

## [3.39.190] - 2026-11-14

### Added

- observe owners through the lifecycle registry, retire idle review trees
- resolve decision-blocked drafts with an AI brief-owner pass (#38166)
- automate trusted native macOS PR verification (#38108)

### Changed

- Tests: stop Bash 3.2 re-exec guard from nesting suite runs in scope-gate cases
- Tests: remove second-boundary flake in abandoned CI-repair claim test
- Performance: prevent stale blocked sweep starvation (#38187)
- Tests: refresh stale stage-wiring assertion 11f after GH#38162 (#38190)
- Refactor: split secret-helper.sh redaction/env functions into secret-redaction-lib.sh (GH#37726) (#38179)
- Tests: resolve macOS temp root for lifecycle enrollment fixture (#38159)
- Maintenance: garbage-collect stale github-request-state request dirs (GH#38141) (#38143)
- Refactor: split handoff tests out of test-dispatch-claim-helper.sh (#38114)
- Performance: bound OpenCode archive work (#38120)

### Fixed

- never re-exec the caller from a subshell under bash 3.2
- brief-hold release rotates repos and yields before the 12s housekeeping deadline
- replace gh api --slurp --jq with standalone jq; add pre-commit gate
- let cheap housekeeping scanners make progress in the 12s slice
- classify consolidation deferrals as benign consolidated blocks
- bounded LLM supervisor starvation escapes for cooperative drains and degraded prefetch (#38167)
- pin cold-start ceremony floor and follow routine helper in pulse suites (#38176)
- verify owned lifecycle audit transitions (#38161)
- renew checkpoint prelaunch leases (#38148)
- request optional actions read by default
- decide reversible in-scope choices instead of parking drafts as decision blockers
- attribute protected-label-guard audit edits to the logical caller (GH#38134) (#38136)
- run checkpoint-claim ledger sweep as its own critical stage (GH#38144) (#38146)
- expire orphaned single-flight lease.reclaim markers

## [3.39.189] - 2026-11-13

### Added

- restart heartbeat-less tmux TUI holders (#38087)

### Changed

- Tests: accept the bounded commit-read adapter in the page-bounds guard
- Refactor: split unknown-digest functions out of pr-checkpoint-continuation-helper.sh (GH#38105) (#38110)
- Tests: fix capacity-recovery fixture drift after identical-tree merge proof

### Fixed

- align has-open-pr worker draft checkpoints with the continuation predicate
- full-loop complete points to finalize-receipt when no lifecycle state but a cleanup receipt exists (GH#38117) (#38126)
- restore For precedence in checkpoint linkage; repair drifted stale-recovery fixtures
- cap the 5% free-space floor at 50 GiB and add a read-only Time Machine snapshot hint
- refresh unfetched remote branch before add (#38100)
- surface why cleanup-receipt reconciliation refused worktree pre-creation
- classify closed-issue dispatch skips (GH#38091) (#38092)
- wait out registry writer contention in enroll and admit-session
- stop logging successful public-repo approvals as failures
- select newest checkpoint continuation approval (#38081)

## [3.39.188] - 2026-11-13

### Added

- routine policy for commit-tracked upstreams (#38018)

### Changed

- Documentation: note ssh cancel leaves remote command running (bounded_operation) (#38049)
- Refactor: split mock builders out of test-dispatch-claim-helper.sh (GH#38030) (#38050)
- Refactor: move finished-worktree reclaim into worker_lifecycle.reclaim (GH#38054) (#38057)
- Maintenance: promote ruff and mypy configs to repository root (#38043)

### Fixed

- file follow-up issues by default instead of asking permission at closeout (#38064)
- preserve author trust in stale-cache reconciliation (#38077)
- report mismatched approval bindings (#38000)
- surface failing archive helper and code in retire-worktree refusal (GH#38056)
- bound shared turbo cache cleanup (#38070)
- specific reasons for stale pnpm staging dirs, dangling links, over-budget source (GH#38065) (#38076)
- reclaim ignores untracked full-loop cleanup-deferred marker (GH#38059) (#38074)
- isolate fresh-base lifecycle and update failure contract (#38075)
- repeat the base-ref fetch after a lost concurrent ref update
- clear inherited Git repository selectors for every Git call (GH#38046) (#38052)
- hand a completed full dispatch census across a cooperative bundle drain
- make finished-worktree reclaim unconditional and batch GitHub lookups (GH#38036)
- keep stale-blocked reserve and narrow partial-continuation revisit to candidates (GH#38039) (#38045)
- fetch the CI repair PR head from a linked-worktree context
- resume parallel dispatch when REST-core reserve recovers mid-round (GH#38033) (#38040)
- keep exact-merge release queue armed on collaborator pulses (GH#38012) (#38015)
- GraphQL fallback for review-decision refresh (#38029)
- give open issues a guaranteed reconcile turn when repairs consume the budget (GH#37949) (#38034)
- classify prompt-hook registry as low risk (#38035)
- retain and prioritize unattempted first-wave backlog (#38024)
- restore auto-dispatch removed by a draft checkpoint on a consolidated spec
- refresh drifted auto-update systemd units (#38017)
- authenticate authorized and review-bot edits to linked external source bodies in locked issue continuity (#38011)
- bound label-maintenance starvation and re-check held issues first
- clamp the reconcile pass's cooperative budget to its stage allocation (#38005)
- external PR repair ends in one batch approval (GH#38007) (#38008)

## [3.39.187] - 2026-11-13

### Added

- queue bare status:blocked holds as unclassified_hold (#38002)

### Fixed

- stop runaway compaction summary loops and repair misanchored compaction boundaries
- stop skill-check timeout retry loop and size unit timeout to interval
- release watchdog hard-kills as watchdog_kill:hard_kill_stall, not worker_failed (GH#37984) (#37995)
- publish decision/maintainer review-thread blocker on the PR (#37996)

## [3.39.186] - 2026-11-13

### Added

- GitHub-signed catalog publish commits with atomic tag push (#37980)

### Changed

- Refactor: extract reconciliation rotation helpers (#37988)

### Fixed

- refresh a reused file-size-debt issue body that lacks Files Scope (#37990)
- allow continuation workers to integrate the PR base locally (#37982)
- prevent isolated ambient server attachment (#37987)
- make re-armed workers act on brief revisions (GH#37970) (#37975)
- allow durability pushes to a side ref in continuation attempts (#37966)
- clarify compaction summary scope (#37976)

## [3.39.185] - 2026-11-13

### Added

- support guarded local published-release adoption (GH#37658) (#37958)
- add Render service readiness (#37948)

### Changed

- Documentation: release-scope sweep solves session-filed issues before release
- Refactor: split checkpoint continuation test into modules (#37935)

### Fixed

- close duplicate dashboards when reusing an existing one
- skip task-lifecycle labels on approval-only issues
- require release authority for every manifest version bump merge
- detect global OpenCode plugin contract (#37946)
- wait for unmanaged runtime lease (#37943)
- retry transient gh reads in release receipt evidence (GH#37944) (#37951)
- checkpoint dependency graph rebuilds (GH#37938) (#37945)
- omit unsupported --agent flag on OpenCode 2.x (GH#37932) (#37934)
- drain unit launches whose recorded boot has ended (#37952)
- continuation progress push path, capacity-blocker rejection, unchanged-head exit classification (#37953)

## [3.39.184] - 2026-11-12

### Changed

- Documentation: resolve review-bot findings on managed synced copies without follow-up

### Fixed

- do not infer no requirements from an empty PR check rollup (GH#37923) (#37924)
- detect account disk quota exhaustion before worktree creation (#37925)
- tick routines from a cycle-owned child during long cycles (GH#37914) (#37917)
- bound PR backlog guardrail snapshot age to 120s (GH#37918) (#37920)
- defer deploy reconciliation for fresh elastic owner leases and drain cooperatively (#37910)
- preserve specific failure detail in r921 sync failed rows (GH#37911) (#37913)
- flag-gated reclaim of finished worktrees (t18979)
- name rc=124 refresh timeouts in stale dashboard alert (GH#37898) (#37909)

## [3.39.183] - 2026-11-12

### Changed

- Documentation: record circuit-breaker trip #37892 root-cause investigation

### Fixed

- gh-audit anomaly scanner scans rotated logs after rotation
- verified permission-grant label removals no longer raise gh-audit anomalies
- release registry writer during legacy-cleanup inspection; log interactive admission refusals (#37902)
- trigger cleanup on low disk headroom (#37897)

## [3.39.182] - 2026-11-12

### Changed

- Documentation: maintainer-token route for scheduled-workflow issues
- Tests: repair full-loop merge regression suite

### Fixed

- serialize routine state updates (#37886)

## [3.39.181] - 2026-11-12

### Changed

- Version bump and maintenance updates

## [3.39.180] - 2026-11-12

### Fixed

- reconcile resolved large-file debt before dispatch (#37877)
- surface aged blocked draft checkpoints (#37871)

## [3.39.179] - 2026-11-12

### Added

- add opt-in event policy routine (#37860)
- handle fleet repository transfers (#37835)
- surface repository onboarding advisories (#37845)

### Changed

- Tests: fix gh stub so child creation is reached (GH#37834) (#37844)

### Fixed

- enforce parent-task closing-keyword guard at merge time
- trust bounded starter sync scope (#37863)
- recover merged unlabeled worker partial continuations
- keep function sizes under complexity threshold (t18971) (#37838)

## [3.39.178] - 2026-11-12

### Changed

- Documentation: general repository onboarding checklist

## [3.39.177] - 2026-11-12

### Added

- add file-split-verify.py pure-move verifier for file-split PRs (#37805)

### Changed

- Refactor: extract migration sqlite inspection (#37778)
- Performance: drop redundant pulse-merge final trust gates

### Fixed

- carry status:blocked to consolidated successors
- recover incomplete checkpoint triage (#37822)
- restore stale supervisor scope (#37789)
- recover empty sealed generations and hold protected checkpoints (#37807)

## [3.39.176] - 2026-11-11

### Changed

- Documentation: explain recovery of orphaned queued CI runs (#37820)

### Fixed

- preserve input blocker circuits across runners (#37819)
- give aidevops agents a file reader for Buzz tools
- point permission-block-breaker guidance greps at headless-runtime-contract.sh
- release an unadmittable main-dispatch reserve so pre-dispatch stages stop starving
- end stalled worker draft checkpoint holds with a bounded terminal action (#37796)

## [3.39.175] - 2026-11-11

### Changed

- Documentation: clarify private customizations and Agency updates (#37788)

## [3.39.174] - 2026-11-11

### Fixed

- backfill trusted PR origins (#37800)
- validate peer capability claim permissions (#37791)
- preserve stats on mutation failures (#37777)
- install pinned bubblewrap deb instead of apt update in model replay CI job (#37798)
- reconcile approval lifecycle labels (#37790)
- allow public target repository paths (#37794)

## [3.39.173] - 2026-11-11

### Changed

- Refactor: extract exit classification and WIP preservation from headless-runtime-failure.sh (GH#37744)
- Refactor: split terminal-blocker circuit test below 2000 lines
- CI: install pinned shfmt release binary instead of apt in Complexity Analysis
- Refactor: split secret-helper.sh verify/migration functions into secret-verify-lib.sh (GH#37726) (#37728)

### Fixed

- hold runner_capability_unmet issues on the releasing runner until the blocker changes
- permission-hold toggles no longer stale a prior issue approval; GH#37763 retry fixture origin
- honour foreign-owned active-claim hints on empty-pool runners
- pulse supervisor prompt omits stale pulse-state.txt (GH#37746)
- distinguish checkpoint attention from dispatch claims
- parse static-auth presence checks as data
- name the registry condition that refuses worktree retirement (GH#37740) (#37741)
- give batch housekeeping stages usable timeouts
- add opt-in protected process inspection
- require one final checkpoint continuation push (GH#37731) (#37732)
- exclude systemd session helpers from worktree path census (GH#37729) (#37730)
- resolve credentials.sh secrets when the gopass aidevops/ folder is empty

## [3.39.172] - 2026-11-11

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#37717)

### Fixed

- initialise detached log root for pulse-side callers

## [3.39.171] - 2026-11-11

### Added

- approval-bound organization (company page) posting (#37715)

### Fixed

- record Cloudron release merge authority across routine passes (#37714)
- respect supersession repoint opt-out (#37705)

## [3.39.170] - 2026-11-11

### Changed

- Version bump and maintenance updates

## [3.39.169] - 2026-11-11

### Fixed

- auto-unblock issues gated on an upstream release tag
- re-verify answered terminal blockers before restating them (GH#37686) (#37688)
- improve health dashboard scheduling (#37687)

## [3.39.168] - 2026-11-11

### Fixed

- log every early exit in creation-hold backfill (GH#37691)

## [3.39.167] - 2026-11-11

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#37682)

### Fixed

- treat needs-decomposition as a provisional close contract
- recover never-refreshed health dashboards (GH#37676) (#37678)

## [3.39.166] - 2026-11-11

### Added

- safe interrupt-maintain-resume for interactive TUI sessions (#37665)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#37675)

### Fixed

- fail closed on unverified simplification creator instead of filing held issues
- avoid identical sleep calls in pulse-sweep monitoring loop (#37626)
- retire stale uncertain quota debt (#37674)
- opencode-db-archive per-session holder gate, deferral exit 0, escalation (#37662)
- detect private repository basenames (#37666)
- detect unsupported npm attestation output (#37660)
- ensure migration issue labels (#37653)

## [3.39.165] - 2026-11-10

### Added

- manual release merge hold and roll-out owner record (#37618)

### Changed

- Maintenance: add t18959 t18960 briefs; t18958 → done

### Fixed

- skip rate-limited providers in subagent routing
- read credential configuration without shell execution
- recover Luna entitlement rejection onto Haiku (t18957) (#37646)

## [3.39.164] - 2026-11-10

### Added

- open full session-bus message from sidebar Messages rows

### Changed

- Maintenance: bump @vitejs/plugin-react from 6.1.2 to 6.2.1 (Supersedes #37608) (#37637)

### Fixed

- name executor host when tagless release lane is adopted from another host (#37643)
- admit a bounded census when the full-census reserve does not fit (GH#37623) (#37641)
- verify ChatGPT OAuth via Codex backend (GH#37627) (#37640)

## [3.39.163] - 2026-11-10

### Added

- add requires-loopback-health runner prerequisite (#37639)
- show addressable session-ID token in session and terminal titles
- return terminal output inline from start/status

### Changed

- Maintenance: bump the actions group with 4 updates (#37619)
- Maintenance: Luna first on simple tier and compaction, Haiku 5.5 fallback
- Maintenance: bump hono from 4.13.14 to 4.13.16 (#37621)

### Fixed

- reconcile stranded consolidated issues and verify parent closure (#37629)
- reclaim Linux same-filesystem Trash candidates (GH#37617) (#37624)
- restore managed tabs without per-tab SSH probes
- tolerate transient linked issue status errors (#37622)

## [3.39.162] - 2026-11-10

### Added

- commit-and-pr --base for stacked PRs (#37581)

### Changed

- Refactor: split pulse-issue-reconcile-actions.sh into sub-libraries (GH#37574) (#37579)
- Maintenance: promote OpenCode v2 pin to 2.2.7 (#37582)
- Maintenance: sync GitHub issue refs to TODO.md (#37585)

### Fixed

- keep continuation signing failures audit-only and ignore deferred-cleanup marker (GH#37597) (#37603)
- run macOS input sampler at standard priority (GH#37588)
- register publication owner so its tree can be retired (GH#37591) (#37602)
- credit verified already-satisfied no-PR closes with an evidence-bound receipt (#37590)
- cache held draft checkpoints with stale PR snapshots (#37598)
- patch effect dependency (#37599)
- report stable SQLite code in owner-admission refusal (GH#37577) (#37583)

## [3.39.161] - 2026-11-10

### Changed

- Version bump and maintenance updates

## [3.39.160] - 2026-11-10

### Fixed

- bounded delivery admission class so worker-bus relay reads are not starved by pacing
- persist per-pass repo cursor so killed normalization passes resume

## [3.39.159] - 2026-11-10

### Fixed

- bound the dead-stamp reaper by wall-clock budget

## [3.39.158] - 2026-11-10

### Fixed

- retain structured transport deferral tokens (#37563)

## [3.39.157] - 2026-11-10

### Fixed

- round-robin repo cursor for review-thread and auto-decomposer scanners
- recover stalled maintainer gate refresh (#37550)

## [3.39.156] - 2026-11-10

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#37546)
- Refactor: split pulse-merge-stuck.sh saturation helpers into sub-library (GH#37541) (#37544)
- Refactor: refactor task alias validation

### Fixed

- restore ownership reconcile budget in housekeeping lane

## [3.39.155] - 2026-11-10

### Fixed

- keep known-public repos out of privacy enumeration between probes
- log reasons for deferred GitHub reads (#37535)
- rotate the dead-stamp reaper so every claim stamp is reached
- warn about interactive-only routing providers (GH#37523) (#37528)

## [3.39.154] - 2026-11-10

### Fixed

- stop dispatching workers on already-satisfied rollout issues
- privacy guard enumerates ordinary private repos (GH#37508) (#37513)
- overlap maintenance with dispatch admission (GH#37501) (#37506)
- raise worktree cap to 1000, clean before throttling, report throughput throttles

## [3.39.153] - 2026-11-10

### Added

- t18893 Matrix session bus bridge (#37485)

### Changed

- Documentation: record the shipped session-relinquish fix in the 3.39.152 changelog
- Documentation: tighten cleanup safety contract (#37491)

### Fixed

- refuse gh comment --edit-last and add comment-edit by ID
- mark unobserved stale periods unavailable (#37475)
- sign issue body edits in gh write helper (#37489)
- preserve trailing = in injected secret values
- release floor-path product hold when only blocked or retry product rows remain (GH#37478) (#37484)
- detect launched browser left stale by on-disk update
- exclude successful PR handoffs from failures (#37477)
- verify PR-less review-triage completion (#37470)

## [3.39.152] - 2026-11-09

### Changed

- Maintenance: add t18929 and t18930 briefs (worktree ownership relinquish)

### Fixed

- relinquish a finished interactive session's worktree ownership at full-loop complete and finalize-receipt so Pulse can retire merged trees while the app runs (GH#37448) (#37473)
- update STUCK_TRIPPED help text to match classifier (GH#37459) (#37464)
- log starter-sync scope refusals (#37472)
- scope stale worktree reaping to lane repository (#37447)
- preserve release lane notices and message text (#37444)
- validate combined brief dispatch scope (#37460)

## [3.39.151] - 2026-11-09

### Added

- let a session relinquish its own run so explicit removal of its finished tree succeeds

### Fixed

- preserve loop identity during postflight (#37454)
- fail closed when keychain probe fails (#37455)
- normalize line endings before REQUEST_START match in gh_quota_debug_request (GH#37440) (#37451)
- honour breaker bypass in relay gate and guard exit notices (#37453)
- use bool-excluding isinstance for removal boundary check (#37441)

## [3.39.150] - 2026-11-09

### Changed

- Documentation: preserve keychain items during recovery (#37416)
- Tests: cover missing-isDraft snapshot REST fingerprint fallback (GH#37411) (#37420)
- Documentation: tighten cleanup safety overview (#37401)
- Documentation: hostinger.md cookie-skipping Cloudflare cache rule check (#37387)

### Fixed

- reap newest release trees first and ignore the Spotlight marker when judging idleness
- reject repeated GraphQL pagination cursor (#37422)
- bind deferred blocker context (#37426)
- refresh remote-branch cache after prune fetch (#37428)
- re-anchor window on each zero-attempt so slow-failing runners trip (#37419)
- reject missing pulse merge gate extractions (GH#37413) (#37423)
- isolate requested fallback injection
- detect and rerun required checks whose workflow run never started (#37410)

## [3.39.149] - 2026-11-09

### Changed

- Documentation: review Native SDK v0.11.1 (#37392)

### Fixed

- bound unchanged draft checkpoint hints (GH#37394) (#37396)
- close quiescent admission in the observation-era managed takeover
- run the worker bus relay on the worker-watchdog 2-minute cadence

## [3.39.148] - 2026-11-09

### Changed

- Tests: pin starter-sync trust never bypasses other pulse-merge gates (GH#37373) (#37379)

### Fixed

- hold terminal-blocker circuits when revision or comment evidence is unavailable
- prove open-PR state from GraphQL when REST is deferred
- restore gh shim safe-body edit fixtures (#37378)
- preserve systemd cycles and recognize split SSH sessions

## [3.39.147] - 2026-11-09

### Fixed

- declare handoff PR issue identity in body
- decline REST-first reads when REST core is spent and GraphQL has headroom
- make the release executor the lifecycle owner of its worktrees

## [3.39.146] - 2026-11-09

### Fixed

- resolve canonical dependency source (GH#37352)
- preserve deferred blocker context

## [3.39.145] - 2026-11-09

### Fixed

- self-heal a root-owned repo-privacy cache so privacy probes stop cold-calling the API
- skip private repos and budget the redirect-spam sweep so it stops starving dispatch stages
- recover claim-release persistence failures after GitHub quota resets (#37349)
- retry owner admission while the lifecycle store is briefly locked

## [3.39.144] - 2026-11-09

### Fixed

- fetch through native Git in canonical checkouts and log capacity-pass vetoes
- reap stale release preparation and reconcile worktrees

## [3.39.143] - 2026-11-09

### Fixed

- move resume helpers out of cleanup.py and age test fixtures past the clock slack
- record endpoint labels for governed native REST attempts (GH#37333) (#37337)
- probe canonical-checkout routines in an isolated signing repo (GH#37336) (#37338)
- scale lifecycle cleanup budget under worktree capacity pressure so retirement keeps up and dispatch reopens
- run the worker bus relay outside the cycle budget so pulse steering actually reaches workers
- enforce GH#27137 review-bot thread gate in full-loop merge (#37324)

## [3.39.142] - 2026-11-09

### Fixed

- use native process census for reconstructible worktree retirement on macOS
- count startup failures in runner health

## [3.39.141] - 2026-11-09

### Fixed

- preserve loop identity when merging foreign PRs (#37309)

## [3.39.140] - 2026-11-09

### Added

- show Buzz plugin update availability (#37302)

### Changed

- Documentation: clarify Buzz agent mention requirements (#37304)

## [3.39.139] - 2026-11-09

### Fixed

- explain and repair renamed TODO task/issue mappings

## [3.39.138] - 2026-11-09

### Added

- add aidevops status --quick fast path (GH#37293) (#37296)
- scoped trust for github-actions[bot] starter-sync issues in worker-briefed auto-merge (#37290)
- t18898 session bus for Buzz-hosted agents (#37285)

### Fixed

- origin-block check and per-client model for LiteSpeed 403 refusals
- add stats health dashboard recovery lane (GH#37283) (#37287)

## [3.39.137] - 2026-11-09

### Added

- session bus chat ingest trust and owner wakes (#37277)
- t18899 deploy Buzz plugin to stable folder (#37267)
- t18897 ask wait for subagents and scripts (#37257)

### Changed

- Documentation: read bounded-operation output before recording claims (#37280)
- Documentation: add macOS account and login-keychain recovery reference
- Documentation: clean up backups already on web-served paths
- Refactor: split runtime bundle functions out of agent-deploy.sh (GH#37253) (#37256)
- Documentation: clarify qlty ratchet override gate refresh (#37261)

### Fixed

- t18903 style buzz-aidevops Conversation dropdown like the text fields
- t18901 visible buzz-aidevops settings fields and Identity-tab guidance
- guard background gh auth token against locked macOS keychain (GH#37232) (#37236)
- refuse silent skip of WIP-committed planning files in planning-commit-helper (GH#37252) (#37255)
- sequence review labels before approval (#37231)

## [3.39.136] - 2026-11-08

### Added

- OpenCode 2 support for the session bus (#37179)
- OpenCode session bus for presence and session-to-session messages (t18886)

### Changed

- Documentation: extend slug-exists guard guidance (GH#37219) (#37223)
- Documentation: document profile README helper functions (GH#37188) (#37199)
- Documentation: clarify Buzz host setup before generation (#37195)
- Documentation: clarify V2 session bus event handling (#37194)

### Fixed

- resume bounded blocker recovery stages
- expire archived events independently (#37228)
- start async worktree cleanup before early dispatch (GH#37218) (#37226)
- bound trashed TODO-sync workspaces and report them in cleanup (GH#37214) (#37216)
- surface holder-blocked opencode auto skips and reclaimable pages (GH#37203) (#37208)
- bound profile publication recovery by count and time (GH#37159) (#37184)
- avoid null probe plans after cancellation (#37196)
- reject malformed profile organisation memberships (#37198)
- document pull request cache helpers (#37192)
- preserve browse recovery and MCP output (#37193)
- memoise takeover open-PR lookups per pass; report gh deferral
- preserve signing keys in allowed signers (#37183)
- share repository extraction with gh shim (#37180)
- keep new external replies visible in contribution watch inbox (GH#37174) (#37177)
- name the failing systemd backend probe in launch errors (GH#37171) (#37176)

## [3.39.135] - 2026-11-08

### Changed

- Refactor: split profile README helper below the large-file limit (#37154)

### Fixed

- scan public diff before validators (#37168)
- exclude dead processes from bounded operation receipts (#37166)
- guard raw worker PR identity (#37161)
- restore index test fixture dependencies (#37164)
- refresh worker trust PR metadata (#37156)
- detect OpenCode interactive processes (#37148)
- prune stale activity heartbeats (#37147)
- recover interrupted reconstructible probe before reporting already-absent (#37131)

## [3.39.134] - 2026-11-07

### Changed

- Documentation: explain bounded operation secret access (GH#37122) (#37130)
- Documentation: distinct LocalHostName for multi-Mac Buzz agents
- Documentation: GH#37107 document watchdog hard-kill margin and temporary events sidecar (#37120)

### Fixed

- repoint stale Buzz interactive overrides (#37142)
- check issue author repository permissions (#37140)
- skip Linux proc test on other platforms (#37139)
- account for tracked patches in archive capacity (#37133)
- treat deeply nested child output as unverified (GH#37117) (#37129)
- recover Dependabot PR creation (#37110)
- exclude product retries from reserved slots (GH#37103) (#37111)
- check each OpenCode auth field independently so empty legacy fields don't hide key (#37114)

## [3.39.133] - 2026-11-07

### Added

- support scoped owned lease execution

### Changed

- Documentation: warn that get_posts(name=>slug) misses pages in slug-exists guards
- Documentation: clarify local clipboard destination paths (#37092)

### Fixed

- admit overdue blocker recovery before dispatch
- bounded admission contention wait; release writer during PR lookups (#37099)
- recognize verified prior-merge continuations (#37100)
- report modern takeover guards and enforce idle age
- accept Buzz 0.5.28 tagged prompt sections in ACP reply routing
- use consistent PR body for worker trust gate (#37095)
- release writer lock during archive I/O

## [3.39.132] - 2026-11-07

### Added

- add cloudron-app-qa-helper.sh live-install QA (#36989)
- install issue triage gate automatically via r914 keeper (GH#36907) (#36974)

### Changed

- Tests: assert publication retry delay for attempt-count cases (#37023)
- Tests: verify review gate selects both checkout refs (GH#37017) (#37020)
- Tests: cover failed external-contributor backfill (GH#37015) (#37021)
- Refactor: extract full-loop merge transport module (GH#36968) (#36969)

### Fixed

- read-only git inspection admits no worktree owner; refusal names the caller
- document forensics vertical flips, dimension tolerance, strong-original guard (#37082)
- relationship graph extracts dependencies in-process
- task-id normalize rewrites BRIEF refs and reports alpha IDs; graph skips completed alpha rows
- planning publish deletes rename sources and skips padding-only manifest rows
- string-literal ratchet names the new repeated literals
- skip greeting redeploy inside pinned Buzz runtimes
- sort SSH include matches (#37073)
- remove dormant CI feedback case (#37072)
- clarify invalid approval options (#37062)
- log and account shasum failure in CI-drift deferral (GH#37066) (#37067)
- allow read-only local binary roots (GH#37058) (#37064)
- remove task bookkeeping entry (#37065)
- dispatch signed-approved external issues without Files Scope with worker discovery (#37063)
- reject empty PR head evidence (GH#37046) (#37054)
- admit approval-bound diagnostic tooling (#36939)
- bound unavailable-classification rebases per head (#37039)
- log path-free reuse-status failure diagnostics (#37030)
- protect system SSH aliases and scan root-owned includes (#37031)
- recover classic required contexts from branch metadata on any settings read failure (GH#37026) (#37032)
- reconstructible retirement must not retain ignored files
- classify private org members as trusted via live permission lookup (#37024)
- surface branch push guard diagnostics (#37000)
- diagnose missing archive option values (GH#36934) (#36990)
- continue released draft checkpoints (#36982)
- pin ShellCheck in catalog preflight; document reusable-workflow attestation verify (#36988)
- keep a single origin marker when signing PR/issue bodies (#36981)
- guarded merge route for parent-task planning checkpoints (GH#36922) (#36975)
- reconcile accepted merges before authority retries (#36973)
- ship issue triage gate as reusable workflow for managed repos (#36970)

## [3.39.131] - 2026-11-06

### Added

- site hygiene sweep for every SEO audit

### Changed

- Maintenance: add t18881; t18877, t18880 → done (#36960)

### Fixed

- qualify PR branch holds by head repository (#36957)
- preserve approvals across canonical review retries (t18878, GH#36902) (#36958)
- review-bot-gate fork PRs run main's helper (#36956)

## [3.39.130] - 2026-11-06

### Added

- add host inventory and managed SSH alias commands

### Changed

- Documentation: document revision attention test stub (GH#36932) (#36952)
- Refactor: split recoverable-archive functions out of audit-worktree-removal-helper.sh (#36941)
- Tests: verify timed-out discovery descendants exit (GH#36929) (#36945)
- Tests: cover bash32 counts across edited renames (#36946)
- Tests: cover Codex configuration retirement safety (GH#36930) (#36947)

### Fixed

- refuse lifecycle-closed worktree reuse
- retire legacy worktrees past predating nondumpable daemons (#36942)
- detect keyless ADC in Google MCP setup (GH#36925) (#36936)
- scope review retry recovery to current PR head (#36918)
- harden live intake pagination and budget handling (#36914)
- request external PR recovery in Pulse (GH#36900) (#36919)
- GSC helpers fall back to gcloud default ADC with scoped tokens
- accept fractional cleanup receipt timestamps

## [3.39.129] - 2026-11-06

### Changed

- Documentation: hostinger LiteSpeed reCAPTCHA protection can refuse all visitors (GH#36872) (#36873)
- Maintenance: mark t18874 complete (pr:#36867 completed:2026-11-06) (#36870)
- Maintenance: sync GitHub issue refs to TODO.md (#36871)

### Fixed

- carry existing complexity violations across git renames
- preserve runtime-local config.worktree bytes without restoring them
- bound removal dependency scans (GH#36894) (#36896)
- count completed children in parent phase nudges (#36891)
- recover released attempts missing terminal leases
- clarify revision-approved checkpoint recovery (GH#36887) (#36888)
- suppress stalled supervisor while runner health is paused (GH#36885) (#36886)
- reconcile acknowledged terminal-without-release history
- stream squash-subject commit pages on stdin (GH#36874) (#36875)
- keep checkpoint parent references secondary (GH#36864) (#36868)
- classify body-only classic-protection 404 for ruleset-only repos (GH#36866) (#36869)

## [3.39.128] - 2026-11-06

### Added

- add per-frame browser load recorder (GH#36856) (#36860)
- credit same-login CI quota spend across tokens (t18871) (#36815)
- add encrypted run-scoped credential leases
- record method and endpoint class on quota attempts (t18870) (#36812)

### Changed

- Maintenance: mark t18873 complete (pr:#36859 completed:2026-11-06) (#36861)
- Maintenance: sync GitHub issue refs to TODO.md (#36862)
- Maintenance: mark t18872 complete (pr:#36846 completed:2026-11-05) (#36849)
- Maintenance: sync GitHub issue refs to TODO.md (#36850)
- Maintenance: mark t18871 complete (pr:#36815 completed:2026-11-05) (#36839)
- Documentation: complete quota debug filter docstrings (GH#36821) (#36838)
- Maintenance: sync GitHub issue refs to TODO.md (#36840)
- Documentation: add docstrings to functions touched by PR 36801 (#36833)
- Maintenance: mark t18870 complete (pr:#36812 completed:2026-11-05) (#36813)
- Maintenance: sync GitHub issue refs to TODO.md (#36814)

### Fixed

- refuse Git-only capture of private worktree config (#36859)
- retain open-admission evidence for retirement proof (#36848)
- enforce interactive merge preference in headless full-loop (GH#36847) (#36852)
- walk only the child's /proc subtree in the sandbox poll loop (t18872)
- support SSH secret references in site readiness
- raise claude-cli UA fallback to 2.1.280 so claude-opus-5-5 is usable without the Claude CLI
- compare dependency edge IDs in supersession repoint (GH#36826) (#36834)
- accept trusted read-only report completion (#36837)
- create lease test temp base before TemporaryDirectory (GH#36830) (#36836)
- require implementation evidence for claimed footprints (GH#36817) (#36835)
- skip enrichment workers for closed issues (#36831)
- make auth-change backoff test independent of mtime resolution (GH#36823) (#36832)
- provision persistent tracking anchors for routine PRs (GH#36816) (#36819)
- verify registry retirement for cleanup receipts
- take over stranded managed worktrees and quarantine repeated archive failures (#36801)
- match exact sandbox passthrough env names
- share verified-unedited proof with checkpoint claims
- classify lifecycle registry failures as contention/schema/capacity/permission (GH#36794) (#36800)

## [3.39.127] - 2026-11-05

### Added

- wake path for aged hold-for-review issues and changed approval-template refusals (GH#36788) (#36789)

### Changed

- Documentation: note LocalWP db export socket flag

### Fixed

- require claimed admission for automatic checkpoint continuation

## [3.39.126] - 2026-11-05

### Added

- reusable WordPress change-plan verification (#35603)

### Changed

- Documentation: hostinger origin refuses server's own requests via Cloudflare (GH#36783) (#36785)
- Refactor: split rate-limit release circuit out of headless-runtime-failure.sh (GH#35101) (#36758)

### Fixed

- accept maintainer-acknowledged orphan releases as unattributed history (GH#36593)
- bound retention apply and diagnose SQLite stages (#36778)
- unify worker-briefed merge trust gate (GH#36769) (#36776)
- renew mostly-consumed won lease before launch handoff (GH#36771) (#36779)
- verify dependency-covered AUTO_MERGE objects
- classify and cache TERMINAL_BLOCKER_FLEET_HOLD dispatch blocks (GH#36772) (#36777)
- publish sanitized requested input (GH#36760) (#36761)
- scope-check ignores inline-code HTML-comment opener and names unclosed comment cause (#36763)

## [3.39.125] - 2026-11-05

### Changed

- Version bump and maintenance updates

## [3.39.124] - 2026-11-05

### Changed

- Tests: age dead-owner quarantine in profile sweep fixture for macOS (#36745)

### Fixed

- preserve legacy JS admission metadata in archives
- plan capacity for selector fallback when preferred provider pool is exhausted

## [3.39.123] - 2026-11-05

### Changed

- GH#36737 fix(screen-time): keep live Linux sampler coverage over history; no year projection under 7 sampled days

### Fixed

- fix-the-fixer classification no longer stales maintainer approvals
- tell external contributors when their PR lacks a linked issue
- underfill attribution must not treat CPU load as missing headroom

## [3.39.122] - 2026-11-05

### Changed

- Maintenance: bump Hono to 4.13.14 (#36735)
- Documentation: LiteSpeed shared-cache purge scope for WordPress dev and deploy
- Maintenance: bump Secretlint preset to 13.1.0 (#36731)

### Fixed

- let maintainer-approved Dependabot PRs pass the final merge gate
- share urgent retries with fresh ordinary work under product reservations (#36729)

## [3.39.121] - 2026-11-05

### Changed

- Maintenance: preserve compatible Actions updates (#36719)
- Maintenance: sync GitHub issue refs to TODO.md (#36717)
- Maintenance: bump secretlint from 13.0.7 to 13.1.0 (supersedes #36578) (#36710)
- GH#36709 fix(screen-time): Linux periods before first sample are unavailable, not 0h; install sampler for Linux profile README

### Fixed

- make underfill attribution fire on real cycle lengths and the dispatch_max path
- detect OpenCode API-key auth entries (key field)
- share retry attempts with fresh rank-0 work (GH#36712) (#36720)
- record activity watchdog deferrals per attempt and report effective hard-kill cap

## [3.39.120] - 2026-11-04

### Added

- add read-only image-library evidence (#36697)
- compact retired generation journal events (GH#36690) (#36692)

### Changed

- Maintenance: bump Bun types to 1.4.4

### Fixed

- stop one Dependabot replacement PR from stalling the Dependabot queue
- validate staged Bash syntax and correct CI scope docs (#36703)
- report stranded held upstream findings (#36688)
- clarify retirement lock recovery (#36680)
- link local SEO child tasks to parent (GH#36679) (#36681)
- isolate all headless signals in worker push-fence test

## [3.39.119] - 2026-11-04

### Changed

- Tests: observe failed-load ssh-agent cleanup (#36676)
- Tests: assert kept report for the specific archive in prune test (GH#36662) (#36671)
- Tests: assert complete OpenCode pin evidence (GH#36668) (#36675)
- Tests: exercise three-line fetch diagnostic limit (#36672)
- Performance: defer Codex fallback body processing (GH#36656) (#36657)
- Maintenance: mark t18861 complete (pr:#36642 completed:2026-11-04) (#36644)
- Maintenance: sync GitHub issue refs to TODO.md (#36645)
- Tests: canonicalise macOS temp roots in profile README boundary tests (#36642)
- GH#36628 fix(screen-time): measure Linux screen time from sampled human input activity

### Fixed

- drop hosted macOS CI leg; Bash 3.2 parse via pinned container and Mac pre-commit
- workflow sync — detect stale NO-WORKFLOW floating callers and report push failure cause
- fence worker pushes to own repo and exclude nested repos from checkpoints
- skip PR numbers captured as closing-keyword linked issues
- refetch and verify full published-head graph on restore (GH#36665) (#36674)
- reject sync-only registration without jq (GH#36667) (#36677)
- verify Droid installs and retry Bun failures via npm (#36678)
- protect canonical exit recovery and isolate routine signing failures (#36660)
- snapshot Codex fallback body before first fetch (GH#36661) (#36673)
- fence runtime releases to owned dispatch claims (GH#36593)
- require exact consolidated-spec marker in successor validator
- bind lifecycle archives to validated directory (GH#36651) (#36652)
- worktree archive suite portability and prune restore (GH#36613) (#36650)
- keep review response workers off interactive PRs (#36649)
- retain lifecycle journal headroom with archive-first compaction (GH#36636) (#36641)
- published-worktree minimal archives, legacy preserve-v1 successor, linked branches dir, leaked-partial sweep (#36610)
- record terminal-lease outbox row at ready transition so killed checkpoint workers are drained
- complete OAuth image generation and size reporting (GH#36600) (#36643)
- make three contract tests portable to macOS APFS (GH#36630) (#36639)
- recover ChatGPT OAuth model rejection (GH#36623) (#36633)
- portable jq chunking so hidden-unedited normalisation works on jq 1.8

## [3.39.118] - 2026-11-04

### Added

- report scrubbed fetch/prune failure cause (#36619)

### Fixed

- raise journal event cap to 100,000 and lift legacy 10,000 stores
- reuse round login in capability-cooldown import (GH#36616) (#36621)
- bind remote-branch cleanup PR evidence to tip SHA
- add dispatch pre-stage margin so admitted candidates clear the stage floor

## [3.39.117] - 2026-11-04

### Fixed

- worktree archive capture checks capacity first and never retains failed captures (GH#36564)
- add commit-and-pr --keep-issue-open non-closing link (GH#36598)
- fix Droid CLI installer URL and false-success install path
- keep plain shells out of OpenCode recovery-marker directories
- skip closed issues and block identity-less entries in checkpoint terminal-lease drain (GH#36576)

## [3.39.116] - 2026-11-03

### Added

- add sync-only repository registration (GH#36568) (#36573)

### Changed

- Maintenance: promote OpenCode v2 pin to 2.2.5 (GH#36562) (#36574)
- Maintenance: promote OpenCode v1 pin to 1.19.5 (GH#36563) (#36569)
- Tests: cover enrolled-only retirement admission races (GH#36548) (#36557)
- Documentation: clarify installed launcher hook contract (GH#36546) (#36554)
- Documentation: tighten cleanup and preservation contract (GH#36530) (#36533)

### Fixed

- recognize fork-headed merged local branches (GH#36566) (#36571)
- recover dropped checkpoint terminal leases (GH#36553)
- use quarterly cron schedule for citation audit SOP (#36558)
- persist new headless ssh-agent only after signing key loads (GH#36550) (#36559)
- align WaterCrawl fallback unknown-command text (#36556)
- preserve unknown CDP page counts and document profile selection (GH#36549) (#36555)
- let the owner close an expired unreleased ready lease
- propagate same-version update reconciliation failures (GH#36413) (#36415)
- re-check open consolidation child after lock acquire (GH#36536) (#36539)
- check fix-the-fixer label directly, not via paged list (#36538)
- treat hygiene-minimized unedited claims as unedited (#36540)

## [3.39.115] - 2026-11-03

### Added

- archive-first retire-enrolled-only path for never-owned worktrees (GH#36516) (#36527)

### Fixed

- fix unbound positional args in crawl4ai, dns and watercrawl helpers

## [3.39.114] - 2026-11-02

### Changed

- Maintenance: mark t18859 complete (pr:#36518 completed:2026-11-02) (#36519)
- Maintenance: sync GitHub issue refs to TODO.md (#36520)

### Fixed

- worker signing probe passes -S so it proves signing (#36521)
- dedicated-profile CDP launcher for logged-in Brave/Chrome sessions

## [3.39.113] - 2026-11-02

### Changed

- Documentation: document observed ChatGPT fan-out and retrieval capture
- Maintenance: mark t18850 complete (pr:#36507 completed:2026-11-02) (#36510)
- Maintenance: sync GitHub issue refs to TODO.md (#36509)
- Maintenance: sync GitHub issue refs to TODO.md (#36502)
- Maintenance: mark t18858 complete (pr:#36497 completed:2026-11-02) (#36498)
- Maintenance: sync GitHub issue refs to TODO.md (#36500)
- Maintenance: add local SEO roadmap t18852-t18856 and add-skill review t18857
- Documentation: add proposal-only Local Services Ads guide (t18855) (#36492)
- Tests: assert configured branch in repaired-metadata case (GH#36477) (#36478)
- Maintenance: sync GitHub issue refs to TODO.md (#36476)

### Fixed

- self-heal stale headless ssh-agent after reboot
- headless signing for script routines; badges-sync recovers retained worktrees

## [3.39.112] - 2026-11-02

### Changed

- Tests: repair baseline runtime timeout and event fixtures
- Tests: verify hidden unborn recovery fixtures (GH#36336) (#36459)
- Tests: verify private snapshot index and tree (GH#36451) (#36454)
- Tests: cover hook admission replay under writer contention (#36455)
- Maintenance: mark t18848 complete (pr:#36440 completed:2026-11-02) (#36446)

### Fixed

- account for unexpected worker exits
- fix lifecycle archive directories under group-writable umask
- avoid lifecycle writer locks for admission replays (#36449)

## [3.39.111] - 2026-11-02

### Changed

- Version bump and maintenance updates

## [3.39.110] - 2026-11-01

### Changed

- Tests: exercise Cloudron update path in tool-version-check freshness fixture (#36420)
- Documentation: warn that Cloudron packageUrl breaks whole catalogs on Cloudron 9

### Fixed

- stop vacuous readiness releasing fleet capability holds

## [3.39.109] - 2026-11-01

### Added

- add registry-authorized worktree retirement and preservation (#36224)
- guarded rm/remove/delete subcommand (#36335)

### Changed

- Documentation: document Cloudflare Email Routing subdomain apex SPF/DKIM side effects
- Documentation: clarify legacy cleanup failure reporting (#36381)
- Documentation: prioritize cleanup safety decisions (GH#36348) (#36354)
- Documentation: clarify REST quota attribution and installation tokens (#36328)

### Fixed

- classify missing archive base objects (GH#36385) (#36388)
- classify deferred handoff verification as infrastructure (#36405)
- isolate brew convergence test from host tools (#36400)
- read normalised email secret names and stop sending app passwords as Bearer tokens
- fix settings get for empty-default keys and document browser.playwright_executable
- inventory all legacy worktrees before cleanup
- require controlled worktree creation for agent commands
- retain coverage gap without runtime identity (#36382)
- preserve FETCH_HEAD during interrupted merges
- automatically upgrade schema-1 registries
- restore schema-1 OpenCode tool compatibility (#36360)
- reconcile absent worktrees without claiming preservation
- keep schema-1 session admission observe-only
- drain observation-era worktrees through Pulse
- probe lifecycle admission before installation (GH#36337) (#36347)
- isolate core minor holds and sibling backup roots (#36345)
- enforce orphan rerun limit inside job loop (#36346)
- label lifecycle ownership errors and wait on registry locks (GH#36332) (#36334)
- preserve same-boot cleanup with focused census policy (#36313)

## [3.39.108] - 2026-11-01

### Changed

- Documentation: document same-login external REST-core drain diagnosis
- Maintenance: sync GitHub issue refs to TODO.md (#36317)

### Fixed

- bound upstream watch REST cost and serialize retries
- check Pulse App token permissions and alert on commit_permission_denied (#36311)

## [3.39.107] - 2026-10-31

### Changed

- Maintenance: mark t18846 complete (pr:#36300 completed:2026-10-31) (#36303)
- Maintenance: sync GitHub issue refs to TODO.md (#36306)

### Fixed

- let fast-forward-current initialize clean unborn canonical branches

## [3.39.106] - 2026-10-31

### Changed

- Maintenance: mark t18845 complete (pr:#36293 completed:2026-10-31) (#36297)

### Fixed

- skip partial parent closeout for TODO-projection PRs and closed issues
- bound local archive base packing (GH#36281)
- accept Outcome/Status/Result-labelled BLOCKED worker lines (GH#36291) (#36296)

## [3.39.105] - 2026-10-31

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#36284)

### Fixed

- provision release approval labels; decouple failed request from supersession
- defer gh release/run/workflow reads during primary-core cooldown (GH#36288) (#36295)

## [3.39.104] - 2026-10-31

### Added

- guarded fleet core minor updates

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#36272)
- Maintenance: sync ref:GH#36264 to TODO.md (#36265)
- Maintenance: sync GitHub issue refs to TODO.md (#36266)
- Maintenance: sync GitHub issue refs to TODO.md (#36259)
- Maintenance: mark t18840 complete (pr:#36254 completed:2026-10-31) (#36246)
- Maintenance: sync GitHub issue refs to TODO.md (#36253)
- Maintenance: sync GitHub issue refs to TODO.md (#36244)
- Tests: drive planning-publication case through _handle_post_merge_actions (#36245)
- Maintenance: complete t18832 (pr:#36234)
- Refactor: refactor archive lifecycle tests into case modules
- Refactor: split test-terminal-blocker-circuit.sh into focused modules (GH#36233) (#36236)
- Maintenance: mark t18806 complete (pr:#36221 completed:2026-10-31) (#36222)
- Maintenance: sync GitHub issue refs to TODO.md (#36226)
- Tests: exercise registered turn-time failure hook (#35984)

### Fixed

- route CI/review repair for worker PRs that use For/Ref (GH#36260)
- preserve stdin in watchdog-managed child (#36277)
- discover fixture interpreters portably (#36274)
- reconcile held worker bump PRs in the approval routine
- reject ambiguous PR metadata reads (GH#36270) (#36271)
- trigger permission rollout only on union growth (#36267)
- preserve auth-hop attribution and scanner retries (GH#36257) (#36261)
- keep deferred ownership reconciliation resumable (#36262)
- make test-gh-shim.sh hermetic so deployed libs cannot change its result
- sign CI gh shim footers with the real framework version
- bound local base import timeout and classify Git timeouts (GH#36223) (#36249)
- drain remaining early-exit pipe readers (GH#36240) (#36250)
- remove early-exit pipe readers (GH#36241) (#36252)
- drain early-exit library pipe readers (#36248)
- re-arm permission_required holds that have no published permission request (#36251)
- publish continuation mark-blocked findings (#36231)
- judge sourced libraries in the pipe gate and remove early-exit pipe readers (t18834)
- skip partial parent closeout for planning publication PRs
- reclaim unregistered archive-verification slots and surface guard reasons (t18828) (#36207)

## [3.39.103] - 2026-10-31

### Fixed

- bound pre-launch abort loops with a self-healing windowed backoff
- align recurrent failure summary with recent evidence (#36218)

## [3.39.102] - 2026-10-31

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#36215)
- Maintenance: mark t18823 complete (pr:#36191 completed:2026-10-31) (#36209)

## [3.39.101] - 2026-10-31

### Changed

- Maintenance: mark t18827 complete (pr:#36201 completed:2026-10-31) (#36203)
- Maintenance: sync GitHub issue refs to TODO.md (#36206)

### Fixed

- retry indeterminate repo-state authority instead of silently dropping CLAIM_RELEASED
- recover abandoned worker-draft claims so stranded drafts are continued (#36197)
- honour AIDEVOPS_PLAYWRIGHT_EXECUTABLE in playwright runtime-check readiness

## [3.39.100] - 2026-10-31

### Added

- label same-login external REST quota cost (#36196)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#36202)
- Maintenance: mark t18822 complete (pr:#36178 completed:2026-10-31) (#36189)
- Maintenance: sync GitHub issue refs to TODO.md (#36193)
- Maintenance: mark t18821 complete (pr:#36176 completed:2026-10-31) (#36179)

### Fixed

- pace REST admissions as time-to-reset divided by remaining quota (t18827) (#36201)
- recover deferred identity reads via GraphQL (#36192) (#36198)
- skip bundled Chromium on Playwright pin-bump reinstall when AIDEVOPS_PLAYWRIGHT_EXECUTABLE is valid (GH#36190) (#36195)
- rerun orphaned in_progress jobs on GitHub-hosted runners

## [3.39.99] - 2026-10-31

### Changed

- Tests: keep retired-stage guards on both dispatch engine and housekeeping (GH#36160) (#36170)
- Tests: cover main-cycle permission breaker in dispatch pipeline (GH#36154) (#36168)
- Tests: reject stdout on persistent snapshot read failures (GH#36150) (#36157)
- Maintenance: sync GitHub issue refs to TODO.md (#36146)

### Fixed

- re-verify and defer unreadable POST_PR_HANDOFF instead of tier escalation
- classify rename sources and isolate data fixture (GH#36163) (#36173)
- recheck hard stop before restoring draft-checkpoint candidate (#36166)
- trigger pre-edit regression for worktree entrypoint (GH#36151) (#36159)
- preserve helper pins during floating migration (GH#36149) (#36158)
- preserve full changelog section in release notes (#36156)
- preserve complete-frame quota counters when sibling frame is incomplete (GH#36153) (#36167)
- accept user-private group-writable git admin dirs in generation enrollment (GH#36142) (#36145)
- task-complete-helper refuses canonical checkouts (GH#36130) (#36140)

## [3.39.98] - 2026-10-30

### Changed

- Maintenance: mark t18818 complete (pr:#36134 completed:2026-10-30) (#36137)
- Maintenance: sync GitHub issue refs to TODO.md (#36139)
- Maintenance: mark t18817 complete (pr:#36129 completed:2026-10-30) (#36131)
- Maintenance: sync GitHub issue refs to TODO.md (#36135)

### Fixed

- exact-head approval supersedes a runner's own draft hold-for-review
- defer parent dispatch while its consolidation child is in flight; runner-local preconditions are runner_capability_unmet

## [3.39.97] - 2026-10-30

### Changed

- Documentation: clarify Ghostscript advisory checks (GH#36116) (#36119)

### Fixed

- re-arm must not release holds with unresolved blocked-by dependencies
- enforce runner-local dispatch breakers on every worker launch path
- paginate recovery search and add owner-scoped discovery to the rearm cadence

## [3.39.96] - 2026-10-30

### Added

- identify rejected checkpoint history events (#36113)

### Changed

- Tests: stub lifetime binder in dispatch capability fixture (GH#36108) (#36115)

### Fixed

- migrate floating metrics callers (GH#36105) (#36106)
- enrich preserves appended sections and skips footer-only rewrites
- supersede conflicting TODO handoffs instead of holding them
- preserve PR-less completion rejection evidence (GH#36100) (#36102)

## [3.39.95] - 2026-10-30

### Changed

- Maintenance: mark t18812 complete (pr:#36097 completed:2026-10-30) (#36101)
- Maintenance: mark t18809 complete (pr:#36093 completed:2026-10-30) (#36086)

### Fixed

- attribute auth-hop gh calls and make post-merge scanner quota-aware
- respect effective ownership deadlines
- retry network-layer GitHub read failures (#36097)
- honor approved checkpoint eligibility
- track orphan interactive PRs for handover (GH#36080) (#36093)
- resolve plugin fixture executables portably (#36091)
- scope Dependabot intake and report approval-required (#36089)
- recover transient GitHub merge server errors (#36076)

## [3.39.94] - 2026-10-30

### Added

- scope Cloudron release approval processing (#36078)

### Changed

- Maintenance: mark t18807 complete (pr:#36065 completed:2026-10-30) (#36067)
- Maintenance: sync GitHub issue refs to TODO.md (#36059)

### Fixed

- pre-edit regression test uses physical tmp path; widen preflight trigger
- re-arm aged checkpoint attention for untried runners; take over idle interactive PRs after 12h
- run recovery before optional housekeeping scans (#36072)
- recover authenticated checkpoint release handoffs
- fall back to GraphQL for terminal blocker recovery (GH#36063) (#36065)

## [3.39.93] - 2026-10-30

### Changed

- never hold status:blocked without recorded evidence

### Fixed

- pause runners after distinct permission blockers (#36046)

## [3.39.92] - 2026-10-30

### Changed

- Maintenance: mark t18802 complete (pr:#36047 completed:2026-10-30) (#36050)
- Maintenance: mark t18801 complete (pr:#36037 completed:2026-10-30) (#36043)

### Fixed

- release rearmed blocker holds independently of LLM cadence (#36042)

## [3.39.91] - 2026-10-30

### Changed

- queue retry-only first observations so a trusted retry re-arms them

## [3.39.90] - 2026-10-30

### Changed

- Maintenance: mark t18799 complete (pr:#36023 completed:2026-10-30) (#36020)

### Fixed

- restore stranded worker draft checkpoints (#36031)
- diagnose and retry Homebrew tap rate limits (#36029)

## [3.39.89] - 2026-10-30

### Changed

- continue open worker drafts after draft-checkpoint, clean and completed releases

## [3.39.88] - 2026-10-30

### Fixed

- stop denying all compound shell commands in every session (v3.39.87 regression)
- recognize stale-reset never-ready claims and accept the first-ready attempt rebind in checkpoint history

## [3.39.87] - 2026-10-30

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#36009)

### Fixed

- correct t18776 PR reference and ignore planning PRs in issue-sync merge lookup

## [3.39.86] - 2026-10-29

### Changed

- Maintenance: mark t18794 complete (pr:#35995 completed:2026-10-29) (#35997)
- Maintenance: mark t18777 complete (pr:#35969 completed:2026-10-29) (#35987)
- Maintenance: sync GitHub issue refs to TODO.md (#35988)
- Documentation: scope and remove temporary SES bypass filter (#35981)
- Tests: retain derived status label when inventory is unreadable (#35980)

### Fixed

- treat non-markdown data files under todo/ as deliverables
- wait for merge-first test marker content (GH#36004) (#36006)
- make draft checkpoint cooldown take effect across cycles (GH#36000) (#36001)
- diagnose bounded-operation termination and preserve TERM grace (GH#35824) (#35835)
- bound secret-run stderr backpressure (#35982)
- preserve Starter-managed gitignore during init (#35963)

## [3.39.85] - 2026-10-29

### Added

- read-only Claude Code agent_summary exposure diagnostic and cost-visibility guidance
- annotate interactive user turns with receive time (#35889)

### Changed

- Maintenance: mark t18788 complete (pr:#35944 completed:2026-10-29) (#35958)
- Maintenance: sync ref:GH#35939 to TODO.md (#35940)
- Maintenance: mark t18784 complete (pr:#35916 completed:2026-10-29) (#35926)

### Fixed

- accept legacy-guards worktree creation in archive restoration proof and recover interrupted verification slots
- Playwriter Task handoff waits for a new attachment and classifies stale re-attached tabs
- let partial terminal-blocker scans wake the recovery supervisor
- route Claude Code version checks and upgrades by install owner
- create issues on external repos when derived labels cannot be provisioned
- count capability releases as one stall and let capable runners continue the head
- portable binding precedence for jq 1.7/1.8 and a blocking gate
- label Docker test stacks and clean anonymous volumes (#35921)
- surface non-fork SonarCloud scan failures (GH#35917) (#35919)
- preserve one recovery worktree across failed retries (#35922)
- align capability secret check stubs with current helper (#35903)

## [3.39.84] - 2026-10-29

### Changed

- Maintenance: mark t18781 complete (pr:#35891 completed:2026-10-29) (#35892)

### Fixed

- wire DB activity heartbeat for idle-gated archive
- keep secret run stdout/stderr separate so MCP stdio responses are not corrupted

## [3.39.83] - 2026-10-29

### Added

- add secret-backed AWS access and SES operations (GH#35879) (#35882)

### Fixed

- keep compaction local for bound local-only sessions and sessions with a local default model
- classify and suppress GraphQL commit permission denials (#35888)

## [3.39.82] - 2026-10-29

### Changed

- Documentation: treat remote-state answers as current-turn queries

### Fixed

- accept attestations across successful run attempts (#35876)
- retire daily closed-issue CodeRabbit review requests (#35878)

## [3.39.81] - 2026-10-29

### Added

- enable worker lifecycle observation by default
- add portable worker lifecycle registry (GH#35821) (#35826)

### Changed

- Refactor: split worker-briefed trust chain out of pulse-merge-process.sh (GH#27171) (#35847)
- Refactor: clarify lifecycle storage module naming
- Refactor: extract worker launch bundle routing (GH#35810) (#35813)

### Fixed

- suppress already-applied closed-PR salvage candidates
- post advisory COMMENTED reviews instead of blocking CHANGES_REQUESTED (GH#35860)
- preserve public framework name without exposing credential assignments (GH#35829) (#35833)
- preserve contrast findings in browser QA (GH#35823) (#35825)
- teach workers the source-access blocker class (GH#35819) (#35820)
- respect bare changelog version headings (GH#35811) (#35815)
- stop fleet capability redispatch loops (#35806)

## [3.39.80] - 2026-10-28

### Fixed

- auto-merge scoped canary worker briefs; track default-branch JS lockfiles
- link v3.39.79 release heading

## [3.39.79] - 2026-10-28

### Changed

- Maintenance: promote OpenCode v2 pin to 2.2.0

### Fixed

- restore automatic review label eligibility (GH#35782) (#35791)
- show local retry time for core rate-limit exhaustion
- fix isolated OpenCode canary plugin loading
- resolve release commit from tag for GH#35786 (#35787)

## [3.39.78] - 2026-10-27

### Added

- playwright-runtime install --with-axe
- add explicit worker archive plans

### Changed

- Maintenance: bump the actions group with 2 updates (#35770)

### Fixed

- detach routines outside supervisor-pulse cgroup, launch once
- comment-aware, normalized TODO duplicate gates
- align React and React DOM at 19.3.1 for GH#35767 (#35773)
- pin patched litellm 1.100.4 (GH#35771) (#35774)
- update litellm to 1.100.4 (#35775)
- skip credential-less config-only providers in subagent model routing
- observe Pulse worker activity from one process census
- expose sanitized release GitHub read diagnostics (#35756)
- omit disposable permission requests from archives

## [3.39.77] - 2026-10-27

### Added

- guarded resumable bucket migration in object-storage-helper (GH#35725) (#35728)

### Changed

- Maintenance: mark t18774 complete (pr:#35736 completed:2026-10-27) (#35729)
- Maintenance: t18773 → done; add t18774 (GH#35730)

### Fixed

- release unknown terminal-blocker holds on trusted retry or brief revision
- reconcile recorded owner process generations
- guard publication prerequisites and accept pinned managed signers (#35742)
- don't block cloudron release approval on in-progress catalog run (#35735)
- tolerate deleted cwd in git shim guard and bash32 gate test (#35736)
- skip signer-pinned repair verification when release already published (GH#35732) (#35734)

## [3.39.76] - 2026-10-27

### Changed

- Version bump and maintenance updates

## [3.39.75] - 2026-10-26

### Fixed

- release dispatch claims on pre-launch failure and treat provider cooldown as backoff
- restore bounded terminal-blocker recovery progress (GH#35716) (#35718)
- preserve released supervisor heartbeat liveness (GH#35710) (#35714)
- exclude runtime state from pending risk (GH#35709) (#35713)
- align dependency reducer operational hold classification (#35711)

## [3.39.74] - 2026-10-26

### Added

- route standard tier to GPT-6.1 Terra
- add explicit legacy maintenance workflow

### Changed

- Maintenance: mark t18772 complete (pr:#35677 completed:2026-10-26) (#35679)

### Fixed

- refresh supervisor watchdog owner heartbeat (GH#35704) (#35705)
- classify lifecycle evidence and ignore commit editor metadata
- keep parallel dispatch owner heartbeat fresh (#35700)
- verify manual CLI worker PR handoffs (GH#35699) (#35701)
- keep supervised Pulse stages live without claiming progress (GH#35695) (#35696)
- discover managed workers without prompt prose (#35693)
- close never-ready blocked claims in checkpoint approval history (GH#35683) (#35690)
- preserve explicit input_required/external_trigger_pending blocker when Files Scope absent (GH#35685) (#35687)
- explain release approval precondition failures (#35681)

## [3.39.73] - 2026-10-26

### Added

- add opt-in lossless historical Markdown archive helper
- detect restored WordPress installations (GH#35672) (#35675)

### Fixed

- register fixture repos in test-canonical-recovery-helper.sh (GH#35669) (#35671)

## [3.39.72] - 2026-10-26

### Added

- add read-only SSL status command (GH#35663) (#35665)
- signed exact-head release approvals (#35660)

### Changed

- Maintenance: mark t18771 complete (pr:#35658 completed:2026-10-25) (#35661)

### Fixed

- preserve local project config during canonical untracking sync

## [3.39.71] - 2026-10-25

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#35643)

### Fixed

- verify Cloudron images during PR preflight (#35656)
- keep GUI build tooling out of runtime dependencies (#35653)
- stream checkpoint revision metadata (GH#35632) (#35634)
- align CI repair with merge required contexts (#35645)
- restore managed CLI in worker tool PATH (#35635)

## [3.39.70] - 2026-10-25

### Changed

- Refactor: extract headless worker output classification (#35633)

### Fixed

- exempt consolidation tasks from large-file gate (GH#35623) (#35625)
- resume guarded worktree capacity cleanup (#35621)
- block manual dispatch over preserved draft PR ownership (#35620)

## [3.39.69] - 2026-10-25

### Added

- bound coordinator checkpoint cleanup, add keepalive, default pruning (GH#35594) (#35601)

### Changed

- Documentation: document Playwriter selected-tab handoff order and stale-bundle pin
- Maintenance: sync GitHub issue refs to TODO.md (#35597)

### Fixed

- normalize PATH version in mcp-diagnose.sh to avoid false Playwriter mismatch (GH#35604) (#35606)
- require a publication reserve before queued ownership and time precreate sub-stages (GH#35602) (#35607)

## [3.39.68] - 2026-10-25

### Added

- Adapt Impeccable, Taste Skill and Fontjoy design guidance without tracking

### Changed

- Refactor: extract change-plan value and term-usage helpers

### Fixed

- preserve shell env-var references in output scrubber (GH#35586) (#35588)

## [3.39.67] - 2026-10-25

### Fixed

- fix pagespeed-helper.sh unbound account_name/command in all subcommands

## [3.39.66] - 2026-10-24

### Changed

- Refactor: adopt shared reader contract in LinkedIn, Meta and Notion readers
- Refactor: adopt shared reader contract in Reddit, Slack and YouTube readers
- Documentation: document host-binary runner capability probes (GH#35576) (#35577)

### Fixed

- fix Higgsfield helper tests without Playwright
- emit terminal dispatch lease on ready-handoff release (GH#35574) (#35575)
- shorten sandbox per-exec TMPDIR for Unix socket paths (#35572)
- recognize self-authored terminal blocker evidence (#35570)

## [3.39.65] - 2026-10-24

### Fixed

- reconcile reports quota-deferred GitHub release and retries deferred recoveries

## [3.39.64] - 2026-10-24

### Fixed

- update filelock to patched 4.2.1 (GH#35553) (#35557)

## [3.39.63] - 2026-10-24

### Changed

- Maintenance: recover reviewed filelock security update (GH#35547) (#35550)
- Maintenance: sync GitHub issue refs to TODO.md (#35554)
- Maintenance: mark t18767 complete (pr:#35541 completed:2026-10-23) (#35543)
- Maintenance: bump fast-uri (#35549)

### Fixed

- bound native desktop focus changes and add a terminal handoff contract
- raise root fast-uri override to 3.1.9 (#35556)
- reclaim leaked port allocations; stop per-port jq scans blocking worker prelaunch
- require positive shared terminal-blocker rearm evidence (#35542)

## [3.39.62] - 2026-10-24

### Changed

- Documentation: specify multi-host Tabby and tmux sessions

### Fixed

- make worker admission RAM-only (GH#35537)
- rerun orphaned in_progress jobs in completed runs (#35539)
- override zod to patched 4.6.6 (GH#35533) (#35534)

## [3.39.61] - 2026-10-23

### Changed

- Documentation: refresh hyprwhspr.md backends, install and model unload/reload from upstream

### Fixed

- adopt Playwriter 0.9.0 through the guarded aidevops integration
- fix Bash 3.2 nounset aborts in REST gh wrapper array expansions
- new-task batch refuses canonical, honours no-auto-dispatch, reports allocated IDs
- fix secret account list NameError

## [3.39.60] - 2026-10-23

### Added

- idle-gated archive of DBs held by idle OpenCode sessions

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#35505)
- Maintenance: mark t18763 complete (pr:#35497 completed:2026-10-23) (#35502)

### Fixed

- bound archives and support new epoch schema (GH#35509) (#35512)
- recover release lane ref-update races (GH#35507) (#35508)

## [3.39.59] - 2026-10-23

### Fixed

- serialize plugin validation under high host load (GH#35499) (#35504)
- reject unsignable requests and enable SEO browser routing (#35501)
- bound enrichment retries and seal managed worktrees
- t18762 split session retention — workers 7 days, interactive 90 days (GH#35492)

## [3.39.58] - 2026-10-23

### Added

- certificate transparency and CAA monitor (GH#35479) (#35481)
- session-attachments-helper.sh exports pasted OpenCode images on demand

### Changed

- Refactor: split GitHub API efficiency inputs and evidence modules
- Maintenance: sync GitHub issue refs to TODO.md (#35483)
- Refactor: separate session miner instruction extraction (GH#35376) (#35402)
- Refactor: share social reader response and fixture contract (GH#35385) (#35416)
- Refactor: split markdoc tag parsing and relay runner-shape checks (GH#35374) (#35395)
- Refactor: reduce frontier harness runner complexity
- Refactor: split jpegDimensions into bounded helpers (GH#35370)
- Refactor: extract webhook payload validation from pulse merge server (For #35365) (#35415)
- Refactor: separate Higgsfield routes and output metadata (GH#35389) (#35424)
- Refactor: extract task-coordinator storage layer (GH#35384) (#35421)
- Refactor: separate token report observability readers (#35422)
- Refactor: extract chart data validation and rendering (GH#35398)

### Fixed

- retire branch-cleanup transports and reclaim leaked ones (GH#35490) (#35491)
- share portable xattr inspection (GH#35458) (#35489)
- retry bounded SQLite registry contention
- classify premature model exits as their own failure family (GH#35486) (#35488)
- print working resume hints when session restore fails (GH#35477) (#35478)
- redeploy squash-merged worktree hotfix and plugin-only drift (#35474)
- restore Tabby tabs from cleanly closed WAL databases
- reconcile OpenCode shim after npm prefix drift (#35466)
- use Tabby Python for layout migration (GH#35455) (#35457)
- override toml to 5.0.1 in opencode-aidevops plugin (#35445)
- emit issue_metadata_unavailable marker for external-author gate metadata failures (GH#35401) (#35444)
- guard privacy defaults when HOME is unset (GH#35419) (#35436)
- release snapshot/provenance reads retry GitHub empty-body 500s within a configurable budget (GH#35434)
- copy OpenCode archive rows by column name (GH#35418) (#35433)

## [3.39.57] - 2026-10-22

### Changed

- Refactor: dedupe command policy wrapper option parsing (GH#35372) (#35394)
- Documentation: tighten worktree recovery contracts (GH#35367) (#35406)
- Refactor: split entity-extraction backends and frontmatter into lib modules (GH#35373) (#35393)
- Refactor: split OpenAI codex request and escalation text helpers (GH#35371) (#35396)
- Refactor: split GUI pulse insights, AI sessions surface, inventory configs (GH#35369) (#35392)

### Fixed

- resume stale-assignment draft checkpoints (GH#35363) (#35366)

## [3.39.56] - 2026-10-22

### Changed

- Documentation: add Pulse host rollout procedure and canary record (#35357)
- Maintenance: mark t18755 complete (pr:#35338 completed:2026-10-22) (#35340)
- Maintenance: sync GitHub issue refs to TODO.md (#35341)

### Fixed

- pass self login to trusted comment fetch in _tbr_check_entry (GH#35355) (#35356)
- reuse immutable integration recovery decisions (GH#35353) (#35354)
- bound refill-only lock hold and evaluate routines while the lock is busy (#35351)
- verify-issue-close-helper matches glob Files Scope entries (#35350)
- resolve OCI release sources with buildx (#35347)
- accept safe glob-only brief Files Scope (GH#35345) (#35348)
- bind unscoped ownership-loss diagnostics in checkpoint recovery

## [3.39.55] - 2026-10-22

### Added

- reclaim ignored artefacts in idle linked worktrees via aidevops cleanup artefacts

### Changed

- Documentation: tighten worktree recovery contracts (GH#35332) (#35333)
- CI: add PR secretlint gate sharing release preflight runtime (#35330)
- Maintenance: mark t18753 complete (pr:#35327 completed:2026-10-21) (#35324)

## [3.39.54] - 2026-10-21

### Added

- add read-only TLS fleet probes (GH#35279) (#35286)
- link advisory dismissal to allowlisted TLS checks (#35285)
- opt-in OpenCode session retention prune (GH#35274) (#35276)
- add eMudhra CA compromise advisory (GH#35271) (#35272)

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#35326)
- Maintenance: sync GitHub issue refs to TODO.md (#35309)
- Maintenance: add r-php-cve-watch 2-hourly PHP CVE patch watch routine
- Maintenance: add t18748 tls-trust parent with phases t18749-t18751

### Fixed

- split DB URL fixtures that block release secretlint preflight
- recover fully released checkpoint successors
- report unsupported recovery metadata (GH#35317) (#35320)
- adopt reviewed base image 6.0.1 (GH#35315) (#35319)
- recover stale pull refs with pinned head fetch (#35312)
- preserve planning task states and duplicate IDs (#35307)
- unify archives and automate verified recovery compaction
- bound and resume terminal blocker recovery intake (#35292)
- unify creation and rootless lifetime evidence (GH#35288)
- classify watchdog cap kills from current liveness (#35291)
- scrub DB URL userinfo and JSON name/value secret pairs (GH#35273) (#35275)
- align stale recovery lease trust with claim consensus (GH#35268) (#35270)

## [3.39.53] - 2026-10-21

### Added

- aidevops cleanup storage command and r922 storage hygiene routine

### Fixed

- secret get reports gopass/gpg read failures instead of 'Secret not found'
- make release lane finalize idempotent on already-terminal lane (GH#35263) (#35266)
- update certifi to 2026.10.19 (GH#35262) (#35264)
- repair regression report list and table formatting (#35261)
- use portable live launchd fixtures (GH#35253) (#35260)
- prune unmerged recovery cache roots after retention (#35258)

## [3.39.52] - 2026-10-20

### Added

- inventory large storage stores and deduplicate soft-limit advisories (#35246)
- prune superseded repo-layout migration DB backups (#35229)

### Changed

- Maintenance: promote OpenCode v1 pin to 1.19.3
- Maintenance: recover reviewed actions updates for GH#35216 (#35234)
- Maintenance: bump @fontsource/source-serif-4 from 5.3.0 to 5.3.1
- Maintenance: bump @types/bun from 1.4.2 to 1.4.3 (#35220)

### Fixed

- keep sustained-pressure escalation across small removals and report preparation failure detail
- read squash metadata through authorized PR transport (#35240)
- ignore shared wildcard footprint patterns in overlap check (GH#35237) (#35238)
- reap stale tui-capture snapshots and clean up on signals (GH#35223) (#35236)
- preserve descriptive runtime evidence (#35235)
- recover Source Sans 3 update and trust policy (#35232)

## [3.39.51] - 2026-10-20

### Changed

- Maintenance: bump vite from 8.3.3 to 8.3.4 (#35217)

## [3.39.50] - 2026-10-20

### Changed

- Maintenance: promote OpenCode V2 pin to 2.1.0

### Fixed

- skip missing single-owner routine adapters (GH#35197) (#35199)
- preserve inner GitHub read replay failures (#35195)
- replay verbatim user input and images after compaction
- guard images in OpenCode 1.x messages.transform shape (GH#35188) (#35191)
- retain merge head read failure evidence (#35192)
- reject bounded single-issue worker dispatch (GH#35184) (#35190)
- preserve merge read output replay failures (#35183)
- include package tests in finding scope (GH#35175) (#35177)
- fix empty checkpoint attempt TSV parsing
- make verified review handoff idempotent (GH#35169) (#35171)

## [3.39.49] - 2026-10-20

### Fixed

- fix OpenCode v2 headless log level and canary agent
- fix portable permission assertions in recovery tests

## [3.39.48] - 2026-10-20

### Changed

- Documentation: tighten worktree recovery contracts (GH#35155) (#35156)

### Fixed

- fix OpenCode 2 gpt_image_generate OAuth account wiring

## [3.39.47] - 2026-10-19

### Added

- read-wide write-narrow filesystem boundary for headless workers (#35141)
- redirect temp-dir external write permission requests to AIDEVOPS_TEMP_DIR (GH#35128) (#35138)
- repoint dependants of superseded issues to successor (GH#35130) (#35140)

### Changed

- Maintenance: trust pip:aiohttp and bump to 3.14.4 (#35135)

### Fixed

- preserve recreated staged deletions during dirty cleanup
- patch aiohttp vulnerability (GH#35131)

## [3.39.46] - 2026-10-19

### Added

- evidence-based security audit findings (Phase 1)
- preserve readiness records in compact archives
- preserve worktree Git administration (#35114)
- hostinger-helper cron list/create/delete/output via hPanel API (GH#35094) (#35098)
- add tailscale-client-qa-helper.sh (t18734)
- preserve ignored files in compact archives

### Changed

- Refactor: split fast-fail counter out of headless-runtime-failure.sh (GH#35101) (#35104)
- Maintenance: sync GitHub issue refs to TODO.md (#35085)
- Maintenance: sync GitHub issue refs to TODO.md (#35072)
- Maintenance: sync GitHub issue refs to TODO.md (#35070)
- Maintenance: sync GitHub issue refs to TODO.md (#35063)
- Maintenance: mark t18730 complete (pr:#35061 completed:2026-10-18) (#35056)
- Documentation: put languages chart on its own line in README badge row
- Maintenance: sync GitHub issue refs to TODO.md (#35055)

### Fixed

- exclude commented TODO examples from session-distill active task count
- scope resumed worker signature metrics to attempt start (#35113)
- add verified no-code triage check to verify-issue-close-helper (GH#35105) (#35106)
- guard reusable permission increases and refresh workflow help
- re-arm first-observation target_code_blocker holds (GH#35095) (#35097)
- honour own-login runner_capability_unmet observations whatever their association (#35093)
- release evidence rejects manifests with a binary file:// icon
- bound sensitive temp retention and clean runtime sidecars (#35084)
- skip Star History with warning when SYNC_PAT is unset (#35080)
- repos opt out with badges:false; never sync upstream mirrors
- fix rootless recovery guidance and documentation
- report GitHub quota exhaustion in release lane (GH#35074) (#35075)
- SHA-pin new metrics callers (GH#35068) (#35073)
- planning-publisher refuses TODO publications that revert parent task lines (GH#35062) (#35067)
- restore migration fixture and report silent failures (#35069)
- qlty-cli.sh runs locally without credentials and in linked worktrees
- make release snapshot migration test host-independent
- derive owned repos from repos.json maintainer, not hard-coded orgs (t18723) (#35053)
- isolate worktree bootstrap snapshot fixtures (#35054)
- cool down worker-reported runner capability gaps (#35042)

## [3.39.45] - 2026-10-18

### Added

- per-repository cost budget override for the cost circuit breaker
- worktree-safe sync and weekly drift remediation (#35036)

### Changed

- Documentation: define accessible form placeholder defaults (GH#35044) (#35046)
- Maintenance: mark t18720 complete (pr:#35021 completed:2026-10-18) (#35028)
- Maintenance: add t18723 badge owned-org detection; t18720 → done

### Fixed

- stop reassign_self/stampless-release churn on stale origin:interactive issues (GH#35035) (#35040)
- create type:maintenance label before filing Cloudron package findings (#35041)

## [3.39.44] - 2026-10-18

### Added

- add opt-in Cloudron catalog publication workflow
- Add Linkup web search API docs and AI web search API comparison

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#35030)
- Maintenance: mark t18718 complete (pr:#35015 completed:2026-10-18) (#35017)
- Maintenance: sync GitHub issue refs to TODO.md (#35018)
- Maintenance: mark t18719 complete (pr:#35016 completed:2026-10-18) (#35009)
- Maintenance: sync GitHub issue refs to TODO.md (#35010)
- CI: annotate linked-issue-check pull_request_target (#35006)
- Maintenance: mark t18716 complete (pr:#34990 completed:2026-10-18) (#34995)
- Maintenance: sync GitHub issue refs to TODO.md (#34994)
- Maintenance: mark t18713 complete (pr:#34962 completed:2026-10-18) (#34966)
- Documentation: explain Qlty SARIF regression diagnosis (GH#34963) (#34964)
- Maintenance: sync GitHub issue refs to TODO.md (#34967)

### Fixed

- fix badge drift detector and skip managed refresh callers for Actions badge
- task-id-normalize ignores HTML-commented examples; normalizes ranges as a unit
- enforce README badge layout and require helper-managed blocks in /readme
- explain unregistered repositories (#35001)
- verify Cloudron manifest file references at source commit (#35002)
- preserve passphrase-less headless signing in SSH audits (#34991)
- classify MCP credential-file references (#34980)
- use scoped TODO union merge driver (#34962)
- coolify-helper hyphenated server keys via jq --arg (GH#34957) (#34959)

## [3.39.43] - 2026-10-18

### Fixed

- t18715 coolify-helper generate-ssh-configs writes private ~/.ssh/coolify_config instead of /tmp

## [3.39.42] - 2026-10-18

### Changed

- Maintenance: mark t18710 complete (pr:#34936 completed:2026-10-17) (#34938)
- Tests: repair test-issue-reconcile.sh fixtures for fail-closed guards (#34941)
- Maintenance: sync GitHub issue refs to TODO.md (#34940)

### Fixed

- treat todo/ JSON data files as low runtime risk (#34946)
- weight stale-blocked sweep by remaining backlog
- checkout-free biome baseline and confirmed-idle worktree age
- rotate normalize passes so stage timeouts stop starving stale-claim recovery
- GH#34931 confirm merged worker handoff for closed issues (#34932)

## [3.39.41] - 2026-10-17

### Added

- GH#34929 audit legacy and project env credentials
- detect credential hygiene failures and offer safe fixes (#34923)

### Changed

- Documentation: GH#34924 clarify ours and theirs during rebase (#34927)

## [3.39.40] - 2026-10-17

### Changed

- Maintenance: mark t18707 complete (pr:#34895 completed:2026-10-17) (#34898)

### Fixed

- GH#34922 stop false 'consensus claim lost' on freshly created issues (#34925)
- GH#34917: keep API keys out of argv in validate-mcp-integrations connectivity tests
- replace dead legacy bash -c/-lc mirror-sync LaunchAgent in setup_mirror_sync (#34914)

## [3.39.39] - 2026-10-17

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#34902)

### Fixed

- env-only helpers fall back to gopass via shared secret resolver
- pulse-routines launchd liveness checks only the command's first word (GH#34909) (#34911)
- block merge that would close parent-task issue with open sub-issues (GH#34904) (#34908)
- hand manual dispatch claim lease to its worker so remote stale recovery sees the ready lease (#34903)
- avoid duplicate core routine dispatch; dead platform jobs fall back to Pulse (GH#34888) (#34900)
- run stale-blocked sweep before partial-continuation revisit
- accept Markdown-escaped cron in routine schedules and log unevaluable schedules (GH#34863) (#34887)
- line-anchor issue_body_has_defer_marker via shared operational-hold classifier (GH#34885) (#34886)
- verify compact archive retention and restore safety
- explain legacy issue-first policy refresh
- recover lockless running routines and finalize on runner signals (GH#34877) (#34878)

## [3.39.38] - 2026-10-17

### Added

- WordPress change plans with dry run, backup, read-back and restore
- browser-qa screenshot colour-scheme, scroll-to, measurement and label options
- flag source of SCRIPT_DIR before assignment in shell-init-pattern-check (#34836)

### Changed

- Maintenance: mark t18706 complete (pr:#34865 completed:2026-10-17) (#34866)
- Maintenance: sync GitHub issue refs to TODO.md (#34868)
- Documentation: document dynamic-scope fixture shadowing (#34859)

### Fixed

- preserve caller runner without registry override (#34874)
- detach agent routines and recover dead runners (#34869)
- strip BSD wc padding in consolidation call-budget test
- make tenant secret migration resolvable and plaintext pruning safe (#34855)
- project truthful blocked-exit state and re-arm first-observation holds on revision
- clearer reason for unquoted braces in command policy parser (#34850)
- address timeout setter quality findings (#34847)
- bind Pulse cleanup to rootless descendant lifetime
- reconcile already-merged release-provenance PR in full-loop merge (#34842)
- escape angle-bracket tokens in generated CHANGELOG entries (#34841)
- read Coolify add-context token from a named secret, not argv (#34840)

## [3.39.37] - 2026-10-16

### Added

- add fleet health check (#34816)
- snapshot, action-status, metrics, server-net and HCLOUD_TOKEN_<PROJECT> support (#34814)
- cloudron-package-monitor follows commit-pinned upstreams (GH#34805) (#34807)

### Changed

- Documentation: split runner runbook into sub-docs (GH#34822) (#34823)

### Fixed

- make secret set write the active tenant and keep tenant-loader reads consistent
- fix SCRIPT_DIR ordering in 5 helpers and add Coolify credential-registry discovery
- walk PR closing-keyword args without array indexing for zsh nounset (#34831)
- fix verified handoff audit provenance for relative helper paths
- add bounded coordinator inventory HTTP diagnostics
- defer coordinator restore on invalid JSON with phase diagnostics (#34825)
- record real receipt-lock holder PID and name holder on timeout (GH#34808) (#34818)
- diagnose DinD registry mirrors (GH#34812) (#34815)
- bound receipt reconciliation lock time (GH#34803) (#34804)

## [3.39.36] - 2026-10-16

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#34798)

### Fixed

- record qlty out-of-credits skip in PR body on merge

## [3.39.35] - 2026-10-16

### Changed

- Maintenance: bump mcp (#34781)

### Fixed

- normalize scalar MCP timeout so V2 does not disable the plugin
- provision all intake labels and preserve gh errors (#34788)
- exempt non-runtime dependency drift (GH#34782) (#34784)

## [3.39.34] - 2026-10-15

### Fixed

- verify runtime-owned blocked exits (#34776)

## [3.39.33] - 2026-10-15

### Changed

- Tests: configure test signer in version-manager aggregate-recovery suite (#34772)
- Maintenance: sync GitHub issue refs to TODO.md (#34760)

### Fixed

- reinstate untracked files after sync; allow untracked-only fast-forward
- discard failed signing-key API output

## [3.39.32] - 2026-10-15

### Added

- add isolated OpenCode TUI capture config for GH#34712 (#34716)
- add Prompts sidebar timeline navigation

### Changed

- Maintenance: bump secretlint from 13.0.6 to 13.0.7
- Documentation: correct Hostinger per-version PHP audit notes (GH#34727) (#34728)
- Maintenance: mark t18701 complete (pr:#34742 completed:2026-10-15) (#34751)
- Maintenance: bump plugin-react to 6.1.2 (#34738)
- Maintenance: mark t18700 complete (pr:#34741 completed:2026-10-15) (#34748)
- Maintenance: mark t18697 complete (pr:#34733 completed:2026-10-15) (#34745)
- Maintenance: update secretlint preset to 13.0.7 (#34744)
- Maintenance: mark t18695 complete (pr:#34726 completed:2026-10-15) (#34734)
- Maintenance: mark t18694 complete (pr:#34714 completed:2026-10-14) (#34724)
- Documentation: correct image-library upload reachability notes (#34725)
- Maintenance: bump vite from 8.3.1 to 8.3.3 (#34706)
- Maintenance: adopt reviewed actions updates for GH#34693 (#34699)
- Documentation: audit image-library upload reachability (#34691)

### Fixed

- fail closed on standalone browser Task transport
- preserve encoded OpenCode V2 pooled request bodies
- keep bot authors out of collaborator permission API
- continue runner_capability_unmet drafts on a capable runner
- explain successor aggregation refusals
- replace stale PR-less provenance branches (#34757)
- stage protected release tag in a GitHub-accepted commit envelope
- update Hono and support system Bash on NixOS for GH#34698 (#34740)
- make subagent index sorting locale-independent (#34708)
- scan pushed commit ranges in gh wrapper guard (#34692)

## [3.39.31] - 2026-10-14

### Changed

- Documentation: add Hostinger read-only audit notes (#34595)

### Fixed

- closed-issue hold re-comments every cycle under App read auth
- preserve maintenance and worker lifecycle contracts
- read exact-head manifest through PR commits (#34597)
- refresh pulse benign-ledger cleanup guardrail (GH#34591) (#34593)

## [3.39.30] - 2026-10-14

### Fixed

- exclude persistent monitoring issues from objective ledger and stream large evidence

## [3.39.29] - 2026-10-14

### Fixed

- narrow prompt-guard 'new task' instruction_override match
- preserve late edits during closed-issue cleanup (#34584)

## [3.39.28] - 2026-10-14

### Added

- add explicit repository auth routes and migration

### Changed

- Maintenance: promote OpenCode V2 pin to 2.0.28
- Maintenance: promote OpenCode v1 pin to 1.19.0 (GH#34542)

### Fixed

- idempotent worktree cleanup archives and duplicate stash dedupe
- metadata-only Codex request-compression diagnostics
- report approval command despite maintainer check failure (#34570)
- detached worker logs use managed temp root, not host /tmp
- match check-runs/status query strings in NMR approval gh stub (GH#34563) (#34565)
- refuse unanchored issue-lock approvals
- record HTTP status for gh write errors and share update-branch conflict cooldown (GH#34560)
- post triage comments before idempotent advisory labels (#34559)
- surface invalid per-repo GitHub App auth config instead of silent empty candidates (#34555)
- make source-access V3 manifest fixture umask-independent (#34553)

## [3.39.27] - 2026-10-13

### Added

- add repository-scoped GitHub App reads

### Changed

- Maintenance: mark t18687 complete (pr:#34530 completed:2026-10-13) (#34529)
- Maintenance: mark t18685 complete (pr:#34525 completed:2026-10-13) (#34523)
- Maintenance: mark t18683 complete (pr:#34519 completed:2026-10-12) (#34520)

### Fixed

- xAI Grok compaction targets 190K, below the 200K price band
- route unscoped reads to existing auth; App reads for all Pulse entrypoints
- separate registry queries and preserve unknown ownership
- add unprivileged NixOS process evidence
- terminate repair routes for closed issues (#34532)
- bound preflight prefetch phases (GH#34527) (#34530)
- cool down unchanged draft checkpoints (GH#34526) (#34528)
- bound GH#34000 supervisor deferral on permanently degraded prefetch
- stop dependency sweeps starving large blocked backlogs
- stub live ownership fence state in worker detection (#34519)
- verify pinned-blob triage measurements (GH#34514) (#34518)

## [3.39.26] - 2026-10-13

### Fixed

- preserve merged receipt session cost baselines (GH#34510) (#34512)
- read missing site registry from inventory (GH#34508) (#34509)
- stop unchanged merged-partial redispatch loops (#34507)

## [3.39.25] - 2026-10-12

### Added

- add fast-forward-local route for local_only canonical repos (GH#34485) (#34487)

### Changed

- Refactor: extract claim task issue and allocation phases (GH#34492) (#34494)
- Refactor: reduce complexity scan sweep and ratchet function lengths
- Maintenance: add protected metrics downstream rollout brief
- Maintenance: mark t18679 complete (pr:#34481 completed:2026-10-12) (#34482)

### Fixed

- keep gh audit anomaly alerts out of the worker dispatch queue
- local_only worktree cleanup uses local ancestry proof and explicit guard reasons (GH#34488) (#34490)

## [3.39.24] - 2026-10-12

### Changed

- Maintenance: mark t18681 complete (pr:#34478 completed:2026-10-12) (#34476)

### Fixed

- publish protected repository metrics through one deterministic PR
- short-circuit GitHub write subcommand help (GH#34462) (#34483)
- run each cleanup scope only at its owner's return (#34481)

## [3.39.23] - 2026-10-12

### Changed

- Maintenance: mark t18678 complete (pr:#34472 completed:2026-10-12) (#34464)
- Maintenance: mark t18677 complete (pr:#34461 completed:2026-10-12) (#34454)
- Maintenance: add t18676 t18677 bash32-sigpipe and planning-push fixes

### Fixed

- define the cleanup-receipt failure helper at file scope
- stop counting the async post-dispatch housekeeping run as a Pulse cycle
- bind merge-gate closing references to their own repository (GH#34466) (#34473)
- report reason and recovery when cleanup handoff receipt fails (GH#34468) (#34471)
- keep process-lifetime EXIT cleanup off the shared RETURN-trap cleanup stack
- isolate PR metadata and bookkeeping from upstream changes (#34467)
- hold non-worker-ready briefs in planning publication instead of failing Issue Sync (#34463)
- keep SIGPIPE ignored after a closed consumer so bash 3.2 PID emitters exit 0 (#34458)
- skip only repo-verify on the dependency-free planning publication push

## [3.39.22] - 2026-10-12

### Changed

- Maintenance: mark t18583 complete (pr:#34448 completed:2026-10-11) (#34449)

### Fixed

- stop setup reconciliation killing in-flight Pulse cycles on every deploy
- defer candidate stages below the ceremony floor (#34451)
- treat unconfigured required status checks as verified no-required in merge fallback (#34444)
- honour core.hooksPath in hook installers and let pre-push managers coexist (GH#34411) (#34443)

## [3.39.21] - 2026-10-11

### Changed

- Maintenance: mark t18674 complete (pr:#34423 completed:2026-10-11) (#34431)
- Tests: make min-concurrency suite independent of host CPU load (#34436)
- Maintenance: mark t18673 complete (pr:#34404 completed:2026-10-11) (#34407)

### Fixed

- scan private origin/main tree instead of git-pulling guarded canonical checkout (#34442)
- revisit expired merged-partial continuation leases (#34440)
- unblock dependency-free release pushes and reconcile-required lanes
- configurable secret-check timeout, default 15s (GH#34427) (#34435)
- stop every worker launch scanning the whole temp root with du before model selection

## [3.39.20] - 2026-10-11

### Added

- one-time reset of raised OpenCode compaction targets to 240K

### Changed

- Tests: update override-flags audit assertions for modularised bypass sites (#34417)

### Fixed

- detect a missing native GitHub CLI behind the aidevops gh shim
- zstd-compress Codex backend request bodies to avoid HTTP 503 above 1 MiB
- normalize home-prefixed GitHub body files (GH#34406) (#34410)
- install pre-push guards in the effective core.hooksPath

## [3.39.19] - 2026-10-11

### Changed

- Maintenance: replace private client names with neutral placeholders
- Maintenance: mark t18672 complete (pr:#34394 completed:2026-10-11) (#34398)

### Fixed

- read the exact PR when the prefetch snapshot is stale so worker draft-checkpoint dispatch hints work
- serialize concurrent repository registry writes (#34396)

## [3.39.18] - 2026-10-11

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#34392)

### Fixed

- stop the fix-the-fixer log watcher deadlocking workers before model invocation

## [3.39.17] - 2026-10-11

### Changed

- Maintenance: mark t18670 complete (pr:#34386 completed:2026-10-11) (#34382)

### Fixed

- stop re-filing the .aidevops.json migration issue from a stale local index and an unmatched duplicate search

## [3.39.16] - 2026-10-11

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#34384)

### Fixed

- an open PR with over 100 changed files must not make the open-siblings lookup permanently uncertain

## [3.39.15] - 2026-10-11

### Changed

- Maintenance: mark t18668 complete (pr:#34374 completed:2026-10-11) (#34375)

### Fixed

- stop footprint extraction turning EDIT/NEW prose and template placeholders into shared file claims
- status never counts auth-error accounts as available

## [3.39.14] - 2026-10-11

### Changed

- Maintenance: mark t18667 complete (pr:#34371 completed:2026-10-11) (#34369)

### Fixed

- restore footprint defer suppression for bodiless candidate snapshots

## [3.39.13] - 2026-10-11

### Changed

- Maintenance: mark t18665 complete (pr:#34365 completed:2026-10-11) (#34366)

### Fixed

- reserve the post-label refill's real dispatch admission budget
- log secret-gate fetch skips and isolate silent-dispatch tests (#34368)

## [3.39.12] - 2026-10-11

### Changed

- Documentation: record GH#34361 worker exit audit investigation (#34362)
- Maintenance: mark t18664 complete (pr:#34358 completed:2026-10-11) (#34359)

### Fixed

- rotate dispatch attempts past repeatedly blocked head candidates

## [3.39.11] - 2026-10-11

### Changed

- Maintenance: mark t18663 complete (pr:#34354 completed:2026-10-11) (#34355)

### Fixed

- stop Pulse-run auto-updates rolling back every verified release

## [3.39.10] - 2026-10-11

### Changed

- Maintenance: mark t18662 complete (pr:#34351 completed:2026-10-11) (#34345)

### Fixed

- stop stale-blocked sweep and dep-graph refresh starving repos with real backlogs

## [3.39.9] - 2026-10-11

### Fixed

- reset cost budget before meta recovery releases dispatch (#34350)
- release dependency-ready issues held only by brief terminal-blocker text

## [3.39.8] - 2026-10-11

### Changed

- Maintenance: mark t18660 complete (pr:#34339 completed:2026-10-11) (#34336)

### Fixed

- keep dependants blocked while a superseded blocker's successor is open

## [3.39.7] - 2026-10-11

### Fixed

- bound explicit For/Ref targets to the declaration clause
- expose dispatch and repo-cap outcomes (#34334)

## [3.39.6] - 2026-10-11

### Changed

- Tests: tolerate host load in bounded-operation restoration (#34333)
- Maintenance: mark t18656 complete (pr:#34325 completed:2026-10-11) (#34327)

### Fixed

- recover first-wave capacity lost to timed-out sentinel stages and single-repo first waves

## [3.39.5] - 2026-10-11

### Fixed

- preserve delegated exit status in --command router

## [3.39.4] - 2026-10-11

### Changed

- Tests: run full-loop completion-evidence suite in CI, skip PyYAML section locally (#34322)

### Fixed

- throttle bounded-operation escaped-process marker scan to decision points
- update stale origin-label literals in gh write timeout coverage test (GH#34318) (#34321)

## [3.39.3] - 2026-10-11

### Changed

- Maintenance: mark t18629 complete (pr:#34307 completed:2026-10-11) (#34310)

### Fixed

- return merged non-closing worker partials to the dispatch queue
- follow shared CAS fetch stdout isolation (#34316)

## [3.39.2] - 2026-10-11

### Added

- owner labels, worktree teardown and report-only reaping for disposable Docker resources (#34298)

### Changed

- Documentation: keep Qlty on organisation repos and skip its out-of-minutes check

### Fixed

- privacy-guard pre-push reports unfetched remote tip
- exempt non-required provider no-run checks from worker first-pass contract
- bound and resume label maintenance (GH#34302) (#34306)
- resume reconcile single pass from a cursor after budget abort or stage timeout (GH#34299)
- resolve headless prompt defaults from agents root for deployed bundles (GH#34296)
- defer parent-close near reconcile budget (GH#34289) (#34292)
- resume interrupted async housekeeping and reconcile before blocker catch-up (#34291)

## [3.39.1] - 2026-10-10

### Changed

- Maintenance: mark t18648 complete (pr:#34284 completed:2026-10-10) (#34283)
- Maintenance: mark t18647 complete (pr:#34275 completed:2026-10-10) (#34272)
- Documentation: self-hosted runners guide covers CI_RUNNER and Free-plan org variables
- Maintenance: sync GitHub issue refs to TODO.md (#34274)
- Maintenance: mark t18633 complete (pr:#34154 completed:2026-10-10) (#34262)

### Fixed

- detect listeners when lsof is incomplete
- skip loc-badge.yml install when a metrics caller exists (#34279)
- classify verified repository transfer drift as a pre-claim dispatch prerequisite
- tolerate legacy planning metadata
- route OpenCode hardcoded commands per execution model instead of defaulting to subtask (#34270)
- ignore commented uses: lines when reading and rewriting caller refs
- judge skip-if-fresh by generated_at, not file mtime
- recognise blocked-by:GH#NNN labels so closed blockers unblock issues
- disable custom tools without real schemas (#34154)
- normalize affected-host reproduction blockers (GH#34259) (#34260)

## [3.39.0] - 2026-10-10

### Added

- add github-runner-org-helper and org/App/JIT runbook (GH#34235) (#34236)

### Changed

- Tests: guard cost accounting for repeated partial closeouts (#34254)
- Maintenance: sync GitHub issue refs to TODO.md (#34245)
- Maintenance: sync GitHub issue refs to TODO.md (#34244)
- Documentation: release troubleshooting row for no-tag reconcile-required lane (GH#34239) (#34241)

### Fixed

- classify Homebrew-owned OpenCode under the brew release channel
- run deferred prompt jobs as standalone prompts
- normalize source_access_blocked and route circuit meta fixes to framework source (#34243)
- explain record-published/included-release failures (GH#34240) (#34242)

## [3.38.46] - 2026-10-10

### Added

- seed draft PRs carry companion files to workers without a default-branch merge
- issue-first dispatch — issues lead, TODO/brief are background backups
- register research-only, specialist-advisor and domain subagents on OpenCode V2 (#34229)
- lint headless pulse prompts against command policy (#34220)

### Changed

- Maintenance: sync ref:GH#34233 to TODO.md (#34231)

### Fixed

- GH#34224 provision node_modules for the exact contract interactive worktree add registered (#34230)
- register OpenCode V2 on-demand MCP activation agents
- GH#34199 truthful JavaScript verification-tool readiness at worktree admission
- skip non-identifier gopass entries during secret run (#34222)

## [3.38.45] - 2026-10-10

### Added

- generate quality sweep briefs by area

### Changed

- Maintenance: mark t18640 complete (pr:#34206 completed:2026-10-09) (#34212)

### Fixed

- provision do-not-close label before sweep comments recommend it
- make /pulse and /pulse-sweep commands OpenCode-policy compatible
- validate API URL scheme before urlopen in codacy_standard.py (GH#34183) (#34214)

## [3.38.44] - 2026-10-10

### Added

- add SEO Utils MCP support via on-demand @seo-utils
- delete job-less, log-less ghost queued runs (GH#34001) (#34192)
- gate non-closing For/Ref worker PR auto-merge (#34194)

### Changed

- Maintenance: mark t18607 complete (pr:#34207 completed:2026-10-09) (#34211)
- Documentation: add Google Cloud operations guide (GH#34204) (#34209)
- Maintenance: sync ref:GH#34205 to TODO.md (#34202)

### Fixed

- launch enrichment in a dispatcher-owned worktree (GH#33877) (#34207)
- bound replay and review monitoring job hangs (#34188)
- normalize TODO sync SSH remotes and skip contributor repos (#34198)
- keep the deterministic pipeline running when preflight prefetch times out (GH#34000) (#34201)
- report cause of cleanup-receipt RECONCILIATION_FAILED (GH#34002) (#34190)

## [3.38.43] - 2026-10-09

### Changed

- Maintenance: repair 9 stale publication:pending tasks (GH#34149 repair path)
- Maintenance: mark t18636 complete (pr:#34176 completed:2026-10-09) (#34177)

### Fixed

- require new Worker Guidance heading for enrichment success (t18609) (#34189)
- resolve aidevops-managed OpenCode shims before choosing upgrade package manager
- resolve project .venv for inferred Python verify commands
- flag enrichment_needed on first worker-side failure (t18608) (#34191)
- allow exact read-only Git version queries (#34184)
- restore test-pulse-routines-selector Case 9/11 after detached script routines
- make test-smoke-help.sh robust under set -e (GH#34166) (#34174)
- surface Git rejection reason on protected-main tag push failure (#34173)
- silence missing routines registry noise for repos without routines

## [3.38.42] - 2026-10-09

### Added

- migrate Codacy local analysis to Codacy Analysis CLI

### Changed

- Maintenance: mark t18634 complete (pr:#34165 completed:2026-10-09) (#34161)

### Fixed

- force merge commit for protected release PRs
- emit bare blocked-by TODO dependencies (GH#34152) (#34156)

## [3.38.41] - 2026-10-09

### Changed

- Maintenance: add t18631 t18632 t18633 gh34125 phases 2-3 and tool-schema fallback
- Maintenance: sync GitHub issue refs to TODO.md (#34144)
- Documentation: record GH#34135 audit handoff investigation (#34136)
- Maintenance: mark t18628 complete (pr:#34093 completed:2026-10-09) (#34132)
- Maintenance: sync GitHub issue refs to TODO.md (#34134)
- Refactor: replace 20 _aidevops_path_prefix blocks with a runtime-env.sh daemon PATH profile

### Fixed

- repair stale publication:pending issues
- explain silent turns and preserve safe continuation after security blockers
- GH#34125 Phase 1 — enforce operator-bound local-only egress gate (GH#34140)
- stop 2h kills of OpenCode desktop and aidevops OpenCode server on macOS

## [3.38.40] - 2026-10-09

### Fixed

- restore setup_safety_hooks and remove silent setup stubs

## [3.38.39] - 2026-10-09

### Fixed

- keep continuation guard steering out of visible end-of-turn text
- migrate generated Playwright entries behind launcher (#34124)

## [3.38.38] - 2026-10-09

### Changed

- Documentation: distinguish Cloudron host-wide OOM and correct version lookup (#34104)

### Fixed

- confine Playwright and Playwriter MCP launch cwd outside project checkouts
- report deployed version after verified update
- continue For #N orphan-recovery checkpoint drafts instead of a permanent dispatch hold
- safely store multiline secrets from files and stdin (#34117)
- classify missing worker tooling as runner_capability_unmet and surface terminal blockers in diagnostics
- fix Python 3.9 PEP 604 annotation import failures and add compat gate
- align staging invariant fixtures with runtime bundle deploy (#34109)
- align headless merge issue scope fixture (#34108)

## [3.38.37] - 2026-10-09

### Fixed

- runtime bundles link custom/draft to stable user state so absolute package links survive promotion
- sync-workflows --force-ref bumps lagging CURRENT/CALLER pins; check-workflows reports pin lag
- repo-verify classifies missing npm lint tooling/plugins separately from source lint failures
- prospective merge falls back to pinned head SHA when refs/pull/N/head is absent

## [3.38.36] - 2026-10-08

### Added

- add link-building playbook with competitor backlink-gap outreach

### Changed

- Documentation: qlty credit limits cover organisation repos too
- Maintenance: mark t18626 complete (pr:#34076 completed:2026-10-08) (#34080)
- Documentation: skip qlty checks that fail for lack of credits on private repos
- Maintenance: mark t18627 complete (pr:#34061 completed:2026-10-08) (#34066)

### Fixed

- reject detaching dispatch launchers in bounded operations and report post-exit descendant termination
- enforce trusted PR-only completion contract before headless merges
- distinguish elapsed-cap kills of active workers from proven stalls
- watchdog uses trusted provider classifier and persists actual kill reason
- /release falls back to repo release docs when version-manager.sh is absent (GH#34078) (#34082)
- update base image policy with safe transition (GH#34064) (#34077)
- associate non-closing worker issue references
- preserve post-label refill admission budget (GH#33944) (#34075)
- tolerate missing opposite dispatch label (#34074)
- audit pinned Docker sources for withdrawal (GH#34063) (#34072)
- preserve sanitized cause codes for prelaunch lock and lease aborts (#34069)
- skip Dockerfile FROM flags in preflight-release (GH#34054) (#34062)
- make plugin subagent index test pass on Linux (#34065)
- bound and resume dependency graph status refresh (#34056)
- repair plugin creation after quality init (GH#34045) (#34050)

## [3.38.35] - 2026-10-08

### Fixed

- load GitHub cooldown reset in detached routine runners

## [3.38.34] - 2026-10-08

### Added

- measure held navigation transitions (#34017)

### Changed

- Maintenance: mark t18622 complete (pr:#34025 completed:2026-10-08) (#34032)
- Maintenance: sync GitHub issue refs to TODO.md (#34029)
- Maintenance: make t18622/t18623 briefs worker-ready
- Maintenance: add t18622 routine lock leak, t18623 cloudron monitor opt-out
- Documentation: update Outscraper API guidance (#34015)

### Fixed

- batch pre-push privacy scans with custom inventories (GH#34035) (#34038)
- ensure publication:pending label exists before claim-task-id allocates (GH#34033) (#34034)
- release and reclaim detached routine runner locks (#34025)
- classify Qlty out-of-minutes commit statuses in the Actions-unavailable merge gate
- classify Qlty quota outages and name blocking checks (#34023)
- emit canonical Files Scope in package monitor issues
- honour package monitor opt-outs (#34024)
- make forked descendant timeout test deterministic

## [3.38.33] - 2026-10-08

### Fixed

- distinguish unregistered-repo dispatch refusals and provision derived status labels

## [3.38.32] - 2026-10-08

### Added

- add headless OpenCode TUI capture (GH#33978) (#33994)

### Changed

- Maintenance: mark t18614 complete (pr:#33994 completed:2026-10-08) (#33991)

### Fixed

- refuse checkpoint approval templates that dispatch-approved would reject
- isolate detached headless workers in a systemd user scope
- shorten footprint reservation critical section
- stub runner capability gate in dispatch tests (GH#33985) (#33995)
- clarify planning publication brief diagnostics (GH#33981) (#33992)
- keep planning-only issues dispatchable (#33990)

## [3.38.31] - 2026-10-08

### Added

- add diff-scoped pipe early-exit gate and style rule (t18611) (#33973)

### Fixed

- direct pending full-loop finalization to complete (GH#33960) (#33988)

## [3.38.30] - 2026-10-08

### Changed

- Maintenance: add t18615 t18616 planning-publication friction fixes
- Maintenance: mark t18613 complete (pr:#33977 completed:2026-10-07) (#33972)
- Refactor: split full-loop lifecycle state library (#33971)

### Fixed

- count logical opus workers, not processes, in opus concurrency cap
- list tenant-backed credential names safely (#33962)

## [3.38.29] - 2026-10-07

### Changed

- Maintenance: sync GitHub issue refs to TODO.md (#33728)

### Fixed

- stop enrich re-blocking closed dependants; resumable bounded stale sweep

## [3.38.28] - 2026-10-07

### Added

- defer quota-limited release postflight and reconcile exact tag (#33951)

### Changed

- Documentation: verify deployed helpers by absolute path (GH#33952) (#33954)

### Fixed

- auto-merge verified pulse TODO handoff PRs
- validate PR titles before full-loop publication (#33953)

## [3.38.27] - 2026-10-07

### Fixed

- transcription-helper helper-owned venv and side-effect-free subcommand --help (+GH#33936)
- skip consolidation for permission-boundary breakers and worker checkpoints (#33942)
- preserve configured toolchain PATH precedence
- fix full-loop regression test drift

## [3.38.26] - 2026-10-07

### Changed

- Documentation: clarify Playwright screenshot artifact handoff

### Fixed

- What next close readiness names owners for held objective phases
- surface lane API failures and defer safe 5xx errors
- bound stale dependency reconciliation before dispatch
- project status:blocked for native blockedBy in publication reconcile (GH#33921) (#33923)

## [3.38.25] - 2026-10-07

### Changed

- Tests: allow secret requirement names in manual-dispatch capability diagnostics (#33922)
- Maintenance: mark t18610 complete (pr:#33906 completed:2026-10-07) (#33909)

### Fixed

- route prospective merge HTTPS fetch through gh credential helper
- make manual worker dispatches visible to status
- distinguish incomplete queue scans from GitHub failures

## [3.38.24] - 2026-10-07

### Added

- GH#33902: code-native motion design route and motion QA for the Video agent
- cancel stale queued Actions runs (#33874)

### Changed

- Refactor: split full-loop-helper-merge.sh into authority, prospective and cleanup sub-libraries
- Refactor: split pulse-merge-process.sh backlog helpers into pulse-merge-backlog.sh
- Refactor: simplify OAuth relay internals
- Tests: restore checkpoint cost circuit integration fixtures
- Maintenance: mark t18606 complete (pr:#33868 completed:2026-10-07)

### Fixed

- fix pipefail false negatives from piped grep -q in brief readiness
- fix finalize-receipt marker retirement for merge-cleanup aliases
- fix reap-dead-stamps for closed no-auto-dispatch issues and report skips
- fix scope guard literal match for bracketed Files Scope paths
- discover Nix profiles and validate OpenCode launchers before replacement (#33892)
- retry transient GitHub reads in release snapshot provenance verification (#33872)

## [3.38.23] - 2026-10-07

### Fixed

- allow read-only git check-ignore through canonical Git guard

## [3.38.22] - 2026-10-07

### Added

- skip dormant repo candidate scans (#33856)

### Changed

- Maintenance: mark t18604 complete (pr:#33856 completed:2026-10-06) (#33855)

### Fixed

- recommend pre-edit re-claim for same-session stale worktree owners
- block full-loop merge transports on PR hold-for-review
- surface clean and completed worker draft checkpoints (#33854)
- recognise gh stderr-only HTTP 304 (t18603) (#33852)
- retain precise pre-runtime stages and original exit status (#33845)

## [3.38.21] - 2026-10-06

### Changed

- Maintenance: mark t18602 complete (pr:#33841 completed:2026-10-06) (#33840)

### Fixed

- classify operational consolidation packets before scope validation (GH#33838) (#33842)
- released attempt's terminal lease no longer blocks draft checkpoint recovery

## [3.38.20] - 2026-10-06

### Changed

- Maintenance: sync ref:GH#33829 to TODO.md (#33830)
- Maintenance: bump vite from 8.3.0 to 8.3.1 (#33832)
- Maintenance: bump @secretlint/secretlint-rule-preset-recommend (#33828)
- Maintenance: mark t18598 complete (pr:#33823 completed:2026-10-06) (#33824)
- Maintenance: bump secretlint from 13.0.5 to 13.0.6 (#33827)
- Maintenance: bump hono from 4.13.8 to 4.13.11 (#33825)

### Fixed

- promote OpenCode V2 2.0.24 compatibility
- saved-task tracking and planning PR collision warnings (GH#33810)

## [3.38.19] - 2026-10-06

### Added

- per-repo Actions availability and local verification
- bounded metrics ledger retention (#33772)
- authorize exact owner-signed SSH alias commands (#33766)

### Changed

- Maintenance: mark t18599 complete (pr:#33822 completed:2026-10-06) (#33820)
- Maintenance: adopt reviewed actions group updates (supersedes #33808) (#33819)
- Maintenance: mark t18595 complete (pr:#33807 completed:2026-10-06) (#33814)
- Documentation: add read-only PHP server administration agent (#33686)

### Fixed

- concurrent planning-publication reconcile no longer fails silently (GH#33821)
- ignore unused malformed runner class config (#33803)
- one failed task issue creation no longer skips publication and ref sync (GH#33809)
- bound repeated CI-drift rebases (GH#33794) (#33807)
- include LAUNCH.md in new plugin customization (#33801)
- promote OpenCode 1.18.34 compatibility
- re-run cancelled workflow checks once, escalate once (GH#33780) (#33792)
- reconcile exclusive Linux pulse schedulers (#33782)
- bound merge GitHub read admission recovery (#33774)
- share automatic capacity across co-located runners (GH#33770) (#33771)

## [3.38.18] - 2026-10-06

### Changed

- Performance: detect Tabby worktrees from filesystem, not guarded git calls (GH#33750)

### Fixed

- reap escaped bounded-operation test servers (#33753)

## [3.38.17] - 2026-10-06

### Fixed

- run prospective TODO validation on Git 2.38+ without lazy fetch

## [3.38.16] - 2026-10-06

### Added

- add wp-plugin-parity-helper for sibling-site plugin parity (#33746)

### Changed

- Maintenance: mark t18594 complete (pr:#33746 completed:2026-10-06) (#33738)

### Fixed

- keep CPU admission open for idle-core headroom when load average is I/O-inflated
- classify and cool down runner_capability_unmet deferrals (#33749)
- record one pulse cycle-index entry per cycle with outcome, blocker and wall time (#33748)
- auto owner attribution and stale_multi_credential_scope diagnostic for GH transport quota (#33733)
- pin source-map-js 1.2.2 for GHSA-68fv-2mgg-jv7q

## [3.38.15] - 2026-10-06

### Changed

- Documentation: capture Hostinger site retirement, mysqldump backups, MainWP removal and GPLVault update lessons
- Documentation: fail-fast terminal outcomes for bounded browser checks
- Maintenance: trust fsspec/mako/multidict pip updates and bump lock (supersedes #33704) (#33721)

### Fixed

- stop cache prime and stale enumeration estimate starving pulse dispatch
- count only ready worker PRs in pulse PR backlog guardrail (GH#33727) (#33732)
- suppress pr-salvage findings after a verified merged replacement
- planning-commit-helper must not report direct without publishing on detached HEAD (#33724)
- merged-PR reconciliation must not re-close issues reopened after the merge
- recover final merge head-SHA read from local admission deferral (GH#33715) (#33726)
- scale full-loop merge admission recovery budget (GH#33706) (#33722)
- add body/authorAssociation to jq argv test issue fixture (#33723)
- scope-guard resolves task scope from the pushed destination ref

## [3.38.14] - 2026-10-06

### Fixed

- skip unreachable daily PR cap listing in prefetch
- stop stale shared-scope reset ratchet
- avoid duplicate root workspace validation (GH#33695) (#33699)

## [3.38.13] - 2026-10-06

### Fixed

- dispatch first wave before paced housekeeping; bound daily PR-cap count
- accept plan-type planning PR titles as squash subjects (#33697)
- browser-qa-helper navigate with load + capped networkidle wait (GH#33693) (#33696)

## [3.38.12] - 2026-10-06

### Added

- public SERP collection policy, SerpApi provider, CAPTCHA threshold probe

### Changed

- Maintenance: mark t18590 complete (pr:#33688 completed:2026-10-05) (#33678)
- Maintenance: mark t18589 complete (pr:#33643 completed:2026-10-05) (#33656)
- Refactor: split full-loop merge regression suite

### Fixed

- explain zero-result queries (GH#33691) (#33692)
- recover bound REST quota on newer reset windows (#33688)
- explain unsupported Git in prospective TODO guard (#33690)
- admit healthy GitHub reads and preserve permission deferrals (#33683)
- exit sandbox helpers when watched targets die (#33675)
- preserve requested SIGTERM in bounded operation receipts (GH#33665) (#33669)
- refresh stale paced quota before merge reads
- split consolidation contract validation by concern (#33662)
- distinguish sibling body mentions from issue references (#33661)
- continue stall-released worker draft checkpoints (GH#33654) (#33663)
- explain runner secret capability deferrals (#33648)
- retry short local merge admission deferrals (#33646)
- treat non-required Qlty out-of-minutes status as advisory

## [3.38.11] - 2026-10-05

### Changed

- Performance: reduce serialized dispatch ceremony startup (#33617)

### Fixed

- surface OpenCode provider errors in ai-research-helper failures
- preserve stdin in timeout_sec macOS fallback
- preserve structured candidate rejection reasons
- retire verified finalized legacy markers (#33628)
- skip TODO sync when planning is not enabled and TODO.md is absent (GH#33622) (#33626)
- avoid false-zero reports from oversized evidence
- accept numbered phase lists and warn on unparseable ## Phases (GH#33614) (#33615)
- finish padded legacy task ID cleanup (#33613)

## [3.38.10] - 2026-10-05

### Added

- bounded maintainer-local post-sync commands (#33606)

### Changed

- Performance: filter memory monitor processes in a single current-user pass (#33610)
- Maintenance: sync verified TODO refs
- Maintenance: mark t18588 complete (pr:#33598 completed:2026-10-04) (#33600)

### Fixed

- secret check falls back to credentials.sh for names absent from gopass

## [3.38.9] - 2026-10-04

### Fixed

- anchor permission-request marker so quoted markers are not requests
- markdownlint changed-line gate never lints changed lines (GH#33595)
- accept both tmp safety guard messages (#33593)

## [3.38.8] - 2026-10-04

### Fixed

- loc-badge-reusable fails the job when the metrics push is rejected
- config set accepts decimals for number-typed keys
- quality sweep serialization expects 5 non-empty tool sections
- auto-dispatch findings only on the framework repo
- permission hold survives long comment threads and fails closed
- skip unchanged no-op in-cycle merge evaluations (#33580)
- default CPU admission gate to full-use 4.0 load per core
- gate worker admission on CPU pressure (#33576)

## [3.38.7] - 2026-10-04

### Fixed

- defer quality sweep repo when tool budget is exhausted
- treat PR already merged at verified head as success

## [3.38.6] - 2026-10-04

### Added

- onboard code quality for new plugins
- resumable guarded plugin fleet rollout
- quality-service, SPDX licence, release and wordpress-plugin badges; runtime/dev dependency split; SHA-pinned metrics helpers
- wp-plugin-standards.md and wp-dev.md plugin header fix
- audited repair-upstream for canonical default branch (GH#33525) (#33551)

### Fixed

- parse qlty-cli.sh command options after the command name
- register canonical fixture after GH#32849 temp-marker exemption
- let workers verify their repository's registered local dev site
- prevent quality sweep budget starvation (GH#33535) (#33547)
- make unified code audit outcomes and pagination explicit (#33548)
- reject negated closing keywords in managed PR bodies
- footprint overlap ignores changelog.txt/readme.txt, case-insensitive, per-repo opt-in
- fix coolify-helper optional args under nounset

## [3.38.5] - 2026-10-04

### Added

- add safe offline Anthropic rotation diagnostic (#33506)

### Changed

- Documentation: document Hostinger new-site default plugin cleanup (#33517)
- Maintenance: mark t18585 complete (pr:#33510 completed:2026-10-04) (#33511)
- Documentation: refresh stale README hero and inventory counts (#33510)
- Maintenance: sync ref:GH#33501 to TODO.md (#33505)
- Maintenance: sync ref:GH#33495 to TODO.md (#33496)

### Fixed

- materialize criss-cross merge-base blobs for prospective merge guard
- bound hung GitHub transport governors (GH#33512) (#33528)
- correct LocalWP WP-CLI path and registry-backed site discovery (GH#33493) (#33509)
- retry transient permission reads and document merge timeout (#33507)
- ignore never-terminal 'qlty usage' pending status in merge snapshot

## [3.38.4] - 2026-10-03

### Changed

- Documentation: add Quick Setup onboarding section to README
- Documentation: use primary-session release fallback in OpenCode (#33490)

### Fixed

- safely parse Hostinger helper command arguments (#33489)

## [3.38.3] - 2026-10-03

### Changed

- Version bump and maintenance updates

## [3.38.2] - 2026-10-03

### Changed

- Documentation: keep WordPress server backups outside the web root

### Fixed

- preserve live session ownership through cleanup handoff

## [3.38.1] - 2026-10-03

### Added

- blind reviewer packets and final requirements acceptance review (GH#33459) (#33461)
- affiliate programme assistance and private ledger (#33437) (#33444)
- add targeted delete --backup ID to dirty-worktree-backup-helper (GH#33356) (#33445)
- layout step and custom viewport widths for journeys (#33441)

### Changed

- Refactor: extract full-loop remote readiness gates (#33466)
- Maintenance: sync verified TODO refs
- Maintenance: sync GitHub issue refs to TODO.md (#33460)
- Maintenance: sync verified TODO refs
- Tests: cover manual dispatch wrapper ownership (#33446)
- Maintenance: mark t18574 complete (pr:#33318 completed:2026-10-03) (#33443)
- Maintenance: bump datasets to 5.0.1 and trust pip:datasets (#33435) (#33438)
- Documentation: LocalWP site PHP sizing for many-plugin test sites
- Documentation: private-to-public quality strategy for code repositories
- Refactor: refactor manual dispatch into policy and tracking libraries

### Fixed

- preserve recorded next-action precedence after compaction (#33473)
- remove unnecessary OpenCode V2 SDK dependency
- preserve inherited stderr for fresh capability logging (GH#33464) (#33465)
- accept legitimately skipped required checks
- remove unsupported Augment onboarding guide listings
- enforce runner capabilities before single-issue claims (#33453)
- normalize Playwright artifact paths and preserve permission gates (GH#33419) (#33451)
- resolve worker-exit refills from active bundle (#33447)
- restore canonical sync diagnostics and health visibility (#32459)
- avoid OpenCode pin reviews when candidate is unchanged
- fix JSON journey sign-out requests
- resume signed permission grants for manual workers (GH#33413) (#33415)
- fix structured dependency cache parsing and consolidation deadlocks

## [3.38.0] - 2026-10-02

### Added

- GH#33398: audit macOS dev churn paths and backup exclusion coverage

### Changed

- Refactor: keep network-op selection out of git-safety file (GH#33406) (#33407)
- Maintenance: sync ref:GH#33398 to TODO.md (#33400)

### Fixed

- ignore issue-derived task titles without TODO backing (GH#33408) (#33409)
- initialize extracted test colors before use (GH#33366) (#33405)
- fresh runner capability admission before claim (#33404)

## [3.37.41] - 2026-10-02

### Fixed

- fix profile scratch recovery with pre-existing untracked files
- preserve open blocked issues after non-closing worker PRs (#33395)
- detect nested tracked env files and explain encrypted remediation (#33386)

## [3.37.40] - 2026-10-01

### Changed

- Refactor: remove legacy command generators (GH#33354) (#33388)
- Maintenance: mark t18581 complete (pr:#33367 completed:2026-10-01) (#33368)

### Fixed

- recover full-loop PR creation from stale branches and bare shared worktrees
- upgrade-planning preserves custom TODO sections and fails closed on loss
- fix scope-guard false positives on tag-only pushes
- reject edits copied from redacted Read output (#33378)
- retry transient provenance reads (#33376)
- cover implicit tagless snapshot retry discovery (#33372)
- skip tap-qualified Homebrew formulas on hosts without brew

## [3.37.39] - 2026-10-01

### Added

- record continuation outcomes and per-model premature-exit rates
- t18580 Background routing: Opus 5.5 thinking at high; no sub-medium reasoning for subagents or new A/B arms
- plugin release build, WordPress.org preflight and Plugin Check helper + submission guide (#33301) (#33315)
- freshness-checked local site sync helper (#33296) (#33299)
- surface stranded interactive draft PRs (#33265)

### Changed

- Maintenance: sync ref:GH#33362 to TODO.md (#33363)
- Maintenance: mark t18580 complete (pr:#33347 completed:2026-10-01) (#33349)
- Maintenance: sync ref:GH#33342 to TODO.md (#33224)
- Maintenance: bump litellm to 1.93.2 (fixes open SSRF advisory) (#33319)
- Maintenance: adopt reviewed urllib3 2.8.0 update (#33279)
- Documentation: trim textbook skills, fold branch-type docs, merge best-practices, retire mission-skill-learner (#33280)
- Documentation: document commit-and-pr PR body options
- Maintenance: complete Beads retirement migration and docs (#33272)
- Maintenance: retire Beads integration (#33270)

### Fixed

- secretlint false positive in env-template fixture blocks release preflight
- match exact code extensions in large-file gate (#33358)
- replace unavailable legacy slash commands in init output and docs
- make dirty-worktree backup prune --dry-run non-mutating
- classify tracked .env templates by content instead of filename
- input_required terminal blocker class with accountable owner
- map by ref:GH and stop unmapped pending issues starving reconcile
- record per-cycle dispatch delta in cycle index
- respect private planning publication targets (GH#33328) (#33329)
- reserve dispatch budget and attribute merge-pass time
- preserve required ShellCheck contexts (#33305)
- skip claimed no-auto-dispatch coordinators without implementation evidence (GH#33293) (#33298)
- correct init scaffold review findings (#33289)
- re-apply project Node selection in OpenCode tool shells
- keep ready-PR handoffs in review after claim release
- anchor worker BLOCKED and completion markers
- treat For/Ref #N open PRs as in-flight for consolidation
- admit verified-absent NEW targets on stale mirrors (#33282)
- skip empty terminal breaker consolidation (#33277)
- retain interactive threshold for owned claims (#33275)
- warn when draft PR checks lack review evidence (#33269)
- protect live interactive claims from stale recovery (#33262)
- fail closed on locked or missing injected secrets (#33263)
- validate --replace-pr ancestry before WIP finalization discards it (#33264)

## [3.37.38] - 2026-09-30

### Added

- continue Claude Code sessions with open todos (#33215)

### Changed

- Refactor: split issue-sync-relationships.sh into focused sub-libraries (#33221)
- Maintenance: mark t18567 complete (pr:#33215 completed:2026-09-30) (#33216)
- Maintenance: mark t18575 complete (pr:#33213 completed:2026-09-30) (#33208)
- Tests: align dependency review Qlty installer assertion (#33205)
- Maintenance: mark t18571 complete (pr:#33187 completed:2026-09-30) (#33173)

### Fixed

- quiet exact-tag verifier error during successful preservation fallback (#33261)
- check out unmerged remote branch directly in add (#33260)
- detect remote default branch instead of assuming main (#33259)
- align routing and detector regression fixtures (#33258)
- async housekeeping survives launchd process-group teardown
- promote OpenCode V2 2.0.20 compatibility
- retired DSPy cleanup no longer aborts non-interactive setup on runtime-bundle installs
- catch up starved blocked-status refresh and brief-hold release in async housekeeping. Runtime-verified: live predicate reports starved=yes against the 2026-09-29 dep-graph cache; housekeeping regression, stage-wiring (61) and dep-graph suites pass; ShellCheck clean.
- let workers own Files Scope discovery instead of holding trusted unscoped briefs
- finalize published dead competing lanes (#33239)
- hold external-trigger blockers across unrelated merges (#33236)
- accept Next.js route paths in Files Scope; name failing dependency rows (GH#33120) (#33237)
- error (not warn) when auto-dispatch Files Scope path line has trailing prose (#33233)
- refresh pre-claim test fixture for REST issue reads (#33220)
- register canonical self-test fixture (#33219)
- retry indeterminate authorization reads (#33217)
- preserve issue-first planning publication blockers (#33211)
- raise root fast-uri override to 3.1.8 (GHSA-hrr3-gc8f-f4qj) (#33198) (#33212)
- make stale PR snapshot timestamps portable (#33210)
- planning-commit-helper works from detached HEAD (#33214)
- resolve claim TODO predecessors to task IDs (GH#33159)
- resolve config-http/test-http Application Passwords from secret names (#33207)
- declare claim snapshot locals in _dedup_layer7_claim_lock

## [3.37.37] - 2026-09-30

### Added

- per-class dispatch cap for labelled issue classes (#33190)
- archive issue and PR discussions to a same-repo orphan branch (#33187)

### Changed

- Maintenance: retire code-search leftovers, llm-tldr, context-builder/repomix and rapidfuzz (GH#33140) (#33188)
- Maintenance: bump fast-uri and ip-address; trust npm_and_yarn:ip-address (#33180)
- Tests: capture terminal-blocker comment body in wrapper test mock (#33181)

### Fixed

- accept a sentence-final period after valid task IDs
- show OAuth URL and read auth code from terminal in console sessions

## [3.37.36] - 2026-09-30

### Fixed

- read dependencies only from structured fields (GH#33166) (#33174)
- scope-guard compares against origin/main, not stale local main

## [3.37.35] - 2026-09-30

### Changed

- Tests: update V2 shim Tabby recovery assertion to the session-resume contract (GH#33129) (#33162)
- Maintenance: use task-ID blocked-by for t18572 and t18574
- Maintenance: add briefs for framework value audit tasks t18563-t18574
- Maintenance: add framework value audit tasks t18563-t18574
- Maintenance: mark t18562 complete (pr:#33118 completed:2026-09-30) (#33126)

### Fixed

- seed counter reconcile from remote TODO.md and fail on foreign-title task ID collision (#33168)
- project status:blocked for open terminal-blocker circuits and release on re-arm (#33170)
- surface one approval-ready attention record when a blocked worker leaves a draft checkpoint
- shallow --no-tags counter-branch fetches in isolated claim-task-id context (#33164)
- validate planning publication against remote base in pre-commit hook (#33163)
- authenticate GitHub lookups and route non-GitHub sources (#33161)
- reserve declared file footprints atomically within each Pulse refill batch
- project trusted approvals into clean-room briefs and let collaborator runners open terminal-blocker circuits
- stop pulse retrying issues whose reused worktree has an unchanged live owner
- reject OpenCode Grep regular-file paths that silently search siblings

## [3.37.34] - 2026-09-30

### Fixed

- stop setup writing into third-party OPENCODE_CONFIG files
- block headless worker commit-signing overrides
- normalize signing/Git-auth env in Claude sandbox path (#33121)
- route unverified post-PR handoff with durable PR to checkpoint
- run headless signing probe in the sandboxed worker environment

## [3.37.33] - 2026-09-30

### Added

- keep locked issue approvals valid across write-authorized title/body edits (GH#33097) (#33107)
- numbered y/n and a/b/c asks in What next block

### Changed

- Maintenance: sync ref:GH#33108 to TODO.md (#33104)
- Tests: align knowledge review assertions with promotion flow (GH#33092) (#33093)
- plan: add t18560 label-maintenance stalest-first ordering with worker-ready brief
- Maintenance: mark t18554 complete (pr:#33081 completed:2026-09-29) (#33079)

### Fixed

- label pulse supervisor state distinctly from active workers
- omit no-op answers from optional What next asks
- accept parent:GH#NNN and warn on publication parse failure (#33112)
- skip verification for zero-row OpenCode DB consumers
- rotate label maintenance by completion age (#33099)
- look up tag-push publish run by exact head_sha; skip recovery when channels published (GH#33073) (#33098)
- fixed What next labels; Close is a recommendation, never an ask
- What next asks only for what AI cannot do; options on own line
- unshallow the release control worktree before lane reservation (#33081)

## [3.37.32] - 2026-09-29

### Changed

- Maintenance: add t18554 release shallow-store preflight and t18556 reconcile exact publish-run lookup with worker-ready briefs

### Fixed

- make merged-PR checks reopen-aware (GH#33071)
- bound events-tickle skip by snapshot age (GH#33074)

## [3.37.31] - 2026-09-29

### Added

- audit and lease merged local branch deletion (#33042)

### Changed

- Maintenance: mark t18497 complete (pr:#33053 completed:2026-09-29) (#33056)
- Maintenance: replace Dependabot Actions update (#33059) (#33060)
- Maintenance: mark t18504 complete (pr:#33047 completed:2026-09-29) (#33050)
- Refactor: extract dispatch_max stages (#33051)
- Maintenance: mark t18553 complete (pr:#33041 completed:2026-09-29) (#33043)
- Maintenance: mark t18492 complete (pr:#33023 completed:2026-09-29) (#33027)
- Maintenance: add t18552 local-branch cleanup and t18553 claim shallow-fetch fix with worker-ready briefs
- Maintenance: add t18551 planning publication deferral; restore t18512 entry
- Maintenance: mark t18550 complete (pr:#33022 completed:2026-09-29) (#33020)
- Maintenance: add t18546 and t18547 follow-ups with worker-ready briefs
- Maintenance: add worker-ready briefs for t18544 and t18545
- Maintenance: mark t18541 complete (pr:#32983); add t18544 and t18545 follow-ups
- Maintenance: sync GitHub issue state to TODO.md [skip ci]
- Refactor: simplify dispatch blocker classification (#32995)

### Fixed

- bound counter tip fetch and explain timeout (#33053)
- merge concurrent planning TODO changes (#33047)
- cache unchanged worker draft checkpoints (#33044)
- allow npm publication fifteen minutes to converge (#33045)
- keep counter depth fetches isolated (#33041)
- defer young unpublished planning tasks (#33039)
- promote OpenCode 1.18.33 compatibility
- verify plugin tools via Code Mode execute gateway in pin canary (GH#32762)
- avoid masking short secret values in command output (#33023)
- audited canonical fast-forward before planning reconcile (#33022)
- wait for npm attestation propagation (#33021)
- retry transient permission lookups (#33019)
- accept nested brief readiness field evidence (#33018)
- finish cycles before lock reclaim (#33015)
- align tier guard model and A/B defaults (#33012)
- provision dependencies label before intake issue creation and log gh error (t18546) (#33011)

## [3.37.30] - 2026-09-29

### Changed

- docs(dispatch): correct fail-closed claim, cap, tier-routing and supervisor drift
- Maintenance: mark t18542 complete (pr:#32987 completed:2026-09-29) (#32980)
- fix(worker): recognise completed consolidation children instead of worker_noop
- fix(pulse): break consolidation/Dependabot-target dispatch deadlock and log silent brief-scope blocks
- Maintenance: mark t18539 complete (pr:#32970 completed:2026-09-29) (#32976)

### Fixed

- accept validated descendant runtime after post-publication deploy (#32985)
- guide todo fallback and tool search (#32981)
- defer recovery until publish propagation grace expires (#32974)

## [3.37.29] - 2026-09-29

### Added

- prune expired GitHub read caches older than 8 days (GH#32957) (#32966)

### Changed

- retry policy helper once on ETIMEDOUT under host load; label second timeout as transient
- Tests: restore pulse merge regression suites (#32967)

### Fixed

- t18539: fix(telemetry): keep tier/model on attempt-matched outcomes; window tier-report with model@variant and first-dispatch pass rates
- bound isolated counter discovery fetches (#32963)

## [3.37.28] - 2026-09-29

### Fixed

- unblock merges wedged by never-reported required checks and private-plan ruleset 403
- t18536: log dependency provisioning reason codes; skip package dirs without a supported lockfile
- t18535: resolve default git remote for bare push/fetch/pull; classify pushurl and --multiple remotes

## [3.37.27] - 2026-09-29

### Added

- refresh GSC and Bing exports before routine import (#32937)

### Fixed

- prune vanished worktree metadata across managed repos; count only live worktrees at dispatch cap
- retire native Sonnet 5.5 catalog bridge (#32944)
- keep orphan-recovery PRs from closing incomplete issues (#32940)
- t18534: restore retry context lost to torn objective-evidence lines; add sanitised failure signals

## [3.37.26] - 2026-09-29

### Changed

- cap compaction effort; route compaction to first fitting simple candidate

### Fixed

- re-validate auth-error accounts once cooldown expires
- t18531: capability escalation skips identical model routes

## [3.37.25] - 2026-09-29

### Changed

- Maintenance: mark t18508 complete (pr:#32902 completed:2026-09-28) (#32912)
- Maintenance: build credential-shaped fixtures at runtime (GH#32841) (#32918)
- Refactor: split release reconciliation regression tests (#32910)

### Fixed

- stop infra hold self-counting; add reset boundary
- restore only verified OpenCode runtime lockfile drift before rebase (#32926)
- support trusted PR-less data-only completion (#32920)
- source primary cooldown under zsh (#32921)
- return host-compatible objective receipt text (#32917)
- bind canonical cleanup fetch to canonical repository (#32914)

## [3.37.24] - 2026-09-28

### Changed

- Maintenance: mark t18530 complete (pr:#32891 completed:2026-09-28) (#32894)

### Fixed

- gate publication readiness on auto-dispatch only
- stop brief-hold/repair comments triggering consolidation
- accept same-major Node when version-file pin patch differs
- publish partial quality sweep within repo budget (#32902)

## [3.37.23] - 2026-09-28

### Changed

- Maintenance: plan: add t18529 and t18530 briefs for GH#32871 and GH#32869
- Maintenance: mark t18526 complete (pr:#32874 completed:2026-09-28) (#32879)
- Maintenance: sync ref:GH#32867 to TODO.md (#32847)

### Fixed

- allow reads of tracked code/doc files with loose secret names; un-ignore .agents secret/credential source
- classify Actions billing-blocked checks as capability failures in CI repair
- let opt-in CWD inspector read same-user setuid-root helpers
- guard empty create-wrapper arrays under nounset (#32768)
- derive OpenCode test fixtures from headless pin (#32874)

## [3.37.22] - 2026-09-28

### Added

- Install and update Cloudflare cf CLI via setup and update-tools
- manual diagnostic listing unreadable processes by PID and comm

### Fixed

- keywords rollup uses the target's own site platform
- macOS bundle ACL uses account name, not numeric uid
- scope GSC ADC tokens and resolve default credentials (#32866)
- canonicalize privileged bootstrap bytecode fixture (#32857)

## [3.37.21] - 2026-09-28

### Added

- Add Cloudflare cf CLI guidance and routing
- provision continuation reminder labels on issue creation (#32840)

### Fixed

- allow one keyword target per phrase per site
- reclaim published detached recovery archives and fix recovery escalation attribution
- share DataForSEO credential resolver (#32839)

## [3.37.20] - 2026-09-28

### Fixed

- macOS broker state under /private/var/db
- replace consumer-repo root allowlist with artifact guard and document work-notes location

## [3.37.19] - 2026-09-28

### Added

- Align compaction guidance with OpenCode 1/2 host summary templates
- select project Node for validators and workers (#32819)

### Changed

- Maintenance: mark t18519 complete (pr:#32823 completed:2026-09-28) (#32818)

## [3.37.18] - 2026-09-28

### Fixed

- broker git rejects user-owned worktrees as dubious ownership
- keywords read DATAFORSEO_API_LOGIN/API_PASSWORD from gopass

## [3.37.17] - 2026-09-28

### Changed

- Maintenance: mark t18517 complete (pr:#32804 completed:2026-09-28) (#32806)

## [3.37.16] - 2026-09-28

### Added

- accept body-file fingerprints and report matched placeholders (#32781)
- gate OpenCode V2 promotion on profile canaries (#32759)
- runner-local AI owner for terminal-blocker circuits

### Changed

- Maintenance: mark t18516 complete (pr:#32792 completed:2026-09-28) (#32795)
- Documentation: add private search target registry pointer (#32797)
- Refactor: split tool installation modules (#32789)
- Maintenance: mark t18498 complete (pr:#32784 completed:2026-09-28) (#32780)
- Documentation: use project commands for code diagnostics (#32784)
- Tests: repair structural tests after core split (#32783)
- Documentation: refresh TTS music and BT.709 delivery guidance (#32775)
- Tests: keep dispatch concurrency reset fresh and name unexpected failures (#32769)
- Maintenance: mark t18502 complete (pr:#32759 completed:2026-09-28) (#32753)
- Tests: track current update drift owners (GH#32726) (#32757)

### Fixed

- keep V2 session profile out of the shared V1 config (#32802)
- keywords DataForSEO credentials fall back to gopass
- allow Vitest config files in root-file validation
- keywords rollout fixes — hub clone cwd, env over config, dispatchable backfill issues
- preserve gh authentication in OpenCode V2 (#32790)
- accept coloned reproducer labels (#32785)
- mark automated OpenCode harness runs headless (#32782)
- preserve exact-body missing-scope holds (#32778)
- retire stale supervisor and deployment references (#32779)
- correct init defaults and worktree scope inference (#32767)
- re-exec bash before creating control worktree (#32766)

## [3.37.15] - 2026-09-28

### Added

- route credential-dependent dispatch to equipped runners (#32748)
- context/keywords.md search targets standard with hub sync, tracking and ecommerce drill-down

### Fixed

- make the brand-identity.toon template valid TOON

## [3.37.14] - 2026-09-28

### Changed

- Maintenance: mark t18510 complete (pr:#32740 completed:2026-09-28) (#32731)

### Fixed

- keep V1 plugin pass out of the live OpenCode V2 config

## [3.37.13] - 2026-09-28

### Changed

- Version bump and maintenance updates

## [3.37.12] - 2026-09-28

### Added

- monitor tag-only Cloudron upstreams (#32715)

### Changed

- Maintenance: mark t18503 complete (pr:#32712 completed:2026-09-28) (#32708)

## [3.37.11] - 2026-09-28

### Added

- refresh generated issue bodies safely (#32717)
- add media QA helper (#32709)

### Changed

- Tests: isolate brief-scope pulse tests from the live pulse.log

### Fixed

- report active lane for not-requested status (#32719)
- defer cycle-entry refill dispatch (#32720)
- restore exact V2 sessions in restored Tabby tabs
- show resolved effort in worker dispatch comments (#32706)

## [3.37.10] - 2026-09-28

### Added

- show AIDevOps and OpenCode versions in OpenCode V2 TUI slots

### Changed

- Maintenance: mark t18494 complete (pr:#32674 completed:2026-09-27) (#32678)

### Fixed

- clamp cached dispatch target to live MAX_WORKERS_CAP
- transition terminal PR labels (#32697)
- load issue-sync task selector for independent mapping checks (#32691)
- stop false missing_files_scope holds and auto-release repaired briefs (GH#32689)
- keep migration backups when cleaning legacy config-backups
- refuse canonical task completion before editing TODO (#32680)
- scope platform evidence to claims and repository tests (#32675)
- make aidevops init scaffold portable (#32676)
- preserve claim task ID allocation (#32674)
- repair managed repository planning lifecycle (#32670)
- detach due script routines (#32668)

## [3.37.9] - 2026-09-27

### Added

- auto worker cap (50% of cores) with one-time fleet reset of capacity overrides
- bold attention colour for needs-* labels and grouped label palette

### Changed

- Maintenance: mark t18491 complete (pr:#32653 completed:2026-09-27) (#32660)

### Fixed

- bound prospective TODO guard object transfer
- deny dated ChatGPT OAuth snapshots (#32655)
- identify failing session worktree root (GH#32612) (#32653)
- attribute OpenCode signatures to active runtime (GH#32625) (#32648)
- restore dispatch throughput — bounded scratch cleanup, cheap candidate rejection, routine failure backoff
- guard merged-PR reconcile stages 1-2 against recurrent file-size debt (t18495)

## [3.37.8] - 2026-09-27

### Added

- end interactive turns with a What next block (GH#32628)

### Changed

- Refactor: split pulse-diagnose-helper issue and api-budget modules
- Maintenance: mark t18487 complete (pr:#32601 completed:2026-09-27) (#32609)
- Documentation: align brief Files Scope examples with canonical validator (#32611)
- Documentation: explain direct invocation of hyphenated Python tests (#32597)

### Fixed

- hold unscoped briefs once per body; catch missing Files Scope at creation (GH#32598)

## [3.37.7] - 2026-09-27

### Changed

- Maintenance: remove Closte hosting integration (#32587)
- Performance: skip unchanged benign dispatch blocks across pulse cycles (#32580)
- Refactor: reduce pulse dispatch gate complexity (#32578)
- Refactor: split pulse dispatch core into focused libraries (#32575)
- Maintenance: mark t18486 complete (pr:#32564 completed:2026-09-27) (#32565)
- Maintenance: mark t18485 complete (pr:#32562 completed:2026-09-27) (#32466)

### Fixed

- require canonical Files Scope in consolidation successor briefs
- retain inactive bundle refill triggers (#32581)
- hold unscoped auto-dispatch briefs before claim (#32579)
- archive old unattributed worktrees (#32573)
- cap async cleanup logs (#32567)
- filter stale Actions queue runs (#32563)
- evaluate unregistered central worktrees during pulse cleanup (#32559)
- accept template verification label in brief readiness (#32556)
- queue tracked project config migrations (#32550)

## [3.37.6] - 2026-09-27

### Fixed

- reap leaked release-control worktrees from killed helper runs

## [3.37.5] - 2026-09-27

### Added

- prompt parent acceptance receipts (#32514)

### Fixed

- setsid async launch and expire idle deferred post-merge owners
- bootstrap locked npm validators in fresh worktrees (#32533)
- on-demand agents for all MCPs, V2 title version suffix, Tabby scrollbar strip
- fix pulse/worker capacity waste (false premature_exit loops, gate runner churn, stats growth)
- retain agent scratch with scheduled trash cleanup (#32519)
- avoid resuming live Tabby sessions from split tabs (#32507)
- stuck exact-tag lane must not block aidevops update/auto-update

## [3.37.4] - 2026-09-27

### Fixed

- report canonical sync without local PR worktree (#32511)
- warn when pinned approval verifier differs from active bundle (#32508)
- avoid setup lock waits for active bundles (#32504)
- restore issue lock diagnostics (#32501)
- preserve terminal blocker continuity (#32502)
- clarify full-loop merge gate diagnostics (#32492)

## [3.37.3] - 2026-09-27

### Added

- add repository-only pre-commit repair

## [3.37.2] - 2026-09-27

### Changed

- Version bump and maintenance updates

## [3.37.1] - 2026-09-27

### Changed

- Maintenance: mark t18482 complete (pr:#32451 completed:2026-09-27) (#32448)

## [3.37.0] - 2026-09-27

### Fixed

- stabilize qlty threshold scans (#32452)

## [3.36.4] - 2026-09-27

### Fixed

- Tabby tab status dot via V2 TUI plugin and V2 runtime version in greeting

## [3.36.3] - 2026-09-27

### Changed

- Documentation: Document verified Mobile MCP emulator readiness and JSON output

### Fixed

- stabilize credential scrub performance tests

## [3.36.2] - 2026-09-27

### Changed

- Maintenance: mark t18480 complete (pr:#32424 completed:2026-09-26) (#32423)

### Fixed

- align GUI brand palette (#32433)

## [3.36.1] - 2026-09-26

### Fixed

- stop duplicate aidevops plugin registration in OpenCode V2

## [3.36.0] - 2026-09-26

### Added

- Add opt-in local Mobile MCP integration

## [3.35.0] - 2026-09-26

### Added

- add opt-in managed Desktop onboarding

### Fixed

- qualify pulse queue underfill (#32408)
- release worker issue after requested PR changes
- refresh offline model catalogue and guard issue images
- accept body-only review alongside unrelated null head (#32388)

## [3.34.33] - 2026-09-25

### Fixed

- restore deterministic Qlty installer for required gates

## [3.34.32] - 2026-09-25

### Fixed

- Use unconditional operator permission attestation
- safely inspect protected worktree process CWDs

## [3.34.31] - 2026-09-25

### Changed

- Maintenance: sync verified TODO refs

### Fixed

- Assume trusted-operator asset permissions
- guard recovery storage permissions before archival

## [3.34.30] - 2026-09-25

### Changed

- Maintenance: mark t18475 complete (pr:#32348 completed:2026-09-25) (#32350)

### Fixed

- detect pnpm workspace packages in PR validators

## [3.34.29] - 2026-09-25

### Changed

- Documentation: route reusable lessons into shared guidance

### Fixed

- initialize planning publication CI context (#32349)

## [3.34.28] - 2026-09-25

### Fixed

- keep worker project reads inside the linked worktree

## [3.34.27] - 2026-09-24

### Changed

- Maintenance: sync verified TODO refs

### Fixed

- preserve operator OpenCode agents and bounded workers
- Gate Cloudron package findings on release-parent proof
- bootstrap Tabby YAML runtime automatically

## [3.34.26] - 2026-09-24

### Changed

- Refactor: split Tabby shell patch helpers (#32320)

### Fixed

- classify image transport failures safely
- preserve active dependency graph with legacy history
- keep legacy IDs from aborting close and reuse dependency graph

## [3.34.25] - 2026-09-24

### Added

- Add opt-in provider rotation for worker dispatch

### Changed

- Documentation: Guard billable GPU deployment changes and rollout accounting
- Documentation: add evidence-qualified YouTube AI Overview guidance

### Fixed

- verify Linux tool update convergence

## [3.34.24] - 2026-09-23

### Added

- default OpenCode usable context to 240K across models
- add opt-in local Nemotron speaker diarization
- add local-first YouTube transcripts and optional TranscriptAPI

### Changed

- Documentation: document ASC product submission availability (#32300)

### Fixed

- prefer original-language audio for YouTube transcripts
- preserve reviewed upstream commit pins (#32301)
- scope upstream-watch dispatch and review ASC skills

## [3.34.23] - 2026-09-23

### Fixed

- fix Linux project-config restore preview owner probe
- wait for npm publication metadata convergence (#32291)
- suppress transient dispatch underfill (#32290)

## [3.34.22] - 2026-09-23

### Changed

- Version bump and maintenance updates

## [3.34.21] - 2026-09-23

### Changed

- Version bump and maintenance updates

## [3.34.20] - 2026-09-23

### Added

- expose Firecracker sandbox host-readiness option

### Changed

- Maintenance: mark t18474 complete (pr:#32270 completed:2026-09-23) (#32275)
- Documentation: add OpenSCAD CAD workflow guidance

### Fixed

- Fix model A/B CLI through deployed symlink

## [3.34.19] - 2026-09-23

### Added

- add GPT-6 Sol/Luna 240K context mode

### Changed

- Maintenance: mark t18473 complete (pr:#32261 completed:2026-09-22) (#32263)
- Documentation: clarify macOS Blender and FreeCAD discovery
- Maintenance: mark t18472 complete (pr:#32256 completed:2026-09-22) (#32257)

### Fixed

- Restore scripts validator after agent roster expansion
- preserve Pulse refill budget after label maintenance
- bound consolidation backfill substage (#32262)
- fix repo health project config drift

## [3.34.18] - 2026-09-22

### Fixed

- align React DOM with React 19.3 (#32248)

## [3.34.17] - 2026-09-22

### Changed

- Maintenance: bump hono from 4.13.5 to 4.13.8 (#32245)
- Maintenance: bump vite from 8.2.2 to 8.3.0 (#32241)

### Fixed

- isolate task counter CAS from canonical checkout
- prevent npm recovery republish during propagation (#32244)

## [3.34.16] - 2026-09-22

### Changed

- Documentation: add experimental Kev option

### Fixed

- restore implicit snapshot retry manifest (#32221)
- bound detector and successor completion evidence

## [3.34.15] - 2026-09-22

### Added

- add bounded public engagement drafts (#32207)
- package private prospecting (#32205)

### Changed

- Maintenance: mark t18470 complete (pr:#32207 completed:2026-09-22) (#32206)
- Maintenance: mark t18458 complete (pr:#32203 completed:2026-09-22) (#32202)

### Fixed

- continue active work across context rollover
- bound prospective TODO validation (#32215)
- promote OpenCode 1.18.32 compatibility
- filter expected permission block audit transitions (#32212)
- allow matching owner and repository names in lock reads

## [3.34.14] - 2026-09-22

### Added

- add approval-bound marketing actions (#32197)

### Changed

- Maintenance: mark t18456 complete (pr:#32195 completed:2026-09-22) (#32196)
- Maintenance: mark t18469 complete (pr:#32192 completed:2026-09-21) (#32193)

### Fixed

- preserve exact-check deferral evidence
- preserve merge deferral deadline (#32190)
- constrain Google collector inputs (#32191)

## [3.34.13] - 2026-09-21

### Added

- add scoped prospecting service APIs (#32169)
- add budgeted prospecting routines (#32166)
- add decision report evaluation (#32160)

### Changed

- Maintenance: mark t18467 complete (pr:#32174 completed:2026-09-21) (#32170)
- Maintenance: mark t18465 complete (pr:#32166 completed:2026-09-21) (#32161)

### Fixed

- exclude dispatch orchestration from worker dedup (#32183)
- remove caller Git dependency from merge validation (#32182)
- reconcile Tabby configuration during updates
- trust mcp Dependabot update (#32173)
- install absent Homebrew formulas (#32167)
- preserve gh reads on state failure (#32165)

## [3.34.12] - 2026-09-21

### Changed

- Maintenance: mark t18464 complete (pr:#32154 completed:2026-09-20) (#32151)

### Fixed

- harden pulse failure accounting

## [3.34.11] - 2026-09-21

### Changed

- Maintenance: mark t18449 complete (pr:#32143 completed:2026-09-20) (#32139)

### Fixed

- Fix automatic Homebrew tool-update convergence

## [3.34.10] - 2026-09-20

### Added

- add content disposition review proposals (#32132)
- add AI visibility capture analysis (#32134)
- add intent page matching (#32126)
- add creative intelligence analysis (#32124)

### Changed

- Documentation: add stale runtime diagnostics (#32129)
- Maintenance: mark t18460 complete (pr:#32121 completed:2026-09-20) (#32128)
- Refactor: reduce aidevops CLI complexity (#32116)
- Maintenance: mark t18446 complete (pr:#32107 completed:2026-09-20) (#32110)

### Fixed

- Complete safe maintenance during aidevops update
- expose dirty-worktree evidence gaps
- Resume validated stale-runtime release reconciliation

## [3.34.9] - 2026-09-20

### Added

- add offline marketing snapshot imports (#32107)

### Changed

- Maintenance: mark t18445 complete (pr:#32095 completed:2026-09-20) (#32099)

### Fixed

- keep generic setup available without release-lane API

## [3.34.8] - 2026-09-20

### Fixed

- repair stale NVM launcher during CLI convergence

## [3.34.7] - 2026-09-20

### Changed

- Version bump and maintenance updates

## [3.34.6] - 2026-09-20

### Added

- add private offline evaluation journal (#32051)

### Fixed

- recover stale runtime deployment fence (#32052)

## [3.34.5] - 2026-09-20

### Changed

- Documentation: Guide documentation layout and Cloudron integration boundaries

### Fixed

- fix Issue Sync permission regression
- fix interactive secret output
- fix permission-blocked issue retries

## [3.34.4] - 2026-09-20

### Added

- add private Jev retrieval and shadow triage pilots
- add optional Jev agents and bounded decision examples
- add recommended apps (#32004)

### Changed

- Documentation: Align NetBird and Cloudron multi-instance guidance
- Documentation: update NetBird Cloudron guidance (#32033)
- Maintenance: mark t18443 complete (pr:#32004 completed:2026-09-17) (#32005)

### Fixed

- harden maintainer and worker recovery paths
- expose apply patch workdir context (#32031)
- guide Cloudron SSH access recovery (#32030)
- avoid recovery observation argv overflow (#32022)
- trust anyio Dependabot update (#32017)
- remediate anyio dependency alert (#32016)
- execute blocker CLIs through deployment symlinks

## [3.34.3] - 2026-09-16

### Fixed

- pass ADC quota project in GSC exports
- bound diagnostics and retire terminal retry hints

## [3.34.2] - 2026-09-16

### Fixed

- fix fast rate-limit UUID false positives

## [3.34.1] - 2026-09-16

### Changed

- Maintenance: mark t18442 complete (pr:#31973 completed:2026-09-16) (#31974)

### Fixed

- distinguish native review from authority failures

## [3.34.0] - 2026-09-16

### Added

- add durable agent sandbox lifecycle

### Changed

- Maintenance: mark t18439 complete (pr:#31963 completed:2026-09-16) (#31961)
- Documentation: prepare sandbox release aggregation

### Fixed

- repair release preflight baseline

## [3.33.1] - 2026-09-16

### Added

- add OpenCode V2 runtime compatibility

### Changed

- Refactor: split pulse merge feedback modules (#31951)
- Maintenance: mark t18436 complete (pr:#31944 completed:2026-09-15) (#31946)
- Maintenance: mark t18434 complete (pr:#31901 completed:2026-09-15) (#31902)
- Maintenance: sync ref:GH#31899 to TODO.md (#31898)

### Fixed

- restore OpenCode runtime installation
- recover candidate enumeration failures
- classify CI checks without runner suffixes (#31954)
- retry deferred status snapshots
- Preserve supplied issue descriptions on composition failure
- converge generated worker intake
- trust Fredoka Dependabot update (#31948)
- update Vite dependency (#31943)
- scope worker discovery to effective uid (#31940)
- trust IBM Plex Mono Dependabot update (#31937)
- recover malformed stats writes (#31935)
- promote OpenCode 1.18.31 compatibility
- update Vite React plugin (#31931)
- restore native OpenCode fallback (#31915)
- remediate OpenTelemetry core dependency alert
- restore host-resolved custom tool schemas
- preserve boolean tool schemas
- report benign policy holds (#31907)
- prevent release reconciliation ARG_MAX failures (#31900)

## [3.33.0] - 2026-09-15

### Added

- prefer bounded advice before user decisions (#31889)
- add provider-aware image model selection

### Changed

- Maintenance: sync GitHub issue state to TODO.md [skip ci]
- Performance: reduce PR check pagination
- Maintenance: add t18433 outcome recording follow-up
- Maintenance: sync ref:GH#31870 to TODO.md (#31871)

### Fixed

- add privacy-safe ruleset review diagnostics
- Deduplicate non-issue worker process chains
- quarantine degraded worktree cleanup
- keep worker Node tools worktree-local
- normalize dead preparing retry sources (#31873)

## [3.32.368] - 2026-09-14

### Fixed

- preserve worker blocker safety gates
- accept Cloudron tag-and-digest images (#31864)
- harden Cloudron package release checks (#31863)

## [3.32.367] - 2026-09-13

### Fixed

- prevent overdue Pulse routines from starving

## [3.32.366] - 2026-09-13

### Fixed

- Retire obsolete model routing settings
- Align provider routing terminology

## [3.32.365] - 2026-09-13

### Changed

- Performance: narrow Supervisor Pulse project scope
- Performance: Batch session-time dashboard scans
- Maintenance: mark t18431 complete (pr:#31834 completed:2026-09-12) (#31835)

### Fixed

- reconcile stale supervisor blockers (#31847)

## [3.32.364] - 2026-09-12

### Changed

- Documentation: Regenerate README capability overview
- Maintenance: mark t18430 complete (pr:#31829 completed:2026-09-12) (#31830)
- Maintenance: record OpenCode pin completion
- Maintenance: pin OpenCode GitHub Action to v1.18.30

### Fixed

- default localhost helper arguments (#31827)

## [3.32.363] - 2026-09-12

### Changed

- Maintenance: mark t18429 complete (pr:#31808 completed:2026-09-11) (#31809)

### Fixed

- detect Pulse through stable active link
- restore dependency updates lost during false supersession
- approve trusted Issue Sync workflow runs (#31818)
- stream redacted secret command output

## [3.32.362] - 2026-09-11

### Fixed

- accept in-progress task completion (#31808)
- update Elysia dependency (#31803)
- reconcile durable release lane finalization (#31800)

## [3.32.361] - 2026-09-11

### Fixed

- converge Dependabot PR lifecycle

## [3.32.360] - 2026-09-11

### Changed

- Documentation: add UI component and motion inspiration resources

### Fixed

- omit untracked bundle absolute paths (#31791)

## [3.32.359] - 2026-09-11

### Changed

- Maintenance: mark t18426 complete (pr:#31731 completed:2026-09-10) (#31728)

### Fixed

- isolate Qlty label refreshes (#31792)
- preserve merge evidence and image errors

## [3.32.358] - 2026-09-11

### Changed

- Documentation: add verified press-release distribution guidance
- Refactor: split full-loop state helper

### Fixed

- make discovery CLI inspection safe (#31787)
- trust account-authored Issue Sync TODO PRs
- preserve verified PR close on transient deferral
- preserve external Dependabot authority (#31778)
- release held product reservation slack (#31777)
- recover preserved releases with existing provenance PRs (#31768)

## [3.32.357] - 2026-09-11

### Changed

- Version bump and maintenance updates

## [3.32.356] - 2026-09-11

### Fixed

- guard issue-sync against deleted push refs
- respect issue-sync publication branch (#31745)

## [3.32.355] - 2026-09-10

### Fixed

- restore live readiness and merge recovery

## [3.32.354] - 2026-09-10

### Fixed

- conclude completed parent trackers

## [3.32.353] - 2026-09-10

### Added

- Add Hallmark-informed distinctive UI design
- correlate objective runtime evidence (#31726)

### Changed

- Documentation: record model effort evaluation (#31732)

## [3.32.352] - 2026-09-10

### Added

- add guarded Wasabi storage integration (#31719)

### Changed

- Maintenance: mark t18423 complete (pr:#31721 completed:2026-09-10) (#31720)
- Documentation: specify worker lease-attempt efficiency metrics

### Fixed

- fix Pulse session worker detection

## [3.32.351] - 2026-09-10

### Added

- add guarded IDrive e2 storage integration (#31704)
- add object storage helper foundation (#31695)

### Changed

- Maintenance: mark t18420 complete (pr:#31710 completed:2026-09-10) (#31708)
- Documentation: plan evidence-based effort and delegation optimisation
- Maintenance: mark t18418 complete (pr:#31695 completed:2026-09-09) (#31682)
- Maintenance: correct object storage task label mappings
- Maintenance: add object storage integration roadmap
- Maintenance: sync ref:GH#31676 to TODO.md (#31665)
- Tests: add opt-in Pulse launchd integration check (#31675)

### Fixed

- retry deferred feedback routes
- report unavailable evidence stage
- prevent false consolidation of fresh claimed issues
- retain escalation through inventory churn (#31707)
- resume preserved release tags before protected PR creation

## [3.32.350] - 2026-09-09

### Fixed

- keep Pulse discovery and PR verification productive
- enforce qlty regression quality gate

## [3.32.349] - 2026-09-09

### Fixed

- align Codacy drift telemetry with effective policy
- protect Pulse cooldown recovery windows
- preserve open issue-linked pull requests (#31661)

## [3.32.348] - 2026-09-09

### Fixed

- fix release-blocking js-yaml audit

## [3.32.347] - 2026-09-09

### Fixed

- fix Dependabot worker intake dispatch loops

## [3.32.346] - 2026-09-08

### Added

- add wait-aware bounded operation status

### Fixed

- propagate aidevops tool command failures
- recover direct-merge completion (#31642)

## [3.32.345] - 2026-09-08

### Fixed

- protect persistent OpenCode sessions from Pulse cleanup
- make merge PR listing deadline-aware
- ignore superseded Dependabot check cancellations (#31630)

## [3.32.344] - 2026-09-08

### Added

- complete approved maintainer review fixes

### Changed

- Maintenance: mark t18413 complete (pr:#31589 completed:2026-09-08) (#31591)

### Fixed

- downgrade stale progress advisory (#31626)
- allow trusted secretlint updates (#31624)
- trust React DOM Dependabot update (#31623)
- allow trusted React DOM type updates (#31619)
- trust Secretlint Dependabot updates (#31614)
- dispatch OpenCode canary reviews

## [3.32.343] - 2026-09-08

### Changed

- Documentation: document verified Codacy recovery boundaries

### Fixed

- provision legacy dashboard labels (#31586)
- reserve dashboard publication time (#31585)
- expose stale worker success rate caches (#31581)
- preserve trusted PRs from baseline CI debt (#31578)

## [3.32.342] - 2026-09-08

### Fixed

- preserve locked approval diagnostics (#31575)

## [3.32.341] - 2026-09-08

### Fixed

- recover quota during continuous traffic and preserve deferrals
- scope full-loop publication validators (#31569)

## [3.32.340] - 2026-09-08

### Added

- add local site inventory lookup (#31567)

### Fixed

- retain release tag identity through reconciliation
- use registered repository cwd (#31565)

## [3.32.339] - 2026-09-08

### Fixed

- recover missing release preparation safely
- protect bounded prelaunch lease handoff
- make sweep recovery purpose-led and owned

## [3.32.338] - 2026-09-08

### Changed

- Version bump and maintenance updates

## [3.32.337] - 2026-09-08

### Fixed

- match stable Pulse link during bundle activation

## [3.32.336] - 2026-09-07

### Fixed

- fix Pulse lifecycle and stale claim recovery
- preserve protected-main release descendants

## [3.32.335] - 2026-09-07

### Changed

- Documentation: improve SEO GEO entity evidence and experiment guidance
- Documentation: correct DataForSEO backlink exporter guidance

### Fixed

- extend SimpleX approval timeout to 12 hours
- recover durable raw PR creation
- recover reclaimed fenced release lanes
- preserve supervisor child failures (#31520)
- recover dead preparing release lanes
- classify stale queue progress ownership (#31518)
- keep daily sweep cadence independent of stall runs

## [3.32.334] - 2026-09-07

### Fixed

- fix worktree and pulse reliability
- align sweep recovery with verified delivery

## [3.32.333] - 2026-09-07

### Fixed

- bound rejected worker dependency provisioning attempts
- reject unsafe Ollama summary URL schemes
- preserve open PR progress (#31490)
- recover stalled Pulse runtime safely (#31488)

## [3.32.332] - 2026-09-07

### Changed

- Maintenance: sync GitHub issue state to TODO.md [skip ci]
- Maintenance: Reconcile verified prerequisite completion

### Fixed

- resume pinned snapshots with legacy authorization
- Limit prefetch fallback to failed repositories

## [3.32.331] - 2026-09-07

### Changed

- Documentation: Update README hero headline typography
- Maintenance: aggregate exact-tip release sources
- Performance: reduce operation-output and helper-discovery round trips (t18410)
- Maintenance: decompose Codacy recovery parent task

### Fixed

- Validate indented completion bookkeeping rows
- distinguish pulse ownership from explicit holds
- reclaim abandoned profile publication worktrees

## [3.32.330] - 2026-09-07

### Changed

- Maintenance: prepare exact-tip maintainer release aggregation
- Maintenance: aggregate verified maintainer batch release sources
- Documentation: add Hostinger multisite cron readiness guidance (#31446)

### Fixed

- resume bounded cleanup after slow repository operations
- bound binary review evidence
- bound and validate source request record reads
- fix source grant lifetime at human confirmation
- scope legacy task mappings by repository identity

## [3.32.329] - 2026-09-06

### Fixed

- Reuse fresh REST evidence for Pulse admission

## [3.32.328] - 2026-09-06

### Fixed

- fix approved manifest lookup across linked worktrees
- preserve public contracts and consolidation holds
- keep missing-config secretlint scans read-only

## [3.32.327] - 2026-09-06

### Changed

- Documentation: document Cloudflare crawler allow policy

### Fixed

- verify bounded operation supervisor execution (#31428)
- report worker productivity without triage inflation

## [3.32.326] - 2026-09-06

### Fixed

- handle Playwriter blank bootstrap safely

## [3.32.325] - 2026-09-06

### Fixed

- use available GitHub quota with adaptive admission

## [3.32.324] - 2026-09-06

### Added

- bounded canonical domain delegation profiles (#31400)

### Changed

- Maintenance: aggregate verified maintainer review release sources
- Maintenance: mark t18411 complete (pr:#31399 completed:2026-09-06) (#31397)
- Maintenance: mark t18407 complete (pr:#31388 completed:2026-09-06) (#31389)

### Fixed

- report detached recovery claims accurately
- validate untracked whitespace before staging
- order terminal blocker retries by timestamp and comment ID (#31414)
- defer unavailable author metadata without label mutations (#31415)
- deduplicate Claude proxy framework context (#31395)
- make session handoffs actionable (#31396)
- deduplicate README inventory fixtures (#31393)
- fence merges from release reservation (#31385)
- scope pending runtime risk to branch-owned changes (#31391)
- validate domain discovery views (#31388)

## [3.32.323] - 2026-09-06

### Fixed

- admit unchanged dispatch targets from lagging mirrors

## [3.32.322] - 2026-09-06

### Added

- Add opt-in Astra 240K compaction budget

## [3.32.321] - 2026-09-06

### Fixed

- preserve quota blockers in Pulse cycle health

## [3.32.320] - 2026-09-06

### Changed

- Documentation: establish compounding-value purpose (#31360)

### Fixed

- Bound and resume multi-repository stats work

## [3.32.319] - 2026-09-06

### Fixed

- Fix worker token expiry across runner timezones

## [3.32.318] - 2026-09-06

### Changed

- Documentation: Aggregate verified productivity release sources
- Refactor: Remove productivity recovery complexity regressions

### Fixed

- Keep Search quota exhaustion from freezing unrelated work
- Restore Pulse productivity and bounded REST recovery
- reconcile terminal full-loop status
- route Playwriter through scoped agent

## [3.32.317] - 2026-09-05

### Added

- Integrate pinned video-use runtime and render verification
- Add opt-in Blender Lab MCP support

### Changed

- Maintenance: refresh complete aggregation after #31336
- Documentation: prepare v3.32.317 release notes
- Refactor: simplify GitHub transport governor (GH#31324) (#31330)
- Tests: align worker-detection launch fixtures (#31318)
- Documentation: brief compounding-value architecture and execution roadmap
- Documentation: Document optional webhooks and contextual OS selection
- Refactor: simplify failed launch recovery recording

### Fixed

- fix secret inventory cleanup lifetime
- exclude runtime state from full-loop staging
- Verify successor ref absence before creation
- Normalize reserved intent for release successors
- propagate interactive claim failures (#31319)
- Preserve API deferral through full-loop verification
- Align hero and README with callable module inventory
- stabilize Qlty scan consensus (#31284)
- fix initial-model preference fallback
- Reject stale release aggregation merge bases

## [3.32.316] - 2026-09-05

### Fixed

- fix Codacy A-grade monitoring and maintenance safeguards

## [3.32.315] - 2026-09-05

### Changed

- Documentation: Use familiar terminology in hero labels
- Documentation: Refresh README counts and hero statistics

### Fixed

- preserve completed issue reconciliation (#31267)
- declare narrow complexity stall sweep scope (#31260)

## [3.32.314] - 2026-09-05

### Added

- add OAuth-backed FrontierHarness pilot and compaction results

### Fixed

- preserve peer observation uncertainty (#31247)
- refill rejected dispatch reservations (#31246)
- classify post-PR handoffs as non-failures (#31245)

## [3.32.313] - 2026-09-05

### Changed

- Documentation: Aggregate standard-tier release provenance

## [3.32.312] - 2026-09-05

### Changed

- Version bump and maintenance updates

## [3.32.311] - 2026-09-05

### Added

- Generate daily total contribution profile charts
- default thinking to Astra low with reasoning escalation

### Changed

- Documentation: aggregate authorized Astra thinking release
- Performance: Default routine releases to standard-tier execution
- Maintenance: mark t18401 complete (pr:#31200 completed:2026-09-05) (#31206)

### Fixed

- preserve TODO-sync trash recovery (#31217)
- Fix worktree fixture leaks and PR archive attribution

## [3.32.310] - 2026-09-05

### Changed

- Performance: Optimise delegation effort and refresh Astra pricing
- Documentation: split storage lifecycle architecture reference
- Maintenance: apply compatible GitHub Actions updates

### Fixed

- remove remaining Auggie MCP integrations
- fall back to gh auth for collaborator permissions (#31198)
- classify GitHub API deletions (#31193)
- preserve authorization-gap evidence (#31185)

## [3.32.309] - 2026-09-04

### Changed

- Maintenance: sync GitHub issue state to TODO.md [skip ci]

### Fixed

- redact named credentials across transcript hooks
- keep secret-get stdout clean (#31174)
- bind aggregation merge bodies to verified heads

## [3.32.308] - 2026-09-04

### Added

- make email facade exports explicit (#31160)
- add Codacy health telemetry (#31159)

### Changed

- Maintenance: mark t18397 complete (pr:#31160 completed:2026-09-04) (#31166)

### Fixed

- eliminate validated subprocess findings (#31163)

## [3.32.307] - 2026-09-04

### Added

- detect stale runner broker sessions (#31142)

### Changed

- Refactor: split recovery cache policy (#31141)
- Maintenance: mark t18395 complete (pr:#31142 completed:2026-09-04) (#31143)
- Refactor: simplify Tabby profile sync (#31138)
- Maintenance: sync ref:GH#31136 to TODO.md (#31137)
- Refactor: simplify command policy matchers (#31140)
- Refactor: simplify OpenAI provider auth flow (#31135)
- Refactor: simplify repository layout migration (#31128)
- Refactor: simplify MCP activation flow (#31127)
- Maintenance: record completion proof for PR #31118
- CI: advance deterministic Qlty CLI to 0.643.0

### Fixed

- preserve protected publication result (#31124)
- normalize failed legacy intent (#31121)
- reconcile signed merge summary bodies (#31114)
- make OpenCode generator help observational (#31111)

## [3.32.306] - 2026-09-04

### Added

- Add shared Gemini media browser agents

### Changed

- Maintenance: aggregate v3.32.306 release sources
- Documentation: Document Buzz organization project onboarding
- Documentation: document ranked YouTube description-link SEO experiments

### Fixed

- Report requested and native GPT image dimensions

## [3.32.305] - 2026-09-04

### Changed

- Documentation: define Buzz VA server architecture
- Documentation: document npm v12 security controls

### Fixed

- diagnose configured MCP versions (#31098)
- run quality sweep after health failure (#31089)

## [3.32.304] - 2026-09-04

### Fixed

- retain origin label failure diagnostics
- align OpenAI pool setup guidance
- fix guarded remote branch cleanup

## [3.32.303] - 2026-09-03

### Added

- add native GPT image output formats

### Changed

- Refactor: extract full-loop project validators (#31069)

### Fixed

- fix approval lifecycle label provisioning
- reject invalid OpenCode Bash workdirs
- refresh recovered PR metadata (#31071)
- retry transient OpenCode validation (#31060)
- Fix fast-uri high-severity audit failures

## [3.32.302] - 2026-09-03

### Fixed

- retry transient OpenCode validation (#31060)
- Fix fast-uri high-severity audit failures

## [3.32.301] - 2026-09-03

### Changed

- Version bump and maintenance updates

## [3.32.300] - 2026-09-03

### Changed

- Maintenance: aggregate v3.32.300 release sources

### Fixed

- trust fast-uri Dependabot update (#31046)

## [3.32.299] - 2026-09-02

### Added

- Add executable managed GitHub create subcommands

### Changed

- Maintenance: update IBM Plex Sans to 5.3.0
- Maintenance: update Hono to 4.13.5
- Maintenance: update compatible GitHub Actions dependencies
- Documentation: clarify extension QA capability routing (#31007)
- Maintenance: defer unsupported file-type major updates (#30992)

### Fixed

- ignore signature footer URLs in issue path extraction
- preserve source approvals across verified edits (#31040)
- bound verbose successful output (#31036)
- avoid redundant worktree claim after owner transfer
- serialize fallback credential updates
- normalize stdin body-file arrays in zsh (#31020)
- reclaim safe recovery caches within deadline
- preserve managed OpenCode web sessions safely
- trust Courier Prime Dependabot update (#31010)
- trust courier prime Dependabot update (#31005)
- trust Ubuntu Mono Dependabot update (#31001)
- trust Inter Dependabot update (#31000)
- trust Mohave Dependabot update (#30980)
- trust Mohave Dependabot update (#30982)
- trust Tilt Neon Dependabot update (#30978)

## [3.32.298] - 2026-09-01

### Fixed

- recognize protected release merge trees

## [3.32.297] - 2026-09-01

### Changed

- Documentation: bound recovery plans and follower-task classification
- Refactor: split dispatch assignment guards (#30938)

### Fixed

- close fixture dependencies (#30961)
- promote OpenCode 1.18.25 compatibility pin
- classify zero-worker active claims (#30954)
- narrow infrastructure advisory dispatch blocking
- prevalidate runtime-risk evidence before Git mutation
- fix trusted blocked release recognition
- fix simplification brief Files Scope
- exclude persistent dashboards from underfill (#30936)
- defer protected-branch TODO publication (#30935)

## [3.32.296] - 2026-08-31

### Changed

- Documentation: stage v3.32.296 release aggregation

### Fixed

- keep generated framework issue bodies public-safe
- preserve output finding category coverage
- report missing agent intent coverage
- expose mandatory discovery-tool readiness
- Block direct gh pr merge outside lifecycle helpers
- fail closed on malformed related files
- bind recovery claims to archive identity
- classify Secretlint scanner errors

## [3.32.295] - 2026-08-30

### Changed

- Documentation: stage v3.32.295 release aggregation
- Maintenance: sync ref:GH#30876 to TODO.md (#30869)
- Refactor: simplify deployment copy helper (#30883)

### Fixed

- honor prompt guard warning exits in body sync
- accept stdin body sentinel in platform helper
- recover disk capacity before dispatch block (#30895)
- verify Playwriter chat message authors (#30892)
- preserve held availability (#30893)
- let prompt guard scan read piped input
- fix merged receipt adoption query
- require write authority for remediation (#30890)
- keep inactive NMR holds report-only (#30889)
- prevent queue shortfall autofile loop (#30882)

## [3.32.294] - 2026-08-29

### Added

- add authenticated Playwriter relay lifecycle

### Fixed

- classify and escalate zero-candidate recovery cycles
- allow .nvmrc in root-file validation
- harden MCP diagnostics and pin Playwriter 0.5.0
- normalize repository routing in GitHub create wrappers
- gate eligible queue shortfall on live dispatch (#30852)

## [3.32.293] - 2026-08-28

### Fixed

- bound dependency traversal
- confine Playwright MCP artifacts
- type PR lookup uncertainty
- classify explicit pre-edit targets
- use immutable decline evidence
- converge reopened debt lifecycle
- shallow TODO sync clones (#30833)
- normalize reopened large-file debt labels (#30830)
- terminalize not-planned tasks (#30831)
- recognize canonical self-hosting scopes (#30834)
- make issue-sync first-match callers pipe-safe (#30832)
- reconcile abandoned worker attempts
- refresh idle supervisor dashboards hourly (#30813)

## [3.32.292] - 2026-08-27

### Added

- warn on oversized npm caches

### Fixed

- scan past blocked dispatch candidates (#30804)
- bound TODO sync retry budget (#30802)
- fix Pulse worktree precreation auth failures
- classify failed worker launches (#30798)
- classify triage comment write failures (#30796)
- recover external issue trust metadata (#30795)
- retry stale TODO sync snapshots (#30794)

## [3.32.291] - 2026-08-26

### Changed

- Maintenance: aggregate v3.32.291 release sources
- Documentation: tighten planning publication lifecycle (#30779)
- GH#30756 GH#30757 GH#30758: fix planning PR publication (#30771)
- Maintenance: mark t18307 complete (pr:#30760 completed:2026-08-26) (#30762)
- Refactor: extract approval continuity verification
- Maintenance: mark t18308 complete (pr:#30754 completed:2026-08-25) (#30745)
- Refactor: split merge worktree helpers (#30752)
- Maintenance: sync ref:GH#30708 to TODO.md (#30707)
- Maintenance: sync GitHub issue state to TODO.md [skip ci]

### Fixed

- bind approval continuity to stable timeline ordering
- restore sync-workflows apply privacy fixture
- prevent false complexity stall sweeps
- align simplification dispatch authority
- verify approvals before privileged retries
- preflight external PR approval authorities
- adopt verified fork cleanup receipts (#30754)
- trust Poppins dependency update (#30751)
- resolve trusted Secretlint update (#30743)
- trust Source Serif Dependabot update (#30739)
- allow trusted source-serif Dependabot updates (#30737)
- trust IBM Plex Serif Dependabot update (#30731)
- surface invalid model routing overrides (#30716)
- skip cooling providers in configured models (#30715)
- promote verified OpenCode 1.18.23 pin
- suppress incomplete dependency findings
- gate inactive launch accounting (#30698)
- gate pulse queue underfill on live dispatch (#30694)

## [3.32.290] - 2026-08-25

### Added

- initialize CodeGraph for dispatched worktrees
- automate exact-tip aggregation successors (#30669)

### Changed

- Maintenance: aggregate v3.32.290 release sources
- Tests: repair headless runtime completion tests
- Maintenance: mark t18305 complete (pr:#30653 completed:2026-08-24) (#30652)

### Fixed

- use PR base for merge hygiene checkout (#30670)
- make qlty scan uncertainty explicit (#30667)
- type Anthropic fallback credentials
- preserve auth failures as infrastructure retries
- bound failed singleflight lease reclaim

## [3.32.289] - 2026-08-24

### Added

- add trusted-local model replay posture
- harden historical model replay benchmark

### Changed

- Documentation: bind exact-tip release aggregation
- Documentation: bind exact-tip release aggregation
- Documentation: bind exact-tip release aggregation
- Documentation: bind exact-tip release aggregation (#30628)
- Performance: reduce dependency graph parsing in one jq pass

### Fixed

- detect env-prefixed gh writes
- bound merge writes and reconcile timeouts
- reconcile worker origin after watchdog recovery
- preserve substantive review decisions
- skip deleted shell files in release preflight
- allow explicit reserved release migration
- skip Renovate Dependency Dashboards
- preserve continuity across tier replacement
- trust native PR body closing targets
- admit trusted review repair candidates
- bound GitHub hot-path operations
- scope mirror provenance to helper workflows
- local-only routines repos never dispatched, scaffold discards user routines
- redact Google OAuth client secrets
- exempt CI and conflict repairs from PR backlog cap
- surface model replay egress failures
- preserve blocked worker outcomes (#30604)
- reject duplicate runtime bundle manifest keys (#30601)

## [3.32.288] - 2026-08-23

### Fixed

- separate update from source access privilege

## [3.32.287] - 2026-08-23

### Added

- add historical model replay benchmark (#30566)

### Changed

- Documentation: stage release aggregation

### Fixed

- preserve multiline secret injection

## [3.32.286] - 2026-08-23

### Changed

- Documentation: stage release aggregation
- Maintenance: mark t18302 complete (pr:#30535 completed:2026-08-21) (#30531)
- Refactor: reduce observability routing smells (#30553)
- Refactor: simplify tool outcome classification (#30554)
- Refactor: reduce observability file complexity (#30551)

### Fixed

- Trust active release signer for source access
- Bind GitHub App auth to worker Git transport

## [3.32.285] - 2026-08-22

### Fixed

- advertise public parent-status command (#30545)

## [3.32.284] - 2026-08-21

### Changed

- Documentation: stage v3.32.284 release aggregation

### Fixed

- explain cross-runner CI repair routing (#30539)

## [3.32.283] - 2026-08-21

### Added

- add ranked local domain opportunity reports (#30535)
- ingest Namecheap auctions

### Changed

- Refactor: reduce inventory parser complexity

### Fixed

- align OpenCode plugin with 1.18.21

## [3.32.282] - 2026-08-21

### Fixed

- stage isolated research agent

## [3.32.281] - 2026-08-21

### Added

- improve reliability-adjusted routing observability
- score exact-match domain candidates (#30522)

### Changed

- Maintenance: mark t18301 complete (pr:#30516 completed:2026-08-21) (#30518)

## [3.32.280] - 2026-08-21

### Added

- add manual Trends CSV imports (#30516)
- Align product-copy humanisation with medium-aware prose defaults
- add domain opportunity SQLite foundation (#30502)

### Changed

- Maintenance: mark t18296 complete (pr:#30502 completed:2026-08-21) (#30505)
- Documentation: update hosting provider recommendations

### Fixed

- Fix pulse CI repair lifecycle races
- eliminate Google Ads Qlty smell (#30515)
- fail planning publication closed (#30506)

## [3.32.279] - 2026-08-21

### Changed

- Refactor: reduce agent profile complexity (#30487)

### Fixed

- close superseded Dependabot source PRs

## [3.32.278] - 2026-08-20

### Changed

- Documentation: clarify approval versus dispatch readiness

### Fixed

- Fix annotated release tag parsing

## [3.32.277] - 2026-08-20

### Added

- classify tool outcomes
- add conversational search-intent evidence guidance

### Fixed

- fix duplicate task completion proof tokens
- defer consolidation for live claims (#30462)

## [3.32.276] - 2026-08-20

### Fixed

- add trust-gated CI repair-only routing
- ignore commented cross-account inherit examples
- preserve bounded recovery retention on sizing timeout
- bound shfmt provisioning (#30451)

## [3.32.275] - 2026-08-19

### Changed

- Maintenance: mark t18294 complete (pr:#30352 completed:2026-08-17) (#30347)

### Fixed

- bound unresolved relationship sync retries (#30438)
- allow trusted issue-sync PR merge (#30436)

## [3.32.274] - 2026-08-19

### Fixed

- trust Vite React Dependabot update (#30424)
- retain supported file-type runtime (#30422)
- trust Elysia Dependabot update (#30420)
- trust Vite Dependabot review gates (#30418)
- trust reviewed Actions Dependabot updates (#30391)

## [3.32.273] - 2026-08-18

### Changed

- Documentation: add GPUI desktop framework guidance

### Fixed

- preserve Dependabot maintainer holds (#30390)

## [3.32.272] - 2026-08-18

### Changed

- Maintenance: bump @fontsource/dm-mono from 5.2.7 to 5.3.0 (#30379)

### Fixed

- route Dependabot with paginated checks
- update trusted Hono Dependabot dependency (#30381)
- complete trusted TypeScript 7 upgrade (#30378)
- complete @types/bun dependency update
- trust safe types bun Dependabot updates
- resolve trusted Dependabot dm-sans intake (#30374)

## [3.32.271] - 2026-08-17

### Changed

- Documentation: clarify OpenCode Bash tool restrictions

### Fixed

- serialize Dependabot worker intake
- fail CI repair test on missing merge helper (#30369)
- route session miner actuation by framework marker
- qualify brief template references
- stop approval batches on shared outages

## [3.32.270] - 2026-08-17

### Changed

- Maintenance: publish approval outage hardening tasks

### Fixed

- Route stalled Dependabot PRs to worker intake
- recover stale worker sessions after DB seed failures
- validate approval lifecycle GitHub login (#30342)
- report retained pulse permission blockers (#30332)
- suppress approved lifecycle audit races (#30330)

## [3.32.269] - 2026-08-17

### Changed

- GH#30323 GH#30324 GH#30325: fix planning publication intent

## [3.32.268] - 2026-08-16

### Changed

- Performance: optimize pulse event classification

## [3.32.267] - 2026-08-16

### Changed

- Maintenance: complete t18244 bookkeeping

### Fixed

- provision managed labels before gh creates
- bound review-thread dispatch batches
- prevent unsafe OpenCode database vacuum
- handle unset OpenCode temp environment

## [3.32.266] - 2026-08-16

### Fixed

- deduplicate promoted completion criteria
- make generated briefs reader-first

## [3.32.265] - 2026-08-15

### Added

- add campaign growth orchestration (#30272)
- add privacy-safe marketing optimization (#30266)

### Changed

- Maintenance: prepare authorized release aggregation (#30303)
- Documentation: split performance plane reference (#30290)
- Refactor: restore Qlty baseline (#30273)
- Refactor: split campaign production contracts (#30264)

### Fixed

- preserve locked issue lifecycle authority
- keep linked PR conversations open (#30293)
- prevent adjective closing references (#30292)
- prevent stale recovery from displacing live interactive sessions
- permit explicit parent issue enrichment (#30289)
- suppress expected feedback redispatch alerts (#30283)

## [3.32.264] - 2026-08-15

### Changed

- Refactor: split marketing performance store persistence (#30257)
- Performance: bound release tag discovery latency in status and release guards

### Fixed

- reuse Hostinger SSH credentials across account sites

## [3.32.263] - 2026-08-14

### Changed

- Version bump and maintenance updates

## [3.32.262] - 2026-08-14

### Changed

- Documentation: stage refreshed v3.32.262 aggregation
- Documentation: add source-level external-tool evaluation guidance (#30240)
- Documentation: stage v3.32.262 release aggregation

### Fixed

- Fix snapshot linked-worktree classification
- isolate cross-repo summary stderr files (#30234)
- reconcile authorized direct no-release receipts

## [3.32.261] - 2026-08-14

### Added

- add social provider health

### Fixed

- stop retained-lock prelaunch claim storms
- allow headless prompt attachment reads
- fix auto-dispatch retry on locked issues
- fix canonical auth and signed tag recovery
- authorize no-release aggregate recovery

## [3.32.260] - 2026-08-14

### Fixed

- authorize no-release aggregate recovery

## [3.32.259] - 2026-08-14

### Added

- add Meta and TikTok publishing adapters (#30204)
- bridge campaign schedules to outbound queue (#30198)

### Changed

- Documentation: finalize CodeFactor fix release aggregation
- Documentation: aggregate release for CodeFactor clustering fix
- Maintenance: pin patched nanoid
- Documentation: aggregate release for same-name repo pulse fix

### Fixed

- fix conversation lock verification race
- preserve routed review dispatch after head changes
- prevent false CodeFactor systemic clusters
- harden continued worker sessions and databases
- preserve Remotion help behavior (#30194)
- preserve same-name repo pulse worker dispatch
- detect continued-session worker activity
- initialize fresh worker database schema

## [3.32.258] - 2026-08-13

### Changed

- Documentation: aggregate release for same-name repo pulse fix

### Fixed

- preserve Remotion help behavior (#30194)
- preserve same-name repo pulse worker dispatch
- detect continued-session worker activity

## [3.32.257] - 2026-08-13

### Added

- harden campaign asset provenance gates

### Fixed

- recover stale OpenCode pin repair locks
- split Remotion render contracts (#30175)

### Security

- freeze auto-dispatch issue instructions

## [3.32.256] - 2026-08-13

### Changed

- Version bump and maintenance updates

## [3.32.255] - 2026-08-13

### Added

- add campaign production manifests (#30162)
- add campaign research dossiers (#30158)
- add campaign intake contract (#30152)

### Fixed

- prevent Tabby profile config corruption
- isolate pinned OpenCode headless runtime
- isolate pinned OpenCode headless runtime
- preserve planning publication audit evidence (#30161)
- normalize legacy published release lanes

## [3.32.254] - 2026-08-13

### Added

- streamline review approvals

### Changed

- Documentation: document stale runner image recovery

### Fixed

- publish dashboard freshness before maintenance
- stop duplicate dashboard freshness incidents
- preserve canonical claim refresh continuity (#30130)
- serialize opencode pin repair for worker canaries (#30119)
- ignore historical supervisor dashboards (#30114) (#30123)
- bound dashboard activity helpers (#30122)
- preserve health dashboard refresh budget (#30113)
- prune closed NMR revalidation state
- propagate CI repair worker identity
- fix Linux Tabby config discovery
- persist hosted relationship progress
- recover exact failed launch attempts
- refresh priority dashboard before cache work (#30103)
- skip historical dashboard enumeration (#30104)
- prioritize supervisor dashboard refresh (#30099)
- preserve GH audit anomaly evidence (#30098)
- sanitize health dashboard publication (#30086)
- repair broken managed OpenCode shims (#30085)
- exclude OAuth auth-error providers from routing
- prioritize planning publication
- shorten safe release-lane recovery (#30067)

### Security

- preserve locked approval continuity (#30095)

## [3.32.253] - 2026-08-11

### Added

- add provenance-preserving content metadata subagent

### Fixed

- preserve merge cooldown diagnosis
- report pulse capacity from active workers and health fallback (#30031)
- preserve contributor issue origin provenance
- fix v3.32.252 aggregate provenance ordering

## [3.32.252] - 2026-08-11

### Added

- scope and reevaluate OpenCode safety pin

### Changed

- Tests: accept current Ajv dependency
- Documentation: restore AGENTS.md size ratchet
- Maintenance: sync GitHub issue state to TODO.md [skip ci]
- Tests: cover dashboard refresh before sweep timeout
- Refactor: simplify provider failure classifier (#30008)

### Fixed

- fix redundant merged-PR release authorization
- recover dispatch worktree capacity (#30042)
- normalize missing auto-dispatch tier labels (#30040)
- extend manual Issue Sync enrich timeout
- harden Issue Sync merge authority
- fix packaged OpenCode virtual argv import
- refresh dashboard before quality sweep
- coordinate exact-tip release merges (#30001)
- enforce interactive gh shim and privacy dependencies (#29999)
- validate aggregate release recovery (#30000)

## [3.32.251] - 2026-08-11

### Changed

- Performance: batch targeted relationship sync
- Tests: isolate cleanup archive CWD fixtures (#29955)

### Fixed

- trust generated Issue Sync review gates
- stream large worktree recovery plans
- guard OpenCode plugin import argv
- verify task counter-only pushes (#29951)

## [3.32.250] - 2026-08-10

### Added

- verify manual published release receipts (#29939)

### Fixed

- Fix symlinked OpenCode session recovery resolver
- suppress OAuth refresh failure storms (#29944)
- recover publication worktree cleanup (#29945)
- harden screen-time profile stats (#29943)
- normalize legacy reserved release intents (#29937)

## [3.32.249] - 2026-08-10

### Fixed

- recover reserved release lanes after aggregation (#29930)

## [3.32.248] - 2026-08-10

### Changed

- Refactor: reduce qlty complexity debt (#29918)
- Refactor: simplify ACP reply destination parsing (#29917)
- Tests: fix headless PR handoff fixtures (#29905)

### Fixed

- reduce session miner compression complexity (#29916)
- enforce public de-identification (#29911)
- bound Unicode arrows in brief transport checks (#29906)
- scope worker activity metrics by repo (#29904)
- Preserve proven existing worker signing
- release interactive-origin worker claims (#29901)

## [3.32.247] - 2026-08-10

### Changed

- Maintenance: Aggregate v3.32.247 release sources

## [3.32.246] - 2026-08-09

### Fixed

- omit empty launcher dry-run arguments (#29863)

## [3.32.245] - 2026-08-09

### Changed

- Version bump and maintenance updates

## [3.32.244] - 2026-08-09

### Changed

- Documentation: Document OmniRoute integration assessment

### Fixed

- verify full-loop audit handoffs (#29846)

## [3.32.243] - 2026-08-09

### Fixed

- enforce stats wrapper timeout (#29837)

## [3.32.242] - 2026-08-09

### Changed

- Version bump and maintenance updates

## [3.32.241] - 2026-08-09

### Changed

- Version bump and maintenance updates

## [3.32.240] - 2026-08-09

### Added

- add compact token report data (#29825)

### Fixed

- report observability token costs (#29823)
- deploy releases over validated ancestors

## [3.32.239] - 2026-08-08

### Added

- show delegated child counts in routing feedback (#29816)
- add compact worktree archives (#29807)

### Changed

- Documentation: route output-heavy subagent work (#29814)
- Documentation: refresh Cloudron official skills (#29811)

### Fixed

- expose existing Bun installs to workers (#29812)
- recover stale ownerless receipt locks (#29806)
- bound unknown REST progress (#29801)

## [3.32.238] - 2026-08-08

### Fixed

- auto-dispatch trusted quality audit findings
- serialize repository release lanes (#29797)

## [3.32.237] - 2026-08-08

### Fixed

- coalesce redundant dispatch lease renewal comments
- refresh existing routine schedule metadata (#29789)

## [3.32.236] - 2026-08-08

### Changed

- Maintenance: bump vite from 7.3.5 to 8.1.5
- Tests: Fix Actions saturation evidence fixtures

### Fixed

- Persist authoritative repository roles

## [3.32.235] - 2026-08-08

### Changed

- Maintenance: bump react and @types/react

### Fixed

- Restore strict broad-ratchet schema compatibility
- verify live Dependabot Bot identity
- Fix metadata-sensitive absolute Qlty scans
- accept quoted Dependabot dependency names

## [3.32.234] - 2026-08-08

### Changed

- Maintenance: bump @fontsource/source-sans-3 from 5.2.9 to 5.3.0
- Maintenance: bump @fontsource/zilla-slab from 5.2.8 to 5.3.0
- Maintenance: bump @fontsource/playpen-sans from 5.2.8 to 5.3.0
- Documentation: Remove stale recommendation task duplicate
- Maintenance: reconcile t18214 completion bookkeeping
- Documentation: Record recommendation guidance completion
- Documentation: split release publication controls index (#29760)
- Maintenance: reconcile t18211-t18213 completion bookkeeping
- Maintenance: track stale gh shim resolution follow-up
- Documentation: Prefer aidevops options in recommendations

### Fixed

- Reuse trusted Dependabot verification in full-loop merges
- Fix linked-worktree patch authorization in OpenCode
- preserve Pulse rate-limit override precedence (#29767)
- preserve held status during post-merge healing
- restore dependency update review coverage
- Resolve full-loop sibling gh shim (#29757)
- Suppress superseded review feedback

## [3.32.233] - 2026-08-07

### Changed

- Maintenance: sync GitHub issue state to TODO.md [skip ci]

### Fixed

- update Cloudron base image (#29741)
- Preserve explicit full-loop merge bodies
- reserve Pulse REST core quota (#29737)
- Harden npm and Bun dependency supply-chain controls
- Block direct Read access to root-managed snapshots
- make update help side-effect-free (#29722)
- Prevent stale debt issue recycling
- sign issue-close comments (#29716)
- keep unrelated tool updates explicit
- skip cost breaker for completed issues (#29713)
- distinguish unavailable contributor activity (#29664)
- trim deterministic projection tails
- dedupe stale deterministic task additions
- scope Qlty duplicate regressions (#29702)
- stabilize post-merge verification tests
- retry protected PR creation with SYNC_PAT

## [3.32.232] - 2026-08-07

### Changed

- Maintenance: Record merged completion proof

### Fixed

- route TODO publication through protected PRs (#29681)
- bound routed review supersession windows (#29678)

## [3.32.231] - 2026-08-07

### Added

- Add read-only Matrix team-interface adapter

### Fixed

- canonicalize source-access public keys

## [3.32.230] - 2026-08-07

### Added

- suppress Actions retries during provider incidents (#29662)
- add read-only Buzz team-interface adapter

### Fixed

- harden source-access privilege boundary
- route post-merge follow-ups through managed wrapper (#29666)
- expose exact memory ID recall (#29665)
- prevent bodyless parent closure (#29650)
- harden secret redaction and root lockfiles (#29659)
- distinguish audit visibility gaps (#29652)
- avoid tool-bin discovery reads (#29654)
- prevent pulse external-directory permission stalls (#29658)
- bootstrap Qlty in post-merge verification
- pin post-merge verification base ref (#29638)

## [3.32.229] - 2026-08-06

### Added

- add read-only team-interface runtime

### Changed

- Documentation: finalize source-access release aggregation provenance
- Documentation: bind final source-access release aggregation
- Documentation: record final source-access release aggregation
- Documentation: correct source-access release aggregation provenance
- Documentation: bind corrective source-access release aggregation
- Documentation: record corrective source-access release aggregation
- Documentation: bind source-access successor release aggregation
- Documentation: record source-access successor release aggregation
- Refactor: reduce source-access Qlty debt

### Fixed

- prevent stale Qlty remediation issues (#29633)

## [3.32.228] - 2026-08-06

### Added

- add sudo-signed temporary source-read approvals

### Fixed

- bootstrap post-merge verification dependencies (#29612)
- avoid quoted session risk false positives

## [3.32.227] - 2026-08-05

### Added

- Generate the canonical aidevops agent roster from discovery metadata

### Changed

- Documentation: prepare sudo auth release checkpoint
- Documentation: review community ASC skills 3.5.0 (#29598)
- Documentation: review asc-cli test isolation update (#29597)
- Maintenance: Record merged completion proof

### Fixed

- harden sudo approval auth recovery
- defer rate-limited GitHub releases
- stabilize Qlty similar-code scans (#29602)
- preserve post-merge verification results (#29601)
- accept deterministic equivalent official remotes
- accept successful stale release runs (#29583)
- Accept validated same-tree release preservation merge
- resolve deployed reusable workflow templates (#29579)
- add exact ID lookup to memory recall (#29578)
- clear stale terminal permission blockers (#29576)
- preserve audit snapshots across transport failures (#29571)
- exhaust audit REST capture fallback (#29569)
- isolate GH edit safety audit records (#29568)

## [3.32.226] - 2026-08-05

### Changed

- Documentation: add Buzz 0.5.5 publication checkpoint
- Documentation: record Buzz 0.5.5 release aggregation

### Fixed

- support Buzz 0.5.5 ACP reconciliation

## [3.32.225] - 2026-08-05

### Changed

- Documentation: Aggregate PR #29547 release provenance
- Documentation: Correct Buzz release aggregation trailers
- Documentation: Publish the provider-neutral team-interface mission plan

## [3.32.224] - 2026-08-05

### Changed

- Documentation: Aggregate PR #29538 release provenance

### Fixed

- preserve squash change categories (#29536)
- route interactive worker draft checkpoints (#29540)
- reconcile dependency holds and feedback claims (#29533)

## [3.32.223] - 2026-08-05

### Added

- define compatibility drift contracts (#29526)
- define safe reconciliation and rollback contracts (#29528)
- define adaptive ingress trust contracts (#29518)

### Fixed

- reconcile protected release supersession (#29529)
- recover split issue sync availability (#29525)

## [3.32.222] - 2026-08-04

### Added

- define isolated app-team manifests (#29510)

## [3.32.221] - 2026-08-04

### Added

- define team-interface core contracts (#29505)

### Fixed

- defer pending-publication orphan TODO seeding (#29489)
- make Cloudron monitor reset-aware (#29488)
- redact private repositories from audit alerts (#29486)
- harden failure miner event clustering (#29469)
- verify trusted NMR audit transitions (#29467)

## [3.32.220] - 2026-08-04

### Added

- add bounded beehiiv account collection (#29427)

### Changed

- Maintenance: update aiohttp to 3.14.3 (#29445)
- CI: add Ubuntu lifecycle smoke gate (#29433)

### Fixed

- update Vault cryptography dependency (#29446)

## [3.32.219] - 2026-08-03

### Added

- require platform fix regression evidence (#29421)

### Changed

- CI: gate Linux systemd regressions (#29420)
- Documentation: refine Cloudron packaging assessment guidance (#29409)

### Fixed

- separate task ID hook and transport timeouts (#29422)
- bootstrap linked worktree JavaScript dependencies (#29419)
- compare broad ratchets with merge base (#29407)
- diagnose headless prelaunch failures (#29391)
- retry zero-session review workers (#29390)

## [3.32.218] - 2026-08-03

### Changed

- Version bump and maintenance updates

## [3.32.217] - 2026-08-03

### Added

- add bounded Hashnode account collection (#29343)

### Changed

- Tests: isolate merge-stuck audit fixtures (#29380)
- Refactor: isolate hook status tool (#29370)
- Refactor: split OAuth pool account actions (#29367)
- Refactor: split OAuth auth hooks by provider (#29366)
- Refactor: share forum provider runtime (#29355)
- Refactor: reuse OAuth codec for GitHub page requests (#29348)
- Refactor: reuse shared Forem fixture reader (#29349)
- Refactor: deduplicate Mastodon page requests (#29351)
- Refactor: isolate pre-edit tool implementation (#29352)
- Documentation: record bounded Substack knowledge no-route (#29329)
- Refactor: reduce provider auth request complexity (#29306)
- Refactor: deduplicate Forem identity validation (#29295)
- Refactor: split OAuth pool health checks (#29293)
- Refactor: deduplicate Forem HTTP transport (#29290)
- Tests: expose profile README helper failures (#29277)
- Documentation: normalize changelog release spacing

### Fixed

- flag dual feedback stalls (#29369)
- prevent premature parent closure recommendations (#29344)
- discard failed GitHub identity output (#29316)
- preserve no-jq audit test shadow path (#29314)
- meter Pulse residual reads exactly (#29304)
- keep stall reviews out of complexity metrics (#29299)
- pass exact release tag during cleanup verification (#29281)
- suppress TODO deletion diagnostics (#29279)
- add portable live worker count (#29278)
- make Codacy chunked help set-u safe (#29275)
- preserve quota reclaim guard ownership (#29274)
- preserve releases through protected-main PRs (#29267)
- make dirty cleanup transactional (#29269)
- fail closed on mixed GH_DEBUG output (#29261)

## [3.32.216] - 2026-08-02

### Changed

- Version bump and maintenance updates

## [3.32.215] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.214] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.213] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.212] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.211] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.210] - 2026-08-01

### Added

- add safe WhatsApp knowledge ingestion (#29135)
- add safe local Signal knowledge ingestion (#29134)

### Changed

- Refactor: decompose headless runtime orchestration (#29137)
- Refactor: split headless runtime complexity (#29133)

### Fixed

- detect standalone signature markers (#29144)
- retry interactive maintainer gate statuses (#29143)

## [3.32.209] - 2026-08-01

### Changed

- Documentation: normalize changelog release spacing

## [3.32.208] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.207] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.206] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.205] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.204] - 2026-08-01

### Changed

- Version bump and maintenance updates

## [3.32.203] - 2026-07-31

### Added

- add read-only Bluesky account ingestion (#29061)

### Changed

- Maintenance: update simplification state registry

## [3.32.202] - 2026-07-31

### Changed

- Documentation: disposition Binance Square knowledge ingestion (#29067)
- Maintenance: sync ref:GH#29070 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- restore review thread mutations (#29059)
- restore Medium credential imports (#29056)
- filter addressed CodeRabbit feedback (#29055)

## [3.32.201] - 2026-07-31

### Added

- add bounded Pulse queue observability (#29032)

### Changed

- Maintenance: update simplification state registry
- Tests: align install-hooks managed Git fixture
- Maintenance: update simplification state registry
- Documentation: record post-deployment Pulse latency evidence (#29017)

## [3.32.200] - 2026-07-31

### Changed

- Tests: align managed Git safety fixture (#29005)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 51→49 (-2) [skip ci]
- Refactor: split ai research runtime (#28996)
- Maintenance: update simplification state registry
- Tests: restore Pulse worker-detection isolation (#28994)
- Refactor: reduce OAuth pool auth complexity (#28988)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 52→51 (-1) [skip ci]
- Refactor: split OAuth callback server (#28989)
- Maintenance: update simplification state registry

### Fixed

- scope canonical Git guard to managed repositories (#29001)
- filter expected approval audit transitions (#28998)
- bind cross-repository merge evidence (#28992)

## [3.32.199] - 2026-07-31

### Changed

- Maintenance: aggregate authorized maintainer-gating release
- Maintenance: update simplification state registry
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 53→52 (-1) [skip ci]
- Refactor: simplify Tabby profile synchronization (#28986)
- Refactor: split greeting responsibilities (#28985)
- Maintenance: update simplification state registry
- Maintenance: mark t18188 complete (pr:#28972 completed:2026-07-31) [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#28967 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t18187 complete (pr:#28961 completed:2026-07-31) [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#28957 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t18186 complete (pr:#28936 completed:2026-07-30) [skip ci]
- Maintenance: sync ref:GH#28934 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t18184 complete (pr:#28933 completed:2026-07-30) [skip ci]
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- resolve Reddit ingestion review findings (#28984)
- reconcile concurrent status writers (#28982)
- isolate routines publication from canonical guard (#28981)
- resolve matching canonical recovery remotes (#28974)
- preserve automatic dispatch continuation (#28977)
- keep check-workflows help side-effect-free (#28973)
- default solo-maintainer approvals to zero (#28972)
- preserve task completion guard compatibility (#28969)
- prevent stale pre-edit branch reuse (#28964)
- guard quota capture cleanup under nounset (#28960)
- scope pending permissions to worker sessions
- abort merge pass when GitHub auth is unavailable

## [3.32.198] - 2026-07-30

### Changed

- Maintenance: aggregate authorized compaction-continuity release
- Maintenance: update simplification state registry
- Maintenance: mark t18185 complete (pr:#28914 completed:2026-07-30) [skip ci]
- Maintenance: sync ref:GH#28912 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t18183 complete (pr:#28909 completed:2026-07-30) [skip ci]
- Maintenance: sync ref:GH#28907 to TODO.md [skip ci]
- Maintenance: mark t18182 complete (pr:#28905 completed:2026-07-30) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- dispatch exact-tag postflight (#28819)
- adopt externally merged cleanup receipts (#28915)
- isolate OpenCode setup fixture candidates (#28908)
- isolate simplification state publication (#28905)
- recover stale worker draft checkpoints (#28902)
- allow read-only diff-tree queries (#28903)
- isolate PR output from diagnostics (#28901)
- accept explicit no-required-check evidence (#28900)

## [3.32.197] - 2026-07-30

### Changed

- Maintenance: update simplification state registry

### Fixed

- dispatch before label maintenance
- preserve colon-qualified TODO labels (#28881)

## [3.32.196] - 2026-07-29

### Added

- define canonical omnichannel evidence contract

### Changed

- Maintenance: re-aggregate authorized repository-maintenance release
- Maintenance: aggregate authorized repository-maintenance release
- Maintenance: sync ref:GH#28872 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- restore native relationship mutations (#28870)

## [3.32.195] - 2026-07-29

### Changed

- Documentation: review Native SDK v0.6.2 (#28854)
- Maintenance: update simplification state registry

## [3.32.194] - 2026-07-29

### Changed

- Refactor: split worker launch helpers (#28845)

### Fixed

- refresh workflow rollouts from linked worktrees (#28848)

## [3.32.193] - 2026-07-29

### Changed

- Maintenance: aggregate authorized dispatch-fix release
- Refactor: split headless runtime database lifecycle (#28842)
- Maintenance: update simplification state registry
- Documentation: prepare release notes for dispatch fixes
- Maintenance: update simplification state registry

### Fixed

- correlate terminal dispatch evidence
- exclude pulse stage subshells from runtime audit (#28834)

## [3.32.192] - 2026-07-28

### Changed

- Maintenance: update simplification state registry

## [3.32.191] - 2026-07-28

### Changed

- Maintenance: update simplification state registry

## [3.32.190] - 2026-07-28

### Changed

- Maintenance: update simplification state registry
- Documentation: record safe Skool ingestion gap (#28802)

### Fixed

- bind dispatch precreation to finite owner
- converge terminal release cleanup receipts (#28806)

## [3.32.189] - 2026-07-28

### Added

- add Medium account archive ingestion (#28789)
- add release-only upstream watch mode (#28773)
- add bounded Meta account knowledge ingestion (#28765)
- add guarded LinkedIn account snapshots (#28753)
- add guarded X List collection (#28698)

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: mark t18181 complete (pr:#28773 completed:2026-07-28) [skip ci]
- Maintenance: sync ref:GH#28771 to TODO.md [skip ci]
- Maintenance: mark t18180 complete (pr:#28761 completed:2026-07-27) [skip ci]
- Tests: cover malformed triage metadata dispatch (#28761)
- Maintenance: update simplification state registry
- Tests: execute publication destination guards (#28760)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#28754 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- let non-WIP base drift reach normal rebase (#28776)
- bridge checkout-free planning publication to merge gate (#28772)
- pin OpenCode for headless workers (#28770)
- validate explicit squash merge subjects
- terminate MCP timeout process groups (#28767)
- clean up synchronous systemd service cgroups (#28764)
- make interactive start help terminal (#28749)
- enforce exact post-merge deployment provenance (#28726)
- avoid synthetic issue-sync refs (#28734)

## [3.32.188] - 2026-07-27

### Changed

- Maintenance: mark t18179 complete (pr:#28735 completed:2026-07-27) [skip ci]

### Fixed

- harden sandboxed triage review isolation (#28735)

## [3.32.187] - 2026-07-27

### Added

- add forensic OCR repair for mirrored and rotated PDFs (#28730)

### Changed

- Maintenance: update simplification state registry
- Documentation: record release controls activation (#28732)
- Maintenance: update simplification state registry
- Documentation: preserve reusable tooling capabilities (#28731)

## [3.32.186] - 2026-07-27

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- reconcile verified NMR approval races (#28723)
- recover authorized releases after intervening main commits (#28720)
- tolerate delayed Pulse launchd starts (#28719)
- route PR conversation locks through gh pr (#28718)
- clean stale pulse benign-block ledgers (#28716)

## [3.32.185] - 2026-07-27

### Fixed

- preserve issue publication and normalize dispatch labels (#28715)
- verify direct PR repair targets (#28714)
- reconcile unscoped permission blockers (#28709)
- enforce framework bug brief validation (#28712)

## [3.32.184] - 2026-07-27

### Changed

- Documentation: remove deprecated osgrep guidance (#28708)
- Maintenance: sync ref:GH#28705 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- fail closed on external issue trust gates (#28711)
- migrate actions to Node 24 runtimes (#28693)
- remove unused Reddit stream imports (#28688)

## [3.32.183] - 2026-07-26

### Changed

- Version bump and maintenance updates

## [3.32.182] - 2026-07-26

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Refactor: isolate hook file inspection (#28651)
- Documentation: refresh static star history
- Maintenance: update simplification state registry

### Fixed

- bound issue-brief transport terms (#28678)
- reconcile superseded CodeRabbit review blocks (#28680)
- publish routines scaffold without canonical mutation (#28652)

## [3.32.181] - 2026-07-26

### Added

- add guarded X social adapter (#28603)
- add authorized knowledge corpus catalog (#28591) (#28592)
- prototype one-owner server-backed Desktop/TUI continuity (#28054)
- add exact GitHub quota evidence (#28563)

### Changed

- Maintenance: update simplification state registry
- Maintenance: reconcile t18177 task completion (#28638)
- Maintenance: update simplification state registry
- Maintenance: mark t18178 complete (pr:#28634 completed:2026-07-25) [skip ci]
- Maintenance: sync ref:GH#28632 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#28627 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Refactor: preserve context semantics across workload routing (#28593)
- Maintenance: update simplification state registry
- Documentation: enable social phase bootstrap (#28590)
- Documentation: plan secure social knowledge corpora (#28588)
- Maintenance: sync ref:GH#28587 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Documentation: clarify self-improvement auto-dispatch boundary (#28583)
- Maintenance: sync ref:GH#28582 to TODO.md [skip ci]
- Maintenance: mark t18173 complete (pr:#28581 completed:2026-07-24) [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t18174 complete (pr:#28578 completed:2026-07-24) [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#28577 to TODO.md [skip ci]
- Maintenance: sync ref:GH#28575 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- validate causal reports and preserve model attribution (#28648)
- preserve untracked state during canonical updates (#28643)
- prevent stale TODO mapping merges (#28641)
- refresh merge scheduler in Pulse setup scope (#28637)
- persist merge scheduler environment overrides (#28636)
- avoid synthetic zero-frame quota attempts (#28631)
- accept verified cross-repository blockers (#28626)
- make interactive claims ownership-aware (#28623)
- skip NMR guidance for locked issues (#28610)
- make interactive issue takeover transactional (#28601)
- validate runtime risk before remote mutation (#28595)
- isolate forge projection checkout token (#28589)
- validate commit-and-pr metadata before mutation (#28585)
- exclude operational review comments from consolidation (#28581)
- enforce review worker terminal-state contract (#28579)
- preserve issue-sync shim PATH precedence (#28578)
- harden PR title trust boundaries (#28573)
- report project context scaffold failures (#28462)
- harden review thread snapshot parsing (#28562)

## [3.32.180] - 2026-07-24

### Changed

- Maintenance: mark t18172 complete (pr:#28561 completed:2026-07-24) [skip ci]
- Documentation: clarify Cloudron package repository links (#28561)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#28559 to TODO.md [skip ci]

## [3.32.179] - 2026-07-24

### Fixed

- use package names in Cloudron update issues (#28558)

## [3.32.178] - 2026-07-24

### Changed

- Maintenance: sync ref:GH#28556 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- CI: migrate actions to Node.js 24 runtimes (#28553)
- Maintenance: update simplification state registry

### Fixed

- use parse-safe Cloudron promotion options (#28557)
- persist detached release receipts (#28552)

## [3.32.177] - 2026-07-24

### Fixed

- prevent recursive supervisor routine (#28545)

## [3.32.176] - 2026-07-24

### Changed

- Documentation: standardize Cloudron community publishing (#28547)
- Maintenance: sync ref:GH#28546 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.32.175] - 2026-07-23

### Changed

- Maintenance: update simplification state registry

## [3.32.174] - 2026-07-23

### Fixed

- allow canonical diff-files queries (#28539)

## [3.32.173] - 2026-07-23

### Changed

- Maintenance: update simplification state registry

### Fixed

- harden lifecycle evidence and routine scheduling (#28537)
- reconcile published release receipts (#28536)

## [3.32.172] - 2026-07-23

### Changed

- Maintenance: update simplification state registry

## [3.32.171] - 2026-07-23

### Changed

- Maintenance: update simplification state registry

### Fixed

- load Homebrew packaged CLI modules (#28533)

## [3.32.170] - 2026-07-23

### Added

- manage README star history and attribution (#28530)

### Changed

- Maintenance: update simplification state registry

### Fixed

- verify updater against active runtime bundle (#28529)

## [3.32.169] - 2026-07-23

### Added

- generate static star history chart (#28525)

### Changed

- Maintenance: update simplification state registry
- Documentation: replace broken Star History chart (#28520)

### Fixed

- harden worker activity stats parsing (#28523)

## [3.32.168] - 2026-07-23

### Fixed

- repair Remotion chapter references (#28518)

## [3.32.167] - 2026-07-22

### Added

- add managed Cloudron package lifecycle automation (#28500)

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- tighten DNS scanning and parent sync (#28512)
- recover converged stale canonical rebases (#28510)
- make enrichment assignment guards read-only (#28509)
- distinguish relationship sync outcomes (#28504)
- pin generated Cloudron release caller (#28502)

## [3.32.166] - 2026-07-22

### Changed

- Maintenance: update simplification state registry
- Documentation: add README provenance footer guidance (#28492)

### Fixed

- align Pulse evidence cutoff timestamps (#28495)

## [3.32.165] - 2026-07-22

### Changed

- Maintenance: update simplification state registry
- Maintenance: mark t18169 complete (pr:#28488 completed:2026-07-22) [skip ci]
- Maintenance: sync ref:GH#28487 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Tests: split headless runtime test suite (#28478)
- Refactor: split worker preparation helpers (#28479)
- Maintenance: update simplification state registry

### Fixed

- bound issue sync list reads (#28490)
- make generated Markdown default-lint clean (#28488)
- handle init help and missing gitignore (#28486)
- isolate full-loop merge test fixtures (#28480)
- extend checkpoint-safe headless sandbox timeout (#28475)

## [3.32.164] - 2026-07-22

### Changed

- Maintenance: mark t18164 complete (pr:#28393 completed:2026-07-22) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- reuse semantic blocker resolution in merge workflow (#28470)
- recover broken audit chains without rewriting evidence (#28392)
- repair targeted forge event projections (#28468)

## [3.32.163] - 2026-07-22

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- pin Qlty installer version (#28455)
- accept generated HTML in brief readiness (#28450)
- resolve completion blockers semantically (#28448)
- restore deployed wrapper shim discovery (#28445)
- reconcile Pulse launchd replacements (#28441)
- resolve safety policy checker fallbacks (#28435)
- classify review scanner launch failures (#28432)
- stream Pulse bot-activity snapshots (#28429)
- resolve trusted review authors through REST (#28428)

## [3.32.162] - 2026-07-21

### Changed

- Maintenance: update simplification state registry
- Documentation: review community asc skill refresh (#28417)
- Maintenance: update simplification state registry
- Maintenance: mark t18168 complete (pr:#28397 completed:2026-07-21) [skip ci]
- Refactor: split pulse diagnose helpers (#28395)
- Maintenance: sync ref:GH#28396 to TODO.md [skip ci]
- Maintenance: mark t18166 complete (pr:#28388 completed:2026-07-21) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- fetch review heads outside canonical checkouts (#28421)
- recover stuck review-thread remediation (#28414)
- separate compaction operational sections (#28409)
- preserve created claim issue refs (#28403)
- classify complete validator branch ranges (#28405)
- classify merge-stuck outage fingerprints (#28402)
- normalize stuck merge checks and TODO guard baselines (#28390)
- stabilize pulse cycle-health fixtures (#28388)
- fail closed on issue-sync completion evidence (#28389)

## [3.32.161] - 2026-07-21

### Changed

- Version bump and maintenance updates

## [3.32.160] - 2026-07-21

### Changed

- Maintenance: mark t18167 complete (pr:#28384 completed:2026-07-20) [skip ci]
- Maintenance: sync ref:GH#28382 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t18165 complete (pr:#28375 completed:2026-07-20) [skip ci]
- Maintenance: sync ref:GH#28376 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Tests: harden maintainer gate fixtures (#28365)
- Maintenance: sync ref:GH#28361 to TODO.md [skip ci]
- Tests: harden init project context assertions (#28343)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- bound Pulse paginated API reads (#28323) (#28380)
- propagate PR handoff classifier failures (#28373)
- clean up supersession refs on return (#28345)
- preserve project context on write failures (#28344)

## [3.32.159] - 2026-07-20

### Changed

- Tests: configure convergence fixture remote with git (#28342)
- Documentation: clarify WP-CLI precise mode (#28341)
- Maintenance: update simplification state registry

### Fixed

- make canonical updates shim-safe (#28333)
- archive OpenCode 1.18.3 session graph (#28332)
- transfer dispatch precreate ownership atomically (#28331)

## [3.32.158] - 2026-07-20

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- preserve pinned full-loop wrapper trust (#28310)
- allow canonical rev-list queries (#28321)

## [3.32.157] - 2026-07-20

### Added

- scaffold deployment and WordPress contexts (#28300)

### Changed

- Maintenance: ratchet QLTY_SMELL_THRESHOLD 54→53 (-1) [skip ci]
- Refactor: simplify recovery payload validation (#28299)
- Maintenance: sync ref:GH#28313 to TODO.md [skip ci]
- Maintenance: mark t18163 complete (pr:#28246 completed:2026-07-19) [skip ci]
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 56→54 (-2) [skip ci]
- Refactor: simplify session continuation guard (#28288)
- Maintenance: update simplification state registry

### Fixed

- restore exact-zero prefetch predicate (#28312)
- classify unreadable proc cwd owners (#28308)
- authorize linked-worktree patch targets (#28305)
- clear stale local-only repo state (#28311)
- label routine tracking issues at creation (#28266)
- stabilize Qlty cache-sensitive scans (#28268)
- persist pulse merge recovery before watchdog timeout (#28286)
- preserve cross-user inventory leases (#28277)
- harden simplification branch fallback (#28275)

## [3.32.156] - 2026-07-19

### Changed

- Maintenance: update simplification state registry

### Fixed

- localize headless runtime test mock parameters (#28274)
- preserve merged issue completion evidence (#28267)

## [3.32.155] - 2026-07-19

### Added

- add GitHub API efficiency evidence sidecars (#28261)

### Changed

- Maintenance: ratchet QLTY_SMELL_THRESHOLD 57→56 (-1) [skip ci]

### Fixed

- enforce signed merge summary posting (#28259)
- harden pulse prefetch JSON parsing (#28258)
- guard pulse snapshot command argument (#28257)

## [3.32.154] - 2026-07-19

### Changed

- Maintenance: update simplification state registry

### Fixed

- guard standalone pulse mocks against unset args (#28255)
- parse pulse PR coordinates once (#28256)

## [3.32.153] - 2026-07-19

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Documentation: adopt serve-sim preview launch options (#28236)
- Documentation: adopt asc cli resolution center release (#28232)
- Documentation: review App Store Connect community skills refresh (#28230)

### Fixed

- recover worker finalization and clarify shell policy (#28244)
- scope compaction quality gates to repositories (#28233)
- load standalone pulse merge dependencies (#28240)
- publish simplification state checkout-free (#28228)
- use stable review scanner path (#28224)

## [3.32.152] - 2026-07-18

### Fixed

- reject stale runtime bundles and recover idle tabs (#28217)

## [3.32.151] - 2026-07-18

### Changed

- Refactor: simplify compaction event handling (#28098)

### Fixed

- audit pulse snapshot failures (#28215)
- use portable linked issue whitespace matching (#28193)
- guard MCP health test sandbox path (#28085)
- make qlty scan counts deterministic (#28181)
- handle missing HOME in runtime status (#28118)

## [3.32.150] - 2026-07-18

### Changed

- Maintenance: sync ref:GH#28203 to TODO.md [skip ci]

### Fixed

- recover pulse merge progress signals (#28205)
- handle CRLF supersedes markers (#28194)

## [3.32.149] - 2026-07-18

### Added

- bound unreferenced runtime bundle storage (#28158)
- add fail-closed storage inventory reporting (#28156)

### Changed

- Tests: clarify pulse merge metadata fixtures (#28146)
- Documentation: define bounded storage lifecycle architecture (#28154)
- Maintenance: sync ref:GH#28152 to TODO.md [skip ci]
- Maintenance: sync ref:GH#28151 to TODO.md [skip ci]
- Maintenance: sync ref:GH#28150 to TODO.md [skip ci]
- Maintenance: sync ref:GH#28149 to TODO.md [skip ci]
- Maintenance: mark t18155 complete (pr:#28143 completed:2026-07-18) [skip ci]

### Fixed

- recover stale worker DB replay locks (#28182)
- harden autoagent metric fallbacks (#28180)
- tolerate unset autoagent test cleanup root (#28179)
- normalize OpenCode temporary roots (#28159)
- block merges on required human threads (#28157)
- keep bundle detection cache outside repositories (#28148)
- merge worker SQLite graphs by column name (#28147)
- harden autoagent experiment reliability (#28143)

## [3.32.148] - 2026-07-18

### Changed

- Maintenance: mark t18156 complete (pr:#28144 completed:2026-07-17) [skip ci]
- Maintenance: sync ref:GH#28141 to TODO.md [skip ci]
- Maintenance: sync ref:GH#28140 to TODO.md [skip ci]
- Maintenance: sync ref:GH#28139 to TODO.md [skip ci]
- Maintenance: mark t18154 complete (pr:#28137 completed:2026-07-17) [skip ci]
- Tests: follow split helper ownership paths (#28137)
- Maintenance: sync ref:GH#28133 to TODO.md [skip ci]

### Fixed

- restore OpenCode tab status lifecycle (#28144)
- fail closed on ambiguous PR repair routing (#28142)
- avoid large approval JSON in argv (#28138)
- preserve host process temp directories (#28136)
- reset review escalation after new commits (#28132)
- escape routine systemd commands correctly (#28131)
- classify Ruby changes in complexity gate (#28129)
- record portable audit lock owner pid (#28126)
- retain issue identity in worktree ownership (#28120)
- exclude native preflight failures from transport counts (#28117)

## [3.32.147] - 2026-07-17

### Fixed

- reject temporary OpenCode shim targets (#28115)

## [3.32.146] - 2026-07-17

### Changed

- Maintenance: sync ref:GH#28112 to TODO.md [skip ci]
- Documentation: clarify empty JSON parameter defaults (#28106)

### Fixed

- enforce active runtime bundle convergence (#28103)
- bound Pulse idle available-work queries (#28083)
- harden localdev proxy generation (#28078)

## [3.32.145] - 2026-07-17

### Changed

- Maintenance: ratchet QLTY_SMELL_THRESHOLD 59→57 (-2) [skip ci]
- Refactor: simplify shell environment projection (#28077)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 61→59 (-2) [skip ci]

### Fixed

- harden worker launch evidence (#28067)

## [3.32.144] - 2026-07-17

### Changed

- Refactor: simplify session status event dispatch (#28072)

## [3.32.143] - 2026-07-17

### Added

- start active tab status on first message (#28069)

## [3.32.142] - 2026-07-17

### Changed

- Tests: deduplicate authorization assertions (#28058)

### Fixed

- harden PR origin label readback (#28053)

## [3.32.141] - 2026-07-17

### Changed

- Maintenance: mark t18152 complete (pr:#28045 completed:2026-07-17) [skip ci]

### Fixed

- preserve dispatch identity during REST outages (#28057)

## [3.32.140] - 2026-07-16

### Added

- add owner-safe saved-profile server reuse (#28043)

### Changed

- Maintenance: sync ref:GH#28044 to TODO.md [skip ci]

### Fixed

- support older Git in workflow sync (#28041)

## [3.32.139] - 2026-07-16

### Changed

- Maintenance: mark t18151 complete (pr:#28037 completed:2026-07-16) [skip ci]
- Maintenance: sync ref:GH#28032 to TODO.md [skip ci]

### Fixed

- resolve maintenance pulse helper from script directory (#28039)
- add audited canonical fast-forward (#28037)
- make dry-run observational and restore Desktop DB isolation (#28036)
- recover durable PR origin labels (#28035)

## [3.32.138] - 2026-07-16

### Added

- show retrying OpenCode tabs in red (#28030)

### Changed

- Documentation: default empty objective arrays in brief (#28024)

### Security

- reap cancelled subagents before returning (#28027)

## [3.32.137] - 2026-07-16

### Added

- show permission waits in OpenCode tab status (#28023)

### Fixed

- align sandboxed triage prompt fields (#28020)

### Security

- require authorization for GitHub account mutations (#28021)
- stop completed child compaction resumes (#28017)

## [3.32.136] - 2026-07-16

### Added

- use compact emoji tab status indicators (#28006)

### Changed

- Maintenance: mark t18150 complete (pr:#28006 completed:2026-07-16) [skip ci]
- Maintenance: sync ref:GH#28005 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27989 to TODO.md [skip ci]
- Maintenance: mark t18145 complete (pr:#27990 completed:2026-07-16) [skip ci]

### Fixed

- use active Bash for issue sync (#28004)

## [3.32.135] - 2026-07-16

### Changed

- Maintenance: sync ref:GH#27993 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27992 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27991 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27989 to TODO.md [skip ci]

## [3.32.134] - 2026-07-16

### Fixed

- isolate pulse TODO reconciliation (#27977) (#27988)
- isolate workflow sync mutations (#27980) (#27987)

## [3.32.133] - 2026-07-16

### Changed

- Maintenance: mark t18143 complete (pr:#27974 completed:2026-07-16) [skip ci]
- Maintenance: sync ref:GH#27972 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27972 to TODO.md [skip ci]

### Fixed

- ignore dependency-bump changelog references (#27950)
- recover exact telemetry after abandoned locks (#27979)
- log pulse merge safety failures (#27975)
- make issue reviews root-cause-first (#27971)
- honor configurable MCP inspector ports (#27974)

## [3.32.132] - 2026-07-16

### Changed

- Maintenance: mark t18142 complete (pr:#27969 completed:2026-07-16) [skip ci]
- Maintenance: mark t18141 complete (pr:#27968 completed:2026-07-16) [skip ci]
- Maintenance: sync ref:GH#27967 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27966 to TODO.md [skip ci]

### Fixed

- validate MCP health service identity (#27969)
- preserve objective input indices (#27958)
- derive dashboard websocket URL from page (#27956)
- preserve API gateway curl failures (#27954)

## [3.32.131] - 2026-07-16

### Changed

- Maintenance: mark t18139 complete (pr:#27951 completed:2026-07-16) [skip ci]

## [3.32.130] - 2026-07-16

### Changed

- Maintenance: mark t18140 complete (pr:#27943 completed:2026-07-16) [skip ci]
- Maintenance: sync ref:GH#27942 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27939 to TODO.md [skip ci]

### Fixed

- harden local OpenCode server access (#27943)
- preserve tracked project configs during updates (#27937)

## [3.32.129] - 2026-07-16

### Fixed

- preserve interactive lockdown claims (#27934)
- harden dispatch and recovery workflows (#27933)

## [3.32.128] - 2026-07-16

### Changed

- Maintenance: sync ref:GH#27907 to TODO.md [skip ci]

### Fixed

- reconcile worker attempt outcomes before retry routing (#27924)
- publish planning files to new branches (#27923)
- recognize issue references exactly (#27921)
- target pre-edit checks to worktrees (#27919)
- allow aidevops temp body files (#27918)
- finalize WIP history before PR creation (#27917)
- treat skipped checks as neutral (#27916)
- harden model routing migration diagnostics (#27900)
- preserve plist overrides across runtime bundles (#27899)
- gate ruleset auto merge fallback (#27891)
- resolve pulse diagnostic default branch (#27889)
- include complete review thread commands (#27887)

## [3.32.127] - 2026-07-15

### Changed

- Maintenance: mark t18135 complete (pr:#27876 completed:2026-07-15) [skip ci]
- Maintenance: mark t18134 complete (pr:#27875 completed:2026-07-15) [skip ci]

### Fixed

- keep consolidation tasks dispatchable (#27883)
- bypass gh shim during privacy probes (#27876)
- recognize lowercase closed issue state (GH#27869) (#27872)
- clean up replaced update-check test roots (#27842)

## [3.32.126] - 2026-07-15

### Fixed

- reject orphan issue mappings during forge events (#27867)
- allow independent general path verification (#27860)
- bind zombie reaping to verified merged PR (#27864)

## [3.32.125] - 2026-07-15

### Changed

- Maintenance: sync ref:GH#27863 to TODO.md [skip ci]
- Maintenance: mark t18136 complete (pr:#27852 completed:2026-07-15) [skip ci]
- Maintenance: sync ref:GH#27851 to TODO.md [skip ci]

### Fixed

- prevent cross-install upstream-watch duplicates (#27857)

## [3.32.124] - 2026-07-15

### Changed

- Version bump and maintenance updates

## [3.32.123] - 2026-07-15

### Added

- measure exact GitHub transport attempts (#27798)

### Changed

- Maintenance: sync ref:GH#27821 to TODO.md [skip ci]

## [3.32.122] - 2026-07-15

### Fixed

- parameterize worktree owner claims (#27819)
- preserve startup status during updates (#27820)

## [3.32.121] - 2026-07-15

### Changed

- Maintenance: ratchet QLTY_SMELL_THRESHOLD 64→61 (-3) [skip ci]
- Maintenance: sync ref:GH#27777 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27776 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27774 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27772 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27771 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27770 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27769 to TODO.md [skip ci]

### Fixed

- respect declared dispatch footprint intent (#27795)
- harden dependency normalization environment handling (#27783)

## [3.32.120] - 2026-07-15

### Changed

- Documentation: standardize App Store Connect terminology and repair Qlty debt (#27747)

### Fixed

- require corroborated failure miner infrastructure evidence (#27748)
- emit one startup toast per session (#27743)
- couple reusable workflow helper provenance (#27741)
- quote review bot suffix portably (#27735)
- reclassify workflow sync after refresh (#27736)

## [3.32.119] - 2026-07-15

### Added

- add bounded worker blocker logging (#27733)

### Changed

- Maintenance: sync ref:GH#27732 to TODO.md [skip ci]
- Tests: resolve planning publisher commands portably (#27709)

### Fixed

- harden pulse worker completion lifecycle (#27722)
- protect managed workers from generic process guard (#27717)
- stop exit-78 retries for completed workers (#27716)
- match pulse repository slugs case-insensitively (#27715)
- resolve DSPy helper from install directory (#27707)

## [3.32.118] - 2026-07-14

### Changed

- Maintenance: sync ref:GH#27688 to TODO.md [skip ci]

### Fixed

- fence task projection publication (#27691)
- normalize authenticated forge event ingestion (#27690)

## [3.32.117] - 2026-07-14

### Fixed

- stop workers from staying alive polling after PR creation (GH#27658) (#27659)
- secure DSPy disk cache (#27684)

## [3.32.116] - 2026-07-14

### Changed

- Documentation: route pending full-loop checks through wait helper (#27681)
- Refactor: streamline approval review helpers (#27680)

### Fixed

- parse paginated maintainer approvals safely (#27682)

## [3.32.115] - 2026-07-14

### Changed

- Version bump and maintenance updates

## [3.32.114] - 2026-07-14

### Changed

- Version bump and maintenance updates

## [3.32.113] - 2026-07-14

### Changed

- Tests: cover Linuxbrew in CLI convergence PATH (#27670)

### Fixed

- allow canonical ls-remote diagnostics (#27677)
- propagate critical postflight failures (#27651)

## [3.32.112] - 2026-07-14

### Fixed

- preserve NMR labels on approval API errors (#27614)

## [3.32.111] - 2026-07-14

### Changed

- Version bump and maintenance updates

## [3.32.110] - 2026-07-14

### Changed

- Maintenance: update simplification state registry

### Fixed

- preserve labels on maintainer-gate API errors (#27612)

## [3.32.109] - 2026-07-14

### Changed

- Maintenance: sync ref:GH#27585 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27574 to TODO.md [skip ci]

### Fixed

- avoid false t18121 dependency (#27603)
- harden draft checkpoint lifecycle (#27601)
- resolve active OpenCode session output (#27598)

## [3.32.108] - 2026-07-14

### Fixed

- regenerate config after incremental deploy (#27573)

## [3.32.107] - 2026-07-14

### Fixed

- guard OpenCode command model tiers (#27571)

## [3.32.106] - 2026-07-13

### Changed

- Maintenance: update simplification state registry

### Fixed

- return success after command generation (#27569)

## [3.32.105] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.104] - 2026-07-13

### Fixed

- keep issue reviews in parent session (#27566)

## [3.32.103] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.102] - 2026-07-13

### Changed

- Maintenance: sync ref:GH#27564 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27560 to TODO.md [skip ci]
- Tests: short-circuit absent fixture git (#27553)

### Fixed

- scope postflight to release-owned checks (#27559)

## [3.32.101] - 2026-07-13

### Fixed

- skip jq for empty approval reviews (#27532)

## [3.32.100] - 2026-07-13

### Changed

- Maintenance: sync ref:GH#27529 to TODO.md [skip ci]

## [3.32.99] - 2026-07-13

### Fixed

- safely parse trusted approval reviews (#27521)

## [3.32.98] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.97] - 2026-07-13

### Changed

- Performance: reduce issue mapping jq processes (#27512)

## [3.32.96] - 2026-07-13

### Fixed

- make manual dispatch guidance tier-based (#27511)

## [3.32.95] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.94] - 2026-07-13

### Changed

- Maintenance: sync ref:GH#27503 to TODO.md [skip ci]

### Fixed

- deduplicate pulse merge closeouts (#27508)

## [3.32.93] - 2026-07-13

### Added

- add evidence-backed session analysis (t18115) (#27499)

### Changed

- Maintenance: sync ref:GH#27498 to TODO.md [skip ci]

## [3.32.92] - 2026-07-13

### Fixed

- run releases from detached worktree (#27496)

## [3.32.91] - 2026-07-13

### Fixed

- keep interactive full loops in session (#27493)
- prevent cross-generation gh shim recursion (#27488)

## [3.32.90] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.89] - 2026-07-13

### Changed

- Maintenance: sync ref:GH#27487 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

## [3.32.88] - 2026-07-13

### Changed

- Maintenance: update simplification state registry

## [3.32.87] - 2026-07-13

### Fixed

- select one coordinator artifact across pages (#27475)

## [3.32.86] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.85] - 2026-07-13

### Changed

- Maintenance: update simplification state registry

## [3.32.84] - 2026-07-13

### Changed

- Documentation: harden issue approval reviews (#27468)

## [3.32.83] - 2026-07-13

### Added

- require explicit release intent (#27461)

### Fixed

- target pulse merge spot checks exactly (#27465)

## [3.32.82] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.81] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.80] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.79] - 2026-07-13

### Changed

- Version bump and maintenance updates

## [3.32.78] - 2026-07-12

### Added

- preserve bounded issue recovery snapshots (#27453)

## [3.32.77] - 2026-07-12

### Changed

- Maintenance: sync ref:GH#27452 to TODO.md [skip ci]

### Fixed

- guard recurrent file-size debt reconciliation (#27451)

## [3.32.76] - 2026-07-12

### Added

- enforce read-only canonical automation (#27439)

## [3.32.75] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.74] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.73] - 2026-07-12

### Changed

- Tests: isolate pre-edit fixtures from git guard (#27422)
- Tests: bypass git guard for session title fixture (#27420)

## [3.32.72] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.71] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.70] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.69] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.68] - 2026-07-12

### Fixed

- align shipped defaults with config schema (#27411)

## [3.32.67] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.66] - 2026-07-12

### Fixed

- prevent cross-runtime Git wrapper recursion (#27409)

## [3.32.65] - 2026-07-12

### Added

- publish planning changes without checkout mutation (#27399)

## [3.32.64] - 2026-07-12

### Changed

- Maintenance: sync ref:GH#27350 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27348 to TODO.md [skip ci]

## [3.32.63] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.62] - 2026-07-12

### Changed

- Performance: reuse scoped release quality evidence (#27344)

## [3.32.61] - 2026-07-12

### Added

- govern memory promotion by verified outcomes (#27337)

## [3.32.60] - 2026-07-12

### Changed

- Maintenance: sync ref:GH#27338 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27335 to TODO.md [skip ci]

## [3.32.59] - 2026-07-12

### Added

- add machine-local task coordinator (#27334)

## [3.32.58] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.57] - 2026-07-12

### Added

- keep ripgrep current across supported platforms (#27331)

## [3.32.56] - 2026-07-12

### Changed

- Maintenance: ratchet QLTY_SMELL_THRESHOLD 65→64 (-1) [skip ci]
- Maintenance: sync ref:GH#27328 to TODO.md [skip ci]

## [3.32.55] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.54] - 2026-07-12

### Fixed

- advance dependency-blocked roadmaps (#27327)

## [3.32.53] - 2026-07-12

### Changed

- Maintenance: update simplification state registry

### Fixed

- allow OpenCode Grep without prompts (#27324)

## [3.32.52] - 2026-07-12

### Changed

- Refactor: decompose aidevops init workflow (#27315)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

## [3.32.51] - 2026-07-12

### Changed

- Maintenance: ratchet QLTY_SMELL_THRESHOLD 81→65 (-16) [skip ci]

## [3.32.50] - 2026-07-12

### Changed

- Maintenance: update simplification state registry

## [3.32.49] - 2026-07-12

### Fixed

- let initial tasks call tools before greeting (#27316)

## [3.32.48] - 2026-07-12

### Added

- unify observation scope and deduplication (#27318)
- add resumable session observation proposals (#27317)

## [3.32.47] - 2026-07-12

### Changed

- Maintenance: update simplification state registry

### Fixed

- preserve divergent canonical tip during recovery (#27313)

## [3.32.46] - 2026-07-12

### Added

- add canonical observation contract (#27310)

### Fixed

- reconcile superseded postflight cancellations (#27311)

## [3.32.45] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.44] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.43] - 2026-07-12

### Fixed

- bound cross-runner worker retries (#27301)

## [3.32.42] - 2026-07-12

### Changed

- dispatch subagent test suites through commands (#27300)

## [3.32.41] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.40] - 2026-07-12

### Fixed

- stabilize subagent index generation (#27296)

## [3.32.39] - 2026-07-12

### Changed

- refresh Vault status after terminal handoff (#26999)

## [3.32.38] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.37] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.36] - 2026-07-12

### Changed

- Make dispatch handoff an atomic expiring lease (#27286)
- preserve roadmap and first-turn progress (#27283)
- Tests: align top-app fixture with completed days (#27285)
- Maintenance: sync ref:GH#27275 to TODO.md [skip ci]
- validate causal evidence in bug reports (#27274)

### Fixed

- complete GPT-5.6 model limits (#27282)

## [3.32.35] - 2026-07-12

### Changed

- Version bump and maintenance updates

## [3.32.34] - 2026-07-12

### Changed

- add GPT-5.6 context cap toggle (#27268)

## [3.32.33] - 2026-07-12

### Changed

- fix: route remediation updates through safe wrappers (#27265)
- feat: automate failure remediation and NMR revalidation (#27264)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 90→81 (-9) [skip ci]
- Refactor: reduce runtime event complexity (#27259)
- Prevent worktree markers from breaking ownership transfer (#27248)
- feat: enforce worker process-tree egress contract (#27224)

### Fixed

- ignore resolved review threads in quality scans (#27223)

## [3.32.32] - 2026-07-11

### Changed

- split pulse merge process modules (#27211)
- Enforce evidence-backed full-loop lifecycle (#27163)
- recover dirty worker worktrees before redispatch (#27162)
- Maintenance: sync ref:GH#27169 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27167 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27165 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27164 to TODO.md [skip ci]

### Fixed

- resolve deployed CLI version root (#27173)

## [3.32.31] - 2026-07-11

### Changed

- Fix profile stats reliability and refresh efficiency (#27141)

### Fixed

- converge CLI after full-loop releases (#27159)

## [3.32.30] - 2026-07-11

### Changed

- feat: close autonomous Qlty remediation loop (#27160)

### Fixed

- preserve unmanaged lint hooks during reconciliation (#27157)

## [3.32.29] - 2026-07-11

### Changed

- Maintenance: sync ref:GH#27144 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27139 to TODO.md [skip ci]

### Fixed

- defer canonical lint policy migration (#27142)

## [3.32.28] - 2026-07-11

### Changed

- feat: provision repository lint policy (#27136)

## [3.32.27] - 2026-07-11

### Changed

- resolve task identity from linked issues (#27127)
- Maintenance: sync ref:GH#27133 to TODO.md [skip ci]
- Keep incomplete parent roadmaps open (#27128)

### Fixed

- harden parent close contracts (#27132)

## [3.32.26] - 2026-07-11

### Changed

- fix: resolve TODO tasks from closing issue refs (#27131)

## [3.32.25] - 2026-07-11

### Changed

- Version bump and maintenance updates

## [3.32.24] - 2026-07-11

### Changed

- Performance: prefer scoped ripgrep for tree searches (#27125)
- Maintenance: sync ref:GH#27123 to TODO.md [skip ci]

## [3.32.23] - 2026-07-11

### Changed

- stop runaway file-size debt issue creation (#27118)

## [3.32.22] - 2026-07-11

### Changed

- chore: record runtime safety smell baseline (#27117)
- Maintenance: sync ref:GH#27116 to TODO.md [skip ci]

## [3.32.21] - 2026-07-11

### Changed

- Maintenance: update simplification state registry
- Refactor: split headless runtime launch helpers (#27068)
- feat: add runtime-neutral safety contracts (#27063)
- Refactor: reduce quality feedback test complexity (#27065)
- improve human-attention learning reliability (#27064)

## [3.32.20] - 2026-07-11

### Changed

- Optimise local linter CPU usage (#27062)

## [3.32.19] - 2026-07-11

### Added

- canonicalize workload model tiers (#27060)

## [3.32.18] - 2026-07-11

### Changed

- Maintenance: sync ref:GH#27057 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27056 to TODO.md [skip ci]

### Fixed

- install durable aidevops CLI entrypoint (#27058)

## [3.32.17] - 2026-07-11

### Changed

- prevent duplicate cross-runner work (#27055)
- allow sanctioned full-loop wrapper through OpenCode guard (#27052)
- Documentation: repair contributor guidance references (#27050)
- Maintenance: update simplification state registry
- Clarify authoritative OpenCode greeting precedence (#27049)

## [3.32.16] - 2026-07-11

### Changed

- Documentation: prepare 3.32.16 changelog
- Documentation: deduplicate slash command guidance (#27047)
- Align background model tiers and reasoning effort (#27046)

## [3.32.16] - 2026-07-11

### Changed

- Align briefed background workers with bounded GPT-5.6 reasoning effort, add authenticated GLM-5.2 coding-plan routing, restore provider fallbacks, and make the local tier fail closed (#27046)
- Deduplicate slash command guidance (#27047)

## [3.32.15] - 2026-07-11

### Changed

- Maintenance: sync ref:GH#27045 to TODO.md [skip ci]
- Keep OpenCode diagnostics out of the TUI (#27043)

## [3.32.14] - 2026-07-11

### Changed

- reap dead interactive pulse claims (#27040)
- harden sandbox snapshot cleanup (#27044)
- Maintenance: sync ref:GH#27041 to TODO.md [skip ci]
- Maintenance: sync ref:GH#27039 to TODO.md [skip ci]

## [3.32.13] - 2026-07-11

### Changed

- strip image placeholders from session titles (#27037)
- Maintenance: sync ref:GH#27036 to TODO.md [skip ci]
- Refactor: simplify canonical Git command guard (#27029)
- Maintenance: sync ref:GH#27030 to TODO.md [skip ci]
- fix: align agent review search permissions (#27027)
- Fast-forward canonical recovery to origin tip (#27022)

## [3.32.12] - 2026-07-11

### Fixed

- isolate canonical recovery audit chain (#27020)

## [3.32.11] - 2026-07-11

### Changed

- Keep canonical guard setup compatible (#27019)

## [3.32.10] - 2026-07-11

### Fixed

- block canonical branch mutations (#27015)

## [3.32.9] - 2026-07-10

### Changed

- Defer cleanup until parent runtime exits (#27013)
- recover manual dispatch after uncertain dedup (#27012)
- Harden worker productivity safeguards (#27010)
- Maintenance: sync ref:GH#27001 to TODO.md [skip ci]
- Maintenance: mark t18082 complete (pr:#27000 completed:2026-07-10) [skip ci]
- fix: clean detached sandbox descendants (#27000)
- Maintenance: sync ref:GH#26998 to TODO.md [skip ci]
- suppress resolved review feedback parents (#26987)

## [3.32.8] - 2026-07-10

### Changed

- Isolate agent test capture descriptors (#26985)
- suppress backticked addressed review threads (#26986)
- Avoid ls when selecting agent test results (#26983)
- preserve greeting cache handoff (#26982)
- tolerate Vault helper warnings (#26979)
- filter resolved action-required review feedback (#26977)
- Documentation: correct asc metadata app option (#26981)
- propagate update cache write failures (#26975)
- Maintenance: update simplification state registry
- add worker-ready sandbox cleanup brief (#26952)
- add Node server administration agent (#26941)
- Maintenance: sync ref:GH#26951 to TODO.md [skip ci]
- Maintenance: sync completed lint mission tasks [skip ci] (#26949)
- Maintenance: mark t18079 complete (pr:#26946 testing:runtime-verified)
- publish bounded linter mission results (#26947)

### Fixed

- suppress resolved review feedback threads (#26984)
- allow same-session worktree PID rollover (#26955)

## [3.32.7] - 2026-07-10

### Changed

- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Maintenance: mark t18081 complete (pr:#26944 completed:2026-07-10) [skip ci]
- Prevent profile contributions corruption on API failures (#26944)
- Maintenance: mark t18070 complete (pr:#26938 completed:2026-07-10) [skip ci]
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 58→56 (-2) [skip ci]
- Ship Secrets interface and secure Vault access (#26938)
- Maintenance: mark t18080 complete (pr:#26935 completed:2026-07-10) [skip ci]
- guarantee recovery after safety stops (#26935)
- Maintenance: sync ref:GH#26937 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26934 to TODO.md [skip ci]
- record Target B bounded lint evidence (#26933)
- Maintenance: update simplification state registry
- fix changed-mode coverage and timeout semantics (#26925)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#26924 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26922 to TODO.md [skip ci]
- Maintenance: mark t18071 complete (pr:#26918 completed:2026-07-10) [skip ci]
- add bounded lint resource baseline (#26918)
- Maintenance: sync ref:GH#26920 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26919 to TODO.md [skip ci]
- add lint resource optimisation mission plan (#26916)
- Maintenance: update simplification state registry

## [3.32.6] - 2026-07-10

### Changed

- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Maintenance: mark t18081 complete (pr:#26944 completed:2026-07-10) [skip ci]
- Prevent profile contributions corruption on API failures (#26944)
- Maintenance: mark t18070 complete (pr:#26938 completed:2026-07-10) [skip ci]
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 58→56 (-2) [skip ci]
- Ship Secrets interface and secure Vault access (#26938)
- Maintenance: mark t18080 complete (pr:#26935 completed:2026-07-10) [skip ci]
- guarantee recovery after safety stops (#26935)
- Maintenance: sync ref:GH#26937 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26934 to TODO.md [skip ci]
- record Target B bounded lint evidence (#26933)
- Maintenance: update simplification state registry
- fix changed-mode coverage and timeout semantics (#26925)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#26924 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26922 to TODO.md [skip ci]
- Maintenance: mark t18071 complete (pr:#26918 completed:2026-07-10) [skip ci]
- add bounded lint resource baseline (#26918)
- Maintenance: sync ref:GH#26920 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26919 to TODO.md [skip ci]
- add lint resource optimisation mission plan (#26916)
- Maintenance: update simplification state registry

## [3.32.5] - 2026-07-10

### Added

- route OpenAI workers through GPT-5.6 (#26915)

### Changed

- Maintenance: sync ref:GH#26917 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26914 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26913 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26912 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- fix: filter positive review acknowledgement (#26892)
- Documentation: broaden launch environment regex (#26893)
- fix: ignore stale maintainer gate pending aliases (#26895)
- Maintenance: update simplification state registry

### Fixed

- align acknowledgement test label (#26909)

## [3.32.4] - 2026-07-09

### Changed

- Documentation: prepare 3.32.4 changelog
- make quality gates resource-aware (#26877)
- Maintenance: update simplification state registry

## [3.32.4] - 2026-07-09

### Changed

- Document resource-aware full-loop quality gate guidance (#26877)

### Fixed

- Avoid recursive worktree cleanup process scans by checking cwd descriptors only (#26877)
- Guard worktree process cwd detection against empty path inputs (#26877)

## [3.32.3] - 2026-07-09

### Changed

- docs: add SonarQube bot skip guidance (#26869)
- Documentation: fix launch environment regex (#26866)
- Documentation: tighten launch environment regex (#26864)
- Documentation: refine launch checklist environment regex (#26861)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- route PR repairs via linked worker issues (#26875)

## [3.32.2] - 2026-07-08

### Changed

- Maintenance: bump qlty smell threshold (#26845)
- Documentation: add public launch checklist (#26844)

## [3.32.1] - 2026-07-08

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Documentation: deduplicate 3.32.0 changelog (#26828)

### Fixed

- polish gui nav badges and form fields (#26843)
- guard new-task tracker lookup (#26838)
- avoid repeated vault setup prompt (#26835)
- improve vault modal keyboard submit (#26834)

## [3.32.0] - 2026-07-07

### Added

- Add Vault passphrase setup, unlock, and lock modal UI (#26825)

### Changed

- Documentation: prepare 3.32.0 changelog
- fix GUI surface row stretching (#26826)
- Maintenance: sync ref:GH#26823 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Documentation: document provider credential naming (#26820)
- fix: harden pulse cleanup clean status check (#26817)
- Documentation: guard new-task tracker grep task id (#26816)

## [3.31.81] - 2026-07-07

### Changed

- Documentation: prepare 3.31.81 changelog
- Documentation: remove duplicate changelog entries (#26806)
- Tests: document pulse unbound-var regression issue (#26789)
- Tests: harden pulse prefetch regression harness (#26780)
- Refactor: deduplicate pulse capacity defaults (#26783)
- Tests: guard pulse prefetch unbound vars (#26762)
- Tests: cover pulse prefetch unbound-var regression (#26757)
- Documentation: adopt app store connect skill refresh (#26755)

### Fixed

- relax generated worktree cleanup (#26812)
- harden pulse prefetch under nounset (#26781)

## [3.31.81] - 2026-07-07

### Fixed

- relax generated worktree cleanup (#26812)

## [3.31.80] - 2026-07-07

### Fixed

- restore sudo gh auth recovery (#26751)

## [3.31.79] - 2026-07-07

### Fixed

- fail new task when tracker creation fails

## [3.31.78] - 2026-07-06

### Changed

- Maintenance: mark t1987 complete (pr:#26743 completed:2026-07-06) [skip ci]
- split pulse prefetch modules and ratchet thresholds (#26743)
- Maintenance: update simplification state registry
- Maintenance: mark t3023 complete (pr:#26738 completed:2026-07-06) [skip ci]
- Tests: preserve explicit queued status (#26735)
- Tests: guard claim task status default (#26734)
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

### Fixed

- normalize not-planned reopen guard (#26746)
- evict closed issues during dispatch (#26738)

## [3.31.77] - 2026-07-06

### Changed

- Tests: preserve explicit queued status (#26735)
- Tests: guard claim task status default (#26734)
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

## [3.31.76] - 2026-07-06

### Fixed

- show AI provider metadata while vault locked (#26731)

## [3.31.75] - 2026-07-06

### Changed

- feat: improve AI providers UI (#26728)

## [3.31.74] - 2026-07-06

### Fixed

- preserve review thread reply bodies starting with at-sign (#26729)

## [3.31.73] - 2026-07-06

### Fixed

- clarify session title naming guidance (#26726)
- suppress positive inline review acknowledgements (#26724)

## [3.31.72] - 2026-07-06

### Changed

- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

### Fixed

- initialise pulse merge locals (#26720)
- combine linter mode exports (#26719)
- resume pulse merge within long PR backlogs (#26718)

## [3.31.71] - 2026-07-06

### Changed

- Maintenance: update simplification state registry
- Add changed-file fast mode for local lint gates (#26674)
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- remove duplicate linter mode cases (#26713)
- suppress duplicate TODO reopen PR comments (#26712)

## [3.31.70] - 2026-07-06

### Fixed

- seed auto-update health-check config fixture (#26681)

## [3.31.69] - 2026-07-06

### Fixed

- protect ai-session version pattern (#26685)

## [3.31.68] - 2026-07-06

### Added

- add ai-session incremental setup (#26679)

### Changed

- Documentation: update changelog for 3.31.68
- Maintenance: update simplification state registry

## [3.31.68] - 2026-07-06

### Added

- AI-session incremental setup mode with full setup fallback (#26679)

## [3.31.67] - 2026-07-06

### Changed

- Maintenance: mark t18067 complete (pr:#26672 completed:2026-07-06) [skip ci]
- Centralize terminal worktree cleanup (#26672)

## [3.31.66] - 2026-07-06

### Fixed

- hold dirty worker redispatch and checkpoint briefs (#26668)

## [3.31.65] - 2026-07-06

### Changed

- Documentation: document review-thread remediation (#26667)
- Maintenance: update simplification state registry
- Maintenance: mark t18068 complete (pr:#26666 completed:2026-07-05) [skip ci]

## [3.31.64] - 2026-07-06

### Fixed

- update green behind PR branches without auto-merge (#26664)

## [3.31.63] - 2026-07-05

### Changed

- Maintenance: sync ref:GH#26635 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26634 to TODO.md [skip ci]

### Fixed

- honor OAuth pool source in OpenAI gate (#26663)
- format full-loop changed file list (#26655)
- teach shared constants deps parser retry sources (#26563)

## [3.31.62] - 2026-07-05

### Changed

- Maintenance: mark t18066 complete (pr:#26630 completed:2026-07-05) [skip ci]
- resolve full-loop rebase base
- add indexing backup optimisation commands (#26633)
- Maintenance: update simplification state registry

## [3.31.61] - 2026-07-05

### Changed

- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

### Fixed

- recover commit-and-pr rebase failures (#26629)

## [3.31.60] - 2026-07-05

### Changed

- fix worktree cleanup lifecycle (#26625)
- Maintenance: sync ref:GH#26622 to TODO.md [skip ci]

## [3.31.59] - 2026-07-05

### Changed

- Maintenance: update simplification state registry

### Fixed

- preserve NMR recovery breaker history (#26619)

## [3.31.58] - 2026-07-05

### Changed

- handle review-feedback false positives (#26615)

### Fixed

- read deployed routines helper version (#26617)

## [3.31.57] - 2026-07-05

### Changed

- handle review-feedback false positives (#26615)

### Fixed

- read deployed routines helper version (#26617)

## [3.31.56] - 2026-07-05

### Added

- add routines health check command (#26614)

## [3.31.55] - 2026-07-05

### Changed

- Maintenance: tidy 3.31.54 changelog

## [3.31.54] - 2026-07-05

### Changed

- fix: harden dashboard systemd cleanup (#26589)
- harden campaign draft helpers (#26596)
- preserve actionable historic praise reviews (#26591)
- keep strong actionable review feedback (#26605)
- guard pulse merge worker label pattern (#26607)
- guard markdoc tag offsets (#26606)
- suppress systemd status probe noise (#26604)

### Fixed

- require canonical merge summary marker (#26612)
- avoid redundant stale PR activity lookups (#26590)
- harden font dependency test parsing (#26588)
- harden post-merge scanner diagnostics (#26576)
- filter historic fix praise in review feedback (#26575)
- filter historic fix praise in review feedback (#26573)

## [3.31.53] - 2026-07-05

### Changed

- Maintenance: mark t18064 complete (pr:#26570 completed:2026-07-05) [skip ci]
- Refactor: simplify campaign draft command (#26571)
- fix GUI desktop dependency checks (#26570)
- Maintenance: sync ref:GH#26569 to TODO.md [skip ci]
- Refactor: simplify campaign draft command (#26566)
- Refactor: split counter reconciliation helper (#26564)

### Fixed

- remove stale dashboard systemd units (#26568)
- guard empty worker label match (#26561)
- harden launchd routine self-healing (#26559)

## [3.31.52] - 2026-07-05

### Changed

- Maintenance: update simplification state registry
- Maintenance: tidy 3.31.51 changelog

### Fixed

- clean stale LLM lock on skipped cycles (#26554)
- prefix markdoc helper error (#26553)
- guard pulse merge optional globals (#26552)

## [3.31.51] - 2026-07-04

### Changed

- Maintenance: prepare changelog for 3.31.51
- Maintenance: update simplification state registry

### Fixed

- add opt-in review-thread remediation before routing (#26546)
- optimize markdoc tag offsets (#26545)
- harden file-size check args (#26543)
- guard markdoc tags helper (#26542)
- validate dispatch ledger expire ttl (#26541)

## [3.31.50] - 2026-07-04

### Changed

- Maintenance: prepare changelog for 3.31.50
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- add full-loop create-pr alias (#26536)
- reduce dispatch ledger expire complexity (#26530)
- reduce markdoc extract function complexity (#26527)
- reduce headless run finish complexity (#26523)
- refactor admin merge readiness check (#26522)

## [3.31.50] - 2026-07-04

### Fixed

- add full-loop `create-pr` alias for `commit-and-pr` (#26536)

## [3.31.49] - 2026-07-04

### Fixed

- polish GUI startup loading handoff (#26500)

## [3.31.48] - 2026-07-04

### Changed

- Maintenance: mark t18063 complete (pr:#26498 completed:2026-07-04) [skip ci]
- add social graph preview to README (#26498)
- Maintenance: sync ref:GH#26497 to TODO.md [skip ci]

## [3.31.47] - 2026-07-04

### Changed

- Maintenance: mark t18062 complete (pr:#26496 completed:2026-07-03) [skip ci]
- Add attribution guidance and provenance monitoring docs (#26496)
- Maintenance: sync ref:GH#26495 to TODO.md [skip ci]

### Fixed

- simplify pulse canonical recovery (#26494)

## [3.31.46] - 2026-07-03

### Fixed

- recognise linked issues in dirty PR spot mode (#26493)

## [3.31.45] - 2026-07-03

### Changed

- Documentation: reorder README metric badges (#26492)

## [3.31.44] - 2026-07-03

### Fixed

- respect OAuth cooldowns in model availability
- route worker-backed dirty PR conflicts (#26487)

## [3.31.43] - 2026-07-03

### Fixed

- handle submitted_at-only bot reviews (#26490)

## [3.31.42] - 2026-07-03

### Changed

- Reconcile consolidated issues fixed by merged PRs (#26488)

### Fixed

- enforce watchdog hard runtime cap (#26482)

## [3.31.41] - 2026-07-03

### Fixed

- dedupe superseded consolidated issues (#26483)

## [3.31.40] - 2026-07-03

### Fixed

- include README metric badges in package (#26486)

## [3.31.39] - 2026-07-03

### Fixed

- reconcile consolidated issues fixed by merged PRs (#26485)

## [3.31.38] - 2026-07-03

### Fixed

- paginate maintainer gate comment scans (#26481)

## [3.31.37] - 2026-07-03

### Fixed

- guard wrapper sentinel lookup (#26480)

## [3.31.36] - 2026-07-03

### Fixed

- unify GUI app loading screen (#26472)

## [3.31.35] - 2026-07-03

### Added

- refresh GUI app branding (#26470)

## [3.31.34] - 2026-07-03

### Changed

- Documentation: prepare changelog for 3.31.34
- allow interactive admin merge fallback (#26467)
- Tests: harden email helper portability scan (#26456)
- Documentation: qualify UI brief reference paths (#26449)
- Documentation: qualify UI brief reference paths (#26448)

### Fixed

- guard contrast readiness waits (#26453)
- return simplification issue count (#26451)
- simplify ANSI signature normalization (#26446)
- reduce pulse prefetch subshells (#26443)
- validate routine comment JSON (#26442)

## [3.31.34] - 2026-07-03

### Fixed

- allow interactive admin full-loop merge fallback after branch-policy self-review blocks (#26467)

## [3.31.33] - 2026-07-03

### Changed

- Documentation: fix changelog spacing
- Documentation: prepare changelog for browser-use refresh
- Documentation: refresh browser-use automation guidance
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

## [3.31.32] - 2026-07-03

### Fixed

- recover zero-commit orphan branches (#26407)

## [3.31.31] - 2026-07-03

### Fixed

- clean pulse chart layout (#26405)

## [3.31.30] - 2026-07-03

### Added

- refine pulse chart dashboard (#26401)

## [3.31.29] - 2026-07-03

### Changed

- Documentation: prepare changelog for 3.31.29

### Fixed

- skip same auth copy in launcher (#26399)

## [3.31.29] - 2026-07-03

### Fixed

- skip redundant OpenCode launcher auth copy when already in the target isolated data dir (#26399)

## [3.31.28] - 2026-07-03

### Changed

- Documentation: prepare changelog for 3.31.28

### Fixed

- validate approval target kind (#26397)

## [3.31.28] - 2026-07-03

### Fixed

- validate approval target kind before signing and show corrective issue/PR commands (#26397)

## [3.31.27] - 2026-07-03

### Changed

- Maintenance: mark t18061 complete (pr:#26396 completed:2026-07-02) [skip ci]
- fix(opencode): preserve desktop session history after restart (#26396)
- Maintenance: sync ref:GH#26394 to TODO.md [skip ci]

### Fixed

- skip cooling OAuth providers (#26398)

## [3.31.27] - 2026-07-03

### Fixed

- preserve aidevops-managed OpenCode Desktop session history after restart

## [3.31.26] - 2026-07-03

### Fixed

- clarify circuit breaker meta blocker wording (#26393)

## [3.31.25] - 2026-07-02

### Changed

- Documentation: prepare changelog for 3.31.25
- Maintenance: update simplification state
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

### Fixed

- remove Cal Sans default styling

## [3.31.24] - 2026-07-02

### Changed

- Documentation: prepare changelog for 3.31.24

### Fixed

- refresh font dependencies for desktop app (#26370)

## [3.31.23] - 2026-07-02

### Added

- add more font options (#26367)

### Changed

- Documentation: prepare changelog for 3.31.23
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

### Fixed

- account pulse launch validation failures (#26365)

## [3.31.23] - 2026-07-02

### Added

- Add more GUI font options for the aidevops app appearance selector (#26367)

## [3.31.22] - 2026-07-02

### Changed

- normalize ref:none when adding GH refs (#26362)

## [3.31.21] - 2026-07-02

### Changed

- Maintenance: mark t18060 complete (pr:#26359 completed:2026-07-02) [skip ci]
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 54→53 (-1) [skip ci]
- fix pulse SIGPIPE handling and LLM retry state (#26359)
- fix CI repair check routing

## [3.31.20] - 2026-07-02

### Changed

- Maintenance: mark t1368 complete (#26356)
- Refactor: split pulse current state snapshot (#26354)
- Refactor: reduce memory init complexity (#26352)
- feat: add reach efficiency routing (#26344)
- Maintenance: mark t18058 complete (pr:#26343 completed:2026-07-02) [skip ci]
- Performance: coalesce pulse merge PR list scans (#26343)
- Maintenance: sync ref:GH#2560 to TODO.md [skip ci]
- Tests: guard portable email code extraction patterns (#26335)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#26330 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26329 to TODO.md [skip ci]
- Refactor: split reach helper modules (#26328)
- Documentation: escape mosaic SVG tag text (#26325)
- Documentation: align luxury premium design tokens (#26324)
- fix: reduce pulse prefetch repo complexity (#26320)
- Maintenance: mark t18057 complete (pr:#26305 completed:2026-07-02) [skip ci]
- Documentation: adopt serve-sim upstream updates (#26286)
- Documentation: split luxury premium design reference (#26270)
- Maintenance: update simplification state registry

### Fixed

- bound pulse rate-limit probe (#26357)
- wait for contrast font readiness (#26338)
- reduce large-file gate function complexity (#26326)
- localize review gate bot state (#26311)
- include recovery hold version metadata (#26303)
- harden mixed pr view splitting (#26290)
- restore repo health branch on rewrite failure (#26289)
- harden repo health bump cleanup (#26269)
- harden repo health bump cleanup (#26268)

## [3.31.19] - 2026-07-02

### Changed

- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Documentation: brief image mosaic agent task (#26261)
- Maintenance: sync ref:GH#26259 to TODO.md [skip ci]

### Fixed

- split mixed pr view fields (#26266)
- pause repeated worker recovery loops (#26263)

## [3.31.18] - 2026-07-02

### Changed

- fix: reduce stats dashboard function complexity (#26256)
- Documentation: clarify design pattern wording (#26243)

### Fixed

- persist pulse pr view cache (#26258)
- harden enrich bound defaults (#26247)
- guard issue sync test trap cleanup (#26245)
- harden opencode archive defaults (#26240)

## [3.31.17] - 2026-07-01

### Changed

- Maintenance: mark t18055 complete (pr:#26228 completed:2026-07-01) [skip ci]
- Maintenance: sync ref:GH#26227 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26226 to TODO.md [skip ci]
- Maintenance: remove duplicate TODO reach entries [skip ci]
- Maintenance: mark t18054 complete (pr:#26222 completed:2026-07-01) [skip ci]
- preserve reviewDecision under REST fallback (#26222)
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]

### Fixed

- validate cache causality (#26228)
- bound routine enrich (#26224)

## [3.31.16] - 2026-07-01

### Changed

- Maintenance: mark t18053 complete (pr:#26221 completed:2026-07-01) [skip ci]

### Fixed

- archive opencode event rows for isolated dbs (#26221)

## [3.31.15] - 2026-07-01

### Changed

- Maintenance: sync ref:GH#26220 to TODO.md [skip ci]
- preserve dirty canonical worktree state (#26180)
- feat(reach): add capture inbox workflow (#26219)
- feat(reach): add profile and cookie broker (#26216)
- Documentation: evolve DESIGN.md workflow (#26215)
- feat(reach): add failover health classification (#26209)
- Maintenance: mark t18047 complete (pr:#26207 completed:2026-07-01) [skip ci]
- feat: add reach capability registry and router (#26207)
- Documentation: surface design md in ui routing (#26193)
- Documentation: surface design md in ui routing (#26192)

## [3.31.14] - 2026-07-01

### Changed

- Maintenance: sync ref:GH#26170 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26169 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26168 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26167 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26166 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26165 to TODO.md [skip ci]
- fix OpenAI token refresh recovery
- Maintenance: mark t18021 complete (pr:#26162 completed:2026-07-01) [skip ci]

## [3.31.13] - 2026-07-01

### Changed

- Maintenance: mark t18046 complete (pr:#26161 completed:2026-07-01) [skip ci]
- Performance: reduce opencode plugin startup latency (#26161)

## [3.31.12] - 2026-07-01

### Changed

- Documentation: guide new-topic session hygiene (#26160)
- Maintenance: sync ref:GH#26157 to TODO.md [skip ci]

## [3.31.11] - 2026-07-01

### Changed

- Version bump and maintenance updates

## [3.31.10] - 2026-07-01

### Changed

- Maintenance: mark t18045 complete (pr:#26153 completed:2026-07-01) [skip ci]
- refresh issue dependency state before dispatch (#26153)
- Refactor: reduce task completion complexity (#26154)
- Maintenance: sync ref:GH#26152 to TODO.md [skip ci]

## [3.31.9] - 2026-07-01

### Fixed

- reject signature-only GitHub issue bodies (#26150)

## [3.31.8] - 2026-07-01

### Fixed

- stop review-thread redispatch after blocked analysis (#26149)

## [3.31.7] - 2026-07-01

### Changed

- test: split gh wrapper REST fallback stub (#26147)

### Fixed

- validate doc complexity by file lines (#26148)

## [3.31.6] - 2026-07-01

### Changed

- Maintenance: mark t18043 complete (pr:#26120 completed:2026-07-01) [skip ci]
- Simplify pulse-check queue scanner

### Fixed

- resume opencode sessions after auth refresh errors (#26139)

## [3.31.5] - 2026-07-01

### Fixed

- avoid self-comparison smell checks (#26141)
- avoid self-comparison smell checks (#26137)

## [3.31.4] - 2026-07-01

### Changed

- Maintenance: mark t18044 complete (pr:#26135 completed:2026-06-30) [skip ci]
- fix pulse productivity dispatch gaps (#26135)

## [3.31.3] - 2026-07-01

### Changed

- fix: feed startup stalls into provider availability (#26128)
- Tests: guard failure miner comment-only signatures (#26129)
- Maintenance: sync ref:GH#26133 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26118 to TODO.md [skip ci]

## [3.31.2] - 2026-07-01

### Changed

- fix: feed startup stalls into provider availability (#26128)
- Tests: guard failure miner comment-only signatures (#26129)
- Maintenance: sync ref:GH#26133 to TODO.md [skip ci]
- Maintenance: sync ref:GH#26118 to TODO.md [skip ci]

## [3.31.1] - 2026-06-30

### Fixed

- guard worktree cleanup skip globals (#26111)

## [3.31.0] - 2026-06-30

### Fixed

- harden tambo complexity branch counting (#26108)

## [3.30.0] - 2026-06-30

### Changed

- Maintenance: mark t18042 complete (pr:#26100 completed:2026-06-30) [skip ci]
- Add pulse-check diagnostics routine (#26100)
- Maintenance: sync ref:GH#26099 to TODO.md [skip ci]

### Fixed

- harden tambo complexity branch counting (#26105)
- align GenUI aria label fallback (#26103)
- harden gui pulse worker actions (#26097)

## [3.29.43] - 2026-06-30

### Fixed

- harden gui pulse worker actions (#26095)
- recover oauth pool when getAuth refresh fails (#26094)
- reuse gh shim policy content (#26093)

## [3.29.42] - 2026-06-30

### Added

- activate Pulse Workers navigation shell (#26021)
- activate Pulse Workers navigation shell (#26020)
- add pulse worker productivity insights (#26013)

### Changed

- fix: suppress stale qlty empty sarif issues (#26059)
- refactor: reduce pulse dispatch function complexity (#26040)
- test: split report render fixture assertions (#26038)
- fix qlty threshold CI guidance (#26024)
- fix: harden qlty smell threshold gate (#26019)
- feat: add pulse worker action controls (#26008)
- Tests: cover repo metrics review feedback (#26005)
- block issue-less aidevops PR creation (#25902)

### Fixed

- reconcile PR origin labels after creation (#26086)
- harden subagent index checks (#26085)
- treat blank qlty sarif as empty (#26029)
- trim failure miner extra labels (#26018)
- scope GUI body gradient to dark theme (#26012)
- harden dep graph blocker parsing (#26010)
- harden intent extraction for immutable args (#26007)
- harden pulse interactive hold labels (#25996)
- harden pulse worker nullable rendering (#25981)
- harden pulse worker nullable rendering (#25980)

## [3.29.41] - 2026-06-30

### Changed

- Maintenance: mark t18041 complete (pr:#25947 completed:2026-06-30) [skip ci]
- Polish GUI gradient background and panel contrast (#25947)

## [3.29.40] - 2026-06-30

### Changed

- feat: build pulse workers dashboard (#25946)
- Maintenance: sync ref:GH#25944 to TODO.md [skip ci]
- Populate Pulse & Workers status from telemetry (#25942)

### Fixed

- repair generated dispatch labels (#25943)
- suppress false simplification stall sweeps (#25960)
- skip no-evidence failure miner clusters (#25959)

## [3.29.39] - 2026-06-30

### Changed

- Maintenance: mark t18040 complete (pr:#25941 completed:2026-06-30) [skip ci]

### Fixed

- restore Markdown simplification gate (#25941)

## [3.29.38] - 2026-06-30

### Changed

- feat: add pulse workers observability contracts (#25934)
- Maintenance: sync ref:GH#25926 to TODO.md [skip ci]
- Maintenance: mark t18034 complete (pr:#25923 completed:2026-06-30) [skip ci]
- feat: add Pulse Workers observability shell (#25923)
- Maintenance: sync ref:GH#25916 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25914 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25913 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25912 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25911 to TODO.md [skip ci]
- Maintenance: mark t18020 complete (pr:#25909 completed:2026-06-29) [skip ci]
- avoid signature model fallback (#25904)

### Fixed

- reduce tool version check complexity (#25935)
- reduce tool version check complexity (#25933)
- reduce Tambo validator complexity (#25920)

## [3.29.37] - 2026-06-29

### Fixed

- unblock auto-dispatch review handoffs (#25907)

## [3.29.36] - 2026-06-29

### Added

- add local repository metrics (#25905)

## [3.29.35] - 2026-06-29

### Changed

- Maintenance: update simplification state registry

### Fixed

- strip agent intent from tool args (#25900)

## [3.29.34] - 2026-06-29

### Fixed

- harden review-thread response escalation (#25898)

## [3.29.33] - 2026-06-29

### Fixed

- defer watchdog stalls for active API sockets (#25897)

## [3.29.32] - 2026-06-29

### Changed

- Maintenance: update simplification state registry

### Fixed

- load safe-edit wrapper dependencies (#25894)

## [3.29.31] - 2026-06-29

### Changed

- Maintenance: mark t18032 complete (pr:#25856 completed:2026-06-29) [skip ci]
- Maintenance: sync ref:GH#25855 to TODO.md [skip ci]

## [3.29.30] - 2026-06-29

### Changed

- Maintenance: mark t18031 complete (pr:#25844 completed:2026-06-29) [skip ci]
- reduce app action qlty smells (#25844)
- Maintenance: sync ref:GH#25842 to TODO.md [skip ci]

### Fixed

- share pulse start epoch bootstrap (#25841)

## [3.29.29] - 2026-06-29

### Fixed

- enforce border toggle globally (#25840)

## [3.29.28] - 2026-06-29

### Changed

- Maintenance: mark t18029 complete (pr:#25837 completed:2026-06-29) [skip ci]
- scope session checkpoints by repo (#25837)
- Maintenance: sync ref:GH#25838 to TODO.md [skip ci]
- Documentation: require completion summary bullets (#25836)
- Maintenance: sync ref:GH#25835 to TODO.md [skip ci]

## [3.29.27] - 2026-06-29

### Fixed

- consolidate appearance ui borders (#25833)

## [3.29.26] - 2026-06-29

### Fixed

- back off oauth refresh failures

## [3.29.26] - 2026-06-29

### Fixed

- Back off repeated OAuth token refresh 401 failures exponentially up to 10 minutes across OpenCode pool refresh and scheduled refresh paths.

## [3.29.25] - 2026-06-29

### Changed

- Maintenance: update simplification state registry

### Fixed

- rotate review thread scanner candidates (#25832)
- recover sudo gh auth for approvals (#25831)

## [3.29.24] - 2026-06-28

### Changed

- Maintenance: mark t18028 complete (pr:#25828 completed:2026-06-28) [skip ci]
- fix vault remote-control CI test isolation (#25828)
- Maintenance: sync ref:GH#25827 to TODO.md [skip ci]

## [3.29.23] - 2026-06-28

### Changed

- Refactor: reduce GUI header complexity (#25825)
- Maintenance: mark t18027 complete (pr:#25823 completed:2026-06-28) [skip ci]
- polish GUI app interactions and contrast controls (#25823)
- Maintenance: sync ref:GH#25822 to TODO.md [skip ci]

### Fixed

- harden OAuth notification source refs (#25824)
- handle app action request failures (#25820)

## [3.29.22] - 2026-06-28

### Changed

- Maintenance: ratchet QLTY_SMELL_THRESHOLD 50→47 (-3) [skip ci]

### Fixed

- clarify review thread GraphQL resolution (#25821)
- vacuum seeded worker opencode db (#25818)
- split apps inventory surfaces (#25801)

## [3.29.21] - 2026-06-28

### Fixed

- preserve opencode continuation db state (#25799)

## [3.29.20] - 2026-06-28

### Changed

- Maintenance: mark t18026 complete (pr:#25797 completed:2026-06-28) [skip ci]
- fix Apps tooltips and version detection (#25797)
- Maintenance: sync ref:GH#25798 to TODO.md [skip ci]

## [3.29.19] - 2026-06-28

### Changed

- Maintenance: mark t18024 complete (pr:#25793 completed:2026-06-28) [skip ci]

### Fixed

- clear GUI followup quality regressions
- resolve gui sidebar and font followups (#25793)

## [3.29.18] - 2026-06-28

### Fixed

- dedupe quality sweep worker targets (#25794)

## [3.29.17] - 2026-06-28

### Fixed

- scrub private repo references from public codebase (#25792)
- refine Apps terminal and links (#25789)

## [3.29.16] - 2026-06-28

### Changed

- Maintenance: mark t18025 complete (pr:#25788 completed:2026-06-28) [skip ci]

### Fixed

- use PR base branch in conflict nudges

## [3.29.15] - 2026-06-28

### Changed

- Version bump and maintenance updates

## [3.29.14] - 2026-06-28

### Changed

- Version bump and maintenance updates

## [3.29.13] - 2026-06-28

### Changed

- fix: document checkpoint EOF resume handling (#25781)

### Fixed

- refine Apps surface layout and filters (#25783)
- harden conversation surface collections (#25782)

## [3.29.12] - 2026-06-28

### Changed

- Maintenance: remove generated lockfile comment (#25756)

### Fixed

- restore recommended app os filters
- buffer gui app action output lines (#25776)
- sync sidebar session selection (#25775)
- harden GUI notification followups (#25774)
- harden vault device helper (#25755)

## [3.29.11] - 2026-06-28

### Changed

- Documentation: update changelog for apps filters

### Fixed

- refine apps platform filters

## [3.29.11] - 2026-06-28

### Fixed

- refine apps platform filters and link controls

## [3.29.10] - 2026-06-28

### Changed

- Maintenance: sync ref:GH#25753 to TODO.md [skip ci]

### Fixed

- polish apps surface layout

## [3.29.9] - 2026-06-28

### Added

- expand recommended app links
- refine apps surface recommendations

## [3.29.8] - 2026-06-27

### Changed

- Maintenance: mark t18019 complete (pr:#25730 completed:2026-06-27) [skip ci]
- Add channels and DMs workspace (#25730)
- Maintenance: mark t18018 complete (pr:#25729 completed:2026-06-27) [skip ci]
- Add AI sessions workspace (#25729)

### Fixed

- restore GUI font switcher (#25731)

## [3.29.7] - 2026-06-27

### Added

- redesign managed apps UI

## [3.29.6] - 2026-06-27

### Added

- add GUI notifications centre (#25720)

## [3.29.5] - 2026-06-27

### Fixed

- polish gui loading handoff

## [3.29.4] - 2026-06-27

### Changed

- Maintenance: mark t18023 complete (pr:#25726 completed:2026-06-27) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- keep PR mergeable views on GraphQL (#25726)

## [3.29.3] - 2026-06-27

### Added

- add AI workspace navigation (#25724)

### Changed

- Maintenance: mark t18017 complete (pr:#25724 completed:2026-06-27) [skip ci]

### Fixed

- reduce navigation model duplication (#25725)
- resume pulse merge after checkpoints (#25721)

## [3.29.2] - 2026-06-27

### Added

- add GUI conversation contracts (#25719)

### Changed

- Maintenance: mark t18016 complete (pr:#25719 completed:2026-06-27) [skip ci]
- Maintenance: sync ref:GH#25708 to TODO.md [skip ci]
- Maintenance: mark t18015 complete (pr:#25717 completed:2026-06-27) [skip ci]
- Documentation: map AI collaboration workspace (#25717)

### Fixed

- cache pulse merge API lookups (#25723)
- default pulse merge routine to run (#25718)

## [3.29.1] - 2026-06-27

### Changed

- Maintenance: sync ref:GH#25715 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25714 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25713 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25711 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25710 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25709 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25708 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25707 to TODO.md [skip ci]

### Fixed

- keep gui startup screen startup-only
- keep gui status probes responsive
- speed up gui startup readiness

## [3.29.0] - 2026-06-27

### Added

- refine GUI session sidebar (#25704)
- add gui managed apps controls (#25701)

### Fixed

- extract managed app status adapter (#25706)
- harden GUI sidebar session selection (#25705)

## [3.28.0] - 2026-06-27

### Added

- expand GUI command palette shortcuts (#25700)
- deduplicate dispatch against sibling PRs (#25694)

### Changed

- Documentation: reconcile pulse guardrail mission status (#25693)
- fix: document diskcache risk acceptance (#25691)

## [3.27.0] - 2026-06-27

### Added

- improve GUI command palette navigation (#25685)

## [3.26.1] - 2026-06-27

### Changed

- Tests: cover orphan recovery with valid worktree (#25686)

## [3.26.0] - 2026-06-27

### Added

- polish GUI command centre

### Fixed

- center local repo selector label (#25681)

## [3.25.1] - 2026-06-27

### Added

- monitor dependabot alerts in pulse (#25676)
- add vault security validation suite (#25653)

### Fixed

- harden issue sync dedupe (#25673)
- avoid jq in pulse stats ensure (#25671)
- align selector step buttons (#25669)
- report vault heartbeat test failure cleanly (#25667)
- retry transient vault remote suite check (#25666)
- stabilize vault security suite (#25655)

## [3.25.0] - 2026-06-27

### Added

- add app chat session navigation (#25637)

### Fixed

- recover orphaned worker branch for #25546 (#25638)

## [3.24.2] - 2026-06-27

### Changed

- remove duplicate 3.24.0 changelog (#25635)

## [3.24.1] - 2026-06-27

### Added

- add GUI account header menus (#25629)

## [3.24.0] - 2026-06-27

### Added

- add vault remote control helper (#25630)

### Fixed

- harden worker dispatch recovery (#25632)
- register the OpenCode aidevops plugin during non-interactive setup (#25631)

## [3.23.1] - 2026-06-27

### Changed

- Documentation: adopt serve-sim simulator test guidance (#25626)

### Fixed

- remediate dependency security alerts (#25627)

## [3.23.0] - 2026-06-26

### Added

- add encrypted vault sync transport (#25596)
- add vault device messaging (#25597)
- add vault audit helper (#25599)

### Fixed

- handle corrupted vault audit sequence (#25614)
- guard pulse prefetch cache temp file (#25616)
- log merge PR list failures (#25621)
- harden pulse cache jq input (#25617)
- harden vault message transport handling (#25618)
- harden vault sync import (#25619)
- ignore inactive queued check suites in REST status aggregation (#25620)

## [3.22.9] - 2026-06-26

### Fixed

- retry opencode project table replay (#25595)

## [3.22.8] - 2026-06-26

### Fixed

- avoid stale time on ops comments (#25594)

## [3.22.7] - 2026-06-26

### Changed

- Maintenance: mark t18011 complete (pr:#25591 completed:2026-06-26) [skip ci]
- Maintenance: sync ref:GH#25590 to TODO.md [skip ci]

## [3.22.6] - 2026-06-26

### Changed

- avoid large jq argv for cache JSON

### Fixed

- reconcile TODO task sync drift (#25588)

## [3.22.6] - 2026-06-26

### Fixed

- avoid jq argv E2BIG failures for large pulse and quality feedback JSON payloads (#25589)

## [3.22.5] - 2026-06-26

### Added

- add vault setup verification flow (#25554)

### Changed

- plan Vault security epic (#25586)
- Maintenance: update simplification state registry
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 47→46 (-1) [skip ci]
- Maintenance: reduce qlty smell count (#25575)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 48→47 (-1) [skip ci]
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 51→48 (-3) [skip ci]
- fix: harden vault device state writes (#25574)
- fix: tolerate unset HOME in vault migration (#25571)
- Maintenance: mark t18001 complete (pr:#25560 completed:2026-06-26) [skip ci]
- feat: migrate data planes behind vault (#25560)
- Maintenance: mark t18003 complete (pr:#25557 completed:2026-06-26) [skip ci]
- feat: add vault device fleet trust model (#25557)
- Maintenance: mark t18000 complete (pr:#25555 completed:2026-06-26) [skip ci]
- feat: gate managed session history behind vault (#25555)
- Maintenance: mark t17999 complete (pr:#25554 completed:2026-06-26) [skip ci]
- Maintenance: mark t18008 complete (pr:#25553 completed:2026-06-26) [skip ci]
- Maintenance: mark t17998 complete (pr:#25549 completed:2026-06-26) [skip ci]
- feat: add local vault broker (#25549)
- Maintenance: mark t17997 complete (pr:#25548 completed:2026-06-26) [skip ci]
- Documentation: define vault security architecture (#25548)
- Maintenance: sync ref:GH#25545 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25539 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25536 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25535 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25534 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25533 to TODO.md [skip ci]

### Fixed

- recover invalid pulse stats file (#25585)
- tolerate missing vault device registry (#25579)
- annotate CodeFactor subprocess safety (#25576)
- guard vault status label (#25573)
- run vault helper through sh (#25572)

## [3.22.4] - 2026-06-26

### Fixed

- prefer npm for opencode installs (#25532)

## [3.22.3] - 2026-06-26

### Changed

- Documentation: classify in-progress user messages (#25528)

## [3.22.2] - 2026-06-26

### Changed

- Maintenance: update simplification state registry
- Tests: cover exact tmp config home validation (#25525)
- fix: preserve runtime false grouping (#25510)
- fix: harden tmp config home validation (#25504)
- fix: harden github app cache dir expansion (#25475)
- Documentation: apply GUI ADR review feedback (#25469)
- Maintenance: update simplification state registry
- fix: isolate scanner cursor tmp fallback (#25445)
- Maintenance: update simplification state registry
- fix: make post-merge scanner yield safely (#25415)
- fix: restore scheduler test mocks (#25391)
- Maintenance: update simplification state registry

### Fixed

- harden issue dedup API fallback (#25527)
- filter verified review acknowledgements (#25526)
- simplify worker activity jq fallback (#25520)
- make worktree registry mkdir race-safe (#25503)
- clean home fallback test env (#25477)
- preserve runtime error false markers (#25462)
- scope todo lock tmp fallback (#25466)
- keep post-merge scanner active after stale cursor (#25433)
- harden local kill exit-code checks (#25430)
- guard post-merge scanner cursor HOME fallback (#25425)

## [3.22.1] - 2026-06-24

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- fix: stop macOS GUI services on termination (#25362)

### Fixed

- recover local-only worker branches (#25382)
- match synchronization acknowledgement order (#25367)

## [3.22.0] - 2026-06-23

### Added

- polish native GUI desktop app (#25356)

### Changed

- Maintenance: update simplification state registry

## [3.21.12] - 2026-06-22

### Changed

- fix: filter positive inline review acknowledgements (#25344)

### Fixed

- report actual merge target branch (#25351)

## [3.21.11] - 2026-06-21

### Changed

- route review feedback before mergeability skip (#25341)

## [3.21.10] - 2026-06-21

### Added

- expand GUI app interface (#25328)
- restart GUI app shell (#25324)

### Changed

- Refactor: reduce GUI interface complexity (for #25304) (#25331)
- refactor: split GUI app surfaces (#25335)

### Fixed

- preserve merge failure context for remediation (#25339)
- use CodeFactor-compatible GUI media queries (#25333)
- add CodeFactor miner guidance (#25330)
- address GUI shell review findings (#25326)
- add CodeFactor CI failure guidance (#25327)

## [3.21.10] - 2026-06-21

### Added

- expand GUI app interface (#25328)
- restart GUI app shell (#25324)

### Changed

- reduce GUI interface complexity (for #25304) (#25331)
- split GUI app surfaces (#25335)

### Fixed

- preserve merge failure context for remediation (#25339)
- use CodeFactor-compatible GUI media queries (#25333)
- add CodeFactor miner guidance (#25330)
- address GUI shell review findings (#25326)
- add CodeFactor CI failure guidance (#25327)

## [3.21.9] - 2026-06-21

### Added

- add GUI control graph (for #25304) (#25320)
- add OpenCode Desktop app isolation (#25316)
- make GUI shell app-like (#25319)
- add branded theme controls (#25318)

### Fixed

- resolve CodeFactor GUI CSS duplicates (#25323)
- address GUI Codacy annotations (#25322)

## [3.21.8] - 2026-06-21

### Added

- add read-only dashboard navigation (#25315)
- add macOS GUI launcher scaffold (#25306)
- add local read-only GUI scaffold (#25305)

### Changed

- publish planning files via PR on protected defaults (#25312)
- Tests: cover OpenCode DB env mocks (#25310)

### Fixed

- serve visible GUI from app launcher (#25314)
- detach macOS GUI launcher (#25311)

## [3.21.7] - 2026-06-21

### Changed

- Maintenance: mark t3610 complete (pr:#25299 completed:2026-06-20) [skip ci]

### Fixed

- refresh opencode main agent discovery (#25302)
- delay session title fallback (#25301)

## [3.21.6] - 2026-06-21

### Changed

- GUI testing and CI/CD strategy (#25298)

### Fixed

- avoid default title suffix race (#25297)

## [3.21.5] - 2026-06-21

### Changed

- Documentation: record GUI parent decomposition (#25296)

## [3.21.4] - 2026-06-20

### Changed

- Version bump and maintenance updates

## [3.21.3] - 2026-06-20

### Added

- add public relations agent (#25290)

### Fixed

- fallback session title from first prompt (#25289)

## [3.21.2] - 2026-06-20

### Changed

- fix shell env hook deps fallback (#25283)

### Fixed

- type OpenCode DB env overrides (#25284)

## [3.21.1] - 2026-06-20

### Changed

- Documentation: refresh README feature coverage
- Maintenance: bump ujson in the pip group across 1 directory (#25192)
- Documentation: clarify runner ExecStop race guard (#25273)
- Documentation: apply GUI ADR review feedback (#25277)
- Tests: cover unset serve-sim prompt response (#25272)

### Fixed

- use isolated OpenCode DB for session renames (#25278)
- preserve plugin debug error objects (#25271)

## [3.21.0] - 2026-06-20

### Added

- add serve-sim mobile testing support (#25250)

## [3.20.106] - 2026-06-20

### Fixed

- reduce session title suffix complexity (#25249)

## [3.20.105] - 2026-06-20

### Changed

- Documentation: emphasize GUI containment goals (#25246)

## [3.20.104] - 2026-06-20

### Changed

- Plan GUI control plane (#25240)
- Documentation: clarify SYNC_PAT bypass semantics (#25241)
- Maintenance: mark t3609 complete (pr:#25237 completed:2026-06-20) [skip ci]
- docs: define gui security trust boundaries (#25237)
- Maintenance: mark t3608 complete (pr:#25236 completed:2026-06-20) [skip ci]

## [3.20.103] - 2026-06-20

### Changed

- Documentation: add GUI control plane ADR (#25236)
- Maintenance: sync ref:GH#25234 to TODO.md [skip ci]
- Maintenance: reconcile task counter (3612->17995)
- Maintenance: sync ref:GH#25231 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25230 to TODO.md [skip ci]
- Maintenance: sync ref:GH#25229 to TODO.md [skip ci]

## [3.20.102] - 2026-06-20

### Changed

- Maintenance: update simplification state registry

### Fixed

- render org workflow comments during sync (#25224)

## [3.20.101] - 2026-06-20

### Changed

- Maintenance: sync ref:GH#25227 to TODO.md [skip ci]
- Documentation: update runner lifecycle runbook (#25216)
- Documentation: clarify runner unit cleanup checks (#25212)
- Maintenance: update simplification state registry
- Documentation: clarify runner docker foreground mode (#25199)
- Documentation: add self-hosted runner operations runbook (#25195)

## [3.20.100] - 2026-06-20

### Changed

- Maintenance: bump aiohttp in the pip group across 1 directory (#24953)

### Fixed

- harden repo health version-bump recovery (#25185)

## [3.20.99] - 2026-06-20

### Changed

- Documentation: prepare changelog for 3.20.99

### Fixed

- route r914 version bumps through PRs (#25181)

## [3.20.99] - 2026-06-20

### Fixed

- route r914 version bumps through PRs (#25181)

## [3.20.98] - 2026-06-20

### Changed

- Documentation: prepare changelog for 3.20.98
- Maintenance: mark t3604 complete (pr:#25176 completed:2026-06-19) [skip ci]
- render reusable workflow comment targets (#25176)
- Maintenance: update simplification state registry
- GH#25129/GH#25130/GH#25131: fix runtime observability signals (#25156)
- fix: guard qlty sweep against CDPATH stdout (#25161)
- fix: harden signature body git dir lookup (#25154)
- Tests: initialize prefetch detector invalid-input env (#25155)
- schedule opencode archive outside pulse (#25152)
- fix: trim cooldown response headers (#25148)
- Tests: cover invalid prefetch detector inputs (#25144)
- test: harden prefetch gh read detector (#25134)
- fix: harden prefetch gh wrapper test (#25124)
- Documentation: clarify issue requirement for documentation PRs (#25128)
- Maintenance: update simplification state registry

### Fixed

- harden opencode archive scheduler environment (#25163)
- stop scan after GraphQL exhaustion (#25126)
- harden oauth token response parsing (#25123)
- keep pulse rate-limit config static (#25112)
- guard dispatch claim chmod precheck (#25100)

## [3.20.98] - 2026-06-20

### Fixed

- render configured reusable workflow comment targets before caller drift comparison (#25176)

## [3.20.97] - 2026-06-20

### Changed

- fix: guard qlty sweep against CDPATH stdout (#25161)
- fix: harden signature body git dir lookup (#25154)
- Tests: initialize prefetch detector invalid-input env (#25155)
- schedule opencode archive outside pulse (#25152)
- fix: trim cooldown response headers (#25148)
- Tests: cover invalid prefetch detector inputs (#25144)
- test: harden prefetch gh read detector (#25134)
- fix: harden prefetch gh wrapper test (#25124)
- Documentation: clarify issue requirement for documentation PRs (#25128)
- Maintenance: update simplification state registry

### Fixed

- harden opencode archive scheduler environment (#25163)
- stop scan after GraphQL exhaustion (#25126)
- harden oauth token response parsing (#25123)
- keep pulse rate-limit config static (#25112)
- guard dispatch claim chmod precheck (#25100)

## [3.20.96] - 2026-06-19

### Changed

- fix: verify claim fallback umask at runtime (#25095)
- fix: validate required checks script path (#25083)
- fix: reuse worker merge permission checks (#25081)
- fix: preserve pulse batch search override (#25080)
- fix: guard empty REST issue search bodies (#25065)
- fix: harden dispatch claim fallback creation (#25064)
- Tests: cover jq stderr formats (#25063)
- fix: keep pulse jq parse errors visible (#24969)

### Fixed

- retain OpenCode sessions for 30 days (#25098)
- broaden jq stderr matcher (#25091)
- narrow jq stderr matcher (#25086)

## [3.20.95] - 2026-06-18

### Changed

- ramp pulse dispatch capacity (#25051)
- fix: address pulse review feedback (#25052)

## [3.20.94] - 2026-06-18

### Changed

- Documentation: prepare changelog for 3.20.94

### Fixed

- preserve REST Search cooldown headers (#25053)

## [3.20.94] - 2026-06-18

### Fixed

- preserve REST Search cooldown headers (#25053)

## [3.20.93] - 2026-06-18

### Changed

- fix: harden dispatch claim stderr fallback (#25046)
- fix: use script dir for dedup helper (#25039)
- Maintenance: update simplification state registry
- fix: combine gh shim repo metadata lookup (#25027)
- fix: reuse precomputed refill worker counts (#25009)
- fix: remove python dependency from newline test (#25010)
- Maintenance: update simplification state registry

### Fixed

- trust maintainer collaborators in worker merge gates (#25049)
- harden raw gh read wrapper test (#25048)
- reject zero pulse merge lock pid (#25043)
- propagate ruleset helper errors (#25023)
- remove eval from merge timing counters (#25024)

## [3.20.92] - 2026-06-18

### Fixed

- honor maintainer metadata in pulse role guard (#24998)
- check rulesets before stuck branchprotect 404 (#24997)
- classify dedup guard blocks before infra policy (#24994)

## [3.20.91] - 2026-06-18

### Added

- classify blockedBy native lookup gaps (#24981)

### Changed

- feat: skip Renovate Dependency Dashboard issues (#24990)

### Fixed

- allow maintainer metadata in gh write guard (#24992)
- guard in-cycle pulse merge lock (#24989)
- pause REST core reads after reset (#24986)

## [3.20.90] - 2026-06-18

### Fixed

- derive missing gh shim repo role (#24980)

## [3.20.89] - 2026-06-17

### Fixed

- enforce configurable worker floor

## [3.20.88] - 2026-06-17

### Fixed

- make pulse search prefetch last-resort (#24971)

## [3.20.87] - 2026-06-17

### Changed

- Maintenance: update simplification state registry
- Maintenance: remove invalid OAuth task ID (#24955)

### Fixed

- retry dispatch claim comment posts (#24970)

## [3.20.86] - 2026-06-17

### Fixed

- harden pulse GitHub reliability (#24952)

## [3.20.85] - 2026-06-16

### Changed

- handle large review scanner head file lists (#24936)

## [3.20.84] - 2026-06-16

### Changed

- Documentation: clarify documentation-only contributions (#24929)
- Maintenance: sync ref:GH#24931 to TODO.md [skip ci]

## [3.20.83] - 2026-06-16

### Changed

- Documentation: add optional website trust pages
- Documentation: clarify documentation-only contributions (#24928)

## [3.20.82] - 2026-06-16

### Changed

- Documentation: add Outscraper Context7 docs snapshot

### Fixed

- harden simplification NMR test (#24925)

## [3.20.81] - 2026-06-16

### Changed

- Add bounded GitHub cooldown diagnostics (#24909)
- Maintenance: update simplification state registry

## [3.20.80] - 2026-06-16

### Changed

- Documentation: add universal app record field guidance
- refactor: split signature detection helpers (#24897)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 49→46 (-3) [skip ci]
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 51→49 (-2) [skip ci]
- refactor: reduce signature hook complexity (#24895)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 53→51 (-2) [skip ci]

## [3.20.79] - 2026-06-16

### Fixed

- correct profile AI hour semantics (#24888)
- trust maintainer collaborator NMR comments (#24893)

## [3.20.78] - 2026-06-16

### Fixed

- unblock trusted ever-NMR simplification issues (#24891)

## [3.20.77] - 2026-06-16

### Changed

- Documentation: update changelog for 3.20.77

### Fixed

- preserve GitHub cooldown provenance (#24887)

## [3.20.77] - 2026-06-16

### Fixed

- preserve GitHub cooldown response provenance (#24887)

## [3.20.76] - 2026-06-16

### Fixed

- trust maintainer simplification sweeps (#24885)
- surface OAuth refresh failures (#24883)
- include systemd timer freshness triage (#24880)
- harden qlty sweep directory change (#24879)

## [3.20.75] - 2026-06-15

### Changed

- Maintenance: mark t3603 complete (pr:#24871 completed:2026-06-15) [skip ci]
- include wrapper OpenCode session DBs (#24871)
- Maintenance: sync ref:GH#24870 to TODO.md [skip ci]

## [3.20.74] - 2026-06-15

### Fixed

- preserve NMR for security-sensitive issues (#24868)

## [3.20.73] - 2026-06-15

### Changed

- Maintenance: mark t3602 complete (pr:#24867 completed:2026-06-15) [skip ci]
- classify profile temp sessions as workers (#24867)
- Maintenance: sync ref:GH#24866 to TODO.md [skip ci]

## [3.20.72] - 2026-06-15

### Changed

- Maintenance: mark t3601 complete (pr:#24865 completed:2026-06-15) [skip ci]
- add GitHub read ramp pacing (#24865)

## [3.20.71] - 2026-06-15

### Changed

- install complexity scheduler with pulse (#24864)

## [3.20.70] - 2026-06-15

### Changed

- Documentation: update changelog for 3.20.70

### Fixed

- add systemd dashboard freshness remediation (#24860)

## [3.20.70] - 2026-06-15

### Fixed

- add Linux/systemd dashboard freshness remediation (#24860)

## [3.20.69] - 2026-06-15

### Fixed

- run qlty sweep from repo path (#24859)

## [3.20.68] - 2026-06-15

### Changed

- fix profile session metrics (#24858)

## [3.20.67] - 2026-06-15

### Added

- add design init and guideline exports (#24838)
- add design guidelines handoff (#24836)

### Changed

- test: improve nostr vpn privacy guide diagnostics (#24853)
- Maintenance: update simplification state registry

### Fixed

- handle behind native auto-merge PRs (#24856)

## [3.20.66] - 2026-06-15

### Fixed

- refresh profile metrics from complete local history (#24833)

## [3.20.65] - 2026-06-15

### Changed

- Maintenance: mark t3600 complete (pr:#24826 testing:runtime-verified)

### Fixed

- harden README badge rendering (#24831)
- label orphan recovery PRs in review (#24830)

## [3.20.64] - 2026-06-15

### Changed

- Maintenance: sync ref:GH#24827 to TODO.md [skip ci]
- Documentation: expand app-stack architecture guidance (#24826)
- Maintenance: update simplification state registry

## [3.20.63] - 2026-06-15

### Changed

- Documentation: document job-level CI log fallback (#24818)

### Fixed

- add CI heartbeat guidance (#24823)
- require dependency evidence for error mappings (#24820)

## [3.20.62] - 2026-06-15

### Changed

- Tests: cover configured orphan recovery PR base (#24805)
- Maintenance: update simplification state registry
- fix: harden orphan recovery base handling (#24804)
- Documentation: clarify renderer secret storage boundary (#24791)
- fix provider multiplier config fallback (#24779)
- Maintenance: update simplification state registry

### Fixed

- allow linked worktree gh body files (#24810)
- mirror CI changed-file lint guidance (#24807)
- make gh wrappers safe from zsh (#24806)
- allow orphan recovery diagnostic command (#24803)
- use configured base for orphan recovery (#24799)
- harden worker ledger schema copy (#24794)
- harden worker migration ledger replacement (#24784)

## [3.20.61] - 2026-06-14

### Changed

- Maintenance: mark t3599 complete (pr:#24767 completed:2026-06-14) [skip ci]
- docs: add app stack guidance (#24767)

## [3.20.60] - 2026-06-14

### Changed

- fix: replace stale opencode worker db ledgers
- Maintenance: sync ref:GH#24768 to TODO.md [skip ci]
- fix: raise provider account capacity default (#24766)
- Maintenance: update simplification state registry
- fix: harden collaborator current user lookup (#24763)

### Fixed

- reset zero-progress on conflict progress (#24762)

## [3.20.59] - 2026-06-13

### Changed

- Tests: use portable literal dollar grep (#24753)
- Tests: address scheduler review followups (#24752)
- fix: harden collaborator permission fallback parser (#24749)

### Fixed

- recheck GitHub write identity after auth rotation (#24755)
- harden gh api path parsing (#24751)

## [3.20.58] - 2026-06-13

### Changed

- fix: harden opencode worker db migration repair (#24735)
- Maintenance: update simplification state registry
- Tests: sync t2988 reconcile budget coverage (#24731)
- Maintenance: mark t2199 complete (pr:#24732 completed:2026-06-13) [skip ci]
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- guard automated GitHub writes by repo permission (#24736)
- block recovered merge-stuck dispatch (#24730)
- harden gh shim repo extraction (#24724)

## [3.20.57] - 2026-06-12

### Added

- expose worker diagnostic failure families (#24699)

### Changed

- Maintenance: mark t3598 complete (pr:#24719 completed:2026-06-12) [skip ci]
- fix headless external gh write guard (#24719)
- Maintenance: sync ref:GH#24720 to TODO.md [skip ci]
- Tests: cover scheduler review regressions (#24717)
- fix: namespace pulse merge refresh locals (#24714)
- Maintenance: update simplification state registry

### Fixed

- expand sibling PR dispatch dedup (#24701)
- classify local worker runtime diagnostics (#24700)

## [3.20.56] - 2026-06-12

### Changed

- Maintenance: update simplification state registry

### Fixed

- centralize routine systemd schedules (#24698)

## [3.20.55] - 2026-06-11

### Changed

- fix: harden opencode db threshold handling (#24686)

### Fixed

- verify OpenAI OAuth fallback health (#24695)

## [3.20.54] - 2026-06-11

### Changed

- Tests: guard headless status temp cleanup (#24684)
- Documentation: update asc-cli install command (#24667)

### Fixed

- harden gh merge cache remediation (#24685)
- classify anthropic credit exhaustion (#24683)

## [3.20.53] - 2026-06-11

### Changed

- Maintenance: update simplification state registry

### Fixed

- record canary quota backoff (#24671)

## [3.20.52] - 2026-06-10

### Changed

- Documentation: deduplicate 3.20.51 changelog

## [3.20.51] - 2026-06-10

### Changed

- Warn on shell-only headless allowlist (#24664)

## [3.20.50] - 2026-06-10

### Fixed

- retry gh pr merge after stale 401 cache (#24662)
- refresh unknown mergeable before conflict handling (#24661)

## [3.20.49] - 2026-06-10

### Changed

- Documentation: deduplicate 3.20.48 changelog

## [3.20.48] - 2026-06-10

### Fixed

- verify OpenAI OAuth fallback before recording provider health after rejected static keys (#24660)

## [3.20.47] - 2026-06-10

### Changed

- fix: harden opencode db threshold handling (#24654)
- fix: harden duplicate consolidation parsing locals (#24650)
- Maintenance: update simplification state registry

### Fixed

- preserve opencode oauth in ai research (#24659)
- isolate pulse worker logs per user (#24622)

## [3.20.46] - 2026-06-10

### Changed

- fix pulse PR gates on contributor repos

## [3.20.45] - 2026-06-10

### Changed

- guard review-thread dispatch with per-PR lock (#24626)

## [3.20.44] - 2026-06-10

### Changed

- Maintenance: mark t3597 complete (pr:#24629 completed:2026-06-10) [skip ci]
- Satisfy release ShellCheck path stub (#24629)
- Maintenance: sync ref:GH#24628 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- feat: add pulse cadence API diagnostics (#24619)

### Fixed

- extend pulse-merge systemd timeout (#24627)

## [3.20.43] - 2026-06-09

### Fixed

- reword compact opencode db notices (#24618)

## [3.20.42] - 2026-06-09

### Changed

- perf: count cache decisions in one pass (#24610)
- feat: adopt ClaudeBar v0.4.66 setup upgrade (#24570)
- Maintenance: update simplification state registry
- fix: ignore routine ops audit comments (#24593)
- feat: instrument PR view cache decisions (#24588)

### Fixed

- classify OpenAI quota probe failures (#24616)
- narrow ever-nmr blocker classifier (#24612)

## [3.20.41] - 2026-06-09

### Added

- add compact API budget diagnostics (#24586)

### Changed

- enforce ruleset required PR approvals (#24585)
- perf: reuse pulse PR metadata context (#24589)
- Tests: enforce PR metadata freshness classes (#24587)

## [3.20.40] - 2026-06-09

### Fixed

- fail closed on native blockedBy lookup gaps (#24584)

## [3.20.39] - 2026-06-09

### Changed

- Maintenance: update simplification state registry

### Fixed

- narrow ever-nmr blocker classifier (#24580)

## [3.20.38] - 2026-06-08

### Changed

- Tests: annotate git safety guard helper (#24572)

### Fixed

- hold orphan retries with remote children (#24573)

## [3.20.37] - 2026-06-08

### Changed

- fail closed pulse write guard fallback (#24571)
- Maintenance: mark t3596 complete (pr:#24569 completed:2026-06-08) [skip ci]
- Maintenance: sync ref:GH#24567 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.20.36] - 2026-06-08

### Changed

- fix: optimise FOSS dispatch guards (#24558)

### Fixed

- suppress resolved review feedback summaries (#24563)
- escape reusable workflow github path regexes (#24562)
- preserve README count qualifier (#24560)

## [3.20.35] - 2026-06-08

### Fixed

- add maintainer gate permission fallback (#24549)

## [3.20.34] - 2026-06-08

### Changed

- Maintenance: update simplification state registry
- fix: suppress repeated FOSS dispatches (#24545)

### Fixed

- enforce GitHub rate-limit cooldown headers (#24548)

## [3.20.33] - 2026-06-08

### Changed

- Maintenance: mark t3595 complete (pr:#24543 completed:2026-06-08) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- pin loc badge tokei install

## [3.20.32] - 2026-06-07

### Changed

- Maintenance: mark t3594 complete (pr:#24538 completed:2026-06-07) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- support configured reusable workflow targets (#24538)

## [3.20.31] - 2026-06-07

### Fixed

- dispatch review thread remediation on merge blockers (#24540)

## [3.20.30] - 2026-06-07

### Changed

- Documentation: improve README positioning and humanise routing (#24539)

## [3.20.29] - 2026-06-07

### Changed

- Maintenance: update simplification state registry

### Fixed

- clean up repo sync auth capture (#24534)
- improve gh checks timeout portability (#24532)

## [3.20.28] - 2026-06-07

### Changed

- route collaborator permission checks through app auth (#24511)

## [3.20.27] - 2026-06-07

### Changed

- use gh auth fallback for repo-sync (#24510)

## [3.20.26] - 2026-06-07

### Changed

- Maintenance: update simplification state registry

### Fixed

- prewarm isolated opencode databases

## [3.20.25] - 2026-06-07

### Fixed

- reuse project opencode shards
- reuse project opencode shards

## [3.20.24] - 2026-06-07

### Fixed

- mention review thread authors in replies (#24508)

## [3.20.23] - 2026-06-07

### Fixed

- restrict stats routines to maintainers (#24507)

## [3.20.22] - 2026-06-07

### Fixed

- preserve PR review scanner repo slug fields (#24505)

## [3.20.21] - 2026-06-06

### Changed

- Documentation: add t3593 collaborator permission auth brief (#24499)

### Fixed

- prewarm isolated opencode databases

## [3.20.20] - 2026-06-06

### Changed

- Version bump and maintenance updates

## [3.20.19] - 2026-06-06

### Changed

- Maintenance: update simplification state registry

### Fixed

- keep opencode launcher TUI clean
- keep opencode launcher TUI clean

## [3.20.18] - 2026-06-06

### Changed

- enforce role-aware review-thread automation (#24493)
- fix: sanitize zero-progress threshold (#24491)
- Maintenance: update simplification state registry
- Maintenance: bump pyarrow in the pip group across 1 directory (#24473)

### Fixed

- ignore review gate for trusted dependabot CI (#24478)

## [3.20.17] - 2026-06-06

### Added

- isolate opencode launch databases

## [3.20.16] - 2026-06-06

### Changed

- Maintenance: update simplification state registry

### Fixed

- trust safe dependabot updates (#24476)

## [3.20.15] - 2026-06-06

### Fixed

- edge-trigger zero-progress meta issue filing (#24475)

## [3.20.14] - 2026-06-06

### Changed

- fix: skip closed issue dispatch before claim (#24440)
- fix: queue ruleset-blocked pulse merges (#24439)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: bump aiohttp from 3.13.4 to 3.14.0 in the pip group across 1 directory (#24427)
- Maintenance: update simplification state registry

### Fixed

- sync opencode migration ledger tables (#24474)
- simplify native auto merge defer handling (#24446)
- close stale zero-progress meta issues (#24443)
- repair opencode worker db migration seeding (#24433)

## [3.20.13] - 2026-06-05

### Changed

- Maintenance: bump aiohttp from 3.13.4 to 3.14.0 in the pip group across 1 directory (#24427)
- Maintenance: update simplification state registry

## [3.20.12] - 2026-06-04

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- add pulse PR review-thread response stage (#24426)

## [3.20.11] - 2026-06-03

### Added

- OpenCode hidden session lookup for active child sessions, archived sessions, and project-id drift diagnostics (#24412)

### Changed

- Maintenance: update simplification state registry

### Fixed

- close superseded duplicate PRs after issue solved (#24403)

## [3.20.10] - 2026-06-02

### Changed

- Version bump and maintenance updates

## [3.20.9] - 2026-06-02

### Changed

- fix: harden dispatch claim assignment guard (#24400)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- fix: count merge-in-progress as pulse progress (#24384)
- Maintenance: update simplification state registry
- fix: avoid cleanup reversal broken pipes (#24379)

### Fixed

- preserve recently updated OpenCode sessions during archive (#24404)
- classify benign release unlock failures (#24380)
- stop stale headless model pulse warning (#24378)

## [3.20.8] - 2026-06-01

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- defer OpenAI model limits to OpenCode (#24371)
- clarify headless source repo paths (#24367)
- reuse merge PR metadata (#24366)

## [3.20.7] - 2026-06-01

### Changed

- fix: block maintainer gate bypasses (#24357)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

## [3.20.6] - 2026-05-31

### Changed

- Maintenance: update simplification state registry
- exclude pending required checks from zero-progress (#24312)
- detect legacy status error states (#24316)
- fix merge-stuck legacy status detection (#24314)
- scan orphaned health dashboards (#24307)
- Tests: guard opencode continuation seeding (#24304)
- surface stale dashboard refresh failures (#24265)
- fix: quote runner health jq filters (#24297)
- fix: normalize token worker path detection (#24280)

### Fixed

- harden PR required checks fallback (#24346)
- handle pending PR required checks fallback (#24329)
- ignore stale contributor dashboards (#24310)
- exclude manual interactive PRs from zero-progress signal (#24177)

## [3.20.5] - 2026-05-29

### Changed

- fix: preserve report heading anchor state (#24270)
- fix: add infrastructure dispatch blocker (#24269)
- avoid generated anchor suffix collisions
- Documentation: adopt ClaudeBar Antigravity support (#24262)
- Maintenance: update simplification state registry
- normalize token worker path detection (#24257)
- fix: map merged PR fields in REST projection (#24245)

### Fixed

- block infrastructure advisory dispatch (#24263)
- harden playwright grep matching (#24258)

## [3.20.4] - 2026-05-28

### Changed

- Maintenance: update simplification state registry

### Fixed

- align token use report tables (#24243)

## [3.20.3] - 2026-05-28

### Changed

- fix: auto-resume runner health breaker (#24228)

### Fixed

- clarify token use report totals (#24230)

## [3.20.2] - 2026-05-28

### Fixed

- reduce report token use helper complexity (#24223)

## [3.20.1] - 2026-05-28

### Changed

- Maintenance: prepare 3.20.1 changelog
- Maintenance: update simplification state registry

### Fixed

- lock approval conversations via REST fallback (#24222)

## [3.20.1] - 2026-05-28

### Fixed

- lock approval conversations via REST fallback (#24222)

## [3.20.0] - 2026-05-28

### Added

- add token use session report (#24220)

### Changed

- Maintenance: sync ref:GH#24221 to TODO.md [skip ci]
- Refactor: iterate mermaid adjacent pairs with zip (#24219)
- Maintenance: update simplification state registry
- fix: preserve table separator data rows (#24200)
- fix: validate report style slugs (#24192)
- Maintenance: update simplification state registry
- Refactor: clarify report css template flow (#24166)
- Maintenance: update simplification state registry

### Fixed

- gate opencode brew prefix lookup (#24214)
- keep optional label lookup non-fatal (#24196)
- keep branch fallback non-fatal (#24167)
- align report component followups (#24170)
- defer version-manager branch lookup (#24163)
- fall back for empty raised paper token (#24165)
- optimize worker terminal completion checks (#24164)

## [3.19.5] - 2026-05-26

### Fixed

- confirm terminal worker completion state (#24151)

## [3.19.4] - 2026-05-26

### Fixed

- seed isolated opencode continuation sessions (#24150)

## [3.19.2] - 2026-05-26

### Changed

- Maintenance: update simplification state registry

## [3.19.1] - 2026-05-26

### Changed

- Add augmentcode bot skip rules (#24112)
- Maintenance: update simplification state registry

### Fixed

- honor report raised paper token (#24137)
- repair lottiefiles report HTML nesting (#24134)
- keep report action prompts inside sections (#24131)
- include dispatch cleanup exit code (#24113)

## [3.19.0] - 2026-05-25

### Changed

- Maintenance: update simplification state registry

## [3.18.1] - 2026-05-25

### Fixed

- deduplicate 3.18.0 changelog

## [3.18.0] - 2026-05-25

### Added

- Add modular report markdown renderer and report example outputs (#24060)

### Changed

- Maintenance: prepare 3.18.0 changelog
- Restore bulk dispatch label sweep (#24104)
- Harden Nostr VPN package expansion (#24103)
- Address report style review follow-up (#24102)
- Update simplification state registry

### Fixed

- Handle escaped backslashes in Markdown tables (#24105)
- Harden version-manager headless worker guard (#24101)

## [3.17.32] - 2026-05-25

### Changed

- version report PDF exports (#24088)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 53→52 (-1) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- tighten health sentinel abstain assertion (#24099)
- guard issue-worker release operations (#24086)
- simplify dispatch cleanup label matching (#24081)

## [3.17.31] - 2026-05-25

### Changed

- fix: harden report markdown rendering (#24074)
- fix: preserve service interruption kill reason (#24078)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- preserve service interruption kill reason (#24079)
- preserve dispatch label cleanup exit codes (#24073)
- exclude manual interactive PRs from zero-progress signal (#23940)

## [3.17.30] - 2026-05-24

### Changed

- fix: improve rtk manual install hints (#24055)
- fix: harden dispatch label cleanup (#24051)
- Maintenance: update simplification state registry
- Documentation: clarify RTK status fallback guidance (#24036)

### Fixed

- preserve service interruption exhaustion metrics (#24059)
- address LLM visibility report CSS review followup (#24058)
- clear stale auto-dispatch labels on close
- align LLM visibility report CSS tokens (#24035)
- harden report renderer parsing (#24034)

## [3.17.29] - 2026-05-23

### Added

- register reports output plane (#24005)

### Changed

- Documentation: add design report guidance (#24006)
- Documentation: add AI search reporting guidance (#24007)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- consolidate partial closeout issue parsing (#24002)
- tighten worker terminal completion checks (#23994)
- narrow RTK git status regression guidance (#23993)
- cache pulse PR list provider reads (#23714)
- treat terminal worker state as complete

## [3.17.28] - 2026-05-22

### Changed

- clarify headless canary expectation (#23972)
- harden review source PR extraction (#23973)
- reuse ruleset data in posture checks (#23974)
- Maintenance: update simplification state registry

### Fixed

- streamline AI research auto fallback by resolving Anthropic credentials once (#23969)

## [3.17.27] - 2026-05-22

### Changed

- Maintenance: update simplification state registry

### Fixed

- pin canary to vanilla opencode agent (#23953)
- prefer opencode for AI research auto (#23956)

## [3.17.26] - 2026-05-22

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- respect closed native blockedBy relationships
- add opencode AI research fallback (#23955)
- require linked issue PR guidance (#23951)

## [3.17.25] - 2026-05-21

### Changed

- Version bump and maintenance updates

## [3.17.24] - 2026-05-21

### Changed

- Tests: support deployed orphan cleanup layout

## [3.17.23] - 2026-05-21

### Changed

- docs: adopt upstream watch updates (#23946)
- Maintenance: update simplification state registry
- require partial parent closeout (#23942)

### Fixed

- fail closed on dispatch claim errors (#23943)
- expand orphan worktree directory patterns
- trash orphaned worktree directories

## [3.17.22] - 2026-05-21

### Fixed

- cover review scanner supersession (#23933)

## [3.17.21] - 2026-05-21

### Changed

- Maintenance: update simplification state registry

### Fixed

- pass repo slug to fallback worker launch (#23935)

## [3.17.20] - 2026-05-21

### Changed

- Maintenance: update simplification state registry

### Fixed

- parse numeric issue cleanup branches
- bound dashboard person-stats rate probes (#23799)

## [3.17.19] - 2026-05-21

### Changed

- Version bump and maintenance updates

## [3.17.18] - 2026-05-21

### Fixed

- archive terminal cleanup worktrees

## [3.17.17] - 2026-05-21

### Fixed

- audit local-only worktree skips

## [3.17.16] - 2026-05-21

### Changed

- Maintenance: update simplification state registry

### Fixed

- log age-ineligible worktree skips

## [3.17.15] - 2026-05-21

### Fixed

- strip HTML comments before parsing TODO.md tasks (GH#17804) (#23904)

## [3.17.14] - 2026-05-21

### Fixed

- archive stale local PR worktrees

## [3.17.13] - 2026-05-21

### Fixed

- migrate worktree owner registry on reads

## [3.17.12] - 2026-05-20

### Fixed

- expire stale reused worktree owners

## [3.17.11] - 2026-05-20

### Changed

- Documentation: clean up changelog duplicates (#23900)

### Fixed

- preserve closed issue unproven cleanup branches
- reduce triage dispatch complexity (#23899)

## [3.17.10] - 2026-05-20

### Fixed

- archive closed issue worktrees early

## [3.17.9] - 2026-05-20

### Fixed

- fail closed on unknown worktree cleanup PR proof

## [3.17.8] - 2026-05-20

### Changed

- Maintenance: update simplification state registry

### Fixed

- pass repo to worktree cleanup PR lookups

## [3.17.7] - 2026-05-20

### Fixed

- classify merged PR worktrees after ancestry mismatch

## [3.17.6] - 2026-05-20

### Fixed

- preserve stale local worktree branches

## [3.17.5] - 2026-05-20

### Fixed

- keep triage prelaunch failures retryable (#23882)

## [3.17.4] - 2026-05-20

### Changed

- Version bump and maintenance updates

## [3.17.3] - 2026-05-20

### Fixed

- fix: PR salvage test temp cleanup (#23877)
- fix: preserve PR salvage test temp cleanup (#23873)

## [3.17.2] - 2026-05-20

### Changed

- Maintenance: update simplification state registry
- fix: simplify framework routing dedup check (#23866)

### Fixed

- address xurl review followup (#23869)
- simplify pulse multiplier fallback (#23867)
- handle empty issue search dedup (#23853)

## [3.17.1] - 2026-05-20

### Fixed

- add pulse account multiplier config fallback (#23852)

## [3.17.0] - 2026-05-20

### Added

- add ObscuraVPN agent (#23849)

## [3.16.0] - 2026-05-20

### Added

- add xurl X API capability (#23844)

## [3.15.69] - 2026-05-20

### Changed

- Maintenance: bump idna in the pip group across 1 directory (#23842)

### Fixed

- preserve merged PR state in REST fallback (#23843)

## [3.15.68] - 2026-05-19

### Changed

- Maintenance: update simplification state registry
- Documentation: clarify timeout fallback marker guidance (#23839)
- fix secure PR salvage test temp file (#23835)
- fix: harden body-file signature repair (#23834)

### Fixed

- harden worktree cleanup PR branch matching (#23838)
- harden body-file signature repair (#23836)

## [3.15.67] - 2026-05-19

### Fixed

- handle no-newline PR list output (#23823)

## [3.15.66] - 2026-05-19

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Documentation: clarify person-stats timeout brief (#23815)
- Exempt machine protocols from signature repair (#23811)
- Maintenance: update simplification state registry

### Fixed

- prioritize PR state in cleanup classifier (#23822)
- simplify blocked-by parser regex (#23819)
- support exact PR salvage scans (#23797)
- no-op repair for signed dynamic gh bodies (#23796)

## [3.15.65] - 2026-05-19

### Changed

- Exempt machine protocols from signature repair (#23811)
- Maintenance: update simplification state registry

### Fixed

- support exact PR salvage scans (#23797)
- no-op repair for signed dynamic gh bodies (#23796)

## [3.15.64] - 2026-05-19

### Changed

- Maintenance: update simplification state registry

### Fixed

- allow squash-merged worktree cleanup (#23795)

## [3.15.63] - 2026-05-18

### Changed

- Maintenance: update simplification state registry

### Fixed

- extract timeout mock helper (#23792)
- harden supply-chain test cleanup guard (#23790)

## [3.15.62] - 2026-05-18

### Changed

- Maintenance: update simplification state registry
- Tests: isolate complexity gate test outputs (#23596)
- Maintenance: update simplification state registry
- Documentation: categorize changelog fix entry (#23781)
- Tests: include cp and jq in no-node path (#23777)
- Maintenance: update simplification state registry
- Maintenance: mark t3591 complete (pr:#23764 completed:2026-05-18) [skip ci]

### Fixed

- parse compact blocked-by dispatch refs (#23786)
- salvage labelless PR fixture cleanup (#23538)
- name person stats partial exit (#23783)
- bound person stats GitHub calls (#23764)

## [3.15.61] - 2026-05-18

### Changed

- Maintenance: update simplification state registry
- Maintenance: mark t3591 complete (pr:#23764 completed:2026-05-18) [skip ci]

### Fixed

- bound person stats GitHub calls (#23764)

## [3.15.60] - 2026-05-18

### Changed

- Maintenance: sync ref:GH#23761 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- quote planning next-id assignments (#23762)

## [3.15.59] - 2026-05-17

### Changed

- Tests: isolate dispatch tests from gh REST fallback env (#23741)
- Maintenance: update simplification state registry
- fix: harden profile AI stats source selection (#23740)

### Fixed

- consolidate dispatch hold label semantics
- guard supply-chain test cleanup helper (#23754)
- simplify pulse lifecycle pipe handling (#23753)
- deduplicate supply-chain test cleanup (#23752)
- guard issue create status label args (#23742)

## [3.15.58] - 2026-05-17

### Changed

- Maintenance: update simplification state registry

### Fixed

- suppress pulse PID broken pipe noise (#23719)
- reuse resolved claim runner in repo state guard (#23735)
- harden pulse PR cache cleanup (#23733)
- document FOSS label parsing behavior (#23731)

## [3.15.57] - 2026-05-17

### Fixed

- keep profile AI stats source-consistent
- block external repo claim spam (#23710)

## [3.15.56] - 2026-05-16

### Fixed

- reduce full-loop gate complexity
- split maintainer hold and review gates

## [3.15.55] - 2026-05-16

### Changed

- Maintenance: update simplification state registry
- Documentation: normalize changelog spelling (#23703)
- tighten supply-chain self-reference path matching (#23702)
- Maintenance: update simplification state registry
- Refactor: centralize framework issue flag parsing (#23674)
- Tests: exercise worktree owner registration (#23667)
- Documentation: normalize changelog spelling (#23668)

### Fixed

- preserve dirty worktrees and reflog-only WIP (#23677) (#23678)
- report supply-chain test setup failures (#23707)
- harden label invariant jq labels handling (#23708)
- harden dispatch test mocks (#23701)
- harden pulse PR cache cleanup (#23699)
- simplify non-task label jq detection (#23698)
- respect FOSS disclosure opt-out (#23700)
- preserve model selection failure status (#23696)
- use pathlib as_uri in headless canary test (#23697)
- harden blocker candidate handling (#23694)
- harden benign ledger parent creation (#23693)
- pass FOSS worker issue context (#23680)
- use portable grep alternation in pulse test (#23676)
- use portable canary grep (#23675)
- export benign ledger in dispatch max (#23673)
- simplify benign ledger parent handling (#23672)
- reuse extracted task line for blocker checks (#23671)
- use python URL quoting in headless canary test (#23670)
- align headless runtime local declarations (#23669)
- expose dispatch worktree registration failures (#23666)
- harden GitHub cooldown state writes (#23665)
- extend pulse PR metadata cache (#23663)
- correct non-task label detection (#23664)
- harden supply-chain advisory scan filtering (#23662)
- preserve FOSS label arrays during dispatch (#23659)
- make FOSS dispatch try all configured labels and expand repo paths (#23644)

## [3.15.54] - 2026-05-15

### Fixed

- skip orphan recovery comments on closed issues (#23642)

## [3.15.53] - 2026-05-15

### Fixed

- ignore scanner self-reference IOCs (#23641)

## [3.15.52] - 2026-05-15

### Added

- prioritize low-complexity pulse dispatch (#23612)
- prioritize solvable pulse dispatch candidates (#23610)

### Changed

- harden headless canary review follow-up (#23632)
- Tests: isolate USERPROFILE in pool auth startup test (#23631)
- fix: export dispatch benign block ledger (#23628)
- Maintenance: bump the pip group across 1 directory with 7 updates
- support auto-dispatch framework issue labels (#23607)
- Maintenance: update simplification state registry

### Fixed

- register manual dispatch worktrees (#23639)
- add shared GitHub secondary-rate-limit cooldown (#23638)
- dedupe pulse PR view cache reads (#23637)
- harden tier metadata refresh checks (#23633)
- simplify OAuth pool token empty check (#23630)
- robustly extract task lines for evidence (#23634)
- ignore routine telemetry in label invariant triage (#23623)
- refresh external pulse benign ledgers (#23627)
- preserve worker headless export overrides (#23624)
- make framework auto-dispatch issues dispatchable (#23629)
- normalize pulse dispatch labels (#23626)
- tolerate review gate status permission errors (#23608)

## [3.15.51] - 2026-05-15

### Added

- prioritize low-complexity pulse dispatch (#23612)
- prioritize solvable pulse dispatch candidates (#23610)

### Changed

- Tests: isolate USERPROFILE in pool auth startup test (#23631)
- fix: export dispatch benign block ledger (#23628)
- Maintenance: bump the pip group across 1 directory with 7 updates
- support auto-dispatch framework issue labels (#23607)
- Maintenance: update simplification state registry

### Fixed

- harden tier metadata refresh checks (#23633)
- simplify OAuth pool token empty check (#23630)
- robustly extract task lines for evidence (#23634)
- ignore routine telemetry in label invariant triage (#23623)
- refresh external pulse benign ledgers (#23627)
- preserve worker headless export overrides (#23624)
- make framework auto-dispatch issues dispatchable (#23629)
- normalize pulse dispatch labels (#23626)
- tolerate review gate status permission errors (#23608)

## [3.15.50] - 2026-05-14

### Fixed

- refresh tier metadata after validator (#23603)

## [3.15.49] - 2026-05-14

### Fixed

- canary works on OAuth-only hosts (drop --pure, load plugin, headless flag, benign probe) (#23599)

## [3.15.48] - 2026-05-14

### Fixed

- stop seeding pending pool auth (#23600)

## [3.15.47] - 2026-05-14

### Changed

- Tests: guard phase parent mock JSON (#23585)
- Tests: cover missing pulse upstream refs (#23583)
- fix phase parent jq assignment quoting (#23569)
- Documentation: replace Python body-file examples with heredocs (#23565)
- parse systemd worker properties once (#23563)
- Tests: cover Homebrew OpenCode early return (#23539)

### Fixed

- use OAuth pool as 4th Anthropic credential source in ai-research-helper.sh + key auth-error off rc=2 (#23595)
- align oauth pool fallback schema (#23593)
- scope close state checks to task line (#23592)
- preserve dispatch benign block ledger across refills (#23591)
- preserve external pulse benign ledger (#23590)
- handle unterminated systemd PID properties (#23589)
- respect TODO-derived issue status labels (#23586)
- centralize pulse merge PR fields (#23587)
- localize worker headless exports (#23588)
- validate contribution watch prerequisites before scan jq (#23584)
- harden phase parent metadata parsing (#23582)
- respect no-auto-dispatch in phase sequencing (#23568)
- align worker origin detection (#23567)
- preserve diagnostics in optional helpers (#23566)
- consolidate phase parent metadata parsing (#23564)
- optimize systemd pid property parsing (#23562)
- scope benign dispatch block ledger to cycle (#23561)
- clarify pulse upstream verification failures (#23560)
- harden canonical sweep cwd change (#23559)
- skip unsafe pulse repo refreshes (#23546)
- run canonical worktree sweeps from repo cwd (#23545)
- treat active claim dispatch blocks as benign (#23547)
- skip unconfigured optional pulse routines (#23544)

## [3.15.46] - 2026-05-14

### Changed

- Tests: cover Homebrew OpenCode early return (#23539)

### Fixed

- skip unsafe pulse repo refreshes (#23546)
- run canonical worktree sweeps from repo cwd (#23545)
- treat active claim dispatch blocks as benign (#23547)
- skip unconfigured optional pulse routines (#23544)

## [3.15.45] - 2026-05-14

### Changed

- Maintenance: mark t3590 complete (pr:#23537 completed:2026-05-14) [skip ci]

### Fixed

- skip closed parent phase auto-filing

## [3.15.44] - 2026-05-14

### Changed

- Maintenance: mark t17994 complete (pr:#23536 completed:2026-05-14) [skip ci]

### Fixed

- resolve systemd worker pid handoff (#23535)
- skip closed parent phase auto-filing (#23534)

## [3.15.43] - 2026-05-14

### Changed

- Documentation: align gh body examples with signature gate (#23533)
- Maintenance: mark t3589 complete (pr:#23532 completed:2026-05-14) [skip ci]

### Fixed

- propagate worker origin through sandbox (#23532)

## [3.15.42] - 2026-05-14

### Fixed

- skip draft PRs before pulse merge writes (#23531)

## [3.15.41] - 2026-05-14

### Fixed

- avoid issue body blocker false positives (#23530)

## [3.15.40] - 2026-05-14

### Changed

- Version bump and maintenance updates

## [3.15.39] - 2026-05-14

### Changed

- Maintenance: update simplification state registry
- Performance: consolidate dispatch readiness grep (#23502)
- Documentation: clarify React Doctor read-only scope (#23514)
- Documentation: clarify hotfix commit staging (#23503)
- Performance: reuse pulse PR labels during routing (#23498)
- Documentation: clarify React Doctor workflow (#23494)
- Maintenance: update simplification state registry
- Documentation: add React Doctor guidance (#23483)

### Fixed

- add OpenCode plugin tool args schemas (#23527)
- default issue create status labels (#23523)
- normalize backfill status issue counts (#23518)
- reject hyphen-leading stats fallback identity
- normalize CLI help alias formatting (#23515)
- count supply-chain scan findings consistently (#23513)
- simplify OpenCode memory limit fallback (#23504)
- initialize pulse PR metadata locals (#23501)
- isolate handover log tests (#23499)
- address worktree CLI review followup (#23497)
- harden supply-chain advisory scanner (#23496)
- address routine systemd review followups (#23495)

## [3.15.38] - 2026-05-12

### Added

- add npm supply-chain advisory scanner (#23480)

## [3.15.37] - 2026-05-12

### Fixed

- avoid misleading OpenCode npm install hint (#23479)

## [3.15.36] - 2026-05-12

### Changed

- Version bump and maintenance updates

## [3.15.35] - 2026-05-12

### Changed

- Maintenance: update simplification state registry
- Performance: reduce stale interactive PR lookup overhead (#23473)
- Tests: update handover staleness seconds labels (#23471)

### Fixed

- correct routine systemd daily timers (#23476)
- bound Tabby profile repair blocks (#23474)
- propagate fix-the-fixer mtime failures (#23461)
- optimize stale handover activity checks (#23472)
- document stats fallback identity validation (#23470)
- address gh setup review followups (#23458)
- harden pulse PR view cache lifecycle (#23463)
- propagate gh slurp upgrade status (#23462)
- reuse linked issue during conflict routing (#23460)
- harden stats runner identity fallback (#23459)
- deduplicate gh slurp prerequisite guidance (#23457)
- preserve empty FOSS issue selections (#23456)
- filter pulse dispatch candidates to issues (#23443)

## [3.15.34] - 2026-05-12

### Fixed

- complete gh slurp prerequisite guidance

## [3.15.33] - 2026-05-12

### Changed

- Maintenance: mark t3588 complete (pr:#23440 completed:2026-05-12) [skip ci]
- surface gh upgrade remediation (#23440)
- Maintenance: sync ref:GH#23435 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23428 to TODO.md [skip ci]

### Fixed

- reduce duplicate pulse PR metadata polling (#23438)
- back off fix-the-fixer auth failures (#23434)
- validate stats runner identity (#23436)
- detect unsupported gh slurp prerequisite (#23429)

## [3.15.32] - 2026-05-12

### Changed

- Maintenance: update simplification state registry

### Fixed

- allow stale interactive merge handover

## [3.15.31] - 2026-05-11

### Fixed

- preserve custom Tabby profiles (#23424)

## [3.15.30] - 2026-05-11

### Added

- expose worktree helper in CLI (#23417)
- correlate issue retry attempts (#23369)

### Changed

- Documentation: clarify hotfix worktree safety (#23418)
- Tests: cover pulse dispatch rc adapter (#23415)
- Documentation: refine Swift workflow discovery patterns (#23413)
- Documentation: refine Swift Xcode workflow discovery (#23411)
- address worker sampling review feedback (#23410)
- Maintenance: update simplification state registry
- Documentation: clarify hotfix rollback worktree base (#23407)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Documentation: clarify task worktree helper path (#23389)
- Refactor: keep dispatch candidate under complexity gate (#23378)
- Maintenance: update simplification state registry
- Validate OpenCode memory tool payloads (#23367)
- Documentation: sample mission worker failures (#23368)

### Fixed

- unblock stale interactive PR takeover
- classify PR dispatch targets as benign (#23420)
- normalize OpenCode memory recall limit (#23416)
- address pulse diagnose review followup (#23414)
- isolate function spacing test output (#23412)
- preserve pulse dispatch block exit codes (#23408)
- harden skills helper count cleanup (#23405)
- isolate pulse dashboards by operator label (#23403)
- skip protected conflicting PR close metadata fetch (#23402)
- clarify generated worktree helper path (#23388)
- classify interactive review holds as benign (#23377)
- prevent non-git worktree cleanup noise (#23376)
- suppress empty claim release warnings (#23375)

## [3.15.29] - 2026-05-10

### Changed

- prescribe linked worktree guidance (#23365)

## [3.15.28] - 2026-05-10

### Changed

- Maintenance: update simplification state registry

### Fixed

- pin postflight secretlint to repo version

## [3.15.27] - 2026-05-10

### Changed

- Documentation: address Swift workflow review refinements (#23361)

## [3.15.26] - 2026-05-10

### Changed

- Tests: cover function complexity name normalization (#23362)
- Documentation: refine Swift Xcode workflow examples (#23360)
- Documentation: address self-improvement review feedback (#23355)
- validate screenshot output paths (#23354)
- Tests: cover Tabby OpenCode repair edge cases (#23353)
- Tests: cover terminal title control range (#23350)
- Performance: cache dashboard slug candidates (#23351)
- cover sanitized Tabby title sequences (#23349)
- collapse terminal title control runs (#23347)
- Refactor: simplify terminal title sanitization (#23346)
- Documentation: harden onboarding video asset path guidance (#23345)
- Documentation: align QuickFile MCP placeholder paths (#23342)
- Maintenance: update simplification state registry

### Fixed

- tighten skills helper temp cleanup (#23359)
- clarify gh body-file cleanup ownership (#23358)
- harden video-use skill guidance (#23357)
- harden body-file signature test assertion (#23356)
- satisfy biome for terminal title sanitizer (#23348)
- harden Tabby OpenCode profile repair (#23344)
- harden canonical guard default branch detection (#23343)
- align quickfile MCP template paths (#23341)
- improve skills search matching (#23340)
- harden body-file auto-signature test (#23337)
- normalize function complexity names (#23334)
- clean up signed gh body-file temp copies (#23326)

## [3.15.25] - 2026-05-10

### Fixed

- keep Tabby profiles on direct split launch (#23308)

## [3.15.24] - 2026-05-10

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- make local complexity gate changed-file aware (#23307)
- sign gh body-file temp copies (#23305)

## [3.15.23] - 2026-05-10

### Changed

- Documentation: add Swift Xcode agent workflow (#23299)

### Fixed

- improve capability discovery catalogue (#23301)
- ignore closed stale dashboards (#23298)

## [3.15.22] - 2026-05-10

### Fixed

- clean up Tabby title lint (#23297)

## [3.15.21] - 2026-05-10

### Fixed

- sync Tabby title on session rename (#23296)
- preserve profile README worker counts (#23295)

## [3.15.20] - 2026-05-10

### Changed

- Documentation: document grouped ecosystem repo paths (#23294)

## [3.15.19] - 2026-05-10

### Added

- add video editor skill workflow (#23293)

### Changed

- Maintenance: update simplification state registry

## [3.15.18] - 2026-05-10

### Fixed

- restore canonical checkout after branch switches (#23291)

## [3.15.17] - 2026-05-09

### Added

- add branded screenshot video agents (#23289)

## [3.15.16] - 2026-05-09

### Fixed

- keep nested skill resources under agents dir (#23288)
- avoid text-only read-before-edit TTSR false positives (#23287)

## [3.15.15] - 2026-05-09

### Changed

- Documentation: capture session learning guidance (#23286)
- Maintenance: sync ref:GH#23285 to TODO.md [skip ci]

## [3.15.14] - 2026-05-09

### Fixed

- use Tabby command field for OpenCode launch (#23283)

## [3.15.13] - 2026-05-09

### Fixed

- restore direct Tabby OpenCode launch (#23280)

## [3.15.12] - 2026-05-09

### Changed

- Documentation: organize ecosystem repo paths (#23278)

## [3.15.11] - 2026-05-09

### Added

- add RTK adoption reporting (#23277)

## [3.15.10] - 2026-05-09

### Added

- consolidate duplicate worker PR siblings (#23232)
- add pulse current-state dispatch guardrails (#23233)
- add structured worker failure diagnostics (#23229)

### Changed

- Maintenance: update simplification state registry
- Refactor: normalize worker exit metrics (#23248)
- Performance: consolidate duplicate PR merge jq parsing (#23249)
- Maintenance: update simplification state registry
- recover missing-context blockers (#23227)
- Maintenance: update simplification state registry

### Fixed

- clarify interactive PR throughput policy (#23273)
- skip claim lifecycle on external repos (#23274)
- harden coderabbit init yaml edge cases (#23272)
- refresh pulse current-state telemetry (#23270)
- normalize duplicate PR mergeable scoring (#23271)
- tighten dispatch sibling issue matching (#23269)
- preserve duplicate PR consolidation scoring (#23268)
- use label constants in feedback backfill (#23267)
- avoid HEAD fallback in default branch resolver (#23266)
- harden rtk helper cleanup followup (#23265)
- harden CodeRabbit init YAML updates (#23254)
- preserve feedback lifecycle labels (#23251)
- guard failure recovery on default branch (#23250)
- harden rtk helper temp cleanup (#23253)
- refresh pulse guardrail telemetry (#23252)
- refine dispatch PR sibling matching (#23247)
- dedupe healthy sibling dispatch PRs (#23230)

## [3.15.9] - 2026-05-08

### Changed

- Maintenance: mark t3584 complete (pr:#23223 completed:2026-05-08) [skip ci]
- fix worker output recovery after runtime kills (#23223)

## [3.15.8] - 2026-05-08

### Added

- add RTK output comparison diagnostics (#23222)

### Changed

- Maintenance: sync ref:GH#23224 to TODO.md [skip ci]

## [3.15.7] - 2026-05-08

### Changed

- add CodeRabbit post-merge init option (#23221)

### Fixed

- harden opencode PATH construction (#23170)

## [3.15.6] - 2026-05-08

### Changed

- fix consolidated label predicate (#23219)
- Maintenance: mark t3583 complete (pr:#23218 completed:2026-05-08) [skip ci]
- fix worker recovery follow-through (#23218)

## [3.15.5] - 2026-05-08

### Changed

- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#23217 to TODO.md [skip ci]

### Fixed

- initialize pulse capacity locals (#23062)

## [3.15.4] - 2026-05-08

### Changed

- Maintenance: mark t3582 complete (pr:#23216 completed:2026-05-08) [skip ci]
- fix pulse self-healing blockers (#23216)
- Maintenance: sync ref:GH#23215 to TODO.md [skip ci]
- Documentation: clarify RTK adaptive fallback (#23213)
- Maintenance: mark t3581 complete (pr:#23214 completed:2026-05-08) [skip ci]

## [3.15.3] - 2026-05-08

### Added

- add scoped setup deploy commands (#23145)

### Changed

- docs: document pragmatic CI gate policy (#23214)
- Maintenance: sync ref:GH#23211 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t3566 complete (#23210)
- Tests: cover review-feedback version path preservation (#23209)
- Tests: cover cached dashboard identity aliases (#23207)
- Tests: cover pulse merge conflict label safety (#23202)
- Tests: cover dashboard freshness JSON fallback (#23204)
- Tests: cover git checkout dash canonical guard (#23203)
- Performance: reuse prepared review gate status contexts (#23201)
- Tests: cover scheduler crontab I/O reuse (#23200)
- Tests: cover pulse stuck null author parsing (#23188)
- Documentation: update native auto-merge return docs (#23183)
- Performance: cache privacy script reference allowlist (#23180)
- Maintenance: update simplification state registry
- Performance: consolidate review gate list jq lookups (#23173)
- Documentation: clarify automation safety invariants (#23169)
- Tests: simplify git safety guard mock setup (#23168)

### Fixed

- reconcile missing task counter files (#23208)
- refine required-check terminal classification (#23205)
- block consolidated issue redispatch (#23189)
- preserve explicit prelaunch failure reasons (#23185)
- consolidate dispatch circuit comment parsing (#23184)
- handle protected counter reconciliation pushes (#23182)
- localize dashboard alias parsing variables (#23181)
- cache review gate success contexts (#23177)
- streamline linux scheduler cron reconciliation (#23179)
- cache dashboard identity aliases for migration
- reduce CI check polling for merge feedback (#23176)
- guard pulse duplicate issue label lookup (#23175)
- paginate dashboard freshness issue listing (#23174)
- harden opencode setup validation (#23171)
- tighten review-feedback supersession matching (#23172)
- guard git switch dash in canonical checkout (#23167)

## [3.15.1] - 2026-05-08

### Changed

- Maintenance: update simplification state registry

### Fixed

- wrap explicit rtk commands (#23144)

## [3.15.0] - 2026-05-08

### Added

- add SQLite output sandbox helper (#23143)

### Changed

- Maintenance: mark t3578 complete (pr:#23143 completed:2026-05-08) [skip ci]
- Maintenance: update simplification state registry

## [3.14.100] - 2026-05-08

### Changed

- Maintenance: mark t3579 complete (pr:#23141 completed:2026-05-08) [skip ci]
- fix: classify timed-out CI logs as infra blockers (#23141)
- Maintenance: sync ref:GH#23142 to TODO.md [skip ci]

## [3.14.99] - 2026-05-08

### Changed

- Maintenance: sync ref:GH#23140 to TODO.md [skip ci]
- Documentation: explain auto-browse in README (#23139)
- Maintenance: update simplification state registry

## [3.14.98] - 2026-05-08

### Added

- default RTK token optimization setup (#23138)

### Changed

- Maintenance: mark t3576 complete (pr:#23133 completed:2026-05-08) [skip ci]
- Maintenance: mark t3577 complete (pr:#23138 completed:2026-05-08) [skip ci]
- fix: avoid redispatch for CI infra-only blockers (#23133)
- Maintenance: mark t3574 complete (pr:#23131 completed:2026-05-08) [skip ci]
- add auto-browse workflow guidance (#23131)
- Maintenance: sync ref:GH#23136 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23134 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23132 to TODO.md [skip ci]

### Fixed

- guard health dashboard dedup targets (#23129)

## [3.14.97] - 2026-05-08

### Changed

- Maintenance: sync ref:GH#23128 to TODO.md [skip ci]

### Fixed

- retry breaker-held issues after aidevops upgrades (#23127)

## [3.14.96] - 2026-05-08

### Changed

- add opt-in strict review gate completion (#23125)

## [3.14.95] - 2026-05-08

### Fixed

- keep dashboard freshness dedup compatible (#23124)

## [3.14.94] - 2026-05-07

### Added

- dedupe review-feedback dispatch against merged PRs (#23122)
- close superseded pulse duplicate PRs (#23117)

### Changed

- treat pending required checks as non-terminal (#23119)
- deduplicate health dashboards by identity aliases (#23121)
- Maintenance: mark t3571 complete (pr:#23117 completed:2026-05-07) [skip ci]
- Maintenance: mark t3572 complete (pr:#23115 completed:2026-05-07) [skip ci]
- Documentation: add automation safety invariants (#23115)
- Maintenance: update simplification state registry
- Maintenance: mark t3573 complete (pr:#23113 completed:2026-05-07) [skip ci]
- Maintenance: mark t3568 complete (pr:#23112 completed:2026-05-07) [skip ci]

### Fixed

- deduplicate linux scheduler backends (#23123)
- anchor JS credential scrub pattern (#23120)
- recover task counter desync (#23114)
- block unrequested canonical branch switches (#23113)
- require terminal CI failures for repair feedback (#23112)

## [3.14.93] - 2026-05-07

### Changed

- Maintenance: mark t3570 complete (pr:#23111 completed:2026-05-07) [skip ci]
- Maintenance: sync ref:GH#23109 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23106 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23105 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23101 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23100 to TODO.md [skip ci]
- Maintenance: sync ref:GH#23099 to TODO.md [skip ci]

### Fixed

- heal invalid OpenCode stable shim (#23108)
- pause transient rate-limit release storms (#23111)

## [3.14.92] - 2026-05-07

### Changed

- respect repository rulesets during pulse merge (#23090)
- Maintenance: update simplification state registry

### Fixed

- reject qwen opencode shim candidates (#23096)
- reject invalid duplicate issue numbers (#23094)
- allow aidevops script references in privacy scanner (#23095)
- harden pulse stuck author parsing (#23093)
- preserve prelaunch worker failure reasons (#23088)
- restore OpenCode memory tool args schema (#23084)
- handle protected counter branch allocation (#23083)

## [3.14.91] - 2026-05-07

### Fixed

- isolate systemd pulse workers from cgroup (#23082)
- protect owned worktrees from branch-merged cleanup (#23081)
- protect worker worktrees during cleanup (#23075)

## [3.14.90] - 2026-05-07

### Fixed

- transfer precreated worker worktree ownership (#23072)

## [3.14.89] - 2026-05-07

### Fixed

- use repo default branch in merge-stuck guidance (#23069)

## [3.14.88] - 2026-05-07

### Fixed

- strip OpenCode session env for headless runs (#23068)

## [3.14.87] - 2026-05-07

### Changed

- Maintenance: update simplification state registry
- flatten paginated NMR timeline events (#23059)
- Tests: guard dashboard freshness alert refactor (#23056)

### Fixed

- count fast rate limits in dispatch backoff (#23067)
- cap worker dispatch by provider capacity and load (#23061)
- log dashboard freshness issue-list errors (#23060)
- harden worktree owner pid SQL binding (#23058)
- harden opencode daemon path construction (#23057)
- preserve service interruption diagnostics (#23055)
- harden gh issue label parsing (#23054)
- match ruleset branch globs in merge gate (#23053)
- skip fresh claim orphan issue fetch (#23052)

## [3.14.86] - 2026-05-07

### Added

- add service interruption continuation budget (#23041)

## [3.14.85] - 2026-05-07

### Fixed

- separate worker interruptions from rate limits (#23040)

## [3.14.84] - 2026-05-07

### Changed

- Maintenance: update simplification state registry

### Fixed

- close recovered merge-stuck meta issues (#23039)
- reduce dashboard freshness issue list calls (#23034)
- simplify stale brief rewrite requeue labels (#23033)
- recover mismatched dashboard freshness alerts (#23030)

## [3.14.83] - 2026-05-06

### Changed

- Documentation: clarify task intent routing (#23027)

## [3.14.82] - 2026-05-06

### Fixed

- quarantine dead worktree owners (#23026)

## [3.14.81] - 2026-05-06

### Fixed

- preserve peer-runner circuit breakers (#23025)
- keep pulse OpenCode resolver product-strict (#23023)

## [3.14.80] - 2026-05-06

### Changed

- Maintenance: update simplification state registry

### Fixed

- release claim-only dispatch markers (#23021)
- enforce ruleset required checks in pulse merge gate (#23022)

## [3.14.79] - 2026-05-06

### Changed

- Maintenance: mark t3565 complete (pr:#23020 completed:2026-05-06) [skip ci]
- Maintenance: sync ref:GH#23018 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- normalize interactive tracking issue labels (#23020)

## [3.14.78] - 2026-05-06

### Fixed

- avoid dispatch claims before canary passes (#23015)

## [3.14.77] - 2026-05-06

### Fixed

- requeue available brief-rewrite holds (#23017)
- generate daemon-safe opencode shim (#23014)

## [3.14.76] - 2026-05-06

### Changed

- Documentation: clarify approved release main workflow (#23013)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Tests: guard dashboard freshness jq filtering (#23003)
- Documentation: add changelog traceability reference (#23002)
- Maintenance: update simplification state registry
- Documentation: remove duplicate changelog entry (#22984)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- initialize reconcile helper locals (#23011)
- recover stuck pulse dispatch issues (#23010)
- share dispatch zero-output comment metrics (#23009)
- harden pulse retry reset and reuse evidence metrics (#23008)
- preserve zero-output state count parsing (#23007)
- fail closed when reclaiming worker worktrees (#23006)
- count no-work zero-output comments (#23005)
- tighten PR salvage recovery matching (#23004)
- resolve worker worktree paths outside Git roots (#22989)
- reuse dispatch comment metrics (#22991)
- paginate dashboard freshness alert lookup (#22990)
- align PR salvage recovery test mock (#22988)
- reduce PR salvage recovery issue lookups (#22987)
- align pulse fast-fail header (#22985)
- close original issues for superseding PR merges (#22975)
- preserve origin provenance on dispatch (#22973)
- preserve dirty worker worktrees on exit (#22974)
- let auto-dispatch clear interactive active claims (#22971)

## [3.14.75] - 2026-05-06

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- close original issues for superseding PR merges (#22975)
- preserve origin provenance on dispatch (#22973)
- preserve dirty worker worktrees on exit (#22974)
- let auto-dispatch clear interactive active claims (#22971)

## [3.14.73] - 2026-05-06

### Changed

- Maintenance: update simplification state registry

### Fixed

- allow auto-dispatch interactive handoff (#22967)
- ignore local case alarm config (#22966)

## [3.14.72] - 2026-05-05

### Changed

- Maintenance: update simplification state registry

### Fixed

- block dispatch of interactive PR targets (#22963)
- reclaim stale worker worktree owners (#22958)
- block dispatch against pull request targets (#22961)

## [3.14.71] - 2026-05-05

### Changed

- Documentation: remove duplicate 3.14.70 changelog entry (#22960)

### Fixed

- reclaim stale worker worktree owners (#22958)
- block dispatch against pull request targets (#22961)

## [3.14.70] - 2026-05-05

### Changed

- Documentation: prepare 3.14.70 changelog

### Fixed

- qualify Anthropic OAuth requests for plan usage (#22956)

## [3.14.69] - 2026-05-05

### Changed

- Maintenance: update simplification state registry

### Fixed

- let clean-room issues bypass zero-output hold (#22954)

## [3.14.68] - 2026-05-05

### Fixed

- clean-room prompts for bloated issues (#22950)

## [3.14.67] - 2026-05-05

### Changed

- Maintenance: update simplification state registry

### Fixed

- initialize release retry locals (#22940)

## [3.14.66] - 2026-05-05

### Fixed

- retry failures after recovery releases (#22946)
- suppress completed PR salvage recoveries (#22945)

## [3.14.65] - 2026-05-05

### Changed

- Maintenance: update simplification state registry

### Fixed

- dedup dashboard freshness alerts (#22943)
- suppress completed PR salvage recoveries (#22942)
- retry failures after recovery releases (#22941)

## [3.14.64] - 2026-05-05

### Changed

- Maintenance: update simplification state registry

### Fixed

- recover OpenAI overload interruptions

## [3.14.63] - 2026-05-05

### Fixed

- fallback after zero-output worker launches (#22936)

## [3.14.62] - 2026-05-05

### Changed

- Maintenance: update simplification state registry
- Tests: guard full-loop behavior spelling (#22929)
- Maintenance: update simplification state registry

### Fixed

- initialize fast-fail age-out locals (#22931)
- recover stale pulse dispatch blockers (#22930)
- narrow pulse zero-progress candidates (#22926)

## [3.14.61] - 2026-05-05

### Changed

- Documentation: standardize full-loop behavior spelling (#22921)
- Maintenance: update simplification state registry

### Fixed

- bound pulse final dispatch wait (#22925)
- preserve helper output when printing bash32 scan logs (#22924)
- harden REST mergeable jq normalization (#22923)
- support older git in bash32 gate test (#22922)
- normalize FOSS issue selection fallback (#22920)

## [3.14.60] - 2026-05-05

### Changed

- Maintenance: update simplification state registry
- Documentation: align auto-dispatch followup guidance (#22916)
- Tests: cover contributor insight review followup (#22915)
- Tests: guard reachable CI test failure guidance (#22912)
- Documentation: consolidate auto-dispatch readiness criteria (#22910)
- Documentation: align plans auto-dispatch gate (#22911)
- Documentation: clarify auto-dispatch placeholders (#22870)
- Documentation: align auto-dispatch quality gate (#22904)
- Documentation: clarify plans auto-dispatch guidance
- reset idle merge zero-progress streak (#22884)
- streamline zombie reaper ledger parsing (#22879)
- Performance: avoid mergeable normalization subshells (#22880)
- Documentation: align auto-dispatch exclusions (#22882)
- Tests: align stale recovery mock repo slug (#22867)

### Fixed

- unblock review cleanup dispatch
- optimize pulse gauge status (#22914)
- harden gh pr list state parsing (#22877)
- include OpenAI retry missing body status (#22883)
- require lint warning cleanup dependency (#22903)
- surface stale PR activity lookup errors (#22909)
- improve setup lock diagnostics (#22907)
- include OpenAI retry missing body status (#22908)
- cover watchdog thrash advisory (#22900)
- streamline contributor insight error composition (#22902)
- release worker worktree on retry finish (#22899)
- remove duplicate CI test failure patterns (#22901)
- close recovered dashboard freshness alerts (#22873)
- improve ratchet timeout diagnostics (#22898)
- preserve log novelty evidence backslashes (#22897)
- resolve SonarCloud quality gate blockers (#22886)
- classify review bot notices in one pass (#22866)
- preserve audit filenames in evidence tables (#22875)
- simplify stale open PR activity guard (#22872)

## [3.14.59] - 2026-05-05

### Fixed

- recover startup-stalled workers
- unlock issues on worker release (#22860)
- allow interactive self-claim for unassigned issues (#22857)
- order dispatch lifecycle comments (#22858)
- harden lint warning temp cleanup (#22852)
- classify review bot notice categories (#22853)

## [3.14.58] - 2026-05-05

### Fixed

- reduce full-loop context blockers (#22851)

## [3.14.57] - 2026-05-05

### Changed

- Documentation: clarify auto-dispatch readiness exclusions (#22847)

### Fixed

- expose pulse merge gauges (#22845)

## [3.14.56] - 2026-05-05

### Fixed

- preserve OpenAI retry failure signals (#22843)

## [3.14.55] - 2026-05-05

### Changed

- Documentation: restore auto-dispatch default guidance (#22820)

### Fixed

- respect worker liveness events (#22819)

## [3.14.54] - 2026-05-05

### Changed

- Documentation: restore auto-dispatch default guidance (#22817)

## [3.14.53] - 2026-05-04

### Fixed

- classify bash workdir access failures (#22813)

## [3.14.52] - 2026-05-04

### Changed

- Maintenance: update simplification state registry

### Fixed

- preserve active worker worktrees (#22811)

## [3.14.51] - 2026-05-04

### Fixed

- flag actionable ESLint warnings (#22809)

## [3.14.50] - 2026-05-04

### Added

- diagnose hermetic pnpm Vitest test failures (#22810)

### Changed

- require merge evidence before reconcile close (#22807)

### Fixed

- harden OpenCode security-validation denies (#22808)

## [3.14.49] - 2026-05-04

### Fixed

- keep failed review bots blocking (#22806)
- bound local bash32 linter gate (#22796)

## [3.14.48] - 2026-05-04

### Fixed

- retry OpenAI overloaded streams in OpenCode plugin (#22792)
- normalize pulse mergeable states (#22801)

## [3.14.46] - 2026-05-04

### Changed

- Documentation: restore core AGENTS progress guidance (#22797)

## [3.14.45] - 2026-05-04

### Changed

- Version bump and maintenance updates

## [3.14.44] - 2026-05-04

### Changed

- Version bump and maintenance updates

## [3.14.43] - 2026-05-04

### Changed

- Maintenance: update simplification state registry

### Fixed

- stabilize FOSS dispatch regression test (#22795)
- guard FOSS dispatch issue selection (#22790)
- normalize REST PR mergeable state (#22787)

## [3.14.42] - 2026-05-04

### Fixed

- optimize pulse dispatch diagnostics and PR reads (#22785)

## [3.14.40] - 2026-05-04

### Changed

- Refactor: clarify ops comment body construction (#22770)
- Tests: lock startup greeting prompt wording (#22772)
- Performance: harden TODO sync recovery (#22771)
- Tests: cover lowercase dispatch claim release markers (#22767)
- Documentation: align quality gate reference wording (#22766)
- Refactor: reduce agent source nesting debt (#22750)
- Refactor: split case alarm tick complexity (#22748)

### Fixed

- reduce bash compatibility baseline debt (#22781)
- bind zombie reaper to worker ledger repo (#22776)
- skip launch preflight fast-fail accrual (#22773)
- skip launch preflight fast-fail accrual (#22775)
- trim fallback greeting version (#22769)
- honor skipped OpenAI OAuth account (#22768)
- skip no_work NMR for prelaunch skips (#22754)
- align git safety hook branch self-test (#22753)
- normalize health dashboard issue states (#22751)
- count no_work markers across comment pages (#22747)
- reduce bash 3.2 compatibility violations (#22749)
- improve worker reliability controls (#22745)

## [3.14.39] - 2026-05-04

### Changed

- preserve signed NMR approvals (#22743)

## [3.14.38] - 2026-05-04

### Changed

- fix worker throughput guards (#22738)

### Fixed

- route circuit breaker meta issues to framework source (#22740)

## [3.14.37] - 2026-05-04

### Added

- add Open Design peripheral workflow (#22735)

### Changed

- Tests: cover disabled pulse REST dispatch fallback (#22734)

## [3.14.36] - 2026-05-04

### Changed

- fix pulse REST dispatch fallback (#22732)

## [3.14.35] - 2026-05-04

### Changed

- fix headless GraphQL fallback guidance (#22729)

### Fixed

- reset failed worker claims to available (#22724)

## [3.14.34] - 2026-05-04

### Changed

- Documentation: clarify quality gate override justification (#22721)
- Documentation: preserve error prevention guidance (#22720)
- Maintenance: align package version with 3.14.33 (#22694)

### Fixed

- align skill frontmatter names (#22728)
- respect false runtime markers in signature session mode (#22718)
- correct goals mission routing (#22722)
- route no_work meta briefs to stale recovery (#22719)
- harden self assignment cleanup (#22717)
- match dispatch claim markers literally (#22715)
- simplify claim release comment construction (#22714)
- sustain OpenAI worker dispatch (#22709)
- clarify OpenCode startup greeting guidance (#22712)
- harden pulse TODO sync recovery (#22711)
- propagate consolidation comment API failures (#22708)
- preserve comment fetch API errors (#22707)
- slurp stale assignment comments (#22695)
- add cost breaker approval command (#22693)
- bound Claude MCP registration listing (#22690)

## [3.14.32] - 2026-05-03

### Fixed

- dedupe circuit breaker comments (#22688)
- repo-qualify all approval prompts (#22686)
- include repo slug in sudo approval prompts (#22683)
- paginate stale assignment comments (#22682)

## [3.14.31] - 2026-05-03

### Fixed

- preserve self dispatch claims (#22681)

## [3.14.30] - 2026-05-03

### Changed

- Maintenance: update simplification state registry

### Fixed

- sync default branch after remote cleanup (#22680)
- report runtime versions in automation messages

## [3.14.29] - 2026-05-03

### Changed

- Maintenance: update simplification state registry

### Fixed

- dedupe TODO auto-mark completions (#22676)

## [3.14.28] - 2026-05-03

### Fixed

- dedupe consolidation dispatch on long threads (#22673)

## [3.14.27] - 2026-05-03

### Fixed

- preserve OpenAI startup OAuth account (#22674)

## [3.14.26] - 2026-05-03

### Fixed

- keep startup advisories out of chat (#22671)
- avoid TODO sync stashes during canonical recovery (#22670)

## [3.14.25] - 2026-05-03

### Fixed

- correct signature footer session mode (#22669)
- paginate dispatch claim comment fetch (#22668)

## [3.14.24] - 2026-05-03

### Changed

- Maintenance: sync ref:GH#22664 to TODO.md [skip ci]

### Fixed

- preserve startup greeting advisories (#22666)
- preserve gpt-5.5 compaction boundary (#22663)

## [3.14.23] - 2026-05-03

### Fixed

- wrap operational GitHub comments (#22662)

## [3.14.22] - 2026-05-03

### Changed

- Documentation: add AGENTS size ratchet (#22661)
- Maintenance: sync ref:GH#22660 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.14.21] - 2026-05-03

### Changed

- fix dispatch dedup for ops-wrapped comments
- Documentation: extract quality gate pattern references (#22658)
- Maintenance: update simplification state registry

## [3.14.20] - 2026-05-03

### Changed

- Documentation: extract worker discipline guidance (#22653)

## [3.14.19] - 2026-05-03

### Changed

- Maintenance: mark t3560 complete (pr:#22650 completed:2026-05-03) [skip ci]
- add /goals mission command

## [3.14.18] - 2026-05-03

### Changed

- Documentation: extract gh command discipline reference (#22651)
- Maintenance: sync ref:GH#22649 to TODO.md [skip ci]
- align OpenAI availability auth precedence (#22638)
- Maintenance: update simplification state registry
- Maintenance: mark t3558 complete (pr:#22639 completed:2026-05-03) [skip ci]
- preserve current OpenAI OAuth account (#22646)

## [3.14.17] - 2026-05-03

### Changed

- prevent duplicate phase auto-filing (#22642)
- Maintenance: mark t3557 complete (pr:#22641 completed:2026-05-03) [skip ci]
- trigger phase autofile after REST fallback merge (#22635)
- Maintenance: sync ref:GH#22640 to TODO.md [skip ci]

### Fixed

- remove CPU-based canary throttling (#22639)
- reset pulse blockers when work is available (#22641)

## [3.14.16] - 2026-05-03

### Changed

- extract Git Workflow body to workflow reference (#22632)
- Maintenance: sync ref:GH#22631 to TODO.md
- Maintenance: mark t3554 complete (pr:#22628 completed:2026-05-03) [skip ci]
- Maintenance: sync ref:GH#22631 to TODO.md [skip ci]

### Fixed

- clamp oauth pool retry-after cooldowns (#22633)

## [3.14.15] - 2026-05-03

### Changed

- Maintenance: sync TODO issue refs
- Maintenance: sync ref:GH#22629 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22627 to TODO.md [skip ci]

### Fixed

- rotate OpenAI OAuth pool on usage limits (#22630)

## [3.14.14] - 2026-05-03

### Changed

- Documentation: extract task lifecycle rules to reference file (#22625)
- Maintenance: update simplification state registry
- extract diagnostics-discipline to reference (Phase 1 of #22616) (#22620)
- register parent task for AGENTS.md progressive disclosure (#22618)

## [3.14.13] - 2026-05-03

### Changed

- replace load-based canary overload gate with CPU saturation classifier (#22617)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#22619 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22615 to TODO.md [skip ci]

## [3.14.12] - 2026-05-03

### Changed

- Maintenance: update simplification state registry
- classify zero-commit branches as empty-branch, not merged (#22612)
- Maintenance: sync ref:GH#22610 to TODO.md [skip ci]
- address Gemini review of PR #22605 — vacuous-close + count derivation (#22609)
- Maintenance: sync ref:GH#22607 to TODO.md [skip ci]
- parent-task auto-close fires on single-filed-child parents (#22605)
- Maintenance: sync ref:GH#22606 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22604 to TODO.md [skip ci]
- make gh timeout function detection zsh-compatible (#22601)
- Documentation: clarify dispatch-path tier guidance (#22599)
- Documentation: add campaign asset safety checks (#22582)
- Documentation: add feedback retention policy (#22573)
- fix task-id guard cache follow-up (#22581)
- Performance: filter maintainer comments by since (#22579)
- Documentation: address t2893 brief review feedback (#22577)
- Documentation: clarify self-modifying full-loop merge path (#22572)
- Maintenance: sync ref:GH#22571 to TODO.md [skip ci]
- add REST fallback for GraphQL-limited full-loop merges (#22569)
- Maintenance: sync ref:GH#22538 to TODO.md [skip ci]
- Define _performance KPI result schema
- prevent active worktree cleanup during verification
- Fix phase-only parent auto-filing (#22555)
- Fix interactive issue origin labels
- Define _projects directory contract (#22554)
- document feedback promotion paths (#22551)
- define feedback capture contract
- Fix setup noninteractive stale-lock false reclaim (#22540)
- Maintenance: sync ref:GH#22525 to TODO.md [skip ci]
- clarify setup postflight advisory noise (#22546)
- route failing verification badges to tasks (#22543)
- Maintenance: sync ref:GH#22539 to TODO.md [skip ci]
- Limit broad log searches in interactive diagnostics (#22541)

### Fixed

- re-checkout framework after caller checkout in sync-on-pr-merge (#22614)
- initialize multi-var locals in _compose_unfiled_phases_note (#22611)
- guard NMR timestamp jq parsing (#22603)
- verify pulse merge label fetch behavior (#22602)
- extract all release completion task IDs (#22600)
- tolerate missing preflight log matches (#22597)
- reuse worker activity summary timestamp (#22596)
- allow ESLint flat configs in root allowlist (#22595)
- harden opencode install validation (#22584)
- tighten external content spam detector followups (#22580)
- align full-loop gate parity test with split helper (#22578)
- harden fast_cp portability (#22576)
- add REST fallback for GraphQL-limited full-loop merge (#22568)

## [3.14.11] - 2026-05-03

### Changed

- Maintenance: sync ref:GH#22537 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22534 to TODO.md [skip ci]
- feedback plane Phase 3 mining workflow (#22532)

## [3.14.10] - 2026-05-03

### Changed

- release dispatch claims on pre-launch aborts
- feedback plane Phase 5 CLI and routines design
- Maintenance: sync ref:GH#22527 to TODO.md [skip ci]

### Fixed

- restore validator cwd before amend

## [3.14.9] - 2026-05-03

### Changed

- Maintenance: sync ref:GH#22525 to TODO.md [skip ci]

## [3.14.8] - 2026-05-03

### Changed

- Documentation: verify projects parent planning state (#22516)
- Maintenance: sync ref:GH#22515 to TODO.md [skip ci]

## [3.14.7] - 2026-05-03

### Changed

- Maintenance: decompose feedback plane parent (#22520)

### Fixed

- address review feedback for setup and model probes (#22509)

## [3.14.6] - 2026-05-03

### Changed

- gate compaction advisory (#22497)
- remove duplicate performance TODO entry (#22514)
- Maintenance: sync ref:GH#22510 to TODO.md [skip ci]

## [3.14.5] - 2026-05-03

### Changed

- fix GPT-5.5 compaction input limit (#22508)
- reduce setup postflight degradation noise (#22505)
- Maintenance: sync ref:GH#22507 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22506 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22481 to TODO.md [skip ci]
- add conditional pulse prefetch caching (#22494)

## [3.14.4] - 2026-05-03

### Changed

- reduce launchd xpcproxy setup warnings
- prevent non-maintainer upstream-watch issue spam
- cost circuit breaker diagnostics and 800K budget
- Maintenance: sync ref:GH#22478 to TODO.md [skip ci]
- prioritize GraphQL budget for pulse stages (#22492)

## [3.14.3] - 2026-05-03

### Changed

- Documentation: clarify launch-worker repo default (#22491)

### Fixed

- reduce GraphQL read pressure during pulse cycles (#22493)

## [3.14.2] - 2026-05-03

### Fixed

- prioritize security quality-debt dispatch (#22487)
- scope contributor insights to repo sessions (#22490)

## [3.14.1] - 2026-05-03

### Fixed

- use REST-first PR readiness checks (#22488)

## [3.14.0] - 2026-05-02

### Changed

- reason-code dispatch candidate pre-launch failures (#22485)
- Maintenance: sync ref:GH#22482 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22481 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22480 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22479 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22472 to TODO.md [skip ci]
- add PR repair loop for blocked checks (#22475)
- Maintenance: sync ref:GH#22474 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22473 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22472 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22471 to TODO.md [skip ci]
- add auto-reason subjective refinement workflow (#22470)
- Fix commit-and-pr REST fallback PR-number stdout (#22468)
- Maintenance: sync ref:GH#22458 to TODO.md [skip ci]
- update upstream skill review docs (#22464)
- suppress postflight scrubber fixture false positive
- remove volatile Sonar quality gate badge (#22447)
- Make issue-sync TODO pushes conflict-safe
- Maintenance: sync ref:GH#22442 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22441 to TODO.md [skip ci]
- clean up root shell script layout (#22440)
- Maintenance: sync ref:GH#22436 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22434 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22433 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22432 to TODO.md [skip ci]
- Maintenance: mark t3492 complete (pr:#22431 completed:2026-05-02) [skip ci]
- Maintenance: sync ref:GH#22428 to TODO.md [skip ci]

### Fixed

- prevent duplicate manual worker launches (#22486)
- suppress available feedback issue assignments (#22483)
- sync canonical labels during repo init (#22469)
- guard issue workers missing worktree env (#22467)
- reduce workflow cancellation noise (#22466)
- isolate setup worktree preservation test fixtures (#22465)
- harden code review auto-fix pushes (#22443)
- make release creation idempotent (#22444)
- redact session miner instruction candidate snippets (#22439)
- route issue list json reads through REST fallback (#22435)
- stop warning on empty Anthropic API key (#22431)
- make verified worktree cleanup remove permanently (#22426)

## [3.13.95] - 2026-05-02

### Changed

- Maintenance: mark t3489 complete (pr:#22421 completed:2026-05-02) [skip ci]
- Maintenance: mark t3491 complete (pr:#22422 completed:2026-05-02) [skip ci]
- automate safe remote branch cleanup (#22421)
- Maintenance: mark t3488 complete (pr:#22424 completed:2026-05-02) [skip ci]
- ensure release deploy starts pulse (#22422)
- Maintenance: mark t3474 complete (pr:#22423 completed:2026-05-02) [skip ci]
- Documentation: align research command names (#22423)
- Maintenance: sync ref:GH#22418 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22417 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- guard pulse wrapper bash-only sourcing (#22402)
- Maintenance: mark t3482 complete (pr:#22412 completed:2026-05-02) [skip ci]
- Maintenance: mark t3468 complete (pr:#22410 completed:2026-05-02) [skip ci]

### Fixed

- harden launchd xpcproxy recovery (#22427)
- add REST fallback for PR comments (#22424)

## [3.13.94] - 2026-05-02

### Added

- close worker failure feedback loop (#22384)
- file memory audit opportunities (#22383)

### Changed

- Maintenance: update simplification state registry
- Add user-owned GitHub App auth and API routing
- Relax worker timing recovery gates (#22392)
- Maintenance: mark t3467 complete (pr:#22383 completed:2026-05-02) [skip ci]
- Maintenance: mark t3429 complete (pr:#22382 completed:2026-05-02) [skip ci]
- tolerate scalar thread fields (#22375)
- Maintenance: sync ref:GH#22370 to TODO.md [skip ci]
- Maintenance: mark t3475 complete (pr:#22377 completed:2026-05-02) [skip ci]
- Maintenance: sync ref:GH#22373 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22372 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22371 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22370 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22369 to TODO.md [skip ci]
- Maintenance: mark t3448 complete (pr:#22353 completed:2026-05-02) [skip ci]
- restore agents backups atomically (#22362)
- reduce pulse GraphQL read pressure (#22353)
- document seeded draft PR workflow
- Maintenance: mark t3435 complete (pr:#22342 completed:2026-05-02) [skip ci]
- route gh list view calls through wrappers (#22352)
- Maintenance: mark t3460 complete (pr:#22335 completed:2026-05-02) [skip ci]
- route solved label edits through gh timeout wrapper (#22359)
- Maintenance: mark t3440 complete (pr:#22341 completed:2026-05-02) [skip ci]
- Maintenance: mark t3432 complete (pr:#22343 completed:2026-05-02) [skip ci]
- Maintenance: mark t3442 complete (pr:#22336 completed:2026-05-02) [skip ci]
- Maintenance: sync ref:GH#22320 to TODO.md [skip ci]
- add inbox correction learning
- Maintenance: mark t3428 complete (pr:#22329 completed:2026-05-02) [skip ci]
- avoid reloading active profile README jobs
- measure pulse and worker resources (#22342)
- route gh read call sites through wrappers
- mark pulse prefetch audit complete
- Maintenance: mark t3441 complete (pr:#22326 completed:2026-05-02) [skip ci]
- improve pulse API call attribution
- reduce headless prompt argv size
- seed managed agent source repos
- reduce shell forks in dispatch hot paths

### Fixed

- use BSD-compatible awk for efficiency speed collection (#22374)
- make origin label ceremony REST-backed (#22391)
- exclude future worker metric timestamps (#22377)
- paginate orphan loop comments (#22361)
- remove redundant NMR timestamp jq guard (#22358)
- enforce task ID boundary in release extraction (#22357)
- harden worker canary soft-failure handling (#22340)

## [3.13.93] - 2026-05-02

### Added

- add rich inbox preview extraction (#22330)

### Changed

- Add data-flow contracts and privacy tiers to agent packs
- route eligible GitHub reads through REST proactively
- Maintenance: mark t3455 complete (pr:#22323 completed:2026-05-02) [skip ci]
- Maintenance: sync ref:GH#22324 to TODO.md [skip ci]
- Maintenance: repair stale TODO completions for data-plane tasks (#22325)
- Maintenance: mark t3457 complete (pr:#22319 completed:2026-05-02) [skip ci]
- normalize escaped newlines in issue bodies (#22319)
- Maintenance: mark t3458 complete (pr:#22318 completed:2026-05-02) [skip ci]
- Maintenance: sync ref:GH#22317 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22316 to TODO.md [skip ci]
- Maintenance: mark t3436 complete (pr:#22315 completed:2026-05-02) [skip ci]
- Maintenance: sync ref:GH#22314 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22311 to TODO.md [skip ci]

### Fixed

- harden profile README session stats (#22331)
- route campaign status provisioning (#22329)
- enforce active worker minimum floor (#22327)
- make shared constants source cleanly from zsh (#22323)

## [3.13.92] - 2026-05-02

### Fixed

- use app usage fallback for sparse backlit stream (#22309)

## [3.13.91] - 2026-05-02

### Added

- prioritize PR backlog before dispatch (#22307)
- improve worker telemetry (#22278)

### Changed

- Maintenance: sync ref:GH#22308 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22306 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22305 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22304 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22303 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22301 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22300 to TODO.md [skip ci]
- Maintenance: mark t3445 complete (pr:#22298 completed:2026-05-02) [skip ci]
- Maintenance: sync ref:GH#22299 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22297 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22296 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22293 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22292 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22291 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22290 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22288 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22287 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22286 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22285 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22267 to TODO.md [skip ci]
- Maintenance: mark t3421 complete (pr:#22278 completed:2026-05-02) [skip ci]
- Maintenance: mark t3427 complete (pr:#22275 completed:2026-05-02) [skip ci]
- normalize feedback redispatch ownership (#22279)
- Maintenance: sync ref:GH#22274 to TODO.md [skip ci]
- integrate plugin namespaces into subagent discovery (#22275)
- Maintenance: sync ref:GH#22271 to TODO.md [skip ci]
- add manual worker launcher (#22269)
- Fix dispatch-single issue state casing (#22266)
- reduce GraphQL budget usage in diagnostics
- Performance: scope headless startup provider state (#22261)
- add minimum worker concurrency floor
- Maintenance: mark t3417 complete (pr:#22252 completed:2026-05-01) [skip ci]
- support glob-compressed subagent allowlists (#22252)
- Maintenance: mark t3416 complete (pr:#22258 completed:2026-05-01) [skip ci]

### Fixed

- ignore generated Beads export state (#22298)
- harden opencode maintenance-window cleanup (#22283)
- use portable token advisory temp paths (#22277)
- scope pulse merge routine scheduler test (#22276)
- skip orphan loop check for fresh worker branches (#22273)
- guard attribution printf hyphen output (#22272)

## [3.13.90] - 2026-05-02

### Added

- add per-function GraphQL instrumentation to 14 public gh CLI wrappers (#22242)

### Changed

- Fix headless canary default agent regression
- Maintenance: sync ref:GH#22251 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22250 to TODO.md [skip ci]
- Maintenance: mark t3415 complete (pr:#22249 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#22248 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t3414 complete (pr:#22244 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#22243 to TODO.md [skip ci]
- Maintenance: mark t3411 complete (pr:#22239 completed:2026-05-01) [skip ci]
- Fix routines setup push retry (#22239)
- Maintenance: sync ref:GH#22238 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22235 to TODO.md [skip ci]

### Fixed

- address worktree registry review feedback (#22246)
- select latest dispatch cooldown marker (#22245)
- cap dispatch timing and node_modules restore fanout

## [3.13.89] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.88] - 2026-05-01

### Changed

- Maintenance: mark t3410 complete (pr:#22223 completed:2026-05-01) [skip ci]
- Maintenance: mark t3409 complete (pr:#22217 completed:2026-05-01) [skip ci]
- Make release creation resilient to GitHub GraphQL exhaustion (#22217)

### Fixed

- include worktree path in stale claim reports (#22227)

## [3.13.87] - 2026-05-01

### Fixed

- harden pulse merge routine test checks (#22215)

## [3.13.86] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.85] - 2026-05-01

### Changed

- Maintenance: mark t3407 complete (pr:#22211 completed:2026-05-01) [skip ci]
- add remote branch cleanup command (#22211)

## [3.13.84] - 2026-05-01

### Changed

- Maintenance: mark t3408 complete (pr:#22206 completed:2026-05-01) [skip ci]
- Maintenance: mark t3404 complete (pr:#22200 completed:2026-05-01) [skip ci]
- enforce public repo PR gating (#22200)

### Fixed

- abort routines sync rebase conflicts (#22206)

## [3.13.83] - 2026-05-01

### Changed

- Maintenance: mark t3405 complete (pr:#22204 completed:2026-05-01) [skip ci]
- Maintenance: mark t3406 complete (pr:#22203 completed:2026-05-01) [skip ci]

### Fixed

- suppress missing agent source find errors (#22204)

## [3.13.82] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#22202 to TODO.md [skip ci]

### Fixed

- handle routines repo remote-ahead pushes (#22203)

## [3.13.81] - 2026-05-01

### Changed

- Maintenance: mark t3402 complete (pr:#22201 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#22199 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22197 to TODO.md [skip ci]
- Maintenance: mark t3403 complete (pr:#22196 completed:2026-05-01) [skip ci]
- fix quality gate cancellation false failures (#22196)
- Maintenance: mark t3400 complete (pr:#22193 completed:2026-05-01) [skip ci]
- add helper scripts for AGENTS token efficiency (#22193)
- prevent setup removing current worktree (#22190)
- Maintenance: sync ref:GH#22086 to TODO.md [skip ci]
- Maintenance: mark t3370 complete (pr:#22189 completed:2026-05-01) [skip ci]

### Fixed

- sanitize launchd PATH generation (#22201)
- guard snap opencode candidate on non-linux (#22198)

## [3.13.80] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.79] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#22174 to TODO.md [skip ci]
- Maintenance: mark t3395 complete (pr:#22182 completed:2026-05-01) [skip ci]

## [3.13.78] - 2026-05-01

### Changed

- harden setup noninteractive cleanup (#22185)
- Maintenance: sync ref:GH#22183 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22178 to TODO.md [skip ci]
- Maintenance: mark t3397 complete (pr:#22181 completed:2026-05-01) [skip ci]
- Maintenance: mark t3384 complete (pr:#22170) (#22179)

## [3.13.77] - 2026-05-01

### Changed

- split aidevops CLI helper libraries

## [3.13.76] - 2026-05-01

### Changed

- fix task-complete merged PR detection (#22181)
- Maintenance: mark t3391 complete (pr:#22172 completed:2026-05-01) [skip ci]
- Maintenance: record task-complete follow-up
- Maintenance: mark t3369 complete (pr:#22177 testing:runtime-verified)
- Maintenance: mark t3392 complete (pr:#22169 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#22146 to TODO.md [skip ci]
- Maintenance: mark t3386 complete (pr:#22152 completed:2026-05-01) [skip ci]

## [3.13.75] - 2026-05-01

### Changed

- Maintenance: record setup follow-up tasks
- bound serialized setup wait on stale setup process (#22177)

## [3.13.74] - 2026-05-01

### Changed

- treat runtime deployment timeout as warning (#22172)

## [3.13.73] - 2026-05-01

### Changed

- Maintenance: add t3394 setup timeout cleanup follow-up
- Maintenance: mark t3388 complete (pr:#22162 completed:2026-05-01) [skip ci]
- Maintenance: mark t3389 complete (pr:#22159 completed:2026-05-01) [skip ci]
- Maintenance: mark t3383 complete (pr:#22144 completed:2026-05-01) [skip ci]
- docs(README): recommend OpenCode with OpenAI models (#22169)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 40→39 (-1) [skip ci]
- Maintenance: mark t3390 complete (pr:#22163)
- add B'5 regression test for gh_create_issue empty argv (#22141)

### Fixed

- optimize skill generator timeout (#22170)

## [3.13.72] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#22153 to TODO.md [skip ci]

### Fixed

- verify approval lifecycle REST fallback (#22152)

## [3.13.71] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.70] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.69] - 2026-05-01

### Changed

- Fix linters-local worktree deletion (#22161)

## [3.13.68] - 2026-05-01

### Changed

- harden setup noninteractive lock cleanup (#22162)

## [3.13.67] - 2026-05-01

### Changed

- fix verify-issue-close-helper merged PR file parsing
- Maintenance: mark t3381 complete (pr:#22142 completed:2026-05-01) [skip ci]
- Maintenance: restore t3389 TODO entry
- Maintenance: add t3390 follow-up task
- Maintenance: mark t3387 complete (pr:#22156 testing:self-assessed)

## [3.13.66] - 2026-05-01

### Changed

- optimize pulse auto-merge state parsing
- Maintenance: remove duplicate t3385 TODO entry (#22156)
- Maintenance: record t3388 follow-up

## [3.13.65] - 2026-05-01

### Changed

- Maintenance: mark t3385 complete (pr:#22150)
- accept REST merged evidence in task completion (#22150)
- Maintenance: sync ref:GH#22076 to TODO.md [skip ci]
- Maintenance: mark t3376 complete (pr:#22130 completed:2026-05-01) [skip ci]
- Maintenance: mark t3227 complete (pr:#22139 completed:2026-05-01) [skip ci]

### Fixed

- harden claim task issue extraction (#22129)

## [3.13.64] - 2026-05-01

### Changed

- Fix merge LaunchAgent stuck in xpcproxy before exec
- Maintenance: mark t3216 complete (pr:#22128 completed:2026-05-01) [skip ci]

## [3.13.63] - 2026-05-01

### Changed

- release stale claims by PID liveness (#22148)
- Maintenance: mark t3372 complete (pr:#22101 completed:2026-05-01) [skip ci]
- update stale pre-check comment in _attempt_orphan_recovery_pr (#22125)

## [3.13.62] - 2026-05-01

### Changed

- fix pre-edit worktree auto-create detection
- Maintenance: sync t3385 follow-up task

### Fixed

- stub _rest_append_sig in REST fallback test to prevent hang (#22107)

## [3.13.61] - 2026-05-01

### Changed

- Maintenance: mark t3380 complete (pr:#22137 testing:runtime-verified)

## [3.13.60] - 2026-05-01

### Changed

- speed up worktree registry prune for large stale backlogs
- Maintenance: mark t3258 complete (pr:#22097 completed:2026-05-01) [skip ci]
- track solved-by actor labels (#22130)

### Fixed

- check paginated dispatch cooldown comments (#22132)

## [3.13.59] - 2026-05-01

### Fixed

- harden agent deploy against concurrent races (#22139)

## [3.13.58] - 2026-05-01

### Changed

- Refactor: derive Claude proxy models from registry (#22128)
- Maintenance: mark t3257 complete (pr:#22102 completed:2026-05-01) [skip ci]
- Maintenance: mark t3379 complete (pr:#22124 completed:2026-05-01) [skip ci]

## [3.13.57] - 2026-05-01

### Changed

- Maintenance: add t3382 follow-up task
- Maintenance: sync ref:GH#22119 to TODO.md [skip ci]
- add issue-body structural lint before publication (#22096)
- add pulse-diagnose-helper.sh issue subcommand for issue-level worker/PR timelines (#22097)
- exclude ChatGPT OAuth unsupported pro models from routing (#22103)
- reconstruct PR #21876 worker-loop timeline (#22102)
- bound opencode --version in validate_opencode_config (#22104)
- enrich setup noninteractive lock contention diagnostics (#22124)

### Fixed

- reduce stale-recovery NMR query overhead (#22134)
- add include guard to prevent repeated sourcing hang (GH#22091) (#22101)
- verify_pr_merged passes when state=closed but mergedAt is set (GH#22075) (#22098)

## [3.13.56] - 2026-05-01

### Fixed

- reuse preflight timing helper (#22126)
- support variable-width release task IDs (#22127)

## [3.13.55] - 2026-05-01

### Changed

- Maintenance: mark t3378 complete (pr:#22122 completed:2026-05-01) [skip ci]
- fix pulse merge dry-run and scheduler (#22122)
- Maintenance: mark t3371 complete (pr:#22109 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#22123 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22121 to TODO.md [skip ci]
- expose OpenCode DB maintenance command and notice (#22120)
- Maintenance: sync ref:GH#22119 to TODO.md [skip ci]

### Fixed

- portable timeout + Pattern 2 subprocess elimination in generate_agent_skills (#22099)
- bound deploy_agents_to_runtimes stage in non-interactive setup (#22109)
- avoid empty gh_create_issue label arg when no TODO labels derived (GH#22056) (#22110)

## [3.13.54] - 2026-05-01

### Changed

- Maintenance: mark t3375 complete (pr:#22116 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#22117 to TODO.md [skip ci]

### Fixed

- raise token advisory threshold (#22116)

## [3.13.53] - 2026-05-01

### Changed

- Maintenance: mark t3239 complete (pr:#22114 completed:2026-05-01) [skip ci]
- finish OpenCode DB WAL and maintenance-window handling (#22114)
- Maintenance: sync ref:GH#22115 to TODO.md [skip ci]
- Maintenance: mark t3259 complete (pr:#22113 completed:2026-05-01) [skip ci]
- add branch-orphan loop hold (#22113)
- Maintenance: sync ref:GH#22093 to TODO.md [skip ci]
- remove Augment and Auggie MCP (#22089)
- Maintenance: mark t3361 complete (pr:#22080 completed:2026-05-01) [skip ci]

## [3.13.52] - 2026-05-01

### Changed

- Maintenance: mark t3253 complete (pr:#22078 completed:2026-05-01) [skip ci]
- Maintenance: remove duplicate t3364 TODO entry (#22090)
- Maintenance: mark t3256 complete (pr:#22082 completed:2026-05-01) [skip ci]
- Maintenance: record t3372 dry-run hang task
- Maintenance: mark t3240 complete (pr:#22073 completed:2026-05-01) [skip ci]

### Fixed

- declare setup tool update prompt state (#22094)
- bound setup skill generation (#22088)

## [3.13.51] - 2026-05-01

### Added

- add maintainer PR drain helper (#22083)

### Fixed

- use unique agent deploy staging paths (#22080)

## [3.13.50] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.49] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#22065 to TODO.md [skip ci]
- Maintenance: mark t3362 complete (pr:#22067 completed:2026-05-01) [skip ci]

### Fixed

- bound legacy OpenCode setup path (#22085)

## [3.13.48] - 2026-05-01

### Changed

- Make linters-local string literal gate ratchet-based (#22082)

## [3.13.47] - 2026-05-01

### Changed

- Maintenance: mark t3201 complete (pr:#22053)
- Maintenance: mark t3229 complete (pr:#22025 completed:2026-05-01) [skip ci]
- Maintenance: mark t3248 complete (pr:#22030 completed:2026-05-01) [skip ci]
- Maintenance: record t3367 setup hang task
- Maintenance: mark t3221 complete (pr:#22027 completed:2026-05-01) [skip ci]
- Maintenance: mark t3249 complete (pr:#22033 completed:2026-05-01) [skip ci]
- Maintenance: mark t3252 complete (pr:#22043 completed:2026-05-01) [skip ci]

## [3.13.46] - 2026-05-01

### Fixed

- serialize noninteractive deployments (#22072)
- make stash cleanup non-blocking (#22073)

## [3.13.45] - 2026-05-01

### Changed

- Maintenance: mark t3218 complete (pr:#22047)
- Maintenance: mark t3250 complete (pr:#22036 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#21985 to TODO.md [skip ci]
- Maintenance: mark t3231 complete (pr:#22044 completed:2026-05-01) [skip ci]
- Refactor: split headless runtime worker helpers (#22055)

## [3.13.44] - 2026-05-01

### Changed

- Maintenance: mark t3238 complete (pr:#22051 completed:2026-05-01) [skip ci]

### Fixed

- resolve worktree default branch from repo metadata (#22060)

## [3.13.43] - 2026-05-01

### Changed

- Performance: setup.sh steady-state under 60s — rsync drift check, SHA-skip backup, async pulse, migration sentinels (t3221) (#22027)

### Fixed

- guard atomic swap mv ops in agent-deploy against set -e suppression (#22033)

## [3.13.42] - 2026-05-01

### Fixed

- avoid empty gh_create_pr origin label arg (#22043)

## [3.13.41] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.40] - 2026-05-01

### Changed

- Maintenance: offline claim t3360..t3360 [offline]
- rollback failed release mutations (#22062)
- add maintainer-gate required-check alias (#22036)

### Fixed

- retry empty mergeable states (#22047)

## [3.13.39] - 2026-05-01

### Changed

- Maintenance: mark t3226 complete (pr:#22046 completed:2026-05-01) [skip ci]

## [3.13.38] - 2026-05-01

### Changed

- Maintenance: decompose parent task GH#21901 (#22061)
- Maintenance: sync ref:GH#22045 to TODO.md [skip ci]

### Fixed

- bound optional CodeRabbit pre-push review (#22044)

## [3.13.37] - 2026-05-01

### Changed

- Maintenance: record follow-up tasks for PR 21876 investigation (#22053)
- add memory truth-maintenance workflow (#22051)

## [3.13.36] - 2026-05-01

### Changed

- Maintenance: mark t3241 complete (pr:#22040 completed:2026-05-01) [skip ci]

### Fixed

- warn when pulse credentials lack Anthropic key (#22046)

## [3.13.35] - 2026-05-01

### Changed

- tolerate array pulse_hours in pulse iterators (#22042)
- Maintenance: sync ref:GH#22039 to TODO.md [skip ci]

## [3.13.34] - 2026-05-01

### Fixed

- keep dedup dry-run count machine-readable (#22040)

## [3.13.33] - 2026-05-01

### Changed

- skip node validators for shell-only commits (#22032)

## [3.13.32] - 2026-05-01

### Changed

- Version bump and maintenance updates

## [3.13.31] - 2026-05-01

### Changed

- omit GPT-5.5 sonnet worker variant (#22031)
- Maintenance: mark t3247 complete (pr:#22019 completed:2026-05-01) [skip ci]
- restore OpenAI headless worker recovery (#22019)

## [3.13.30] - 2026-05-01

### Changed

- Maintenance: mark t3217 complete (pr:#22029 completed:2026-05-01) [skip ci]
- fix orphan recovery existing PR probe (#22029)
- Maintenance: mark t3246 complete (pr:#22013 completed:2026-05-01) [skip ci]
- Maintenance: mark t3220 complete (pr:#22020 completed:2026-05-01) [skip ci]

## [3.13.29] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#22022 to TODO.md [skip ci]
- add prompt-to-hook migration loop (#22013)
- Maintenance: mark t3251 complete (pr:#22018 completed:2026-05-01) [skip ci]
- fast-fail worker dispatch before expensive startup (#22018)
- Maintenance: mark t3242 complete (pr:#22006 completed:2026-05-01) [skip ci]
- tighten AGENTS progressive disclosure and routing references (#22006)
- Maintenance: sync ref:GH#22017 to TODO.md [skip ci]

### Fixed

- block unsafe pre-edit target paths (#22020)
- stream worker activity metrics aggregation (#22021)

## [3.13.28] - 2026-05-01

### Changed

- Maintenance: mark t3234 complete (pr:#22015 completed:2026-05-01) [skip ci]
- Maintenance: sync ref:GH#22016 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22014 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22012 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22012 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22011 to TODO.md [skip ci]

## [3.13.27] - 2026-05-01

### Changed

- Maintenance: mark t3245 complete (pr:#22010 completed:2026-05-01) [skip ci]
- Enforce brief workflow in issue creation harness (#22010)

## [3.13.26] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#22009 to TODO.md [skip ci]
- Maintenance: sync ref:GH#22008 to TODO.md [skip ci]
- Maintenance: mark t3233 complete (pr:#22005 completed:2026-05-01) [skip ci]
- make model override labels availability-aware (#22005)

## [3.13.25] - 2026-05-01

### Fixed

- harden JSON version updates (#22002)

## [3.13.24] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#21994 to TODO.md [skip ci]
- Maintenance: mark t3237 complete (pr:#22000 completed:2026-05-01) [skip ci]
- standardize session title prefixes (#22000)

## [3.13.23] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#22001 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21999 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21997 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21996 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21995 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21994 to TODO.md [skip ci]
- Maintenance: mark t3232 complete (pr:#21992 completed:2026-04-30) [skip ci]
- fix OpenCode DB archive schema drift (#21992)
- Maintenance: sync ref:GH#21981 to TODO.md [skip ci]

## [3.13.22] - 2026-05-01

### Changed

- Maintenance: mark t3228 complete (pr:#21986 completed:2026-04-30) [skip ci]
- Maintenance: mark t3210 complete (pr:#21937 completed:2026-04-30) [skip ci]
- refactor conflict-pattern classifier below function-complexity gate (#21986)
- pre-canary system overload check (root cause #21919 + sibling trips) (#21937)
- Maintenance: sync ref:GH#21990 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21988 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21987 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21985 to TODO.md [skip ci]

## [3.13.21] - 2026-05-01

### Changed

- Maintenance: sync ref:GH#21984 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21983 to TODO.md [skip ci]

## [3.13.20] - 2026-05-01

### Changed

- Maintenance: mark t3208 complete (pr:#21979 completed:2026-04-30) [skip ci]
- file investigation task on circuit-breaker trips (#21979)
- Maintenance: sync ref:GH#21981 to TODO.md [skip ci]

### Fixed

- drop awk END block emitting empty 'with:' at EOF (#21980)
- add SSH fallback for claim task counter pushes (#21982)

## [3.13.19] - 2026-04-30

### Added

- classify add/add conflicts as ADD_ADD_NEW_FILE for pattern-aware brief (#21976)

### Changed

- detect runner-only drift in CURRENT/CALLER workflows (#21977)
- Maintenance: mark t3088 complete (pr:#21914 completed:2026-04-30) [skip ci]
- eliminate dual origin label on worker-dispatched PRs (Resolves #21862) (#21914)
- ci-feedback workers prioritize format/lint auto-fix before generic re-implementation (#21978)
- Maintenance: mark t3199 complete (pr:#21976 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21973 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21972 to TODO.md [skip ci]
- repo-aware pre-push verify hook auto-runs project format/lint/typecheck (#21971)
- Maintenance: mark t3222 complete (pr:#21969 completed:2026-04-30) [skip ci]
- detector summary distinguishes classified vs LLM-skipped (#21970)
- harness rule — productivity questions are current-state queries (#21969)
- Maintenance: sync ref:GH#21968 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21967 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21966 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21965 to TODO.md [skip ci]
- Maintenance: mark t3211 complete (pr:#21959 completed:2026-04-30) [skip ci]
- detect & escalate Actions runner queue saturation in stuck-merge detector (#21959)
- shared proxy-lifecycle helper for cursor + google + claude (#21962)
- Maintenance: sync ref:GH#21964 to TODO.md [skip ci]

### Fixed

- allowlist .aidevops.json and .gitattributes in pre-commit-hook (#21974)
- drop invalid --cwd flag from claude CLI invocation (GH#21886) (#21975)

## [3.13.18] - 2026-04-30

### Added

- classify add/add conflicts as ADD_ADD_NEW_FILE for pattern-aware brief (#21976)

### Changed

- detect runner-only drift in CURRENT/CALLER workflows (#21977)
- Maintenance: mark t3088 complete (pr:#21914 completed:2026-04-30) [skip ci]
- eliminate dual origin label on worker-dispatched PRs (Resolves #21862) (#21914)
- ci-feedback workers prioritize format/lint auto-fix before generic re-implementation (#21978)
- Maintenance: mark t3199 complete (pr:#21976 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21973 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21972 to TODO.md [skip ci]
- repo-aware pre-push verify hook auto-runs project format/lint/typecheck (#21971)
- Maintenance: mark t3222 complete (pr:#21969 completed:2026-04-30) [skip ci]
- detector summary distinguishes classified vs LLM-skipped (#21970)
- harness rule — productivity questions are current-state queries (#21969)
- Maintenance: sync ref:GH#21968 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21967 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21966 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21965 to TODO.md [skip ci]
- Maintenance: mark t3211 complete (pr:#21959 completed:2026-04-30) [skip ci]
- detect & escalate Actions runner queue saturation in stuck-merge detector (#21959)
- shared proxy-lifecycle helper for cursor + google + claude (#21962)
- Maintenance: sync ref:GH#21964 to TODO.md [skip ci]

### Fixed

- allowlist .aidevops.json and .gitattributes in pre-commit-hook (#21974)
- drop invalid --cwd flag from claude CLI invocation (GH#21886) (#21975)

## [3.13.17] - 2026-04-30

### Added

- t3193 stuck-merge detector + zero-progress circuit breaker (#21915)

### Changed

- Maintenance: add TODO entry for t3220 (ref:GH#21963) [skip ci]
- Maintenance: sync ref:GH#21963 to TODO.md [skip ci]
- Maintenance: mark t3206 complete (pr:#21955 completed:2026-04-30) [skip ci]
- Tests: align harness with t3209 fix and add intra-branch reversal coverage (t3206) (#21955)
- Maintenance: mark t3215 complete (pr:#21956 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21961 to TODO.md [skip ci]
- add worker-activity-helper.sh canonical-source summary (#21956)
- Maintenance: sync ref:GH#21960 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21958 to TODO.md [skip ci]
- Maintenance: mark t3204 complete (pr:#21918 completed:2026-04-30) [skip ci]
- Maintenance: mark t3200 complete (pr:#21938 completed:2026-04-30) [skip ci]
- Maintenance: mark t3196 complete (pr:#21939 completed:2026-04-30) [skip ci]
- detect shallow clone before rebase to avoid add/add conflict cascade (#21938)
- stale-stamp-aware takeover for DIRTY origin:interactive PRs (#21939)
- Maintenance: mark t3209 complete (pr:#21940 completed:2026-04-30) [skip ci]
- fix pulse-unbound-var-check.yml diff-scoping double-counts replaced lines (#21940)
- Unify REST fallback function namespace to _rest_* (#21946)
- Maintenance: mark t3213 complete (pr:#21950 completed:2026-04-30) [skip ci]
- lazy-start Claude CLI proxy + skip in headless + EADDRINUSE adopt (#21951)
- Maintenance: sync ref:GH#21952 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21949 to TODO.md [skip ci]
- Maintenance: mark t3194 complete (pr:#21941 completed:2026-04-30) [skip ci]
- cross-runner peer quarantine helper (#21941)
- Maintenance: sync ref:GH#21948 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21947 to TODO.md [skip ci]
- Maintenance: mark t3193 complete (pr:#21915 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21944 to TODO.md [skip ci]
- Maintenance: mark t3198 complete (pr:#21908 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21942 to TODO.md [skip ci]
- add pulse-runner-health-helper diagnose subcommand (#21908)
- Maintenance: mark t3207 complete (pr:#21932 completed:2026-04-30) [skip ci]

### Fixed

- restore signature footer on auto-close path (t3204) (#21918)
- switch check-pr concurrency to cancel-in-progress: true
- extend WORKER_PROCESS_PATTERN with bash for test bash-runner liveness (#21932)

## [3.13.16] - 2026-04-30

### Changed

- pulse: filter sidecar plists from main-pulse PILE-UP threshold (#21917)
- Maintenance: sync ref:GH#21923 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21921 to TODO.md [skip ci]

### Fixed

- default auto-release ON for AI agent interactive sessions (t3205) (#21920)

## [3.13.15] - 2026-04-30

### Changed

- status: threshold-based PILE-UP detection (#21911)
- Maintenance: sync ref:GH#21913 to TODO.md [skip ci]
- Maintenance: mark t3202 complete (pr:#21909 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21910 to TODO.md [skip ci]
- Maintenance: mark t3197 complete (pr:#21907 completed:2026-04-30) [skip ci]
- add per-issue dispatch cooldown after no-worker-process launch failures (#21907)

### Fixed

- make _update_json_version_field race-resistant (#21909)

## [3.13.14] - 2026-04-30

### Added

- t3192 stuck auto_merge fallback to --admin direct merge (#21906)

### Changed

- Maintenance: mark t3192 complete (pr:#21906 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21905 to TODO.md [skip ci]
- Maintenance: mark t3195 complete (pr:#21902 completed:2026-04-30) [skip ci]
- fix worker output classification using --head not --search (#21902)

## [3.13.13] - 2026-04-30

### Changed

- Maintenance: update simplification state registry
- Maintenance: mark t3086 complete (pr:#21898 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21901 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21900 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21895 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21889 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21888 to TODO.md [skip ci]
- add configurable runner label to reusable workflows via repos.json (#21879)
- Maintenance: mark t3090 complete (pr:#21884 completed:2026-04-30) [skip ci]
- fix 4 pre-existing test failures in test-pulse-wrapper-worker-count.sh
- Maintenance: offline claim t3191..t3191 [offline]

### Fixed

- parent-side lifecycle observer emits worker_exited for detached workers (#21885)

## [3.13.12] - 2026-04-30

### Added

- t3063 extend crypto-approval bypass to deterministic merge cascade (#21827)

### Changed

- Maintenance: mark t3077 complete (pr:#21878 completed:2026-04-30) [skip ci]
- LLM-driven fix-the-fixer detector + worker observability (#21878)
- Maintenance: sync ref:GH#21873 to TODO.md [skip ci]
- Maintenance: mark t3084 complete (pr:#21872 completed:2026-04-30) [skip ci]
- Maintenance: mark t3089 complete (pr:#21869 completed:2026-04-30) [skip ci]
- route progress/idle-resume markers from PULSE_WATCHDOG_LOG to LIFECYCLE_LOG (#21869)
- Maintenance: mark t3071 complete (pr:#21867 completed:2026-04-30) [skip ci]
- Maintenance: mark t3015 complete (pr:#21871 completed:2026-04-30) [skip ci]
- codify watchdog self-write anti-pattern in shell style guide (#21867)
- rename dispatch_floor / dispatch_max + back-compat env aliases (#21871)
- Maintenance: mark t3076 complete (pr:#21863 completed:2026-04-30) [skip ci]
- auto-file root-cause meta-issues on circuit-breaker trips (#21863)
- Maintenance: sync ref:GH#21868 to TODO.md [skip ci]
- Instrument all gh shim exec paths for full GraphQL budget visibility (#21866)
- Add multi-account gopass secret template for Meta Ads CLI
- Maintenance: mark t3085 complete (pr:#21864 completed:2026-04-30) [skip ci]
- init pre-existing local-var declarations in pulse-wrapper.sh + bootstrap (#21864)
- Maintenance: mark t3080 complete (pr:#21859 completed:2026-04-30) [skip ci]
- cross-link meta-ads-tooling-cli.md from ABO and metrics docs (#21859)
- Maintenance: mark t3075 complete (pr:#21835 completed:2026-04-30) [skip ci]
- Maintenance: mark t3074 complete (pr:#21834 completed:2026-04-30) [skip ci]
- Maintenance: sync ref:GH#21844 to TODO.md [skip ci]
- Maintenance: mark t3078 complete (pr:#21845 completed:2026-04-30) [skip ci]
- claim-task-id dedup searches open issues in addition to PRs (#21835)
- fix duplicate Code Audit Routines dashboard issues — fail-closed dedup + title-prefix fallback + self-healing sweep (#21834)
- add Meta Ads CLI tooling doc to meta-ads agent (#21845)
- Maintenance: mark t3081 complete (pr:#21851 completed:2026-04-30) [skip ci]
- fix: worker exit classifier propagates SIGTERM/zero-session via wait_status sentinel + NMR escalation (#21825)
- document multi-account naming convention for secrets (#21851)
- Maintenance: mark t3068 complete (pr:#21854 completed:2026-04-30) [skip ci]
- kick pulse-merge after sudo aidevops approve (#21854)
- Maintenance: mark t3067 complete (pr:#21833 completed:2026-04-30) [skip ci]
- Maintenance: mark t3082 complete (pr:#21852 completed:2026-04-30) [skip ci]
- skip status:available on closed issues in release command (#21833)
- Maintenance: sync ref:GH#21855 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21853 to TODO.md [skip ci]
- guard PyYAML import; fix BSD sed non-greedy regex in localdev/loop helpers (#21839)
- Maintenance: sync ref:GH#21849 to TODO.md [skip ci]
- add image size guard to prevent session-crashing 5MB uploads
- Maintenance: sync ref:GH#21841 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21840 to TODO.md [skip ci]
- Maintenance: mark t3072 complete (pr:#21829 completed:2026-04-30) [skip ci]
- split headless-runtime-helper.sh into focused sub-modules
- runtime-health-audit routine surfaces operational regressions in interactive sessions
- Maintenance: sync ref:GH#21831 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21830 to TODO.md [skip ci]
- Maintenance: mark t3050 complete (pr:#21816 completed:2026-04-30) [skip ci]
- skip consolidation when parent already resolved (#21816)
- Maintenance: mark t3073 complete (pr:#21823 completed:2026-04-29) [skip ci]
- restore +x on worktree-helper.sh orchestrator (#21823)
- enforce canonical-workspace protection for Edit|Write across all default-branch names (#21824)

### Fixed

- use merge-base for pulse-unbound-var-check diff extraction (#21872)
- route informational writes away from monitored LOGFILE (#21850)
- bash 3.2 heredoc apostrophe in counter-trend-delta.sh (#21852)

## [3.13.11] - 2026-04-30

### Added

- add stat portability CI gate (GH#21746) (#21777)
- add runaway-log self-healing detector (GH#21756) (#21766)
- split headless-runtime-helper.sh into focused sub-modules (#21728)
- add portable-stat.sh with capability detection, wire into shared-constants.sh (#21642)
- webhook-driven pulse-merge for sub-30s latency (t3038) (#21657)
- split code-audit-helper.sh into orchestrator + 3 sub-libraries (#21722)
- split email-agent-helper.sh into focused sub-modules (#21725)
- split site-crawler-helper.sh into orchestrator + 3 sub-libraries (#21719)
- t3043 per-sub-stage timing + parallel API calls in dedup_check (#21662)
- extend gh PATH shim with GraphQL→REST read routing (t3037) (#21648)
- split keyword-research-helper.sh into orchestrator + 3 sub-libraries (#21684)
- split ip-reputation-helper.sh into orchestrator + 4 sub-libraries (#21688)
- extend worktree exclusions to Linux indexers (tracker3, baloo) (#21702)
- t2916 honor interactive-session claim stamps in worktree sweep (GH#21074) (#21705)
- add _resolve_log_dir to shared-constants.sh, replace hardcoded log paths in runners (#21701)
- split memory-embeddings-helper.sh into orchestrator + 2 sub-libraries (#21686)

### Changed

- Maintenance: sync ref:GH#21820 to TODO.md [skip ci]
- split pulse-dispatch-engine.sh into orchestrator + sub-libraries (recovery) (#21815)
- split worktree-helper.sh into focused sub-modules (#21741)
- Maintenance: mark t3070 complete (pr:#21812 completed:2026-04-29) [skip ci]
- Native GitHub auto-merge fast-track for sub-30s green-to-merged latency (#21812)
- Maintenance: sync ref:GH#21811 to TODO.md [skip ci]
- Maintenance: mark t3064 complete (pr:#21800 completed:2026-04-29) [skip ci]
- Maintenance: mark t3065 complete (pr:#21802 completed:2026-04-29) [skip ci]
- Maintenance: mark t3062 complete (pr:#21804 completed:2026-04-29) [skip ci]
- add trusted-issue-author allowlist to bypass t2449 gate for peer-runner-filed issues (#21804)
- Maintenance: sync ref:GH#21807 to TODO.md [skip ci]
- Maintenance: mark t3059 complete (pr:#21796 testing:runtime-verified)
- walk full process-tree (BFS) in _watchdog_tree_cpu (#21796)
- Maintenance: add TODO entries for t3066/t3068/t3069 (lost to t3069 bug) (#21808)
- Maintenance: mark t3060 complete (pr:#21794 completed:2026-04-29) [skip ci]
- enum-prefix kill_reason for deterministic classification (#21794)
- Maintenance: mark t3063 complete (pr:#21795 completed:2026-04-29) [skip ci]
- Maintenance: sync ref:GH#21801 to TODO.md [skip ci]
- add kill_reason field to worker_exited lifecycle line (#21795)
- Maintenance: mark t3058 complete (pr:#21797 testing:runtime-verified)
- Maintenance: sync ref:GH#21798 to TODO.md [skip ci]
- Maintenance: mark t3052 complete (pr:#21767 completed:2026-04-29) [skip ci]
- extend t2449 worker-briefed auto-merge gate to honor cryptographic approval as OWNER/MEMBER bypass (#21767)
- fix jq ARG_MAX overflow — pass checks_json via stdin instead of --argjson (#21778)
- Maintenance: mark t3057 complete (pr:#21792 completed:2026-04-29) [skip ci]
- replace lifetime-avg CPU with interval-sampled delta in _watchdog_tree_cpu (#21792)
- Maintenance: sync ref:GH#21789 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21787 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21786 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21785 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21781 to TODO.md [skip ci]
- fix(pulse): stop OpenCode JSON event stream from contaminating pulse.log (#21780)
- Maintenance: mark t3046 complete (pr:#21777 completed:2026-04-29) [skip ci]
- Maintenance: mark t3044 complete (pr:#21775 completed:2026-04-29) [skip ci]
- add server-side issue dedup to issue-sync-reusable.yml (#21775)
- Maintenance: mark t3049 complete (pr:#21768 completed:2026-04-29) [skip ci]
- Maintenance: mark t3054 complete (pr:#21769 completed:2026-04-29) [skip ci]
- auto-notify stale-recovery NMR when subsequent worker produces approved PR (#21768)
- clean up stale stat comments, add pre-commit gate for raw stat usage (#21759)
- Maintenance: sync ref:GH#21763 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21762 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21761 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21755 to TODO.md [skip ci]
- portable-stat: add _stat_batch, refactor wrappers, fix generate-skills.sh Linux crash (#21743)
- surface workflow template drift on aidevops update (#21749)
- Maintenance: sync ref:GH#21754 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21753 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21752 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21748 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21747 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21746 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21745 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21744 to TODO.md [skip ci]
- Maintenance: mark t2982 complete (pr:#21727 completed:2026-04-29) [skip ci]
- fix worker output classification to follow worker (Mode B/C) (#21727)
- Maintenance: mark t3038 complete (pr:#21657 completed:2026-04-29) [skip ci]
- Refactor: split generate-opencode-commands.sh into orchestrator + 6 sub-libraries (#21721)
- Refactor: split test-encryption-git-roundtrip.sh into orchestrator + 4 sub-libraries (#21724)
- Refactor: split self-evolution-helper.sh into 6 focused sub-modules (#21726)
- harden anti-detect helpers against code injection (#21720)
- reconcile pulse lock-file paths, improve subshell filter and status message (#21661)
- Maintenance: mark t2880 complete (pr:#21664 completed:2026-04-29) [skip ci]
- feat(setup-debt): detect cross-account secrets:inherit in issue-sync.yml (#21664)
- harden knowledge search find pipelines under pipefail (#21706)
- Refactor: split pulse-issue-reconcile.sh into focused sub-modules (1718->1162 lines) (#21710)
- Maintenance: mark t3041 complete (pr:#21711 completed:2026-04-29) [skip ci]
- add timeout ceiling to pulse-merge-routine (Bug 3 of GH#21616) (#21711)
- pulse: split merge pass into dedicated 60s launchd plist via --merge-only (#21712)
- Refactor: split stats-health-dashboard.sh into orchestrator + 2 sub-libraries (#21713)
- Maintenance: mark t3022 complete (pr:#21715 completed:2026-04-29) [skip ci]
- cap concurrent opus-4-6 dispatches to prevent rate-limit cascade (#21715)
- Maintenance: mark t3037 complete (pr:#21648 completed:2026-04-29) [skip ci]
- Maintenance: mark t3039 complete (pr:#21655 completed:2026-04-29) [skip ci]
- REST-aware issue creation in claim-task-id.sh and issue-sync-helper-push.sh (#21655)
- Maintenance: mark t3030 complete (pr:#21663 completed:2026-04-29) [skip ci]
- fix 7 pulse-merge regression tests broken by sub-module split (#21663)
- consistent commit-body style in sync-workflows-helper (#21691)
- fix source_pdf fallback for empty strings and content_hash for headingless docs (#21693)
- pre-compute _canon_norm once per workflow type in _process_rows (#21694)
- fix blocked-by:GH#NNN regex, treat failed auto-create as validation error (#21695)
- Maintenance: mark t2993 complete (pr:#21703 completed:2026-04-29) [skip ci]
- fix(task-id-guard): word-boundary regex to avoid false positives on subagent names like context7 (#21703)
- Maintenance: mark t2916 complete (pr:#21705 completed:2026-04-29) [skip ci]
- add stale-UU recovery branch to pulse-canonical-recovery (#21704)
- Performance: use bash parameter expansion instead of tr in _dt_json_field numeric path (#21698)
- Maintenance: mark t2917 complete (pr:#21701 completed:2026-04-29) [skip ci]
- replace inline stat -f/-c patterns with portable functions across 58 scripts (#21689)
- fix(claim-task-id): update fallback to (no title), remove dead LONG_DESC
- split document-creation-helper.sh into focused sub-modules (#21683)
- split gh-signature-helper.sh into focused sub-modules (#21687)
- fix conversation-helper review followup — JSON empty guard, query elim, sed combine (#21678)
- Refactor: split auto-update-helper.sh into focused sub-modules (#21685)
- Refactor: split browser-qa-helper.sh (1600 lines) into orchestrator + 3 sub-libraries (#21682)
- replace timeout with timeout_sec in pulse canary check (#21673)
- use project cleanup pattern for mktemp in transport_matrix_send (#21676)
- Refactor: split email-health-check-helper.sh into orchestrator + 3 sub-libraries (#21681)
- harden campaign-helper.sh per gemini review feedback (#21675)
- fix review-bot-gate commit status posting to restore branch protection contract (#21674)
- feat: per-worktree preview subdomains via local proxy (#21666)

### Fixed

- skill freshness writes to canonical AGENTS_DIR, not cwd; pass --name on update; fix systemd WorkingDirectory (#21696)
- GH#21717 normalize issue state to uppercase before dispatch check (#21718)
- add sleep guard and stale-PID purge to _dff_dispatch_loop_parallel wait -n loop (#21764)
- extract issue num via URL pattern, immune to stderr log lines (GH#21770) (#21771)
- use gh_issue_edit_safe in remaining hot-path body updates (GH#21798) (#21800)
- use gh_issue_edit_safe for body updates (#21733)
- t3058: route worker stall defer marker to LIFECYCLE_LOG (not OUTPUT_FILE) (#21797)
- remove redundant group timeout from preflight_early_dispatch (t3054) (#21769)
- use _resolve_worktree_owner_pid in is_worktree_owned_by_others (#21772)
- skip sudo-requiring tool updates with manual instructions (GH#21734) (#21773)
- add is_registered_canonical guard + audit log on ephemeral worktree cleanup (#21716)
- replace jq-in-loop with single jq --slurp pass in _collect_excerpts_via_search (#21739)
- source portable-stat.sh before pre-jitter fast-fail in pulse-wrapper.sh (#21732)
- strip tNNN: prefix in TODO line to prevent doubling (GH#21723) (#21731)
- relax brew category gate so brew-origin tools check on Linux (#21709)
- address gemini review feedback on upstream-watch-helper-issues.sh (#21667)
- wrap script_path in escaped double quotes in systemd ExecStart for space-safe paths (#21672)
- apply optional operator to nested jq fields in gh-status-helper (#21690)
- guard NextElapse grep against systemd 255 rename (#21700)
- guard log_worktree_removal_event stub with command -v check (#21677)
- campaign-asset-helper.sh jq robustness and asset_id uniqueness (#21680)

## [3.13.10] - 2026-04-29

### Changed

- Maintenance: mark t3043 complete (pr:#21660 completed:2026-04-29) [skip ci]
- raise per-candidate timeout floor 360s -> 600s (#21660)
- Maintenance: sync ref:GH#21658 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21656 to TODO.md [skip ci]
- fix pulse-merge-routine bootstrap (Bug 1+2) (#21643)
- Refactor: split issue-sync-helper.sh (1839 lines) into orchestrator + 5 sub-modules (#21639)

## [3.13.9] - 2026-04-29

### Added

- orphan worker reaper for workers whose parent pulse died (#21624)

### Changed

- Maintenance: mark t3040 complete (pr:#21638 completed:2026-04-29) [skip ci]
- drop t2955 already-committed cache from dispatch hot path (#21638)
- Maintenance: sync ref:GH#21629 to TODO.md [skip ci]
- add screenshot-import-helper.sh for macOS U+202F filename bug
- Maintenance: mark t3033 complete (pr:#21619 completed:2026-04-29) [skip ci]
- pulse-wrapper self-respawn on source mtime change (#21619)
- Maintenance: mark t3034 complete (pr:#21620 completed:2026-04-29) [skip ci]
- add per-stage ceremony timing instrumentation for dispatch pipeline (#21620)
- Maintenance: mark t3013 complete (pr:#21612 completed:2026-04-29) [skip ci]
- Maintenance: mark t3031 complete (pr:#21610 completed:2026-04-29) [skip ci]
- fix _pulse_pids false positive — filter pgrep to non-pulse-parent processes (#21612)
- seal _dff_dispatch_loop_parallel subshell stdout to fix dispatch counter (#21610)
- Maintenance: sync ref:GH#21616 to TODO.md [skip ci]
- Maintenance: mark t3032 complete (pr:#21614 completed:2026-04-29) [skip ci]
- reconcile pulse-health.json workers_active with dispatch ledger (#21614)
- Maintenance: mark t3021 complete (pr:#21615 completed:2026-04-29) [skip ci]
- detect Anthropic 429 within first 30s, exit cleanly (GH#21578) (#21615)
- Maintenance: mark t3020 complete (pr:#21613 completed:2026-04-29) [skip ci]
- add brief-filename-guard pre-commit hook to block unclaimed t-IDs in brief filenames (#21613)

### Fixed

- stat -f Linux compat in pulse-wrapper-cycle.sh (GH#21618) (#21621)

## [3.13.8] - 2026-04-29

### Added

- split full-loop-helper.sh into orchestrator + 3 sub-libraries (#21594)
- split smartlead-helper.sh into focused sub-modules (#21590)
- split security-posture-helper.sh into orchestrator + 2 sub-libraries (#21592)

### Changed

- Maintenance: update simplification state registry
- support multiple heading variants for completion section
- route gh issue view through wrapper + top-of-cycle GraphQL skip (#21606)
- Maintenance: mark t3027 complete (pr:#21596 completed:2026-04-29) [skip ci]
- idle backoff + budget-aware throttle + telemetry fixes for pulse cycle (#21596)
- Maintenance: sync ref:GH#21608 to TODO.md [skip ci]
- split generate-runtime-config.sh into focused sub-modules (#21591)
- Refactor: split pulse-merge.sh into focused sub-modules (GH#21301) (#21595)
- Refactor: split pulse-simplification.sh into focused sub-modules (GH#21306) (#21593)
- Refactor: split contest-helper.sh (1639 lines) into orchestrator + 5 sub-libraries (#21589)
- Maintenance: mark t3028 complete (pr:#21588 completed:2026-04-28) [skip ci]
- Maintenance: mark t3025 complete (pr:#21587 completed:2026-04-28) [skip ci]
- Maintenance: sync ref:GH#21586 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21583 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21581 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21580 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21579 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21578 to TODO.md [skip ci]
- Maintenance: mark t2830 complete (pr:#21577 completed:2026-04-28) [skip ci]
- pulse: L1 events-ETag tickle layer above batch prefetch (#21577)
- Maintenance: sync ref:GH#21576 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21575 to TODO.md [skip ci]

### Fixed

- guard jq startswith() against null inputs (t3025) (#21597)
- repoint approve_collaborator_pr extract to pulse-merge-gates.sh (#21609)
- make SCRIPT_DIR resolution unconditional in schedulers.sh (#21588)
- floor per-candidate fill_floor timeout at 360s to unblock dispatch (#21585)

## [3.13.7] - 2026-04-28

### Added

- split add-skill-helper.sh into orchestrator + 3 sub-libraries (#21565)
- split memory/maintenance.sh into focused sub-modules (GH#21332) (#21564)
- split stats-quality-sweep.sh into focused sub-modules (#21562)

### Changed

- Maintenance: mark t3018 complete (pr:#21572 completed:2026-04-28) [skip ci]
- self-heal stale rate-limit stamp when no live pulse lock holder (#21572)
- split contributor-activity-helper.sh into focused sub-modules (#21574)
- split shared-gh-wrappers.sh into focused sub-modules (#21561)
- Maintenance: mark t3017 complete (pr:#21569 completed:2026-04-28) [skip ci]
- add aidevops circuit-breaker CLI subcommand (#21569)
- Maintenance: sync ref:GH#21570 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21567 to TODO.md [skip ci]
- Maintenance: mark t3014 complete (pr:#21554 completed:2026-04-28) [skip ci]
- default fill-floor parallelism to effective_slots (#21554)
- Refactor: split pulse-triage.sh into orchestrator + 3 sub-libraries (#21558)
- Refactor: split interactive-session-helper.sh into orchestrator + 4 sub-libraries (GH#21320) (#21559)
- Maintenance: sync ref:GH#21557 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21555 to TODO.md [skip ci]
- split pulse-wrapper.sh into bootstrap+cycle sub-libraries (#21553)
- Refactor: split issue-sync-lib.sh (1645 lines) into orchestrator + 3 sub-modules (#21552)
- Maintenance: sync ref:GH#21551 to TODO.md [skip ci]
- Maintenance: mark t3012 complete (pr:#21550 completed:2026-04-28) [skip ci]
- fix bash 3.2 violations in compare-models-scoring-lib + document-creation-helper (#21550)
- Maintenance: sync ref:GH#21549 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21540 to TODO.md [skip ci]

### Fixed

- evaluate source check at top-level + seed canary test config (#21566)
- correct t2980 typo to t2983 in fatal error message (#21548)
- GH#21505 clear _VALIDATE_OC_VERSION on early return, reuse cached version in canary failure path (#21545)

## [3.13.6] - 2026-04-28

### Added

- split mail-helper.sh into orchestrator + 3 sub-libraries (#21529)
- t2965 _campaigns/ P4 — asset binary integration (30MB routing + thumbnail previews) (#21523)

### Changed

- Refactor: split upstream-watch-helper.sh into focused sub-modules (#21530)
- Refactor: split anti-detect-helper.sh into focused sub-modules (#21528)
- Performance: batch jq/grep invocations in knowledge search helpers (#21539)
- strip framework task IDs from consumer-repo commit/PR bodies in sync-workflows-helper and badges-sync-helper (#21534)
- add fallback guards for audit-worktree-removal-helper sourcing (#21532)
- split conversation-helper.sh into focused sub-modules (#21526)
- split linters-local.sh into focused sub-modules (#21527)
- Maintenance: mark t2976 complete (pr:#21521 completed:2026-04-28) [skip ci]
- document intentional scope of worktree-removal audit tests (#21521)
- Maintenance: mark t3011 complete (pr:#21524 completed:2026-04-28) [skip ci]
- fix bash 3.2 compat — convert local -n namerefs in compare-models libs (#21524)

### Fixed

- use jq optional operator .incidents[]? to handle null/missing key (#21533)
- use grep -oE in _dt_json_field to avoid greedy-prefix matching (#21538)
- drop broken TSV transport in _resolve_wf_canonical, add classifier regression tests (#21537)
- add fallback stubs before audit-worktree-removal-helper.sh source to guard set -u (#21525)
- use title not description in _ensure_todo_entry_written (#21535)
- auto-create blocked-by:tNNN labels in pre-flight validation (GH#21474) (#21536)
- pass source_pdf to build_headingless_result and simplify redundant conditional (#21531)

## [3.13.5] - 2026-04-28

### Changed

- Maintenance: mark t3003 complete (pr:#21435 completed:2026-04-28) [skip ci]
- adaptive per-candidate dispatch timeout (#21435)
- Maintenance: sync ref:GH#21434 to TODO.md [skip ci]

## [3.13.4] - 2026-04-28

### Changed

- Documentation: changelog v3.13.4 — t2999/t3000/t3001 trilogy + t2995/t2996/t2997 [skip ci]
- Maintenance: mark t3001 complete (pr:#21432 completed:2026-04-27) [skip ci]
- Maintenance: mark t3000 complete (pr:#21430 completed:2026-04-27) [skip ci]
- Maintenance: mark t2999 complete (pr:#21428 completed:2026-04-27) [skip ci]
- gh-status-helper for incident detection + recovery runbook (#21432)
- dispatch-single-issue-helper: apply pulse-parity ceremony pre-launch (#21430)
- dispatch-ledger-helper stale-lock recovery (#21428)
- Maintenance: sync ref:GH#21433 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21431 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21429 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21427 to TODO.md [skip ci]
- Maintenance: mark t2996 complete (pr:#21410 completed:2026-04-27) [skip ci]
- perf: t2996 reduce dispatch_with_dedup gh-call count from 10-15 to 1-3 (#21410)
- Maintenance: mark t2997 complete (pr:#21421 completed:2026-04-27) [skip ci]
- fix BSD-incompatible mktemp templates (XXXXXX before .ext) (#21421)
- Maintenance: mark t2995 complete (pr:#21424 completed:2026-04-27) [skip ci]
- Maintenance: sync ref:GH#21408 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21407 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21406 to TODO.md [skip ci]

### Fixed

- distinguish file-size-debt dedup lookup-failure from no-match (#21424)

## [3.13.4] - 2026-04-27

### Fixed

- t2999 — dispatch-ledger-helper stale-lock recovery: 24-day-old lock dir was silently disabling all worker registration (`mkdir` retry loop returned rc=1 every dispatch). Replaces busy-wait with stale-detection (PID-alive + age-threshold force-reclaim, mirroring `pulse-instance-lock.sh` pattern). All workers now visible to ledger. (#21428)
- t3000 — dispatch-single-issue-helper: apply pulse-parity ceremony pre-launch. Manual workers now receive `status:in-progress` label transition (replacing `status:queued`), claim stamp via `interactive-session-helper.sh write-stamp`, and dispatch-ledger registration before the worker process starts. Closes the dispatch-double-launch race window where the pulse could spawn a duplicate worker on top of a manually-launched one. `--no-ceremony` opt-out preserved for smoke-testing. (#21430)
- t2996 — perf: reduce `dispatch_with_dedup` gh-call count from 10-15 to 1-3 by passing already-loaded metadata through downstream gates. Eliminates the t2989 30s per-candidate timeout cliff (37 timeout events / 24h pre-fix → near-zero). (#21410)
- t2997 — fix BSD-incompatible mktemp templates (`XXXXXX` placed before file extension): ~17 production callsites + new CI lint gate. macOS `mktemp` returned the literal template name on the first call, then failed `mkstemp: File exists` on subsequent calls — silently breaking `update_repo_tier_check_timestamp`, browser-qa screenshots, codacy collectors, and pulse-stats persistence. (#21421)
- t2995 — distinguish file-size-debt dedup lookup-failure from no-match. The large-file-simplification-gate scanner was creating duplicate `file-size-debt:` issues when `gh_issue_list` timed out silently and returned empty. Now treats timeout/error as "abort dedup, do not file" rather than "no match, file new". (#21424)

### Added

- t3001 — `gh-status-helper.sh` for GitHub incident detection (`check`/`incidents`/`correlate` subcommands) with 60s Statuspage cache and exit-code semantic mapping (operational/degraded/outage/unknown). New incident-recovery runbook at `.agents/reference/incident-recovery-runbook.md` cross-linking pulse-lock-recovery and t2999/t3000 procedures. Filed during recovery from a real-world GitHub search-degradation incident that exposed the dispatch-helper gaps the rest of this release fixes. (#21432)

## [3.13.3] - 2026-04-27

### Changed

- Maintenance: mark t2991 complete (pr:#21397 completed:2026-04-27) [skip ci]
- fix subagent permission.task entries (4 broken keys + missing Product allowlist) (#21397)
- Maintenance: mark t2994 complete (pr:#21405 completed:2026-04-27) [skip ci]
- move cache priming from lifecycle-helper into pulse-wrapper main (#21405)
- Maintenance: sync ref:GH#21404 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21402 to TODO.md [skip ci]

## [3.13.2] - 2026-04-27

### Added

- t2964 — add competitive sensitivity tier + _campaigns/intel/ enforcement (#21400)

### Changed

- Maintenance: mark t2989 complete (pr:#21385 completed:2026-04-27) [skip ci]
- Maintenance: mark t2962 complete (pr:#21396 completed:2026-04-27) [skip ci]
- per-candidate timeout in dispatch_deterministic_fill_floor (#21385)
- _campaigns/ directory contract + sub-folder structure (#21396)
- Maintenance: mark t2992 complete (pr:#21398 completed:2026-04-27) [skip ci]
- pre-warm pulse caches before restart to eliminate first-cycle stage cost (#21398)
- Maintenance: mark t2964 complete (pr:#21400 completed:2026-04-27) [skip ci]
- Maintenance: mark t2963 complete (pr:#21393 completed:2026-04-27) [skip ci]
- campaign CLI P2 — new/list/status/archive + campaign-id provisioning (#21393)
- Maintenance: mark t2985 complete (pr:#21392 completed:2026-04-27) [skip ci]
- batch _action_oimp_single search per-repo to eliminate per-issue gh API calls (#21392)
- Maintenance: sync ref:GH#21394 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- split pulse-issue-reconcile.sh into 3 focused files (2527→1640 lines) (#21388)
- fix reconcile_issues_single_pass budget regression (540s→360s) (#21384)
- Maintenance: sync ref:GH#21383 to TODO.md [skip ci]
- Maintenance: mark t2987 complete (pr:#21382 completed:2026-04-27) [skip ci]
- add pattern-aware conflict resolution guidance to conflict-feedback brief (#21382)
- Maintenance: file t2988 P0 — t2984 regression, dedupe t2987 entry (Ref #21380)
- Maintenance: file t2987 — pattern-aware conflict resolution guidance (Ref #21379)
- Maintenance: sync ref:GH#21379 to TODO.md [skip ci]

## [3.13.1] - 2026-04-27

### Added

- make worktree pre-creation failures observable (t2981) (#21359)
- add markdoc-extract.sh — tag-stripped text + JSON tags sidecar (t2970, GH#21258) (#21358)
- add badges CLI subcommand + init hook + cross-repo drift detection (t2975) (#21340)
- convert file-size gate from absolute count to ratchet-based (t2938) (#21346)
- t2968 Markdoc schema conformance validator + pre-commit hook + CI gate (#21350)
- Ollama chat/embed/health/privacy-check + bundle + tests (#21217)
- atomic stamp on _auto_assign_issue + parent-task skip (#21207)
- case draft agent with RAG, provenance, and cross-case firewall (#21194)
- peer-productivity-monitor — observe origin:worker claims for broken-peer detection (#21193)

### Changed

- Maintenance: mark t2986 complete (pr:#21378 completed:2026-04-27) [skip ci]
- Maintenance: mark t2986 complete (pr:#21378 completed:2026-04-27) [skip ci]
- Maintenance: sync ref:GH#21377 to TODO.md [skip ci]
- Maintenance: mark t2984 complete (pr:#21374 completed:2026-04-27) [skip ci]
- time-budget early-exit for reconcile_issues_single_pass (#21374)
- Maintenance: sync ref:GH#21375 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21373 to TODO.md [skip ci]
- add canonical audit logging at every worktree-removal event (#21372)
- Maintenance: mark t2983 complete (pr:#21371 completed:2026-04-27) [skip ci]
- Fix C — resolve V6 headless contract worktree contradiction (#21371)
- tighten return type hints in email_poll.py helper functions (#21368)
- Maintenance: mark t2977 complete (pr:#21366 completed:2026-04-27) [skip ci]
- t2874 Phase 6: knowledge search tag-attribute filters + case-scoped draft RAG (#21366)
- Maintenance: mark t2981 complete (pr:#21359 completed:2026-04-27) [skip ci]
- Maintenance: mark t2974 complete (pr:#21343 completed:2026-04-27) [skip ci]
- Maintenance: mark t2972 complete (pr:#21365 completed:2026-04-27) [skip ci]
- Maintenance: mark t2970 complete (pr:#21358 completed:2026-04-27) [skip ci]
- Maintenance: mark t2851 complete (pr:#21245 completed:2026-04-27) [skip ci]
- guard nohup log redirection against unwritable path (#21236)
- add ownership guards and fixture path-shape assertions at worktree-removal call sites (#21343)
- PageIndex Phase 5 — lift Markdoc tag attributes into tree node metadata (#21365)
- Maintenance: mark t2915 complete (pr:#21292 completed:2026-04-27) [skip ci]
- decompose knowledge_index_helpers.py to reduce qlty smells to 0 (#21246)
- case dossier contract + aidevops case open (#21245)
- split schedulers.sh (2754→539 lines) into 3 focused sub-libraries (#21342)
- fix line-continuation regex bug in stage-wiring test (#21292)
- Maintenance: mark t2979 complete (pr:#21360 completed:2026-04-27) [skip ci]
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 37→34 (-3) [skip ci]
- decompose email_poll.py to eliminate 4 qlty smells (#21361)
- gh comment renderer — strip/annotate Markdoc tags in PR/issue output (#21360)
- Maintenance: mark t2969 complete (pr:#21351 completed:2026-04-27) [skip ci]
- _campaigns/ P6 — performance integration + learnings promotion (#21351)
- Maintenance: mark t2971 complete (pr:#21357 completed:2026-04-27) [skip ci]
- Maintenance: mark t2980 complete (pr:#21352 completed:2026-04-27) [skip ci]
- t2874 Phase 4: source.md migration tool and backwards-compat reader (#21357)
- Maintenance: mark t2938 complete (pr:#21346 completed:2026-04-27) [skip ci]
- Maintenance: mark t2968 complete (pr:#21350 completed:2026-04-27) [skip ci]
- Maintenance: mark t2831 complete (pr:#21347 completed:2026-04-27) [skip ci]
- Maintenance: sync ref:GH#20980 to TODO.md [skip ci]
- Maintenance: mark t2879 complete (pr:#21244 completed:2026-04-27) [skip ci]
- Maintenance: mark t2839 complete (pr:#21249 completed:2026-04-27) [skip ci]
- Maintenance: mark t2837 complete (pr:#21242 completed:2026-04-27) [skip ci]
- Maintenance: mark t2907 complete (pr:#21278 completed:2026-04-27) [skip ci]
- Maintenance: mark t2854 complete (pr:#21265 completed:2026-04-27) [skip ci]
- Add watchdog hard-kill threshold to bound worker_stall_continue drain (#21271)
- Maintenance: decompose #21040 — add t2980 investigation child (Resolves #21220)
- pulse: per-repo adaptive cadence (hot/warm/cold tiers)
- decompose t2874 Markdoc tag format into 7 phase children
- Maintenance: decompose t2936 into 53 file-split children (Resolves #21156)
- docs(README): add per-repo platform setup section pointing to /setup-git (#21244)
- Maintenance: mark t2961 complete (pr:#21241 completed:2026-04-27) [skip ci]
- dispatch-issue CLI status PID liveness + model inference alignment (#21249)
- fix: validator robustness — timeout guard, git add -u, mktemp portability, detection alignment
- fix batch jq delimiter, missing input redirection, and base64 portability in reconcile_issues_single_pass (#21241)
- fix generate-runtime-config.sh stat portability and redundant hash recompute (#21237)
- Maintenance: mark t2894 complete (pr:#21243 completed:2026-04-27) [skip ci]
- document BSD awk and ratchet hazards in reference docs (#21242)
- Maintenance: decompose t2907 (#21055) into 3 child phases — add t2973/t2974/t2976 to TODO.md (For #21055, Resolves #21219) (#21278)
- add .eml/.emlx ingestion handler (kind=email) for knowledge plane
- Maintenance: add t2962-t2969 _campaigns/ phase children to TODO.md (For #20929, Resolves #20963)
- Maintenance: add t2961 to TODO.md ref:GH#21166 [skip ci]
- fix review followup for t2902 instrumentation — printf builtin, slash-guard, prefetch dedup
- enumerate all dispatch-dedup blockers in /full-loop gate
- fix: use AGENTS_DIR for pulse helper path in cmd_update
- Maintenance: mark t2947 complete (pr:#21234 completed:2026-04-27) [skip ci]
- fix observability.mjs command injection and staleness robustness
- fix orphan branch exit-code fallback in _handle_worker_branch_orphan
- reduce FAST_FAIL_AGE_OUT_SECONDS default 86400→3600 (1h)
- Maintenance: mark t2952 complete (pr:#21225 completed:2026-04-27) [skip ci]
- qlty smell threshold history entry + deferred refactor follow-up issues (#21225)
- Maintenance: mark t2853 complete (pr:#21221 completed:2026-04-27) [skip ci]
- case milestone + deadline alarming routine (P4c) (#21221)
- Maintenance: mark t2858 complete (pr:#21216 completed:2026-04-27) [skip ci]
- case chase — template-only opt-in SMTP chaser for cases (#21216)
- Maintenance: mark t2843 complete (pr:#21218 completed:2026-04-27) [skip ci]
- knowledge CLI add/list/search + platform abstraction layer (#21218)
- Maintenance: mark t2849 complete (pr:#21214 completed:2026-04-27) [skip ci]
- kind-aware enrichment + structured field extraction (#21214)
- Maintenance: mark t2848 complete (pr:#21217 completed:2026-04-27) [skip ci]
- Maintenance: mark t2949 complete (pr:#21211 completed:2026-04-27) [skip ci]
- reduce parent-task advisory nudge threshold 24h→4h with env-controlled constants (#21211)
- Maintenance: mark t2943 complete (pr:#21207 completed:2026-04-27) [skip ci]
- Maintenance: mark t2948 complete (pr:#21209 completed:2026-04-27) [skip ci]
- reduce idle interactive PR handover threshold 24h→4h (IDLE_INTERACTIVE_HANDOVER_SECONDS) (#21209)
- Maintenance: mark t2950 complete (pr:#21210 completed:2026-04-27) [skip ci]
- raise MAX_WORKERS_CAP ceiling 32→64 in pulse-wrapper-config.sh (#21210)
- Maintenance: sync GitHub issue refs to TODO.md [skip ci]
- Maintenance: mark t2955 complete (pr:#21205 completed:2026-04-27) [skip ci]
- cache _is_task_committed_to_main result via dispatch-blocked label (#21205)
- Maintenance: mark t2954 complete (pr:#21204 completed:2026-04-27) [skip ci]
- Maintenance: mark t2953 complete (pr:#21203 completed:2026-04-27) [skip ci]
- fix(_ff_with_lock): detect and clear orphan lockdirs with no owner.pid (#21203)
- Maintenance: mark t2857 complete (pr:#21194 completed:2026-04-27) [skip ci]
- Maintenance: sync ref:GH#21200 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21199 to TODO.md [skip ci]
- fix settings namespace divergence: read orchestration.pulse_interval_seconds with supervisor.* fallback + schema + migration (#21196)
- Maintenance: sync ref:GH#21197 to TODO.md [skip ci]
- Maintenance: mark t2946 complete (pr:#21191 completed:2026-04-27) [skip ci]
- Maintenance: mark t2951 complete (pr:#21192 completed:2026-04-27) [skip ci]
- Maintenance: scrub external account name from t2925 TODO entry (#21188)
- fix settings namespace divergence: read orchestration.pulse_interval_seconds with supervisor.* fallback + schema + migration (#21191)
- fix bounty-spam-auto-close gate — verdict-string instead of unreachable RC check (#21192)
- Maintenance: mark t2846 complete (pr:#21195 completed:2026-04-27) [skip ci]
- sensitivity classification schema + detector (#21195)
- Maintenance: sync ref:GH#21186 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21181 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21180 to TODO.md [skip ci]
- Maintenance: mark t2911 complete (pr:#21158 completed:2026-04-27) [skip ci]
- Maintenance: mark t2850 complete (pr:#21161 completed:2026-04-27) [skip ci]
- add per-stage timing log to setup.sh non-interactive path (#21158)
- PageIndex tree generation across corpus (#21161)
- Maintenance: mark t2942 complete (pr:#21159 completed:2026-04-27) [skip ci]
- Maintenance: mark t2937 complete (pr:#21178 completed:2026-04-27) [skip ci]
- reduce STAMPLESS_INTERACTIVE_AGE_THRESHOLD default from 24h to 1h (#21159)
- make maintainer-gate.yml reusable + wire into check/sync-workflows (#21178)
- Maintenance: mark t2944 complete (pr:#21165 completed:2026-04-27) [skip ci]
- fix bash 3.2 heredoc-in-$() in bounty-spam-detector.sh (#21165)
- Maintenance: sync ref:GH#21162 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21160 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21157 to TODO.md [skip ci]

### Fixed

- suppress 5 shellcheck false positives blocking release preflight (#21378)
- robust version check and reduce redundant --version I/O in canary (#21369)
- last-line read, ERE escaping, single-pass full-slug matching (#21367)
- bias age-check failure toward reclaim path in is_running short-circuit (GH#20962) (#21281)
- complexity advisory parser — one-liner and next-line brace (GH#20956) (#21282)
- canonical caller templates use explicit secret pass-through (GH#20976) (#21345)
- add mktemp -t template for BSD/macOS portability in probe functions (#21260)
- GH#20954 — use jq fallback operator and SCRIPT_DIR in framework-routing-helper (#21279)
- _pcr_sanitise_path path-boundary check prevents shared-prefix username leak (#21259)
- add issue) dispatch case and help line to aidevops.sh (#21266)
- remove stale line number ref from t2841 comment in pulse-issue-reconcile (#21262)
- address gemini review feedback on t2913 gh-wrapper timeout changes
- t2898-brief code samples — INTERVAL_MINUTES scope, arg preservation, idempotent stall check
- nvm path discovery + product validation in pulse runtime resolver
- use verdict string instead of RC in auto-close gate (#21190)
- add setup_peer_productivity_monitor to interactive flow (#21164)

## [3.13.0] - 2026-04-27

### Added

- pulse defense-in-depth restart reliability (#21155)

### Changed

- Maintenance: mark t2925 complete (pr:#21139 completed:2026-04-27) [skip ci]
- add bounty-spam-detector for templated bot PRs (#21139)
- Maintenance: mark t2929 complete (pr:#21153 completed:2026-04-27) [skip ci]
- cut preflight_cleanup_and_ledger by ~47s — async DB archive + single-pass jq ledger (#21153)
- Maintenance: mark t2931 complete (pr:#21142 completed:2026-04-27) [skip ci]
- Maintenance: mark t2940 complete (pr:#21152 completed:2026-04-27) [skip ci]
- fix 6 correctness bugs in email polling post-merge review (#21142)
- Maintenance: mark t2934 complete (pr:#21144 completed:2026-04-27) [skip ci]
- redact bad-actor identifiers from incident artifacts (#21152)
- defense-in-depth admin-merge guard for external-contributor PRs (#21144)
- Maintenance: mark t2939 complete (pr:#21155 completed:2026-04-27) [skip ci]
- Maintenance: sync ref:GH#21154 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21150 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21149 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21148 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20972 to TODO.md [skip ci]
- Maintenance: mark t2877 complete (pr:#21141 completed:2026-04-26) [skip ci]
- Maintenance: mark t2928 complete (pr:#21143 completed:2026-04-26) [skip ci]
- parse parent-task body cross-phase dep declarations into blocked-by markers (#21141)
- Maintenance: mark t2847 complete (pr:#21138 completed:2026-04-26) [skip ci]
- LLM routing helper + audit log (#21138)
- Maintenance: mark t2845 complete (pr:#21140 completed:2026-04-26) [skip ci]
- feat(t2845): knowledge review gate routine + NMR integration (#21140)
- Maintenance: mark t2933 complete (pr:#21133 completed:2026-04-26) [skip ci]
- harden approve_collaborator_pr against GH#17671 supply-chain class (#21133)
- Maintenance: sync ref:GH#21134 to TODO.md [skip ci]
- Maintenance: mark t2856 complete (pr:#21127 completed:2026-04-26) [skip ci]
- email thread reconstruction + filter→case-attach (#21127)
- Maintenance: sync ref:GH#21132 to TODO.md [skip ci]

### Fixed

- add missing icon_url_override column to archive.project schema (#21143)

## [3.12.0] - 2026-04-27

### Added

- knowledge plane directory contract + provisioning (#21107)
- decouple pulse-merge into fast standalone routine (GH#20919) (#21093)

### Changed

- Maintenance: mark t2932 complete (pr:#21128 completed:2026-04-26) [skip ci]
- peer-productivity-monitor for adaptive cross-runner coordination (#21128)
- Maintenance: sync ref:GH#21119 to TODO.md, drop duplicate t2932 [skip ci]
- add inbox digest subcommand + weekly pulse routine + advisory integration (#21124)
- Maintenance: sync ref:GH#21125 to TODO.md [skip ci]
- Maintenance: mark t2923 complete (pr:#21121 completed:2026-04-26) [skip ci]
- feat(worker): push WIP commits to origin on exit/kill (#21121)
- Maintenance: sync ref:GH#21122 to TODO.md [skip ci]
- Maintenance: mark t2855 complete (pr:#21112 completed:2026-04-26) [skip ci]
- Maintenance: mark t2922 complete (pr:#21118 completed:2026-04-26) [skip ci]
- IMAP polling routine + mailboxes.json registry (#21112)
- fix(pulse-merge): bypass phantom pending checks for owner+origin:worker auto-merge (#21118)
- Maintenance: mark t2927 complete (pr:#21117 completed:2026-04-26) [skip ci]
- Maintenance: mark t2926 complete (pr:#21115 completed:2026-04-26) [skip ci]
- setup.sh: auto-install util-linux for setsid on macOS (#21115)
- honor dispatch-override.conf 'ignore' at assignee level (#21120)
- Maintenance: mark t2863 complete (pr:#21113 completed:2026-04-26) [skip ci]
- sweep pulse-*.sh for set -u unbound variable bugs (#21113)
- Maintenance: mark t2852 complete (pr:#21114 completed:2026-04-26) [skip ci]
- case CLI surface (attach/status/close/archive/list/show/note/deadline/party/comm) (#21114)
- inbox triage routine: sensitivity gate → classification → routing (#21111)
- Maintenance: mark t2844 complete (pr:#21107 completed:2026-04-26) [skip ci]
- Maintenance: mark t2924 complete (pr:#21109 completed:2026-04-26) [skip ci]
- Maintenance: mark t2912 complete (pr:#21108 completed:2026-04-26) [skip ci]
- filter non-dispatchable management labels at candidate-build time (#21109)
- detect wedged auto-update lock holder and force-release (#21108)
- Maintenance: mark t2861 complete (pr:#21106 completed:2026-04-26) [skip ci]
- fix gh PATH shim --body-file source mutation — use temp file (#21106)
- Maintenance: sync ref:GH#21105 to TODO.md [skip ci]
- Maintenance: append t2926-t2929 systemic-fix tasks (refs:GH#21102-#21105) [skip ci]
- Maintenance: sync ref:GH#21102 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21100 to TODO.md [skip ci]
- Maintenance: append t2922-t2925 systemic-fix tasks (refs:GH#21097-#21100) [skip ci]
- Maintenance: sync ref:GH#21098 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21097 to TODO.md [skip ci]
- Maintenance: mark t2860 complete (pr:#21095 completed:2026-04-26) [skip ci]
- fix mv check, legacy cleanup, mktemp, empty guard in plist install (#21096)
- deregister from SQLite worktree registry on pulse-cleanup removal (#21095)
- Maintenance: mark t2862 complete (pr:#21093 completed:2026-04-26) [skip ci]
- Maintenance: mark t2921 complete (pr:#21092 completed:2026-04-26) [skip ci]
- fix worker-watchdog find_workers regex broken by t2421 alternation (#21092)
- Maintenance: sync ref:GH#21091 to TODO.md [skip ci]
- Maintenance: mark t2920 complete (pr:#21089 completed:2026-04-26) [skip ci]
- Maintenance: sync ref:GH#21086 to TODO.md [skip ci]
- Maintenance: mark t2867 complete (pr:#21085 completed:2026-04-26) [skip ci]
- inbox capture CLI + watch folder + audit log (t2866 + t2867) (#21085)
- Maintenance: mark t2919 complete (pr:#21082 completed:2026-04-26) [skip ci]
- fix(setup): install pulse plist early to survive unattended-update timeouts (#21082)
- Maintenance: mark t2918 complete (pr:#21080 completed:2026-04-26) [skip ci]
- Maintenance: sync ref:GH#21081 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21079 to TODO.md [skip ci]

### Fixed

- split cmd_list to satisfy function-complexity gate (<100 lines) (#21116)
- invalidate FOOTPRINT_OVERLAP cache on issue close — reduce TTL 120s→30s (#21117)
- repair Phase 1 auto-release GitHub gap (GH#21057) (#21110)
- invert tooling/product priority boost (#21080)

## [3.11.17] - 2026-04-26

### Changed

- Maintenance: mark t2905 complete (pr:#21078 completed:2026-04-26) [skip ci]
- Maintenance: mark t2903 complete (pr:#21070 completed:2026-04-26) [skip ci]
- extract complexity_scan to standalone launchd plist (#21070)
- Maintenance: sync ref:GH#21076 to TODO.md [skip ci]
- Maintenance: mark t2904 complete (pr:#21073 completed:2026-04-26) [skip ci]
- Performance: batch per-issue jq extraction in reconcile_issues_single_pass (#21073)
- Maintenance: sync ref:GH#21074 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.11.16] - 2026-04-26

### Changed

- Maintenance: mark t2914 complete (pr:#21071 completed:2026-04-26) [skip ci]
- ensure pulse running after every aidevops update via idempotent start (#21071)
- Maintenance: mark t2913 complete (pr:#21068 completed:2026-04-26) [skip ci]
- move gh wall-clock timeouts into wrapper layer (#21068)
- Maintenance: sync ref:GH#21072 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21069 to TODO.md [skip ci]
- Maintenance: mark t2910 complete (pr:#21064 completed:2026-04-26) [skip ci]

## [3.11.15] - 2026-04-26

### Changed

- Performance: t2910: cache generate-runtime-config.sh on input hash (saves 135s/cycle) (#21064)
- file ref:GH#21057 — auto-release leaves GitHub state stale (#21058)
- Maintenance: mark t2902 complete (pr:#21053 completed:2026-04-26) [skip ci]
- stop GraphQL exhaustion via instrumentation + proactive REST guard (#21053)
- Maintenance: mark t2906 complete (pr:#21062 completed:2026-04-26) [skip ci]
- fix 0-byte pulse plist on interrupted setup (#21062)
- Maintenance: sync ref:GH#21061 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21059 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21057 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21056 to TODO.md [skip ci]
- implement runner-health circuit breaker and auto-update daemon verifier (#21039)

## [3.11.14] - 2026-04-26

### Changed

- Maintenance: sync ref:GH#21055 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21054 to TODO.md [skip ci]

## [3.11.13] - 2026-04-26

### Changed

- Maintenance: sync ref:GH#21041 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21049 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21047 to TODO.md [skip ci]

## [3.11.12] - 2026-04-26

### Changed

- Maintenance: mark t2899 complete (pr:#21045 testing:runtime-verified)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#21041 to TODO.md [skip ci]
- Maintenance: sync ref:GH#21040 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t2893 complete (pr:#21032 completed:2026-04-26) [skip ci]
- structured failure causes in gh signature-gate JS hook (#21032)
- Maintenance: mark t2895 complete (pr:#21037 completed:2026-04-26) [skip ci]
- bound task-id-guard check-pr scan range and cache subjects to prevent CI hang (#21037)
- Maintenance: surface t2892 in TODO.md (credential-scrub regex bug already filed as GH#21026)
- Maintenance: update simplification state registry

### Fixed

- guard branch_orphan classifier against default branch (t2899) (#21045)
- correct path prefix and ambiguous section ref in .agents/AGENTS.md (#21009)

## [3.11.11] - 2026-04-26

### Changed

- Maintenance: mark t2896 complete (pr:#21036 completed:2026-04-26) [skip ci]
- lower pulse GraphQL circuit-breaker threshold from 0.30 to 0.05 (#21036)
- Maintenance: mark t2873 complete (pr:#20965 completed:2026-04-26) [skip ci]
- Maintenance: sync ref:GH#21026 to TODO.md [skip ci]
- comment out OpenCode→Claude Code substitution after A/B verification (#20965)
- anchor credential-scrub regex to word boundary (#21031)
- add TODO entry for slow task-id-guard check-pr mode (#21035)
- Maintenance: mark t2891 complete (pr:#21028 completed:2026-04-26) [skip ci]

## [3.11.10] - 2026-04-26

### Changed

- add binary validator + auto-heal to active setup_opencode_cli (#21028)
- Maintenance: mark t2890 complete (pr:#21027 completed:2026-04-26) [skip ci]
- align /full-loop gate with pulse dispatch primitives (#21027)
- decompose knowledge planes MVP into 20 children + 2 peer parents (campaigns, tag format) (planning-only) (#20913)
- Maintenance: update simplification state registry
- auto-decomposer skip already-decomposed parents and recent maintainer activity (#21021)
- Maintenance: sync ref:GH#20983 to TODO.md [skip ci]

## [3.11.9] - 2026-04-26

### Changed

- Maintenance: mark t2884 complete (pr:#21022 completed:2026-04-26) [skip ci]
- add external-content-spam-detector.sh combining patterns + structural checks (#21022)
- Maintenance: sync ref:GH#21025 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#21023 to TODO.md [skip ci]
- fix(interactive-session): auto-dispatch carve-out in _isc_cmd_claim (#20977)
- land _campaigns/ plane parent-task brief (#21020)

## [3.11.8] - 2026-04-26

### Changed

- Maintenance: mark t2888 complete (pr:#21018 completed:2026-04-26) [skip ci]
- restore setup_opencode_cli install/heal logic (#21018)
- Maintenance: update simplification state registry
- Maintenance: mark t2883 complete (pr:#21011 completed:2026-04-26) [skip ci]
- add §7c untrusted-body content directive immunity rule to AGENTS.md (#21011)
- Maintenance: sync ref:GH#21016 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t2886 complete (pr:#21015 completed:2026-04-26) [skip ci]
- extend pulse triage prefetch with evidence-verification sections (#21015)
- add permissions block to caller templates — fix startup_failure on read-only default repos (#21012)
- Maintenance: mark t2882 complete (pr:#21014 completed:2026-04-26) [skip ci]
- add unsolicited_disclosure_marketing patterns to prompt-injection-patterns.yaml (#21014)
- fix worktree path enumeration for paths with spaces
- fix worktree-exclusions setup-backblaze advice (#21002)
- Maintenance: update simplification state registry

### Fixed

- add missing labels field to t2148 test stub fixtures (#21010)

## [3.11.7] - 2026-04-26

### Changed

- Maintenance: mark t2887 complete (pr:#21001 completed:2026-04-26) [skip ci]
- canary detect wrong opencode binary, long backoff on config errors (#21001)
- Maintenance: update simplification state registry
- Maintenance: mark t2876 complete (pr:#20974 completed:2026-04-26) [skip ci]
- gh PATH shim privacy-scan layer (fail-closed on private slugs in public-repo writes) (#20974)
- consolidate prompts/build.txt into AGENTS.md Framework Rules (#20982)
- Maintenance: sync ref:GH#21000 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.11.6] - 2026-04-26

### Changed

- Maintenance: mark t2885 complete (pr:#20989 completed:2026-04-26) [skip ci]
- exclude worktrees from macOS Spotlight + Time Machine (#20989)
- Maintenance: sync ref:GH#20988 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20987 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20986 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20985 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20984 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20983 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20981 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20980 to TODO.md [skip ci]
- backfill blocked-by markers on t2840 decomposition children (#20973)
- Maintenance: sync ref:GH#20975 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20972 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20970 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#20966 to TODO.md [skip ci]
- Maintenance: mark t2859 complete (pr:#20915 completed:2026-04-26) [skip ci]
- inline config defaults in pulse-cleanup.sh to stop premature worktree destruction (#20915)
- reduce _detect_self_hosting_task complexity via helper extraction (#20926)
- Maintenance: sync ref:GH#20964 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.11.5] - 2026-04-26

### Changed

- Maintenance: update simplification state registry
- Maintenance: mark t2871 complete (pr:#20945 completed:2026-04-26) [skip ci]
- pulse-canonical-recovery: switch to local advisory channel (privacy fix) (#20945)
- Maintenance: sync ref:GH#20944 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20942 to TODO.md [skip ci]

## [3.11.4] - 2026-04-26

### Changed

- Maintenance: mark t2865 complete (pr:#20928 completed:2026-04-25) [skip ci]
- pulse canonical-worktree conflict auto-recovery (#20928)
- Maintenance: sync ref:GH#20931 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20929 to TODO.md [skip ci]
- reduce function complexity in upstream-watch-helper.sh (#20925)
- reduce log_framework_issue complexity by extracting dedup and creation helpers (#20927)
- Maintenance: mark t2864 complete (pr:#20924 completed:2026-04-25) [skip ci]
- pre-write bash function complexity advisory hook (#20924)
- Maintenance: add t2865 worktree-conflict recovery + blocked-by t2863 on t2862 (#20923)
- Maintenance: sync ref:GH#20919 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20917 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#20914 to TODO.md [skip ci]
- Maintenance: mark t2841 complete (pr:#20907 completed:2026-04-25) [skip ci]
- Maintenance: sync ref:GH#20912 to TODO.md [skip ci]
- Maintenance: mark t2835 complete (pr:#20887 completed:2026-04-25) [skip ci]

### Fixed

- init _b_nums to prevent unbound-variable abort (#20907)

## [3.11.3] - 2026-04-25

### Changed

- Maintenance: mark t2842 complete (pr:#20898 completed:2026-04-25) [skip ci]
- add manual single-issue dispatch CLI (#20887)
- full-loop-helper: run project validators before push (close worker-CI-failure gap) (#20898)
- Maintenance: sync ref:GH#20910 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20909 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20908 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20906 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20905 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20904 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20903 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20902 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20901 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20900 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20899 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20897 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20896 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20895 to TODO.md [skip ci]
- Maintenance: mark t2838 complete (pr:#20890 completed:2026-04-25) [skip ci]
- periodic parent-task sub-issue backfill + --parent-issue flag (#20890)
- Maintenance: sync ref:GH#20894 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20893 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20892 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20889 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20888 to TODO.md [skip ci]
- Maintenance: mark t2834 complete (pr:#20883 completed:2026-04-25) [skip ci]
- add reusable LOC badge workflow + canonical README badge template (#20883)
- Maintenance: mark t2829 complete (pr:#20886 completed:2026-04-25) [skip ci]
- enforce age check in pulse is_running short-circuit (#20886)
- Maintenance: update simplification state registry

## [3.11.2] - 2026-04-25

### Changed

- Maintenance: sync ref:GH#20885 to TODO.md [skip ci]
- Maintenance: mark t2832 complete (pr:#20877 completed:2026-04-25) [skip ci]
- union (graph, body, prose) child sources for parent close
- Maintenance: sync ref:GH#20882 to TODO.md [skip ci]
- fix _parse_phases_section over-count of ### subsections
- fix(orphan-recovery) SC2215 broken line continuation silently dropped PR creation args (#20878)
- Maintenance: sync ref:GH#20879 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.11.1] - 2026-04-25

### Added

- dispatch-path default to #parent + no-auto-dispatch for interactive implementation (t2821) (#20854)
- add pre-dispatch self-hosting detector for dispatch-path tasks (t2819) (#20844)

### Changed

- Maintenance: sync ref:GH#20870 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20868 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20867 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20866 to TODO.md [skip ci]
- validate PR title prefix against canonical issue mapping in _compose_pr_title (#20862)
- Maintenance: mark t2821 complete (pr:#20854 completed:2026-04-25) [skip ci]
- scope self-hosting scan to implementation sections; paginate idempotency check (#20861)
- write no-changes report to --output-md when no .sh/.py files changed (#20860)
- Maintenance: mark t2820 complete (pr:#20855 completed:2026-04-25) [skip ci]
- pulse: extend no_work reclassification to worker_failed using Phase 3 log-tail data (#20855)
- Maintenance: mark t2827 complete (pr:#20848 completed:2026-04-25) [skip ci]
- diff-scoped scan in complexity-regression-helper.sh to fix 60s pre-push timeout (#20848)
- fix no_worker_process root cause + add regression test (#20849)
- Maintenance: mark t2819 complete (pr:#20844 completed:2026-04-25) [skip ci]
- Maintenance: mark t2825 complete (pr:#20837 completed:2026-04-25) [skip ci]
- idempotent task-ID prefix in commit-and-pr (#20837)
- Maintenance: mark t2823 complete (pr:#20839 completed:2026-04-25) [skip ci]
- auto-emit blocked-by from predecessor references in claim-task-id.sh (#20839)
- Maintenance: mark t2826 complete (pr:#20841 completed:2026-04-25) [skip ci]
- retarget test-label-invariants WORKFLOW_FILE to issue-sync-reusable.yml (#20841)
- Documentation: GH-20835 Phase 1 diagnostic findings — complexity guard 98s timeout identified (#20843)
- Maintenance: sync ref:GH#20842 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20840 to TODO.md [skip ci]

### Fixed

- case-insensitive extraction + normalisation in _detect_predecessor_refs (#20863)

## [3.11.0] - 2026-04-25

### Added

- extract pulse-wrapper config block into pulse-wrapper-config.sh (GH#20781) (#20786)
- migrate 12 style archetypes to DESIGN.md spec v0.1.0 format (#20783)
- upstream-watch files GitHub issues on detected updates (t2810) (#20784)
- rebase MERGEABLE PRs with CI failures before routing to fix-worker (t2805) (#20752)

### Changed

- add parent-task close gate to bash-helper _do_close path (#20838)
- Maintenance: mark t2816 complete (pr:#20814 completed:2026-04-25) [skip ci]
- Maintenance: mark t2815 complete (pr:#20815 completed:2026-04-25) [skip ci]
- Maintenance: mark t2818 complete (pr:#20833 completed:2026-04-25) [skip ci]
- add /setup-git slash command + per-repo setup debt aggregator (Phase 1) (#20814)
- prevent cascade tier escalation on infra failures (#20815)
- wire fingerprint dedup into framework-routing-helper, normalize body before hashing (#20824)
- fix(lifecycle): detect worker_branch_orphan — classify pushed-branch-without-PR and auto-recover (#20833)
- Maintenance: sync ref:GH#20836 to TODO.md [skip ci]
- fix(issue-triage-gate): remove title-prefix bypass that lets external contributors evade needs-maintainer-review (#20832)
- Maintenance: sync ref:GH#20834 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20825 to TODO.md [skip ci]
- Maintenance: mark t2817 complete (pr:#20823 completed:2026-04-25) [skip ci]
- extend NOOP_RE to catch Gemini mid-sentence LGTM + zero-findings gate (#20823)
- Maintenance: sync ref:GH#20819 to TODO.md [skip ci]
- Maintenance: mark t2799 complete (pr:#20817 completed:2026-04-25) [skip ci]
- Maintenance: sync ref:GH#20818 to TODO.md [skip ci]
- split RATE_LIMIT_PATTERNS from NON_REVIEW_PATTERNS in review-bot-gate-helper (#20817)
- Maintenance: sync ref:GH#20812 to TODO.md [skip ci]
- align Complexity Impact thresholds — warning at 80-100 lines, mandatory refactor at >100 (#20805)
- simplify jq abs calculation and remove 2>/dev/null in co-temporality guard (#20806)
- fix `_usage` off-by-one and hoist `_reusable_escaped` out of per-repo loop (#20809)
- robustify release_interactive_claim_on_merge regex and add pre-guard (#20810)
- Refactor: consolidate dual gh pr view calls into single call in _attempt_pr_ci_rebase_retry (GH#20793) (#20799)
- Maintenance: mark t2808 complete (pr:#20783 completed:2026-04-24) [skip ci]
- Maintenance: mark t2810 complete (pr:#20784 completed:2026-04-24) [skip ci]
- add log_warning alias to shared-constants.sh (#20779)
- Maintenance: mark t2813 complete (pr:#20778 completed:2026-04-24) [skip ci]
- remove deprecated is_rate_limit_comment alias (#20776)
- Maintenance: mark t2812 complete (pr:#20770 completed:2026-04-24) [skip ci]
- fix stale feature-flag comment in shared-phase-filing.sh header (#20771)
- Maintenance: mark t2806 complete (pr:#20772 completed:2026-04-24) [skip ci]
- detect SYNC_PAT need under rulesets-based branch protection (#20772)
- Maintenance: mark t2786 complete (pr:#20731 completed:2026-04-24) [skip ci]
- Maintenance: mark t2803 complete (pr:#20762 completed:2026-04-24) [skip ci]
- Maintenance: mark t2804 complete (pr:#20767 completed:2026-04-24) [skip ci]
- add declared-vs-filed guard to _try_close_parent_tracker (#20731)
- add Complexity Impact brief section to prevent function-complexity gate surprises (#20762)
- Maintenance: decompose t2804 parent-task into 4 child phases (t2812-t2815) (#20767)
- Maintenance: mark t2805 complete (pr:#20752 completed:2026-04-24) [skip ci]
- Maintenance: mark t2811 complete (pr:#20760 completed:2026-04-24) [skip ci]
- release interactive claim on Ref/For planning PR merges (#20760)
- Maintenance: mark t2798 complete (pr:#20759 completed:2026-04-24) [skip ci]
- t2798: add status:available default workflow for bypass-path issue creation (#20759)
- Maintenance: sync ref:GH#20757 to TODO.md [skip ci]

### Fixed

- closing-keyword-only status:done — word-boundary regex + For/Ref veto guard (#20831)
- quote repo_slug in log_error and extract slug helper (GH#20796) (#20802)
- expand heredoc tag regex and gh write boundary anchors (GH#20798) (#20804)
- restore blank line before '### Files' header in conflict feedback (#20803)
- sanitize YAML description field and portable mktemp in prompt-guard sub-libraries (#20800)
- remove mode| from evil-twin YAML pattern to fix dark/light mode false positive (#20777)
- invert NMR check order and add co-temporality guard to prevent scanner-label ever-NMR trap (GH#20758) (#20761)

## [3.10.3] - 2026-04-24

### Changed

- Maintenance: mark t2807 complete (pr:#20749 completed:2026-04-24) [skip ci]
- align design-md agent with google-labs DESIGN.md spec v0.1.0 (#20749)
- refresh t1305 plan status — #14740 closed-stale, PR #14741 sole live ref (#20754)
- Maintenance: sync ref:GH#20755 to TODO.md [skip ci]
- migrate review-bot-gate.yml to reusable-workflow pattern (#20748)
- Maintenance: sync ref:GH#20753 to TODO.md [skip ci]
- Maintenance: mark t2802 complete (pr:#20742 completed:2026-04-24) [skip ci]
- explicit origin/`<default>` base for new worktrees + scope-leak detection in conflict-feedback (#20742)
- Maintenance: sync ref:GH#20750 to TODO.md [skip ci]
- Refactor: split prompt-guard-helper.sh into focused sub-libraries (#20746)
- Maintenance: sync ref:GH#20747 to TODO.md [skip ci]
- Maintenance: mark t2797 complete (pr:#20733 completed:2026-04-24) [skip ci]
- add backfill-status-available.sh for pre-t2789 status label heal (#20733)
- Maintenance: sync ref:GH#20734 to TODO.md [skip ci]
- Maintenance: mark t2800 complete (pr:#20744 completed:2026-04-24) [skip ci]
- claim-task-id: pre-flight label validation with exit 3 before counter advance (#20744)
- Maintenance: sync ref:GH#20743 to TODO.md [skip ci]
- Maintenance: mark t2788 complete (pr:#20736 completed:2026-04-24) [skip ci]
- Maintenance: mark t2801 complete (pr:#20739 completed:2026-04-24) [skip ci]
- extend _parse_phases_section for bold-heading form (Phase 1 of #20559) (#20736)
- Maintenance: sync ref:GH#20740 to TODO.md [skip ci]
- tighten isGhWriteCommand to eliminate heredoc/quoted-arg false positives (#20739)
- Maintenance: sync ref:GH#20738 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20737 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20735 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20734 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t2796 complete (pr:#20726 completed:2026-04-24) [skip ci]
- Maintenance: sync ref:GH#20732 to TODO.md [skip ci]
- classify zero-output worker exit as worker_noop to trigger cascade (#20726)
- Maintenance: sync ref:GH#20730 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20728 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t2789 complete (pr:#20720 completed:2026-04-24) [skip ci]
- apply status:available by default in claim-task-id.sh (#20720)
- Maintenance: mark t2762 complete (pr:#20719 completed:2026-04-24) [skip ci]
- sweep all grep -c counter-stacking violations to zero (#20719)
- Maintenance: sync ref:GH#20721 to TODO.md [skip ci]
- Maintenance: mark t2776 complete (pr:#20711 completed:2026-04-24) [skip ci]
- consolidate reconcile sub-stages into single-pass iterator (Phase 4 of #20622) (#20711)

### Fixed

- address gemini review feedback for check-workflows-helper.sh (#20724)
- use Bash parameter expansion and proper error handling in phase extractor (#20725)

## [3.10.2] - 2026-04-24

### Added

- per-issue rate_limit backoff gate in dispatch engine (#20691)

### Changed

- Maintenance: sync ref:GH#20717 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20715 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20714 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20713 to TODO.md [skip ci]
- Maintenance: mark t2787 complete (pr:#20712 completed:2026-04-24) [skip ci]
- flip AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE default to 1 + docs sweep (#20712)
- Maintenance: mark t2780 complete (pr:#20710 completed:2026-04-24) [skip ci]
- fix sync/check-workflows for non-main default branches (#20710)
- Maintenance: sync ref:GH#20660 to TODO.md [skip ci]
- decompose parent-task #20559 into 3 phase children (#20706)
- Maintenance: mark t2775 complete (pr:#20709 completed:2026-04-24) [skip ci]
- pulse: per-repo pulse_interval throttle for contributor-role repos (#20709)
- Maintenance: sync ref:GH#20704 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20703 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t2782 complete (pr:#20701 completed:2026-04-24) [skip ci]
- cap watchdog_stall_continue duration and count per session (#20701)
- Maintenance: update simplification state registry
- split worker-watchdog.sh into 5 focused sub-libraries (#20696)
- Maintenance: update simplification state registry
- fix sed escaping, checkout -B idempotency, and commit guard in sync-workflows-helper.sh (#20695)
- Maintenance: mark t2783 complete (pr:#20693 completed:2026-04-24) [skip ci]
- pulse: post remediation comment when maintainer removes NMR label without crypto approval (#20693)
- Maintenance: mark t2770 complete (pr:#20690 completed:2026-04-24) [skip ci]
- Maintenance: mark t2781 complete (pr:#20691 completed:2026-04-24) [skip ci]
- pulse: cross-issue no_work rate circuit breaker (#20690)
- Maintenance: mark t2772 complete (pr:#20692 completed:2026-04-24) [skip ci]
- route pulse-*.sh gh reads through REST-fallback wrappers (#20692)
- Maintenance: mark t2784 complete (pr:#20689 completed:2026-04-24) [skip ci]
- Maintenance: update simplification state registry

### Fixed

- address Gemini review feedback on pulse-issue-reconcile.sh (GH#20675) (#20694)
- upstream-watch cloudron-packaging-community URL (root→WanderingMonster) (#20689)
- add --paginate to gh api comments call in no_work circuit breaker (#20687)

## [3.10.1] - 2026-04-24

### Changed

- Maintenance: sync ref:GH#20682 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20681 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20680 to TODO.md [skip ci]
- Maintenance: mark t2773 complete (pr:#20667 completed:2026-04-24) [skip ci]
- route reconcile sub-stages through pulse-prefetch-cache (Phase 2 of #20622) (#20667)
- Maintenance: sync ref:GH#20674 to TODO.md [skip ci]
- Maintenance: update simplification state registry

## [3.10.0] - 2026-04-24

### Changed

- Maintenance: mark t2779 complete (pr:#20673 completed:2026-04-24) [skip ci]
- aidevops sync-workflows — opt-in resync (Phase 2) (#20673)
- Maintenance: mark t2771 complete (pr:#20668 completed:2026-04-24) [skip ci]
- add deterministic phase-extractor for well-formed parent-task bodies (#20668)
- Maintenance: mark t2769 complete (pr:#20669 completed:2026-04-24) [skip ci]
- per-issue no_work circuit breaker — NMR after N consecutive failures (#20669)
- Maintenance: mark t2778 complete (pr:#20666 completed:2026-04-24) [skip ci]
- aidevops check-workflows — drift detector (Phase 1) (#20666)
- Maintenance: update simplification state registry

## [3.9.0] - 2026-04-24

### Added

- decompose _dlw_nohup_launch into focused helpers (GH#20617) (#20619)

### Changed

- Maintenance: mark t2777 complete (pr:#20664 completed:2026-04-24) [skip ci]
- refactor framework workflows to reusable-workflow pattern (Phase 3) (#20664)
- Documentation: file GH#20633 decomposition brief (parent #20622, phases 2-4 filed) (#20663)
- Maintenance: mark t2768 complete (pr:#20659 completed:2026-04-24) [skip ci]
- pulse: consolidate circuit breaker threshold into single conf file (#20659)
- Maintenance: sync ref:GH#20661 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20660 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20658 to TODO.md [skip ci]
- align Linux/cron interval label with launchd modulo-60 logic (#20654)
- fix phase parsing — description strip order and child_ref line-end anchor (#20653)
- harden awk if-pattern in extract_block test helper (#20650)
- fix _state_json unbound variable in enrich single-task path (#20646)
- Maintenance: mark t2767 complete (pr:#20643 completed:2026-04-23) [skip ci]
- Maintenance: file 5 pulse concurrency backlog tasks (t2768-t2772) (#20644)
- Maintenance: sync ref:GH#20642 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20641 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20640 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20639 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20638 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20634 to TODO.md [skip ci]
- Maintenance: mark t2763 complete (pr:#20621 completed:2026-04-23) [skip ci]
- Maintenance: update simplification state registry
- Refactor: decompose _dirty_pr_action_rebase into focused helpers (#20620)
- Maintenance: update simplification state registry

### Fixed

- use explicit empty-string guards for PGID pipeline fallbacks (#20657)
- restore stderr suppression and clear node-ID cache per repo (#20655)
- harden _handle_stale_llm_lock — portability, PID reuse guard, consistency (GH#20626) (#20651)
- parameterize fallback global_config_path in generate-runtime-config (#20652)
- add tier:standard to base label_list for NMR-path issues (#20647)
- commit-and-pr partial-success recovery t2767 (#20643)
- broaden counter-stack regex, use process substitution, harden safe_grep_count (#20645)
- invert stat probe order to GNU-first for Linux compat (GH#20615) (#20635)

## [3.8.95] - 2026-04-23

### Added

- add 'labeled' trigger to maintainer-gate.yml pull_request_target (#20502)
- add sequential phase auto-filing for parent-task issues (t2740) (#20492)

### Changed

- Maintenance: sync ref:GH#20556 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20554 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20553 to TODO.md [skip ci]
- auto-decomposer zero-delay thresholds + 1-day re-file interval (#20551)
- Maintenance: update simplification state registry
- migrate review-bot-gate CI to delegate to helper (t2139 settlement fix) (#20547)
- fix local variable style in rest-fallback (separate decl from assignment, hoist _tok) (#20545)
- fix pulse-batch-prefetch GraphQL exhaustion detection and add REST fallback (#20544)
- exclude review-bot logins from _count_non_nudge_comments (#20543)
- Maintenance: update simplification state registry
- Maintenance: mark t2748 complete (pr:#20533 completed:2026-04-22) [skip ci]
- fix(scanner): emit auto-dispatch + tier:standard on review-followup issues (#20533)
- fix dup-todo guard regex for indented/hierarchical IDs + rename bypass var (#20529)
- fix node-ID null guard, parent-process cache init, and rest-fallback optional arg (#20536)
- complete POSIX regex replacement doc in t2742 TODO entry (#20539)
- guard inner shift in _gh_auto_link_sub_issue arg parser against $#=0 (#20540)
- fix shared-phase-filing: description brackets, `child_ref` tail-1, dedup regex anchor, `_parent_json` guard (#20531)
- Maintenance: sync ref:GH#20530 to TODO.md [skip ci]
- add aidevops review-gate CLI for configuring rate_limit_behavior (#20527)
- harden standalone-source tests — LC_ALL=C, safer path arg, declare -f (#20528)
- Maintenance: mark t2746 complete (pr:#20525 completed:2026-04-22) [skip ci]
- preserve worker assignee on merged linked PRs for audit trail (#20525)
- Maintenance: mark t2741 complete (pr:#20526 completed:2026-04-22) [skip ci]
- add aidevops parent-status CLI helper for decomposition inspection (#20526)
- fix string-literal ratchet false positive on adjacent quoted shell args (#20522)
- Refactor: split cmd_backfill_sub_issues into focused helpers (GH#20497) (#20519)
- protect contributor PRs from auto-close on merge conflicts (#20521)
- Maintenance: sync ref:GH#20520 to TODO.md [skip ci]
- add actionlint pre-commit check for .github/workflows/*.yml (#20506)
- reduce auto_file_next_phase complexity by extracting 3 helper functions (#20503)
- Maintenance: update simplification state registry
- suppress fatal: ambiguous argument origin/main via default-branch detection (#20500)
- add standalone-source regression test for shared-gh-wrappers.sh (#20498)
- Maintenance: mark t2745 complete (pr:#20499 completed:2026-04-22) [skip ci]
- add pre-push guard to catch duplicate TODO entries from issue-sync orphan seed (#20499)
- Maintenance: update simplification state registry
- Maintenance: mark t2740 complete (pr:#20492 completed:2026-04-22) [skip ci]
- Maintenance: mark t2743 complete (pr:#20490 completed:2026-04-22) [skip ci]
- fix shared-gh-wrappers REST fallback for zsh compat (drops labels+assignees) (#20490)
- Maintenance: mark t2739 complete (pr:#20491 completed:2026-04-22) [skip ci]
- extend REST fallback to sub-issue backfill node-ID resolution (Gap B) (#20491)
- Maintenance: update simplification state registry
- Maintenance: mark t2744 complete (pr:#20483 completed:2026-04-22) [skip ci]
- raise GraphQL throttle defaults and reduce pulse/stats pressure (#20483)
- Maintenance: sync ref:GH#20484 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20482 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20480 to TODO.md [skip ci]
- Maintenance: mark t2738 complete (pr:#20474 completed:2026-04-22) [skip ci]
- extend _gh_auto_link_sub_issue to detect Parent: line at create-time (#20474)
- Maintenance: mark t2742 complete (pr:#20479 completed:2026-04-22) [skip ci]
- brief + TODO entry for string-literal ratchet regex false-positive fix (#20479)
- Maintenance: sync ref:GH#20477 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20476 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20475 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20473 to TODO.md [skip ci]
- Maintenance: mark t2722 complete (pr:#20415 completed:2026-04-22) [skip ci]
- Phase 1 inventory of auto-dispatch references (#20415)

### Fixed

- export DISPATCH_REPO_SLUG before EXIT trap in _cmd_run_prepare (#20546)
- accurate interval label for non-multiples of 60 in launchd setup (#20537)

## [3.8.94] - 2026-04-22

### Added

- respect hold-for-review label in dirty-pr-sweep close decisions (#20462)
- SonarCloud S1481/S1066/S100 false-positive inventory and classification (#20460)

### Changed

- file parent task for multi-runtime version freshness in greeting (#20472)
- Maintenance: sync ref:GH#20471 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t2736 complete (pr:#20470 completed:2026-04-22) [skip ci]
- trim OpenCode first-response greeting to concise one-line (#20470)
- Maintenance: sync ref:GH#20469 to TODO.md [skip ci]
- extend rebase age window for planning-only conflicts in dirty-pr-sweep (#20468)
- extend dirty-pr-sweep close window to 14d for origin:interactive referenced PRs (#20465)
- widen _dps_consider_rebase conflict allowlist to match planning allowlist
- Maintenance: mark t2734 complete (pr:#20461 completed:2026-04-22) [skip ci]
- add SonarCloud exemption inventory (docs/sonar-exemptions.md) (#20461)
- Maintenance: mark t2732 complete (pr:#20460 completed:2026-04-22) [skip ci]
- Maintenance: mark t2733 complete (pr:#20459 completed:2026-04-22) [skip ci]
- t2733: add SonarCloud S1481/S1066/S100 config-level rule exclusions (#20459)
- decompose parent-task #20401 into SonarCloud rule-tuning children (#20456)
- Maintenance: sync ref:GH#20455 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20454 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20453 to TODO.md [skip ci]
- fix misleading coverage matrix comment in test-issue-sync-pull-seeds-orphans.sh (#20451)
- Maintenance: mark t2729 complete (pr:#20452 completed:2026-04-22) [skip ci]
- fire greeting update-check async so session.created handler returns immediately (#20452)
- remove 5 redundant session-rename tool schema leaks (#20435)
- Maintenance: update simplification state registry
- Maintenance: mark t2731 complete (pr:#20447 completed:2026-04-22) [skip ci]
- unfilter runtime-identity line from opencode toast (#20447)
- Maintenance: sync ref:GH#20446 to TODO.md [skip ci]
- Maintenance: mark t2730 complete (pr:#20438 completed:2026-04-22) [skip ci]
- restore runtime-identity line in generated opencode AGENTS.md (#20438)
- Maintenance: sync ref:GH#20437 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#20436 to TODO.md [skip ci]
- Maintenance: mark t2728 complete (pr:#20434 completed:2026-04-22) [skip ci]
- toast UX polish — strip runtime-identity, add aidevops contributions subcommand, backtick commands (#20434)

## [3.8.93] - 2026-04-22

### Added

- split compare-models-helper.sh into focused sub-libraries (#20416)

### Changed

- Maintenance: sync ref:GH#20433 to TODO.md [skip ci]
- Maintenance: mark t2726 complete (pr:#20430 completed:2026-04-22) [skip ci]
- compress build.txt and AGENTS.md via progressive disclosure (#20430)
- Maintenance: mark t2727 complete (pr:#20432 completed:2026-04-22) [skip ci]
- consolidate greeting toasts into single emit (#20432)
- Maintenance: sync ref:GH#20431 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: mark t2725 complete (pr:#20424 completed:2026-04-22) [skip ci]
- fix toast greeting update-check timeout (5s -> 15s) (#20424)
- Maintenance: sync ref:GH#20429 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20423 to TODO.md [skip ci]
- Maintenance: mark t2713 complete (pr:#20422 completed:2026-04-22) [skip ci]
- large-file gate exemption for surgical briefs with line ranges (#20422)
- Maintenance: mark t2720 complete (pr:#20400 completed:2026-04-22) [skip ci]
- Maintenance: mark t2724 complete (pr:#20420 completed:2026-04-22) [skip ci]
- route session-start framework status to TUI toasts (#20420)
- reduce cmd_pr() complexity in pulse-diagnose-helper.sh (#20421)
- split auto-update-helper.sh into orchestrator + freshness sub-library (#20407)
- Refactor: split document-creation-helper.sh into 3 focused modules (#20417)
- Maintenance: sync ref:GH#20412 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20410 to TODO.md [skip ci]
- Maintenance: update simplification state registry

### Fixed

- prefer tNNN over GH#N in auto-derived PR title (t2720) (#20400)

## [3.8.92] - 2026-04-22

### Added

- add pulse-diagnose-helper.sh for PR merge decision correlation (#20397)
- add pulse-level GraphQL rate-limit circuit breaker (t2690) (#20349)

### Changed

- fix third-party billing detection by redistributing system prompt (#20406)
- Maintenance: mark t2706 complete (pr:#20342 completed:2026-04-21) [skip ci]
- redeploy on .deployed-sha drift, not just VERSION/sentinel (#20342)
- Maintenance: sync ref:GH#20402 to TODO.md [skip ci]
- decompose parent #20303 into 2 children (audit + fix) (#20394)
- Maintenance: mark t2709 complete (pr:#20396 completed:2026-04-21) [skip ci]
- fix REST-fallback source path resolution for zsh (use _SC_SELF) (#20396)
- Maintenance: sync ref:GH#20395 to TODO.md [skip ci]
- Maintenance: add TODO entries for t2718 (audit) and t2719 (fix) — children of #20303
- Maintenance: update simplification state registry
- Maintenance: mark t2715 complete (pr:#20374 completed:2026-04-21) [skip ci]
- retire stale t2218 gap notes and close orphan TODO entry (#20374)
- simplify AIDEVOPS_SESSION_ORIGIN assignment in health dashboard (#20381)
- fix _worktree_resolve_abs_path double-slash and pwd vs pwd -P inconsistency (#20383)
- Maintenance: mark t2712 complete (pr:#20389 completed:2026-04-21) [skip ci]
- rename `_DIRTY_ACTION_ESCALATE` to `_DIRTY_ACTION_NOTIFY` in pulse-dirty-pr-sweep.sh (#20389)
- replace misleading 'high/critical' aggregate with per-severity inline summary (BLOCKER · CRITICAL · MAJOR · MINOR · INFO) (#20387)
- URL-encode labels and assignee in _rest_issue_list query params (#20386)
- Maintenance: sync ref:GH#20384 to TODO.md [skip ci]
- use AIDEVOPS_FRAMEWORK_REPO env var and defensive arithmetic in staleness check (#20378)
- Maintenance: sync ref:GH#20376 to TODO.md [skip ci]
- Maintenance: mark t2708 complete (pr:#20356 completed:2026-04-21) [skip ci]
- narrow pulse-dirty-pr-sweep origin-interactive rule to true orphans (#20356)
- Maintenance: sync ref:GH#20373 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20372 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20371 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20370 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20368 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20361 to TODO.md [skip ci]
- Maintenance: sync ref:GH#20357 to TODO.md [skip ci]
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#20355 to TODO.md [skip ci]
- Maintenance: mark t2707 complete (pr:#20352 completed:2026-04-21) [skip ci]
- extend sig-footer enforcement to gh api POST/PATCH on issue/comment/PR endpoints (#20352)
- Maintenance: update simplification state registry
- Maintenance: sync ref:GH#20327 to TODO.md [skip ci]
- seed TODO.md entries for open orphan GitHub issues in pull (#20354)
- auto-detect --head/--base in _gh_pr_create_rest REST fallback (#20353)
- Maintenance: update simplification state registry
- fix prompt-guard staleness check to use deploy stamp mtime (#20351)
- Maintenance: update simplification state registry
- fix origin:worker stripped from health issues created by collaborator runners (#20346)
- add body-hash fingerprint dedup to /log-issue-aidevops (#20345)
- disable r912 dashboard routine (#20344)
- Maintenance: mark t2700 complete (pr:#20334 completed:2026-04-21) [skip ci]
- redirect broken routine run: fields to aidevops CLI via bin/ wrapper shims (#20334)
- block worktree creation at paths nested inside repo (#20336)
- extend REST fallback to gh issue view/list read paths (#20332)
- brief orphan TODO seeding, seed missing t2696 entry (#20329)
- bump pulse-wrapper canary test timeout from 30s to 60s (#20330)
- Maintenance: mark t2686 complete (pr:#20304 completed:2026-04-21) [skip ci]
- broaden quality-debt trust bar + extend NMR sig detector (#20304)
- Maintenance: mark t2697 complete (pr:#20328 completed:2026-04-21) [skip ci]
- auto-discover plugin .mjs files in re-export regression test (#20328)
- Maintenance: mark t2687 complete (pr:#20308 completed:2026-04-21) [skip ci]
- fix health-dashboard dedup under GraphQL rate-limit pressure (#20308)

### Fixed

- replace local -n namerefs with module-globals in setup/_tools.sh for bash 3.2/zsh compat (t2719) (#20403)
- remove jq stderr suppression and use // "" fallback in circuit breaker (#20380)
- address gemini review feedback on log-issue fingerprint dedup (#20382)
- PATH security + array dispatch for run: fields with args (#20390)
- remove redundant stderr redirect and extract helper function (#20385)
- extend gh shim api endpoint detection and field flag handling (#20379)
- address review-followup items from PR #20354 (#20377)
- strip persistent label before dedup close to prevent issue-sync reopen (#20333)
- drop unsupported headRefName from gh search prs (#20323)

## [3.8.91] - 2026-04-21

### Changed

- Maintenance: mark t2693 complete (pr:#20320)
- Maintenance: update simplification state registry
- fix re-export-only breaking local binding in plugin modules (#20320)

## [3.8.90] - 2026-04-21

### Changed

- Maintenance: mark t2692 complete (pr:#20318 completed:2026-04-21) [skip ci]
- scrub private repo references from aidevops codebase (#20318)
- Maintenance: update simplification state registry

## [3.8.89] - 2026-04-21

### Changed

- Maintenance: mark t2685 complete (pr:#20307 completed:2026-04-21) [skip ci]
- harden gh signature-footer enforcement (PATH shim + plugin hook block) (#20307)
- Maintenance: mark t2688 complete (pr:#20302 completed:2026-04-21) [skip ci]
- replace `local -n` namerefs with module-level globals for zsh/bash-3.2 compat (#20302)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- split aidevops.sh into 3 sub-libraries to get below 2000-line gate (#20296)
- extend REST fallback to gh_create_pr (GH#20290) (#20295)
- add Slack token allowlist to secretlintrc for test fixtures (#20293)

### Fixed

- allow t-ID prose references when claimed in repo history (GH#20291) (#20294)

## [3.8.88] - 2026-04-21

### Added

- revert t2449 false-completion + add planning-pr keyword CI guard (#20238)

### Changed

- auto-restart pulse on aidevops update and setup.sh (#20289)
- Maintenance: update simplification state registry
- Maintenance: mark t2570 complete (pr:#20285 completed:2026-04-21) [skip ci]
- add empty-compare-scanner.sh to detect derived-var comparison foot-gun (#20285)
- Maintenance: update simplification state registry
- Maintenance: mark t2449 complete (pr:#20283 completed:2026-04-21) [skip ci]
- symmetric auto-merge for maintainer-briefed origin:worker PRs (#20283)
- Maintenance: update simplification state registry
- Maintenance: mark t2564 complete (pr:#20279 completed:2026-04-21) [skip ci]
- docs(opencode): document project_id drift and /sessions session visibility recovery (#20279)
- correct Files Scope heading level to ### in brief template (#20280)
- update test-pulse-parent-nudge.sh tests 3 & 4 to match current gh api patterns (#20282)
- reduce cmd_install complexity by extracting arg-parse and hook-reject helpers (#20277)
- fix cleanup and fail-closed assertion in test-scope-guard-pre-push.sh (#20270)
- reformat daily scan stages to multi-line style in _run_preflight_stages (#20271)
- export TMP and INFO_LOG vars alongside stub functions in test-override-flags.sh (#20276)
- remove 2>/dev/null from gh api idempotency check in issue-sync-lib.sh (#20275)
- fix _decompose_issue_exists to use --paginate and jq --arg (#20274)
- fix ambiguous Muvera storage comparison language in vector-search.md (#20272)
- Documentation: condense Files Scope field entry and convert Worker-ready heuristic to list item in AGENTS.md (#20269)
- add mkdir-based local mutex around claim-task-id CAS loop (#20262)
- harden collision guard with branch-claim detection (Phase 1 of GH#20001)
- add transcript-side credential scrub (t2458 Layer 4) (#20266)
- Maintenance: update simplification state registry
- tighten auto-decomposer gating: per-parent interval + 6h fresh-parent threshold (#20264)
- Maintenance: mark t2578 complete (pr:#20263 completed:2026-04-21) [skip ci]
- fix release_instance_lock double-release removing new owner's lock (#20263)
- remove unsupported reviewDecision field from gh search prs calls (#20261)
- fix privacy-guard remote name hardcoding and HEAD fallback bypass (#20256)
- add structured audit log for CAS claims (#20257)
- Maintenance: sync t2576 from pulse + add t2577, t2578 follow-up entries
- Maintenance: update simplification state registry
- add REST fallback for GraphQL-exhausted gh issue wrappers (#20255)
- clarify Files Scope requires repository-root-relative paths with traversal risk warning (#20251)
- fix _compute_baseline — separate local, add HEAD fallback, propagate exit code (#20253)
- Maintenance: update simplification state registry
- fix gh api --slurp --jq anti-pattern causing duplicate parent-decomposition nudge comments (#20249)
- add TODO entry for opencode project_id drift docs (#20232)
- isolate CAS push/fetch stdout from pre-push hook narration (#20248)
- Maintenance: update simplification state registry
- Maintenance: file t2559 follow-ups — empty-compare scanner (t2570) + dated cleanup (t2571) (#20245)
- split claim-task-id.sh into counter and issue sub-libraries (#20247)
- Maintenance: mark t2458 complete (pr:#20210 completed:2026-04-21) [skip ci]
- prevent credential-bearing URLs in helper output (#20210)
- Maintenance: update simplification state registry

### Fixed

- fail-closed when brief exists but lacks Files Scope section (#20252)
- dispatch safety bypass + nudge loop on parent-task issues (3 factors) (#20246)

## [3.8.87] - 2026-04-21

### Changed

- Maintenance: mark t2660 complete (pr:#20218 completed:2026-04-21) [skip ci]
- route operational narration to stderr (#20218)
- fix(claim-task-id): append TODO entry after verified issue creation to prevent orphans (#20213)
- file narration-hygiene task (#20214)
- Maintenance: mark t2559 complete (pr:#20209 completed:2026-04-21) [skip ci]
- harden worktree cleanup against empty main_worktree_path (#20209)
- integrate scope guard into install-pre-push-guards.sh (#20199)
- Maintenance: mark t2450 complete (pr:#20200 completed:2026-04-21) [skip ci]
- gate labelless-backfill on authorAssociation (#20200)
- Maintenance: update simplification state registry

### Fixed

- review followup GH#20176 — pagination + word-boundary anchors (#20198)

## [3.8.86] - 2026-04-21

### Changed

- Maintenance: mark t2451 complete (pr:#20202 completed:2026-04-20) [skip ci]
- close trust-gate loop + preserve PR assignee on CLAIM_RELEASED (#20202)
- Maintenance: update simplification state registry
- gh-audit-log-helper.sh + wrapper integration + anomaly scanner (v2) (#20193)

### Fixed

- use git -c flags for http timeouts instead of ineffective env vars (#20196)
- use ref local SHA and dynamic default branch in privacy guard; expose git push stderr (#20189)

## [3.8.84] - 2026-04-20

### Changed

- decompose setup_test_env into per-fixture helpers (#20087)
- restore TODO entry to backlog + strip last rolling-4-week ref (#20085)
- fix(upgrade-planning): preserve tasks across all 6 sections (#20083)
- brief — #parent tag not synchronously mapped to parent-task label at issue creation (#20082)
- drop auto-close-as-wontfix from deferred trigger (GH#20072) (#20080)

## [3.8.83] - 2026-04-20

### Added

- add AIDEVOPS_OPUS_47_CONTEXT env var for opus-4.7 context override (t2435) (#20079)

### Changed

- Maintenance: sync VERSION to v3.8.82 tag (recover partial-release state)
- Maintenance: update simplification state registry
- Maintenance: mark t2432 complete (pr:#20075 completed:2026-04-20) [skip ci]
- brief deferred follow-up for recent-commit eligibility check (#20075)
- Maintenance: brief three t2422-spinoff gaps (t2429, t2430, t2431) (#20070)

## [3.8.80] - 2026-04-20

### Added

- cherry-pick-first guidance in conflict-feedback template (t2426) (#20056)
- batch prefetch via org-level gh search to reduce GraphQL consumption (GH#19963) (#20051)

### Changed

- Maintenance: mark t2422 complete (pr:#20054 completed:2026-04-20) [skip ci]
- structured cross-runner dispatch coordination (#20054)
- Maintenance: update simplification state registry
- fix complexity-guard baseline to use origin/HEAD not @{u} (#20052)

## [3.8.79] - 2026-04-20

### Added

- upgrade briefing agent with pre-composition checks and pre-flight validation (t2409) (#20049)
- pulse stage timing + force-reclaim stale mkdir locks (GH#20025) (#20046)
- clear active status labels on CLAIM_RELEASED (t2420) (#20038)
- auto-release interactive claim on PR merge (t2413) (#20031)
- extend _normalize_reassign_self to cover status:available feedback-routed worker issues (#19994)
- parent-side detection for umbrella-style parent-task backfill (GH#19942) (#19981)

### Changed

- add fast-fail gate to 3 cascade-vulnerable workflows (#20006)
- Maintenance: update simplification state registry
- auto-release Phase 1 dead stamps in scan-stale (#20033)
- split shared-constants.sh — extract gh wrappers into shared-gh-wrappers.sh (#20037)
- detect worker-ready issue bodies and skip redundant brief creation (#20040)
- retarget stacked PRs before base-branch merge to prevent auto-close (#20036)
- upgrade log-issue-aidevops agent for worker-ready issue/PR drafting (#20034)
- Maintenance: mark t2229 complete (pr:#20022 completed:2026-04-19) [skip ci]
- add CI workflow cascade-vulnerability linter (#20022)
- Maintenance: mark t2225 complete (pr:#20019 completed:2026-04-19) [skip ci]
- fix(gh_create_issue): skip self-assignment when auto-dispatch label present (#20017)
- fix(task-id-guard): scan PR title for invented t-IDs in check-pr mode (#20009)
- Maintenance: mark t2227 complete (pr:#20000 completed:2026-04-19) [skip ci]
- docs(agents-md): correct t2157 auto-dispatch carve-out paragraph to note claim-task-id.sh gap (#20000)
- fix(approval): source shared-constants.sh for comment wrappers (#20002)
- Maintenance: mark t2398 complete (pr:#19998 completed:2026-04-19) [skip ci]
- feat(deploy): post-release hot-deploy trigger for framework-critical script fixes (#19998)
- Maintenance: mark t2228 complete (pr:#19999 completed:2026-04-19) [skip ci]
- Add task-counter monotonic guard to pre-commit hook (#19999)
- Maintenance: mark t2401 complete (pr:#19993 completed:2026-04-19) [skip ci]
- add version field to DISPATCH_CLAIM body for version-gated filter (#19993)
- Maintenance: mark t2397 complete (pr:#19995 completed:2026-04-19) [skip ci]
- feat(fast-fail): age-out HARD STOP counter to auto-recover permanently-blocked issues (#19995)
- Maintenance: mark t2396 complete (pr:#19994 completed:2026-04-19) [skip ci]
- feat(auto-update): loginctl enable-linger guidance for Linux systemd (#19990)
- tactical override + CLAIM_RELEASED on launch failure (fixes cross-runner dispatch starvation, t2394/t2400) (#19965)
- Maintenance: mark t2395 complete (pr:#19989 completed:2026-04-19) [skip ci]
- fix ${N:-{}} bash expansion bug in pulse-prefetch and 3 helpers (#19986)
- t2350: add pulse-dirty-pr-sweep scanner for stale DIRTY PRs (#19980)
- fix(auto-update): Linux systemd status branch + help/reference doc refresh (#19984)
- Maintenance: mark t2208 complete (pr:#19979 completed:2026-04-19) [skip ci]
- restore Codacy badge (grade: A all categories) (#19979)
- split pulse-prefetch.sh into 3 focused sub-libraries (#19973)
- add pulse canonical-repo fast-forward + stale worktree sweep stage (#19974)

### Fixed

- cmd_status returns exit 0 regardless of drift state (#20020)
- extend assignee-exemption to cover source:* automation-authored issues (#19989)
- fail-closed label fetch in _interactive_pr_trigger_handover (#19972)
- use explicit PID tracking for parallel wait and add COMPLEXITY_HELPER env override (GH#19921) (#19954)
- atomic cache writes + defensive jq in stub-title scanner (#19961)

## [3.8.78] - 2026-04-19

### Added

- auto-append signature footer to all gh issue/pr comment wrappers (t2393) (#19953)

### Changed

- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- qualify shell-specific advice for multi-language scanners (#19945)
- pass self_login to is-assigned, avoid redundant API fetch, use parameter expansion (GH#19922) (#19950)

## [3.8.77] - 2026-04-19

### Changed

- OAuth probe returns healthy without HTTP for opencode auth (#19947)
- Maintenance: update simplification state registry
- fix doc ordering and phrasing from review-followup on PR #19896 (#19931)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- fix(issue-sync): range-syntax PR title guard for TODO auto-complete (#19939)
- apply gemini review suggestions from PR #19907 followup (#19933)
- fix(stats): export AIDEVOPS_HEADLESS in stats-wrapper.sh main() to unblock quality-debt dispatch (#19932)

### Fixed

- harden shellcheckrc parity grep against set -e exit and prefix false positives (#19941)
- address Gemini review feedback on pre-commit-hook.sh ratchet validators (#19935)
- reduce _infer_init_scope I/O — single jq pass + pass is_local_only from caller (#19938)

## [3.8.76] - 2026-04-19

### Changed

- tier:simple body-shape validator (auto-downgrade mis-tiered briefs pre-dispatch) (#19930)
- nudge parent-task issues with zero filed children (#19928)
- fix(nmr): preserve NMR when circuit breaker tripped, prevent #19756 auto-approval loop (#19909)
- fix(worker-lifecycle): skip tier escalation on no_work crashes (#19918)
- Maintenance: mark t2180 complete (pr:#19915 completed:2026-04-19) [skip ci]
- feat(claim-task-id): pre-claim discovery pass (5-function decomposition) (#19915)
- Maintenance: update simplification state registry

## [3.8.75] - 2026-04-19

### Added

- add framework-wide safety invariant for gh issue/pr edit (GH#19857) (#19907)
- add SYNC_PAT detection to aidevops security check (#19892)
- re-measure scanner-cited files before worker dispatch (#19891)

### Changed

- feat(detection): add hourly stub-title issue scanner routine (r006) (#19906)
- t2265: feat(aidevops-init): add init_scope field to scope scaffolding per repo (#19905)
- refactor(pre-commit): ratchet-style validators (block on increase, pass pre-existing) (#19904)
- Maintenance: mark t2371 complete (pr:#19900 completed:2026-04-19) [skip ci]
- feat: add shellcheckrc parity drift detection (#19898)
- perf(complexity-guard): parallelize 3 sequential metric checks to prevent worker push timeouts (#19902)
- feat(scanner-bodies): enrich issue templates with playbook links, precedent cites, and CI override instructions (#19900)
- fix(pulse-merge): harden 5 pre-existing reliability issues in merge conflict + feedback clusters (#19899)
- Maintenance: mark t2370 complete (pr:#19896 completed:2026-04-19) [skip ci]
- feat(workflows): complexity-bump-ok justification validator (#19896)
- Maintenance: mark t2263 complete (pr:#19894 completed:2026-04-19) [skip ci]
- fix(complexity-guard): add file-existence guards to all scanner functions (#19894)
- Maintenance: mark t2367 complete (pr:#19891 completed:2026-04-19) [skip ci]
- document claim scope limitation, add lockdown/unlock subcommands (#19890)
- Maintenance: mark t2261 complete (pr:#19886 completed:2026-04-19) [skip ci]
- Performance: replace serial port scan with batch lsof query in assign_port() (#19886)
- Maintenance: mark t2259 complete (pr:#19885 completed:2026-04-19) [skip ci]
- fix CAS retry exhaustion causing silent +100 offset drift in claim-task-id (#19884)
- add biome-zero regression test for grep -c arithmetic crash (#19882)
- fix(ci): skip TODO.md proof-log for planning-only PRs (#19883)
- Maintenance: mark t2260 complete (pr:#19881 completed:2026-04-19) [skip ci]
- Maintenance: mark t2366 complete (pr:#19878 completed:2026-04-19) [skip ci]
- feat(routines): add r914 daily repo-aidevops-health keeper (#19878)
- Maintenance: mark t2384 complete (pr:#19875 completed:2026-04-19) [skip ci]
- implement 5-layer defense against enrich-path data-loss bug (#19876)
- chore(todo): log brief + TODO entry for pre-commit hook ratcheting (#19875)

### Fixed

- guard enrich path with dispatch-dedup-helper.sh is-assigned before gh issue edit (#19901)
- replace greedy brief-body #NNN scanning with structured ref:GH# lookup (t2260) (#19881)

## [3.8.74] - 2026-04-19

### Changed

- Maintenance: mark t2190 complete (pr:#19871 completed:2026-04-19) [skip ci]
- fix(dispatch): Linux ps command truncation defeats worker detection (#19871)
- Maintenance: mark t2379 complete (pr:#19870 completed:2026-04-19) [skip ci]
- fix(pulse-dispatch): planning PR squash commits falsely marked as implementation (#19870)
- correct opencode slug + clean repeated-literal debt + fix validate_string_literals false-positives (#19867)
- Maintenance: mark t2247 complete (pr:#19868 completed:2026-04-19) [skip ci]
- emit PR comment, audit log, and label on admin-merge fallback (#19868)
- Maintenance: mark t2235 complete (pr:#19865 completed:2026-04-19) [skip ci]
- forbid self-invented task ID suffixes in Traceability rules (#19865)
- Maintenance: mark t2203 complete (pr:#19866 completed:2026-04-19) [skip ci]
- refactor(pulse-merge): extract _route_pr_to_fix_worker helper to deduplicate routing gates (#19866)
- Maintenance: mark t2234 complete (pr:#19862 completed:2026-04-19) [skip ci]
- docs(brief-template): add planning-PR title-collision warning (t2219) (#19862)
- Maintenance: mark t2377 complete (pr:#19849 completed:2026-04-19) [skip ci]
- Maintenance: mark t2246 complete (pr:#19854 completed:2026-04-19) [skip ci]
- brief and TODO entry for enrich-path data-loss bug (planning only) (#19849)
- fix(pre-commit-hook): decouple print_warning from violations counter in validate_string_literals (#19853)
- add pre-install validator dry-run to install-hooks-helper.sh (#19855)
- split pulse-merge.sh into three modules + fix missing CLAIM_RELEASED on worker success (#19842)
- fix(task-id-guard): accept Ref/For linkage when linked issue title contains t-ID (#19844)
- Maintenance: sync ref:GH#19752 to TODO.md [skip ci]
- Maintenance: mark t2237 complete (pr:#19850 completed:2026-04-19) [skip ci]
- skip pre-commit hook on release commits to avoid false positives (#19850)
- Maintenance: mark t2376 complete (pr:#19848 completed:2026-04-19) [skip ci]
- fix grep -c arithmetic crash blocking Biome CI framework-wide (#19848)

### Fixed

- restore include-all CodeRabbit label semantics (GH#19770) (#19854)

## [3.8.73] - 2026-04-19

### Added

- prevent .task-counter silent regression on PR merge (t2229) (#19801)
- add PATH-discoverable gh_create_pr and gh_create_issue shims (t2199) (#19799)
- t2245 detect stuck 3-way merge state in canonical repos on session start (#19798)

### Changed

- harden cross-runner guard with runner-identity gate (#19843)
- Maintenance: update simplification state registry
- Maintenance: mark t2372 complete (pr:#19838 completed:2026-04-19) [skip ci]
- tighten _normalize_unassign_stale 1h cutoff to 10min for faster orphan-worker recovery (#19838)
- docs(agents-md): add SYNC_PAT live-state + t2252 caveat to issue-sync limitation paragraph (#19833)
- Maintenance: mark t2265 complete (pr:#19813 completed:2026-04-19) [skip ci]
- plan init_scope field for aidevops init scaffolding (#19813)
- Maintenance: mark complete in TODO.md (pr:#19816 verified:2026-04-19) (#19830)
- Maintenance: update simplification state registry
- Maintenance: mark t2251 complete (pr:#19800 completed:2026-04-19) [skip ci]
- file brief for gh-signature-helper session+token misdetection (#19800)
- guard session+terminal titles against default-branch clobber (#19816)
- Maintenance: mark t2366 complete (pr:#19819 completed:2026-04-19) [skip ci]
- plan r914 daily repo-aidevops-health-keeper routine (#19819)
- Maintenance: mark t2219 complete (pr:#19820 completed:2026-04-19) [skip ci]
- fix(ci): skip title-fallback for For/Ref-referenced issues in issue-sync.yml (#19820)
- Maintenance: mark t2207 complete (pr:#19786 testing:self-assessed)
- Maintenance: mark t2259 complete (pr:#19814 completed:2026-04-19) [skip ci]
- Maintenance: sync ref:GH#19774 to TODO.md [skip ci]
- Maintenance: mark t2248 complete (pr:#19812 completed:2026-04-19) [skip ci]
- fix(complexity-regression): switch bash32-compat metric from line-keyed to count-per-pattern diff key (#19812)
- Maintenance: ratchet QLTY_SMELL_THRESHOLD 29→25 (-4) [skip ci]
- Maintenance: update simplification state registry
- refactor(hooks): split pre-commit — fast local checks stay, slow network checks move to pre-push (#19786)
- add push retry loop to version-manager.sh release (#19811)
- restrict parent-task body-regex fallback to Children section only (#19810)
- Restore headless OAuth rotation via XDG_DATA_HOME-aware auth path (#19790)
- fix(ci): scope Markdown Lint + Biome CI to changed-line ranges (#19785)
- strip markdown code spans before keyword scan in parent-task-keyword-guard (#19796)

## [3.8.72] - 2026-04-19

### Added

- auto-swap Resolves to For for parent-task issues in _build_pr_body (t2242) (#19794)
- enforce mutual exclusion of origin:interactive/worker/worker-takeover (t2200) (#19731)

### Changed

- tabby-profile-sync: parse folded YAML, detect worktrees via git (#19793)
- add curl retry-with-backoff to validate-version-consistency.sh (#19791)
- add ratchet gate rule and gh pr checks canceled-vs-fail note
- briefs for self-healing pulse framework improvements (#19781)
- Maintenance: update simplification state registry
- document origin:interactive auto-merge window (#19776)
- prevent closing-keyword auto-close and unverified attribution (#19696)
- fix validate_string_literals over-counting empty and short strings (#19775)
- fix(pre-commit): eliminate positional parameter false positives on awk and comments (#19772)
- Maintenance: add ref:GH#19774 to t2248 entry
- fix(pre-commit): replace grep -c || echo "0" with || true to prevent multiline arithmetic errors (#19769)
- add shell test-harness template encoding set-e and local pitfalls (#19768)
- wire up Hostinger SSH key auth in wp-helper, hostinger-helper, docs, and template (#19767)
- Maintenance: mark t2239 complete (pr:#19759)
- Add opus-4.7 as top auto-escalation rung + model:opus-4-7 opt-in label (#19759)
- Maintenance: update simplification state registry
- feat(interactive-session-helper): post-merge subcommand for auto-heal after planning PR merge (#19766)
- file 7 framework improvement briefs (v3.8.71 lifecycle retrospective) (#19758)
- plan t2225 + t2227 + t2234 — intrinsic harness improvements for planning-PR incidents (#19745)
- feat(pulse-merge): idle interactive PR handover to worker pipeline (#19682)
- ci: add markdownlint-cli2 and biome CI jobs to code-quality.yml (#19711)
- brief — macOS-specific briefs fail Ubuntu AC verification (planning-only) (#19725)
- Maintenance: update simplification state registry
- correct opencode upstream slug to anomalyco/opencode in docs and configs (#19728)
- add paths-ignore to Qlty workflows to suppress docs-only canceled-as-fail noise (#19726)
- fix(pre-commit): make TODO.md duplicate-ID check diff-aware (#19712)

### Fixed

- extend pre-commit duplicate-ID check to declined tasks and routine IDs (#19789)
- add t2157-style auto-dispatch carve-out to _auto_assign_issue (t2218) (#19788)
- prevent duplicate task IDs under concurrent CAS invocation (GH#19689) (#19765)

## [3.8.71] - 2026-04-18

### Added

- add complexity-regression pre-push guard and generalize installer (t2198) (#19710)

### Changed

- force base-10 in _resolve_current_counter octal-trap comparisons (#19709)
- fix PATH ordering and clear AIDEVOPS_BASH_REEXECED env leak (#19707)
- Documentation: sync cloudron skill files with upstream git.cloudron.io/docs/skills (t2213) (#19708)
- correct observability.md falsified Tool.execute OTEL root cause and upstream link (#19705)
- document NMR auto-approval forces auto-dispatch label on maintainer-authored issues (#19704)
- Maintenance: update simplification state registry
- install pre-commit hook, biome.json, document Codacy auto-fix anti-pattern (#19683)
- file Linux worker launch failure diagnosis task for alex-solovyev (#19680)
- trim INTENT_PARAM_SCHEMA description to reduce per-request token cost (#19676)
- fix Effect.runPromise terminology and session-introspect-helper.sh naming in observability.md (#19677)
- fix trap chaining, fixed-string dedup, and --issue validation in issue-sync-relationships.sh (#19674)
- fix regex to detect combined flag patterns in assoc-array and nameref detection (#19675)
- Maintenance: update simplification state registry
- declare agent__intent on tool schemas so Anthropic preserves it (#19663)
- document opencode run-mode Tool.execute OTEL span gap (#19662)
- Maintenance: update simplification state registry
- Maintenance: add t2187 backlog entry + brief (opencode run mode Tool.execute span gap) (#19661)
- Maintenance: update simplification state registry
- Maintenance: mark t2186 complete (pr:#19659)
- fix(headless): include OTEL_* in sandbox passthrough for worker trace export (#19659)
- fix bash re-exec guard BASH_SOURCE stack walk + plist modern bash (#19656)
- Maintenance: update simplification state registry
- feat(pulse-merge): coderabbit-nits-ok label to auto-dismiss CR-only CHANGES_REQUESTED reviews (#19653)
- tighten observability.md prose (150→143 lines) (#19655)
- tighten opencode-maintenance.md (163→140 lines) (#19654)
- fix(pulse-routines): silence unrecognised schedule expression noise (#19652)
- Maintenance: mark t2184 complete (pr:#19651)
- fix(observability): capture duration_ms + metadata in tool_calls INSERT (#19651)
- Maintenance: update simplification state registry

## [3.8.70] - 2026-04-18

### Changed

- wire r913 opencode DB maintenance into platform scheduler (#19650)
- fix issue-sync enrich 10-minute timeout (#19487)
- Maintenance: mark t2181 complete (pr:#19644)
- fix(otel-enrichment): detectTaskId regex for .type- and -type- worktree paths (#19644)
- Maintenance: trim Codacy noise — disable Prospector/PMD, skip Bandit B404, exclude opencode plugin (#19647)
- Maintenance: update simplification state registry
- Maintenance: t2179 + t2180 — pulse-merge coderabbit-nits-ok label + claim-task-id pre-claim discovery (#19640)

## [3.8.69] - 2026-04-18

### Changed

- Maintenance: update simplification state registry
- Maintenance: mark t2177 complete (pr:#19635)
- SYNC_PAT — scope + visibility + actionable error (#19489)
- feat(opencode-plugin): OTEL span enrichment + session-introspect helper (#19635)
- exclude archived briefs + design/skill docs from Codacy; hide Codacy badge (#19637)
- feat(opencode): weekly DB maintenance routine (r913) for SQLite lock mitigation (#19630)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- fix(routine-schedule): recognise 'persistent' as a valid schedule type (#19628)
- Maintenance: update simplification state registry
- fix(pulse): add live GraphQL budget probe to defeat cache-poisoning false positives (#19626)
- add TODO entry for pulse rate-limit cache-poisoning defense (ref GH#19622) (#19625)
- Maintenance: update simplification state registry
- fix(large-file-gate): split overloaded simplification-debt into file-size-debt + function-complexity-debt (#19619)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- force base-10 to handle octal-trap IDs (GH#19620) (#19621)
- replace perl alarm with timeout(1) to reap Go grandchild on Linux (GH#19623) (#19627)
- document root cause + regression test for false needs-consolidation on single bot comment (t2152) (#19618)
- replace bash4+ uppercase substitution with tr for bash 3.2 compat (#19617)
- revert BASH32_COMPAT_THRESHOLD to 78 and consolidate treadmill audit trail (#19616)

## [3.8.68] - 2026-04-17

### Changed

- extract relationships & backfill into issue-sync-relationships.sh (#19613)
- Maintenance: update simplification state registry
- Maintenance: mark t2172 complete (pr:#19612 testing:runtime-verified)

## [3.8.67] - 2026-04-17

### Changed

- hotfix: auto-clean broken symlinks in OpenCode runtime dirs (blocks new sessions) (#19612)
- chore: ratchet-down BASH32_COMPAT_THRESHOLD 78→74 (#19609)
- Maintenance: update simplification state registry
- fix NESTING_DEPTH_THRESHOLD 285/290 ping-pong by increasing buffer to 7 units (#19605)
- extend per-function regression to nesting/bash32/file-size + retire ratchet treadmill (#19592)

## [3.8.66] - 2026-04-17

### Added

- t2169 simplification-outcome-check workflow + gate short-circuit (#19520)

### Changed

- GH#19593: chore: ratchet-down complexity thresholds (#19594)
- GH#19589: chore: ratchet-down complexity thresholds (#19591)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD to 290 (GH#19588) (#19590)
- chore: ratchet-down complexity thresholds (GH#19586) (#19587)
- chore: ratchet-down complexity thresholds (GH#19582) (#19584)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD 285→290 for GH#19581 proximity warning (#19583)
- chore: ratchet-down complexity thresholds (GH#19579) (#19580)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD to 290 (GH#19577) (#19578)
- Maintenance: ratchet-down complexity thresholds (GH#19574) (#19575)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD to 290 (GH#19572) (#19573)
- Maintenance: ratchet-down complexity thresholds (GH#19569) (#19570)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD to 290 (GH#19565) (#19567)
- chore: ratchet-down complexity thresholds (GH#19563) (#19564)
- Maintenance: ratchet-down complexity thresholds (GH#19554) (#19558)
- chore(ci): bump NESTING_DEPTH_THRESHOLD 285→290 (283 violations + 7 headroom) (#19560)
- Maintenance: ratchet-down complexity thresholds (GH#19554) (#19555)
- chore: ratchet-down BASH32_COMPAT_THRESHOLD 78→74 (#19553)
- Maintenance: update simplification state registry
- chore(ci): bump NESTING_DEPTH_THRESHOLD 285→290 (283 violations + 7 headroom) (#19552)
- chore: ratchet-down complexity thresholds (GH#19547) (#19548)
- Maintenance: update simplification state registry
- chore(ci): bump NESTING_DEPTH_THRESHOLD 285→290 (283 violations + 7 headroom) (#19545)
- Maintenance: ratchet-down complexity thresholds (GH#19541) (#19542)
- Maintenance: update simplification state registry
- chore(ci): bump NESTING_DEPTH_THRESHOLD 285→290 (283 violations + 7 headroom) (#19538)
- chore: ratchet-down BASH32_COMPAT_THRESHOLD 78→74 (#19539)
- chore: ratchet-down NESTING_DEPTH_THRESHOLD 290→285 (#19535)
- Maintenance: update simplification state registry
- chore(ci): bump NESTING_DEPTH_THRESHOLD 285→290 (283 violations + 7 headroom) (#19532)
- chore: ratchet-down complexity thresholds (nesting 290→285, bash32 78→74) (#19529)
- Maintenance: update simplification state registry
- chore: ratchet-down BASH32_COMPAT_THRESHOLD 78→74 (#19525)
- chore(ci): bump nesting depth threshold 284→290 (283 violations + 7 headroom) (#19527)
- Maintenance: update simplification state registry
- fix(pulse-triage): clear stale needs-simplification labels when cited continuations are phantom (#19524)
- chore: ratchet-down complexity thresholds (GH#19519) (#19522)
- docs(build.txt): add deployed-vs-source diagnostic rule for runtime investigations (#19518)
- chore: ratchet-down BASH32_COMPAT_THRESHOLD 78→74 (GH#19516) (#19517)
- Maintenance: update simplification state registry
- bump nesting threshold 284→289 (282 violations + 7 headroom) (#19515)
- Maintenance: update simplification state registry
- tighten video-seo.md agent doc (109→97 lines) (#19507)
- restructure video-schema.md into slim index + chapter files (#19509)
- tighten transcript-seo.md (107→105 lines) (#19510)
- chore: ratchet-down complexity thresholds (GH#19506) (#19511)
- Maintenance: update simplification state registry
- Maintenance: file Fixes C/D/E as children of #19482 (t2163 5-fix plan); mark t2164 complete (#19501)
- add video-seo, transcript-seo, video-schema agents with cross-reference pass (#19495)
- bump NESTING_DEPTH_THRESHOLD from 284 to 289 (#19496)
- tighten large-file-gate path extraction + verify file size before continuation (#19484)
- chore: ratchet-down complexity thresholds (GH#19480) (#19481)
- Maintenance: update simplification state registry

### Fixed

- bump BASH32_COMPAT_THRESHOLD to 78 (CI reports 76 violations vs threshold 74) (#19576)
- revert BASH32_COMPAT_THRESHOLD to 78 (CI reports 76 violations vs threshold 74) (#19571)
- bump BASH32_COMPAT_THRESHOLD 74→78 — CI shows 76 violations post-GH#19531 merge (#19540)

## [3.8.65] - 2026-04-17

### Changed

- skip consolidation when in-flight PR resolves parent (#19477)
- adopt opencode upstream prompt patterns into build.txt (#19479)
- Maintenance: update simplification state registry

## [3.8.64] - 2026-04-17

### Added

- cross-check TODO.md historical IDs at allocation (GH#19454) (#19461)

### Changed

- raise claude-opus-4-7 context cap to 250K (align with OpenCode 80% auto-compact) (#19428)
- Maintenance: bump NESTING_DEPTH_THRESHOLD to 289 (GH#19472) (#19475)
- Maintenance: update simplification state registry
- chore: ratchet-down complexity thresholds (#19466)
- Maintenance: update simplification state registry
- Maintenance: sync TODO completion for t2159 and t2160 (#19470)
- Maintenance: update simplification state registry
- Maintenance: t2160 — file pulse-routines cron-extraction bugfix brief (#19467)
- fix(pulse-routines): cron schedule extraction truncates at first space (#19468)
- Maintenance: sync TODO completions (t2156/t2157/t2158) (#19464)
- feat(ci): per-function complexity regression check (#19463)
- feat(aidevops-update-check): detect deployed-script drift, hot-redeploy (#19462)
- Tests: split gh-stub writer into three <100-line helpers (complexity gate) (#19455)
- Maintenance: t2156/t2157/t2158 — file systemic fix briefs (deployment gap, zombie auto-assign, claim-task-id collision) (#19456)
- fix(issue-sync-helper): skip auto-assign when #auto-dispatch present (#19460)
- Maintenance: bump FUNCTION_COMPLEXITY_THRESHOLD 28→31 (GH#19452 drift) (#19457)
- Maintenance: update simplification state registry
- add cross-runner advisory lock for consolidation dispatch (Phase B) (#19450)
- Maintenance: update simplification state registry
- Maintenance: mark t2006 complete (pr:#18540) — work already merged 2026-04-13 (#19446)
- Maintenance: mark t2153 complete (pr:#19429) (#19437)
- Maintenance: bump NESTING_DEPTH_THRESHOLD 283→288 (GH#19430) (#19439)
- fix(dispatch-dedup-stale): age-floor guard prevents stale recovery on fresh issues (#19429)
- Maintenance: ratchet-down complexity thresholds (GH#19423) (#19425)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD to 288 for GH#19419 (#19421)
- Maintenance: update simplification state registry
- Maintenance: ratchet down NESTING_DEPTH_THRESHOLD 288→283 (GH#19412) (#19418)
- Maintenance: add t2151 (Phase B) + t2152 (initial-label investigation) follow-up briefs (#19416)
- Maintenance: mark t2144 complete (pr:#19411)
- fix consolidation-task cascade (filter regex + backfill guard + grace window) (#19411)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD to 288 (GH#19405) (#19409)
- Maintenance: ratchet-down BASH32_COMPAT_THRESHOLD 78→74 (GH#19397) (#19408)
- Maintenance: update simplification state registry

### Fixed

- fix SC2002 shellcheck violations in test-stale-recovery-escalation.sh (#19449)
- bump BASH32_COMPAT_THRESHOLD 74→78 (GH#19423 post-merge correction) (#19426)

## [3.8.63] - 2026-04-16

### Changed

- fix agent-discovery TypeError crashing all agent deployment (#19402)
- Maintenance: update simplification state registry

### Fixed

- pass display_to_filename to validate_subagent_refs in agent discovery scripts (#19406)

## [3.8.62] - 2026-04-16

### Changed

- Maintenance: ratchet-down complexity thresholds (GH#19395) (#19401)
- Maintenance: update simplification state registry
- tighten pre-dispatch-validators.md (79→75 lines) (#19400)
- tighten shell-style-guide.md + fix scanner thrash root cause (#19398)
- Maintenance: update simplification state registry
- detect + auto-recover stampless origin:interactive claims (#19384)
- bump NESTING_DEPTH_THRESHOLD 283→288 (281 violations, 2 headroom) (#19392)
- Maintenance: update simplification state registry
- Maintenance: ratchet-down NESTING_DEPTH_THRESHOLD 288→283 (GH#19382) (#19386)
- tighten pre-dispatch-validators.md (remove redundant prose) (#19385)
- refactor(pulse-triage): centralize consolidation gate defaults at module top (#19383)
- Maintenance: update simplification state registry
- bump NESTING_DEPTH_THRESHOLD 283→288 (281 violations, 2 headroom) (#19377)
- Maintenance: ratchet down BASH32_COMPAT_THRESHOLD 78→74 (GH#19374) (#19378)
- tighten pre-dispatch-validators.md (82→79 lines) (#19375)
- Maintenance: update simplification state registry
- chore: ratchet-down complexity thresholds (#19369)
- contributor insight pipeline — session-miner upstream issue filing with privacy sanitization (#19372)

### Fixed

- resolve agent basename collisions deterministically (t2149) (#19403)

## [3.8.61] - 2026-04-16

### Changed

- Maintenance: update simplification state registry
- tighten pre-dispatch-validators.md prose (84→82 lines) (#19366)
- add role:contributor guard to repos.json — gate scanners for non-maintainer instances (#19350)
- add role:contributor guard to repos.json — gate scanners for non-maintainer instances (#19361)
- propagate write failures through all domain command generators (#19362)
- Maintenance: update simplification state registry
- simplify null check in _get_min_edit_lag, harden test main-strip (#19360)

### Fixed

- use non-whitespace delimiter in merge-pass field extraction (#19357)

## [3.8.60] - 2026-04-16

### Changed

- memory-pressure-monitor bash 3.2 compat + re-exec guard (#19353)
- bump NESTING_DEPTH_THRESHOLD from 283 to 288 (#19352)
- tighten pre-dispatch-validators.md agent doc (#19354)
- Maintenance: bump BASH32_COMPAT_THRESHOLD 76→80 — absorb pre-existing drift (#19349)
- Maintenance: mark t2142 complete (pr:#19344)
- harden consolidation gate against unset threshold vars (#19344)
- Maintenance: update simplification state registry
- GH#19331: tighten pre-dispatch-validators.md (108→90 lines) (#19340)
- register claude-opus-4-7 as opt-in model (#19325)
- Maintenance: ratchet-down complexity thresholds (GH#19323) (#19328)
- tighten pre-dispatch-validators.md (126→108 lines) (#19326)

### Fixed

- extend guarded BOLD pattern to DIM, RESET, and remove dead code (GH#19269) (#19306)
- use anchored pgrep/pkill pattern and verify PID change on restart (#19327)

## [3.8.59] - 2026-04-16

### Changed

- Maintenance: mark t2141 complete (pr:#19315)
- full-loop-helper merge auto-resolve --admin/--auto mutual exclusion (#19315)
- route claude-proxy and google-proxy through shared response-helpers.mjs (#19320)
- Maintenance: update simplification state registry
- use null-safe iterator in _get_rate_limit_behavior jq filter (#19311)

### Fixed

- guard auto-approve log and counter behind edit exit code (#19318)
- remove ineffective || return 1 from _generate_seo_commands (#19314)
- escape regex dots in task_id_match for grep pattern safety (#19319)
- propagate write failures through full call chain in generate-claude-commands.sh (#19317)
- remove duplicate SSH command and unreachable returns in ssh-key-audit-helper.sh (#19316)
- use exit 0 for jq SKIP in test-circuit-breaker.sh (#19313)
- replace undefined $_arg2 with $2 in sonarcloud-autofix.sh fix command (#19312)

## [3.8.58] - 2026-04-16

### Changed

- Maintenance: mark t2139 complete (pr:#19309)
- review-bot-gate require positive completion signal in bot_has_real_review (#19309)

## [3.8.57] - 2026-04-16

### Changed

- fix(pulse): Bash 3.2 heredoc-in-$() breaks pulse dispatch (#19276)
- add || exit guard to SCRIPT_DIR definitions in 4 scripts (#19305)
- tighten pre-dispatch-validators.md prose (129→126 lines) (#19304)
- tighten shell-style-guide.md prose (135 lines, 15 improvements) (#19303)
- fix(opencode-aidevops): address CodeRabbit security findings from PR #19229 (#19254)
- rename RESET to TEST_RESET in four test harnesses for consistency (#19289)
- Maintenance: update simplification state registry
- consolidate jq calls in _get_rate_limit_behavior into single pass (#19285)
- fix SKIP color and remove unused TEST_YELLOW in 3 test harnesses (#19283)

### Fixed

- convert DIM/RESET to guarded assignments, remove unused BOLD (#19308)
- replace echo -e with printf in test harness logging functions (GH#19271) (#19307)
- bump NESTING_DEPTH_THRESHOLD 281→288 to restore headroom (GH#19288) (#19302)
- use pgrep/pkill for robust pulse restart instead of PID file (#19287)
- make shared-constants.sh sourcing mandatory in agent-sources-helper, coderabbit-cli, sonarcloud-autofix (#19284)
- propagate failures in _generate_seo_commands wrapper (#19281)
- address review bot suggestions from PR #19188 — SKIP color and unused TEST_YELLOW (#19282)
- propagate helper failures in _generate_seo_commands wrapper (#19280)

## [3.8.56] - 2026-04-16

### Changed

- fix(pulse): reconcile_completed_parent_tasks consults sub-issue graph before body regex (#19250)
- add brief and TODO for voice-bridge/normalize-markdown test coverage (#19245)

## [3.8.55] - 2026-04-16

### Changed

- t2135: feat(ci): post-merge brief acceptance criteria verification (#19246)
- plan qlty A-grade file-complexity campaign (6 tasks, 20 smells) (#19228)
- refactor(misc-scripts): decompose voice-bridge/normalize-markdown/tabby-profile-sync (#19238)

### Fixed

- skip parent-task title-fallback hygiene + atomic status:done mutation (t2137) (#19248)

## [3.8.54] - 2026-04-16

### Changed

- protect override labels from worker self-application + plugin import check (#19242)

## [3.8.53] - 2026-04-16

### Changed

- Version bump and maintenance updates

## [3.8.52] - 2026-04-16

### Changed

- fix interactive claims broken by stale-recovery + auto-claim conflation (#19237)
- tighten shell-style-guide.md from 143 to 135 lines (#19240)
- ratchet down NESTING_DEPTH_THRESHOLD 286→281 (actual 279 + 2 buffer) (#19239)
- tighten pre-dispatch-validators.md from 134 to 129 lines (#19221)
- refactor(email-pipeline): decompose email python cluster (#19230)
- refactor(higgsfield): decompose commands/video/common/image into focused modules (#19232)
- decompose doc/agent indexing python cluster into shared modules (#19233)
- Maintenance: update simplification state registry

## [3.8.51] - 2026-04-16

### Changed

- remove redundant backward-compat notes for tier:thinking rename (#19218)
- tighten shell-style-guide.md prose (153 → 143 lines) (#19219)
- fix(ci): linked-issue-check workflow fails with 403 on external contributor PRs (#19208)
- Maintenance: update simplification state registry

### Fixed

- treat NMR as transient when approval marker exists (#19231)
- bump NESTING_DEPTH_THRESHOLD 281→286 to restore headroom (GH#19215) (#19216)

## [3.8.50] - 2026-04-16

### Added

- lock maintainer/worker issues at creation (#19214)

## [3.8.49] - 2026-04-16

### Fixed

- lock issue before posting approval marker to prevent comment injection (#19213)

## [3.8.48] - 2026-04-16

### Fixed

- post approval marker before removing NMR label (#19212)

## [3.8.47] - 2026-04-16

### Added

- auto-close parent-task issues when all children resolved (#19211)
- shell init pattern lint gate (t2053 Phase 2) (#19210)

## [3.8.46] - 2026-04-16

### Added

- auto-close open issues with merged PRs (#19209)

### Changed

- Maintenance: ratchet-down NESTING_DEPTH_THRESHOLD 286 → 281 (GH#19204) (#19207)

## [3.8.45] - 2026-04-16

### Changed

- final Pattern C migration + zero-violation audit (Phase 7c) (#19180)
- migrate Tier 1/2 setup-chain helpers to Pattern A (#19183)
- Maintenance: update simplification state registry
- Maintenance: mark t2125 complete (pr:#19199)
- Maintenance: ratchet FUNCTION_COMPLEXITY_THRESHOLD 29→28 (#19199)

### Fixed

- drop origin:interactive exclusion from CI/conflict/review feedback routing (#19205)

## [3.8.44] - 2026-04-15

### Added

- route CI failures and merge conflicts to issues for worker re-dispatch (#19200)
- t2123 configurable review gate rate-limit behavior per tool and per repo (#19186)

### Changed

- Maintenance: mark t2122 complete (pr:#19181)
- extend Response.json() fix to remaining opencode plugin Bun.serve callers (#19181)
- test harness Pattern C batch 2 (Phase 7b) (#19184)
- BOLD readonly normalization batch 2 (Phase 8b) (#19182)
- Refactor: Pattern C color variable rename in 5 test harnesses (#19188)
- Refactor: t2053.6 eliminate banned readonly + final production audit (Phase 6) (#19187)

### Fixed

- use Response.json() in proxy handlers to avoid Bun _Response type mismatch (#19174)
- replace --limit 1 with --limit 20 + jq local filter in Check 1b and 2 (GH#19140) (#19195)
- bump NESTING_DEPTH_THRESHOLD 279→286 to restore headroom (GH#19086) (#19192)

## [3.8.43] - 2026-04-15

### Changed

- Refactor: t2053.8a BOLD readonly normalization batch 1 (Phase 8a) (#19179)
- Maintenance: update simplification state registry
- Refactor: t2053.8c BOLD readonly normalization batch 3 (Phase 8c) (#19177)
- migrate Tier 4 standalone helpers (Phase 5) (#19176)

### Fixed

- auto-restart pulse after agent deployment (#19185)

## [3.8.42] - 2026-04-15

### Changed

- Maintenance: update simplification state registry

### Fixed

- reset stale-recovery tick counter on auto-approve (#19172)

## [3.8.41] - 2026-04-15

### Changed

- Maintenance: update simplification state registry
- self-healing wrapper enforcement — pulse reconcile + CI gate + sub-issue body backfill (#19098)
- Maintenance: update simplification state registry

### Fixed

- preserve subtask suffix in task-already-committed check (#19171)

## [3.8.40] - 2026-04-15

### Changed

- feat(ci): systemic gh_create_issue / gh_create_pr wrapper enforcement (#19169)
- Maintenance: update simplification state registry

### Fixed

- preserve subtask decimal suffix in blocked-by parsing (#19170)

## [3.8.39] - 2026-04-15

### Added

- add backfill-sub-issues subcommand (t2114) (#19167)

### Changed

- Maintenance: update simplification state registry

### Fixed

- relax kill thresholds to let workers complete (#19168)

## [3.8.38] - 2026-04-15

### Added

- pre-dispatch validator for auto-generated issues (GH#19118) (#19120)
- dispatch throttle on overlapping file footprints (t2117) (#19117)

### Changed

- Maintenance: update simplification state registry
- feat(worker-reliability): plist drift regen + no_work escalation guard + no_activity output preservation (#19159)
- tighten shell-style-guide.md — remove redundant intro, compress prose (145 → 141 lines) (#19157)
- tighten shell-style-guide.md — move Why section to top (149 → 145 lines) (#19155)
- Maintenance: update simplification state registry
- carry forward closed-CONFLICTING PR diff to linked issue (#19144)
- simplification: tighten pre-dispatch-validators.md (136 → 134 lines) (#19153)
- Maintenance: update simplification state registry
- clarify Done When is a single section, not per-file reference (#19150)
- fix review followup — stream downloads, flexible credential regex, single JSON parse, remove redundant Date.now in filenames, cache qlty sarif output (#19149)
- GH#19119: simplification: tighten shell-style-guide.md (153 → 149 lines) (#19141)
- fix review followup — consolidate PR body keyword loops, eliminate separate gh pr view calls, fix stale activity_age reporting (#19148)
- Maintenance: update simplification state registry
- simplify _resolve_scripts_dir comment — one check covers all layouts (#19145)
- Refactor: extract canary failure regex into named local variable (GH#19122) (#19143)
- Maintenance: update simplification state registry
- simplification: tighten shell-style-guide.md (155 → 153 lines) (#19116)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- fix(pulse-merge): update-branch + NMR skip before CONFLICTING-close (#19107)
- fix(task-id-guard): read counter from origin/main tip, not merge-base (#19078)
- tighten shell-style-guide.md — reorder by importance, compress prose (#19101)
- Maintenance: ratchet-down NESTING_DEPTH_THRESHOLD 280 → 279 (GH#19031) (#19104)
- Refactor: tighten brief composition templates — compress prose, collapse escalation list (#19103)
- Maintenance: update simplification state registry

### Fixed

- DB isolation + output-aware check + archival paste fix (#19166)
- buffer stream chunks by newline in mcp prefix strip (#19164)
- populate detailLogPath/detailMaxBytes in quality-hooks ctx (#19162)
- broaden token-spend sed pattern to handle has-used prefix and any time format (GH#19137) (#19151)
- harden bash re-exec guard and advisory dismiss (GH#19125) (#19146)
- pull aidevops worktree fresh before ratchet-check (t2102) (#19108)
- trigger qlty-regression on pull_request.labeled with label-name guards (#19077)

## [3.8.37] - 2026-04-15

### Changed

- enforce signature footer in gh_create_issue and gh_create_pr wrappers (#19102)
- refactor: reduce cmd_add() complexity in worktree-helper.sh (#19095)
- tighten brief.md — fold headless section, compress tier default, drop redundant QR bullet (#19097)
- Maintenance: update simplification state registry
- migrate Tier 3 pulse/worker helpers to Pattern A (Phase 4) (#19090)

## [3.8.35] - 2026-04-15

### Changed

- Maintenance: update simplification state registry

### Fixed

- restore gitignored node_modules in worktrees

## [3.8.34] - 2026-04-15

### Changed

- fix tier:simple default bias — default to tier:standard everywhere (#19059)

### Fixed

- add self-assign to _label_issue_in_review in full-loop-helper (#19060)
- make stale-recovery tick comments visible on GitHub (#19058)

## [3.8.32] - 2026-04-15

### Changed

- Maintenance: update simplification state registry
- Maintenance: t2108 brief + TODO entry for pulse-merge title fallback fix (#19053)

### Fixed

- route orphan worktree removal through trash before delete (#19057)

## [3.8.31] - 2026-04-15

### Added

- harden interactive full-loop with structural issue claim (#19039)

### Changed

- Maintenance: update simplification state registry
- Maintenance: t2105 brief + TODO entry for aidevops issue CLI subcommand wiring (#19043)
- stats-functions decomposition Phase 3 — extract stats-health-dashboard.sh (#19033)
- Maintenance: file t2100 parent + t2101/t2102/t2103 children for #19024 post-mortem
- Refactor: tighten brief composition templates prose (#19027)
- feat(tooling): add static scanner for unguarded Linux/macOS-only command calls (#19023)
- Maintenance: update simplification state registry
- Refactor: reduce qlty smells 39→20 to achieve maintainability A-grade (#19013)
- bump NESTING_DEPTH_THRESHOLD 279→284 to restore headroom (#19020)
- add QLTY_SMELL_THRESHOLD ratchet for multi-language smell count (#18878)
- Maintenance: ratchet down NESTING_DEPTH_THRESHOLD 284→279 (GH#19015) (#19017)
- Maintenance: update simplification state registry
- decompose _create_new_quality_debt_issue into focused helpers (#19011)
- Maintenance: update simplification state registry
- reduce _scan_single_pr complexity by extracting helpers (#19012)
- Maintenance: mark t2099 complete (pr:#19008)
- Maintenance: update simplification state registry
- auto-apply 'good first issue' label to tier:simple issues (#19008)
- fix review-followup scanner to skip empty bot reviews (#19005)
- bump NESTING_DEPTH_THRESHOLD 281→284 to restore headroom (#19006)
- Maintenance: update simplification state registry
- split quality-feedback-helper.sh into focused modules (#19001)
- Maintenance: update simplification state registry
- bump NESTING_DEPTH_THRESHOLD 275→281 to restore headroom (#18996)
- GH#18995: refactor(pulse-prefetch): extract helpers to reduce prefetch_needs_info_replies to 64 lines (#18997)
- Maintenance: update simplification state registry
- t2065: add qlty smell regression gate workflow
- check statusCheckRollup before --admin merge to prevent merging PRs with failing CI (#18968)
- fix(pulse): disk-space pre-check + worktree count cap + daily cleanup routine (#18990)
- Refactor: extract parser and index modules from email_imap_adapter.py to eliminate Qlty total-complexity smell (#18992)
- Maintenance: update simplification state registry
- fix(pulse): reduce cleanup_worktrees timeout 600s→60s (#18991)
- fix(worktree-helper): 10s timeout on git fetch --prune in cleanup (#18989)
- add canary test for pulse-wrapper.sh main() runtime execution (#18982)
- route review feedback from stuck worker PRs to linked issue (#18972)

### Fixed

- link worktree branch names to issue numbers, reuse existing worktrees (#19052)
- use gh pr checks --required to filter required-only checks (GH#19040, t2104) (#19041)
- skip gh issue close on parent-task linked issues (t2099) (#19034)
- resolve 9 of 11 medium+ issues from GH#19013 refactor (#19022)
- keep ANTHROPIC_API_KEY for native CLI fallback + rename provider (#18975)
- exclude signature_not_fetched from systemic clusters (#18999)
- dedup recently-closed simplification-debt issues before re-filing (#18969)
- show full --confidence high|medium|low placeholder in memory-helper store example (#18903)
- prevent cleanup-stage stall on rate-limit exhaustion + reduce full-sweep interval + add pulse health check (#18986)

## [3.8.30] - 2026-04-14

### Changed

- skip expensive prefetch for idle repos — reduce GraphQL consumption ~50% (#18985)
- fail-loud on GraphQL rate-limit exhaustion in pulse prefetch (#18983)

### Fixed

- isolate dispatch_with_dedup in subshell to survive silent abort (GH#18804) (#18825)

## [3.8.29] - 2026-04-14

### Changed

- add linked-issue-check workflow — require issue ref on every PR (#18971)
- add claude-sonnet-4-5 and claude-opus-4-5 to claudecli proxy model list (#18967)

### Fixed

- restore pool_ops_token_utils.py with bug fixes (#18977)
- native CLI auth fallback when pool rate-limited; rename provider to 'Claude CLI' (#18974)
- probe existing proxy before launch — survive hot-reload and non-Bun runtimes (#18973)

## [3.8.28] - 2026-04-14

### Added

- ensure subcommand — auto-upgrade bash in setup + update (GH#18965/t2094) (#18966)

## [3.8.27] - 2026-04-14

### Changed

- fix canary failure cached as permanent triage failure; fix ratchet-down dedup (#18959)
- exempt parent-task/meta issues from large-file simplification gate (#18952)
- fix(post-merge-review-scanner): add NOOP_RE deny-list anchored to terminal position

### Fixed

- dispatch-dedup self-login bypass + worker closed-issue guard + process docs (#18963)

## [3.8.26] - 2026-04-14

### Fixed

- make test-bash-reexec-guard.sh robust to scripts/ layout (GH#18950 follow-up) (#18957)

## [3.8.25] - 2026-04-14

### Changed

- Refactor: extract stale-recovery and PR-evidence into dispatch-dedup modules (GH#18916) (#18955)
- Maintenance: ratchet-down complexity thresholds (GH#18949) (#18953)
- Maintenance: update simplification state registry
- Maintenance: bump NESTING_DEPTH_THRESHOLD 274→279 (GH#18938) (#18942)
- Maintenance: update simplification state registry
- tighten tier-standard.md — merge fallback/done-when sections, 79→62 lines (#18941)
- tighten pulse-sweep.md — compress t2041 read contract, fix tier:reasoning alias bug (439→426 lines) (#18939)
- Maintenance: update simplification state registry
- Maintenance: ratchet-down NESTING_DEPTH_THRESHOLD 279→274 (GH#18928) (#18937)
- tighten brief.md — extract headless resilience detail to tier-standard.md (#18933)
- tighten define.md workflow doc (122→120 lines) (#18932)
- GH#18924: tighten pulse.md — compress intro, merge How-to-Think into Prime Directive, remove redundancy (#18930)
- Maintenance: update simplification state registry
- fix(dispatch-dedup): detect open PRs by body closing-keyword (race on #18779) (#18915)
- rename tier:reasoning to tier:thinking across framework (#18918)
- bump NESTING_DEPTH_THRESHOLD from 272 to 279 (#18920)
- Maintenance: update simplification state registry
- decompose opencode plugin cluster — cursor/proxy.js, ttsr.mjs, provider-auth.mjs, google-proxy.mjs (#18906)
- add `TEST_ROOT` guard clauses to `_write_gh_stub_binary` and `_setup_gh_stub_globals` (#18913)
- Maintenance: update simplification state registry
- fix grammar in ubicloud.md — add 'versions' noun after self-hosted (#18909)
- refactor(claude-proxy): drop Codacy complexity + non-static dispatch findings (#18900)
- restore check_dedup docblock and PID sentinel protocol (GH#4324) (#18902)
- consolidate triple jq calls into single pass in _ff_parse_entry (#18896)
- refactor(claude-proxy): decompose into 6 sibling modules to clear all qlty smells (#18893)
- refactor(t2069): decompose pool_ops.py into per-command modules (#18891)
- decompose _isc_scan_closed_pr_orphans into focused helpers (#18873)
- extract dedup layers, large-file gate, worker launch from pulse-dispatch-core.sh (#18874)
- defensive auto-close sweep for spurious zero-smell re-queue issues (#18890)
- Maintenance: ratchet-down NESTING_DEPTH_THRESHOLD 276→272 (GH#18845) (#18887)
- consolidate email_imap_adapter modules (#18888)
- Maintenance: update simplification state registry
- add qlty new-file smell gate (#18885)
- fix(t2066): local SARIF primary, retuned simplification caps, smell delta (#18886)

### Fixed

- jq null-fallback and single-pass consolidation (GH#18866) (#18905)
- harden jq filter and pgrep patterns in pulse-issue-reconcile.sh (#18910)
- optimize enrichment helpers in pulse-quality-debt.sh (#18911)
- address review bot suggestions from PR #18676 (#18908)
- guard getent empty output in real-home resolvers (#18907)
- apply gemini review fixes to issue-sync-helper.sh enrich helpers (#18897)
- apply review bot suggestions from PR #18708 (#18901)
- fail-CLOSED on comments API error in _is_stale_assignment (GH#18816) (#18894)
- include crash_type in fast-fail state update path (#18895)

## [3.8.24] - 2026-04-14

### Changed

- GH#18830: fix root cause of silent dispatch abort (bash 3.2 NUL parser bug) (#18877)
- Maintenance: update simplification state registry

## [3.8.23] - 2026-04-14

### Added

- detect closed-not-merged PRs with still-open linked issues (#18828)

### Changed

- Refactor: decompose _sweep_shellcheck into focused helpers (GH#18810) (#18849)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry

### Fixed

- [HOTFIX] oauth-pool third-party detection — namespace tool names (#18860)
- prevent spurious re-queue issues when qlty reports zero smells (#18848)

## [3.8.19] - 2026-04-14

### Changed

- Maintenance: ratchet-down complexity thresholds (func:30→23, nest:272→269) (#18812)

### Fixed

- file-overlap verification before auto-closing conflicting worker PRs (#18820)
- move completed tasks to ## Done instead of in-place [x] marking (#18806)

## [3.8.16] - 2026-04-14

### Fixed

- repair claim flow under set -euo pipefail (GH#18786) (#18793)

## [3.8.14] - 2026-04-14

### Changed

- brief-first issue body inlining — fix Sonnet worker first-pass failures (#18782)

## [3.8.12] - 2026-04-14

### Added

- add --admin/--auto pass-through to cmd_merge (GH#18731) (#18757)

### Changed

- Documentation: tighten cross-runner-coordination reference (GH#18658) (#18758)
- Maintenance: ratchet-down FUNCTION_COMPLEXITY_THRESHOLD 33→30 (GH#18729) (#18755)
- file follow-up brief to complete t2046 Deliverable A audit (#18752)

## [3.8.11] - 2026-04-13

### Changed

- wire interactive-session-helper into worktree-helper, claim-task-id, approval-helper (#18747)
- Maintenance: backfill Ready→Done in TODO.md and add --admin fallback to merge wrapper (#18748)
- Maintenance: mark t2054 complete (pr:#18736)
- GraphQL review-thread resolution filter + diffHunk context + refresh backfill (#18736)
- interactive-session-helper.sh foundation + AI-guidance prompt rule (#18744)

## [3.8.10] - 2026-04-13

### Fixed

- flip to worker-is-triager model — workers decide, humans approve (GH#18538 follow-up) (#18743)

## [3.8.9] - 2026-04-13

### Changed

- fix(pulse-triage) address gemini-code-assist review feedback from PR #18388 (#18628)
- Maintenance: update simplification state registry
- Maintenance: update simplification state registry
- Maintenance: ratchet-down FUNCTION_COMPLEXITY_THRESHOLD 43→33 (#18720)
- Maintenance: update simplification state registry
- Refactor: decompose cmd_enrich() into focused helpers under 100 lines (#18715)
- Refactor: decompose generate_subagent_stub() into focused helper functions (#18717)
- Maintenance: ratchet down FUNCTION_COMPLEXITY_THRESHOLD 46 → 43 (GH#18695) (#18703)
- Maintenance: update simplification state registry
- extract `_read_lock_pid` + `_handle_existing_lock` from acquire_instance_lock (#18701)
- Refactor: split _normalize_unassign_stale into focused helpers (GH#18690) (#18700)

### Fixed

- declare install_brew/install_python locals before setup_prompt (SC2154) (#18742)
- setup.sh readonly GREEN cascade + dep-graph complexity (#18728)
- complete remaining CodeRabbit findings on claude-proxy (#18730)
- bump nesting threshold 266 → 272 (+7 headroom) (#18727)
- strip origin:worker label independently of simplification-debt (#18726)
- address review feedback from PR #18407 — jq null fallback, --arg safety, jq over python3 (#18566)
- address review-followup findings in new-task-helper.sh (#18725)

## [3.8.8] - 2026-04-13

### Changed

- make memory recall mandatory in build.txt + AGENTS.md (#18698)
- remove flock from pulse instance lock — mkdir-only is sufficient (#18688)

## [3.8.7] - 2026-04-13

### Added

- use SYNC_PAT for sync-on-pr-merge push (t2048) (#18677)
- add task-id collision guard commit-msg hook + CI check (#18662)
- parent-task lifecycle hardening — fail-closed guard + PR keyword guard (#18663)
- add characterization safety net for stats-functions decomposition (t2044) (#18611)

### Changed

- Maintenance: update simplification state registry
- Refactor: reduce setup_gh_stub() complexity in test-consolidation-dispatch.sh (#18687)
- Maintenance: update simplification state registry
- simplify shopify agent doc (93→80 lines) (#18673)
- Maintenance: update simplification state registry
- t2038: research decision + t2048 child brief (#18647)
- fix(dispatch) force-dispatch override + portable timeout + label seed + test refactor (#18645)
- remove dead _get_active_claim_meta() with stale index() jq filter (#18638)
- simplify _has_active_claim() jq filter using any() (#18632)
- Documentation: add worker brief improvements for high-reference tasks (GH#18458) (#18625)
- Documentation: add missing triedEmails JSDoc param to handle429Recovery (#18613)

### Fixed

- resolve SUDO_USER home for sudo approve on Linux (#18686)
- widen origin:worker allowlist to include repository owner (#18685)
- gh fail-open on API error/offline + fix cross-ref logic (#18665)
- declare headless origin at pulse-wrapper main() + harden issue-creation sites + cleanup mistagged issues (#18676)
- strip ANSI from worktree pre-creation + detect automation-applied NMR (#18672)
- remove trap with local var in parent-task-keyword-guard.sh (#18664)
- post one-time rebase nudge on interactive CONFLICTING PR (#18651)
- exempt bot-generated review-followup from ever-NMR permanence trap (#18649)
- require closing keyword in Check 3 body match (#18642)
- address Gemini review feedback from PR #18396 (GH#18550) (#18582)
- prevent simplification-state churn in ratchet-down PRs (#18637)
- add refresh-description subcommand to make description refresh truthful (#18631)
- align claude-opus-4-6 maxTokens to 64000 in claude-proxy.mjs (GH#18619) (#18633)
- scan all args for --self-check and --dry-run flags (GH#18614) (#18629)
- gate review-followup issues on human triage (GH#18538) (#18610)
- add jq // fallback operator and remove redundant null checks in pulse-repo-meta.sh and pulse-routines.sh (#18612)
- address gemini-code-assist review findings from PR #18368 (GH#18593) (#18626)

## [3.8.5] - 2026-04-13

### Changed

- Version bump and maintenance updates

## [3.8.3] - 2026-04-13

### Fixed

- t2042 — clean stale gate comments + classify zero-artifact stale-recovery (#18569)

## [3.8.2] - 2026-04-13

### Added

- cost-per-issue circuit breaker (t2007) (#18558)
- schedule post-merge-review-scanner as daily pulse routine (t1993) (#18557)

### Changed

- refactor: split headless-runtime-helper.sh below 2000 LOC simplification gate (#18562)
- Maintenance: mark t1992 complete (pr:#18544)

### Fixed

- bump publish-packages to Node 24 to avoid npm self-replace death (#18574)
- address review bot feedback on dispatch-core and dispatch-engine (#18575)
- replace hardcoded helper paths and non-portable grep in pulse modules (#18576)
- address gemini review findings in pulse-prefetch.sh (GH#18554) (#18578)
- add language specifiers to fenced code blocks in t1990-brief.md (GH#18541) (#18570)
- address Gemini review feedback on claim-task-id _check_duplicate_issue (#18567)
- GH#18542 — prefix build-agent path with .agents/ for consistency (#18564)
- use (.labels // []) null-fallback for all label jq filters (GH#18537) (#18563)
- add origin:interactive exemption to Job 3 (GH#18532) (#18559)

## [3.8.1] - 2026-04-13

### Fixed

- t1992 — preserve multi-line sweep sections + count shellcheck notes (#18544)
- tier label source fix — parse Selected tier line + replace existing tier:* labels (t2012) (#18545)

## [3.8.0] - 2026-04-13

### Added

- wire circuit breaker, canary invalidation, adaptive throttle (t1959) (#18527)

### Fixed

- parse URL from gh issue create instead of invalid --json flag (#18533)
- copy restricted agents verbatim instead of permissive stub (GH#18509) (#18528)

## [3.7.8] - 2026-04-13

### Added

- auto-assign issues from interactive sessions (t2028) (#18500)

### Changed

- Maintenance: mark t2033 complete (pr:#18519 testing:self-assessed) (#18520)
- fix(pulse): enforce mutually-exclusive status labels via helper (#18519)
- Maintenance: mark t2034 complete (pr:#18514 testing:self-assessed)
- file plans for upstream wrapper auto-assign + runtime-debug diagnostic rule (#18518)
- Maintenance: mark t2030 complete (pr:#18512 testing:self-assessed)
- Maintenance: mark t2028 complete (pr:#18500 testing:self-assessed)
- Maintenance: mark t2031 complete (pr:#18505)

### Fixed

- guard session-rename-helper against main/master titles (#18525)
- add GH_TOKEN to Update TODO.md proof-log step (t2034) (#18514)

## [3.7.7] - 2026-04-13

### Changed

- fix(pulse-dep-graph): respect non-dep blocks when auto-unblocking (#18505)

## [3.7.6] - 2026-04-13

### Added

- setup.sh completion sentinel + verify-setup-log.sh + auto-update wiring (#18510)

### Changed

- Maintenance: mark t2032 complete (pr:#18502)
- Maintenance: mark t2029 complete (pr:#18506 testing:runtime-verified)
- scope simplification gate on cited line ranges, not file size alone (#18497)

### Fixed

- make sync-on-pr-merge push failure visible (t2029) (#18506)

## [3.7.5] - 2026-04-13

### Changed

- tighten pulse deterministic merge-pass close-comment wording (GH#17574) (#18502)

## [3.7.4] - 2026-04-13

### Changed

- Maintenance: add brief and TODO entry for init-routines-helper readonly collision (#18487)
- split pulse-simplification.sh state cluster below 2000 LOC gate (#18488)
- file bash 3.2 scanner hardening task (planning only) (#18490)
- fix(pulse-triage): parse JSON output + inline prompt + shape validation (#18491)
- teach /review-issue-pr to do temporal-duplicate, framing, and second-order-effects checks (#18480)
- Maintenance: mark t2018 complete (pr:#18481 testing:self-assessed)

### Fixed

- Job 3 re-runs Job 1 to refresh required CheckRun (#18481)

## [3.7.3] - 2026-04-13

### Added

- stale-recovery escalation after N consecutive cycles (t2008) (#18462)
- implement tier-label dedup via GitHub Action and dispatcher fallback (#18441)
- guard cmd_enrich body writes with sentinel+content-diff gate; add --batch mode to /new-task (#18416)
- canonical stays on main in interactive sessions, no exceptions (#18414)

### Changed

- fix(pulse-triage): surface triage failures — escalation comment + label provisioning (#18476)
- Maintenance: mark t2015 complete (pr:#18474 testing:runtime-verified)
- fix(pulse-dep-graph): parse markdown-formatted blocked-by bodies (#18474)
- cut TRIAGE_MAX_RETRIES default 3→1 to eliminate lock/unlock churn (#18472)
- docs: cross-runner coordination reference doc (#18465)
- feat: add /build-agent slash command and ubicloud hosting agent (#18407)
- Maintenance: mark t1998 complete (pr:#18438) (#18440)
- fix simplification re-eval short-circuit that left #18346 stuck forever (#18438)
- Maintenance: sync TODO.md completion markers for t1962, t1963, t1986 (#18435)
- Maintenance: mark t1981/t1983/t1984/t1985/t1995 complete (#18436)
- Tests: stub-based harness for issue-sync-lib.sh with t1983 regression (#18430)
- post-checkout hook warning when canonical goes off main (#18427)
- feat(claudecli): map OpenCode reasoning level to Claude CLI --effort flag (#18424)
- plan: post-checkout hook to auto-restore main in canonical worktree (#18422)
- parent-task dispatch guard — label survival + #parent tag + dispatch short-circuit (#18419)
- Maintenance: add TODO completion marker for merged PR #18414 (#18417)

### Fixed

- preserve trailing newline and embed OPENCODE_BIN on Linux pulse (#18477)
- add auto-dispatch to _is_protected_label exact-match list (#18469)
- dispatch-dedup audit — add combined label+assignee guard (t1996) (#18446)
- add logging to two silent skip paths in cleanup_worktrees() Pass 2 (#18442)
- sync-todo-to-issues workflow tags issues origin:interactive and assigns human pusher (#18431)
- P0 BSD awk dynamic-regex silently broke add_gh_ref_to_todo on macOS (#18423)

## [3.7.2] - 2026-04-12

### Added

- setup.sh auto-installs privacy guard in every initialized repo (#18373)
- add git pre-push privacy guard for private slug leaks (#18361)

### Changed

- fix(pulse-triage): consolidation flow never creates the promised child issue (#18405)
- chore(ci): add Complexity Analysis to required status checks on main (#18397)
- Phase 10 (FINAL) — quality-debt + ancillary-dispatch, CLEARS 2000-line gate (#18392)
- Phase 9 — extract dispatch-core + dispatch-engine (26 fns, 2,141 lines) (#18390)
- Phase 8 — extract triage cluster (10 fns, 428 lines) (#18388)
- Phase 7 — extract prefetch cluster (26 fns, 1,668 lines) (#18386)
- Phase 6 — extract simplification cluster (1,990 lines, 29 fns, largest) (#18384)
- Phase 5 — extract cleanup + issue-reconcile clusters (#18381)
- Phase 4 — extract pr-gates + merge cycle into pulse-merge.sh (#18379)
- Maintenance: bump complexity threshold 40→43 (post-#18376 Phase 3 hotfix) (#18377)
- Maintenance: mark t1970 complete (pr:#18374)
- Maintenance: mark t1969 complete (pr:#18375)
- Maintenance: mark t1968 complete (pr:#18373)
- fix interactive-claim race — auto-assign + dedup excludes closed (#18374)
- stub-based tests for privacy-guard (caught a latent cache bug) (#18375)
- Phase 3 — extract operational plumbing (capacity, logging, watchdog, capacity-alloc) (#18376)
- Phase 2 — extract 4 leaves with fan-in (queue-governor, nmr-approval, dep-graph, fast-fail) (#18368)
- Phase 1 — extract 5 leaf modules (model-routing, instance-lock, meta-parse, repo-meta, routines) (#18366)
- Phase 0 safety net — characterization tests, --self-check, --dry-run (#18362)
- Maintenance: mark t1965 complete (pr:#18361)
- Maintenance: mark t1964 complete (pr:#18360)
- Maintenance: add r005 mirror-sync routine — daily sync of private mirror repos from their upstream sources
- Maintenance: mark t1961 complete (pr:#18355)
- skip pulse dispatch for interactive-session issues (#18353)
- Maintenance: mark complete — shipped in #18351 (v3.7.1)

### Fixed

- copy all session-miner *.py modules to workspace (#18409)
- exact tNNN-prefix dedup instead of fuzzy substring search (#18396)
- remove context betas, prevent infinite 429 rotation (#18363)
- skip fake-metric update when core tracking issue already exists (#18360)

## [3.7.1] - 2026-04-12

### Changed

- Maintenance: add TODO entry and brief for 1M context window fix

### Fixed

- enable 1M context window for Claude models in opencode-aidevops plugin (#18351)

## [3.7.0] - 2026-04-12

### Changed

- Claude CLI transport proxy for OpenCode plugin (#18343)
- fix model definitions — image modality, names, attachments (#18345)

## [3.6.244] - 2026-04-12

### Added

- register anthropic and claudecli models via config-hook

### Changed

- Maintenance: changelog for 3.6.244

## [3.6.244] - 2026-04-12

### Added

- register anthropic and claudecli models via config-hook

## [3.6.243] - 2026-04-12

### Changed

- Version bump and maintenance updates

## [3.6.243] - 2026-04-12

### Fixed

- thinking

## [3.6.242] - 2026-04-11

### Added

- external PR gate — require linked issue + crypto approval (t1958) (#18339)

### Changed

- complete MCP audit — all installed MCPs in plugin registry, DEPRECATED_MCPS cleanup, fix sentry secret, update docs (#18335)
- origin:interactive implies maintainer approval — skip auto-close and gate (#18334)
- add shopify-dev-mcp to plugin registry and AGENT_MCP_TOOLS (#18331)
- register shopify-dev-mcp in generate-runtime-config.sh so setup/update installs it (#18329)
- add flock deadlock detection, self-recovery, and health alerting (#18328)
- chore: ratchet-down NESTING_DEPTH_THRESHOLD 254→249 (GH#18326) (#18327)
- add shopify-dev-mcp agent, fix MCP audit gaps, add permission-migration TODOs (#18311)

## [3.6.241] - 2026-04-11

### Changed

- harden maintainer gate — admin-only simplification, authorship exemption, origin:worker protection
- fix FD 9 inheritance — replace ineffective python3 fcntl with bash 9>&- (#18309)
- Documentation: tighten .agents/content/yt-dlp.md slash command doc (75→66 lines) (#18315)
- tighten postflight-loop.md agent doc (50→40 lines) (#18323)
- fix: add throughput check to sweep stall detection (GH#18286) (#18325)
- tighten agent doc budget-analysis.md (52 → 25 lines) (#18320)
- bump NESTING_DEPTH_THRESHOLD to 254 to restore headroom (#18321)
- tighten agent doc /security-review (52 → 50 lines) (#18322)
- tighten list-verify.md (51 → 40 lines) (#18324)
- tighten agent doc /optimize-tiers (.agents/workflows/optimize-tiers.md, 121 → 100 lines) (#18193)
- tighten seo-audit.md from 98 to 84 lines (#18228)
- tighten marketing-sales agent doc (#18235)
- tighten runners-check.md active workers comment (#18237)
- tighten .agents/workflows/remember.md (77→64 lines) (#18245)
- Documentation: tighten dashboard.md workflow doc (78→63 lines) (#18246)
- Documentation: tighten .agents/workflows/skills.md (80→70 lines) (#18248)
- Maintenance: tighten aidevops.md agent doc (92→75 lines) (#18252)
- Documentation: tighten youtube-research.md agent doc (145→138 lines) (#18253)
- tighten save-todo.md workflow doc (118→105 lines) (#18256)
- Documentation: tighten agent doc legal.md prose and structure (#18259)
- Documentation: tighten aidevops-business.md agent doc (#18261)
- Documentation: tighten automate agent doc prose (#18262)
- Documentation: tighten log-issue-aidevops.md prose (146→138 lines) (#18263)
- Documentation: tighten SEO main agent doc prose (#18265)
- Documentation: tighten autoagent.md workflow doc prose (#18266)
- tighten add-skill.md workflow doc (74→70 lines) (#18281)
- tighten research.md agent doc (74→45 lines) (#18312)
- tighten health.md — merge disclaimer, compress pre-flight, remove duplicate notice (#18305)
- tighten youtube-setup.md agent doc (101→94 lines) (#18299)
- tighten cross-review.md — remove redundant parse step, flatten usage block (#18302)
- Documentation: tighten worktree-cleanup.md — promote --delete-branch warning, inline key rules (#18304)
- ratchet-down NESTING_DEPTH_THRESHOLD 254 → 249 (#18307)
- Maintenance: ratchet down NESTING_DEPTH_THRESHOLD 254→249 (GH#18293) (#18308)
- Documentation: tighten memory-log.md workflow doc (61→52 lines) (#18301)
- tighten venv-health.md — remove redundant opening sentence, format discovery note as blockquote (#18300)
- tighten email-inbox.md — reorder security first, merge after-check prose (#18298)
- tighten email-outreach.md — merge Options+Examples, add status command (#18297)
- tighten list-todo.md — compress prose, preserve all rules (#18296)

## [3.6.238] - 2026-04-11

### Added

- claude alias with --dangerously-skip-permissions + idempotent alias block updates (#18114)

### Fixed

- setup.sh deploys slash commands to all installed runtimes (GH#18106) (#18109)

## [3.6.236] - 2026-04-11

### Added

- main-agent slash commands across 14 AI clients with aidevops- prefix (#18096)

### Changed

- Maintenance: drop t15473 TODO — scripts/commands reorg not needed (#18100)
- restore nesting threshold headroom (#18087)

### Fixed

- restrict GH#NNN auto-close to PR title and add dedup guard on closing comments (#18102)
- detect billing outage failures in gh-failure-miner (#18095)

## [3.6.229] - 2026-04-10

### Fixed

- merge custom routing table with default for complete tier coverage (#18055)

## [3.6.228] - 2026-04-10

### Fixed

- optimize model resolution for performance and Bash 3.2 compat (#18053)

## [3.6.227] - 2026-04-10

### Fixed

- resolve model tier shorthands to FQIDs at deploy time (GH#18043) (#18051)

## [3.6.224] - 2026-04-10

### Changed

- chore: ratchet-down NESTING_DEPTH_THRESHOLD 252→247 (#18029)

## [3.6.222] - 2026-04-09

### Changed

- fix npm install 630MB peer deps on every update (#18019)
- ratchet down nesting depth threshold (#18017)

## [3.6.221] - 2026-04-09

### Changed

- restore nesting threshold headroom (#18014)

### Fixed

- prevent large-file gate from blocking issues targeting non-code files (GH#17897) (#18015)

## [3.6.220] - 2026-04-09

### Changed

- remove BSD grep noise from headless runtime diagnostics (#18012)

## [3.6.218] - 2026-04-09

### Fixed

- exclude review feedback, tier escalation, and quality-debt auto-gen from consolidation filter (#17988)

## [3.6.217] - 2026-04-09

### Fixed

- exclude audit-trail/history files from simplification scanner (#17987)

## [3.6.214] - 2026-04-09

### Added

- improve simplification gate — exclude non-code files, create debt issues immediately, auto-clear stale labels (#17980)

## [3.6.213] - 2026-04-09

### Added

- add architectural protection for routines repo + port fixes from closed PRs (#17977)

## [3.6.211] - 2026-04-09

### Fixed

- centralise known bots list so workflow stays current via aidevops update (#17971)

## [3.6.210] - 2026-04-09

### Added

- generate OS-specific routine descriptions with cross-platform footnote (#17970)

## [3.6.209] - 2026-04-09

### Added

- seed core routine descriptions and tracking issues into routines repo (#17967)

### Fixed

- exclude pulse gate comments from consolidation filter (self-referential loop) (#17968)

## [3.6.207] - 2026-04-09

### Added

- add unknown bot detection workflow with auto-issue creation (#17966)

## [3.6.206] - 2026-04-09

### Fixed

- add consolidation label re-evaluation pass before early fill floor (#17964)
- bump nesting depth threshold to 256 to resolve CI proximity warning (#17963)

## [3.6.205] - 2026-04-09

### Fixed

- tighten consolidation filter to exclude operational comments + auto-clear stale labels (#17962)

## [3.6.204] - 2026-04-09

### Added

- run routines repo setup in non-interactive mode (aidevops update) (#17960)

### Changed

- convert if/else to && || chain in run-tests.sh (#17951)

### Fixed

- update dispatch comment jq patterns for ops marker compatibility (#17961)
- redirect progress echo to stderr in _check_ext_files (#17925)
- verify mergedAt before closing issues against PRs (GH#17871) (#17931)

## [3.6.202] - 2026-04-08

### Changed

- Maintenance: add bot noise and operational comment skip rules (#8c, #8d) (#17957)

## [3.6.199] - 2026-04-08

### Fixed

- quote script_path and log paths in systemd unit generation (#17948)

## [3.6.197] - 2026-04-08

### Added

- deterministic blocked-by resolution via cached dependency graph (t1935) (#17953)

### Changed

- fix: remove 2>/dev/null from framework-routing-helper call in cch-canary.sh (#17949)

### Fixed

- check-generator-rules.py argument validation and regex robustness (#17950)

## [3.6.193] - 2026-04-08

### Changed

- Maintenance: add provenance skip markers for quality-debt issues (rule #8b) (#17940)

## [3.6.192] - 2026-04-08

### Fixed

- improve readability of exit code check in test-runtime-registry.sh (#17939)
- simplify --days condition in seo-export-helper.sh for readability (#17938)
- use if blocks for format conversion clarity (#17937)

## [3.6.189] - 2026-04-08

### Changed

- Maintenance: add rule #8a to skip signature footers when reading GH threads (#17932)

## [3.6.187] - 2026-04-08

### Changed

- skip approval gate for maintainer-authored quality-debt issues (#17922)

### Fixed

- memory-pressure-monitor.sh review feedback from PR #17858 (#17926)

## [3.6.185] - 2026-04-08

### Fixed

- improve pulse throughput — reduce dedup TTL, clear dedup on crash, dispatch-first ordering (#17921)
- restore anti-pattern detail and fix routine_id fallback in AGENTS.md (#17919)

## [3.6.184] - 2026-04-08

### Added

- crash-type-aware tier escalation, issue consolidation, and large-file simplification gate (#17918)

## [3.6.182] - 2026-04-08

### Changed

- auto-set assignee on crypto approval (#17888)
- harden _detect_opencode_server curl logic and plugin symlink cleanup (#17884)

### Fixed

- Bash 3.2 compat — replace ${var^} with tr in oauth-pool-helper.sh (#17885)

## [3.6.180] - 2026-04-08

### Security

- protect needs-maintainer-review label on PRs (mirror issue protection) (#17877)

## [3.6.178] - 2026-04-08

### Changed

- remove unauthorized external code, revert unreviewed PRs, harden merge gates (#17868)

## [3.6.168] - 2026-04-08

### Changed

- reduce function complexity in oauth-pool.mjs (#17818)
- Maintenance: update simplification state registry
- feat: aidevops init-routines (#17814)

### Fixed

- _is_task_committed_to_main subject-only matching for tNNN/GH#NNN patterns (#17802)

## [3.6.158] - 2026-04-08

### Changed

- Documentation: add objective tier assignment validation to prevent mis-tagging (t1921) (#17765)
- Refactor: consolidate model tier mappings to single source of truth (#17763)
- Maintenance: update simplification state registry
- Maintenance: tighten pageindex.md agent doc (153→107 lines) (#17760)
- Maintenance: update simplification state registry

## [3.6.157] - 2026-04-07

### Changed

- add task for silent gh auth failure in approval-helper.sh (GH#17754)
- add task for resolve_api_key subshell export bug
- Maintenance: update simplification state registry
- Refactor: decompose opencode-aidevops plugin into focused modules (t1914) (#17752)

### Fixed

- restrict Closes/Fixes keywords to code fix commits only

## [3.6.156] - 2026-04-07

### Added

- add 'diagnose' command to model-accounts-pool (GH#17746) (#17756)
- add PageIndex vectorless RAG skill doc (#17753)

### Changed

- Maintenance: update simplification state registry

## [3.6.155] - 2026-04-07

### Added

- reasoning-tier enrichment for failed worker issues (#17748)

### Changed

- add triage dedup guard to prevent repeated lock/unlock cycles (#17751)
- check open PRs in dedup Layer 4 — prevent duplicate dispatch (#17749)
- Maintenance: update simplification state registry
- Refactor: decompose compute_file_metrics() into language-specific helpers (GH#17713) (#17747)
- Refactor: extract verbose output condition helper (#17745)
- Maintenance: update simplification state registry
- add qlty verification to simplification brief template and code-simplifier (#17741)
- Maintenance: update simplification state registry
- fix: Linux scheduler dual-execution and systemd migration completion (#17730)
- include PID 1 in OpenCode runtime detection (#17736)
- Performance: replace while-read loop with awk in _read_brief_what_section (#17737)
- Maintenance: update simplification state registry

### Fixed

- dedup checks commit messages, not PR bodies — closes go in commits (#17750)
- remove blocking sleep and fix gh pr view exit code in merge pass (#17744)
- add systemd install mode to routine helper (#17739)
- replace $(uname) with $OSTYPE in file_size_bytes for efficiency (#17732)
- tighten conversation-end loop scan wording (#17738)

## [3.6.152] - 2026-04-07

### Changed

- fix remaining TZ=UTC-missing date calls across 3 scripts (#17716)
- Maintenance: update simplification state registry

## [3.6.151] - 2026-04-07

### Changed

- fix _ts_to_epoch() timezone bug causing premature stale recovery (#17710)
- extend complexity scanner to Qlty-scored file types (.py/.mjs/.js/.ts) (#17708)
- remove approval gate from pulse triage dispatch (#17709)
- add briefs and plan for triage gate fix and Linux scheduler completion
- Maintenance: update simplification state registry
- Maintenance: add t1909 brief and TODO entry for install-systemd subcommand (ref:GH#17692)
- CI: add HOL skill-publish validate workflow (#17671)
- Maintenance: update simplification state registry

### Fixed

- avoid stat output pollution and suppress wal pragma output (#17685)

## [3.6.139] - 2026-04-07

### Added

- cascade tier dispatch with tier:simple/standard/reasoning (#17645)
- restore daily full codebase review via CodeRabbit (GH#17640) (#17641)

## [3.6.138] - 2026-04-07

### Changed

- fix ESCAPE clause — 4 backslashes produced 2-char string, SQLite requires 1 (#17638)

### Fixed

- remove claim guard — mismatched comment format rejected every dispatch

## [3.6.136] - 2026-04-07

### Changed

- register colormind-helper.sh in simplification state (depth already 4 ≤ 8) (#17634)

### Fixed

- pass gate immediately when review bot is rate-limited — feedback caught by daily sweeps
- skip nesting-only violations in complexity scan issue creation (GH#17632) (#17633)

## [3.6.135] - 2026-04-07

### Fixed

- reduce review-bot grace period from 4h to 30min — rate-limited bot blocked entire merge pipeline
- eliminate signature gate false positives from TUI flash (#17631)

## [3.6.134] - 2026-04-06

### Added

- claim release on worker failure + lifecycle logging

## [3.6.132] - 2026-04-06

### Fixed

- unpin opencode — root cause was SQLite contention, not version-specific

## [3.6.131] - 2026-04-06

### Added

- merge worker session DB back to shared DB after completion

### Changed

- fix full-loop-helper.sh review feedback from PR #17547 (#17625)

## [3.6.130] - 2026-04-06

### Fixed

- isolate worker SQLite DBs — shared DB with busy_timeout=0 caused silent stream death

## [3.6.129] - 2026-04-06

### Fixed

- pin opencode to 1.3.15 — 1.3.16 stalls mid-session with silent stream death

## [3.6.128] - 2026-04-06

### Fixed

- headless contract V5 — warn workers about 300s watchdog, max 240s waits

## [3.6.127] - 2026-04-06

### Fixed

- version guard runs every dispatch, not just on canary cache miss

## [3.6.126] - 2026-04-06

### Fixed

- watchdog monitors continuously — previous design exited after first activity, missing mid-session stalls

## [3.6.125] - 2026-04-06

### Fixed

- version guard reinstalls pinned opencode if drifted — unknown process keeps upgrading to 1.3.17
- move canary before dispatch claim — failure no longer triggers backoff or blocks re-dispatch

## [3.6.124] - 2026-04-06

### Changed

- broaden signature gate regex to match all footer variable patterns (#17623)

### Fixed

- canary uses sonnet (verified working) — haiku model name not in 1.3.16 registry

## [3.6.123] - 2026-04-06

### Changed

- add canary smoke test and two-phase activity watchdog (#17624)
- reduce nesting depth in cch-traffic-monitor.sh (#17619)
- tighten completion detection in JSON parsing block (#17621)

### Fixed

- update safety-policy-check to find deny rules in extracted Python file (#17622)

## [3.6.122] - 2026-04-06

### Changed

- Maintenance: bump opencode pin from 1.3.15 to 1.3.16 — bisect confirmed safe
- parse OpenCode token aggregates via pipe-delimited stats (#17612)
- Refactor: extract command defs and Python settings to reduce nesting depth (GH#17559) (#17620)
- fix now_ms fallback and add WAL cleanup trap in opencode-db-archive (#17618)
- propagate domain generator failures in orchestrator (#17614)
- use DISPATCH_COMMENT_MAX_AGE as default for STALE_ASSIGNMENT_THRESHOLD_SECONDS (#17613)
- deduplicate oauth endpoint constants in pool ops (#17617)
- use github.paginate for full comment dedup in nmr-hold-comment (#17610)
- harden tabby fix-shell YAML patching without PyYAML (#17615)
- pin opencode-ai to 1.3.15 to prevent auto-upgrade to broken 1.3.17 (#17609)

### Fixed

- restore provider delegation for CLI helpers (GH#17600) (#17611)

## [3.6.119] - 2026-04-06

### Changed

- align stale assignment TTL with dispatch comment TTL (1800s) (#17572)
- reduce nesting depth in oauth-pool-helper.sh from 109 to 3 (#17570)
- add code scaffolding requirement to plans.md Save Flow
- fix profile-readme session hours hardcoded to ~/Git/aidevops (#17568)
- Refactor: reduce nesting depth in generate-claude-commands.sh (#17569)
- decompose cmd_fix_shell() into focused helpers (#17555)

### Fixed

- track logind sessions by ID to avoid hostname matching (GH#17551) (#17566)

## [3.6.118] - 2026-04-06

### Fixed

- prevent set -e from aborting release on git ls-remote exit code 2 (#17554)

## [3.6.100] - 2026-04-05

### Fixed

- add exact close-reference verification to has_open_pr() (#17435)
- consistent persistent label, LLM stall detection, test suite, release preflight (t1890) (#17437)
- remove time_total from curl write-out to fix http_code extraction (#17439)

## [3.6.98] - 2026-04-05

### Changed

- preserve local script edits + fix OpenCode relative paths (#17421)
- Maintenance: fix version references to 3.6.97 (missed in #17425) (#17426)

### Fixed

- parse probe_provider HTTP code trailer (GH#17427) (#17430)
- improve detect_default_shell() with reliable system query (#17424)
- add zero-debt guard to _complexity_llm_sweep_due (GH#17422) (#17423)
- add PID file guard to scan mode to prevent multiple instances (GH#17415) (#17418)
- warn when deployed scripts differ from canonical source (GH#17414) (#17417)
- add PID file guard to daemon mode to prevent multiple instances (GH#17408) (#17416)

## [3.6.97] - 2026-04-05

### Fixed

- `_complexity_llm_sweep_due` in `pulse-wrapper.sh` missing zero-debt guard; when debt is zero, `0 < 0 = false` falls through to "sweep due" triggering false-positive stall issues (GH#17422)

## [3.6.94] - 2026-04-05

### Fixed

- `_install_pulse_systemd` missing PATH env var causes workers to exit 127 on Linux; add `Environment=PATH=...` to service unit matching launchd plist behavior (GH#17405)
- `_install_pulse_systemd` timer stalls on mid-session install due to missing `OnActiveSec`; add `OnActiveSec=10s` to bootstrap first service run (GH#17405)

## [3.6.89] - 2026-04-04

### Fixed

- `aidevops update` now regenerates existing systemd service files in non-interactive mode — fixes broken service files from GH#17369 not reaching users via `aidevops update` (#17382)

## [3.5.840] - 2026-04-03

### Changed

- Tightened glm-ocr.md agent doc (79→75 lines) — moved limitations to Quick Reference, consolidated bash blocks, replaced model comparison table with decision table (#16324)

## [3.5.829] - 2026-04-03

### Changed

- Tightened hyperdrive-patterns.md agent doc (125→115 lines) — consolidated redundant SET examples in Connection Pooling section; zero information loss (#16441)

## [3.5.827] - 2026-04-03

### Changed

- Tightened git-security.md agent doc (114→108 lines) — removed redundant frontmatter defaults, out-of-scope auth examples, and redundant tool mention; zero information loss (#16442)

## [3.5.784] - 2026-04-03

### Changed

- Tightened toon.md agent doc (94→80 lines) — removed redundant Format Examples section (inline in Quick Reference), renamed section header; zero information loss (#15872)

## [3.5.694] - 2026-04-02

### Changed

- Tightened github-actions.md agent doc (79→69 lines) — removed redundant Workflow Behavior section, condensed CODACY_API_TOKEN setup steps (#15899)

## [3.5.636] - 2026-04-02

### Fixed

- Fix broken chapter links in production-video.md index — corrected 9 paths from `video/NN-*.md` to `production-video-NN-*.md` (#15684)

## [3.5.635] - 2026-04-02

### Changed

- Tightened changelog.md agent doc (66→59 lines) — compressed prose, merged redundant sections, zero content loss (#15672)

## [3.5.596] - 2026-04-02

### Changed

- plan Linux/WSL2 platform support — brief and TODO entry

### Fixed

- make changelog entries self-explanatory by resolving task IDs (#15392)

## [3.5.555] - 2026-04-01

### Changed

- Maintenance: claim t1734
- Maintenance: claim t1733

### Fixed

- resilient token rotation — wait instead of crashing on exhaustion (#15183)

## [3.5.554] - 2026-04-01

### Changed

- Maintenance: claim t1732
- Maintenance: claim t1731

### Fixed

- bypass broken select subprocess for model selection (#15181)

## [3.5.553] - 2026-04-01

### Changed

- Maintenance: claim t1730
- Maintenance: claim t1729
- Maintenance: claim t1728
- Maintenance: claim t1727
- Maintenance: claim t1726
- Maintenance: claim t1725
- Maintenance: claim t1724
- Maintenance: claim t1723
- Maintenance: claim t1722
- Maintenance: claim t1721
- Maintenance: claim t1720
- Maintenance: claim t1719
- Maintenance: claim t1718
- Maintenance: claim t1717
- Maintenance: claim t1716
- Maintenance: claim t1715

### Fixed

- isolate supervisor backoff from worker dispatch (#15167)

## [3.5.552] - 2026-04-01

### Fixed

- activity watchdog exit code race condition (#15120)

## [3.5.551] - 2026-04-01

### Fixed

- isolate headless worker auth via XDG_DATA_HOME (#15114)

## [3.5.550] - 2026-04-01

### Fixed

- stop false provider backoff from local/worker failures (#15108)

## [3.5.549] - 2026-04-01

### Fixed

- stop headless workers from rotating shared OAuth token (#15099)

## [3.5.548] - 2026-04-01

### Fixed

- normalize expired cooldowns in MJS inject functions (#15098)

## [3.5.547] - 2026-04-01

### Fixed

- pre-dispatch backoff check — don't launch workers on dead providers (#15097)
- align output format fields with mission-orchestrator expectations (#14863)

## [3.5.546] - 2026-04-01

### Fixed

- detect and kill stalled workers on rate-limited providers (#15086)

## [3.5.545] - 2026-04-01

### Added

- deterministic merge pass — auto-merge ready PRs every cycle (#15080)

## [3.5.544] - 2026-04-01

### Changed

- Maintenance: claim t1714
- Documentation: tighten wrangler-patterns.md — remove duplication with sibling files (#13672)
- Documentation: tighten cloudron-server-ops-skill.md (142→118 lines, GH#13704) (#13716)
- Documentation: tighten revenuecat.md agent doc (158 → 152 lines) (#13748)
- Documentation: tighten concurrency.md agent doc (221 -> 169 lines) (#13749)
- Documentation: tighten feature-slicing migration.md (159→148 lines, regression fix) (#13761)
- Documentation: tighten drizzle.md (132→122 lines) (#13770)
- Documentation: tighten cro-chapter-25.md — remove structural noise and redundant prose (#13863)
- Documentation: tighten meta-ads-foundations-algorithm.md — remove structural noise (#13898)
- Documentation: tighten CRO chapter 02 — compress prose, preserve all knowledge (#13966)
- Documentation: tighten video-higgsfield-ui.md (188→158 lines) — remove redundant CLI Options table, compress prompt tips and prose (#14049)
- Documentation: tighten hexagonal.md 181→160 lines — flatten mermaid nesting, compress code blocks, remove redundant path comments (GH#14040) (#14061)
- Documentation: tighten playwright-emulation.md (175→153 lines) — merge config blocks, consolidate touch into options, remove redundant multi-device recipe (#14062)
- Documentation: tighten security.md (106→80 lines, 25% reduction) (#14086)
- Documentation: tighten agent-browser.md (170→161 lines) — merge Sessions+Wait sections, fold iOS env vars into code block, move License to Quick Reference (#14115)
- Documentation: tighten hashline-edit-format.md (139→135 lines, zero knowledge loss) (#14127)
- Documentation: tighten research.md (113→106 lines) — clarify section semantics, compact sufficiency test (#14159)
- Documentation: tighten sandbox-patterns.md — remove structural noise, preserve all knowledge (#14161)
- Documentation: tighten serper.md (114→101 lines) — DRY curl headers, reorder by importance (#14188)
- Documentation: tighten turborepo.md (137→122 lines) (#14205)
- Maintenance: tighten bash-compat.md agent doc (105→77 lines) (#14221)
- Documentation: tighten axe-cli.md (114→102 lines) — merge buttons into keyboard section, compress code comments, remove redundant Quick Reference lines (#14266)
- Documentation: tighten smart-placement.md (90→79 lines) and deduplicate gotchas (87→72 lines) (#14301)
- Documentation: tighten hyperdrive-patterns.md — remove structural noise, preserve all knowledge (#14376)
- Documentation: tighten r2-gotchas.md — remove structural noise, merge common errors into sections (94→82 lines) (#14377)
- Documentation: tighten budget-analysis.md — remove structural noise, compress prose (63→50 lines) (#14396)
- Documentation: tighten pages-functions.md — compress prose, fix See Also links (57→49 lines) (#14432)
- Refactor: split _install_pulse_launchd into focused subfunctions (#14493)
- Documentation: tighten extraction-workflow.md prose without knowledge loss (#14506)
- Documentation: tighten es2016-es2017.md reference doc (#14508)
- Documentation: tighten Stagehand benchmark scripts agent doc (#14537)
- Documentation: tighten Amazon SES provider guide (GH#14007) (#14540)
- Documentation: tighten model-routing.md (135→111 lines, zero info loss) (#14555)
- Documentation: tighten services.md prose (7.6% byte reduction, zero knowledge loss) (#14556)
- Documentation: tighten app-dev-testing.md agent doc (131→115 lines) (#14563)
- Documentation: tighten ahrefs integration quick reference (#14568)
- Documentation: tighten email sequences framework agent doc (#14569)
- Documentation: tighten toon.md - remove redundant description line (#14583)
- Documentation: tighten durable-objects.md and fix broken internal links (#14584)
- Maintenance: tighten agent doc legal.md (128→86 lines) (#14597)
- Maintenance: merge cheatsheet-queries.md into queries.md, remove duplicate (#14600)
- Documentation: tighten LinkedIn Content Subagent agent doc (#14640)
- Documentation: tighten api-shield-patterns.md (127→101 lines) (#14641)
- Documentation: tighten browser-benchmark.md (125 → 86 lines) (#14667)
- Maintenance: tighten agent sources doc (#14684)
- Maintenance: tighten conversation starter prompt flow (#14689)
- Documentation: tighten mutations cheatsheet (65→56 lines) (#14691)
- Maintenance: tighten campaign launch checklist (#14699)

### Fixed

- add session-level account affinity to prevent cross-session token overwrites (t1714) (#15079)
- address PR #14278 review feedback on maintainer-gate.yml (#14443)
- handle missing paths during setup backup rotation (#14632)

## [3.5.543] - 2026-04-01

### Changed

- Maintenance: bump version to 3.5.542
- Maintenance: tighten content/editor.md agent doc (GH#14243) (#15064)

## [3.5.541] - 2026-04-01

### Changed

- Maintenance: add Claude CLI alignment comments to oauth-pool-helper.sh (#15063)

## [3.5.540] - 2026-04-01

### Changed

- Maintenance: update simplification state

### Fixed

- break orphaned-assignment deadlock and fix silent prefetch failures (GH#15060) (#15058)

## [3.5.539] - 2026-04-01

### Changed

- Maintenance: claim t1713
- Documentation: tighten agent doc Git Worktree Workflow (#14816)
- Maintenance: claim t1712
- Documentation: tighten security-deps command doc (GH#14991)
- Documentation: tighten memory-audit.md command doc (52→32 lines)
- Documentation: tighten email-design-test.md (110 → 53 lines)
- Documentation: tighten glm-ocr.md agent doc (GH#14181)
- Maintenance: tighten Cloudflare Zaraz agent doc (110→102 lines)
- Documentation: tighten xcodebuild-mcp.md agent doc
- Documentation: tighten cold-outreach.md agent doc
- Documentation: tighten feature.md agent doc (112->80 lines, 11% byte reduction)
- Documentation: tighten self-improvement.md agent doc (GH#14450)
- Documentation: tighten landing page structure framework (GH#14845)
- Documentation: tighten GEO strategy guidance (GH#14842)
- Documentation: clarify skill-scanner security override (GH#14833)
- Documentation: tighten skill-scanner agent doc (GH#14833)
- Documentation: tighten api-integrations.md — fix broken links, consolidate redundant columns
- Documentation: tighten ddos-gotchas.md (116 -> 94 lines, 8% byte reduction)
- Documentation: tighten dspyground.md agent doc (116 → 105 lines)
- Documentation: tighten workers-ai.md (116 -> 15 lines, 87% reduction)
- Documentation: tighten youtube-script.md command doc (61→49 lines)
- Maintenance: record Playwright doc simplification state
- Documentation: tighten playwright.md quick reference
- Maintenance: track GH#14295 simplification state
- Documentation: align email sequence pattern references
- Documentation: tighten api-key-management.md (122 → 54 lines, 56% reduction)
- Documentation: improve email sequence chapter navigation
- Documentation: tighten bot-management-patterns guidance
- Documentation: tighten and restructure Agents SDK gotchas (recheck)
- Documentation: tighten ranking-opportunities.md (123→91 lines)
- Documentation: tighten email-campaign.md (123→105 lines)
- Maintenance: tighten instantly.md agent doc (71→61 lines) (#14678)

### Fixed

- resolve broken aidevops CLI symlink and add to non-interactive setup (#15057)
- redirect _install_beads_node_tools() output to stderr

## [3.5.538] - 2026-03-31

### Changed

- Documentation: tighten model-specific subagent routing guide (#15012)

## [3.5.537] - 2026-03-31

### Changed

- Documentation: tighten cro-chapter-24.md from 123 to 54 lines (#14712)

## [3.5.536] - 2026-03-31

### Added

- clarify chromium debug routing handoffs (#15006)
- add chromium-debug-use skill and local CDP helper (#15007)

## [3.5.535] - 2026-03-31

### Added

- add chromium-debug-use skill and local CDP helper (#15007)

## [3.5.534] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.532] - 2026-03-31

### Changed

- Documentation: tighten SRO Grounding agent doc (GH#14210) (#14919)
- Maintenance: claim t1711

## [3.5.531] - 2026-03-31

### Changed

- Documentation: tighten encryption stack overview (#14526)

## [3.5.530] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.529] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.528] - 2026-03-31

### Fixed

- count headless worker wrappers in pulse (#14955)

## [3.5.527] - 2026-03-31

### Changed

- Documentation: tighten LeadsForge agent doc (105→83 lines) (#14920)
- Maintenance: add chromium-debug-use follow-up planning

## [3.5.526] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.525] - 2026-03-31

### Changed

- Maintenance: claim t1710
- Maintenance: claim t1709
- Maintenance: claim t1708
- Maintenance: claim t1707
- Maintenance: claim t1706

## [3.5.524] - 2026-03-31

### Changed

- Documentation: tighten Hyperdrive agent doc (GH#14399) (#14900)
- Documentation: tighten Socket MCP agent doc (#14882)
- Documentation: tighten fallback-chains.md agent doc (GH#14190) (#14878)

### Fixed

- harden deterministic pulse fill floor counts (#14840)

## [3.5.523] - 2026-03-31

### Changed

- Documentation: tighten Hyperdrive agent doc (GH#14399) (#14900)
- Documentation: tighten Socket MCP agent doc (#14882)
- Documentation: tighten fallback-chains.md agent doc (GH#14190) (#14878)

### Fixed

- harden deterministic pulse fill floor counts (#14840)

## [3.5.522] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.521] - 2026-03-31

### Fixed

- backfill simplification state before complexity scan (GH#14841) (#14846)

## [3.5.520] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.519] - 2026-03-31

### Changed

- Documentation: tighten worker-efficiency protocol prompt (GH#14810) (#14821)

## [3.5.518] - 2026-03-31

### Changed

- Documentation: tighten datasets.md agent doc wording (#14819)
- Documentation: tighten worker-efficiency-protocol.md (122→120 lines, 12% byte reduction) (#14723)
- Maintenance: tighten orbstack.md agent doc (121→75 lines) (#14746)
- Documentation: tighten datasets.md agent doc (121→101 lines) (#14754)
- Documentation: tighten email-verification.md agent doc (121 -> 95 lines) (#14757)
- Maintenance: tighten pre-edit.md agent doc (118 -> 80 lines) (#14778)
- Maintenance: tighten git-security.md agent doc (118 -> 95 lines) (#14780)
- Documentation: tighten skill-scanner.md (118 -> 98 lines) (#14784)
- Documentation: tighten geo-strategy.md agent doc (118 -> 106 lines) (#14785)
- Documentation: tighten heygen-skill.md index — remove verbose sections, use tables (#14786)
- Documentation: tighten list-todo.md (117 -> 62 lines) (#14793)
- Documentation: tighten landing-page-structure agent doc (117 -> 103 lines) (#14795)

## [3.5.517] - 2026-03-31

### Changed

- Documentation: tighten api-shield-gotchas.md (51 -> 46 lines) (#14776)

## [3.5.516] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.515] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.514] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.513] - 2026-03-31

### Changed

- Documentation: tighten chore branch workflow guidance (#14722)
- Documentation: tighten workers-patterns.md — add context, deduplicate deployment commands (#14724)

## [3.5.512] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.511] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.510] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.509] - 2026-03-31

### Changed

- Documentation: tighten bot-management-patterns.md (125→113 lines) (#14698)

## [3.5.508] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.507] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.506] - 2026-03-31

### Changed

- Maintenance: tighten Claude-Flow comparison doc (#14688)

## [3.5.504] - 2026-03-31

### Changed

- Maintenance: tighten aidevops-opencode plugin architecture doc (#14682)

## [3.5.503] - 2026-03-31

### Fixed

- restore Tabby profile sync on Python 3.9 (#14680)

## [3.5.502] - 2026-03-31

### Changed

- Maintenance: tighten jujutsu.md agent doc (125→90 lines) (#14665)

## [3.5.501] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.500] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.499] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.498] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.497] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.496] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.495] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.494] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.493] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.492] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.491] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.490] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.489] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.488] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.487] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.486] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.485] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.484] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.483] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.482] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.481] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.480] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.479] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.478] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.477] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.476] - 2026-03-31

### Changed

- Documentation: tighten workerd.md — merge intro sections, compress to table, fix See Also links (52→34 lines) (#14538)
- Documentation: tighten workerd.md — merge intro sections, compress to table, fix See Also links (52→34 lines) (#14538)

### Fixed

- refill underfilled pulse slots during active monitoring (#14498)

## [3.5.475] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.474] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.473] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.472] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.471] - 2026-03-31

### Changed

- Documentation: restore explanatory intros in es2016-es2017.md (#14504)

## [3.5.470] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.469] - 2026-03-31

### Changed

- Documentation: tighten AEO/GEO content pattern wording (#14496)

## [3.5.468] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.467] - 2026-03-31

### Changed

- Maintenance: tighten aeo-geo-patterns.md headings and MD031 compliance (#14488)

## [3.5.466] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.465] - 2026-03-31

### Changed

- Version bump and maintenance updates

## [3.5.464] - 2026-03-30

### Changed

- Documentation: tighten SKILL-SCAN-RESULTS.md — collapse duplicate scan rows, compress prose (68→37 lines) (#14417)

### Fixed

- address PR #14352 review feedback on agents-sdk-gotchas (#14461)

## [3.5.463] - 2026-03-30

### Changed

- Documentation: tighten mac.md — merge sections, remove structural noise (93→50 lines) (#14375)
- Documentation: tighten score-responses.md command doc (#14364)
- Documentation: tighten infraforge outreach agent guidance (#14353)
- Documentation: tighten Agent SDK gotchas guidance (#14352)
- Documentation: tighten sandbox.md — merge architecture into header, fix broken links (GH#14293) (#14299)
- Documentation: tighten workerd-patterns.md — add context line, fix broken link (#13991)
- Documentation: tighten meta-ads-creative-frameworks.md headings and structure (GH#13965) (#13997)
- Documentation: tighten CQRS & Domain Events agent doc (191→183 lines) (#14000)
- Documentation: tighten campaign launch checklist (175→144 lines) (#14004)

### Fixed

- clear expired cooldowns during pool reads (#14341)
- preserve multiline health dashboard sections (#11001) (#14328)
- reduce secret scan and npm audit noise (#14255)
- add null-safety for missing .mcp key in migrations.sh (GH#14220) (#14237)

## [3.5.462] - 2026-03-30

### Fixed

- tolerate missing mcp object in jq migration (#14244)

## [3.5.461] - 2026-03-30

### Fixed

- guard legacy overwrite helper usage (#14236)

## [3.5.460] - 2026-03-30

### Changed

- Version bump and maintenance updates

## [3.5.459] - 2026-03-30

### Fixed

- harden unattended worker progress under provider limits (#14219)

## [3.5.458] - 2026-03-30

### Changed

- Documentation: tighten langflow.md (162→153 lines) — DRY install steps, merge API sections, proper autolinks (#14187)

## [3.5.457] - 2026-03-30

### Changed

- Documentation: tighten onboarding wizard guide for GH#13999 (#14141)

## [3.5.456] - 2026-03-30

### Added

- seed mission-control init and improve self-activity triage (#14126)

### Changed

- Documentation: tighten sales emails analysis language (#14139)
- Documentation: tighten ahrefs.md (114→109 lines) — DRY auth headers, reorder by importance (#14140)
- Documentation: tighten postgres-drizzle-skill.md (160→88 lines, 45% reduction) (#14113)
- Maintenance: claim t1705

## [3.5.455] - 2026-03-30

### Changed

- Documentation: tighten voice-ai-models.md (154→147 lines) — compress Pick lines, collapse GPU table, remove formatting noise (#14038)
- Documentation: tighten hexagonal.md 183→181 lines, zero information loss (GH#13970) (#13986)
- Documentation: tighten pages-functions-patterns.md (173→171 lines) (#13990)
- Documentation: tighten playwright-emulation.md prose and structure (#13987)
- Documentation: tighten Higgsfield UI Automator agent doc (#13988)
- Documentation: add star history chart to README
- Maintenance: release v3.5.454
- Documentation: tighten hexagonal.md 186→183 lines, zero information loss (GH#13933) (#13957)
- Maintenance: tighten workerd-patterns.md, remove redundant prose (#13960)
- Documentation: tighten playwright-emulation.md (GH#13935) (#13952)

### Fixed

- restore automatic OpenCode session title sync (#14074)

## [3.5.443] - 2026-03-30

### Changed

- Maintenance: update marketplace.json for v3.5.442
- Maintenance: release v3.5.442
- Maintenance: bump version to 3.5.442
- Documentation: tighten pages-functions-patterns.md (182→178 lines) (#13929)

## [3.5.438] - 2026-03-30

### Changed

- Version bump and maintenance updates

## [3.5.410] - 2026-03-30

### Changed

- Maintenance: bump version to 3.5.407
- Documentation: tighten mission-orchestrator.md — merge duplicate dispatch blocks, normalize unicode, compress prose (#13841)
- Documentation: tighten email-composition.md — remove structural noise and redundancy (158 → 144 lines) (#13837)

## [3.5.373] - 2026-03-30

### Changed

- Maintenance: bump version to 3.5.372
- Documentation: GH#13581: tighten pages-patterns.md, remove redundant prose (#13595)

## [3.5.369] - 2026-03-30

### Changed

- Documentation: tighten pdf/overview.md (149→74 lines, remove redundant prose/examples) (#13510)
- Maintenance: bump version to 3.5.368
- Documentation: tighten email-providers.md (165→157 lines) (#13570)
- Documentation: tighten fly-io.md agent doc (GH#13579, 140→135 lines) (#13596)

## [3.5.366] - 2026-03-30

### Changed

- Maintenance: release v3.5.365
- Maintenance: update simplification state registry
- Maintenance: release v3.5.364
- Documentation: tighten fly-io.md agent doc (GH#13556, 151→140 lines) (#13563)
- Documentation: tighten services.md prose — compress verbose phrasing, preserve all content (#13529)
- Documentation: tighten sql-migrations.md (205 → 197 lines, add no-tx convention) (#13485)
- Documentation: tighten production-audio.md (151→139 lines, remove redundant pipeline block/checklist) (#13490)
- Maintenance: tighten humanise.md - compress YAML description and remove redundant inline example (#13522)
- Documentation: tighten management.md Quality Management Specification (GH#13060) (#13528)
- Maintenance: GH#12987 tighten bing-webmaster-tools.md (163→108 lines) (#13537)
- Maintenance: release v3.5.363
- Maintenance: update simplification state registry
- Documentation: tighten aidevops-opencode plugin architecture doc (165→109 lines) (#13553)
- Maintenance: update simplification state registry
- Maintenance: bump version to 3.5.361
- Maintenance: release v3.5.360
- Maintenance: GH#12978 tighten dns-providers.md agent doc (164→141 lines) (#13548)
- Maintenance: GH#12981 tighten wiki-update workflow doc (#13541)
- Documentation: tighten smime-setup.md agent doc (GH#12979) (#13546)
- Documentation: GH#12989: tighten Advantage+ Campaigns agent doc (#13535)
- Maintenance: release v3.5.356
- Maintenance: release v3.5.355
- Maintenance: release v3.5.354
- Documentation: tighten email-health-check.md (149→133 lines) (#13487)
- Documentation: tighten browser-automation.md — merge intro lines, remove misplaced setup ref (140→136 lines) (#13488)
- Documentation: tighten email-testing.md (149→128 lines) — merge CSS/engine tables, drop redundant tool comparison (#13491)
- Documentation: tighten pages-patterns.md (149→132 lines, flatten Best Practices subsections) (#13492)
- Maintenance: release v3.5.353
- Documentation: tighten autogen.md (148→140 lines) (#13493)
- Maintenance: release v3.5.352
- Documentation: tighten production-audio.md (151→139 lines, remove redundant pipeline block/checklist) (#13478)
- Documentation: tighten security-analysis.md — merge MCP section into Integrations (151→142 lines) (#13467)
- Documentation: tighten imessage.md (155→148 lines) (#13468)
- Documentation: tighten migration.md (197→165 lines, remove redundant phase table/mapping dupes) (#13466)
- Maintenance: update simplification state registry
- Maintenance: tighten cro-chapters.md index (GH#13398) (#13457)

## [3.5.362] - 2026-03-30

### Changed

- Maintenance: update simplification state registry
- Maintenance: bump version to 3.5.361

## [3.5.358] - 2026-03-30

### Changed

- Documentation: GH#12989: tighten Advantage+ Campaigns agent doc (#13535)

## [3.5.357] - 2026-03-30

### Changed

- Maintenance: release v3.5.356

## [3.5.353] - 2026-03-30

### Changed

- Documentation: tighten flowcharts.md (161→134 lines, -17%, GH#13174) (#13523)

## [3.5.344] - 2026-03-30

### Changed

- Documentation: tighten architecture.md prose (157→124 lines, zero knowledge loss) (#13445)
- Documentation: tighten session-manager.md (135→105 lines, GH#13438) (#13443)
- Documentation: tighten ai-writing-detection.md prose (GH#13423) (#13444)
- Documentation: tighten security-analysis.md agent doc (164→151 lines) (#13442)

## [3.5.339] - 2026-03-30

### Changed

- Maintenance: release v3.5.338

## [3.5.335] - 2026-03-30

### Changed

- Documentation: tighten image-seo.md — collapse duplicate batch workflow (151→133 lines) (#13424)
- Documentation: tighten cloudron-app-publishing-skill.md (150→111 lines, 26% reduction) (#13426)
- Maintenance: tighten content/optimization.md agent doc (148→135 lines) (#13425)
- Documentation: GH#13128: tighten session-manager.md (156→135 lines) (#13412)
- Documentation: tighten autogen.md — remove redundant prose, trim verbose comments (#13417)
- Maintenance: tighten agent-testing.md (151→138 lines) (#13416)

## [3.5.332] - 2026-03-30

### Changed

- Documentation: tighten architecture.md prose (164→157 lines, zero knowledge loss) (#13407)

## [3.5.319] - 2026-03-29

### Changed

- Documentation: tighten Favicon Debugger agent doc prose (#13302)
- Maintenance: release v3.5.318
- Documentation: tighten programmatic-seo.md prose (GH#13239) (#13301)
- Documentation: GH#13240 tighten cro-chapter-01.md prose (145→117 lines, all knowledge preserved) (#13294)

### Fixed

- add signature footer gate to plugin quality hooks (GH#12805) (#13303)

## [3.5.318] - 2026-03-29

### Fixed

- add signature footer gate to plugin quality hooks (GH#12805) (#13303)

## [3.5.314] - 2026-03-29

### Changed

- Documentation: GH#13238 tighten app-dev-backend.md prose (145→113 lines) (#13293)
- Documentation: tighten ios-simulator-mcp.md prose (142→121 lines, GH#13264) (#13299)
- Documentation: GH#13246 tighten d1-patterns.md prose (#13296)
- Documentation: GH#13245: tighten context-builder.md prose (144→130 lines) (#13297)
- Documentation: tighten workers-for-platforms-gotchas.md prose (141→115 lines) (#13291)
- Documentation: tighten email-design-test.md prose (GH#13272) (#13292)

### Fixed

- preserve aidevops plugin registration in opencode.json (#13298)

## [3.5.312] - 2026-03-29

### Changed

- Refactor: separate universal prompt rules from aidevops-specific guidance (#13228)
- Maintenance: update simplification state registry

## [3.5.311] - 2026-03-29

### Changed

- Maintenance: update simplification state registry

### Fixed

- use atomic JSON writes to prevent config truncation on crash (#13181)

## [3.5.297] - 2026-03-29

### Changed

- Documentation: tighten architecture.md prose without knowledge loss (#13116)

### Fixed

- show elapsed time and 0 tokens for pulse bash routine (GH#13099) (#13117)

## [3.5.281] - 2026-03-29

### Changed

- Documentation: tighten image-understanding.md — merge redundant model tables, fold Gemini note into comment (#13068)

## [3.5.277] - 2026-03-29

### Fixed

- reject non-project dirs, add --no-session for standalone callers (GH#13046) (#13058)

## [3.5.274] - 2026-03-29

### Changed

- Maintenance: release v3.5.273
- Documentation: tighten code-simplifier.md agent doc (200→198 lines) (#13033)

### Fixed

- Linux compat — remove PPID gate, broaden session detection, robust version (GH#13012) (#13021)

## [3.5.270] - 2026-03-29

### Changed

- Documentation: tighten compare-models.md (189→172 lines, GH#12852) (#13017)
- Documentation: GH#12688: tighten ad-creative-chapter-09.md (#13015)

## [3.5.147] - 2026-03-29

### Changed

- Maintenance: update simplification state registry

### Fixed

- add zero-agent guard to prevent OpenCode crash (#12615)

## [3.5.1] - 2026-03-28

### Fixed

- detect stale Homebrew install during aidevops update (GH#11470) (#12106)

## [3.5.0] - 2026-03-28

### Changed

- Refactor: flatten remaining nested dirs in tools/ (#12107)

## [3.4.193] - 2026-03-28

### Changed

- Refactor: flatten remaining nested dirs in tools/ (#12107)

## [3.4.0] - 2026-03-28

### Changed

- Refactor: merge Social-Media into Content, Sales+Marketing into Marketing-Sales (#11372)
- Maintenance: update simplification state registry

## [3.3.0] - 2026-03-28

### Changed

- Refactor: merge Video into Content, Accounts into Business (#11347)
- Documentation: tighten opencode-github.md from 328 to 192 lines (41% reduction) (#11349)
- Refactor: merge Video into Content, Accounts into Business

## [3.2.9] - 2026-03-28

### Changed

- Refactor: complete .agents/ structure cleanup (#11304)
- Documentation: simplify UGC & Video Scripts agent doc (439→350 lines) (#11297)
- Maintenance: update simplification state registry

## [3.2.7] - 2026-03-28

### Fixed

- always clean stale files during agent deployment (#11288)

## [3.2.0] - 2026-03-28

### Changed

- Version bump and maintenance updates

## [3.1.442] - 2026-03-28

### Changed

- Maintenance: raise simplification open-issue cap from 100 to 500 (#11272)
- Refactor: reorganise .agents/ structure for scalability (#11127)
- Maintenance: raise simplification scan rate from 5 to 200 issues per run (#11126)
- Documentation: codify .agents/ architecture conventions for scalability (#11124)

### Fixed

- run complexity scan every pulse cycle (15 min) instead of daily (#11271)

## [3.1.439] - 2026-03-28

### Fixed

- wire cross-machine claim lock into deterministic dedup guard (GH#11086) (#11121)

## [3.1.315] - 2026-03-27

### Fixed

- remove 500-line size gate from md simplification scan (t1679) (#6879)

## [3.1.310] - 2026-03-27

### Changed

- Refactor: terse pass on build.txt and AGENTS.md — compress prose without losing rules (#6868)

## [3.1.289] - 2026-03-27

### Added

- add Tabby terminal profile generator from repos.json (#6786)

## [3.1.154] - 2026-03-25

### Changed

- Version bump and maintenance updates

## [3.1.106] - 2026-03-25

### Added

- extend complexity scan to .md agent docs, daily interval, longest-first (#5693)

### Fixed

- clarify advisory output string concatenation (PR #5689 follow-up) (#5691)
- key commands shows 'aidevops security' not 'aidevops security scan'

## [3.1.104] - 2026-03-25

### Changed

- Documentation: add asc-cli dependency check and update web apps section (#5690)

## [3.1.94] - 2026-03-24

### Changed

- Refactor: reduce function complexity in oauth-pool-helper.sh (GH#5643) (#5654)

## [3.1.89] - 2026-03-24

### Changed

- Refactor: disable proactive refresh, keep as commented-out option (#5613)

## [3.1.88] - 2026-03-24

### Fixed

- handle 401/403 (server-side token revocation) in OAuth pool with auto-refresh (#5612)

## [3.1.80] - 2026-03-23

### Changed

- Maintenance: add OpenCode to NPM_TOOLS with bun/npm auto-detection (#5570)

### Fixed

- add cooldown check to oauth-pool fallback account selection (#5552) (#5567)

## [3.1.79] - 2026-03-23

### Fixed

- inject OAuth tokens via env vars — works on all OpenCode versions (#5561)

## [3.1.78] - 2026-03-23

### Added

- add aidevops opencode-sandbox command for isolated version testing (#5548)

## [3.1.77] - 2026-03-23

### Changed

- Maintenance: pin OpenCode to 1.2.27 — versions >1.2.27 break OAuth (#5547)

## [3.1.76] - 2026-03-23

### Fixed

- Homebrew wrapper prefers git repo aidevops.sh over installed snapshot (#5545)

## [3.1.75] - 2026-03-23

### Fixed

- correct OAuth setup docs — opencode auth login is API key only (#5544)

## [3.1.74] - 2026-03-23

### Fixed

- npm wrapper prefers git repo aidevops.sh over bundled copy (#5543)

## [3.1.73] - 2026-03-23

### Changed

- Maintenance: remove opencode-antigravity-auth plugin on update (#5542)

## [3.1.72] - 2026-03-23

### Fixed

- pool injection idle status + headless dispatch timing race (#5541)
- restore cmd_rotate (auth.json), cmd_status, cmd_assign_pending lost in PR #5535 merge (#5536)

## [3.1.71] - 2026-03-23

### Changed

- Documentation: mention @auth-troubleshooting agent and free model fallback in README (#5539)

## [3.1.70] - 2026-03-23

### Changed

- Refactor: move auth troubleshooting to subagent, pointer in AGENTS.md (#5538)

## [3.1.69] - 2026-03-23

### Added

- add status/assign-pending commands and auth troubleshooting docs (#5537)

## [3.1.68] - 2026-03-23

### Added

- add aidevops model-accounts-pool CLI command with rotate and reset-cooldowns (#5535)

## [3.1.63] - 2026-03-22

### Added

- add process-approved command to draft-response-helper

### Changed

- Maintenance: claim t1556

### Fixed

- use post-action timestamp for self-consumption loop guard (#5518)
- capture gh api error output in draft-response subscription warning (GH#5511) (#5514)
- simplify draft_responses feature flag to default-true pattern (GH#5508) (#5513)
- simplify draft_responses feature flag check per Gemini review (GH#5492) (#5500)
- remove unused print_error stub from test-migrate-orphaned-supervisor.sh (#5501)

## [3.1.56] - 2026-03-22

### Changed

- Documentation: update browser-use doc to v0.12.x API (Tools, CLI, Cloud, ChatBrowserUse) (#5463)

### Fixed

- skip launchd plist reload when content unchanged to preserve StartInterval timers (#5464)

## [3.1.55] - 2026-03-22

### Fixed

- detect default branch for profile repo push instead of hardcoding main (#5462)

## [3.1.43] - 2026-03-21

### Changed

- Performance: hoist statusOrder constant to module scope in provider-auth (#5435)
- Refactor: simplify open_browser() with for-loop over browser commands (#5410)

### Fixed

- re-enable auth hook as single object (not array) (#5444)
- store claudebar release URL in variable for maintainability (#5434)

## [3.1.42] - 2026-03-21

### Added

- add ClaudeBar to setup and upstream watch (#5420)

### Changed

- Maintenance: fix spelling optimisation→optimization in social-media.md (#5414)

### Fixed

- sync TOON plan status/phase with human-readable Completed headers (#5421)
- use jq // empty and remove 2>/dev/null on repos.json reads (#5417)
- harden unknown status sorting and remove dead constants in provider-auth (#5412)
- robust Status-line lookup in sync_plans_status (GH#5392) (#5411)
- use // empty in jq to eliminate null string check (GH#5385) (#5419)

## [3.1.41] - 2026-03-21

### Fixed

- install profile update job whenever gh is available, not only when profile repo exists (#5409)

## [3.1.40] - 2026-03-21

### Added

- auto-configure opencode-cursor-oauth plugin in setup (#5408)

### Fixed

- use conventional FIXME tag for disabled auth hook workaround (#5400)

## [3.1.38] - 2026-03-21

### Added

- add Cursor support to oauth-pool-helper.sh and /models-pool-check (#5384)

### Changed

- Documentation: add routing rules and provider-explicit examples to models-pool-check (#5379)

### Fixed

- address remaining CodeRabbit findings from PR #5375 (#5377)

## [3.1.37] - 2026-03-21

### Changed

- Documentation: rewrite /models-pool-check for zero-knowledge UX (#5376)

## [3.1.36] - 2026-03-21

### Added

- shell-based OAuth pool management and stale provider name fix (#5375)

## [3.1.35] - 2026-03-21

### Changed

- Version bump and maintenance updates

## [3.1.34] - 2026-03-21

### Added

- /models-pool-check command, fix pool model names, post-auth guidance (#5373)

## [3.1.33] - 2026-03-21

### Added

- add Cursor CLI to setup and tool version checks (#5361)

### Changed

- Maintenance: mark t1549 and t1550 as completed (PRs #5367, #5369 merged)
- Documentation: add model tier and auto-dispatch default guidance to Planning section (#5368)

### Fixed

- dynamic OAuth User-Agent detection and curl-based token endpoints (#5371)
- make profile update self-healing when repos.json entry is missing (#5372)
- remove job name field so check name matches branch protection (GH#5365) (#5366)

## [3.1.32] - 2026-03-21

### Changed

- Maintenance: add #auto-dispatch to t1549 and t1550 for pulse pickup
- Maintenance: add model tiers to t1549 (opus) and t1550 (sonnet)
- Maintenance: add Cursor OAuth pool and model routing tasks (t1549, t1550)

### Fixed

- show clean placeholder when profile stats have no local data (#5360)

## [3.1.30] - 2026-03-21

### Changed

- Maintenance: archive completed plans from PLANS.md and add cleanup helper (#5355)

### Fixed

- make profile README init resilient to missing repos and stale entries (#5358)
- revert plans-cleanup, add maintainer gate, label protection, and PLANS.md auto-sync (#5357)

## [3.1.28] - 2026-03-20

### Changed

- Refactor: relocate browser-extension-dev and mobile-app-dev out of agents root (#5353)

## [3.1.27] - 2026-03-20

### Fixed

- add role identity to 8 primary agents to prevent task declination (#5352)

## [3.1.26] - 2026-03-20

### Fixed

- add role identity to Social-Media agent to prevent task declination (#5351)
- deduplicate OpenCode plugin registration block in mcp-setup.sh (#5349)
- address CodeRabbit and Gemini review findings in oauth-pool.mjs (#5341)
- align opencode anthropic auth docs with versioned guidance (#5332) (#5343)
- use jq for version parsing instead of grep (#5338)
- harden oauth callback error handling (#5342)
- mcp-setup.sh version parsing and comparison efficiency (#5339)

## [3.1.25] - 2026-03-20

### Fixed

- OAuth pool unknown email handling — pending token flow and provider visibility (#5337)

## [3.1.24] - 2026-03-20

### Changed

- Maintenance: mark t1548 complete (pr:#5324 completed:2026-03-20) [skip ci]

### Fixed

- add local callback server for OpenAI OAuth redirect (#5325)

## [3.1.23] - 2026-03-20

### Changed

- Maintenance: reopen t1548 — worker PR broke auth with array, needs single-hook fix

### Fixed

- add dummy models to pool providers so they appear in Ctrl+A

## [3.1.22] - 2026-03-20

### Fixed

- use single auth hook — OpenCode 1.2.27 crashes on auth arrays

## [3.1.20] - 2026-03-20

### Changed

- Maintenance: add t1548 — OpenAI Pro multi-account pool rotation (ref:GH#5318)
- Maintenance: claim t1548

### Fixed

- derive session count threshold from system RAM instead of hardcoded 5

## [3.1.19] - 2026-03-20

### Added

- re-implement anthropic provider auth independent of bundled plugin

## [3.1.18] - 2026-03-20

### Added

- deploy primary-agent slash commands with Claude/OpenCode parity (#5316)

### Changed

- Refactor: OAuth pool injects tokens into built-in provider instead of custom fetch
- Maintenance: mark t1546 complete (pr:#5315 completed:2026-03-20) [skip ci]
- Maintenance: mark t1547 complete (pr:#5316 completed:2026-03-20) [skip ci]

## [3.1.17] - 2026-03-20

### Changed

- Documentation: fix cross-repo task creation workflow to prevent duplicate issues
- Maintenance: add issue refs for t1546 (GH#5311), t1547 (GH#5314)
- Maintenance: add t1546, t1547 — runtime parity tasks for Claude Code CLI + OAuth pool setup
- Maintenance: claim t1547
- Maintenance: claim t1546

## [3.1.16] - 2026-03-20

### Changed

- Tests: add regression for non-interactive Homebrew guard (#5307)

### Fixed

- clarify pulse scope decision heading (#5306)

## [3.1.0] - 2026-03-18

### Added

- pattern-driven model tier downgrade using historical success data (GH#5148) (#5156)
- add local email address verifier with RCPT TO probing and disposable domain detection (#5133) (#5135)
- add email address verification tasks (t1538, t1539)

### Changed

- Refactor: simplify dispatch example variable assignment (#5201) (#5207)
- Refactor: simplify off-peak guard in run_daily_quality_sweep (#5188)
- Maintenance: simplify redundant two-grep pipeline in loop-common.sh (#5183)
- Refactor: centralize CSV quoting in printf for email-export-helper (#5178)
- Maintenance: mark t1542 complete (pr:#5157 completed:2026-03-17) [skip ci]
- Maintenance: add t1542 TODO entry for GH#5155 orphaned archived scripts
- Maintenance: claim t1542
- Maintenance: claim t1541
- Maintenance: mark t1540 complete (pr:#5139 completed:2026-03-17) [skip ci]
- Maintenance: add t1540 TODO entry and brief for GH#5138 (workflow scope fix)
- Maintenance: claim t1540
- Maintenance: mark t1539 complete (pr:#5135 completed:2026-03-17) [skip ci]
- Maintenance: mark t1538 complete (pr:#5134 completed:2026-03-17) [skip ci]
- Documentation: t1538 research findings — Outscraper email_validation API coverage verified (#5134)
- Maintenance: claim t1539
- Maintenance: claim t1538

### Fixed

- quote default value in AGENTS_DIR parameter expansion (#5208)
- wp-helper.sh SSH commands silently failing due to argument concatenation (#5199)
- add fallback default for paths.agents_dir in dispatch example (#5196)
- extract last digit sequence from branch name for issue number (#5191) (#5194)
- address PR #5116 review feedback (#5187)
- simplify trailing newline check in ensure_trailing_newline() (#5186)
- use silent _has_crontab check in cmd_status to avoid redundant stderr (#5185)
- use exact label matching for status:blocked check in pulse-wrapper (#5184)
- expand tilde in HELPER variable assignment to prevent literal ~ in paths (#5182)
- comment out fullPage: true example in playwriter.md (#5181)
- use --argjson instead of printf pipe in backfill-closure-labels.sh (#5180)
- use precise 90-day window instead of ambiguous 'last quarter' (#5177)
- remove blanket 2>/dev/null suppression in migrate_orphaned_supervisor (GH#5159) (#5175)
- remove redundant empty-string check from is_framework_task() (#5174)
- add 14 orphaned archived scripts to cleanup_deprecated_paths() (#5157)
- add framework-issue-helper.sh to enforce self-improvement repo routing (GH#5149) (#5154)
- add structural enforcement for self-improvement repo routing (t1541) (#5152)
- extend screenshot size guardrails to all Playwright paths (GH#5143) (#5144)
- add terminal blocker detection to pulse dispatch logic (GH#5141) (#5142)
- add workflow scope to gh auth flow and pre-push detection (t1540) (#5139)
- use neutral PULSE_DIR to prevent session accumulation on pulse:false repos (#5137)

## [3.0.12] - 2026-03-16

### Changed

- Performance: gate daily quality sweep to off-peak hours (18:00-23:59 local) (#5131)
- Refactor: extract ensure_trailing_newline() to reduce duplication in aidevops.sh (#5120)

### Fixed

- scope /runners to specified items only, remove /pulse spec duplication (#5129)
- use aidevops config get paths.agents_dir in HELPER= dispatch examples (#5125)
- use dynamic agents_dir path for headless-runtime-helper.sh dispatch examples (#5124)
- replace hardcoded year with [year] placeholder in query-fanout-research.md (#5126)
- address PR #5087 review feedback (#5123)
- RFC 4180 quote all CSV fields in attachment manifest (GH#5114) (#5122)
- align -> arrows in tool stack summaries for readability (#5121)
- address PR #5014 review feedback on google-workspace.md (#5116)
- correct WPackagist acquisition year from 2026 to 2024 (#5118)
- use secretlint exit code instead of fragile regex in patch preflight (#5117)
- tighten awk regex patterns in list_active_worker_processes to reduce false positives (#5119)
- route /runners dispatch through headless-runtime-helper.sh (GH#5096) (#5099)
- backfill script — skip completed issues to avoid unnecessary API calls (#5097)

## [3.0.10] - 2026-03-16

### Added

- add Google Workspace CLI (gws) to setup and auto-update (#5083)

### Changed

- Documentation: add task briefs for t1534, t1535 Linux scheduler bugs
- Maintenance: add t1534, t1535 Linux scheduler bugs to TODO.md
- Maintenance: claim t1535
- Maintenance: claim t1534

## [3.0.9] - 2026-03-16

### Changed

- Documentation: add WP Composer as preferred alternative to WPackagist in wp-dev.md (#5078)

### Fixed

- patch release preflight scans only changed files instead of entire repo (#5082)
- ensure trailing newline in .gitignore before appending entries (#5080)

## [3.0.1] - 2026-03-15

### Changed

- Maintenance: mark t1491 complete (pr:#4931 completed:2026-03-15) [skip ci]
- Maintenance: add t1491 — Bash 3.2 config_get fix (GH#4929)
- Maintenance: claim t1491

### Fixed

- add sqlite3 to setup.sh required dependencies (#4935)
- replace Bash 4.0+ indirect expansion with eval for 3.2 compat (#4931)

## [3.0.0] - 2026-03-15

### Added

- model-level backoff in headless-runtime-helper.sh (#4927)
- bridge daily quality sweep to code-simplifier pipeline (t1490)

### Changed

- Maintenance: mark t1485 complete (pr:#4923 completed:2026-03-15) [skip ci]
- Documentation: add Knowledge Graph Routing pattern to agent design patterns
- Documentation: add TOON token-efficient serialisation to agent design patterns
- Documentation: refine founder tagline wording
- Documentation: add Open-Source to founder tagline
- Documentation: use 'Founded' instead of 'Created' for ongoing project
- Documentation: add creation date and author attribution to README
- Documentation: remove Windows Terminal from supported terminals list
- Maintenance: mark t1489 complete (pr:#4918 completed:2026-03-15) [skip ci]
- Documentation: audit README — update stale counts, add OpenCode+Claude positioning (#4922)
- Maintenance: mark t1488 complete (pr:#4919 completed:2026-03-15) [skip ci]
- Refactor: split seo-content-analyzer.py into focused modules (t1488) (#4919)
- Maintenance: mark t1487 complete (pr:#4914 completed:2026-03-15) [skip ci]
- Maintenance: mark t1486 complete (pr:#4915 completed:2026-03-15) [skip ci]
- Performance: tune worker RAM allocation — 512MB per worker, 6GB reserve (was 1GB/8GB)
- Maintenance: claim t1490
- Maintenance: add Codacy quality gate adjustment task (t1489)
- Maintenance: claim t1489
- Maintenance: claim t1488
- Maintenance: add module-split tasks for top 4 file-complexity smells (t1485-t1488)
- Maintenance: claim t1487
- Maintenance: claim t1486
- Maintenance: claim t1485
- Refactor: reduce Qlty smells in playwright-automator.mjs (batch 3c)
- Refactor: reduce Qlty maintainability smells (batch3c)
- Maintenance: claim t1484
- Refactor: reduce Qlty maintainability smells in OpenCode TS files (batch 3b)
- Refactor: reduce Qlty maintainability smells in Python scripts (batch 3a)
- Refactor: reduce Qlty maintainability smells in Python/JS scripts (batch 3a)

### Fixed

- correct tmux to cmux in supported terminals list
- add blank line between tagline quote and subtitle (#4924)
- tagline paragraph break and website badge globe icon (#4921)
- make pulse-wrapper.sh source-safe in zsh/supervisor sessions (GH#4904) (#4920)
- auto-assign issues on creation to prevent duplicate dispatch
- ensure simplification-debt labels exist before issue creation
- add comma thousands separators to token counts (e.g., 10,425.3M) (#4911)
- split footer text into separate paragraphs for readability (#4909)

## [2.173.0] - 2026-03-14

### Added

- add ripgrep (rg) to required dependencies in setup (#4892)

### Changed

- Documentation: add pulse model constraint to model-routing.md — sonnet only, openai unreliable for orchestration
- Documentation: note pulse supervisor requires Anthropic sonnet, OpenAI unreliable for orchestration

### Fixed

- remove ssh from required deps in setup-modules/core.sh (#4899)

## [2.172.29] - 2026-03-14

### Fixed

- add wrapper-level forced recycle when pulse LLM exits early while underfilled (#4620)
- remove 2>/dev/null from source to expose syntax errors (#4613)
- use install -d -m 700 for ~/.ssh directory creation (#4612)
- address quality-debt review feedback for vector-search.md (#4611)
- skip approval-only reviews in scan-merged to prevent false-positive issues (#4609)
- add explicit return 0 to get_domain() in eeat-score-helper.sh (#4608)
- make AI lock checks atomic (#4607)
- replace bash 4.0+ features with portable alternatives in 2 scripts (#4603)
- address PR #2326 review feedback on model-routing.md (#4598)
- resolve gemini review feedback on auto-verify logic (#4605)
- address PR #2255 review feedback on t1327-brief.md (#4594)

## [2.172.28] - 2026-03-14

### Fixed

- replace bash 4.0+ features with portable alternatives in 5 scripts (#4601)

## [2.172.27] - 2026-03-14

### Added

- enforce finding-to-task conversion for all multi-finding reports (#4593)

### Changed

- Maintenance: mark t1481 complete (pr:#4596 completed:2026-03-14) [skip ci]

### Fixed

- replace bash 4.2+ associative arrays with portable grep in worktree cleanup (#4592)
- use idiomatic parse_pr_url guard in state transition check (#4591)

## [2.172.22] - 2026-03-13

### Changed

- Maintenance: claim t1477
- Maintenance: address PR #353 review feedback (t3777) (#4437)

## [2.172.21] - 2026-03-13

### Changed

- Tests: guard worktree-first pre-edit guidance in release preflight (#2208)
- Maintenance: claim t1476
- Maintenance: claim t1475

## [2.172.20] - 2026-03-13

### Changed

- Maintenance: claim t1474

### Fixed

- align headless pre-edit wording with worktree guidance (#3193)

## [2.172.19] - 2026-03-13

### Changed

- Maintenance: claim t1473
- Maintenance: remove redundant jq identity pipe in cmd_usage (#4403)
- Maintenance: remove redundant env-var prefix in shell command examples (#4407)
- Refactor: deduplicate script version update path for release bumps (#4356)

### Fixed

- enforce worktree-first guidance in guardrails (#4443)
- address PR #163 review feedback on browser automation docs (#4439)
- address PR #364 gemini review — batch script guard + relative paths (#4438)
- two-layer dispatch dedup + earlier thrash detection (GH#4400) (#4441)
- address PR #352 review feedback — atomic DELETEs and env-var path (GH#3776) (#4440)
- use empty-string check for cert expiry date parse failure (GH#4275) (#4434)
- use .param set for FTS5 MATCH to prevent SQL injection (GH#3155)
- replace curl|sh with safer download-review-execute pattern (GH#3107)
- address GH#3147 quality-debt — regex injection hardening + remove 2>/dev/null suppressions
- use mktemp for secure temp file in build-mcp key injection example (GH#4267)
- use explicit uname check for stat mtime (GH#3513) (#4422)
- add PPID guard to emergency kill loop to protect interactive sessions (GH#3453) (#4421)
- group local declarations in auto-batch block (t3491) (#4426)
- clean up temp dispatch scripts after execution (GH#3497) (#4428)
- use mktemp instead of hardcoded /tmp path in build-mcp key injection example (#4417)
- remove non-existent status fields from chrome-webstore-release docs (GH#3693) (#4418)
- align crft-lookup.md commands and schema with tech-stack-helper.sh (#4423)
- use type -P for Continue.dev detection to avoid bash builtin false positive (GH#3452) (#4419)
- add EXIT trap for robust temp file cleanup on abrupt termination (GH#3560) (#4425)
- restore explicit phase list in ai-search-readiness description (GH#4266) (#4416)
- count all PRs (open+merged+closed) for daily cap (GH#4412) (#4415)
- restore phpdoc formatting in wordpress guide examples (#4414)
- address PR #4393 inline review suggestions in wappalyzer.md (#4408)
- use += to append to cleanup file registry (#4406)
- remove spaces in process substitution per gemini-code-assist review (#4405)
- add input/output label to opus cost pricing format (#4404)
- add parameterized SQLite queries to prevent SQL injection (GH#3527) (#4402)
- address PR #1955 review feedback (t3638) (#4401)
- add eval checkpoint cleanup to Phase 1c and Phase 4b (GH#3637) (#4398)
- elevate API key security note to blockquote (GH#3554) (#4397)
- address high-severity PR #1184 review findings (#4396)
- correct function counts and flag eval style violations in t316.1 (#4394)
- clarify opus cost multiplier with explicit pricing basis (GH#3569) (#4391)
- suppress SC1091 info in voice-helper.sh, verify tempfile security fixes (GH#3557) (#4379)
- add default case for invalid mode in coderabbit-cli.sh (GH#3520) (#4376)
- correct Grok model name to Grok Imagine in UI-only comment (#4377)
- add error handling for tty write and close operations (#4378)
- guard empty array expansions for Bash < 4.4 compat (GH#3544) (#4380)
- add error handling for TTY write and close failures (#4381)
- remove tautological 'SEO optimization' in accessibility.md (#4382)
- use process substitution for find loops (GH#3516) (#4383)
- harden against shell injection and prompt injection (#4388)
- correct misleading barge-in comment to accurately describe AEC limitation (#4385)
- document docker guard rationale, verify all HIGH findings from GH#3553 (#4386)
- replace eval with bash array in merge_task_pr (GH#3565) (#4389)
- separate preflight execution from output parsing (#4390)
- remove unused server_port param from generate_bot_template (#4375)
- filter unresolved threads by AI reviewer and surface API errors (GH#3585) (#4371)
- warn on insecure sshpass password file permissions (GH#3574) (#4372)
- add set -euo pipefail to routine-scheduler.sh (GH#3664) (#4373)
- guard jq failures to prevent skill-sources.json data loss (#4335)
- resolve critical quality-debt in email-health-check-helper.sh (#4336)
- document npm package unavailability and add setup instructions (#4337)
- add setup-modules/ to npm package files manifest (GH#3594) (#4339)
- use || true instead of || echo "" for grep guard in pulse.sh (GH#3679) (#4340)
- clarify SIGKILL/SIGTERM exit code mapping in portable_timeout (GH#3610) (#4341)
- improve health issue title command error handling (#4358)
- consolidate jq parsing in skill URL flow test (#4355)

## [2.172.18] - 2026-03-13

### Changed

- Maintenance: claim t1472

### Fixed

- recycle stale workers during severe pulse underfill (#4353)

## [2.172.17] - 2026-03-13

### Changed

- Maintenance: claim t1471

### Fixed

- adapt pulse cold-start timeout to underfill severity (#4352)

## [2.172.16] - 2026-03-13

### Changed

- Maintenance: claim t1470

### Fixed

- trim pulse prefetch issue payload to avoid cold-start stalls (#4350)

## [2.172.15] - 2026-03-13

### Fixed

- adapt stale pulse recovery timeout to underfill severity (#4348)

## [2.172.14] - 2026-03-13

### Changed

- Maintenance: claim t1469

### Fixed

- auto-generate release changelog when unreleased is empty

## [2.172.13] - 2026-03-13

### Changed

- Version bump and maintenance updates

## [2.172.12] - 2026-03-13

### Fixed

- normalize active issue assignment in pulse (#4345)
- preserve manual profile README sections during stats updates

## [2.172.11] - 2026-03-13

### Fixed

- resolve critical quality-debt in tech-stack.md (GH#3686) (#4331)
- replace PID file deletion with IDLE sentinel to close dedup race window (GH#4324) (#4332)
- add explicit return 0 to all success paths in wappalyzer-helper.sh (#4333)
- resolve critical quality-debt in wp-helper.sh (GH#3629) (#4334)
- add trap-guarded helper for mktemp in test-pr-task-check.sh (#4329)
- correct BigQuery HTTP Archive query to use UNNEST for technologies array (#4328)
- address PR #1497 review feedback in todo-sync.sh (GH#3695) (#4327)
- recycle stale pulse process when underfilled (#4326)

## [2.172.10] - 2026-03-13

### Changed

- Refactor: extract failure message helper in test-worker-sandbox-helper.sh (#4291)

### Fixed

- add file existence checks in session-miner to reduce file_not_found failures (#4321)
- harden JSON extraction in run_single_evaluator against braces in details (#4320)
- deploy from current worktree path instead of canonical main checkout (#4319)
- tighten pulse cold-start timeout when underfilled (#4323)
- replace echo pipe with herestring in email-delivery-test-helper.sh
- address CHANGES_REQUESTED review feedback on PR #4174
- address review feedback — grep -c accuracy, font-size threshold, ANSI stripping, backslash pattern
- prevent silent failure in secret-helper get_secret_value
- docs consistency, portability, and minor code improvements
- remove dead code, error suppression, and improve reliability
- base64-encode jq values to prevent shell injection in declare (#4316)
- replace grep|cut with while IFS= read loop for task_id parsing (#4289)
- allow dots in routine names per coderabbit suggestion (#4292)
- enforce browser QA vision size guardrails (#4310)
- verify and document GH#4271 quality-debt findings in stats-wrapper.sh (#4288)

## [2.172.9] - 2026-03-13

### Fixed

- avoid false pulse idle kills during cold start (#4312)

## [2.172.8] - 2026-03-13

### Changed

- Documentation: add turn-end claim discipline gate (#4306)
- Documentation: add unreleased notes for t1459 release

### Fixed

- auto-run contribution-watch backfill on low cadence
- add backfill safety-net mode to contribution-watch

## [2.172.7] - 2026-03-12

### Fixed

- reduce contribution-watch noise with notification filtering

## [2.172.6] - 2026-03-12

### Changed

- Version bump and maintenance updates

## [2.172.5] - 2026-03-12

### Changed

- Documentation: add remote MCP consumer configuration guide to build-mcp.md (#4247)
- Performance: consolidate multiple jq calls into single invocations (#4249)
- Refactor: extract run_freshness_checks(), replace silent || true with error logging

### Fixed

- correct phase count in ai-search-readiness.md description (#4246)
- add pipefail to codacy-collector SQL pipeline subshell (#4248)
- address quality-debt review feedback (#4221, #4222, #4224) (#4253)
- pass state file path instead of content to avoid Linux E2BIG (#4258)
- make safety policy check work without ripgrep
- enforce secret-safe worker command pipeline
- address quality-debt review feedback (#4225, #4226, #4224) (#4244)
- auto-block zero-commit worker thrashing (#4208)
- harden ai-research.ts OAuth token management
- detect unparseable certificate expiry dates in email-test-suite
- remove redundant null check in eval_dataset score guard
- apply Gemini review suggestions — contextual error logging for title view/edit (GH#3153)
- harden evaluator JSON extraction and simplify score guard
- parse open_prs_json once before loop to avoid O(n) re-parsing (GH#3153)
- remove blanket stderr suppression from gh calls in health issue update (GH#3153)
- address critical review feedback on ai-judgment-helper.sh (GH#3179)
- include install path in branch-switch error log
- clean working tree before branch-switch recovery
- auto-update recovery for dirty tree, diverged branch, and API rate limits

## [2.172.3] - 2026-03-12

### Fixed

- validate fallback secret input values
- clarify secret set terminal-only flow
- make qlty/codacy install fail-open in CI (GH#4216) (#4238)

## [2.172.2] - 2026-03-12

### Fixed

- count full-loop PR workers in pulse occupancy

## [2.172.1] - 2026-03-12

### Fixed

- add adaptive pulse queue-governor signals
- use Path.as_posix for thread index links (#4181)
- consolidate fail-closed scanner skip handling (#4210)
- correct NeuronWriter endpoint guidance (#4211)

## [2.172.0] - 2026-03-12

### Added

- add AI-search GEO/SRO specialist workflows

### Fixed

- address review feedback in AI-search docs
- narrow pulse worker matching to real issue runs

## [2.171.11] - 2026-03-12

### Fixed

- enforce pulse worker launch validation guidance
- add runtime auth failure fallback retry
- retry worker launches with same-cycle provider fallback
- reallocate pulse slots when product repos are capped

## [2.171.10] - 2026-03-11

### Fixed

- resolve SC2016 in stats GraphQL queries
- prevent GraphQL injection and add slug validation in stats-functions.sh
- test harness early exit and security posture stderr suppression
- propagate assert_contains failure exit code in recovery test
- remove stray "text" from code fence closing in build-agent.md

## [2.171.9] - 2026-03-11

### Fixed

- make pulse dispatch intelligence-first by default

## [2.171.8] - 2026-03-11

### Fixed

- scan explicit targets in secretlint preflight
- stream secretlint output in patch preflight
- auto-select working secretlint runtime for preflight
- fail closed on secretlint runtime errors in preflight

## [2.171.7] - 2026-03-11

### Changed

- Documentation: add unreleased notes for pulse dispatch fallback

### Fixed

- keep pulse productive when labels lag
- align conventional commit prefixes across loop docs (GH#3800)

## [2.171.6] - 2026-03-11

### Changed

- Documentation: add unreleased patch release changelog entries

### Fixed

- make patch preflight trap cleanup shellcheck-safe
- unblock patch release preflight from historical debt
- clarify pulse wrapper fallback warning
- improve pulse wrapper fallback observability
- harden aidevops update when brew or auth refresh fails
- keep pulse status and worker cap reporting aligned
- use GitHub API fallback for gh version check when brew unavailable

## [2.171.5] - 2026-03-11

### Fixed

- simplify session context JSON fallback handling
- address final session review feedback
- resolve remaining session review feedback
- align session context helper flags and fallbacks
- harden session review security summaries

## [2.171.0] - 2026-03-10

### Added

- add DNS exfiltration detection patterns (t1428.1, GH#4023) (#4045)
- add MCP tool description runtime scanning for prompt injection detection (#4031)

### Changed

- Documentation: add t1428 Grith-inspired security enhancements plan and brief
- Refactor: standardize on pre-increment ((++var)) across all shell scripts (#3972)
- Documentation: add t1426 task brief

### Fixed

- make skills-helper.sh discover symlinked skills in custom/skills/ (#4092)
- validate auto-detected PR number and harden sql_escape against newlines (GH#3706) (#4069)
- eliminate SQL injection vulnerabilities in sonarcloud-collector-helper.sh (GH#3710) (#4068)
- address critical quality-debt in codacy-collector-helper.sh (GH#3711) (#4067)
- address SQL injection, data corruption, and command injection in audit-task-creator-helper.sh (#4065)
- validate numeric inputs before SQL interpolation and preserve triage_result in migration (GH#3716) (#4062)
- harden SQL queries against injection in quality sweep scripts (GH#3719) (#4064)
- harden resolve_rebase_conflicts against indirect prompt injection (GH#3721) (#4059)
- refactor normalise_email_sections to fix quality-debt findings (#3701) (#4060)
- resolve quality-debt findings in email-thread-reconstruction.py (#4061)
- address quality-debt in real-video-enhancer-helper.sh (GH#3729) (#4058)
- remove stray :1 suffix and fix path style in enhancor.md (#4057)
- add robustness guards to Node.js version string parsing (#4056)
- harden todo-sync.sh against injection vulnerabilities (GH#3727) (#4055)
- namespace plugin template subagent name to avoid collisions (GH#3741) (#4054)
- address critical quality-debt in enhancor-helper.sh (GH#3731) (#4053)
- add prompt injection mitigations to OCR receipt extraction prompts (#4051)
- use canonical PyPI package name for extract-thinker (GH#3742) (#4049)
- add task_id input validation to prevent command injection (GH#3734) (#4050)
- correct broken code block fences and add PATH note in Playwriter docs (#4047)
- use backticks for code elements in graduated-learnings.md (#4048)
- resubmit 5 quality-debt fixes from closed batch PRs (#3974)
- address security findings in quickfile-helper.sh (GH#3736) (#4046)
- address quality-debt in memory-audit-pulse, test-memory-mail, route.md (GH#3983, GH#3771, GH#3765) (#4043)
- address quality-debt in compare-models.md, schema-validator-helper, marketing.md (GH#3764, GH#3760, GH#3753) (#4044)
- clarify dashboard.md output format inconsistencies (#4037)
- replace echo|bc pipes with bc here-strings in OCR test script (#4039)
- address PR #4020 review bot suggestions (#4022)
- make CI workflows resilient to fork PR permission limitations (#4017)
- make worker-lifecycle-common.sh set -e safe (GH#4010) (#4018)

## [2.170.2] - 2026-03-09

### Fixed

- revert incorrect anomalyco removal, add explicit marcusquinn/aidevops slug (#4014)
- address set -e incompatible error handling and blanket stderr suppression in worker-watchdog.sh (#4013)
- address 5 quality-debt findings from closed batch PRs (batch 3) (#3976)
- address 5 quality-debt findings (batch 4) (#3977)
- address 4 quality-debt findings in plugin-loader-helper.sh (#3978)
- remove blanket error suppression in OCR test pipeline (#3979)
- detect and redeploy stale agents in update pipeline (#4001)
- tool-version-check falls back to package.json for MCP servers that block on --version (#3973)
- resubmit 5 quality-debt fixes from closed batch PRs (batch 2) (#3975)
- remove anomalyco org name from system prompt and active code to prevent slug hallucination (#3999)

## [2.170.1] - 2026-03-09

### Changed

- Documentation: add changelog entry for screen time fallback fix

### Fixed

- screen time shows 0h when launchd job lacks Knowledge DB access (#3997)
- add top-level permissions to code-review-monitoring workflow (GH#3848) (#3850)
- validate $limit as positive integer to prevent SQL injection in quality-sweep-helper.sh (#3968)

## [2.168.1] - 2026-03-09

### Added

- add contribution-watch to monitor external issues/PRs for new comments (#3933) (#3943)

### Changed

- Documentation: add changelog entry for profile README review fixes

### Fixed

- address Gemini code review feedback on profile README generation (#3963)
- move SONAR_TOKEN to job-level env so if: conditions evaluate correctly (#3958)

## [2.168.0] - 2026-03-09

### Added

- generate rich profile READMEs with badges, repos, and contributions (#3962)

### Changed

- Documentation: add changelog entry for rich profile README feature

## [2.167.2] - 2026-03-09

### Changed

- Version bump and maintenance updates

## [2.167.1] - 2026-03-09

### Fixed

- improve worker session classification to reduce inflated interactive counts (#3957)
- security hardening — path traversal, injection, jq filter bug (batch 3) (#3877)
- HIGH quality-debt batch — logic bugs, exit codes, path typo, arg guards (#3947)

## [2.167.0] - 2026-03-09

### Added

- auto-create profile README for new users on setup (#3954)
- add cache savings column to AI model usage table (#3953)

## [2.166.0] - 2026-03-09

### Added

- add top apps by screen time percentage table to profile README (#3952)

## [2.159.0] - 2026-03-08

### Added

- add session time tracking to health dashboard (#3920)

### Changed

- Documentation: add changelog entry for session time tracking

## [2.156.0] - 2026-03-08

### Added

- add hygiene layer — stash cleanup, orphan worktree detection, stale PR triage (#3895)

## [2.154.5] - 2026-03-08

### Fixed

- expand version history for opencode-anthropic-auth changelog clarity (GH#3808) (#3825)
- pin sst/opencode/github action to v1.2.21 SHA for supply chain security (#3824)
- add daily PR creation cap to prevent CodeRabbit quota exhaustion (GH#3821) (#3822)
- escape all SQL-interpolated values in cache_get/cache_put (SQL injection) (#3676)
- address critical quality-debt from PR #152 review feedback (#3506)

## [2.154.4] - 2026-03-07

### Added

- add URL-based skill import to add-skill-helper.sh (#3139)
- add URL-based update checking for non-GitHub skills (t1415.2) (#3141)

### Changed

- Documentation: add changelog for shellcheck wrapper staleness fix (#3163)
- Documentation: add Convos encrypted messaging agent (t1414.1) (#3140)

### Fixed

- capture Tier 2 classifier stderr in cmd_classify_deep (#3144)
- update stale shellcheck wrapper during setup (#3163)
- prevent command injection in worker sandbox env generation (GH#3119) (#3123)
- address PR #3081 review feedback in sandbox-exec-helper.sh (#3129)
- prevent command injection in sandbox cleanup and add consistent error logging (#3130)
- remove silent error suppression in content-classifier-helper.sh (#3137)
- address quality-debt in network-tier-helper.sh from PR #3081 review (#3138)

## [2.154.3] - 2026-03-07

### Changed

- Documentation: add changelog for shellcheck auto-parallel (#3142)
- Performance: auto-detect CPU count for shellcheck concurrency limit (#3142)

## [2.154.2] - 2026-03-07

### Changed

- Documentation: add changelog for shellcheck resource management (#3136)
- Performance: add shellcheck concurrency limiter, debounce, and orphan reaper (#3136)

## [2.154.1] - 2026-03-07

### Changed

- Documentation: add changelog entries for shellcheck wrapper hotfix (GH#2915)

### Fixed

- replace shellcheck binary with wrapper to prevent memory explosions (GH#2915) (#3125)

## [2.154.0] - 2026-03-07

### Added

- add security-audit-sweep.sh and run cross-repo security audit (t1412.13) (#3100)
- add command logger helper for worker command auditing (t1412.5) (#3102)
- add network domain tiering for worker sandboxing (t1412.3) (#3081)
- add startup security posture check (t1412.6) (#3089)
- add worker sandbox for credential isolation (t1412.1) (#3080)
- enhance task-decompose-helper with context-aware classification and improved LLM prompts (#3091)
- add per-repo security posture checks to aidevops init (#3093)
- add scoped short-lived GitHub tokens for worker agents (t1412.2) (#3094)

### Changed

- Documentation: add MCP server install security warnings across all MCP docs and install flows (#3090)
- Documentation: recommend @stackone/defender for product-side injection defense (#3097)
- Documentation: t1412.13 includes per-repo AGENTS.md security section updates
- Documentation: add t1412.13 security audit sweep across managed repos
- Documentation: add StackOne Defender learnings to t1412 — framework + product-side
- Documentation: add t1412.11 per-repo security posture in aidevops init
- Documentation: expand t1412 with intelligence-layer scan, tamper-evident logging, CI/CD guidance, MCP warnings
- Documentation: add user-action requirements and startup security posture check (Phase 6) to t1412
- Documentation: add t1412 worker sandboxing task — credential isolation, network tiering, content trust boundaries

### Fixed

- pin all GitHub Actions to SHA and fix github.event injection risks (#3103)
- suppress SC2030 for intentional PATH modification in test subshells (#3051)
- bash 3.2 compatibility for dataset-helper.sh and align bench --dataset with dataset convention (#3079)
- address ShellCheck dead code warnings (SC2034, SC2317, SC2329) (#3077)
- correct t1412 brief to reference OpenCode throughout
- restore accurate Claude Code references in t1412 brief
- correct runtime identity references in t1412 brief (OpenCode, not Claude Code)
- align task-decompose-helper.sh invocations with actual API contract (#3042)
- use $path/TODO.md in pulse lineage examples instead of bare TODO.md (#3044)
- remove blanket stderr suppression and fix stream mixing in review-bot-gate-helper (#3039)
- correct documentation link paths in orchestration.md (#3036)
- resolve canonical model names in routing tiers output (#3032)
- add request-retry to review-bot-gate-helper for rate-limited bots (#3017)
- memory recall uses per-token quoting instead of phrase matching (#3064)
- move orphaned table rows back into Decision Table in headless-dispatch.md (#3065)

## [2.153.0] - 2026-03-07

### Added

- pulse CI failure pattern detection — identify systemic workflow bugs (#2979)

### Fixed

- replace ls -lh with stat-based human_filesize helper (SC2012) (#3059)
- resolve SC2034 unused variable warnings in test and agent scripts (#3060)
- add per-file SC2329 shellcheck disable directives with justification (#3061)
- replace sed with parameter expansion in email-signature-parser-helper.sh (#3055)
- remove unreachable return guard in generate-claude-commands.sh (SC2317) (#3054)
- export platform/repo constants to prevent recurring SC2034 (#3045) (#3046)
- remove incorrect format-lineage helper reference from headless-dispatch docs (#3043)
- pass title as positional arg to classify in new-task.md (#3041)
- remove 2>/dev/null from task decomposition bash examples (#3040)
- address high-severity quality-debt in batch-strategy-helper.sh (#3033)
- group consecutive redirects with { } >> file (SC2129) in setup-modules (#3015)
- remove unused PLATFORM_LINUX and annotate cross-file SC2034 variables (#3012)
- replace SC2015 A&&B||C antipatterns with if-then-else in mcp-setup.sh (#3011)
- review-bot-gate falls back to SUCCESS status checks when bots are rate-limited (#3006)

## [2.152.0] - 2026-03-06

### Added

- wire task decomposition into dispatch pipeline (t1408.2) (#2997)
- t1408.4 add batch execution strategies for task decomposition dispatch (#3000)
- t1407 check contributing guidelines before filing on external repos (#3001)
- t1408 recursive task decomposition for dispatch — plan, brief, and TODO entry
- add CI self-healing to pulse — re-run stale checks after workflow fixes merge (#2981)
- add CI failure pattern detection to pulse — detect systemic workflow bugs (#2976)

### Changed

- Refactor: extract session flag paths to script-level constants in pulse-wrapper.sh (#2978)
- Refactor: t1409 classify processes as app vs tool in memory-pressure-monitor (#2998)

### Fixed

- install memory pressure monitor via setup.sh for reboot survival (#2965)
- prevent orphaned processes from timeout_sec pipe to head in test_smtp (#2970)
- avoid orphaned processes from timeout_sec pipe to head on macOS (#2971)
- use character class grep pattern and escape dots in pulse-session-helper (#2977)
- pulse watchdog — add progress inspection, raise timeouts, reorder main() (#2991)
- remove blanket stderr suppression in cleanup_worktrees() (#3004)
- remove stderr suppression from jq calls in config-helper.sh (#3002)
- replace blanket 2>/dev/null with explicit file checks in shell-env.sh (#3003)
- calculate LLM cost from tokens — OpenCode does not provide msg.cost (#2972)
- review-bot-gate distinguishes rate-limit notices from real reviews (#2980) (#2982)
- resolve CI check failures on all PRs — regex false positive + concurrency (#2974)

## [2.151.6] - 2026-03-06

### Changed

- Version bump and maintenance updates

## [2.151.2] - 2026-03-05

### Added

- add session-based pulse control (aidevops pulse start/stop/status) (#2935)

### Fixed

- disable SC1091 globally and remove source-path=SCRIPTDIR from .shellcheckrc (#2939)
- require explicit consent for supervisor pulse installation (GH#2926) (#2936)

## [2.151.1] - 2026-03-05

### Fixed

- write SHELLCHECK_PATH to .zshenv for non-interactive shell coverage (#2937)
- config-helper.sh _jsonc_get discards false/0 values due to jq // empty (#2931)
- add timeout and hung-process detection to get_installed_version (#2932)

## [2.151.0] - 2026-03-05

### Fixed

- address 5 review findings on memory-pressure-monitor.sh from PR #2884 (#2930)
- sanitize process names in log output to prevent log injection (t1402) (#2908)
- harden ShellCheck fallback path — process group kill + missing warning (#2923)
- address quality-debt review feedback on pulse-wrapper.sh (t2892) (#2913)

## [2.150.0] - 2026-03-05

### Added

- add session count awareness to warn on excessive concurrent sessions (t1398.4) (#2883)
- add process-focused memory pressure monitor (t1398.5) (#2884)

### Changed

- Refactor: deduplicate CodeRabbit trigger logic in quality sweep (t1401) (#2887)
- Refactor: use array for trigger_reasons construction in pulse-wrapper.sh (t2856) (#2886)
- Refactor: collapse redundant jq severity elif/else branches (#2824)

### Fixed

- replace grep-based downgrade test with functional test (GH#2867) (#2889)
- remove stderr suppression from write_proof_log calls (t2865) (#2888)
- add process resource guard to pulse-wrapper.sh (t1398.1) (#2881)
- add pulse self-watchdog idle detection (t1398.3) (#2882)
- harden ShellCheck invocation to prevent exponential expansion (t1398.2) (#2885)
- replace kill -0 with ps -p and remove redundant 2>/dev/null in pulse-wrapper.sh (#2879)
- remove 2>/dev/null from db() calls in todo-sync.sh to preserve diagnostic stderr (#2880)
- remove blanket stderr suppression from db() call in todo-sync.sh (#2872)
- address critical quality-debt in sanity-check.sh (GH#2866) (#2870)
- add first-run guard and remove over-sensitive condition in CodeRabbit sweep trigger (#2852)
- add watchdog timeout to pulse-wrapper run_pulse() (t1397) (#2853)
- suppress auto-pickup in pulse --batch mode to prevent phantom batches (#2837) (#2843)
- skip batch tasks in Phase 0.6 reconcile-queue to prevent premature cancellation (#2844)
- prevent Phase 0.9 sanity check from resetting completed tasks to queued (t2838) (#2845)
- skip delta-based CodeRabbit triggers on first sweep run (t1392) (#2835)
- improve actionability of conversational memory lookup guidance (t1391) (#2830)
- use full URL with {slug} placeholder in wiki clone example (#2831)
- add busy_timeout to sqliteExec() preventing database locked errors (#2828)
- replace 2>/dev/null with --silent on gh api label POST calls (#2829)
- remove 2>/dev/null from gh pr view in check_external_contributor_pr (#2825)
- move external-contributor idempotency guard from prompt to shell function (t1391) (#2810)
- make CodeRabbit sweep conditional on quality gate changes (t1390) (#2808)
- rewrite pulse external-contributor idempotency guard to fail closed on API errors (#2803)
- use jq any() for robust pulse idempotency guard label check (#2801)

## [2.147.3] - 2026-03-01

### Added

- add Step 3.7 to pulse.md — act on quality review findings (#2638)

## [2.147.2] - 2026-03-01

### Fixed

- grep -c with || echo produces multiline output breaking arithmetic (#2637)
- replace Python 3.10+ union type syntax with Optional for 3.9 compat (#2635)

## [2.147.1] - 2026-03-01

### Added

- add Qlty CLI to setup.sh tool installation (#2633)

## [2.147.0] - 2026-03-01

### Added

- add daily multi-tool code quality sweep across all repos (#2631)

## [2.146.4] - 2026-03-01

### Changed

- Documentation: align git workflow docs with assignment and worktree conventions (#2630)

## [2.146.3] - 2026-03-01

### Fixed

- make dispatch dedup resilient to worker crashes across machines (#2629)

## [2.146.2] - 2026-03-01

### Fixed

- self-assign issues on dispatch, correct title pluralization (#2628)

## [2.146.1] - 2026-03-01

### Fixed

- health issue shows assigned count and unpins stale closed issues (#2626)

## [2.146.0] - 2026-03-01

### Added

- add pinned health issue dashboard per repo per runner (#2624)
- add orphaned PR scanner to supervisor pulse (t216) (#2622)
- enforce Task tool parallelism for independent subtasks in worker dispatch prompt (#2621)

### Fixed

- harden ampcode-cli.sh with array whitelists and safe arg handling (t105) (#2623)

## [2.145.1] - 2026-02-28

### Added

- cross-repo worktree cleanup with squash-merge detection (#2616)

## [2.145.0] - 2026-02-28

### Added

- wire parallel model verification into pipeline (t1364.3) (#2598)
- wire bundle config into dispatch, quality gates, and agent routing (t1364.6) (#2596)
- wire parallel model verification into pipeline (t1364.3) (#2580)
- add cross-provider verification agent and helper script (t1364.2) (#2576)
- define high-stakes operation taxonomy and verification triggers (t1364.1) (#2572)
- add /security-audit command for external repo security auditing (#2567)
- add automatic worktree cleanup for merged PRs (#2551)
- add mission email helper for 3rd-party communication (t1360) (#2553)
- add procurement agent for autonomous mission purchases (t1358) (#2550)
- replace hardcoded thresholds with AI judgment (t1363.6) (#2547)
- add entity memory architecture doc and integration tests (t1363.7) (#2545)

### Changed

- Documentation: add entity memory architecture doc, update memory README, add integration tests (t1363.7) (#2548)

### Fixed

- stop pulse from creating spam summary issues and duplicate task issues (#2615)
- add PATH normalisation to pulse for MCP shell compatibility (#2614)
- change shebang to #!/bin/bash in issue-sync scripts for headless PATH compatibility (#2611)
- replace dirname with parameter expansion in session-miner-pulse.sh (#2609)
- replace dirname with pure-bash parameter expansion in issue-sync scripts (#2603)
- prevent framework from leaving uncommitted changes in project repos (#2574)
- pass --interactive flag to aidevops-update-check.sh in AGENTS.md greeting (#2557)
- derive repo name from git remote URL instead of basename in cmd_init (#2549)

## [2.144.0] - 2026-02-28

### Added

- replace hardcoded thresholds with AI judgment (t1363.6) (#2539)
- add self-evolution loop for capability gap detection (t1363.4) (#2538)
- add mission-aware browser QA for milestone validation (t1359) (#2541)
- integrate entity system into Matrix bot (t1363.5) (#2537)

### Changed

- Refactor: replace .agents symlink with real directory scaffold in aidevops init (#2544)

## [2.142.1] - 2026-02-27

### Added

- add CI guard to auto-reopen issues with persistent label (#2489)

### Changed

- Performance: parallelise skill scanning and stub generation to fix update timeout (#2493)

### Fixed

- skip .gitignore modification for repos with tracked .agents/ directory (#2491)

## [2.142.0] - 2026-02-27

### Added

- add CI check for PR-issue linkage via closing keywords (#2486)

### Fixed

- scope TTSR read-before-edit rule to existing files only (#2487) (#2488)
- handle bare array format in pulse-repos.json migration (#2485)
- guard Rosetta detection against missing file command (t1354) (#2484)

## [2.141.0] - 2026-02-27

### Changed

- Documentation: add v2.141.0 changelog entries for release
- Documentation: add cross-repo task creation guidance to AGENTS.md and build.txt (#2483)
- Documentation: add Next.js stale lock file knowledge to local-hosting.md (#2482)

### Fixed

- remove state-diff gate from pulse wrapper (#2481)

## [2.140.0] - 2026-02-27

### Changed

- Documentation: add v2.140.0 changelog entries for release
- Documentation: add duplicate issue detection guidance to pulse agent (#2480)

## [2.139.1] - 2026-02-27

### Changed

- Documentation: add v2.140.0 changelog entries [skip ci]

### Fixed

- add Python >= 3.10 pre-check before cisco-ai-skill-scanner install (t1351) (#2472)

## [2.139.0] - 2026-02-27

### Added

- pre-fetch all repo state before pulse to prevent single-repo tunnel vision (#2471)

### Changed

- Documentation: move changelog entries to [Unreleased] for release script [skip ci]
- Documentation: add v2.139.0 changelog entries for pulse seed state [skip ci]
- Refactor: strengthen 'Intelligence Over Determinism' as core harness principle (#2467)
- Refactor: simplify pulse.md — 622 to 127 lines, trust intelligence over deterministic rules (#2465)

### Fixed

- replace arbitrary 5-minute time budget with 'run until done, then exit' (#2466)
- use full path scripts/commands/pulse.md in all agent references (#2459)
- add mandatory OPEN state check before dispatching workers (#2455)
- pulse should close open issues labeled status:done (#2456)
- add broader dedup search before fallback issue creation (#2447) (#2454)
- add local dev routing to Build+ Domain Expertise Check table (#2453)

## [2.138.0] - 2026-02-27

### Added

- add cross-repo TODO-to-issue sync in supervisor pulse (#2451)

### Changed

- Documentation: add Intelligence Over Scripts to system prompt and PR issue-linkage guidance (#2446)

### Fixed

- prevent worker issue hijacking and require cross-repo TODO commit+push (#2450)

## [2.137.0] - 2026-02-27

### Added

- add longform talking-head video pipeline with MiniMax TTS, VEED Fabric, and InfiniteTalk (#2445)

### Changed

- Refactor: merge pulse-repos.json into repos.json with slug field (#2448)

### Fixed

- add local_only field and support nested repo paths (#2449)
- strengthen webfetch error prevention guidance based on 46.8% failure rate analysis (#2444)
- always regenerate pulse plist on setup.sh upgrades (#2442)

## [2.135.1] - 2026-02-27

### Changed

- Version bump and maintenance updates

## [2.134.1] - 2026-02-27

### Changed

- Documentation: update model files from aidevops (t1133)

## [2.134.0] - 2026-02-26

### Added

- add install/serve/pull aliases and update subcommand to local-model-helper.sh (t1338.4) (#2395)
- finalize local-models subagent — integrate session nudge, fix stale markers (#2391)
- add advisory stuck detection for supervisor workers (t1332) (#2393)
- align local tier fallback to haiku and add local to routing table (t1338.1) (#2385)

### Changed

- Documentation: update model files from aidevops (t1133)
- Documentation: add Tier 3 scripts audit report (t1337.1) (#2397)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- skip update check in headless/non-interactive sessions (#2400)
- use jq -sr (raw output) in _count_usage_in_window to prevent JSON-quoted pipe-delimited output (#2389)
- use Linux-first stat format in matterbridge test permissions check (t1328) (#2387)

## [2.133.11] - 2026-02-26

### Changed

- Documentation: changelog for pulse scheduler setup guide
- Documentation: add pulse scheduler setup guide to runners.md — plist creation, reboot behavior, RunAtLoad (#2383)

### Fixed

- add blocker-chain validation, worker time budgets, and dependency chain ordering (#2382)

## [2.133.10] - 2026-02-26

### Changed

- Documentation: changelog for intelligence-driven worker assessment

### Fixed

- replace deterministic kill thresholds with intelligence-driven worker assessment (#2381)

## [2.133.9] - 2026-02-26

### Changed

- Documentation: changelog for tool check timeout fix

### Fixed

- add timeouts to npm/brew/pip queries to prevent update hangs (#2286) (#2380)

## [2.133.8] - 2026-02-26

### Added

- pulse auto-resolves blocked issues — checks blockers, unblocks when resolved, comments why (#2379)

### Changed

- Documentation: changelog for blocked issue resolution

## [2.133.7] - 2026-02-26

### Changed

- Documentation: changelog for headless greeting fix

### Fixed

- skip greeting/question in headless command sessions (pulse, full-loop) (#2377)

## [2.133.6] - 2026-02-26

### Added

- add prompt-guard-helper.sh for chat input injection defense (t1327.8) (#2374)
- add outbound leak detection at bot send boundary (t1327.9) (#2373)

### Changed

- Documentation: changelog for pulse autonomy v2 fix

### Fixed

- stronger autonomous execution enforcement in pulse — prevent report-and-stop pattern (#2376)

## [2.133.5] - 2026-02-26

### Added

- t1338.5 usage logging and disk management for local models (#2340)

### Changed

- Documentation: changelog for pulse autonomy fix and housekeeping

### Fixed

- enforce autonomous execution in pulse — never ask user for confirmation (#2368)
- add prevention rules for top 5 recurring error patterns (#2367)
- migrate repo-sync-helper.sh launchd label to sh.aidevops convention (#2365)

## [2.133.4] - 2026-02-26

### Changed

- Documentation: add changelog for pulse-repos.json and plist fix

### Fixed

- pulse.md reads repos from pulse-repos.json instead of hardcoding (#2361)

## [2.133.3] - 2026-02-26

### Added

- add usage logging and disk management for local models (#2358)

### Changed

- Documentation: add changelog entry for dispatch CLI fix

### Fixed

- enforce opencode run for headless dispatch — never use claude CLI (#2359)

## [2.133.2] - 2026-02-26

### Changed

- Documentation: add changelog entry for dedup script archival

## [2.133.1] - 2026-02-26

### Changed

- Documentation: add changelog entry for supervisor pulse guidance improvements

### Fixed

- Improve supervisor pulse guidance — dedup, blocked issues, stuck workers (#2350)

## [2.133.0] - 2026-02-26

### Added

- Add design principles checklist to UI verification workflow (#2349)

### Changed

- Documentation: add changelog entry for design principles

## [2.132.0] - 2026-02-26

### Added

- add agent-driven issue label lifecycle to full-loop and pulse (#2347)
- add UI verification workflow for design/layout tasks (#2346)
- auto-update TODO.md proof-log on PR merge (#2338)
- t1338.4 create local-model-helper.sh for llama.cpp inference management (#2334)
- add opus strategic review phase to supervisor pulse (t1340) (#2333)
- PR-merge triggered issue-sync for closing hygiene (t1339)

### Changed

- Documentation: recommend subscription plans over API billing for regular use (#2345)

### Fixed

- strategic review — add root cause analysis with dedup against existing work (#2339)
- strategic review — cross-repo discovery, action/TODO split, concurrency awareness (#2336)
- add --repo flag to gh CLI calls in PR-merge sync jobs

## [2.131.0] - 2026-02-25

### Added

- add structural thinking, scientific reasoning, and reasoning responsibility to build.txt (#2315)
- session miner — daily self-improvement pulse from session data (#2313)

### Changed

- Documentation: add launchd/cron naming convention to AGENTS.md (#2319)
- Documentation: t1306 mark stream hooks upstream PR complete with brief (#2318)
- Documentation: add build-agent routing instruction for all primary agents (#2314)
- Documentation: t1311 post-migration review of swarm DAG research (#2306)

### Fixed

- t1327.2 address PR review feedback on SimpleX subagent docs (#2317)
- add dispatch dedup helper with normalized title matching (#2310) (#2312)
- distinguish advisory vs critical failures in postflight workflow (#2308)

## [2.130.0] - 2026-02-25

### Added

- add mandatory closing comment gate to full-loop workers (#2297)

### Changed

- Documentation: add task briefs for t1335-t1337 — archive and simplify redundant orchestration scripts

### Fixed

- mark t1314 complete — batch concurrency bypass resolved by PR #2236 and obsoleted by supervisor refactor #2291
- scrub private repo names from public issue tracker and add automated sanitization (#2303)
- add cross-repo routing rule to prevent wrong-repo task creation (#2302)
- exclude currency/pricing patterns from shell-local-params rule false-positives (#2296)

## [2.129.0] - 2026-02-25

### Added

- add self-improvement principle and agent routing to pulse system (#2295)
- t1331 — standalone circuit breaker for AI pulse supervisor (#2294)
- t1327.6 Matterbridge integration for SimpleX-Matrix bridging
- add SimpleX Chat bot API research report (t1327.1) (#2258)
- t1328 matterbridge agent + t1329 cross-review judge pipeline (#2267)

### Changed

- Refactor: replace 37K-line bash supervisor with 123-line AI pulse system (#2291)
- Documentation: rebase and consolidate SimpleX Chat subagent documentation (t1327.2) (#2266)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- make cmd_update() resilient to dirty tree, diverged history, and detached HEAD (#2289)
- prevent aidevops update from dirtying git working tree (#2286) (#2287)
- add CI failure debugging guidance to worker protocol (#2283)
- sanity-check grep -c arithmetic errors from whitespace in output (#2280)

## [2.127.1] - 2026-02-25

### Fixed

- gather_task_state query references non-existent worker_pid column — Phase 3 completely broken (#2275)

## [2.127.0] - 2026-02-25

### Added

- cross-repo issue/PR visibility in supervisor AI context + concurrency underutilisation alerting (#2272)

### Changed

- Documentation: update model files from aidevops (t1133)

### Fixed

- unpin stale supervisor health issues when closing or replacing them (#2270)

## [2.126.0] - 2026-02-25

### Added

- support .aidevops.json project config in claim-task-id.sh (t1322) (#2237)
- increase AI timeouts to 30s and add deferred re-evaluation queue (t1325) (#2242)
- AI-based issue duplicate detection and auto-dispatch assessment (t1324) (#2241)
- align repo-sync-helper.sh with auto-update-helper.sh patterns (t1264.2) (#2200)

### Changed

- Documentation: add SimpleX (t1327) and Matterbridge (t1328) planning artifacts (#2255)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Refactor: t1160.3 — align runner-helper.sh CLI resolution with dual-CLI architecture (#2231)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: t1321 integration test results — final t1311 migration audit (#2229)
- Refactor: t1318-t1320 migrate check_task_staleness() to AI, document mechanical modules (#2226)
- Documentation: update model files from aidevops (t1133)
- Refactor: t1315 migrate pulse.sh get_task_timeout() to AI classification (#2225)
- Refactor: t1313 migrate dispatch.sh decision logic to AI (#2224)
- Refactor: t1312 remove dead code stubs + retire evaluate_worker heuristic tree (#2221)
- Refactor: migrate should_run_routine() from case-statement to AI scheduling (t1317) (#2220)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Refactor: replace deterministic supervisor lifecycle with AI-first decision engine (#2206)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update t1305 issue draft with current upstream status (t1305) (#2201)

### Fixed

- resolve bare tier names to full model strings before DB storage (#2256)
- resolve merge conflict markers in TODO.md (t1305/t1306, t1107)
- exclude currency patterns from shell-local-params rule (t1323) (#2238)
- prevent duplicate supervisor health issues via label-based lookup and dedup guard (#2243)
- register blocked tasks in DB during auto-pickup instead of skipping (#2239)
- blocked-by parser matches backtick-quoted code in task descriptions (#2232)
- bash 3.2 compatibility for routine-scheduler cache (#2222)
- add Phase 3d to merge open PRs for verified tasks and adopt orphan PRs (#2205)

## [2.125.1] - 2026-02-24

### Changed

- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- prevent TTSR messagesTransformHook infinite correction loop (#2203)
- cron.sh script_path resolves to wrong directory (GH#2160), unblock t1311, add t1314 for batch concurrency fix (GH#2163) (#2193)
- prevent undefined content in memory store (t1302) (#2125)
- pass task_line to find_closing_pr in audit — fixes false no_pr_linkage for auto-reaped tasks (t1158) (#2197)
- add sequential dependency enforcement for t1120 subtask chain (t1257) (#2195)

## [2.125.0] - 2026-02-23

### Added

- add executable verify blocks for task briefs (t1313) (#2187)
- add container pool manager for supervisor (t1165.2) (#2184)
- link task IDs to GitHub issues in health dashboard alerts (#2171)

### Changed

- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- clear dedup guard state on task reset to prevent false cancellations (#2189)
- ensure task briefs are copied into worktrees at dispatch time (#2188)
- guard MEMORY_DB with default empty to prevent unbound variable crash (#2186)
- resolve three supervisor pulse-blocking bugs (#2185)
- align OAuth routing tests with PR #2173 (opencode is sole worker CLI) (#2180)
- correct repo slug anomalyco/aidevops to marcusquinn/aidevops (#2181)
- force opencode as sole worker CLI, remove OAuth routing to claude CLI (#2173)
- bash 3.2 compatibility and readonly variable conflicts (#2172)

## [2.124.2] - 2026-02-22

### Changed

- Documentation: update model files from aidevops (t1133)

### Fixed

- kill running osgrep processes before cleanup to prevent index rebuilds (#2170)

## [2.123.5] - 2026-02-22

### Added

- add intent tracing to OpenCode plugin tool call logging (t1309) (#2153)

### Changed

- Documentation: add hashline edit format reference (t1310) (#2151)

### Fixed

- safe empty array expansion in _run_generator under set -u

## [2.123.4] - 2026-02-22

### Changed

- Documentation: add changelog entry for v2.123.4
- Documentation: update model files from aidevops (t1133)

### Fixed

- add npm fallback for OpenCode version detection (#2165)

## [2.123.4] - 2026-02-22

### Fixed

- Add npm fallback for OpenCode version detection when CLI not in PATH during session init (#2165)

## [2.123.3] - 2026-02-22

### Added

- mandatory task briefs with session provenance and conversation context (#2116)

### Changed

- Documentation: add changelog entry for v2.123.3
- Documentation: update TODOs t1305, t1306, t1309 with OpenCode v1.2.x release notes

### Fixed

- detect OpenCode version via CLI instead of hardcoded bun package.json path (#2164)

## [2.123.3] - 2026-02-22

### Fixed

- Detect OpenCode version via CLI instead of hardcoded bun package.json path (#2164)

## [2.123.2] - 2026-02-22

### Added

- add quick tool staleness check to aidevops update (#2161)

### Changed

- Documentation: add changelog entry for v2.123.2

## [2.123.2] - 2026-02-22

### Added

- Quick tool staleness check in `aidevops update` — checks key tools (opencode, gh) and offers to run full update (#2161)

## [2.123.1] - 2026-02-22

### Changed

- Documentation: add changelog entries for v2.123.0 and v2.123.1

### Fixed

- use npm for tool updates and capture positional params as locals (#2158)

## [2.123.1] - 2026-02-22

### Fixed

- Use npm (not bun) for all tool update commands in tool-version-check.sh — bun not guaranteed installed (#2158)
- Fix OpenCode package name from `opencode` to `opencode-ai` in tool registry (#2158)
- Capture positional params as locals in run_with_spinner after shift (#2158)

## [2.123.0] - 2026-02-22

### Added

- NetBird self-hosted mesh VPN agent with multi-platform support

## [2.122.5] - 2026-02-22

### Added

- expand supervisor health issue with per-task detail and typed attention breakdown (#2156)

### Changed

- Documentation: add changelog entry for v2.122.5

### Fixed

- suppress Homebrew auto-update globally in run_with_spinner for all brew commands (#2157)

## [2.122.5] - 2026-02-22

### Fixed

- Suppress Homebrew auto-update globally in run_with_spinner for all 10 brew install call sites (#2157)

## [2.122.4] - 2026-02-22

### Changed

- Documentation: add changelog entry for v2.122.4
- Documentation: update model files from aidevops (t1133)

### Fixed

- export HOMEBREW_NO_AUTO_UPDATE so it propagates to backgrounded brew install (#2155)

## [2.122.4] - 2026-02-22

### Fixed

- HOMEBREW_NO_AUTO_UPDATE not propagating to backgrounded brew install, causing duplicate 50MB index download (#2155)

## [2.122.3] - 2026-02-22

### Added

- add spinner to brew/apt/dnf/yum/pacman/apk installs during setup (#2154)

### Changed

- Documentation: add changelog entry for v2.122.3

## [2.122.3] - 2026-02-22

### Added

- Spinner feedback for package manager installs during setup (brew, apt, dnf, yum, pacman, apk) (#2154)

## [2.122.2] - 2026-02-22

### Changed

- Documentation: add changelog entry for SETUP_MODULES_DIR hotfix

### Fixed

- curl install dies at SETUP_MODULES_DIR under set -e on fresh machines (#2149)

## [2.122.1] - 2026-02-22

### Changed

- Documentation: add changelog entry for curl install fix

### Fixed

- curl install silently exits — bootstrap guard before source lines (#2148)

## [2.122.0] - 2026-02-22

### Added

- add idle-gated tool auto-update to keep all installed tools fresh (#2145)
- worker-count concurrency model and parallel sibling dispatch (#2146)
- add fix_ci action to supervisor AI lifecycle for automatic CI repair (#2144)

### Changed

- Documentation: add changelog entries for v2.122.0
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- disable Phase 4e PPID=1 orphan kill sweep in pulse.sh (#2143)

## [2.121.0] - 2026-02-21

### Changed

- Refactor: eliminate evaluating state race condition in supervisor pulse (#2056)
- Refactor: add build_cli_cmd() abstraction to replace duplicated CLI branches (t1160.1) (#2053)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- add ai-chat-sidebar to subagent-index.toon (t1267) (#2049)
- wire -needed blocker tags into cron auto-pickup and add park_task AI action (t1287) (#2052)

## [2.120.0] - 2026-02-21

### Added

- extend skills discovery with skills.sh registry search (t1280) (#2035)
- harden Gitea API adapter with error checking, label caching, pagination, and search (t1120.2) (#2031)

### Changed

- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: add Repo Sync section to AGENTS.md (t1264.4) (#2023)

### Fixed

- resolve BSD sed regex, dedup suppression, and add adaptive AI pulsing (t1285) (#2043)
- create one GitHub issue per ID in claim-task-id.sh --count N batch allocation (#2045)
- extend create_improvement dedup window + add recent fixes context (t1284) (#2040)
- wp-helper.sh run_wp_command() CONFIG_FILE not propagated from get_site_config subshell (t1279) (#2028)

## [2.119.3] - 2026-02-20

### Changed

- Documentation: add changelog entries for t1276

## [2.119.2] - 2026-02-20

### Added

- add repo-sync parent dirs onboarding question to onboarding-helper.sh (t1264.3) (#2016)

### Changed

- Documentation: add changelog entries for upcoming release
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- document t1200 merge conflict resolution — no conflict exists, all subtasks merged (t1274) (#2020)

## [2.119.1] - 2026-02-20

### Changed

- Documentation: add changelog entries for v2.120.0 (t1273)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

## [2.119.0] - 2026-02-20

### Added

- add missing MuAPI endpoints — specialized apps, storyboarding, payments (#2013)
- add t1271 mobile-app-dev and browser-extension-dev agents task
- auto-detect plan refs from PLANS.md Task/TODO field in compose_issue_body (t1268) (#2000)

### Changed

- Documentation: add changelog entries for v2.119.0
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

## [2.118.0] - 2026-02-20

### Added

- add t1269 — fix stuck evaluating tasks with crash-resilient evaluation
- add 'get' command to secret-helper.sh for programmatic secret retrieval (#1990)
- add daily repo sync via repo-sync-helper.sh (t1264) (#1989)

### Changed

- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)

### Fixed

- resolve SIGPIPE in _launchd_is_loaded under pipefail (t1265)
- skip LaunchAgent plist rewrite when content unchanged (t1265)
- supervisor auto-pickup skips tasks with assignee:/started: fields (t1062) (#1519)
- exclude canceled tasks from 7-day success rate metric (t1248) (#1983)

## [2.117.0] - 2026-02-19

### Added

- add local-hosting.md agent — comprehensive localdev knowledge base (t1224.6) (#1939)
- add auto-unblock detection for tasks with resolved blockers (t1243) (#1935)
- add unified localdev dashboard with cert status, process health, and LocalWP sites.json (t1224.5) (#1934)
- add trivial bugfix threshold bypass for auto-dispatch eligibility (t1241) (#1930)
- implement localdev branch — subdomain routing for worktrees (t1224.3) (#1916)
- implement localdev add/rm commands (t1224.2) (#1908)
- add VirusTotal IP reputation provider (t1200.4) (#1871)
- add ip-reputation agent doc, /ip-check slash command, subagent index + AGENTS.md updates, per-subcommand --help (t1200.3) (#1867)
- add launchd scheduler backend for macOS (t1219) (#1864)
- add AI-powered semantic dedup for task creation (t1220) (#1863)
- add ip-reputation-helper.sh with 5 free-tier providers (t1200.1) (#1856)
- break down t1200 into 3 dispatchable subtasks (t1212) (#1842)
- tune worker hung timeout based on task ~estimate field (t1199) (#1826)
- add auto-subtasking detection and cross-repo dispatch fairness (t1188.2) (#1827)
- add per-task-type hang timeout tuning and worker heartbeat (t1196) (#1819)
- add multi-platform detection and API adapters for Gitea/GitLab issue sync (t1120.3) (#1815)
- expand blocker statuses for auto-dispatch eligibility assessment (t1188.1) (#1810)
- add multi-repo TODO scanning and auto-dispatch eligibility to AI context (#1801)
- filter verified/canceled tasks from AI context snapshot (t1178) (#1779)
- add supervisor DB cross-reference to issue audit to reduce false positives (t1156) (#1773)
- add auto-dispatch eligibility assessment to supervisor AI reasoning (t1134) (#1782)
- add Phase 0.6 queue-dispatchability reconciliation (t1180) (#1783)
- add model cost-efficiency check to supervisor dispatch (t1149) (#1769)
- add completed-task exclusion list to supervisor AI context (t1148) (#1768)
- add canceled-task sync between supervisor DB and TODO.md (t1131) (#1727)
- Phase 3a — auto-adopt untracked PRs into supervisor pipeline (#1704)
- add supervisor self-healing for stuck evaluating tasks, dispatch stalls, and action executor robustness (#1683)
- add last_skill_check and skill_updates_applied to auto-update state schema (t1081.3) (#1638)
- add --non-interactive headless support (t1081.2) (#1630)
- add comprehensive AI supervisor e2e test suite (t1085.7) (#1635)
- wire Phase 14 AI supervisor pipeline into pulse.sh (t1085.5) (#1617)
- add PR template with changelog and diff summary (t1082.4) (#1615)
- add Phase 13 skill update PR pipeline to supervisor pulse cycle (t1082.2) (#1610)
- add AI supervisor reasoning engine (t1085.2) (#1609)
- add AI supervisor context builder (t1085.1) (#1607)
- add daily skill freshness check to auto-update-helper.sh (t1081) (#1591)
- update context7 agent with skill registry, telemetry disable, and package rename (#1570)
- add tenant-aware config, server refs, and SSH config integration to wp-helper.sh (t1059) (#1568)

### Changed

- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: t1255 duplicate of t1253 — cross-repo dispatch investigation complete (#1961)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: reflect localdev architecture in localhost.md, AGENTS.md, subagent-index.toon (t1224.9) (#1953)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: add Turbostarter/Turborepo quirks to local-hosting.md (t1224.7) (#1943)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: update model files from aidevops (t1133)
- Documentation: add dual-CLI architecture plan (t1160) — OpenCode primary + Claude Code fallback
- Documentation: document daily skill refresh and repo version wins on update (t1081.4) (#1639)

### Fixed

- improve semantic dedup to prevent duplicate task creation (t1218) (#1969)
- resolve stale evaluating recovery false positives in Phase 0.7 (t1258) (#1966)
- reduce stale-evaluating frequency via rate limit cooldown and eval checkpoint (t1256) (#1963)
- treat 'failed' and 'blocked' as terminal in subtask sibling ordering (t1253) (#1959)
- reduce stale-evaluating rate via heartbeat, configurable timeout, and PR fast-path (t1251) (#1952)
- reduce stale-evaluating recovery frequency with fast-path detection (t1250) (#1950)
- auto-unblock tasks when blocker is deployed/verified in DB (t1247) (#1945)
- separate IFS variable declaration from assignment in issue-sync-helper.sh (t1122) (#1941)
- remove hardcoded t1243 task ref from auto-unblock commit message (t1246) (#1938)
- persist PR URL to DB immediately in evaluate_worker() to reduce stale evaluating (t1245) (#1940)
- resolve TODO.md stash merge conflicts — keep t1238+t1239, t1241, merge t1244 metadata (t1244) (#1933)
- prevent cross-repo subtask misregistration in create_subtasks (t1240) (#1925)
- add cross-repo task registration validation to prevent misregistration (t1239) (#1926)
- create_subtasks executor edge cases causing recurring failures (t1238) (#1924)
- block cross-repo subtask creation when task not in DB + skip completed parents (t1237) (#1919)
- replace declare -A with bash 3.2-compatible grep lookup in ai-context.sh (t1236) (#1918)
- guard cmd_push() against cross-repo issue creation (t1235) (#1913)
- add cross-repo guard to issue-sync-helper.sh (t1235) (#1912)
- remove misplaced private repo subtasks from aidevops TODO.md (privacy breach)
- strengthen execute_action_plan array validation guard (t1223) (#1872)
- add post-write verification to create_subtasks executor (t1217) (#1858)
- add semantic dedup to AI task creation to prevent duplicate tasks (t1218) (#1859)
- add subtask visibility to eligibility assessment and post-exec verification (t1214) (#1850)
- write diagnostic actions log on parse failure for better observability (t1211) (#1843)
- document create_subtasks required fields in AI reasoning prompt (t1210) (#1839)
- reconcile supervisor DB state inconsistencies for running/evaluating/pr_review (t1208) (#1837)
- harden AI actions pipeline against empty/malformed model responses (t1197) (#1823)
- harden AI supervisor pipeline against 'expected array' parsing errors (t1201) (#1829)
- add -n flag to tea CLI commands for non-interactive mode (t1121) (#1814)
- add Phase 0.8 stale running task recovery using started_at (t1193) (#1813)
- treat empty/non-JSON AI responses as empty action plan (t1189) (#1807)
- pass task model to cmd_reprompt and skip escalation for infra failures (t1186) (#1806)
- harden AI actions pipeline against empty/malformed model responses (t1187) (#1805)
- harden AI pipeline JSON parser against whitespace responses and improve failure logging (t1184) (#1797)
- strip ANSI codes from opencode output to fix AI actions pipeline parse errors (t1182) (#1792)
- 3 supervisor pipeline bugs — PR-aware reaping, atomic eval transitions, batch merge (#1790)
- handle concurrency guard empty output in AI pipeline to eliminate rc=1 errors (t1157) (#1781)
- add double-check pattern in cmd_push to prevent duplicate issue creation (t1142) (#1741)
- remove backticks from t1134 description to prevent parser artifact (t1159) (#1776)
- eliminate jq JSON parsing errors from shell variable interpolation in supervisor (t1125) (#1702)
- require new_priority field in adjust_priority AI actions (t1126) (#1703)
- prevent duplicate GitHub issues by using API list instead of search index (#1715)
- skip markdown code-fenced lines in TODO.md parser (t1124) (#1692)
- make JSON parser handle multiple code blocks and unclosed blocks (t1123) (#1675)
- prevent git stdout noise from breaking jq action logging (t1106) (#1654)
- increase AI reasoning timeout from 120s to 300s (t1085) (#1643)
- use --format default for opencode run (text is invalid) (t1085) (#1642)
- remove artificial pulse counter from Phase 14, use natural guards (t1085) (#1641)
- replace GNU timeout with portable fallback for macOS cron (t1085) (#1640)
- expand AI reasoning prompt with self-improvement and efficiency analysis (t1085) (#1614)
- add efficiency guards to AI reasoning engine (t1085.2) (#1611)
- remove hardcoded t1082 task ID from skill-update-helper.sh pr pipeline (#1608)
- address CodeRabbit feedback on auto-update-helper.sh (t1084) (#1597)
- align haiku and opus model IDs to non-dated aliases (t1083) (#1595)
- remove SC2034 unused variables and SC2068/SC2221 warnings across 9 files (t1077) (#1576)
- cap verification retries, recover stuck verifying state, fix bot review dismissal (t1075) (#1566)

## [2.116.0] - 2026-02-17

### Added

- add t1070 — post blocked reason comments on GitHub issues
- create tech-stack-lookup.md orchestrator agent (t1063.2) (#1531)
- add tech stack lookup agent tasks t1063-t1068 — open-source BuiltWith alternative

### Changed

- Documentation: add v2.116.0 changelog entries

### Fixed

- auto-retry timed-out workers before marking failed (t1074) (#1560)
- multi-commit rebase loop + sequential subtask dispatch (t1072, t1073) (#1558)
- prevent pulse crash when PR mergedAt is null (t1071) (#1553)
- add t1071 — pulse Phase 3b2 crash on mergedAt:null kills rebase retry
- dedup_todo_task_ids removes duplicates instead of renaming (t1069) (#1549)
- remove duplicate task entries t1069-t1077 and merge conflict markers, add t1069 dedup fix task
- wp-helper.sh SSH stdin consumption and Cloudways template path (t1057, t1058) (#1513)

## [2.116.0] - 2026-02-17

### Added

- Tech stack lookup system — open-source BuiltWith alternative with multiple providers (t1063-t1068)
  - Unbuilt.app provider agent (t1064)
  - CRFT Lookup provider agent (t1065)
  - Open Tech Explorer provider agent (t1066)
  - Wappalyzer OSS provider agent (t1067)
  - Reverse tech stack lookup with filtering (t1068)
  - `/tech-stack` slash command (t1063.3)
  - tech-stack-lookup.md orchestrator agent (t1063.2)
- Qwen3-TTS as TTS provider in voice agent — Apache-2.0, 10 languages, 97ms streaming latency (t1061)
- Post blocked reason comments on GitHub issues when status:blocked is applied (t1070)

### Fixed

- **Critical**: Pulse crash on `mergedAt:null` — `grep -o` returned exit 1 under `set -euo pipefail`, killing the entire pulse and preventing Phase 3.5 rebase retry and Phase 3.6 opus escalation from ever running (t1071)
- **Critical**: `git rebase --continue` failed in headless/cron — `TERM` unset caused nano editor error, aborting all AI-resolved rebases (t1071)
- Multi-commit rebase loop — branches with multiple conflicting commits are now fully rebased instead of aborting after the first conflict (t1072)
- Sequential subtask dispatch — subtasks (e.g., t1063.1, t1063.2) now dispatch in order instead of in parallel, preventing merge conflicts from sibling tasks modifying the same files (t1073)
- Auto-retry timed-out workers — Phase 4 now checks retries remaining before marking failed; workers with existing PRs transition to pr_review instead (t1074)
- dedup_todo_task_ids() now deletes merge-conflict duplicates instead of renaming them to ghost task IDs (t1069)
- wp-helper.sh SSH stdin consumption fix (t1057)
- Cloudways template path fix (t1058)

## [2.115.22] - 2026-02-16

### Added

- add status:needs-testing label for tasks awaiting manual/integration testing (#1505)

### Changed

- Documentation: add changelog entry for t1056 Intel brew fix

### Fixed

- issue-sync includes PR proof-log and error context when closing issues (t1055) (#1504)
- defer batch post-completion actions to end of pulse cycle (t1052) (#1498)

## [2.115.21] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.20] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.19] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.18] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.17] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.16] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.15] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.14] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.13] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.12] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.11] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.10] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.9] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.8] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.7] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.6] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.5] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.4] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.3] - 2026-02-15

### Changed

- Version bump and maintenance updates

## [2.115.2] - 2026-02-15

### Fixed

- auto-verify deployed tasks without VERIFY.md entries (t1051) (#1494)

## [2.115.1] - 2026-02-15

### Added

- add Phase 3b2 reconciliation and triage command to supervisor (#1488)

### Fixed

- swap stat -f %m to Linux-first order for cross-platform compat (#1491) (#1492)
- Phase 3b2 and triage gh pr view fails from cron (missing --repo) (#1490)
- Phase 3b2 and triage must not skip verification for verify_failed tasks (#1489)
- revert 5 falsely completed verify_failed tasks (t1043, t1044.2, t1048, t1049, t1050)
- suppress quality gate console noise, keep secrets-only TUI alerts (#1487)

## [2.115.0] - 2026-02-15

### Added

- Add cross-document linking for email collections (#1472)
- add MIME parsing for .eml/.msg to document-creation-helper.sh (t1044.1) (#1420)
- add Synapse Admin API helpers to matrix-dispatch-helper.sh (t1056.2) (#1471)
- add contact deduplication and update-on-discovery (t1044.4) (#1436)
- implement atomic task ID allocation with CAS push loop (t1047) (#1458)
- add comprehensive test suite for entity extraction (t1051.6) (#1462)
- add Phase 3.6 — escalate rebase-blocked PRs to opus worker (#1483)

### Fixed

- cap quality hook console output to prevent TUI flooding (#1486)
- improve escalation lock with PID tracking and post-dispatch creation (#1485)
- hoist max_retry_cycles to function scope for Phase 3.6 access (#1484)
- stash dirty worktree before rebase to prevent 'uncommitted changes' error (#1481)
- abort stale rebase state before retrying (#1480)
- handle AI-completed rebase and increase max attempts (#1477)
- detect AI-completed rebase and increase max attempts (t1048) (#1478)
- ai-research tool uses OAuth from auth.json instead of requiring ANTHROPIC_API_KEY (#1475)

## [2.114.0] - 2026-02-14

### Added

- integrate normalize with convert pipeline (#1456)

## [2.113.1] - 2026-02-14

### Added

- add Reader-LM and RolmOCR conversion providers (t1043) (#1411)

### Fixed

- resolve symlink in npm global install CLI wrapper
- implement check-regression subcommand, fix 24 SonarCloud findings, rate-limit Phase 10c (#1437)
- align verify ShellCheck with CI severity and fix Phase 7b reconciliation (#1406)

## [2.113.0] - 2026-02-13

### Added

- add E2E audit pipeline verification test (t1032.8) (#1381)
- add document creation agent with OCR support (t1042) (#1405)
- wire Phase 10b to unified audit orchestrator with fallback (t1032.5) (#1377)
- add Phase 3.5 auto-retry for merge-conflict tasks (t1029) (#1355)
- add issue title update with task ID prefix after allocation (t1028) (#1353)
- add action:model issue label tracking to supervisor (t1010) (#1342)
- auto-unclaim stale worker assignments after 2h timeout (t1024) (#1340)
- per-repo health issues — stats filtered by repo for privacy (#1335)
- per-runner health issues + update only on stats change (#1332)
- runner labels on health issue + verify_failed in title (#1330)
- operational health issue title with runner/available/claimed/blocked counts (#1324)
- update pinned health issue title with live queue stats on each pulse (#1321)
- show CPU% as primary in TUI dashboard (t1020) (#1320)
- add pre-dispatch reverification for previously-claimed tasks (t1008) (#1316)
- protect assignee ownership in supervisor (t1017, t1019) (#1315)
- PR task ID validation — test harness + CI workflow patch (t318.5) (#1260)

### Changed

- Documentation: align README philosophy with build.txt mission principles (#1360)
- Documentation: expand build.txt mission statement with broader dev scope, resource utilisation, root-cause fixing, and gap awareness (#1358)
- Refactor: update health issue description directly, remove comment machinery (#1333)
- Documentation: add PR task ID check implementation notes (t318.1) (#1284)

### Fixed

- resolve bot review threads and fix triage severity logic (t1041) (#1401)
- Phase 3c must not close issues for no_pr/task_only deployments (#1391)
- add Phase 3c to reconcile terminal DB states with GitHub issues (#1390)
- use correct column names (from_state/to_state) in fix-cycle count query (#1388)
- guard complete->deployed transition to require PR merge when pr_url exists (t1030) (#1385)
- migrate legacy [Supervisor] health issue to [Supervisor:username] format (t1036) (#1383)
- restore ALL_STATUS_LABELS constant lost in t1031 modularisation (t1035) (#1375)
- resolve TODO.md merge conflict markers (t1010/t1025 duplicate)
- use relative path as agent name to prevent collisions (t1015) (#1336)
- health issue progress uses actionable count, excluding canceled/skipped (#1323)
- wire resolve_rebase_conflicts() into rebase_sibling_pr() for AI-assisted conflict resolution (t1021) (#1322)
- plugin config hook overrides worker osgrep disabled setting (#1296)
- add PATH and GH_TOKEN detection to supervisor cron install (t1006) (#1291)
- beads-sync-helper.sh accept positional args (t1007) (#1292)
- coderabbit pulse gh auth fails in cron (no keyring access) (#1288)
- resolve SonarCloud quality gate failure and all 16 code smells (#1286)

## [2.112.0] - 2026-02-12

### Added

- enforce task ID in PR titles for audit traceability (t318.2) (#1283)
- add DB-TODO reconciliation pulse phase (t1001) (#1275)

### Changed

- Documentation: move changelog entries to [Unreleased] for version-manager
- Documentation: add v2.112.0 changelog entries

### Fixed

- use base-10 arithmetic for task ID comparison to prevent octal parsing errors
- use INSTALL_DIR instead of BASH_SOURCE in deploy_aidevops_agents (t316.4) (#1269)
- use stat -c (Linux) before stat -f (macOS) to prevent unbound variable error on Linux (#1267)

## [2.111.0] - 2026-02-12

### Added

- add mandatory proof-log check to pre-commit hook (t317.1) (#1249)
- complete setup.sh function audit and module assignment (t316.1) (#1233)
- add TODO.md dedup Phase 0.5b to supervisor pulse cycle (t319.4) (#1261)
- complete PR task ID backfill audit (t318.4) (#1255)

### Changed

- Documentation: update AGENTS.md task completion rules (t317.3) (#1250)
- Documentation: add comprehensive verification report for t316.5 (t316.5) (#1241)

### Fixed

- wire escalate_model_on_failure, improve classifier, add auto-upgrade safeguard (#1257)

## [2.110.14] - 2026-02-12

### Added

- create supervisor module skeleton (t311.2) (#1218)
- auto-escalate model to opus on worker failure + extend timeouts (t314) (#1215)
- add pre-dispatch staleness check to prevent wasting worker tokens (t312) (#1211)
- add Phase 10b to auto-create TODO tasks from quality findings (t299) (#1206)

### Changed

- Documentation: add t315 changelog entry for oh-my-opencode fix
- Documentation: add supervisor module map — catalogue 155 functions across 17 domains (t311.1) (#1207)

### Fixed

- make oh-my-opencode removal optional, default to keeping it (#1221)
- add SUPERVISOR_SKIP_STALENESS env var to bypass staleness check (#1217)
- narrow t313 queue priority to cmd_next() dispatch queries only (#1213)

## [2.110.13] - 2026-02-12

### Added

- auto-resolve merge conflicts with escalating strategy (t302) (#1203)
- auto-decompose t311 from PLANS.md (2026-02-12-modularise-oversized-shell-scripts)
- extend Rosetta audit to scan /usr/local/bin and /Applications for x86 binaries
- enhance Rosetta audit with migrate/dry-run, shell linting setup (t301)
- add supervisor Phase 10b — auto-create TODO tasks from quality findings (t299) (#1170)

### Changed

- Documentation: add missing [namespace] argument to plugin init help text (t308) (#1191)
- Documentation: add proof-log for Homebrew/Beads Linux install (OrbStack Ubuntu test)

### Fixed

- add path traversal sanitization to plugin namespaces in setup.sh (t305) (#1188)
- add namespace validation to prevent path traversal in plugin deployment (t306) (#1190)
- reorder migration phases — install ARM before removing x86 (t301)
- add validate_namespace call in plugin init command (t307) (#1189)
- replace undefined SUPERVISOR_STATE_DIR with SUPERVISOR_DIR in Phase 10b (t300) (#1174)

## [2.110.12] - 2026-02-11

### Added

- add Homebrew install offer and Beads binary download fallback for Linux (#1168)

### Changed

- Documentation: add changelog entry for Homebrew/Beads Linux install (#1168)

## [2.110.11] - 2026-02-11

### Added

- workers comment on GH issues when blocked (t296) (#1167)
- auto-create batches when auto-pickup finds new tasks (t296) (#1162)
- graduate 19 high-confidence memories to shared docs (t293) (#1152)

### Changed

- Documentation: add changelog entries for v2.110.11
- Documentation: add explicit PR-required rule for all non-planning changes (t297) (#1160)

### Fixed

- issue-sync title truncation — split at em dash, full description in body (#1165)
- correct SUPERVISOR_AUTO_ISSUE help text default (true -> false) (#1164)
- pass auto-dispatch tag through as GitHub label
- replace hardcoded tag-to-label allowlist with passthrough (t295) (#1154)
- replace template task IDs with placeholders to prevent issue-sync auto-creation

## [2.110.10] - 2026-02-11

### Added

- add OCR approaches research document (t012.1) (#1136)

## [2.110.9] - 2026-02-11

### Added

- write pr:#NNN to TODO.md when closing issues (t280) (#1117)

### Changed

- Refactor: move wavespeed.md to tools/video/ with setup.sh migration (#1106)
- Refactor: migrate YouTube agents from root to content/distribution/youtube/ (#1104)

### Fixed

- pre-dispatch check matched [x] in task description, not checkbox (t290) (#1132)
- find_closing_pr() now reads pr:#NNN format from TODO.md (t291) (#1129)
- PRs now cross-reference GitHub issues via Ref #NNN (t288) (#1118)
- stash dirty working tree before batch auto-release (t276) (#1119)
- guard against marking #plan tasks [x] when subtasks are open (t278) (#1110)
- setup.sh stale file cleanup + false-close audit (t285, t286) (#1111)
- remove 2>/dev/null from cmd_add calls in auto-pickup (t279) (#1109)

## [2.110.8] - 2026-02-11

### Changed

- Documentation: add changelog entry for t284 opencode plugin fix

### Fixed

- unmark t008, t012 as incomplete — subtasks still open, PRs closed due to merge conflicts from parallel dispatch
- remove Zod-incompatible args from opencode plugin tools (t284)

## [2.110.7] - 2026-02-11

### Changed

- Documentation: changelog for t283 string lookup fix

### Fixed

- replace associative array with string lookup in cmd_close (t283) (#1086)

## [2.110.6] - 2026-02-11

### Changed

- Documentation: changelog for t283 set -u fix

### Fixed

- associative array lookup under set -u in cmd_close (t283) (#1085)

## [2.110.5] - 2026-02-11

### Changed

- Documentation: add changelog entry for t283 issue-sync performance fix

### Fixed

- cmd_close pre-fetches open issues to avoid 2000+ API calls per run (t283) (#1084)

## [2.110.4] - 2026-02-11

### Added

- auto-decompose t012 from PLANS.md (ocr-invoicereceipt-extraction-pipeline)
- auto-decompose t008 from PLANS.md (aidevops-opencode-plugin)
- default output to ~/Downloads/higgsfield/ for interactive sessions (t270) (#1054)

### Changed

- Documentation: add changelog entries for v2.110.4

### Fixed

- verify_gh_cli accepts GH_TOKEN/GITHUB_TOKEN env vars for GitHub Actions compatibility (#1083)
- recognize pr:#NNN field as completion evidence in issue-sync close (#1075)
- remove unsupported --metadata flag from auto-decomposition cmd_add (#1071)
- prevent shell injection and race conditions in issue-sync workflow (#1070)
- unify image selector for generation detection (t267) (#1068)
- use resolve_ai_cli() and standard dispatch pattern for decomposition worker (t274) (#1066)

## [2.110.3] - 2026-02-11

### Added

- add UGC brief storyboard template to story.md and image.md (t272) (#1055)
- auto-recall memories in Build+ workflow and session start (t273) (#1056)
- add --count flag to download command to limit downloads (t268) (#1052)
- add results-driven mission principle and completion summary instruction (#1050)
- respawn supervisor after batch completion when memory exceeds threshold (t264.1) (#1043)
- add domain expertise check to Build+ workflow (step 2b) (#1039)
- supervisor session memory monitoring with respawn detection (t264) (#1040)
- add infinite loop guard for deploying auto-recovery (t263) (#1036)
- exclude skill reference files from subagent stub generation (t258) (#1035)
- add WaveSpeed AI service agent with REST API helper (t258) (#1016)
- include task description in worker session titles (t262)
- accept planning-only PRs for planning tasks (t261) (#1024)
- add Runway API agent for video, image, and audio generation (#1015)
- add comfy-cli agent for ComfyUI automations (t259) (#1020)
- fix deploying->deployed transition stuck state (t248) (#1018)

### Changed

- Documentation: add changelog entries for v2.110.3
- Documentation: add auto-dispatch tagging guidance for TODO creation (t273) (#1051)
- Documentation: document t247 clean_exit_no_signal reduction strategy (t247) (#1038)
- Refactor: simplify shared UI helpers with guard clauses and dedup (t250.5) (#1034)
- Refactor: extract generateVideo() into 8 focused helpers (t250.3) (#1032)
- Refactor: extract generateImage() into 6 focused helpers (t250.2) (#1021)

### Fixed

- sanitize supervisor arithmetic to prevent syntax errors (#1062)
- redirect Phase 3/3b stderr to log and capture errors (t265) (#1061)
- redirect Phase 3/3b stderr to log and capture errors (t265) (#1059)
- add missing DIM color constant for respawn-history output (t264.1) (#1049)
- SCRIPTS_DIR typo breaks quality gate model escalation (set -u unbound variable) (#1037)
- add PR URL discovery for terminal-state tasks (t260) (#1025)
- add --force flag to batch release to handle empty CHANGELOG (t257) (#1023)
- replace crontab stdin pipe with temp file to prevent macOS hang (t254) (#1022)
- prevent worker process accumulation exhausting system RAM (#1031)

## [2.110.2] - 2026-02-11

### Added

- use source file description in generated subagent stubs (t255) (#1017)

## [2.110.1] - 2026-02-11

### Added

- add orchestration commands to quality-sweep-helper.sh for daily sweep (t245.4) (#1013)
- verify API model IDs via platform probing, fix incorrect mappings (t252)
- add Codacy API integration — fetch, normalize, deduplicate (t245.2) (#1000)
- auto-create PR for orphaned branches instead of retrying (t247.2) (#988)
- expand model routing classifier with haiku tier, tag hints, and TODO.md model: field (t246) (#986)
- Higgsfield Cloud API client + model priority fix (#975)
- add quality-sweep-helper.sh with SonarCloud API integration (t245.1) (#984)
- Email Testing Suite cross-references (t214) (#963)
- add unlimited model auto-selection with SOTA quality ranking (t236.2) (#970)
- retroactive verification audit — 292 tasks verified, 69 unverifiable (t238) (#968)
- add dry-run, health-check, and smoke-test to higgsfield-helper (t236.5) (#969)

### Changed

- Documentation: add t249 to changelog
- Refactor: extract parseArgs() into data-driven flag map and main() into command registry (t250.1, t250.4) (#1002)

### Fixed

- inject mandatory read instruction into subagent stubs (t249) (#1014)
- clamp caption scene index to last scene when out of range (t244) (#981)
- replace execSync with execFileSync to prevent shell injection (t243) (#980)
- separate reloadAttempted flag from retryAttempted in waitForGeneration (t242) (#979)
- harden worktree auto-cleanup after deploy (t240) (#978)
- add missing closing brace for batchLipsync function (#976)
- Remotion staticFile path handling, Seedance video download matching, caption normalization (#926)

## [2.110.0] - 2026-02-10

### Added

- add auto-update polling daemon (t231) (#955)
- add retry logic, credit guard, and cost estimation (t236.1) (#962)
- add ShellCheck pre-push gate to worker prompt (t234) (#961)
- add proof-log coverage for all pr_url mutations (t235) (#960)
- auto-dismiss CodeRabbit reviews that block merge pipeline (#952)
- serial merge strategy for sibling subtasks (#951)
- Auto-merge PRs when SonarCloud GH Action passes but external quality gate fails (#947)
- expand Higgsfield UI automation — Cinema Studio, Motion Control, Edit/Inpaint, Upscale, Asset Library (#942)
- link closing PR reference when issue-sync closes issues (t220) (#944)
- disable osgrep in worker MCP configs to save CPU (t221) (#945)
- integrate email accessibility checks into email-health-check + email-design-test (t215.6) (#943)
- add WAVE API integration for comprehensive accessibility analysis (t215.4) (#941)
- update AGENTS.md and cross-references for accessibility (#940)
- surface Lighthouse accessibility as first-class output in pagespeed (#936)
- add Playwright contrast extraction for all visible elements (t215.3) (#937)
- add accessibility-audit-helper.sh — CLI wrapping axe-core, WAVE API, WebAIM contrast, Lighthouse a11y (#935)
- add email-design-test-helper.sh — CLI for local + EOA API email design testing (#930)
- add email-delivery-test-helper.sh — spam testing + inbox placement CLI (t214.4) (#933)
- add email delivery test subagent for spam filter testing and inbox placement (#929)
- add content-level checks to email health check (inspired by EOA Campaign Precheck) (#934)
- add unified web + email accessibility audit agent (t215.1) (#932)
- add critical thinking directive and Socratic pre-flight questions to subjective agents
- email testing suite — design rendering + delivery testing + health check enhancements (t214)
- eager orphaned PR scan after worker evaluation (t216)
- add accessibility & contrast testing for websites and emails (t215)
- auto-deploy agents after supervisor merges PRs (t213)
- add Higgsfield UI automation subagent for subscription credit usage (#797)
- faster PR merge pipeline with parallel CI + review triage (t219) (#922)
- add structured proof-logs for task completion trust (t218) (#921)
- enforce Task tool parallelism in worker prompt + track usage (t217) (#918)
- Thumbnail A/B testing pipeline (t207)
- add content calendar and posting cadence engine (t208)
- multi-channel content fan-out orchestration (t206)
- add voice-pipeline-helper.sh — CapCut cleanup + ElevenLabs transformation chain (t204)

### Changed

- Documentation: update changelog for v2.110.0 release
- Documentation: add email-design-test.md — local Playwright rendering + Email on Acid API v5 integration (#928)
- Documentation: add t220-t223 — issue-sync PR linking, osgrep worker perf, deploying stuck state, PR cross-contamination
- Documentation: mark t135.4/.5/.6/.10/.14 complete — all had merged PRs from Feb 7
- Documentation: mark t198 complete (PR #834 merged previously)
- Refactor: archive 4 remaining fix scripts to _archive/ (t135.12) (#925)
- Documentation: mark t214 complete with PR #923
- Documentation: mark t213, t215, t216 complete; fix corrupted t215 line
- Documentation: mark t204, t206, t208 complete with merged PR links

### Fixed

- add missing local declarations in cmd_transition to prevent cross-contamination (#967)
- add force:true to all generate button clicks to bypass overlay interception (#958)
- asset chain dialog scoping, media upload agreement dismissal, and result download (#956)
- pre-dispatch check for already-merged PRs (#950)
- prevent PR cross-contamination in task linking (#949)
- auto-recover deploying stuck state when deploy completes (#948)
- worker incremental commit protocol to prevent context-exhaustion data loss (t228) (#946)
- setup.sh cross-shell grep -c arithmetic error
- use detect_repo_slug() instead of broken inline regex for GitHub API calls (#902)

## [2.109.0] - 2026-02-10

### Added

- add YouTube slash commands - /youtube setup, /youtube research, /youtube script (#901)
- add cross-shell compatibility step to setup.sh (#900)
- add unified video-gen-helper.sh for Sora 2, Veo 3.1, and Nanobanana Pro APIs (t203) (#885)
- add seed-bracket-helper.sh for AI video generation seed bracketing (t202) (#884)
- add orphaned PR scanner to supervisor pulse (t210) (#882)
- add retry with exponential backoff to PR validation (t211) (#881)
- add distribution channel reference agents (t199.8) (#880)
- create optimization.md - A/B testing, variant generation, analytics loops (#877)
- add character production guide - facial engineering, character bibles, personas (t199.7) (#875)
- add image production guide with Nanobanana JSON templates (#874)
- create content/production/audio.md - voice pipeline, sound design, emotional cues (t199.6) (#873)
- add content/production/video.md - AI video generation guide (t199.5) (#872)
- add content/story.md - narrative design and storytelling frameworks (#849)
- add production/writing.md - scripts, copy, captions (#846)
- enhance worktree registry prune to clean corrupted entries (t197) (#847)
- rewrite content.md as multi-media multi-channel orchestrator (#840)
- enhance research.md with 7 advanced research frameworks (#842)
- add research subagent for audience research, niche validation, competitor analysis (#836)

### Changed

- Documentation: mark t207 complete - thumbnail A/B testing pipeline
- Performance: enable Anthropic prompt caching in setup (#838)

### Fixed

- issue-sync status labels — use claimed on assign, done on close (t212) (#883)
- enforce anthropic-only model resolution, reject opencode/* proxy models (#878)
- detect billing/credits errors and block immediately instead of retrying (#876)
- resolve clean_exit_no_signal false retry loop (t198) (#834)
- use actual CPU idle% for adaptive throttling on macOS (#835)
- sync homebrew formula version and enable subtask GitHub Issues (#848)
- prevent RETURN trap clobbering with cleanup stack (t196) (#827)

## [2.108.0] - 2026-02-09

### Added

- add YouTube competitor research and content automation agent (#811)
- add OpenClaw guided onboarding with Tailscale and OrbStack agents
- add OpenCode model registry integration for daily model refresh (t194) (#810)
- enhance pull command with orphan issue detection (t020.4) (#809)
- enhance TODO.md parser with full field extraction and rich issue body (t020.1) (#804)
- add pre-dispatch verification to prevent dispatching already-done tasks (#806)
- rewrite PLANS.md extraction with awk for performance + fuzzy anchor matching (t020.2) (#805)
- add trap cleanup for temp files across 13 scripts (t135.9) (#800)

### Changed

- Documentation: add task ID collision prevention rule to AGENTS.md (t201) (#820)
- Refactor: delegate supervisor issue creation to issue-sync-helper.sh (t020.6) (#812)
- Performance: add auth caching and auto model tier routing to supervisor (#794)

### Fixed

- resolve 12 MD022 violations in youtube/script-writer.md (#828)
- validate PR title/branch contains task ID before attribution (t195) (#826)
- replace ls with find in review-pulse-helper.sh (SC2012) (t196) (#818)
- revert false t020.6 completion — supervisor attributed t194's PR #810 to t020.6
- scope pre-dispatch TODO.md check to first occurrence and skip health probe for OpenCode (#808)
- prevent pre-dispatch false positives from substring and non-completion matches (#807)
- make trap RETURN cleanup safe under set -u (nounset) (#802)
- enforce Anthropic-only model routing, remove all Google/OpenRouter fallbacks (#799)
- redirect supervisor log functions to stderr (unblocks all workers) (#796)

## [2.106.0] - 2026-02-09

### Added

- add SOPS + gocryptfs encryption stack (t134) (#718)
- add verify-run-helper.sh with proof logging to verify-proof-log.md (#715)
- add cloud voice agents and S2S model docs (t080) (#713)
- provider-agnostic task claiming via TODO.md (t165) (#712)
- add tools/vision/ category for visual AI models (t131) (#710)
- add OrbStack VM self-test for setup.sh fresh install (#706)
- add /list-verify command for verification queue (#705)
- add compaction-resilient session state — continuation prompts and auto-checkpoints (t187) (#699)
- add pre-migration safety backups for non-git state (t188) (#697)
- add worktree ownership registry to prevent cross-session removal (t189)
- add memory audit pulse — periodic self-improvement scan (t185)
- add transcription-helper.sh for audio/video transcription (t072)
- add memory graduation — promote validated learnings into shared docs (t184)
- add memory deduplication and auto-pruning (t181)
- one-command install — auto-install git, Node.js, Bun, OpenCode, and OrbStack VM support
- add post-merge verification phase to supervisor state machine (t180)
- issue-sync reconciliation — close stale issues, fix ref:GH# drift, wire into supervisor pulse (t179)
- add /runners-check command for quick queue health diagnostics
- add document extraction subagent, workflow, and CLI helper (t073)
- add agent-device subagent for AI-driven mobile automation (t120)
- enhance cloud GPU deployment guide with provider CLIs, monitoring, and updated pricing (t133)
- add /compare-models and /compare-models-free slash commands for model capability comparison (t168) (#660)
- add daily CodeRabbit review pulse for self-improving codebase quality (t166) (#657)
- add uncertainty decision framework for headless workers (t176) (#656)
- add git heuristic signals to evaluate_worker (t175) (#655)
- add mission statement with ROI and self-improvement directives (#652)
- add --headless flag to full-loop for autonomous worker operation (t174) (#642)
- bidirectional adaptive concurrency - scale up when resources available (#637)
- provider-agnostic task claiming via TODO.md assignee: field (t165) (#627)
- register Mom Test UX/CRO agent and fix cross-references (t101)
- distributed task claiming via GitHub Issue assignees (t164)
- add platform persona adaptations for content guidelines (t076) (#614)
- comprehensive TTS/STT model catalog (t071) (#613)
- integrate Content Calendar Workflow subagent into framework (t075) (#611)
- integrate LinkedIn and Reddit subagents into framework cross-references (t077) (#610)
- integrate Tirith terminal security guard into framework (t124) (#605)
- add Playwright device emulation subagent (t098) (#604)
- add AXe CLI for iOS simulator accessibility automation (t100) (#603)
- integrate Lumen subagent into framework cross-references (t078) (#602)
- add DocStrange subagent for document conversion and structured extraction (t074) (#600)
- integrate SEO Machine content analysis and writing workflows (t017) (#599)
- add iOS Simulator MCP integration for AI-driven simulator interaction (t097) (#597)
- complete XcodeBuildMCP integration with mobile domain indexing (t095) (#596)
- add Maestro for mobile and web E2E testing (t096) (#595)
- add Uncloud multi-machine container orchestration integration (t016) (#594)
- add image SEO enhancement with AI vision subagents (t013) (#593)
- add intent-based resolution rules to conflict-resolution guide (#592)
- add Pipecat-OpenCode voice bridge subagent (t114) (#581)
- improve agent testing framework with JSON output parsing and shipped test suites (t118) (#587)
- integrate QuickFile MCP server into aidevops framework (t007) (#585)
- iPhone Shortcut for voice dispatch to OpenCode (t113) (#577)
- add hyprwhspr speech-to-text subagent for Linux (t027) (#575)
- add objective-runner-helper.sh with safety guardrails (t111) (#566)
- add cloud GPU deployment guide for AI model hosting (#565)
- Claude Code destructive command hooks (t009) (#562)
- integrate Shannon AI pentester for security testing (t023) (#561)
- batch subagent creation + orchestration fixes (#557)
- integrate Shannon AI pentester for security testing (t023) (#556)
- add Claude Code destructive command safety hooks (t009) (#554)
- add git conflict resolution skill (t153) (#552)
- add GHA workflow and PRD content rendering for issue-sync (t020.2, t020.3) (#543)
- add issue-sync-helper.sh for bi-directional TODO/PLANS ↔ GitHub issue sync (t020) (#542)
- integrate session-review and agent-review into batch completion lifecycle (t128.9) (#494)

### Changed

- Documentation: evaluate tools/multimodal/ vs current per-modality structure (t132) (#708)
- Documentation: add development lifecycle enforcement to user guide (t186) (#700)
- Refactor: extract npm_global_install() helper for sudo-aware global installs (#694)
- Documentation: add t189 (worktree ownership safety) and immediate AGENTS.md rule to prevent cross-session worktree removal [skip ci]
- Documentation: add t187 (compaction-resilient sessions) and t188 (pre-migration safety backups) [skip ci]
- Documentation: add t185 — memory audit pulse for automated self-improvement loop
- Documentation: add t184 — graduate validated memories into shared docs for all users
- Documentation: add todo/VERIFY.md for post-merge verification queue, update t180 design
- Documentation: mark t073 complete (PR #667 merged), fix corrupted task line
- Documentation: add t180-t183 from memory audit — verification phase, dedup, GHA safety, dispatch errors
- Documentation: add t179 issue-sync reconciliation task to TODO.md
- Documentation: mark t120 and t133 complete in TODO.md
- Documentation: t167 research — Gemini Code Assist full codebase review findings (#650)
- Refactor: deduplicate agent instructions and trim AGENTS.md for token efficiency (#651)
- Documentation: add t169-t174 for open bugfixes and runner improvements
- Documentation: mark t101 complete - PR #628 merged, mom-test-ux registered in index
- Documentation: mark t060, t062 complete - research notes already in TODO.md, verified content
- Documentation: mark t152, t153 complete - PRs #548, #552 already merged
- Documentation: mark t164 complete - PR #621 merged with distributed task claiming
- Documentation: mark t071, t075, t076, t077 complete with verified merged PRs
- Documentation: add t168 - /compare-models and /compare-models-free commands for model capability comparison
- Documentation: add t167 - investigate Gemini Code Assist for full codebase review pulse
- Documentation: add t166 - daily CodeRabbit full codebase review pulse for self-improving aidevops
- Documentation: reconcile 20 tasks with verified merged PRs
- Documentation: mark t163 complete - PR #622 merged with verified deliverables
- Documentation: VoiceInk to OpenCode macOS Shortcut guide (t112) (#576)
- Documentation: supervisor improves the process, never does work for workers (#570)
- Documentation: runners supervisor continuous loop — never stop, 1min pulse (#567)
- Documentation: complete t060 research - jj (Jujutsu) VCS evaluation for aidevops (#563)
- Documentation: clarify /runners supervisor role — orchestrate only, dispatch fixes as tasks (#560)

### Fixed

- normalize grep BRE patterns and shellcheck flags in verify-run-helper.sh (#716)
- strip verbose workflow from /onboarding command prompt (#714)
- secretlint-helper.sh install and scan in git worktrees (t191) (#717)
- remove agent: Onboarding from /onboarding command frontmatter (#709)
- add blank lines before category headings in graduation output (MD022) (#703)
- remove --agent Onboarding flag from opencode launch (#704)
- remove auth gate from onboarding launch — OpenCode handles auth itself (#702)
- add spinner to MCP package installs for visible progress (#701)
- decouple OpenCode commands from config guard, reorder after CLI install, add auth check (#698)
- setup.sh set-e resilience, template path, npm/sudo, and venv recovery
- Tabby repo pollution + missing npm on ARM64 Ubuntu (#688)
- improve supervisor dispatch error capture when worker fails to start (t183)
- validate auto-fixes before committing in GHA workflow (t182)
- xcode-select timeout + OrbStack VM exact match (#683)
- cancel stale diagnostic subtasks in pulse Phase 4c
- anchor task ID grep to capture dotted subtask IDs
- add PR check to force-fresh worktree cleanup path
- check for open PRs before deleting 'stale' branches in worktree cleanup (#663)
- handle missing worktrees in cmd_reprompt between retries (t178) (#659)
- enforce worker TODO.md restriction with multi-layer guards (t173) (#649)
- pass --non-interactive to setup.sh in aidevops update (t169) (#646)
- suppress stdout pollution in create_task_worktree (t169, t173) (#643)
- supervisor identity matching — prefer GitHub username, fuzzy compare (#641)
- add GitHub auth precheck to cmd_dispatch and full-loop (#640)
- resolve supervisor concurrency limiter race condition (t172) (#639)
- seed evaluate_worker PR URL from DB to prevent clean_exit_no_signal retry loop (#638)
- import-credentials now handles multi-tenant credential files (t170) (#636)
- detect and clean stale branches before worker dispatch
- prevent false task completion cascade (t163) (#622)
- resolve merge conflict - accept PR #616 revert of false completions
- revert 32 falsely marked-complete tasks in TODO.md (#616)
- detect backend quota errors on EXIT:0 and defer retries (t095-diag-1) (#601)
- supervisor DB migration safety - dynamic column detection and backup before ALTER TABLE (t162) (#598)
- supervisor DB safety - add backup-before-migrate and explicit column migrations (t162) (#591)
- supervisor TODO.md push fails under concurrent workers (t160) (#589)
- resolve clean_exit_no_signal retry loop in supervisor evaluation (t161) (#586)
- reduce duplication and add modern Git features to conflict-resolution (#583)
- prevent concurrent pulse dispatch exceeding concurrency limits (t159) (#584)
- supervisor dispatch passes task description to workers (t158) (#574)
- prevent TODO.md race condition with serialized locking and worker restriction (#569)
- add health check to supervisor reprompt to prevent wasting retries on dead backends (#568)
- refresh version cache after setup.sh completes (#551)
- guard ((var++)) with || true to prevent silent exit under set -e (#548)
- sync Homebrew formula version during release and add to version validator (t135.11) (#495)

## [2.105.4] - 2026-02-07

### Fixed

- add ShellCheck enforcement to CI code-quality workflow (t135.6) (#432)
- add SQLite WAL mode + busy_timeout to supervisor, memory, mail helpers (t135.3) (#433)

## [2.105.1] - 2026-02-07

### Fixed

- deploy greeting template via setup.sh and include app name in greeting (#421)

## [2.105.0] - 2026-02-07

### Added

- add runtime context hint to session greeting (#419)
- add Oh My Zsh setup option and fix bash/zsh shell compatibility (#418)
- add voice bridge -- talk to AI agents via speech (#416)
- add VirusTotal API integration for skill security scanning (#410)
- add three-tier agent lifecycle (draft, private, shared) (#409)
- add skill scan results audit trail (#406)
- gopass integration & credentials rename (t131) (#405)
- auto-install Cisco Skill Scanner during setup (#404)
- add voice AI integration with HuggingFace speech-to-speech pipeline (#403)
- separate --force from security scan bypass in skill imports (#402)
- integrate Cisco Skill Scanner for security scanning of imported skills (#400)
- add --non-interactive flag to setup.sh for CI/CD and AI agent shells (#399)

### Changed

- Documentation: add plugin system plan for private extension repos (t136)
- Documentation: update README with recent feature changes (#420)
- Refactor: remove oh-my-opencode integration and fix SKILL-SCAN-RESULTS agent (#413)
- Refactor: remove non-OpenCode AI tool support from aidevops (#412)
- Documentation: add draft agent awareness to orchestration agents (#411)
- Documentation: update t135.12 to use _archive/ folder name (user preference)
- Documentation: add t135 codebase quality hardening plan from Opus 4.6 review
- Documentation: mention scan results audit trail in README (#408)
- Documentation: add gitignore `*credential*` pattern note to t131.1
- Documentation: add PRD and tasks for gopass integration & credentials rename (t131)
- Documentation: add gopass integration plan (t131) to TODO and PLANS

### Fixed

- speech-to-speech helper syntax errors and venv support (#407)
- surface AI reviewer feedback posted as COMMENTED in pr-loop WAITING state (#401)

## [2.104.0] - 2026-02-06

### Added

- add AI bot review verification to pr-loop and full-loop workflows (t129) (#394)
- add schema-validator subagent and helper script (t085) (#391)
- add programmatic-seo subagent for building SEO pages at scale (t091) (#389)
- add WebPageTest subagent for real-world performance testing (t090) (#388)
- add ContentKing/Conductor Monitoring subagent (t089) (#387)
- add Semrush SEO subagent with Analytics API v3 integration (t087) (#386)
- add Rich Results Test subagent (t084) (#385)
- create Screaming Frog subagent (t086) (#383)
- add Bing Webmaster Tools subagent (t083) (#382)
- add analytics-tracking subagent for GA4 setup and event tracking (t094) (#390)
- add /runners command for orchestrated batch dispatch (#393)
- Supervisor post-PR lifecycle (t128.8) (#392)
- add memory and self-assessment integration to supervisor (t128.6) (#380)
- add cron integration and auto-pickup to supervisor (t128.5) (#381)
- add TODO.md auto-update on task completion/failure (t128.4) (#379)
- add 3-tier outcome evaluation and re-prompt cycle to supervisor (t128.3) (#378)
- add worker dispatch with worktree isolation to supervisor (t128.2)
- add supervisor-helper.sh with SQLite schema and state machine (t128.1)

### Changed

- Refactor: rename .agent/ to .agents/ for industry alignment (#396)
- Documentation: mark t128.6 complete - memory and self-assessment integration
- Documentation: mark t128.5 complete - cron integration and auto-pickup
- Documentation: mark t128.4 complete - TODO.md auto-update on completion/failure
- Documentation: mark t128.3 complete - outcome evaluation and re-prompt cycle
- Documentation: mark t128.2 complete - worker dispatch with worktree isolation
- Documentation: mark t128.1 complete - supervisor SQLite schema and state machine
- Documentation: add t128 Autonomous Supervisor Loop plan, PRD, and subtasks

### Fixed

- resolve SonarCloud security hotspots for clear-text protocols and npm ignore-scripts (#397)
- supervisor integration testing fixes (t128.7) (#384)
- remove eval in ampcode-cli.sh, use arrays + format whitelist (#375)
- remove deprecated "compaction" key from OpenCode config (#374)
- add missing blank lines between CHANGELOG.md release sections

## [2.102.0] - 2026-02-06

### Added

- add agent testing framework with isolated AI sessions (t118)
- add Playwright device emulation subagent (t098) (#367)
- add auto-capture flag, privacy filters, and /memory-log command (t058) (#365)
- add MinerU subagent for PDF-to-markdown conversion (#364)
- add Matrix bot integration for runner dispatch (t109.4) (#363)

### Changed

- Documentation: update README for recently merged PRs (#370)
- Documentation: add agent testing framework section to README
- Documentation: add Playwright device emulation to README Browser Automation section
- Documentation: add curl-copy authenticated scraping workflow subagent (#368)

### Fixed

- pass directory param to OpenCode session rename API
- replace awk -v with while-read to avoid BSD awk newline warnings (#371)
- improve secret detection regex to catch hyphenated API keys (t058) (#369)
- remove eval-based patterns from credential-helper.sh (t107) (#366)
- replace eval with safe array args in system-cleanup.sh find commands (#361)
- correct TODO commit guidance to use main for planning-only and worktrees for mixed changes (#360)
- re-run setup.sh when deployed agent VERSION mismatches repo (#358)

## [2.101.0] - 2026-02-06

### Added

- auto-migrate mailbox on update, replace auto-prune with storage report (#357)
- migrate inter-agent mailbox from TOON files to SQLite (#356)
- add memory namespace support for per-runner isolation (t109.3) (#351)
- headless dispatch docs + runner-helper.sh (t109.1, t109.2) (#348)
- Claude-Flow inspired features - model routing, semantic memory, pattern tracking (t102)
- add Neural-Chromium subagent for agent-native browser automation (#340)

### Changed

- Refactor: use args array for opencode launch command (#354)
- Documentation: add runner templates and parallel vs sequential guide (t109.5) (#353)
- Documentation: mark t109.3 memory namespace integration complete
- Documentation: update README headless dispatch section with runner-helper.sh examples
- Documentation: add Pi agent review for aidevops inspiration (t103) (#347)
- Documentation: add t102 features to README - semantic memory, pattern tracking, model routing (#345)

### Fixed

- resolve setup onboarding errors (macOS head -z, model selection, agent routing) (#346)
- namespace maintenance - orphan cleanup, shared access tracking, migrate, embeddings (t109.3) (#352)
- correct SQL single-quote escaping in memory-helper.sh (#350)
- use gtimeout on macOS, fallback to no timeout if neither available (#349)
- pattern-tracker stats now shows task type breakdown (#344)
- add main-branch write restrictions for subagents (#343)
- enforce README gate as mandatory step in loop workflows (#342)

## [2.100.20] - 2026-02-05

### Changed

- Documentation: add MCP auto-installation plan to PLANS.md (#338)

## [2.100.6] - 2026-02-05

### Fixed

- add explicit guidance to use generator script for OpenCode config (#319)
- check multiple OpenCode config locations (#318)

## [2.100.3] - 2026-02-04

### Changed

- Documentation: add SonarCloud security hotspot guidance to preflight/postflight (#315)

## [2.100.2] - 2026-02-04

### Fixed

- remove non-existent npm package breaking CI (#314)

## [2.100.1] - 2026-02-04

### Fixed

- prevent command injection in credential-helper.sh (#313)

## [2.100.0] - 2026-02-04

### Added

- add Ollama GLM-OCR support for local document OCR (#311)
- add iOS Simulator support to agent-browser (#308)

### Changed

- Documentation: add GLM-OCR to README documentation (#312)
- Documentation: add terminal capabilities section to AGENTS.md (#309)
- Documentation: add backlog tasks and loop auto-advance (#298)

### Fixed

- consolidate SonarCloud security hotspot exclusions for shell scripts (#307)

## [2.99.0] - 2026-02-04

### Added

- add cron agent for scheduled AI task dispatch (#304)

### Fixed

- harden cron scripts for secure remote use (#305)

## [2.98.0] - 2026-02-04

### Added

- OpenCode server docs, privacy filter, and self-improving agents (t115, t116, t117) (#302)
- import robust-skills from ccheney/robust-skills (#296)
- support multiple AI code reviewers in PR loop (#295)

### Changed

- Documentation: add self-improving agent system plan and tasks (t110-t118) (#301)
- Documentation: add parallel agents & headless dispatch plan (t104) (#300)
- Documentation: add security follow-up tasks and plans (#292)
- Refactor: improve skill categorization and reorganize imported skills (#297)

### Fixed

- correct SonarCloud rule prefix from shell: to shelldre: (#303)

## [2.97.1] - 2026-02-03

### Added

- add @socket subagent for dependency security scanning (#287)
- add sentry to Build+ allowed subagents (#283)
- add @sentry subagent for error monitoring MCP (#282)
- disable sentry and socket MCPs by default (#281)
- disable google-analytics-mcp and context7 by default (#280)
- disable on-demand MCPs globally in opencode.json (#277)
- MCP on-demand loading - disable playwriter, augment, gh_grep globally (#275)

### Changed

- Documentation: add security subagents and tools to README
- Documentation: update README counts and add sentry/socket subagents
- Documentation: trim sentry subagent to focus on auth/token setup (#285)
- Documentation: add Next.js SDK setup instructions to @sentry subagent (#284)

### Fixed

- route /agent-review command to Build+ instead of disabled Build-Agent (#293)
- catch updown api key secrets with secretlint (#291)
- add concurrency to all GitHub workflows (#290)
- address SonarCloud S7679 positional parameter violations (#289)
- remove invalid '|| exit' after 'then' in clawdhub-helper.sh (#288)
- auto-detect OpenCode port in session-rename tool (#286)
- move disable_ondemand_mcps to run after all MCP setup functions (#279)
- correct MCP name gh-grep to gh_grep in disable_ondemand_mcps (#278)

## [2.97.0] - 2026-02-02

### Added

- add @socket subagent for dependency security scanning (#287)
- add sentry to Build+ allowed subagents (#283)
- add @sentry subagent for error monitoring MCP (#282)
- disable sentry and socket MCPs by default (#281)
- disable google-analytics-mcp and context7 by default (#280)
- disable on-demand MCPs globally in opencode.json (#277)
- MCP on-demand loading - disable playwriter, augment, gh_grep globally (#275)

### Changed

- Documentation: update README counts and add sentry/socket subagents
- Documentation: trim sentry subagent to focus on auth/token setup (#285)
- Documentation: add Next.js SDK setup instructions to @sentry subagent (#284)

### Fixed

- address SonarCloud S7679 positional parameter violations (#289)
- remove invalid '|| exit' after 'then' in clawdhub-helper.sh (#288)
- auto-detect OpenCode port in session-rename tool (#286)
- move disable_ondemand_mcps to run after all MCP setup functions (#279)
- correct MCP name gh-grep to gh_grep in disable_ondemand_mcps (#278)

## [2.96.0] - 2026-02-02

### Added

- add security analysis with OSV, Ferret, and git history scanning (#274)

### Fixed

- make markdown lint blocking for changed files (#271)
- add blank line before fenced code block in remember.md (#270)

## [2.95.0] - 2026-01-31

### Added

- add proactive auto-remember triggers and session distill (#269)
- add relational versioning and dual timestamps (#268)
- add Mullvad Browser support for privacy-focused automation (#267)

## [2.94.0] - 2026-01-31

### Added

- auto-load aidevops AGENTS.md via instructions config (#266)

## [2.93.5] - 2026-01-31

### Changed

- Refactor: rename moltbot to openclaw branding (#265)
- Documentation: add Bitwarden cloud vs Vaultwarden detection documentation (#264)

## [2.93.2] - 2026-01-29

### Fixed

- resolve Codacy markdown style issues and add markdown standards (#258)

## [2.93.1] - 2026-01-29

### Added

- add /seo-audit command (#257)

## [2.93.0] - 2026-01-29

### Added

- import seo-audit skill from marketingskills repo (#255)

### Changed

- Documentation: update README with seo-audit skill and subagent count (#256)

## [2.92.5] - 2026-01-29

### Changed

- Documentation: add changelog entry for full-loop workflow fixes

### Fixed

- improve full-loop workflow reliability (#254)

## [2.92.4] - 2026-01-29

### Added

- add /pr-loop slash command for iterative PR monitoring (#251)

### Changed

- Documentation: add changelog entry for pr-loop command
- Documentation: update README counts and add new slash commands from recent PRs (#252)

### Fixed

- resolve SonarCloud code quality issues (#253)

## [2.92.3] - 2026-01-29

### Fixed

- make version scripts cross-platform and add validation (#250)

## [2.92.1] - 2026-01-28

### Fixed

- correct MainWP REST API endpoints and auth method (#247)

## [2.90.8] - 2026-01-27

### Changed

- Documentation: add changelog entry for browser custom engine support

### Fixed

- add language specifiers to fenced code blocks (#242)
- detect fd-find as fdfind on Debian/Ubuntu (#241)
- correct path to agent-review.md in generate-opencode-commands.sh (#237)

## [2.90.7] - 2026-01-27

### Changed

- Version bump and maintenance updates

## [2.90.6] - 2026-01-27

### Changed

- Version bump and maintenance updates

## [2.90.5] - 2026-01-26

### Changed

- Version bump and maintenance updates

## [2.90.4] - 2026-01-26

### Changed

- Documentation: add changelog entries for v2.90.4

## [2.90.3] - 2026-01-26

### Added

- add /neuronwriter slash command for content optimization (#235)

## [2.90.2] - 2026-01-26

### Changed

- Documentation: add yt-dlp agent, /yt-dlp command, and NeuronWriter to README (#234)

## [2.90.1] - 2026-01-26

### Added

- add /yt-dlp slash command for YouTube downloads (#233)

## [2.90.0] - 2026-01-26

### Added

- add yt-dlp agent for YouTube video/audio downloads (#232)

## [2.89.1] - 2026-01-25

### Fixed

- remove .opencode/agent symlink causing Services/ entries in tab completion (#228)

## [2.89.0] - 2026-01-25

### Changed

- Documentation: mark t079 as complete
- Refactor: consolidate Plan+ and AI-DevOps into Build+ (#226)

## [2.88.5] - 2026-01-25

### Added

- cache session greeting for agents without Bash (#224)
- cache session greeting for agents without Bash

### Fixed

- Plan+ uses Read for version check (no Bash tool available) (#223)
- Plan+ uses Read for version check (no Bash tool available)

## [2.88.4] - 2026-01-25

### Fixed

- add mandatory version check instruction directly to Plan+ agent (#222)
- add mandatory version check instruction directly to Plan+ agent

## [2.88.3] - 2026-01-25

### Fixed

- insist all agents run update check script (all have permission) (#221)
- insist all agents run update check script (all have permission)

## [2.88.2] - 2026-01-25

### Fixed

- use placeholder versions in AGENTS.md example to prevent hallucination (#220)
- use placeholder versions in AGENTS.md example to prevent hallucination

## [2.88.1] - 2026-01-25

### Added

- detect app name in session greeting (#219)

## [2.88.0] - 2026-01-25

### Added

- improve session titles to include task descriptions (#211)
- add email-health-check command and subagent (#213)
- add web performance subagent and /performance command (#209)
- auto-mark tasks complete from commit messages in release (#208)
- add debug-opengraph and debug-favicon subagents (#206)

### Changed

- Refactor: use 'AI DevOps' identity in system prompt
- Refactor: standardize Claude Code naming across documentation (#217)
- Documentation: update README with performance subagent and fix counts
- Documentation: update agent structure counts after email-health-check addition
- Documentation: add recent features to README (#215)
- Documentation: update README counts to reflect current state (#214)
- Documentation: complete t037 ALwrity review for SEO/marketing inspiration (#207)

### Fixed

- add planning-commit-helper.sh to Plan+ bash permissions
- prevent false positive task marking in auto-complete (#216)

## [2.87.3] - 2026-01-25

### Fixed

- pass positional args correctly to case statement (#205)

## [2.87.2] - 2026-01-25

### Fixed

- add external_directory permission to Plan+ agent (#204)

## [2.87.1] - 2026-01-25

### Fixed

- use custom system prompt for ALL primary agents (#203)

## [2.86.1] - 2026-01-25

### Added

- add playwright-cli subagent for AI agent automation (#196)
- allow version check script for initial greeting (#194)

### Changed

- Refactor: replace repomix MCP with CLI (#197)
- Refactor: remove repomix/playwriter from default agent tools (#195)
- Documentation: update README with recent PR features (#193)

## [2.83.1] - 2026-01-25

### Changed

- Refactor: remove serper MCP, use curl subagent instead (#187)
- Refactor: move claude-code-mcp to on-demand loading (#184)

### Fixed

- replace broken uvx command with uv tool run for serper MCP (#186)
- replace remaining associative array in install_mcp_packages
- replace associative array with parallel arrays in MCP migration
- unconditionally disable claude-code-mcp tools globally in setup

## [2.83.0] - 2026-01-24

### Added

- add ClawdHub skill registry as import source with browser automation (#183)

### Changed

- Documentation: add ClawdHub skills and import source to README

## [2.82.0] - 2026-01-24

### Added

- add Examples & Inspiration section to Remotion agent (#182)

## [2.81.0] - 2026-01-24

### Added

- add anti-detect browser automation stack

### Changed

- Documentation: update README with anti-detect browser section and counts

### Fixed

- resolve merge conflict with main and address CodeRabbit review

## [2.80.1] - 2026-01-24

### Fixed

- resolve MCP binary paths to full absolute paths for PATH-independent startup (#179)

## [2.80.0] - 2026-01-24

### Added

- implement multi-tenant credential storage (#178)

### Changed

- Documentation: add changelog entries for multi-tenant credentials
- Documentation: add list-keys subagent documentation

## [2.78.0] - 2026-01-24

### Added

- add HeyGen AI avatar video creation skill (#170)

## [2.77.3] - 2026-01-24

### Fixed

- auto-install fd and ripgrep in non-interactive mode (#171)

## [2.77.2] - 2026-01-24

### Fixed

- add remote sync verification to release script and tag rollback (#168)
- add Homebrew PATH detection early in setup.sh requirements check (#169)
- prefer Homebrew/pyenv python3 over macOS system python in setup.sh (#167)

## [2.77.1] - 2026-01-24

### Changed

- Documentation: add worktree path re-read instruction to AGENTS.md (#166)
- Documentation: update README metrics to match actual counts (#165)

## [2.77.0] - 2026-01-24

### Added

- add Playwright MCP auto-setup to setup.sh (#150)

### Changed

- Documentation: update browser tool docs with benchmarks and add benchmark agent (#163)

### Fixed

- replace bc version comparison with integer arithmetic in crawl4ai-helper (#164)

## [2.76.1] - 2026-01-24

### Changed

- Version bump and maintenance updates

## [2.76.0] - 2026-01-24

### Added

- add Video main agent for AI video generation and prompt engineering (#161)

### Changed

- Documentation: add PR #159, #160, #157 features to README

### Fixed

- remove hardcoded model IDs from agent config generation
- correct tools frontmatter format in pre-edit.md

## [2.75.0] - 2026-01-24

### Added

- multi-agent orchestration & token efficiency (p013/t068) (#158)
- aidevops update now checks planning template versions (#160)
- add session-time-helper and risk field to task format (#159)
- add content summaries to subagent routing table (#157)
- add video-prompt-design subagent for Veo 3 meta prompt framework (#156)

### Changed

- Documentation: add multi-agent orchestration section to README

## [2.74.1] - 2026-01-23

### Fixed

- correct ultimate-multisite plugin URL in wp-preferred.md (#155)

## [2.74.0] - 2026-01-23

### Added

- add technology stack subagents for modern web development (#152)

## [2.73.0] - 2026-01-23

### Added

- add aidevops skill CLI command with telemetry disabled (#154)

## [2.72.0] - 2026-01-22

### Added

- add MiniSim iOS/Android emulator launcher support (#151)

## [2.71.0] - 2026-01-22

### Added

- add Higgsfield AI API support with Context7 documentation (#149)

### Changed

- Documentation: add feature branch scenario guidance to pre-edit workflow (#148)

## [2.70.4] - 2026-01-21

### Changed

- Documentation: add cross-reference from cloudflare.md to cloudflare-platform.md (#147)

## [2.70.3] - 2026-01-21

### Fixed

- resolve Homebrew install failures and improve setup.sh error handling (#146)

## [2.70.2] - 2026-01-21

### Changed

- Documentation: add cloudflare-platform to AGENTS.md subagent table (#145)

## [2.70.1] - 2026-01-21

### Changed

- Documentation: address code review feedback on Imported Skills section (#144)

## [2.70.0] - 2026-01-21

### Added

- import cloudflare-platform skill and add update checking to setup (#142)
- Agent Design Pattern Improvements (t052-t057, t067) (#140)
- add anime.js skill imported via Context7 (#137)
- import Remotion video skill from GitHub (#138)

### Changed

- Documentation: add Imported Skills section to README (#143)
- Documentation: update README with new skills and accurate counts (#141)
- Documentation: update README with Remotion skill and accurate counts

### Fixed

- portable regex and nested skill support (#139)

## [2.69.0] - 2026-01-21

### Added

- Agent Design Pattern Improvements (t052-t057, t067) (#140)
- add anime.js skill imported via Context7 (#137)
- import Remotion video skill from GitHub (#138)

### Changed

- Documentation: update README with new skills and accurate counts (#141)
- Documentation: update README with Remotion skill and accurate counts

### Fixed

- portable regex and nested skill support (#139)

## [2.68.0] - 2026-01-21

### Added

- add /add-skill command for external skill import (#135)

### Changed

- Documentation: add /add-skill command to README (#136)

## [2.67.2] - 2026-01-21

### Changed

- Documentation: add changelog entry for dynamic badge fix

### Fixed

- handle dynamic GitHub release badge in version-manager.sh (#134)

## [2.67.1] - 2026-01-21

### Changed

- Documentation: add changelog entry for version validation fix

### Fixed

- consolidate version validation to single source of truth (#133)

## [2.67.0] - 2026-01-21

### Added

- add readme-helper.sh for dynamic count management (#131)
- add agent design subagents for planning discussions (#132)

### Changed

- Documentation: improve README maintainability and add AI-CONTEXT block (#130)

## [2.66.0] - 2026-01-21

### Added

- Auto-create fd alias on Debian/Ubuntu (#127)

## [2.65.0] - 2026-01-20

### Added

- add README create/update workflow and /readme command (#129)
- add humanise subagent for AI writing pattern removal (#128)
- add humanise subagent for AI writing pattern removal

### Changed

- Documentation: update README and CHANGELOG for humanise feature

### Fixed

- show curl errors for better debugging

## [2.64.0] - 2026-01-20

### Added

- add humanise subagent for AI writing pattern removal (#128)
- add humanise subagent for AI writing pattern removal

### Changed

- Documentation: update README and CHANGELOG for humanise feature

### Fixed

- show curl errors for better debugging

## [2.64.0] - 2026-01-20

### Added

- add humanise subagent for AI writing pattern removal (#128)
- add /humanise slash command for on-demand text humanisation
- add humanise-update-helper.sh to check for upstream skill updates

## [2.63.0] - 2026-01-19

### Added

- add /list-todo and /show-plan commands (#126)

## [2.62.1] - 2026-01-19

### Changed

- Refactor: elevate mcp_glob warning to MANDATORY section (#125)

## [2.62.0] - 2026-01-18

### Added

- add granular bash permissions for file discovery (#123)

### Fixed

- update CLI commands to match official docs (#124)

## [2.61.1] - 2026-01-18

### Fixed

- add missing default cases in tool-version-check.sh (S131) (#122)
- handle pull_request_review_comment events in OpenCode Agent workflow (#121)

## [2.61.0] - 2026-01-18

### Added

- add OpenClaw (formerly Moltbot, Clawdbot) integration for mobile AI access (#118)

### Changed

- Documentation: add one-time Bash guidance for Plan+ file discovery (#119)

### Fixed

- prefer Worktrunk (wt) over worktree-helper.sh (#120)

## [2.60.2] - 2026-01-18

### Fixed

- add context budget, file discovery, and capability guardrails (#117)

## [2.60.1] - 2026-01-17

### Changed

- Documentation: add Worktrunk as recommended worktree tool (#116)

## [2.60.0] - 2026-01-17

### Added

- Add file discovery performance guidance to AGENTS.md with preference order (git ls-files, fd, rg, mcp_glob)
- Add setup_file_discovery_tools() to setup.sh for automatic fd/ripgrep installation
- Add File Discovery Tools section to README.md with documentation

## [2.59.0] - 2026-01-17

### Added

- add auto-commit for planning files (TODO.md, todo/) (#114)

## [2.58.0] - 2026-01-17

### Added

- add path-based write permissions for Plan+ agent (#112)
- add worktrunk as default worktree tool with fallback (#109)

### Fixed

- clean up aidevops runtime files before worktree removal
- change state files from .md to .state extension (#111)
- exclude loop-state from agent discovery and deployment (#110)
- add backup rotation to prevent file accumulation (#108)

## [2.57.0] - 2026-01-17

### Added

- add worktrunk as default worktree tool with fallback (#109)

### Fixed

- add backup rotation to prevent file accumulation (#108)

## [2.56.0] - 2026-01-15

### Added

- point Claude Code MCP to fork (#105)
- add claude-code-mcp server (#103)
- auto-deploy Google Analytics MCP to OpenCode config (#100)
- add Google Analytics MCP integration (#98)
- add /review-issue-pr slash command (#95)
- add review-issue-pr for triaging external contributions (#94)

### Fixed

- improve secretlint performance with ignore patterns (#107)
- handle preflight PASS output (#106)
- resolve unbound variable and use opencode run (#104)
- suppress jq output in plugin array checks
- output options as YAML object instead of string (#101)

## [2.55.0] - 2026-01-14

### Added

- add Peekaboo MCP server integration for macOS GUI automation (#91)
- add macos-automator MCP for AppleScript automation (#89)
- add sweet-cookie documentation for cookie extraction (#90)

### Changed

- Documentation: add && aidevops update to npm/bun/brew install commands (#87)

## [2.54.2] - 2026-01-14

### Fixed

- resolve next.js security vulnerability CVE-2025-66478 (#79)

## [2.54.1] - 2026-01-14

### Fixed

- include aidevops.sh in version updates (#78)

## [2.54.0] - 2026-01-14

### Added

- add subagent filtering via frontmatter (#75)

### Changed

- Documentation: add troubleshooting section with support links to QuickFile agent (#76)
- Documentation: add upgrade-planning and update-tools to CLI commands
- Documentation: add Bun as installation option

### Fixed

- add SonarCloud exclusions for shell code smell rules (#77)

## [2.53.3] - 2026-01-13

### Changed

- Documentation: use aidevops.sh/install URL
- Documentation: use aidevops.sh URL for direct install option
- Documentation: update README with npm/Homebrew install, repo tracking, v2.53.2

## [2.53.0] - 2026-01-13

### Added

- add frontend debugging guide with browser verification patterns (#69)

## [2.52.1] - 2026-01-13

### Fixed

- correct onboarding command path to root agent location (#72)
- use prefix increment to avoid set -e exit on zero (#70)

## [2.52.0] - 2026-01-13

### Added

- add upgrade-planning command (#68)

### Changed

- Documentation: update CHANGELOG.md for v2.52.0 release

## [2.52.0] - 2026-01-13

### Added

- add `aidevops upgrade-planning` command to upgrade TODO.md/PLANS.md to latest TOON-enhanced templates
- add protected branch check to `init` and `upgrade-planning` with worktree creation option
- preserve existing tasks when upgrading planning files with automatic backup

### Fixed

- fix awk frontmatter stripping logic for template processing
- fix BSD/macOS sed compatibility for JSON updates (use awk for portable newlines)

## [2.51.1] - 2026-01-12

### Changed

- Documentation: update CHANGELOG.md for v2.51.1 release

## [2.51.1] - 2026-01-12

### Added

- Loop state migration in setup.sh from `.claude/` to `.agents/loop-state/` (#67)

## [2.51.0] - 2026-01-12

### Added

- add FluentCRM MCP integration for sales and marketing (#64)
- migrate loop state to .agents/loop-state and enhance re-anchor (#65)

### Changed

- Documentation: update CHANGELOG.md for v2.51.0 release
- Documentation: add individual network request throttling to Chrome DevTools (#66)
- Documentation: change governing law to Jersey
- Documentation: add TERMS.md with liability disclaimers

### Fixed

- add missing return statements to shell functions (S7682) (#63)

## [2.51.0] - 2026-01-12

### Added

- FluentCRM MCP integration for sales and marketing automation (#64)
- Ralph loop guardrails system - failures become actionable "signs" (#65)
- Single-task extraction in re-anchor prompts (Loom's "pin" concept) (#65)
- Linkage section in plans-template.md for spec-as-lookup-table pattern (#65)

### Changed

- Loop state directory migrated from `.claude/` to `.agents/loop-state/` (backward compatible) (#65)
- Ralph loop documentation updated with context pollution prevention philosophy (#65)
- Chrome DevTools docs: add individual network request throttling (#66)
- Linter thresholds improved and preflight issues fixed (#62)
- Legal: change governing law to Jersey, add TERMS.md (#62)

### Fixed

- Add missing return statements to shell functions (SonarCloud S7682) (#63)

## [2.50.0] - 2026-01-12

### Added

- add GSC sitemap submission via Playwright automation (#60)
- add agent-browser support for headless browser automation CLI (#59)

### Changed

- Documentation: update browser-automation guide with agent-browser as default (#61)

## [2.49.0] - 2026-01-11

### Added

- add tool update checking to setup.sh and aidevops CLI (#56)
- add OpenProse DSL for multi-agent orchestration (#57)

### Changed

- Documentation: note that OpenProse telemetry is disabled by default in aidevops (#58)
- Documentation: add Twilio and Telfon to README service coverage

## [2.47.0] - 2026-01-11

### Added

- add summarize and bird CLI subagents (t034, t035) (#40)

### Changed

- Documentation: add agent design patterns documentation and improvement plan (#39)

### Fixed

- prevent removal of unpushed branches and uncommitted changes (#42)

## [2.46.0] - 2026-01-11

### Added

- implement v2 architecture with fresh context per iteration (#38)

## [2.45.0] - 2026-01-11

### Added

- add /session-review and /full-loop commands for comprehensive AI workflow (#33)
- add code-simplifier subagent and enforce worktree-first workflow (#34)
- add cross-session memory system with SQLite FTS5 (#32)

### Changed

- Documentation: update CHANGELOG.md for v2.45.0 release
- Documentation: add latest capabilities to README
- Documentation: improve agent instructions based on session review (#31)

### Fixed

- add missing default cases to case statements (#35)

## [2.45.0] - 2026-01-11

### Added

- Cross-session memory system with SQLite FTS5 (`/remember`, `/recall`) (#32)
- Code-simplifier subagent and `/code-simplifier` command (#34)
- `/session-review` and `/full-loop` commands for comprehensive AI workflow (#33)
- Multi-worktree awareness for Ralph loops (`status --all`, parallel warnings)
- Auto-discovery for OpenCode commands from `scripts/commands/*.md` (#37)

### Fixed

- SonarCloud S131 violations - add missing default cases to case statements (#35)

### Changed

- Enforce worktree-first workflow - main repo stays on `main` branch
- Documentation: add multi-worktree section to ralph-loop.md

## [2.44.0] - 2026-01-11

### Added

- add session mapping script and improve pre-edit check (#29)

### Fixed

- resolve postflight ShellCheck and return statement issues (#30)

## [2.43.0] - 2026-01-10

### Added

- add session management and parallel work spawning (#26)
- add interactive mode with step-by-step confirmation (#23)

### Changed

- Documentation: add session management section to README
- Documentation: add line break before tagline
- Documentation: make aidevops bold links to aidevops.sh in prose
- Documentation: add tagline to philosophy section
- Documentation: add philosophy section explaining git-first workflow approach
- Documentation: add OpenCode Anthropic OAuth plugin section to README (#24)

## [2.42.2] - 2026-01-09

### Added

- add opencode-anthropic-auth plugin integration

### Changed

- Documentation: improve AGENTS.md progressive disclosure with descriptive hints (#22)

## [2.42.1] - 2026-01-09

### Changed

- Version bump and maintenance updates

## [2.41.2] - 2025-12-23

### Fixed

- enforce git workflow with pre-edit-check script

## [2.41.1] - 2025-12-23

### Changed

- Version bump and maintenance updates

## [2.41.0] - 2025-12-22

### Added

- inherit OpenCode prompts for Build+ and Plan+ agents (#7)

### Changed

- Refactor: demote build-agent and build-mcp to tools/ subagents

## [2.40.10] - 2025-12-22

### Changed

- Documentation: add comprehensive docstrings to opencode-github-setup-helper.sh
- Documentation: add t022 to Done with time logged

### Fixed

- update .coderabbit.yaml to match v2 schema
- handle git command exceptions in session-rename tool

## [2.40.7] - 2025-12-22

### Changed

- Refactor: move wordpress from root to tools/wordpress
- Documentation: add t021 for auto-marking tasks complete in release workflow
- Documentation: mark t011 as completed in TODO.md

## [2.40.6] - 2025-12-22

### Changed

- Refactor: demote wordpress.md from main agent to subagent

## [2.40.5] - 2025-12-22

### Changed

- Documentation: strengthen git workflow instructions with numbered options

## [2.40.4] - 2025-12-22

### Changed

- Documentation: clarify setup.sh step applies only to aidevops repo
- Documentation: add mandatory setup.sh step to release workflow

### Fixed

- auto-add ~/.local/bin to PATH during installation

## [2.40.3] - 2025-12-22

### Changed

- Version bump and maintenance updates

## [2.40.2] - 2025-12-22

### Added

- add parallel session workflow with branch-synced session naming (#6)
- add OpenCode GitHub/GitLab integration support (#5)

### Changed

- Documentation: update changelog for v2.40.2

## [2.40.2] - 2025-12-22

### Added

- Parallel session workflow with branch-synced session naming
- `/sync-branch` and `/rename` commands for OpenCode session management
- `session-rename` custom tool to update session titles via API
- Branch merge workflow in release.md for merging work branches
- Verb prefix guidance for branch naming (add-, improve-, fix-, remove-)

## [2.40.1] - 2025-12-22

### Changed

- Documentation: add Beads viewer installation and usage instructions

## [2.40.0] - 2025-12-22

### Added

- add backup rotation with per-type organization

### Fixed

- include marketplace.json in version commit staging

## [2.39.1] - 2025-12-21

### Added

- integrate Beads task graph visualization

### Changed

- Documentation: add Beads integration to README and templates

### Fixed

- correct Beads CLI command names in documentation

## [2.39.0] - 2025-12-21

### Added

- integrate Beads task graph visualization

### Fixed

- correct Beads CLI command names in documentation

## [2.38.1] - 2025-12-21

### Changed

- Version bump and maintenance updates

## [2.38.0] - 2025-12-21

### Added

- add persistent browser profile support

### Changed

- Documentation: add agent architecture evaluation tasks

### Fixed

- add branch check to Critical Rules for enforcement

## [2.37.3] - 2025-12-21

### Added

- add Oh-My-OpenCode Sisyphus agents after WordPress in Tab order

### Changed

- Refactor: use minimal AGENTS.md files in database directories
- Documentation: add critical rule to re-read files before editing

### Fixed

- add language specifiers to code blocks (MD040) and blank lines around fences (MD031)
- add missing return statements to 3 scripts
- swap Build+ before Plan+ in Tab order
- add mode: subagent to all agent files for OpenCode compatibility

## [2.37.2] - 2025-12-21

### Changed

- Refactor: simplify planning UX with auto-detection

## [2.37.0] - 2025-12-20

### Added

- add Agent Skills compatibility with SKILL.md generation
- add declarative database schema workflow with aidevops init database

### Fixed

- prevent postflight workflow circular dependency

## [2.36.1] - 2025-12-20

### Added

- add declarative database schema workflow with aidevops init database

### Fixed

- prevent postflight workflow circular dependency

## [2.36.0] - 2025-12-20

### Added

- add declarative database schema workflow with aidevops init database

## [2.35.3] - 2025-12-20

### Added

- add interactive setup wizard for new users

### Changed

- Documentation: add aidevops init, time tracking, and /log-time-spent to README

### Fixed

- change onboarding.md mode from 'agent' to 'subagent'

## [2.35.2] - 2025-12-20

### Added

- add interactive setup wizard for new users

### Changed

- Documentation: add aidevops init, time tracking, and /log-time-spent to README

## [2.35.1] - 2025-12-20

### Added

- add interactive setup wizard for new users

### Changed

- Documentation: add aidevops init, time tracking, and /log-time-spent to README

## [2.35.0] - 2025-12-20

### Added

- add interactive setup wizard for new users

### Changed

- Documentation: add aidevops init, time tracking, and /log-time-spent to README

## [2.34.1] - 2025-12-20

### Changed

- Documentation: add aidevops init, time tracking, and /log-time-spent to README

## [2.34.0] - 2025-12-20

### Added

- add TODO.md planning system with time tracking
- add domain-research subagent with THC and Reconeer APIs
- add TODO.md and planning workflow for task tracking
- add shadcn/ui MCP support for component browsing and installation

### Changed

- Documentation: update README with recent features

## [2.33.0] - 2025-12-18

### Added

- add domain-research subagent with THC and Reconeer APIs
- add TODO.md and planning workflow for task tracking
- add shadcn/ui MCP support for component browsing and installation

## [2.32.0] - 2025-12-18

### Added

- add TODO.md and planning workflow for task tracking
- add shadcn/ui MCP support for component browsing and installation

## [2.31.0] - 2025-12-18

### Added

- add shadcn/ui MCP support for component browsing and installation

## [2.30.0] - 2025-12-18

### Added

- add oh-my-opencode integration with cross-agent references

### Changed

- Documentation: update CHANGELOG.md with comprehensive v2.29.0 release notes

## [2.29.0] - 2025-12-18

### Added

- **OpenCode Antigravity OAuth Plugin** - Auto-install/update during setup
  - Enables Google OAuth authentication for premium model access
  - Available models: gemini-3-pro-high, claude-opus-4-5-thinking, claude-sonnet-4-5-thinking
  - Multi-account load balancing for rate limit distribution and failover
  - Documentation in README.md, aidevops.md, and opencode.md
  - See: https://github.com/NoeFabris/opencode-antigravity-auth
- **GSC User Helper Script** - New `gsc-add-user-helper.sh` for bulk adding users to Google Search Console properties
- **Site Crawler v2.0.0** - Major rewrite of `site-crawler-helper.sh` (~1,000 lines added)
  - Enhanced crawling capabilities
  - Improved SEO analysis features
- **Playwright Bulk Setup** - Improved browser automation documentation in `google-search-console.md` (+148 lines)

### Changed

- Updated `build-agent.md` with browser automation reference
- Enhanced `google-search-console.md` with comprehensive Playwright setup guidance

## [2.28.0] - 2025-12-16

### Added

- add site crawler and content quality scoring agents for SEO auditing

## [2.27.4] - 2025-12-15

### Changed

- Documentation: add MCP config validation errors, WordPress plugin workflow, SCF subagent
- Documentation: fix duplicate changelog entry for v2.27.3

### Fixed

- resolve ShellCheck SC2129 and SC2086 in fix-s131-default-cases.sh

## [2.27.3] - 2025-12-13

### Fixed

- Add retry loop for website docs push race condition (3 attempts with backoff)
- Add retry pattern to sync-wiki.yml workflow

### Added

- Document git push retry pattern in github-actions.md design patterns

## [2.27.2] - 2025-12-13

### Changed

- Documentation: add changelog for v2.27.2
- Documentation: update AGENTS.md with complete SonarCloud exclusion patterns
- Documentation: add SonarCloud security hotspot guidance to prevent recurring issues
- Documentation: fix changelog formatting for v2.27.1

### Fixed

- add *-verify.sh to SonarCloud exclusions
- add S6506 (HTTPS not enforced) to SonarCloud exclusions
- auto-exclude S5332 security hotspots via sonar-project.properties
- resolve code-review-monitoring workflow failures
- resolve SonarCloud critical issues and website docs push conflict

## [2.27.2] - 2025-12-13

### Fixed

- Auto-exclude SonarCloud security hotspots (S5332, S6506) via sonar-project.properties
- Resolve code-review-monitoring workflow failures (SARIF upload, git push race)
- Resolve SonarCloud S131 critical issues (missing default cases)
- Fix website docs workflow push conflicts

### Added

- S131 default case fixer script for future use (`fix-s131-default-cases.sh`)
- SonarCloud security hotspot guidance in AGENTS.md and code-standards.md

## [2.27.1] - 2025-12-13

### Changed

- Performance: use Bun in GitHub Actions for faster CI (~3x faster installs)
- Refactor: prefer Bun over Node.js/npm across local scripts

## [2.27.0] - 2025-12-13

### Added

- add browser tools auto-setup (Bun, dev-browser, Playwriter)
- add dev-browser stateful browser automation support
- add Playwriter MCP to setup auto-configuration
- add Playwriter MCP browser automation support

## [2.26.0] - 2025-12-13

### Added

- add SQL migrations workflow with best practices

## [2.25.0] - 2025-12-13

### Added

- auto-discover primary agents from .agents/*.md files
- add comprehensive git workflow with branch safety and preflight checks

### Changed

- Documentation: add framework internals trigger to progressive disclosure

## [2.24.0] - 2025-12-09

### Added

- add uncommitted changes check before release
- complete osgrep integration with self-testing improvements

## [2.23.1] - 2025-12-09

### Changed

- Documentation: remove ClearSERP references from changelog

## [2.23.0] - 2025-12-09

### Added

- add Google Search Console and Bing Webmaster Tools integration
- add strategic keyword research system
- enable context7 MCP for SEO agent

### Changed

- Documentation: update keyword research documentation
- Documentation: add changelog entry for SEO context7
- Documentation: add changelog entry for new subagents
- Documentation: add new subagents and /list-keys command to README
- Documentation: add changelog entry for README updates
- Documentation: add DataForSEO and Serper MCPs to README

### Fixed

- resolve changelog update regex and restore CHANGELOG.md

## [2.22.0] - 2025-12-07

### Added

- add strategic keyword research system
- enable context7 MCP for SEO agent

### Changed

- Documentation: add changelog entry for SEO context7
- Documentation: add changelog entry for new subagents
- Documentation: add new subagents and /list-keys command to README
- Documentation: add changelog entry for README updates
- Documentation: add DataForSEO and Serper MCPs to README

### Fixed

- resolve changelog update regex and restore CHANGELOG.md

## [2.21.0] - 2025-12-07

### Added

- **Keyword Research System** - Strategic keyword research with SERP weakness detection
  - New `keyword-research.md` subagent with comprehensive documentation
  - New `keyword-research-helper.sh` script (~1000 lines, bash 3.2 compatible)
  - 6 research modes: keyword expansion, autocomplete, domain research, competitor research, keyword gap, extended SERP analysis
  - 17 SERP weakness detection categories across domain/authority, technical, content, and SERP composition
  - KeywordScore algorithm (0-100) based on weakness count, volume, and difficulty
  - Multi-provider support: DataForSEO (primary), Serper (autocomplete), Ahrefs (domain ratings)
  - Locale support with saved preferences (US/UK/CA/AU/DE/FR/ES)
  - Output formats: Markdown tables (TUI) and CSV export to ~/Downloads
- **New OpenCode Slash Commands** - 3 new SEO workflow commands
  - `/keyword-research` - Seed keyword expansion with volume, CPC, difficulty
  - `/autocomplete-research` - Google autocomplete long-tail discovery
  - `/keyword-research-extended` - Full SERP analysis with weakness detection
- **OpenCode CLI Testing Reference** - Added to main agents (build-agent, build-mcp, build-plus, aidevops, seo)
  - Pattern: `opencode run "Test query" --agent [agent-name]`
  - New `opencode-test-helper.sh` script for testing MCP and agent configurations

### Changed

- Updated `seo.md` with keyword research subagent references
- Updated `generate-opencode-commands.sh` with 3 new SEO commands (18 total)
- Updated README with keyword research section and SEO workflow commands

### Fixed

- Added missing return statements to API functions in `keyword-research-helper.sh`
- Added missing return statements to print functions in `opencode-test-helper.sh`

## [2.20.5] - 2025-12-07

### Added

- enable context7 MCP for SEO agent

### Changed

- Documentation: add changelog entry for SEO context7
- Documentation: add changelog entry for new subagents
- Documentation: add new subagents and /list-keys command to README
- Documentation: add changelog entry for README updates
- Documentation: add DataForSEO and Serper MCPs to README

### Fixed

- resolve changelog update regex and restore CHANGELOG.md

## [2.20.4] - 2025-12-07

### Changed

- Documentation: add changelog entry for new subagents
- Documentation: add new subagents and /list-keys command to README
- Documentation: add changelog entry for README updates
- Documentation: add DataForSEO and Serper MCPs to README

### Fixed

- resolve changelog update regex and restore CHANGELOG.md

## [2.20.3] - 2025-12-07

### Changed

- Documentation: add changelog entry for README updates
- Documentation: add DataForSEO and Serper MCPs to README

### Fixed

- resolve changelog update regex and restore CHANGELOG.md

## [2.20.2] - 2025-12-07

### Fixed

- resolve changelog update regex and restore CHANGELOG.md

## [2.19.13] - 2025-12-06

### Security

- **SonarCloud Security Hotspots Resolved** - Fixed 9 of 10 security hotspots
  - Added `--proto '=https'` to curl commands to enforce HTTPS and prevent protocol downgrade attacks
  - Added `--ignore-scripts` to npm install commands to prevent execution of postinstall scripts
  - Files fixed: aidevops-update-check.sh, codacy-cli.sh, qlty-cli.sh, linter-manager.sh, markdown-lint-fix.sh, setup-mcp-integrations.sh
  - 1 hotspot acknowledged as safe (localhost-helper.sh http:// for local dev when SSL disabled)

## [2.19.12] - 2025-12-06

### Fixed

- Version bump release (no functional changes)

## [2.19.11] - 2025-12-06

### Added

- **Session Greeting with Version Check** - AI assistants now greet with aidevops version at session start
  - Automatic version check via `aidevops-update-check.sh` script
  - Update notification when new version available
  - Clickable URL format: "Hi! We're running https://aidevops.sh v{version}"

### Changed

- **OpenCode AGENTS.md Instructions** - Strengthened version check compliance
  - Changed from "MANDATORY" to "CRITICAL - DO THIS FIRST"
  - Explicit Bash tool specification to prevent webfetch errors
  - Added `instructions` field to opencode.json for reliable loading

### Fixed

- **TypeError on Session Start** - Fixed `undefined is not an object (evaluating 'response.headers')` error
  - Caused by ambiguous "silently run" instruction interpreted as webfetch
  - Now explicitly specifies Bash tool for version check script
- **Local Linter False Positives** - Improved accuracy of linters-local.sh
  - Return statement check now recognizes `return $var` and `return $((expr))` patterns
  - Positional parameter check excludes multi-line awk scripts, heredocs, and comments
  - Reduced false positives from 15 to 0
- **SonarCloud S131 Violations** - Added default cases to case statements
  - version-manager.sh, postflight-check.sh, generate-opencode-agents.sh
- **SonarCloud S7682 and S7679 Issues** - Resolved return statement and positional parameter violations

## [2.17.1] - 2025-12-06

### Changed

- Removed AI tool symlink directories and files that caused duplicate `@` references in OpenCode
- Updated .gitignore to ignore tool-specific symlinks (.ai, .kiro, .continue, .cursorrules, .windsurfrules, .continuerules, .claude/, .codex/, .cursor/, .factory/)
- Added "AI Tool Configuration" section to AGENTS.md documenting canonical agent location (~/.aidevops/agents/)

## [2.17.0] - 2025-12-06

### Added

- **linters-local.sh Script** - New local quality check script for offline linting
  - ShellCheck, secretlint, and pattern-based checks
  - No external service dependencies required
- **code-standards.md** - Consolidated code review guidance and quality standards
- **code-audit-remote.md Workflow** - Remote repository audit workflow
  - CodeRabbit, Codacy, and SonarCloud integration
- **pr.md Workflow** - Unified PR orchestrator (renamed from pull-request.md)
- **Stagehand Python MCP Templates** - New templates for Python-based browser automation
  - `stagehand-both.json` - Combined TypeScript and Python configuration
  - `stagehand-python.json` - Python-only configuration

### Changed

- **changelog.md Workflow** - Improved entry writing guidance and formatting
- **Consolidated Code Review Agents** - Merged code-quality.md into code-standards.md
- **Renamed pull-request.md to pr.md** - Shorter, consistent naming
- **Updated Workflow Agents** - Enhanced branch, preflight, postflight, release workflows
- **Cross-Reference Updates** - Updated ~40 agent files with new paths

### Removed

- **quality-check.sh** - Replaced by linters-local.sh
- **code-quality.md** - Consolidated into code-standards.md
- **code-review.md Workflow** - Consolidated into code-audit-remote.md

## [2.16.0] - 2025-12-06

### Added

- **Unified PR Command** - New `/pr` command orchestrating all quality checks
  - Combines linters-local, code-audit-remote, and code-standards checks
  - Intent vs reality analysis for comprehensive PR validation
- **Local Linting Command** - New `/linters-local` command for fast, offline linting
  - ShellCheck, secretlint, and pattern checks
  - No external service dependencies
- **Remote Audit Command** - New `/code-audit-remote` command for remote auditing
  - CodeRabbit, Codacy, and SonarCloud integration
- **Code Standards Command** - New `/code-standards` command for quality standards checking
- **New Scripts and Workflows**:
  - `linters-local.sh` - Local linting script (replaces quality-check.sh)
  - `workflows/pr.md` - Unified PR orchestrator workflow
  - `workflows/code-audit-remote.md` - Remote auditing workflow
  - `tools/code-review/code-standards.md` - Quality standards reference

### Changed

- **Renamed Scripts and Workflows** - Clarified naming for local vs remote operations
  - `quality-check.sh` → `linters-local.sh` (clarifies local-only scope)
  - `workflows/code-review.md` → `workflows/code-audit-remote.md` (clarifies remote services)
  - `tools/code-review/code-quality.md` → `tools/code-review/code-standards.md` (clarifies reference purpose)
  - `workflows/pull-request.md` → `workflows/pr.md` (now orchestrates all checks)
  - `@code-quality` subagent → `@code-standards`
- **Updated Documentation** - Comprehensive cross-reference updates
  - Updated `generate-opencode-commands.sh` with new command structure
  - Updated AGENTS.md with new quality workflow documentation
  - Updated README.md with new commands and workflow
  - Updated cross-references across ~40 agent files

### Removed

- `quality-check.sh` - Replaced by `linters-local.sh`
- `workflows/code-review.md` - Replaced by `workflows/code-audit-remote.md`
- `workflows/pull-request.md` - Replaced by `workflows/pr.md`
- `tools/code-review/code-quality.md` - Replaced by `tools/code-review/code-standards.md`

## [2.15.0] - 2025-12-06

### Added

- **OpenCode Commands Generation** - New `generate-opencode-commands.sh` script
  - Creates 13 workflow slash commands for OpenCode: `/agent-review`, `/preflight`, `/postflight`, `/release`, `/version-bump`, `/changelog`, `/code-audit-remote`, `/linters-local`, `/feature`, `/bugfix`, `/hotfix`, `/context`, `/pr`
  - Commands deployed to `~/.config/opencode/commands/` directory
  - Integrated into `setup.sh` for automatic deployment during installation

## [2.14.0] - 2025-12-06

### Added

- **Conversation Starter Workflow** - New `workflows/conversation-starter.md` for Plan+ and Build+
  - Unified prompts for git repository context (12 workflow options)
  - Remote services menu for non-git contexts (9 service integrations)
  - Automatic subagent context loading based on user selection

### Changed

- **Plan+ Agent Refactored** - Aligned with upstream OpenCode Plan prompts
  - 5-phase planning workflow: Understand, Investigate, Synthesize, Finalize, Handoff
  - Parallel explore agents support (1-3 agents in single message)
  - Reduced AI-CONTEXT from 100 to 49 lines (within instruction budget)
  - Added context tools table (osgrep, Augment, context-builder, Context7)

- **Build+ Agent Refactored** - Aligned with upstream OpenCode Build prompt (beast.txt)
  - Reduced AI-CONTEXT from 119 to 55 lines (within instruction budget)
  - Added context tools and quality integration tables
  - Preserved all 9 workflow steps with enhanced guidance
  - Added file reading best practices section

## [2.13.0] - 2025-12-06

### Added

- **One-liner Install Command** - Universal install/update via curl
  - `bash <(curl -fsSL https://raw.githubusercontent.com/marcusquinn/aidevops/main/setup.sh)`
  - Auto-detects curl execution, clones repo to ~/Git/aidevops
  - Re-executes local setup.sh after cloning for full setup
- **Global `aidevops` CLI Command** - New CLI installed to /usr/local/bin/aidevops
  - `aidevops status` - Comprehensive installation status check
  - `aidevops update` - Update to latest version
  - `aidevops uninstall` - Clean removal with prompts
  - `aidevops version` - Version info with update check
  - `aidevops help` - Usage information
- **Interactive Setup Prompts** - Enhanced setup.sh with optional installations
  - Required dependencies (jq, curl, ssh) via detected package manager
  - Optional dependencies (sshpass)
  - Recommended tools (Tabby terminal, Zed editor)
  - OpenCode extension for Zed
  - Git CLI tools (gh, glab)
  - SSH key generation
  - Shell aliases
- **Multi-Platform Package Manager Support** - Auto-detects brew, apt, dnf, yum, pacman, apk
- **Multi-Shell Support** - Detects and configures bash, zsh, fish, ksh with correct rc files
- **CLI Reference Documentation** - New `.wiki/CLI-Reference.md` with complete CLI docs

### Changed

- **setup.sh** - Major refactor with bootstrap_repo(), install_aidevops_cli(), setup_recommended_tools()
- **README.md** - Updated Quick Start section with one-liner install
- **Getting-Started.md** - Comprehensive installation guide update
- **Home.md** - Updated with new install method

## [2.12.0] - 2025-12-05

### Added

- **YAML Frontmatter with Tool Permissions** - Added to ~120 subagent files
  - Standardized tool permission declarations across all subagents
  - Enables OpenCode to enforce tool access controls per agent
- **Agent Directory Architecture Documentation** - Documented `.agents/` vs `.opencode/agent/` structure
  - Clarified deployment paths and directory purposes

### Changed

- **OpenCode Frontmatter Format** - Updated `build-agent.md` with correct format
  - Removed invalid `list` tool references from frontmatter
  - Removed invalid `permission` blocks from frontmatter
  - Aligned with OpenCode configuration validation requirements

### Removed

- **Duplicate Wiki File** - Removed `Workflow-Guides.md` (duplicate of `Workflows-Guide.md`)

### Fixed

- **OpenCode Config Validation Errors** - Fixed frontmatter format issues
  - Corrected tool permission syntax across subagent files
  - Resolved validation errors preventing agent loading

## [2.11.0] - 2025-12-05

### Added

- **osgrep Local Semantic Search** - New tool integration for 100% private semantic code search
  - Documentation in `.agents/tools/context/osgrep.md`
  - Config templates for osgrep MCP integration
  - Updated setup.sh and scripts for osgrep CLI support
  - GitHub issue comments submitted (#58, #26) for upstream bug tracking

## [2.10.0] - 2025-12-05

### Added

- **Conversation Starter Prompts** - Plan+ and Build+ agents now offer guided workflow selection
  - Git repository context: Workflow menu (Feature, Bug Fix, Hotfix, Refactor, PR, Release, etc.)
  - Non-git context: Remote services menu (101domains, Closte, Cloudflare, Hetzner, etc.)
  - Automatic subagent context loading based on user selection
- **Workflow Subagents** - Three new workflow subagents for release lifecycle
  - `workflows/preflight.md` - Pre-release quality checks (ShellCheck, Secretlint, SonarCloud)
  - `workflows/pull-request.md` - PR/MR workflow for GitHub, GitLab, and Gitea
  - `workflows/postflight.md` - Post-release CI/CD verification and rollback procedures
- **Preflight Integration** - Automatic quality gates before version bumping
  - New `--skip-preflight` flag for emergency releases
  - Phased checks: instant blocking, fast blocking, medium, slow advisory

### Changed

- **Enhanced Branch Lifecycle** - Expanded `workflows/branch.md` from 7 to 11 stages
  - New stages: Preflight, Version, Postflight
  - Subagent references at each lifecycle stage
  - Visual workflow chain diagram

## [2.9.0] - 2025-12-05

### Added

- **Branch Workflow System** - New `workflows/branch.md` with 6 branch type subagents
  - Feature, bugfix, hotfix, refactor, chore, experiment branch workflows
  - Standardized naming conventions and merge strategies
- **Setup.sh --clean Flag** - Remove stale deployed files during setup
  - New `verify-mirrors.sh` script for checking agent directory mirrors
- **Git Safety Practices** - Added to all build agents
  - Pre-destructive operation stash guidance
  - Protection for uncommitted and untracked files
- **Changelog Workflow** - New `workflows/changelog.md` subagent
  - Changelog validation in version-manager.sh
  - `changelog-check` and `changelog-preview` commands
  - Enforced changelog updates before releases

### Changed

- **Restructured Git Tools** - `tools/git.md` reorganized with platform CLI subagents
  - GitHub, GitLab, and Gitea CLI helpers as dedicated subagents
  - New `git/authentication.md` and `git/security.md` subagents
- **Consolidated Security Documentation** - Scripts security merged into `aidevops/security.md`
- **Separated Version Workflows** - Split into `version-bump.md` and `release.md` for clarity

### Removed

- Redundant `workflows/README.md` (content merged into main workflow docs)
- `release-improvements.md` (consolidated into release.md)

## [2.8.1] - 2025-12-04

### Added

- **OpenCode Tools** - Custom tool definitions for OpenCode AI assistant
- **MCP Testing Infrastructure** - Docker-based testing for MCP servers

### Changed

- Minor documentation updates and quality improvements

## [2.8.0] - 2025-12-04

### Added

- **Build-Agent** - New main agent for composing efficient AI agents
  - Promoted from `agent-designer.md` to main agent status
  - Comprehensive guidance on instruction budgets and agent design
- **Build-MCP** - New main agent for MCP server development
  - TypeScript + Bun + ElysiaJS stack guidance
  - Tool, resource, and prompt registration patterns

### Changed

- **Agent Naming Conventions** - Documented in `agent-designer.md`
- Reduced instruction count in agent-designer.md for efficiency
- Updated README with Build-Agent and Build-MCP in main agents table

## [2.7.4] - 2025-12-04

### Fixed

- **Outscraper API URL Correction** - Fixed base URL from `api.outscraper.cloud` to `api.app.outscraper.com`
  - Matches official Python SDK at <https://github.com/outscraper/outscraper-python>

### Added

- **Outscraper Account & Billing API Documentation** - New endpoints not available in Python SDK
  - `GET /profile/balance` - Account balance, status, and upcoming invoice
  - `GET /invoices` - User invoice history
- **Outscraper Task Management API Documentation** - Full task lifecycle control
  - `POST /tasks` - Create UI tasks programmatically
  - `POST /tasks-validate` - Validate and estimate task cost before creation
  - `PUT /tasks/{taskId}` - Restart tasks
  - `DELETE /tasks/{taskId}` - Terminate tasks
  - `GET /webhook-calls` - Failed webhook calls (last 24 hours)
  - `GET /locations` - Country locations for Google Maps searches
- **SDK vs Direct API Clarification** - Added "In SDK" column to endpoint tables
  - Clearly marked which features require direct API calls vs SDK methods
  - Added link to official SDK repository
- **Expanded Tool Coverage** - Additional tools documented
  - `yelp_reviews`, `yelp_search`, `trustpilot_search`, `yellowpages_search`
  - `contacts_and_leads`, `whitepages_phones`, `whitepages_addresses`
  - `company_websites_finder`, `similarweb`
- **Python Examples** - Comprehensive code examples for all API patterns
  - Account & Billing section (Direct API Only)
  - Task Management section (Direct API + SDK hybrid)
  - Proper initialization patterns with both SDK and direct requests

### Changed

- **Account Access Documentation** - Replaced incorrect "Account Limitations" section
  - Previously stated account info was dashboard-only (incorrect)
  - New "Account Access via API" section with accurate endpoint information

## [2.7.3] - 2025-12-04

### Fixed

- **Outscraper MCP Documentation Improvements** - Enhanced documentation quality and accuracy
  - Fixed JSON syntax error in documentation (malformed JSON block with extra braces)
  - Standardized install command from `uvx` to `uv tool run` for consistency
  - Added "Tested tools" section documenting verified functionality (Dec 2024)
  - Added OpenCode-specific troubleshooting section for `env` key and `uvx` command issues

## [2.7.2] - 2025-12-04

### Fixed

- **Outscraper MCP Server Fails to Start** - Fixed `uvx` command conflict
  - `uvx` on some systems is a different tool (not uv's uvx alias)
  - Changed to `uv tool run outscraper-mcp-server` which is the correct way to run Python tools with uv
  - Updated `generate-opencode-agents.sh`, `outscraper.md`, `outscraper.json` template, and `outscraper-config.json.txt`

## [2.7.1] - 2025-12-04

### Fixed

- **OpenCode MCP Config Validation Error** - Fixed invalid `env` key in MCP configuration
  - OpenCode does not support the `env` key for MCP server configs
  - Changed to bash wrapper pattern: `/bin/bash -c "VAR=$VAR command"`
  - Updated `generate-opencode-agents.sh`, `outscraper.md`, `outscraper.json` template, and `outscraper-config.json.txt`

## [2.7.0] - 2025-12-04

### Added

- **Outscraper MCP Server Integration** - Data extraction service for OpenCode
  - Automatic MCP server configuration in `generate-opencode-agents.sh`
  - Adds `outscraper` to MCP section with uvx command and environment variable
  - Subagent-only access pattern via `@outscraper` for controlled usage

### Changed

- **Tool-Specific Subagent Strategy** - Enhanced security model for external service tools
  - Added special handling for tool-specific subagents (outscraper, mainwp, localwp, quickfile, google-search-console)
  - Main agents (Content, Marketing, Research, Sales, SEO) no longer have direct outscraper access
  - Tools disabled globally (`outscraper_*: false`) with access only through dedicated subagents
- Updated `outscraper.md` documentation to reflect subagent-only access pattern
- Updated `outscraper-config.json.txt` agent enablement section

## [2.6.0] - 2025-12-04

### Added

- **Repomix AI Context Generation** - Configuration and documentation for Repomix integration
  - `repomix.config.json` - Default configuration with XML output, line numbers, security checks, smart includes for .md/.sh/.json.txt files
  - `.repomixignore` - Additional exclusions beyond .gitignore (symlinked dirs, binaries, generated outputs)
  - `repomix-instruction.md` - Custom AI instructions embedded in Repomix output to help AI understand codebase structure

### Changed

- Updated `.gitignore` with `repomix-output.*` patterns to exclude generated outputs
- Enhanced `README.md` with comprehensive "Repomix - AI Context Generation" section:
  - Comparison table with Augment Context Engine
  - Quick usage commands and configuration files reference
  - Key design decisions (no pre-generated files, .gitignore inheritance, Secretlint enabled, symlinks excluded)
  - MCP integration configuration example

## [2.5.3] - 2025-12-04

### Security

- **Plan+ Agent Permission Bypass Fix** - Closed vulnerability allowing read-only agent to bypass restrictions
  - Disabled `bash` tool to prevent shell command file writes
  - Disabled `task` tool to prevent spawning write-capable subagents (subagents don't inherit parent permissions)
  - Added explicit `write: deny` permission for defense in depth
  - Updated `.agents/plan-plus.md` documentation to reflect strict read-only mode

### Added

- **Permission Model Limitations Documentation** - New section in `.agents/tools/opencode/opencode.md`
  - Documents OpenCode permission inheritance behavior
  - Explains subagent permission isolation
  - Provides guidance for securing read-only agents

## [2.2.0] - 2025-11-30

### Added

- **Secretlint Integration** - Secret detection tool to prevent committing credentials
  - New `secretlint-helper.sh` for installation, scanning, and pre-commit hook management
  - Configuration files `.secretlintrc.json` and `.secretlintignore` for project-specific setup
  - Comprehensive documentation in `.agents/secretlint.md`
  - Multi-provider detection: AWS, GCP, GitHub, OpenAI, Anthropic, Slack, npm tokens
  - Private key detection: RSA, DSA, EC, OpenSSH keys
  - Database connection string scanning
  - Docker support for running scans without Node.js

### Changed

- Updated `quality-check.sh` with secretlint integration for comprehensive secret scanning
- Enhanced `pre-commit-hook.sh` with secretlint pre-commit checks
- Extended `linter-manager.sh` with secretlint as a supported security linter
- Updated `.gitignore` with exceptions for secretlint tool files

### Fixed

- Removed duplicate/unreachable return statements in helper scripts
- Replaced eval with array-based execution for improved security
- Changed hardcoded /tmp paths to mktemp for safer temporary file handling
- Added input validation for target patterns in quality scripts
- Fixed unused variables and awk field references
- Fixed markdown formatting issues

## [2.0.0] - 2025-11-29

### Added

- **Comprehensive AI Workflow Documentation** - 9 new workflow guides in `.agents/workflows/`:
  - `git-workflow.md` - Git practices and branch strategies
  - `bug-fixing.md` - Bug fix and hotfix workflows
  - `feature-development.md` - Feature development lifecycle
  - `code-review.md` - Universal code review checklist
  - `error-checking-feedback-loops.md` - CI/CD feedback automation with GitHub API
  - `multi-repo-workspace.md` - Multi-repository safety guidelines
  - `release-process.md` - Semantic versioning and release management
  - `wordpress-local-testing.md` - WordPress testing environments
  - `README.md` - Workflow index and guide
- **Quality Feedback Helper Script** - `quality-feedback-helper.sh` for GitHub API-based quality tool feedback retrieval (Codacy, CodeRabbit, SonarCloud, CodeFactor)
- OpenCode as preferred CLI AI assistant in documentation
- Grep by Vercel MCP server integration for GitHub code search
- Cross-tool AI assistant symlinks (.cursorrules, .windsurfrules, CLAUDE.md, GEMINI.md)
- OpenCode custom tool definitions in `.opencode/tool/`
- Consolidated `.agents/` directory structure
- Developer preferences guidance in `.agents/memory/README.md`

### Changed

- **Major milestone**: Comprehensive AI assistant workflow documentation
- Reorganized CLI AI assistants list with OpenCode at top
- Moved AmpCode and Continue.dev from Security section to CLI Assistants
- Updated MCP server count to 13
- Standardized service counts across documentation (30+)
- Enhanced `.markdownlint.json` configuration

### Fixed

- All CodeRabbit, Codacy, and ShellCheck review issues resolved
- Duplicate timestamp line in system-cleanup.sh
- Hardcoded path in setup-mcp-integrations.sh
- SC2155 ShellCheck violations in workflow scripts
- MD040 markdown code block language identifiers
- MD031 blank lines around code blocks

## [1.9.1] - 2024-11-28

### Added

- Snyk security scanning as 29th service integration
- Enhanced quality automation workflows

### Fixed

- Code quality improvements via automated fixes

## [1.9.0] - 2024-11-27

### Added

- Version validation workflow
- Auto-version bump scripts
- Enhanced Git CLI helpers for GitHub, GitLab, and Gitea

### Changed

- Improved quality check scripts
- Updated documentation structure

## [1.8.0] - 2024-11-19

### Added

- Zero technical debt milestone achieved
- Multi-platform quality compliance (SonarCloud, CodeFactor, Codacy)
- Universal parameter validation patterns across all provider scripts
- Automated quality tool integration

### Changed

- **Positional Parameters (S7679)**: 196 → 0 violations (100% elimination)
- **SonarCloud Issues**: 585 → 0 issues (perfect compliance)
- All provider scripts now use proper main() function wrappers
- Enhanced error handling with local variable usage

### Fixed

- Return statement issues across all scripts
- ShellCheck violations in 21 files

## [1.7.2] - 2024-11-15

### Added

- Initial MCP integrations (10 servers)
- Browser automation with Stagehand AI
- SEO tools integration (Ahrefs, Google Search Console)

### Changed

- Expanded service coverage to 26+ integrations

## [1.7.0] - 2024-11-10

### Added

- TOON Format integration for token-efficient data exchange
- DSPy integration for prompt optimization
- PageSpeed Insights and Lighthouse integration
- Updown.io monitoring integration

### Changed

- Restructured documentation for better clarity

## [1.6.0] - 2024-11-01

### Added

- Git platform CLI helpers (GitHub, GitLab, Gitea)
- Coolify and Vercel CLI integrations
- Cloudron hosting support

### Changed

- Enhanced multi-account support across providers

## [1.5.0] - 2024-10-15

### Added

- Quality CLI manager for unified tool access
- CodeRabbit AI-powered code review integration
- Qlty universal linting platform support

### Changed

- Improved quality automation workflows

## [1.0.0] - 2024-09-01

### Added

- Initial release of AI DevOps Framework
- Core provider integrations (Hostinger, Hetzner, Cloudflare)
- SSH key management utilities
- AGENTS.md guidance system
- Basic quality assurance setup

[Unreleased]: https://github.com/marcusquinn/aidevops/compare/v3.17.28...HEAD
[3.39.79]: https://github.com/marcusquinn/aidevops/compare/v3.39.78...v3.39.79
[3.17.28]: https://github.com/marcusquinn/aidevops/compare/v3.17.27...v3.17.28
[3.17.27]: https://github.com/marcusquinn/aidevops/compare/v3.17.26...v3.17.27
[2.29.0]: https://github.com/marcusquinn/aidevops/compare/v2.28.0...v2.29.0
[2.28.0]: https://github.com/marcusquinn/aidevops/compare/v2.27.4...v2.28.0
[2.27.4]: https://github.com/marcusquinn/aidevops/compare/v2.27.3...v2.27.4
[2.27.3]: https://github.com/marcusquinn/aidevops/compare/v2.27.2...v2.27.3
[2.27.2]: https://github.com/marcusquinn/aidevops/compare/v2.27.1...v2.27.2
[2.27.1]: https://github.com/marcusquinn/aidevops/compare/v2.27.0...v2.27.1
[2.27.0]: https://github.com/marcusquinn/aidevops/compare/v2.26.0...v2.27.0
[2.26.0]: https://github.com/marcusquinn/aidevops/compare/v2.25.0...v2.26.0
[2.25.0]: https://github.com/marcusquinn/aidevops/compare/v2.24.0...v2.25.0
[2.24.0]: https://github.com/marcusquinn/aidevops/compare/v2.23.1...v2.24.0
[2.23.1]: https://github.com/marcusquinn/aidevops/compare/v2.23.0...v2.23.1
[2.23.0]: https://github.com/marcusquinn/aidevops/compare/v2.22.0...v2.23.0
[2.22.0]: https://github.com/marcusquinn/aidevops/compare/v2.21.0...v2.22.0
[2.21.0]: https://github.com/marcusquinn/aidevops/compare/v2.20.5...v2.21.0
[2.20.5]: https://github.com/marcusquinn/aidevops/compare/v2.20.4...v2.20.5
[2.20.4]: https://github.com/marcusquinn/aidevops/compare/v2.20.3...v2.20.4
[2.20.3]: https://github.com/marcusquinn/aidevops/compare/v2.20.2...v2.20.3
[2.20.2]: https://github.com/marcusquinn/aidevops/compare/v2.19.13...v2.20.2
[2.19.13]: https://github.com/marcusquinn/aidevops/compare/v2.19.12...v2.19.13
[2.19.12]: https://github.com/marcusquinn/aidevops/compare/v2.19.11...v2.19.12
[2.19.11]: https://github.com/marcusquinn/aidevops/compare/v2.17.1...v2.19.11
[2.17.1]: https://github.com/marcusquinn/aidevops/compare/v2.17.0...v2.17.1
[2.17.0]: https://github.com/marcusquinn/aidevops/compare/v2.16.0...v2.17.0
[2.16.0]: https://github.com/marcusquinn/aidevops/compare/v2.15.0...v2.16.0
[2.15.0]: https://github.com/marcusquinn/aidevops/compare/v2.14.0...v2.15.0
[2.14.0]: https://github.com/marcusquinn/aidevops/compare/v2.13.0...v2.14.0
[2.13.0]: https://github.com/marcusquinn/aidevops/compare/v2.12.0...v2.13.0
[2.12.0]: https://github.com/marcusquinn/aidevops/compare/v2.11.0...v2.12.0
[2.11.0]: https://github.com/marcusquinn/aidevops/compare/v2.10.0...v2.11.0
[2.10.0]: https://github.com/marcusquinn/aidevops/compare/v2.9.0...v2.10.0
[2.9.0]: https://github.com/marcusquinn/aidevops/compare/v2.8.1...v2.9.0
[2.8.1]: https://github.com/marcusquinn/aidevops/compare/v2.8.0...v2.8.1
[2.8.0]: https://github.com/marcusquinn/aidevops/compare/v2.7.4...v2.8.0
[2.7.4]: https://github.com/marcusquinn/aidevops/compare/v2.7.3...v2.7.4
[2.7.3]: https://github.com/marcusquinn/aidevops/compare/v2.7.2...v2.7.3
[2.7.2]: https://github.com/marcusquinn/aidevops/compare/v2.7.1...v2.7.2
[2.7.1]: https://github.com/marcusquinn/aidevops/compare/v2.7.0...v2.7.1
[2.7.0]: https://github.com/marcusquinn/aidevops/compare/v2.6.0...v2.7.0
[2.6.0]: https://github.com/marcusquinn/aidevops/compare/v2.5.3...v2.6.0
[2.5.3]: https://github.com/marcusquinn/aidevops/compare/v2.2.0...v2.5.3
[2.2.0]: https://github.com/marcusquinn/aidevops/compare/v2.0.0...v2.2.0
[2.0.0]: https://github.com/marcusquinn/aidevops/compare/v1.9.1...v2.0.0
[1.9.1]: https://github.com/marcusquinn/aidevops/compare/v1.9.0...v1.9.1
[1.9.0]: https://github.com/marcusquinn/aidevops/compare/v1.8.0...v1.9.0
[1.8.0]: https://github.com/marcusquinn/aidevops/compare/v1.7.2...v1.8.0
[1.7.2]: https://github.com/marcusquinn/aidevops/compare/v1.7.0...v1.7.2
[1.7.0]: https://github.com/marcusquinn/aidevops/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/marcusquinn/aidevops/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/marcusquinn/aidevops/compare/v1.0.0...v1.5.0
[1.0.0]: https://github.com/marcusquinn/aidevops/releases/tag/v1.0.0
