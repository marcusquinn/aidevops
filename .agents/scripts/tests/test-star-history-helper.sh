#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression tests for deterministic static star-history generation.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
HELPER="$REPO_ROOT/.agents/scripts/star-history-helper.sh"
CONTENT_VALIDATOR="$REPO_ROOT/.agents/scripts/routine-pr-content.py"
STAR_WORKFLOW="$REPO_ROOT/.github/workflows/star-history.yml"
WORKFLOW="$REPO_ROOT/.github/workflows/update-star-history.yml"
REUSABLE_WORKFLOW="$REPO_ROOT/.github/workflows/star-history-reusable.yml"
CALLER_TEMPLATE="$REPO_ROOT/.agents/templates/workflows/star-history-caller.yml"
DOCS_WORKFLOW="$REPO_ROOT/.github/workflows/update-website-docs.yml"
COMMITTED_CHART="$REPO_ROOT/docs/assets/star-history.svg"
TESTS_RUN=0
TESTS_FAILED=0
TEMP_DIR=""

cleanup() {
	if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
		rm -rf "$TEMP_DIR"
	fi
	return 0
}

trap cleanup EXIT

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s\n     %s\n' "$name" "$detail"
	return 0
}

assert_contains() {
	local name="$1"
	local file="$2"
	local pattern="$3"
	if grep -Fq -- "$pattern" "$file"; then
		pass "$name"
		return 0
	fi
	fail "$name" "missing pattern: $pattern"
	return 0
}

assert_not_contains() {
	local name="$1"
	local file="$2"
	local pattern="$3"
	if grep -Fq -- "$pattern" "$file"; then
		fail "$name" "unexpected pattern: $pattern"
		return 0
	fi
	pass "$name"
	return 0
}

test_deterministic_chart() {
	local temp_dir="$1"
	local fixture="$temp_dir/history.json"
	local first="$temp_dir/first.svg"
	local second="$temp_dir/second.svg"
	cat >"$fixture" <<'JSON'
["2025-11-10T06:57:07Z", "2025-11-10T13:06:08Z", "2026-01-15T09:30:00Z", "2026-07-23T12:00:00Z"]
JSON
	bash "$HELPER" render --repo marcusquinn/aidevops --input "$fixture" --output "$first"
	bash "$HELPER" render --repo marcusquinn/aidevops --input "$fixture" --output "$second"
	if cmp -s "$first" "$second"; then
		pass "identical input produces deterministic SVG"
	else
		fail "identical input produces deterministic SVG" "rendered files differ"
	fi
	assert_contains "chart includes cumulative total" "$first" "4 stars"
	assert_contains "chart supports dark mode" "$first" "prefers-color-scheme: dark"
	assert_contains "chart has accessible description" "$first" 'aria-labelledby="title desc"'
	return 0
}

test_empty_and_single_point() {
	local temp_dir="$1"
	local empty="$temp_dir/empty.json"
	local single="$temp_dir/single.json"
	local empty_svg="$temp_dir/empty.svg"
	local single_svg="$temp_dir/single.svg"
	printf '[]\n' >"$empty"
	printf '["2026-07-23T12:00:00Z"]\n' >"$single"
	bash "$HELPER" render --repo marcusquinn/aidevops --input "$empty" --output "$empty_svg"
	bash "$HELPER" render --repo marcusquinn/aidevops --input "$single" --output "$single_svg"
	assert_contains "empty input renders a stable placeholder" "$empty_svg" "No star history available"
	assert_contains "single point renders without division errors" "$single_svg" "1 star"
	local seeded_svg="$temp_dir/seeded.svg"
	bash "$HELPER" seed --repo exampleorg/example --output "$seeded_svg"
	assert_contains "seed command creates an immediate placeholder" "$seeded_svg" "No star history available"
	return 0
}

test_safe_input_handling() {
	local temp_dir="$1"
	local fixture="$temp_dir/safe.json"
	local output="$temp_dir/safe.svg"
	printf '["2026-07-23T12:00:00Z"]\n' >"$fixture"
	if bash "$HELPER" render --repo 'owner/<script>' --input "$fixture" --output "$output" >/dev/null 2>&1; then
		fail "invalid repository labels are rejected" "unsafe slug was accepted"
	else
		pass "invalid repository labels are rejected"
	fi
	return 0
}

test_routine_content_validator() {
	local temp_dir="$1"
	local valid_svg="$temp_dir/first.svg"
	local empty_svg="$temp_dir/empty.svg"
	local single_svg="$temp_dir/single.svg"
	local payload=""
	local svg_file=""
	for svg_file in "$valid_svg" "$empty_svg" "$single_svg" "$COMMITTED_CHART"; do
		payload=$(python3 -c 'import base64,json,pathlib,sys; raw=pathlib.Path(sys.argv[1]).read_bytes(); print(json.dumps({"head":{"encoding":"base64","size":len(raw),"content":base64.b64encode(raw).decode()}}))' "$svg_file")
		if printf '%s' "$payload" | python3 "$CONTENT_VALIDATOR" --star-history-validate marcusquinn/aidevops >/dev/null 2>&1; then
			pass "routine content validator accepts $(basename "$svg_file")"
		else
			fail "routine content validator accepts $(basename "$svg_file")" "valid SVG rejected"
		fi
	done
	local tampered="$temp_dir/tampered.svg"
	sed 's|</svg>|<script>alert(1)</script></svg>|' "$valid_svg" >"$tampered"
	payload=$(python3 -c 'import base64,json,pathlib,sys; raw=pathlib.Path(sys.argv[1]).read_bytes(); print(json.dumps({"head":{"encoding":"base64","size":len(raw),"content":base64.b64encode(raw).decode()}}))' "$tampered")
	if printf '%s' "$payload" | python3 "$CONTENT_VALIDATOR" --star-history-validate marcusquinn/aidevops >/dev/null 2>&1; then
		fail "routine content validator rejects script-injected SVG" "tampered SVG accepted"
	else
		pass "routine content validator rejects script-injected SVG"
	fi
	return 0
}

test_workflow_contract() {
	# shellcheck disable=SC2016 # GitHub expression is an intentional literal contract.
	local token_contract='GH_TOKEN: ${{ secrets.SYNC_PAT }}'
	# shellcheck disable=SC2016 # GitHub expression is an intentional literal contract.
	local caller_token_contract='SYNC_PAT: ${{ secrets.SYNC_PAT }}'
	assert_contains "legacy workflow delegates to shared implementation" "$WORKFLOW" 'uses: ./.github/workflows/star-history-reusable.yml'
	assert_not_contains "legacy workflow no longer duplicates the weekly schedule" "$WORKFLOW" 'cron:'
	assert_not_contains "scheduled workflow does not pin a persistent tracking issue" "$STAR_WORKFLOW" 'tracking_issue:'
	assert_not_contains "legacy workflow does not pin a persistent tracking issue" "$WORKFLOW" 'tracking_issue:'
	assert_contains "reusable workflow emits star-history routine marker" "$REUSABLE_WORKFLOW" '<!-- aidevops:routine-pr:star-history -->'
	# shellcheck disable=SC2016 # Match runtime variables in the embedded shell literally.
	assert_not_contains "reusable workflow does not emit tracking-issue For reference" "$REUSABLE_WORKFLOW" 'For #${TRACKING_ISSUE}'
	# shellcheck disable=SC2016 # Match runtime variables in the embedded shell literally.
	assert_not_contains "reusable workflow does not query tracking issue state" "$REUSABLE_WORKFLOW" 'gh issue view "$TRACKING_ISSUE"'
	assert_contains "reusable workflow requires owner-authorised token" "$REUSABLE_WORKFLOW" "$token_contract"
	assert_contains "reusable workflow generates only the static asset" "$REUSABLE_WORKFLOW" 'git add docs/assets/star-history.svg'
	# shellcheck disable=SC2016 # Match the workflow expression literally.
	assert_contains "reusable workflow checks out default branch" "$REUSABLE_WORKFLOW" 'ref: ${{ github.event.repository.default_branch }}'
	assert_contains "reusable workflow proposes changes via wrapper" "$REUSABLE_WORKFLOW" 'gh-write-helper.sh pr create'
	# shellcheck disable=SC2016 # The runner creates this directory before the job starts.
	assert_contains "PR wrapper uses the existing runner temporary directory" "$REUSABLE_WORKFLOW" 'AIDEVOPS_TEMP_DIR: ${{ runner.temp }}'
	# shellcheck disable=SC2016 # Match runtime variables in the embedded shell literally.
	assert_contains "reusable workflow deduplicates open refresh PRs" "$REUSABLE_WORKFLOW" 'gh pr list --repo "$GITHUB_REPOSITORY" --base "$DEFAULT_BRANCH"'
	# shellcheck disable=SC2016 # Match runtime variables in the embedded shell literally.
	assert_contains "reusable workflow pushes only refresh branch" "$REUSABLE_WORKFLOW" 'git push origin "HEAD:refs/heads/$branch"'
	# shellcheck disable=SC2016 # Reject a literal default-branch push refspec.
	assert_not_contains "reusable workflow never pushes default branch" "$REUSABLE_WORKFLOW" 'HEAD:$DEFAULT_BRANCH'
	assert_not_contains "legacy workflow never pushes default branch" "$WORKFLOW" 'git push'
	assert_not_contains "reusable workflow never force pushes" "$REUSABLE_WORKFLOW" '--force'
	assert_not_contains "reusable workflow keeps caller token permissions stable" "$REUSABLE_WORKFLOW" 'pull-requests: write'
	assert_contains "PR token guidance names required PAT permission" "$REUSABLE_WORKFLOW" 'Contents and Pull requests read/write'
	assert_not_contains "caller template needs no token permission rollout" "$CALLER_TEMPLATE" 'pull-requests: write'
	assert_contains "reusable workflow uses caller repository identity" "$REUSABLE_WORKFLOW" 'GITHUB_REPOSITORY'
	assert_contains "reusable workflow declares optional SYNC_PAT" "$REUSABLE_WORKFLOW" 'required: false'
	assert_not_contains "reusable workflow no longer requires SYNC_PAT" "$REUSABLE_WORKFLOW" 'required: true'
	assert_contains "missing SYNC_PAT emits a warning" "$REUSABLE_WORKFLOW" '::warning::Star History skipped: SYNC_PAT is not set'
	assert_not_contains "missing SYNC_PAT is not an error" "$REUSABLE_WORKFLOW" '::error::SYNC_PAT'
	assert_contains "token probe exposes presence output" "$REUSABLE_WORKFLOW" 'present=false'
	local gated
	gated=$(grep -c "if: steps.token.outputs.present == 'true'" "$REUSABLE_WORKFLOW" || true)
	if [[ "$gated" -eq 4 ]]; then
		pass "all four token-using steps are gated on token presence"
	else
		fail "all four token-using steps are gated on token presence" "found $gated gated steps"
	fi
	assert_contains "caller schedules weekly refresh" "$CALLER_TEMPLATE" "cron: '17 3 * * 0'"
	assert_contains "caller maps owner-authorised token" "$CALLER_TEMPLATE" "$caller_token_contract"
	assert_contains "docs sync watches chart updates" "$DOCS_WORKFLOW" "'docs/assets/star-history.svg'"
	assert_contains "docs conversion uses the published website asset" "$DOCS_WORKFLOW" "'](/star-history.svg)'"
	assert_contains "docs sync publishes chart asset" "$DOCS_WORKFLOW" "cp docs/assets/star-history.svg website/star-history.svg"
	return 0
}

main() {
	TEMP_DIR=$(mktemp -d)
	test_deterministic_chart "$TEMP_DIR"
	test_empty_and_single_point "$TEMP_DIR"
	test_safe_input_handling "$TEMP_DIR"
	test_routine_content_validator "$TEMP_DIR"
	test_workflow_contract
	printf 'Tests run: %d, failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
