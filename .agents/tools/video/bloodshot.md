---
name: bloodshot
description: Bloodshot code-driven film production and BloodGrip camera motion in a compatible Bloodshot source checkout
mode: subagent
tools:
  read: true
  grep: true
  glob: false
  write: false
  edit: false
  bash: false
  webfetch: false
  task: false
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# Bloodshot and BloodGrip

<!-- AI-CONTEXT-START -->

Use [Bloodshot](https://github.com/anomalyco/bloodshot) for an existing film,
an explicit request, or a code-driven shot needing procedural geometry, camera,
simulation and compositing on one timeline. Keep an existing Blender scene or
Remotion template in its own engine unless a switch is justified. Follow
[creative production](../../workflows/creative-production.md) and the
[motion design render contract](motion-design.md). This is guidance, not an
installed renderer or permission to use a render farm.

## Pick the right entry point

1. Distinguish the standalone `bloodshot` CLI from a source checkout's
   `scripts/bloodshot` wrapper. Inspect the local version, help, existing film
   and project instructions. Don't assume identical commands or run setup on
   discovery. Check the target backend, fonts, media libraries and export codec.
2. For custom source, follow [Blood toolchain checks](../runtime/blood.md).
   The [reviewed workspace](https://github.com/anomalyco/bloodshot/blob/699bb48f72e8bff6df591ef8f80a5e5dbb9c4084/workspace.blood)
   pins 0.0.23; also check `scripts/BLOOD_SHA` and the project's UI snapshot.
   Use the local project pin, not whatever `blood` resolves to globally.
3. In the authorised project copy, build the **selected film** with its
   wrapper. For example, the [source workflow](https://github.com/anomalyco/bloodshot/blob/699bb48f72e8bff6df591ef8f80a5e5dbb9c4084/README.md)
   uses `./scripts/bloodshot build celadon`, then the built film's
   `--still OUTPUT --at f57`. Substitute the actual film, a valid frame and
   a fresh output path. Check representative frames and motion before a full
   render. Report missing prerequisites rather than switching engines silently.

## BloodGrip camera work

[BloodGrip](https://github.com/IchoTolotos/bloodgrip/blob/8cb4d2a13c1831cd258a53f34178ef218a4eb5ec/README.md)
is a camera library, not a standalone CLI or a dependency of all films. Its
reviewed workflow expects a compatible Bloodshot **source checkout**. Verify
both revisions and the existing integration path. If absent, explain the
dependency; don't clone into the user's checkout during discovery.

- Choose a support and lens for the intended weight, then set position, aim,
  focus and timing. Build the take once with `shot.take`; sample it by film
  time, including shutter samples. Rebuild affected films after library changes.
- Read the take report. Inspect flagged timecodes, acceleration, focus changes
  and continuity across cuts in a short moving preview. A still or clean report
  cannot establish that motion looks right.
- Before delivery, compare the same frame sampled out of order on the selected
  backend, inspect the rendered range and verify duration, frame rate, colour
  and intended audio. Retain source, assets, revision pins and render settings.

<!-- AI-CONTEXT-END -->
