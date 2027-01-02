#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# GH#43966/GH#43979: _validator_run must hand the validator a HOME and TMPDIR
# with no symlink components, even when the log lives under a symlinked ancestor
# (macOS /var -> /private/var).
set -u
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_ROOT=$(mktemp -d) || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT

if ! command -v node >/dev/null 2>&1; then
	printf 'SKIP node unavailable\n'
	exit 0
fi

print_info() {
	return 0
}
print_error() {
	return 0
}
# shellcheck source=/dev/null
source "${TESTS_DIR}/../shared-constants.sh"
# shellcheck source=/dev/null
source "${TESTS_DIR}/../full-loop-helper-commit-validators.sh"

mkdir -p "${TEST_ROOT}/real/nested" || exit 1
ln -s "${TEST_ROOT}/real" "${TEST_ROOT}/link" || exit 1
log="${TEST_ROOT}/link/nested/run.log"

# Run from a neutral directory so the private-home branch is used.
cd "$TEST_ROOT" || exit 1
rc=0
# shellcheck disable=SC2016
_validator_run 30 "$log" sh -c 'printf "HOME=%s\nTMPDIR=%s\n" "$HOME" "$TMPDIR"' || rc=$?
if [[ "$rc" -ne 0 ]]; then
	printf 'FAIL _validator_run rc=%s\n' "$rc"
	exit 1
fi

fails=0
for key in HOME TMPDIR; do
	value=$(sed -n "s/^${key}=//p" "$log" | head -n 1)
	if [[ -z "$value" ]]; then
		printf 'FAIL %s not captured\n' "$key"
		fails=$((fails + 1))
		continue
	fi
	resolved=$(cd "$value" && pwd -P) || resolved=""
	if [[ "$value" == "$resolved" && "$value" != */link/* ]]; then
		printf 'PASS %s has no symlink components\n' "$key"
	else
		printf 'FAIL %s=%s resolves to %s\n' "$key" "$value" "$resolved"
		fails=$((fails + 1))
	fi
done

[[ "$fails" -eq 0 ]]
exit $?
