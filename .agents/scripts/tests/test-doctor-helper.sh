#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for doctor-helper.sh managed OpenCode V2 + V1 pair detection (GH#43489).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCTOR="${SCRIPT_DIR}/doctor-helper.sh"

PASS=0
FAIL=0
SANDBOX=$(mktemp -d)
SANDBOX=$(cd "$SANDBOX" && pwd -P)
trap 'rm -rf "$SANDBOX"' EXIT

_pass() {
	PASS=$((PASS + 1))
	printf '  PASS: %s\n' "$1"
	return 0
}

_fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL: %s\n' "$1" >&2
	return 0
}

_make_mock_bin() {
	local target="$1"
	local version_output="$2"
	mkdir -p "$(dirname "$target")"
	cat >"$target" <<EOF
#!/usr/bin/env bash
printf '%s\n' '${version_output}'
EOF
	chmod +x "$target"
	return 0
}

# Set up isolated HOME, single aidevops launcher, managed V2 runtime, V1 npm fallback,
# a third unmanaged binary, and a spoofed directory lacking runtime metadata.
MOCK_HOME="${SANDBOX}/home"
V2_ROOT="${MOCK_HOME}/.aidevops/runtimes/opencode-v2"
V2_RUNTIME="${V2_ROOT}/runtime"
V2_CLI_BIN="${V2_RUNTIME}/node_modules/@opencode/cli/bin/opencode.exe"
V2_BIN_DIR="${V2_RUNTIME}/node_modules/.bin"
V1_NPM_DIR="${SANDBOX}/npm-v1"
V1_BIN_DIR="${V1_NPM_DIR}/bin"
V1_CLI_BIN="${V1_NPM_DIR}/lib/node_modules/opencode-ai/bin/opencode.exe"
AIDEVOPS_BIN_DIR="${MOCK_HOME}/.local/bin"
THIRD_BIN_DIR="${SANDBOX}/third-bin"
SPOOF_BIN_DIR="${SANDBOX}/spoof/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin"
SPOOF_CLI_BIN="${SANDBOX}/spoof/.aidevops/runtimes/opencode-v2/runtime/node_modules/@opencode/cli/bin/opencode.exe"
BASE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
for tool_dir in /opt/homebrew/bin /usr/local/bin; do
	[[ -d "$tool_dir" ]] && BASE_PATH="${BASE_PATH}:${tool_dir}"
done

mkdir -p "$MOCK_HOME" "$V2_BIN_DIR" "$V1_BIN_DIR" "$AIDEVOPS_BIN_DIR" "$THIRD_BIN_DIR" "$SPOOF_BIN_DIR"

# Single clean aidevops launcher
cat >"${AIDEVOPS_BIN_DIR}/aidevops" <<'EOF'
#!/usr/bin/env bash
# AI DevOps Framework CLI wrapper
printf '3.39.464\n'
EOF
chmod +x "${AIDEVOPS_BIN_DIR}/aidevops"

# Verified managed V2 runtime with valid package.json metadata + opencode2 bin
_make_mock_bin "$V2_CLI_BIN" "opencode v2.6.6"
printf '{"dependencies":{"@opencode/cli":"^2.6.6"}}\n' >"${V2_RUNTIME}/package.json"
printf '{"name":"@opencode/cli","version":"2.6.6"}\n' >"${V2_RUNTIME}/node_modules/@opencode/cli/package.json"
ln -s "../@opencode/cli/bin/opencode.exe" "${V2_BIN_DIR}/opencode"
ln -s "../@opencode/cli/bin/opencode.exe" "${V2_BIN_DIR}/opencode2"

# V1 npm fallback
_make_mock_bin "$V1_CLI_BIN" "1.19.6"
ln -s "../lib/node_modules/opencode-ai/bin/opencode.exe" "${V1_BIN_DIR}/opencode"

# Third unmanaged binary (V1) and spoofed V2 directory outside AIDEVOPS_OPENCODE_V2_ROOT
_make_mock_bin "${THIRD_BIN_DIR}/opencode" "1.18.0"
_make_mock_bin "$SPOOF_CLI_BIN" "opencode v2.6.6"
ln -s "../@opencode/cli/bin/opencode.exe" "${SPOOF_BIN_DIR}/opencode"

# Also isolate PATH so real host aidevops/opencode binaries are excluded
ISOLATED_SYS="${SANDBOX}/sysbin"
mkdir -p "$ISOLATED_SYS"
for cmd in bash env sed awk grep head tr wc basename dirname readlink which python3 jq cut sort cat rm uname mkdir chmod; do
	cmd_path=$(command -v "$cmd" 2>/dev/null || true)
	[[ -n "$cmd_path" ]] && ln -sf "$cmd_path" "${ISOLATED_SYS}/${cmd}"
done

_run_doctor() {
	local test_path="$1"
	shift
	local rc=0
	env -i HOME="$MOCK_HOME" PATH="${test_path}:${ISOLATED_SYS}" \
		AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 \
		AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
		AIDEVOPS_CLI_USER_TARGET="${AIDEVOPS_BIN_DIR}/aidevops" \
		bash "$DOCTOR" "$@" 2>&1 || rc=$?
	[[ "$rc" -eq 0 ]] && return 0
	return "$rc"
}

# 1. Single V1 install: text, JSON, quiet
set +e
out_single=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V1_BIN_DIR}")
rc_single=$?
json_single=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V1_BIN_DIR}" --json)
_run_doctor "${AIDEVOPS_BIN_DIR}:${V1_BIN_DIR}" --quiet >/dev/null
rc_single_q=$?
set -e
if [[ "$rc_single" -eq 0 && "$rc_single_q" -eq 0 && "$out_single" == *"opencode: 1 install found"* ]] &&
	jq -e '.opencode.installed == true and .opencode.conflict == false and .opencode.managed_pair == false and .opencode.location_count == 1' <<<"$json_single" >/dev/null; then
	_pass "single V1 install passes text, JSON, and quiet modes"
else
	_fail "single V1 install mismatch: rc=$rc_single q=$rc_single_q out=$out_single json=$json_single"
fi

# 2. Verified managed V2 runtime (active) + V1 fallback pair: text, JSON, quiet, --fix
set +e
out_pair=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}")
rc_pair=$?
json_pair=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}" --json)
_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}" --quiet >/dev/null
rc_pair_q=$?
out_pair_fix=$(printf '' | _run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}" --fix)
rc_pair_fix=$?
set -e
if [[ "$rc_pair" -eq 0 && "$rc_pair_q" -eq 0 && "$rc_pair_fix" -eq 0 &&
	"$out_pair" == *"managed V2 runtime + V1 fallback pair"* &&
	"$out_pair" != *"conflict!"* && "$out_pair" != *"Version mismatch"* &&
	"$out_pair_fix" != *"Remove opencode"* ]] &&
	jq -e '.opencode.conflict == false and .opencode.managed_pair == true and .opencode.location_count == 2 and .opencode.locations[0].method == "managed-v2" and .opencode.locations[0].role == "managed-v2" and .opencode.locations[1].role == "v1-fallback"' <<<"$json_pair" >/dev/null; then
	_pass "verified managed V2 + V1 pair is clean across text, JSON, quiet, and --fix"
else
	_fail "managed V2 + V1 pair mismatch: rc=$rc_pair q=$rc_pair_q fix=$rc_pair_fix out=$out_pair json=$json_pair"
fi

# 3. Third unmanaged binary alongside managed pair still warns AND preserves managed-v2 + preferred npm V1 (#40996)
set +e
out_third=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}:${THIRD_BIN_DIR}")
rc_third=$?
out_third_plain=$(python3 -c 'import re, sys; print(re.sub(r"\x1b\[[0-9;]*m", "", sys.stdin.read()))' <<<"$out_third")
json_third=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}:${THIRD_BIN_DIR}" --json)
_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}:${THIRD_BIN_DIR}" --quiet >/dev/null
rc_third_q=$?
set -e
if [[ "$rc_third" -eq 1 && "$rc_third_q" -eq 1 &&
	"$out_third_plain" == *"3 installs found (conflict!)"* &&
	"$out_third_plain" == *"KEEP   [managed-v2]"* &&
	"$out_third_plain" == *"KEEP   [npm]"* &&
	"$out_third_plain" == *"REMOVE [unknown] ${THIRD_BIN_DIR}/opencode"* ]] &&
	jq -e '.opencode.conflict == true and .opencode.managed_pair == false and .opencode.location_count == 3' <<<"$json_third" >/dev/null; then
	_pass "third unmanaged binary warns while keeping managed-v2 and preferred V1 (#40996)"
else
	_fail "third unmanaged binary mismatch: rc=$rc_third q=$rc_third_q out=$out_third_plain json=$json_third"
fi

# 4. Unexpected executable taking precedence ahead of managed V2 still warns
set +e
out_shadow=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V1_BIN_DIR}:${V2_BIN_DIR}")
rc_shadow=$?
json_shadow=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V1_BIN_DIR}:${V2_BIN_DIR}" --json)
set -e
if [[ "$rc_shadow" -eq 1 && "$out_shadow" == *"2 installs found (conflict!)"* ]] &&
	jq -e '.opencode.conflict == true and .opencode.managed_pair == false' <<<"$json_shadow" >/dev/null; then
	_pass "unexpected executable taking precedence ahead of managed V2 warns"
else
	_fail "precedence shadow mismatch: rc=$rc_shadow out=$out_shadow json=$json_shadow"
fi

# 5. Spoofed directory name matching /runtimes/opencode-v2/ without valid runtime metadata still warns
set +e
out_spoof=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${SPOOF_BIN_DIR}:${V1_BIN_DIR}")
rc_spoof=$?
json_spoof=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${SPOOF_BIN_DIR}:${V1_BIN_DIR}" --json)
set -e
if [[ "$rc_spoof" -eq 1 && "$out_spoof" == *"2 installs found (conflict!)"* ]] &&
	jq -e '.opencode.conflict == true and .opencode.managed_pair == false' <<<"$json_spoof" >/dev/null; then
	_pass "spoofed opencode-v2 directory without verified metadata still warns"
else
	_fail "spoofed directory mismatch: rc=$rc_spoof out=$out_spoof json=$json_spoof"
fi

# 6. Symlinked node_modules/@opencode/cli escaping managed runtime root is rejected
SYMLINK_ROOT="${SANDBOX}/symlink-v2"
SYMLINK_RT="${SYMLINK_ROOT}/runtime"
EXT_CLI="${SANDBOX}/external-cli"
mkdir -p "${SYMLINK_RT}/node_modules/@opencode" "${SYMLINK_RT}/node_modules/.bin" "${EXT_CLI}/bin"
_make_mock_bin "${EXT_CLI}/bin/opencode.exe" "opencode v2.6.6"
printf '{"dependencies":{"@opencode/cli":"^2.6.6"}}\n' >"${SYMLINK_RT}/package.json"
printf '{"name":"@opencode/cli","version":"2.6.6"}\n' >"${EXT_CLI}/package.json"
ln -s "$EXT_CLI" "${SYMLINK_RT}/node_modules/@opencode/cli"
ln -s "../@opencode/cli/bin/opencode.exe" "${SYMLINK_RT}/node_modules/.bin/opencode"
ln -s "../@opencode/cli/bin/opencode.exe" "${SYMLINK_RT}/node_modules/.bin/opencode2"
set +e
out_sym=$(env -i HOME="$MOCK_HOME" PATH="${AIDEVOPS_BIN_DIR}:${SYMLINK_RT}/node_modules/.bin:${V1_BIN_DIR}:${ISOLATED_SYS}" \
	AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 AIDEVOPS_OPENCODE_V2_ROOT="$SYMLINK_ROOT" \
	AIDEVOPS_CLI_USER_TARGET="${AIDEVOPS_BIN_DIR}/aidevops" bash "$DOCTOR" 2>&1)
rc_sym=$?
json_sym=$(env -i HOME="$MOCK_HOME" PATH="${AIDEVOPS_BIN_DIR}:${SYMLINK_RT}/node_modules/.bin:${V1_BIN_DIR}:${ISOLATED_SYS}" \
	AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 AIDEVOPS_OPENCODE_V2_ROOT="$SYMLINK_ROOT" \
	AIDEVOPS_CLI_USER_TARGET="${AIDEVOPS_BIN_DIR}/aidevops" bash "$DOCTOR" --json 2>&1)
set -e
if [[ "$rc_sym" -eq 1 && "$out_sym" == *"2 installs found (conflict!)"* ]] &&
	jq -e '.opencode.conflict == true and .opencode.managed_pair == false' <<<"$json_sym" >/dev/null; then
	_pass "symlinked @opencode/cli directory escaping managed root is rejected"
else
	_fail "symlinked ancestor mismatch: rc=$rc_sym out=$out_sym json=$json_sym"
fi

# 7. Bogus metadata ({"description":"@opencode/cli"}) is rejected even without jq on PATH
BAD_META_ROOT="${SANDBOX}/bad-meta-v2"
BAD_META_RT="${BAD_META_ROOT}/runtime"
mkdir -p "${BAD_META_RT}/node_modules/@opencode/cli/bin" "${BAD_META_RT}/node_modules/.bin"
_make_mock_bin "${BAD_META_RT}/node_modules/@opencode/cli/bin/opencode.exe" "opencode v2.6.6"
printf '{"description":"@opencode/cli"}\n' >"${BAD_META_RT}/package.json"
printf '{"description":"@opencode/cli"}\n' >"${BAD_META_RT}/node_modules/@opencode/cli/package.json"
ln -s "../@opencode/cli/bin/opencode.exe" "${BAD_META_RT}/node_modules/.bin/opencode"
ln -s "../@opencode/cli/bin/opencode.exe" "${BAD_META_RT}/node_modules/.bin/opencode2"
NO_JQ_SYS="${SANDBOX}/sysbin-nojq"
mkdir -p "$NO_JQ_SYS"
for cmd in bash env sed awk grep head tr wc basename dirname readlink which python3 cut sort cat rm uname mkdir chmod; do
	cmd_path=$(command -v "$cmd" 2>/dev/null || true)
	[[ -n "$cmd_path" ]] && ln -sf "$cmd_path" "${NO_JQ_SYS}/${cmd}"
done
set +e
out_bad_meta=$(env -i HOME="$MOCK_HOME" PATH="${AIDEVOPS_BIN_DIR}:${BAD_META_RT}/node_modules/.bin:${V1_BIN_DIR}:${NO_JQ_SYS}" \
	AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 AIDEVOPS_OPENCODE_V2_ROOT="$BAD_META_ROOT" \
	AIDEVOPS_CLI_USER_TARGET="${AIDEVOPS_BIN_DIR}/aidevops" bash "$DOCTOR" 2>&1)
rc_bad_meta=$?
set -e
if [[ "$rc_bad_meta" -eq 1 && "$out_bad_meta" == *"2 installs found (conflict!)"* ]]; then
	_pass "bogus package metadata rejected without jq"
else
	_fail "bogus metadata mismatch: rc=$rc_bad_meta out=$out_bad_meta"
fi

# 8. Executable rejected by opencode-runtime-profile.py (Claude Code) is not coerced into v1 fallback
CLAUDE_BIN_DIR="${SANDBOX}/claude-bin"
_make_mock_bin "${CLAUDE_BIN_DIR}/opencode" "1.0.0 (Claude Code)"
set +e
out_claude=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${CLAUDE_BIN_DIR}")
rc_claude=$?
json_claude=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${V2_BIN_DIR}:${CLAUDE_BIN_DIR}" --json)
set -e
if [[ "$rc_claude" -eq 1 && "$out_claude" == *"2 installs found (conflict!)"* ]] &&
	jq -e '.opencode.conflict == true and .opencode.managed_pair == false' <<<"$json_claude" >/dev/null; then
	_pass "Claude Code binary rejected by profile helper is not treated as V1 fallback"
else
	_fail "Claude Code fallback mismatch: rc=$rc_claude out=$out_claude json=$json_claude"
fi

# 9. Unverified opencode2 executable on PATH is not printed as managed launcher
FAKE_OC2_DIR="${SANDBOX}/fake-opencode2"
_make_mock_bin "${FAKE_OC2_DIR}/opencode2" "opencode v2.6.6"
set +e
out_fake_oc2=$(_run_doctor "${AIDEVOPS_BIN_DIR}:${FAKE_OC2_DIR}:${V2_BIN_DIR}:${V1_BIN_DIR}")
rc_fake_oc2=$?
set -e
if [[ "$rc_fake_oc2" -eq 0 && "$out_fake_oc2" != *"Managed V2 launcher: opencode2 -> ${FAKE_OC2_DIR}/opencode2"* ]]; then
	_pass "unverified opencode2 on PATH is not reported as managed launcher"
else
	_fail "unverified opencode2 mismatch: rc=$rc_fake_oc2 out=$out_fake_oc2"
fi

printf '\nDoctor helper tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
