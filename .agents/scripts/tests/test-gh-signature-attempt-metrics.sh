#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#35100: resumed worker signatures must not charge historical session work.
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v sqlite3 >/dev/null || {
	printf 'sqlite3 is required\n' >&2
	exit 1
}
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT
export XDG_DATA_HOME="$TEST_TMP"
export AIDEVOPS_SESSION_ORIGIN=worker
export AIDEVOPS_SIG_SESSION_ID=parent
mkdir -p "$TEST_TMP/opencode"
DB="$TEST_TMP/opencode/opencode.db"
NOW=$(date +%s)
START=$((NOW - 300))
export AIDEVOPS_ATTEMPT_STARTED_AT="${START}123456789"

_is_opencode_runtime() { return 0; }
# shellcheck source=../gh-signature-helper-session.sh
source "$SCRIPTS_DIR/gh-signature-helper-session.sh"
# Keep the real ledger parser but isolate its storage from the runner's HOME.
_child_token_ledger_path() {
	local parent_id="$1"
	printf '%s/%s.children.tsv' "$TEST_TMP" "$parent_id"
	return 0
}

assert_eq() {
	local name="$1" expected="$2" actual="$3"
	if [[ "$expected" != "$actual" ]]; then
		printf 'FAIL %s: expected %s, got %s\n' "$name" "$expected" "$actual" >&2
		return 1
	fi
	printf 'PASS %s\n' "$name"
	return 0
}

sqlite3 "$DB" "
CREATE TABLE session (id TEXT PRIMARY KEY, time_created INTEGER);
CREATE TABLE message (session_id TEXT, time_created INTEGER, data TEXT);
INSERT INTO session VALUES ('parent', ($NOW - 864000) * 1000), ('child', ($NOW - 864000) * 1000);
INSERT INTO message VALUES
 ('parent', ($NOW - 864000) * 1000, '{\"tokens\":{\"input\":900000,\"output\":33071}}'),
 ('parent', ${START}122, '{\"tokens\":{\"input\":50,\"output\":0}}'),
 ('parent', ${START}123, '{\"tokens\":{\"input\":250,\"output\":80,\"cache\":{\"read\":100,\"write\":0}}}'),
 ('parent', ($START + 200) * 1000, '{\"tokens\":{\"input\":100,\"output\":0}}'),
 ('child', ($NOW - 864000) * 1000, '{\"tokens\":{\"input\":10000,\"output\":0}}'),
 ('child', ($START + 1) * 1000, '{\"tokens\":{\"input\":200,\"output\":0}}');
"
printf 'child\t10200\t%s\nold-external\t5000\t%s\nnew-external\t50\t%s\nmalformed\t700\tunknown\n' \
	"$((START - 100))" "$((START - 100))" "$((START + 1))" >"$TEST_TMP/parent.children.tsv"

assert_eq 'nanosecond marker becomes milliseconds' "${START}123" "$(_worker_attempt_start_ms)"
assert_eq 'worker excludes ten days and pre-boundary messages' 530 "$(_detect_session_tokens)"
assert_eq 'older issue window cannot expand attempt' 530 "$(_detect_session_tokens_with_since "$((START - 600))")"
assert_eq 'newer issue window remains narrower' 100 "$(_detect_session_tokens_with_since "$((START + 100))")"
assert_eq 'children use attempt DB window or current ledger epoch' 250 "$(_sum_child_tokens parent)"
SECONDS_USED=$(_detect_session_time)
if [[ "$SECONDS_USED" -lt 299 || "$SECONDS_USED" -gt 310 ]]; then
	printf 'FAIL attempt duration: %s\n' "$SECONDS_USED" >&2
	exit 1
fi
printf 'PASS attempt duration is five minutes, not ten days\n'

# Exercise the public producer as well as the individual metric functions.
mkdir -p "$TEST_TMP/.aidevops/.agent-workspace/tmp"
cp "$TEST_TMP/parent.children.tsv" "$TEST_TMP/.aidevops/.agent-workspace/tmp/parent.children.tsv"
SIGNATURE=$(HOME="$TEST_TMP" OPENCODE=true bash "$SCRIPTS_DIR/gh-signature-helper.sh" generate --cli OpenCode --model regression)
if [[ "$SIGNATURE" != *'780 tokens'* || "$SIGNATURE" != *'<!-- aidevops:usage:full-v1 -->'* || "$SIGNATURE" == *'10d'* ]]; then
	printf 'FAIL generated signature does not reflect attempt metrics\n' >&2
	exit 1
fi
printf 'PASS generated signature combines attempt-scoped parent and child work\n'

for marker in "$START" "${START}000" "${START}000000" "${START}000000000"; do
	export AIDEVOPS_ATTEMPT_STARTED_AT="$marker"
	assert_eq 'supported timestamp precision' "${START}000" "$(_worker_attempt_start_ms)"
done

export AIDEVOPS_ATTEMPT_STARTED_AT="${START}123456789"
export AIDEVOPS_SESSION_ORIGIN=interactive
assert_eq 'interactive retains cumulative tokens' 933651 "$(_detect_session_tokens)"
assert_eq 'interactive retains cumulative children' 15950 "$(_sum_child_tokens parent)"
assert_eq 'interactive ignores worker marker' '' "$(_worker_attempt_start_ms)"
SECONDS_USED=$(_detect_session_time)
[[ "$SECONDS_USED" -ge 864000 ]] || {
	printf 'FAIL interactive duration\n' >&2
	exit 1
}

export AIDEVOPS_SESSION_ORIGIN=worker
for marker in '' invalid 0 123 99999999999999999999 "$((NOW + 3600))000000000"; do
	export AIDEVOPS_ATTEMPT_STARTED_AT="$marker"
	assert_eq 'invalid or unavailable marker preserves fallback' 933651 "$(_detect_session_tokens)"
done

# GH#39951: old normalized buckets and inclusive provider totals describe the
# same work. Cached-only/output-only rows must survive a zero input count.
sqlite3 "$DB" "
INSERT INTO message VALUES
 ('anthropic', ${START}123, '{\"tokens\":{\"input\":10,\"output\":80,\"reasoning\":20,\"cache\":{\"read\":100000,\"write\":20000}}}'),
 ('openai', ${START}123, '{\"tokens\":{\"total\":120110,\"input\":120010,\"output\":100,\"reasoning\":20,\"cache\":{\"read\":100000}}}'),
 ('zero-input', ${START}123, '{\"tokens\":{\"input\":0,\"output\":80,\"reasoning\":20,\"cache\":{\"read\":100000,\"write\":20000}}}'),
 ('missing-input', ${START}123, '{\"tokens\":{\"output\":80}}');
"
assert_eq 'Anthropic cache writes, reads and reasoning included' 120110 "$(_sum_session_tokens_for_session "$DB" anthropic)"
assert_eq 'OpenAI inclusive total does not double count subsets' 120110 "$(_sum_session_tokens_for_session "$DB" openai)"
assert_eq 'zero-input cached request included' 120100 "$(_sum_session_tokens_for_session "$DB" zero-input)"
assert_eq 'missing input does not drop output' 80 "$(_sum_session_tokens_for_session "$DB" missing-input)"
assert_eq 'Anthropic usage breakdown keeps cache read/write and prompt' '120110|100000|20000|120010|1' "$(_sum_session_usage_for_session "$DB" anthropic)"
assert_eq 'OpenAI inclusive input avoids double-counting cache in prompt' '120110|100000|0|120010|1' "$(_sum_session_usage_for_session "$DB" openai)"
assert_eq 'missing-input row reports no cache data' '80|0|0|0|0' "$(_sum_session_usage_for_session "$DB" missing-input)"

# Verify resumed-attempt signature includes attempt-scoped cache hit rate:
# parent in-window: (input 250 + cache.read 100) + input 100 = 450 prompt, child in-window: input 200 = 650 prompt -> 100/650 = 15.4%.
if [[ "$SIGNATURE" != *'15.4% cache hit rate (100/650 prompt).'* ]]; then
	printf 'FAIL attempt signature missing scoped cache hit rate: %s\n' "$SIGNATURE" >&2
	exit 1
fi
printf 'PASS attempt signature computes attempt-scoped cache hit rate\n'

# Exercise the production pre-cleanup capture, not a parallel telemetry formula.
# shellcheck source=../headless-runtime-invoke.sh
source "$SCRIPTS_DIR/headless-runtime-invoke.sh"
runtime_role=worker
export AIDEVOPS_ATTEMPT_STARTED_AT="${START}123456789"
_capture_worker_usage_tokens "$TEST_TMP"
assert_eq 'telemetry captures all attempt sessions before DB cleanup' 361130 "$_WORKER_USAGE_TOKENS_TOTAL"
# Exercise the real terminal writer against a sandbox ledger, not a stub.
(
	export AIDEVOPS_DISPATCH_LEDGER_DIR="$TEST_TMP/ledger"
	export AIDEVOPS_ATTEMPT_ID=usage-regression
	export WORKER_ISSUE_NUMBER=1 WORKER_REPO_SLUG=owner/repo DISPATCH_REPO_SLUG=owner/repo
	# shellcheck source=../headless-runtime-worker-finish.sh
	source "$SCRIPTS_DIR/headless-runtime-worker-finish.sh"
	_hrw_record_terminal_outcome usage-session success verified
	assert_eq 'terminal telemetry persists captured tokens' 361130 "$(jq -r '.tokens' "$TEST_TMP/ledger/tier-telemetry.jsonl")"
)
# Missing/invalid boundaries must never charge the seeded historical rows.
print_warning() {
	local message="$1"
	CAPTURE_WARNING="$message"
	return 0
}
for marker in '' invalid 0 123 "$((NOW + 3600))000000000"; do
	export AIDEVOPS_ATTEMPT_STARTED_AT="$marker"
	CAPTURE_WARNING=''
	_WORKER_USAGE_TOKENS_TOTAL=361130
	_capture_worker_usage_tokens "$TEST_TMP"
	assert_eq 'unavailable boundary records no worker usage' 0 "$_WORKER_USAGE_TOKENS_TOTAL"
	assert_eq 'unavailable boundary emits a warning' \
		'Worker usage capture skipped: attempt start boundary unavailable' "$CAPTURE_WARNING"
done
runtime_role=model-replay
_capture_worker_usage_tokens "$TEST_TMP"
assert_eq 'non-worker invocation clears stale worker telemetry' 0 "$_WORKER_USAGE_TOKENS_TOTAL"

# GH#42168: consecutive interactive new-artifact footers must report incremental
# work since the prior new-artifact boundary instead of whole-session totals,
# while read-only `generate` stays non-mutating.
export AIDEVOPS_SESSION_ORIGIN=interactive
export AIDEVOPS_TEMP_DIR="$TEST_TMP/sig-tmp"
unset AIDEVOPS_ATTEMPT_STARTED_AT
HOME="$TEST_TMP" OPENCODE=true bash "$SCRIPTS_DIR/gh-signature-helper.sh" generate --cli OpenCode --model regression >/dev/null
BOUNDARY_FILE="$AIDEVOPS_TEMP_DIR/sig-boundary/parent.ms"
[[ ! -e "$BOUNDARY_FILE" ]] || {
	printf 'FAIL read-only generate unexpectedly created interactive boundary at %s\n' "$BOUNDARY_FILE" >&2
	exit 1
}
printf 'PASS read-only generate leaves interactive boundary untouched\n'

SIG_FIRST=$(HOME="$TEST_TMP" OPENCODE=true bash "$SCRIPTS_DIR/gh-signature-helper.sh" footer --cli OpenCode --model regression)
if [[ "$SIG_FIRST" != *'with the user in an interactive session.'* || "$SIG_FIRST" != *'spent'* ]]; then
	printf 'FAIL first interactive footer missing expected grammar: %s\n' "$SIG_FIRST" >&2
	exit 1
fi
[[ -f "$BOUNDARY_FILE" && ! -L "$BOUNDARY_FILE" ]] || {
	printf 'FAIL interactive boundary file was not created at %s\n' "$BOUNDARY_FILE" >&2
	exit 1
}
printf 'PASS first interactive new-artifact footer creates private boundary file\n'

# Simulate a 90s gap since the previous artifact (after START+200 = NOW-100),
# with 400 new parent tokens and 120 new child tokens.
BOUNDARY_SEC=$((NOW - 90))
printf '%s000\n' "$BOUNDARY_SEC" >"$BOUNDARY_FILE"
sqlite3 "$DB" "
INSERT INTO message VALUES
 ('parent', ($NOW - 60) * 1000, '{\"tokens\":{\"input\":300,\"output\":100}}'),
 ('child', ($NOW - 30) * 1000, '{\"tokens\":{\"input\":120,\"output\":0}}');
"
SIG_SECOND=$(HOME="$TEST_TMP" OPENCODE=true bash "$SCRIPTS_DIR/gh-signature-helper.sh" footer --cli OpenCode --model regression)
if [[ "$SIG_SECOND" != *'520 tokens'* || "$SIG_SECOND" != *'1m'* || "$SIG_SECOND" == *'10d'* || "$SIG_SECOND" != *'with the user in an interactive session.'* ]]; then
	printf 'FAIL second interactive footer did not scope to incremental boundary: %s\n' "$SIG_SECOND" >&2
	exit 1
fi
printf 'PASS second interactive new-artifact footer reports only post-boundary tokens and duration\n'

# GH#42215: a counted child message inside the current second must be inside the
# committed boundary so the next footer cannot count it again.
CHILD_FUTURE_MS=$(($(date +%s) * 1000 + 3500))
sqlite3 "$DB" "INSERT INTO message VALUES ('child', ${CHILD_FUTURE_MS}, '{\"tokens\":{\"input\":7,\"output\":0}}');"
HOME="$TEST_TMP" OPENCODE=true bash "$SCRIPTS_DIR/gh-signature-helper.sh" footer --cli OpenCode --model regression >/dev/null
assert_eq 'boundary covers sub-second counted child message' "$((CHILD_FUTURE_MS + 1))" "$(cat "$BOUNDARY_FILE")"

# GH#42215: ledger-only rows are consumed by line cursor, not by epoch seconds.
CURSOR_FILE="$AIDEVOPS_TEMP_DIR/sig-boundary/parent.children.cursor"
LEDGER_FILE="$TEST_TMP/.aidevops/.agent-workspace/tmp/parent.children.tsv"
assert_eq 'cursor records consumed ledger lines' "$(awk 'END { print NR }' "$LEDGER_FILE")" "$(cat "$CURSOR_FILE")"
printf 'same-second-a\t40\t%s\n' "$NOW" >>"$LEDGER_FILE"
LEDGER_LINES=$(awk 'END { print NR }' "$LEDGER_FILE")
cp "$LEDGER_FILE" "$TEST_TMP/parent.children.tsv"
assert_eq 'unconsumed same-second ledger row counts once' 40 \
	"$(_sum_child_tokens parent "$(cat "$BOUNDARY_FILE")" "$((LEDGER_LINES - 1))" "$LEDGER_LINES")"
assert_eq 'consumed ledger row is not counted twice' '' \
	"$(_sum_child_tokens parent "$(cat "$BOUNDARY_FILE")" "$LEDGER_LINES" "$LEDGER_LINES")"
assert_eq 'row appended after snapshot is not consumed' '' \
	"$(_sum_child_tokens parent "$(cat "$BOUNDARY_FILE")" "$((LEDGER_LINES - 1))" "$((LEDGER_LINES - 1))")"

# GH#42215: concurrent footers serialize and release the lock.
CONC_PIDS=""
for _i in 1 2 3 4; do
	HOME="$TEST_TMP" OPENCODE=true bash "$SCRIPTS_DIR/gh-signature-helper.sh" footer --cli OpenCode --model regression >/dev/null &
	CONC_PIDS="$CONC_PIDS $!"
done
for _pid in $CONC_PIDS; do wait "$_pid"; done
[[ ! -e "$AIDEVOPS_TEMP_DIR/sig-boundary/parent.lock" ]] || {
	printf 'FAIL interactive lock directory leaked\n' >&2
	exit 1
}
printf 'PASS concurrent interactive footers release the boundary lock\n'
assert_eq 'cursor matches ledger after concurrent footers' "$(awk 'END { print NR }' "$LEDGER_FILE")" "$(cat "$CURSOR_FILE")"

# Comments with --issue-created must NOT advance or overwrite the new-artifact boundary.
BOUNDARY_BEFORE=$(cat "$BOUNDARY_FILE")
ISSUE_ISO=$(date -u -r "$((NOW - 300))" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$((NOW - 300))" '+%Y-%m-%dT%H:%M:%SZ')
HOME="$TEST_TMP" OPENCODE=true bash "$SCRIPTS_DIR/gh-signature-helper.sh" footer --cli OpenCode --model regression --issue-created "$ISSUE_ISO" >/dev/null
assert_eq 'issue-scoped footer leaves interactive boundary untouched' "$BOUNDARY_BEFORE" "$(cat "$BOUNDARY_FILE")"

# Help text documents --no-session, --session-type, --time, and --cache-hit-rate.
HELP_OUT=$(bash "$SCRIPTS_DIR/gh-signature-helper.sh" help)
for flag in --no-session --session-type --time --cache-hit-rate AIDEVOPS_SIG_CACHE_HIT_RATE; do
	if [[ "$HELP_OUT" != *"$flag"* ]]; then
		printf 'FAIL help output missing %s\n' "$flag" >&2
		exit 1
	fi
done
printf 'PASS help output documents --no-session, --session-type, --time, and --cache-hit-rate\n'
printf 'All attempt-metrics regression checks passed\n'
