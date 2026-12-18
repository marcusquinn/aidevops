#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Retirement, cleanup and owner-observed continuation tests (split from test-precreation-failure-skip.sh).
# Sourced by test-precreation-failure-skip.sh; shares its sandbox, stubs and counters.

test_retiring_container_does_not_block_fresh_launch() (
	# GH#41374: real Git state; only lifecycle classification is stubbed.
	local sandbox="${TMP}/retiring-container" repo_slug="owner/repo" rc=0
	local branch="feature/auto-20261204-081300-gh41374"
	local LOGFILE="$sandbox/diagnostic.log" CLASSIFY_CALLS="$sandbox/classify-calls"
	mkdir -p "$sandbox/repo" "$sandbox/.lifecycle-retire-abc123" || return 1
	unset -f git # the file-level git stub would hide real repository state
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	local classify_mode="unavailable"
	_dlw_classify_reuse_candidate() {
		printf '%s\n' "$1" >>"$CLASSIFY_CALLS"
		case "$classify_mode" in
		unavailable) return 1 ;;
		excluded) return 0 ;;
		esac
		return 1
	}
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" worktree add -q -b "$branch" "$sandbox/.lifecycle-retire-abc123/tree" || return 1
	: >"$CLASSIFY_CALLS"
	# The staging container is excluded before classification: no refusal, no read.
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" && -z "$_DLW_REUSE_PATH" ]] || return 1
	[[ ! -s "$CLASSIFY_CALLS" ]] || return 1
	grep -q 'WORKTREE_REUSE_RETIRING_CONTAINER issue=#41374' "$LOGFILE" || return 1
	# A live tree whose evidence is unavailable still refuses; never first-match.
	git -C "$sandbox/repo" worktree add -q -b "${branch}-live" "$sandbox/live-gh41374" || return 1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	# A generation-excluded tree (not open at its own path) is skipped, not refused.
	classify_mode="excluded"
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	# A delivered merged-partial head needs no classification to be skipped.
	classify_mode="unavailable"
	_dlw_reuse_head_delivered() { [[ "$1" == "$sandbox/live-gh41374" ]]; return $?; }
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" "${branch}-live"$'\t'"deadbeef" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	grep -q "WORKTREE_REUSE_MERGED_PARTIAL issue=#41374 branch=${branch}-live action=fresh_branch_from_base" "$LOGFILE" || return 1
	return 0
)
if test_retiring_container_does_not_block_fresh_launch; then
	pass "retiring container and closed generation are excluded from reuse; unclassifiable live trees still refuse"
else
	fail "retiring container / excluded generation must not block a fresh launch (GH#41374)"
fi

test_unenrolled_sealed_generation_does_not_refuse() (
	# GH#42771: a sealed generation whose readable lifecycle record has no task
	# identity is excluded from reuse (preserved), not an evidence gap.
	local sandbox="${TMP}/unenrolled-sealed" repo_slug="owner/repo" rc=0
	local LOGFILE="$sandbox/diagnostic.log" status_rc=0
	local stored_record='{"creator_run":"","manager":"owner-cgroup","launch":{"reason":"owner-descendant-evidence-unavailable"}}'
	mkdir -p "$sandbox/repo" || return 1
	unset -f git
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	python3() { [[ "${2:-}" == status ]] || return 1; printf '%s\n' "$stored_record"; return "$status_rc"; }
	# Mirror the reuse-status "sealed" branch without the lifecycle registry.
	_dlw_classify_reuse_candidate() { _dlw_classify_sealed_candidate "$1" "$2" "$3"; return $?; }
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" worktree add -q -b chore/gh42771-secondary "$sandbox/secondary" || return 1
	printf 'preserved\n' >"$sandbox/secondary/untracked-work.txt" || return 1
	[[ -z "$(_dlw_classify_sealed_candidate "$sandbox/secondary" 42771 "$repo_slug")" ]] || return 1
	_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" && -z "$_DLW_REUSE_PATH" ]] || return 1
	[[ -f "$sandbox/secondary/untracked-work.txt" ]] || return 1
	grep -q 'worktree_reuse_evidence_unavailable' "$LOGFILE" && return 1
	grep -q 'WORKTREE_REUSE_UNENROLLED_SEALED issue=#42771 action=exclude_from_reuse' "$LOGFILE" || return 1
	grep -q "$sandbox" "$LOGFILE" && return 1
	# A null task identity is the same positive evidence.
	stored_record='{"task":{"issue":null,"repo":"owner/repo"}}'
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	# Malformed records and failed reads remain unavailable evidence.
	local bad=""
	for bad in 'not-json' '[]' '{"task":"42771"}'; do
		stored_record="$bad"
		rc=0
		_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
		[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	done
	stored_record='{}'
	status_rc=1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	return 0
)
if test_unenrolled_sealed_generation_does_not_refuse; then
	pass "sealed generation without task identity is excluded and preserved, not refused; malformed/failed records still refuse (GH#42771)"
else
	fail "unenrolled sealed generation must not refuse a fresh launch (GH#42771)"
fi

test_precreate_failure_streak_escalates_once() (
	# GH#41374: the same pre-creation failure repeating for one issue escalates once.
	local issue=41374 repo="owner/repo" streak_log="${TMP}/streak.log" file="" count=0
	local LOGFILE="$streak_log"
	: >"$LOGFILE"
	rm -rf "$AIDEVOPS_DISPATCH_PRECREATE_STREAK_DIR"
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	[[ "$_DLW_PRECREATE_STREAK_COUNT" == 2 ]] || return 1
	! grep -q WORKTREE_PRECREATION_REPEATED "$LOGFILE" || return 1
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	[[ "$_DLW_PRECREATE_STREAK_COUNT" == 3 ]] || return 1
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	count=$(grep -c 'WORKTREE_PRECREATION_REPEATED issue=#41374 repo=owner/repo reason=worktree_reuse_evidence_unavailable attempts=3' "$LOGFILE") || true
	[[ "$count" == 1 && "$_DLW_PRECREATE_STREAK_COUNT" == 4 ]] || return 1
	# A different reason restarts the streak; a ready worktree clears it.
	_dlw_precreate_streak_record "$issue" "$repo" worktree_owner_unavailable
	[[ "$_DLW_PRECREATE_STREAK_COUNT" == 1 ]] || return 1
	file=$(_dlw_precreate_streak_file "$issue" "$repo") || return 1
	[[ -f "$file" ]] || return 1
	_dlw_precreate_streak_reset "$issue" "$repo"
	[[ ! -e "$file" ]] || return 1
	# Past the threshold the report names its own reason and still skips dispatch.
	_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_evidence_unavailable
	_dlw_report_precreate_failure "$issue" "$repo" || true
	_dlw_report_precreate_failure "$issue" "$repo" || true
	_dlw_report_precreate_failure "$issue" "$repo" || true
	[[ "$_DLW_LAST_PRE_RUNTIME_FAILURE" == worktree_precreation_repeated ]] || return 1
	# A differently classified failure breaks the streak: later failures are not consecutive.
	_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_sealed_generation
	_dlw_report_precreate_failure "$issue" "$repo" || true
	_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_evidence_unavailable
	_dlw_report_precreate_failure "$issue" "$repo" || true
	[[ "$_DLW_LAST_PRE_RUNTIME_FAILURE" == worktree_precreation_failed ]] || return 1
	return 0
)
if test_precreate_failure_streak_escalates_once; then
	pass "repeated same-reason pre-creation failure escalates once and reports under its own reason"
else
	fail "repeated pre-creation failure escalation (GH#41374)"
fi

test_delivered_tree_retired_on_fresh_creation() (
	# GH#41730: a clean, delivered same-issue tree skipped by the selector is
	# retired through the guarded remove before the fresh tree is created. Real
	# Git state; only classification, GitHub and the guarded removal are stubbed.
	local sandbox="${TMP}/delivered-retire" repo_slug="owner/repo" issue=41730 rc=0
	mkdir -p "$sandbox/helpers" "$sandbox/repo" || return 1
	local SCRIPT_DIR="$sandbox/helpers"
	local LOGFILE="$sandbox/diagnostic.log" CALLS="$sandbox/calls"
	export DELIVERED_TEST_CALLS="$CALLS" DELIVERED_TEST_MODE=allow STUB_WT_SUCCESS_PATH="$sandbox/fresh"
	eval "$(awk '/^_dlw_precreate_worktree\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch-worktree.sh")"
	git() { command -p git "$@"; return $?; }
	timeout_sec() { local secs="$1"; shift; timeout "$secs" "$@"; return $?; }
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf 'legacy\n'; return 0; }
	_dlw_restore_worktree_deps() { return 0; }
	local merged_sha=""
	gh() {
		case "$*" in
		*"/commits/"*"/pulls?"*)
			printf '[[{"merged_at":"2026-12-06T00:00:00Z","body":"Resolves #%s","head":{"sha":"%s","repo":{"full_name":"owner/repo"}},"base":{"repo":{"full_name":"owner/repo"}}}]]\n' "$issue" "$merged_sha" ;;
		*) printf '[[]]\n' ;;
		esac
		return 0
	}
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'DELIVERED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$DELIVERED_TEST_CALLS"
if [[ "$1" == remove ]]; then
	case "$DELIVERED_TEST_MODE" in
	refuse) printf '[worker-lifecycle] retirement-refused status=refused detail=live-owner\n' >&2; exit 1 ;;
	hang) exec sleep 10 ;;
	esac
	command -p git -C "$2" worktree remove "$2" || exit 1
	printf '{"status":"retired"}\n'
else
	mkdir -p "$STUB_WT_SUCCESS_PATH"
	printf 'Created worktree at %s\n' "$STUB_WT_SUCCESS_PATH"
fi
DELIVERED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" commit -q --allow-empty -m delivered || return 1
	merged_sha=$(git -C "$sandbox/repo" rev-parse HEAD) || return 1
	git -C "$sandbox/repo" checkout -q -b main-base HEAD~1 || return 1
	local n=0 wt=""
	_new_delivered_tree() {
		n=$((n + 1))
		wt="$sandbox/delivered-$n"
		git -C "$sandbox/repo" worktree add -q -b "feature/auto-2026120700000${n}-gh${issue}" "$wt" "$merged_sha" || return 1
		: >"$CALLS"
		return 0
	}
	# Positive: retired first, then the fresh tree is created.
	_new_delivered_tree || return 1
	_dlw_precreate_worktree "$issue" "$sandbox/repo" || return 1
	[[ ! -d "$wt" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	[[ "$(tr '\n' ' ' <"$CALLS")" == 'remove add ' ]] || return 1
	grep -q "WORKTREE_DELIVERED_RETIRED issue=#${issue} " "$LOGFILE" || return 1
	# Negative: a guard refusal (live owner, no registry record) keeps the tree,
	# is logged, and never blocks the new dispatch.
	_new_delivered_tree || return 1
	DELIVERED_TEST_MODE=refuse
	_dlw_precreate_worktree "$issue" "$sandbox/repo" || return 1
	[[ -d "$wt" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	[[ "$(tr '\n' ' ' <"$CALLS")" == 'remove add ' ]] || return 1
	grep -q "WORKTREE_DELIVERED_RETIRE_REFUSED issue=#${issue} .*retirement-refused" "$LOGFILE" || return 1
	git -C "$sandbox/repo" worktree remove --force "$wt" || return 1
	# Negative: a hanging removal is cut off at the budget; dispatch continues.
	_new_delivered_tree || return 1
	DELIVERED_TEST_MODE=hang
	local start="$SECONDS"
	AIDEVOPS_DISPATCH_DELIVERED_RETIRE_TIMEOUT=1 _dlw_precreate_worktree "$issue" "$sandbox/repo" || return 1
	[[ $((SECONDS - start)) -lt 6 && -d "$wt" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	grep -q "WORKTREE_DELIVERED_RETIRE_REFUSED issue=#${issue} .*rc=124" "$LOGFILE" || return 1
	git -C "$sandbox/repo" worktree remove --force "$wt" || return 1
	# Negative: dirty or post-merge work is never recorded for retirement.
	_new_delivered_tree || return 1
	_DLW_DELIVERED_SKIPPED_TREES=""
	printf 'work\n' >"$wt/uncommitted.txt"
	_dlw_reuse_head_delivered "$wt" "feature/auto-20261207000004-gh${issue}" "" "$repo_slug" "$issue" && return 1
	[[ -z "$_DLW_DELIVERED_SKIPPED_TREES" ]] || return 1
	rm "$wt/uncommitted.txt"
	git -C "$wt" commit -q --allow-empty -m "post-merge work" || return 1
	_dlw_reuse_head_delivered "$wt" "feature/auto-20261207000004-gh${issue}" "" "$repo_slug" "$issue" && return 1
	[[ -z "$_DLW_DELIVERED_SKIPPED_TREES" ]] || return 1
	# Idempotent: an already-absent recorded path is skipped without a helper call.
	: >"$CALLS"
	_DLW_DELIVERED_SKIPPED_TREES="${sandbox}/gone"$'\t'"feature/gone-gh${issue}"$'\n'
	_dlw_retire_delivered_skipped_trees "$issue" "$sandbox/repo" || return 1
	[[ ! -s "$CALLS" ]] || return 1
	return 0
)
if test_delivered_tree_retired_on_fresh_creation; then
	pass "delivered previous tree is retired before fresh creation; refusal/timeout never block; dirty or post-merge trees are never recorded"
else
	fail "delivered previous-attempt tree retirement (GH#41730)"
fi

test_sealed_python_uv_ignored_artifacts() (
	local sandbox="" repo_slug="owner/repo" entry=""
	sandbox=$(mktemp -d) || return 1
	trap 'rm -rf "$sandbox"' EXIT
	mkdir -p "$sandbox/bin" "$sandbox/repo"
	local SCRIPT_DIR="$sandbox/bin" LOGFILE="$sandbox/pulse.log"
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_PY_CALLS="$sandbox/calls.log"
	: >"$LOGFILE"
	: >"$SEALED_PY_CALLS"
	git() { command -p git "$@"; return $?; }
	cat >"$SCRIPT_DIR/gh" <<'PY_SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":false}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '[[]]\n' ;;
*) exit 1 ;;
esac
PY_SEALED_GH
	chmod +x "$SCRIPT_DIR/gh"
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	_DLW_SYSTEMD_MODULE_DIR="$SCRIPTS_DIR"
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'PY_SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_PY_CALLS"
command -p git -C "$2" worktree remove --force "$2" || exit 1
printf '{"status":"retired"}\n'
PY_SEALED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	# Positive: ignored Python/uv caches and gitignored uv.lock at root or nested.
	for entry in '!! .venv/' '!! .venv/pyvenv.cfg' '!! services/api/.venv/bin/python' \
		'!! __pycache__/mod.cpython-312.pyc' '!! pkg/__pycache__/' \
		'!! .pytest_cache/v/cache/lastfailed' '!! services/api/.mypy_cache/3.12/mod.meta.json' \
		'!! .ruff_cache/0.8.0/files' '!! app.egg-info/PKG-INFO' '!! src/app.egg-info/PKG-INFO' \
		'!! uv.lock' '!! services/api/uv.lock'; do
		_dlw_is_ignored_runtime_artifact "$entry" || return 1
	done
	# Negative: untracked/tracked entries, bare files, empty-prefix .egg-info, non-dot venv, secrets.
	for entry in '?? .venv/' '?? uv.lock' ' M uv.lock' '!! .venv' '!! __pycache__' \
		'!! .egg-info/PKG-INFO' '!! a/.egg-info/PKG-INFO' '!! src/app.egg-info' \
		'!! uv.lock.bak' '!! my_uv.lock' '!! venv/bin/python' '!! .env.local' '!! scratch/output.txt'; do
		_dlw_is_ignored_runtime_artifact "$entry" && return 1
	done
	# End-to-end: zero-ahead sealed Python/uv worktree retires cleanly when only ignored artifacts exist.
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	printf '.venv/\n__pycache__/\n.pytest_cache/\n.mypy_cache/\n.ruff_cache/\n*.egg-info/\nuv.lock\n.env.local\n' >"$sandbox/repo/.gitignore"
	git -C "$sandbox/repo" add .gitignore && git -C "$sandbox/repo" commit -q -m initial || return 1
	local head_sha=""
	head_sha=$(git -C "$sandbox/repo" rev-parse HEAD) || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$head_sha" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/auto-gh42650 "$sandbox/pywt" "$head_sha" || return 1
	mkdir -p "$sandbox/pywt/.venv/bin" "$sandbox/pywt/pkg/__pycache__" "$sandbox/pywt/.pytest_cache" "$sandbox/pywt/src/app.egg-info"
	printf 'home = /usr/bin\n' >"$sandbox/pywt/.venv/pyvenv.cfg"
	printf 'pyc\n' >"$sandbox/pywt/pkg/__pycache__/mod.cpython-312.pyc"
	printf 'cache\n' >"$sandbox/pywt/.pytest_cache/README.md"
	printf 'Name: app\n' >"$sandbox/pywt/src/app.egg-info/PKG-INFO"
	printf 'version = 1\n' >"$sandbox/pywt/uv.lock"
	# Ignored non-cache secret still blocks retirement.
	printf 'SECRET=1\n' >"$sandbox/pywt/.env.local"
	_dlw_retire_empty_sealed "$sandbox/pywt" feature/auto-gh42650 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/pywt" && ! -s "$SEALED_PY_CALLS" ]] || return 1
	rm "$sandbox/pywt/.env.local"
	_dlw_retire_empty_sealed "$sandbox/pywt" feature/auto-gh42650 "$repo_slug" || return 1
	[[ ! -d "$sandbox/pywt" && "$(tr '\n' ' ' <"$SEALED_PY_CALLS")" == 'remove ' ]] || return 1
	return 0
)
if test_sealed_python_uv_ignored_artifacts; then
	pass "sealed retirement ignores gitignored Python/uv artifacts (.venv, __pycache__, caches, egg-info, uv.lock) while preserving non-cache/untracked files (GH#42650)"
else
	fail "sealed retirement ignores gitignored Python/uv artifacts (GH#42650)"
fi

test_sealed_dead_cleanup_marker_and_cache() (
	local sandbox="" repo_slug="owner/repo" entry="" head_sha="" dead_pid=""
	sandbox=$(mktemp -d) || return 1
	trap 'rm -rf "$sandbox"' EXIT
	mkdir -p "$sandbox/bin" "$sandbox/repo"
	local SCRIPT_DIR="$sandbox/bin" LOGFILE="$sandbox/pulse.log"
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_MK_CALLS="$sandbox/calls.log"
	: >"$LOGFILE"
	: >"$SEALED_MK_CALLS"
	git() { command -p git "$@"; return $?; }
	cat >"$SCRIPT_DIR/gh" <<'MK_SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":false}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '[[]]\n' ;;
*) exit 1 ;;
esac
MK_SEALED_GH
	chmod +x "$SCRIPT_DIR/gh"
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	_DLW_SYSTEMD_MODULE_DIR="$SCRIPTS_DIR"
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'MK_SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_MK_CALLS"
command -p git -C "$2" worktree remove --force "$2" || exit 1
printf '{"status":"retired"}\n'
MK_SEALED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	# Ignored `.cache/` content is noise; untracked or bare `.cache` is not.
	for entry in '!! .cache/x.json' '!! .cache/workspace-lifecycle.json' '!! apps/web/.cache/'; do
		_dlw_is_ignored_runtime_artifact "$entry" || return 1
	done
	for entry in '?? .cache/x.json' '!! .cache' '!! not.cache/x.json' \
		'!! .agents/.full-loop-cleanup-deferred' '?? .agents/.full-loop-cleanup-deferred'; do
		_dlw_is_ignored_runtime_artifact "$entry" && return 1
	done
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	printf '/.cache/\n' >"$sandbox/repo/.gitignore"
	git -C "$sandbox/repo" add .gitignore && git -C "$sandbox/repo" commit -q -m initial || return 1
	head_sha=$(git -C "$sandbox/repo" rev-parse HEAD) || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$head_sha" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	printf '/.agents/.full-loop-cleanup-deferred\n' >>"$sandbox/repo/.git/info/exclude" || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/auto-gh43194 "$sandbox/mkwt" "$head_sha" || return 1
	mkdir -p "$sandbox/mkwt/.cache" "$sandbox/mkwt/.agents" || return 1
	printf '{"installedAt":1}\n' >"$sandbox/mkwt/.cache/workspace-lifecycle.json"
	# A live owner (this test shell) keeps the generation held.
	printf '%s\n' "$$" >"$sandbox/mkwt/.agents/.full-loop-cleanup-deferred"
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/mkwt" && ! -s "$SEALED_MK_CALLS" ]] || return 1
	# A dead owner with extra marker content is not the legacy format: held.
	sh -c 'exit 0' &
	dead_pid=$!
	wait "$dead_pid"
	printf '%s\nextra\n' "$dead_pid" >"$sandbox/mkwt/.agents/.full-loop-cleanup-deferred"
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/mkwt" && ! -s "$SEALED_MK_CALLS" ]] || return 1
	# Untracked `.cache` content stays dirty even beside a dead-owner marker.
	# (Only the root `/.cache/` is ignored, so `sub/.cache/` is untracked.)
	printf '%s\n' "$dead_pid" >"$sandbox/mkwt/.agents/.full-loop-cleanup-deferred"
	mkdir -p "$sandbox/mkwt/sub/.cache" && printf 'work\n' >"$sandbox/mkwt/sub/.cache/x.json"
	[[ "$(git -C "$sandbox/mkwt" status --porcelain --ignored --untracked-files=all)" == *'?? sub/.cache/x.json'* ]] || return 1
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/mkwt" && ! -s "$SEALED_MK_CALLS" ]] || return 1
	rm -r "$sandbox/mkwt/sub"
	# Dead-owner marker plus ignored `.cache/` only: the empty generation retires.
	_dlw_is_ignored_runtime_artifact '!! .agents/.full-loop-cleanup-deferred' "$sandbox/mkwt" || return 1
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" || return 1
	[[ ! -d "$sandbox/mkwt" && "$(tr '\n' ' ' <"$SEALED_MK_CALLS")" == 'remove ' ]] || return 1
	return 0
)
if test_sealed_dead_cleanup_marker_and_cache; then
	pass "sealed retirement treats a dead-owner full-loop-cleanup-deferred marker and ignored .cache/ files as noise while live owners and untracked .cache stay dirty (GH#43194)"
else
	fail "sealed retirement treats a dead-owner cleanup marker and ignored .cache/ files as noise (GH#43194)"
fi

test_sealed_nested_trash_verified_relocation() (
	local root="" repo_slug="owner/repo"
	root=$(mktemp -d) || return 1
	trap 'rm -rf "$root"' EXIT
	root=$(cd "$root" && pwd -P) || return 1
	local base="$root/base" recovery="$root/recovery"
	mkdir -p "$root/bin" "$base/repo" && mkdir -m 700 "$recovery" || return 1
	local SCRIPT_DIR="$root/bin" LOGFILE="$root/pulse.log"
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_NT_CALLS="$root/calls.log" AIDEVOPS_WORKTREE_BASE_DIR="$base" AIDEVOPS_NESTED_TRASH_RECOVERY_DIR="$recovery"
	: >"$LOGFILE"
	: >"$SEALED_NT_CALLS"
	git() { command -p git "$@"; return $?; }
	cat >"$SCRIPT_DIR/gh" <<'NT_SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":false}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '[[]]\n' ;;
*) exit 1 ;;
esac
NT_SEALED_GH
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'NT_SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_NT_CALLS"
command -p git -C "$2" worktree remove --force "$2" || exit 1
printf '{"status":"retired"}\n'
NT_SEALED_HELPER
	chmod +x "$SCRIPT_DIR/gh" "$SCRIPT_DIR/worktree-helper.sh"
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	_DLW_SYSTEMD_MODULE_DIR="$SCRIPTS_DIR"
	# Only unquoted paths below a nested trash entry are named; naming is not verification.
	[[ "$(_dlw_nested_trash_entry '?? .reclaim-trash/x.0123456789ab/a/b')" == x.0123456789ab ]] || return 1
	_dlw_nested_trash_entry '?? .reclaim-trash/' && return 1
	_dlw_nested_trash_entry ' M .reclaim-trash/x/a' && return 1
	_dlw_nested_trash_entry '?? "\303.reclaim-trash/x"' && return 1
	_dlw_is_ignored_runtime_artifact '?? .reclaim-trash/x.0123456789ab/a' && return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$base/repo" init -q && git -C "$base/repo" commit -q --allow-empty -m initial || return 1
	local head_sha="" entry=""
	head_sha=$(git -C "$base/repo" rev-parse HEAD) || return 1
	git -C "$base/repo" update-ref refs/remotes/origin/main "$head_sha" || return 1
	git -C "$base/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$base/repo" worktree add -q -b feature/auto-gh43111 "$base/outer" "$head_sha" || return 1
	# Legacy (pre-GH#43004) placement: a nested tree renamed into the outer tree.
	git -C "$base/repo" worktree add -q --detach "$base/outer/sub" "$head_sha" || return 1
	printf 'unfinished\n' >"$base/outer/sub/work.txt"
	mkdir -m 700 "$base/outer/.reclaim-trash" || return 1
	entry="$base/outer/.reclaim-trash/sub.0123456789ab"
	mv "$base/outer/sub" "$entry" || return 1
	# Unverified: its Git administration still exists, so it holds as dirty.
	_dlw_retire_empty_sealed "$base/outer" feature/auto-gh43111 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -f "$entry/work.txt" && ! -s "$SEALED_NT_CALLS" ]] || return 1
	grep -q 'reason=nested_trash_unverified refusal=nested-git-link-not-stale' "$LOGFILE" || return 1
	# Other untracked work beside verified trash also stays dirty, untouched.
	git -C "$base/repo" worktree prune || return 1
	printf 'valuable\n' >"$base/outer/untracked"
	_dlw_retire_empty_sealed "$base/outer" feature/auto-gh43111 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -f "$entry/work.txt" && ! -s "$SEALED_NT_CALLS" ]] || return 1
	rm "$base/outer/untracked"
	# Verified retired payload: relocated (never deleted), then the tree retires.
	_dlw_retire_empty_sealed "$base/outer" feature/auto-gh43111 "$repo_slug" || return 1
	[[ ! -d "$base/outer" && "$(tr '\n' ' ' <"$SEALED_NT_CALLS")" == 'remove ' ]] || return 1
	local saved=("$recovery"/nested-*/sub.0123456789ab/work.txt)
	[[ -f "${saved[0]}" && "$(cat "${saved[0]}")" == unfinished ]] || return 1
	grep -q 'reason=nested_trash_relocated relocated=1' "$LOGFILE" || return 1
	return 0
)
if test_sealed_nested_trash_verified_relocation; then
	pass "sealed retirement relocates verified pre-GH#43004 nested trash and holds unverified entries as dirty (GH#43111)"
else
	fail "sealed retirement nested trash verification (GH#43111)"
fi

test_owner_observed_continuation_never_reaches_reserve() (
	# GH#43268: a same-task owner-cgroup generation must never be handed to the
	# Pulse-only reserve(). Finished owners are sealed and routed through the
	# sealed-candidate path; live/unknown owners or refused seals defer.
	local sandbox="${TMP}/owner-observed" repo_slug="owner/repo" rc=0 calls=""
	local LOGFILE="$sandbox/diagnostic.log" CALLS="$sandbox/helper-calls"
	local fixture_manager="owner-cgroup" fixture_counts='{"active":1,"finished":0,"unknown":0}' fixture_seal_rc=0
	mkdir -p "$sandbox/repo" || return 1
	unset -f git
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	python3() {
		printf '%s\n' "${2:-}" >>"$CALLS"
		case "${2:-}" in
		status) printf '{"manager":"%s","task":{"issue":"43268","repo":"owner/repo"}}\n' "$fixture_manager" ;;
		reconcile-processes) printf '%s\n' "$fixture_counts" ;;
		seal) return "$fixture_seal_rc" ;;
		*) return 1 ;;
		esac
		return 0
	}
	# Bypass reuse-status/match: the exact-task match is the precondition here.
	_dlw_classify_reuse_candidate() { _dlw_classify_matched_manager "$1" gen43268; return $?; }
	_dlw_handle_sealed_candidate() { printf 'handled-sealed\n' >>"$CALLS"; return 0; }
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/auto-20261218-000000-gh43268 "$sandbox/tree" || return 1
	printf 'preserved\n' >"$sandbox/tree/untracked-work.txt" || return 1
	# Pulse generations keep exact-task reuse without any reconciliation or seal.
	fixture_manager="pulse"
	: >"$CALLS"
	_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
	[[ "$rc" -eq 0 && "$_DLW_REUSE_GENERATION" == gen43268 && "$_DLW_REUSE_PATH" == "$sandbox/tree" ]] || return 1
	calls=$(paste -sd, "$CALLS")
	[[ "$calls" == status ]] || return 1
	# Live and unknown owners defer before launch; nothing is sealed.
	fixture_manager="owner-cgroup"
	for fixture_counts in '{"active":1,"finished":0,"unknown":0}' '{"active":0,"finished":0,"unknown":1}'; do
		: >"$CALLS"
		rc=0
		_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
		[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_owner_observed_active && -z "$_DLW_REUSE_PATH" ]] || return 1
		grep -qx seal "$CALLS" && return 1
	done
	grep -q 'WORKTREE_REUSE_OWNER_OBSERVED issue=#43268 state=active action=defer_until_owner_finishes' "$LOGFILE" || return 1
	# A finished owner whose seal is refused (for example a live descendant) defers too.
	fixture_counts='{"active":0,"finished":1,"unknown":0}'
	fixture_seal_rc=1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_owner_observed_active ]] || return 1
	grep -q 'state=finished action=seal_refused_defer' "$LOGFILE" || return 1
	# A provably finished owner is sealed and routed through the sealed path.
	fixture_seal_rc=0
	: >"$CALLS"
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" && -z "$_DLW_REUSE_PATH" ]] || return 1
	calls=$(paste -sd, "$CALLS")
	[[ "$calls" == status,reconcile-processes,seal,status,handled-sealed ]] || return 1
	[[ -f "$sandbox/tree/untracked-work.txt" ]] || return 1
	grep -q "$sandbox" "$LOGFILE" && return 1
	# The deferral is a non-escalating pre-runtime condition, never a launch failure.
	rm -rf "$AIDEVOPS_DISPATCH_PRECREATE_STREAK_DIR"
	local attempt=0
	for attempt in 1 2 3 4; do
		_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_owner_observed_active
		rc=0
		_dlw_report_precreate_failure 43268 "$repo_slug" || rc=$?
		[[ "$rc" -eq 2 && "$_DLW_LAST_PRE_RUNTIME_FAILURE" == worktree_reuse_owner_observed_active ]] || return 1
	done
	# Defence in depth: resume refuses a non-Pulse generation before launch.
	_DLW_PRECREATE_FAILURE_REASON=""
	rc=0
	_dlw_resume_existing_worktree 43268 "$sandbox/repo" "$sandbox/tree" feature/auto-20261218-000000-gh43268 || rc=$?
	[[ "$rc" -eq 1 && "$_DLW_PRECREATE_FAILURE_REASON" == worktree_reuse_owner_observed_active ]] || return 1
	return 0
)
if test_owner_observed_continuation_never_reaches_reserve; then
	pass "owner-observed continuation is sealed when finished or deferred when live/unknown, never handed to reserve() (GH#43268)"
else
	fail "owner-observed continuation must not reach the Pulse-only reserve() (GH#43268)"
fi

