#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Fixture test for `aidevops runtime-bundle prune` and stale .staging cleanup.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$SCRIPT_DIR/../runtime-bundle-rollback-helper.sh"
TEST_ROOT=""

cleanup() {
	[[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]] && rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

fail() {
	local message="$1"
	printf 'FAIL: %s\n' "$message" >&2
	exit 1
	return 1
}

make_bundle() {
	local bundles="$1"
	local name="$2"
	mkdir -p "$bundles/$name/agents"
	printf 'x\n' >"$bundles/$name/agents/file"
	touch -t 202001010000 "$bundles/$name"
	return 0
}

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/runtime-bundle-prune.XXXXXX")
export HOME="$TEST_ROOT/home"
export AIDEVOPS_PULSE_RUNTIME_PIN_FILE="$HOME/pin.conf"
BUNDLES="$HOME/.aidevops/runtime-bundles"
mkdir -p "$BUNDLES"
BUNDLES=$(cd "$BUNDLES" && pwd -P)
for id in b1 b2 b3 b4; do
	make_bundle "$BUNDLES" "$id"
done
ln -s "$BUNDLES/b4/agents" "$HOME/.aidevops/agents"
ln -s "$BUNDLES/b3/agents" "$HOME/.aidevops/previous-runtime-bundle"
mkdir -p "$BUNDLES/.staging.1.0-abc-1-999999.AAAAAA" "$BUNDLES/.staging.1.0-abc-1-$$.BBBBBB" "$BUNDLES/.staging.1.0-abc-2-999999.CCCCCC"
touch -t 202001010000 "$BUNDLES/.staging.1.0-abc-1-999999.AAAAAA" "$BUNDLES/.staging.1.0-abc-1-$$.BBBBBB"

out=$(bash "$HELPER" prune --max-count 1 --dry-run)
[[ "$out" == *"would remove"*"b1"* && "$out" == *"b2"* ]] || fail "dry-run lists old bundles: $out"
[[ "$out" == *".staging.1.0-abc-1-999999.AAAAAA"* ]] || fail "dry-run lists dead-PID staging"
[[ "$out" != *"b3"* && "$out" != *"b4"* ]] || fail "active/previous must not be listed"
[[ -d "$BUNDLES/b1" && -d "$BUNDLES/.staging.1.0-abc-1-999999.AAAAAA" ]] || fail "dry-run must not delete"

bash "$HELPER" prune --max-count 1 >/dev/null
[[ ! -d "$BUNDLES/b1" && ! -d "$BUNDLES/b2" ]] || fail "old bundles removed"
[[ -d "$BUNDLES/b3" && -d "$BUNDLES/b4" ]] || fail "active and previous kept"
[[ ! -d "$BUNDLES/.staging.1.0-abc-1-999999.AAAAAA" ]] || fail "dead-PID old staging removed"
[[ -d "$BUNDLES/.staging.1.0-abc-1-$$.BBBBBB" ]] || fail "live-PID staging kept"
[[ -d "$BUNDLES/.staging.1.0-abc-2-999999.CCCCCC" ]] || fail "fresh staging kept"

# GH#42155: default max_bytes scales proportionally to 10% of filesystem size,
# capped at 8 GiB, with safe 8 GiB fallback on df failure.
# shellcheck source=../setup/modules/agent-deploy-bundle.sh
source "$SCRIPT_DIR/../setup/modules/agent-deploy-bundle.sh"
small_cap=$(
	df() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk 20971520 10000000 10971520 48%% /\n'; }
	_runtime_bundle_default_max_bytes "$BUNDLES"
)
[[ "$small_cap" == "2147483648" ]] || fail "20 GiB filesystem should default max_bytes to 2 GiB (got: $small_cap)"

large_cap=$(
	df() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk 209715200 10000000 199715200 5%% /\n'; }
	_runtime_bundle_default_max_bytes "$BUNDLES"
)
[[ "$large_cap" == "8589934592" ]] || fail "200 GiB filesystem should cap default max_bytes at 8 GiB (got: $large_cap)"

fallback_cap=$(
	df() { return 1; }
	_runtime_bundle_default_max_bytes "$BUNDLES"
)
[[ "$fallback_cap" == "8589934592" ]] || fail "df failure should fall back to 8 GiB cap (got: $fallback_cap)"

printf 'PASS: runtime-bundle prune command\n'
exit 0
