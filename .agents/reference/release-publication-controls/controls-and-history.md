<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Release Publication Controls

This reference is the impact matrix and rollout boundary for repository release
settings. Code hardening and live-setting mutation are separate checkpoints.
Changing repository, environment, npm, or tag-policy settings requires explicit
maintainer operation approval after this matrix has been reviewed.

## Chapters

| Chapter | Content |
|---------|---------|
| [Code-enforced provenance](code-enforced-provenance.md) | Signed-tag provenance, aggregation, and intervening-main recovery. |
| [Post-publication supersession](post-publication-supersession.md) | Supersession handling after a release is published. |
| [Actions permissions matrix](actions-permissions-matrix.md) | Actions default-permission impact matrix. |
| [Live rollout checkpoint](live-rollout-checkpoint.md) | Pre-mutation state and rollback matrix, activated and unattended successor states, and mutation order. |
