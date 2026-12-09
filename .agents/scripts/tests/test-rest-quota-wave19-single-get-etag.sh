#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# GH#42257 (Wave 19): Verify non-paginated single-GET local --jq offload and
# canonical ETag cache keys share one raw-JSON 304 entry across filters and
# endpoint spellings while preserving native behavior for user/impure/opt-out.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1

PASS=0
FAIL=0

assert_eq() {
	local name="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS: %s\n' "$name"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (expected=%q actual=%q)\n' "$name" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

TEMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/wave19-single-get-etag.XXXXXX") || exit 1
trap 'rm -rf -- "$TEMP_ROOT"' EXIT

MOCK_BIN="${TEMP_ROOT}/bin"
STATE_DIR="${TEMP_ROOT}/transport"
WORK_TMP="${TEMP_ROOT}/tmp"
TEST_HOME="${TEMP_ROOT}/home"
CALL_LOG="${TEMP_ROOT}/gh-calls.jsonl"
API_LOG="${TEMP_ROOT}/gh-api-calls.log"
COOLDOWN_FILE="${TEMP_ROOT}/secondary-cooldown.json"
mkdir -p "$MOCK_BIN" "$STATE_DIR" "$WORK_TMP" "$TEST_HOME"

cat >"${MOCK_BIN}/gh" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time

args = sys.argv[1:]
with open(os.environ["MOCK_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps(args) + "\n")

sent = [
    args[i + 1].split(":", 1)[1].strip()
    for i, a in enumerate(args[:-1])
    if a in ("-H", "--header") and args[i + 1].lower().startswith("if-none-match:")
]
jq_arg = next((args[i + 1] for i, a in enumerate(args[:-1]) if a in ("-q", "--jq")), None)
reset = int(time.time()) + 3600
rate = (
    "X-Ratelimit-Resource: core\r\n"
    "X-Ratelimit-Limit: 5000\r\n"
    "X-Ratelimit-Remaining: 4500\r\n"
    "X-Ratelimit-Used: 500\r\n"
    f"X-Ratelimit-Reset: {reset}\r\n"
)
etag = 'W/"issue-42-v1"'
if any(tag.removeprefix("W/") == etag.removeprefix("W/") for tag in sent):
    sys.stdout.write(f"HTTP/2.0 304 Not Modified\r\nEtag: {etag}\r\n{rate}\r\n")
    sys.stderr.write("gh: HTTP 304\n")
    sys.exit(1)

payload = {
    "number": 42,
    "state": "open",
    "title": "Sample issue",
    "milestone": None,
    "labels": [{"name": "bug"}, {"name": "tier:standard"}],
    "assignees": [{"login": "octocat"}],
}
if jq_arg:
    body = f"native-jq:{jq_arg}\n"
else:
    body = json.dumps(payload) + "\n"
sys.stdout.write(f"HTTP/2.0 200 OK\r\nEtag: {etag}\r\nContent-Type: application/json\r\n{rate}\r\n{body}")
PY
chmod 0755 "${MOCK_BIN}/gh"

run_shim() {
	env \
		HOME="$TEST_HOME" \
		PATH="${MOCK_BIN}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" \
		GH_TOKEN="fixture-token-wave19" \
		AIDEVOPS_GH_QUOTA_OWNER="fixture-owner" \
		AIDEVOPS_GH_TRANSPORT_STATE_DIR="$STATE_DIR" \
		AIDEVOPS_TEMP_DIR="$WORK_TMP" \
		AIDEVOPS_GH_API_LOG="$API_LOG" \
		AIDEVOPS_GH_SECONDARY_COOLDOWN_FILE="$COOLDOWN_FILE" \
		MOCK_GH_LOG="$CALL_LOG" \
		"${SCRIPTS_DIR}/gh" "$@"
	return 0
}

# 1. Cross-filter single-GET sharing: .state (200) -> .labels (304) -> leading-slash raw (304) -> -X GET .milestone null (304)
out1=$(run_shim api "repos/owner/repo/issues/42" --jq '.state')
assert_eq "first single-GET --jq returns filtered state" "open" "$out1"

out2=$(run_shim api "repos/owner/repo/issues/42" -q '[.labels[].name] | join(",")')
assert_eq "second single-GET different -q filter returns labels" "bug,tier:standard" "$out2"

out3=$(run_shim api "/repos/owner/repo/issues/42" --jq '.assignees[0].login')
assert_eq "leading-slash endpoint shares raw ETag entry" "octocat" "$out3"

out4=$(run_shim api -X GET "repos/owner/repo/issues/42" --jq '.milestone')
assert_eq "null filter result matches gh api --jq empty line" "" "$out4"

out5=$(run_shim api "repos/owner/repo/issues/42" --jq '.title')
assert_eq "fifth filter shares same entry" "Sample issue" "$out5"

# Verify wire calls: no --jq/-q sent on wire, and calls 2..5 all sent If-None-Match
wire_check=$(python3 - "$CALL_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
jq_present = sum(1 for r in rows if any(a in ("-q", "--jq") or a.startswith("--jq=") for a in r))
inm_present = sum(1 for r in rows[1:] if any(a.startswith("If-None-Match:") for a in r))
print(f"{len(rows)}|{jq_present}|{inm_present}")
PY
)
assert_eq "wire calls stripped --jq and revalidated with If-None-Match" "5|0|4" "$wire_check"

cache_entries=$(find "${STATE_DIR}/conditional" -maxdepth 1 -type f ! -name '.*' | wc -l | tr -d '[:space:]')
assert_eq "all five single-GET filters share one conditional cache entry" "1" "$cache_entries"

# 2. HTTP statuses logged in gh-api-calls.log: 1x200 then 4x304
status_seq=$(awk -F '\t' '$9 == "attempt" { printf "%s,", $15 }' "$API_LOG")
assert_eq "attempt statuses show 200 followed by four quota-free 304s" "200,304,304,304,304," "$status_seq"

# 3. Opt-out via AIDEVOPS_GH_SINGLE_LOCAL_JQ_DISABLE=1 sends --jq natively
out_optout=$(AIDEVOPS_GH_SINGLE_LOCAL_JQ_DISABLE=1 run_shim api "repos/owner/repo/issues/42" --jq '.state')
assert_eq "opt-out preserves native gh --jq execution" "native-jq:.state" "$out_optout"

# 4. Impure jq filter (now) bypasses local offload and passes natively
out_impure=$(run_shim api "repos/owner/repo/issues/42" --jq '.number | tostring + (now | tostring)')
assert_eq "impure jq filter bypasses local offload" "native-jq:.number | tostring + (now | tostring)" "$out_impure"

# 5. api user endpoint bypasses local offload to preserve identity/GraphQL fallback contract
out_user=$(run_shim api "user" --jq '.login')
assert_eq "api user endpoint bypasses local jq offload" "native-jq:.login" "$out_user"

# 6. @base64d filters keep native gojq semantics: system jq rejects the contents API's wrapped base64
out_b64=$(run_shim api "repos/owner/repo/contents/.aidevops-release-lane.json?ref=main" --jq '.content | @base64d')
assert_eq "@base64d filter bypasses local jq offload" "native-jq:.content | @base64d" "$out_b64"

printf '\nWave 19 tests: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
