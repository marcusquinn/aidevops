#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for muapi-helper.sh (GH#42395, GH#43065):
#   1. No readonly DEFAULT_TIMEOUT collision with shared-constants.sh (help runs cleanly)
#   2. `edit` subcommand submits images_list as a JSON array, omits unset optional fields, polls, and downloads outputs[0]
#   3. `edit` rejects unsafe model IDs
#   4. `models` subcommand queries GET /api/v1/models
#   5. `edit` forwards optional --aspect, --resolution, and --format fields and supports --no-download
#   6. `edit` rejects missing values for optional flags
#   7. `balance` queries GET /api/v1/account/balance

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../muapi-helper.sh"

PASS=0
FAIL=0

ok() {
	PASS=$((PASS + 1))
	printf 'PASS %s\n' "$1"
	return 0
}

bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL %s: %s\n' "$1" "${2:-}" >&2
	return 0
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# 1. `help` must succeed without `DEFAULT_TIMEOUT: readonly variable` crash.
help_out=""
if help_out=$(bash "$HELPER" help 2>&1) && [[ "$help_out" == *"edit <prompt>"* && "$help_out" == *"models [filter]"* ]]; then
	ok "muapi-helper.sh help runs cleanly without readonly DEFAULT_TIMEOUT crash"
else
	bad "muapi-helper.sh help runs cleanly without readonly DEFAULT_TIMEOUT crash" "$help_out"
fi

# 2. Mock curl to verify `edit` payload shape (images_list JSON array), polling, and download.
MOCK_BIN="${TMP}/bin"
mkdir -p "$MOCK_BIN"
POST_LOG="${TMP}/post.json"
REQ_LOG="${TMP}/requests.log"
cat >"${MOCK_BIN}/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
method="GET"
url=""
data=""
out_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
	-X) method="$2"; shift 2 ;;
	-d) data="$2"; shift 2 ;;
	-o) out_file="$2"; shift 2 ;;
	-H | --max-time) shift 2 ;;
	-s | -f | -S | -L | -fsSL) shift ;;
	http://*|https://*) url="$1"; shift ;;
	*) shift ;;
	esac
done
printf '%s %s\n' "$method" "$url" >>"${MUAPI_TEST_REQ_LOG}"
if [[ "$method" == "POST" && "$url" == *"/api/v1/nano-banana-3-edit" ]]; then
	printf '%s\n' "$data" >"${MUAPI_TEST_POST_LOG}"
	printf '{"request_id":"req-123"}\n'
elif [[ "$url" == *"/api/v1/predictions/req-123/result" ]]; then
	printf '{"status":"completed","outputs":["https://cdn.example.com/edited.png"]}\n'
elif [[ "$url" == "https://cdn.example.com/edited.png" && -n "$out_file" ]]; then
	printf 'PNGDATA' >"$out_file"
elif [[ "$url" == *"/api/v1/models" ]]; then
	printf '[{"id":"nano-banana-3-edit"},{"id":"seedream-5.5-edit"},{"id":"suno-create-music"}]\n'
elif [[ "$method" == "GET" && "$url" == *"/api/v1/account/balance" ]]; then
	printf '{"balance":42.50}\n'
else
	printf '{"error":"unexpected url %s"}\n' "$url"
fi
SH
chmod +x "${MOCK_BIN}/curl"

DL_FILE="${TMP}/out/edited.png"
edit_out=""
if edit_out=$(PATH="${MOCK_BIN}:${PATH}" MUAPI_API_KEY="test-key" \
	MUAPI_TEST_REQ_LOG="$REQ_LOG" MUAPI_TEST_POST_LOG="$POST_LOG" \
	bash "$HELPER" edit --model nano-banana-3-edit \
	--image "https://example.com/p1.jpg" --image "https://example.com/p2.jpg" \
	--download "$DL_FILE" "make the background pure white" 2>/dev/null); then
	if [[ "$edit_out" == "$DL_FILE" && -f "$DL_FILE" && "$(<"$DL_FILE")" == "PNGDATA" ]] &&
		jq -e '.prompt == "make the background pure white" and (.images_list | type) == "array" and .images_list == ["https://example.com/p1.jpg","https://example.com/p2.jpg"] and (has("aspect_ratio") | not) and (has("resolution") | not) and (has("output_format") | not)' "$POST_LOG" >/dev/null 2>&1; then
		ok "edit sends images_list JSON array without unset optional fields, polls /predictions/{id}/result, and downloads outputs[0]"
	else
		bad "edit payload/download mismatch" "out=${edit_out} post=$(cat "$POST_LOG" 2>/dev/null || true)"
	fi
else
	bad "edit exited non-zero" "$edit_out"
fi

# 3. `edit` rejects unsafe model IDs with path traversal
if PATH="${MOCK_BIN}:${PATH}" MUAPI_API_KEY="test-key" \
	MUAPI_TEST_REQ_LOG="$REQ_LOG" MUAPI_TEST_POST_LOG="$POST_LOG" \
	bash "$HELPER" edit --model "../payments/credits" --image "https://example.com/p1.jpg" "prompt" >/dev/null 2>&1; then
	bad "edit rejects path-traversal model ID" "succeeded unexpectedly"
else
	ok "edit rejects path-traversal model ID"
fi

# 4. `models` queries live catalog and supports optional filter
models_out=""
if models_out=$(PATH="${MOCK_BIN}:${PATH}" MUAPI_API_KEY="test-key" \
	MUAPI_TEST_REQ_LOG="$REQ_LOG" MUAPI_TEST_POST_LOG="$POST_LOG" \
	bash "$HELPER" models edit 2>/dev/null) &&
	printf '%s\n' "$models_out" | jq -e 'length == 2 and all(.[]; .id | contains("edit"))' >/dev/null 2>&1; then
	ok "models queries GET /api/v1/models and filters results"
else
	bad "models catalog filter failed" "$models_out"
fi

# 5. `edit` forwards optional --aspect, --resolution, and --format fields and supports --no-download
POST_OPT_LOG="${TMP}/post-opt.json"
edit_opt_out=""
if edit_opt_out=$(PATH="${MOCK_BIN}:${PATH}" MUAPI_API_KEY="test-key" \
	MUAPI_TEST_REQ_LOG="$REQ_LOG" MUAPI_TEST_POST_LOG="$POST_OPT_LOG" \
	bash "$HELPER" edit --model nano-banana-3-edit \
	--image "https://example.com/p1.jpg" \
	--aspect "1:1" --resolution "2K" --format "jpeg" --no-download \
	"studio product shot" 2>/dev/null); then
	if [[ "$edit_opt_out" == *"https://cdn.example.com/edited.png"* ]] &&
		jq -e '.prompt == "studio product shot" and .images_list == ["https://example.com/p1.jpg"] and .aspect_ratio == "1:1" and .resolution == "2K" and .output_format == "jpeg"' "$POST_OPT_LOG" >/dev/null 2>&1; then
		ok "edit forwards optional aspect_ratio, resolution, and output_format with --no-download"
	else
		bad "edit optional flags mismatch" "out=${edit_opt_out} post=$(cat "$POST_OPT_LOG" 2>/dev/null || true)"
	fi
else
	bad "edit with optional flags exited non-zero" "$edit_opt_out"
fi

# 6. `edit` rejects missing values for --aspect, --resolution, and --format
if PATH="${MOCK_BIN}:${PATH}" MUAPI_API_KEY="test-key" \
	MUAPI_TEST_REQ_LOG="$REQ_LOG" MUAPI_TEST_POST_LOG="$POST_LOG" \
	bash "$HELPER" edit --model nano-banana-3-edit --image "https://example.com/p1.jpg" "prompt" --aspect >/dev/null 2>&1; then
	bad "edit rejects missing --aspect value" "succeeded unexpectedly"
else
	ok "edit rejects missing --aspect value"
fi

# 7. `balance` queries GET /api/v1/account/balance
BAL_REQ_LOG="${TMP}/balance-requests.log"
balance_out=""
if balance_out=$(PATH="${MOCK_BIN}:${PATH}" MUAPI_API_KEY="test-key" \
	MUAPI_TEST_REQ_LOG="$BAL_REQ_LOG" MUAPI_TEST_POST_LOG="$POST_LOG" \
	bash "$HELPER" balance 2>/dev/null) &&
	printf '%s\n' "$balance_out" | jq -e '.balance == 42.5' >/dev/null 2>&1 &&
	grep -q '^GET https://api.muapi.ai/api/v1/account/balance$' "$BAL_REQ_LOG"; then
	ok "balance queries GET /api/v1/account/balance"
else
	bad "balance endpoint verification failed" "out=${balance_out} reqs=$(cat "$BAL_REQ_LOG" 2>/dev/null || true)"
fi

printf '\nMuAPI helper tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
