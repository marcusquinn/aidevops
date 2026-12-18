#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#43275: superseded pinned OpenCode runtime prefixes under
# headless-runtime/opencode-runtimes must be pruned without touching active
# pins, the newest retained versions, prefixes a live process runs from, or
# anything at all in dry-run mode.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SCRIPTS_DIR="$REPO_ROOT/.agents/scripts"
TEST_TMP_PARENT="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
mkdir -p "$TEST_TMP_PARENT"
SANDBOX="$(mktemp -d "${TEST_TMP_PARENT}/t43275-XXXXXX")"
LIVE_PID=""
cleanup() {
	[[ -z "$LIVE_PID" ]] || kill "$LIVE_PID" 2>/dev/null || true
	rm -rf "$SANDBOX"
	return 0
}
trap cleanup EXIT

PASS=0
FAIL=0

assert_eq() {
	local desc="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf '  PASS: %s\n' "$desc"
		PASS=$((PASS + 1))
		return 0
	fi
	printf '  FAIL: %s -- expected %s, got %s\n' "$desc" "$expected" "$actual" >&2
	FAIL=$((FAIL + 1))
	return 0
}

exists() {
	local path="$1"
	[[ -e "$path" ]] && printf 'present\n' || printf 'absent\n'
	return 0
}

# shellcheck source=../headless-runtime-lib.sh
source "$SCRIPTS_DIR/headless-runtime-lib.sh"
PIN="$OPENCODE_PINNED_VERSION"

# Fixture: active pin, a protected rollback, superseded 9.x prefixes, a prefix
# a live process runs from, and dead/live provisioning staging directories.
make_fixture() {
	local root="$1"
	local version=""
	for version in "$PIN" 9.0.1 9.0.2 9.0.3 9.1.0; do
		mkdir -p "$root/$version/node_modules/.bin"
		printf 'x\n' >"$root/$version/node_modules/.bin/opencode"
	done
	mkdir -p "$root/9.0.4/bin" "$root/not-a-version"
	printf '#!/usr/bin/env bash\nsleep 60\n' >"$root/9.0.4/bin/opencode"
	chmod +x "$root/9.0.4/bin/opencode"
	(:) &
	local dead_pid=$!
	wait "$dead_pid" || true
	mkdir -p "$root/.9.0.2.install.$dead_pid" "$root/.9.0.2.stale.$dead_pid" "$root/.9.0.2.install.$$"
	DEAD_PID="$dead_pid"
	return 0
}

listing() {
	local root="$1"
	find "$root" -mindepth 1 -maxdepth 1 | sed "s|^$root/||" | LC_ALL=C sort | tr '\n' ' '
	return 0
}

ROOT="$SANDBOX/state/opencode-runtimes"
make_fixture "$ROOT"
"$ROOT/9.0.4/bin/opencode" &
LIVE_PID=$!

printf 'Test 1: dry run previews candidates and leaves the filesystem unchanged\n'
before=$(listing "$ROOT")
dry_out=$(prune_superseded_opencode_runtimes --dry-run --keep 1 --protect 9.0.1 --runtime-root "$ROOT")
assert_eq "dry run leaves entries unchanged" "$before" "$(listing "$ROOT")"
assert_eq "dry run previews superseded 9.0.2" "1" "$(grep -c 'would remove 9.0.2 (superseded' <<<"$dry_out")"
assert_eq "dry run previews dead staging" "2" "$(grep -c "would remove .9.0.2.*$DEAD_PID (dead-PID staging" <<<"$dry_out")"

printf 'Test 2: apply prunes superseded unused versions and keeps pins/newest\n'
apply_rc=0
apply_out=$(prune_superseded_opencode_runtimes --apply --keep 1 --protect 9.0.1 --runtime-root "$ROOT") || apply_rc=$?
assert_eq "apply status" "0" "$apply_rc"
assert_eq "active pin retained" "present" "$(exists "$ROOT/$PIN")"
assert_eq "protected rollback retained" "present" "$(exists "$ROOT/9.0.1")"
assert_eq "newest of major line retained" "present" "$(exists "$ROOT/9.1.0")"
assert_eq "superseded 9.0.2 pruned" "absent" "$(exists "$ROOT/9.0.2")"
assert_eq "superseded 9.0.3 pruned" "absent" "$(exists "$ROOT/9.0.3")"
assert_eq "dead install staging pruned" "absent" "$(exists "$ROOT/.9.0.2.install.$DEAD_PID")"
assert_eq "dead stale staging pruned" "absent" "$(exists "$ROOT/.9.0.2.stale.$DEAD_PID")"
assert_eq "live installer staging retained" "present" "$(exists "$ROOT/.9.0.2.install.$$")"
assert_eq "non-version entry untouched" "present" "$(exists "$ROOT/not-a-version")"

printf 'Test 3: a version a live process runs from is skipped\n'
assert_eq "live-process version retained" "present" "$(exists "$ROOT/9.0.4")"
assert_eq "live-process skip reported" "1" "$(grep -c 'skip   9.0.4' <<<"$apply_out")"
kill "$LIVE_PID" 2>/dev/null || true
wait "$LIVE_PID" 2>/dev/null || true
LIVE_PID=""
prune_superseded_opencode_runtimes --apply --keep 1 --protect 9.0.1 --runtime-root "$ROOT" >/dev/null
assert_eq "version pruned once its process exits" "absent" "$(exists "$ROOT/9.0.4")"

printf 'Test 4: apply with --lock skips while the provisioning lock is held\n'
mkdir -p "$ROOT/9.0.0" "$SANDBOX/state/opencode-pin-repair.lock"
lock_out=$(prune_superseded_opencode_runtimes --apply --lock --keep 1 --protect 9.0.1 --runtime-root "$ROOT")
assert_eq "held lock prunes nothing" "present" "$(exists "$ROOT/9.0.0")"
assert_eq "held lock reported" "1" "$(grep -c 'provisioning lock held' <<<"$lock_out")"
assert_eq "held lock left in place" "present" "$(exists "$SANDBOX/state/opencode-pin-repair.lock")"
rmdir "$SANDBOX/state/opencode-pin-repair.lock"
prune_superseded_opencode_runtimes --apply --lock --keep 1 --protect 9.0.1 --runtime-root "$ROOT" >/dev/null
assert_eq "free lock prunes superseded version" "absent" "$(exists "$ROOT/9.0.0")"
assert_eq "lock released after prune" "absent" "$(exists "$SANDBOX/state/opencode-pin-repair.lock")"

printf 'Test 5: invalid keep count and missing root\n'
invalid_rc=0
prune_superseded_opencode_runtimes --keep abc --runtime-root "$ROOT" >/dev/null 2>&1 || invalid_rc=$?
assert_eq "invalid keep count rejected" "1" "$invalid_rc"
missing_rc=0
prune_superseded_opencode_runtimes --apply --runtime-root "$SANDBOX/missing" >/dev/null || missing_rc=$?
assert_eq "missing runtime root is a no-op" "0" "$missing_rc"

printf 'Test 6: storage-cleanup opencode store wires the pruning preview\n'
# shellcheck disable=SC2016 # Literal source pattern, not a shell expansion.
assert_eq "dry run and apply both call the runtime cleaner" "2" \
	"$(grep -c '_sc_opencode_runtimes "\$SC_' "$SCRIPTS_DIR/storage-cleanup-helper.sh")"
store_out=$(STATE_DIR="$SANDBOX/state" bash -c 'source "$1/storage-cleanup-helper.sh"; _sc_opencode_runtimes "$SC_DRY_RUN"' _ "$SCRIPTS_DIR")
assert_eq "store preview reaches the runtime cleaner" "1" "$(grep -c '^OpenCode headless runtimes: kept' <<<"$store_out")"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
