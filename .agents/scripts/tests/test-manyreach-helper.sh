#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Deterministic transport-level coverage for manyreach-helper.sh (GH#43135).
# Verifies X-API-Key stdin delivery (never in curl argv/env or printed output),
# API v2 routes, pagination, write payloads (without activating campaigns),
# and RFC 7807 / HTTP error handling via mocked curl fixtures.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../manyreach-helper.sh"
TEMP_ROOT="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"

SANDBOX=""
OUTPUT=""
ALL_OUTPUT=""
RC=0
SCENARIO="ok"
TEST_KEY="mr-secret-test-key-9876543210"
KEY_PREFIX="${TEST_KEY:0:8}"

METHOD_FILE=""
URL_FILE=""
BODY_FILE=""
AUTH_FILE=""

cleanup() {
	if [[ -n "$SANDBOX" && -d "$SANDBOX" ]]; then
		rm -rf "$SANDBOX"
	fi
	return 0
}
trap cleanup EXIT

fail() {
	local message="$1"
	printf 'FAIL: %s\n' "$message" >&2
	return 1
}

pass() {
	local message="$1"
	printf 'PASS: %s\n' "$message"
	return 0
}

reset_fixture() {
	: >"$METHOD_FILE"
	: >"$URL_FILE"
	: >"$BODY_FILE"
	: >"$AUTH_FILE"
	return 0
}

run_helper() {
	reset_fixture
	RC=0
	OUTPUT=$(PATH="${SANDBOX}/bin:${PATH}" \
		MANYREACH_API_KEY="$TEST_KEY" \
		MANYREACH_API_BASE="https://api.manyreach.test/api" \
		MR_TEST_SCENARIO="$SCENARIO" \
		MR_TEST_KEY="$TEST_KEY" \
		MR_TEST_METHOD_FILE="$METHOD_FILE" \
		MR_TEST_URL_FILE="$URL_FILE" \
		MR_TEST_BODY_FILE="$BODY_FILE" \
		MR_TEST_AUTH_FILE="$AUTH_FILE" \
		bash "$HELPER" "$@" 2>&1) || RC=$?
	ALL_OUTPUT="${ALL_OUTPUT}"$'\n'"${OUTPUT}"
	return 0
}

assert_success() {
	local desc="$1"
	if [[ "$RC" -ne 0 ]]; then
		fail "${desc} (exit ${RC}: ${OUTPUT})"
		return 1
	fi
	pass "$desc"
	return 0
}

assert_failure() {
	local desc="$1"
	if [[ "$RC" -eq 0 ]]; then
		fail "${desc} (unexpected success: ${OUTPUT})"
		return 1
	fi
	pass "$desc"
	return 0
}

assert_contains() {
	local desc="$1"
	local needle="$2"
	if [[ "$OUTPUT" != *"$needle"* ]]; then
		fail "${desc} (missing '${needle}' in: ${OUTPUT})"
		return 1
	fi
	pass "$desc"
	return 0
}

assert_eq_file() {
	local desc="$1"
	local file="$2"
	local expected="$3"
	local actual=""
	actual=$(<"$file")
	if [[ "$actual" != "$expected" ]]; then
		fail "${desc} (expected '${expected}', got '${actual}')"
		return 1
	fi
	pass "$desc"
	return 0
}

assert_body_jq() {
	local desc="$1"
	local filter="$2"
	if ! jq -e "$filter" "$BODY_FILE" >/dev/null 2>&1; then
		fail "${desc} (body: $(<"$BODY_FILE"))"
		return 1
	fi
	pass "$desc"
	return 0
}

mkdir -p "$TEMP_ROOT"
SANDBOX=$(mktemp -d "${TEMP_ROOT%/}/manyreach-helper-test.XXXXXX")
mkdir -p "${SANDBOX}/bin"
METHOD_FILE="${SANDBOX}/method.txt"
URL_FILE="${SANDBOX}/url.txt"
BODY_FILE="${SANDBOX}/body.json"
AUTH_FILE="${SANDBOX}/auth.txt"

cat >"${SANDBOX}/bin/curl" <<'EOF_CURL'
#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${MANYREACH_API_KEY:-}" ]]; then
	printf 'MANYREACH_API_KEY leaked into curl environment\n' >&2
	exit 90
fi

method="GET"
url=""
out_file=""
hdr_file=""
body_content=""
auth_header=""
write_out=""

while [[ $# -gt 0 ]]; do
	arg="$1"
	if [[ "$arg" == *"${MR_TEST_KEY}"* || "$arg" == *"Authorization:"* || "$arg" == *"Bearer "* ]]; then
		printf 'credential or Bearer header leaked into curl argv: %s\n' "$arg" >&2
		exit 91
	fi
	shift
	case "$arg" in
	-K | --config)
		cfg_src="$1"
		shift
		if [[ "$cfg_src" != "-" ]]; then
			printf 'expected -K - stdin config, got: %s\n' "$cfg_src" >&2
			exit 92
		fi
		while IFS= read -r line; do
			if [[ "$line" =~ ^header[[:space:]]*=[[:space:]]*\"(.*)\"$ ]]; then
				auth_header="${BASH_REMATCH[1]}"
			fi
		done
		;;
	-X | --request)
		method="$1"; shift ;;
	-o | --output)
		out_file="$1"; shift ;;
	-D | --dump-header)
		hdr_file="$1"; shift ;;
	-w | --write-out)
		write_out="$1"; shift ;;
	--data-binary | --data | -d)
		val="$1"; shift
		if [[ "$val" == @* ]]; then
			body_content=$(cat "${val#@}")
		else
			body_content="$val"
		fi
		;;
	-H | --header | --connect-timeout | --max-time)
		shift ;;
	http://* | https://*)
		url="$arg" ;;
	esac
done

printf '%s' "$method" >"$MR_TEST_METHOD_FILE"
printf '%s' "$url" >"$MR_TEST_URL_FILE"
printf '%s' "$body_content" >"$MR_TEST_BODY_FILE"
printf '%s' "$auth_header" >"$MR_TEST_AUTH_FILE"

http_code="200"
resp_body="{}"
resp_headers=$'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'

if [[ "$auth_header" != "X-API-Key: ${MR_TEST_KEY}" ]]; then
	http_code="401"
	resp_body='{"type":"UNAUTHORIZED","title":"Unauthorized","status":401,"detail":"Missing or invalid X-API-Key header"}'
elif [[ "$MR_TEST_SCENARIO" == "err-401" ]]; then
	http_code="401"
	resp_body='{"type":"UNAUTHORIZED","title":"Unauthorized","status":401,"detail":"Invalid API key"}'
elif [[ "$MR_TEST_SCENARIO" == "err-402" ]]; then
	http_code="402"
	resp_body='{"type":"INSUFFICIENT_SENDING_CREDITS","title":"Payment Required","status":402,"detail":"Out of sending credits"}'
elif [[ "$MR_TEST_SCENARIO" == "err-404" ]]; then
	http_code="404"
	resp_body='{"type":"NOT_FOUND","title":"Not Found","status":404,"detail":"Sender 999 not found"}'
elif [[ "$MR_TEST_SCENARIO" == "err-422" ]]; then
	http_code="422"
	resp_body='{"type":"VALIDATION_ERROR","title":"Validation failed","status":422,"detail":"Invalid input","errors":[{"field":"email","message":"must be valid"}]}'
elif [[ "$MR_TEST_SCENARIO" == "err-429" ]]; then
	http_code="429"
	resp_headers=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 42\r\n'
	resp_body='{"type":"RATE_LIMITED","title":"Too Many Requests","status":429,"detail":"Rate limit exceeded"}'
elif [[ "$MR_TEST_SCENARIO" == "curl-fail" ]]; then
	exit 28
else
	case "${method}:${url}" in
	GET:*/api/v2/senders\?*)
		resp_body='{"items":[{"senderId":11,"email":"alex@example.com","paused":false,"disconnected":false,"warmup":true,"dailyLimit":50}],"pagination":{"currentPage":2,"pageSize":10,"totalItems":25,"nextCursor":11}}'
		;;
	GET:*/api/v2/senders)
		resp_body='{"items":[{"senderId":11,"email":"alex@example.com","paused":false,"disconnected":false,"warmup":true,"dailyLimit":50},{"senderId":12,"email":"paused@example.com","paused":true,"disconnected":false,"warmup":false,"dailyLimit":30}],"pagination":{"currentPage":1,"pageSize":100,"totalItems":2,"nextCursor":null}}'
		;;
	GET:*/api/v2/senders/11)
		resp_body='{"senderId":11,"email":"alex@example.com","fromName":"Alex","accountType":"GmailOauth","paused":false,"disconnected":false,"warmup":true,"warmupDailyLimit":20,"dailyLimit":50}'
		;;
	GET:*/api/v2/senders/11/warmup-stats*)
		resp_body='{"senderId":11,"email":"alex@example.com","warmup":true,"warmupScore":98,"sent":100,"notSpam":99,"spam":1}'
		;;
	GET:*/api/v2/campaigns\?*)
		resp_body='{"items":[{"campaignId":101,"name":"Q2 Outreach","status":"Paused","createdAt":"2026-12-01T00:00:00Z"}],"pagination":{"currentPage":2,"pageSize":25,"totalItems":40,"nextCursor":101}}'
		;;
	GET:*/api/v2/campaigns)
		resp_body='{"items":[{"campaignId":101,"name":"Q2 Outreach","status":"Draft","createdAt":"2026-12-01T00:00:00Z"}],"pagination":{"currentPage":1,"pageSize":100,"totalItems":1,"nextCursor":null}}'
		;;
	GET:*/api/v2/campaigns/101)
		resp_body='{"campaignId":101,"name":"Q2 Outreach","status":"Draft","fromEmails":"alex@example.com","prospectCount":12,"activeProspectCount":10,"sentCount":5,"openCount":3,"clickCount":1,"replyCount":1,"bounceCount":0}'
		;;
	POST:*/api/v2/campaigns)
		http_code="201"
		resp_body='{"campaignId":102,"name":"Audit Draft","status":"Draft"}'
		;;
	POST:*/api/v2/campaigns/101/pause)
		resp_body='{"campaignId":101,"status":"Paused"}'
		;;
	POST:*/api/v2/campaigns/101/start)
		resp_body='{"campaignId":101,"status":"Running"}'
		;;
	DELETE:*/api/v2/campaigns/101)
		http_code="204"
		resp_body=""
		;;
	GET:*/api/v2/campaigns/101/prospects*)
		resp_body='{"items":[{"prospectId":501,"campaignId":101,"email":"jane@acme.test","firstName":"Jane","lastName":"Smith","company":"Acme","sendingStatus":"NotSet","sendingActive":true}],"pagination":{"currentPage":1,"pageSize":50,"totalItems":1,"nextCursor":null}}'
		;;
	GET:*/api/v2/prospects/501)
		resp_body='{"prospectId":501,"email":"jane@acme.test","firstName":"Jane","lastName":"Smith","company":"Acme","sendingStatus":"NotSet","sendingActive":true}'
		;;
	POST:*/api/v2/prospects)
		http_code="201"
		resp_body='{"prospectId":502,"email":"solo@acme.test"}'
		;;
	POST:*/api/v2/prospects/bulk*)
		http_code="201"
		resp_body='{"totalProcessed":2,"prospectsInserted":2,"prospectsUpdated":0,"duplicatesInBatch":0,"campaignAdded":2,"prospectIds":[503,504]}'
		;;
	PATCH:*/api/v2/prospects/501)
		resp_body='{"prospectId":501,"sendingStatus":"Unsub","sendingActive":false}'
		;;
	GET:*/api/v2/campaigns/101/sequences)
		resp_body='{"items":[{"sequenceId":701,"name":"Main Sequence","shortName":"Seq 1","conditionReply":"NotReplied"}],"pagination":{"currentPage":1,"pageSize":100,"totalItems":1}}'
		;;
	GET:*/api/v2/sequences/701/followups)
		resp_body='{"items":[{"followupId":801,"sequenceId":701,"subject":"Quick follow up","body":"Hi","waitMin":3,"waitUnits":"Days","sentCount":5,"replyCount":1}],"pagination":{"currentPage":1,"pageSize":100,"totalItems":1}}'
		;;
	POST:*/api/v2/sequences/701/followups)
		http_code="201"
		resp_body='{"followupId":802,"sequenceId":701,"subject":"Check in","waitMin":4,"waitUnits":"Days"}'
		;;
	GET:*/api/v2/campaigns/101/stats*)
		resp_body='{"campaignId":101,"timeline":["2026-12-01","2026-12-02"],"sentSeries":{"count":[10,15]},"sentInitialSeries":{"count":[8,12]},"opensSeries":{"count":[4,6]},"clicksSeries":{"count":[1,2]},"replySeries":{"count":[1,1]},"unspamSeries":{"count":[0,1]}}'
		;;
	*)
		http_code="404"
		resp_body="{\"type\":\"NOT_FOUND\",\"title\":\"Unhandled mock route\",\"status\":404,\"detail\":\"${method} ${url}\"}"
		;;
	esac
fi

[[ -n "$hdr_file" ]] && printf '%s' "$resp_headers" >"$hdr_file"
[[ -n "$out_file" ]] && printf '%s' "$resp_body" >"$out_file"
[[ "$write_out" == "%{http_code}" ]] && printf '%s' "$http_code"
exit 0
EOF_CURL
chmod +x "${SANDBOX}/bin/curl"

# 1. Status uses GET /api/v2/senders with X-API-Key on stdin and never prints key prefix
run_helper status
assert_success "status succeeds against GET /api/v2/senders"
assert_eq_file "status uses GET" "$METHOD_FILE" "GET"
assert_eq_file "status hits /api/v2/senders?page=1&limit=1" "$URL_FILE" "https://api.manyreach.test/api/v2/senders?page=1&limit=1"
assert_eq_file "status passes X-API-Key via stdin config" "$AUTH_FILE" "X-API-Key: ${TEST_KEY}"
assert_contains "status reports totalItems from pagination" "25 sender(s) available"

# 2. Senders list + pagination + mailboxes compatibility alias + get + warmup-stats
run_helper senders list --page 2 --limit 10 --starting-after 5 --warmup true
assert_success "senders list with pagination and filters succeeds"
assert_eq_file "senders list builds v2 query string" "$URL_FILE" "https://api.manyreach.test/api/v2/senders?warmup=true&page=2&limit=10&startingAfter=5"
assert_contains "senders list renders sender row" "alex@example.com"
assert_contains "senders list prints total and nextCursor" "25 total), nextCursor=11"

run_helper mailboxes list
assert_success "mailboxes alias routes cleanly to /api/v2/senders"
assert_eq_file "mailboxes alias hits /api/v2/senders" "$URL_FILE" "https://api.manyreach.test/api/v2/senders"
assert_contains "mailboxes alias shows paused status" "paused"

run_helper senders get 11
assert_success "senders get succeeds"
assert_eq_file "senders get hits /api/v2/senders/11" "$URL_FILE" "https://api.manyreach.test/api/v2/senders/11"
assert_contains "senders get prints accountType" "GmailOauth"

run_helper senders warmup-stats 11 --date-start 2026-12-01 --date-end 2026-12-15
assert_success "senders warmup-stats succeeds"
assert_eq_file "senders warmup-stats query" "$URL_FILE" "https://api.manyreach.test/api/v2/senders/11/warmup-stats?dateStart=2026-12-01&dateEnd=2026-12-15"
assert_contains "senders warmup-stats shows warmup score" "98"

# 3. Campaigns read + pagination + audited write contracts (mocked, never live)
run_helper campaigns list --page 2 --limit 25 --status paused --include-archived
assert_success "campaigns list with pagination succeeds"
assert_eq_file "campaigns list URL" "$URL_FILE" "https://api.manyreach.test/api/v2/campaigns?includeArchived=true&status=paused&page=2&limit=25"
assert_contains "campaigns list renders item" "Q2 Outreach"
assert_contains "campaigns list logs pagination" "40 total), nextCursor=101"

run_helper campaigns get 101
assert_success "campaigns get succeeds"
assert_contains "campaigns get reads fromEmails" "alex@example.com"
assert_contains "campaigns get reads prospectCount" "12 (active: 10)"

run_helper campaigns create --name "Audit Draft" --from-email "alex@example.com" --subject "Hello"
assert_success "campaigns create succeeds (draft)"
assert_eq_file "campaigns create uses POST" "$METHOD_FILE" "POST"
assert_eq_file "campaigns create hits /api/v2/campaigns" "$URL_FILE" "https://api.manyreach.test/api/v2/campaigns"
assert_body_jq "campaigns create sends v2 fromEmails key" '.name == "Audit Draft" and .fromEmails == "alex@example.com" and .subject == "Hello"'

run_helper campaigns pause 101
assert_success "campaigns pause succeeds"
assert_eq_file "campaigns pause hits /api/v2/campaigns/101/pause" "$URL_FILE" "https://api.manyreach.test/api/v2/campaigns/101/pause"

run_helper campaigns resume 101
assert_success "campaigns resume alias maps to /start"
assert_eq_file "campaigns resume hits /api/v2/campaigns/101/start" "$URL_FILE" "https://api.manyreach.test/api/v2/campaigns/101/start"

run_helper campaigns delete 101
assert_success "campaigns delete handles 204 response"
assert_eq_file "campaigns delete uses DELETE" "$METHOD_FILE" "DELETE"

# 4. Prospects (and leads alias): list, get, add, bulk CSV import, unsubscribe
run_helper leads list --campaign 101 --page 1 --limit 50
assert_success "leads list alias hits campaign prospects endpoint"
assert_eq_file "campaign prospects URL" "$URL_FILE" "https://api.manyreach.test/api/v2/campaigns/101/prospects?page=1&limit=50"
assert_contains "prospects list prints contact" "jane@acme.test"

run_helper prospects get 501
assert_success "prospects get succeeds"
assert_eq_file "prospects get URL" "$URL_FILE" "https://api.manyreach.test/api/v2/prospects/501"

run_helper prospects add --email solo@acme.test --first-name Solo --company "Solo Co"
assert_success "prospects add without campaign hits POST /prospects"
assert_eq_file "single prospect URL" "$URL_FILE" "https://api.manyreach.test/api/v2/prospects"
assert_body_jq "single prospect body uses camelCase" '.email == "solo@acme.test" and .firstName == "Solo" and .company == "Solo Co"'

run_helper leads add --campaign 101 --email jane@acme.test --first-name Jane --last-name Smith --company "Acme Corp"
assert_success "leads add with campaign uses POST /prospects/bulk?campaignId=101"
assert_eq_file "campaign prospect bulk URL" "$URL_FILE" "https://api.manyreach.test/api/v2/prospects/bulk?campaignId=101"
assert_body_jq "campaign prospect bulk payload shape" '.prospects | length == 1 and .[0].email == "jane@acme.test" and .[0].firstName == "Jane" and .[0].lastName == "Smith"'

CSV_FILE="${SANDBOX}/prospects.csv"
cat >"$CSV_FILE" <<'EOF_CSV'
email,first_name,last_name,company
a@example.test,Alice,Ng,"Acme, Inc."
b@example.test,Bob,Lee,Beta Ltd
EOF_CSV

run_helper prospects import --campaign 101 --file "$CSV_FILE" --add-only-if-new
assert_success "prospects import converts CSV and POSTs /prospects/bulk"
assert_eq_file "prospects import URL" "$URL_FILE" "https://api.manyreach.test/api/v2/prospects/bulk?campaignId=101&addOnlyIfNew=true"
assert_body_jq "prospects import parses quoted CSV fields" '.prospects | length == 2 and .[0].company == "Acme, Inc." and .[1].firstName == "Bob"'
assert_contains "prospects import summarizes ProspectImport counts" "2 processed (2 inserted"

run_helper leads unsubscribe 501
assert_success "leads unsubscribe uses PATCH /prospects/501"
assert_eq_file "unsubscribe method" "$METHOD_FILE" "PATCH"
assert_eq_file "unsubscribe URL" "$URL_FILE" "https://api.manyreach.test/api/v2/prospects/501"
assert_body_jq "unsubscribe body sets sendingStatus=Unsub and sendingActive=false" '.sendingStatus == "Unsub" and .sendingActive == false'

# 5. Sequences & followups + campaign stats
run_helper sequences list --campaign 101
assert_success "sequences list hits /campaigns/101/sequences"
assert_eq_file "sequences list URL" "$URL_FILE" "https://api.manyreach.test/api/v2/campaigns/101/sequences"
assert_contains "sequences list prints sequence name" "Main Sequence"

run_helper sequences get 701
assert_success "sequences get alias hits /sequences/701/followups"
assert_eq_file "sequences followups URL" "$URL_FILE" "https://api.manyreach.test/api/v2/sequences/701/followups"
assert_contains "sequences followups prints wait interval" "3 Days"

run_helper sequences add-step --sequence 701 --subject "Check in" --body "Hi there" --delay-days 4
assert_success "sequences add-step POSTs /sequences/701/followups"
assert_eq_file "sequences add-step URL" "$URL_FILE" "https://api.manyreach.test/api/v2/sequences/701/followups"
assert_body_jq "sequences add-step sends waitMin + waitUnits" '.subject == "Check in" and .waitMin == 4 and .waitUnits == "Days"'

run_helper stats campaign 101 --date-start 2026-12-01 --refresh
assert_success "stats campaign sums v2 series counts"
assert_eq_file "stats campaign URL" "$URL_FILE" "https://api.manyreach.test/api/v2/campaigns/101/stats?dateStart=2026-12-01&refresh=true"
assert_contains "stats campaign sums sentSeries" "25"
assert_contains "stats campaign sums opensSeries" "10"

# 6. RFC 7807 and HTTP error handling
SCENARIO="err-401"
run_helper senders list
assert_failure "401 returns non-zero"
assert_contains "401 surfaces detail" "Unauthorized (401): Invalid API key"

SCENARIO="err-402"
run_helper senders list
assert_failure "402 returns non-zero"
assert_contains "402 surfaces credit error" "Payment required (402): Out of sending credits"

SCENARIO="err-404"
run_helper senders get 999
assert_failure "404 returns non-zero"
assert_contains "404 surfaces detail" "Not found (404): Sender 999 not found"

SCENARIO="err-422"
run_helper prospects add --email bad
assert_failure "422 returns non-zero"
assert_contains "422 surfaces field validation errors" "Validation error (422): Invalid input (email: must be valid)"

SCENARIO="err-429"
run_helper senders list
assert_failure "429 returns non-zero"
assert_contains "429 surfaces Retry-After header" "Rate limited (429, Retry-After: 42s)"

SCENARIO="curl-fail"
run_helper senders list
assert_failure "transport error returns non-zero"
assert_contains "transport error reports path" "API request failed: GET /senders"

# 7. Global secret-leak check across ALL captured outputs
if [[ "$ALL_OUTPUT" == *"$TEST_KEY"* || "$ALL_OUTPUT" == *"$KEY_PREFIX"* ]]; then
	fail "API key or key prefix leaked into helper output"
	exit 1
fi
pass "zero API key or prefix leaks across all helper outputs"

printf '\nAll manyreach-helper.sh tests passed.\n'
