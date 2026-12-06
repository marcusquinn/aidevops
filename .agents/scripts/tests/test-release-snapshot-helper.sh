#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
set -euo pipefail

# Include the interpreter's system-tool directory on non-FHS hosts (NixOS).
PATH="${BASH%/*}:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../release-snapshot-helper.sh
source "$SCRIPT_DIR/release-snapshot-helper.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
# Cases below reuse commits with differing association modes; the cache has its own case at the end.
export RELEASE_SNAPSHOT_CACHE=0
git init -q "$TEST_ROOT/repo"
cd "$TEST_ROOT/repo"
git config user.name Test
git config user.email test@example.invalid
git commit -q --allow-empty -m baseline
BASE=$(git rev-parse HEAD)
git commit -q --allow-empty -m first
FIRST=$(git rev-parse HEAD)
git commit -q --allow-empty -m second
SNAPSHOT=$(git rev-parse HEAD)
git commit -q --allow-empty -m later
LATER=$(git rev-parse HEAD)

gh() {
	local commit="${4:-}"
	local number=0
	if [[ "$1" == pr ]]; then
		case "$3" in
		1) commit="$FIRST" ;;
		2) commit="$SNAPSHOT" ;;
		3) commit="$LATER" ;;
		*) return 1 ;;
		esac
		jq -cn --arg sha "$commit" '{state:"MERGED",mergedAt:"2026-09-07T00:00:00Z",baseRefName:"main",headRefOid:$sha,mergeCommit:{oid:$sha}}'
		return $?
	fi
	case "$2" in
	repos/test/repo/git/ref/tags/v1.0.0)
		jq -cn --arg sha "$(git rev-parse refs/tags/v1.0.0)" '{object:{type:"tag",sha:$sha}}'
		return $?
		;;
	repos/test/repo/git/tags/*)
		jq -cn --arg sha "$BASE" '{tag:"v1.0.0",object:{type:"commit",sha:$sha},verification:{verified:true}}'
		return $?
		;;
	esac
	commit="${commit#repos/test/repo/commits/}"
	commit="${commit%%/*}"
	case "$commit" in
	"$FIRST") number=1 ;;
	"$SNAPSHOT") number=2 ;;
	"$LATER") number=3 ;;
	*) return 1 ;;
	esac
	[[ "${API_FAILURE:-false}" == false ]] || return 1
	case "${ASSOCIATION_MODE:-exact}" in
	rebase)
		number=2
		commit="$SNAPSHOT"
		;;
	future)
		number=3
		commit="$LATER"
		;;
	empty)
		printf '[[]]\n'
		return 0
		;;
	esac
	jq -cn --arg sha "$commit" --argjson number "$number" --arg branch "${PR_BRANCH:-main}" '
		[[{number:$number,state:"closed",merged_at:"2026-09-07T00:00:00Z",
		merge_commit_sha:$sha,base:{ref:$branch,repo:{full_name:"test/repo"}}}]]'
	return $?
}

actual=$(release_snapshot_sources test/repo main "$BASE" "$SNAPSHOT")
expected=$(jq -cn --arg first "$FIRST" --arg second "$SNAPSHOT" '[{pr:1,merge:$first},{pr:2,merge:$second}]')
[[ "$actual" == "$expected" ]]
printf 'PASS: frozen snapshot includes all earlier PRs, excludes concurrent later merge\n'
rebased=$(ASSOCIATION_MODE=rebase release_snapshot_sources test/repo main "$BASE" "$SNAPSHOT")
[[ "$rebased" == "$(jq -cn --arg sha "$SNAPSHOT" '[{pr:2,merge:$sha}]')" ]]
for invalid in future empty; do
	if ASSOCIATION_MODE="$invalid" release_snapshot_sources test/repo main "$BASE" "$SNAPSHOT" 2>/dev/null; then
		printf 'FAIL: invalid association %s accepted\n' "$invalid" >&2
		exit 1
	fi
done
printf 'PASS: rebase-merged PRs deduplicate while incomplete or future associations fail closed\n'
if API_FAILURE=true release_snapshot_sources test/repo main "$BASE" "$SNAPSHOT"; then
	printf 'FAIL: API uncertainty accepted\n' >&2
	exit 1
fi
if PR_BRANCH=other release_snapshot_sources test/repo main "$BASE" "$SNAPSHOT" 2>/dev/null; then
	printf 'FAIL: foreign base accepted\n' >&2
	exit 1
fi
if release_snapshot_sources test/repo main "$LATER" "$SNAPSHOT" 2>/dev/null; then
	printf 'FAIL: non-ancestor base accepted\n' >&2
	exit 1
fi
printf 'PASS: API uncertainty, foreign base and rewritten ancestry rejected\n'

# GH#38932: GitHub returned no association for a merged squash commit. Its
# subject's PR hint resolves it only when that PR records this exact merge
# commit; a direct push reusing the hint stays rejected. HEAD does not move.
_gh_base=$(declare -f gh)
HINT_TREE=$(git rev-parse "${BASE}^{tree}")
HINTED=$(git commit-tree "$HINT_TREE" -p "$BASE" -m 'fix: hinted squash merge (#7)')
FORGED=$(git commit-tree "$HINT_TREE" -p "$HINTED" -m 'chore: direct push claiming (#7)')
gh() {
	if [[ "$1" == pr ]]; then
		[[ "$3" == 7 ]] || return 1
		jq -cn --arg sha "$HINTED" '{state:"MERGED",mergedAt:"2026-11-18T00:00:00Z",baseRefName:"main",mergeCommit:{oid:$sha}}'
		return $?
	fi
	printf '[[]]\n'
	return 0
}
hinted=$(release_snapshot_sources test/repo main "$BASE" "$HINTED")
[[ "$hinted" == "$(jq -cn --arg sha "$HINTED" '[{pr:7,merge:$sha}]')" ]]
if release_snapshot_sources test/repo main "$HINTED" "$FORGED" 2>/dev/null; then
	printf 'FAIL: forged subject PR hint on a direct push accepted\n' >&2
	exit 1
fi
if release_snapshot_sources test/repo main "$BASE" "$FORGED" 2>/dev/null; then
	printf 'FAIL: range containing a forged subject PR hint accepted\n' >&2
	exit 1
fi
printf 'PASS: missing association resolves only through a verified subject PR hint\n'

# Full-loop squash subjects carry only a GH#<issue> task prefix. The issue's
# closing PR is a candidate verified exactly like a (#N) hint; a direct push
# reusing the prefix and an unreadable reference both fail closed.
ISSUE_HINTED=$(git commit-tree "$HINT_TREE" -p "$BASE" -m 'GH#40: fix: issue-hinted squash merge')
ISSUE_FORGED=$(git commit-tree "$HINT_TREE" -p "$ISSUE_HINTED" -m 'GH#40: chore: direct push claiming the issue')
gh() {
	if [[ "$1" == pr ]]; then
		[[ "$3" == 9 ]] || return 1
		jq -cn --arg sha "$ISSUE_HINTED" '{state:"MERGED",mergedAt:"2026-11-25T00:00:00Z",baseRefName:"main",mergeCommit:{oid:$sha}}'
		return $?
	fi
	if [[ "$1 $2" == "api graphql" ]]; then
		[[ "${GRAPHQL_FAILURE:-false}" == false && "$*" == *"number=40"* ]] || return 1
		# PR 77 belongs to another repository; its local read would fail, so
		# accepting the record proves cross-repository closers are skipped.
		jq -cn --argjson more "${CLOSERS_TRUNCATED:-false}" '{data:{repository:{issueOrPullRequest:{__typename:"Issue",
			closedByPullRequestsReferences:{pageInfo:{hasNextPage:$more},
				nodes:[{number:77,repository:{nameWithOwner:"other/repo"}},
					{number:9,repository:{nameWithOwner:"Test/Repo"}}]}}}}}'
		return $?
	fi
	printf '[[]]\n'
	return 0
}
issue_hinted=$(release_snapshot_sources test/repo main "$BASE" "$ISSUE_HINTED")
[[ "$issue_hinted" == "$(jq -cn --arg sha "$ISSUE_HINTED" '[{pr:9,merge:$sha}]')" ]]
if CLOSERS_TRUNCATED=true release_snapshot_sources test/repo main "$BASE" "$ISSUE_HINTED" 2>/dev/null; then
	printf 'FAIL: truncated closing-PR list accepted\n' >&2
	exit 1
fi
if release_snapshot_sources test/repo main "$ISSUE_HINTED" "$ISSUE_FORGED" 2>/dev/null; then
	printf 'FAIL: forged GH# task prefix on a direct push accepted\n' >&2
	exit 1
fi
if GRAPHQL_FAILURE=true release_snapshot_sources test/repo main "$BASE" "$ISSUE_HINTED" 2>/dev/null; then
	printf 'FAIL: unreadable GH# task reference accepted\n' >&2
	exit 1
fi
eval "$_gh_base"
printf 'PASS: missing association resolves through a verified same-repo GH# closing PR; truncated lists fail closed\n'

# Transient reads retry (bounded); auth failures do not. Count gh calls via file.
export RELEASE_SNAPSHOT_RETRY_UNIT=0
_gh_real=$(declare -f gh)
READ_COUNT="$TEST_ROOT/gh-count"
gh() {
	local count=0
	if [[ "${4:-}" == repos/test/repo/commits/*/pulls* ]]; then
		[[ ! -f "$READ_COUNT" ]] || read -r count <"$READ_COUNT"
		count=$((count + 1))
		printf '%s\n' "$count" >"$READ_COUNT"
		case "${READ_FAULT:-}" in
		once) [[ "$count" != 1 ]] || { printf 'unexpected end of JSON input\n' >&2; return 1; } ;;
		always) printf 'unexpected end of JSON input\n' >&2; return 1 ;;
		auth) printf 'gh: Forbidden (HTTP 403)\n' >&2; return 1 ;;
		network-once) [[ "$count" != 1 ]] || { printf '{partial'; printf '%s\n' "$NETWORK_ERROR" >&2; return 1; } ;;
		network-always) printf '{partial'; printf '%s\n' "$NETWORK_ERROR" >&2; return 1 ;;
		missing-native) printf '[aidevops] gh shim: native gh not found\nsecond line must not escape\n' >&2; return 127 ;;
		defer-once) [[ "$count" != 1 ]] || { printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s\n' "$(($(date +%s) + 2))" >&2; return 75; } ;;
		defer-far) printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s\n' "$(($(date +%s) + 3000))" >&2; return 75 ;;
		defer-always) printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s\n' "$(date +%s)" >&2; return 75 ;;
		defer-sent) printf '[gh-transport] error_kind=github-api-read-deferred attempted=true retry_at=%s\n' "$(date +%s)" >&2; return 75 ;;
		esac
	fi
	_gh_orig "$@"
	return $?
}
eval "${_gh_real/#gh/_gh_orig}"
assert_reads() {
	local fault="$1"
	local want_count="$2"
	local want_status="$3"
	local status=0
	local count=0
	local output_file="$TEST_ROOT/read-output"
	rm -f "$READ_COUNT"
	READ_FAULT="$fault" release_snapshot_sources test/repo main "$BASE" "$FIRST" >"$output_file" 2>"$TEST_ROOT/read-err" || status=$?
	read -r count <"$READ_COUNT"
	[[ "$count" == "$want_count" && "$status" == "$want_status" ]] || {
		printf 'FAIL: fault=%s count=%s status=%s\n' "$fault" "$count" "$status" >&2
		exit 1
	}
	if [[ "$fault" == network-always && -s "$output_file" ]]; then
		printf 'FAIL: fault=%s emitted stdout\n' "$fault" >&2
		exit 1
	fi
	return 0
}
assert_reads once 2 0
# Default budget (GH#35434): GitHub's empty-body 500s need more than 3 tries.
assert_reads always 8 1
grep -Fq "pull requests for commit ${FIRST} in test/repo: JSON decode error after 8 attempts" "$TEST_ROOT/read-err"
RELEASE_SNAPSHOT_MAX_ATTEMPTS=3 assert_reads always 3 1
grep -Fq "JSON decode error after 3 attempts" "$TEST_ROOT/read-err"
RELEASE_SNAPSHOT_MAX_ATTEMPTS=bogus assert_reads always 8 1
RELEASE_SNAPSHOT_MAX_ATTEMPTS=99 assert_reads always 8 1
assert_reads auth 1 1
grep -Fq 'not retryable): gh: Forbidden (HTTP 403)' "$TEST_ROOT/read-err"
for NETWORK_ERROR in \
	'error connecting to api.github.com' \
	'dial tcp: lookup api.github.com: no such host' \
	'dial tcp: i/o timeout' \
	'read tcp: connection reset by peer' \
	'net/http: TLS handshake timeout' \
	'Get "https://api.github.com": EOF' \
	'unexpected EOF' \
	'context deadline exceeded (Client.Timeout exceeded while awaiting headers)' \
	'dial tcp: connect: connection refused' \
	'dial tcp: connect: network is unreachable' \
	'lookup api.github.com: temporary failure in name resolution'; do
	assert_reads network-once 2 0
	grep -Fq 'network transport error; retrying' "$TEST_ROOT/read-err"
done
RELEASE_SNAPSHOT_MAX_ATTEMPTS=3 assert_reads network-always 3 1
grep -Fq 'network transport error after 3 attempts' "$TEST_ROOT/read-err"
for NETWORK_ERROR in 'gh: Unauthorized (HTTP 401)' 'gh: Not Found (HTTP 404)' \
	'gh: Forbidden (HTTP 403): connection reset by peer' \
	'tls: failed to verify certificate: x509: certificate has expired' \
	'unknown failure'; do
	assert_reads network-always 1 1
	grep -Fq 'not retryable' "$TEST_ROOT/read-err"
done
assert_reads missing-native 1 1
grep -Fq 'exit 127, attempt 1; not retryable): [aidevops] gh shim: native gh not found' "$TEST_ROOT/read-err"
[[ "$(wc -l <"$TEST_ROOT/read-err")" -eq 1 ]]

# Local-admission deferral (GH#41543): near retry_at is waited out; far or
# capped fails with a distinct diagnostic; attempted=true is never retried.
RELEASE_SNAPSHOT_DEFER_JITTER=0 assert_reads defer-once 2 0
grep -Fq 'local admission deferral; retrying' "$TEST_ROOT/read-err"
assert_reads defer-far 1 1
grep -Fq 'GitHub read deferred' "$TEST_ROOT/read-err"
if grep -Fq 'not retryable' "$TEST_ROOT/read-err"; then exit 1; fi
RELEASE_SNAPSHOT_DEFER_JITTER=0 assert_reads defer-always 4 1
grep -Fq 'deferral cap 3 reached' "$TEST_ROOT/read-err"
assert_reads defer-sent 1 1
grep -Fq 'not retryable' "$TEST_ROOT/read-err"
printf 'PASS: local admission deferrals are waited out within bound; far/capped fail as deferred\n'

# The shared formatter must strip controls, redact sensitive context and bound
# even a long first line; no subsequent stderr line is forwarded.
fixture_token="gh"'p_fixture123'
# Construct synthetic sensitive-looking values, never real local identifiers.
printf -v fixture_path '/%s/%s/bin/gh' home fixture-user
summary=$(_release_gh_read_diagnostic $'\e[31mgh: failure\e[0m\r\t '"$fixture_token $fixture_path"$' https://example.invalid/?secret=value\nsecond line')
[[ "$summary" == 'gh: failure   [redacted-token] [redacted-path] [redacted-url]' ]]
[[ "$(_release_gh_read_diagnostic 'gh: Authorization: Bearer fixture-value')" == 'gh: [redacted-credential]' ]]
[[ "$(_release_gh_read_diagnostic '')" == 'no stderr diagnostic' ]]
printf -v long_line '%0300d' 0
summary=$(_release_gh_read_diagnostic "$long_line")
[[ "${#summary}" -eq 240 && "$summary" == *... ]]
printf 'PASS: exit 127 exposes only a sanitized, bounded first stderr line without retrying\n'
unset -f gh
eval "${_gh_real}"
printf 'PASS: transient reads retry within the configured budget; auth failures fail immediately\n'

# Exercise the actual resolver at a detached snapshot while remote main has
# already advanced, including the explicit complete-manifest integrity gate.
export BASE FIRST SNAPSHOT LATER
export -f gh
git tag -a v1.0.0 "$BASE" -m baseline
git update-ref refs/remotes/origin/main "$LATER"
git checkout -q --detach "$SNAPSHOT"
resolver="$SCRIPT_DIR/release-provenance-helper.sh"
resolved=$(bash "$resolver" resolve-source --snapshot --source-pr 1 --repo test/repo)
jq -e --arg sha "$SNAPSHOT" --arg base "$BASE" --argjson sources "$expected" '
	.mode == "snapshot" and .source_pr == 2 and .source_merge == $sha
	and .snapshot_base == $base and .expected_sources == $sources' <<<"$resolved" >/dev/null
refs_before=$(git show-ref)
if bash "$resolver" resolve-source --snapshot --source-pr 1 --repo test/repo --expected-sources 1 >"$TEST_ROOT/mismatch-out" 2>"$TEST_ROOT/mismatch-err"; then
	printf 'FAIL: incomplete expected manifest accepted\n' >&2
	exit 1
fi
[[ ! -s "$TEST_ROOT/mismatch-out" && "$(git show-ref)" == "$refs_before" ]]
for diagnostic in 'expected PRs: [1]' 'observed PRs: [1,2]' 'missing PRs: []' 'unexpected PRs: [2]'; do
	grep -Fq "$diagnostic" "$TEST_ROOT/mismatch-err"
done
# Direct comparison also covers missing PRs and same-PR/different-SHA failures.
(
	# shellcheck source=../release-provenance-helper.sh
	source "$resolver" help >/dev/null
	if _release_provenance_assert_expected_sources '[{"pr":1,"merge":"aaa"},{"pr":3,"merge":"ccc"}]' '[{"pr":1,"merge":"bbb"},{"pr":2,"merge":"ddd"}]' >"$TEST_ROOT/assert-out" 2>"$TEST_ROOT/assert-err"; then
		exit 1
	fi
	[[ ! -s "$TEST_ROOT/assert-out" ]]
	grep -Fq 'missing PRs: [3]' "$TEST_ROOT/assert-err"
	grep -Fq 'unexpected PRs: [2]' "$TEST_ROOT/assert-err"
	grep -Fq '"pr":1,"expected_merge":"aaa","observed_merge":"bbb"' "$TEST_ROOT/assert-err"
	_release_provenance_assert_expected_sources '[{"pr":2,"merge":"bbb"},{"pr":1,"merge":"aaa"}]' '[{"pr":1,"merge":"aaa"},{"pr":2,"merge":"bbb"}]'
)
printf 'PASS: mismatch diagnostics identify missing, unexpected and changed-merge sources without writing refs\n'

# Exercise the actual release command in the fixture, not a publication mock.
# Repo-root marker files let the helper bind the isolated fixture repository.
mkdir -p .agents/scripts
printf '# fixture\n' >aidevops.sh
printf '# fixture\n' >.agents/scripts/version-manager.sh
worktrees_before=$(git worktree list --porcelain)
status_before=$(git status --porcelain)
preview=$(AIDEVOPS_FULL_LOOP_REPO=test/repo AIDEVOPS_RELEASE_EXPECTED_SOURCES='' \
	AIDEVOPS_RELEASE_SNAPSHOT_SHA="$SNAPSHOT" \
	bash "$SCRIPT_DIR/full-loop-release-helper.sh" sources 1)
jq -e --arg sha "$LATER" '.source_merge == $sha and .source_pr == 3 and ([.expected_sources[].pr] == [1,2,3])' <<<"$preview" >/dev/null
[[ "$(git rev-parse HEAD)" == "$SNAPSHOT" && "$(git show-ref)" == "$refs_before" ]]
[[ "$(git worktree list --porcelain)" == "$worktrees_before" && "$(git status --porcelain)" == "$status_before" ]]
if API_FAILURE=true AIDEVOPS_FULL_LOOP_REPO=test/repo AIDEVOPS_RELEASE_EXPECTED_SOURCES='' \
	bash "$SCRIPT_DIR/full-loop-release-helper.sh" sources 1 >/dev/null 2>&1; then
	printf 'FAIL: preview accepted unverified sources\n' >&2
	exit 1
fi
printf 'PASS: release sources previews remote snapshot, ignores stale publisher pins and leaves refs/worktrees unchanged\n'
bash "$resolver" resolve-source --snapshot --source-pr 1 --repo test/repo --expected-sources 2,1 >/dev/null
if bash "$resolver" resolve-source --snapshot --source-pr 3 --repo test/repo 2>/dev/null; then
	printf 'FAIL: later PR entered frozen snapshot\n' >&2
	exit 1
fi
git update-ref refs/remotes/origin/main "$BASE"
if bash "$resolver" resolve-source --snapshot --source-pr 1 --repo test/repo 2>/dev/null; then
	printf 'FAIL: rewritten main accepted\n' >&2
	exit 1
fi
printf 'PASS: real snapshot resolver pins range, verifies complete manifest and rejects rewritten main\n'

# Cache: a second run makes no per-commit reads; ancestry is still re-checked.
_gh_before_cache=$(declare -f gh)
CACHE_COUNT="$TEST_ROOT/cache-count"
: >"$CACHE_COUNT"
gh() {
	printf 'x\n' >>"$CACHE_COUNT"
	local sha=""
	local c=""
	local n=1
	if [[ "$1" == pr ]]; then
		case "$3" in 1) sha="$FIRST" ;; 2) sha="$SNAPSHOT" ;; *) return 1 ;; esac
		jq -cn --arg sha "$sha" '{state:"MERGED",mergedAt:"2026-09-07T00:00:00Z",baseRefName:"main",mergeCommit:{oid:$sha}}'
		return $?
	fi
	c="${4#repos/test/repo/commits/}"
	c="${c%%/*}"
	[[ "$c" != "$SNAPSHOT" ]] || n=2
	jq -cn --arg sha "$c" --argjson number "$n" '[[{number:$number,state:"closed",merged_at:"2026-09-07T00:00:00Z",merge_commit_sha:$sha,base:{ref:"main",repo:{full_name:"test/repo"}}}]]'
	return $?
}
export RELEASE_SNAPSHOT_CACHE=1 RELEASE_SNAPSHOT_CACHE_DIR="$TEST_ROOT/snapshot-cache"
cold=$(release_snapshot_sources test/repo main "$BASE" "$SNAPSHOT")
[[ "$(wc -l <"$CACHE_COUNT")" -eq 4 ]]
: >"$CACHE_COUNT"
warm=$(release_snapshot_sources test/repo main "$BASE" "$SNAPSHOT")
[[ "$warm" == "$cold" && ! -s "$CACHE_COUNT" ]]
# A cached record is still checked against local ancestry: a merge SHA that is
# not an ancestor of the snapshot is rejected without any GitHub read.
cache_file=$(_release_snapshot_cache_file test/repo main)
printf '%s 1 %s\n' "$FIRST" "$LATER" >"$cache_file"
: >"$CACHE_COUNT"
if release_snapshot_sources test/repo main "$BASE" "$FIRST" 2>/dev/null; then
	printf 'FAIL: cached run bypassed ancestry checks\n' >&2
	exit 1
fi
[[ ! -s "$CACHE_COUNT" ]]
printf '%s 1 %s\n' "$FIRST" "$FIRST" >"$cache_file"
[[ "$(release_snapshot_sources test/repo main "$BASE" "$FIRST")" == "$(jq -cn --arg sha "$FIRST" '[{pr:1,merge:$sha}]')" ]]
[[ ! -s "$CACHE_COUNT" ]]
# Branches that differ only in punctuation never share a cache file.
[[ "$(_release_snapshot_cache_file test/repo release/x)" != "$(_release_snapshot_cache_file test/repo release_x)" ]]
export RELEASE_SNAPSHOT_CACHE=0
eval "$_gh_before_cache"
printf 'PASS: verified associations are cached; second run makes no GitHub reads\n'

# Verify the actual signed-tag publication path after main gains a distinct
# tree. Only the fixture's generated key and bare remote are used.
git init -q --bare "$TEST_ROOT/remote.git"
git remote add origin "$TEST_ROOT/remote.git"
ssh-keygen -q -t ed25519 -N '' -f "$TEST_ROOT/signing-key"
printf 'test@example.invalid %s\n' "$(cat "$TEST_ROOT/signing-key.pub")" >"$TEST_ROOT/allowed-signers"
git config gpg.format ssh
git config user.signingkey "$TEST_ROOT/signing-key"
git config gpg.ssh.allowedSignersFile "$TEST_ROOT/allowed-signers"
printf '1.0.1\n' >VERSION
git add VERSION
git commit -q -m 'chore(release): bump version to 1.0.1'
RELEASE=$(git rev-parse HEAD)
git tag -s v1.0.1 -m "Release snapshot

Aidevops-Version: 1.0.1
Aidevops-Source-PR: 2
Aidevops-Source-Merge: $SNAPSHOT
Aidevops-Snapshot-Base: $BASE
Aidevops-Aggregated-Source: 1@$FIRST
Aidevops-Aggregated-Source: 2@$SNAPSHOT"
git checkout -q --detach "$LATER"
printf 'later main content\n' >later.txt
git add later.txt
git commit -q -m 'later content'
git merge -q --no-ff --no-edit "$RELEASE"
git push -q origin HEAD:refs/heads/main
git checkout -q --detach "$RELEASE"
bash "$resolver" verify-local-source --tag v1.0.1 --repo test/repo >/dev/null
REPO_ROOT="$TEST_ROOT/repo"
# shellcheck source=../version-manager-git.sh
source "$SCRIPT_DIR/version-manager-git.sh"
AIDEVOPS_VERSION_MANAGER_REPO_SLUG=test/repo push_changes 1.0.1
[[ "$_VERSION_MANAGER_PROTECTED_RELEASE_RESULT" == tag-pushed ]]
[[ "$(git --git-dir="$TEST_ROOT/remote.git" rev-parse 'refs/tags/v1.0.1^{commit}')" == "$RELEASE" ]]
[[ "$(git rev-parse 'origin/main^{tree}')" != "$(git rev-parse 'v1.0.1^{tree}')" ]]
printf 'PASS: signed immutable snapshot publishes after concurrent main tree changes\n'

tag_authorization=$(bash "$resolver" resolve-tag-authorization --tag v1.0.1 --source-pr 2 --repo test/repo)
jq -e '.mode == "snapshot" and (.expected_sources | length) == 2' <<<"$tag_authorization" >/dev/null
if bash "$resolver" resolve-tag-authorization --tag v1.0.1 --source-pr 2 --repo test/repo --expected-sources 2 2>/dev/null; then
	printf 'FAIL: snapshot tag accepted a truncated explicit source set\n' >&2
	exit 1
fi
# shellcheck source=../full-loop-release-reconcile.sh
source "$SCRIPT_DIR/full-loop-release-reconcile.sh"
_FULL_LOOP_SHA40_REGEX='^[0-9a-f]{40}$'
reconstructed=$(_full_loop_release_source_json_from_tag v1.0.1)
jq -e '.mode == "snapshot" and .source_pr == 2 and (.aggregated_sources | length) == 2' <<<"$reconstructed" >/dev/null
printf 'PASS: reconciliation reconstructs the full snapshot and explicit assertions cannot truncate it\n'

# Snapshot and manifest are bound by the publisher's CAS ownership, not by
# the continued absence of ordinary merges.
# shellcheck source=../release-lane-helper.sh
source "$SCRIPT_DIR/release-lane-helper.sh"
lane=$(jq -cn '{active:true,source_pr:1,phase:"reserved",tag:null,terminal_receipt:null,operation_token:"fixture",expected_sources:"1"}')
_AIDEVOPS_RELEASE_LANE_TOKEN=fixture
release_lane_read() {
	_AIDEVOPS_RELEASE_LANE_JSON="$lane"
	return 0
}
_release_lane_write() {
	lane="$2"
	return 0
}
release_lane_pin_snapshot test/repo 1 "$SNAPSHOT" "$BASE" v1.0.0 "$(git rev-parse refs/tags/v1.0.0)"
release_lane_bind_snapshot test/repo 1 "$resolved"
release_lane_bind_snapshot test/repo 1 "$resolved"
if release_lane_pin_snapshot test/repo 1 "$LATER" "$BASE" v1.0.0 "$(git rev-parse refs/tags/v1.0.0)"; then
	printf 'FAIL: retry replaced immutable snapshot\n' >&2
	exit 1
fi
_AIDEVOPS_RELEASE_LANE_TOKEN=stale-fixture
if release_lane_bind_snapshot test/repo 1 "$resolved"; then
	printf 'FAIL: stale publisher changed snapshot manifest\n' >&2
	exit 1
fi
printf 'PASS: lane pin and manifest are idempotent and reject drift or stale owners\n'

expected_recovery_sources="1@${FIRST},2@${SNAPSHOT},3@${LATER}"
tag_object=$(git rev-parse refs/tags/v1.0.0)
lane=$(jq -cn --arg expected "$expected_recovery_sources" --arg failed "$SNAPSHOT" \
	--arg base "$BASE" --arg object "$tag_object" '
	{schema_version:1,active:true,source_pr:1,phase:"reserved",tag:null,terminal_receipt:null,
	 operation_token:"test-token",expected_sources:$expected,snapshot_sha:$failed,
	 snapshot_base:$base,snapshot_base_tag:"v1.0.0",snapshot_base_object:$object,
	 prepublication_recovery:{failed_source_pr:2,failed_source_merge:$failed,
	  current_expected_sources:$expected}}')
printf -v _AIDEVOPS_RELEASE_LANE_TOKEN %s "test-token"
release_lane_repin_recovered_snapshot test/repo 1 "$expected_recovery_sources" "$LATER" "$BASE"
jq -e --arg snapshot "$LATER" '
	.snapshot_sha == $snapshot and .snapshot_manifest_bound == true
' <<<"$lane" >/dev/null
release_lane_repin_recovered_snapshot test/repo 1 "$expected_recovery_sources" "$LATER" "$BASE"
for mismatch in expected base snapshot; do
	case "$mismatch" in
	expected)
		if release_lane_repin_recovered_snapshot test/repo 1 "1@${FIRST}" "$LATER" "$BASE"; then exit 1; fi
		;;
	base)
		if release_lane_repin_recovered_snapshot test/repo 1 "$expected_recovery_sources" "$LATER" "$FIRST"; then exit 1; fi
		;;
	snapshot)
		if release_lane_repin_recovered_snapshot test/repo 1 "$expected_recovery_sources" "$FIRST" "$BASE"; then exit 1; fi
		;;
	esac
done
printf -v _AIDEVOPS_RELEASE_LANE_TOKEN %s "stale-token"
if release_lane_repin_recovered_snapshot test/repo 1 "$expected_recovery_sources" "$LATER" "$BASE"; then
	exit 1
fi
printf 'PASS: recovered snapshot repin is idempotent and rejects manifest, base, snapshot, or owner drift\n'
