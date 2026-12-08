<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Release Publication Controls: Post-Publication Supersession

Part of [Release Publication Controls](controls-and-history.md).

### Post-publication supersession

A different recovery path applies when an older signed tag already published all
three package channels, exact-tag postflight dispatch was its sole failed step,
and a later independently authorized release has since become terminal. The old
tag cannot use normal recovery because GitHub, npm, and Homebrew now converge on
the newer version, and deploying its checkout would downgrade the runtime.

`aidevops release reconcile <older-source-pr>` may mark that receipt
`release:superseded` without publication or deployment only when it verifies:

1. the older tag's immutable source provenance and correlated workflow job;
2. successful GitHub release, npm, and Homebrew verification steps followed by
   one failed `Queue exact-tag postflight` step and no other failed step;
3. a strictly descendant latest signed tag with a terminal-success publication
   run and exact current channel convergence; and
4. a local `release:published` receipt for the latest tag's source PR.

The resulting `.successor.json` receipt records both source PRs, merge SHAs,
tags, release commits, and workflow run IDs with evidence type
`post-publication-supersession`. It is distinct from reviewed aggregation: the
newer tag does not retroactively claim an `Aidevops-Aggregated-Source` trailer.
Missing, duplicated, renamed, malformed, nonterminal, or conflicting evidence
fails closed and leaves the older receipt unchanged. `status` remains read-only,
and this path never dispatches publication or runs `post-release` from the stale
checkout.

The aggregation PR must expose a durable review record before merge. Create it
as a draft from an initial documentation commit, then add the allocated PR
number and every authorized `PR@MERGE_SHA` source in a follow-up commit without
rewriting the published branch. No earlier branch commit may contain a
recognized aggregation trailer. Only the final commit carries one contiguous
trailer block so the repository's squash message and
`git interpret-trailers --parse` expose exactly one aggregator identity and one
entry per source. After merge, verify the parsed squash message and run the
source resolver against the exact `origin/main` tip before publication.

If `main` advances while that PR is in review or CI, do not rewrite its branch
or reuse its allocated identity. Run `aidevops release refresh-aggregate
<stale-aggregation-pr>`. The release-lane compare-and-swap transaction converges
retries on one draft successor at the new exact tip, allocates that PR number
before writing its sole trailer commit, and leaves review and merge explicit.
Another `main` advance repeats this successor transition rather than weakening
the exact-tip fence.

PR #28725 demonstrated the fail-closed duplicate-trailer case: its squash
message retained an earlier separated trailer block plus the final contiguous
block. No release was attempted from that ambiguous manifest; a new reviewed
single-block aggregation supersedes it. PR #28727 then demonstrated the
terminal-receipt guard then in force: publication was rejected because its
manifest included PR #28720, which already recorded `release:not-requested`.
That receipt is now defined as "no immediate publication" rather than permanent
exclusion, so a later explicitly authorized release may transition it before
publication. Published and superseded receipts remain immutable. PR #28729
records the historical recovery under the former rule.

Aggregation PR #28736 reviews authorized PR #28735 at
`023ae92964f6add94517d99a4091e6b1a20c9445` through the same path because the
deterministic t18179 completion commit advanced `main` before its security
release was published.

Aggregation PR #28799 reviews authorized PR #28798 at
`bb9a332e2b03167e4ff6dad575d10db3bf986d9c` through the same path because the
deterministic simplification-state registry commit advanced `main` before its
worker-runtime release was published.

Aggregation PR #28843 reviews authorized release checkpoint PR #28841 at
`0c4744706c2beea41e3c56170f2e0b66746c8813` because the deterministic
simplification-state registry commit advanced `main` before publication.

Aggregation PR #28875 reviews authorized PR #28871 at
`4b1ef7ef1d0e5fdd27b4961b47e278063c47ae55` because deterministic task-state
updates and PR #28870 advanced `main` before publication.

Aggregation PR #28879 reviews authorized PR #28871 at
`4b1ef7ef1d0e5fdd27b4961b47e278063c47ae55` and prior aggregation PR #28875 at
`a039ed430bc97bd0327ddfc1d0d2a1b4f790277d` because PR #28876 advanced `main`
before publication.

Aggregation PR #28916 reviews authorized PR #28914 at
`d522f4df38fc17dddc1cc1feed72e7dfa9279088` because the deterministic t18185
completion commit advanced `main` before publication.

Release `v3.32.198` exposed the exact-tip classification gap when publication
named aggregation PR #28916: the signed tag bound its reviewed merge SHA but
omitted the redundant `Aidevops-Aggregated-Source` copy. Publication correctly
failed before side effects. Issue #28917 records the no-retag recovery and the
resolver regression coverage.

Aggregation PR #28987 reviews authorized maintainer-gating PR #28983 at
`e5f19918e375f13a6deaab916d53538c8641872f` because PR #28986 and deterministic
quality and simplification-state updates advanced `main` before publication.

Aggregation PR #29014 reviews authorized OpenCode version-control PR #29010 at
`4745adde8faa4a92aa4e27763c52e2c1a02a5e76` because PR #29013 advanced `main`
before publication.

Aggregation PR #29026 reviews corrective OpenCode unified-generator PR #29023
at `623e6aeedd77dbf4b1b69b6f411ae71ceb66515d` because the simplification-state
update advanced `main` before publication.

Aggregation PR #29031 re-reviews authorized aggregation PR #29026 at
`351c820f5db214ddf7a069d57f3db9b74e2b6321` because PR #28910 advanced `main`
before publication.

Aggregation PR #29039 re-reviews authorized aggregation PR #29031 at
`c77eaecf9f8b20139a2d5164c49bdd7d75f928b6` because
PRs #29029, #29037, and #29038 advanced `main` before publication.

Aggregation PR #29037 reviews authorized Pulse triage PR #29033 at
`fb4feba9216c643d7a61838877eedeb99bcef6e1` because PRs #29032 and #29029
advanced `main` before publication.

Aggregation PR #29042 re-reviews authorized Pulse triage PR #29033 at
`fb4feba9216c643d7a61838877eedeb99bcef6e1` and prior aggregation PR #29037 at
`11f3a9fa04af659b69b94cd19b86b642bf8303f7` because PR #29038 advanced `main`
before publication.

Aggregation PR #29045 reviews corrective OpenCode aggregation
PR #29039 at `dd22bd011b2ff0970ff240ab832b1147370320ff` and Pulse aggregation
PR #29042 at `998eeef0885e7db14ff753992d1f2cfe208de481`, so one exact tip preserves
those authorized release chains.

Aggregation PR #29044 reviews authorized profile README PR #29038 at
`dfb6bc4a5b76af8697a299b3a17fc74b7c7fecdb` because aggregation PR #29042
advanced `main` before publication.

Aggregation PR #29052 re-reviews authorized Pulse triage PR #29033 at
`fb4feba9216c643d7a61838877eedeb99bcef6e1` and prior aggregation PR #29037 at
`11f3a9fa04af659b69b94cd19b86b642bf8303f7` because release `v3.32.201`
terminalized PR #29042 without recursively terminalizing those sources, then
the release and simplification-state commits advanced `main`.

Aggregation PR #29075 re-reviews the same unresolved PR #29033 and PR #29037
sources because subsequent merges through PR #29071 advanced `main` before
publication from PR #29052 could complete. Its exact branch base is
`9ee52e20b8c5ffecd4672f8784e78993acb7f70f`.

Aggregation PR #29082 reviews authorized Luna standard-routing PR #29072 at
`d222f326dbdfb705352087e6695ce8bda0d4d0a0` because subsequent merges advanced
`main` before its explicitly authorized patch release could begin.

Aggregation PR #29122 reviews authorized workload-tier policy PR #29113 at
`c9ed6bcc591cf98659e44457123d72cdcbf68ff3`. Protected-main recovery PR #29116
advanced `main` before its explicitly authorized patch release completed. Its
exact branch base is `228488086321849fa623c4d2384b79ffa884efb8`.

Aggregation PR #29130 reviews authorized Cloudron monitoring PR #29117 at
`d23478352070461bc3d1208ba74cc0f80c659dca` because release `v3.32.208`
recovery and PR #29127 advanced `main` before publication. Its exact branch
base is `a144e469da47bad93cd3ebfec8cda0a18429c73d`.

Aggregation PR #29148 reviews authorized Qlty postflight PR #29127 at
`c8d6491cdf52e4ab1b8162ee793958bf7c2dfde9` because releases `v3.32.208` and
`v3.32.209`, plus subsequent merges, advanced `main` before its explicitly
authorized patch release completed. Its exact branch base is
`af4dc8979fde7864fd0d7ffc898f47629dd3241e`.

Aggregation PR #29159 reviews authorized GH audit PR #29152 at
`817e68674104c07951932c9cc914763f31f56b94` because protected release PR #29155
advanced `main` after the source merged, while immutable `v3.32.210` predates
that source. Its exact branch base is
`71ad1b62a0da67f161a9a41992d4d4a5958b5e2c`.

Aggregation PR #29164 re-reviews authorized GH audit PR #29152 at
`817e68674104c07951932c9cc914763f31f56b94` and prior aggregation PR #29159 at
`29714078dee12f926f9a52c9eeb51a63549373e3` because subsequent maintained
merges advanced `main` before publication. Its exact branch base is
`becf4e373d9c8a1eb509af6f90c3a0bb481c6225`.

Aggregation PR #29169 re-reviews authorized workflow diagnostics PR #29161 at
`671ed712079913857b3c5213cf4ff97ed56c4287`; it also covers authorized GH audit
PR #29152 at `817e68674104c07951932c9cc914763f31f56b94`, prior aggregation PR #29159 at
`29714078dee12f926f9a52c9eeb51a63549373e3`, and prior aggregation PR #29164 at
`80d0a1cee4caf0e01514e2278d0ac3665e3c41af`. Immutable `v3.32.211` predates
both authorized sources. The exact branch base is
`80d0a1cee4caf0e01514e2278d0ac3665e3c41af`.

Aggregation PR #29177 re-reviews authorized workflow diagnostics PR #29161 at
`671ed712079913857b3c5213cf4ff97ed56c4287` and unresolved combined aggregation
PR #29169 at `f87af46e46501b5e03f9e015c4b790fae2477a22` for a fresh exact-tip review.
Immutable `v3.32.212` settled aggregation PR #29164 and its GH audit chain;
postflight quota fix PR #29174 then advanced `main` with terminal
`release:not-requested` evidence. The exact branch base is
`dacff2107e272a059bfbba693ab5594742c55f5e`.

Aggregation PR #29509 records authorized Buzz ACP compatibility
PR #29503 at `178b684f70f2fd9a60d4ecf41d777a545023736b`. Subsequent terminal
completion metadata advanced `main` before the explicitly authorized release could publish.
The exact branch base is `89c4f74e440ef6492c5f0add22d085135272edb2`.

Aggregation PR #29545 reviews authorized Buzz ACP drift-reconciliation
PR #29538 at `d83c027410983cf83d5f9afb5d85975b69f6e3ec`. Subsequent maintained
merges advanced `main` after the source received terminal `release:not-requested`
evidence and before the user explicitly authorized publication. The exact branch
base is `c945b97c7ac10016ad08da035b71d12bd0a391f9`.

Aggregation PR #29549 re-reviews authorized PR #29538 at
`d83c027410983cf83d5f9afb5d85975b69f6e3ec` and aggregation PR #29545 at
`9d82088812adfb1793b18746e484216b676a5887` because the latter's required
provenance lines were separated into distinct Git trailer paragraphs. Subsequent
maintained merges advanced `main`; the exact branch base is
`e0c71469e63192a699a3c90b464aa8999d257733`.

Aggregation PR #29553 reviews authorized provider-neutral team-interface
mission PR #29547 at `daeded75e5d39ce5d7c0af956b1260bd88874770`.
Concurrent signed `v3.32.224` publication and protected release PR #29550
advanced `main` after the source merged. The exact branch base is
`609c76d7411d8a3e64ef32cd132fca35898e6c1c`.

Aggregation PR #29559 reviews authorized Buzz Desktop 0.5.5 ACP compatibility
PR #29557 at `8f3b23eb37e632eb29ccdbf63d858e489a453580`. The source already recorded
terminal `release:not-requested` evidence before the user explicitly authorized
publication. The exact branch base is
`8f3b23eb37e632eb29ccdbf63d858e489a453580`.

The subsequent Buzz Desktop 0.5.5 publication checkpoint records the user's
explicit patch-release authorization on the reviewed current `main` ancestry.
It intentionally carries no aggregation trailers because terminal release
receipts are irreversible publication boundaries. The exact branch base is
`7ab73e1de613615587e43f77188d127d699d480b`.

- Aggregation PR #29626 reviews authorized PR #29620 at `72cca1de82cf9fd8a9e7b775f3b8dfdca8d74eca`; its exact base is `6a894fa5f7a5e8ee9c919b28ce4392afb0a7f29d`.
- Aggregation PR #29629 re-reviews PRs #29620 and #29626 at `8fbcfb54a6e9e4897b44f3b79cc958065e8c385f`, the exact branch base.
- Aggregation PR #29632 re-reviews PRs #29620, #29626, and #29629 at exact base
  `4365863f8b7e0cabe30a62c39b92fba92e667408`; its signature footer prevented trailer parsing.
- Aggregation PR #29745 re-reviews authorized dependency hardening PR #29721 at
  `d53b458a6ee82e3dccd922c3791b9f9f088efa8f`; its exact base is `ab6e6c01e4a957301359a9a7f05a268bb39ff118`.
- Aggregation PR #29842 reviews authorized Buzz deployed dependency repair PR
  #29839 at `81dd8d4639849695028987c3265ccd328b5842e1`; its exact base is
  `d72e6f4054aa62ebe76e7bac38b7b169d055974c` after PR #29840 advanced `main`.
- Aggregation PR #29867 reviews authorized OpenCode session metadata PR #29862
  at `31bd4c803423a14b7fb05713cb96c8fe7437dae5` and Tabby dry-run PR #29863 at
  `a716c1b61a139f89d964a00e0ad9a37737a3a7d7`; exact base is `ae4179a6e6bfbb4051f2434570cc36a26e9946b9`.
- Aggregation PR #30195 reviews authorized PR #30188 at `21df5823366d2672c7c1a11f625828b3077e78b3` and PR #30191 at `5529ec3b8274a36c958add1cb421d82c7c755de0`; exact base is `5529ec3b8274a36c958add1cb421d82c7c755de0`. Aggregation PR #30207 reviews otherwise-unreleased PRs #30169, #30188, #30191, #30194, #30195, #30196, #30198, #30199, #30200, and #30203 after v3.32.257; exact base is `84abb3ab5e891e32ed8d254e3c9a6b4dd7452460`. Aggregation PR #30238 reviews authorized direct-release receipt fix PR #30231 at `2aecfdaa97421dcb24c3bc2edeac8f5b42a9ed3d` and cross-repository summary isolation PR #30234 at `0d746c92a346e626d88c9340f9e7fe6ced857e17`; exact base is `0d746c92a346e626d88c9340f9e7fe6ced857e17`.

- Aggregation PR #31963 reviews authorized sandbox lifecycle PR #31958 at `3be82399f6fb3e7a06899acefb43ac1bd0cd4a29` and release-preflight repair PR #31960 at `e66fb1aeb41c5b765e7597dac4fb45563224bfaf`; its exact branch base is `e66fb1aeb41c5b765e7597dac4fb45563224bfaf`.
Manual arbitrary-version package publication is intentionally unsupported. A
recovery operation must use an existing tag that passes the same verifier.
