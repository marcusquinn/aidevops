#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-shared-phase-filing.sh — t2740 regression guard.
# shellcheck disable=SC2016  # test fixtures intentionally contain literal CLI syntax
#
# Tests the sequential phase auto-filing logic in shared-phase-filing.sh.
# Covers:
#   1. _parse_phases_section: correct extraction of phase lines
#   2. Feature flag guard: no-op when AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=0
#   3. Phase marker filtering: only [auto-fire:on-prior-merge] phases are filed
#   4. Dedup: phases with existing child refs are skipped
#   5. Parent discovery from child body references
#
# Strategy:
#   Source the module directly and stub gh/gh_create_issue to avoid real API
#   calls. Test pure parsing functions directly and the auto_file_next_phase
#   entry point with mocked dependencies.

set -uo pipefail

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_BLUE=$'\033[0;34m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_BLUE="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  %sPASS%s %s\n' "$TEST_GREEN" "$TEST_NC" "$1"
	return 0
}

fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  %sFAIL%s %s\n' "$TEST_RED" "$TEST_NC" "$1"
	if [[ -n "${2:-}" ]]; then
		printf '       %s\n' "$2"
	fi
	return 0
}

# =============================================================================
# Sandbox setup
# =============================================================================
TMP=$(mktemp -d -t t2740.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

LOGFILE="${TMP}/test.log"
export LOGFILE

# Source the module under test
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Prevent the include guard from blocking re-source in test
unset _SHARED_PHASE_FILING_LOADED

# Source with feature flag OFF by default
export AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=0
source "${SCRIPT_DIR}/shared-phase-filing.sh"

# =============================================================================
# Test 1: _parse_phases_section — basic parsing
# =============================================================================
printf '%s--- Test 1: _parse_phases_section basic parsing ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_1='## Task

Some task description.

## Phases

- Phase 1 - Remove auto-dispatch label plumbing [auto-fire:on-prior-merge] #20415
- Phase 2 - Update dispatch dedup logic [auto-fire:on-prior-merge]
- Phase 3 - Architecture review [requires-decision]
- Phase 4 - Clean up gate logic [auto-fire:on-prior-merge] #20500

## Acceptance

- Some criteria'

phases_output=$(_parse_phases_section "$PARENT_BODY_1")
phase_count=$(printf '%s\n' "$phases_output" | grep -c '^[0-9]')

if [[ "$phase_count" -eq 4 ]]; then
	pass "Parsed 4 phases from body"
else
	fail "Expected 4 phases, got ${phase_count}" "Output: ${phases_output}"
fi

# Check Phase 1 fields
p1_line=$(printf '%s\n' "$phases_output" | head -1)
p1_num=$(printf '%s' "$p1_line" | cut -f1)
p1_marker=$(printf '%s' "$p1_line" | cut -f3)
p1_child=$(printf '%s' "$p1_line" | cut -f4)

if [[ "$p1_num" == "1" ]]; then
	pass "Phase 1 number is 1"
else
	fail "Phase 1 number expected 1, got '${p1_num}'"
fi

if [[ "$p1_marker" == "auto-fire" ]]; then
	pass "Phase 1 marker is auto-fire"
else
	fail "Phase 1 marker expected auto-fire, got '${p1_marker}'"
fi

if [[ "$p1_child" == "20415" ]]; then
	pass "Phase 1 child is 20415"
else
	fail "Phase 1 child expected 20415, got '${p1_child}'"
fi

# Check Phase 2 (no child)
p2_line=$(printf '%s\n' "$phases_output" | sed -n '2p')
p2_marker=$(printf '%s' "$p2_line" | cut -f3)
p2_child=$(printf '%s' "$p2_line" | cut -f4)

if [[ "$p2_marker" == "auto-fire" ]]; then
	pass "Phase 2 marker is auto-fire"
else
	fail "Phase 2 marker expected auto-fire, got '${p2_marker}'"
fi

if [[ -z "$p2_child" ]]; then
	pass "Phase 2 has no child ref"
else
	fail "Phase 2 child expected empty, got '${p2_child}'"
fi

# Check Phase 3 (requires-decision)
p3_line=$(printf '%s\n' "$phases_output" | sed -n '3p')
p3_marker=$(printf '%s' "$p3_line" | cut -f3)

if [[ "$p3_marker" == "requires-decision" ]]; then
	pass "Phase 3 marker is requires-decision"
else
	fail "Phase 3 marker expected requires-decision, got '${p3_marker}'"
fi

# =============================================================================
# Test 2: _parse_phases_section — empty body
# =============================================================================
printf '%s--- Test 2: _parse_phases_section empty body ---%s\n' "$TEST_BLUE" "$TEST_NC"

empty_output=$(_parse_phases_section "")
if [[ -z "$empty_output" ]]; then
	pass "Empty body returns empty output"
else
	fail "Expected empty output for empty body, got '${empty_output}'"
fi

# =============================================================================
# Test 3: _parse_phases_section — no Phases section
# =============================================================================
printf '%s--- Test 3: _parse_phases_section no Phases section ---%s\n' "$TEST_BLUE" "$TEST_NC"

no_phases_body='## Task

Description here.

## How

Steps here.'

no_phases_output=$(_parse_phases_section "$no_phases_body")
if [[ -z "$no_phases_output" ]]; then
	pass "No ## Phases section returns empty output"
else
	fail "Expected empty output when no ## Phases, got '${no_phases_output}'"
fi

# =============================================================================
# Test 4: _parse_phases_section — colon separator
# =============================================================================
printf '%s--- Test 4: _parse_phases_section colon separator ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_COLON='## Phases

- Phase 1: Remove old plumbing [auto-fire:on-prior-merge]
- Phase 2: Update logic [auto-fire:on-prior-merge]'

colon_output=$(_parse_phases_section "$PARENT_BODY_COLON")
colon_count=$(printf '%s\n' "$colon_output" | grep -c '^[0-9]')

if [[ "$colon_count" -eq 2 ]]; then
	pass "Parsed 2 phases with colon separator"
else
	fail "Expected 2 phases with colon separator, got ${colon_count}"
fi

# =============================================================================
# Test 5: Feature flag guard — auto_file_next_phase is no-op when flag=0
# =============================================================================
printf '%s--- Test 5: Feature flag guard ---%s\n' "$TEST_BLUE" "$TEST_NC"

export AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=0
auto_file_next_phase "123" "owner/repo"
log_content=""
[[ -f "$LOGFILE" ]] && log_content=$(cat "$LOGFILE")
if ! grep -q "Checking child" <<<"$log_content"; then
	pass "Feature flag off: no-op (no checking log)"
else
	fail "Feature flag off: should not have attempted checking"
fi

# =============================================================================
# Test 6: _build_phase_child_body — worker-ready body
# =============================================================================
printf '%s--- Test 6: _build_phase_child_body worker-ready body ---%s\n' "$TEST_BLUE" "$TEST_NC"

child_body=$(_build_phase_child_body "100" "Parent Title" "2" "Update dispatch" "owner/repo")

# Check for required heading signals (t2417: need 5+)
heading_count=0
grep -q '^## What' <<<"$child_body" && heading_count=$((heading_count + 1))
grep -q '^## Why' <<<"$child_body" && heading_count=$((heading_count + 1))
grep -q '^## How' <<<"$child_body" && heading_count=$((heading_count + 1))
grep -q '^## Acceptance' <<<"$child_body" && heading_count=$((heading_count + 1))
grep -q '^## Session Origin' <<<"$child_body" && heading_count=$((heading_count + 1))

if [[ "$heading_count" -ge 5 ]]; then
	pass "Phase child body has ${heading_count} heading signals (>=5 required)"
else
	fail "Phase child body has only ${heading_count} heading signals, need >=5"
fi

# Check for parent reference
if grep -q 'Ref #100' <<<"$child_body"; then
	pass "Phase child body contains 'Ref #100' parent reference"
else
	fail "Phase child body missing 'Ref #100' parent reference"
fi

# Check for generator marker
if grep -q 'aidevops:generator=phase-autofile parent=100 phase=2' <<<"$child_body"; then
	pass "Phase child body contains generator marker"
else
	fail "Phase child body missing generator marker"
fi

# =============================================================================
# Test 7: _parse_phases_section — phase with no marker
# =============================================================================
printf '%s--- Test 7: _parse_phases_section no marker ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_NO_MARKER='## Phases

- Phase 1 - Some work
- Phase 2 - Other work [auto-fire:on-prior-merge]'

no_marker_output=$(_parse_phases_section "$PARENT_BODY_NO_MARKER")
p1_no_marker=$(printf '%s\n' "$no_marker_output" | head -1 | cut -f3)

if [[ "$p1_no_marker" == "none" ]]; then
	pass "Phase with no marker gets 'none'"
else
	fail "Phase with no marker expected 'none', got '${p1_no_marker}'"
fi

# =============================================================================
# Test 8: _parse_phases_section — bold-heading form basic detection (t2788)
# =============================================================================
printf '%s--- Test 8: bold-heading form basic detection ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_BOLD='## Phases

**Phase 1 — Remove auto-dispatch label plumbing**
**Phase 2 — Update dispatch dedup logic**
**Phase 3 — Architecture review**

## Acceptance

- Some criteria'

bold_output=$(_parse_phases_section "$PARENT_BODY_BOLD")
bold_count=$(printf '%s\n' "$bold_output" | grep -c '^[0-9]')

if [[ "$bold_count" -eq 3 ]]; then
	pass "Parsed 3 bold-heading phases from body"
else
	fail "Expected 3 bold-heading phases, got ${bold_count}" "Output: ${bold_output}"
fi

b1_line=$(printf '%s\n' "$bold_output" | head -1)
b1_num=$(printf '%s' "$b1_line" | cut -f1)
b1_desc=$(printf '%s' "$b1_line" | cut -f2)
b1_marker=$(printf '%s' "$b1_line" | cut -f3)
b1_child=$(printf '%s' "$b1_line" | cut -f4)

if [[ "$b1_num" == "1" && "$b1_desc" == "Remove auto-dispatch label plumbing" && "$b1_marker" == "none" && -z "$b1_child" ]]; then
	pass "Bold Phase 1: num=1, desc correct, default marker=none, no child ref"
else
	fail "Bold Phase 1 field mismatch" "num='${b1_num}' desc='${b1_desc}' marker='${b1_marker}' child='${b1_child}'"
fi

# =============================================================================
# Test 9: _parse_phases_section — explicit markers on bold form (t2788)
# =============================================================================
printf '%s--- Test 9: bold-heading explicit markers ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_BOLD_EXPLICIT='## Phases

**Phase 1 — Remove plumbing [auto-fire:on-prior-merge]**
**Phase 2 — Update logic [requires-decision]**
**Phase 3 — No marker**'

explicit_output=$(_parse_phases_section "$PARENT_BODY_BOLD_EXPLICIT")
e1_marker=$(printf '%s\n' "$explicit_output" | sed -n '1p' | cut -f3)
e2_marker=$(printf '%s\n' "$explicit_output" | sed -n '2p' | cut -f3)
e3_marker=$(printf '%s\n' "$explicit_output" | sed -n '3p' | cut -f3)
e1_desc=$(printf '%s\n' "$explicit_output" | sed -n '1p' | cut -f2)

if [[ "$e1_marker" == "auto-fire" && "$e2_marker" == "requires-decision" && "$e3_marker" == "none" ]]; then
	pass "Bold explicit markers respected: auto-fire, requires-decision, none"
else
	fail "Bold explicit markers wrong: e1='${e1_marker}' e2='${e2_marker}' e3='${e3_marker}'"
fi

if [[ "$e1_desc" == "Remove plumbing" ]]; then
	pass "Bold Phase 1 description stripped of marker bracket"
else
	fail "Bold Phase 1 description expected 'Remove plumbing', got '${e1_desc}'"
fi

# =============================================================================
# Test 10: _parse_phases_section — <!-- phase-auto-fire:on --> opt-in (t2788)
# =============================================================================
printf '%s--- Test 10: global opt-in comment flips bold phases ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_GLOBAL='<!-- phase-auto-fire:on -->

## Phases

**Phase 1 — First phase**
**Phase 2 — Second phase [requires-decision]**
**Phase 3 — Third phase**'

global_output=$(_parse_phases_section "$PARENT_BODY_GLOBAL")
g1_marker=$(printf '%s\n' "$global_output" | sed -n '1p' | cut -f3)
g2_marker=$(printf '%s\n' "$global_output" | sed -n '2p' | cut -f3)
g3_marker=$(printf '%s\n' "$global_output" | sed -n '3p' | cut -f3)

if [[ "$g1_marker" == "auto-fire" && "$g3_marker" == "auto-fire" ]]; then
	pass "Global opt-in flips unmarked bold phases to auto-fire"
else
	fail "Global opt-in failed: g1='${g1_marker}' g3='${g3_marker}' (expected auto-fire)"
fi

if [[ "$g2_marker" == "requires-decision" ]]; then
	pass "Explicit [requires-decision] still overrides global opt-in"
else
	fail "Explicit marker should override global: got '${g2_marker}'"
fi

# List-form phases are NOT affected by the global opt-in (conservative).
PARENT_BODY_GLOBAL_MIXED='<!-- phase-auto-fire:on -->

## Phases

- Phase 1 - List-form phase
**Phase 2 — Bold-form phase**'

mixed_global=$(_parse_phases_section "$PARENT_BODY_GLOBAL_MIXED")
mg1_marker=$(printf '%s\n' "$mixed_global" | sed -n '1p' | cut -f3)
mg2_marker=$(printf '%s\n' "$mixed_global" | sed -n '2p' | cut -f3)

if [[ "$mg1_marker" == "none" && "$mg2_marker" == "auto-fire" ]]; then
	pass "Global opt-in affects bold only, list form stays conservative"
else
	fail "Global opt-in scope wrong: list='${mg1_marker}' (want none), bold='${mg2_marker}' (want auto-fire)"
fi

# =============================================================================
# Test 11: _parse_phases_section — mixed list and bold forms (t2788)
# =============================================================================
printf '%s--- Test 11: mixed list and bold forms ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_MIXED='## Phases

- Phase 1 - List form [auto-fire:on-prior-merge] #1001
**Phase 2 — Bold form [auto-fire:on-prior-merge]**
- Phase 3 - Second list phase [requires-decision]
**Phase 4 — Final bold phase**'

mixed_output=$(_parse_phases_section "$PARENT_BODY_MIXED")
mixed_count=$(printf '%s\n' "$mixed_output" | grep -c '^[0-9]')

if [[ "$mixed_count" -eq 4 ]]; then
	pass "Parsed 4 phases (2 list + 2 bold) in mixed body"
else
	fail "Expected 4 phases, got ${mixed_count}" "Output: ${mixed_output}"
fi

m1_child=$(printf '%s\n' "$mixed_output" | sed -n '1p' | cut -f4)
m2_marker=$(printf '%s\n' "$mixed_output" | sed -n '2p' | cut -f3)
m3_marker=$(printf '%s\n' "$mixed_output" | sed -n '3p' | cut -f3)
m4_marker=$(printf '%s\n' "$mixed_output" | sed -n '4p' | cut -f3)

if [[ "$m1_child" == "1001" && "$m2_marker" == "auto-fire" && "$m3_marker" == "requires-decision" && "$m4_marker" == "none" ]]; then
	pass "Mixed form: per-phase child refs, markers, and defaults all correct"
else
	fail "Mixed form mismatch: m1_child='${m1_child}' m2='${m2_marker}' m3='${m3_marker}' m4='${m4_marker}'"
fi

# =============================================================================
# Test 12: _parse_phases_section — bold form child ref extraction (t2788)
# =============================================================================
printf '%s--- Test 12: bold form child ref placement ---%s\n' "$TEST_BLUE" "$TEST_NC"

# Child ref outside closing ** — common when phase section is rewritten after
# auto-fill appends the reference.
PARENT_BODY_CHILD_OUTSIDE='## Phases

**Phase 1 — First** #2001
**Phase 2 — Second [auto-fire:on-prior-merge]** #2002'

outside_output=$(_parse_phases_section "$PARENT_BODY_CHILD_OUTSIDE")
o1_child=$(printf '%s\n' "$outside_output" | sed -n '1p' | cut -f4)
o1_desc=$(printf '%s\n' "$outside_output" | sed -n '1p' | cut -f2)
o2_child=$(printf '%s\n' "$outside_output" | sed -n '2p' | cut -f4)
o2_desc=$(printf '%s\n' "$outside_output" | sed -n '2p' | cut -f2)

if [[ "$o1_child" == "2001" && "$o2_child" == "2002" ]]; then
	pass "Bold form child ref outside closing ** extracted"
else
	fail "Bold child ref outside ** wrong: '${o1_child}', '${o2_child}' (expected 2001, 2002)"
fi

if [[ "$o1_desc" == "First" && "$o2_desc" == "Second" ]]; then
	pass "Bold form description clean when child ref is outside closing **"
else
	fail "Bold desc mismatch outside **: '${o1_desc}', '${o2_desc}' (expected 'First', 'Second')"
fi

# Child ref inside closing ** — alternate authoring style.
PARENT_BODY_CHILD_INSIDE='## Phases

**Phase 1 — First #3001**
**Phase 2 — Second [auto-fire:on-prior-merge] #3002**'

inside_output=$(_parse_phases_section "$PARENT_BODY_CHILD_INSIDE")
i1_child=$(printf '%s\n' "$inside_output" | sed -n '1p' | cut -f4)
i1_desc=$(printf '%s\n' "$inside_output" | sed -n '1p' | cut -f2)
i2_child=$(printf '%s\n' "$inside_output" | sed -n '2p' | cut -f4)

if [[ "$i1_child" == "3001" && "$i2_child" == "3002" ]]; then
	pass "Bold form child ref inside closing ** extracted"
else
	fail "Bold child ref inside ** wrong: '${i1_child}', '${i2_child}' (expected 3001, 3002)"
fi

if [[ "$i1_desc" == "First" ]]; then
	pass "Bold form description clean when child ref is inside closing **"
else
	fail "Bold desc mismatch inside **: '${i1_desc}' (expected 'First')"
fi

# =============================================================================
# Test 13: _parse_phases_section — bold form separator variants (t2788)
# =============================================================================
printf '%s--- Test 13: bold form separator variants ---%s\n' "$TEST_BLUE" "$TEST_NC"

# Em-dash, en-dash, hyphen, colon all supported as separators after Phase N.
PARENT_BODY_SEPARATORS='## Phases

**Phase 1 — Em-dash**
**Phase 2 – En-dash**
**Phase 3 - Hyphen**
**Phase 4: Colon**'

sep_output=$(_parse_phases_section "$PARENT_BODY_SEPARATORS")
sep_count=$(printf '%s\n' "$sep_output" | grep -c '^[0-9]')

if [[ "$sep_count" -eq 4 ]]; then
	pass "All 4 separator variants parsed"
else
	fail "Expected 4 separator variants, got ${sep_count}" "Output: ${sep_output}"
fi

s1_desc=$(printf '%s\n' "$sep_output" | sed -n '1p' | cut -f2)
s3_desc=$(printf '%s\n' "$sep_output" | sed -n '3p' | cut -f2)
s4_desc=$(printf '%s\n' "$sep_output" | sed -n '4p' | cut -f2)

if [[ "$s1_desc" == "Em-dash" && "$s3_desc" == "Hyphen" && "$s4_desc" == "Colon" ]]; then
	pass "Bold separator variants strip cleanly"
else
	fail "Separator descriptions wrong: em-dash='${s1_desc}' hyphen='${s3_desc}' colon='${s4_desc}'"
fi

# =============================================================================
# Test 14: _parse_phases_section — no double-emission (t2788)
# =============================================================================
printf '%s--- Test 14: no duplicate rows per line ---%s\n' "$TEST_BLUE" "$TEST_NC"

# Each line must produce at most one output row. Both helpers are called but
# each has an early return when the form doesn't match.
PARENT_BODY_DEDUP='## Phases

- Phase 1 - List form
**Phase 2 — Bold form**'

dedup_output=$(_parse_phases_section "$PARENT_BODY_DEDUP")
dedup_count=$(printf '%s\n' "$dedup_output" | grep -c '^[0-9]')

if [[ "$dedup_count" -eq 2 ]]; then
	pass "No duplicate output rows — each line produces exactly one row"
else
	fail "Expected 2 rows for 2 lines, got ${dedup_count}" "Output: ${dedup_output}"
fi

# =============================================================================
# Test 15: _parse_phases_section — `### Phase N detail` subsections do NOT
#          inflate the declared count (GH#20871)
# =============================================================================
printf '%s--- Test 15: ### Phase N detail subsections do not double-count ---%s\n' "$TEST_BLUE" "$TEST_NC"

# Canonical failure case from GH#20871:
# Parent body declares 3 phases in a `## Phases` list, then includes
# `### Phase N detail` subsections under the same `## Phases` heading
# (terminated by the next `## ` heading, not the next `### ` heading).
# A previous local raw extractor in pulse-issue-reconcile.sh emitted
# every line of the section and counted "Phase N" mentions — yielding
# 6+ for a body that declared 3 phases, blocking auto-close on
# parents whose own auto-close path was supposed to fix this exact pattern.
#
# The structured parser must:
#   1. Emit only the canonically-declared phases (3 rows).
#   2. Ignore `### Phase N detail` subsection headings.
#   3. Ignore prose mentions of "Phase N" inside the section.
PARENT_BODY_GH20871='## Phases

- Phase 1 - Extend parser to accept narrative bold-heading form [auto-fire:on-prior-merge]
- Phase 2 - Add phase-declaration-aware guard [auto-fire:on-prior-merge]
- Phase 3 - Flip default to 1 [auto-fire:on-prior-merge] #20768

### Phase 1 detail

Some prose elaborating Phase 1.

### Phase 2 detail

More prose, mentioning Phase 2 again.

### Phase 3 detail

Final prose, Phase 3.

## Acceptance

- [x] something
'

gh20871_output=$(_parse_phases_section "$PARENT_BODY_GH20871")
gh20871_count=$(printf '%s\n' "$gh20871_output" | grep -c '^[0-9]')

if [[ "$gh20871_count" -eq 3 ]]; then
	pass "Subsection headings do not inflate count: 3 rows for 3 declared phases"
else
	fail "Expected 3 rows (one per canonically-declared phase), got ${gh20871_count}" "Output: ${gh20871_output}"
fi

# Also verify the unfiled extraction (used by _try_close_parent_tracker
# nudge body): rows with empty 4th tab field are unfiled.
gh20871_unfiled=$(printf '%s\n' "$gh20871_output" | awk -F'\t' '$1 ~ /^[0-9]+$/ && $4 == "" { printf "Phase %s\n", $1 }')
gh20871_unfiled_count=$(printf '%s\n' "$gh20871_unfiled" | grep -c '^Phase')

if [[ "$gh20871_unfiled_count" -eq 2 ]]; then
	pass "Unfiled extraction: Phase 1 + Phase 2 unfiled, Phase 3 (with #20768) excluded"
else
	fail "Expected 2 unfiled phases, got ${gh20871_unfiled_count}" "Output: ${gh20871_unfiled}"
fi

# =============================================================================
# Test 16: _parse_phases_section — bullet-wrapped bold phases with CLI pipes
#          parse as phases without treating `new|list|status` as references
#          (GH#22534)
# =============================================================================
printf '%s--- Test 16: bullet bold phases and CLI pipes ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_GH22534='## Phases

- **Phase 1 — directory contract**: define `_projects/<project-id>/` layout.
- **Phase 2 — lifecycle mapping**: model project states.
- **Phase 3 — CLI surface**: design `aidevops project new|list|status|link|archive`.

## Acceptance

- Something'

gh22534_output=$(_parse_phases_section "$PARENT_BODY_GH22534")
gh22534_count=$(printf '%s\n' "$gh22534_output" | grep -c '^[0-9]')
gh22534_p3_desc=$(printf '%s\n' "$gh22534_output" | sed -n '3p' | cut -f2)
gh22534_p3_child=$(printf '%s\n' "$gh22534_output" | sed -n '3p' | cut -f4)

if [[ "$gh22534_count" -eq 3 ]]; then
	pass "Bullet-wrapped bold phases parsed: 3 rows"
else
	fail "Expected 3 bullet-wrapped bold phases, got ${gh22534_count}" "Output: ${gh22534_output}"
fi

if [[ "$gh22534_p3_desc" == *'new|list|status|link|archive'* && -z "$gh22534_p3_child" ]]; then
	pass "CLI pipe prose remains description text, not a child ref"
else
	fail "CLI pipe prose parsed incorrectly" "desc='${gh22534_p3_desc}' child='${gh22534_p3_child}'"
fi

# =============================================================================
# Test 17: Markdown-linked child refs remain filed
# =============================================================================
printf '%s--- Test 17: Markdown-linked phase child refs ---%s\n' "$TEST_BLUE" "$TEST_NC"

PARENT_BODY_MARKDOWN_LINKS='## Phases

- Phase 1 - Foundation [#31685](https://github.com/example/repo/issues/31685)
**Phase 2 — Adapter [#31686](https://github.com/example/repo/issues/31686)**'

markdown_output=$(_parse_phases_section "$PARENT_BODY_MARKDOWN_LINKS")
markdown_list_child=$(printf '%s\n' "$markdown_output" | sed -n '1p' | cut -f4)
markdown_bold_child=$(printf '%s\n' "$markdown_output" | sed -n '2p' | cut -f4)
if [[ "$markdown_list_child" == "31685" && "$markdown_bold_child" == "31686" ]]; then
	pass "Markdown-linked list and bold phase refs are parsed as filed children"
else
	fail "Markdown-linked phase refs were not parsed" \
		"list='${markdown_list_child}' bold='${markdown_bold_child}' output='${markdown_output}'"
fi

# =============================================================================
# Test 18: phase filing lock serializes same parent/phase attempts (GH#22636)
# =============================================================================
printf '%s--- Test 18: phase filing lock serializes duplicate attempts ---%s\n' "$TEST_BLUE" "$TEST_NC"

export AIDEVOPS_PHASE_FILING_LOCK_ROOT="${TMP}/phase-locks"
lock_one=$(_phase_acquire_filing_lock "owner/repo" "22616" "4")
lock_two=$(_phase_acquire_filing_lock "owner/repo" "22616" "4")

if [[ -n "$lock_one" && -z "$lock_two" ]]; then
	pass "Second same parent/phase lock acquisition is blocked"
else
	fail "Expected first lock acquired and second blocked" "lock_one='${lock_one}' lock_two='${lock_two}'"
fi

_phase_release_filing_lock "$lock_one"
lock_three=$(_phase_acquire_filing_lock "owner/repo" "22616" "4")
if [[ -n "$lock_three" ]]; then
	pass "Lock can be reacquired after owner release"
else
	fail "Expected lock reacquire after release"
fi
_phase_release_filing_lock "$lock_three"

# =============================================================================
# Test 19: closed parent issue cannot drive phase auto-filing (GH#23526)
# =============================================================================
printf '%s--- Test 19: closed parent blocks auto-file ---%s\n' "$TEST_BLUE" "$TEST_NC"

export AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=1
phase_parent_state="closed"
phase_parent_labels=""
phase_child_create_log="${TMP}/phase-child-created.log"
: > "$phase_child_create_log"

_find_parent_task_for_child() {
	local child_issue="$1"
	local repo_slug="$2"
	: "$child_issue" "$repo_slug"
	printf '500'
	return 0
}

_identify_merged_phase() {
	local child_issue="$1"
	local repo_slug="$2"
	local phases="$3"
	: "$child_issue" "$repo_slug" "$phases"
	printf '1'
	return 0
}

_create_or_reuse_phase_child_issue() {
	local parent_issue="$1"
	local parent_title="$2"
	local phase_num="$3"
	local phase_desc="$4"
	local repo_slug="$5"
	: "$parent_issue" "$parent_title" "$phase_num" "$phase_desc" "$repo_slug"
	printf 'created\n' >>"$phase_child_create_log"
	printf ''
	return 0
}

gh() {
	local args="$*"
	if [[ " $args " == *" api repos/owner/repo/issues/500 "* ]]; then
		local parent_body=$'## Phases\n\n- Phase 1 - Complete first phase [auto-fire:on-prior-merge] #123\n- Phase 2 - Second phase [auto-fire:on-prior-merge]'
		local jq_filter=""
		local parent_json=""
		while [[ "$#" -gt 0 ]]; do
			local arg="$1"
			shift
			if [[ "$arg" == "--jq" && "$#" -gt 0 ]]; then
				local next_arg="$1"
				jq_filter="$next_arg"
				shift
			fi
		done
		parent_json=$(jq -n \
			--arg body "$parent_body" \
			--arg labels "$phase_parent_labels" \
			--arg state "$phase_parent_state" \
			'{body: $body, title: "Parent", state: $state, labels: ($labels | split(",") | map(select(. != "")) | map({name: .}))}')
		if [[ -n "$jq_filter" ]]; then
			printf '%s' "$parent_json" | jq -r "$jq_filter"
		else
			printf '%s' "$parent_json"
		fi
		return 0
	fi
	return 1
}

if gh api repos/owner/repo/issues/500 | jq -e '.body and .title == "Parent" and .state == "closed"' >/dev/null; then
	pass "Parent issue mock returns realistic JSON"
else
	fail "Parent issue mock should return realistic JSON"
fi

: > "$LOGFILE"
auto_file_next_phase "123" "owner/repo"
closed_parent_log=""
[[ -f "$LOGFILE" ]] && closed_parent_log=$(cat "$LOGFILE")

if [[ ! -s "$phase_child_create_log" ]]; then
	pass "Closed parent does not create a phase child"
else
	fail "Closed parent should not create a phase child"
fi

if grep -q "Parent #500: state is 'closed', not open — skip auto-file" <<<"$closed_parent_log"; then
	pass "Closed parent skip reason is logged"
else
	fail "Closed parent skip log missing" "Log: ${closed_parent_log}"
fi

# =============================================================================
# Test 19: open parent issue still drives phase auto-filing (GH#23526)
# =============================================================================
printf '%s--- Test 19: open parent preserves auto-file ---%s\n' "$TEST_BLUE" "$TEST_NC"

phase_parent_state="open"
phase_parent_labels=""
: > "$phase_child_create_log"
: > "$LOGFILE"
auto_file_next_phase "123" "owner/repo"
open_parent_log=""
[[ -f "$LOGFILE" ]] && open_parent_log=$(cat "$LOGFILE")
open_parent_created_count=$(grep -c '^created$' "$phase_child_create_log" || true)

if [[ "$open_parent_created_count" -eq 1 ]]; then
	pass "Open parent creates a phase child"
else
	fail "Open parent should create a phase child" "created=${open_parent_created_count}"
fi

if grep -q "Filing Phase 2 ('Second phase') for parent #500" <<<"$open_parent_log"; then
	pass "Open parent follows existing filing path"
else
	fail "Open parent filing log missing" "Log: ${open_parent_log}"
fi

# =============================================================================
# Test 20: no-auto-dispatch parent issue cannot drive phase auto-filing
# =============================================================================
printf '%s--- Test 20: no-auto-dispatch parent blocks auto-file ---%s\n' "$TEST_BLUE" "$TEST_NC"

phase_parent_state="open"
phase_parent_labels="parent-task,no-auto-dispatch"
: > "$phase_child_create_log"
: > "$LOGFILE"
auto_file_next_phase "123" "owner/repo"
no_auto_log=""
[[ -f "$LOGFILE" ]] && no_auto_log=$(cat "$LOGFILE")

if [[ ! -s "$phase_child_create_log" ]]; then
	pass "no-auto-dispatch parent does not create a phase child"
else
	fail "no-auto-dispatch parent should not create a phase child"
fi

if grep -q "Parent #500: carries no-auto-dispatch, skip auto-file" <<<"$no_auto_log"; then
	pass "no-auto-dispatch skip reason is logged"
else
	fail "no-auto-dispatch skip log missing" "Log: ${no_auto_log}"
fi

# =============================================================================
# Test 21: deterministic-title search reuses an already-open phase child
# =============================================================================
printf '%s--- Test 21: deterministic-title open issue dedup ---%s\n' "$TEST_BLUE" "$TEST_NC"

gh() {
	local args="$*"
	if [[ " $args " == *" issue list "* ]]; then
		printf '22636\tPhase 4 of #22616: Extract Shell Quality block\n'
		printf '22637\tPhase 4 of #22616: Extract Shell Quality block\n'
		printf '22638\tPhase 5 of #22616: Extract gh Command Discipline block\n'
		return 0
	fi
	return 1
}

existing_phase=$(_find_existing_phase_child_issue "owner/repo" "22616" "4" "Extract Shell Quality block")
if [[ "$existing_phase" == "22636" ]]; then
	pass "Existing duplicate phase child lookup returns lowest matching issue"
else
	fail "Expected existing phase child #22636, got '${existing_phase}'"
fi

# =============================================================================
# Test 22: child-ref backfill covers numbered and bold forms (GH#38349)
# =============================================================================
printf '%s--- Test 22: child-ref backfill for every parser form ---%s\n' "$TEST_BLUE" "$TEST_NC"

backfill_body=$'## Goal\n\n1. Unrelated numbered goal\n\n## Phases\n\n1. First phase #11\n2. Second phase\n**Phase 3 — Bold phase**\n- Phase 4 - List phase\n\n## Notes\n\n2. Unrelated numbered note'
numbered_out=$(_phase_body_with_child_ref "$backfill_body" 2 22)
bold_out=$(_phase_body_with_child_ref "$backfill_body" 3 33)
list_out=$(_phase_body_with_child_ref "$backfill_body" 4 44)
repeat_out=$(_phase_body_with_child_ref "$backfill_body" 1 11)

if grep -qx '2. Second phase #22' <<<"$numbered_out" &&
	grep -qx '2. Unrelated numbered note' <<<"$numbered_out"; then
	pass "Numbered phase line gets the ref; numbered lines outside ## Phases do not"
else
	fail "Numbered-form backfill wrong" "$numbered_out"
fi
if grep -qx '\*\*Phase 3 — Bold phase\*\* #33' <<<"$bold_out" &&
	grep -qx -- '- Phase 4 - List phase #44' <<<"$list_out"; then
	pass "Bold and list phase lines get the ref"
else
	fail "Bold/list backfill wrong" "${bold_out}"$'\n'"${list_out}"
fi
if [[ "$repeat_out" == "$backfill_body" ]] &&
	[[ "$(_parse_phases_section "$numbered_out" | awk -F'\t' '$1 == 2 { print $4 }')" == "22" ]]; then
	pass "Existing ref is idempotent and the parser reads the backfilled ref"
else
	fail "Backfill idempotency or parser round-trip failed"
fi
# The parser reads "* Phase 2" as no phase, so backfill must skip it and
# write the ref on the numbered Phase 2 the parser does select.
star_body=$'## Phases\n* Phase 2 - Design notes\n2. Implement next phase\n- **Phase 3 - Bulleted bold**'
star_out=$(_phase_body_with_child_ref "$star_body" 2 22)
star_bold_out=$(_phase_body_with_child_ref "$star_body" 3 33)
if grep -qx '\* Phase 2 - Design notes' <<<"$star_out" &&
	grep -qx '2. Implement next phase #22' <<<"$star_out" &&
	grep -qx -- '- \*\*Phase 3 - Bulleted bold\*\* #33' <<<"$star_bold_out" &&
	[[ "$(_parse_phases_section "$star_out" | awk -F'\t' '$1 == 2 { print $4 }')" == "22" ]]; then
	pass "Backfill matches only the list forms the parser accepts"
else
	fail "Backfill wrote to a line the parser does not select" "${star_out}"$'\n'"${star_bold_out}"
fi

# =============================================================================
# Test 23: sequential mode stops at decisions and maintainer holds (GH#38349)
# =============================================================================
printf '%s--- Test 23: sequential idle-parent filing gates ---%s\n' "$TEST_BLUE" "$TEST_NC"

seq_parent_body=""
seq_parent_labels="parent-task"
seq_filed_log="${TMP}/seq-filed.log"
gh() {
	local args="$*"
	if [[ " $args " == *" api repos/owner/repo/issues/600 "* ]]; then
		jq -n --arg body "$seq_parent_body" --arg labels "$seq_parent_labels" \
			'{body: $body, title: "Parent", labels: ($labels | split(",") | map(select(. != "")))}'
		return 0
	fi
	return 1
}
gh_issue_comment() { return 0; }
seq_record_ok=1
_update_parent_phases_section() {
	_PHASE_SECTION_RECORDED="$seq_record_ok"
	return 0
}
_create_or_reuse_phase_child_issue() {
	local parent_issue="$1" parent_title="$2" phase_num="$3" phase_desc="$4" repo_slug="$5" trigger="${6:-}"
	: "$parent_issue" "$parent_title" "$phase_desc" "$repo_slug"
	printf '%s %s\n' "$phase_num" "$trigger" >>"$seq_filed_log"
	printf 'https://github.com/owner/repo/issues/9%s' "$phase_num"
	return 0
}

seq_parent_body=$'## Phases\n\n1. Done phase #601\n2. Decide first [requires-decision]\n3. Later phase'
: >"$seq_filed_log"
if ! auto_file_next_unfiled_parent_phase 600 owner/repo sequential && [[ ! -s "$seq_filed_log" ]]; then
	pass "Sequential mode stops at a requires-decision phase"
else
	fail "Sequential mode must not skip a requires-decision phase" "$(cat "$seq_filed_log")"
fi
: >"$seq_filed_log"
if auto_file_next_unfiled_parent_phase 600 owner/repo && grep -qx '3 bootstrap' "$seq_filed_log"; then
	pass "Bootstrap mode keeps its existing skip-decision behaviour"
else
	fail "Bootstrap mode behaviour changed" "$(cat "$seq_filed_log")"
fi

seq_parent_body=$'## Phases\n\n1. Done phase #601\n2. Next phase'
seq_parent_labels="parent-task,hold-for-review"
: >"$seq_filed_log"
if ! auto_file_next_unfiled_parent_phase 600 owner/repo sequential && [[ ! -s "$seq_filed_log" ]]; then
	pass "Sequential mode honours an existing hold-for-review"
else
	fail "Sequential mode must not file around hold-for-review"
fi
seq_parent_labels="parent-task"
: >"$seq_filed_log"
if auto_file_next_unfiled_parent_phase 600 owner/repo sequential && grep -qx '2 sequential' "$seq_filed_log"; then
	pass "Sequential mode files the next unfiled phase of an idle parent"
else
	fail "Sequential mode should file Phase 2" "$(cat "$seq_filed_log")"
fi
seq_record_ok=0
if ! auto_file_next_unfiled_parent_phase 600 owner/repo sequential; then
	pass "Sequential mode reports failure when the parent body cannot record the child"
else
	fail "Unrecorded sequential filing must fall back to the hold path"
fi

# =============================================================================
# Test 24: dependency-blocked parent-task issues skip phase filing (GH#42157)
# =============================================================================
printf '%s--- Test 24: dependency-blocked parent-task filing gates ---%s\n' "$TEST_BLUE" "$TEST_NC"

seq_record_ok=1
seq_parent_body=$'## Phases\n\n1. First phase [auto-fire:on-prior-merge]\n2. Second phase [auto-fire:on-prior-merge]'
dep_api_calls="${TMP}/dep-api-calls.log"
dep_blocked_by_json='[]'
gh() {
	local args="$*"
	if [[ " $args " == *" api repos/owner/repo/issues/600/dependencies/blocked_by "* ]]; then
		printf 'blocked_by\n' >>"$dep_api_calls"
		printf '%s\n' "$dep_blocked_by_json" | jq -r '[.[] | select(((.state // "") | ascii_downcase) == "open") | .number] | join(",")'
		return 0
	fi
	if [[ " $args " == *" api repos/owner/repo/issues/600 "* ]]; then
		jq -n --arg body "$seq_parent_body" --arg labels "$seq_parent_labels" \
			'{state: "open", body: $body, title: "Parent", labels: ($labels | split(",") | map(select(. != "")))}'
		return 0
	fi
	return 1
}

seq_parent_labels="parent-task,status:blocked"
: >"$seq_filed_log"
: >"$dep_api_calls"
if ! auto_file_next_unfiled_parent_phase 600 owner/repo && [[ ! -s "$seq_filed_log" ]] && [[ ! -s "$dep_api_calls" ]]; then
	pass "Bootstrap skips status:blocked parent without querying dependencies API"
else
	fail "Bootstrap must skip status:blocked parent" "$(cat "$seq_filed_log")"
fi

seq_parent_labels="parent-task,needs-dependency"
: >"$seq_filed_log"
: >"$dep_api_calls"
if ! auto_file_next_unfiled_parent_phase 600 owner/repo sequential && [[ ! -s "$seq_filed_log" ]] && [[ ! -s "$dep_api_calls" ]]; then
	pass "Sequential filing skips needs-dependency parent without querying dependencies API"
else
	fail "Sequential filing must skip needs-dependency parent" "$(cat "$seq_filed_log")"
fi

seq_parent_labels="parent-task"
dep_blocked_by_json='[{"number":555,"state":"open"}]'
: >"$seq_filed_log"
: >"$dep_api_calls"
if ! auto_file_next_unfiled_parent_phase 600 owner/repo && [[ ! -s "$seq_filed_log" ]] && [[ -s "$dep_api_calls" ]]; then
	pass "Bootstrap skips parent with an open native blocked_by dependency"
else
	fail "Bootstrap must skip parent with open native blocked_by" "$(cat "$seq_filed_log")"
fi

dep_blocked_by_json='[{"number":555,"state":"closed"}]'
: >"$seq_filed_log"
if auto_file_next_unfiled_parent_phase 600 owner/repo && grep -qx '1 bootstrap' "$seq_filed_log"; then
	pass "Bootstrap proceeds once native blocked_by dependency is closed"
else
	fail "Bootstrap should proceed when native blocked_by is closed" "$(cat "$seq_filed_log")"
fi

dep_blocked_by_json='[]'
is_blocked_by_unresolved() {
	local body="$1"
	[[ "$body" == *"blocked-by:"* ]]
}
seq_parent_body=$'blocked-by: #555\n\n## Phases\n\n1. First phase'
: >"$seq_filed_log"
if ! auto_file_next_unfiled_parent_phase 600 owner/repo && [[ ! -s "$seq_filed_log" ]]; then
	pass "Bootstrap delegates to is_blocked_by_unresolved when loaded"
else
	fail "Bootstrap must honour loaded is_blocked_by_unresolved" "$(cat "$seq_filed_log")"
fi
unset -f is_blocked_by_unresolved

seq_parent_body=$'## Phases\n\n1. First phase [auto-fire:on-prior-merge]\n2. Second phase [auto-fire:on-prior-merge]'
seq_parent_labels="parent-task,status:blocked"
_PHASE_PARENT_BODY=""
_PHASE_PARENT_TITLE=""
_read_open_phase_parent_fields 600 owner/repo
if [[ -z "$_PHASE_PARENT_BODY" ]]; then
	pass "Post-merge parent reader skips status:blocked parent"
else
	fail "Post-merge parent reader must clear body for status:blocked parent"
fi

# =============================================================================
# Test 25: Markdown phase tables in ## Children with alphanumeric IDs & Gates (GH#42496)
# =============================================================================
printf '%s--- Test 25: Markdown phase tables with alphanumeric IDs and Gate column ---%s\n' "$TEST_BLUE" "$TEST_NC"

TABLE_BODY_41982='## Children

Filed 2026-12-08 (no gate): 4a #42173, 4b #42174, 4f #42175. File 4c, 4d, 4e when their gates open (4e: Start Gate below, at the earliest 2026-12-15).

| # | Scope | Gate |
|---|---|---|
| 4a | Restore proofs create an unregistered verification copy | none |
| 4b | Reconcile junk admissions + hold policy (`recheck|ttl|report`) | none |
| 4c | Git-ref preservation replaces archive-directory preservation | 4a |
| 4d | Registry removal via rename-to-trash + prune | 4c |
| 4e | Delete legacy pass and reclaim decisions | Start Gate below, 4d |
| 4f | Worktree attribution report | none |'

table_out=$(_parse_phases_section "$TABLE_BODY_41982")
table_count=$(printf '%s\n' "$table_out" | grep -c '^[0-9]')
if [[ "$table_count" -eq 6 ]]; then
	pass "Parsed 6 alphanumeric rows from ## Children phase table"
else
	fail "Expected 6 table rows, got ${table_count}" "$table_out"
fi

t4a_child=$(printf '%s\n' "$table_out" | awk -F'\t' '$1 == "4a" { print $4 }')
t4b_desc=$(printf '%s\n' "$table_out" | awk -F'\t' '$1 == "4b" { print $2 }')
t4c_row=$(printf '%s\n' "$table_out" | awk -F'\t' '$1 == "4c" { print $3 "|" $4 "|" $5 }')
t4e_row=$(printf '%s\n' "$table_out" | awk -F'\t' '$1 == "4e" { print $3 "|" $4 "|" $5 }')

if [[ "$t4a_child" == "42173" && "$t4b_desc" == *"recheck|ttl|report"* ]]; then
	pass "Lead-in child refs resolved and backtick pipes preserved inside Scope"
else
	fail "Lead-in ref or backtick pipe failed" "4a=${t4a_child} 4b=${t4b_desc}"
fi

if [[ "$t4c_row" == "auto-fire||4a" ]]; then
	pass "Phase 4c parsed as unfiled auto-fire gated on 4a"
else
	fail "Phase 4c row mismatch" "got '${t4c_row}'"
fi

if [[ "$t4e_row" == "requires-decision||4d" ]]; then
	pass "Phase 4e with Start Gate fails closed to requires-decision"
else
	fail "Phase 4e row mismatch" "got '${t4e_row}'"
fi

# Plain bullet ## Children must NOT be parsed as a phase table
plain_children_out=$(_parse_phases_section $'## Children\n\n- #101 — First\n- #102 — Second')
if [[ -z "$plain_children_out" ]]; then
	pass "Plain ## Children bullet list returns empty from _parse_phases_section"
else
	fail "Plain ## Children should not emit phase rows" "$plain_children_out"
fi

# Table backfill records #child cleanly and round-trips through parser
table_backfilled=$(_phase_body_with_child_ref "$TABLE_BODY_41982" "4c" "42501")
t4c_after=$(_parse_phases_section "$table_backfilled" | awk -F'\t' '$1 == "4c" { print $4 }')
table_backfilled_repeat=$(_phase_body_with_child_ref "$table_backfilled" "4c" "42501")
if [[ "$t4c_after" == "42501" && "$table_backfilled_repeat" == "$table_backfilled" ]]; then
	pass "Table row child-ref backfill round-trips and is idempotent"
else
	fail "Table backfill failed" "after=${t4c_after}"
fi

# Non-numeric phase_num in _build_phase_child_body must not fail bash arithmetic
body_4c=$(_build_phase_child_body "41982" "Phase 4" "4c" "Git-ref preservation" "owner/repo")
if grep -q 'Phase 4c' <<<"$body_4c" && grep -q 'Parent: #41982' <<<"$body_4c"; then
	pass "Alphanumeric phase ID builds valid worker-ready child body"
else
	fail "Alphanumeric child body failed" "$body_4c"
fi

# Sequential idle-parent progression files 4c when 4a (#42173) is closed, never files Start-Gated 4e
seq_record_ok=1
seq_parent_labels="parent-task,tier:thinking"
seq_parent_body="$TABLE_BODY_41982"
_create_or_reuse_phase_child_issue() {
	local parent_issue="$1" parent_title="$2" phase_num="$3" phase_desc="$4" repo_slug="$5" trigger="${6:-}" plabels="${7:-}"
	: "$parent_issue" "$parent_title" "$phase_desc" "$repo_slug"
	printf '%s %s %s\n' "$phase_num" "$trigger" "$plabels" >>"$seq_filed_log"
	printf 'https://github.com/owner/repo/issues/9400'
	return 0
}
gh() {
	local args="$*"
	if [[ " $args " == *" api repos/owner/repo/issues/600/dependencies/blocked_by "* ]]; then
		return 0
	fi
	if [[ " $args " == *" api repos/owner/repo/issues/600 "* ]]; then
		jq -n --arg body "$seq_parent_body" --arg labels "$seq_parent_labels" \
			'{state: "open", body: $body, title: "Parent 41982", labels: ($labels | split(",") | map(select(. != "")))}'
		return 0
	fi
	if [[ " $args " == *" api repos/owner/repo/issues/42173 "* ]]; then
		printf 'closed\n'
		return 0
	fi
	if [[ " $args " == *" api repos/owner/repo/issues/42501 "* ]]; then
		printf 'closed\n'
		return 0
	fi
	if [[ " $args " == *" api repos/owner/repo/issues/42502 "* ]]; then
		printf 'closed\n'
		return 0
	fi
	return 1
}
: >"$seq_filed_log"
if auto_file_next_unfiled_parent_phase 600 owner/repo sequential && grep -qx '4c sequential parent-task,tier:thinking' "$seq_filed_log"; then
	pass "Sequential progression files 4c once gate 4a (#42173) is closed and forwards parent tier labels"
else
	fail "Sequential progression should file 4c" "$(cat "$seq_filed_log")"
fi

# Negative case: once 4c and 4d are filed & closed, Start-Gated 4e is NOT auto-filed
seq_parent_body=$(_phase_body_with_child_ref "$(_phase_body_with_child_ref "$TABLE_BODY_41982" "4c" "42501")" "4d" "42502")
: >"$seq_filed_log"
if ! auto_file_next_unfiled_parent_phase 600 owner/repo sequential && [[ ! -s "$seq_filed_log" ]]; then
	pass "Negative case: Start-Gated 4e is never auto-filed by sequential progression"
else
	fail "Start-Gated 4e must not be auto-filed" "$(cat "$seq_filed_log")"
fi

# Post-merge auto_file_next_phase fires 4c directly when 4a (#42173) closes
unset _SHARED_PHASE_FILING_LOADED
source "${SCRIPT_DIR}/shared-phase-filing.sh"
export AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=1
seq_parent_body="$TABLE_BODY_41982"
_update_parent_phases_section() {
	_PHASE_SECTION_RECORDED=1
	return 0
}
gh_issue_comment() { return 0; }
_create_or_reuse_phase_child_issue() {
	local parent_issue="$1" parent_title="$2" phase_num="$3" phase_desc="$4" repo_slug="$5" trigger="${6:-}" plabels="${7:-}"
	: "$parent_issue" "$parent_title" "$phase_desc" "$repo_slug"
	printf '%s %s %s\n' "$phase_num" "$trigger" "$plabels" >>"$seq_filed_log"
	printf 'https://github.com/owner/repo/issues/9400'
	return 0
}
_find_parent_task_for_child() {
	printf '600'
	return 0
}
: >"$seq_filed_log"
auto_file_next_phase "42173" "owner/repo"
if grep -qx '4c post-merge parent-task,tier:thinking' "$seq_filed_log"; then
	pass "Post-merge auto_file_next_phase unlocks and files 4c when 4a (#42173) merges"
else
	fail "Post-merge should file 4c on 4a merge" "$(cat "$seq_filed_log")"
fi

# =============================================================================
# Summary
# =============================================================================
printf '\n%s=== Results: %d/%d passed ===%s\n' \
	"$TEST_BLUE" "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN" "$TEST_NC"

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	printf '%s%d test(s) failed%s\n' "$TEST_RED" "$TESTS_FAILED" "$TEST_NC"
	exit 1
fi
printf '%sAll tests passed%s\n' "$TEST_GREEN" "$TEST_NC"
exit 0
