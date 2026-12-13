#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for sync-workflows-helper.sh (t2779, GH#20649).
#
# Covers: dry-run planning, JSON output shape, --repo filter, @ref preservation
# on DRIFTED/CALLER, @ref default on NEEDS-MIGRATION, no-work path (all current),
# preconditions (missing repos.json, missing check helper, missing template).
#
# Apply-mode tests use a local git repo to verify branch/commit/push staging
# (push is mocked to a local bare remote).

set -uo pipefail

# Keep PR-identity validation independent of the host worker runtime: headless
# sessions otherwise stamp origin:worker, which requires a `For #N` body line.
export AIDEVOPS_SESSION_ORIGIN=interactive
# An inherited runtime lifecycle identity routes worktree creation to the native
# registry, which these Git fixtures do not provide (GH#39344).
unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
# Registry state parents must be canonical; macOS TMPDIR sits behind /var -> /private/var.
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

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT
# `env git` in scratch-worktree-helper bypasses exported shell functions. Keep
# those calls on the same native fixture boundary, not the host Git wrapper.
NATIVE_GIT_BIN=$(mktemp -d) || exit 1
trap 'rm -rf "$NATIVE_GIT_BIN"' EXIT
# The suite changes HOME per case, but the runtime may export a shared workspace.
export AIDEVOPS_LIFECYCLE_STATE_DIR="$NATIVE_GIT_BIN/lifecycle"
ln -s "$TEST_NATIVE_GIT" "$NATIVE_GIT_BIN/git"
export PATH="$NATIVE_GIT_BIN:$PATH"
export OPENCODE_PID="$$" AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$"

# Fixture repositories are disposable. Export a test-local native Git boundary
# so child helper shells cannot inherit the runtime's canonical-repo guard while
# the normal PATH remains available for dependencies such as jq.
git() {
	local _git_bin="${AIDEVOPS_TEST_GIT_BIN:-${TEST_NATIVE_GIT}}"
	"$_git_bin" "$@"
	return $?
}
export -f git

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
HELPER="$SCRIPT_DIR/../sync-workflows-helper.sh"
CHECK_HELPER="$SCRIPT_DIR/../check-workflows-helper.sh"

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
NC=$'\033[0m'

_PASS=0
_FAIL=0

_assert_contains() {
	local _desc="$1"
	local _haystack="$2"
	local _needle="$3"
	# Use `--` to prevent grep from interpreting needles starting with `-`.
	if grep -qF -- "$_needle" <<<"$_haystack"; then
		printf '%sPASS%s %s\n' "$GREEN" "$NC" "$_desc"
		((_PASS++))
	else
		printf '%sFAIL%s %s\n' "$RED" "$NC" "$_desc"
		printf '       needle: %s\n' "$_needle"
		printf '       haystack:\n%s\n' "$_haystack" | sed 's/^/       /'
		((_FAIL++))
	fi
	return 0
}

_assert_exit() {
	local _desc="$1"
	local _expected="$2"
	local _actual="$3"
	if [[ "$_expected" == "$_actual" ]]; then
		printf '%sPASS%s %s\n' "$GREEN" "$NC" "$_desc"
		((_PASS++))
	else
		printf '%sFAIL%s %s (got %s, expected %s)\n' "$RED" "$NC" "$_desc" "$_actual" "$_expected"
		((_FAIL++))
	fi
	return 0
}

# Setup: fake HOME with repos.json + templates/workflows dir.
_setup_fake_home() {
	local _tmpdir="$1"
	mkdir -p "$_tmpdir/.config/aidevops"
	mkdir -p "$_tmpdir/.aidevops/agents/templates/workflows"
	# Copy the canonical caller template so the helper can resolve it.
	cp "$SCRIPT_DIR/../../templates/workflows/issue-sync-caller.yml" \
		"$_tmpdir/.aidevops/agents/templates/workflows/issue-sync-caller.yml"
	return 0
}

_write_repos_json() {
	local _tmpdir="$1"
	local _content="$2"
	printf '%s\n' "$_content" >"$_tmpdir/.config/aidevops/repos.json"
	return 0
}

_init_fake_repo() {
	local _repo_dir="$1"
	local _workflow_content="$2"
	mkdir -p "$_repo_dir/.github/workflows"
	git -C "$_repo_dir" init -q 2>/dev/null
	git -C "$_repo_dir" config user.email test@example.com
	git -C "$_repo_dir" config user.name Test
	git -C "$_repo_dir" config init.defaultBranch main
	git -C "$_repo_dir" checkout -q -b main 2>/dev/null || true
	printf '%s\n' "$_workflow_content" >"$_repo_dir/.github/workflows/issue-sync.yml"
	git -C "$_repo_dir" add -A
	git -C "$_repo_dir" commit -q -m "initial" 2>/dev/null
	return 0
}

_setup_mock_gh() {
	local _tmpdir="$1"
	mkdir -p "$_tmpdir/bin"
	cat >"$_tmpdir/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_CALL_LOG:?}"
if [[ "${1:-}" == api && "${2:-}" == repos/* && "$*" == *'.private | tostring'* ]]; then
	# Model a known public repository; keep the real privacy scanner enabled.
	printf 'false\n'
elif [[ "${1:-}" == api && "${2:-}" == repos/*/pulls\?state=open* ]]; then
	[[ "${GH_SYNC_LIST_FAIL:-0}" == 0 ]] || exit 1
	prs="${GH_SYNC_PRS_JSON:-[]}"
	if [[ -n "${GH_SYNC_REFRESH_PRS_JSON:-}" ]] &&
		[[ "$(grep -c '^api repos/.*/pulls?state=open' "$GH_CALL_LOG")" -gt 1 ]]; then
		prs="$GH_SYNC_REFRESH_PRS_JSON"
	fi
	if [[ -s "$GH_CALL_LOG.new-pr" ]]; then
		jq -cn --argjson prs "$prs" --slurpfile created "$GH_CALL_LOG.new-pr" '$prs + $created'
	else
		printf '%s\n' "$prs"
	fi
elif [[ "${1:-}" == api && "${2:-}" == repos/*/pulls/*/files\?* ]]; then
	number="${2%/files*}"
	number="${number##*/}"
	if [[ -s "$GH_CALL_LOG.new-pr" ]] &&
		[[ "$number" == "$(jq -r .number "$GH_CALL_LOG.new-pr")" ]]; then
		printf '%s\n' '[{"filename":".github/workflows/issue-sync.yml","status":"modified","sha":"created"}]'
		rm -f "$GH_CALL_LOG.new-pr"
	else
		printf '%s\n' "${GH_SYNC_FILES_JSON:-[]}"
	fi
elif [[ "${1:-}" == api && "${2:-}" == repos/marcusquinn/aidevops/compare/* ]]; then
	# GH#39830: framework lineage for the shared exact-render decision.
	printf '%s\n' "${GH_COMPARE_STATUS:-ahead}"
elif [[ "${1:-}" == api && "${2:-}" == repos/marcusquinn/aidevops/contents/.agents/templates/workflows/* ]]; then
	# Template at the pinned ref; defaults to the deployed template.
	file="${2##*/}"
	file="${GH_TEMPLATE_DIR:-$HOME/.aidevops/agents/templates/workflows}/${file%%\?*}"
	[[ -f "$file" ]] || exit 1
	jq -n --arg d "$(base64 <"$file" | tr -d '\n')" --argjson s "$(wc -c <"$file" | tr -d ' ')" \
		'{encoding:"base64",content:$d,size:$s}'
elif [[ "${1:-} ${2:-}" == "pr view" && "$*" == *"--json body"* ]]; then
	printf '%s\n' "${GH_PR_VIEW_BODY:-}"
elif [[ "${1:-} ${2:-}" == "pr view" && "$*" == *"--json labels"* && -n "${GH_PR_VIEW_LABELS:-}" ]]; then
	# Already --jq-projected label names, as gh_pr_edit_safe's origin check reads them.
	printf '%s\n' "$GH_PR_VIEW_LABELS"
elif [[ "${1:-} ${2:-}" == "pr edit" ]]; then
	while [[ $# -gt 0 ]]; do
		[[ "$1" != --body-file ]] || cp "$2" "$GH_CALL_LOG.edit-body"
		shift
	done
elif [[ "${1:-} ${2:-}" == "pr list" ]]; then
	printf '%s\n' "${GH_EXACT_PRS_JSON:-[]}"
elif [[ "${1:-} ${2:-}" == "issue list" ]]; then
	# GH#39696: routine anchor lookup for headless (origin:worker) syncs.
	[[ "${GH_ANCHOR_LIST_FAIL:-0}" == 0 ]] || exit 1
	printf '%s\n' "${GH_ANCHOR_ISSUES_JSON:-[]}"
elif [[ "${1:-} ${2:-}" == "pr close" ]]; then
	[[ "${GH_SYNC_CLOSE_FAIL:-0}" == 0 ]] || exit 1
elif [[ "${1:-} ${2:-}" == "pr comment" ]]; then
	while [[ $# -gt 0 ]]; do
		if [[ "$1" == --body-file ]]; then
			cat "$2" >>"$GH_CALL_LOG.comments"
			break
		fi
		shift
	done
elif [[ "${1:-} ${2:-}" == "pr create" ]]; then
	repo="" branch="" base=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--repo) repo="$2"; shift ;;
		--head) branch="$2"; shift ;;
		--base) base="$2"; shift ;;
		--body-file) cp "$2" "$GH_CALL_LOG.body"; shift ;;
		origin:*) printf '%s\n' "$1" >"$GH_CALL_LOG.origin" ;;
		esac
		shift
	done
	[[ -n "$repo" && -s "$GH_CALL_LOG.origin" ]] || exit 1
	# The newly created PR appears in the next refreshed eligibility inspection.
	jq -cn --arg repo "$repo" --arg branch "$branch" --arg base "$base" \
		--argjson number "${GH_NEW_PR_NUMBER:-1}" \
		'{number:$number,html_url:("https://github.com/" + $repo + "/pull/" + ($number|tostring)),base:{ref:$base},head:{ref:$branch,repo:{full_name:$repo}}}' >"$GH_CALL_LOG.new-pr"
	printf 'https://github.com/%s/pull/%s\n' "$repo" "${GH_NEW_PR_NUMBER:-1}"
elif [[ "${1:-}" == api && "${2:-}" == /repos/*/issues/* ]]; then
	cat "$GH_CALL_LOG.origin"
fi
exit 0
EOF
	chmod +x "$_tmpdir/bin/gh"
	: >"$_tmpdir/gh-calls.log"
	return 0
}

CANONICAL_CALLER_CONTENT=$(cat "$SCRIPT_DIR/../../templates/workflows/issue-sync-caller.yml")

# ─── Test 1: no work when all current ───────────────────────────────────────
TMPDIR_1="$(mktemp -d)"
_setup_fake_home "$TMPDIR_1"
mkdir -p "$TMPDIR_1/repo-current/.github/workflows"
printf '%s\n' "$CANONICAL_CALLER_CONTENT" >"$TMPDIR_1/repo-current/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_1" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_1/repo-current\",\"slug\":\"owner/repo-current\"}]}"
OUT_1=$(HOME="$TMPDIR_1" bash "$HELPER" 2>&1)
EXIT_1=$?
_assert_contains "all-current → no actionable repos" "$OUT_1" "no actionable repos"
_assert_exit "all-current → exit 0" 0 "$EXIT_1"
rm -rf "$TMPDIR_1"

# ─── Test 2: NEEDS-MIGRATION → PLANNED in dry-run ───────────────────────────
TMPDIR_2="$(mktemp -d)"
_setup_fake_home "$TMPDIR_2"
LEGACY_CONTENT="name: Legacy Sync
on: [push]
jobs:
  sync:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi"
mkdir -p "$TMPDIR_2/repo-legacy/.github/workflows"
printf '%s\n' "$LEGACY_CONTENT" >"$TMPDIR_2/repo-legacy/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_2" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_2/repo-legacy\",\"slug\":\"owner/repo-legacy\"}]}"
OUT_2=$(HOME="$TMPDIR_2" bash "$HELPER" 2>&1)
EXIT_2=$?
_assert_contains "NEEDS-MIGRATION → PLANNED in dry-run" "$OUT_2" "PLANNED"
_assert_contains "NEEDS-MIGRATION → install action" "$OUT_2" "install"
_assert_contains "NEEDS-MIGRATION → default ref @main" "$OUT_2" "@main"
_assert_exit "dry-run exits 0 even with planned work" 0 "$EXIT_2"
rm -rf "$TMPDIR_2"

# ─── Test 3: --json output shape ────────────────────────────────────────────
TMPDIR_3="$(mktemp -d)"
_setup_fake_home "$TMPDIR_3"
mkdir -p "$TMPDIR_3/repo-legacy/.github/workflows"
printf '%s\n' "$LEGACY_CONTENT" >"$TMPDIR_3/repo-legacy/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_3" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_3/repo-legacy\",\"slug\":\"owner/repo-legacy\"}]}"
OUT_3=$(HOME="$TMPDIR_3" bash "$HELPER" --json 2>/dev/null)
_assert_contains "JSON has slug" "$OUT_3" '"slug":"owner/repo-legacy"'
_assert_contains "JSON has classification" "$OUT_3" '"classification":"NEEDS-MIGRATION"'
_assert_contains "JSON has outcome" "$OUT_3" '"outcome":"PLANNED"'
_assert_contains "JSON has ref" "$OUT_3" '"ref":"@main"'
rm -rf "$TMPDIR_3"

# ─── Test 4: --ref override flows through ───────────────────────────────────
TMPDIR_4="$(mktemp -d)"
_setup_fake_home "$TMPDIR_4"
mkdir -p "$TMPDIR_4/repo-legacy/.github/workflows"
printf '%s\n' "$LEGACY_CONTENT" >"$TMPDIR_4/repo-legacy/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_4" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_4/repo-legacy\",\"slug\":\"owner/repo-legacy\"}]}"
OUT_4=$(HOME="$TMPDIR_4" bash "$HELPER" --ref @v3.9.0 2>&1)
_assert_contains "--ref @v3.9.0 reaches planned output" "$OUT_4" "@v3.9.0"
rm -rf "$TMPDIR_4"

# ─── Test 5: --repo filter narrows ──────────────────────────────────────────
TMPDIR_5="$(mktemp -d)"
_setup_fake_home "$TMPDIR_5"
mkdir -p "$TMPDIR_5/repo-a/.github/workflows" "$TMPDIR_5/repo-b/.github/workflows"
printf '%s\n' "$LEGACY_CONTENT" >"$TMPDIR_5/repo-a/.github/workflows/issue-sync.yml"
printf '%s\n' "$LEGACY_CONTENT" >"$TMPDIR_5/repo-b/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_5" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_5/repo-a\",\"slug\":\"owner/repo-a\"},{\"path\":\"$TMPDIR_5/repo-b\",\"slug\":\"owner/repo-b\"}]}"
OUT_5=$(HOME="$TMPDIR_5" bash "$HELPER" --repo owner/repo-a --json 2>/dev/null)
_assert_contains "--repo filter includes target" "$OUT_5" '"slug":"owner/repo-a"'
if ! grep -qF 'owner/repo-b' <<<"$OUT_5"; then
	printf '%sPASS%s --repo filter excludes other repos\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s --repo filter excludes other repos (repo-b leaked)\n' "$RED" "$NC"
	((_FAIL++))
fi
rm -rf "$TMPDIR_5"

# ─── Test 6: missing repos.json → exit 2 ────────────────────────────────────
TMPDIR_6="$(mktemp -d)"
_setup_fake_home "$TMPDIR_6"
# Deliberately omit repos.json.
rm -f "$TMPDIR_6/.config/aidevops/repos.json" 2>/dev/null
# Capture exit without masking via `|| true` — that swallows the exit code.
OUT_6=$(HOME="$TMPDIR_6" bash "$HELPER" 2>&1)
EXIT_6=$?
_assert_exit "missing repos.json → exit 2" 2 "$EXIT_6"
_assert_contains "missing repos.json → error message" "$OUT_6" "repos.json not found"
rm -rf "$TMPDIR_6"

# ─── Test 7: aidevops self never appears in sync output ─────────────────────
TMPDIR_7="$(mktemp -d)"
_setup_fake_home "$TMPDIR_7"
mkdir -p "$TMPDIR_7/aidevops-repo/.github/workflows"
# Use a literal SELF-CALLER form (uses: ./...).
SELF_CALLER='name: Issue Sync
on: { push: { branches: [main] } }
jobs:
  sync:
    uses: ./.github/workflows/issue-sync-reusable.yml
    secrets: inherit'
printf '%s\n' "$SELF_CALLER" >"$TMPDIR_7/aidevops-repo/.github/workflows/issue-sync.yml"
# Also add a legacy repo to ensure output is non-empty otherwise.
mkdir -p "$TMPDIR_7/legacy-repo/.github/workflows"
printf '%s\n' "$LEGACY_CONTENT" >"$TMPDIR_7/legacy-repo/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_7" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_7/aidevops-repo\",\"slug\":\"marcusquinn/aidevops\"},{\"path\":\"$TMPDIR_7/legacy-repo\",\"slug\":\"owner/legacy-repo\"}]}"
OUT_7=$(HOME="$TMPDIR_7" bash "$HELPER" --json 2>/dev/null)
if ! grep -qF 'marcusquinn/aidevops' <<<"$OUT_7"; then
	printf '%sPASS%s aidevops self never targeted by sync\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s aidevops self leaked into sync output\n' "$RED" "$NC"
	((_FAIL++))
fi
_assert_contains "legacy repo still surfaces" "$OUT_7" '"slug":"owner/legacy-repo"'
rm -rf "$TMPDIR_7"

# ─── Test 8: --help exits 0 and emits usage ─────────────────────────────────
OUT_8=$(bash "$HELPER" --help 2>&1)
EXIT_8=$?
_assert_exit "--help exits 0" 0 "$EXIT_8"
_assert_contains "--help shows Usage section" "$OUT_8" "Usage:"
_assert_contains "--help documents --apply" "$OUT_8" "--apply"

# ─── Test 9: unknown option → exit 2 ────────────────────────────────────────
OUT_9=$(bash "$HELPER" --bogus-flag 2>&1)
EXIT_9=$?
_assert_exit "unknown option → exit 2" 2 "$EXIT_9"
_assert_contains "unknown option error message" "$OUT_9" "unknown option"

# ─── Test 10: apply-mode rewrites branches: [main] → [develop] for develop-branch repos ───
# Strategy: create a local git repo with develop as default branch + a local bare
# remote so push succeeds. Run --apply; verify the committed workflow has
# `branches: [develop]` even though the canonical template ships `branches: [main]`.
# GitHub is mocked; pushes go only to the disposable local bare remote.
TMPDIR_10="$(mktemp -d)"
_setup_fake_home "$TMPDIR_10"
_setup_mock_gh "$TMPDIR_10"
# Local bare remote so `git push` succeeds.
BARE_10="$TMPDIR_10/bare.git"
git init --bare -q "$BARE_10" 2>/dev/null
git -C "$BARE_10" symbolic-ref HEAD refs/heads/develop 2>/dev/null
REPO_10="$TMPDIR_10/repo-develop"
mkdir -p "$REPO_10/.github/workflows"
git -C "$REPO_10" init -q 2>/dev/null
git -C "$REPO_10" config user.email test@example.com
git -C "$REPO_10" config user.name Test
# Disable commit signing — test repos don't need signed commits and
# the global gpg/ssh key may be passphrase-protected (causing commit failure).
git -C "$REPO_10" config commit.gpgsign false
git -C "$REPO_10" config tag.gpgsign false
# Set initial branch to develop before the first commit (works on all git versions).
git -C "$REPO_10" symbolic-ref HEAD refs/heads/develop 2>/dev/null
# Legacy workflow to trigger NEEDS-MIGRATION classification.
printf '%s\n' "$LEGACY_CONTENT" >"$REPO_10/.github/workflows/issue-sync.yml"
git -C "$REPO_10" add -A >/dev/null
git -C "$REPO_10" commit -q -m "initial"
git -C "$REPO_10" remote add origin "$BARE_10" 2>/dev/null
git -C "$REPO_10" push -q origin develop 2>/dev/null
# Set refs/remotes/origin/HEAD so _sync_preflight resolves develop as default.
git -C "$REPO_10" fetch -q origin 2>/dev/null
git -C "$REPO_10" remote set-head origin develop 2>/dev/null
_write_repos_json "$TMPDIR_10" "{\"initialized_repos\":[{\"path\":\"$REPO_10\",\"slug\":\"owner/repo-develop\"}]}"
SYNC_BRANCH_10="chore/workflow-sync-$(date +%Y%m%d)"
HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	bash "$HELPER" --apply 2>/dev/null
_assert_exit "develop-branch apply succeeds with mocked GitHub" 0 "$?"
# Verify the committed file on the feature branch has branches: [develop].
WF_BRANCHES_10=$(git -C "$REPO_10" show "${SYNC_BRANCH_10}:.github/workflows/issue-sync.yml" 2>/dev/null \
	| grep -E "^\s+branches:" | head -1 || true)
if [[ "$WF_BRANCHES_10" == *"[develop]"* ]]; then
	printf '%sPASS%s apply-mode writes branches: [develop] for develop-branch repo\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s apply-mode writes branches: [develop] for develop-branch repo\n' "$RED" "$NC"
	printf '       got: %s\n' "$WF_BRANCHES_10"
	((_FAIL++))
fi

# GH#38487: reuse yesterday's same-content PR before any new branch is pushed.
SYNC_SHA_10=$(git -C "$REPO_10" rev-parse "${SYNC_BRANCH_10}:.github/workflows/issue-sync.yml")
SYNC_PRS_10=$(jq -cn --arg branch "$SYNC_BRANCH_10" \
	'[{number:1,html_url:"https://github.com/owner/repo-develop/pull/1",base:{ref:"develop"},head:{ref:$branch,repo:{full_name:"Owner/Repo-Develop"}}}]')
SYNC_FILES_10=$(jq -cn --arg sha "$SYNC_SHA_10" \
	'[{filename:".github/workflows/issue-sync.yml",status:"modified",sha:$sha}]')
OUT_10_REUSE=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$SYNC_FILES_10" \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990102 2>&1)
_assert_exit "GH#38487 identical next-day sync succeeds" 0 "$?"
_assert_contains "GH#38487 identical next-day sync reuses existing URL" "$OUT_10_REUSE" "PR: https://github.com/owner/repo-develop/pull/1"
CREATE_COUNT_10=$(grep -c '^pr create ' "$TMPDIR_10/gh-calls.log")
_assert_exit "GH#38487 next-day sync leaves one PR creation" 1 "$CREATE_COUNT_10"
NEW_HEAD_10=$(git -C "$BARE_10" for-each-ref --format='%(refname)' refs/heads/chore/workflow-sync-20990102)
_assert_exit "GH#38487 identical next-day sync does not push a branch" 0 "${#NEW_HEAD_10}"

# An unavailable PR list must not result in another publication.
OUT_10_FAIL=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_LIST_FAIL=1 bash "$HELPER" --apply --branch chore/workflow-sync-20990103 2>&1)
_assert_exit "GH#38487 PR-list failure fails closed" 1 "$?"
_assert_contains "GH#38487 PR-list failure is actionable" "$OUT_10_FAIL" "unable to inspect open sync PRs"

# A different blob gets a replacement first, then the older PR is commented/closed.
SYNC_FILES_10=$(jq -cn '[{filename:".github/workflows/issue-sync.yml",status:"modified",sha:"0000000000000000000000000000000000000000"}]')
OUT_10_REPLACE=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$SYNC_FILES_10" GH_NEW_PR_NUMBER=2 \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990104 2>&1)
_assert_exit "GH#38487 changed-content replacement succeeds" 0 "$?"
_assert_contains "GH#38487 changed-content replacement reports new PR" "$OUT_10_REPLACE" "PR: https://github.com/owner/repo-develop/pull/2"
CALLS_10=$(cat "$TMPDIR_10/gh-calls.log")
_assert_contains "GH#38487 older PR closes after replacement" "$CALLS_10" "pr close 1 --repo owner/repo-develop"
COMMENTS_10=$(cat "$TMPDIR_10/gh-calls.log.comments" 2>/dev/null || true)
_assert_contains "GH#38487 supersession comment links replacement" "$COMMENTS_10" "Superseded by https://github.com/owner/repo-develop/pull/2"

# A PR for another publication base must neither be reused nor closed.
OTHER_BASE_10=$(printf '%s\n' "$SYNC_PRS_10" | jq '.[0].base.ref = "release"')
SYNC_FILES_10=$(jq -cn --arg sha "$SYNC_SHA_10" \
	'[{filename:".github/workflows/issue-sync.yml",status:"modified",sha:$sha}]')
: >"$TMPDIR_10/gh-calls.log"
OUT_10_BASE=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$OTHER_BASE_10" GH_SYNC_FILES_JSON="$SYNC_FILES_10" GH_NEW_PR_NUMBER=3 \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990105 2>&1)
_assert_exit "review: other-base publication succeeds" 0 "$?"
_assert_contains "review: other-base PR is not reused" "$OUT_10_BASE" "PR: https://github.com/owner/repo-develop/pull/3"
_assert_exit "review: other-base PR is not closed" 0 "$(grep -c '^pr close ' "$TMPDIR_10/gh-calls.log")"

# A rename also removes another workflow and is not workflow-only.
RENAME_FILES_10=$(printf '%s\n' "$SYNC_FILES_10" | jq '.[0] += {status:"renamed",previous_filename:".github/workflows/legacy.yml"}')
: >"$TMPDIR_10/gh-calls.log"
OUT_10_RENAME=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$RENAME_FILES_10" GH_NEW_PR_NUMBER=4 \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990106 2>&1)
_assert_exit "review: rename publication succeeds" 0 "$?"
_assert_contains "review: rename PR is not reused" "$OUT_10_RENAME" "PR: https://github.com/owner/repo-develop/pull/4"
_assert_exit "review: rename PR is not closed" 0 "$(grep -c '^pr close ' "$TMPDIR_10/gh-calls.log")"

# The checkout is now canonical on this exact branch. Failed supersession must
# remain FAILED, and a retry must still attempt to close the duplicate.
RETRY_PRS_10=$(printf '%s\n' "$SYNC_PRS_10" | jq '. + [.[0] | .number = 2 | .html_url = "https://github.com/owner/repo-develop/pull/2"]')
OUT_10_RETRY_FAIL=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$RETRY_PRS_10" GH_SYNC_FILES_JSON="$SYNC_FILES_10" GH_SYNC_CLOSE_FAIL=1 \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990106 2>&1)
_assert_exit "review: canonical exact-branch reconciliation failure propagates" 1 "$?"
_assert_contains "review: retry reports supersession failure" "$OUT_10_RETRY_FAIL" "unable to supersede older sync PRs"
OUT_10_RETRY=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$RETRY_PRS_10" GH_SYNC_FILES_JSON="$SYNC_FILES_10" \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990106 2>&1)
_assert_exit "review: canonical exact-branch retry reconciles" 0 "$?"
_assert_contains "review: canonical exact-branch retry reports canonical PR" "$OUT_10_RETRY" "PR: https://github.com/owner/repo-develop/pull/1"

# A selected replacement disappearing between inspections must not retire the
# remaining eligible PR or report the vanished replacement as applied.
REMAINING_PRS_10=$(printf '%s\n' "$RETRY_PRS_10" | jq '[.[1]]')
: >"$TMPDIR_10/gh-calls.log"
OUT_10_VANISHED=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$RETRY_PRS_10" GH_SYNC_REFRESH_PRS_JSON="$REMAINING_PRS_10" GH_SYNC_FILES_JSON="$SYNC_FILES_10" \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990108 2>&1)
_assert_exit "review: vanished replacement fails closed" 1 "$?"
_assert_contains "review: vanished replacement reports failure" "$OUT_10_VANISHED" "unable to supersede older sync PRs"
_assert_exit "review: vanished replacement retires no candidates" 0 "$(grep -cE '^pr (close|comment) ' "$TMPDIR_10/gh-calls.log")"

# Exact branch names may belong to a fork: ignore that result and publish the
# pushed same-repository branch instead of treating the fork as a replacement.
FORK_EXACT_10='[{"url":"https://github.com/owner/repo-develop/pull/99","headRepository":{"nameWithOwner":"fork/repo-develop"}}]'
STALE_FILES_10=$(printf '%s\n' "$SYNC_FILES_10" | jq '.[0].sha = "stale"')
: >"$TMPDIR_10/gh-calls.log"
OUT_10_FORK=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$STALE_FILES_10" GH_EXACT_PRS_JSON="$FORK_EXACT_10" GH_NEW_PR_NUMBER=5 \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990109 2>&1)
_assert_exit "review: exact-branch fork does not prevent publication" 0 "$?"
_assert_contains "review: exact-branch fork is not the applied replacement" "$OUT_10_FORK" "PR: https://github.com/owner/repo-develop/pull/5"
_assert_exit "review: exact-branch fork triggers same-repository PR creation" 1 "$(grep -c '^pr create ' "$TMPDIR_10/gh-calls.log")"
_assert_exit "GH#39696 interactive sync PR has no anchor line" 0 "$(grep -c '^Ref #' "$TMPDIR_10/gh-calls.log.body")"

# GH#39696: a headless (origin:worker) sync PR needs exactly one explicit issue
# identity. A failed anchor lookup publishes nothing; a found anchor is the
# body's only Ref line.
: >"$TMPDIR_10/gh-calls.log"
OUT_10_ANCHOR_FAIL=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	AIDEVOPS_SESSION_ORIGIN=worker GH_ANCHOR_LIST_FAIL=1 \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$STALE_FILES_10" GH_NEW_PR_NUMBER=6 \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990110 2>&1)
_assert_exit "GH#39696 unavailable anchor fails closed" 1 "$?"
_assert_contains "GH#39696 unavailable anchor is actionable" "$OUT_10_ANCHOR_FAIL" "routine anchor unavailable"
_assert_exit "GH#39696 unavailable anchor creates no PR" 0 "$(grep -c '^pr create ' "$TMPDIR_10/gh-calls.log")"
_assert_exit "GH#39696 unavailable anchor creates no anchor" 0 "$(grep -c '^issue create ' "$TMPDIR_10/gh-calls.log")"
_assert_exit "GH#39696 unavailable anchor pushes no branch" 0 \
	"$(git -C "$BARE_10" for-each-ref --format='%(refname)' refs/heads/chore/workflow-sync-20990110 | wc -l | tr -d ' ')"
ANCHOR_ISSUES_10='[{"number":42,"body":"<!-- aidevops:routine-anchor:sync-workflows -->"},{"number":7,"body":"other routine"}]'
OUT_10_ANCHOR=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	AIDEVOPS_SESSION_ORIGIN=worker GH_ANCHOR_ISSUES_JSON="$ANCHOR_ISSUES_10" \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$STALE_FILES_10" GH_NEW_PR_NUMBER=6 \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990110 2>&1)
_assert_exit "GH#39696 worker sync publishes with its anchor" 0 "$?"
_assert_contains "GH#39696 worker sync reports new PR" "$OUT_10_ANCHOR" "PR: https://github.com/owner/repo-develop/pull/6"
FIRST_BODY_LINE_10=$(head -n 1 "$TMPDIR_10/gh-calls.log.body")
_assert_exit "GH#39696 worker PR body leads with the anchor Ref" 'Ref #42' "$FIRST_BODY_LINE_10"
_assert_exit "GH#39696 worker PR body has one issue identity" 1 "$(grep -cE '^(Ref|For|Resolves) #' "$TMPDIR_10/gh-calls.log.body")"
_assert_exit "GH#39696 existing anchor is reused, not recreated" 0 "$(grep -c '^issue create ' "$TMPDIR_10/gh-calls.log")"

# GH#39830: a template rollout makes the deployed render differ from the
# template at the pinned ref. The gate would reject a marker PR, so the
# publisher keeps the anchor identity instead.
OLD_TEMPLATES_10="$TMPDIR_10/old-templates"
mkdir -p "$OLD_TEMPLATES_10"
printf '%s\n# older template\n' "$CANONICAL_CALLER_CONTENT" >"$OLD_TEMPLATES_10/issue-sync-caller.yml"
: >"$TMPDIR_10/gh-calls.log"
OUT_10_DRIFT=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	AIDEVOPS_SESSION_ORIGIN=worker GH_ANCHOR_ISSUES_JSON="$ANCHOR_ISSUES_10" GH_TEMPLATE_DIR="$OLD_TEMPLATES_10" \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$STALE_FILES_10" GH_NEW_PR_NUMBER=7 \
	bash "$HELPER" --apply --force-ref --ref 1111111111111111111111111111111111111111 --branch chore/workflow-sync-20990112 2>&1)
_assert_exit "GH#39830 template-drift sync still publishes" 0 "$?"
_assert_contains "GH#39830 template-drift sync explains the anchor fallback" "$OUT_10_DRIFT" "not gate-admissible as a routine marker PR"
FIRST_BODY_LINE_10=$(head -n 1 "$TMPDIR_10/gh-calls.log.body")
_assert_exit "GH#39830 template-drift PR keeps the anchor Ref" 'Ref #42' "$FIRST_BODY_LINE_10"
_assert_exit "GH#39830 template-drift PR carries no routine marker" 0 \
	"$(grep -c 'aidevops:routine-pr:sync-workflows' "$TMPDIR_10/gh-calls.log.body")"
_assert_exit "GH#39830 gate decision read the template at the pinned ref" 1 \
	"$(grep -c '^api repos/marcusquinn/aidevops/contents/.agents/templates/workflows/issue-sync-caller.yml?ref=1111111111111111111111111111111111111111' "$TMPDIR_10/gh-calls.log")"
: >"$TMPDIR_10/gh-calls.log"
OUT_10_UNREACHABLE=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	AIDEVOPS_SESSION_ORIGIN=worker GH_ANCHOR_ISSUES_JSON="$ANCHOR_ISSUES_10" GH_COMPARE_STATUS=diverged \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$STALE_FILES_10" GH_NEW_PR_NUMBER=9 \
	bash "$HELPER" --apply --force-ref --ref 1111111111111111111111111111111111111111 --branch chore/workflow-sync-20990113 2>&1)
_assert_exit "GH#39830 unreachable-pin sync still publishes" 0 "$?"
_assert_exit "GH#39830 unreachable-pin PR keeps the anchor Ref" 'Ref #42' "$(head -n 1 "$TMPDIR_10/gh-calls.log.body")"

# GH#39793: a 40-hex pin on the default sync branch is re-renderable by the merge
# gate, so the PR carries the routine marker instead of an anchor. GH#39830:
# the anchor is kept for runs that are not gate-admissible, never retired here.
: >"$TMPDIR_10/gh-calls.log"
OUT_10_MARKER=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	AIDEVOPS_SESSION_ORIGIN=worker GH_ANCHOR_ISSUES_JSON='[]' \
	GH_SYNC_PRS_JSON="$SYNC_PRS_10" GH_SYNC_FILES_JSON="$STALE_FILES_10" GH_NEW_PR_NUMBER=8 \
	bash "$HELPER" --apply --force-ref --ref 1111111111111111111111111111111111111111 --branch chore/workflow-sync-20990111 2>&1)
_assert_exit "GH#39793 pinned worker sync publishes with the routine marker" 0 "$?"
_assert_contains "GH#39793 marker sync reports new PR" "$OUT_10_MARKER" "PR: https://github.com/owner/repo-develop/pull/8"
FIRST_BODY_LINE_10=$(head -n 1 "$TMPDIR_10/gh-calls.log.body")
_assert_exit "GH#39793 PR body leads with the sync-workflows marker" '<!-- aidevops:routine-pr:sync-workflows -->' "$FIRST_BODY_LINE_10"
_assert_exit "GH#39793 marker PR body has no issue identity" 0 "$(grep -cE '^(Ref|For|Resolves) #' "$TMPDIR_10/gh-calls.log.body")"
_assert_exit "GH#39793 marker PR creates no anchor" 0 "$(grep -c '^issue create ' "$TMPDIR_10/gh-calls.log")"
_assert_exit "GH#39830 marker PR does not retire the anchor" 0 \
	"$(grep -cE '^issue (close|edit) |routine-anchor-retiring' "$TMPDIR_10/gh-calls.log")"

# GH#39830 review: a second same-branch publication to the open marker PR
# (new runner bytes) after the template at the pin stopped matching must swap
# the marker for the anchor Ref; promotion alone skips marker bodies.
MARKER_BODY_10=$(cat "$TMPDIR_10/gh-calls.log.body")
EXACT_PR_10='[{"url":"https://github.com/owner/repo-develop/pull/8","headRepository":{"nameWithOwner":"owner/repo-develop"}}]'
# The reused PR is the open replacement the supersession pass keeps.
REUSE_PRS_10=$(printf '%s\n' "$SYNC_PRS_10" | jq -c '. + [{number:8,html_url:"https://github.com/owner/repo-develop/pull/8",base:{ref:"develop"},head:{ref:"chore/workflow-sync-20990111",repo:{full_name:"owner/repo-develop"}}}]')
_write_repos_json "$TMPDIR_10" "{\"initialized_repos\":[{\"path\":\"$REPO_10\",\"slug\":\"owner/repo-develop\",\"runner\":\"ubuntu-24.04\"}]}"
: >"$TMPDIR_10/gh-calls.log"
rm -f "$TMPDIR_10/gh-calls.log.edit-body"
OUT_10_REUSE_DRIFT=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	AIDEVOPS_SESSION_ORIGIN=worker GH_ANCHOR_ISSUES_JSON="$ANCHOR_ISSUES_10" GH_TEMPLATE_DIR="$OLD_TEMPLATES_10" \
	GH_SYNC_PRS_JSON="$REUSE_PRS_10" GH_SYNC_FILES_JSON="$STALE_FILES_10" GH_EXACT_PRS_JSON="$EXACT_PR_10" \
	GH_PR_VIEW_BODY="$MARKER_BODY_10" GH_PR_VIEW_LABELS='["origin:worker"]' \
	bash "$HELPER" --apply --force-ref --ref 1111111111111111111111111111111111111111 --branch chore/workflow-sync-20990111 2>&1)
_assert_exit "GH#39830 reused marker PR publication succeeds" 0 "$?"
_assert_contains "GH#39830 reused marker PR is reported" "$OUT_10_REUSE_DRIFT" "PR: https://github.com/owner/repo-develop/pull/8"
_assert_exit "GH#39830 reused PR body is edited once" 1 "$(grep -c '^pr edit 8 ' "$TMPDIR_10/gh-calls.log")"
_assert_exit "GH#39830 reused PR body now leads with the anchor Ref" 'Ref #42' \
	"$(head -n 1 "$TMPDIR_10/gh-calls.log.edit-body" 2>/dev/null)"
_assert_exit "GH#39830 reused PR body drops the routine marker" 0 \
	"$(grep -c 'aidevops:routine-pr:sync-workflows' "$TMPDIR_10/gh-calls.log.edit-body" 2>/dev/null || true)"
_assert_exit "GH#39830 reused PR body keeps one issue identity" 1 \
	"$(grep -cE '^(Ref|For|Resolves) #' "$TMPDIR_10/gh-calls.log.edit-body" 2>/dev/null || true)"

# Different date suffixes share the installation-scoped lock; a held lock must
# prevent inspection/publication, and all preceding failure paths released it.
LOCK_KEY_10=$(printf '%s\n%s\n%s\n' owner/repo-develop .github/workflows/issue-sync.yml chore/workflow-sync- | git hash-object --stdin)
LOCK_DIR_10="$TMPDIR_10/.aidevops/.agent-workspace/locks/sync-workflows/$LOCK_KEY_10.lock"
mkdir "$LOCK_DIR_10"
_assert_exit "review: failure paths release publication lock" 0 "$?"
: >"$TMPDIR_10/gh-calls.log"
OUT_10_LOCK=$(HOME="$TMPDIR_10" PATH="$TMPDIR_10/bin:$PATH" GH_CALL_LOG="$TMPDIR_10/gh-calls.log" \
	bash "$HELPER" --apply --branch chore/workflow-sync-20990107 2>&1)
_assert_exit "review: concurrent publication fails closed" 1 "$?"
_assert_contains "review: lock contention is actionable" "$OUT_10_LOCK" "publication lock unavailable"
_assert_exit "review: contending publisher never inspects PRs" 0 "$(grep -c '^api repos/.*/pulls?' "$TMPDIR_10/gh-calls.log")"
rmdir "$LOCK_DIR_10"
rm -rf "$TMPDIR_10"

# ─── Test 11: GH#21897 — CURRENT/CALLER + repos.json runner field is actionable ───
# Regression: when a caller workflow is byte-identical to the canonical template
# but `repos.json` carries a fresh `runner` field, the helper used to report
# "no actionable repos" forever. Cause: `_normalize_wf_for_compare` strips
# `runner:` lines before byte-comparison so a runner-only change never raises
# DRIFTED/CALLER, and the actionable filter only let DRIFTED/CALLER and
# NEEDS-MIGRATION through. `_needs_runner_sync` now closes that gap by post-
# filtering CURRENT/CALLER rows where the on-disk runner differs from
# repos.json. This test pins the contract: a runner-add must surface as
# PLANNED with classification CURRENT/CALLER preserved.
TMPDIR_11="$(mktemp -d)"
_setup_fake_home "$TMPDIR_11"
mkdir -p \
	"$TMPDIR_11/repo-runneradd/.github/workflows" \
	"$TMPDIR_11/repo-runnerchange/.github/workflows" \
	"$TMPDIR_11/repo-runnerkeep/.github/workflows"
# Canonical caller — no runner: line.
printf '%s\n' "$CANONICAL_CALLER_CONTENT" >"$TMPDIR_11/repo-runneradd/.github/workflows/issue-sync.yml"
# Canonical callers with existing runner values exercise change and preservation.
RUNNER_CONTENT_11=$(printf '%s\n' "$CANONICAL_CALLER_CONTENT" \
	| sed -E 's|^(    with:)$|\1\n      runner: ubuntu-old|')
printf '%s\n' "$RUNNER_CONTENT_11" >"$TMPDIR_11/repo-runnerchange/.github/workflows/issue-sync.yml"
printf '%s\n' "$RUNNER_CONTENT_11" >"$TMPDIR_11/repo-runnerkeep/.github/workflows/issue-sync.yml"
# repos.json adds and changes overrides, but absence preserves the caller choice.
_write_repos_json "$TMPDIR_11" \
	"{\"initialized_repos\":[{\"path\":\"$TMPDIR_11/repo-runneradd\",\"slug\":\"owner/repo-runneradd\",\"runner\":\"ubuntu-latest-arm64\"},{\"path\":\"$TMPDIR_11/repo-runnerchange\",\"slug\":\"owner/repo-runnerchange\",\"runner\":\"ubuntu-new\"},{\"path\":\"$TMPDIR_11/repo-runnerkeep\",\"slug\":\"owner/repo-runnerkeep\"}]}"
OUT_11=$(HOME="$TMPDIR_11" bash "$HELPER" --json 2>/dev/null)
_assert_contains "GH#21897 → CURRENT/CALLER + repos.json runner is actionable" "$OUT_11" '"slug":"owner/repo-runneradd"'
_assert_contains "GH#21897 → planned outcome on runner add" "$OUT_11" '"outcome":"PLANNED"'
_assert_contains "GH#21897 → CURRENT/CALLER classification preserved" "$OUT_11" '"classification":"CURRENT/CALLER"'
_assert_contains "GH#27725 → runner-add dry-run describes runner update" "$OUT_11" '"slug":"owner/repo-runneradd","classification":"CURRENT/CALLER","outcome":"PLANNED","detail":"update runner → .github/workflows/issue-sync.yml'
_assert_contains "GH#27725 → runner-change dry-run describes runner update" "$OUT_11" '"slug":"owner/repo-runnerchange","classification":"CURRENT/CALLER","outcome":"PLANNED","detail":"update runner → .github/workflows/issue-sync.yml'
_assert_exit "GH#34873 → caller-only runner has no registry drift" 0 \
	"$(printf '%s\n' "$OUT_11" | jq -s '[.[] | select(.slug == "owner/repo-runnerkeep")] | length')"
rm -rf "$TMPDIR_11"

# ─── Test 12: GH#21897 — CURRENT/CALLER + matching runner already injected → no work ───
# Inverse of Test 11. When the file already carries the runner that repos.json
# specifies, `_needs_runner_sync` returns false (match) and the row is skipped,
# so the helper falls through to "no actionable repos". Pins that the runner-
# detector does not over-trigger and resync workflows pointlessly on every
# `--apply` after the first.
TMPDIR_12="$(mktemp -d)"
_setup_fake_home "$TMPDIR_12"
mkdir -p "$TMPDIR_12/repo-runnerok/.github/workflows"
# Canonical caller WITH runner already injected at the canonical position
# (mirrors what `_inject_runner_in_content` produces — first key inside
# the existing `    with:` block).
PRE_INJECTED_CONTENT=$(printf '%s\n' "$CANONICAL_CALLER_CONTENT" \
	| sed -E 's|^(    with:)$|\1\n      runner: ubuntu-latest-arm64|')
printf '%s\n' "$PRE_INJECTED_CONTENT" >"$TMPDIR_12/repo-runnerok/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_12" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_12/repo-runnerok\",\"slug\":\"owner/repo-runnerok\",\"runner\":\"ubuntu-latest-arm64\"}]}"
OUT_12=$(HOME="$TMPDIR_12" bash "$HELPER" 2>&1)
EXIT_12=$?
_assert_contains "GH#21897 → already-injected runner is no-op" "$OUT_12" "no actionable repos"
_assert_exit "GH#21897 → no-op exits 0" 0 "$EXIT_12"
rm -rf "$TMPDIR_12"

# ─── Test 12a: GH#27725 — review-bot dry-run names selected workflow ────────
TMPDIR_12_REVIEW="$(mktemp -d)" || exit 1
_setup_fake_home "$TMPDIR_12_REVIEW"
mkdir -p "$TMPDIR_12_REVIEW/repo-review/.github/workflows"
sed 's/cancel-in-progress: false/cancel-in-progress: true/' \
	"$SCRIPT_DIR/../../templates/workflows/review-bot-gate-caller.yml" \
	>"$TMPDIR_12_REVIEW/repo-review/.github/workflows/review-bot-gate.yml"
_write_repos_json "$TMPDIR_12_REVIEW" \
	"{\"initialized_repos\":[{\"path\":\"$TMPDIR_12_REVIEW/repo-review\",\"slug\":\"owner/repo-review\"}]}"
OUT_12_REVIEW=$(HOME="$TMPDIR_12_REVIEW" bash "$HELPER" \
	--repo owner/repo-review --workflow review-bot-gate --json 2>/dev/null)
_assert_contains "GH#27725 → review-bot drift classification preserved" \
	"$OUT_12_REVIEW" '"classification":"DRIFTED/CALLER"'
_assert_contains "GH#27725 → review-bot dry-run names selected workflow" \
	"$OUT_12_REVIEW" '"detail":"refresh → .github/workflows/review-bot-gate.yml'
rm -rf "$TMPDIR_12_REVIEW"

# ─── Test 12b: GH#27725 — maintainer-gate dry-run names selected workflow ──
TMPDIR_12_MAINTAINER="$(mktemp -d)" || exit 1
_setup_fake_home "$TMPDIR_12_MAINTAINER"
mkdir -p "$TMPDIR_12_MAINTAINER/repo-maintainer/.github/workflows"
sed 's/issues: write/issues: read/' \
	"$SCRIPT_DIR/../../templates/workflows/maintainer-gate-caller.yml" \
	>"$TMPDIR_12_MAINTAINER/repo-maintainer/.github/workflows/maintainer-gate.yml"
_write_repos_json "$TMPDIR_12_MAINTAINER" \
	"{\"initialized_repos\":[{\"path\":\"$TMPDIR_12_MAINTAINER/repo-maintainer\",\"slug\":\"owner/repo-maintainer\"}]}"
OUT_12_MAINTAINER=$(HOME="$TMPDIR_12_MAINTAINER" bash "$HELPER" \
	--repo owner/repo-maintainer --workflow maintainer-gate --json 2>/dev/null)
_assert_contains "GH#27725 → maintainer-gate drift classification preserved" \
	"$OUT_12_MAINTAINER" '"classification":"DRIFTED/CALLER"'
_assert_contains "GH#27725 → maintainer-gate dry-run names selected workflow" \
	"$OUT_12_MAINTAINER" '"detail":"refresh → .github/workflows/maintainer-gate.yml'
rm -rf "$TMPDIR_12_MAINTAINER"

# GH#34872: identify policy refresh separately from workflow-only drift.
TMPDIR_POLICY="$(mktemp -d)"
_setup_fake_home "$TMPDIR_POLICY"
for POLICY_CASE in legacy current; do
	mkdir -p "$TMPDIR_POLICY/$POLICY_CASE/.github/workflows"
	cp "$SCRIPT_DIR/../../templates/workflows/linked-issue-check-caller.yml" \
		"$TMPDIR_POLICY/$POLICY_CASE/.github/workflows/linked-issue-check.yml"
	printf '\n# workflow drift\n' >>"$TMPDIR_POLICY/$POLICY_CASE/.github/workflows/linked-issue-check.yml"
	cp "$SCRIPT_DIR/../../templates/issue-first-pr-contributing.md" \
		"$TMPDIR_POLICY/$POLICY_CASE/CONTRIBUTING.md"
done
# Remove only the scope declaration, matching the original managed rollout.
grep -v 'aidevops:issue-first-pr:scope=' \
	"$TMPDIR_POLICY/current/CONTRIBUTING.md" >"$TMPDIR_POLICY/legacy/CONTRIBUTING.md"
_write_repos_json "$TMPDIR_POLICY" \
	"{\"initialized_repos\":[{\"path\":\"$TMPDIR_POLICY/legacy\",\"slug\":\"owner/policy-legacy\"},{\"path\":\"$TMPDIR_POLICY/current\",\"slug\":\"owner/policy-current\"}]}"
OUT_POLICY=$(HOME="$TMPDIR_POLICY" bash "$HELPER" --workflow linked-issue-check --json 2>&1)
_assert_exit "GH#34872 policy dry run succeeds" 0 "$?"
DETAIL_LEGACY=$(printf '%s\n' "$OUT_POLICY" | jq -r 'select(.slug == "owner/policy-legacy") | .detail')
DETAIL_CURRENT=$(printf '%s\n' "$OUT_POLICY" | jq -r 'select(.slug == "owner/policy-current") | .detail')
_assert_contains "GH#34872 legacy block refresh is visible" "$DETAIL_LEGACY" \
	'CONTRIBUTING.md (managed block refresh)'
_assert_contains "GH#34872 current policy shows workflow-only drift" "$DETAIL_CURRENT" \
	'refresh → .github/workflows/linked-issue-check.yml at ref'
rm -rf "$TMPDIR_POLICY"

# ─── Test 13: GH#24520 — apply renders configured reusable repo/ref ─────────
TMPDIR_13="$(mktemp -d)"
_setup_fake_home "$TMPDIR_13"
_setup_mock_gh "$TMPDIR_13"
MIRROR_13="$TMPDIR_13/org-dotgithub"
mkdir -p "$MIRROR_13/.github/workflows"
git -C "$MIRROR_13" init -q 2>/dev/null
git -C "$MIRROR_13" config user.email test@example.com
git -C "$MIRROR_13" config user.name Test
git -C "$MIRROR_13" config commit.gpgsign false
git -C "$MIRROR_13" symbolic-ref HEAD refs/heads/main 2>/dev/null
cp "$REPO_ROOT/.github/workflows/issue-sync-reusable.yml" \
	"$MIRROR_13/.github/workflows/issue-sync-reusable.yml"
cp "$REPO_ROOT/.github/workflows/issue-sync-artifact-maintenance-reusable.yml" \
	"$MIRROR_13/.github/workflows/issue-sync-artifact-maintenance-reusable.yml"
git -C "$MIRROR_13" add -A >/dev/null
git -C "$MIRROR_13" commit -q -m "current mirror contract"
MIRROR_REF_13=$(git -C "$MIRROR_13" rev-parse HEAD)
BARE_13="$TMPDIR_13/bare.git"
git init --bare -q "$BARE_13" 2>/dev/null
REPO_13="$TMPDIR_13/repo-org-target"
mkdir -p "$REPO_13/.github/workflows"
git -C "$REPO_13" init -q 2>/dev/null
git -C "$REPO_13" config user.email test@example.com
git -C "$REPO_13" config user.name Test
git -C "$REPO_13" config commit.gpgsign false
git -C "$REPO_13" symbolic-ref HEAD refs/heads/main 2>/dev/null
printf '%s\n' "$LEGACY_CONTENT" >"$REPO_13/.github/workflows/issue-sync.yml"
git -C "$REPO_13" add -A >/dev/null
git -C "$REPO_13" commit -q -m "initial"
git -C "$REPO_13" remote add origin "$BARE_13" 2>/dev/null
git -C "$REPO_13" push -q origin main 2>/dev/null
git -C "$REPO_13" fetch -q origin 2>/dev/null
git -C "$REPO_13" remote set-head origin main 2>/dev/null
_write_repos_json "$TMPDIR_13" "{\"workflow_reusable_repo\":\"ORG/.github\",\"workflow_reusable_ref\":\"$MIRROR_REF_13\",\"initialized_repos\":[{\"path\":\"$REPO_13\",\"slug\":\"owner/repo-org-target\",\"runner\":\"ubuntu-latest-arm64\"},{\"path\":\"$MIRROR_13\",\"slug\":\"ORG/.github\"}]}"
SYNC_BRANCH_13="chore/workflow-sync-$(date +%Y%m%d)"
HOME="$TMPDIR_13" PATH="$TMPDIR_13/bin:$PATH" GH_CALL_LOG="$TMPDIR_13/gh-calls.log" \
	bash "$HELPER" --apply 2>/dev/null
_assert_exit "configured mirror apply succeeds with mocked GitHub" 0 "$?"
WF_USES_13=$(git -C "$REPO_13" show "${SYNC_BRANCH_13}:.github/workflows/issue-sync.yml" 2>/dev/null \
	| grep -E "^[[:space:]]+uses:" | head -n 1 || true)
WF_RUNNER_13=$(git -C "$REPO_13" show "${SYNC_BRANCH_13}:.github/workflows/issue-sync.yml" 2>/dev/null \
	| grep -E "^[[:space:]]+runner:" | head -n 1 || true)
WF_HELPER_REPO_13=$(git -C "$REPO_13" show "${SYNC_BRANCH_13}:.github/workflows/issue-sync.yml" 2>/dev/null \
	| grep -E "^[[:space:]]+aidevops_repository:" | head -n 1 || true)
WF_HELPER_REF_13=$(git -C "$REPO_13" show "${SYNC_BRANCH_13}:.github/workflows/issue-sync.yml" 2>/dev/null \
	| grep -E "^[[:space:]]+aidevops_ref:" | head -n 1 || true)
WF_HELPER_SECRET_13=$(git -C "$REPO_13" show "${SYNC_BRANCH_13}:.github/workflows/issue-sync.yml" 2>/dev/null \
	| grep -E "^[[:space:]]+AIDEVOPS_READ_TOKEN:" | head -n 1 || true)
SYNC_WORKTREE_13=$(git -C "$REPO_13" worktree list --porcelain | awk \
	-v branch="refs/heads/${SYNC_BRANCH_13}" \
	'/^worktree / { path = substr($0, 10) } /^branch / { if (substr($0, 8) == branch) { print path; exit } }')
CHECK_CLASS_13=$(HOME="$TMPDIR_13" AIDEVOPS_WORKFLOW_REPO_ROOT="$SYNC_WORKTREE_13" \
	bash "$CHECK_HELPER" --json --repo "owner/repo-org-target" --workflow issue-sync 2>/dev/null \
	| jq -r 'select(.slug == "owner/repo-org-target") | .classification' \
	| head -n 1)
if [[ "$WF_USES_13" == *"ORG/.github/.github/workflows/issue-sync-reusable.yml@${MIRROR_REF_13}"* ]]; then
	printf '%sPASS%s GH#24520 apply writes configured org reusable target\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#24520 apply writes configured org reusable target\n' "$RED" "$NC"
	printf '       got: %s\n' "$WF_USES_13"
	((_FAIL++))
fi
if [[ "$WF_RUNNER_13" == *"ubuntu-latest-arm64"* ]]; then
	printf '%sPASS%s GH#24520 runner injection survives configured org target\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#24520 runner injection survives configured org target\n' "$RED" "$NC"
	printf '       got: %s\n' "$WF_RUNNER_13"
	((_FAIL++))
fi
if [[ "$WF_HELPER_REPO_13" == *"ORG/.github"* && \
	"$WF_HELPER_REF_13" == *"${MIRROR_REF_13}"* && \
	"$WF_HELPER_SECRET_13" == *'secrets.AIDEVOPS_READ_TOKEN'* ]]; then
	printf '%sPASS%s GH#27727 helper provenance matches configured reusable target\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#27727 helper provenance matches configured reusable target\n' "$RED" "$NC"
	printf '       repo: %s ref: %s\n' "$WF_HELPER_REPO_13" "$WF_HELPER_REF_13"
	((_FAIL++))
fi
if [[ "$CHECK_CLASS_13" == "CURRENT/CALLER" ]]; then
	printf '%sPASS%s GH#25222 sync-generated org caller checks clean\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#25222 sync-generated org caller checks clean\n' "$RED" "$NC"
	printf '       got: %s\n' "$CHECK_CLASS_13"
	((_FAIL++))
fi
rm -rf "$TMPDIR_13"

# ─── Test 14: GH#27726 — stale local, canonical remote → successful no-op ──
TMPDIR_14="$(mktemp -d)"
_setup_fake_home "$TMPDIR_14"
_setup_mock_gh "$TMPDIR_14"
BARE_14="$TMPDIR_14/bare.git"
REPO_14="$TMPDIR_14/repo-stale-current"
git init --bare -q "$BARE_14"
mkdir -p "$REPO_14/.github/workflows"
git -C "$REPO_14" init -q
git -C "$REPO_14" config user.email test@example.com
git -C "$REPO_14" config user.name Test
git -C "$REPO_14" config commit.gpgsign false
git -C "$REPO_14" checkout -q -b main
printf '%s\n# stale local drift\n' "$CANONICAL_CALLER_CONTENT" >"$REPO_14/.github/workflows/issue-sync.yml"
git -C "$REPO_14" add -A
git -C "$REPO_14" commit -q -m "stale workflow"
STALE_SHA_14=$(git -C "$REPO_14" rev-parse HEAD)
git -C "$REPO_14" remote add origin "$BARE_14"
git -C "$REPO_14" push -q -u origin main
git --git-dir="$BARE_14" symbolic-ref HEAD refs/heads/main
printf '%s\n' "$CANONICAL_CALLER_CONTENT" >"$REPO_14/.github/workflows/issue-sync.yml"
git -C "$REPO_14" add -A
git -C "$REPO_14" commit -q -m "canonical remote workflow"
git -C "$REPO_14" push -q origin main
git -C "$REPO_14" reset -q --hard "$STALE_SHA_14"
git -C "$REPO_14" remote set-head origin main
_write_repos_json "$TMPDIR_14" \
	"{\"initialized_repos\":[{\"path\":\"$REPO_14\",\"slug\":\"owner/repo-stale-current\"}]}"
OUT_14=$(HOME="$TMPDIR_14" PATH="$TMPDIR_14/bin:$PATH" GH_CALL_LOG="$TMPDIR_14/gh-calls.log" \
	bash "$HELPER" --apply --branch chore/test-stale-current 2>&1)
EXIT_14=$?
# Reconciliation may inspect open PRs, but an empty list must not publish or close.
if [[ "$OUT_14" == *"refreshed checkout is CURRENT/CALLER; no changes"* ]] &&
	! grep -qE '^pr (create|close|comment) ' "$TMPDIR_14/gh-calls.log" &&
	! git --git-dir="$BARE_14" show-ref --verify --quiet refs/heads/chore/test-stale-current; then
	printf '%sPASS%s GH#27726 stale local + canonical remote → no push or PR\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#27726 stale local + canonical remote → no push or PR\n' "$RED" "$NC"
	printf '       output: %s\n' "$OUT_14"
	((_FAIL++))
fi
_assert_exit "GH#27726 refreshed-current no-op exits 0" 0 "$EXIT_14"
rm -rf "$TMPDIR_14"

# ─── Test 15: GH#27726 — stale local, drifted remote → apply refreshed state ─
TMPDIR_15="$(mktemp -d)"
_setup_fake_home "$TMPDIR_15"
_setup_mock_gh "$TMPDIR_15"
BARE_15="$TMPDIR_15/bare.git"
REPO_15="$TMPDIR_15/repo-stale-drifted"
git init --bare -q "$BARE_15"
mkdir -p "$REPO_15/.github/workflows"
git -C "$REPO_15" init -q
git -C "$REPO_15" config user.email test@example.com
git -C "$REPO_15" config user.name Test
git -C "$REPO_15" config commit.gpgsign false
git -C "$REPO_15" checkout -q -b main
printf '%s\n# old local drift\n' "$CANONICAL_CALLER_CONTENT" >"$REPO_15/.github/workflows/issue-sync.yml"
git -C "$REPO_15" add -A
git -C "$REPO_15" commit -q -m "old drift"
STALE_SHA_15=$(git -C "$REPO_15" rev-parse HEAD)
git -C "$REPO_15" remote add origin "$BARE_15"
git -C "$REPO_15" push -q -u origin main
git --git-dir="$BARE_15" symbolic-ref HEAD refs/heads/main
printf '%s\n# newer remote drift\n' "$CANONICAL_CALLER_CONTENT" >"$REPO_15/.github/workflows/issue-sync.yml"
git -C "$REPO_15" add -A
git -C "$REPO_15" commit -q -m "newer remote drift"
git -C "$REPO_15" push -q origin main
git -C "$REPO_15" reset -q --hard "$STALE_SHA_15"
git -C "$REPO_15" remote set-head origin main
_write_repos_json "$TMPDIR_15" \
	"{\"initialized_repos\":[{\"path\":\"$REPO_15\",\"slug\":\"owner/repo-stale-drifted\"}]}"
OUT_15=$(HOME="$TMPDIR_15" PATH="$TMPDIR_15/bin:$PATH" GH_CALL_LOG="$TMPDIR_15/gh-calls.log" \
	bash "$HELPER" --apply --branch chore/test-stale-drifted 2>&1)
EXIT_15=$?
APPLIED_15=$(git --git-dir="$BARE_15" show \
	"refs/heads/chore/test-stale-drifted:.github/workflows/issue-sync.yml" 2>/dev/null || true)
if [[ "$OUT_15" == *"APPLIED"* ]] &&
	grep -qF "pr create" "$TMPDIR_15/gh-calls.log" &&
	[[ "$APPLIED_15" == "$CANONICAL_CALLER_CONTENT" ]]; then
	printf '%sPASS%s GH#27726 stale local + drifted remote → refreshed drift applied\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#27726 stale local + drifted remote → refreshed drift applied\n' "$RED" "$NC"
	printf '       output: %s\n' "$OUT_15"
	((_FAIL++))
fi
_assert_exit "GH#27726 refreshed-drift apply exits 0" 0 "$EXIT_15"
rm -rf "$TMPDIR_15"

# ─── Test 16: GH#27727 — stale/unregistered mirror fails closed ─────────────
TMPDIR_16="$(mktemp -d)"
_setup_fake_home "$TMPDIR_16"
mkdir -p "$TMPDIR_16/repo-stale-mirror/.github/workflows"
printf '%s\n' "$LEGACY_CONTENT" >"$TMPDIR_16/repo-stale-mirror/.github/workflows/issue-sync.yml"
mkdir -p "$TMPDIR_16/org-dotgithub/.github/workflows"
git -C "$TMPDIR_16/org-dotgithub" init -q 2>/dev/null
git -C "$TMPDIR_16/org-dotgithub" config user.email test@example.com
git -C "$TMPDIR_16/org-dotgithub" config user.name Test
git -C "$TMPDIR_16/org-dotgithub" config commit.gpgsign false
git -C "$TMPDIR_16/org-dotgithub" symbolic-ref HEAD refs/heads/main 2>/dev/null
printf '%s\n' 'name: stale reusable without provenance inputs' > \
	"$TMPDIR_16/org-dotgithub/.github/workflows/issue-sync-reusable.yml"
git -C "$TMPDIR_16/org-dotgithub" add -A >/dev/null
git -C "$TMPDIR_16/org-dotgithub" commit -q -m "stale mirror contract"
_write_repos_json "$TMPDIR_16" "{\"workflow_reusable_repo\":\"ORG/.github\",\"initialized_repos\":[{\"path\":\"$TMPDIR_16/repo-stale-mirror\",\"slug\":\"owner/repo-stale-mirror\"},{\"path\":\"$TMPDIR_16/org-dotgithub\",\"slug\":\"ORG/.github\"}]}"
OUT_16=$(HOME="$TMPDIR_16" bash "$HELPER" --repo owner/repo-stale-mirror --workflow issue-sync 2>&1)
EXIT_16=$?
_assert_contains "GH#27727 stale mirror reports compatibility blocker" "$OUT_16" \
	"configured mirror must be registered and updated at @main before caller sync"
_assert_exit "GH#27727 stale mirror exits non-zero" 1 "$EXIT_16"
rm -rf "$TMPDIR_16"

# ─── Test 17: GH#27980 — caller-owned linked worktree protects canonical ────
TMPDIR_17="$(mktemp -d)"
_setup_fake_home "$TMPDIR_17"
_setup_mock_gh "$TMPDIR_17"
REAL_GIT_17="${AIDEVOPS_TEST_GIT_BIN:-${TEST_NATIVE_GIT}}"
cat >"$TMPDIR_17/bin/git" <<'EOF'
#!/usr/bin/env bash
for _arg in "$@"; do
	if [[ "$_arg" == --path-format=* ]]; then
		printf 'unsupported git option: %s\n' "$_arg" >&2
		exit 129
	fi
done
exec "${REAL_GIT:?}" "$@"
EOF
chmod +x "$TMPDIR_17/bin/git"
BARE_17="$TMPDIR_17/bare.git"
REPO_17="$TMPDIR_17/repos/canonical"
LINKED_17="$TMPDIR_17/worktrees/caller-owned"
git init --bare -q "$BARE_17"
mkdir -p "$REPO_17/.github/workflows" "$(dirname "$LINKED_17")"
git -C "$REPO_17" init -q
git -C "$REPO_17" config user.email test@example.com
git -C "$REPO_17" config user.name Test
git -C "$REPO_17" config commit.gpgsign false
git -C "$REPO_17" checkout -q -b main
printf '%s\n' "$LEGACY_CONTENT" >"$REPO_17/.github/workflows/issue-sync.yml"
git -C "$REPO_17" add -A
git -C "$REPO_17" commit -q -m "legacy workflow"
git -C "$REPO_17" remote add origin "$BARE_17"
git -C "$REPO_17" push -q -u origin main
git --git-dir="$BARE_17" symbolic-ref HEAD refs/heads/main
git -C "$REPO_17" remote set-head origin main
git -C "$REPO_17" worktree add -q -b caller-owned "$LINKED_17" main
printf 'preserve canonical dirt\n' >"$REPO_17/unrelated.txt"
CANONICAL_STATUS_17=$(git -C "$REPO_17" status --porcelain)
_write_repos_json "$TMPDIR_17" \
	"{\"initialized_repos\":[{\"path\":\"$REPO_17\",\"slug\":\"owner/repo-caller-owned\"}]}"
SYNC_BRANCH_17="chore/test-caller-owned"
OUT_17=$(cd "$LINKED_17" && \
	HOME="$TMPDIR_17" PATH="$TMPDIR_17/bin:$PATH" REAL_GIT="$REAL_GIT_17" \
	AIDEVOPS_TEST_GIT_BIN="$TMPDIR_17/bin/git" \
	GH_CALL_LOG="$TMPDIR_17/gh-calls.log" \
	AIDEVOPS_WORKTREE_BASE_DIR="$TMPDIR_17/framework-worktrees" \
	bash "$HELPER" --apply --repo owner/repo-caller-owned --workflow issue-sync \
		--branch "$SYNC_BRANCH_17" 2>&1)
EXIT_17=$?
APPLIED_17=$(git --git-dir="$BARE_17" show \
	"refs/heads/${SYNC_BRANCH_17}:.github/workflows/issue-sync.yml" 2>/dev/null || true)
CANONICAL_STATUS_AFTER_17=$(git -C "$REPO_17" status --porcelain)
if [[ "$OUT_17" == *"APPLIED"* ]] &&
	[[ "$APPLIED_17" == "$CANONICAL_CALLER_CONTENT" ]] &&
	[[ "$(git -C "$REPO_17" symbolic-ref --short HEAD)" == "main" ]] &&
	[[ "$CANONICAL_STATUS_AFTER_17" == "$CANONICAL_STATUS_17" ]] &&
	[[ -f "$REPO_17/unrelated.txt" ]]; then
	printf '%sPASS%s GH#27980 linked-worktree apply preserves dirty canonical checkout\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#27980 linked-worktree apply preserves dirty canonical checkout\n' "$RED" "$NC"
	printf '       output: %s\n' "$OUT_17"
	((_FAIL++))
fi
_assert_exit "GH#27980 linked-worktree apply exits 0" 0 "$EXIT_17"
rm -rf "$TMPDIR_17"

# ─── Test 18: GH#28011 — HOME fallback is nounset-safe and never root-based ─
# shellcheck disable=SC2016 # These are intentional literal source-code assertions.
if grep -qF '${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME:+$HOME/Git/_worktrees}}' "${HELPER%/*}/sync-workflows-git.sh" &&
	grep -qF '[[ -n "$_base_dir" ]] || return 1' "${HELPER%/*}/sync-workflows-git.sh"; then
	printf '%sPASS%s GH#28011 unset HOME cannot select a root-level worktree base\n' "$GREEN" "$NC"
	((_PASS++))
else
	printf '%sFAIL%s GH#28011 HOME fallback is not nounset-safe\n' "$RED" "$NC"
	((_FAIL++))
fi

# ─── Test 19: GH#34095 — --force-ref bumps a lagging pin on a CURRENT caller ─
# check-workflows classifies callers modulo @ref, so a tag-pinned caller is
# CURRENT/CALLER. Without --force-ref the pin is preserved (no work); with it,
# a differing pin becomes a planned bump, and an already-matching pin is a no-op.
TMPDIR_19="$(mktemp -d)"
_setup_fake_home "$TMPDIR_19"
mkdir -p "$TMPDIR_19/repo-pinned/.github/workflows"
PINNED_CONTENT_19=$(printf '%s\n' "$CANONICAL_CALLER_CONTENT" | sed -E \
	-e 's|(uses:[[:space:]]*marcusquinn/aidevops/\.github/workflows/[^@[:space:]]+)@main|\1@v3.0.0|' \
	-e 's|^(      aidevops_ref:).*$|\1 v3.0.0|')
printf '%s\n' "$PINNED_CONTENT_19" >"$TMPDIR_19/repo-pinned/.github/workflows/issue-sync.yml"
_write_repos_json "$TMPDIR_19" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_19/repo-pinned\",\"slug\":\"owner/repo-pinned\"}]}"
OUT_19_CHECK=$(HOME="$TMPDIR_19" bash "$CHECK_HELPER" --json --workflow issue-sync 2>/dev/null)
_assert_contains "GH#34095 → pinned caller stays CURRENT/CALLER" "$OUT_19_CHECK" '"classification":"CURRENT/CALLER"'
_assert_contains "GH#34095 → check-workflows reports pin lag" "$OUT_19_CHECK" 'pinned @v3.0.0; installed v'
OUT_19_KEEP=$(HOME="$TMPDIR_19" bash "$HELPER" --workflow issue-sync --ref @v3.38.35 2>&1)
_assert_contains "GH#34095 → pin preserved without --force-ref" "$OUT_19_KEEP" "no actionable repos"
OUT_19_BUMP=$(HOME="$TMPDIR_19" bash "$HELPER" --workflow issue-sync --force-ref --ref @v3.38.35 --json 2>/dev/null)
_assert_contains "GH#34095 → --force-ref plans a pin bump" "$OUT_19_BUMP" \
	'"slug":"owner/repo-pinned","classification":"CURRENT/CALLER","outcome":"PLANNED","detail":"bump ref @v3.0.0 → .github/workflows/issue-sync.yml at ref @v3.38.35'
OUT_19_SAME=$(HOME="$TMPDIR_19" bash "$HELPER" --workflow issue-sync --force-ref --ref @v3.0.0 2>&1)
_assert_contains "GH#34095 → --force-ref with matching pin is a no-op" "$OUT_19_SAME" "no actionable repos"
# A runner-only sync without --force-ref must keep the existing tag pin.
_write_repos_json "$TMPDIR_19" "{\"initialized_repos\":[{\"path\":\"$TMPDIR_19/repo-pinned\",\"slug\":\"owner/repo-pinned\",\"runner\":\"ubuntu-new\"}]}"
OUT_19_RUNNER=$(HOME="$TMPDIR_19" bash "$HELPER" --workflow issue-sync --json 2>/dev/null)
_assert_contains "GH#34095 → runner-only sync preserves the tag pin" "$OUT_19_RUNNER" \
	'"outcome":"PLANNED","detail":"update runner → .github/workflows/issue-sync.yml at ref @v3.0.0'
rm -rf "$TMPDIR_19"

# ─── Test 20: GH#34873 — apply preserves caller runners unless overridden ───
# Force a real rewrite with unrelated permissions drift, then inspect the pushed
# workflow in a local bare remote. Cover both a template with an existing with:
# block (issue-sync) and one without it (linked-issue-check).
_test_runner_preservation() {
	local _workflow_name="$1"
	local _caller_runner="$2"
	local _registry_runner="$3"
	local _expected_runner="$4"
	local _tmpdir _repo _bare _template _caller _registry_field _applied _expected
	_tmpdir=$(mktemp -d) || return 1
	_setup_fake_home "$_tmpdir"
	_setup_mock_gh "$_tmpdir"
	_repo="$_tmpdir/repo"
	_bare="$_tmpdir/bare.git"
	_template=$(cat "$SCRIPT_DIR/../../templates/workflows/${_workflow_name}-caller.yml")
	_caller=$(printf '%s\n' "$_template" | sed 's/issues: write/issues: read/')
	if [[ -n "$_caller_runner" ]]; then
		_caller=$(printf '%s\n' "$_caller" | sed -E \
			"s|^(    uses:.*)$|\1\n    with:\n      runner: ${_caller_runner}|")
		# issue-sync already has a with: block: inject there instead.
		if [[ "$_template" == *'    with:'* ]]; then
			_caller=$(printf '%s\n' "$_template" | sed -E \
				-e 's/issues: write/issues: read/' \
				-e "s|^(    with:)$|\1\n      runner: ${_caller_runner}|")
		fi
	fi
	mkdir -p "$_repo/.github/workflows"
	git init --bare -q "$_bare"
	git -C "$_repo" init -q
	git -C "$_repo" config user.email test@example.com
	git -C "$_repo" config user.name Test
	git -C "$_repo" checkout -q -b main
	printf '%s\n' "$_caller" >"$_repo/.github/workflows/${_workflow_name}.yml"
	git -C "$_repo" add -A
	git -C "$_repo" commit -q -m "caller with unrelated drift"
	git -C "$_repo" remote add origin "$_bare"
	git -C "$_repo" push -q -u origin main
	git --git-dir="$_bare" symbolic-ref HEAD refs/heads/main
	git -C "$_repo" remote set-head origin main
	_registry_field=""
	[[ -n "$_registry_runner" ]] && _registry_field=",\"runner\":\"$_registry_runner\""
	_write_repos_json "$_tmpdir" \
		"{\"initialized_repos\":[{\"path\":\"$_repo\",\"slug\":\"owner/repo\"${_registry_field}}]}"
	# As in Test 10, PR creation may fail in this offline fixture after the
	# workflow commit is pushed. Assert the actual pushed artifact, not gh output.
	HOME="$_tmpdir" PATH="$_tmpdir/bin:$PATH" \
		GH_CALL_LOG="$_tmpdir/gh-calls.log" \
		AIDEVOPS_WORKTREE_BASE_DIR="$_tmpdir/worktrees" \
		bash "$HELPER" --apply --repo owner/repo --workflow "$_workflow_name" \
		--branch chore/test-runner-preservation >/dev/null 2>&1 || true
	_applied=$(git --git-dir="$_bare" show \
		"refs/heads/chore/test-runner-preservation:.github/workflows/${_workflow_name}.yml" 2>/dev/null)
	_expected="$_template"
	if [[ -n "$_expected_runner" ]]; then
		if [[ "$_template" == *'    with:'* ]]; then
			_expected=$(printf '%s\n' "$_template" | sed -E \
				"s|^(    with:)$|\1\n      runner: ${_expected_runner}|")
		else
			_expected=$(printf '%s\n' "$_template" | sed -E \
				"s|^(    uses:.*)$|\1\n    with:\n      runner: ${_expected_runner}|")
		fi
	fi
	_assert_exit "GH#34873 ${_workflow_name} caller=${_caller_runner:-none} registry=${_registry_runner:-none} pushed caller matches expected template" \
		"$_expected" "$_applied"
	rm -rf "$_tmpdir"
	return 0
}
for RUNNER_WORKFLOW in issue-sync linked-issue-check; do
	_test_runner_preservation "$RUNNER_WORKFLOW" 1cpu-2gb "" 1cpu-2gb
	_test_runner_preservation "$RUNNER_WORKFLOW" 1cpu-2gb ubuntu-new ubuntu-new
	_test_runner_preservation "$RUNNER_WORKFLOW" "" "" ""
done

# ─── Summary ────────────────────────────────────────────────────────────────
printf '\n'
if [[ "$_FAIL" -eq 0 ]]; then
	printf '%sAll %d test(s) passed%s\n' "$GREEN" "$_PASS" "$NC"
	exit 0
else
	printf '%s%d of %d test(s) failed%s\n' "$RED" "$_FAIL" "$((_PASS + _FAIL))" "$NC"
	exit 1
fi
