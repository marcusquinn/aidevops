#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
GIT_SHIM="${SCRIPT_DIR}/git"
TEST_ROOT=$(mktemp -d)
TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P)
REPO="${TEST_ROOT}/repo"
LINKED="${TEST_ROOT}/linked"
FAILED_LINKED="${TEST_ROOT}/failed-linked"
RECOVERABLE_LINKED="${TEST_ROOT}/recoverable-linked"
RECOVERABLE_MISSING_LINKED="${TEST_ROOT}/recoverable-missing-linked"
MOVE_FAILED_LINKED="${TEST_ROOT}/move-failed-linked"
PRUNE_FAILED_LINKED="${TEST_ROOT}/prune-failed-linked"
REMOVE_FAILED_LINKED="${TEST_ROOT}/remove-failed-linked"
DIRTY_LINKED="${TEST_ROOT}/dirty-linked"
OWNERSHIP_LINKED="${TEST_ROOT}/ownership-linked"
INTEGRATION_LINKED="${TEST_ROOT}/integration-linked"
RECOVERABLE_TRASH="${TEST_ROOT}/recoverable-trash"
RECOVERABLE_FALLBACK_SOURCE="${TEST_ROOT}/recoverable-fallback-source"
RECOVERABLE_FALLBACK_HOME="${TEST_ROOT}/recoverable-fallback-home"
RECOVERABLE_FALLBACK_BIN="${TEST_ROOT}/recoverable-fallback-bin"
SHIM_BIN="${TEST_ROOT}/bin"
TEST_BASH_DIR=$(dirname "$(command -p -v bash)")
# Retain the system default tools on non-FHS runners, not just /usr/bin.
TEST_SYSTEM_PATH=$(command -p getconf PATH)
TEST_PATH="${SHIM_BIN}:${TEST_BASH_DIR}:${TEST_SYSTEM_PATH}"
QUERY_FAILING_GIT="${TEST_ROOT}/query-failing-git"
MALFORMED_QUERY_GIT="${TEST_ROOT}/malformed-query-git"
ALIAS_QUERY_GIT="${TEST_ROOT}/alias-query-git"
POST_PRUNE_QUERY_FAILING_GIT="${TEST_ROOT}/post-prune-query-failing-git"
POST_PRUNE_QUERY_STATE="${TEST_ROOT}/post-prune-query-state"
POST_PRUNE_MARKER="${TEST_ROOT}/post-prune-invoked"
RUNTIME_PID=""

teardown() {
	if [[ "$RUNTIME_PID" =~ ^[0-9]+$ ]]; then
		kill "$RUNTIME_PID" 2>/dev/null || true
		wait "$RUNTIME_PID" 2>/dev/null || true
	fi
	rm -rf "$TEST_ROOT"
	return 0
}
trap teardown EXIT

mkdir -p "$REPO" "$SHIM_BIN"
"$TEST_NATIVE_GIT" -C "$REPO" init -q -b main
"$TEST_NATIVE_GIT" -C "$REPO" config user.name Test
"$TEST_NATIVE_GIT" -C "$REPO" config user.email test@example.invalid
"$TEST_NATIVE_GIT" -C "$REPO" config commit.gpgsign false
# The canonical Git guard identifies managed roots via .aidevops.json or the
# repository registry. Keep this fixture explicitly managed so the direct-prune
# assertion does not depend on the developer's personal repos.json.
printf '{}\n' >"${REPO}/.aidevops.json"
# An unregistered .aidevops.json marker inside a temp root is deliberately
# exempt from the canonical guard (and mktemp roots are temp roots on CI), so
# register the fixture through an isolated repository registry instead.
# The lifecycle executor reads "$HOME/.config/aidevops/repos.json" for the
# fixture HOME used by the helper invocations below.
AIDEVOPS_REPOS_FILE="${TEST_ROOT}/home/.config/aidevops/repos.json"
mkdir -p "${AIDEVOPS_REPOS_FILE%/*}"
printf '{"initialized_repos":[{"slug":"testowner/testrepo","path":"%s"}]}\n' "$REPO" >"$AIDEVOPS_REPOS_FILE"
export AIDEVOPS_REPOS_FILE
# Registry-driven retirement reads the repository config under $HOME.
export HOME="${TEST_ROOT}/home"
printf 'seed\n' >"${REPO}/README.md"
"$TEST_NATIVE_GIT" -C "$REPO" add README.md
"$TEST_NATIVE_GIT" -C "$REPO" commit -q -m seed
# Registry-authorised retirement (GH#38667) refuses trees the lifecycle registry
# did not enrol, so the removed fixture is created through the registry path.
AIDEVOPS_LIFECYCLE_STATE_DIR="${TEST_ROOT}/lifecycle-state"
export AIDEVOPS_LIFECYCLE_STATE_DIR
# Args: $1=worktree path, $2=new branch name.
create_enrolled_worktree() {
	local wt_path="$1"
	local wt_branch="$2"
	local creator_pid=""
	# Short-lived creator: retirement waits for the creating caller to exit.
	sleep 2 &
	creator_pid=$!
	python3 "${SCRIPT_DIR}/../worker-lifecycle/worker-registry.py" --state-dir "$AIDEVOPS_LIFECYCLE_STATE_DIR" \
		create-worktree --repo "$REPO" --path "$wt_path" --ref HEAD --pid "$creator_pid" \
		--session-id fixture-creator --initialize -- -b "$wt_branch" >/dev/null
	wait "$creator_pid" || true
	return 0
}
create_enrolled_worktree "$LINKED" feature/prune-test
create_enrolled_worktree "$RECOVERABLE_LINKED" feature/recoverable-success
"$TEST_NATIVE_GIT" -C "$REPO" worktree add -q -b feature/recoverable-missing "$RECOVERABLE_MISSING_LINKED"
"$TEST_NATIVE_GIT" -C "$REPO" worktree add -q -b feature/recoverable-move-failure "$MOVE_FAILED_LINKED"
create_enrolled_worktree "$PRUNE_FAILED_LINKED" feature/recoverable-prune-failure
"$TEST_NATIVE_GIT" -C "$REPO" worktree add -q -b feature/recoverable-remove-failure "$REMOVE_FAILED_LINKED"
"$TEST_NATIVE_GIT" -C "$REPO" worktree add -q -b feature/recoverable-dirty "$DIRTY_LINKED"
"$TEST_NATIVE_GIT" -C "$REPO" worktree add -q -b feature/recoverable-ownership "$OWNERSHIP_LINKED"
create_enrolled_worktree "$INTEGRATION_LINKED" feature/recoverable-integration
"$TEST_NATIVE_GIT" -C "$REPO" worktree add -q -b feature/recoverable-home-archive "$RECOVERABLE_FALLBACK_SOURCE"
ln -s "$GIT_SHIM" "${SHIM_BIN}/git"

if PATH="$TEST_PATH" git -C "$REPO" worktree prune >/dev/null 2>&1; then
	printf 'FAIL canonical Git shim unexpectedly allowed direct metadata prune\n'
	exit 1
fi

mkdir -p "${TEST_ROOT}/home"
if ! output=$(
	cd "$REPO" || exit 1
	HOME="${TEST_ROOT}/home" PATH="$TEST_PATH" \
		bash "${SCRIPT_DIR}/worktree-helper.sh" remove "$LINKED" 2>&1
); then
	printf 'FAIL worktree-helper removal failed with canonical Git shim active: %s\n' "$output"
	exit 1
fi

if "$TEST_NATIVE_GIT" -C "$REPO" worktree list --porcelain | grep -Fx "worktree $LINKED" >/dev/null; then
	printf 'FAIL linked worktree metadata remains after helper removal\n'
	exit 1
fi

printf 'PASS worktree-helper prunes metadata with canonical Git shim active\n'

# SKIP: `worktree-helper.sh remove` retires through the lifecycle registry
# (GH#38667) and never runs the archive-first `worktree prune` step, so a prune
# failure cannot be injected through that command any more. The partial-cleanup
# contract stays covered by the direct prune_missing_worktree_metadata cases.
printf 'SKIP worktree-helper prune-failure guidance: remove is registry-driven (GH#38667); covered by direct prune cases below\n'

cat >"$QUERY_FAILING_GIT" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"worktree list --porcelain"* ]]; then
	exit 1
fi
exec "$TEST_NATIVE_GIT" "$@"
EOF
chmod +x "$QUERY_FAILING_GIT"
# shellcheck source=../audit-worktree-removal-helper.sh
source "${SCRIPT_DIR}/audit-worktree-removal-helper.sh"
if AIDEVOPS_REAL_GIT_BIN="$QUERY_FAILING_GIT" \
	prune_missing_worktree_metadata "$REPO" "${TEST_ROOT}/missing-query-target"; then
	printf 'FAIL metadata query failure was treated as successful cleanup\n'
	exit 1
fi
printf 'PASS metadata query failure cannot report cleanup success\n'

cat >"$MALFORMED_QUERY_GIT" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"worktree list --porcelain -z"* ]]; then
	case "${MALFORMED_QUERY_MODE:?}" in
	missing-identity) printf 'worktree %s\0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	empty-head) printf 'worktree %s\0HEAD \0branch refs/heads/test\0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	empty-branch) printf 'worktree %s\0HEAD 0123456789abcdef0123456789abcdef01234567\0branch \0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	whitespace-head) printf 'worktree %s\0HEAD \t\0branch refs/heads/test\0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	invalid-head) printf 'worktree %s\0HEAD deadbeef\0branch refs/heads/test\0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	whitespace-branch) printf 'worktree %s\0HEAD 0123456789abcdef0123456789abcdef01234567\0branch \t\0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	invalid-branch) printf 'worktree %s\0HEAD 0123456789abcdef0123456789abcdef01234567\0branch refs/heads/bad..name\0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	invalid-namespace) printf 'worktree %s\0HEAD 0123456789abcdef0123456789abcdef01234567\0branch refs/tags/test\0\0' "${MALFORMED_QUERY_OTHER:?}" ;;
	*) exit 1 ;;
	esac
	exit 0
fi
exec "$TEST_NATIVE_GIT" "$@"
EOF
chmod +x "$MALFORMED_QUERY_GIT"
for malformed_query_mode in missing-identity empty-head empty-branch whitespace-head invalid-head \
	whitespace-branch invalid-branch invalid-namespace; do
	if AIDEVOPS_REAL_GIT_BIN="$MALFORMED_QUERY_GIT" \
		MALFORMED_QUERY_MODE="$malformed_query_mode" \
		MALFORMED_QUERY_OTHER="${TEST_ROOT}/different-malformed-target" \
		prune_missing_worktree_metadata "$REPO" "${TEST_ROOT}/missing-malformed-query-target"; then
		printf 'FAIL malformed status-zero metadata mode %s was treated as authoritative absence\n' \
			"$malformed_query_mode"
		exit 1
	fi
done
printf 'PASS malformed status-zero metadata cannot prove exact target absence\n'

alias_physical_parent="${TEST_ROOT}/metadata-physical-parent"
alias_logical_parent="${TEST_ROOT}/metadata-logical-parent"
alias_target="${alias_logical_parent}/missing-alias-target"
mkdir -p "$alias_physical_parent"
ln -s "$alias_physical_parent" "$alias_logical_parent"
alias_physical_target="$(cd "$alias_physical_parent" && pwd -P)/missing-alias-target"
cat >"$ALIAS_QUERY_GIT" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"worktree list --porcelain -z"* ]]; then
	printf 'worktree %s\0HEAD 0123456789abcdef0123456789abcdef01234567\0branch refs/heads/test\0\0' \
		"${ALIAS_QUERY_PHYSICAL:?}"
	exit 0
fi
exec "$TEST_NATIVE_GIT" "$@"
EOF
chmod +x "$ALIAS_QUERY_GIT"
if ! ALIAS_QUERY_PHYSICAL="$alias_physical_target" \
	_worktree_metadata_contains_path "$ALIAS_QUERY_GIT" "$REPO" "$alias_target"; then
	printf 'FAIL physical parent alias did not match exact Git metadata\n'
	exit 1
fi
printf 'PASS physical parent alias matches exact missing-worktree metadata\n'

if (
	_worktree_cleanup_real_git() {
		return 0
	}
	prune_missing_worktree_metadata "$REPO" "${TEST_ROOT}/missing-empty-git-target"
); then
	printf 'FAIL empty native Git path was treated as successful cleanup\n'
	exit 1
fi
printf 'PASS empty native Git path cannot report cleanup success\n'

cat >"$POST_PRUNE_QUERY_FAILING_GIT" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"worktree list --porcelain"* ]]; then
	query_count=0
	if [[ -f "${POST_PRUNE_QUERY_STATE_FOR_TEST:?}" ]]; then
		read -r query_count <"$POST_PRUNE_QUERY_STATE_FOR_TEST"
	fi
	query_count=$((query_count + 1))
	printf '%s\n' "$query_count" >"$POST_PRUNE_QUERY_STATE_FOR_TEST"
	if [[ "$query_count" -eq 1 ]]; then
		printf 'worktree %s\0HEAD 0123456789abcdef0123456789abcdef01234567\0branch refs/heads/test\0\0' \
			"${POST_PRUNE_TARGET_FOR_TEST:?}"
		exit 0
	fi
	exit 1
fi
if [[ "$*" == *"worktree prune"* ]]; then
	: >"${POST_PRUNE_MARKER_FOR_TEST:?}"
	exit 0
fi
exec "$TEST_NATIVE_GIT" "$@"
EOF
chmod +x "$POST_PRUNE_QUERY_FAILING_GIT"
if AIDEVOPS_REAL_GIT_BIN="$POST_PRUNE_QUERY_FAILING_GIT" \
	POST_PRUNE_QUERY_STATE_FOR_TEST="$POST_PRUNE_QUERY_STATE" \
	POST_PRUNE_MARKER_FOR_TEST="$POST_PRUNE_MARKER" \
	POST_PRUNE_TARGET_FOR_TEST="${TEST_ROOT}/missing-post-prune-query-target" \
	prune_missing_worktree_metadata "$REPO" "${TEST_ROOT}/missing-post-prune-query-target"; then
	printf 'FAIL post-prune metadata query failure was treated as successful cleanup\n'
	exit 1
fi
post_prune_query_count=""
IFS= read -r post_prune_query_count <"$POST_PRUNE_QUERY_STATE" || post_prune_query_count=""
if [[ "$post_prune_query_count" != "2" || ! -e "$POST_PRUNE_MARKER" ]]; then
	printf 'FAIL post-prune query fixture did not reach prune and the second metadata query\n'
	exit 1
fi
printf 'PASS post-prune metadata query failure cannot report cleanup success\n'
