#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression guard for GH#25292.
#
# Protected default branches must publish TODO.md/todo/ planning changes via a
# planning-only PR. The task counter remains CAS-only: this test asserts the PR
# body tells weaker models not to turn .task-counter into a PR-backed lock.

set -u

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT
export AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT"
# A planning fixture must own its publication lifetime, not the calling worker.
unset AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
unset AIDEVOPS_DISPATCH_LEASE_DEVICE AIDEVOPS_DISPATCH_LEASE_TOKEN AIDEVOPS_DISPATCH_LEASE_SESSION

# Lifecycle state parents must be canonical (state-parent-must-be-canonical);
# macOS TMPDIR sits behind /var -> /private/var, so resolve created directories.
mktemp() {
	local created=""
	created=$(command mktemp "$@") || return 1
	if [[ -d "$created" ]]; then
		(cd "$created" && pwd -P) || return 1
	else
		printf '%s\n' "$created"
	fi
	return 0
}

# Public mock PRs still pass the real privacy guard with a fixture inventory.
FIXTURE_STATE=$(mktemp -d) || exit 1
trap 'rm -rf "$FIXTURE_STATE"' EXIT
export PRIVACY_REPOS_CONFIG="${FIXTURE_STATE}/repos.json"
export AIDEVOPS_LIFECYCLE_STATE_DIR="${FIXTURE_STATE}/lifecycle-state"
printf '{"initialized_repos":[]}\n' >"$PRIVACY_REPOS_CONFIG"
chmod 600 "$PRIVACY_REPOS_CONFIG"

# Isolate fixture repositories from the developer's global hooksPath and
# signing policy; the test installs its own bare-remote protection hook.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1

# Planning publication models an interactive operator, not this test runner's
# dispatched implementation issue. Keep worker identity out of mock PR bodies.
unset AIDEVOPS_HEADLESS FULL_LOOP_HEADLESS OPENCODE_HEADLESS WORKER_ISSUE_NUMBER WORKER_REPO_SLUG AIDEVOPS_LOG_FILE
export AIDEVOPS_SESSION_ORIGIN=interactive

# Fixture setup uses disposable repositories; helper subprocesses still resolve
# the guarded Git shim from PATH because shell functions are not exported.
# Allow runners without native Git to select their system Git for fixtures.
git() {
	"${TEST_GIT_BINARY:-${TEST_NATIVE_GIT}}" "$@"
	return $?
}

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${SCRIPT_DIR_TEST}/../../.." && pwd)" || exit 1
PLANNING_HELPER="${REPO_ROOT}/.agents/scripts/planning-commit-helper.sh"
ARCHIVE_HELPER="${REPO_ROOT}/.agents/scripts/todo-archive-helper.sh"
ARCHIVE_COMMIT_MSG="plan: archive done and declined tasks to todo/done/ (GH#41532)"

PASS=0
FAIL=0

pass() {
	local name="$1"
	printf 'PASS %s\n' "$name"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	printf 'FAIL %s' "$name"
	[[ -n "$detail" ]] && printf ' — %s' "$detail"
	printf '\n'
	FAIL=$((FAIL + 1))
	return 0
}

setup_repo() {
	local tmpdir="$1"
	local protected_default="$2"
	local work_branch="${3:-fixture-default}"
	local bare_dir="${tmpdir}/remote.git"
	local local_dir="${tmpdir}/local.git"
	local work_dir="${tmpdir}/work"
	local blob_sha tree_sha commit_sha

	git init --bare --initial-branch=fixture-default "$bare_dir" >/dev/null 2>&1 || return 1
	git init --bare --initial-branch=fixture-default "$local_dir" >/dev/null 2>&1 || return 1
	printf '# Tasks\n\n' >"${tmpdir}/TODO.md"
	blob_sha=$(git --git-dir="$local_dir" hash-object -w "${tmpdir}/TODO.md") || return 1
	tree_sha=$(printf '100644 blob %s\tTODO.md\n' "$blob_sha" | git --git-dir="$local_dir" mktree) || return 1
	commit_sha=$(printf 'chore: seed planning files\n' | GIT_AUTHOR_NAME="Test" GIT_AUTHOR_EMAIL="test@test.local" \
		GIT_COMMITTER_NAME="Test" GIT_COMMITTER_EMAIL="test@test.local" \
		git --git-dir="$local_dir" commit-tree "$tree_sha") || return 1
	git --git-dir="$local_dir" update-ref refs/heads/fixture-default "$commit_sha" || return 1
	printf '[remote "origin"]\n\turl = %s\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[user]\n\tname = Test\n\temail = test@test.local\n[commit]\n\tgpgsign = false\n' "$bare_dir" >>"${local_dir}/config" || return 1
	git --git-dir="$local_dir" worktree add "$work_dir" fixture-default >/dev/null 2>&1 || return 1
	mkdir -p "${work_dir}/todo/tasks" || return 1
	git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 || return 1
	git -C "$work_dir" fetch origin fixture-default >/dev/null 2>&1 || return 1
	git -C "$work_dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/fixture-default >/dev/null 2>&1 || return 1
	if [[ "$work_branch" != "fixture-default" ]]; then
		git -C "$work_dir" switch -c "$work_branch" >/dev/null 2>&1 || return 1
	fi

	if [[ "$protected_default" == "true" ]]; then
		mkdir -p "${bare_dir}/hooks" || return 1
		cat >"${bare_dir}/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
while read -r _old _new ref; do
		if [[ "$ref" == "refs/heads/fixture-default" ]]; then
		printf 'remote: error: GH006: Protected branch update failed for %s.\n' "$ref" >&2
		printf 'remote: error: Changes must be made through a pull request.\n' >&2
		exit 1
	fi
done
exit 0
HOOK
		chmod +x "${bare_dir}/hooks/pre-receive" || return 1
	fi

	printf '%s\n' "$work_dir"
	return 0
}

# Mocked branch-protection/ruleset API (GH#40844); sourced by the fake gh.
write_fake_gh_protection() {
	local fake_bin="$1"
	cat >"${fake_bin}/gh-protection.sh" <<'PROT'
case "${2:-}" in
repos/example/repo/branches/*/protection)
	case "${GH_STUB_LEGACY:-unprotected}" in
	protected) printf '{}\n'; exit 0 ;;
	error) printf 'HTTP 502: Bad Gateway\n' >&2; exit 1 ;;
	*) printf 'Branch not protected (HTTP 404)\n' >&2; exit 1 ;;
	esac
	;;
repos/example/repo/rules/branches/*)
	case "${GH_STUB_RULES:-0}" in
	error) exit 1 ;;
	*) printf '%s\n' "${GH_STUB_RULES:-0}"; exit 0 ;;
	esac
	;;
esac
PROT
	return 0
}

write_fake_gh() {
	local fake_bin="$1"
	mkdir -p "$fake_bin" || return 1
	write_fake_gh_protection "$fake_bin" || return 1
	cat >"${fake_bin}/gh" <<'GH'
#!/usr/bin/env bash
set -u
{
	printf 'gh'
	for arg in "$@"; do
		printf '\t%s' "$arg"
	done
	printf '\n'
} >>"${GH_STUB_LOG:?}"

if [[ "${1:-}" == "label" && "${2:-}" == "create" ]]; then
	exit 0
fi

if [[ "${1:-}" == "api" && "${2:-}" == "repos/example/repo" ]]; then
	printf 'false\n'
	exit 0
fi

if [[ "${1:-}" == "api" && "${2:-}" == "/repos/example/repo/issues/1" ]]; then
	if grep -q '<!-- aidevops:origin:worker -->' "${GH_STUB_BODY:?}"; then
		printf 'origin:worker\n'
	else
		printf 'origin:interactive\n'
	fi
	exit 0
fi

source "$(dirname "$0")/gh-protection.sh"

if [[ "${1:-}" == "api" ]]; then
	exit 1
fi

if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
	case "$*" in
	*"--jq .state") printf 'MERGED\n' ;;
	*"--jq .mergedAt") printf '2026-10-17T00:00:00Z\n' ;;
	esac
	exit 0
fi

if [[ "${1:-}" == "pr" && "${2:-}" == "create" ]]; then
	shift 2
	head_branch=""
	body_text=""
	title_text=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--head)
			head_branch="${2:-}"
			shift 2
			;;
		--head=*)
			head_branch="${1#--head=}"
			shift
			;;
		--body)
			body_text="${2:-}"
			shift 2
			;;
		--body=*)
			body_text="${1#--body=}"
			shift
			;;
		--title)
			title_text="${2:-}"
			shift 2
			;;
		--title=*)
			title_text="${1#--title=}"
			shift
			;;
		*)
			shift
			;;
		esac
	done
	printf '%s\n' "$head_branch" >"${GH_STUB_HEAD:?}"
	printf '%s\n' "$title_text" >"${GH_STUB_TITLE:?}"
	printf '%s\n' "$body_text" >"${GH_STUB_BODY:?}"
	if [[ -n "${GH_STUB_PR_CREATE_FAIL_ONCE_FILE:-}" && ! -f "$GH_STUB_PR_CREATE_FAIL_ONCE_FILE" ]]; then
		printf 'failed\n' >"$GH_STUB_PR_CREATE_FAIL_ONCE_FILE"
		printf 'fixture PR creation rejected after branch push\n' >&2
		exit 42
	fi
	printf 'https://github.com/example/repo/pull/1\n'
	exit 0
fi

exit 0
GH
	chmod +x "${fake_bin}/gh" || return 1
	return 0
}

append_planning_change() {
	local work_dir="$1"
	local task_id="$2"
	local issue_num="${3:-25292}"
	printf -- '- [ ] %s Protected planning fallback #bug #auto-dispatch ~30m ref:GH#%s\n' \
		"$task_id" "$issue_num" >>"${work_dir}/TODO.md"
	printf 'What: protected planning fallback\nHow: update planning helper\n' >"${work_dir}/todo/tasks/${task_id}-brief.md"
	return 0
}

test_protected_default_creates_planning_pr() {
	local name="protected default branch creates planning PR and cleans source"
	local tmpdir fake_bin work_dir body_file head_file title_file log_file output rc status head_branch remote_todo pr_body pr_title
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	log_file="${tmpdir}/gh.log"
	body_file="${tmpdir}/body.md"
	head_file="${tmpdir}/head.txt"
	title_file="${tmpdir}/title.txt"
	: >"$log_file"
	write_fake_gh "$fake_bin" || {
		fail "$name" "fake gh setup failed"
		return 0
	}
	work_dir=$(setup_repo "$tmpdir" true) || {
		fail "$name" "repo setup failed"
		return 0
	}
	append_planning_change "$work_dir" "t999" || {
		fail "$name" "planning change failed"
		return 0
	}

	rc=0
	output=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="$log_file" GH_STUB_BODY="$body_file" GH_STUB_HEAD="$head_file" GH_STUB_TITLE="$title_file" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" "plan: add t999 protected planning" 2>&1) || rc=$?
	if [[ $rc -ne 0 ]]; then
		fail "$name" "helper failed rc=$rc output=$output"
		return 0
	fi
	status=$(git -C "$work_dir" status --short 2>/dev/null)
	if [[ -n "$status" ]]; then
		fail "$name" "source worktree dirty after PR fallback: $status"
		return 0
	fi
	if ! grep -q $'gh\tpr\tcreate.*\t--label\tallow-auto-merge' "$log_file" 2>/dev/null; then
		fail "$name" "planning PR creation did not include merge-throughput opt-in"
		return 0
	fi
	head_branch=$(cat "$head_file" 2>/dev/null || true)
	if [[ "$head_branch" != planning/* ]]; then
		fail "$name" "unexpected PR head: ${head_branch:-<empty>}"
		return 0
	fi
	remote_todo=$(git -C "$work_dir" show "origin/fixture-default:TODO.md" 2>/dev/null || true)
	if [[ "$remote_todo" == *"t999"* ]]; then
		fail "$name" "protected default branch was updated directly"
		return 0
	fi
	git -C "$work_dir" fetch origin "$head_branch" >/dev/null 2>&1 || {
		fail "$name" "PR branch not pushed"
		return 0
	}
	remote_todo=$(git -C "$work_dir" show FETCH_HEAD:TODO.md 2>/dev/null || true)
	if [[ "$remote_todo" != *"t999"* ]]; then
		fail "$name" "PR branch does not contain TODO change"
		return 0
	fi
	pr_body=$(cat "$body_file" 2>/dev/null || true)
	if [[ "$pr_body" != *"does not update .task-counter"* ]] || [[ "$pr_body" != *"PR-backed counter update"* ]]; then
		fail "$name" "PR body missing counter safety guidance"
		return 0
	fi
	if printf '%s\n' "$pr_body" | grep -Eiq '(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+#[0-9]+'; then
		fail "$name" "planning PR body contains a closing keyword"
		return 0
	fi
	if [[ "$pr_body" != *"For #25292"* ||
		"$pr_body" != *"aidevops:planning-task:v1 task=t999 issue=25292"* ||
		"$pr_body" != *"aidevops:planning-publication:v1 id="* ]]; then
		fail "$name" "PR body missing deterministic task/issue publication manifest"
		return 0
	fi
	pr_title=$(<"$title_file")
	if [[ "$pr_title" != "t999: plan: add t999 protected planning" ]]; then
		fail "$name" "single-task PR title is not a merge-safe task subject: $pr_title"
		return 0
	fi
	pass "$name"
	rm -rf "$tmpdir"
	return 0
}

test_multi_task_manifest_is_deterministic() {
	local name="multi-task planning PR links every unique issue without guessing title identity"
	local tmpdir fake_bin work_dir output rc body title for_31_count
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	write_fake_gh "$fake_bin" || {
		fail "$name" "fake gh setup failed"
		return 0
	}
	work_dir=$(setup_repo "$tmpdir" true) || {
		fail "$name" "repo setup failed"
		return 0
	}
	append_planning_change "$work_dir" "t2002" "32"
	append_planning_change "$work_dir" "t2001" "31"
	append_planning_change "$work_dir" "t2003" "31"
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_BODY="${tmpdir}/body" \
		GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" "plan: publish planning batch" 2>&1) || rc=$?
	body=$(<"${tmpdir}/body")
	title=$(<"${tmpdir}/title")
	for_31_count=$(printf '%s\n' "$body" | grep -c '^- For #31$' || true)
	if [[ "$rc" -eq 0 && "$title" == "chore: publish planning batch" &&
		"$body" == *"task=t2001 issue=31"* && "$body" == *"task=t2002 issue=32"* &&
		"$body" == *"task=t2003 issue=31"* && "$for_31_count" -eq 1 &&
		"$body" == *$'- For #31\n- For #32'* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc title=$title body=$body output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_ambiguous_task_mapping_fails_before_push() {
	local name="ambiguous task mapping fails before creating a publication branch"
	local tmpdir fake_bin work_dir output rc remote_refs status
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	write_fake_gh "$fake_bin" || return 0
	work_dir=$(setup_repo "$tmpdir" true) || return 0
	printf -- '- [ ] t2100 Missing mapping #bug ~30m\n' >>"${work_dir}/TODO.md"
	printf 'What: ambiguous mapping\n' >"${work_dir}/todo/tasks/t2100-brief.md"
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_BODY="${tmpdir}/body" \
		GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" "plan: publish ambiguous task" 2>&1) || rc=$?
	remote_refs=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/)
	status=$(git -C "$work_dir" status --short)
	if [[ "$rc" -ne 0 && -z "$remote_refs" && "$status" == *"TODO.md"* &&
		"$output" == *"expected one same-repository ref:GH#NNN field"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc refs=$remote_refs status=$status output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

# GH#37002: seed padded legacy rows (no ref:GH#, one duplicated) plus a padded
# brief, then stage a task-id-normalize style rewrite with a `git mv`.
seed_padded_legacy_rows() {
	local work_dir="$1"
	local second_row="$2"
	printf -- '- [x] t038.21 Old completed task #bug\n- [x] t038.21 Duplicate history row\n%s\n' \
		"$second_row" >>"${work_dir}/TODO.md"
	printf 'What: legacy brief\n' >"${work_dir}/todo/tasks/t038.21-brief.md"
	git -C "$work_dir" add TODO.md todo/ &&
		git -C "$work_dir" commit -m "plan: seed legacy rows" >/dev/null 2>&1 &&
		git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 || return 1
	return 0
}

normalize_padded_legacy_rows() {
	local work_dir="$1"
	local second_row="$2"
	printf '# Tasks\n\n- [x] t38.21 Old completed task #bug\n- [x] t38.21 Duplicate history row\n%s\n' \
		"$second_row" >"${work_dir}/TODO.md"
	git -C "$work_dir" mv todo/tasks/t038.21-brief.md todo/tasks/t38.21-brief.md || return 1
	git -C "$work_dir" add TODO.md || return 1
	return 0
}

run_forced_pr_fallback() {
	local tmpdir="$1"
	local work_dir="$2"
	local message="$3"
	(cd "$work_dir" && PATH="${tmpdir}/bin:$PATH" \
		GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_BODY="${tmpdir}/body" \
		GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" "$message" 2>&1)
	return $?
}

test_padding_normalization_publishes_rename_without_manifest() {
	local name="padding-only normalization publishes rename deletions with an empty manifest (GH#37002)"
	local tmpdir work_dir output rc head_branch tree body status
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	seed_padded_legacy_rows "$work_dir" '- [x] t038.22 Second legacy row' &&
		normalize_padded_legacy_rows "$work_dir" '- [x] t38.22 Second legacy row' || {
		fail "$name" "fixture setup failed"
		rm -rf "$tmpdir"
		return 0
	}
	: >"${tmpdir}/gh.log"
	rc=0
	# The stale-snapshot guard requires removed IDs to be named explicitly,
	# including intentional padding-only renames of completed rows.
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: normalize legacy task IDs t038.21 t038.22") || rc=$?
	head_branch=$(cat "${tmpdir}/head" 2>/dev/null || true)
	tree=$(git --git-dir="${tmpdir}/remote.git" ls-tree -r --name-only "refs/heads/${head_branch}" -- todo/tasks 2>/dev/null || true)
	body=$(cat "${tmpdir}/body" 2>/dev/null || true)
	status=$(git -C "$work_dir" status --short)
	if [[ "$rc" -eq 0 && "$output" == *"AIDEVOPS_PLANNING_COMMIT_RESULT=pr"* &&
		"$tree" == "todo/tasks/t38.21-brief.md" && "$body" != *"aidevops:planning-task:v1"* &&
		-z "$status" ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc tree=[$tree] status=[$status] output=$output body=$body"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_normalization_with_state_change_still_requires_mapping() {
	local name="renamed row whose status also changes still requires ref:GH# mapping (GH#37002)"
	local tmpdir work_dir output rc remote_refs
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	seed_padded_legacy_rows "$work_dir" '- [ ] t038.22 Open legacy row' &&
		normalize_padded_legacy_rows "$work_dir" '- [x] t38.22 Open legacy row' || {
		fail "$name" "fixture setup failed"
		rm -rf "$tmpdir"
		return 0
	}
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: normalize and complete") || rc=$?
	remote_refs=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/)
	if [[ "$rc" -ne 0 && -z "$remote_refs" &&
		"$output" == *"cannot safely map t38.22: expected one same-repository ref:GH#NNN field"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc refs=$remote_refs output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

# GH#41664: closed rows from an ended month, one open row, and briefs for each
# plus t43, a brief no TODO row or archive names.
seed_archivable_rows() {
	local work_dir="$1"
	local task_id=""
	# The archiver only moves rows under a "## " section heading.
	printf -- '## Backlog\n\n- [x] t40 Archived done task #bug ref:GH#40 completed:2026-01-05\n- [-] t41 Archived declined task #bug declined:2026-01-06\n- [ ] t42 Open task #bug ref:GH#42\n' \
		>>"${work_dir}/TODO.md"
	for task_id in t40 t41 t42 t43; do
		printf 'What: %s brief\n' "$task_id" >"${work_dir}/todo/tasks/${task_id}-brief.md"
	done
	git -C "$work_dir" add TODO.md todo/ &&
		git -C "$work_dir" commit -m "plan: seed archivable rows" >/dev/null 2>&1 &&
		git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 || return 1
	return 0
}

# The producer path of planning-commit-helper.sh archive; --open-issues stands
# in for the GitHub open-issue lookup the fixture remote cannot answer.
run_archive_producer() {
	local tmpdir="$1"
	local work_dir="$2"
	: >"${tmpdir}/open-issues"
	"$ARCHIVE_HELPER" archive --repo "$work_dir" --before 2026-11 >/dev/null &&
		"$ARCHIVE_HELPER" prune-briefs --repo "$work_dir" --days 30 \
			--open-issues "${tmpdir}/open-issues" >/dev/null || return 1
	[[ -f "${work_dir}/todo/done/2026-01.md" && ! -e "${work_dir}/todo/tasks/t40-brief.md" ]] || return 1
	return 0
}

test_archive_migration_publishes_without_manifest() {
	local name="archived rows and pruned briefs publish through the planning PR with an empty manifest (GH#41664)"
	local tmpdir work_dir output rc head_branch tree archive body status
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	# Unprotected so the seed can push; the forced PR fallback is the protected path.
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	seed_archivable_rows "$work_dir" && run_archive_producer "$tmpdir" "$work_dir" || {
		fail "$name" "fixture setup failed"
		rm -rf "$tmpdir"
		return 0
	}
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "$ARCHIVE_COMMIT_MSG") || rc=$?
	head_branch=$(cat "${tmpdir}/head" 2>/dev/null || true)
	tree=$(git --git-dir="${tmpdir}/remote.git" ls-tree -r --name-only "refs/heads/${head_branch}" -- todo/tasks 2>/dev/null || true)
	archive=$(git --git-dir="${tmpdir}/remote.git" show "refs/heads/${head_branch}:todo/done/2026-01.md" 2>/dev/null || true)
	body=$(cat "${tmpdir}/body" 2>/dev/null || true)
	status=$(git -C "$work_dir" status --short)
	if [[ "$rc" -eq 0 && "$output" == *"AIDEVOPS_PLANNING_COMMIT_RESULT=pr"* &&
		"$tree" != *"t40-brief.md"* && "$tree" == *"t42-brief.md"* &&
		"$archive" == *"- [x] t40 "* && "$archive" == *"- [-] t41 "* &&
		"$body" != *"aidevops:planning-task:v1"* && -z "$status" ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc tree=[$tree] status=[$status] output=$output body=$body"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_archive_does_not_excuse_vanished_rows() {
	local name="an archive in the same publication does not excuse an unarchived deleted row (GH#41664)"
	local tmpdir work_dir output rc remote_refs
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	seed_archivable_rows "$work_dir" && run_archive_producer "$tmpdir" "$work_dir" || {
		fail "$name" "fixture setup failed"
		rm -rf "$tmpdir"
		return 0
	}
	# A stale snapshot drops the open t42 row alongside the real archive move.
	grep -v ' t42 ' "${work_dir}/TODO.md" >"${tmpdir}/TODO.stale" &&
		cat "${tmpdir}/TODO.stale" >"${work_dir}/TODO.md" || {
		fail "$name" "stale rewrite failed"
		rm -rf "$tmpdir"
		return 0
	}
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "$ARCHIVE_COMMIT_MSG") || rc=$?
	remote_refs=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/)
	if [[ "$rc" -ne 0 && -z "$remote_refs" &&
		"$output" == *"not named in the publication: t42."* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc refs=$remote_refs output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_unarchived_brief_deletion_still_requires_mapping() {
	local name="deleting a brief no TODO row or archive names still fails mapping (GH#41664)"
	local tmpdir work_dir output rc remote_refs
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	seed_archivable_rows "$work_dir" && run_archive_producer "$tmpdir" "$work_dir" || {
		fail "$name" "fixture setup failed"
		rm -rf "$tmpdir"
		return 0
	}
	rm -f "${work_dir}/todo/tasks/t43-brief.md"
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "$ARCHIVE_COMMIT_MSG") || rc=$?
	remote_refs=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/)
	if [[ "$rc" -ne 0 && -z "$remote_refs" &&
		"$output" == *"cannot safely map t43: expected one current TODO entry, found 0"* &&
		"$output" != *"cannot safely map t40"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc refs=$remote_refs output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_post_push_failure_is_recoverable_and_idempotent() {
	local name="post-push PR failure reports recovery, cleans worktree, and reuses branch"
	local tmpdir fake_bin work_dir fail_once output_first output_second rc_first rc_second
	local branch_first branch_second commit_first commit_second planning_ref_count worktree_list status
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	write_fake_gh "$fake_bin" || return 0
	work_dir=$(setup_repo "$tmpdir" true) || return 0
	append_planning_change "$work_dir" "t2200" "2200"
	: >"${tmpdir}/gh.log"
	fail_once="${tmpdir}/pr-create-failed"
	rc_first=0
	output_first=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_BODY="${tmpdir}/body" \
		GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		GH_STUB_PR_CREATE_FAIL_ONCE_FILE="$fail_once" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" "plan: publish recoverable task" 2>&1) || rc_first=$?
	branch_first=$(printf '%s\n' "$output_first" | sed -n 's/^AIDEVOPS_PLANNING_RECOVERY_BRANCH=//p')
	commit_first=$(printf '%s\n' "$output_first" | sed -n 's/^AIDEVOPS_PLANNING_RECOVERY_COMMIT=//p')
	worktree_list=$(git -C "$work_dir" worktree list --porcelain)
	status=$(git -C "$work_dir" status --short)

	rc_second=0
	output_second=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_BODY="${tmpdir}/body" \
		GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		GH_STUB_PR_CREATE_FAIL_ONCE_FILE="$fail_once" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" "plan: publish recoverable task" 2>&1) || rc_second=$?
	branch_second=$(<"${tmpdir}/head")
	commit_second=$(git --git-dir="${tmpdir}/remote.git" rev-parse "refs/heads/${branch_second}" 2>/dev/null || true)
	planning_ref_count=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/ | wc -l | tr -d ' ')
	if [[ "$rc_first" -ne 0 && "$output_first" == *"fixture PR creation rejected after branch push"* &&
		"$output_first" == *"AIDEVOPS_PLANNING_RECOVERY_REMOTE_STATE=pushed"* &&
		"$output_first" == *"AIDEVOPS_PLANNING_RECOVERY_WORKTREE_STATE=removed"* &&
		"$worktree_list" != *"-planning-"* && "$status" == *"TODO.md"* &&
		"$rc_second" -eq 0 && "$branch_second" == "$branch_first" &&
		"$commit_second" == "$commit_first" && "$planning_ref_count" -eq 1 &&
		"$output_second" == *"AIDEVOPS_PLANNING_COMMIT_RESULT=pr"* ]]; then
		pass "$name"
	else
		fail "$name" "first_rc=$rc_first second_rc=$rc_second first=$output_first second=$output_second refs=$planning_ref_count"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_unprotected_default_keeps_direct_push() {
	local name="unprotected default branch keeps direct planning push"
	local tmpdir fake_bin work_dir log_file output rc status remote_todo
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	log_file="${tmpdir}/gh.log"
	: >"$log_file"
	write_fake_gh "$fake_bin" || {
		fail "$name" "fake gh setup failed"
		return 0
	}
	work_dir=$(setup_repo "$tmpdir" false) || {
		fail "$name" "repo setup failed"
		return 0
	}
	append_planning_change "$work_dir" "t1000" || {
		fail "$name" "planning change failed"
		return 0
	}
	rc=0
	output=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" GH_STUB_LOG="$log_file" GH_STUB_BODY="${tmpdir}/body" GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		"$PLANNING_HELPER" "plan: add t1000 direct planning" 2>&1) || rc=$?
	if [[ $rc -ne 0 ]]; then
		fail "$name" "helper failed rc=$rc output=$output"
		return 0
	fi
	status=$(git -C "$work_dir" status --short 2>/dev/null)
	if [[ "$status" != *"TODO.md"* ]] || [[ "$status" != *"todo/"* ]]; then
		fail "$name" "source planning edits were not preserved after checkout-free push: $status"
		return 0
	fi
	git -C "$work_dir" fetch origin fixture-default >/dev/null 2>&1 || true
	remote_todo=$(git -C "$work_dir" show origin/fixture-default:TODO.md 2>/dev/null || true)
	if [[ "$remote_todo" != *"t1000"* ]]; then
		fail "$name" "direct push did not update origin/main"
		return 0
	fi
	if grep -q $'gh\tpr\tcreate' "$log_file" 2>/dev/null; then
		fail "$name" "unexpected PR creation on unprotected default"
		return 0
	fi
	pass "$name"
	rm -rf "$tmpdir"
	return 0
}

test_protected_default_from_linked_branch_creates_planning_pr() {
	local name="protected default from linked branch creates planning PR"
	local tmpdir fake_bin work_dir log_file output rc head_branch remote_todo
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	log_file="${tmpdir}/gh.log"
	: >"$log_file"
	write_fake_gh "$fake_bin" || {
		fail "$name" "fake gh setup failed"
		return 0
	}
	work_dir=$(setup_repo "$tmpdir" true fixture-linked) || {
		fail "$name" "repo setup failed"
		return 0
	}
	append_planning_change "$work_dir" "t1002" || {
		fail "$name" "planning change failed"
		return 0
	}

	rc=0
	output=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="$log_file" GH_STUB_BODY="${tmpdir}/body" GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" "plan: add t1002 linked protected planning" 2>&1) || rc=$?
	if [[ $rc -ne 0 || "$output" != *"AIDEVOPS_PLANNING_COMMIT_RESULT=pr"* ]]; then
		fail "$name" "helper failed or omitted PR result rc=$rc output=$output"
		return 0
	fi
	head_branch=$(<"${tmpdir}/head")
	if [[ "$head_branch" != planning/* ]]; then
		fail "$name" "unexpected PR head: ${head_branch:-<empty>}"
		return 0
	fi
	remote_todo=$(git -C "$work_dir" show "origin/fixture-default:TODO.md" 2>/dev/null || true)
	if [[ "$remote_todo" == *"t1002"* ]]; then
		fail "$name" "protected default branch was updated directly"
		return 0
	fi
	if git -C "$work_dir" show-ref --verify --quiet refs/remotes/origin/fixture-linked; then
		fail "$name" "linked source branch was published instead of a planning PR"
		return 0
	fi
	pass "$name"
	rm -rf "$tmpdir"
	return 0
}

test_unprotected_default_from_linked_branch_publishes_default() {
	local name="unprotected default from linked branch publishes canonical default"
	local tmpdir fake_bin work_dir log_file output rc status remote_todo
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	log_file="${tmpdir}/gh.log"
	: >"$log_file"
	write_fake_gh "$fake_bin" || {
		fail "$name" "fake gh setup failed"
		return 0
	}
	work_dir=$(setup_repo "$tmpdir" false fixture-linked) || {
		fail "$name" "repo setup failed"
		return 0
	}
	append_planning_change "$work_dir" "t1003" || {
		fail "$name" "planning change failed"
		return 0
	}

	rc=0
	output=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="$log_file" GH_STUB_BODY="${tmpdir}/body" GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		"$PLANNING_HELPER" "plan: add t1003 linked direct planning" 2>&1) || rc=$?
	if [[ $rc -ne 0 || "$output" != *"AIDEVOPS_PLANNING_COMMIT_RESULT=direct"* ]]; then
		fail "$name" "helper failed or omitted direct result rc=$rc output=$output"
		return 0
	fi
	status=$(git -C "$work_dir" status --short 2>/dev/null)
	if [[ "$status" != *"TODO.md"* || "$status" != *"todo/"* ]]; then
		fail "$name" "source planning edits were not preserved: $status"
		return 0
	fi
	git -C "$work_dir" fetch origin fixture-default >/dev/null 2>&1 || true
	remote_todo=$(git -C "$work_dir" show origin/fixture-default:TODO.md 2>/dev/null || true)
	if [[ "$remote_todo" != *"t1003"* ]]; then
		fail "$name" "canonical default did not receive linked planning changes"
		return 0
	fi
	if git -C "$work_dir" show-ref --verify --quiet refs/remotes/origin/fixture-linked; then
		fail "$name" "linked source branch was published instead of canonical default"
		return 0
	fi
	pass "$name"
	rm -rf "$tmpdir"
	return 0
}

test_complete_from_linked_branch() {
	local protected_default="$1"
	local name="complete from linked branch publishes completion (protected=$protected_default)"
	local tmpdir fake_bin work_dir output rc remote_todo head_branch before_head remote_branch
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	write_fake_gh "$fake_bin" || return 0
	# Seed the open task on the remote before enabling branch protection.
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	append_planning_change "$work_dir" "t34880" "34880"
	git -C "$work_dir" add TODO.md todo/ &&
		git -C "$work_dir" commit -m "plan: seed open task" >/dev/null 2>&1 &&
		git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 &&
		git -C "$work_dir" switch -c fixture-linked >/dev/null 2>&1 || {
		fail "$name" "task setup failed"
		return 0
	}
	before_head=$(git -C "$work_dir" rev-parse HEAD)
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(cd "$work_dir" && PATH="${fake_bin}:$PATH" \
		GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_BODY="${tmpdir}/body" \
		GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK="$protected_default" AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
		"$PLANNING_HELPER" complete t34880 --pr 42 2>&1) || rc=$?
	remote_branch=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/fixture-linked)
	if [[ "$rc" -ne 0 || -n "$remote_branch" || "$(git -C "$work_dir" rev-parse HEAD)" != "$before_head" ]]; then
		fail "$name" "rc=$rc source branch pushed or HEAD changed; output=$output"
		rm -rf "$tmpdir"
		return 0
	fi
	remote_todo=$(git --git-dir="${tmpdir}/remote.git" show fixture-default:TODO.md)
	if [[ "$protected_default" == "1" ]]; then
		head_branch=$(<"${tmpdir}/head")
		if [[ "$head_branch" != planning/* || "$remote_todo" != *"- [ ] t34880 "* ||
			"$output" != *"Task completion submitted via planning PR: https://github.com/example/repo/pull/1"* ]]; then
			fail "$name" "missing planning PR or default changed; output=$output"
			rm -rf "$tmpdir"
			return 0
		fi
		remote_todo=$(git --git-dir="${tmpdir}/remote.git" show "${head_branch}:TODO.md")
	elif [[ "$output" != *"AIDEVOPS_PLANNING_COMMIT_RESULT=direct"* ||
		"$output" != *"Task completion committed and pushed"* ]]; then
		fail "$name" "missing direct result; output=$output"
		rm -rf "$tmpdir"
		return 0
	fi
	if [[ "$remote_todo" == *"- [x] t34880 "* && "$remote_todo" == *"pr:#42 completed:"* ]]; then
		pass "$name"
	else
		fail "$name" "remote destination does not contain completion: $remote_todo"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_complete_verified_without_tty_fails_before_edit() {
	local name="complete --verified without a TTY fails before editing TODO.md"
	local tmpdir work_dir before_todo output rc
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	work_dir=$(setup_repo "$tmpdir" false fixture-linked) || return 0
	append_planning_change "$work_dir" "t34880" "34880"
	before_todo=$(git -C "$work_dir" hash-object TODO.md)
	rc=0
	# Even a piped 'y' must not substitute for interactive confirmation.
	output=$(cd "$work_dir" && printf 'y\n' | "$PLANNING_HELPER" complete t34880 --verified 2>&1) || rc=$?
	if [[ "$rc" -ne 0 && "$before_todo" == "$(git -C "$work_dir" hash-object TODO.md)" &&
	"$output" == *"--verified requires interactive confirmation on a TTY"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_pr_unavailable_fails_before_commit() {
	local name="PR fallback unavailable fails before local commit"
	local tmpdir work_dir before_head after_head output rc status
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	work_dir=$(setup_repo "$tmpdir" true) || {
		fail "$name" "repo setup failed"
		return 0
	}
	append_planning_change "$work_dir" "t1001" || {
		fail "$name" "planning change failed"
		return 0
	}
	before_head=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null) || {
		fail "$name" "missing initial HEAD"
		return 0
	}
	rc=0
	output=$(cd "$work_dir" && PATH="${REPO_ROOT}/.agents/scripts:/usr/bin:/bin" \
		AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 "$PLANNING_HELPER" "plan: add t1001 unavailable pr" 2>&1) || rc=$?
	if [[ $rc -eq 0 ]]; then
		fail "$name" "helper unexpectedly succeeded: $output"
		return 0
	fi
	after_head=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null) || {
		fail "$name" "missing final HEAD"
		return 0
	}
	if [[ "$after_head" != "$before_head" ]]; then
		fail "$name" "local HEAD changed before PR availability was proven"
		return 0
	fi
	status=$(git -C "$work_dir" status --short 2>/dev/null)
	if [[ "$status" != *"TODO.md"* ]]; then
		fail "$name" "planning edits were not preserved for retry"
		return 0
	fi
	pass "$name"
	rm -rf "$tmpdir"
	return 0
}

# Run a command whose fd 2 is a Unix socket (as under the OpenCode Bash tool),
# saving everything written to it in stderr_file. Linux cannot reopen such an
# fd through /dev/stderr, so a pathname redirect fails there (GH#40825).
run_with_socket_stderr() {
	local stderr_file="$1"
	shift
	python3 - "$stderr_file" "$@" <<'PY'
import socket
import subprocess
import sys
import threading

stderr_path = sys.argv[1]
left, right = socket.socketpair()
chunks = []


def drain():
    while True:
        data = right.recv(65536)
        if not data:
            return
        chunks.append(data)


reader = threading.Thread(target=drain, daemon=True)
reader.start()
process = subprocess.run(sys.argv[2:], stderr=left.fileno(), pass_fds=(left.fileno(),), check=False)
left.close()
reader.join(timeout=30)
with open(stderr_path, "wb") as handle:
    handle.write(b"".join(chunks))
sys.exit(process.returncode)
PY
	return $?
}

# Forced PR fallback with no AIDEVOPS_LOG_FILE and socket stderr captured in
# ${tmpdir}/stderr; stdout is returned to the caller.
run_socket_stderr_pr_fallback() {
	local tmpdir="$1"
	local work_dir="$2"
	local message="$3"
	(
		cd "$work_dir" || exit 1
		unset AIDEVOPS_LOG_FILE
		export PATH="${tmpdir}/bin:$PATH" GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_BODY="${tmpdir}/body" \
			GH_STUB_HEAD="${tmpdir}/head" GH_STUB_TITLE="${tmpdir}/title" \
			AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1 AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo"
		run_with_socket_stderr "${tmpdir}/stderr" "$PLANNING_HELPER" "$message"
	)
	return $?
}

test_socket_stderr_additive_publication_succeeds() {
	local name="socket stderr without a log file publishes an additive planning PR (GH#40825)"
	local tmpdir work_dir output rc stderr_text
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" true) || return 0
	append_planning_change "$work_dir" "t2300" "2300"
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_socket_stderr_pr_fallback "$tmpdir" "$work_dir" "plan: add t2300 socket stderr") || rc=$?
	stderr_text=$(cat "${tmpdir}/stderr" 2>/dev/null || true)
	if [[ "$rc" -eq 0 && "$output" == *"AIDEVOPS_PLANNING_COMMIT_RESULT=pr"* &&
		"$stderr_text" != *"No such device or address"* && "$stderr_text" != *"refused"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc output=$output stderr=$stderr_text"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_socket_stderr_regression_is_refused_with_task_ids() {
	local name="socket stderr without a log file still refuses an unnamed task deletion and names it (GH#40825)"
	local tmpdir work_dir output rc stderr_text remote_refs
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	append_planning_change "$work_dir" "t2400" "2400"
	append_planning_change "$work_dir" "t2401" "2401"
	git -C "$work_dir" add TODO.md todo/ &&
		git -C "$work_dir" commit -m "plan: seed open tasks" >/dev/null 2>&1 &&
		git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 || {
		fail "$name" "task setup failed"
		rm -rf "$tmpdir"
		return 0
	}
	# A stale snapshot drops t2400 while adding an unrelated planning line.
	grep -v ' t2400 ' "${work_dir}/TODO.md" >"${tmpdir}/TODO.md" &&
		cp "${tmpdir}/TODO.md" "${work_dir}/TODO.md" || {
		fail "$name" "TODO.md rewrite failed"
		rm -rf "$tmpdir"
		return 0
	}
	append_planning_change "$work_dir" "t2402" "2402"
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_socket_stderr_pr_fallback "$tmpdir" "$work_dir" "plan: add t2402 from stale snapshot") || rc=$?
	stderr_text=$(cat "${tmpdir}/stderr" 2>/dev/null || true)
	remote_refs=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/)
	if [[ "$rc" -ne 0 && -z "$remote_refs" && "$stderr_text" == *"t2400"* &&
		"$stderr_text" == *"Planning PR fallback refused"* &&
		"$stderr_text" != *"No such device or address"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=$rc refs=$remote_refs output=$output stderr=$stderr_text"
	fi
	rm -rf "$tmpdir"
	return 0
}

# GH#40844: effective protection decision with mocked GitHub API responses.
test_protection_decision_fails_closed() {
	local name="protection decision fails closed (ruleset, API error, legacy, override)"
	local tmpdir fake_bin got expected case_name legacy rules force
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	fake_bin="${tmpdir}/bin"
	write_fake_gh "$fake_bin" || return 0
	local cases=(
		"none:unprotected:0:0:no"
		"ruleset-only:unprotected:2:0:yes"
		"rules-api-error:unprotected:error:0:yes"
		"legacy:protected:0:0:yes"
		"legacy-api-error:error:0:0:yes"
		"force-override:unprotected:0:1:yes"
	)
	local entry
	for entry in "${cases[@]}"; do
		IFS=: read -r case_name legacy rules force expected <<<"$entry"
		got=$(
			PATH="${fake_bin}:$PATH" GH_STUB_LOG="${tmpdir}/gh.log" GH_STUB_LEGACY="$legacy" \
				GH_STUB_RULES="$rules" AIDEVOPS_PLANNING_FORCE_PR_FALLBACK="$force" \
				AIDEVOPS_PLANNING_PR_REPO_SLUG="example/repo" \
				bash -c 'source "$1" >/dev/null 2>&1; if _todo_branch_requires_planning_pr "$2" main; then echo yes; else echo no; fi' _ \
				"${REPO_ROOT}/.agents/scripts/shared-todo-commit.sh" "$tmpdir"
		)
		if [[ "$got" != "$expected" ]]; then
			fail "$name" "case ${case_name}: expected ${expected} got ${got}"
			rm -rf "$tmpdir"
			return 0
		fi
	done
	pass "$name"
	rm -rf "$tmpdir"
	return 0
}

# GH#43981: completed GitHub-numbered row with matching same-repo ref:GH#NNN
# publishes a linked non-closing planning PR and ignores fenced/comment samples.
test_gh_numbered_single_completed_row_creates_linked_pr() {
	local name="completed GH# row publishes linked non-closing planning PR (GH#43981)"
	local tmpdir work_dir output rc status head_branch remote_todo pr_body pr_title planning_ref_count
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	cat >>"${work_dir}/TODO.md" <<'EOF'
<!-- - [ ] GH#99999 Commented sample ref:GH#99999 -->
```markdown
- [ ] GH#88888 Fenced sample ref:GH#88888
```
- [ ] GH#43981 Protected GH row update ref:GH#43981
EOF
	git -C "$work_dir" add TODO.md &&
		git -C "$work_dir" commit -m "plan: seed GH row" >/dev/null 2>&1 &&
		git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 || {
		fail "$name" "seed failed"
		rm -rf "$tmpdir"
		return 0
	}
	cat >"${work_dir}/TODO.md" <<'EOF'
# Tasks

<!-- - [x] GH#99999 Commented sample edited ref:GH#99999 -->
```markdown
- [x] GH#88888 Fenced sample edited ref:GH#88888
```
- [x] GH#43981 Protected GH row update ref:GH#43981
EOF
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: batch planning updates") || rc=$?
	status=$(git -C "$work_dir" status --short 2>/dev/null)
	head_branch=$(cat "${tmpdir}/head" 2>/dev/null || true)
	pr_body=$(cat "${tmpdir}/body" 2>/dev/null || true)
	pr_title=$(cat "${tmpdir}/title" 2>/dev/null || true)
	planning_ref_count=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/ | wc -l | tr -d ' ')
	remote_todo=""
	if [[ -n "$head_branch" ]]; then
		git -C "$work_dir" fetch origin "$head_branch" >/dev/null 2>&1 || true
		remote_todo=$(git -C "$work_dir" show FETCH_HEAD:TODO.md 2>/dev/null || true)
	fi
	if [[ "$rc" -eq 0 && -z "$status" && "$planning_ref_count" -eq 1 &&
		"$head_branch" == planning/* && "$remote_todo" == *"- [x] GH#43981 "* &&
		"$pr_title" == "GH#43981: plan: batch planning updates" &&
		"$pr_body" == *"aidevops:planning-task:v1 task=GH#43981 issue=43981"* &&
		"$pr_body" == *"- For #43981"* &&
		"$pr_body" != *"99999"* && "$pr_body" != *"88888"* &&
		"$pr_body" == *"does not update .task-counter"* ]] &&
		! printf '%s\n' "$pr_body" | grep -Eiq '(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+#[0-9]+'; then
		pass "$name"
	else
		fail "$name" "rc=$rc status=$status refs=$planning_ref_count title=$pr_title body=$pr_body output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

# GH#43981: multiple completed GH# rows and mixed t/GH batches emit deterministic
# non-closing references without guessing a single-task title.
test_gh_numbered_multiple_and_mixed_batch_creates_linked_pr() {
	local name="multiple GH# rows and mixed t/GH batch link every unique issue (GH#43981)"
	local tmpdir work_dir output rc body title status
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	printf -- '- [ ] GH#41 First GH task ref:GH#41\n- [ ] GH#42 Second GH task ref:GH#42\n- [ ] t2001 Mixed t task ref:GH#31\n' >>"${work_dir}/TODO.md"
	git -C "$work_dir" add TODO.md &&
		git -C "$work_dir" commit -m "plan: seed multi GH and t rows" >/dev/null 2>&1 &&
		git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 || {
		fail "$name" "seed failed"
		rm -rf "$tmpdir"
		return 0
	}

	# Multiple completed GH# rows (no t-numbered changes).
	printf '# Tasks\n\n- [x] GH#41 First GH task ref:GH#41\n- [x] GH#42 Second GH task ref:GH#42\n- [ ] t2001 Mixed t task ref:GH#31\n' >"${work_dir}/TODO.md"
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: batch planning updates") || rc=$?
	body=$(cat "${tmpdir}/body" 2>/dev/null || true)
	title=$(cat "${tmpdir}/title" 2>/dev/null || true)
	status=$(git -C "$work_dir" status --short 2>/dev/null)
	if [[ "$rc" -ne 0 || -n "$status" || "$title" != "chore: batch planning updates" ||
		"$body" != *"task=GH#41 issue=41"* || "$body" != *"task=GH#42 issue=42"* ||
		"$body" != *$'- For #41\n- For #42'* || "$body" == *"t2001"* ]] ||
		printf '%s\n' "$body" | grep -Eiq '(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+#[0-9]+'; then
		fail "$name" "multi-GH failed rc=$rc status=$status title=$title body=$body output=$output"
		rm -rf "$tmpdir"
		return 0
	fi

	# Mixed t-numbered and GH-numbered batch.
	printf '# Tasks\n\n- [ ] GH#41 First GH task ref:GH#41\n- [x] GH#42 Second GH task ref:GH#42\n- [x] t2001 Mixed t task ref:GH#31\n' >"${work_dir}/TODO.md"
	: >"${tmpdir}/gh.log"
	rc=0
	output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: batch planning updates") || rc=$?
	body=$(cat "${tmpdir}/body" 2>/dev/null || true)
	title=$(cat "${tmpdir}/title" 2>/dev/null || true)
	status=$(git -C "$work_dir" status --short 2>/dev/null)
	if [[ "$rc" -eq 0 && -z "$status" && "$title" == "chore: batch planning updates" &&
		"$body" == *"task=GH#42 issue=42"* && "$body" == *"task=t2001 issue=31"* &&
		"$body" == *"- For #42"* && "$body" == *"- For #31"* ]] &&
		! printf '%s\n' "$body" | grep -Eiq '(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+#[0-9]+'; then
		pass "$name"
	else
		fail "$name" "mixed failed rc=$rc status=$status title=$title body=$body output=$output"
	fi
	rm -rf "$tmpdir"
	return 0
}

# GH#43981: duplicate, mismatched, missing, or malformed GH# mappings fail
# before pushing any planning branch and preserve local edits.
test_gh_numbered_invalid_mappings_fail_before_push() {
	local name="duplicate, mismatched, missing, and malformed GH# mappings fail before push (GH#43981)"
	local tmpdir work_dir output rc remote_refs status case_name todo_body expected_msg
	local -a cases=(
		"mismatched|- [x] GH#42 Mismatched ref ref:GH#99|row ID does not match ref:GH#99"
		"duplicate-ref|- [x] GH#42 Duplicate ref ref:GH#42 ref:GH#42|expected one same-repository ref:GH#NNN field, found 2"
		"missing-ref-with-dep-and-pr|- [x] GH#42 Missing ref blocked-by:GH#42 pr:#42|expected one same-repository ref:GH#NNN field, found 0"
		"duplicate-row|- [x] GH#42 Row one ref:GH#42\n- [ ] GH#42 Row two ref:GH#42|expected one current TODO entry, found 2"
		"zero-padded-id|- [x] GH#042 Padded ID ref:GH#042|expected a valid positive GH#NNN task ID"
	)
	local entry
	for entry in "${cases[@]}"; do
		IFS='|' read -r case_name todo_body expected_msg <<<"$entry"
		tmpdir=$(mktemp -d) || {
			fail "$name" "mktemp failed (${case_name})"
			return 0
		}
		write_fake_gh "${tmpdir}/bin" || return 0
		work_dir=$(setup_repo "$tmpdir" true) || return 0
		printf '# Tasks\n\n%b\n' "$todo_body" >"${work_dir}/TODO.md"
		: >"${tmpdir}/gh.log"
		rc=0
		output=$(run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: batch planning updates") || rc=$?
		remote_refs=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/)
		status=$(git -C "$work_dir" status --short)
		if [[ "$rc" -eq 0 || -n "$remote_refs" || "$status" != *"TODO.md"* || "$output" != *"$expected_msg"* ]]; then
			fail "$name" "case ${case_name}: rc=$rc refs=$remote_refs status=$status output=$output"
			rm -rf "$tmpdir"
			return 0
		fi
		rm -rf "$tmpdir"
	done
	pass "$name"
	return 0
}

# GH#43981: interrupted PR creation after pushing a GH# row reuses the exact
# recovery head on retry with no second branch and no edits lost.
test_gh_numbered_interrupted_push_recovers_single_linked_pr() {
	local name="interrupted GH# planning push recovers one linked PR on original head (GH#43981)"
	local tmpdir work_dir fail_once output_first output_second rc_first rc_second
	local branch_first branch_second commit_first commit_second planning_ref_count status pr_body remote_todo
	tmpdir=$(mktemp -d) || {
		fail "$name" "mktemp failed"
		return 0
	}
	write_fake_gh "${tmpdir}/bin" || return 0
	work_dir=$(setup_repo "$tmpdir" false) || return 0
	printf -- '- [ ] GH#43981 Recoverable GH row ref:GH#43981\n' >>"${work_dir}/TODO.md"
	git -C "$work_dir" add TODO.md &&
		git -C "$work_dir" commit -m "plan: seed recoverable GH row" >/dev/null 2>&1 &&
		git -C "$work_dir" push origin fixture-default >/dev/null 2>&1 || {
		fail "$name" "seed failed"
		rm -rf "$tmpdir"
		return 0
	}
	printf '# Tasks\n\n- [x] GH#43981 Recoverable GH row ref:GH#43981\n' >"${work_dir}/TODO.md"
	: >"${tmpdir}/gh.log"
	fail_once="${tmpdir}/pr-create-failed"

	rc_first=0
	output_first=$(GH_STUB_PR_CREATE_FAIL_ONCE_FILE="$fail_once" \
		run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: batch planning updates") || rc_first=$?
	branch_first=$(printf '%s\n' "$output_first" | sed -n 's/^AIDEVOPS_PLANNING_RECOVERY_BRANCH=//p')
	commit_first=$(printf '%s\n' "$output_first" | sed -n 's/^AIDEVOPS_PLANNING_RECOVERY_COMMIT=//p')
	status=$(git -C "$work_dir" status --short)

	rc_second=0
	output_second=$(GH_STUB_PR_CREATE_FAIL_ONCE_FILE="$fail_once" \
		run_forced_pr_fallback "$tmpdir" "$work_dir" "plan: batch planning updates") || rc_second=$?
	branch_second=$(cat "${tmpdir}/head" 2>/dev/null || true)
	commit_second=$(git --git-dir="${tmpdir}/remote.git" rev-parse "refs/heads/${branch_second}" 2>/dev/null || true)
	planning_ref_count=$(git --git-dir="${tmpdir}/remote.git" for-each-ref --format='%(refname)' refs/heads/planning/ | wc -l | tr -d ' ')
	pr_body=$(cat "${tmpdir}/body" 2>/dev/null || true)
	remote_todo=$(git --git-dir="${tmpdir}/remote.git" show "refs/heads/${branch_second}:TODO.md" 2>/dev/null || true)
	if [[ "$rc_first" -ne 0 && "$output_first" == *"AIDEVOPS_PLANNING_RECOVERY_REMOTE_STATE=pushed"* &&
		"$output_first" == *"AIDEVOPS_PLANNING_RECOVERY_PR_STATE=missing"* &&
		"$output_first" == *"AIDEVOPS_PLANNING_RECOVERY_SOURCE_STATE=preserved"* &&
		"$status" == *"TODO.md"* &&
		"$rc_second" -eq 0 && "$branch_second" == "$branch_first" &&
		"$commit_second" == "$commit_first" && "$planning_ref_count" -eq 1 &&
		"$remote_todo" == *"- [x] GH#43981 Recoverable GH row ref:GH#43981"* &&
		"$pr_body" == *"aidevops:planning-task:v1 task=GH#43981 issue=43981"* &&
		"$pr_body" == *"- For #43981"* &&
		-z "$(git -C "$work_dir" status --short)" ]] &&
		! printf '%s\n' "$pr_body" | grep -Eiq '(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+#[0-9]+'; then
		pass "$name"
	else
		fail "$name" "first_rc=$rc_first second_rc=$rc_second refs=$planning_ref_count first=$output_first second=$output_second body=$pr_body"
	fi
	rm -rf "$tmpdir"
	return 0
}

main() {
	if [[ ! -x "$PLANNING_HELPER" ]]; then
		fail "planning helper executable" "$PLANNING_HELPER missing or not executable"
	else
		pass "planning helper executable"
	fi
	test_protected_default_creates_planning_pr
	test_multi_task_manifest_is_deterministic
	test_ambiguous_task_mapping_fails_before_push
	test_gh_numbered_single_completed_row_creates_linked_pr
	test_gh_numbered_multiple_and_mixed_batch_creates_linked_pr
	test_gh_numbered_invalid_mappings_fail_before_push
	test_gh_numbered_interrupted_push_recovers_single_linked_pr
	test_padding_normalization_publishes_rename_without_manifest
	test_normalization_with_state_change_still_requires_mapping
	test_archive_migration_publishes_without_manifest
	test_archive_does_not_excuse_vanished_rows
	test_unarchived_brief_deletion_still_requires_mapping
	test_post_push_failure_is_recoverable_and_idempotent
	test_unprotected_default_keeps_direct_push
	test_protected_default_from_linked_branch_creates_planning_pr
	test_unprotected_default_from_linked_branch_publishes_default
	test_complete_from_linked_branch 0
	test_complete_from_linked_branch 1
	test_complete_verified_without_tty_fails_before_edit
	test_pr_unavailable_fails_before_commit
	test_socket_stderr_additive_publication_succeeds
	test_socket_stderr_regression_is_refused_with_task_ids
	test_protection_decision_fails_closed
	printf '%s passed, %s failed\n' "$PASS" "$FAIL"
	[[ "$FAIL" -eq 0 ]] || return 1
	return 0
}

main "$@"
