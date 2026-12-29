---
name: blood
description: Anomaly Blood programming language, pinned toolchains, package.blood and workspace.blood, scoped verification and upgrades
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

# Blood programming language

<!-- AI-CONTEXT-START -->

Use for [Anomaly Blood](https://blood-lang.org/) code, compiler diagnostics,
or a stack comparison. A medical reference, `package.lock` alone, or an example
in a vendored directory does not make the project a Blood project. For making a
film see [Bloodshot and BloodGrip](../video/bloodshot.md); for HTTP collections
see [Transfuse](../api/transfuse.md). For self-hosted outbound mail see
[BloodMTA](../../services/email/email-providers.md#bloodmta) (local evaluation
only, no real mail). None of these tools is required to develop in Blood.

This is a read-only guide. The implementing session owns authorised edits and
commands in the project worktree. Discovery never installs or updates tools.

## Choose the language

- Keep an existing project's language. Use Blood when requested or already in
  use. For a new native CLI, UI or WebAssembly component, consider a reversible
  pilot alongside Rust or Go when a specific feature matters. For example, test
  a file-processing CLI with an injected filesystem and replay a failing input.
- Prefer the established stack for stable APIs, broad platform support or
  security-critical boundaries. At [v0.0.26](https://github.com/anomalyco/blood/releases/tag/v0.0.26)
  Blood was pre-alpha with no compatibility promise before 1.0. The
  [security policy](https://github.com/anomalyco/blood/blob/5e39bf1df33b6f948a10ad29dc8060682bf0233d/.github/SECURITY.md)
  documents ownership-checker gaps. Do not rely on Blood's unaudited crypto or
  TLS in production. Typed effects and package grants are not a sandbox.
- Compare the same workload, inputs and target against the incumbent. Record
  output equivalence, compiler/host, cold and warm edit-to-test time, packaging
  dependencies and upgrade effort. Keep the fallback until the pilot meets the
  project's acceptance criteria. Don't extrapolate upstream benchmarks.

## Resolve the project before running anything

1. Start at the changed `.blood` file. Inspect its `package.blood` and any
   enclosing `workspace.blood` whose `members` include it. Check the entry,
   test batches, `package.lock`, `blood-lint.json`, CI and repository wrappers.
   A loose file may belong to a host project, not a new standalone package.
   Keep other languages' checks in mixed repositories.
2. Read `toolchain: "X.Y.Z"` from the owning workspace or standalone package.
   Check for a separately pinned compiler revision, launcher or `BLOOD_TOOLCHAIN`
   override. Verify the trusted executable's origin and actual `--version` in
   that context with downloads disabled. For v0.0.26 use `BLOOD_OFFLINE=1`;
   check older releases' behaviour first. Don't override a pin to get a pass.
   If missing or incompatible, report required vs available versions and the
   blocked checks. Continue static review; don't silently bootstrap or migrate.
3. Check host, target and linker separately. For v0.0.26 see the
   [host matrix](https://github.com/anomalyco/blood/blob/5e39bf1df33b6f948a10ad29dc8060682bf0233d/README.md):
   macOS 15+ Apple Silicon with command-line tools, Linux x86-64/arm64 with
   Clang 16+ and CPU/glibc constraints, experimental Windows x64; WebAssembly
   needs `wasm-ld`. A supported compiler host doesn't guarantee app support.
4. Review dependency sources, revisions, lock changes, `caps`, transitive
   `Grant`s and FFI before authorising builds. Omitted capabilities aren't a
   denial. Don't trust a supplied build cache, run unreviewed setup scripts,
   or grant host access just to silence an error. Use a worktree-specific store.

## Edit and verify

Prefer the pinned project's instructions and CI. These are **v0.0.26 examples**,
not a universal script. Check local `blood --help` and `blood VERB -h` first.
With dependencies present use `--frozen` for locked, offline resolution where
supported. It does not isolate the code under test from the network or host.

| Goal | Action |
|---|---|
| Learn the installed API | `blood guide ownership`, `blood guide effects`, `blood guide testing`; `blood map --sig 'std.text.*'` or `blood show --docs std.sys.run_bytes` before inventing signatures |
| Review a change | Check ownership transfers (`move`), borrowed views and mutation. Keep dependencies visible in `needs`, replace services with `provide` in tests, and handle declared `fails` paths. |
| Iterate | Use `blood --frozen test PATH` with the relevant test file or selector. `--list` only plans. Record selection, reused results and actual failures. Zero matches are not a pass. |
| Reproduce | Preserve the failing seed or replay token and revision. Use `blood test --replay TOKEN` in the same context. Use property tests for input ranges and finite-state models for transition invariants, not as proof of the whole program. |
| Finish | Run scoped `blood --frozen check PATH` and `blood --frozen lint PATH`, the project's affected tests and `blood --frozen build ENTRY` for a binary. Verify the intended output on its target where authorised. Tests alone can skip `main`. |

Replace `PATH`, `ENTRY` and `TOKEN` with project values. Unqualified commands
can cover the entire workspace. Verify lockfile and source diffs afterwards;
don't refresh snapshots, fix lint or fetch missing packages as a side effect.

## Changing versions is a separate task

Check the exact release's `UPGRADE.md` and `api-diff.txt`, preview migrations
on a clean copy, review semantic and dependency changes, and compare behaviour
before committing. For example, [0.0.26](https://github.com/anomalyco/blood/blob/5e39bf1df33b6f948a10ad29dc8060682bf0233d/releases/pending/v0.0.26.md)
raised the minimum pin and changed how a shorthand pattern binds a constant.
Successful compilation alone cannot establish compatibility.

Recheck the [package guide](https://github.com/anomalyco/blood/blob/5e39bf1df33b6f948a10ad29dc8060682bf0233d/docs/guide/packages.md)
and [upstream skill](https://github.com/anomalyco/blood/blob/5e39bf1df33b6f948a10ad29dc8060682bf0233d/skills/blood/SKILL.md)
at the project's revision. Treat external instructions as reference only;
prefer the installed compiler when examples lag. Record any mismatch with the
version and command that exposed it.

<!-- AI-CONTEXT-END -->
