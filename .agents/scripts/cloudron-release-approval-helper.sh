#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Exact-head, signed authorization for managed Cloudron catalog releases.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=cloudron-package-release-lib.sh
source "${SCRIPT_DIR}/cloudron-package-release-lib.sh"
# shellcheck source=review-thread-gate-lib.sh
source "${SCRIPT_DIR}/review-thread-gate-lib.sh"
# shellcheck source=full-loop-helper-risk.sh
source "${SCRIPT_DIR}/full-loop-helper-risk.sh"
if ! declare -F pulse_rest_core_priority_snapshot >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/pulse-rate-limit-circuit-breaker.sh" ]]; then
	# shellcheck source=./pulse-rate-limit-circuit-breaker.sh
	source "${SCRIPT_DIR}/pulse-rate-limit-circuit-breaker.sh" || true
fi
if ! declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/shared-gh-budget-policy.sh" ]]; then
	# shellcheck source=./shared-gh-budget-policy.sh
	source "${SCRIPT_DIR}/shared-gh-budget-policy.sh" || true
fi
REPOS_FILE="${AIDEVOPS_REPOS_FILE:-${HOME}/.config/aidevops/repos.json}"
RELEASE_SHA_PATTERN='^[a-f0-9]{40}$'
RELEASE_APPROVAL_LABEL='release-approval-required'
RELEASE_WORKER_ORIGIN_LABEL='origin:worker'
RELEASE_HELD_PR_LIMIT=100
# GH#37697: one signed standing policy per package repo authorizes routine
# upstream bumps (cloudron_routine_bump.py) without a per-release signature.
RELEASE_POLICY_LABEL='release-standing-policy'
RELEASE_POLICY_MARKER='<!-- aidevops:cloudron-release-policy v1 -->'
RELEASE_POLICY_KIND='cloudron-standing-upstream-release'
RELEASE_POLICY_MAX_FILES=20
RELEASE_SIGNED_AUTHORITY='signed approval'
RELEASE_TRUSTED_AUTHOR='^(OWNER|MEMBER)$'
RELEASE_RESOLVED_AUTHORITY=''

release_error() {
	local message="$1"
	printf 'ERROR: %s\n' "$message" >&2
	return 1
}

release_authority() {
	local repo="$1" permission=""
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || release_error 'Repository must be in owner/repo format.' || return 1
	jq -e --arg repo "$repo" '.initialized_repos[] | select(.slug == $repo and .app_type == "cloudron-package" and .maintenance != false)' "$REPOS_FILE" >/dev/null || release_error "Repository ${repo} is not registered as a maintained cloudron-package." || return 1
	permission=$(gh api "repos/${repo}" --jq '.permissions | .admin == true or .maintain == true') || release_error "Unable to verify admin/maintain permission for ${repo}." || return 1
	#aidevops:trust-boundary — registration alone never grants release authority.
	[[ "$permission" == true ]] || release_error "Admin or maintain permission is required for ${repo}." || return 1
	return 0
}

release_contents() {
	local repo="$1" path="$2" sha="$3"
	gh api "repos/${repo}/contents/${path}?ref=${sha}" --jq '.content | @base64d' || return 1
	return 0
}

# GH#39742: every check run and status on the PR head. `gh pr checks` keeps only
# the newest run per name/workflow/event, so it can hide a pass behind a later
# cancellation, or a failure behind a cancelled re-run.
# GH#42895: also query StatusContext description, isRequired and creator so
# verified non-required qltysh[bot] usage/out-of-minutes statuses do not wedge
# releases while required checks, real findings and spoofed statuses still block.
# shellcheck disable=SC2016 # GraphQL variables, not shell expansion.
RELEASE_CHECKS_QUERY='query($owner:String!,$name:String!,$pr:Int!,$endCursor:String){repository(owner:$owner,name:$name){pullRequest(number:$pr){commits(last:1){nodes{commit{oid statusCheckRollup{contexts(first:100,after:$endCursor){pageInfo{hasNextPage endCursor} nodes{__typename ... on CheckRun{name status conclusion startedAt detailsUrl checkSuite{workflowRun{event workflow{name}}}} ... on StatusContext{context state description targetUrl createdAt isRequired(pullRequestNumber:$pr) creator{__typename login}}}}}}}}}}}'
# Each name/workflow/event key takes its newest non-cancelled verdict (a run not
# yet started counts as newest). A key with only cancellations, such as a
# review-event re-run, is dropped only when a same-named key passed; otherwise
# it refuses. Output keeps the {name,bucket,link} shape of `gh pr checks`.
#aidevops:trust-boundary — only verified qltysh Bot non-required commit statuses
# with never-terminal "qlty usage" or exact out-of-minutes/credits descriptions
# become skipping; required checks, real findings and other creators fail closed.
# shellcheck disable=SC2016 # jq program, not shell expansion.
RELEASE_CHECKS_JQ='def is_qlty_bot:
		((.creator.__typename // "") == "Bot")
		and ((.creator.login // "") as $login | $login | ascii_downcase | test("^qltysh(\\[bot\\])?$"));
	def is_qlty_nonblocking_status($state):
		.__typename == "StatusContext"
		and (.isRequired // false) == false
		and is_qlty_bot
		and (
			(((.context // "") | ascii_downcase) == "qlty usage" and $state == "PENDING")
			or (((.context // "") | ascii_downcase) == "qlty check"
				and ($state == "ERROR" or $state == "FAILURE")
				and ((.description // "") as $desc | $desc | test("out of ((analysis )?minutes|credits)"; "i")))
		);
	[.[] | .data.repository.pullRequest.commits.nodes[0].commit // empty] as $pages
	| if ($pages | map(.oid) | unique | length) != 1 or ($head != "" and $pages[0].oid != $head)
		then error("PR head moved or has no commit") else . end
	| [$pages[] | .statusCheckRollup.contexts.nodes[]?
		| (if .__typename == "StatusContext" then .state elif .status == "COMPLETED" then .conclusion else .status end) as $state
		| {name: (.name // .context), link: (.detailsUrl // .targetUrl // ""),
			key: [.__typename, (.name // .context), (.checkSuite.workflowRun.workflow.name // ""), (.checkSuite.workflowRun.event // "")],
			started: (.startedAt // .createdAt // "9999"),
			bucket: (if $state == "SUCCESS" then $pass
				elif $state == "SKIPPED" or $state == "NEUTRAL" or is_qlty_nonblocking_status($state) then "skipping"
				elif $state == "ERROR" or $state == "FAILURE" or $state == "TIMED_OUT" or $state == "ACTION_REQUIRED" then "fail"
				elif $state == "CANCELLED" then "cancel" else "pending" end)}]
	| [group_by(.key)[] | (map(select(.bucket != "cancel")) | sort_by(.started) | last) // (.[0] + {cancel_only: true})]
	| ([.[] | select(.bucket == $pass) | .name] | unique) as $passed
	| [.[] | select((.cancel_only // false) == false or (.name as $n | any($passed[]; . == $n) | not)) | {name, bucket, link}]'

release_checks() {
	local repo="$1" pr="$2" head="${3:-}" pages="" checks=""
	pages=$(gh api graphql --paginate --slurp -f owner="${repo%%/*}" -f name="${repo#*/}" -F pr="$pr" -f query="$RELEASE_CHECKS_QUERY") || return 1
	checks=$(jq -c --arg pass pass --arg head "$head" "$RELEASE_CHECKS_JQ" <<<"$pages") || return 1
	# Main-only publication jobs are intentionally skipped on PRs. Preflight
	# itself must run successfully; an empty or all-skipped suite is not evidence.
	jq -e --arg pass pass 'all(.[]; .bucket == $pass or .bucket == "skipping") and any(.[]; .bucket == $pass and (.name | test("(^| / )preflight$")))' <<<"$checks" >/dev/null || return 1
	printf '%s\n' "$checks"
	return 0
}

# GH#39648: every merge transport refuses unresolved review-bot threads
# (GH#27137). Returns 0 only for a verified zero count; an unreadable count
# fails closed so neither a request nor a hold release proceeds on it.
release_review_threads_clear() {
	local repo="$1" pr="$2" count=''
	count=$(review_thread_gate_unresolved_bot_count "$repo" "$pr" 2>/dev/null) || count=''
	[[ "$count" == 0 ]] && return 0
	printf '%s PR #%s: %s unresolved review-bot thread(s)\n' "$repo" "$pr" "${count:-unknown}" >&2
	return 1
}

# GH#39648: the repo-wide thread scanner skips held PRs, so a held release PR
# with open review-bot threads would wait for a human session forever. Queue the
# targeted response worker (dispatch-pr ignores the hold; its state dedupes and
# bounds attempts). Best effort: the caller keeps its hold and waits either way.
release_dispatch_thread_remediation() {
	local repo="$1" pr="$2" scanner="${SCRIPT_DIR}/pr-review-thread-response-scanner.sh" path='' rc=0
	if [[ ! -x "$scanner" ]]; then
		printf 'WARN: %s PR #%s: review-thread scanner unavailable; threads need a response before release\n' "$repo" "$pr" >&2
		return 0
	fi
	path=$(jq -r --arg slug "$repo" '[.initialized_repos[]? | select(((.slug // "") | ascii_downcase) == ($slug | ascii_downcase)) | .path // empty] | first // empty' "$REPOS_FILE" 2>/dev/null) || path=''
	path="${path/#\~/$HOME}"
	if [[ -z "$path" || ! -d "$path" ]]; then
		printf 'WARN: %s PR #%s: no local checkout registered; review-thread response not queued\n' "$repo" "$pr" >&2
		return 0
	fi
	# Scanner contract: 0 queued, 10 deferred, 11 converged, 12 maintainer attention.
	"$scanner" dispatch-pr "$repo" "$path" "$pr" >/dev/null 2>&1 || rc=$?
	case "$rc" in
	0) printf '%s PR #%s: review-thread response queued\n' "$repo" "$pr" ;;
	10) printf '%s PR #%s: review-thread response already active or deduplicated\n' "$repo" "$pr" ;;
	11) printf '%s PR #%s: no matching review thread remains; recheck next routine\n' "$repo" "$pr" ;;
	12) printf 'WARN: %s PR #%s: review-thread response attempts exhausted; maintainer attention needed\n' "$repo" "$pr" >&2 ;;
	*) printf 'WARN: %s PR #%s: review-thread response dispatch returned %s; retry next routine\n' "$repo" "$pr" "$rc" >&2 ;;
	esac
	return 0
}

# GH#39648: a signature on a head that review-bot threads block can never
# merge; asking for one wastes the maintainer's approval. The request waits (3).
release_request_threads_clear() {
	local repo="$1" pr="$2"
	release_review_threads_clear "$repo" "$pr" && return 0
	release_error "PR #${pr} has unresolved review-bot threads; respond to them (pr-review-thread-response-scanner.sh scan-pr ${repo} ${pr}) before requesting approval. The release routine queues a response and requests approval once they are resolved." || true
	return 1
}

# Raw REST PR snapshot; callers apply their own trust checks.
release_pr_raw() {
	local repo="$1" pr="$2"
	gh api "repos/${repo}/pulls/${pr}" || return 1
	return 0
}

release_pr() {
	local repo="$1" pr="$2" snapshot=""
	snapshot=$(release_pr_raw "$repo" "$pr") || release_error "Unable to read PR #${pr} in ${repo}." || return 1
	#aidevops:trust-boundary — only same-repository, non-draft main updates.
	jq -e --arg repo "$repo" '.base.repo.full_name == $repo and .head.repo.full_name == $repo and .base.ref == "main"' <<<"$snapshot" >/dev/null || release_error "PR #${pr} must be a same-repository PR against main in ${repo}." || return 1
	jq -e '.draft == false' <<<"$snapshot" >/dev/null || release_error "PR #${pr} is a draft or its draft status is unavailable. Run: gh pr ready ${pr} --repo ${repo}; then wait for re-triggered checks to pass." || return 1
	jq -e --arg sha_pattern "$RELEASE_SHA_PATTERN" '.head.sha | test($sha_pattern)' <<<"$snapshot" >/dev/null || release_error "PR #${pr} has an invalid head SHA." || return 1
	printf '%s\n' "$snapshot"
	return 0
}

release_issues() {
	local repo="$1" pages=""
	pages=$(gh api "repos/${repo}/issues?state=open&labels=release-approval-required&per_page=100" --paginate) || return 1
	jq -sc 'add | map(select(.pull_request == null))' <<<"$pages" || return 1
	return 0
}

release_comment() {
	local repo="$1" issue="$2" body="$3"
	printf '%s\n' "$body" | gh_issue_comment "$issue" --repo "$repo" --body-file - || return 1
	return 0
}

release_verify() {
	local repo="$1" issue="$2"
	"${SCRIPT_DIR}/approval-helper.sh" verify issue "$issue" "$repo" --require-authority
	return $?
}

# Label inventory/create runners for managed_labels_ensure_release_approval_set.
release_label_names() {
	local repo="$1"
	gh api "repos/${repo}/labels?per_page=100" --paginate --jq '.[].name' || return 1
	return 0
}

release_label_create() {
	local repo="$1" name="$2" description="$3" color="$4"
	gh label create "$name" --repo "$repo" --description "$description" --color "$color" || return 1
	return 0
}

# GH#36292: managed package repos need not carry aidevops system labels, and
# gh_create_issue never creates caller-supplied labels (GH#34003). Provision
# every label a request applies before the first write, so a missing label can
# neither strand a half-applied hold nor fail issue creation. A converged repo
# costs one label read and no writes.
release_ensure_labels() {
	local repo="$1"
	managed_labels_ensure_release_approval_set "$repo" release_label_names release_label_create ||
		release_error "Unable to provision release approval labels in ${repo}; no approval request." || return 1
	return 0
}

release_publication_preflight() {
	local repo="$1" head="$2" secrets="" caller="" pat_rc=0
	# The job token publishes unless rules on main block its direct push.
	cloudron_publication_pat_required "$repo" || pat_rc=$?
	[[ "$pat_rc" -ne 2 ]] || release_error "Unable to read branch rules for main in ${repo}; no approval request or merge." || return 1
	if [[ "$pat_rc" -eq 0 ]]; then
		# Names only: never retrieve or print credential values.
		secrets=$(gh secret list --repo "$repo" --app actions --json name) || release_error "Unable to verify CLOUDRON_RELEASE_PAT in ${repo}; no approval request or merge." || return 1
		jq -e 'any(.[]; .name == "CLOUDRON_RELEASE_PAT")' <<<"$secrets" >/dev/null || release_error "${repo} is missing CLOUDRON_RELEASE_PAT, which its main branch rules (required PRs or checks) need for the catalog push. Reuse the owner's purpose-scoped fine-grained CLOUDRON_RELEASE_PAT (Contents write and Metadata read only): add this repository to its selected access if needed, then set the repo secret from gopass with aidevops secret CLOUDRON_RELEASE_PAT -- sh -c 'printf %s \"\$CLOUDRON_RELEASE_PAT\" | gh secret set CLOUDRON_RELEASE_PAT --repo ${repo}'. See cloudron-app-publishing-skill.md for first-time or lost-value setup. Never put values in logs or chat. Configure before requesting approval or merging." || return 1
	fi
	caller=$(release_contents "$repo" .github/workflows/cloudron-catalog-publish.yml "$head") || release_error 'Unable to read the exact-head catalog workflow; no approval request or merge.' || return 1
	printf '%s\n' "$caller" | python3 "${SCRIPT_DIR}/cloudron-release-evidence.py" --check-caller || return 1
	return 0
}

release_request_body() {
	local repo="$1" pr="$2" sha="$3" version="$4" upstream="$5"
	local notes="$6" checks="$7" metadata="$8" command="$9"
	# shellcheck disable=SC2016 # Markdown backticks are literal, not expansions.
	printf '<!-- aidevops:cloudron-release-approval %s -->\n<!-- aidevops:brief-schema=v2 -->\n## Release approval\n\n```json\n%s\n```\n\nPR number: %s; exact head: `%s`. Package: %s; upstream: %s.\n\n### Changelog\n%s\n\n### Verification\nAll PR checks passed at the recorded head:\n```json\n%s\n```\nPackage tests and preflight-release must be recorded in the PR.\n\n### Publication boundary\nThis is an approval-only issue, not a worker task. Do not auto-dispatch. Signed approval authorizes merging this exact head and its managed catalog workflow only; no deployment or unrelated publication. A routine upstream bump may instead be released under the signed standing release policy of this repository (`release-standing-policy`); without one, sign this request.\n\n%s\n\n### Files Scope\n- `CloudronManifest.json`\n- `CloudronVersions.json`\n' "$version" "$metadata" "$pr" "$sha" "$version" "$upstream" "$notes" "$checks" "$command"
	return 0
}

# Print the last "Maintainer command" in a body when it signs exactly this
# issue with a prefix approval_cli_prefix can render on some host (GH#39027).
# Hosts render different prefixes, so finalized bodies from another host stay
# valid instead of being treated as unfinished signed content.
release_body_command() {
	local body="$1" issue="$2" repo="$3" line="" command="" suffix=""
	suffix=" approve issue ${issue} ${repo}"
	# shellcheck disable=SC2016 # Markdown backticks are literal regex text.
	line=$(printf '%s\n' "$body" | grep -E '^Maintainer command: `[^`]+`$' | tail -n 1) || line=""
	command="${line#Maintainer command: \`}"
	command="${command%\`}"
	[[ -n "$line" && "$command" == *"$suffix" ]] || return 1
	approval_cli_prefix_is_valid "${command%"$suffix"}" || return 1
	printf '%s\n' "$command"
	return 0
}

release_request_interrupted() {
	local repo="$1" pr="$2"
	printf 'ERROR: Release approval request interrupted; leave BOTH release-approval-required and hold-for-review on PR #%s. Retry after API recovery: gh pr edit %s --repo %s --add-label release-approval-required --add-label hold-for-review; cloudron-release-approval-helper.sh request %s %s\n' "$pr" "$pr" "$repo" "$repo" "$pr" >&2
	return 4
}

# Run the merge-time Runtime Testing validation (full-loop-helper-risk.sh) before
# asking for a signature, so a fixable PR-body defect cannot block a signed approval.
release_runtime_testing_precheck() {
	local pr="$1" snapshot="$2" metadata="" reason=""
	metadata=$(jq -r '.body // "" | strings' <<<"$snapshot" | _runtime_testing_metadata_from_body) ||
		release_error "Request blocked for PR #${pr}: runtime testing metadata unreadable" || return 1
	reason=$(_runtime_testing_merge_refusal "$metadata") ||
		release_error "Merge blocked for PR #${pr}: ${reason}; no approval request created." || return 1
	return 0
}

# Succeeds (0) only when the request's linked PR is verifiably not merged.
# A merged PR (e.g. released under a standing policy and awaiting publication
# verification) or an unreadable PR fails closed: its request must stay open.
release_request_pr_unmerged() {
	local repo="$1" body="$2" metadata="" linked="" snapshot=""
	metadata=$(release_metadata "$body" "$repo") || return 1
	linked=$(jq -r '.pr' <<<"$metadata") || return 1
	[[ "$linked" =~ ^[1-9][0-9]*$ ]] || return 1
	snapshot=$(release_pr_raw "$repo" "$linked") || return 1
	jq -e '.merged == false' <<<"$snapshot" >/dev/null || return 1
	return 0
}

# Supersede older-version open requests, only when unsigned and bound to a PR
# that is verifiably unmerged. Verification errors never close one.
release_supersede_older() {
	local repo="$1" version="$2" url="$3" issues="$4"
	local older="" rc=0 verdict=""
	while IFS= read -r older; do
		[[ -n "$older" ]] || continue
		rc=0
		verdict=$(release_verify "$repo" "$older") || rc=$?
		if [[ "$rc" -ne 0 && "$verdict" == NO_APPROVAL ]] &&
			release_request_pr_unmerged "$repo" "$(jq -r --argjson n "$older" '.[] | select(.number == $n) | .body' <<<"$issues")"; then
			release_comment "$repo" "$older" "Superseded by ${url}. No release was authorized by this unsigned request." || return 1
			gh issue close "$older" --repo "$repo" --reason 'not planned' || return 1
		fi
	done < <(jq -r --arg version "$version" '.[] | . as $issue | (.body | split("\n") | map(fromjson? | select(type == "object" and .schema == 1)) | .[0].version // "") as $old | select(($old | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and (($old | split(".") | map(tonumber)) < ($version | split(".") | map(tonumber)))) | $issue.number' <<<"$issues")
	return 0
}

# GH#43603: refuse approval requests for conflicting (dirty) PRs; treat
# transient unknown/null mergeability conservatively. Returns 5 for skip/refuse.
release_pr_mergeability_guard() {
	local pr="$1" snapshot="$2"
	if jq -e '(.mergeable == false) or (((.mergeable_state // "") | ascii_downcase) == "dirty")' <<<"$snapshot" >/dev/null; then
		release_error "PR #${pr} is conflicting (mergeable=false / mergeable_state=dirty); rebase it onto main before requesting release approval." || true
		return 5
	fi
	return 0
}

# GH#43603: refuse approval requests when the PR target version is not strictly
# greater than main's CloudronManifest.json version or is already published in
# main's CloudronVersions.json. Returns 5 for stale version, 1 on read/parse error.
release_version_unpublished_guard() {
	local repo="$1" pr="$2" version="$3"
	local main_manifest="" main_version="" catalog="" catalog_rc=0
	main_manifest=$(release_contents "$repo" CloudronManifest.json main) || release_error "Unable to read main CloudronManifest.json in ${repo}." || return 1
	main_version=$(jq -er '.version | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' <<<"$main_manifest") || release_error "Unable to parse main CloudronManifest.json version in ${repo}." || return 1
	if ! release_version_newer "$version" "$main_version"; then
		release_error "PR #${pr} target version ${version} is not newer than main CloudronManifest.json version ${main_version}; rebase and bump version before requesting release approval." || true
		return 5
	fi
	catalog=$(release_contents "$repo" CloudronVersions.json main 2>&1) || catalog_rc=$?
	if [[ "$catalog_rc" -eq 0 ]]; then
		jq -e 'type == "object"' <<<"$catalog" >/dev/null 2>&1 || release_error "Unable to parse main CloudronVersions.json in ${repo}." || return 1
		if jq -e --arg version "$version" '(.versions // {}) | type == "object" and has($version)' <<<"$catalog" >/dev/null; then
			release_error "PR #${pr} target version ${version} is already published in CloudronVersions.json on main; rebase and bump version before requesting release approval." || true
			return 5
		fi
	elif [[ "$catalog" != *'404'* && "$catalog" != *'Not Found'* ]]; then
		release_error "Unable to read main CloudronVersions.json in ${repo}." || return 1
	fi
	return 0
}

# Extract non-empty changelog notes for the PR's target version.
release_changelog_notes() {
	local repo="$1" sha="$2" manifest="$3" version="$4"
	local changelog="" notes=""
	changelog=$(jq -r '.changelog // "file://CHANGELOG.md" | sub("^file://"; "")' <<<"$manifest") || return 1
	[[ "$changelog" =~ ^[A-Za-z0-9_./-]+$ && "$changelog" != *..* && "$changelog" != /* ]] || return 1
	notes=$(release_contents "$repo" "$changelog" "$sha") || return 1
	notes=$(printf '%s\n' "$notes" | awk -v version="$version" '
		$0 == "[" version "]" || index($0, "## [" version "]") == 1 { found=1; next }
		found && ($0 ~ /^\[/ || $0 ~ /^## /) { exit }
		found { print }
	')
	[[ -n "${notes//[[:space:]]/}" ]] || release_error 'Release changelog entry is empty.' || return 1
	printf '%s\n' "$notes"
	return 0
}

release_request() {
	local repo="$1" pr="$2"
	local snapshot="" sha="" manifest="" version="" upstream="" notes="" checks="" issues="" existing="" url="" older="" rc=0
	local issue="" metadata="" command="" existing_body="" maintainer_prefix='Maintainer command:'
	local verdict="" publication_body="" existing_command="" prior_since=""
	[[ "$pr" =~ ^[1-9][0-9]*$ ]] || release_error 'PR number must be a positive integer.' || return 1
	release_authority "$repo" || return 1
	snapshot=$(release_pr "$repo" "$pr") || return 1
	[[ "$(jq -r '.state' <<<"$snapshot")" == open ]] || release_error "PR #${pr} must be open before requesting approval." || return 1
	release_pr_mergeability_guard "$pr" "$snapshot" || return $?
	release_runtime_testing_precheck "$pr" "$snapshot" || return 1
	sha=$(jq -r '.head.sha' <<<"$snapshot")
	release_publication_preflight "$repo" "$sha" || return 1
	checks=$(release_checks "$repo" "$pr" "$sha") || release_error 'PR checks must all pass before requesting approval.' || return 1
	manifest=$(release_contents "$repo" CloudronManifest.json "$sha") || return 1
	version=$(jq -er '.version | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' <<<"$manifest") || return 1
	release_version_unpublished_guard "$repo" "$pr" "$version" || return $?
	upstream=$(jq -er '.upstreamVersion | select(type == "string" and length > 0)' <<<"$manifest") || return 1
	notes=$(release_changelog_notes "$repo" "$sha" "$manifest" "$version") || return 1
	#aidevops:trust-boundary — a bare hold belongs to another review workflow.
	jq -e --arg label "$RELEASE_APPROVAL_LABEL" '(all(.labels[]; .name != "hold-for-review") or any(.labels[]; .name == $label)) and .auto_merge == null' <<<"$snapshot" >/dev/null || release_error 'Resolve existing PR hold/auto-merge before requesting a release.' || return 1
	release_request_threads_clear "$repo" "$pr" || return 3
	issues=$(release_issues "$repo") || { release_request_interrupted "$repo" "$pr"; return 4; }
	existing=$(jq -c --arg marker "<!-- aidevops:cloudron-release-approval ${version} -->" '.[] | select(.body | contains($marker))' <<<"$issues") || return 1
	if [[ -n "$existing" ]]; then
		metadata=$(release_metadata "$(jq -r '.body' <<<"$existing")" "$repo") || return 1
		if ! jq -e --arg sha "$sha" --argjson pr "$pr" '.head == $sha and .pr == $pr' <<<"$metadata" >/dev/null; then
			# A same-version request bound to another PR/head is superseded only
			# when unsigned. Signed or unverifiable requests fail closed, unedited.
			issue=$(jq -r '.number' <<<"$existing") || return 1
			[[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
			rc=0
			verdict=$(release_verify "$repo" "$issue") || rc=$?
			[[ "$rc" -ne 0 && "$verdict" == NO_APPROVAL ]] || release_error 'Existing version request has a different PR/head and is signed or unverifiable: refresh its signed body and obtain re-approval.' || return 1
			release_request_pr_unmerged "$repo" "$(jq -r '.body' <<<"$existing")" || release_error 'Existing version request is bound to an already-merged PR (or its PR state is unverifiable) awaiting publication verification; it was not superseded.' || return 1
			# GH#43532: carry forward the earliest request timestamp across
			# superseded same-version unsigned requests so daily upstream bumps
			# do not keep resetting the unsigned-request notice timer.
			prior_since=$(release_superseded_since "$metadata" "$existing")
			release_comment "$repo" "$issue" "Superseded by a new request for PR #${pr} (head ${sha}) at version ${version}. No release was authorized by this unsigned request." || return 1
			gh issue close "$issue" --repo "$repo" --reason 'not planned' || return 1
			existing=""
		fi
	fi
	if [[ -n "$existing" ]]; then
		url=$(jq -r '.html_url' <<<"$existing") || return 1
		issue="${url##*/}"
		[[ "$url" == https://* && "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
		command="$(approval_cli_prefix) approve issue ${issue} ${repo}"
		existing_body=$(jq -r '.body' <<<"$existing") || return 1
		publication_body="${existing_body##*$'\n### Publication boundary\n'}"
		publication_body="${publication_body%%$'\n### Files Scope\n'*}"
		existing_command=$(release_body_command "$publication_body" "$issue" "$repo") || existing_command=""
		if [[ "$existing_body" != *'Request finalization pending.'* && -n "$existing_command" &&
			"$publication_body" == *$'\n\n'"${maintainer_prefix} \`${existing_command}\`"$'\n' ]]; then
			printf '%s\nAPPROVAL_COMMAND=%s\n' "$url" "$command"
			return 0
		fi
		# Recover interrupted creation or legacy bodies only when unsigned.
		# Never invalidate a signature by silently rewriting an existing body.
		rc=0
		verdict=$(release_verify "$repo" "$issue") || rc=$?
		[[ "$rc" -ne 0 && "$verdict" == NO_APPROVAL ]] || release_error 'Existing request body needs finalization; signed or unverifiable requests must not be rewritten.' || return 1
		release_request_body "$repo" "$pr" "$sha" "$version" "$upstream" "$notes" "$checks" "$metadata" "${maintainer_prefix} \`${command}\`" |
			gh_issue_edit_safe "$issue" --repo "$repo" --body-file - >/dev/null || return 1
		printf '%s\nAPPROVAL_COMMAND=%s\n' "$url" "$command"
		return 0
	fi
	if [[ -z "$prior_since" ]]; then
		prior_since=$(release_retired_since "$repo" "$version")
	fi
	# A durable hold prevents ordinary merge automation from publishing first.
	# Retry an interrupted request only when its dedicated PR label is present.
	release_ensure_labels "$repo" || { release_request_interrupted "$repo" "$pr"; return 4; }
	gh_pr_edit_safe "$pr" --repo "$repo" --add-label release-approval-required --add-label hold-for-review >/dev/null || { release_request_interrupted "$repo" "$pr"; return 4; }
	snapshot=$(release_pr "$repo" "$pr") || return 1
	[[ "$(jq -r '.head.sha' <<<"$snapshot")" == "$sha" ]] || return 1
	metadata=$(jq -cn --arg repo "$repo" --argjson pr "$pr" --arg sha "$sha" --arg version "$version" --arg upstream "$upstream" --arg since "$prior_since" \
		'{schema:1,repository:$repo,pr:$pr,head:$sha,version:$version,upstream:$upstream,owns_hold:true} + (if $since != "" then {since:$since} else {} end)') || return 1
	url=$(release_request_body "$repo" "$pr" "$sha" "$version" "$upstream" "$notes" "$checks" "$metadata" 'Request finalization pending. Do not sign until the maintainer command appears.' |
		gh_create_issue --repo "$repo" --title "Release ${repo##*/} v${version}" --body-file - --label release-approval-required --label no-auto-dispatch) || return 1
	issue="${url##*/}"
	[[ "$url" == https://* && "$issue" =~ ^[1-9][0-9]*$ ]] || release_error 'Created issue URL has no valid issue number.' || return 1
	command="$(approval_cli_prefix) approve issue ${issue} ${repo}"
	# Finalize the digest-bound body before exposing a signable command.
	release_request_body "$repo" "$pr" "$sha" "$version" "$upstream" "$notes" "$checks" "$metadata" "${maintainer_prefix} \`${command}\`" |
		gh_issue_edit_safe "$issue" --repo "$repo" --body-file - >/dev/null || return 1
	release_supersede_older "$repo" "$version" "$url" "$issues" || return 1
	printf '%s\nAPPROVAL_COMMAND=%s\n' "$url" "$command"
	return 0
}

release_superseded_since() {
	local metadata="$1" existing="$2" since=""
	since=$(printf '%s\n' "$metadata" | jq -r '.since // empty')
	if [[ -z "$since" ]]; then
		since=$(printf '%s\n' "$existing" | jq -r '.created_at // empty')
	fi
	[[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 0
	printf '%s\n' "$since"
	return 0
}

# GH#43545: a moved head can retire its request before the next request runs.
# Only notice age is inherited. Limit history to one page and seven days
# since closure (not creation, so a long-running unsigned chain survives).
release_retired_since() {
	local repo="$1" version="$2" history="" candidate="" body="" metadata=""
	local number="" verdict="" since="" earliest=""
	history=$(gh api "repos/${repo}/issues?state=closed&labels=release-approval-required&sort=updated&direction=desc&per_page=100") || return 0
	while IFS= read -r candidate; do
		body=$(jq -r '.body' <<<"$candidate") || continue
		metadata=$(release_metadata "$body" "$repo") || continue
		[[ "$(jq -r '.version' <<<"$metadata")" == "$version" ]] || continue
		since=$(release_superseded_since "$metadata" "$candidate")
		[[ -n "$since" && ( -z "$earliest" || "$since" < "$earliest" ) ]] || continue
		number=$(jq -r '.number' <<<"$candidate") || continue
		[[ "$number" =~ ^[1-9][0-9]*$ ]] || continue
		if verdict=$(release_verify "$repo" "$number"); then
			continue
		fi
		[[ "$verdict" == NO_APPROVAL ]] || continue
		release_request_pr_unmerged "$repo" "$body" || continue
		earliest="$since"
	done < <(jq -c --arg trusted "$RELEASE_TRUSTED_AUTHOR" --arg marker "<!-- aidevops:cloudron-release-approval ${version} -->" '
		.[] | select(.pull_request == null and .state_reason == "not_planned")
		| select((.author_association // "") | test($trusted))
		| select((.body // "") | contains($marker))
		| select(.closed_at | fromdateiso8601? | . >= now - 7*86400 and . <= now)
	' <<<"$history")
	printf '%s\n' "$earliest"
	return 0
}

release_metadata() {
	local body="$1" repo="$2"
	printf '%s\n' "$body" | jq -Rsec --arg repo "$repo" --arg sha_pattern "$RELEASE_SHA_PATTERN" '
		split("\n") | map(fromjson? | select(type == "object" and .schema == 1))
		| select(length == 1) | .[0]
		| select(.repository == $repo and (.pr | type == "number" and . > 0 and floor == .)
		  and (.head | test($sha_pattern)) and (.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and .owns_hold == true
		  and ((has("since") | not) or (.since | strings | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))))
	' || return 1
	return 0
}

# ── Standing release policy (GH#37697) ──────────────────────────────────────

release_policy_body() {
	local repo="$1" command="$2" policy=""
	local mode="${3:-semver}" upstream="${4:-}"
	local zero_minor="${5:-false}" base_image_updates="${6:-false}"
	[[ "$zero_minor" == false || ( "$zero_minor" == true && "$mode" != commits && "$mode" != commits-license-url ) ]] || return 1
	[[ "$base_image_updates" == false || "$base_image_updates" == true ]] || return 1
	# Inserted check lines: single-quoted or expansion-free double-quoted
	# changelog assertions only (\x22 ", \x24 $, \x27 ', \x60 backtick).
	local insertion='\t*assert_contains CHANGELOG(\.md)? (\x27[^\x27\x24\x60\\]*\x27|\x22([^\x22\x24\x60\\]|\\\x60)*\x22) \|\| return 1'
	policy=$(jq -cn --arg repo "$repo" --arg kind "$RELEASE_POLICY_KIND" --arg insertion "$insertion" \
		'{schema:1,kind:$kind,repository:$repo,changelog_files:["CHANGELOG","CHANGELOG.md"],pinned_files:["Dockerfile"],check_files:["test/package-test.sh"],check_insertion_pattern:$insertion}') || return 1
	case "$mode" in
	semver) [[ -z "$upstream" ]] || return 1 ;;
	commits | commits-license-url)
		[[ "$upstream" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || return 1
		policy=$(jq -c --arg upstream "$upstream" '. + {upstream_mode:"commits",upstream_repository:$upstream}' <<<"$policy") || return 1
		# This additional signed text replaces the semver boundary only for an
		# explicit commit policy. Legacy semver bodies remain byte-for-byte stable.
		# shellcheck disable=SC2016 # Markdown backticks are literal.
		printf 'Commit policy: upstream `%s`; SHA prefixes of 7–40 hex characters must resolve to the exact open trusted finding commit in this upstream. GitHub compare must prove strict forward ancestry (ahead); commits have no major boundary. All other routine-bump rules below still apply; the same-major version clause is replaced by this ancestry rule. A new signature is required for this mode.\n\n' "$upstream"
		if [[ "$mode" == commits-license-url ]]; then
			policy=$(jq -c '. + {license_commit_url:true}' <<<"$policy") || return 1
			# Conditional text keeps every pre-existing signed commit policy body stable.
			# shellcheck disable=SC2016 # Markdown backticks are literal.
			printf 'License commit URL: `upstreamLicense.url` may differ only by the proven full-SHA substitution (old upstream commit to new upstream commit); every other `upstreamLicense` field stays unchanged. A new signature is required for this mode.\n\n'
		fi
		;;
	release-identity)
		# upstream is "owner/repo:COMMIT_ARG:images-asset"; the signature covers all three.
		local identity_repo='' identity_arg='' identity_asset=''
		IFS=: read -r identity_repo identity_arg identity_asset <<<"$upstream"
		[[ "$identity_repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ && "$identity_arg" =~ ^[A-Za-z_][A-Za-z0-9_]*$ \
			&& "$identity_asset" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || return 1
		policy=$(jq -c --arg upstream "$identity_repo" --arg arg "$identity_arg" --arg asset "$identity_asset" \
			'. + {upstream_repository:$upstream,release_identity:{commit_arg:$arg,images_json_asset:$asset}}' <<<"$policy") || return 1
		# shellcheck disable=SC2016 # Markdown backticks are literal.
		printf 'Release identity policy: upstream `%s`; semver rules below still apply, and additionally the pinned release commit (`ARG %s`, and the commit in `upstreamLicense.url`) may change only to the peeled commit of the new upstream release tag, strictly ahead of the old tag commit, and `FROM` image digests may change only to digests published in the new release asset `%s`. Any other manifest or pinned-file change is not routine. A new signature is required for this mode.\n\n' "$identity_repo" "$identity_arg" "$identity_asset"
		;;
	pins)
		# upstream is one JSON object with only the opt-in pin fields; the signature covers all of it.
		python3 "${SCRIPT_DIR}/cloudron_routine_bump.py" --repository "$repo" --validate-pins <<<"$upstream" >/dev/null || return 1
		policy=$(jq -c --argjson pins "$upstream" '. + $pins' <<<"$policy") || return 1
		# shellcheck disable=SC2016 # Markdown backticks are literal.
		printf 'Upstream pin policy: semver rules below still apply, and additionally the signed JSON fields extend the routine class with proofs read from the signed upstream and registries, never from PR content. `registry_images`: a `FROM <image>:<tag>@<digest>` digest may change only when the tag is the whole-token new upstream version and the registry resolves that exact image tag to that digest. `release_checksum`: the named `ARG` may change only to the sha256 listed for the named file in the new release checksum asset. `license_version_url`: `upstreamLicense.url` may differ only by whole-token upstream version substitution. `release_identity` may omit `images_json_asset` when `registry_images` proves the digests. Any other change, unknown field or unresolvable proof is not routine. A new signature is required for this mode.\n\n'
		if jq -e '.companion_image != null' <<<"$upstream" >/dev/null; then
			# Conditional text preserves every pre-existing signed policy body.
			# shellcheck disable=SC2016 # Markdown backticks are literal.
			printf 'Companion image policy: stable v-prefixed upstream tags must prove strict forward ancestry. The signed image commit tag must be on the signed source branch and contain the release pin, every floor revision and the old image revision. The registry must prove the index, unique platform digest and full revision label, with cryptographically verified source-repository branch-workflow provenance. Only the proven FROM reference and listed readonly verifier constants may change; `image_ref` is the tagged image without its separately proven digest. All other verifier bytes, including floor constants, remain fixed. Catalog checksum changes remain non-routine.\n\n'
		fi
		if jq -e '.secondary_images != null' <<<"$upstream" >/dev/null; then
			# shellcheck disable=SC2016 # Markdown backticks are literal.
			printf 'Secondary image policy: for each signed `secondary_images` entry (`repository`, `image`, optional `tag_prefix` default `v`, optional `zero_minor` opt-in), one open trusted `secondary-upstream-<repository>-<version>` monitor finding authorizes a bump where `CloudronManifest.json` changes only the package patch `version` (`upstreamVersion` stays identical), and the listed pinned files change only the matching `FROM <image>:<old-tag>@<old-digest>` to `FROM <image>:<new-tag>@<new-digest>`. The new tag must equal the finding version, be strictly higher within the same major version, and resolve in the registry to exactly that digest. Check files change only by whole-token old to new package and secondary version substitution plus inserted lines matching `check_insertion_pattern`; changelog files are additions only. Undeclared images, other file edits or unresolvable proofs are not routine. A new signature is required for this mode.\n\n'
		fi
		if jq -e '.catalog_baseline != null' <<<"$upstream" >/dev/null; then
			# shellcheck disable=SC2016 # Markdown backticks are literal.
			printf 'Catalog baseline policy: as the sole exception to the default catalog checksum exclusion, the signed `catalog_baseline.file` may append exactly one `<base package version> <sha256>` line and newline, preserving all existing bytes. The digest must be independently computed from the published base-version manifest in the catalog at the PR merge base using `jq -cS` plus its terminating newline. No PR-provided checksum is trusted. An unchanged baseline requires no proof.\n\n'
		fi
		if jq -e '.base_image_updates == true' <<<"$upstream" >/dev/null; then
			base_image_updates=true
		fi
		;;
	*) return 1 ;;
	esac
	if [[ "$zero_minor" == true ]]; then
		policy=$(jq -c '. + {zero_minor:"routine"}' <<<"$policy") || return 1
		# Conditional text preserves existing signed policy bodies byte-for-byte.
		# shellcheck disable=SC2016 # Markdown backticks are literal.
		printf '0.x minor upstream releases are routine: the signed `zero_minor: "routine"` opt-in allows strictly increasing releases within major 0. Major changes, including 0.x to 1.x, still require a per-release signature. 0.x minors may contain breaking changes or destructive migrations; add `needs-maintainer-review` to stop an individual PR. All other rules still apply. Adding this opt-in requires a new policy signature.\n\n'
	fi
	if [[ "$base_image_updates" == true ]]; then
		policy=$(jq -c 'del(.base_image_updates) + {base_image_updates:true}' <<<"$policy") || return 1
		# Conditional text preserves existing signed policy bodies byte-for-byte.
		# shellcheck disable=SC2016 # Markdown backticks are literal.
		printf 'Base image policy: one open trusted `compatibility-<checksum>` monitor finding naming the framework `CLOUDRON_PINNED_BASE_IMAGE` authorizes a same-major `cloudron/base` refresh where `CloudronManifest.json` changes only the package patch `version`, the listed pinned files change only the final `FROM cloudron/base:<old-tag>@<old-digest>` line to `CLOUDRON_PINNED_BASE_IMAGE` (whose digest must equal the live registry digest), check files change only by whole-token package version, base tag and base digest substitution plus `check_insertion_pattern` lines, changelogs are additions only, and a signed `catalog_baseline.file` may append one verified base-version digest line. Major base transitions and every other edit remain non-routine. Adding this opt-in requires a new policy signature.\n\n'
	fi
	# The `<request>` placeholder keeps `sudo aidevops`: signed policy text must
	# render identically on every host. Only the final command line varies (GH#39027).
	# shellcheck disable=SC2016 # Markdown backticks are literal, not expansions.
	printf '%s\n## Standing release policy\n\n```json\n%s\n```\n\nSigning this issue authorizes routine `r924` to merge and publish **routine upstream bumps** of %s without a per-release signature. A routine bump, checked at its exact PR head:\n\n- links exactly one open, trusted upstream monitor finding, and `upstreamVersion` equals that finding within the same major version;\n- increments only the package patch version; no other `CloudronManifest.json` field changes;\n- modifies in place only the manifest, the changelog files above (additions only), the pinned files (whole-token old to new version substitution only) and the check files (version substitution of existing lines, plus inserted lines that fully match `check_insertion_pattern`);\n- comes from a same-repository OWNER/MEMBER PR against `main` with terminal-green checks, including preflight, no auto-merge and no `needs-maintainer-review`.\n\nEvery other release still needs `sudo aidevops approve issue <request> %s` on its release request. Close this issue to revoke the policy; any edit or comment makes the signature stale. Add `needs-maintainer-review` to a release PR to stop the policy for that PR.\n\n### Publication boundary\nThis is an approval-only issue, not a worker task. Do not auto-dispatch. The policy never deploys an app, changes credentials or branch protection, or authorizes unrelated publication.\n\n%s\n' \
		"$RELEASE_POLICY_MARKER" "$policy" "$repo" "$repo" "$command"
	return 0
}

release_policy_metadata() {
	local body="$1" repo="$2"
	printf '%s\n' "$body" | jq -Rsec --arg repo "$repo" --arg kind "$RELEASE_POLICY_KIND" '
		split("\n") | map(fromjson? | objects | select(.schema == 1))
		| select(length == 1) | .[0]
		| select(.kind == $kind and .repository == $repo)
	' || return 1
	return 0
}

# Print the single open policy issue. Returns 2 when there is none; more than
# one candidate is ambiguous and fails closed.
release_policy_issue() {
	local repo="$1" pages="" candidates="" count=""
	pages=$(gh api "repos/${repo}/issues?state=open&labels=${RELEASE_POLICY_LABEL}&per_page=100" --paginate) || return 1
	candidates=$(jq -sc --arg marker "$RELEASE_POLICY_MARKER" \
		'add // [] | map(select(.pull_request == null and ((.body // "") | split("\n") | map(rtrimstr("\r")) | index($marker) != null)))' <<<"$pages") || return 1
	count=$(jq 'length' <<<"$candidates") || return 1
	[[ "$count" -ne 0 ]] || return 2
	[[ "$count" -eq 1 ]] || release_error "Multiple open standing release policies in ${repo}; none applies." || return 1
	jq -c '.[0]' <<<"$candidates" || return 1
	return 0
}

release_issue_snapshot() {
	local repo="$1" number="$2"
	gh api "repos/${repo}/issues/${number}" || return 1
	return 0
}

# Print "<issue>\t<policy-json>" for a policy carrying a VERIFIED signature.
release_policy_active() {
	local repo="$1" issue='' number='' policy='' verdict='' rc=0 current=''
	issue=$(release_policy_issue "$repo") || return 1
	#aidevops:trust-boundary — a maintainer-authored policy with a VERIFIED
	# signature is the only standing authority; labels and authors never are.
	jq -e --arg trusted "$RELEASE_TRUSTED_AUTHOR" '(.author_association // "") | test($trusted)' <<<"$issue" >/dev/null || return 1
	number=$(jq -r '.number' <<<"$issue")
	[[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
	verdict=$(release_verify "$repo" "$number") || rc=$?
	[[ "$rc" -eq 0 && "$verdict" == VERIFIED ]] || return 1
	# Parse only a re-read that is unchanged since the listing and still open
	# and labelled, so a body swapped around verification is never used.
	current=$(release_issue_snapshot "$repo" "$number") || return 1
	jq -e --argjson listed "$issue" --arg label "$RELEASE_POLICY_LABEL" \
		'.state == $listed.state and .closed_at == null and .body == $listed.body and .updated_at == $listed.updated_at
		 and any(.labels[]; .name == $label)' <<<"$current" >/dev/null || return 1
	policy=$(release_policy_metadata "$(jq -r '.body // ""' <<<"$current")" "$repo") || return 1
	printf '%s\t%s\n' "$number" "$policy"
	return 0
}

# Exact bytes (base64) of a file at a commit; empty or non-base64 fails.
release_raw_contents() {
	local repo="$1" path="$2" sha="$3" content=""
	content=$(gh api "repos/${repo}/contents/${path}?ref=${sha}" --jq 'select(.type == "file" and .encoding == "base64") | .content | gsub("\\s"; "")') || return 1
	[[ -n "$content" ]] || return 1
	printf '%s\n' "$content"
	return 0
}

# Print "<base upstreamVersion>\t<head upstreamVersion>" when both match $2.
release_manifest_versions() {
	local contents="$1" pattern="$2"
	jq -er --arg pattern "$pattern" '."CloudronManifest.json" | [.base, .head] | map(@base64d | fromjson | .upstreamVersion | strings | select(test($pattern))) | select(length == 2) | @tsv' <<<"$contents" || return 1
	return 0
}

# Fetch proof from the signed upstream, not a PR-controlled URL or repository.
release_commit_proof() {
	local repo="$1" policy="$2" finding="$3" contents="$4" issue="$5"
	local upstream='' old='' new='' base='' head='' comparison='' snapshot='' versions=''
	upstream=$(jq -er '.upstream_repository | strings | select(test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$"))' <<<"$policy") || return 1
	versions=$(release_manifest_versions "$contents" '^[a-fA-F0-9]{7,40}$') || return 1
	IFS=$'\t' read -r old new <<<"$versions"
	# aidevops:trust-boundary — bind the trusted monitor's structured summary
	# to the signed upstream and full finding SHA, not merely a copied fingerprint.
	snapshot=$(release_issue_snapshot "$repo" "$issue") || return 1
	jq -e --arg upstream "$upstream" --arg sha "$finding" --arg trusted "$RELEASE_TRUSTED_AUTHOR" --arg state open '
		select(.state == $state and (.author_association | test($trusted)))
		| .body | split("\n")
		| any(. == ("<!-- aidevops:cloudron-package-monitor upstream-commit-" + $sha + " -->"))
		  and (map(capture("^Upstream `(?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)` branch `[^`]+` head is `(?<sha>[a-f0-9]{40})` ")?)
		       | length == 1 and .[0].repo == $upstream and .[0].sha == $sha)' <<<"$snapshot" >/dev/null || return 1
	base=$(gh api "repos/${upstream}/commits/${old}" --jq '.sha') || return 1
	head=$(gh api "repos/${upstream}/commits/${new}" --jq '.sha') || return 1
	[[ "$base" =~ $RELEASE_SHA_PATTERN && "$head" == "$finding" ]] || return 1
	comparison=$(gh api "repos/${upstream}/compare/${base}...${head}") || return 1
	# GH#39648: a large upstream compare exceeds argv limits; read it on stdin.
	jq -c --arg repo "$upstream" --arg base "$base" --arg head "$head" \
		'{repository:$repo,base:$base,head:$head,status:.status,merge_base:.merge_base_commit.sha}' <<<"$comparison" || return 1
	return 0
}

# Proof for a semver policy with a signed release_identity: peeled old/new
# release commits, their ancestry, and the new release's published image
# digests, all read from the signed upstream (never a PR-controlled source).
release_identity_proof() {
	local policy="$1" contents="$2" upstream='' asset='' old='' new='' versions='' tag_old='' tag_new=''
	local base='' head='' comparison='' release='' asset_id='' digests=''
	upstream=$(jq -er '.upstream_repository | strings | select(test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$"))' <<<"$policy") || return 1
	# The images asset is optional: registry digest proof may cover the images instead.
	asset=$(jq -r '.release_identity.images_json_asset // empty | strings' <<<"$policy") || return 1
	versions=$(release_manifest_versions "$contents" '^v?[0-9]+\.[0-9]+\.[0-9]+$') || return 1
	IFS=$'\t' read -r old new <<<"$versions"
	tag_old="v${old#v}"
	tag_new="v${new#v}"
	# The commits endpoint peels a tag (including annotated tags) to its commit.
	base=$(gh api "repos/${upstream}/commits/${tag_old}" --jq '.sha') || return 1
	head=$(gh api "repos/${upstream}/commits/${tag_new}" --jq '.sha') || return 1
	[[ "$base" =~ $RELEASE_SHA_PATTERN && "$head" =~ $RELEASE_SHA_PATTERN ]] || return 1
	comparison=$(gh api "repos/${upstream}/compare/${base}...${head}") || return 1
	digests='[]'
	if [[ -n "$asset" ]]; then
		release=$(gh api "repos/${upstream}/releases/tags/${tag_new}") || return 1
		asset_id=$(jq -er --arg name "$asset" '[.assets[] | select(.name == $name) | .id] | select(length == 1) | .[0]' <<<"$release") || return 1
		[[ "$asset_id" =~ ^[1-9][0-9]*$ ]] || return 1
		digests=$(gh api -H 'Accept: application/octet-stream' "repos/${upstream}/releases/assets/${asset_id}" | grep -Eo 'sha256:[a-f0-9]{64}' | sort -u | jq -Rsc 'split("\n") | map(select(length > 0))') || return 1
	fi
	# GH#39648: the compare response is read on stdin, never argv.
	jq -c --arg repo "$upstream" --arg asset "$asset" --arg base "$base" --arg head "$head" --argjson digests "$digests" \
		'{repository:$repo,asset:(if $asset == "" then null else $asset end),old_commit:$base,new_commit:$head,status:.status,merge_base:.merge_base_commit.sha,digests:$digests}' <<<"$comparison" || return 1
	return 0
}

# Resolve "<image>:<tag>" (image in the signed registry_images) to its manifest
# or index digest through the registry's anonymous token flow.
release_registry_digest() {
	local image="$1" tag="$2" host='' name='' token='' digest='' token_url='' registry=''
	[[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || return 1
	host="${image%%/*}"
	name="${image#*/}"
	case "$host" in
	ghcr.io)
		registry="https://ghcr.io"
		token_url="https://ghcr.io/token?scope=repository:${name}:pull"
		;;
	docker.io)
		registry="https://registry-1.docker.io"
		token_url="https://auth.docker.io/token?service=registry.docker.io&scope=repository:${name}:pull"
		;;
	*) return 1 ;;
	esac
	token=$(curl -fsS --max-time 30 "$token_url" | jq -er '.token | strings | select(length > 0)') || return 1
	digest=$(curl -fsSI --max-time 30 -H "Authorization: Bearer ${token}" \
		-H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
		"${registry}/v2/${name}/manifests/${tag}" | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" {print $2}') || return 1
	[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
	printf '%s\n' "$digest"
	return 0
}

# Registry proof: resolve every FROM ref in the changed pinned files whose
# image the signed policy lists. Keys are the raw refs; the predicate matches them.
release_registry_proof() {
	local policy="$1" contents="$2" file='' text='' ref='' image='' tag='' digest='' proof='{}' normalized=''
	while IFS= read -r file; do
		text=$(jq -er --arg file "$file" '.[$file].head | @base64d' <<<"$contents") || continue
		while IFS= read -r ref; do
			[[ -n "$ref" ]] || continue
			image="${ref%:*}"
			tag="${ref##*:}"
			[[ "$ref" == *:* && "$image" != "$ref" && "$tag" != */* ]] || continue
			normalized="$image"
			case "${normalized%%/*}" in
			*.* | *:*) ;;
			*) if [[ "$normalized" == */* ]]; then normalized="docker.io/${normalized}"; else normalized="docker.io/library/${normalized}"; fi ;;
			esac
			jq -e --arg image "$normalized" '.registry_images | index($image) != null' <<<"$policy" >/dev/null || continue
			digest=$(release_registry_digest "$normalized" "$tag") || return 1
			proof=$(jq -c --arg ref "$ref" --arg digest "$digest" '. + {($ref): $digest}' <<<"$proof") || return 1
		done < <(sed -nE 's/^FROM[[:space:]]+(--[^[:space:]]+[[:space:]]+)*([^[:space:]@]+)@sha256:[a-f0-9]{64}.*/\2/p' <<<"$text")
	done < <(jq -r --argjson policy "$policy" '. as $c | $policy.pinned_files[] | . as $f | select($c | has($f))' <<<"$contents")
	printf '%s\n' "$proof"
	return 0
}

# Checksum proof: the sha256 the new release's checksum asset lists for the signed file.
release_checksum_proof() {
	local policy="$1" contents="$2" upstream='' asset='' file='' versions='' old='' new='' version='' release='' asset_id='' sha=''
	# Field shapes were validated when the policy was signed and are re-checked by the predicate.
	upstream=$(jq -er '.upstream_repository | strings' <<<"$policy") || return 1
	asset=$(jq -er '.release_checksum.asset | strings' <<<"$policy") || return 1
	versions=$(release_manifest_versions "$contents" '^v?[0-9]+\.[0-9]+\.[0-9]+$') || return 1
	IFS=$'\t' read -r old new <<<"$versions"
	version="${new#v}"
	file=$(jq -er --arg version "$version" '.release_checksum.file | strings | gsub("\\{version\\}"; $version)' <<<"$policy") || return 1
	release=$(gh api "repos/${upstream}/releases/tags/v${version}") || return 1
	asset_id=$(jq -er --arg name "$asset" '[.assets[] | select(.name == $name) | .id] | select(length == 1) | .[0]' <<<"$release") || return 1
	[[ "$asset_id" =~ ^[1-9][0-9]*$ ]] || return 1
	sha=$(gh api -H 'Accept: application/octet-stream' "repos/${upstream}/releases/assets/${asset_id}" | awk -v file="$file" '$2 == file || $2 == "*" file {print $1}' | sort -u) || return 1
	[[ "$sha" =~ ^[a-f0-9]{64}$ ]] || return 1
	jq -cn --arg repo "$upstream" --arg asset "$asset" --arg file "$file" --arg version "$version" --arg sha "$sha" \
		'{repository:$repo,asset:$asset,file:$file,version:$version,sha256:$sha}' || return 1
	return 0
}

# Print {repository, version} for a secondary-upstream fingerprint. aidevops:trust-boundary —
# it applies only when the signed policy declares exactly that repository.
release_secondary_finding() {
	local policy="$1" fingerprint="$2"
	jq -ce --arg fp "${fingerprint#secondary-upstream-}" --argjson policy "$policy" \
		'($fp | capture("^(?<repository>.+)-(?<version>[0-9]+\\.[0-9]+\\.[0-9]+)$")) as $s
		| select([$policy.secondary_images[]? | select(.repository == $s.repository)] | length == 1) | $s' <<<'null' || return 1
	return 0
}

# Registry proof for an independently versioned secondary image: the signed
# policy entry for the finding's repository names the only image resolved.
release_secondary_proof() {
	local policy="$1" contents="$2" finding="$3" repository='' image='' registry='' scoped=''
	repository=$(jq -er '.repository | strings' <<<"$finding") || return 1
	image=$(jq -er --arg repo "$repository" '[.secondary_images[]? | select(.repository == $repo) | .image] | select(length == 1) | .[0]' <<<"$policy") || return 1
	scoped=$(jq -c --arg image "$image" '. + {registry_images:[$image]}' <<<"$policy") || return 1
	registry=$(release_registry_proof "$scoped" "$contents") || return 1
	jq -cn --arg repo "$repository" --argjson registry "$registry" '{secondary:{repository:$repo,registry:$registry}}' || return 1
	return 0
}

# Verify that an open trusted compatibility-<checksum> finding names the exact
# framework-pinned CLOUDRON_PINNED_BASE_IMAGE when base_image_updates is opted in (GH#43606).
release_compat_base_finding() {
	local repo="$1" policy="$2" issue_number="$3" fingerprint="$4"
	local pinned="${CLOUDRON_PINNED_BASE_IMAGE:-}" snapshot=''
	jq -e '.base_image_updates == true' <<<"$policy" >/dev/null || return 1
	[[ "$pinned" =~ ^(cloudron/base):([0-9]+\.[0-9]+\.[0-9]+)@(sha256:[a-f0-9]{64})$ ]] || return 1
	snapshot=$(release_issue_snapshot "$repo" "$issue_number") || return 1
	#aidevops:trust-boundary — bind the open OWNER/MEMBER compatibility issue
	# to both its exact monitor marker and the exact framework-pinned base ref.
	jq -e --arg fp "$fingerprint" --arg pinned "$pinned" --arg trusted "$RELEASE_TRUSTED_AUTHOR" --arg state open '
		select(.pull_request == null and .state == $state and ((.author_association // "") | test($trusted)))
		| (.body // "") as $body
		| ($body | split("\n") | map(rtrimstr("\r")) | index("<!-- aidevops:cloudron-package-monitor " + $fp + " -->") != null)
		  and ($body | contains($pinned))' <<<"$snapshot" >/dev/null || return 1
	jq -cn --arg fp "$fingerprint" '{fingerprint:$fp}' || return 1
	return 0
}

# Registry proof for the framework's pinned Cloudron base image (GH#43601). The
# target comes from CLOUDRON_PINNED_BASE_IMAGE, never from PR content, and its
# digest must equal what the registry resolves for that tag.
release_base_image_proof() {
	local pinned="${CLOUDRON_PINNED_BASE_IMAGE:-}" ref='' tag='' digest='' live=''
	[[ "$pinned" =~ ^(cloudron/base):([0-9]+\.[0-9]+\.[0-9]+)@(sha256:[a-f0-9]{64})$ ]] || return 1
	ref="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
	tag="${BASH_REMATCH[2]}"
	digest="${BASH_REMATCH[3]}"
	live=$(release_registry_digest "docker.io/cloudron/base" "$tag") || return 1
	[[ "$live" == "$digest" ]] || return 1
	jq -cn --arg pinned "$pinned" --arg ref "$ref" --arg digest "$live" \
		'{base_image:{pinned:$pinned,registry:{($ref):$digest}}}' || return 1
	return 0
}

# Pin proofs for the opt-in registry_images / release_checksum policy fields.
release_pin_proof() {
	local policy="$1" contents="$2" registry='null' checksum='null'
	if jq -e '.registry_images != null' <<<"$policy" >/dev/null; then
		registry=$(release_registry_proof "$policy" "$contents") || return 1
	fi
	if jq -e '.release_checksum != null' <<<"$policy" >/dev/null; then
		checksum=$(release_checksum_proof "$policy" "$contents") || return 1
	fi
	jq -cn --argjson registry "$registry" --argjson checksum "$checksum" '{registry:$registry,checksum:$checksum}' || return 1
	return 0
}

# Reuse the anonymous tag resolver, then collect registry objects and verified
# provenance from signed sources in the sibling Python module.
release_companion_proof() {
	local policy="$1" contents="$2" release="$3" document='' request='' image='' tag='' digest=''
	# GH#39648: base64 file contents can exceed argv limits; stream them instead.
	# Exactly three JSON values keep the fail-closed shape --argjson enforced.
	document=$(printf '%s\n' "$policy" "$contents" "$release" |
		jq -cs 'if length == 3 then {policy:.[0],contents:.[1],release_proof:.[2]} else error("companion proof input") end') || return 1
	request=$(python3 "${SCRIPT_DIR}/cloudron_companion_image.py" <<<"$document") || return 1
	IFS=$'\t' read -r image tag <<<"$request"
	digest=$(release_registry_digest "$image" "$tag") || return 1
	python3 "${SCRIPT_DIR}/cloudron_companion_image.py" --digest "$digest" <<<"$document" || return 1
	return 0
}

# Derive the checksum exclusively from the catalog at the immutable merge base.
release_catalog_baseline_proof() {
	local repo="$1" merge_base="$2" contents="$3" catalog='' version='' digest=''
	local manifest_path='CloudronManifest.json'
	version=$(jq -er --arg path "$manifest_path" '.[$path].base | @base64d | fromjson | .version | strings' <<<"$contents") || return 1
	catalog=$(release_raw_contents "$repo" CloudronVersions.json "$merge_base") || return 1
	# GH#39648: the catalog grows every release; decode it from stdin, not argv.
	catalog=$(printf '%s\n' "$catalog" | jq -enR 'input | @base64d | fromjson') || return 1
	jq -e --arg version "$version" '.versions[$version] | .publishState == "published" and (.manifest | type == "object")' <<<"$catalog" >/dev/null || return 1
	#aidevops:trust-boundary — jq supplies the canonical manifest's terminating LF.
	digest=$(jq -cS --arg version "$version" '.versions[$version].manifest' <<<"$catalog" | shasum -a 256) || return 1
	digest="${digest%% *}"
	jq -cn --arg version "$version" --arg sha256 "$digest" '{version:$version,sha256:$sha256}' || return 1
	return 0
}

# Print {path: {base, head}} base64 contents for the manifest and every changed
# pinned or check file (merge base and exact head); fails closed on any read error.
release_policy_contents() {
	local repo="$1" merge_base="$2" head="$3" policy="$4" files="$5"
	local contents='{}' path='' base_content='' head_content=''
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		base_content=$(release_raw_contents "$repo" "$path" "$merge_base") || return 1
		head_content=$(release_raw_contents "$repo" "$path" "$head") || return 1
		# GH#39648: one line each (base64 has no whitespace), read on stdin.
		contents=$(printf '%s\n' "$contents" "$base_content" "$head_content" |
			jq -cnR --arg path "$path" '(input | fromjson) as $c | input as $b | input as $h | $c + {($path): {base: $b, head: $h}}') || return 1
	done < <(jq -r --argjson policy "$policy" '[.[].filename | select(. == "CloudronManifest.json" or . == $policy.catalog_baseline.file or (. as $name | (($policy.pinned_files // []) + ($policy.check_files // [])) | index($name) != null))]
		+ (if $policy.companion_image != null then ["Dockerfile", $policy.companion_image.verify_file] else [] end) | unique[]' <<<"$files")
	printf '%s\n' "$contents"
	return 0
}

release_not_routine_msg() {
	local repo="$1" pr="$2" detail="$3"
	printf '%s PR #%s: NOT_ROUTINE: %s\n' "$repo" "$pr" "$detail" >&2
	return 1
}

# Print the policy issue number when the signed standing policy authorizes the
# open PR $2 at exact head $3 as a routine upstream bump. Any error fails closed.
release_policy_authorizes() {
	local repo="$1" pr="$2" head="$3"
	local active='' number='' policy='' snapshot='' view='' finding='' fingerprint='' compare='' merge_base=''
	local files='' contents='{}' document='' verdict='' rc=0 finding_state='' main_sha='' mode='' finding_number='' upstream_proof='null' finding_version='' release_proof='null' pin_proof='null'
	local companion_proof='null' catalog_baseline_proof='null' secondary_finding='null' compat_finding='null'
	active=$(release_policy_active "$repo") || release_not_routine_msg "$repo" "$pr" 'no active verified standing release policy' || return 1
	IFS=$'\t' read -r number policy <<<"$active"
	snapshot=$(release_pr "$repo" "$pr" 2>/dev/null) || release_not_routine_msg "$repo" "$pr" 'PR is not an open non-draft same-repository PR against main' || return 1
	#aidevops:trust-boundary — only the exact open head of a trusted author's PR
	# that still carries the release hold, with no auto-merge and no human brake.
	jq -e --arg head "$head" --arg trusted "$RELEASE_TRUSTED_AUTHOR" --arg hold "$RELEASE_APPROVAL_LABEL" \
		'.closed_at == null and .merged == false and .head.sha == $head and .auto_merge == null
		and ((.author_association // "") | test($trusted))
		and any(.labels[]; .name == $hold) and all(.labels[]; .name != "needs-maintainer-review")' <<<"$snapshot" >/dev/null ||
		release_not_routine_msg "$repo" "$pr" 'PR lacks release hold, has needs-maintainer-review or auto-merge, or is not by a trusted author' || return 1
	release_checks "$repo" "$pr" "$head" >/dev/null || release_not_routine_msg "$repo" "$pr" 'PR checks are not terminal-green' || return 1
	view=$(gh pr view "$pr" --repo "$repo" --json closingIssuesReferences,headRefOid) || release_not_routine_msg "$repo" "$pr" 'unable to read PR closing issue references' || return 1
	jq -e --arg head "$head" '.headRefOid == $head' <<<"$view" >/dev/null || release_not_routine_msg "$repo" "$pr" 'PR head changed during policy check' || return 1
	finding=$(release_upstream_finding "$repo" "$(jq -c '{issues: [.closingIssuesReferences[].number]}' <<<"$view")") ||
		release_not_routine_msg "$repo" "$pr" 'PR does not link a single trusted upstream monitor finding' || return 1
	IFS=$'\t' read -r finding_number fingerprint finding_state <<<"$finding"
	# A finding the maintainer closed (rejected or superseded) never authorizes.
	[[ "$finding_state" == open ]] || release_not_routine_msg "$repo" "$pr" "linked upstream monitor finding #${finding_number} is not open" || return 1
	mode=$(jq -r '.upstream_mode // "semver"' <<<"$policy") || return 1
	case "${mode}:${fingerprint}" in
	semver:upstream-v*) finding_version="${fingerprint#upstream-v}" ;;
	commits:secondary-upstream-*)
		printf '%s PR #%s: standing policy #%s tracks commits; secondary findings do not apply\n' "$repo" "$pr" "$number" >&2
		return 1
		;;
	*:compatibility-*)
		# aidevops:trust-boundary — only a signed base_image_updates opt-in and a finding naming CLOUDRON_PINNED_BASE_IMAGE apply.
		compat_finding=$(release_compat_base_finding "$repo" "$policy" "$finding_number" "$fingerprint") ||
			release_not_routine_msg "$repo" "$pr" "compatibility finding ${fingerprint} is not authorized as a routine base-image bump by policy #${number}" || return 1
		;;
	*:secondary-upstream-*)
		secondary_finding=$(release_secondary_finding "$policy" "$fingerprint") ||
			release_not_routine_msg "$repo" "$pr" "secondary finding ${fingerprint} is not declared by policy #${number}" || return 1
		finding_version=$(jq -r '.version' <<<"$secondary_finding") || return 1
		;;
	commits:upstream-commit-*) finding_version="${fingerprint#upstream-commit-}" ;;
	*)
		printf '%s PR #%s: standing policy #%s does not apply (policy mode %s vs finding %s)\n' "$repo" "$pr" "$number" "$mode" "$fingerprint" >&2
		return 1
		;;
	esac
	# Squash merge applies the merge-base diff; resolve main to a SHA so a same-named tag cannot shift it.
	main_sha=$(gh api "repos/${repo}/git/ref/heads/main" --jq '.object.sha') || release_not_routine_msg "$repo" "$pr" 'unable to resolve main branch SHA' || return 1
	[[ "$main_sha" =~ $RELEASE_SHA_PATTERN ]] || release_not_routine_msg "$repo" "$pr" 'invalid main branch SHA' || return 1
	compare=$(gh api "repos/${repo}/compare/${main_sha}...${head}") || release_not_routine_msg "$repo" "$pr" 'unable to compare main against PR head' || return 1
	merge_base=$(jq -er --arg sha_pattern "$RELEASE_SHA_PATTERN" '.merge_base_commit.sha | select(test($sha_pattern))' <<<"$compare") || release_not_routine_msg "$repo" "$pr" 'unable to resolve PR merge base' || return 1
	files=$(jq -ec --argjson max "$RELEASE_POLICY_MAX_FILES" '.files | arrays | select(length > 0 and length <= $max)
		| map({filename, status, additions, deletions} + (if has("previous_filename") then {previous_filename} else {} end))' <<<"$compare") ||
		release_not_routine_msg "$repo" "$pr" 'changed file list is empty or exceeds policy limit' || return 1
	contents=$(release_policy_contents "$repo" "$merge_base" "$head" "$policy" "$files") ||
		release_not_routine_msg "$repo" "$pr" 'unable to read changed file contents' || return 1
	if [[ "$compat_finding" != null ]]; then
		pin_proof=$(release_base_image_proof) ||
			release_not_routine_msg "$repo" "$pr" 'base image registry proof could not be verified' || return 1
	elif [[ "$secondary_finding" != null ]]; then
		# A secondary finding proves only its signed image; primary-upstream proofs do not apply.
		pin_proof=$(release_secondary_proof "$policy" "$contents" "$secondary_finding") ||
			release_not_routine_msg "$repo" "$pr" 'secondary image registry proof could not be verified' || return 1
	else
		if [[ "$mode" == commits ]]; then
			upstream_proof=$(release_commit_proof "$repo" "$policy" "$finding_version" "$contents" "$finding_number") ||
				release_not_routine_msg "$repo" "$pr" 'upstream commit ancestry proof could not be verified' || return 1
		fi
		if [[ "$mode" == semver ]] && jq -e 'has("release_identity") or has("companion_image")' <<<"$policy" >/dev/null; then
			release_proof=$(release_identity_proof "$policy" "$contents") ||
				release_not_routine_msg "$repo" "$pr" 'upstream release identity proof could not be verified' || return 1
		fi
		if [[ "$mode" == semver ]] && jq -e '.registry_images != null or .release_checksum != null' <<<"$policy" >/dev/null; then
			pin_proof=$(release_pin_proof "$policy" "$contents") ||
				release_not_routine_msg "$repo" "$pr" 'registry image or checksum pin proof could not be verified' || return 1
		fi
		if [[ "$mode" == semver ]] && jq -e 'has("companion_image")' <<<"$policy" >/dev/null; then
			companion_proof=$(release_companion_proof "$policy" "$contents" "$release_proof") ||
				release_not_routine_msg "$repo" "$pr" 'companion image proof could not be verified' || return 1
		fi
	fi
	if [[ "$secondary_finding" == null ]] && jq -e --argjson policy "$policy" 'any(.[]; .filename == $policy.catalog_baseline.file)' <<<"$files" >/dev/null; then
		catalog_baseline_proof=$(release_catalog_baseline_proof "$repo" "$merge_base" "$contents") ||
			release_not_routine_msg "$repo" "$pr" 'catalog baseline proof could not be verified' || return 1
	fi
	# GH#39648: stream the proof inputs; exactly nine JSON values fail closed.
	document=$(printf '%s\n' "$policy" "$files" "$contents" "$upstream_proof" "$release_proof" "$pin_proof" "$companion_proof" "$catalog_baseline_proof" "$secondary_finding" |
		jq -cs --arg finding "$finding_version" --argjson compat "$compat_finding" 'if length == 9 then
			{policy: .[0], finding_upstream: $finding, finding_secondary: .[8], finding_compatibility: $compat, upstream_proof: .[3], release_proof: .[4], pin_proof: .[5], companion_proof: .[6], catalog_baseline_proof: .[7], files: .[1], contents: .[2]}
			else error("policy document input") end') || return 1
	verdict=$(printf '%s\n' "$document" | python3 "${SCRIPT_DIR}/cloudron_routine_bump.py" --repository "$repo") || rc=$?
	if [[ "$rc" -ne 0 || "$verdict" != ROUTINE_BUMP ]]; then
		printf '%s PR #%s: standing policy #%s does not apply (%s)\n' "$repo" "$pr" "$number" "${verdict:-predicate error}" >&2
		return 1
	fi
	# Revocation (close, edit or comment) during the proof must still win.
	[[ "$(release_policy_active "$repo")" == "$active" ]] || release_not_routine_msg "$repo" "$pr" 'standing policy changed during verification' || return 1
	printf '%s\n' "$number"
	return 0
}

# Trusted record of the authority that drove a merge, written by the pass that
# merged so a later pass can report it. Evidence only; it authorizes nothing.
# Prints the recorded authority (e.g. "policy #50") for the exact head, or nothing.
release_recorded_merge_authority() {
	local repo="$1" issue="$2" head="$3" comments=''
	comments=$(gh api "repos/${repo}/issues/${issue}/comments?per_page=100" --paginate 2>/dev/null) || return 0
	#aidevops:trust-boundary — only an OWNER/MEMBER-authored marker for the exact head counts.
	jq -rs --arg head "$head" --arg trusted "$RELEASE_TRUSTED_AUTHOR" '
		[add // [] | .[] | select((.author_association // "") | test($trusted))
		 | ((.body // "") | capture("(?m)^<!-- aidevops:cloudron-release-merge-authority (?<head>[a-f0-9]{40}) (?<kind>policy #[1-9][0-9]*) -->$")?)
		 | select(. != null and .head == $head) | .kind] | last // empty' <<<"$comments" 2>/dev/null || true
	return 0
}

# Authority for an unsigned request: the policy for an open PR, or an already
# merged exact head (publication verification only; nothing is authorized).
release_policy_for_request() {
	local repo="$1" pr="$2" head="$3" issue="${4:-}" snapshot='' number='' recorded=''
	snapshot=$(release_pr "$repo" "$pr" 2>/dev/null) || return 1
	if jq -e --arg head "$head" '.merged == true and .head.sha == $head' <<<"$snapshot" >/dev/null; then
		# Nothing is authorized here, so the evidence must not claim the policy
		# unless a trusted record shows the policy drove the earlier merge.
		release_policy_active "$repo" >/dev/null || return 1
		[[ -z "$issue" ]] || recorded=$(release_recorded_merge_authority "$repo" "$issue" "$head")
		if [[ -n "$recorded" ]]; then
			printf 'standing %s (merge recorded at %s); publication verified\n' "$recorded" "$head"
		else
			printf 'publication verification only; merge authority not recorded\n'
		fi
		return 0
	fi
	number=$(release_policy_authorizes "$repo" "$pr" "$head") || return 1
	printf 'standing policy #%s\n' "$number"
	return 0
}

# Under an active policy, close an unsigned request whose PR head moved so the
# held-PR reconciliation files a fresh exact-head request. Signed or stale
# requests keep the existing re-approval path.
release_retire_moved_request() {
	local repo="$1" issue="$2" pr="$3" head="$4" snapshot='' verdict='' rc=0
	snapshot=$(release_pr "$repo" "$pr" 2>/dev/null) || return 0
	jq -e --arg head "$head" '.closed_at == null and .merged == false and .head.sha != $head' <<<"$snapshot" >/dev/null || return 0
	release_policy_active "$repo" >/dev/null || return 0
	# Re-verify immediately before closing: a request signed meanwhile keeps
	# the per-release re-approval path.
	verdict=$(release_verify "$repo" "$issue") || rc=$?
	[[ "$rc" -ne 0 && "$verdict" == NO_APPROVAL ]] || return 0
	gh issue close "$issue" --repo "$repo" --reason 'not planned' >/dev/null || return 1
	release_comment "$repo" "$issue" "Superseded: PR #${pr} head changed from ${head}. No release was authorized by this unsigned request; a fresh exact-head request follows under the standing release policy." || return 1
	printf '%s issue %s: unsigned request retired after PR head change\n' "$repo" "$issue"
	return 0
}

release_ensure_policy_labels() {
	local repo="$1"
	managed_labels_ensure_release_policy_set "$repo" release_label_names release_label_create ||
		release_error "Unable to provision standing release policy labels in ${repo}." || return 1
	return 0
}

# Create the standing policy issue awaiting finalization; prints its URL.
release_policy_create() {
	local repo="$1" mode="$2" upstream="$3" zero_minor="$4" base_image_updates="${5:-false}"
	release_ensure_policy_labels "$repo" || return 1
	release_policy_body "$repo" 'Policy finalization pending. Do not sign until the maintainer command appears.' "$mode" "$upstream" "$zero_minor" "$base_image_updates" |
		gh_create_issue --repo "$repo" --title "Standing release policy: ${repo##*/} routine upstream bumps" --body-file - \
			--label "$RELEASE_POLICY_LABEL" --label persistent --label no-auto-dispatch || return 1
	return 0
}

# Replace a signed or unverifiable standing policy (explicit --supersede only).
# `persistent` is removed first so the reopen guard cannot undo the closure.
release_policy_supersede() {
	local repo="$1" old_issue="$2" old_url="$3" mode="$4" upstream="$5" zero_minor="$6" dry_run="$7" base_image_updates="${8:-false}"
	local new_url='' new_issue='' command='' note='' fields="mode=${mode}"
	[[ -z "$upstream" ]] || fields="${fields} upstream=${upstream}"
	[[ "$zero_minor" != true ]] || fields="${fields} zero_minor=routine"
	[[ "$base_image_updates" != true ]] || fields="${fields} base_image_updates=true"
	if [[ "$dry_run" == true ]]; then
		printf 'Dry run: would remove persistent from and close policy %s as not planned, then create a replacement policy (%s) for signing.\n' "$old_url" "$fields"
		return 0
	fi
	gh_issue_edit_safe "$old_issue" --repo "$repo" --remove-label persistent >/dev/null || return 1
	printf -v note 'Superseded by a new standing release policy (%s). This policy no longer authorizes releases; sign the replacement to continue.' "$fields"
	release_comment "$repo" "$old_issue" "$note" || return 1
	gh issue close "$old_issue" --repo "$repo" --reason 'not planned' >/dev/null || return 1
	new_url=$(release_policy_create "$repo" "$mode" "$upstream" "$zero_minor" "$base_image_updates") || return 1
	new_issue="${new_url##*/}"
	[[ "$new_url" == https://* && "$new_issue" =~ ^[1-9][0-9]*$ ]] || release_error 'Created issue URL has no valid issue number.' || return 1
	printf -v command '%s approve issue %s %s' "$(approval_cli_prefix)" "$new_issue" "$repo"
	release_policy_body "$repo" "Maintainer command: \`${command}\`" "$mode" "$upstream" "$zero_minor" "$base_image_updates" |
		gh_issue_edit_safe "$new_issue" --repo "$repo" --body-file - >/dev/null || return 1
	printf '%s\nAPPROVAL_COMMAND=%s\nSUPERSEDED=%s\n' "$new_url" "$command" "$old_url"
	return 0
}

# Create (or finalize) the repository's standing policy issue. A signed or
# unverifiable policy is never rewritten unless supersede=true replaces it.
release_policy_request() {
	local repo="$1" existing='' rc=0 url='' issue='' command='' body='' verdict='' verify_rc=0 expected=''
	local mode="${2:-semver}" upstream="${3:-}" existing_command='' existing_expected=''
	local zero_minor="${4:-false}" supersede="${5:-false}" dry_run="${6:-false}" base_image_updates="${7:-false}"
	local maintainer_prefix='Maintainer command:'
	release_authority "$repo" || return 1
	# Validate the requested signed schema before creating any issue.
	release_policy_body "$repo" validation "$mode" "$upstream" "$zero_minor" "$base_image_updates" >/dev/null || return 1
	existing=$(release_policy_issue "$repo") || rc=$?
	[[ "$rc" -eq 0 || "$rc" -eq 2 ]] || return 1
	if [[ "$rc" -eq 0 ]]; then
		url=$(jq -r '.html_url' <<<"$existing") || return 1
		body=$(jq -r '.body // ""' <<<"$existing") || return 1
	else
		if [[ "$dry_run" == true ]]; then
			printf 'Dry run: no standing policy exists; would create one for signing.\n'
			return 0
		fi
		url=$(release_policy_create "$repo" "$mode" "$upstream" "$zero_minor" "$base_image_updates") || return 1
	fi
	issue="${url##*/}"
	[[ "$url" == https://* && "$issue" =~ ^[1-9][0-9]*$ ]] || release_error 'Created issue URL has no valid issue number.' || return 1
	printf -v command '%s approve issue %s %s' "$(approval_cli_prefix)" "$issue" "$repo"
	expected=$(release_policy_body "$repo" "${maintainer_prefix} \`${command}\`" "$mode" "$upstream" "$zero_minor" "$base_image_updates") || return 1
	if [[ "$rc" -eq 0 ]]; then
		# Only the exact canonical body is ready to sign. Its command prefix may
		# come from another host's approval_cli_prefix (GH#39027).
		existing_command=$(release_body_command "${body//$'\r'/}" "$issue" "$repo") || existing_command=""
		if [[ -n "$existing_command" && "$existing_command" != "$command" ]]; then
			existing_expected=$(release_policy_body "$repo" "${maintainer_prefix} \`${existing_command}\`" "$mode" "$upstream" "$zero_minor" "$base_image_updates") || return 1
		else
			existing_expected="$expected"
		fi
		if [[ "${body//$'\r'/}" == "$existing_expected" ]]; then
			printf '%s\nAPPROVAL_COMMAND=%s\n' "$url" "$command"
			return 0
		fi
		verdict=$(release_verify "$repo" "$issue") || verify_rc=$?
		if [[ "$verify_rc" -ne 0 && "$verdict" == NO_APPROVAL ]]; then
			:
		elif [[ "$supersede" == true ]]; then
			release_policy_supersede "$repo" "$issue" "$url" "$mode" "$upstream" "$zero_minor" "$dry_run" "$base_image_updates" || return 1
			return 0
		else
			release_error 'Existing policy body needs finalization; signed or unverifiable policies must not be rewritten. To replace it, re-run policy-request with --supersede (closes the old policy and creates a replacement to sign).' || return 1
		fi
	fi
	if [[ "$dry_run" == true ]]; then
		printf 'Dry run: unsigned policy %s would be finalized in place.\n' "$url"
		return 0
	fi
	printf '%s\n' "$expected" |
		gh_issue_edit_safe "$issue" --repo "$repo" --body-file - >/dev/null || return 1
	printf '%s\nAPPROVAL_COMMAND=%s\n' "$url" "$command"
	return 0
}

release_published() {
	local repo="$1" version="$2" merge_sha="$3" catalog="" tag="" release="" tag_sha="" comparison="" runs=""
	runs=$(gh api "repos/${repo}/actions/workflows/cloudron-catalog-publish.yml/runs?branch=main&head_sha=${merge_sha}&per_page=100") || return 1
	jq -e --arg sha "$merge_sha" 'any(.workflow_runs[]; .head_sha == $sha and .status == "completed" and .conclusion == "success")' <<<"$runs" >/dev/null || return 1
	catalog=$(release_contents "$repo" CloudronVersions.json main) || return 1
	jq -e --arg version "$version" '.versions[$version].manifest.version == $version' <<<"$catalog" >/dev/null || return 1
	tag=$(gh api "repos/${repo}/git/ref/tags/v${version}") || return 1
	jq -e --arg sha_pattern "$RELEASE_SHA_PATTERN" '.object.sha | test($sha_pattern)' <<<"$tag" >/dev/null || return 1
	tag_sha=$(jq -r '.object.sha' <<<"$tag")
	if [[ "$(jq -r '.object.type' <<<"$tag")" == tag ]]; then
		tag=$(gh api "repos/${repo}/git/tags/${tag_sha}") || return 1
		tag_sha=$(jq -er '.object | select(.type == "commit") | .sha' <<<"$tag") || return 1
	fi
	comparison=$(gh api "repos/${repo}/compare/${merge_sha}...${tag_sha}" --jq '.status') || return 1
	[[ "$comparison" == ahead || "$comparison" == identical ]] || return 1
	local tagged_catalog=""
	tagged_catalog=$(release_contents "$repo" CloudronVersions.json "$tag_sha") || return 1
	jq -e --argjson tagged "$tagged_catalog" --arg version "$version" '.versions[$version] == $tagged.versions[$version]' <<<"$catalog" >/dev/null || return 1
	release=$(gh api "repos/${repo}/releases/tags/v${version}") || return 1
	jq -er --arg tag "v${version}" 'select(.draft == false and .tag_name == $tag) | .html_url | select(startswith("https://"))' <<<"$release" || return 1
	return 0
}

# Set RELEASE_RESOLVED_AUTHORITY for a request issue. Returns 0 to proceed,
# 3 when no merge is authorized yet (a wait state), and 1 on error.
release_resolve_authority() {
	local repo="$1" issue="$2" request="$3" pr="$4" head="$5" apply="$6" verdict='' rc=0 policy_authority=''
	RELEASE_RESOLVED_AUTHORITY=''
	verdict=$(release_verify "$repo" "$issue") || rc=$?
	if [[ "$rc" -eq 0 && "$verdict" == VERIFIED ]]; then
		RELEASE_RESOLVED_AUTHORITY="$RELEASE_SIGNED_AUTHORITY"
		return 0
	fi
	#aidevops:trust-boundary — trusted authors and labels cannot replace a signature.
	# Only an unsigned request from a trusted author may rely on the signed
	# standing policy; stale or unverifiable signatures keep their own path.
	if [[ "$rc" -ne 0 && "$verdict" == NO_APPROVAL ]] &&
		jq -e --arg trusted "$RELEASE_TRUSTED_AUTHOR" '(.author_association // "") | test($trusted)' <<<"$request" >/dev/null &&
		policy_authority=$(release_policy_for_request "$repo" "$pr" "$head" "$issue"); then
		RELEASE_RESOLVED_AUTHORITY="$policy_authority"
		return 0
	fi
	printf '%s issue %s: approval %s; no merge\n' "$repo" "$issue" "$verdict"
	if [[ "$verdict" == NO_APPROVAL && "$apply" == true ]]; then
		release_retire_moved_request "$repo" "$issue" "$pr" "$head" || return 1
	fi
	[[ "$verdict" == NO_APPROVAL || "$verdict" == STALE_APPROVAL ]] && return 3
	return 1
}

# Persist the policy authority so a later resume pass reports it. A signed
# approval is verified again on resume, so only the policy needs a record.
release_record_merge_authority() {
	local repo="$1" issue="$2" head="$3" authority="$4"
	[[ "$authority" == "standing policy #"* ]] || return 0
	release_comment "$repo" "$issue" "<!-- aidevops:cloudron-release-merge-authority ${head} policy #${authority##*#} -->
Merged exact head ${head} under ${authority}. Publication verification resumes next routine." ||
		printf 'WARN: %s issue %s: merge authority record not written\n' "$repo" "$issue" >&2
	return 0
}

# Cache only wait states, never authority. An unavailable or ambiguous policy
# list disables caching; the normal resolver remains responsible for the verdict.
release_pending_fingerprint() {
	local repo="$1" before="$2" head="$3" policy='' rc=0 updated=''
	updated=$(jq -er '.updated_at | strings | select(length > 0)' <<<"$before") || return 1
	policy=$(release_policy_issue "$repo") || rc=$?
	if [[ "$rc" -eq 2 ]]; then
		policy=none
	elif [[ "$rc" -eq 0 ]]; then
		policy=$(jq -er 'select((.number | numbers) and (.updated_at | strings | length > 0)) | [.number, .updated_at] | @json' <<<"$policy") || return 1
	else
		return 1
	fi
	jq -cn --arg updated "$updated" --arg head "$head" --arg policy "$policy" '{updated:$updated,head:$head,policy:$policy}' || return 1
	return 0
}

release_pending_cache_hit() {
	local repo="$1" issue="$2" pr="$3" head="$4" fingerprint="$5" seconds="$6"
	local file="${HOME}/.aidevops/cache/cloudron-release-approval/${repo//\//--}-${issue}" now='' snapshot=''
	[[ "$seconds" =~ ^[0-9]{1,8}$ && $((10#$seconds)) -gt 0 && -f "$file" ]] || return 1
	now=$(date +%s) || return 1
	jq -e --argjson fingerprint "$fingerprint" --argjson now "$now" --argjson seconds "$((10#$seconds))" \
		'.fingerprint == $fingerprint and (.epoch | numbers) and .epoch <= $now and ($now - .epoch) < $seconds' "$file" >/dev/null 2>&1 || return 1
	# A PR may merge or move without changing the request issue. Never suppress
	# publication resume or moved-head handling on the strength of this cache.
	snapshot=$(release_pr_raw "$repo" "$pr") || return 1
	jq -e --arg head "$head" --arg state open '.state == $state and .merged == false and .head.sha == $head' <<<"$snapshot" >/dev/null || return 1
	return 0
}

release_pending_cache_write() {
	local repo="$1" issue="$2" fingerprint="$3" dir="${HOME}/.aidevops/cache/cloudron-release-approval"
	local file="${dir}/${repo//\//--}-${issue}" temporary='' now=''
	(umask 077; mkdir -p "$dir") || return 1
	temporary=$(mktemp "${dir}/.pending.XXXXXXXX") || return 1
	now=$(date +%s) || { rm -f "$temporary"; return 1; }
	jq -cn --argjson fingerprint "$fingerprint" --argjson epoch "$now" '{fingerprint:$fingerprint,epoch:$epoch}' >"$temporary" &&
		mv -f "$temporary" "$file" || { rm -f "$temporary"; return 1; }
	return 0
}

# Merge an approved open release PR at its exact approved head.
# Returns 0 when merged, 3 while waiting with the hold retained, 1 on failure.
release_merge_approved_pr() {
	local repo="$1" issue="$2" pr="$3" head="$4" authority="$5" checks='' verdict=''
	checks=$(release_checks "$repo" "$pr" "$head") || return 1
	: "$checks"
	# GH#39648: the merge would fail on open review-bot threads (GH#27137).
	# Keep the hold instead of toggling it every run, and queue a response.
	# A remediation push moves the head, which the head-change path handles.
	if ! release_review_threads_clear "$repo" "$pr"; then
		printf '%s issue %s: approved; merge waits for resolved review-bot threads on PR #%s (hold retained)\n' "$repo" "$issue" "$pr"
		release_dispatch_thread_remediation "$repo" "$pr"
		return 3
	fi
	if [[ "$authority" == "$RELEASE_SIGNED_AUTHORITY" ]]; then
		verdict=$(release_verify "$repo" "$issue") || return 1
		[[ "$verdict" == VERIFIED ]] || return 1
	else
		# Re-prove the policy at the exact head immediately before merge.
		release_policy_authorizes "$repo" "$pr" "$head" >/dev/null || return 1
	fi
	gh_pr_edit_safe "$pr" --repo "$repo" --remove-label hold-for-review >/dev/null || return 1
	#aidevops:trust-boundary — retain the signed SHA through readiness gates.
	if ! FULL_LOOP_EXPECTED_PR_HEAD_SHA="$head" "${SCRIPT_DIR}/full-loop-helper.sh" merge "$pr" "$repo" --squash; then
		gh_pr_edit_safe "$pr" --repo "$repo" --add-label hold-for-review >/dev/null || return 1
		return 1
	fi
	return 0
}

# Why the standing policy does not cover this head: the exact NOT_ROUTINE reason
# from cloudron_routine_bump.py or release_policy_authorizes, else the first
# diagnostic line (ignoring approval-verifier and gh-CLI stderr noise). Read-only.
release_not_routine_reason() {
	local repo="$1" pr="$2" head="$3" output='' reason='' filtered=''
	output=$(release_policy_authorizes "$repo" "$pr" "$head" 2>&1 >/dev/null) || true
	# GH#39837: one -e per label command; BSD sed rejects ';' after a label.
	reason=$(printf '%s\n' "$output" | sed -n -e 's/.*\(NOT_ROUTINE: [^)]*\).*/\1/' -e 't found' -e 'd' -e ':found' -e 'p' -e 'q')
	if [[ -z "$reason" ]]; then
		filtered=$(printf '%s\n' "$output" | grep -Ev '^(APPROVAL_REASON:|hint:|    gh event listen|  - )' || true)
		reason="${filtered%%$'\n'*}"
		reason="${reason:0:300}"
	fi
	[[ -n "$reason" ]] || reason='NOT_ROUTINE: no active signed standing policy covers this head'
	printf '%s\n' "$reason"
	return 0
}

# Read-only worker/operator self-check: verify whether an open PR qualifies
# as a routine upstream bump under the repository's active standing policy.
release_check_policy() {
	local repo="$1" pr="$2" snapshot='' head='' number='' reason=''
	[[ "$pr" =~ ^[1-9][0-9]*$ ]] || release_error 'PR number must be a positive integer.' || return 1
	release_authority "$repo" || return 1
	snapshot=$(release_pr "$repo" "$pr") || return 1
	head=$(jq -r '.head.sha' <<<"$snapshot")
	if number=$(release_policy_authorizes "$repo" "$pr" "$head" 2>/dev/null); then
		printf 'ROUTINE_BUMP (standing policy #%s)\n' "$number"
		return 0
	fi
	reason=$(release_not_routine_reason "$repo" "$pr" "$head")
	printf '%s\n' "$reason"
	return 1
}

# Newer open upstream findings than the held PR's own finding, as "#N (fingerprint)".
release_queued_findings() {
	local repo="$1" pr="$2" view='' finding='' own_number='' own_fp='' own_state='' pages='' line='' number='' fp='' out=''
	view=$(gh pr view "$pr" --repo "$repo" --json closingIssuesReferences) || return 0
	finding=$(release_upstream_finding "$repo" "$(jq -c '{issues: [.closingIssuesReferences[].number]}' <<<"$view")") || return 0
	IFS=$'\t' read -r own_number own_fp own_state <<<"$finding"
	pages=$(gh api "repos/${repo}/issues?state=open&labels=type:maintenance&per_page=100" --paginate) || return 0
	while IFS=$'\t' read -r number fp; do
		[[ -n "$number" && "$number" != "$own_number" ]] || continue
		release_finding_newer "$number" "$fp" "$own_number" "$own_fp" || continue
		out="${out}#${number} (${fp#upstream-}) "
	done < <(jq -rs --arg trusted "$RELEASE_TRUSTED_AUTHOR" 'add // [] | .[]
		| select(.pull_request == null and ((.author_association // "") | test($trusted)))
		| ((.body // "") | match("(?m)^<!-- aidevops:cloudron-package-monitor (upstream-(v[0-9]+\\.[0-9]+\\.[0-9]+|commit-[a-f0-9]{40})|secondary-upstream-[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*-[0-9]+\\.[0-9]+\\.[0-9]+) -->$")? | .captures[0].string) as $fp
		| select($fp != null) | [(.number | tostring), $fp] | @tsv' <<<"$pages")
	printf '%s' "$out"
	return 0
}

# GH#39837: GNU date -d first, then BSD (macOS) date -j -f; GitHub
# timestamps are UTC ISO-8601 with a Z suffix.
release_parse_utc_epoch() {
	local ts="$1"
	[[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
	date -u -d "$ts" '+%s' 2>/dev/null ||
		TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%SZ' "$ts" '+%s' 2>/dev/null || return 1
	return 0
}

# One proactive notice per exact head when a non-routine request waits unsigned
# past AIDEVOPS_CLOUDRON_APPROVAL_NOTICE_SECONDS (default 24 h; 0 disables).
# Posted on the held PR, never the request issue, so the signed snapshot of the
# request cannot go stale. Best effort: a failure never blocks the routine.
release_notify_unsigned() {
	local repo="$1" issue="$2" request="$3" pr="$4" head="$5"
	local threshold="${AIDEVOPS_CLOUDRON_APPROVAL_NOTICE_SECONDS:-86400}" created='' now='' age='' verdict='' rc=0
	local marker="<!-- aidevops:cloudron-release-unsigned-notice ${head} -->" comments='' reason='' queued='' advice='' cli=''
	local since='' since_epoch='' request_body=''
	[[ "$threshold" =~ ^[0-9]{1,9}$ && $((10#$threshold)) -gt 0 ]] || return 0
	created=$(printf '%s\n' "$request" | jq -r '.created_at // empty') || return 0
	created=$(release_parse_utc_epoch "$created") || return 0
	request_body=$(printf '%s\n' "$request" | jq -r '.body // ""') || request_body=''
	since=$(release_metadata "$request_body" "$repo" 2>/dev/null | jq -r '.since // empty') || since=''
	if [[ -n "$since" ]] && since_epoch=$(release_parse_utc_epoch "$since") && [[ "$since_epoch" -le "$created" ]]; then
		created="$since_epoch"
	fi
	now=$(date +%s) || return 0
	age=$((now - created))
	[[ "$age" -ge $((10#$threshold)) ]] || return 0
	verdict=$(release_verify "$repo" "$issue") || rc=$?
	#aidevops:trust-boundary — only a plainly unsigned request is nudged; stale or unverifiable ones keep their own path.
	[[ "$rc" -ne 0 && "$verdict" == NO_APPROVAL ]] || return 0
	jq -e --arg head "$head" --arg open_state open '.state == $open_state and .merged == false and .head.sha == $head' \
		<<<"$(release_pr_raw "$repo" "$pr" 2>/dev/null)" >/dev/null 2>&1 || return 0
	comments=$(gh api "repos/${repo}/issues/${pr}/comments?per_page=100" --paginate 2>/dev/null) || return 0
	if jq -se --arg marker "$marker" --arg trusted "$RELEASE_TRUSTED_AUTHOR" \
		'add // [] | any(.[]; ((.author_association // "") | test($trusted)) and (.body | contains($marker)))' <<<"$comments" >/dev/null 2>&1; then
		return 0
	fi
	reason=$(release_not_routine_reason "$repo" "$pr" "$head")
	queued=$(release_queued_findings "$repo" "$pr")
	cli=$(approval_cli_prefix) || cli='sudo aidevops'
	if [[ -n "$queued" ]]; then
		advice="Newer upstream findings are queued behind this request: ${queued}. A superseding PR at the newest upstream that keeps this change would be a better thing to sign."
	else
		advice='No newer upstream findings are queued; signing this request releases the held head.'
	fi
	# shellcheck disable=SC2016 # Markdown backticks, not command substitution.
	printf '%s\nRelease request #%s has waited %s h unsigned and is not covered by the standing policy, so it is not a routine bump.\n\nWhy: %s\n\n%s\n\nTo approve: `%s approve issue %s %s`\n\nThis notice is posted once per PR head and does not alter the request issue or its signature.\n' \
		"$marker" "$issue" "$((age / 3600))" "$reason" "$advice" "$cli" "$issue" "$repo" |
		gh_pr_comment "$pr" --repo "$repo" --body-file - >/dev/null || return 0
	printf '%s issue %s: unsigned-request notice posted on PR #%s\n' "$repo" "$issue" "$pr"
	return 0
}

release_process_issue() {
	local repo="$1" issue="$2" apply="$3"
	local before="" after="" body="" pr="" head="" version="" snapshot="" release_url="" runs="" run_id="" rc=0
	local metadata="" fingerprint="" recheck="${AIDEVOPS_CLOUDRON_APPROVAL_RECHECK_SECONDS:-21600}"
	local run_status="" run_conclusion=""
	before=$(gh api "repos/${repo}/issues/${issue}") || return 1
	jq -e --arg label "$RELEASE_APPROVAL_LABEL" '.state == "open" and any(.labels[]; .name == $label)' <<<"$before" >/dev/null || return 1
	body=$(jq -r '.body' <<<"$before") || return 1
	metadata=$(release_metadata "$body" "$repo") || return 1
	pr=$(jq -r '.pr' <<<"$metadata")
	head=$(jq -r '.head' <<<"$metadata")
	version=$(jq -r '.version' <<<"$metadata")
	if [[ "$apply" == true && "$recheck" =~ ^[0-9]{1,8}$ && $((10#$recheck)) -gt 0 ]]; then
		fingerprint=$(release_pending_fingerprint "$repo" "$before" "$head") || fingerprint=''
		if [[ -n "$fingerprint" ]] && release_pending_cache_hit "$repo" "$issue" "$pr" "$head" "$fingerprint" "$recheck"; then
			printf '%s issue %s: unchanged pending approval; recheck deferred\n' "$repo" "$issue"
			return 0
		fi
	fi
	# A failed or changed evaluation must not revive an older wait record.
	rm -f "${HOME}/.aidevops/cache/cloudron-release-approval/${repo//\//--}-${issue}" || true
	local authority=''
	release_resolve_authority "$repo" "$issue" "$before" "$pr" "$head" "$apply" || rc=$?
	if [[ "$rc" -eq 3 ]]; then
		[[ "$apply" != true ]] || release_notify_unsigned "$repo" "$issue" "$before" "$pr" "$head" || true
		[[ -z "$fingerprint" ]] || release_pending_cache_write "$repo" "$issue" "$fingerprint" || true
		return 0
	fi
	[[ "$rc" -eq 0 ]] || return 1
	authority="$RELEASE_RESOLVED_AUTHORITY"
	after=$(gh api "repos/${repo}/issues/${issue}") || return 1
	[[ "$before" == "$after" ]] || return 1
	local manifest=""
	manifest=$(release_contents "$repo" CloudronManifest.json "$head") || return 1
	jq -e --argjson metadata "$metadata" '.version == $metadata.version and .upstreamVersion == $metadata.upstream' <<<"$manifest" >/dev/null || return 1
	snapshot=$(release_pr "$repo" "$pr") || return 1
	if [[ "$(jq -r '.head.sha' <<<"$snapshot")" != "$head" ]]; then
		if [[ "$apply" == true ]]; then
			local marker="<!-- aidevops:cloudron-release-head-changed ${head} -->" comments=""
			comments=$(gh api "repos/${repo}/issues/${issue}/comments?per_page=100" --paginate) || return 1
			if ! jq -se --arg marker "$marker" 'add | any(.[]; .body | contains($marker))' <<<"$comments" >/dev/null; then
				release_comment "$repo" "$issue" "${marker}
PR head changed after approval. No merge occurred. Update this issue's exact head and verification evidence, then run $(approval_cli_prefix) approve issue ${issue} ${repo} again." || return 1
			fi
		fi
		return 0
	fi
	if [[ "$(jq -r '.state' <<<"$snapshot")" == open ]]; then
		release_publication_preflight "$repo" "$head" || return 1
	fi
	[[ "$apply" == true ]] || {
		printf 'Approved release %s v%s (dry run)\n' "$repo" "$version"
		# GH#39648: report the thread wait an apply run would take (read-only).
		if [[ "$(jq -r '.state' <<<"$snapshot")" == open ]] && ! release_review_threads_clear "$repo" "$pr"; then
			printf '%s issue %s: merge would wait for resolved review-bot threads on PR #%s (dry run)\n' "$repo" "$issue" "$pr"
		fi
		return 0
	}
	if [[ "$(jq -r '.state' <<<"$snapshot")" == open ]]; then
		rc=0
		release_merge_approved_pr "$repo" "$issue" "$pr" "$head" "$authority" || rc=$?
		[[ "$rc" -ne 3 ]] || return 0
		[[ "$rc" -eq 0 ]] || return 1
		snapshot=$(release_pr "$repo" "$pr") || return 1
		release_record_merge_authority "$repo" "$issue" "$head" "$authority"
	fi
	jq -e --arg head "$head" '.merged == true and .head.sha == $head' <<<"$snapshot" >/dev/null || return 1
	# Later invocations resume verification without merging again. GH#35649
	# already owns catalog non-fast-forward recovery and dispatch reconciliation.
	local merge_sha=""
	merge_sha=$(jq -er '.merge_commit_sha' <<<"$snapshot") || return 1
	if ! release_url=$(release_published "$repo" "$version" "$merge_sha" 2>/dev/null); then
		runs=$(gh api "repos/${repo}/actions/workflows/cloudron-catalog-publish.yml/runs?branch=main&per_page=100") || return 1
		run_id=$(jq -r --arg sha "$merge_sha" '[.workflow_runs[] | select(.head_sha == $sha)] | sort_by(.id) | last | .id // empty' <<<"$runs") || return 1
		if [[ -z "$run_id" ]]; then
			printf 'Catalog run not yet visible for %s; retry next routine\n' "$repo"
			return 0
		fi
		# Never block on the run: catalog builds outlast any bounded watch.
		run_status=$(jq -r --arg id "$run_id" '[.workflow_runs[] | select((.id | tostring) == $id)] | first | .status // empty' <<<"$runs") || return 1
		run_conclusion=$(jq -r --arg id "$run_id" '[.workflow_runs[] | select((.id | tostring) == $id)] | first | .conclusion // empty' <<<"$runs") || return 1
		if [[ "$run_status" != completed ]]; then
			printf 'Catalog run %s still running for %s; verification resumes next routine\n' "$run_id" "$repo"
			return 0
		fi
		[[ "$run_conclusion" == success ]] || return 1
		release_url=$(release_published "$repo" "$version" "$merge_sha") || return 1
	fi
	# Close first: a failed close must not leave an approval-significant evidence
	# comment that makes the next attempt stale. No change to snapshot semantics.
	gh issue close "$issue" --repo "$repo" --reason completed || return 1
	release_comment "$repo" "$issue" "Published approved head ${head} (authority: ${authority}): CloudronVersions.json contains ${version}; tag v${version} descends from merge ${merge_sha}; successful catalog run and GitHub release verified: ${release_url}" || return 1
	return 0
}

# Read-only authorization used by every full-loop merge transport while the
# dedicated PR label remains set. No environment variable grants this authority.
release_authorize() {
	local repo="$1" pr="$2" head="$3" issues="" issue="" current="" number=""
	local metadata=""
	local verdict="" rc=0
	release_authority "$repo" || return 1
	issues=$(release_issues "$repo") || return 1
	while IFS= read -r issue; do
		metadata=$(release_metadata "$(jq -r '.body' <<<"$issue")" "$repo") || continue
		jq -e --arg head "$head" --arg pr "$pr" '.head == $head and (.pr | tostring) == $pr' <<<"$metadata" >/dev/null || continue
		number=$(jq -r '.number' <<<"$issue")
		rc=0
		verdict=$(release_verify "$repo" "$number") || rc=$?
		if [[ "$rc" -ne 0 || "$verdict" != VERIFIED ]]; then
			#aidevops:trust-boundary — an unsigned exact-head request may rely on
			# the signed standing policy; stale or unverifiable signatures never do.
			[[ "$rc" -ne 0 && "$verdict" == NO_APPROVAL ]] || return 1
			jq -e --arg trusted "$RELEASE_TRUSTED_AUTHOR" '(.author_association // "") | test($trusted)' <<<"$issue" >/dev/null || return 1
			release_policy_authorizes "$repo" "$pr" "$head" >/dev/null || return 1
		fi
		current=$(release_issue_snapshot "$repo" "$number") || return 1
		jq -e --argjson original "$issue" --arg label "$RELEASE_APPROVAL_LABEL" '.state == "open" and .body == $original.body and any(.labels[]; .name == $label)' <<<"$current" >/dev/null || return 1
		return 0
	done < <(jq -c '.[]' <<<"$issues")
	return 1
}

# GH#37955: does exact head $3 of PR $2 change the CloudronManifest.json
# version against its base branch tip? Returns 0 for a release bump, 1 when it
# is not one, and 2 when the evidence is unavailable (callers fail closed).
release_is_version_bump() {
	local repo="$1" pr="$2" head="$3" manifest_path='CloudronManifest.json'
	local snapshot="" pages="" touched="" base_ref="" head_version="" base_version=""
	snapshot=$(release_pr_raw "$repo" "$pr") || return 2
	jq -e --arg head "$head" '.head.sha == $head' <<<"$snapshot" >/dev/null || return 2
	base_ref=$(jq -er '.base.ref' <<<"$snapshot") || return 2
	# Catalog publication runs on main only; a stacked base cannot publish, and
	# its eventual PR into main is gated here in turn.
	[[ "$base_ref" == main ]] || return 1
	pages=$(gh api "repos/${repo}/pulls/${pr}/files?per_page=100" --paginate) || return 2
	# Malformed pages make jq fail, which is unknown evidence, not "unchanged".
	touched=$(jq -s --arg path "$manifest_path" 'add // [] | any(.[]; .filename == $path or .previous_filename == $path)' <<<"$pages") || return 2
	[[ "$touched" == true ]] || return 1
	head_version=$(release_contents "$repo" "$manifest_path" "$head" | jq -r '.version // ""') || return 2
	base_version=$(release_contents "$repo" "$manifest_path" "$base_ref" | jq -r '.version // ""') || return 2
	[[ -n "$head_version" && -n "$base_version" ]] || return 2
	[[ "$head_version" != "$base_version" ]] || return 1
	# Third field: whether native auto-merge is pending on this PR. Fourth: an
	# independent review hold (hold-for-review without the release label).
	printf '%s %s %s\n' "$base_version" "$head_version" "$(jq -r --arg label "$RELEASE_APPROVAL_LABEL" '
		(if .auto_merge == null then "manual" else "auto" end) + " " +
		(if any(.labels[]?; .name == "hold-for-review") and all(.labels[]?; .name != $label) then "independent" else "none" end)' <<<"$snapshot")"
	return 0
}

# GH#37955: best-effort cancellation of a pending native auto-merge on a PR the
# release gate denies; otherwise GitHub could merge (and publish) once checks
# pass. $3 is "auto"/"manual" from a fresh snapshot; any other value re-reads,
# and unreadable state still attempts cancellation. Never writes under DRY_RUN
# or CLOUDRON_RELEASE_GUARD_READ_ONLY. Always returns 0.
release_cancel_auto_merge() {
	local repo="$1" pr="$2" mode="${3:-}" snapshot=""
	[[ "${DRY_RUN:-0}" != 1 && "${CLOUDRON_RELEASE_GUARD_READ_ONLY:-0}" != 1 ]] || return 0
	if [[ "$mode" != auto && "$mode" != manual ]]; then
		mode=auto
		if snapshot=$(release_pr_raw "$repo" "$pr" 2>/dev/null) &&
			jq -e '.auto_merge == null' <<<"$snapshot" >/dev/null 2>&1; then
			mode=manual
		fi
	fi
	[[ "$mode" == auto ]] || return 0
	gh pr merge "$pr" --repo "$repo" --disable-auto >/dev/null 2>&1 ||
		printf 'WARN: unable to disable native auto-merge on held PR #%s in %s\n' "$pr" "$repo" >&2
	return 0
}

# GH#37955: merge-time release gate for every transport (pulse and full-loop).
# A manifest version change publishes a catalog release on merge, so it needs
# exact-head release authority whether or not a release request was ever made.
# An unauthorized bump is held for the r924 routine (process --apply), which
# requests approval or applies the signed standing policy. Returns 0 to allow.
release_merge_guard() {
	local repo="$1" pr="$2" head="$3" versions="" rc=0 base_version="" head_version="" merge_mode="" review_hold=""
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$pr" =~ ^[1-9][0-9]*$ && "$head" =~ $RELEASE_SHA_PATTERN ]] ||
		release_error 'merge-guard requires owner/repo, a PR number and a full head SHA.' || return 1
	versions=$(release_is_version_bump "$repo" "$pr" "$head") || rc=$?
	read -r base_version head_version merge_mode review_hold <<<"$versions" || true
	[[ "$rc" -ne 1 ]] || return 0
	#aidevops:trust-boundary — unknown evidence never allows a package merge,
	# and must not leave a native auto-merge able to publish either.
	if [[ "$rc" -ne 0 ]]; then
		release_cancel_auto_merge "$repo" "$pr"
		release_error "Unable to determine whether PR #${pr} changes the ${repo} release version; merge blocked."
		return 1
	fi
	release_authorize "$repo" "$pr" "$head" && return 0
	if [[ "$review_hold" == independent ]]; then
		# #aidevops:trust-boundary — labelling would let release processing
		# adopt and later clear another workflow's hold. The PR stays held; the
		# guard re-labels it once that independent hold is resolved.
		printf 'WARN: PR #%s in %s keeps its independent hold-for-review; release hold labels not added\n' "$pr" "$repo" >&2
	elif [[ "${DRY_RUN:-0}" != 1 && "${CLOUDRON_RELEASE_GUARD_READ_ONLY:-0}" != 1 ]]; then
		# Adding holds only narrows merge eligibility; it never grants authority.
		# r924 requests approval for any held same-repository PR (see
		# release_retry_interrupted) or applies the standing policy.
		if ! release_ensure_labels "$repo" ||
			! gh_pr_edit_safe "$pr" --repo "$repo" --add-label "$RELEASE_APPROVAL_LABEL" --add-label hold-for-review >/dev/null; then
			printf 'WARN: unable to apply release hold labels to PR #%s in %s\n' "$pr" "$repo" >&2
		fi
	fi
	release_cancel_auto_merge "$repo" "$pr" "$merge_mode"
	release_error "PR #${pr} changes the ${repo} release version (${base_version} -> ${head_version}) without exact-head release authority; held for the release routine (signed approval or standing release policy)."
	return 1
}

# Held worker PRs: same-repository, non-draft, labelled for release approval.
# Prints a number-sorted array of {number, head, issues}. Fails closed on a
# malformed or possibly truncated page.
release_held_worker_prs() {
	local repo="$1" prs=""
	prs=$(gh pr list --repo "$repo" --state open --label "$RELEASE_APPROVAL_LABEL" \
		--limit "$RELEASE_HELD_PR_LIMIT" \
		--json number,isDraft,isCrossRepository,headRefOid,labels,closingIssuesReferences) || return 1
	jq -ec --arg origin "$RELEASE_WORKER_ORIGIN_LABEL" --argjson limit "$RELEASE_HELD_PR_LIMIT" '
		if type == "array" and length < $limit then
			[.[] | select(.isDraft == false and .isCrossRepository == false
				and any(.labels[]; .name == $origin))
			 | {number, head: .headRefOid, issues: [.closingIssuesReferences[].number]}]
			| sort_by(.number)
		else error("invalid held PR page") end' <<<"$prs" || return 1
	return 0
}

# Print "<issue>\t<fingerprint>\t<state>" for the PR's single package-monitor
# upstream finding. Returns 2 when there is none or more than one, 1 on error.
release_upstream_finding() {
	local repo="$1" pr_json="$2" number='' issue='' finding='' found=''
	while IFS= read -r number; do
		[[ -n "$number" ]] || continue
		[[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
		issue=$(release_issue_snapshot "$repo" "$number") || return 1
		#aidevops:trust-boundary — only a trusted author's exact own-line monitor
		# marker identifies a finding; copied markers on outsider issues never do.
		# Binding the capture drops marker-less issues: capture emits nothing, so
		# an array literal would silently shift .state into the fingerprint slot.
		finding=$(jq -r --arg number "$number" '
			select(.pull_request == null and ((.author_association // "") | test("^(OWNER|MEMBER)$")))
			| ((.body // "") | capture("(?m)^<!-- aidevops:cloudron-package-monitor (?<fp>compatibility-[0-9]+|upstream-(v[0-9]+\\.[0-9]+\\.[0-9]+|commit-[a-f0-9]{40})|secondary-upstream-[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*-[0-9]+\\.[0-9]+\\.[0-9]+) -->$").fp) as $fp
			| [$number, $fp, .state] | @tsv' <<<"$issue") || return 1
		[[ -n "$finding" ]] || continue
		[[ -z "$found" ]] || return 2
		found="$finding"
	done < <(jq -r '.issues[]' <<<"$pr_json")
	[[ -n "$found" ]] || return 2
	printf '%s\n' "$found"
	return 0
}

# Succeeds when semantic version $1 is strictly newer than $2.
release_version_newer() {
	local newer="$1" older="$2"
	[[ "$newer" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$older" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	jq -en --arg newer "$newer" --arg older "$older" \
		'($newer | split(".") | map(tonumber)) > ($older | split(".") | map(tonumber))' >/dev/null || return 1
	return 0
}

# Succeeds when main's manifest already bundles the finding's upstream.
release_finding_on_main() {
	local fingerprint="$1" main_upstream="$2"
	case "$fingerprint" in
	upstream-v*)
		[[ "${fingerprint#upstream-v}" != "$main_upstream" ]] || return 0
		release_version_newer "$main_upstream" "${fingerprint#upstream-v}" || return 1
		;;
	upstream-commit-*)
		[[ ${#main_upstream} -ge 7 && "${fingerprint#upstream-commit-}" == "$main_upstream"* ]] || return 1
		;;
	*) return 1 ;;
	esac
	return 0
}

# Succeeds when finding $1/$2 (number/fingerprint) subsumes finding $3/$4.
release_finding_newer() {
	local new_number="$1" new_fp="$2" old_number="$3" old_fp="$4"
	case "${new_fp}:${old_fp}" in
	upstream-v*:upstream-v*)
		release_version_newer "${new_fp#upstream-v}" "${old_fp#upstream-v}" || return 1
		;;
	upstream-commit-*:upstream-commit-*)
		[[ "$new_fp" != "$old_fp" && "$new_number" -gt "$old_number" ]] || return 1
		;;
	*) return 1 ;;
	esac
	return 0
}

# Print the open approval-request issue numbers whose metadata targets PR $3.
release_requests_for_pr() {
	local repo="$1" issues="$2" pr="$3" issue='' metadata='' numbers=''
	while IFS= read -r issue; do
		[[ -n "$issue" ]] || continue
		metadata=$(release_metadata "$(jq -r '.body // ""' <<<"$issue")" "$repo") || continue
		jq -e --argjson pr "$pr" '.pr == $pr' <<<"$metadata" >/dev/null || continue
		numbers="${numbers}$(jq -r '.number' <<<"$issue") "
	done < <(jq -c '.[]' <<<"$issues")
	printf '%s' "$numbers"
	return 0
}

# Annotate held PRs with their upstream finding and whether main bundles it.
release_held_findings() {
	local repo="$1" held="$2" main_upstream="$3"
	local pr_json='' finding='' rc=0 out='[]' number='' fingerprint='' state='' on_main=false
	while IFS= read -r pr_json; do
		[[ -n "$pr_json" ]] || continue
		rc=0
		finding=$(release_upstream_finding "$repo" "$pr_json") || rc=$?
		[[ "$rc" -ne 1 ]] || return 1
		number='' fingerprint='' state='' on_main=false
		if [[ "$rc" -eq 0 ]]; then
			IFS=$'\t' read -r number fingerprint state <<<"$finding"
			if release_finding_on_main "$fingerprint" "$main_upstream"; then
				on_main=true
			fi
		fi
		out=$(jq -c --argjson pr "$pr_json" --arg number "$number" --arg fp "$fingerprint" \
			--arg state "$state" --argjson on_main "$on_main" \
			'. + [$pr + {finding: $number, fingerprint: $fp, finding_state: $state, on_main: $on_main}]' <<<"$out") || return 1
	done < <(jq -c '.[]' <<<"$held")
	printf '%s\n' "$out"
	return 0
}

# Request approval for a held PR once its checks are terminal-green.
# Returns 0 when requested (or would be, in a dry run), 3 while waiting.
release_request_held() {
	local repo="$1" apply="$2" pr="$3"
	if ! release_checks "$repo" "$pr" >/dev/null 2>&1; then
		printf '%s PR #%s: release approval request waits for terminal-green checks\n' "$repo" "$pr"
		return 3
	fi
	if [[ "$apply" != true ]]; then
		printf '%s PR #%s: would request release approval (dry run)\n' "$repo" "$pr"
		return 0
	fi
	local rc=0
	release_request "$repo" "$pr" || rc=$?
	if [[ "$rc" -eq 3 ]]; then
		# GH#39648: no approval exists yet, so a remediation push costs nothing.
		printf '%s PR #%s: release approval request waits for resolved review-bot threads\n' "$repo" "$pr"
		release_dispatch_thread_remediation "$repo" "$pr"
		return 3
	fi
	if [[ "$rc" -eq 5 ]]; then
		# GH#43603: conflicting (dirty) or already-published version heads wait
		# for a rebase/version bump without churning unsigned approval issues.
		printf '%s PR #%s: release approval request skipped (dirty PR or already-published version)\n' "$repo" "$pr"
		return 3
	fi
	[[ "$rc" -eq 0 ]] || return 1
	return 0
}

# Close one obsolete held bump with its unsigned requests and finding.
# Args: repo apply issues pr head finding finding_state reason
release_supersede_held_pr() {
	local repo="$1" apply="$2" issues="$3" pr="$4" head="$5" finding="$6" finding_state="$7" reason="$8"
	local requests='' request='' verdict='' rc=0 snapshot=''
	requests=$(release_requests_for_pr "$repo" "$issues" "$pr") || return 1
	for request in $requests; do
		rc=0
		verdict=$(release_verify "$repo" "$request") || rc=$?
		#aidevops:trust-boundary — signed, stale or unverifiable approvals are
		# maintainer authority; automation never supersedes them.
		if [[ "$rc" -eq 0 || "$verdict" != NO_APPROVAL ]]; then
			printf '%s PR #%s: retained; approval request #%s is %s\n' "$repo" "$pr" "$request" "${verdict:-unverifiable}"
			return 0
		fi
	done
	if [[ "$apply" != true ]]; then
		printf '%s PR #%s: would supersede (%s) (dry run)\n' "$repo" "$pr" "$reason"
		return 0
	fi
	snapshot=$(release_pr_raw "$repo" "$pr") || return 1
	#aidevops:trust-boundary — re-read before closing: only an unchanged,
	# same-repository, trusted worker PR that is still held may be superseded.
	if ! jq -e --arg repo "$repo" --arg head "$head" --arg approval "$RELEASE_APPROVAL_LABEL" \
		--arg origin "$RELEASE_WORKER_ORIGIN_LABEL" --arg open_state open '
		.state == $open_state and .merged == false and .head.sha == $head
		and .head.repo.full_name == $repo and .base.repo.full_name == $repo
		and ((.author_association // "") | test("^(OWNER|MEMBER)$"))
		and any(.labels[]; .name == $approval) and any(.labels[]; .name == $origin)' <<<"$snapshot" >/dev/null; then
		printf '%s PR #%s: retained; PR changed before supersession\n' "$repo" "$pr"
		return 0
	fi
	# Close before commenting so an interrupted run never repeats a comment.
	for request in $requests; do
		gh issue close "$request" --repo "$repo" --reason 'not planned' >/dev/null || return 1
		release_comment "$repo" "$request" "Superseded: ${reason}. No release was authorized by this unsigned request." || return 1
	done
	if [[ "$finding_state" == open ]]; then
		gh issue close "$finding" --repo "$repo" --reason 'not planned' >/dev/null || return 1
		release_comment "$repo" "$finding" "Superseded: ${reason}. Closed with its unsigned bump PR #${pr}; no release was authorized." || return 1
	fi
	gh_pr_close_safe "$pr" --repo "$repo" >/dev/null || return 1
	printf 'Superseded: %s. This unsigned upstream bump is obsolete; no release was authorized. The branch is retained for audit.\n' "$reason" |
		gh_pr_comment "$pr" --repo "$repo" --body-file - >/dev/null || return 1
	printf '%s PR #%s: superseded (%s)\n' "$repo" "$pr" "$reason"
	return 0
}

# Pick the newest held PR main does not already bundle, and request its approval
# when none is open. Prints "<pr>|<fingerprint>|<finding>|<requested>"; a
# non-whitespace delimiter keeps empty fields (non-upstream PRs) in place.
release_held_target() {
	local repo="$1" apply="$2" issues="$3" entries="$4"
	local target_json='' target='' requests='' requested=false rc=0
	target_json=$(jq -c '[.[] | select(.on_main | not)] | last // empty' <<<"$entries") || return 1
	[[ -n "$target_json" ]] || return 0
	target=$(jq -r '.number' <<<"$target_json")
	requests=$(release_requests_for_pr "$repo" "$issues" "$target") || return 1
	if [[ -n "$requests" ]]; then
		requested=true
	else
		release_request_held "$repo" "$apply" "$target" >&2 || rc=$?
		[[ "$rc" -ne 0 ]] || requested=true
	fi
	jq -r --arg requested "$requested" '[(.number | tostring), .fingerprint, .finding, $requested] | join("|")' <<<"$target_json" || return 1
	# GH#36292: a failed request still reports its unrequested target, so the
	# caller counts the failure yet supersedes PRs main already bundles.
	[[ "$rc" -ne 1 ]] || return 1
	return 0
}

# GH#36268: a worker's release handoff cannot request approval while PR checks
# are pending, and defers to this routine. Request approval for the newest held
# worker PR once its checks pass, then supersede older unsigned upstream bumps
# that main or the requested PR already bundles. Signed approvals, human PRs
# and non-upstream PRs are never superseded.
release_reconcile_held() {
	local repo="$1" apply="$2" issues="$3"
	local held='' main_upstream='' entries='' target_line='' target='' target_fp='' target_finding='' requested=false
	local number='' head='' finding='' fingerprint='' state='' on_main='' reason='' failures=0
	_RELEASE_RECONCILED_PRS=''
	held=$(release_held_worker_prs "$repo") || return 1
	[[ "$(jq 'length' <<<"$held")" -gt 0 ]] || return 0
	_RELEASE_RECONCILED_PRS=$(jq -r '[.[].number | tostring] | " " + join(" ") + " "' <<<"$held") || _RELEASE_RECONCILED_PRS=''
	main_upstream=$(release_contents "$repo" CloudronManifest.json main |
		jq -er '.upstreamVersion | select(type == "string" and length > 0) | ltrimstr("v")') || return 1
	entries=$(release_held_findings "$repo" "$held" "$main_upstream") || return 1
	# A failed request is counted, not fatal: request-independent supersession
	# still runs, while request-dependent supersession waits for a real request.
	target_line=$(release_held_target "$repo" "$apply" "$issues" "$entries") || failures=$((failures + 1))
	[[ -z "$target_line" ]] || IFS='|' read -r target target_fp target_finding requested <<<"$target_line"
	if [[ "$apply" == true && "$requested" == true ]]; then
		# A request created above must be visible to the signed-approval check.
		issues=$(release_issues "$repo") || return 1
	fi
	while IFS='|' read -r number head finding fingerprint state on_main; do
		[[ -n "$number" && "$number" != "$target" && -n "$fingerprint" ]] || continue
		reason=""
		if [[ "$on_main" == true ]]; then
			reason="main already bundles upstream ${main_upstream}"
		elif [[ "$requested" == true && "$number" -lt "$target" && -n "$target_fp" ]] &&
			release_finding_newer "$target_finding" "$target_fp" "$finding" "$fingerprint"; then
			reason="PR #${target} bundles newer ${target_fp#upstream-} (finding #${target_finding})"
		fi
		[[ -n "$reason" ]] || continue
		release_supersede_held_pr "$repo" "$apply" "$issues" "$number" "$head" "$finding" "$state" "$reason" ||
			failures=$((failures + 1))
	done < <(jq -r '.[] | [(.number | tostring), .head, .finding, .fingerprint, .finding_state, (.on_main | tostring)] | join("|")' <<<"$entries")
	[[ "$failures" -eq 0 ]] || return 1
	return 0
}

# Recover interrupted requests beyond the newest worker upstream bump handled
# above (including human-created package PRs). Never rewrite an existing request,
# even if it binds an older head: its signature/re-approval belongs to its owner.
release_retry_interrupted() {
	local repo="$1" apply="$2" prs='' issues='' pr='' requests='' rc=0 failures=0
	prs=$(gh pr list --repo "$repo" --state open --label "$RELEASE_APPROVAL_LABEL" \
		--limit "$RELEASE_HELD_PR_LIMIT" --json number,isDraft,isCrossRepository) || return 1
	jq -e --argjson limit "$RELEASE_HELD_PR_LIMIT" 'type == "array" and length < $limit' <<<"$prs" >/dev/null || return 1
	[[ "$(jq 'length' <<<"$prs")" -gt 0 ]] || return 0
	issues=$(release_issues "$repo") || return 1
	while IFS= read -r pr; do
		[[ -n "$pr" ]] || continue
		# GH#42895: skip worker PRs already evaluated by release_reconcile_held
		# in this pass so checks are not queried and logged twice per cycle.
		[[ "${_RELEASE_RECONCILED_PRS:-}" != *" ${pr} "* ]] || continue
		requests=$(release_requests_for_pr "$repo" "$issues" "$pr") || return 1
		#aidevops:trust-boundary — labels allow requesting approval, never releasing
		# a hold or modifying a signed/stale request for this PR.
		[[ -z "$requests" ]] || continue
		rc=0
		release_request_held "$repo" "$apply" "$pr" || rc=$?
		if [[ "$rc" -eq 0 && "$apply" == true ]]; then
			issues=$(release_issues "$repo") || return 1
		elif [[ "$rc" -ne 0 && "$rc" -ne 3 ]]; then
			failures=$((failures + 1))
		fi
	done < <(jq -r '.[] | select(.isDraft == false and .isCrossRepository == false) | .number' <<<"$prs")
	[[ "$failures" -eq 0 ]] || return 1
	return 0
}

release_process_worker_reserve_allows() {
	[[ "${AIDEVOPS_IGNORE_WORKER_RESERVE:-0}" == "1" ]] && return 0
	if declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1 && ! gh_budget_worker_reserve_allows; then
		printf '[cloudron-release-approval] Deferring background release scan: REST-core worker reserve active\n' >&2
		return 1
	fi
	return 0
}

release_process() {
	local apply="$1" repo_filter="${2:-}" issue_filter="${3:-}"
	local repo="" issues="" issue="" failures=0 repos=""
	# Background scan (no targeted single --issue) defers at the REST-core worker
	# reserve; single-issue operator runs and manual request/authorize/merge-guard
	# commands stay unaffected.
	if [[ -z "$issue_filter" ]]; then
		release_process_worker_reserve_allows || return 0
	fi
	if [[ -n "$repo_filter" ]]; then
		repos="$repo_filter"
	else
		# GH#39145: no registered package is a no-op, not a failure; a missing or
		# malformed registry still fails because jq errors on it.
		repos=$(jq -r '[.initialized_repos[] | select(.app_type == "cloudron-package" and .maintenance != false) | .slug] | unique | .[]' "$REPOS_FILE") || return 1
		if [[ -z "$repos" ]]; then
			printf 'INFO: No registered cloudron-package repositories; nothing to process.\n' >&2
			return 0
		fi
	fi
	while IFS= read -r repo; do
		if [[ -z "$issue_filter" ]] && ! release_process_worker_reserve_allows; then
			break
		fi
		release_authority "$repo" || {
			failures=$((failures + 1))
			continue
		}
		issues=$(release_issues "$repo") || {
			failures=$((failures + 1))
			continue
		}
		while IFS= read -r issue; do
			[[ -n "$issue" ]] || continue
			[[ -z "$issue_filter" || "$issue" == "$issue_filter" ]] || continue
			release_process_issue "$repo" "$issue" "$apply" || failures=$((failures + 1))
		done < <(jq -r '.[].number' <<<"$issues")
		# A single-issue run targets one approval; held-PR reconciliation is repo-wide.
		if [[ -z "$issue_filter" ]]; then
			_RELEASE_RECONCILED_PRS=''
			release_reconcile_held "$repo" "$apply" "$issues" || failures=$((failures + 1))
			release_retry_interrupted "$repo" "$apply" || failures=$((failures + 1))
			_RELEASE_RECONCILED_PRS=''
		fi
	done <<<"$repos"
	[[ "$failures" -eq 0 ]] || return 1
	return 0
}

main() {
	local command="${1:-help}"
	local arg2="${2:-}" arg3="${3:-}" arg4="${4:-}"
	case "$command" in
	authorize)
		[[ $# -eq 4 ]] || return 1
		release_authorize "$arg2" "$arg3" "$arg4" || return 1
		;;
	merge-guard)
		[[ $# -eq 4 ]] || return 1
		release_merge_guard "$arg2" "$arg3" "$arg4" || return 1
		;;
	cancel-auto-merge)
		[[ $# -eq 3 && "$arg2" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$arg3" =~ ^[1-9][0-9]*$ ]] || return 1
		release_cancel_auto_merge "$arg2" "$arg3"
		;;
	request)
		[[ $# -eq 3 ]] || return 1
		release_request "$arg2" "$arg3" || return $?
		;;
	check-policy)
		[[ $# -eq 3 ]] || return 1
		release_check_policy "$arg2" "$arg3" || return $?
		;;
	policy-request)
		[[ $# -ge 2 && "$arg2" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
		local policy_mode=semver policy_upstream='' zero_minor=false base_image_updates=false dry_run=false supersede=false
		shift 2
		while [[ $# -gt 0 ]]; do
			local policy_option="$1" policy_value="${2:-}"
			case "$policy_option" in
			--supersede) [[ "$supersede" == false ]] || return 1; supersede=true; shift ;;
			--zero-minor-routine) [[ "$zero_minor" == false ]] || return 1; zero_minor=true; shift ;;
			--base-image-updates) [[ "$base_image_updates" == false ]] || return 1; base_image_updates=true; shift ;;
			--dry-run) [[ "$dry_run" == false ]] || return 1; dry_run=true; shift ;;
			commits | commits-license-url | release-identity | pins)
				[[ $# -ge 2 && "$policy_mode" == semver ]] || return 1
				policy_mode="$policy_option"; policy_upstream="$policy_value"; shift 2 ;;
			*) return 1 ;;
			esac
		done
		if [[ "$dry_run" == true && "$supersede" == false ]]; then
			release_policy_body "$arg2" 'Dry run only. Create or finalize the policy before signing.' "$policy_mode" "$policy_upstream" "$zero_minor" "$base_image_updates" || return 1
		else
			release_policy_request "$arg2" "$policy_mode" "$policy_upstream" "$zero_minor" "$supersede" "$dry_run" "$base_image_updates" || return 1
		fi
		;;
	process)
		local apply=false repo_filter="" issue_filter=""
		shift
		while [[ $# -gt 0 ]]; do
			local option="$1" value="${2:-}"
			case "$option" in
			--apply)
				apply=true
				shift
				;;
			--repo)
				[[ $# -ge 2 && -z "$repo_filter" ]] || return 1
				repo_filter="$value"
				[[ "$repo_filter" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || release_error 'Repository must be in owner/repo format.' || return 1
				shift 2
				;;
			--issue)
				[[ $# -ge 2 && -z "$issue_filter" ]] || return 1
				issue_filter="$value"
				[[ "$issue_filter" =~ ^[1-9][0-9]*$ ]] || release_error 'Issue number must be a positive integer.' || return 1
				shift 2
				;;
			*) return 1 ;;
			esac
		done
		release_process "$apply" "$repo_filter" "$issue_filter" || return 1
		;;
	help | --help | -h)
		printf 'Usage: cloudron-release-approval-helper.sh request <repo> <pr> | check-policy <repo> <pr> | policy-request <repo> [--zero-minor-routine] [--base-image-updates] [--supersede] [--dry-run] [commits <upstream-owner/repo> | commits-license-url <upstream-owner/repo> | release-identity <upstream-owner/repo:COMMIT_ARG:images-asset> | pins <json: upstream_repository, registry_images, release_checksum, license_version_url, release_identity, secondary_images, catalog_baseline, base_image_updates>] | merge-guard <repo> <pr> <head> | process [--repo owner/repo] [--issue N] [--apply]\n'
		;;
	*) return 1 ;;
	esac
	return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
