<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Agent Routing

## Core rule

Dispatch issue-backed workers with `dispatch-single-issue-helper.sh dispatch NUMBER OWNER/REPO`. It performs deduplication and ownership ceremony, creates the worktree, and forwards the verified runner identity to `headless-runtime-helper.sh`. Use `headless-runtime-helper.sh run` directly only for non-issue headless jobs. Never use bare runtime CLIs: they skip lifecycle reinforcement and can stop after PR creation (GH#5096).

Capability cataloguing is not evidence of live usability. Before routing execution that depends on an external tool or service, run `scripts/capability-readiness-helper.py route <capability> --runtime <opencode|claude-code>`. GitHub operations also require `--target OWNER/REPO --operation read|issue-create|write|admin` so live reachability and repository permission evidence are bound to the intended action. Mandatory dimensions that are false **or unknown** force the declared fallback; the structured response reports the reason, coverage impact, and evidence scope. The canonical contract is `configs/capability-registry.json`; generated inventory: `reference/capability-registry.md`.

Use `issue-create` only to open a new issue without labels, assignees or other
repository changes. It checks the authenticated viewer's `viewerCanCreateIssues`
on the exact live tracker without posting. It does not authorize comments,
edits, pushes or administration, and does not replace user confirmation or
the upstream project's reporting rules. Use `write` for managed issue creation
with labels or assignment.

For an existing repository Playwright runner, select the actual transport:

```bash
capability-readiness-helper.py route browser-automation --runtime opencode \
  --transport playwright --workdir <absolute-package-directory> \
  --target <origin-or-hostname> --operation read
```

This live probe imports that package's installed Playwright (including pnpm's
`@playwright/test` dependency), launches isolated bundled Chromium, checks a blank
in-memory page and closes it. It installs nothing, loads no project test/config,
uses no credentials and never visits the target. `reachable` means the selected
browser driver answered and closed, not that the target is reachable or the user
is authenticated/authorized. Task/site authority and the repository's normal
runner, credential and target checks remain mandatory. Do not use this evidence
for a different package/browser, MCP, existing user profile or provider. Missing
packages, failed launch/roundtrip/cleanup and unsupported runtimes fail closed.
Fixture overrides are rejected for this live transport. The default/MCP path and
its hidden-tool/failure gates remain unchanged.

Conceptual comparison using supplied information needs no service probe. Select
domain knowledge without claiming installed, authenticated or authorized access.
Before the first provider-dependent action (including a live read), load the
owning service instructions and check readiness and task authority. A transition
from discussion to execution reactivates this gate; conceptual routing is not an
execution exemption. If the helper, runtime coverage or required evidence is
unavailable, do not guess readiness or substitute a provider call: use the
declared fallback, or remain conceptual and report the unavailable capability.

## View ownership

- `subagent-index.toon` maps broad triggers to canonical guides. `scripts/subagent-index-helper.sh profiles` projects the roster, roles and OpenCode worker targets; add a term (e.g. `profiles audio`) for matching guides and their declared routes. Neither view proves availability or permission.
- `reference/domain-index.md` is the user-intent view: it selects the narrowest entry point, including Accounting for bookkeeping, invoices, receipts, and reconciliation. Business remains the company-operations coordinator.
- `configs/capability-registry.json` is the executable-readiness view: its generated inventory is `reference/capability-registry.md`, and it gates provider actions only. Registration and intent matching never imply installed, authenticated, or authorized access.

Every selected agent inherits the ambient improvement contract in
`reference/self-improvement.md`. Commands may expose controls, but routing must
not depend on a user remembering to request learning or feedback capture.

## One interactive coordinator

Start with Build+ on every host. A domain is a choice of knowledge, not a
request to change the session owner. Keep the user's goal and completion
criteria in the parent, including when a task crosses domains.

- **Read** the narrowest applicable guidance directly. This also works without a picker or child agents. Don't run catalogue queries for a known route: e.g. go directly to `tools/browser/browser-automation.md` for browser work.
- **Delegate** only when isolation or output volume warrants it, using an available bounded role below. A guide's file name, `mode` and declared routes are not callable IDs. Without a suitable child, read the guide and stay within the parent's authority.
- **Dispatch** an authorized unattended task directly to its worker profile when supported. Keep the worker's own prompt, model policy, tools and completion contract. Do not prepend Build+, insert a routing conversation or substitute an interactive child. Verify runtime support before dispatch; never rely on silent fallback.

## Routing order

1. Read the task or issue description.
2. If it is clearly code work (`implement`, `fix`, `refactor`, `CI`), use Build+ or omit `--agent`.
3. Resolve a narrow user-intent match through `reference/domain-index.md` before using a broad primary-agent trigger. Select knowledge without service probes for conceptual work; before provider-dependent execution, apply the Core rule readiness gate above. Execute only when every mandatory dimension is true and task authority permits it; otherwise use the reported fallback.
4. If uncertain, default to Build+; it can load narrower docs on demand.
   For a native macOS dialog or desktop app UI test, Build+ delegates a bounded task to `macos-automator`, which connects its scoped MCP on demand and follows its "Bounded Native Operation" contract. Web pages route to browser automation, not native control of the operator's everyday browser. On other platforms do not claim a local desktop automation capability.
5. **Bundle-aware routing (t1364.6):** project bundles can define `agent_routing` overrides. Check with `bundle-helper.sh get agent_routing <repo-path>`. An explicit `--agent` flag wins.

The selected agent changes the system prompt and domain knowledge loaded for the worker.

Award-enrichment workers retain the `seo` coordinator, whose explicit subagent
allowlist includes `playwright` for bounded public-image inspection/transcription.
Supply the child with targets, read-only actions and stop conditions; browser/site
readiness and authorization checks still apply. Static agent task-allowlist denials
are not signable worker permissions: correct the owning agent's routing/allowlist
rather than requesting a scoped maintainer grant. The shared grantable permission
set lives in `configs/worker-permission-policy.json`.

## Interactive subagent progress

- Use subagents for independent advisory work, not the implementation critical path. Bounded browser operations through `playwright`, and native desktop operations through `macos-automator`, are an execution exception when the parent supplies target, authorization, allowed actions, stop conditions and an action/time budget; the parent still owns verification and final actions. The other default execution exception is the post-merge local standard-tier release handoff in `workflows/release.md`.
- A delegated child never writes its parent's worktree: on `DELEGATED_CHILD_WRITE_REFUSED=true` (or any pre-edit refusal) it stops without retrying or creating a worktree and returns an exact unified diff with target paths and checks, which the parent applies after its own pre-edit check (GH#40688).
- Dispatch at most two children in one batch and do not launch another batch until they return.
- Prefix every delegated prompt with `[effort:simple]`, `[effort:standard]`, or `[effort:thinking]`; use the lowest tier that can reliably complete the task.
- Use `simple` only for bounded, low-consequence advisory work with objective parent-verifiable evidence. The parent must validate the result; fluent output alone is not successful completion.
- A thinking-tier parent does not require thinking-tier children. When reliable, offload bounded, independent, output-heavy discovery, analysis, and tool work to simple or standard children; keep small low-output calls direct when delegation overhead outweighs context savings.
- Batch independent children in one parallel call. Require final-only summaries with the decision, evidence (paths/lines or commands), uncertainty, and next action; raw logs stay in child context and the parent owns synthesis.
- Keep the parent progressing on non-overlapping work. If only an asynchronous child remains, end the current response with a short progress update so the host can deliver its result. Do not reason in a waiting loop. This is a yield, not completion; integrate the result when it arrives.
- On OpenCode 2 with `subagent_join`, a successful child report waits for its unfinished background work. Keep checks and builds non-persistent; reserve `persistent: true` for a service someone will use after the child finishes, and hand back its health check, owner and stop instructions. Stop temporary servers before returning. Do not poll or rely on a `wait` tool.
- A joined report can contain several turn endings. Read through to the final evidence, including any later failure or correction. Verify once per contribution, not once per paragraph. A session ID, a launch receipt or an idle transition is not acceptance. On cancellation follow the recovery rule below; never assume unreported work succeeded.
- Subagents must not dispatch further subagents. OpenCode clamps configured child reasoning to the parent's known effort only for the exact same model. Different models retain their tier's reasoning: effort names are not comparable compute budgets across models. A medium parent does not globally cap children at medium.
- Browser children use `playwright` (Playwright) by default. `playwriter` (Playwriter) is a different, legacy tool: delegate to it only when the user's own message names Playwriter, never from "Playwright", "browser" or a paraphrase, and never auto-correct one name into the other (GH#35617; `tools/browser/browser-automation.md`).
- OpenCode `playwright` children in interactive and headless sessions prefer connected GPT-6 Luna xhigh for bounded browser operations even under a standard/thinking parent. This does not change the simple tier. Explicit agent model pins win. If Luna is unavailable, use connected Sol medium or the connected parent model/effort; if Luna was removed from the simple route, use normal tier routing. Report browser state and evidence to the parent on capability failure; do not automatically replay clicks or escalate a child that has acted on a site. The parent can continue with its existing model or explicitly request a fresh, bounded stronger child after assessing effects. Model/variant labels do not prove a cost saving; compare verified outcomes, retries and allowance use before broadening.
- In interactive OpenCode sessions, an eligible child can end with the exact marker `BLOCKED: capability limit - <evidence>`. The plugin re-prompts that same child session at the next configured tier so prior evidence is retained. Generic blockers, headless dispatch, terminal tiers, and children that attempted side effects never take this automatic path.
- For full-loop work, persist stable unit IDs, dependencies, explicit file/question ownership, effort tier, and a reuse key before dispatch. Parallel-ready units must have disjoint file ownership; overlap is serialized even when capacity is available.
- Effective concurrency is the minimum of the plan cap, mode cap, and available global slots. Interactive batches remain capped at two; headless uses its configured per-task cap.
- Persist completed-unit evidence and reuse it after retries or runtime interruption. The primary repeats delegated exploration only when its evidence is absent, stale, or contradictory. After an interrupted Task, recover from its cancellation receipt and a read-only look at the named child session before re-delegating; never replay a listed side effect.
- Consolidate adversarial review into bounded correctness/concurrency, security/trust, compatibility/quality, and test-adequacy units, followed by one synthesis and one repair pass.

### Focused domain delegation (OpenCode native Task)

`domain-focused` and `domain-light` are two bounded execution roles, not another
registry of domain prompts. Build+ remains the normal systems/development parent.
Use these roles for independent advisory inference over **supplied** evidence:
neither has tools, network access, mutation authority, recursion, or automatic
capability escalation. The parent retains task ownership and validates the result.

Pass a JSON envelope as the Task prompt (an optional leading effort marker is
accepted). For example, Build+ can independently ask `domain-focused` to analyse
supplied campaign evidence, then use `domain-light` for a narrower arithmetic check:

```json
{
  "task": "campaign-rate-review",
  "objective": "Compare the supplied conversion rates without causal claims",
  "scope": "Only these two observations; no campaign changes",
  "source": "marketing-sales.md",
  "decisions": "No publishing, spending, discovery or claims of significance",
  "evidence": "A: 20 conversions / 1000 visits. B: 30 / 1000 visits.",
  "output": "Return task ID, rates with evidence citations, uncertainty and next action",
  "tools": [],
  "authority": "inference-only",
  "effort": "standard"
}
```

For the light task, narrow the objective to arithmetic and select `effort: simple`.
Expected parent-verifiable evidence is 2% versus 3%, a 1 percentage-point difference;
these counts alone do not establish causality. Host completion is not acceptance.
Return missing evidence/capability as unavailable and cancellation as cancelled.
Task results expose parent-owned `aidevopsObjective` metadata. At the actual
contribution decision point the parent calls `aidevops_objective_receipt`
(OpenCode 1: through `aidevops_on_demand`) with
accepted unchanged, accepted with repair, rejected, reused, or unknown; repair
decisions include the repair contribution identity and observed intervention
count. The tool may append a distinct objective outcome, but independently
verified requires external check/receipt evidence. Never emit acceptance per
turn or infer it from child termination, command success, PR merge, missing
checks, or confident final prose.

Canonical identity reuses the t18405 primary-delivery contract: only a configured
primary whose resolved prompt equals its canonical source is eligible. The focused
role receives that source's body; the light role receives its authored
`AI-CONTEXT-START` section only. Both retain the framework core and child authority
contract. Source hashes are rechecked at dispatch, leaf pointers are not followed,
and no parent transcript or repo content is loaded automatically. Supply any
essential decisions or additional domain evidence in the envelope; if a required
section is absent, use the focused role rather than claiming the light role read it.

The exact parent model is inherited. Focused and light reasoning are capped at
medium, and both are clamped to the observed
parent variant. Unknown parent model/variant, changed model, missing source, source
drift or malformed envelope fails closed. These are reasoning ceilings, not claims
of exact token/cost caps. No provider fallback or escalation can enlarge the bound.
Cancellation and cleanup stay with the existing native Task owner; no new process,
MCP connection, or external resource is created by profile generation.

Only the OpenCode plugin config/native Task chat adapter changes. Generated
OpenCode primary files, Claude Code discovery, Codex and headless launch adapters
are unchanged; unsupported runtimes retain the existing `research-only`/inference
delegation path with explicitly supplied canonical sources. Do not assume these
two names are available there. Registration is additive and idempotent, preserves
user-owned name collisions, and stores source identities per plugin instance, not
in a global repository cache. Disable either generated profile with a user-owned
`disable: true` override; restart OpenCode after changing configuration.

#### Blind acceptance review

Fresh-context acceptance review uses the focused roles above with a packet from
`review-evidence-helper.sh blind build`. The envelope `evidence` carries only the
packet; `decisions` carries only the review contract and safety limits; `tools` is
`[]` and `authority` is `inference-only`; `output` demands the criterion table in
`reference/review-core.md`. Do not resume a session that saw implementation
reasoning, add transcripts, prior verdicts or the parent's confidence, or imply the
reviewer inspected files the packet omits. If more context is needed, rebuild the
packet with neutral evidence. The reviewer has no write, merge or network
authority; the parent runs `blind check-result`, retains verification and
disposition, and reports the source accurately: `fresh-context advisory` when the
envelope path was used, otherwise `self-review`. Unsupported runtimes report the
limitation instead of a fictional reviewer. Risk-based independent review stays
required where `review-core.md` requires it.

### Named-model review

When the user names a catalogued model for a bounded check (for example "get
Fable to review it": `anthropic/claude-fable-5-2`, listed by `opencode models
anthropic`), the parent never self-reviews under that name and never says child
models cannot be chosen. Tier routing picks by workload; the named route picks by
explicit instruction. Use it for independent advisory inference over supplied
evidence, not for routine uncertainty.

**Parent reasoning does not reach children.** A parent's effort (for example
xhigh) never raises a child's effort on another model; only the exact same model
is clamped to the parent's variant. A named child uses the envelope `variant`, else
the routing table's reasoning for that model, else the provider default.

**Native Task (OpenCode plugin).** Use `named-model-review` with a JSON prompt
(optionally prefixed `[effort:*]`). `variant` is optional:

```json
{
  "model": "anthropic/claude-fable-5-2",
  "variant": "high",
  "objective": "Independently check the supplied render descriptions against the brief",
  "scope": "Only the supplied evidence; no tools, edits or delegation",
  "evidence": "Supply the brief, observations and acceptance criteria here",
  "output": "Return a verdict, evidence-cited findings and uncertainties in 400 words"
}
```

The plugin validates the pin before any inference: well-formed `provider/model`,
optional `named_model_pins.allowed` allowlist in the routing table (absent means
catalogue-wide), provider catalogue, connected provider with usable credentials,
`chatgpt_oauth_restrictions` for OpenAI OAuth, local-only policy, and live
entitlement or rate-limit state. Any failure stops with `Named model route
unavailable: <reason>`; there is no substitute model, tier fallback, capability
escalation or provider switch, and a host that runs a different model fails
closed. Report the failure and let the user choose. On success the result starts
with `[AIDEvOps named model: model=<id> variant=<variant>]` and its metadata
carries `aidevopsNamedModel` (`model`, `variant`, `childSessionID`); quote them
when reporting who reviewed. The child is tool-free, so it cannot receive image or
file attachments; paste text evidence or use the headless route. This profile is
OpenCode V1 plugin-only; existing tier routing and `specialist-advisor` are
unchanged. Restart OpenCode after upgrading.

**Headless fallback (works today, attachments supported).** Run a standalone worker
on the named model, passing files to `opencode run` via `--opencode-arg`:

```bash
headless-runtime-helper.sh run --role worker --standalone-prompt \
  --session-key named-review-1 --dir <worktree> --title "Named-model review" \
  --prompt-file <prompt.md> --model anthropic/claude-fable-5-2 [--variant high] \
  --opencode-arg -f --opencode-arg <image-or-file>
```

Repeat the `-f`/`<file>` pair per attachment. `-f`/`--file` is the attachment flag
of `opencode run --help`; `--opencode-arg` forwards it verbatim (OpenCode runtime
only), and `--private-workload` accepts nothing but `--pure`. An explicit
`--model` is never replaced by automatic fallback. The worker has write tools: scope the prompt to review only,
give it a worktree it may not harm, and treat its report as advisory evidence the
parent verifies.

### Improve efficiency during ordinary work

Optimise verified completion per allowance window and human attention, not minimum
tokens per call. Choose pragmatic, reversible routes using the task, current
pricing and available outcomes; a separate benchmark project is not a prerequisite.
Keep workload tier, concrete model and reasoning effort distinct; current defaults
and estimate limitations live in `tools/context/model-routing.md`.

On OpenCode 2, begin a new managed `research-only` prompt with `[effort:simple]`
or `[effort:standard]` to request a configured route from the parent's provider.
The adapter checks host availability and the same-model effort ceiling. It leaves resumed
children, pins, operator agents, restricted conversations, bound local policy and
unknown routes to the host. `AIDEVOPS_V2_RESEARCH_ROUTING=0` restores inheritance.
A different child model is indistinguishable from a pin during native retry;
keep host retry rather than inferring permission to switch from the tier label.
Child ancestry and a matching configured effort are observations, not proof that
the router chose a model or that the result was accepted.

For example, in a matched two-file lookup on V2.4.6 both routes gave the
correct answer. Delegating reduced peak parent input from 19,286 to 16,616
tokens but raised whole-family usage from 35,632 to 80,156 tokens including
cache. Prefer direct lookup in this case, not a blanket ban on delegation.

- Delegate when a child can discard substantial irrelevant material or investigate an independent question. Use tools directly for deterministic answers or small results already needed by the parent; do not buy a second opinion merely for reassurance.
- Supply the question, narrow source scope, acceptance evidence and stop condition rather than the whole parent transcript. Request a few hundred words when sufficient; summary length and advisory output limits do not cap hidden reasoning or total work.
- Keep every applicable safety, authority and domain instruction in that scope. Optimise relevance and duplicate loading, not guidance quality. The inference-only `ai-research` tool requires source context through `files`/`agents`; a path in its question alone does not grant repository access. Use a tool-capable research profile for discovery.
- Count child context, tools, reasoning, parent integration and repair in the outcome. Validate the evidence without repeating the investigation. Missing context calls for better context; repeated capability failure calls for a stronger route, not a tour through every effort level.
- Reuse existing routing feedback, checks and concrete repair evidence. Distinguish host completion from verified acceptance. Repeated repair justifies raising that task class's route; repeated easy verified success supports a lower-effort choice. Record reusable lessons through the existing self-improvement workflow, not a new dashboard or per-task ceremony.
- Use `model-effort-evaluation.md` for the dated aggregate delegation evidence and its coverage limits. Do not infer accepted child contribution or causal policy improvement when objective-linked parent integration and repair are missing.
- Preserve permission, trust, locality, billing and side-effect boundaries. Safe task-level choices remain autonomous; persistent shared defaults use the normal reviewed change/release path. Interrupt the user only for authority or a consequential trade-off, and keep delivery moving.

### Specialist advice before avoidable user decisions

Start with the cheapest credible model and reasoning level, not the largest model
associated with a domain label. Concrete models and reasoning levels per tier live
in `configs/model-routing-table.json` (summary: `tools/context/model-routing.md`
"Model Tiers"); do not restate them here. Pulse and worker parents can use the same
advisory pattern as interactive parents without allowing children to recurse or
expanding the worker's dispatched scope.

Primary-session context size, not reasoning effort, dominates interactive cost:
every parent request re-reads the cached conversation, and 14-day local telemetry
(2026-09-27) attributed ~90% of estimated spend to primary sessions, with reasoning
under 1% of tokens. Keep the parent lean: move output-heavy reads and searches into
bounded children that return summaries, avoid re-reading large files, and
checkpoint then compact or roll over at a natural pause rather than carrying a
near-limit context through unrelated follow-up work.

Use `specialist-advisor` (OpenCode native Task) only for a concrete capability gap,
a genuinely difficult specialist decision, or an explicit request for escalation.
Candidates include original UI/UX design, deep domain synthesis, non-obvious
security/concurrency/performance analysis, and complex 3D geometry. These are
judgment triggers, not automatic promotions: routine CSS, scanner output, measured
hotspot collection, and established modelling operations stay on cheaper routes.

When current-model uncertainty is the only reason the parent would ask the user to
choose an in-scope technical, product or architectural direction, collect the
narrow evidence first and perform one bounded consultation through the highest-
capability configured and authorized advisory route that can receive that evidence.
This is a decision-boundary escalation, not whole-session promotion: the parent
validates the result once, keeps implementation and verification ownership, and
continues without interruption when the recommendation is safe, reversible and
evidence-backed. Key the attempt by the unresolved decision and evidence so an
unchanged retry cannot create a reasoning loop or duplicate user prompts.

The separately configured `specialist_advisor` route (see the routing table) is
not a fourth tier, not an availability fallback, and not an automatic continuation
of the parent session. Custom overrides accept `medium`–`max` variants (`low` is
floored to `medium`), and explicit `specialist-advisor` calls are exempt from the
same-model parent effort ceiling so a single-provider owner can configure higher
advisory effort without promoting the parent session (ordinary children and
`named-model-review` remain clamped). `domain-focused` and `domain-light` still
inherit the exact parent model and cannot be used to request the specialist model.
`ai-research` accepts canonical tiers only, so `thinking` means the thinking route,
not this specialist route.

Pass a JSON prompt (optionally prefixed `[effort:thinking]`):

```json
{
  "objective": "Resolve the remaining concurrency risk",
  "scope": "Advisory analysis of this transaction only; no execution or delegation",
  "evidence": "Supply relevant code, observed failure, attempted fix, domain and safety constraints here",
  "escalation_reason": "The cheaper analysis failed the supplied interleaving check; isolate the unresolved ordering decision",
  "output": "Return a proposed invariant, cited evidence, uncertainties and a parent-verifiable check in 500 words"
}
```

Collect evidence cheaply first. Supply essential excerpts, domain guidance and
acceptance criteria—not the entire session or paths alone. The tool-free child
cannot inspect a UI, browse, run an audit, create a 3D artifact or verify its own
proposal. The parent performs those operations using the actual domain tools.
Validate once against the acceptance criteria and integrate the answer; do not
automatically purchase another review. A tool error, missing source, authentication,
rate limit, permission or privacy restriction requires repair of that cause, not
a larger model. No automatic whole-session reasoning ladder is shipped for the
thinking or specialist routes. The imminent alternative of exporting a still-resolvable decision to the
user is evidence for this one decision-only consultation; routine uncertainty is
not. After a bounded unsuccessful attempt, retain the evidence and use the existing
blocker or user-escalation path rather than recursively consulting another child.

The profile is available to OpenCode interactive and headless parents after
restart; unsupported runtimes must not pretend it exists. Honour local-only,
provider and billing constraints before delegating. A missing/disabled profile is
unavailable; never silently switch providers or start an external worker instead.
Existing user model/variant pins and custom routing remain explicit overrides.
Native Task routing checks the routing table's `chatgpt_oauth_restrictions`
against the active OpenAI auth type before accepting catalog-listed models.
Research uses only available same-tier candidates; if none remain it reports no
route. The pinned specialist is checked separately: an unavailable account/model
reports `Specialist advisory route unavailable` before inference, without changing
providers, purchasing an alternative, or treating self-review as independent review.
These ChatGPT restrictions do not apply to API-key authentication. Restart OpenCode
after deploying routing/plugin updates; already-running sessions retain loaded code.
Advice cannot supply authority, consent, taste or values, inaccessible context,
unknown secrets, publication or destructive-operation permission, or acceptance of
an irreversible commitment. Ask or stop at those human-exclusive boundaries, and
when materially different high-impact interpretations remain after bounded advice.

## Primary agents

These are routing examples, not a list of visible tabs. Full index: `subagent-index.toon`.

| Agent | Trigger words | Use for |
|-------|---------------|---------|
| Aidevops | aidevops, framework, setup, config, troubleshooting, MCP, agent, skill | Framework setup, configuration, troubleshooting, extension, releases |
| Build+ | implement, fix, refactor, bug, CI, tests, PR | Code: features, bug fixes, refactors, CI, PRs (default) |
| Automate | schedule, cron, dispatch, pulse, monitoring, routine | Scheduling, dispatch, monitoring, background orchestration, pulse supervisor |
| SEO | SEO, GEO, AI search, ranking, keyword, search intent, conversational query, autocomplete, query fan-out, GSC, schema, sitemap, backlinks, search trends | SEO/GEO audits, query and keyword research, search-intent analysis, GSC, and schema markup |
| Content | blog, video, script, social, newsletter, audio, image | Media production and distribution: blog, video, audio, image, social, newsletters, AI video generation |
| Marketing-Sales | ads, CRO, email campaign, CRM, copy, outreach, funnel | Email campaigns, FluentCRM, Meta Ads, CRO, direct response copy, CRM pipeline, proposals, outreach |
| PR | PR, public relations, press, journalist, media list, pitch, newsjacking, coverage tracking, reactive comment | Earned media strategy, journalist research, media lists, newsworthiness, newsjacking, pitch critique, coverage tracking |
| Product | product, PRD, roadmap, validation, onboarding, monetisation, growth, analytics, UX | Product management, requirements, validation, onboarding, monetisation, growth, UI/UX, analytics |
| Business | company ops, strategy, provider selection, runners | Company operations coordination, provider selection, runner configs, and strategy; route substantive bookkeeping, invoices, receipts, reconciliation, and accounting software through the Accounting domain entry |
| Legal | legal, compliance, privacy policy, terms, contract, GDPR | Compliance, terms of service, privacy policy |
| Vault | vault, encrypted memory, protected data, lock, unlock, rekey, device trust, remote lock, remote unlock, secure sync | Vault setup/management, protected-data routing, encrypted sync/fleet trust, remote lock/unlock-request, secure-message policy |
| Research | research, compare, market, competitor, technical analysis, external tool, repository evaluation, do we already do this, adoption fit | Tech research, competitive analysis, market research, and external tool/repository evaluation; use `reference/external-tool-evaluation.md` for source-level adoption decisions |
| Health | health, wellness, nutrition, fitness, medical lifestyle | Health and wellness content |

Routing boundary: SEO owns search-demand evidence, query provenance, keyword
metrics, and intent/trend interpretation. Research owns the wider market and
competitor synthesis, Content owns topic production, and PR owns current-story
verification, newsworthiness, standing, and journalist-facing action. Hand off
the intent ledger; do not move adjacent-domain judgment into SEO.

For narrower domains such as Reports, App Stack, WordPress, Shopify, Cloudflare, Proxmox, Remotion, CalDAV, public relations, or browser/mobile work, read `reference/domain-index.md` and the relevant skill/subagent entry before defaulting to Build+. For repeatable browser operations or web data mining, route through `/auto-browse` and `.agents/workflows/auto-browse.md` so profile state, safety gates, and private/shareable artifact boundaries are handled consistently.

Product-facing copy such as websites, campaigns, customer email, social posts, and marketing or introductory sections uses `content/humanise.md` by default before delivery. Professional documents for external readers (statements, submissions, proposals, client reports, formal letters) also use it, with its "Professional documents" adjustments; rendered to pages, they follow `tools/document/document-creation.md` "Paged Layout". Ordinary replies, engineering documentation, internal reports, issues, and PRs use the plain-language baseline in `AGENTS.md`; do not load Humanise unless the user explicitly requests it or the passage itself is product copy or a professional document. An explicit `/humanise` request remains valid for any supplied prose.

## Report routing

Use `agent:Reports` and `reports/general.md` when the task asks for a report, client audit, evidence-led PDF, scorecard, board pack, report preview, source ledger, or recurring report agent. Keep domain collection with the relevant primary/domain agent, then hand the evidence bundle to Reports for structure, citations, recommendations, and export contracts.

For new report agents, read `reports/routine-handoff.md` and `tools/build-agent/build-agent.md`: deterministic collection goes in `run:` steps; `agent:Reports` handles interpretation and narrative; `/report-render` or `scripts/commands/report-render.md` creates derived HTML/PDF previews from canonical `report.md` or `report.json`.

## Cross-runtime consultation & model council (Antigravity `agy`)

When an active Antigravity subscription and `agy` CLI are installed, OpenCode interactive and headless sessions can route bounded advisory, council, and Nano Banana image tasks through `aidevops_agy_consult` (OpenCode V1: behind `aidevops_on_demand`; V2: Code Mode deferred; CLI: `scripts/agy-consultant-helper.sh`):

- **Trigger when:** (1) explicitly requested by the user (Gemini / Antigravity / Nano Banana), (2) a task benefits from Antigravity-native Nano Banana (`mode: "image"`) or Gemini 4 flagship reasoning, (3) a **model council** debate is warranted on high-stakes design/architecture decisions (parallel critique + `--resume` rebuttal across OpenCode's model and `agy` `gemini`/`third_party` pools), or (4) rotating quota when primary provider allowance is tight and `agy-consultant-helper.sh status` shows healthier headroom (`provider_group: "auto"`).
- **Guards:** never invoke under `local-only` runtime policy; pass `default_agent: true` (or `mode: "image"`) when Antigravity's built-in `research` or `image-generator` subagents are needed. Full contract: `reference/agy-consultant.md`.

## Dispatch example

```bash
AGENTS_DIR="$(aidevops config get paths.agents_dir)"
AGENTS_DIR="${AGENTS_DIR:-"$HOME/.aidevops/agents"}"
HELPER="${AGENTS_DIR/#\~/$HOME}/scripts/headless-runtime-helper.sh"
# Path is determined by 'paths.agents_dir' in config.jsonc

# Code task (default — Build+ implied)
$HELPER run \
  --role worker \
  --session-key "issue-42" \
  --dir ~/Git/myproject \
  --title "Issue #42: Fix auth" \
  --prompt "/full-loop Implement issue #42 -- Fix authentication bug" &
sleep 2

# SEO task
$HELPER run \
  --role worker \
  --session-key "issue-55" \
  --agent SEO \
  --dir ~/Git/myproject \
  --title "Issue #55: SEO audit" \
  --prompt "/full-loop Implement issue #55 -- Run SEO audit on landing pages" &
sleep 2

# Content task
$HELPER run \
  --role worker \
  --session-key "issue-60" \
  --agent Content \
  --dir ~/Git/myproject \
  --title "Issue #60: Blog post" \
  --prompt "/full-loop Implement issue #60 -- Write launch announcement blog post" &
sleep 2
```
