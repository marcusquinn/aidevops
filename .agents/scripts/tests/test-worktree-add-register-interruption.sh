#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#35024: fault-inject a SIGKILL between `git worktree add` and the ownership
# registry write in worktree-helper-add.sh, then assert the interrupted
# generation is never attributed, the fetch scratch worktree did not leak, the
# guarded clean sweep preserves it, and a rerun reuses it instead of replacing it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../worktree-helper.sh"
REAL_GIT=$(command -p -v git 2>/dev/null || command -v git) || {
	printf 'FAIL git not found on PATH\n' >&2
	exit 1
}
ROOT=$(mktemp -d)
ROOT=$(cd "$ROOT" && pwd -P) || exit 1
trap 'rm -rf "$ROOT"' EXIT

REMOTE="${ROOT}/remote.git"
CANONICAL="${ROOT}/canonical"
WORKTREES="${ROOT}/worktrees"
BIN="${ROOT}/bin"
HOME="${ROOT}/home"
export HOME AIDEVOPS_WORKTREE_BASE_DIR="$WORKTREES"
# Fixture repositories do not belong to the launching app's runtime session.
# Keep lifecycle guards enabled, but enroll independently in private state.
unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
export AIDEVOPS_LIFECYCLE_STATE_DIR="${ROOT}/lifecycle"
export AIDEVOPS_FULL_LOOP_CLEANUP_DIR="${ROOT}/cleanup-receipts"
export AIDEVOPS_CLEANUP_LOG="${ROOT}/cleanup.log"
REGISTRY_DB="${HOME}/.aidevops/.agent-workspace/worktree-registry.db"
BRANCH="test/interrupted"
WT_PATH="${WORKTREES}/canonical-test-interrupted"
FAILURES=0

pass() {
	local message="$1"
	printf 'PASS %s\n' "$message"
	return 0
}

fail() {
	local message="$1"
	printf 'FAIL %s\n' "$message"
	FAILURES=$((FAILURES + 1))
	return 0
}

registered_rows() {
	local branch="$1"
	[[ -f "$REGISTRY_DB" ]] || {
		printf '0\n'
		return 0
	}
	sqlite3 "$REGISTRY_DB" "SELECT count(*) FROM worktree_owners WHERE branch = '${branch}';" 2>/dev/null || printf '0\n'
	return 0
}

# GH#41957: true when the lifecycle registry has an enrolled generation for the
# path. resolve-generation never creates one, so absence is observable.
generation_enrolled() {
	local path="$1"
	local state_dir="${2:-$AIDEVOPS_LIFECYCLE_STATE_DIR}"
	if python3 -E -s -B "${SCRIPT_DIR}/../../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" resolve-generation --path "$path" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

mkdir -p "$HOME" "$BIN"
git init -q --bare "$REMOTE"
git clone -q "$REMOTE" "$CANONICAL" 2>/dev/null
git -C "$CANONICAL" switch -q -c main
git -C "$CANONICAL" config user.name Test
git -C "$CANONICAL" config user.email test@example.invalid
git -C "$CANONICAL" commit -q --allow-empty -m seed
git -C "$CANONICAL" push -q -u origin main
git -C "$CANONICAL" remote set-head origin main

# Fault injector: after the named `git worktree add -b` succeeds, SIGKILL the
# helper before it can reach register_worktree. Fires once.
cat >"${BIN}/git" <<'GIT_WRAPPER'
#!/usr/bin/env bash
rc=0
"$AIDEVOPS_TEST_REAL_GIT" "$@" || rc=$?
if [[ "$rc" -eq 0 && " $* " == *" worktree add "* && " $* " == *" -b "* && -f "$AIDEVOPS_TEST_KILL_PIDFILE" ]]; then
	target_pid=$(cat "$AIDEVOPS_TEST_KILL_PIDFILE")
	rm -f "$AIDEVOPS_TEST_KILL_PIDFILE"
	printf 'killed %s\n' "$target_pid" >"$AIDEVOPS_TEST_KILL_MARKER"
	kill -9 "$target_pid"
fi
exit "$rc"
GIT_WRAPPER
chmod +x "${BIN}/git"
# Offline, deterministic gh: every PR/issue query is unavailable evidence.
printf '#!/usr/bin/env bash\nexit 1\n' >"${BIN}/gh"
chmod +x "${BIN}/gh"

export AIDEVOPS_TEST_REAL_GIT="$REAL_GIT"
export AIDEVOPS_TEST_KILL_PIDFILE="${ROOT}/kill.pid"
export AIDEVOPS_TEST_KILL_MARKER="${ROOT}/kill.marker"

ADD_RC=0
(
	cd "$CANONICAL" || exit 1
	PATH="${BIN}:${PATH}" AIDEVOPS_SKIP_AUTO_CLAIM=1 bash -c \
		'printf "%s" "$$" >"$1"; shift; exec "$@"' _ \
		"$AIDEVOPS_TEST_KILL_PIDFILE" "$HELPER" add "$BRANCH" >"${ROOT}/add.out" 2>&1
) || ADD_RC=$?

if [[ -f "$AIDEVOPS_TEST_KILL_MARKER" && "$ADD_RC" -ne 0 ]]; then
	pass "helper was killed between worktree creation and registration (rc=${ADD_RC})"
else
	fail "fault injection did not fire (rc=${ADD_RC}): $(tr '\n' ' ' <"${ROOT}/add.out")"
fi
[[ -d "$WT_PATH" ]] && git -C "$CANONICAL" show-ref --verify --quiet "refs/heads/${BRANCH}" &&
	pass "interrupted generation exists on disk and as a branch" ||
	fail "interrupted generation missing"
[[ "$(registered_rows "$BRANCH")" == "0" ]] &&
	pass "interrupted generation has no ownership registration" ||
	fail "interrupted generation was registered"
generation_enrolled "$WT_PATH" &&
	fail "interrupted generation was enrolled before enrollment ran" ||
	pass "interrupted generation has no lifecycle enrollment"
if compgen -G "${WORKTREES}/.canonical-fetch-*" >/dev/null; then
	fail "fetch scratch worktree leaked before the named add"
else
	pass "fetch scratch worktree was removed before the named add"
fi

# Guarded sweep: age the directory past the grace window so preservation must
# come from the remaining guards (pre-work branch / unavailable PR evidence).
touch -t 202001010000 "$WT_PATH"
(
	cd "$CANONICAL" || exit 1
	PATH="${BIN}:${PATH}" "$HELPER" clean --auto >"${ROOT}/clean.out" 2>&1
) || true
[[ -d "$WT_PATH" ]] && pass "guarded clean sweep preserves the unregistered interrupted generation" ||
	fail "guarded clean sweep removed the interrupted generation: $(tr '\n' ' ' <"${ROOT}/clean.out")"

# Rerun: the existing generation is reported and reused, never replaced.
RERUN_RC=0
(
	cd "$CANONICAL" || exit 1
	PATH="${BIN}:${PATH}" AIDEVOPS_SKIP_AUTO_CLAIM=1 "$HELPER" add "$BRANCH" >"${ROOT}/rerun.out" 2>&1
) || RERUN_RC=$?
if [[ "$RERUN_RC" -eq 0 && -d "$WT_PATH" ]] && grep -qF "Worktree already exists for branch '${BRANCH}'" "${ROOT}/rerun.out"; then
	pass "rerun reuses the interrupted generation"
else
	fail "rerun did not reuse the interrupted generation (rc=${RERUN_RC}): $(tr '\n' ' ' <"${ROOT}/rerun.out")"
fi
generation_enrolled "$WT_PATH" &&
	pass "rerun retried enrollment for the retained generation" ||
	fail "rerun left the retained generation unenrolled"

# GH#41957: framework producers (review-thread scanner, CI repair) create trees
# through `worktree-helper.sh add <branch> <path> --base <sha> --issue <task>`
# with no runtime identity. Each must be enrolled as soon as add returns.
BASE_SHA=$(git -C "$CANONICAL" rev-parse HEAD)
add_producer_tree() {
	local branch="$1"
	local path="$2"
	local task="$3"
	local out="$4"
	shift 4
	if (
		cd "$CANONICAL" || exit 1
		env "$@" PATH="${BIN}:${PATH}" AIDEVOPS_SKIP_AUTO_CLAIM=1 \
			"$HELPER" add "$branch" "$path" --base "$BASE_SHA" --issue "$task" >"$out" 2>&1
	); then
		return 0
	fi
	return 1
}

SCANNER_PATH="${WORKTREES}/canonical-pr7-review-scan-abcdef123456"
if add_producer_tree "scan/pr7" "$SCANNER_PATH" "pr-review-thread-response-7" "${ROOT}/scan.out" LC_ALL=C &&
	generation_enrolled "$SCANNER_PATH"; then
	pass "review-thread scanner worktree is enrolled at creation"
else
	fail "review-thread scanner worktree is not enrolled: $(tr '\n' ' ' <"${ROOT}/scan.out")"
fi

REPAIR_PATH="${WORKTREES}/canonical-0123456789ab-ci-repair-pr8-abcdef123456-fedcba987654-a1"
if add_producer_tree "repair/0123456789ab-pr-8-a1" "$REPAIR_PATH" "ci-repair-8" "${ROOT}/repair.out" LC_ALL=C &&
	generation_enrolled "$REPAIR_PATH"; then
	pass "CI repair worktree is enrolled at creation"
else
	fail "CI repair worktree is not enrolled: $(tr '\n' ' ' <"${ROOT}/repair.out")"
fi

# Opt-outs keep skipping enrollment exactly as _worktree_enroll_generation does.
for opt_out in AIDEVOPS_PRIVATE_WORKLOAD AIDEVOPS_LIFECYCLE_DISABLED; do
	OPT_OUT_PATH="${WORKTREES}/canonical-optout-${opt_out}"
	if add_producer_tree "optout/${opt_out}" "$OPT_OUT_PATH" "optout-task" "${ROOT}/optout.out" "${opt_out}=1" &&
		[[ -d "$OPT_OUT_PATH" ]] && ! generation_enrolled "$OPT_OUT_PATH"; then
		pass "${opt_out}=1 skips enrollment"
	else
		fail "${opt_out}=1 did not skip enrollment: $(tr '\n' ' ' <"${ROOT}/optout.out")"
	fi
done

# A refused enrollment is visible with its cause and keeps the retained tree
# reported, never a silent unowned tree. A regular file cannot be a state dir.
BAD_STATE="${ROOT}/not-a-state-dir"
: >"$BAD_STATE"
REFUSED_PATH="${WORKTREES}/canonical-pr9-review-refused"
REFUSED_RC=0
add_producer_tree "scan/pr9" "$REFUSED_PATH" "pr-review-thread-response-9" "${ROOT}/refused.out" \
	"AIDEVOPS_LIFECYCLE_STATE_DIR=${BAD_STATE}" || REFUSED_RC=$?
if [[ "$REFUSED_RC" -ne 0 && -d "$REFUSED_PATH" ]] &&
	grep -qF "Generation enrollment refused" "${ROOT}/refused.out" &&
	grep -qF "Worktree retained: generation enrollment failed: " "${ROOT}/refused.out"; then
	pass "enrollment refusal is reported with its cause and the retained tree path"
else
	fail "enrollment refusal was silent or lost the tree (rc=${REFUSED_RC}): $(tr '\n' ' ' <"${ROOT}/refused.out")"
fi

# Reusing that retained tree retries enrollment; a repeated refusal still names
# its cause (CI repair classifies on this line) and still fails the add.
REUSE_RC=0
add_producer_tree "scan/pr9" "$REFUSED_PATH" "pr-review-thread-response-9" "${ROOT}/reuse-refused.out" \
	"AIDEVOPS_LIFECYCLE_STATE_DIR=${BAD_STATE}" || REUSE_RC=$?
if [[ "$REUSE_RC" -ne 0 ]] && grep -qF "Generation enrollment refused" "${ROOT}/reuse-refused.out"; then
	pass "repeated refusal on a retained tree reports its cause"
else
	fail "repeated refusal on a retained tree was silent (rc=${REUSE_RC}): $(tr '\n' ' ' <"${ROOT}/reuse-refused.out")"
fi
add_producer_tree "scan/pr9" "$REFUSED_PATH" "pr-review-thread-response-9" "${ROOT}/reuse-ok.out" LC_ALL=C || true
generation_enrolled "$REFUSED_PATH" &&
	pass "retained tree is enrolled once enrollment can succeed" ||
	fail "retained tree stayed unenrolled after a successful retry: $(tr '\n' ' ' <"${ROOT}/reuse-ok.out")"

if [[ "$FAILURES" -ne 0 ]]; then
	printf '%s failure(s)\n' "$FAILURES"
	exit 1
fi
printf 'All create-register interruption checks passed\n'
exit 0
