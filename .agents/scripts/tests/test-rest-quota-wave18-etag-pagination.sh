#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Wave 18 (GH#42236): Verify gh-rest-pagination-lib.sh local jq offload enables
# 304 ETag revalidation and cross-filter cache sharing for paginated --jq reads,
# preserves gh api --jq output parity (strings, objects, arrays, null -> empty
# line, def, trailing comments), and falls back cleanly on unsupported shapes.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
SHIM_GH="$REPO_ROOT/.agents/scripts/gh"
WORK_BASE="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
mkdir -p "$WORK_BASE"
TEST_ROOT="$(mktemp -d "${WORK_BASE}/wave18-etag-pagination.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

assert_eq() {
	local name="$1" expected="$2" actual="$3"
	if [[ "$actual" == "$expected" ]]; then
		printf 'PASS %s\n' "$name"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		printf 'FAIL %s: expected=%q actual=%q\n' "$name" "$expected" "$actual" >&2
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi
	return 0
}

make_fixture() {
	local root="$1"
	mkdir -p "$root/fake-bin" "$root/transport" "$root/tmp" "$root/logs"
	cat >"$root/fake-bin/gh" <<'EOF_FAKE_GH'
#!/usr/bin/env python3
import json, os, sys, time

args = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps(args) + "\n")

state = json.load(open(os.environ["FAKE_GH_STATE"], encoding="utf-8"))
sent = [
    args[i + 1].split(":", 1)[1].strip()
    for i, a in enumerate(args[:-1])
    if a in ("-H", "--header") and args[i + 1].lower().startswith("if-none-match:")
]
jq_arg = None
for i, a in enumerate(args):
    if a in ("-q", "--jq") and i + 1 < len(args):
        jq_arg = args[i + 1]
    elif a.startswith("--jq="):
        jq_arg = a.split("=", 1)[1]

reset = int(time.time()) + 3600
rate = (
    "X-Ratelimit-Resource: core\r\n"
    "X-Ratelimit-Limit: 5000\r\n"
    "X-Ratelimit-Remaining: 4200\r\n"
    "X-Ratelimit-Used: 800\r\n"
    f"X-Ratelimit-Reset: {reset}\r\n"
)
etag = state["etag"]
strong = etag.removeprefix("W/")
if any(t.removeprefix("W/") == strong for t in sent):
    sys.stdout.write(f"HTTP/2.0 304 Not Modified\r\nEtag: {strong}\r\n{rate}\r\n")
    sys.stderr.write("gh: HTTP 304\n")
    sys.exit(1)

body = f"NATIVE_JQ:{jq_arg}\n" if jq_arg is not None else state["body"] + "\n"
sys.stdout.write(f"HTTP/2.0 200 OK\r\nEtag: {etag}\r\n{rate}\r\n{body}")
EOF_FAKE_GH
	chmod +x "$root/fake-bin/gh"
	cat >"$root/state.json" <<'EOF_STATE'
{"etag":"W/\"comments-v1\"","body":"[{\"id\":101,\"body\":\"alpha\",\"meta\":{\"k\":1}},{\"id\":102,\"body\":null,\"meta\":[1,2]},{\"id\":103,\"body\":\"beta\",\"meta\":true}]"}
EOF_STATE
	return 0
}

run_shim() {
	local root="$1"
	shift
	env \
		PATH="$root/fake-bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" \
		GH_TOKEN="wave18-fixture-token" \
		AIDEVOPS_GH_QUOTA_OWNER="wave18-owner" \
		AIDEVOPS_GH_TRANSPORT_STATE_DIR="$root/transport" \
		AIDEVOPS_GH_API_LOG="$root/logs/gh-api-calls.log" \
		AIDEVOPS_TEMP_DIR="$root/tmp" \
		AIDEVOPS_GH_SHIM_NO_REST_REWRITE="1" \
		FAKE_GH_LOG="$root/calls.jsonl" \
		FAKE_GH_STATE="$root/state.json" \
		"$SHIM_GH" "$@" || return 1
	return 0
}

last_call_has_flag() {
	local log_file="$1" flag="$2"
	python3 -c 'import json,sys; args=json.loads(open(sys.argv[1]).read().splitlines()[-1]); sys.exit(0 if sys.argv[2] in args else 1)' "$log_file" "$flag" || return 1
	return 0
}

last_call_has_inm() {
	local log_file="$1"
	python3 -c 'import json,sys; args=json.loads(open(sys.argv[1]).read().splitlines()[-1]); ok=any(args[i] in ("-H","--header") and args[i+1].lower().startswith("if-none-match:") for i in range(len(args)-1)); sys.exit(0 if ok else 1)' "$log_file" || return 1
	return 0
}

last_attempt_status() {
	local api_log="$1"
	awk -F '\t' '$9 == "attempt" { st = $15 } END { print st }' "$api_log"
	return 0
}

main() {
	make_fixture "$TEST_ROOT"

	local out=""
	out=$(run_shim "$TEST_ROOT" api --paginate "repos/o/r/issues/1/comments?per_page=100" --jq '.[].body')
	assert_eq "first paginated --jq call preserves string and null-as-empty output" $'alpha\n\nbeta' "$out"
	if last_call_has_flag "$TEST_ROOT/calls.jsonl" "--jq"; then
		assert_eq "first paginated --jq strips --jq on the wire" "stripped" "present"
	else
		assert_eq "first paginated --jq strips --jq on the wire" "stripped" "stripped"
	fi
	assert_eq "first paginated --jq call records HTTP 200" "200" "$(last_attempt_status "$TEST_ROOT/logs/gh-api-calls.log")"

	out=$(run_shim "$TEST_ROOT" api --paginate "repos/o/r/issues/1/comments?per_page=100" --jq '.[].body')
	assert_eq "repeat paginated --jq call replays identical output" $'alpha\n\nbeta' "$out"
	if last_call_has_inm "$TEST_ROOT/calls.jsonl"; then
		assert_eq "repeat paginated --jq sends If-None-Match" "sent" "sent"
	else
		assert_eq "repeat paginated --jq sends If-None-Match" "sent" "missing"
	fi
	assert_eq "repeat paginated --jq call gets quota-free 304" "304" "$(last_attempt_status "$TEST_ROOT/logs/gh-api-calls.log")"

	# Different --jq filter against the exact same endpoint shares the ETag entry!
	out=$(run_shim "$TEST_ROOT" api --paginate "repos/o/r/issues/1/comments?per_page=100" --jq '.[].id')
	assert_eq "different --jq filter evaluates locally on shared cached body" $'101\n102\n103' "$out"
	assert_eq "different --jq filter reuses shared 304 ETag entry" "304" "$(last_attempt_status "$TEST_ROOT/logs/gh-api-calls.log")"

	# Compact object/array + def + trailing comment parity
	local multiline_filter=$'def first_meta: .[0].meta;\nfirst_meta # trailing comment'
	out=$(run_shim "$TEST_ROOT" api --paginate "repos/o/r/issues/1/comments?per_page=100" --jq "$multiline_filter")
	assert_eq "def + trailing comment + compact JSON object parity" '{"k":1}' "$out"
	assert_eq "multiline filter also reuses shared 304 ETag entry" "304" "$(last_attempt_status "$TEST_ROOT/logs/gh-api-calls.log")"

	# Equals form (--jq=...)
	out=$(run_shim "$TEST_ROOT" api --paginate "repos/o/r/issues/1/comments?per_page=100" '--jq=.[1].meta')
	assert_eq "--jq= equals form outputs compact array" '[1,2]' "$out"
	assert_eq "--jq= equals form reuses shared 304 ETag entry" "304" "$(last_attempt_status "$TEST_ROOT/logs/gh-api-calls.log")"

	# Opt-out env var retains native --jq on the wire
	out=$(AIDEVOPS_GH_PAGINATION_LOCAL_JQ_DISABLE=1 run_shim "$TEST_ROOT" api --paginate "repos/o/r/issues/1/comments?per_page=100" --jq '.[].id')
	assert_eq "disable flag passes --jq natively to gh" "NATIVE_JQ:.[].id" "$out"

	# Invalid jq syntax (e.g. gojq-only feature) falls back to native --jq
	out=$(run_shim "$TEST_ROOT" api --paginate "repos/o/r/issues/1/comments?per_page=100" --jq 'invalid @@@ syntax')
	assert_eq "unsupported jq syntax falls back natively to gh" "NATIVE_JQ:invalid @@@ syntax" "$out"

	# Explicit GET with -f field retains native --jq (no local offload)
	out=$(run_shim "$TEST_ROOT" api --method GET --paginate "repos/o/r/issues/1/comments?per_page=100" -f since=2026-01-01T00:00:00Z --jq '.[].id')
	assert_eq "explicit GET with -f retains native --jq" "NATIVE_JQ:.[].id" "$out"

	# Verify hot-path single-issue files fetch raw issue JSON without --jq
	local hot_files=(
		"$REPO_ROOT/.agents/scripts/pulse-dispatch-lib-candidates.sh"
		"$REPO_ROOT/.agents/scripts/pulse-dispatch-lib-candidates-state.sh"
		"$REPO_ROOT/.agents/scripts/pulse-dispatch-commit-gates.sh"
	)
	local f=""
	for f in "${hot_files[@]}"; do
		if grep -Eq 'gh api "repos/\$\{(repo_slug|slug)\}/issues/\$\{(issue_number|issue)\}"[[:space:]]+--jq' "$f"; then
			assert_eq "no --jq on raw single-issue read in $(basename "$f")" "clean" "found"
		else
			assert_eq "no --jq on raw single-issue read in $(basename "$f")" "clean" "clean"
		fi
	done

	printf 'Results: %s passed, %s failed\n' "$PASS_COUNT" "$FAIL_COUNT"
	if [[ "$FAIL_COUNT" -ne 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
