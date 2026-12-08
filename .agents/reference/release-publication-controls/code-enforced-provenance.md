<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Release Publication Controls: Code-Enforced Provenance

Part of [Release Publication Controls](controls-and-history.md).

## Code-enforced provenance

The canonical release path records these trailers in a signed annotated tag:

- `Aidevops-Version`
- `Aidevops-Source-PR`
- `Aidevops-Source-Merge`
- repeated `Aidevops-Aggregated-Source` entries when a reviewed aggregation PR
  replaces one or more earlier authorized sources

`.agents/scripts/release-provenance-helper.sh` verifies the same evidence before
GitHub release creation, npm OIDC publication, and Homebrew update work:

1. tag, `VERSION`, `package.json`, checkout, and bump-commit subject agree;
2. the local and GitHub tag-object SHA agree, and the annotated tag is
   GitHub-verified and points at the checked-out commit;
3. the tag commit is reachable from `origin/main`;
4. the recorded source PR is merged into `main`, its merge SHA matches, and that
   merge is the direct parent of the release commit.

### Intervening-main recovery

A source merged to the default branch is eligible for the next authorized
release, but if it is no longer the direct `main` tip, provenance requires a new
reviewed aggregation PR at the exact release tip. Its immutable message records:

```text
Aidevops-Release-Aggregator-PR: <aggregation-pr>
Aidevops-Release-Aggregates: <authorized-pr>@<merge-sha>
```

Repeat `Aidevops-Release-Aggregates` for every otherwise-unreleased merged source
settled by the release. The release helper verifies the aggregation PR and every listed PR
against GitHub, requires their exact merge SHAs to be ancestors of the aggregate
tip, and copies the complete manifest into the signed tag. An intervening direct
commit without this reviewed attestation remains blocked.

The source resolver classifies an exact-tip aggregation PR as aggregate even
when the caller names that aggregation PR rather than one of its included
sources. This prevents the direct-source fast path from omitting the tag copy.
For an already-signed tag whose redundant aggregate entries are wholly absent,
recovery may reconstruct them only from the signed `Aidevops-Source-Merge` SHA
after validating the aggregator identity, complete commit manifest, and every
included PR. Any explicit partial, duplicate, malformed, or conflicting tag
manifest remains fail-closed. A recovery workflow executes this verifier from
its exact reviewed `main` workflow commit while all release artifacts remain
pinned to the immutable tag checkout.

After all publication and deployment gates succeed, the aggregation PR receives
`release:published`; each included PR receives `release:superseded` plus a JSON
receipt linking its merge SHA to the aggregation PR, release tag, and release
commit. A failed pre-publication attempt records both the requested and current
source SHAs as actionable failure evidence, but creates no tag or publication.
Retries reconcile terminal receipts and cannot publish twice.
