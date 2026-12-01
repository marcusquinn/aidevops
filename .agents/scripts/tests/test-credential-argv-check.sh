#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-credential-argv-check.sh — fixtures for credential-argv-check.sh

set -u
set +e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="${SCRIPT_DIR}/../credential-argv-check.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAILED=0
LAST_OUT=""

# expect <name> <expected-rc> <file>
expect() {
	local _name="$1"
	local _want="$2"
	local _file="$3"
	local _rc
	LAST_OUT=$(bash "$CHECK" --scan-files "$_file" 2>&1)
	_rc=$?
	if [[ "$_rc" -eq "$_want" ]]; then
		printf 'PASS: %s\n' "$_name"
	else
		printf 'FAIL: %s (rc=%s want=%s)\n%s\n' "$_name" "$_rc" "$_want" "$LAST_OUT"
		FAILED=$((FAILED + 1))
	fi
	return 0
}

cat >"$TMP/bad.sh" <<'EOF'
#!/usr/bin/env bash
token="x"
curl -sS -H "Authorization: Bearer $token" https://example.invalid
EOF
expect "flags -H Authorization Bearer \$token" 1 "$TMP/bad.sh"
if [[ "$LAST_OUT" != *"bad.sh:3:"* ]]; then
	printf 'FAIL: output lacks file:line\n%s\n' "$LAST_OUT"
	FAILED=$((FAILED + 1))
fi

cat >"$TMP/brace.sh" <<'EOF'
curl_args+=(-H "Authorization: Bearer ${token}")
EOF
expect "flags curl_args+= with braces" 1 "$TMP/brace.sh"

cat >"$TMP/user.sh" <<'EOF'
curl -sS -u "$user:$secret" https://example.invalid
EOF
expect "flags -u user:secret" 1 "$TMP/user.sh"

cat >"$TMP/good.sh" <<'EOF'
printf 'Authorization: Bearer %s\n' "$token" | curl -sS -H @- https://example.invalid
printf 'header = "Authorization: Bearer %s"\n' "$token" | curl -sS -K - https://example.invalid
# curl -H "Authorization: Bearer $token" in a comment
EOF
expect "allows stdin forms and comments" 0 "$TMP/good.sh"

cat >"$TMP/optout.sh" <<'EOF'
curl -H "Authorization: Bearer $token" "$u" # aidevops:allow-argv-credential short-lived demo token
EOF
expect "honours opt-out with reason" 0 "$TMP/optout.sh"

cat >"$TMP/noreason.sh" <<'EOF'
curl -H "Authorization: Bearer $token" "$u" # aidevops:allow-argv-credential
EOF
expect "rejects opt-out without reason" 1 "$TMP/noreason.sh"

cat >"$TMP/mixed.sh" <<'EOF'
curl -H @- -H "Authorization: Bearer $token" "$url"
EOF
expect "flags unsafe header beside -H @-" 1 "$TMP/mixed.sh"

cat >"$TMP/apikey.sh" <<'EOF'
curl -H "X-API-Key: $key" "$url"
EOF
expect "flags X-API-Key header" 1 "$TMP/apikey.sh"

cat >"$TMP/data.sh" <<'EOF'
curl --data "api_key=$key" "$url"
EOF
expect "flags credential data argument" 1 "$TMP/data.sh"

cat >"$TMP/cont.sh" <<'EOF'
curl -sS \
  -u "$user:$secret" \
  "$url"
EOF
expect "flags -u on continuation line" 1 "$TMP/cont.sh"
if [[ "$LAST_OUT" != *"cont.sh:2:"* ]]; then
	printf 'FAIL: continuation finding lacks physical line\n%s\n' "$LAST_OUT"
	FAILED=$((FAILED + 1))
fi

cat >"$TMP/urlmarker.sh" <<'EOF'
curl -H "Authorization: Bearer $token" "$url/aidevops:allow-argv-credential"
EOF
expect "marker inside URL is not an opt-out" 1 "$TMP/urlmarker.sh"

RC=0
LAST_OUT=$(bash "$CHECK" --scan-files --diff-base no-such-ref-xyz "$TMP/good.sh" 2>&1) || RC=$?
if [[ "$RC" -eq 2 ]]; then
	printf 'PASS: unknown diff base is a usage error\n'
else
	printf 'FAIL: unknown diff base not rejected\n%s\n' "$LAST_OUT"
	FAILED=$((FAILED + 1))
fi

mkdir -p "$TMP/tests"
cp "$TMP/bad.sh" "$TMP/tests/fixture.sh"
expect "skips files under tests/" 0 "$TMP/tests/fixture.sh"

# Diff scoping: pre-existing line passes, newly added line fails.
REPO="$TMP/repo"
mkdir -p "$REPO"
(
	cd "$REPO" || exit 1
	git init -q . && git config user.email t@example.invalid && git config user.name t
	git config commit.gpgsign false
	cp "$TMP/bad.sh" legacy.sh
	git add legacy.sh && git commit -q -m base
	printf '# touched\n' >>legacy.sh
) >/dev/null 2>&1
if LAST_OUT=$(cd "$REPO" && bash "$CHECK" --scan-files --diff-base HEAD legacy.sh 2>&1); then
	printf 'PASS: legacy line not judged with --diff-base\n'
else
	printf 'FAIL: legacy line judged\n%s\n' "$LAST_OUT"
	FAILED=$((FAILED + 1))
fi
cat "$TMP/bad.sh" >>"$REPO/legacy.sh"
RC=0
LAST_OUT=$(cd "$REPO" && bash "$CHECK" --scan-files --diff-base HEAD legacy.sh 2>&1) || RC=$?
if [[ "$RC" -eq 1 ]]; then
	printf 'PASS: added line judged with --diff-base\n'
else
	printf 'FAIL: added line not flagged\n%s\n' "$LAST_OUT"
	FAILED=$((FAILED + 1))
fi

if LAST_OUT=$(bash "$CHECK" --all 2>&1) && [[ "$LAST_OUT" == *"site(s) found"* ]]; then
	printf 'PASS: --all exits 0 with inventory\n'
else
	printf 'FAIL: --all\n%s\n' "$LAST_OUT"
	FAILED=$((FAILED + 1))
fi

if [[ "$FAILED" -gt 0 ]]; then
	printf '%d test(s) failed\n' "$FAILED"
	exit 1
fi
printf 'All tests passed\n'
exit 0
