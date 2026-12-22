#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-dispatch-footprint-overlap.sh — t2117 regression guard.
#
# Asserts the file-footprint overlap throttle works correctly:
#
#   1. _footprint_extract_paths parses explicit EDIT:/NEW:/File: declarations
#      from issue bodies, ignores context references, and strips line qualifiers.
#   2. Ordinary prose beginning with "File" is not treated as a declaration.
#   3. _footprint_check_overlap detects overlap between a candidate and
#      in-flight issues (via mock data).
#   4. _footprint_check_overlap allows dispatch when file sets are disjoint.
#   5. _footprint_extract_paths returns empty for issues with no file paths.
#   6. Overlap detection handles normalisation (stripping .agents/ prefix).
#
# Failure history motivating this test: GH#19106 (CONFLICTING cascades
# from overlapping file edits by parallel workers).

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# Sandbox HOME so sourcing is side-effect-free
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace/supervisor"

# Source the production command-aware liveness check and footprint module.
# shellcheck source=/dev/null
source "${TEST_SCRIPTS_DIR}/shared-constants.sh"
# shellcheck source=/dev/null
source "${TEST_SCRIPTS_DIR}/dispatch-dedup-footprint.sh"

# =============================================================================
# Test 1 — _footprint_extract_paths parses EDIT/NEW/File prefix paths
# =============================================================================
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
body_with_edits='## Files to Modify

- `EDIT: .agents/scripts/pulse-wrapper.sh:45-60` — add throttle
- `NEW: .agents/scripts/dispatch-dedup-footprint.sh` — new module
- `EDIT: .agents/configs/complexity-thresholds.conf` — update threshold
- File: `docs/dispatch.md` — update behavior documentation'

result=$(_footprint_extract_paths "$body_with_edits")
expected='.agents/configs/complexity-thresholds.conf
.agents/scripts/dispatch-dedup-footprint.sh
.agents/scripts/pulse-wrapper.sh
docs/dispatch.md'
if [[ "$result" == "$expected" ]]; then
	print_result "extract_paths: parses EDIT/NEW/File prefixed paths" 0
else
	print_result "extract_paths: parses EDIT/NEW/File prefixed paths" 1 "(got: ${result})"
fi

# =============================================================================
# Test 2 — _footprint_extract_paths strips line qualifiers
# =============================================================================
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
body_with_lines='- `EDIT: scripts/helper.sh:1477` — fix bug
- `EDIT: scripts/other.sh:221-253` — refactor section'

result=$(_footprint_extract_paths "$body_with_lines")
# Should NOT contain :1477 or :221-253
if grep -q ":[0-9]" <<<"$result"; then
	print_result "extract_paths: strips line qualifiers" 1 "(line qualifiers still present: ${result})"
else
	print_result "extract_paths: strips line qualifiers" 0
fi

# =============================================================================
# Test 3 — _footprint_extract_paths ignores context-only paths
# =============================================================================
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
body_context_only='## Context

Root-cause data and prior fix: GH#19106 / PR #19107. Relevant files:
- `.agents/scripts/dispatch-dedup-helper.sh` (the dedup ledger)
- `.agents/scripts/pulse-wrapper.sh` (dispatch caller)
- `.agents/templates/brief-template.md` (Files to modify section format)'

result=$(_footprint_extract_paths "$body_context_only")
if [[ -z "$result" ]]; then
	print_result "extract_paths: ignores context-only paths" 0
else
	print_result "extract_paths: ignores context-only paths" 1 "(got: ${result})"
fi

# =============================================================================
# Test 4 — _footprint_extract_paths ignores non-declaration "File" prose
# =============================================================================
body_file_refs='## Pre-flight

File refs verified against the current implementation.
No files are declared for modification in this section.'

result=$(_footprint_extract_paths "$body_file_refs")
if [[ -z "$result" ]]; then
	print_result "extract_paths: ignores File prose without an explicit colon" 0
else
	print_result "extract_paths: ignores File prose without an explicit colon" 1 "(got: ${result})"
fi

# =============================================================================
# Test 5 — _footprint_extract_paths returns only declared paths in mixed briefs
# =============================================================================
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
body_mixed='## Files to Modify

- EDIT: `.agents/scripts/dispatch-dedup-footprint.sh:60-90` — intent-aware parser
- NEW: `.agents/scripts/tests/test-footprint-intent.sh` — regression coverage

## Reference Pattern

- `.agents/scripts/pulse-dispatch-large-file-gate.sh` — context only
- `.agents/scripts/tests/test-large-file-gate-extract-edit-only.sh` — context only'

result=$(_footprint_extract_paths "$body_mixed")
expected='.agents/scripts/dispatch-dedup-footprint.sh
.agents/scripts/tests/test-footprint-intent.sh'
if [[ "$result" == "$expected" ]]; then
	print_result "extract_paths: mixed brief returns only declared targets" 0
else
	print_result "extract_paths: mixed brief returns only declared targets" 1 "(got: ${result})"
fi

# =============================================================================
# Test 6 — _footprint_extract_paths returns empty for no-path body
# =============================================================================
body_no_paths='This issue is about improving performance.
No specific files mentioned here, just a general discussion.'

result=$(_footprint_extract_paths "$body_no_paths")
if [[ -z "$result" ]]; then
	print_result "extract_paths: returns empty for body with no file paths" 0
else
	print_result "extract_paths: returns empty for body with no file paths" 1 "(got: ${result})"
fi

# =============================================================================
# Test 6b — EDIT/NEW prose before a bare word and template placeholders are
# not declarations. Consolidated briefs inline instructions such as these;
# every brief carrying them used to share the synthetic paths "wildcard",
# "regressions.", "path/to/file" and "todo/<area>/...", deferring unrelated
# work on each other. Real declaration shapes found in existing briefs
# (combined, repeated, bold, heading and colon-less backticked markers) stay.
# =============================================================================
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
body_marker_prose='## Consolidation instructions

One repo-relative path per line (`- EDIT: path/to/file` or `- NEW: path/to/file`).
Carry over tool-generated paths such as `- NEW: todo/<area>/log/*/*/<slug>-*.jsonl`.
Inherited NEW wildcard lines are intentionally retained; check EDIT-to-NEW regressions.
- NEW JSON parts under `todo/specs/example*.json`: use the generic builder.

### Files to Modify

- EDIT: `docs/example-guide.md`
- NEW: `todo/research/log/*/*/example-*.jsonl`
1. EDIT: `scripts/example-helper.sh:10-20`
- `NEW/EDIT: docs/combined.md` — combined marker
- `EDIT: docs/first.md`, `EDIT: docs/second.md` — two declarations on one line
- **EDIT: `docs/bold.md`** — bold declaration
- NEW `tests/colonless.mjs` — colon-less marker before a backticked path
- `NEW: {path/to/new-file}` — placeholder left from the template
- NEW: `todo/<area>/notes.md`
### File: `docs/heading.md`'

result=$(_footprint_extract_paths "$body_marker_prose")
expected='docs/bold.md
docs/combined.md
docs/example-guide.md
docs/first.md
docs/heading.md
docs/second.md
scripts/example-helper.sh
tests/colonless.mjs
todo/research/log/*/*/example-*.jsonl'
if [[ "$result" == "$expected" ]]; then
	print_result "extract_paths: ignores bare-word marker prose and placeholders, keeps real declaration shapes" 0
else
	print_result "extract_paths: ignores bare-word marker prose and placeholders, keeps real declaration shapes" 1 "(got: ${result})"
fi

# =============================================================================
# Test 7 — _footprint_check_overlap detects overlap via mock cache
# =============================================================================
# Simulate an in-flight issue #100 modifying pulse-wrapper.sh
_FOOTPRINT_CACHE_REPO="test/repo"
_FOOTPRINT_CACHE_DATA="scripts/pulse-wrapper.sh|100\nscripts/shared-constants.sh|100\n"
_FOOTPRINT_CACHE_EPOCH=$(date +%s)

# Candidate issue #200 also targets pulse-wrapper.sh
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
candidate_body='## Files to Modify
- `EDIT: scripts/pulse-wrapper.sh:100-120` — add new feature'

signal=""
overlap_rc=1
signal=$(_footprint_check_overlap "200" "test/repo" "$candidate_body") && overlap_rc=0 || overlap_rc=$?
if [[ "$overlap_rc" -eq 0 ]] && grep -q "FOOTPRINT_OVERLAP" <<<"$signal"; then
	print_result "check_overlap: detects overlapping files with in-flight issue" 0
else
	print_result "check_overlap: detects overlapping files with in-flight issue" 1 "(rc=${overlap_rc}, signal=${signal})"
fi

# Caller result variables named like the helper's old locals must not be shadowed.
for shadow_name in signal result_var; do
	printf -v "$shadow_name" '%s' ""
	overlap_rc=1
	_footprint_check_overlap "200" "test/repo" "$candidate_body" "$shadow_name" && overlap_rc=0 || overlap_rc=$?
	if [[ "$overlap_rc" -eq 0 && "${!shadow_name}" == *FOOTPRINT_OVERLAP* ]]; then
		print_result "check_overlap: caller result variable '${shadow_name}' receives overlap text" 0
	else
		print_result "check_overlap: caller result variable '${shadow_name}' receives overlap text" 1 "(rc=${overlap_rc}, value=${!shadow_name})"
	fi
done
signal=""

# =============================================================================
# Test 8 — _footprint_check_overlap allows disjoint file sets
# =============================================================================
# In-flight #100 modifies pulse-wrapper.sh, candidate #201 modifies a different file
_FOOTPRINT_CACHE_REPO="test/repo"
_FOOTPRINT_CACHE_DATA="scripts/pulse-wrapper.sh|100\n"
_FOOTPRINT_CACHE_EPOCH=$(date +%s)

# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
disjoint_body='## Files to Modify
- `EDIT: scripts/dispatch-claim-helper.sh:50-70` — different file entirely'

signal=""
overlap_rc=1
signal=$(_footprint_check_overlap "201" "test/repo" "$disjoint_body") && overlap_rc=0 || overlap_rc=$?
if [[ "$overlap_rc" -eq 1 ]]; then
	print_result "check_overlap: allows disjoint file sets" 0
else
	print_result "check_overlap: allows disjoint file sets" 1 "(rc=${overlap_rc}, signal=${signal})"
fi

# =============================================================================
# Test 9 — _footprint_check_overlap handles .agents/ prefix normalisation
# =============================================================================
# In-flight #100 has path without .agents/ prefix
_FOOTPRINT_CACHE_REPO="test/repo"
_FOOTPRINT_CACHE_DATA="scripts/pulse-wrapper.sh|100\n"
_FOOTPRINT_CACHE_EPOCH=$(date +%s)

# Candidate references same file WITH .agents/ prefix
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
normalise_body='## Files to Modify
- `EDIT: .agents/scripts/pulse-wrapper.sh:200-220` — same file, different prefix'

signal=""
overlap_rc=1
signal=$(_footprint_check_overlap "202" "test/repo" "$normalise_body") && overlap_rc=0 || overlap_rc=$?
if [[ "$overlap_rc" -eq 0 ]] && grep -q "FOOTPRINT_OVERLAP" <<<"$signal"; then
	print_result "check_overlap: handles .agents/ prefix normalisation" 0
else
	print_result "check_overlap: handles .agents/ prefix normalisation" 1 "(rc=${overlap_rc}, signal=${signal})"
fi

# =============================================================================
# Test 10 — _footprint_check_overlap excludes self from in-flight check
# =============================================================================
# In-flight includes issue #300 itself
_FOOTPRINT_CACHE_REPO="test/repo"
_FOOTPRINT_CACHE_DATA="scripts/pulse-wrapper.sh|300\n"
_FOOTPRINT_CACHE_EPOCH=$(date +%s)

# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
self_body='## Files to Modify
- `EDIT: scripts/pulse-wrapper.sh:50-60` — same file as self'

signal=""
overlap_rc=1
signal=$(_footprint_check_overlap "300" "test/repo" "$self_body") && overlap_rc=0 || overlap_rc=$?
if [[ "$overlap_rc" -eq 1 ]]; then
	print_result "check_overlap: excludes self from overlap detection" 0
else
	print_result "check_overlap: excludes self from overlap detection" 1 "(rc=${overlap_rc}, signal=${signal})"
fi

# =============================================================================
# Test 11 — _footprint_get_inflight excludes parent-task coordination footprints
# =============================================================================
TEST_BIN="${TEST_ROOT}/bin"
mkdir -p "$TEST_BIN"
cat >"${TEST_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
[[ -z "${MOCK_GH_CALL_LOG:-}" ]] || printf '%s\n' "$*" >>"$MOCK_GH_CALL_LOG"
# t18668: any issue other than blocker #401 is a candidate whose body is read
# because production candidate snapshots carry none.
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	if [[ -n "${MOCK_DEFER_PRS:-}" ]]; then
		printf '%s\n' "$MOCK_DEFER_PRS"
	else
		# GH#40873: by default an open PR still references in-review blocker
		# #401 through a non-closing For line, so #401 keeps its brief paths.
		printf '%s\n' '[{"number":899,"headRefName":"feature/fixture","body":"For #401","files":[{"path":"docs/unrelated.md"}]}]'
	fi
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" != "401" ]]; then
	[[ "${MOCK_CANDIDATE_FAIL:-0}" == "1" ]] && exit 1
	printf '{"body":"## Files to Modify\\n- `EDIT: %s:100-120`"}\n' \
		"${MOCK_CANDIDATE_PATH:-.agents/scripts/pulse-wrapper.sh}"
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "view" ]]; then
	[[ "${MOCK_BLOCKER_FAIL:-0}" == "1" ]] && exit 1
	extra_label=""
	[[ -z "${MOCK_BLOCKER_EXTRA_LABEL:-}" ]] || extra_label=$(printf ',{"name":"%s"}' "$MOCK_BLOCKER_EXTRA_LABEL")
	printf '{"number":401,"state":"%s","body":"## Files to Modify\\n- `EDIT: %s`","labels":[{"name":"%s"}%s]}\n' \
		"${MOCK_BLOCKER_STATE:-OPEN}" "${MOCK_BLOCKER_PATH:-.agents/scripts/pulse-wrapper.sh}" \
		"${MOCK_BLOCKER_LABEL:-status:in-review}" "$extra_label"
	exit 0
fi

label=""
while [[ "$#" -gt 0 ]]; do
	case "${1:-}" in
		--label)
			shift
			label="${1:-}"
			;;
	esac
	shift || true
done

if [[ "$label" == "status:in-review" ]]; then
	printf '%s\n' '[{"number":400,"body":"## Files to Modify\n- `EDIT: docs/gui/control-plane.md`","labels":[{"name":"status:in-review"},{"name":"parent-task"}]},{"number":401,"body":"## Files to Modify\n- `EDIT: .agents/scripts/pulse-wrapper.sh`","labels":[{"name":"status:in-review"}]}]'
else
	printf '[]\n'
fi
MOCK_GH
chmod +x "${TEST_BIN}/gh"

OLD_PATH="$PATH"
PATH="${TEST_BIN}:$PATH"
_FOOTPRINT_CACHE_REPO=""
_FOOTPRINT_CACHE_DATA=""
_FOOTPRINT_CACHE_EPOCH=0

result=$(_footprint_get_inflight "test/repo" "999")
PATH="$OLD_PATH"
if grep -q "pulse-wrapper.sh|401" <<<"$result" &&
	! grep -q "docs/gui/control-plane.md|400" <<<"$result"; then
	print_result "get_inflight: excludes parent-task coordination footprints" 0
else
	print_result "get_inflight: excludes parent-task coordination footprints" 1 "(got: ${result})"
fi

# =============================================================================
# Test 11b — GH#33293: claimed no-auto-dispatch coordinators without
# active-implementation evidence are skipped like parent-task; one with an
# open linked PR still blocks.
# =============================================================================
COORD_BIN="${TEST_ROOT}/coord-bin"
mkdir -p "$COORD_BIN"
cat >"${COORD_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	repo=""
	args=("$@")
	for ((idx = 0; idx < ${#args[@]}; idx++)); do
		if [[ "${args[$idx]}" == "--repo" ]]; then
			repo="${args[$((idx + 1))]}"
		fi
	done
	printf '%s\n' '[{"number":900,"headRefName":"feature/other","body":"Resolves #403"}]'
	exit 0
fi

label=""
while [[ "$#" -gt 0 ]]; do
	case "${1:-}" in
		--label)
			shift
			label="${1:-}"
			;;
	esac
	shift || true
done

if [[ "$label" == "status:claimed" ]]; then
	printf '%s\n' '[{"number":402,"body":"### Files Scope\n- `docs/runbook.md`","labels":[{"name":"status:claimed"},{"name":"no-auto-dispatch"}]},{"number":403,"body":"### Files Scope\n- `docs/other-runbook.md`","labels":[{"name":"status:claimed"},{"name":"no-auto-dispatch"}]}]'
else
	printf '[]\n'
fi
MOCK_GH
chmod +x "${COORD_BIN}/gh"

OLD_PATH="$PATH"
PATH="${COORD_BIN}:$PATH"
_FOOTPRINT_CACHE_REPO=""
_FOOTPRINT_CACHE_DATA=""
_FOOTPRINT_CACHE_EPOCH=0

result=$(_footprint_get_inflight "test/repo" "999")
PATH="$OLD_PATH"
if ! grep -q "docs/runbook.md|402" <<<"$result" &&
	grep -q "docs/other-runbook.md|403" <<<"$result"; then
	print_result "get_inflight: skips claimed no-auto-dispatch coordinator without evidence, keeps one with a linked PR" 0
else
	print_result "get_inflight: skips claimed no-auto-dispatch coordinator without evidence, keeps one with a linked PR" 1 "(got: ${result})"
fi

# =============================================================================
# Test 11c — GH#36817: ordinary interactive claims need implementation evidence.
# Exercise the dispatch overlap entry point, not just stamp parsing.
# =============================================================================
cat >"${COORD_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	printf '%s\n' "${MOCK_CLAIM_PRS:-[]}"
elif [[ "$*" == *"--label status:claimed"* ]]; then
	printf '%s\n' '[{"number":404,"body":"### Files Scope\n- `docs/interactive.md`","labels":[{"name":"status:claimed"},{"name":"origin:interactive"}]}]'
else
	printf '[]\n'
fi
MOCK_GH
PATH="${COORD_BIN}:$PATH"
LOGFILE="${TEST_ROOT}/claim-footprint.log"
CLAIM_TEST_DIR="${HOME}/.aidevops/.agent-workspace/interactive-claims"
mkdir -p "$CLAIM_TEST_DIR" "${TEST_ROOT}/live worktree"
CLAIM_TEST_STAMP="${CLAIM_TEST_DIR}/test-repo-404.json"
export AIDEVOPS_DISPATCH_LEDGER_DIR="${TEST_ROOT}/claim-ledger"
mkdir -p "$AIDEVOPS_DISPATCH_LEDGER_DIR"
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
interactive_body='### Files Scope
- `docs/interactive.md`'
for claim_case in absent unknown missing live dead-owner live-owner reused-pid cross-host missing-pid invalid-pid empty-worktree-dead-owner empty-worktree-live-owner missing-worktree-dead-owner empty-worktree-cross-host empty-worktree-missing-pid branch ledger malformed wrong-type wrong-identity unreadable; do
	expected_rc=0
	export MOCK_CLAIM_PRS='[]'
	rm -f "$CLAIM_TEST_STAMP" "${AIDEVOPS_DISPATCH_LEDGER_DIR}/dispatch-ledger.jsonl"
	case "$claim_case" in
	absent) expected_rc=1 ;;
	unknown | missing | live)
		claim_worktree="unknown"
		[[ "$claim_case" != "missing" ]] || claim_worktree="${TEST_ROOT}/removed-worktree"
		[[ "$claim_case" != "live" ]] || claim_worktree="${TEST_ROOT}/live worktree"
		jq -n --arg worktree "$claim_worktree" \
			'{slug:"test/repo",issue:404,worktree_path:$worktree}' >"$CLAIM_TEST_STAMP"
		# Legacy stamps without owner metadata fail closed, even if the path vanished.
		;;
	dead-owner | live-owner | reused-pid | cross-host | missing-pid | invalid-pid)
		claim_host=$(hostname)
		claim_pid="$$"
		claim_hash=""
		case "$claim_case" in
		dead-owner)
			claim_pid="999999999"
			expected_rc=1
			;;
		reused-pid)
			claim_hash="not-the-owner-argv-hash"
			expected_rc=1
			;;
		cross-host)
			claim_host="other-${claim_host}"
			claim_pid="999999999"
			;;
		missing-pid) claim_pid="" ;;
		invalid-pid) claim_pid="not-a-pid" ;;
		esac
		# An existing canonical checkout is sufficient to reproduce the bug:
		# directory existence alone must not count as a live implementation.
		jq -n --arg worktree "$TEST_ROOT" --arg host "$claim_host" \
			--arg pid "$claim_pid" --arg hash "$claim_hash" \
			'{slug:"test/repo",issue:404,worktree_path:$worktree,hostname:$host,pid:$pid,owner_argv_hash:$hash}' >"$CLAIM_TEST_STAMP"
		;;
	empty-worktree-dead-owner | empty-worktree-live-owner | missing-worktree-dead-owner | empty-worktree-cross-host | empty-worktree-missing-pid)
		claim_host=$(hostname)
		claim_pid="$$"
		case "$claim_case" in
		empty-worktree-dead-owner | missing-worktree-dead-owner)
			claim_pid="999999999"
			expected_rc=1
			;;
		empty-worktree-cross-host)
			claim_host="other-${claim_host}"
			claim_pid="999999999"
			;;
		empty-worktree-missing-pid) claim_pid="" ;;
		esac
		if [[ "$claim_case" == "missing-worktree-dead-owner" ]]; then
			jq -n --arg host "$claim_host" --arg pid "$claim_pid" \
				'{slug:"test/repo",issue:404,hostname:$host,pid:$pid,owner_argv_hash:""}' >"$CLAIM_TEST_STAMP"
		else
			jq -n --arg host "$claim_host" --arg pid "$claim_pid" \
				'{slug:"test/repo",issue:404,worktree_path:"",hostname:$host,pid:$pid,owner_argv_hash:""}' >"$CLAIM_TEST_STAMP"
		fi
		;;
	branch) export MOCK_CLAIM_PRS='[{"number":901,"headRefName":"feature/auto-gh404","body":""}]' ;;
	ledger) printf '%s\n' '{"session_key":"issue-404","status":"in-flight"}' >"${AIDEVOPS_DISPATCH_LEDGER_DIR}/dispatch-ledger.jsonl" ;;
	malformed) printf '%s\n' '{broken' >"$CLAIM_TEST_STAMP" ;;
	wrong-type) printf '%s\n' '{"slug":"test/repo","issue":404,"worktree_path":42}' >"$CLAIM_TEST_STAMP" ;;
	wrong-identity) printf '%s\n' '{"slug":"other/repo","issue":404,"worktree_path":"unknown"}' >"$CLAIM_TEST_STAMP" ;;
	unreadable) ln -s "${TEST_ROOT}/unreadable-stamp" "$CLAIM_TEST_STAMP" ;;
	esac
	_FOOTPRINT_CACHE_REPO=""
	_FOOTPRINT_CACHE_EPOCH=0
	signal=""
	overlap_rc=0
	# The fixture owner is this Bash test process, not an AI worker command.
	signal=$(WORKER_PROCESS_PATTERN="bash" _footprint_check_overlap "999" "test/repo" "$interactive_body") || overlap_rc=$?
	if [[ "$overlap_rc" -eq "$expected_rc" ]]; then
		print_result "interactive claim: ${claim_case} evidence gives overlap rc=${expected_rc}" 0
	else
		print_result "interactive claim: ${claim_case} evidence gives overlap rc=${expected_rc}" 1 "(rc=${overlap_rc}, signal=${signal})"
	fi
done
if grep -q 'event=footprint_stale_coordinator issue=#404 repo=test/repo' "$LOGFILE"; then
	print_result "interactive claim: stale reservation removal is logged" 0
else
	print_result "interactive claim: stale reservation removal is logged" 1
fi
rm -f "$CLAIM_TEST_STAMP" "${AIDEVOPS_DISPATCH_LEDGER_DIR}/dispatch-ledger.jsonl"
unset MOCK_CLAIM_PRS AIDEVOPS_DISPATCH_LEDGER_DIR
PATH="$OLD_PATH"

# =============================================================================
# Test 11d — GH#38055: one rebuild fetches the open-PR list once, however many
# claimed issues need PR evidence; a linked-PR claim still reserves.
# =============================================================================
PR_LIST_COUNT_FILE="${TEST_ROOT}/pr-list-count"
: >"$PR_LIST_COUNT_FILE"
export PR_LIST_COUNT_FILE
cat >"${COORD_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	printf 'x\n' >>"$PR_LIST_COUNT_FILE"
	printf '%s\n' '[{"number":905,"headRefName":"feature/auto-gh413","body":""}]'
elif [[ "$*" == *"--label status:claimed"* ]]; then
	printf '%s\n' '[{"number":410,"body":"### Files Scope\n- `docs/a.md`","labels":[{"name":"status:claimed"}]},{"number":411,"body":"### Files Scope\n- `docs/b.md`","labels":[{"name":"status:claimed"}]},{"number":412,"body":"### Files Scope\n- `docs/c.md`","labels":[{"name":"status:claimed"}]},{"number":413,"body":"### Files Scope\n- `docs/d.md`","labels":[{"name":"status:claimed"}]}]'
else
	printf '[]\n'
fi
MOCK_GH
PATH="${COORD_BIN}:$PATH"
export AIDEVOPS_DISPATCH_LEDGER_DIR="${TEST_ROOT}/memo-ledger"
mkdir -p "$AIDEVOPS_DISPATCH_LEDGER_DIR"
_FOOTPRINT_CACHE_REPO=""
_FOOTPRINT_CACHE_DATA=""
_FOOTPRINT_CACHE_EPOCH=0
memo_result=""
_footprint_get_inflight "test/repo" "999" memo_result
pr_list_calls=$(grep -c . "$PR_LIST_COUNT_FILE")
if [[ "$pr_list_calls" == "1" && "$memo_result" == *"docs/d.md|413"* &&
	"$memo_result" != *"docs/a.md|410"* ]]; then
	print_result "get_inflight: one open-PR fetch per rebuild for many claimed issues" 0
else
	print_result "get_inflight: one open-PR fetch per rebuild for many claimed issues" 1 "(calls=${pr_list_calls}, got: ${memo_result})"
fi
if [[ "$_FOOTPRINT_OPEN_PRS_MEMO_ACTIVE" == "0" && -z "$_FOOTPRINT_OPEN_PRS_JSON" ]]; then
	print_result "get_inflight: open-PR memo is cleared after the rebuild" 0
else
	print_result "get_inflight: open-PR memo is cleared after the rebuild" 1
fi
unset PR_LIST_COUNT_FILE AIDEVOPS_DISPATCH_LEDGER_DIR
PATH="$OLD_PATH"

# =============================================================================
# Test 11e — t19393: status:in-review blockers reserve their linked open PR's
# changed files; uncertainty and other statuses keep the brief paths.
# =============================================================================
cat >"${COORD_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	if [[ "${MOCK_PR_FAIL:-0}" == "1" ]]; then
		exit 1
	fi
	printf '%s\n' "${MOCK_SCOPE_PRS:-[]}"
elif [[ "$*" == *"--label ${MOCK_SCOPE_LABEL:-status:in-review}"* ]]; then
	printf '%s\n' '[{"number":420,"body":"### Files Scope\n- `scripts/a.sh`\n- `scripts/b.sh`","labels":[{"name":"'"${MOCK_SCOPE_LABEL:-status:in-review}"'"}]}]'
else
	printf '[]\n'
fi
MOCK_GH
chmod +x "${COORD_BIN}/gh"
PATH="${COORD_BIN}:$PATH"
export AIDEVOPS_DISPATCH_LEDGER_DIR="${TEST_ROOT}/scope-ledger"
mkdir -p "$AIDEVOPS_DISPATCH_LEDGER_DIR"
LINKED_PR='[{"number":950,"headRefName":"feature/auto-gh420","body":"","files":[{"path":"scripts/a.sh"}]}]'
scope_case() {
	local name="$1" prs="$2" label="$3" fail="$4" want_a="$5" want_b="$6"
	local data=""
	export MOCK_SCOPE_PRS="$prs" MOCK_SCOPE_LABEL="$label" MOCK_PR_FAIL="$fail"
	_FOOTPRINT_CACHE_REPO=""
	_FOOTPRINT_CACHE_DATA=""
	_FOOTPRINT_CACHE_EPOCH=0
	_footprint_get_inflight "test/repo" "999" data
	local got_a="no" got_b="no"
	[[ "$data" == *"scripts/a.sh|420"* ]] && got_a="yes"
	[[ "$data" == *"scripts/b.sh|420"* ]] && got_b="yes"
	if [[ "$got_a" == "$want_a" && "$got_b" == "$want_b" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "(a=${got_a} b=${got_b}, got: ${data})"
	fi
	return 0
}
scope_case "in-review: linked PR narrows reservation to changed files" "$LINKED_PR" "status:in-review" 0 yes no
# GH#40873: a complete PR list with no reference to the issue releases it.
scope_case "in-review: no open PR reference releases reservation" '[]' "status:in-review" 0 no no
scope_case "in-review: failed PR read keeps brief paths" "$LINKED_PR" "status:in-review" 1 yes yes
scope_case "in-review: failed empty PR read keeps brief paths" '[]' "status:in-review" 1 yes yes
FULL_PAGE_PRS=$(jq -cn '[range(100) | {number: (1000 + .), headRefName: "feature/other", body: "", files: [{path: "x.sh"}]}]')
scope_case "in-review: full 100-PR page without a reference keeps brief paths" "$FULL_PAGE_PRS" "status:in-review" 0 yes yes
FOR_REF_PR='[{"number":951,"headRefName":"feature/interactive-fix","body":"For #420","files":[{"path":"scripts/a.sh"}]}]'
scope_case "in-review: non-closing For reference keeps brief paths" "$FOR_REF_PR" "status:in-review" 0 yes yes
URL_REF_PR='[{"number":952,"headRefName":"feature/other","body":"Ref https://github.com/test/repo/issues/420","files":[{"path":"scripts/a.sh"}]}]'
scope_case "in-review: issue URL reference keeps brief paths" "$URL_REF_PR" "status:in-review" 0 yes yes
OTHER_REF_PR='[{"number":953,"headRefName":"feature/other","body":"Resolves #4201","files":[{"path":"scripts/a.sh"}]}]'
scope_case "in-review: reference to a different issue number releases reservation" "$OTHER_REF_PR" "status:in-review" 0 no no
scope_case "in-progress: linked PR keeps brief paths" "$LINKED_PR" "status:in-progress" 0 yes yes
scope_case "in-progress: no open PR keeps brief paths" '[]' "status:in-progress" 0 yes yes
if grep -q 'event=footprint_pr_scoped issue=#420 repo=test/repo pr=#950 files=1' "$LOGFILE"; then
	print_result "in-review: narrowing is logged" 0
else
	print_result "in-review: narrowing is logged" 1
fi
if grep -q 'event=footprint_stale_in_review issue=#420 repo=test/repo' "$LOGFILE"; then
	print_result "in-review: stale release is logged" 0
else
	print_result "in-review: stale release is logged" 1
fi

# GH#41177: a candidate that declares it replaces every open PR backing an
# in-review blocker's reservation is not deferred by that reservation; any
# other candidate touching the same files still is.
_FOOTPRINT_RESERVATION_DIR="${TEST_ROOT}/replacement-reservations"
TWO_LINKED_PRS='[{"number":950,"headRefName":"feature/auto-gh420","body":"","files":[{"path":"scripts/a.sh"}]},{"number":954,"headRefName":"feature/auto-gh420-r1","body":"","files":[{"path":"scripts/a.sh"}]}]'
replacement_case() {
	local name="$1" prs="$2" candidate="$3" declaration="$4" want_rc="$5"
	local body="" rc=0 signal=""
	# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
	body=$(printf '## Files to Modify\n- `EDIT: scripts/a.sh`\n\n%s\n' "$declaration")
	export MOCK_SCOPE_PRS="$prs" MOCK_SCOPE_LABEL="status:in-review" MOCK_PR_FAIL=0
	_FOOTPRINT_CACHE_REPO=""
	_FOOTPRINT_CACHE_DATA=""
	_FOOTPRINT_CACHE_EPOCH=0
	_footprint_check_overlap "$candidate" "test/repo" "$body" signal || rc=$?
	footprint_release_reservation "test/repo" "$candidate" 0
	if [[ "$rc" -eq "$want_rc" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "(rc=${rc}, signal=${signal})"
	fi
	return 0
}
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
replacement_case "replacement: --replace-pr naming the blocker's PR is not deferred" "$LINKED_PR" 960 \
	'Close the held PR with `full-loop-helper.sh commit-and-pr --replace-pr 950`.' 1
replacement_case "replacement: \"replaces the held PR #N\" is not deferred" "$LINKED_PR" 961 \
	'This task replaces the held worker PR #950.' 1
replacement_case "replacement: candidate naming no PR is still deferred" "$LINKED_PR" 962 \
	'Resolves #420 after review.' 0
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
replacement_case "replacement: placeholder --replace-pr N is still deferred" "$LINKED_PR" 963 \
	'Use `--replace-pr N` when replacing a PR.' 0
replacement_case "replacement: naming an unrelated PR is still deferred" "$LINKED_PR" 964 \
	'Replaces PR #999.' 0
replacement_case "replacement: naming one of two linked PRs is still deferred" "$TWO_LINKED_PRS" 965 \
	'Replaces PR #950.' 0
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
replacement_case "replacement: naming every linked PR is not deferred" "$TWO_LINKED_PRS" 966 \
	'Replaces PR #950 and supersedes it; also `--replace-pr 954`.' 1
if grep -q 'event=footprint_replacement_exempt issue=#960 blocker=#420 repo=test/repo pr=#950' "$LOGFILE"; then
	print_result "replacement: exemption is logged" 0
else
	print_result "replacement: exemption is logged" 1
fi
_FOOTPRINT_CACHE_PR_SCOPES='420|950\n421|951\n'
invalidate_footprint_cache_for_issue 420
if [[ "$(printf '%b' "$_FOOTPRINT_CACHE_PR_SCOPES")" == "421|951" ]]; then
	print_result "replacement: cache invalidation drops the issue's PR scope" 0
else
	print_result "replacement: cache invalidation drops the issue's PR scope" 1 "(got: ${_FOOTPRINT_CACHE_PR_SCOPES})"
fi
_FOOTPRINT_CACHE_PR_SCOPES=""
unset MOCK_SCOPE_PRS MOCK_SCOPE_LABEL MOCK_PR_FAIL AIDEVOPS_DISPATCH_LEDGER_DIR
PATH="$OLD_PATH"

# =============================================================================
# Test 12 — durable defer suppresses unchanged overlap across cycles
# =============================================================================
_FOOTPRINT_DEFER_STATE_DIR="${TEST_ROOT}/footprint-defers"
_FOOTPRINT_DEFER_TTL_SECONDS=1800
LOGFILE="${TEST_ROOT}/pulse.log"
export PATH="${TEST_BIN}:$OLD_PATH"
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
candidate_body='## Files to Modify
- `EDIT: .agents/scripts/pulse-wrapper.sh:100-120` — same file'
inflight_data='.agents/scripts/pulse-wrapper.sh|401'
_footprint_defer_record_overlap "500" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
candidate_json=$(jq -cn --arg body "$candidate_body" '{body:$body,labels:[{"name":"auto-dispatch"}]}')
if _footprint_defer_should_suppress "500" "test/repo" "$candidate_json"; then
	status_json=$(_footprint_defer_status_json "500" "test/repo")
	suppressed_count=$(printf '%s' "$status_json" | jq -r '.suppressed_count // 0')
	if [[ "$suppressed_count" == "1" && "$(printf '%s' "$status_json" | jq -r '.active')" == "true" ]]; then
		print_result "durable defer: suppresses unchanged active overlap" 0
	else
		print_result "durable defer: suppresses unchanged active overlap" 1 "(state=${status_json})"
	fi
else
	print_result "durable defer: suppresses unchanged active overlap" 1 "(unexpected reconsideration)"
fi

# =============================================================================
# Test 13 — candidate footprint changes wake the defer
# =============================================================================
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
changed_body='## Files to Modify
- `EDIT: .agents/scripts/other.sh` — changed file'
changed_json=$(jq -cn --arg body "$changed_body" '{body:$body,labels:[{"name":"auto-dispatch"}]}')
if _footprint_defer_should_suppress "500" "test/repo" "$changed_json"; then
	print_result "durable defer: candidate footprint change wakes reconsideration" 1 "(still suppressed)"
else
	status_json=$(_footprint_defer_status_json "500" "test/repo")
	wake_reason=$(printf '%s' "$status_json" | jq -r '.wake_reason // ""')
	if [[ "$wake_reason" == "candidate_footprint_changed" ]]; then
		print_result "durable defer: candidate footprint change wakes reconsideration" 0
	else
		print_result "durable defer: candidate footprint change wakes reconsideration" 1 "(state=${status_json})"
	fi
fi

# =============================================================================
# Test 14 — blocker lifecycle changes wake the defer
# =============================================================================
_footprint_defer_record_overlap "501" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
MOCK_BLOCKER_STATE=CLOSED
export MOCK_BLOCKER_STATE
if _footprint_defer_should_suppress "501" "test/repo" "$candidate_json"; then
	print_result "durable defer: blocker close wakes reconsideration" 1 "(still suppressed)"
else
	status_json=$(_footprint_defer_status_json "501" "test/repo")
	wake_reason=$(printf '%s' "$status_json" | jq -r '.wake_reason // ""')
	if [[ "$wake_reason" == "blocker_lifecycle_changed" ]]; then
		print_result "durable defer: blocker close wakes reconsideration" 0
	else
		print_result "durable defer: blocker close wakes reconsideration" 1 "(state=${status_json})"
	fi
fi
unset MOCK_BLOCKER_STATE

# =============================================================================
# Test 15 — malformed state falls through to the live overlap check
# =============================================================================
state_path=$(_footprint_defer_state_path "test/repo" "502")
mkdir -p "${state_path%/*}"
printf '{malformed\n' >"$state_path"
if _footprint_defer_should_suppress "502" "test/repo" "$candidate_json"; then
	print_result "durable defer: malformed state fails through to live check" 1 "(unsafe suppression)"
else
	print_result "durable defer: malformed state fails through to live check" 0
fi

# =============================================================================
# Test 16 — blocker footprint changes wake the defer
# =============================================================================
_footprint_defer_record_overlap "503" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
MOCK_BLOCKER_PATH=.agents/scripts/changed.sh
export MOCK_BLOCKER_PATH
if _footprint_defer_should_suppress "503" "test/repo" "$candidate_json"; then
	print_result "durable defer: blocker footprint change wakes reconsideration" 1 "(still suppressed)"
else
	status_json=$(_footprint_defer_status_json "503" "test/repo")
	wake_reason=$(printf '%s' "$status_json" | jq -r '.wake_reason // ""')
	if [[ "$wake_reason" == "blocker_footprint_changed" ]]; then
		print_result "durable defer: blocker footprint change wakes reconsideration" 0
	else
		print_result "durable defer: blocker footprint change wakes reconsideration" 1 "(state=${status_json})"
	fi
fi
unset MOCK_BLOCKER_PATH

# =============================================================================
# Test 17 — force-dispatch explicitly wakes but does not authorize overlap
# =============================================================================
_footprint_defer_record_overlap "504" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
force_json=$(jq -cn --arg body "$candidate_body" '{body:$body,labels:[{"name":"force-dispatch"}]}')
if _footprint_defer_should_suppress "504" "test/repo" "$force_json"; then
	print_result "durable defer: operator reconsideration wakes live check" 1 "(still suppressed)"
else
	status_json=$(_footprint_defer_status_json "504" "test/repo")
	wake_reason=$(printf '%s' "$status_json" | jq -r '.wake_reason // ""')
	if [[ "$wake_reason" == "operator_reconsideration" ]]; then
		print_result "durable defer: operator reconsideration wakes live check" 0
	else
		print_result "durable defer: operator reconsideration wakes live check" 1 "(state=${status_json})"
	fi
fi

# GH#42755: a defer recorded before the consolidation-task exemption wakes
# instead of suppressing the candidate until cooldown expiry.
_footprint_defer_record_overlap "521" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
cons_json=$(jq -cn --arg body "$candidate_body" '{body:$body,labels:[{"name":"consolidation-task"}]}')
if _footprint_defer_should_suppress "521" "test/repo" "$cons_json"; then
	print_result "durable defer: consolidation-task candidate wakes" 1 "(still suppressed)"
elif [[ "$(_footprint_defer_status_json "521" "test/repo" | jq -r '.wake_reason')" == "candidate_consolidation_task" ]]; then
	print_result "durable defer: consolidation-task candidate wakes" 0
else
	print_result "durable defer: consolidation-task candidate wakes" 1 \
		"(state=$(_footprint_defer_status_json "521" "test/repo"))"
fi

# =============================================================================
# Test 18 — bounded cooldown expiry wakes the live check
# =============================================================================
_footprint_defer_record_overlap "505" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
state_path=$(_footprint_defer_state_path "test/repo" "505")
state_json=$(_footprint_defer_read_json "$state_path")
state_json=$(printf '%s' "$state_json" | jq -c '.expires_at = 0')
_footprint_defer_write_json "$state_path" "$state_json"
if _footprint_defer_should_suppress "505" "test/repo" "$candidate_json"; then
	print_result "durable defer: cooldown expiry wakes reconsideration" 1 "(still suppressed)"
else
	status_json=$(_footprint_defer_status_json "505" "test/repo")
	wake_reason=$(printf '%s' "$status_json" | jq -r '.wake_reason // ""')
	if [[ "$wake_reason" == "cooldown_expired" ]]; then
		print_result "durable defer: cooldown expiry wakes reconsideration" 0
	else
		print_result "durable defer: cooldown expiry wakes reconsideration" 1 "(state=${status_json})"
	fi
fi

# =============================================================================
# Test 19 — blocker refresh failure remains safely suppressed
# =============================================================================
_footprint_defer_record_overlap "506" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
MOCK_BLOCKER_FAIL=1
export MOCK_BLOCKER_FAIL
if _footprint_defer_should_suppress "506" "test/repo" "$candidate_json"; then
	print_result "durable defer: blocker refresh failure remains fail-closed" 0
else
	print_result "durable defer: blocker refresh failure remains fail-closed" 1 "(unsafe reconsideration)"
fi
unset MOCK_BLOCKER_FAIL

# =============================================================================
# Test 20 — t18668: a production-shaped candidate snapshot carries no body.
# The defer reads the candidate issue instead of treating the missing body
# as a changed footprint, then suppresses and logs the unchanged overlap.
# =============================================================================
_footprint_defer_record_overlap "507" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
snapshot_json='{"number":507,"title":"Fixture","labels":["auto-dispatch"],"createdAt":"2026-10-01T00:00:00Z","updatedAt":"2026-10-01T00:00:00Z","repo_slug":"test/repo"}'
if _footprint_defer_should_suppress "507" "test/repo" "$snapshot_json"; then
	status_json=$(_footprint_defer_status_json "507" "test/repo")
	if [[ "$(printf '%s' "$status_json" | jq -r '.suppressed_count // 0')" == "1" ]] &&
		grep -q 'event=suppressed issue=#507 repo=test/repo blocker=#401 suppressed=1' "$LOGFILE"; then
		print_result "durable defer: bodiless candidate snapshot suppresses unchanged overlap" 0
	else
		print_result "durable defer: bodiless candidate snapshot suppresses unchanged overlap" 1 "(state=${status_json})"
	fi
else
	print_result "durable defer: bodiless candidate snapshot suppresses unchanged overlap" 1 \
		"(woke: $(_footprint_defer_status_json "507" "test/repo"))"
fi

# =============================================================================
# Test 21 — an unreadable candidate falls through without ending the defer
# =============================================================================
MOCK_CANDIDATE_FAIL=1
export MOCK_CANDIDATE_FAIL
if _footprint_defer_should_suppress "507" "test/repo" "$snapshot_json"; then
	print_result "durable defer: unreadable candidate falls through to live check" 1 "(unsafe suppression)"
elif [[ "$(_footprint_defer_status_json "507" "test/repo" | jq -r '.active')" == "true" ]]; then
	print_result "durable defer: unreadable candidate falls through to live check" 0
else
	print_result "durable defer: unreadable candidate falls through to live check" 1 "(defer was tombstoned)"
fi
unset MOCK_CANDIDATE_FAIL

# =============================================================================
# Test 22 — a candidate edit read from the issue wakes the defer
# =============================================================================
MOCK_CANDIDATE_PATH=.agents/scripts/other.sh
export MOCK_CANDIDATE_PATH
if _footprint_defer_should_suppress "507" "test/repo" "$snapshot_json"; then
	print_result "durable defer: fetched candidate edit wakes reconsideration" 1 "(still suppressed)"
elif [[ "$(_footprint_defer_status_json "507" "test/repo" | jq -r '.wake_reason')" == "candidate_footprint_changed" ]]; then
	print_result "durable defer: fetched candidate edit wakes reconsideration" 0
else
	print_result "durable defer: fetched candidate edit wakes reconsideration" 1 \
		"(state=$(_footprint_defer_status_json "507" "test/repo"))"
fi
unset MOCK_CANDIDATE_PATH

# =============================================================================
# Test 23 — a blocker that became a coordinator hands back to the live check,
# which owns the parent-task/no-auto-dispatch footprint exclusions
# =============================================================================
_footprint_defer_record_overlap "508" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
MOCK_BLOCKER_EXTRA_LABEL=parent-task
export MOCK_BLOCKER_EXTRA_LABEL
if _footprint_defer_should_suppress "508" "test/repo" "$snapshot_json"; then
	print_result "durable defer: coordinator blocker wakes live check" 1 "(still suppressed)"
elif [[ "$(_footprint_defer_status_json "508" "test/repo" | jq -r '.wake_reason')" == "blocker_coordinator_released" ]]; then
	print_result "durable defer: coordinator blocker wakes live check" 0
else
	print_result "durable defer: coordinator blocker wakes live check" 1 \
		"(state=$(_footprint_defer_status_json "508" "test/repo"))"
fi
unset MOCK_BLOCKER_EXTRA_LABEL

# GH#42755: a consolidation-task blocker edits issues only, so it releases the
# defer through the same shared per-issue rule as parent-task.
_footprint_defer_record_overlap "520" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
MOCK_BLOCKER_EXTRA_LABEL=consolidation-task
export MOCK_BLOCKER_EXTRA_LABEL
if _footprint_defer_should_suppress "520" "test/repo" "$snapshot_json"; then
	print_result "durable defer: consolidation-task blocker wakes live check" 1 "(still suppressed)"
elif [[ "$(_footprint_defer_status_json "520" "test/repo" | jq -r '.wake_reason')" == "blocker_coordinator_released" ]]; then
	print_result "durable defer: consolidation-task blocker wakes live check" 0
else
	print_result "durable defer: consolidation-task blocker wakes live check" 1 \
		"(state=$(_footprint_defer_status_json "520" "test/repo"))"
fi
unset MOCK_BLOCKER_EXTRA_LABEL

# =============================================================================
# Test 23b-e (GH#40634) — the defer wake rule shares the live per-issue rule:
# claimed blockers stay suppressed with evidence and wake without it; an
# in-review blocker scoped to its PR files stays suppressed.
# =============================================================================
export AIDEVOPS_DISPATCH_LEDGER_DIR="${TEST_ROOT}/defer-ledger"
mkdir -p "$AIDEVOPS_DISPATCH_LEDGER_DIR"
defer_cand_files="$(_footprint_extract_paths "$candidate_body")"
_defer_wake_of() {
	_footprint_defer_status_json "$1" "test/repo" | jq -r '.wake_reason'
	return 0
}

# (a) claimed + no-auto-dispatch with a linked open PR stays suppressed twice.
MOCK_BLOCKER_LABEL=status:claimed
MOCK_BLOCKER_EXTRA_LABEL=no-auto-dispatch
export MOCK_DEFER_PRS='[{"number":900,"headRefName":"feature/x","body":"Resolves #401","files":[{"path":".agents/scripts/pulse-wrapper.sh"}]}]'
export MOCK_BLOCKER_LABEL MOCK_BLOCKER_EXTRA_LABEL
_footprint_defer_record_overlap "510" "test/repo" "$defer_cand_files" \
	".agents/scripts/pulse-wrapper.sh|401" "401" ".agents/scripts/pulse-wrapper.sh"
_footprint_defer_should_suppress "510" "test/repo" "$snapshot_json" && _footprint_defer_should_suppress "510" "test/repo" "$snapshot_json" && defer_rc=0 || defer_rc=1
if [[ "$defer_rc" -eq 0 && "$(_footprint_defer_status_json "510" "test/repo" | jq -r '.suppressed_count')" == "2" ]]; then
	print_result "durable defer: claimed blocker with evidence stays suppressed" 0
else
	print_result "durable defer: claimed blocker with evidence stays suppressed" 1 "(rc=${defer_rc} state=$(_footprint_defer_status_json "510" "test/repo"))"
fi

# (b) same blocker, no PR/ledger/stamp: wakes as released.
MOCK_DEFER_PRS='[]'
export MOCK_DEFER_PRS
_footprint_defer_record_overlap "511" "test/repo" "$defer_cand_files" \
	".agents/scripts/pulse-wrapper.sh|401" "401" ".agents/scripts/pulse-wrapper.sh"
if ! _footprint_defer_should_suppress "511" "test/repo" "$snapshot_json" && [[ "$(_defer_wake_of 511)" == "blocker_coordinator_released" ]]; then
	print_result "durable defer: claimed blocker without evidence wakes released" 0
else
	print_result "durable defer: claimed blocker without evidence wakes released" 1 "(state=$(_footprint_defer_status_json "511" "test/repo"))"
fi

# (c) claimed without no-auto-dispatch and no evidence also wakes.
unset MOCK_BLOCKER_EXTRA_LABEL
_footprint_defer_record_overlap "512" "test/repo" "$defer_cand_files" \
	".agents/scripts/pulse-wrapper.sh|401" "401" ".agents/scripts/pulse-wrapper.sh"
if ! _footprint_defer_should_suppress "512" "test/repo" "$snapshot_json" && [[ "$(_defer_wake_of 512)" == "blocker_coordinator_released" ]]; then
	print_result "durable defer: plain claimed blocker without evidence wakes released" 0
else
	print_result "durable defer: plain claimed blocker without evidence wakes released" 1 "(state=$(_footprint_defer_status_json "512" "test/repo"))"
fi

# (d) in-review blocker recorded with PR-scoped files stays suppressed.
MOCK_BLOCKER_LABEL=status:in-review
export MOCK_DEFER_PRS='[{"number":901,"headRefName":"feature/y","body":"Resolves #401","files":[{"path":".agents/scripts/other-scoped.sh"}]}]'
export MOCK_BLOCKER_LABEL
_footprint_defer_record_overlap "513" "test/repo" "$defer_cand_files" \
	".agents/scripts/other-scoped.sh|401" "401" ".agents/scripts/other-scoped.sh"
if _footprint_defer_should_suppress "513" "test/repo" "$snapshot_json"; then
	print_result "durable defer: PR-scoped in-review blocker stays suppressed" 0
else
	print_result "durable defer: PR-scoped in-review blocker stays suppressed" 1 "(state=$(_footprint_defer_status_json "513" "test/repo"))"
fi

# (e) GH#40873: in-review blocker that no open PR references wakes released.
export MOCK_DEFER_PRS='[]'
_footprint_defer_record_overlap "514" "test/repo" "$defer_cand_files" \
	".agents/scripts/pulse-wrapper.sh|401" "401" ".agents/scripts/pulse-wrapper.sh"
if ! _footprint_defer_should_suppress "514" "test/repo" "$snapshot_json" && [[ "$(_defer_wake_of 514)" == "blocker_review_released" ]]; then
	print_result "durable defer: unreferenced in-review blocker wakes review-released" 0
else
	print_result "durable defer: unreferenced in-review blocker wakes review-released" 1 "(state=$(_footprint_defer_status_json "514" "test/repo"))"
fi

# (f) GH#41177: a deferred candidate that declares it replaces the in-review
# blocker's only linked PR wakes; (d) is the control without a declaration.
export MOCK_DEFER_PRS='[{"number":901,"headRefName":"feature/y","body":"Resolves #401","files":[{"path":".agents/scripts/other-scoped.sh"}]}]'
replacing_json=$(jq -cn --arg body "${candidate_body}"$'\n\nReplaces the held PR #901.' '{body:$body,labels:[{"name":"auto-dispatch"}]}')
_footprint_defer_record_overlap "515" "test/repo" "$defer_cand_files" \
	".agents/scripts/other-scoped.sh|401" "401" ".agents/scripts/other-scoped.sh"
if ! _footprint_defer_should_suppress "515" "test/repo" "$replacing_json" && [[ "$(_defer_wake_of 515)" == "blocker_replaced_by_candidate" ]]; then
	print_result "durable defer: candidate replacing the blocker's PR wakes" 0
else
	print_result "durable defer: candidate replacing the blocker's PR wakes" 1 "(state=$(_footprint_defer_status_json "515" "test/repo"))"
fi
unset MOCK_BLOCKER_LABEL MOCK_BLOCKER_EXTRA_LABEL MOCK_DEFER_PRS AIDEVOPS_DISPATCH_LEDGER_DIR
PATH="$OLD_PATH"

# =============================================================================
# Test 24 — an expired defer wakes before any GitHub read
# =============================================================================
_footprint_defer_record_overlap "509" "test/repo" \
	"$(_footprint_extract_paths "$candidate_body")" "$inflight_data" "401" ".agents/scripts/pulse-wrapper.sh"
state_path=$(_footprint_defer_state_path "test/repo" "509")
state_json=$(_footprint_defer_read_json "$state_path")
_footprint_defer_write_json "$state_path" "$(printf '%s' "$state_json" | jq -c '.expires_at = 0')"
MOCK_GH_CALL_LOG="${TEST_ROOT}/gh-calls-expired.log"
export MOCK_GH_CALL_LOG
: >"$MOCK_GH_CALL_LOG"
if _footprint_defer_should_suppress "509" "test/repo" "$snapshot_json"; then
	print_result "durable defer: expiry wakes without GitHub reads" 1 "(still suppressed)"
elif [[ "$(_footprint_defer_status_json "509" "test/repo" | jq -r '.wake_reason')" == "cooldown_expired" && ! -s "$MOCK_GH_CALL_LOG" ]]; then
	print_result "durable defer: expiry wakes without GitHub reads" 0
else
	print_result "durable defer: expiry wakes without GitHub reads" 1 "(calls: $(tr '\n' ';' <"$MOCK_GH_CALL_LOG"))"
fi
unset MOCK_GH_CALL_LOG
PATH="$OLD_PATH"

# =============================================================================
# GH#32977 — same-batch footprint reservations
# =============================================================================
# Each production candidate runs in its own dispatch subshell with a cold
# footprint cache, and a just-launched worker is not yet visible through
# GitHub labels. Model that with a gh stub that reports no active issues
# unless MOCK_QUEUED_JSON is set, and reset the in-process cache per call.
BATCH_BIN="${TEST_ROOT}/batch-bin"
mkdir -p "$BATCH_BIN"
cat >"${BATCH_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
label=""
while [[ "$#" -gt 0 ]]; do
	[[ "${1:-}" == "--label" ]] && { shift; label="${1:-}"; }
	shift || true
done
if [[ "$label" == "status:queued" && -n "${MOCK_QUEUED_JSON:-}" ]]; then
	printf '%s\n' "$MOCK_QUEUED_JSON"
else
	printf '[]\n'
fi
MOCK_GH
chmod +x "${BATCH_BIN}/gh"
export PATH="${BATCH_BIN}:$OLD_PATH"
_FOOTPRINT_RESERVATION_DIR="${TEST_ROOT}/footprint-reservations"
_FOOTPRINT_DEFER_STATE_DIR="${TEST_ROOT}/footprint-defers-batch"

batch_check() {
	local issue="$1"
	local body="$2"
	local rc=0
	_FOOTPRINT_CACHE_REPO=""
	_FOOTPRINT_CACHE_DATA=""
	_FOOTPRINT_CACHE_EPOCH=0
	BATCH_SIGNAL=$(_footprint_check_overlap "$issue" "batch/repo" "$body") || rc=$?
	return "$rc"
}

# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
scope_body_a='## What

Fix the engine.

### Files Scope

- `src/engine/core.ts`
- `VERSION`
- `CHANGELOG.md`

## Reference

- `src/engine/unrelated-context.ts`'
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
scope_body_b='### Files Scope

- EDIT: `src/engine/core.ts` — shared implementation file
- `VERSION`'
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
scope_body_c='### Files Scope

- `src/ui/panel.ts`
- `VERSION`
- `CHANGELOG.md`'

result=$(_footprint_extract_paths "$scope_body_a")
# Match the helper's locale-dependent sort order.
expected=$(printf '%s\n' CHANGELOG.md VERSION src/engine/core.ts | sort -u)
if [[ "$result" == "$expected" ]]; then
	print_result "extract_paths: canonical Files Scope list items are declared footprint" 0
else
	print_result "extract_paths: canonical Files Scope list items are declared footprint" 1 "(got: ${result})"
fi

BATCH_SIGNAL=""
if ! batch_check 600 "$scope_body_a"; then
	print_result "batch: first candidate launches and reserves its footprint" 0
else
	print_result "batch: first candidate launches and reserves its footprint" 1 "(signal=${BATCH_SIGNAL})"
fi

BATCH_SIGNAL=""
if batch_check 601 "$scope_body_b" && [[ "$BATCH_SIGNAL" == *"issue=#600"* && "$BATCH_SIGNAL" == *"src/engine/core.ts"* ]]; then
	print_result "batch: second candidate sharing an implementation file is deferred" 0
else
	print_result "batch: second candidate sharing an implementation file is deferred" 1 "(signal=${BATCH_SIGNAL})"
fi

BATCH_SIGNAL=""
if ! batch_check 602 "$scope_body_c"; then
	print_result "batch: version/changelog-only overlap still launches in parallel" 0
else
	print_result "batch: version/changelog-only overlap still launches in parallel" 1 "(signal=${BATCH_SIGNAL})"
fi

# A failed launch for #600 releases its reservation, so #601 can proceed.
footprint_release_reservation "batch/repo" 600 0
BATCH_SIGNAL=""
if ! batch_check 601 "$scope_body_b"; then
	print_result "batch: failed launch releases its reservation" 0
else
	print_result "batch: failed launch releases its reservation" 1 "(signal=${BATCH_SIGNAL})"
fi

# A release scoped to a later attempt must not drop an earlier reservation.
footprint_release_reservation "batch/repo" 601 "$(($(date +%s) + 60))"
BATCH_SIGNAL=""
if batch_check 603 "$scope_body_b" && [[ "$BATCH_SIGNAL" == *"issue=#601"* ]]; then
	print_result "batch: release scoped to a later attempt keeps the live reservation" 0
else
	print_result "batch: release scoped to a later attempt keeps the live reservation" 1 "(signal=${BATCH_SIGNAL})"
fi

# Once #601 is visible as status:queued, live label evidence supersedes the
# reservation (stamped, not yet removed) while still deferring overlaps.
MOCK_QUEUED_JSON=$(jq -cn --arg body "$scope_body_b" '[{number:601,body:$body,labels:[{name:"status:queued"}]}]')
export MOCK_QUEUED_JSON
reservation_key=$(_footprint_reservation_repo_key "batch/repo")
reservation_601="${_FOOTPRINT_RESERVATION_DIR}/${reservation_key}-601.json"
BATCH_SIGNAL=""
if batch_check 604 "$scope_body_b" && [[ "$BATCH_SIGNAL" == *"issue=#601"* ]] &&
	jq -e '.superseded_at > 0' "$reservation_601" >/dev/null 2>&1; then
	print_result "batch: status:queued evidence supersedes the reservation and still blocks" 0
else
	print_result "batch: status:queued evidence supersedes the reservation and still blocks" 1 "(signal=${BATCH_SIGNAL})"
fi
unset MOCK_QUEUED_JSON

# A caller whose live read predates the labels still sees the superseded
# reservation during the grace window.
BATCH_SIGNAL=""
if batch_check 606 "$scope_body_b" && [[ "$BATCH_SIGNAL" == *"issue=#601"* ]]; then
	print_result "batch: stale live read still sees a superseded reservation in grace" 0
else
	print_result "batch: stale live read still sees a superseded reservation in grace" 1 "(signal=${BATCH_SIGNAL})"
fi

# After the grace window, the next caller with live evidence retires it.
jq -c '.superseded_at = 1' "$reservation_601" >"${reservation_601}.tmp" && mv -f "${reservation_601}.tmp" "$reservation_601"
MOCK_QUEUED_JSON=$(jq -cn --arg body "$scope_body_b" '[{number:601,body:$body,labels:[{name:"status:queued"}]}]')
export MOCK_QUEUED_JSON
BATCH_SIGNAL=""
if batch_check 607 "$scope_body_b" && [[ "$BATCH_SIGNAL" == *"issue=#601"* ]] && [[ ! -e "$reservation_601" ]]; then
	print_result "batch: superseded reservation is retired after the grace window" 0
else
	print_result "batch: superseded reservation is retired after the grace window" 1 "(signal=${BATCH_SIGNAL})"
fi
unset MOCK_QUEUED_JSON

# Expired reservations never block.
reservation_file="${_FOOTPRINT_RESERVATION_DIR}/${reservation_key}-602.json"
jq -c '.expires_at = 0' "$reservation_file" >"${reservation_file}.tmp" && mv -f "${reservation_file}.tmp" "$reservation_file"
# shellcheck disable=SC2016 # Markdown backticks are literal fixture content.
panel_body='### Files Scope

- `src/ui/panel.ts`'
BATCH_SIGNAL=""
if ! batch_check 605 "$panel_body" && [[ ! -e "$reservation_file" ]]; then
	print_result "batch: expired reservation is pruned and does not block" 0
else
	print_result "batch: expired reservation is pruned and does not block" 1 "(signal=${BATCH_SIGNAL})"
fi
PATH="$OLD_PATH"

# =============================================================================
# GH#33522: WordPress changelog/readme and case-insensitive low-info basenames
# =============================================================================
wp_candidate=$(printf '%s\n' changelog.txt readme.txt Changelog.md src/plugin.php)
wp_inflight=$(printf '%s\n' 'changelog.txt|700' 'readme.txt|700' 'Changelog.md|700' 'src/other.php|700')
if ! _footprint_find_overlap "$wp_candidate" "$wp_inflight" >/dev/null; then
	print_result "low-info: changelog.txt/readme.txt/Changelog.md-only overlap does not block" 0
else
	print_result "low-info: changelog.txt/readme.txt/Changelog.md-only overlap does not block" 1
fi

wp_inflight_impl=$(printf '%s\n' 'changelog.txt|701' 'src/plugin.php|701')
wp_overlap=$(_footprint_find_overlap "$wp_candidate" "$wp_inflight_impl" || true)
if [[ "$wp_overlap" == $'701\tsrc/plugin.php' ]]; then
	print_result "low-info: shared implementation file still blocks alongside changelog.txt" 0
else
	print_result "low-info: shared implementation file still blocks alongside changelog.txt" 1 "(got: ${wp_overlap})"
fi

readme_candidate=$(printf '%s\n' README.md src/a.php)
readme_inflight=$(printf '%s\n' 'README.md|702')
if _footprint_find_overlap "$readme_candidate" "$readme_inflight" >/dev/null; then
	print_result "low-info: README.md still blocks by default" 0
else
	print_result "low-info: README.md still blocks by default" 1
fi

OLD_REPOS_JSON="${REPOS_JSON:-}"
REPOS_JSON="${TEST_ROOT}/repos-low-info.json"
jq -n '{initialized_repos: [
	{slug: "wp/plugin", footprint_low_info_paths: ["README.md", "bad name", 3]},
	{slug: "other/repo"}
]}' >"$REPOS_JSON"
export REPOS_JSON
wp_repo_extra=$(_footprint_repo_low_info_basenames "wp/plugin")
other_repo_extra=$(_footprint_repo_low_info_basenames "other/repo")
if [[ "$wp_repo_extra" == "README.md " && -z "$other_repo_extra" ]] &&
	! _footprint_find_overlap "$readme_candidate" "$readme_inflight" "$wp_repo_extra" >/dev/null; then
	print_result "low-info: repos.json footprint_low_info_paths opts README.md in per repo" 0
else
	print_result "low-info: repos.json footprint_low_info_paths opts README.md in per repo" 1 "(wp='${wp_repo_extra}' other='${other_repo_extra}')"
fi
if [[ -n "$OLD_REPOS_JSON" ]]; then
	REPOS_JSON="$OLD_REPOS_JSON"
else
	unset REPOS_JSON
fi

# =============================================================================
# Summary
# =============================================================================
# GH#33616: production's in-process result path retains empty and populated
# repo snapshots while checking new reservations on every candidate.
cache_test_rc=0
(
	fetch_log="${TEST_ROOT}/inflight-fetches.log"
	fetch_json='[]'
	_FOOTPRINT_CACHE_REPO=""
	_FOOTPRINT_CACHE_EPOCH=0
	_footprint_fetch_active_issues() {
		local repo_slug="$1"
		printf '%s\n' "$repo_slug" >>"$fetch_log"
		printf '%s\n' "$fetch_json"
		return 0
	}
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	cache_body='- EDIT: `src/cache.ts`'
	cache_signal=""
	_footprint_check_overlap 810 perf/repo "$cache_body" cache_signal && exit 1
	[[ -z "$cache_signal" && "$_FOOTPRINT_CACHE_REPO" == perf/repo ]] || exit 1
	# Empty cache still hits, but the first candidate's atomic reservation blocks.
	_footprint_check_overlap 811 perf/repo "$cache_body" cache_signal || exit 1
	# BSD wc pads counts with spaces, so compare arithmetically.
	[[ "$cache_signal" == *issue=#810* && $(wc -l <"$fetch_log") -eq 1 ]] || exit 1
	# Expiration forces a live read and finds a newly active footprint.
	_FOOTPRINT_CACHE_EPOCH=0
	# shellcheck disable=SC2016 # Literal Markdown inside JSON.
	fetch_json='[{"number":812,"body":"- EDIT: `src/live.ts`","labels":[]}]'
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	live_body='- EDIT: `src/live.ts`'
	_footprint_check_overlap 813 perf/repo "$live_body" cache_signal || exit 1
	[[ "$cache_signal" == *issue=#812* && $(wc -l <"$fetch_log") -eq 2 ]] || exit 1
	# Excluding self is applied per candidate, not persisted in the repo snapshot.
	inflight_result=""
	_footprint_get_inflight perf/repo 812 inflight_result
	[[ -z "$inflight_result" ]] || exit 1
	_footprint_get_inflight perf/repo 813 inflight_result
	[[ "$inflight_result" == 'src/live.ts|812' && $(wc -l <"$fetch_log") -eq 2 ]] || exit 1
	_footprint_get_inflight other/repo '' inflight_result
	[[ $(wc -l <"$fetch_log") -eq 3 ]] || exit 1
) || cache_test_rc=1
print_result "in-process cache: empty hits, live reservations, TTL, self exclusion and repo isolation" "$cache_test_rc"

# GH#35237 — shared wildcard patterns do not overlap; concrete paths still do
wild_inflight=$'data/log/*/*/*.jsonl|900\nsrc/shared.ts|900'
if _footprint_find_overlap $'data/log/*/*/*.jsonl' "$wild_inflight" >/dev/null; then
	print_result "find_overlap: shared wildcard pattern does not block" 1
else
	print_result "find_overlap: shared wildcard pattern does not block" 0
fi
if wild_out=$(_footprint_find_overlap $'data/log/*/*/*.jsonl\nsrc/shared.ts' "$wild_inflight") && [[ "$wild_out" == $'900\tsrc/shared.ts' ]]; then
	print_result "find_overlap: concrete path still blocks beside wildcard" 0
else
	print_result "find_overlap: concrete path still blocks beside wildcard" 1 "(got: ${wild_out:-none})"
fi

# GH#41583 — a bare directory in Files Scope is not a file claim
dir_root="${TEST_ROOT}/dir-checkout"
mkdir -p "${dir_root}/todo/x"
dir_log="${TEST_ROOT}/dir-ignored.log"
: >"$dir_log"
if LOGFILE="$dir_log" _footprint_find_overlap 'todo/x' 'todo/x|910' '' 911 "$dir_root" >/dev/null; then
	print_result "find_overlap: existing directory token does not block" 1
else
	print_result "find_overlap: existing directory token does not block" 0
fi
if grep -q 'footprint-directory-ignored issue=#910 path=todo/x' "$dir_log" &&
	grep -q 'footprint-directory-ignored issue=#911 path=todo/x' "$dir_log"; then
	print_result "find_overlap: directory skip is logged" 0
else
	print_result "find_overlap: directory skip is logged" 1 "(log: $(cat "$dir_log"))"
fi
if _footprint_find_overlap 'todo/x/' 'todo/x/|912' >/dev/null; then
	print_result "find_overlap: trailing-slash token does not block" 1
else
	print_result "find_overlap: trailing-slash token does not block" 0
fi
if _footprint_find_overlap $'todo/y\ntodo/y/a.md' $'todo/y|913\ntodo/y/b.md|913' >/dev/null; then
	print_result "find_overlap: extensionless strict prefix does not block" 1
else
	print_result "find_overlap: extensionless strict prefix does not block" 0
fi
if dir_out=$(_footprint_find_overlap 'todo/x/a.md' 'todo/x/a.md|914' '' '' "$dir_root") && [[ "$dir_out" == $'914\ttodo/x/a.md' ]]; then
	print_result "find_overlap: identical file under directory still blocks" 0
else
	print_result "find_overlap: identical file under directory still blocks" 1 "(got: ${dir_out:-none})"
fi

# GH#42755 — an in-flight consolidation-task inlines its parent's Files Scope
# but edits issues only, so it reserves nothing; the same body without the
# label (an ordinary implementation issue) still blocks.
consolidation_test_rc=0
(
	_FOOTPRINT_CACHE_REPO=""
	_FOOTPRINT_CACHE_EPOCH=0
	fetch_json=""
	_footprint_fetch_active_issues() {
		printf '%s\n' "$fetch_json"
		return 0
	}
	inlined_body=$'## Consolidation target: #820\n\nplanning-only: this task edits GitHub issues, not repository files; parent Files Scope defects below do not apply.\n\n## Parent body (verbatim)\n\n### Files Scope\n\n- EDIT: src/components/OrderActions.tsx\n'
	fetch_json=$(jq -cn --arg body "$inlined_body" \
		'[{number:821,body:$body,labels:[{name:"status:in-progress"},{name:"consolidation-task"}]}]')
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	candidate='- EDIT: `src/components/OrderActions.tsx`'
	# Not named "signal": _footprint_emit_overlap's local would shadow it.
	cons_signal=""
	_footprint_check_overlap 822 cons/repo "$candidate" cons_signal && exit 1
	[[ -z "$cons_signal" ]] || exit 1
	# Control: identical body and file, no consolidation-task label.
	_FOOTPRINT_CACHE_REPO=""
	_FOOTPRINT_CACHE_EPOCH=0
	fetch_json=$(jq -cn --arg body "$inlined_body" \
		'[{number:823,body:$body,labels:[{name:"status:in-progress"}]}]')
	_footprint_check_overlap 824 ctrl/repo "$candidate" cons_signal || exit 1
	[[ "$cons_signal" == *issue=#823* ]] || exit 1
) || consolidation_test_rc=1
print_result "inflight: consolidation-task reserves nothing; unlabeled control still blocks" "$consolidation_test_rc"

# GH#42895 — Cloudron upstream monitor findings are not deadlocked behind an
# in-review blocker whose linked PR(s) are parked on release-approval-required
# + hold-for-review past the r924 settle grace window. Fresh holds, missing
# labels, mixed linked PRs, and non-monitor candidates still block.
release_hold_test_rc=0
(
	HOLD_BIN="${TEST_ROOT}/release-hold-bin"
	mkdir -p "$HOLD_BIN"
	cat >"${HOLD_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	printf '%s\n' "${MOCK_HOLD_PRS:-[]}"
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" == "71" ]]; then
	printf '%s\n' '{"number":71,"state":"OPEN","body":"## Files Scope\n- `Dockerfile`\n- `CloudronManifest.json`","labels":[{"name":"status:in-review"}]}'
	exit 0
fi
if [[ "$*" == *"--label status:in-review"* ]]; then
	printf '%s\n' '[{"number":71,"body":"## Files Scope\n- `Dockerfile`\n- `CloudronManifest.json`","labels":[{"name":"status:in-review"}]}]'
	exit 0
fi
printf '[]\n'
MOCK_GH
	chmod +x "${HOLD_BIN}/gh"
	PATH="${HOLD_BIN}:$OLD_PATH"
	_FOOTPRINT_RESERVATION_DIR="${TEST_ROOT}/hold-reservations"
	_FOOTPRINT_DEFER_STATE_DIR="${TEST_ROOT}/hold-defers"
	_FOOTPRINT_RELEASE_HOLD_GRACE_SECONDS=3600
	LOGFILE="${TEST_ROOT}/hold-footprint.log"
	: >"$LOGFILE"

	# shellcheck disable=SC2016 # Literal Markdown declaration.
	monitor_body=$'<!-- aidevops:cloudron-package-monitor upstream-v0.9.23 -->\n\n### Files Scope\n- `Dockerfile`\n- `CloudronManifest.json`'
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	compat_body=$'<!-- aidevops:cloudron-package-monitor compatibility-1234567890 -->\n\n### Files Scope\n- `Dockerfile`\n- `CloudronManifest.json`'
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	secondary_body=$'<!-- aidevops:cloudron-package-monitor secondary-upstream-org/dashboard-2.1.0 -->\n\n### Files Scope\n- `Dockerfile`\n- `CloudronManifest.json`'
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	plain_body=$'### Files Scope\n- `Dockerfile`\n- `CloudronManifest.json`'
	fresh_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	old_ts="2020-01-01T00:00:00Z"

	hold_case() {
		local label="$1" prs="$2" candidate="$3" body="$4" want_rc="$5"
		local sig="" rc=0
		export MOCK_HOLD_PRS="$prs"
		_FOOTPRINT_CACHE_REPO=""
		_FOOTPRINT_CACHE_DATA=""
		_FOOTPRINT_CACHE_PR_SCOPES=""
		_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES=""
		_FOOTPRINT_CACHE_EPOCH=0
		_footprint_check_overlap "$candidate" "owner/cloudron-app" "$body" sig || rc=$?
		footprint_release_reservation "owner/cloudron-app" "$candidate" 0
		if [[ "$rc" -ne "$want_rc" ]]; then
			printf 'FAIL release-hold %s (rc=%s want=%s sig=%s)\n' "$label" "$rc" "$want_rc" "$sig" >&2
			return 1
		fi
		return 0
	}

	parked_pr=$(jq -cn --arg ts "$old_ts" '[{"number":72,"headRefName":"feature/auto-gh71","body":"Resolves #71","updatedAt":$ts,"labels":[{"name":"release-approval-required"},{"name":"hold-for-review"}],"files":[{"path":"Dockerfile"},{"path":"CloudronManifest.json"}]}]')
	fresh_pr=$(jq -cn --arg ts "$fresh_ts" '[{"number":72,"headRefName":"feature/auto-gh71","body":"Resolves #71","updatedAt":$ts,"labels":[{"name":"release-approval-required"},{"name":"hold-for-review"}],"files":[{"path":"Dockerfile"},{"path":"CloudronManifest.json"}]}]')
	missing_hold_pr=$(jq -cn --arg ts "$old_ts" '[{"number":72,"headRefName":"feature/auto-gh71","body":"Resolves #71","updatedAt":$ts,"labels":[{"name":"release-approval-required"}],"files":[{"path":"Dockerfile"},{"path":"CloudronManifest.json"}]}]')
	mixed_prs=$(jq -cn --arg old "$old_ts" --arg fresh "$fresh_ts" '[{"number":72,"headRefName":"feature/auto-gh71","body":"Resolves #71","updatedAt":$old,"labels":[{"name":"release-approval-required"},{"name":"hold-for-review"}],"files":[{"path":"Dockerfile"}]},{"number":74,"headRefName":"feature/auto-gh71-r2","body":"Resolves #71","updatedAt":$fresh,"labels":[{"name":"release-approval-required"},{"name":"hold-for-review"}],"files":[{"path":"Dockerfile"}]}]')

	hold_case "monitor finding exempts parked release hold" "$parked_pr" 80 "$monitor_body" 1 || exit 1
	grep -q 'event=footprint_release_hold_exempt issue=#80 blocker=#71 repo=owner/cloudron-app pr=#72' "$LOGFILE" || exit 1
	hold_case "compatibility finding exempts parked release hold" "$parked_pr" 86 "$compat_body" 1 || exit 1
	grep -q 'event=footprint_release_hold_exempt issue=#86 blocker=#71 repo=owner/cloudron-app pr=#72' "$LOGFILE" || exit 1
	hold_case "secondary-upstream finding exempts parked release hold" "$parked_pr" 87 "$secondary_body" 1 || exit 1
	grep -q 'event=footprint_release_hold_exempt issue=#87 blocker=#71 repo=owner/cloudron-app pr=#72' "$LOGFILE" || exit 1
	hold_case "non-monitor candidate still blocks on parked release hold" "$parked_pr" 81 "$plain_body" 0 || exit 1
	hold_case "fresh release hold still blocks monitor finding" "$fresh_pr" 82 "$monitor_body" 0 || exit 1
	hold_case "fresh release hold still blocks compatibility finding" "$fresh_pr" 88 "$compat_body" 0 || exit 1
	hold_case "missing hold-for-review label still blocks monitor finding" "$missing_hold_pr" 83 "$monitor_body" 0 || exit 1
	hold_case "mixed parked and fresh linked PRs still block monitor finding" "$mixed_prs" 84 "$monitor_body" 0 || exit 1

	# Durable defer wake path: deferred monitor and compatibility findings wake once blocker's PR is parked.
	export MOCK_HOLD_PRS="$parked_pr"
	_footprint_defer_record_overlap 85 "owner/cloudron-app" "$(_footprint_extract_paths "$monitor_body")" \
		$'Dockerfile|71\nCloudronManifest.json|71' "71" "Dockerfile"
	monitor_json=$(jq -cn --arg body "$monitor_body" '{body:$body,labels:[{"name":"auto-dispatch"}]}')
	if _footprint_defer_should_suppress 85 "owner/cloudron-app" "$monitor_json"; then
		printf 'FAIL durable defer did not wake parked release hold\n' >&2
		exit 1
	fi
	[[ "$(_footprint_defer_status_json 85 "owner/cloudron-app" | jq -r '.wake_reason')" == "blocker_release_hold_parked" ]] || exit 1
	_footprint_defer_record_overlap 89 "owner/cloudron-app" "$(_footprint_extract_paths "$compat_body")" \
		$'Dockerfile|71\nCloudronManifest.json|71' "71" "Dockerfile"
	compat_json=$(jq -cn --arg body "$compat_body" '{body:$body,labels:[{"name":"auto-dispatch"}]}')
	if _footprint_defer_should_suppress 89 "owner/cloudron-app" "$compat_json"; then
		printf 'FAIL durable defer did not wake compatibility finding on parked release hold\n' >&2
		exit 1
	fi
	[[ "$(_footprint_defer_status_json 89 "owner/cloudron-app" | jq -r '.wake_reason')" == "blocker_release_hold_parked" ]] || exit 1

	# Cache invalidation drops the release-hold scope alongside PR scopes.
	_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES='71|72\n75|76\n'
	invalidate_footprint_cache_for_issue 71
	[[ "$(printf '%b' "$_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES")" == "75|76" ]] || exit 1
) || release_hold_test_rc=1
print_result "release-hold: Cloudron monitor finding exempts parked release-approval-required PRs; controls still block" "$release_hold_test_rc"

# GH#42971 — when every linked open PR of an in-review blocker is parked on
# hold-for-review past the 7-day grace window, low-conflict doc basenames
# (README.md) are ignored for overlap while source-file overlap still defers.
# Fresh holds, unheld PRs, mixed PRs, and source-file overlap keep blocking.
parked_hold_doc_test_rc=0
(
	DOC_HOLD_BIN="${TEST_ROOT}/parked-hold-doc-bin"
	mkdir -p "$DOC_HOLD_BIN"
	cat >"${DOC_HOLD_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	printf '%s\n' "${MOCK_DOC_HOLD_PRS:-[]}"
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" == "91" ]]; then
	printf '%s\n' '{"number":91,"state":"OPEN","body":"## Files Scope\n- `README.md`\n- `src/plugin.php`","labels":[{"name":"status:in-review"}]}'
	exit 0
fi
if [[ "$*" == *"--label status:in-review"* ]]; then
	printf '%s\n' '[{"number":91,"body":"## Files Scope\n- `README.md`\n- `src/plugin.php`","labels":[{"name":"status:in-review"}]}]'
	exit 0
fi
printf '[]\n'
MOCK_GH
	chmod +x "${DOC_HOLD_BIN}/gh"
	PATH="${DOC_HOLD_BIN}:$OLD_PATH"
	_FOOTPRINT_RESERVATION_DIR="${TEST_ROOT}/doc-hold-reservations"
	_FOOTPRINT_DEFER_STATE_DIR="${TEST_ROOT}/doc-hold-defers"
	_FOOTPRINT_PARKED_HOLD_GRACE_SECONDS=604800
	_FOOTPRINT_PARKED_HOLD_LOW_INFO_BASENAMES="README.md"
	LOGFILE="${TEST_ROOT}/doc-hold-footprint.log"
	: >"$LOGFILE"

	# shellcheck disable=SC2016 # Literal Markdown declaration.
	readme_only_candidate=$'### Files Scope\n- `README.md`\n- `src/other.php`'
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	nested_readme_candidate=$'### Files Scope\n- `docs/readme.md`\n- `src/other.php`'
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	source_overlap_candidate=$'### Files Scope\n- `README.md`\n- `src/plugin.php`'
	fresh_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	old_ts="2020-01-01T00:00:00Z"

	doc_hold_case() {
		local label="$1" prs="$2" candidate="$3" body="$4" want_rc="$5"
		local sig="" rc=0
		export MOCK_DOC_HOLD_PRS="$prs"
		_FOOTPRINT_CACHE_REPO=""
		_FOOTPRINT_CACHE_DATA=""
		_FOOTPRINT_CACHE_PR_SCOPES=""
		_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES=""
		_FOOTPRINT_CACHE_EPOCH=0
		_footprint_check_overlap "$candidate" "owner/wp-plugin" "$body" sig || rc=$?
		footprint_release_reservation "owner/wp-plugin" "$candidate" 0
		if [[ "$rc" -ne "$want_rc" ]]; then
			printf 'FAIL parked-hold-doc %s (rc=%s want=%s sig=%s)\n' "$label" "$rc" "$want_rc" "$sig" >&2
			return 1
		fi
		return 0
	}

	parked_pr_mixed=$(jq -cn --arg ts "$old_ts" '[{"number":92,"headRefName":"feature/auto-gh91","body":"Resolves #91","updatedAt":$ts,"labels":[{"name":"hold-for-review"}],"files":[{"path":"README.md"},{"path":"src/plugin.php"}]}]')
	parked_pr_readme_only=$(jq -cn --arg ts "$old_ts" '[{"number":92,"headRefName":"feature/auto-gh91","body":"Resolves #91","updatedAt":$ts,"labels":[{"name":"hold-for-review"}],"files":[{"path":"README.md"}]}]')
	parked_pr_nested_readme=$(jq -cn --arg ts "$old_ts" '[{"number":92,"headRefName":"feature/auto-gh91","body":"Resolves #91","updatedAt":$ts,"labels":[{"name":"hold-for-review"}],"files":[{"path":"docs/readme.md"},{"path":"src/plugin.php"}]}]')
	fresh_pr=$(jq -cn --arg ts "$fresh_ts" '[{"number":92,"headRefName":"feature/auto-gh91","body":"Resolves #91","updatedAt":$ts,"labels":[{"name":"hold-for-review"}],"files":[{"path":"README.md"},{"path":"src/plugin.php"}]}]')
	unheld_old_pr=$(jq -cn --arg ts "$old_ts" '[{"number":92,"headRefName":"feature/auto-gh91","body":"Resolves #91","updatedAt":$ts,"labels":[],"files":[{"path":"README.md"},{"path":"src/plugin.php"}]}]')
	mixed_linked_prs=$(jq -cn --arg old "$old_ts" --arg fresh "$fresh_ts" '[{"number":92,"headRefName":"feature/auto-gh91","body":"Resolves #91","updatedAt":$old,"labels":[{"name":"hold-for-review"}],"files":[{"path":"README.md"}]},{"number":93,"headRefName":"feature/auto-gh91-r2","body":"Resolves #91","updatedAt":$fresh,"labels":[{"name":"hold-for-review"}],"files":[{"path":"README.md"}]}]')

	doc_hold_case "README-only overlap with parked hold+source PR dispatches" "$parked_pr_mixed" 100 "$readme_only_candidate" 1 || exit 1
	grep -q 'event=footprint_parked_hold_doc_exempt issue=#91 repo=owner/wp-plugin pr=#92 remaining_files=1' "$LOGFILE" || exit 1
	doc_hold_case "README-only overlap with parked README-only PR dispatches" "$parked_pr_readme_only" 101 "$readme_only_candidate" 1 || exit 1
	grep -q 'event=footprint_parked_hold_doc_exempt issue=#91 repo=owner/wp-plugin pr=#92 remaining_files=0' "$LOGFILE" || exit 1
	doc_hold_case "nested case-insensitive readme overlap with parked PR dispatches" "$parked_pr_nested_readme" 102 "$nested_readme_candidate" 1 || exit 1
	doc_hold_case "source-file overlap with parked hold PR still blocks" "$parked_pr_mixed" 103 "$source_overlap_candidate" 0 || exit 1
	doc_hold_case "fresh hold-for-review PR still blocks README overlap" "$fresh_pr" 104 "$readme_only_candidate" 0 || exit 1
	doc_hold_case "unheld stale PR still blocks README overlap" "$unheld_old_pr" 105 "$readme_only_candidate" 0 || exit 1
	doc_hold_case "mixed parked and fresh linked PRs still block README overlap" "$mixed_linked_prs" 106 "$readme_only_candidate" 0 || exit 1

	# Durable defer wake path (README-only PR becomes parked -> wakes with blocker_parked_hold_doc_exempt).
	export MOCK_DOC_HOLD_PRS="$parked_pr_readme_only"
	_footprint_defer_record_overlap 107 "owner/wp-plugin" "$(_footprint_extract_paths "$readme_only_candidate")" \
		$'README.md|91' "91" "README.md"
	cand_json=$(jq -cn --arg body "$readme_only_candidate" '{body:$body,labels:[{"name":"auto-dispatch"}]}')
	if _footprint_defer_should_suppress 107 "owner/wp-plugin" "$cand_json"; then
		printf 'FAIL durable defer did not wake README-only parked hold\n' >&2
		exit 1
	fi
	[[ "$(_footprint_defer_status_json 107 "owner/wp-plugin" | jq -r '.wake_reason')" == "blocker_parked_hold_doc_exempt" ]] || exit 1

	# Durable defer wake path (README + source PR becomes parked -> footprint hash changes and wakes candidate).
	export MOCK_DOC_HOLD_PRS="$parked_pr_mixed"
	_footprint_defer_record_overlap 108 "owner/wp-plugin" "$(_footprint_extract_paths "$readme_only_candidate")" \
		$'README.md|91\nsrc/plugin.php|91' "91" "README.md"
	if _footprint_defer_should_suppress 108 "owner/wp-plugin" "$cand_json"; then
		printf 'FAIL durable defer did not wake mixed parked hold after README stripped\n' >&2
		exit 1
	fi
	[[ "$(_footprint_defer_status_json 108 "owner/wp-plugin" | jq -r '.wake_reason')" == "blocker_footprint_changed" ]] || exit 1
) || parked_hold_doc_test_rc=1
print_result "parked-hold-doc: parked hold-for-review PRs exempt README.md overlap while source and fresh/unheld controls still block" "$parked_hold_doc_test_rc"

# GH#43147 — in-review blocker A (#131) whose open PR overlaps candidate B's
# Files Scope, and which is natively blocked by B (#140), must not defer B:
# the live check exempts A and a durable defer wakes with
# blocker_awaits_candidate. The native read is memoised per blocker; an
# unrelated candidate and an unavailable lookup still defer.
awaits_test_rc=0
(
	AWAITS_BIN="${TEST_ROOT}/awaits-bin"
	mkdir -p "$AWAITS_BIN"
	cat >"${AWAITS_BIN}/gh" <<'MOCK_GH'
#!/usr/bin/env bash
if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
	printf 'x\n' >>"${MOCK_AWAITS_GRAPHQL_LOG}"
	[[ "${MOCK_AWAITS_GRAPHQL_FAIL:-0}" == "1" ]] && exit 1
	[[ "$*" == *"number=131"* ]] || { printf '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[]}}}}}\n'; exit 0; }
	printf '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"number":140,"state":"OPEN","repository":{"nameWithOwner":"owner/cloudron-pkg"}},{"number":139,"state":"CLOSED","repository":{"nameWithOwner":"owner/cloudron-pkg"}}]}}}},"rateLimit":{"cost":1}}\n'
	exit 0
fi
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	printf '%s\n' '[{"number":132,"headRefName":"feature/auto-gh131","body":"Resolves #131","labels":[],"files":[{"path":"Dockerfile"},{"path":"test/package-test.sh"}]}]'
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" == "131" ]]; then
	printf '%s\n' '{"number":131,"state":"OPEN","body":"## Files Scope\n- `CloudronManifest.json`","labels":[{"name":"status:in-review"}]}'
	exit 0
fi
if [[ "$*" == *"--label status:in-review"* ]]; then
	printf '%s\n' '[{"number":131,"body":"## Files Scope\n- `CloudronManifest.json`","labels":[{"name":"status:in-review"}]}]'
	exit 0
fi
printf '[]\n'
MOCK_GH
	chmod +x "${AWAITS_BIN}/gh"
	PATH="${AWAITS_BIN}:$OLD_PATH"
	export MOCK_AWAITS_GRAPHQL_LOG="${TEST_ROOT}/awaits-graphql.log"
	: >"$MOCK_AWAITS_GRAPHQL_LOG"
	_FOOTPRINT_RESERVATION_DIR="${TEST_ROOT}/awaits-reservations"
	_FOOTPRINT_DEFER_STATE_DIR="${TEST_ROOT}/awaits-defers"
	LOGFILE="${TEST_ROOT}/awaits-footprint.log"
	: >"$LOGFILE"
	# shellcheck disable=SC2016 # Literal Markdown declaration.
	fix_body=$'### Files Scope\n- `Dockerfile`\n- `test/package-test.sh`'

	awaits_case() {
		local label="$1" candidate="$2" want_rc="$3"
		local sig="" rc=0
		_FOOTPRINT_CACHE_REPO=""
		_FOOTPRINT_CACHE_DATA=""
		_FOOTPRINT_CACHE_REVIEW_ISSUES=""
		_FOOTPRINT_CACHE_EPOCH=0
		_footprint_check_overlap "$candidate" "owner/cloudron-pkg" "$fix_body" sig || rc=$?
		footprint_release_reservation "owner/cloudron-pkg" "$candidate" 0
		if [[ "$rc" -ne "$want_rc" ]]; then
			printf 'FAIL awaits %s (rc=%s want=%s sig=%s)\n' "$label" "$rc" "$want_rc" "$sig" >&2
			return 1
		fi
		return 0
	}

	awaits_case "candidate the blocker awaits is not deferred" 140 1 || exit 1
	grep -q 'event=footprint_awaits_candidate_exempt issue=#140 blocker=#131 repo=owner/cloudron-pkg' "$LOGFILE" || exit 1
	awaits_case "second candidate check reuses the memoised native read" 140 1 || exit 1
	awaits_case "unrelated candidate is still deferred" 141 0 || exit 1
	[[ "$(grep -c x "$MOCK_AWAITS_GRAPHQL_LOG")" == "1" ]] || {
		printf 'FAIL awaits native read not memoised (calls=%s)\n' "$(grep -c x "$MOCK_AWAITS_GRAPHQL_LOG")" >&2
		exit 1
	}

	# Fail-closed: an unavailable native lookup keeps the reservation.
	_FOOTPRINT_NATIVE_BLOCKERS_MEMO=""
	export MOCK_AWAITS_GRAPHQL_FAIL=1
	awaits_case "unavailable native lookup still defers" 140 0 || exit 1
	unset MOCK_AWAITS_GRAPHQL_FAIL

	# Durable defer recorded before the fix wakes with blocker_awaits_candidate.
	_FOOTPRINT_NATIVE_BLOCKERS_MEMO=""
	_footprint_defer_record_overlap 140 "owner/cloudron-pkg" "$(_footprint_extract_paths "$fix_body")" \
		$'Dockerfile|131\ntest/package-test.sh|131' "131" "Dockerfile,test/package-test.sh"
	cand_json=$(jq -cn --arg body "$fix_body" '{body:$body,labels:[{"name":"auto-dispatch"}]}')
	if _footprint_defer_should_suppress 140 "owner/cloudron-pkg" "$cand_json"; then
		printf 'FAIL awaits durable defer still suppressed\n' >&2
		exit 1
	fi
	[[ "$(_footprint_defer_status_json 140 "owner/cloudron-pkg" | jq -r '.wake_reason')" == "blocker_awaits_candidate" ]] || exit 1
	grep -q 'event=wake issue=#140 repo=owner/cloudron-pkg blocker=#131 wake_reason=blocker_awaits_candidate' "$LOGFILE" || exit 1

	# Control: a defer for a candidate the blocker does not await stays suppressed.
	_footprint_defer_record_overlap 141 "owner/cloudron-pkg" "$(_footprint_extract_paths "$fix_body")" \
		$'Dockerfile|131\ntest/package-test.sh|131' "131" "Dockerfile,test/package-test.sh"
	_footprint_defer_should_suppress 141 "owner/cloudron-pkg" "$cand_json" || exit 1
) || awaits_test_rc=1
print_result "awaits-candidate: in-review blocker natively blocked by the candidate does not defer it; controls still block" "$awaits_test_rc"

echo ""
echo "Tests: ${TESTS_RUN} run, ${TESTS_FAILED} failed"
if [[ "$TESTS_FAILED" -gt 0 ]]; then
	exit 1
fi
exit 0
