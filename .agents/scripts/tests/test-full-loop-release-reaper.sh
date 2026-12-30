#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Tests the stale release worktree reaper (GH#37339). Removal is recorded by a
# stub; the audited fence itself is covered by test-full-loop-release-helper.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"
mkdir -p "$HOME"

# shellcheck source=../full-loop-release-worktree-lib.sh
source "$SCRIPT_DIR/full-loop-release-worktree-lib.sh"

REMOVED_LOG="$ROOT/removed.log"
_full_loop_release_remove_worktree() {
	printf '%s %s\n' "${1##*/}" "$2" >>"$REMOVED_LOG"
	return 0
}

FAILURES=0
check() {
	local label="$1"
	local condition="$2"
	if [[ "$condition" == "true" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s\n' "$label"
		FAILURES=$((FAILURES + 1))
	fi
	return 0
}

removed() {
	[[ -f "$REMOVED_LOG" ]] && grep -qxF -- "$1 $2" "$REMOVED_LOG" && echo true || echo false
	return 0
}

# Inverse of removed(); shell comparison so BSD sed (no ';t;' labels) is not needed.
not_removed() {
	local name="$1"
	local reason="$2"
	if [[ "$(removed "$name" "$reason")" == true ]]; then
		echo false
	else
		echo true
	fi
	return 0
}

count_removed() {
	[[ -f "$REMOVED_LOG" ]] || {
		echo 0
		return 0
	}
	wc -l <"$REMOVED_LOG" | tr -d ' '
	return 0
}

# A guaranteed-dead PID.
sleep 0 &
DEAD_PID=$!
wait "$DEAD_PID" || true
LIVE_PID=$$

age_path() {
	local ts
	ts=$(date -v-2H +%Y%m%d%H%M 2>/dev/null || date -d '2 hours ago' +%Y%m%d%H%M)
	touch -t "$ts" "$1"
	return 0
}

BASE="$ROOT/worktrees"
mkdir -p "$BASE"
# Real detached worktrees of an empty commit, so the reaper's git status probe
# succeeds; a failed probe must keep the tree (case 6).
REPO="$ROOT/repo"
git -c init.defaultBranch=main init -q "$REPO"
git -C "$REPO" -c user.name=reaper-test -c user.email=reaper-test@example.invalid \
	commit -q --allow-empty -m init
make_tree() {
	local name="$1"
	local age="${2:-old}"
	git -C "$REPO" worktree add -q --detach "$BASE/$name" HEAD
	if [[ "$age" == "old" ]]; then
		age_path "$BASE/$name/.git"
		age_path "$BASE/$name"
	fi
	return 0
}

reset_case() {
	rm -rf "$BASE" "$REMOVED_LOG"
	git -C "$REPO" worktree prune
	mkdir -p "$BASE"
	return 0
}

# 1. Dead-owner idle trees are removed with the matching reason (GH#37339, GH#42961).
reset_case
make_tree "aidevops-release-reconcile-3.39.1-${DEAD_PID}"
make_tree "aidevops-release-control-${DEAD_PID}"
make_tree "aidevops-release-control-verifier-${DEAD_PID}"
make_tree "aidevops-release-500-${DEAD_PID}"
_full_loop_release_reap_stale_release_worktrees "$BASE" "" "" "" 10
check "reconcile removed" "$(removed "aidevops-release-reconcile-3.39.1-${DEAD_PID}" release-reconcile-stale)"
check "control removed" "$(removed "aidevops-release-control-${DEAD_PID}" release-control-stale)"
check "control verifier removed" "$(removed "aidevops-release-control-verifier-${DEAD_PID}" release-control-stale)"
check "preparation removed" "$(removed "aidevops-release-500-${DEAD_PID}" release-preparation-stale)"

# 2. Keep rules.
reset_case
make_tree "aidevops-release-501-${LIVE_PID}"
make_tree "aidevops-release-502-${DEAD_PID}" young
make_tree "aidevops-release-control-${LIVE_PID}"
make_tree "aidevops-release-control-verifier-${DEAD_PID}" young
make_tree "aidevops-release-control-other-${DEAD_PID}"
make_tree "aidevops-release-control-verifier-${DEAD_PID}x"
make_tree "aidevops-release-aggregate-recovery-503-${DEAD_PID}"
make_tree "aidevops-release-504-${DEAD_PID}x"
mkdir -p "$BASE/aidevops-release-505-${DEAD_PID}"
mkdir -p "$ROOT/elsewhere"
printf 'gitdir: x\n' >"$ROOT/elsewhere/.git"
ln -s "$ROOT/elsewhere" "$BASE/aidevops-release-506-${DEAD_PID}"
age_path "$BASE/aidevops-release-505-${DEAD_PID}"
_full_loop_release_reap_stale_release_worktrees "$BASE" "" "" "" 10
check "keeps live, young, foreign, symlink, no .git" "$([[ "$(count_removed)" == 0 ]] && echo true || echo false)"

# 3. Lane protection.
reset_case
make_tree "aidevops-release-600-${DEAD_PID}"
make_tree "aidevops-release-601-${DEAD_PID}"
make_tree "aidevops-release-reconcile-3.40.0-${DEAD_PID}"
make_tree "aidevops-release-reconcile-3.40.1-${DEAD_PID}"
_full_loop_release_reap_stale_release_worktrees "$BASE" "" "600" "3.40.0" 10
check "lane PR kept" "$(not_removed "aidevops-release-600-${DEAD_PID}" release-preparation-stale)"
check "lane version kept" "$(not_removed "aidevops-release-reconcile-3.40.0-${DEAD_PID}" release-reconcile-stale)"
check "other PR reaped" "$(removed "aidevops-release-601-${DEAD_PID}" release-preparation-stale)"
check "other version reaped" "$(removed "aidevops-release-reconcile-3.40.1-${DEAD_PID}" release-reconcile-stale)"
reset_case
make_tree "aidevops-release-602-${DEAD_PID}"
make_tree "aidevops-release-control-${DEAD_PID}"
make_tree "aidevops-release-control-verifier-${DEAD_PID}"
_full_loop_release_reap_stale_release_worktrees "$BASE" "$DEAD_PID" "" "" 10
check "lane executor PID kept" "$([[ "$(count_removed)" == 0 ]] && echo true || echo false)"

# 4. Limit.
reset_case
make_tree "aidevops-release-700-${DEAD_PID}"
make_tree "aidevops-release-701-${DEAD_PID}"
make_tree "aidevops-release-702-${DEAD_PID}"
_full_loop_release_reap_stale_release_worktrees "$BASE" "" "" "" 2
check "limit honoured" "$([[ "$(count_removed)" == 2 ]] && echo true || echo false)"

# 5. Lane wrapper: read failure reaps nothing; no lane / inactive lane protects nothing.
export AIDEVOPS_WORKTREE_BASE_DIR="$BASE"
reset_case
make_tree "aidevops-release-800-${DEAD_PID}"
STUB_LANE_RC=0
STUB_LANE_JSON=''
release_lane_read() {
	_AIDEVOPS_RELEASE_LANE_JSON="$STUB_LANE_JSON"
	return "$STUB_LANE_RC"
}
REPO_ROOT="$REPO"
STUB_LANE_RC=75
_full_loop_release_reap_with_lane owner/repo 10
check "lane read failure reaps nothing" "$([[ "$(count_removed)" == 0 ]] && echo true || echo false)"
STUB_LANE_RC=2
_full_loop_release_reap_with_lane owner/repo 10
check "no lane protects nothing" "$([[ "$(count_removed)" == 1 ]] && echo true || echo false)"
reset_case
make_tree "aidevops-release-801-${DEAD_PID}"
make_tree "aidevops-release-802-${DEAD_PID}"
make_tree "aidevops-release-reconcile-3.41.0-${DEAD_PID}"
make_tree "aidevops-release-reconcile-3.41.0-${LIVE_PID}"
STUB_LANE_RC=0
STUB_LANE_JSON="{\"active\":true,\"source_pr\":801,\"tag\":\"v3.41.0\",\"executor\":{\"pid\":${LIVE_PID}}}"
_full_loop_release_reap_with_lane owner/repo 10
check "active lane keeps its executor reconcile tree and reaps dead-executor same-tag tree" "$([[ "$(count_removed)" == 2 ]] && [[ "$(removed "aidevops-release-802-${DEAD_PID}" release-preparation-stale)" == true ]] && [[ "$(removed "aidevops-release-reconcile-3.41.0-${DEAD_PID}" release-reconcile-stale)" == true ]] && [[ "$(not_removed "aidevops-release-reconcile-3.41.0-${LIVE_PID}" release-reconcile-stale)" == true ]] && echo true || echo false)"
reset_case
make_tree "aidevops-release-803-${DEAD_PID}"
STUB_LANE_JSON='{"active":false,"source_pr":803,"tag":null,"executor":{"pid":1}}'
_full_loop_release_reap_with_lane owner/repo 10
check "inactive lane protects nothing" "$([[ "$(count_removed)" == 1 ]] && echo true || echo false)"

# 5b. Only the lane repository's trees are candidates (GH#37433).
reset_case
OTHER="$ROOT/other"
git -c init.defaultBranch=main init -q "$OTHER"
git -C "$OTHER" -c user.name=reaper-test -c user.email=reaper-test@example.invalid \
	commit -q --allow-empty -m init
git -C "$OTHER" worktree add -q --detach "$BASE/aidevops-release-950-${DEAD_PID}" HEAD
age_path "$BASE/aidevops-release-950-${DEAD_PID}/.git"
age_path "$BASE/aidevops-release-950-${DEAD_PID}"
git -C "$OTHER" worktree add -q --detach "$BASE/aidevops-release-control-${DEAD_PID}" HEAD
age_path "$BASE/aidevops-release-control-${DEAD_PID}/.git"
age_path "$BASE/aidevops-release-control-${DEAD_PID}"
make_tree "aidevops-release-951-${DEAD_PID}"
make_tree "aidevops-release-control-verifier-${DEAD_PID}"
STUB_LANE_RC=2
_full_loop_release_reap_with_lane owner/repo 10
check "other repository tree kept" "$(not_removed "aidevops-release-950-${DEAD_PID}" release-preparation-stale)"
check "other repository control tree kept" "$(not_removed "aidevops-release-control-${DEAD_PID}" release-control-stale)"
check "own repository tree reaped" "$(removed "aidevops-release-951-${DEAD_PID}" release-preparation-stale)"
check "own repository control verifier tree reaped" "$(removed "aidevops-release-control-verifier-${DEAD_PID}" release-control-stale)"

# 5c. Inherited repository-location variables must not redirect identity probes.
reset_case
git -C "$OTHER" worktree prune
git -C "$OTHER" worktree add -q --detach "$BASE/aidevops-release-960-${DEAD_PID}" HEAD
age_path "$BASE/aidevops-release-960-${DEAD_PID}/.git"
age_path "$BASE/aidevops-release-960-${DEAD_PID}"
make_tree "aidevops-release-961-${DEAD_PID}"
STUB_LANE_RC=2
GIT_COMMON_DIR="$OTHER/.git" GIT_DIR="$OTHER/.git" _full_loop_release_reap_with_lane owner/repo 10
check "inherited GIT_* keeps other repository tree" "$(not_removed "aidevops-release-960-${DEAD_PID}" release-preparation-stale)"
check "inherited GIT_* still reaps own tree" "$(removed "aidevops-release-961-${DEAD_PID}" release-preparation-stale)"

# 6. Fail closed: a failed status probe or a dirty tree is kept.
reset_case
BROKEN="$BASE/aidevops-release-900-${DEAD_PID}"
mkdir -p "$BROKEN"
printf 'gitdir: x\n' >"$BROKEN/.git"
age_path "$BROKEN/.git"
age_path "$BROKEN"
make_tree "aidevops-release-901-${DEAD_PID}"
printf 'wip\n' >"$BASE/aidevops-release-901-${DEAD_PID}/wip.txt"
age_path "$BASE/aidevops-release-901-${DEAD_PID}/wip.txt"
age_path "$BASE/aidevops-release-901-${DEAD_PID}"
make_tree "aidevops-release-902-${DEAD_PID}"
_full_loop_release_reap_stale_release_worktrees "$BASE" "" "" "" 10
check "status probe failure keeps tree" "$(not_removed "aidevops-release-900-${DEAD_PID}" release-preparation-stale)"
check "dirty tree kept" "$(not_removed "aidevops-release-901-${DEAD_PID}" release-preparation-stale)"
check "clean sibling still reaped" "$(removed "aidevops-release-902-${DEAD_PID}" release-preparation-stale)"

# 7. GH#37424: a freshly created Spotlight marker (which also bumps the root
# mtime) does not reset idleness; any other recent entry still does.
reset_case
printf '/.metadata_never_index\n' >>"$REPO/.git/info/exclude"
make_tree "aidevops-release-reconcile-3.39.2-${DEAD_PID}"
: >"$BASE/aidevops-release-reconcile-3.39.2-${DEAD_PID}/.metadata_never_index"
make_tree "aidevops-release-reconcile-3.39.3-${DEAD_PID}"
touch "$BASE/aidevops-release-reconcile-3.39.3-${DEAD_PID}/.git"
_full_loop_release_reap_stale_release_worktrees "$BASE" "" "" "" 10
check "marker-only change still idle" "$(removed "aidevops-release-reconcile-3.39.2-${DEAD_PID}" release-reconcile-stale)"
check "other recent entry keeps tree" "$(not_removed "aidevops-release-reconcile-3.39.3-${DEAD_PID}" release-reconcile-stale)"

# 8. GH#37424: newest-first, so low-numbered legacy trees cannot spend the limit.
reset_case
make_tree "aidevops-release-35956-${DEAD_PID}"
make_tree "aidevops-release-reconcile-3.39.4-${DEAD_PID}"
_full_loop_release_reap_stale_release_worktrees "$BASE" "" "" "" 1
check "newest candidate attempted first" "$([[ "$(count_removed)" == 1 ]] && [[ "$(removed "aidevops-release-reconcile-3.39.4-${DEAD_PID}" release-reconcile-stale)" == true ]] && echo true || echo false)"

# 9. Only the empty root marker file is ignored; anything else with that name
# is task data and counts as activity (directly on the idleness helper).
recently_active() {
	if _full_loop_release_tree_recently_active "$1"; then echo true; else echo false; fi
	return 0
}
idle() {
	if _full_loop_release_tree_recently_active "$1"; then echo false; else echo true; fi
	return 0
}
reset_case
for marker_case in empty nonempty dir nested symlink; do
	make_tree "aidevops-release-reconcile-3.39.9-${marker_case}"
done
MARKER_TREE="$BASE/aidevops-release-reconcile-3.39.9"
: >"${MARKER_TREE}-empty/.metadata_never_index"
printf 'task data\n' >"${MARKER_TREE}-nonempty/.metadata_never_index"
mkdir "${MARKER_TREE}-dir/.metadata_never_index"
age_path "${MARKER_TREE}-dir/.metadata_never_index"
touch "${MARKER_TREE}-dir/.metadata_never_index/task.txt"
mkdir "${MARKER_TREE}-nested/sub"
: >"${MARKER_TREE}-nested/sub/.metadata_never_index"
age_path "${MARKER_TREE}-nested/sub"
ln -s "$ROOT/elsewhere" "${MARKER_TREE}-symlink/.metadata_never_index"
check "empty root marker is idle" "$(idle "${MARKER_TREE}-empty")"
check "non-empty marker counts" "$(recently_active "${MARKER_TREE}-nonempty")"
check "marker directory contents count" "$(recently_active "${MARKER_TREE}-dir")"
check "nested marker-named entry counts" "$(recently_active "${MARKER_TREE}-nested")"
check "marker symlink counts" "$(recently_active "${MARKER_TREE}-symlink")"
check "unreadable tree fails closed" "$(recently_active "$BASE/missing-tree")"

# 10. GH#42233: _full_loop_release_declare_lifecycle_owner binds worktree
# creation to this executor PID rather than an inherited Pulse service unit.
owner_decl_ok="false"
if (
	export AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT="aidevops-supervisor-pulse.service"
	export SYSTEMD_EXEC_PID="999999"
	export AIDEVOPS_WORKTREE_CREATE_OWNER_PID="999999"
	export AIDEVOPS_LIFECYCLE_DISABLED=1
	_full_loop_release_declare_lifecycle_owner
	[[ "${AIDEVOPS_WORKTREE_CREATE_OWNER_PID:-}" == "$$" ]] &&
		[[ "${AIDEVOPS_WORKTREE_CREATE_SESSION:-}" == release:*:"$$" ]]
); then
	owner_decl_ok="true"
fi
check "declare_lifecycle_owner binds AIDEVOPS_WORKTREE_CREATE_OWNER_PID to executor" "$owner_decl_ok"

# 11. GH#42233: remove_worktree_path_permanently logs a skipped event when
# native/lifecycle removal refuses.
skip_log_ok="false"
if (
	export AIDEVOPS_CLEANUP_LOG="$ROOT/removal-audit.log"
	# shellcheck source=../audit-worktree-removal-helper.sh
	source "$SCRIPT_DIR/audit-worktree-removal-helper.sh"
	worktree_removal_guard() { return 0; }
	_worktree_remove_with_native_git() { return 1; }
	rc=0
	remove_worktree_path_permanently "$BASE/fake-control-tree" "test-caller" "release-control-stale" "release_worktree=release-control-stale" || rc=$?
	[[ "$rc" -eq 1 ]] &&
		[[ -f "$AIDEVOPS_CLEANUP_LOG" ]] &&
		grep -q 'worktree-skipped' "$AIDEVOPS_CLEANUP_LOG" &&
		grep -q 'lifecycle-refused' "$AIDEVOPS_CLEANUP_LOG"
); then
	skip_log_ok="true"
fi
check "remove_worktree_path_permanently logs lifecycle-refused skip" "$skip_log_ok"

# 12. GH#42833, GH#42961: _full_loop_release_repo_in_cleanup_scope refuses
# operations when the lifecycle registry is active and the canonical repository
# is outside repos.json explicit cleanup scope, naming --sync-only registration.
scope_preflight_ok="false"
if (
	export AIDEVOPS_LIFECYCLE_DISABLED=0
	export AIDEVOPS_PRIVATE_WORKLOAD=0
	export AIDEVOPS_LIFECYCLE_STATE_DIR="$ROOT/lifecycle-state"
	mkdir -p "$AIDEVOPS_LIFECYCLE_STATE_DIR" "$HOME/.config/aidevops"
	printf '{"initialized_repos":[]}\n' >"$HOME/.config/aidevops/repos.json"
	err_unreg=$(_full_loop_release_repo_in_cleanup_scope "$REPO" "reap stale release worktrees" 2>&1 || true)
	! _full_loop_release_repo_in_cleanup_scope "$REPO" "reap stale release worktrees" 2>/dev/null &&
		[[ "$err_unreg" == *"refusing to reap stale release worktrees"* ]] &&
		[[ "$err_unreg" == *"aidevops repos add"* ]] &&
		[[ "$err_unreg" == *"--sync-only"* ]] &&
		jq -cn --arg p "$REPO" '{"initialized_repos":[{"slug":"test/repo","path":$p,"pulse":false,"maintenance":false,"local_only":true}]}' >"$HOME/.config/aidevops/repos.json" &&
		! _full_loop_release_repo_in_cleanup_scope "$REPO" 2>/dev/null &&
		jq -cn --arg p "$REPO" '{"initialized_repos":[{"slug":"test/repo","path":$p,"pulse":false,"maintenance":false,"local_only":false}]}' >"$HOME/.config/aidevops/repos.json" &&
		_full_loop_release_repo_in_cleanup_scope "$REPO" 2>/dev/null
); then
	scope_preflight_ok="true"
fi
check "release cleanup-scope preflight guards unregistered/local_only repos with --sync-only guidance (GH#42833, GH#42961)" "$scope_preflight_ok"

# 13. GH#42961: end-to-end full-loop-release-helper.sh reap-stale against a real
# lifecycle registry fails fast with --sync-only guidance when out of scope, and
# retires dead-owner clean idle control, control-verifier, and reconcile trees
# once registered --sync-only (pulse:false, maintenance:false) while keeping
# dirty and recently active trees.
e2e_reap_ok="false"
if (
	RT_ROOT=$(cd -- "$ROOT" && pwd -P)/e2e
	RT_HOME="$RT_ROOT/home"
	RT_REPO="$RT_ROOT/aidevops"
	RT_BASE="$RT_ROOT/worktrees"
	RT_STATE="$RT_ROOT/lifecycle-state"
	RT_ARCHIVE="$RT_ROOT/archives"
	RT_BIN="$RT_ROOT/bin"
	mkdir -p "$RT_HOME/.config/aidevops" "$RT_BASE" "$RT_ARCHIVE" "$RT_BIN"
	chmod 0700 "$RT_ARCHIVE"
	git -c init.defaultBranch=main init -q "$RT_REPO"
	mkdir -p "$RT_REPO/.agents/scripts"
	: >"$RT_REPO/aidevops.sh"
	: >"$RT_REPO/.agents/scripts/version-manager.sh"
	git -C "$RT_REPO" add aidevops.sh .agents/scripts/version-manager.sh
	git -C "$RT_REPO" -c user.name=reaper-test -c user.email=reaper-test@example.invalid \
		commit -q -m init

	cat >"$RT_BIN/gh" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "repo" && "${2:-}" == "view" ]]; then
	printf 'test/repo\n'
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "--include" ]]; then
	printf 'HTTP/2.0 404\n'
	exit 1
fi
printf 'gh: Not Found (HTTP 404)\n' >&2
exit 1
EOF
	chmod +x "$RT_BIN/gh"

	export HOME="$RT_HOME"
	export PATH="$RT_BIN:$PATH"
	export AIDEVOPS_LIFECYCLE_DISABLED=0
	export AIDEVOPS_PRIVATE_WORKLOAD=0
	export AIDEVOPS_LIFECYCLE_STATE_DIR="$RT_STATE"
	export AIDEVOPS_WORKTREE_BASE_DIR="$RT_BASE"
	export AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$RT_ARCHIVE"
	export AIDEVOPS_REPO_PATH="$RT_REPO"
	export AIDEVOPS_FULL_LOOP_REPO="test/repo"
	export AIDEVOPS_CLEANUP_LOG="$RT_ROOT/cleanup.log"

	python3 -E -s -B "$SCRIPT_DIR/../worker-lifecycle/worker-registry.py" \
		--state-dir "$RT_STATE" init >/dev/null

	# Create registered release trees from a short-lived subshell so their owner
	# PID exits cleanly and is dead when reap-stale runs.
	DEAD_CREATOR_PID=$(
		bash -c '
			source "$1/full-loop-release-worktree-lib.sh"
			_full_loop_release_declare_lifecycle_owner
			worktree_create_registered "$2" "$3/aidevops-release-control-$$" HEAD --detach >/dev/null
			worktree_create_registered "$2" "$3/aidevops-release-control-verifier-$$" HEAD --detach >/dev/null
			worktree_create_registered "$2" "$3/aidevops-release-reconcile-3.39.416-$$" HEAD --detach >/dev/null
			printf "%s\n" "$$"
		' _ "$SCRIPT_DIR" "$RT_REPO" "$RT_BASE"
	)
	DIRTY_CREATOR_PID=$(
		bash -c '
			source "$1/full-loop-release-worktree-lib.sh"
			_full_loop_release_declare_lifecycle_owner
			worktree_create_registered "$2" "$3/aidevops-release-control-$$" HEAD --detach >/dev/null
			printf "%s\n" "$$"
		' _ "$SCRIPT_DIR" "$RT_REPO" "$RT_BASE"
	)
	YOUNG_CREATOR_PID=$(
		bash -c '
			source "$1/full-loop-release-worktree-lib.sh"
			_full_loop_release_declare_lifecycle_owner
			worktree_create_registered "$2" "$3/aidevops-release-control-verifier-$$" HEAD --detach >/dev/null
			printf "%s\n" "$$"
		' _ "$SCRIPT_DIR" "$RT_REPO" "$RT_BASE"
	)

	printf 'uncommitted\n' >"$RT_BASE/aidevops-release-control-${DIRTY_CREATOR_PID}/dirty.txt"
	for tree in \
		"$RT_BASE/aidevops-release-control-${DEAD_CREATOR_PID}" \
		"$RT_BASE/aidevops-release-control-verifier-${DEAD_CREATOR_PID}" \
		"$RT_BASE/aidevops-release-reconcile-3.39.416-${DEAD_CREATOR_PID}" \
		"$RT_BASE/aidevops-release-control-${DIRTY_CREATOR_PID}"; do
		find "$tree" -exec touch -t "$(date -v-2H +%Y%m%d%H%M 2>/dev/null || date -d '2 hours ago' +%Y%m%d%H%M)" {} +
	done

	# Run from RT_REPO so _full_loop_release_resolve_repo_root binds the fixture
	# repository instead of any enclosing aidevops checkout.
	cd "$RT_REPO"
	# Unregistered repos.json: fails fast non-zero with --sync-only guidance and removes nothing.
	printf '{"initialized_repos":[]}\n' >"$RT_HOME/.config/aidevops/repos.json"
	unreg_rc=0
	unreg_out=$(bash "$SCRIPT_DIR/full-loop-release-helper.sh" reap-stale --limit 50 2>&1) || unreg_rc=$?
	[[ "$unreg_rc" -ne 0 ]] &&
		[[ "$unreg_out" == *"aidevops repos add"* ]] &&
		[[ "$unreg_out" == *"--sync-only"* ]] &&
		[[ -d "$RT_BASE/aidevops-release-control-${DEAD_CREATOR_PID}" ]] &&
		[[ -d "$RT_BASE/aidevops-release-control-verifier-${DEAD_CREATOR_PID}" ]] &&
		[[ -d "$RT_BASE/aidevops-release-reconcile-3.39.416-${DEAD_CREATOR_PID}" ]] &&
		# Sync-only registration (pulse:false, maintenance:false): reap-stale retires all three
		# clean idle dead-PID trees and preserves dirty + recently active trees.
		jq -cn --arg p "$RT_REPO" '{"initialized_repos":[{"slug":"test/repo","path":$p,"pulse":false,"maintenance":false,"local_only":false}]}' >"$RT_HOME/.config/aidevops/repos.json" &&
		bash "$SCRIPT_DIR/full-loop-release-helper.sh" reap-stale --limit 50 >/dev/null 2>&1 &&
		[[ ! -e "$RT_BASE/aidevops-release-control-${DEAD_CREATOR_PID}" ]] &&
		[[ ! -e "$RT_BASE/aidevops-release-control-verifier-${DEAD_CREATOR_PID}" ]] &&
		[[ ! -e "$RT_BASE/aidevops-release-reconcile-3.39.416-${DEAD_CREATOR_PID}" ]] &&
		[[ -d "$RT_BASE/aidevops-release-control-${DIRTY_CREATOR_PID}" ]] &&
		[[ -d "$RT_BASE/aidevops-release-control-verifier-${YOUNG_CREATOR_PID}" ]]
); then
	e2e_reap_ok="true"
fi
check "reap-stale end-to-end fails fast unregistered and retires control/verifier/reconcile under --sync-only (GH#42961)" "$e2e_reap_ok"

# 14. GH#43883: mutating release commands invoked from a linked worktree of an
# unregistered repository must still refuse creation with --sync-only guidance,
# and worktree-helper.sh clean --auto --capacity must surface --sync-only on
# repository-not-in-cleanup-scope.
linked_scope_ok="false"
if (
	LW_ROOT=$(cd -- "$ROOT" && pwd -P)/linked-scope
	LW_HOME="$LW_ROOT/home"
	LW_REPO="$LW_ROOT/aidevops"
	LW_TREE="$LW_ROOT/worktrees/linked-wt"
	LW_BASE="$LW_ROOT/worktrees"
	LW_STATE="$LW_ROOT/lifecycle-state"
	LW_ARCHIVE="$LW_ROOT/archives"
	mkdir -p "$LW_HOME/.config/aidevops" "$LW_BASE" "$LW_ARCHIVE"
	chmod 0700 "$LW_ARCHIVE"
	git -c init.defaultBranch=main init -q "$LW_REPO"
	mkdir -p "$LW_REPO/.agents/scripts"
	: >"$LW_REPO/aidevops.sh"
	: >"$LW_REPO/.agents/scripts/version-manager.sh"
	git -C "$LW_REPO" add aidevops.sh .agents/scripts/version-manager.sh
	git -C "$LW_REPO" -c user.name=reaper-test -c user.email=reaper-test@example.invalid commit -q -m init
	git -C "$LW_REPO" worktree add -q -b test-linked "$LW_TREE" HEAD

	export HOME="$LW_HOME"
	export AIDEVOPS_LIFECYCLE_DISABLED=0
	export AIDEVOPS_PRIVATE_WORKLOAD=0
	export AIDEVOPS_LIFECYCLE_STATE_DIR="$LW_STATE"
	export AIDEVOPS_WORKTREE_BASE_DIR="$LW_BASE"
	export AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$LW_ARCHIVE"
	export AIDEVOPS_REPOS_JSON="$LW_HOME/.config/aidevops/repos.json"
	printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"
	python3 -E -s -B "$SCRIPT_DIR/../worker-lifecycle/worker-registry.py" --state-dir "$LW_STATE" init >/dev/null

	cd "$LW_TREE"
	rel_rc=0
	rel_out=$(bash "$SCRIPT_DIR/full-loop-release-helper.sh" patch 123 2>&1) || rel_rc=$?
	clean_rc=0
	clean_out=$(bash "$SCRIPT_DIR/worktree-helper.sh" clean --auto --capacity 2>&1) || clean_rc=$?
	[[ "$rel_rc" -ne 0 ]] &&
		[[ "$rel_out" == *"aidevops repos add ${LW_REPO} --sync-only"* ]] &&
		! compgen -G "$LW_BASE/aidevops-release-*" >/dev/null &&
		[[ "$clean_rc" -ne 0 ]] &&
		[[ "$clean_out" == *"repository-not-in-cleanup-scope"* ]] &&
		[[ "$clean_out" == *"aidevops repos add ${LW_REPO} --sync-only"* ]]
); then
	linked_scope_ok="true"
fi
check "linked-worktree release creation refuses unregistered repo and cmd_clean prints --sync-only hint (GH#43883)" "$linked_scope_ok"

if [[ "$FAILURES" -ne 0 ]]; then
	printf '%s failure(s)\n' "$FAILURES"
	exit 1
fi
printf 'All release reaper tests passed\n'
exit 0
