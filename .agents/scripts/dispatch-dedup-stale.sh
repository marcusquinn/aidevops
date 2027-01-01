#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# dispatch-dedup-stale.sh — Stale assignment recovery subsystem (GH#15060, t2008)
#
# Extracted from dispatch-dedup-helper.sh (GH#18916) to reduce that file below
# the 2000-line simplification gate.
#
# Sourced by dispatch-dedup-helper.sh. Do NOT invoke directly.
#
# Exports:
#   STALE_ASSIGNMENT_THRESHOLD_SECONDS — configurable staleness window (default 600s)
#   _ts_to_epoch <iso8601>             — portable ISO→epoch conversion
#   _is_stale_assignment <issue> <slug> <assignees>
#   _recover_stale_assignment <issue> <slug> <assignees> <reason>

#######################################
# Configurable staleness threshold (seconds).
# GH#17549: Reduced from 30 min to 10 min to match DISPATCH_COMMENT_MAX_AGE.
# Workers either succeed in ~10 min or crash in ~2 min; 30-min TTL wasted
# 28 min of dispatch capacity per crash.
#######################################
STALE_ASSIGNMENT_THRESHOLD_SECONDS="${STALE_ASSIGNMENT_THRESHOLD_SECONDS:-${DISPATCH_COMMENT_MAX_AGE:-600}}"
# Stale-recovery escalation applies a structural block, never NMR.
_DDS_STRUCTURAL_BLOCK_LABEL="status:blocked"
_DDS_STATUS_BLOCKED="blocked"
_DDS_KIND_DRAFT="draft_checkpoint"
_DDS_KIND_READY="ready"
_DDS_KIND_READY_FAILED="ready_failed"
_DDS_KIND_LINKED_AMBIGUOUS="linked_ambiguous"
_DDS_KIND_DRAFT_SET="draft_checkpoint_set"
_DDS_CLOSING_REFERENCE_PAGE_SIZE=100
STALE_RECOVERY_OPEN_PR_SCAN_LIMIT="${STALE_RECOVERY_OPEN_PR_SCAN_LIMIT:-1000}"
# GH#43948: wall-clock budgets for network reads inside stale assignment checks
# so slow pagination (matching-refs/heads/ on high-branch repos or 2,200+ comment
# threads) fails closed cleanly instead of exhausting the 600s/1200s timeout.
STALE_BRANCH_REFS_TIMEOUT_SECONDS="${STALE_BRANCH_REFS_TIMEOUT_SECONDS:-45}"
STALE_OPEN_PR_TIMEOUT_SECONDS="${STALE_OPEN_PR_TIMEOUT_SECONDS:-45}"
STALE_COMMENTS_FETCH_TIMEOUT_SECONDS="${STALE_COMMENTS_FETCH_TIMEOUT_SECONDS:-60}"
STALE_COMMENTS_FRESH_TIMEOUT_SECONDS="${STALE_COMMENTS_FRESH_TIMEOUT_SECONDS:-60}"

# GH#34008: share the exact orphan-recovery `For #N` draft linkage rule with
# the continuation target predicates instead of re-deriving it here.
_DDS_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_DDS_SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]] && _DDS_SCRIPT_DIR="."
# shellcheck source=pr-checkpoint-target-lib.sh
source "${_DDS_SCRIPT_DIR}/pr-checkpoint-target-lib.sh"
# shellcheck source=dispatch-claim-trust.sh
source "${_DDS_SCRIPT_DIR}/dispatch-claim-trust.sh"
# GH#43085: shared per-attempt comment-thread snapshot.
# shellcheck source=dispatch-comment-thread.sh
source "${_DDS_SCRIPT_DIR}/dispatch-comment-thread.sh"
unset _DDS_SCRIPT_DIR

#######################################
# t2132: Separate threshold for interactive claims.
# Interactive sessions routinely go 30-60+ minutes between actions on an issue
# (writing briefs, reading code, thinking). The default 600s threshold designed
# for headless workers was stripping interactive claims after 10 minutes.
# Default: 7200s (2 hours).
#######################################
INTERACTIVE_STALE_THRESHOLD_SECONDS="${INTERACTIVE_STALE_THRESHOLD_SECONDS:-7200}"
# A verified, exclusively owned interactive claim can remain locally active
# without GitHub writes for hours (GH#33234). Other assignments retain their
# existing thresholds, including the 600s headless worker lease.
INTERACTIVE_CLAIM_STALE_THRESHOLD_SECONDS="${INTERACTIVE_CLAIM_STALE_THRESHOLD_SECONDS:-21600}"

#######################################
# Convert ISO 8601 timestamp to epoch seconds
# Handles both "2026-03-31T23:59:07Z" and "2026-03-31T23:59:07+00:00" formats.
# Bash 3.2 compatible (no date -d on macOS).
# Args: $1 = ISO timestamp
# Returns: epoch seconds on stdout
#######################################
_ts_to_epoch() {
	local ts="$1"
	# macOS date -j -f parses a formatted date string
	if [[ "$(uname)" == "Darwin" ]]; then
		# Strip trailing Z or timezone offset for macOS date parsing
		local clean_ts="${ts%%Z*}"
		clean_ts="${clean_ts%%+*}"
		# GH#17699: TZ=UTC is critical — without it, macOS date interprets
		# the input as local time, making UTC timestamps appear TZ-offset
		# seconds older than they are (e.g. BST/UTC+1 = 3600s too old).
		TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%S" "$clean_ts" "+%s" 2>/dev/null || echo "0"
	else
		date -d "$ts" "+%s" 2>/dev/null || echo "0"
	fi
	return 0
}

#######################################
# Load the stale-recovery escalation threshold from config (default 2).
# Sources .agents/configs/dispatch-stale-recovery.conf if present.
# Output: integer threshold on stdout
#######################################
_stale_recovery_load_threshold() {
	# SCRIPT_DIR is set by the sourcing file (dispatch-dedup-helper.sh)
	local _stale_conf="${SCRIPT_DIR}/../configs/dispatch-stale-recovery.conf"
	if [[ -f "$_stale_conf" ]]; then
		# shellcheck source=/dev/null
		source "$_stale_conf"
	fi
	printf '%s' "${STALE_RECOVERY_THRESHOLD:-2}"
	return 0
}

#######################################
# Count stale-recovery ticks since the latest maintainer release on an issue
# (cross-runner counter). Fails open: returns 0 on gh failure.
# Args: $1 = issue number, $2 = repo slug
# Output: integer count on stdout
#######################################
_stale_recovery_count_ticks() {
	local issue_number="$1"
	local repo_slug="$2"
	local _comments_pages _prior_ticks
	_comments_pages=$(_stale_recovery_fetch_comments_pages "$issue_number" "$repo_slug") || _comments_pages=""
	if [[ -z "$_comments_pages" ]]; then
		printf '0'
		return 0
	fi
	_prior_ticks=$(_stale_recovery_count_ticks_from_pages "$_comments_pages") || _prior_ticks=0
	[[ "$_prior_ticks" =~ ^[0-9]+$ ]] || _prior_ticks=0
	printf '%s' "$_prior_ticks"
	return 0
}

#######################################
# Run a read command with a wall-clock limit (GH#43948).
# Uses timeout_sec when loaded, otherwise timeout/gtimeout. Shell function stubs
# (used in unit tests) cannot be exec'd by external timeout binaries and are run
# directly.
# Args: $1 = timeout seconds, remaining = command and args
# Returns: command exit status (124 on timeout)
#######################################
_stale_run_bounded() {
	local secs="$1"
	shift
	local cmd="${1:-}" rc=0
	[[ "$secs" =~ ^[1-9][0-9]*$ ]] || secs=45
	if declare -F "$cmd" >/dev/null 2>&1; then
		"$@" || rc=$?
		return "$rc"
	fi
	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec "$secs" "$@" || rc=$?
	elif command -v timeout >/dev/null 2>&1; then
		timeout "$secs" "$@" || rc=$?
	elif command -v gtimeout >/dev/null 2>&1; then
		gtimeout "$secs" "$@" || rc=$?
	else
		"$@" || rc=$?
	fi
	return "$rc"
}

_stale_fetch_comments_bounded() {
	local issue_number="$1"
	local repo_slug="$2"
	local timeout_secs="$3"
	_stale_run_bounded "$timeout_secs" \
		gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
		--method GET -f per_page=100 --paginate --slurp 2>/dev/null
	return $?
}

#######################################
# GH#43948: per-sub-stage timing inside dedup.layer6.stale_check.
# Reuses _is_assigned_timed when loaded (recording dedup.layer6.stale_check.<name>
# in dispatch-stages.tsv only under an active dispatcher stage context), or falls
# back to _ds_substage_run when dispatch-stage-instrument.sh is loaded directly.
# Runs in the current shell so stdout, exit status and globals pass through.
# Locals use a _sct_ prefix to avoid shadowing caller-scoped variables.
# Args: sub-stage name, command and arguments
#######################################
_stale_check_timed() {
	local _sct_name="$1"
	shift
	local _sct_rc=0
	if declare -F _is_assigned_timed >/dev/null 2>&1; then
		_is_assigned_timed "stale_check.${_sct_name}" "$@" || _sct_rc=$?
		return "$_sct_rc"
	fi
	if [[ "${AIDEVOPS_DISPATCH_STAGE_ISSUE:-}" =~ ^[0-9]+$ && -n "${AIDEVOPS_DISPATCH_STAGE_REPO:-}" ]] \
		&& declare -F _ds_substage_run >/dev/null 2>&1; then
		_ds_substage_run "dedup.layer6.stale_check.${_sct_name}" "$@" || _sct_rc=$?
		return "$_sct_rc"
	fi
	"$@" || _sct_rc=$?
	return "$_sct_rc"
}

#######################################
# Fetch issue comments as one slurped JSON document.
# GH#43085: reads share the dispatch attempt's comment snapshot; pass "fresh"
# for rechecks immediately before a takeover or escalation mutation.
# GH#43948: uncached and fresh reads are wall-clock bounded so slow pagination
# fails closed instead of exhausting the candidate timeout.
# Args: $1 = issue number, $2 = repo slug, $3 = optional "fresh"
# Output: slurped comments pages JSON, or empty on gh failure
#######################################
_stale_recovery_fetch_comments_pages() {
	local issue_number="$1"
	local repo_slug="$2"
	local mode="${3:-}"
	local pages="" rc=0
	if [[ "$mode" == "fresh" ]]; then
		pages=$(_stale_fetch_comments_bounded "$issue_number" "$repo_slug" "$STALE_COMMENTS_FRESH_TIMEOUT_SECONDS") || rc=$?
	elif dispatch_comment_thread_active "$repo_slug" "$issue_number"; then
		pages=$(dispatch_comment_thread_fetch "$repo_slug" "$issue_number" 2>/dev/null) || rc=$?
	else
		pages=$(_stale_fetch_comments_bounded "$issue_number" "$repo_slug" "$STALE_COMMENTS_FETCH_TIMEOUT_SECONDS") || rc=$?
	fi
	# A failed paginated request can leave partial stdout; emit nothing then.
	if [[ "$rc" -eq 0 ]]; then
		printf '%s' "$pages"
	fi
	return 0
}

#######################################
# GH#43948: reuse the comment pages already fetched by _is_stale_assignment_evaluate
# when entering _recover_stale_assignment in the same attempt; otherwise fetch.
# Args: $1 = issue number, $2 = repo slug
# Output: slurped comments pages JSON
#######################################
_stale_recovery_load_comments_pages() {
	local issue_number="$1"
	local repo_slug="$2"
	if [[ -n "${_STALE_EVAL_COMMENTS_PAGES_FILE:-}" && -s "$_STALE_EVAL_COMMENTS_PAGES_FILE" \
		&& ! -L "$_STALE_EVAL_COMMENTS_PAGES_FILE" \
		&& "${_STALE_EVAL_COMMENTS_KEY:-}" == "${repo_slug}#${issue_number}" ]]; then
		cat "$_STALE_EVAL_COMMENTS_PAGES_FILE" 2>/dev/null && return 0
	fi
	_stale_recovery_fetch_comments_pages "$issue_number" "$repo_slug"
	return 0
}

_STALE_RECOVERY_RELEASE_MARKER='<!-- stale-recovery-release:verified -->'
_STALE_RECOVERY_PROGRESS_MARKER='<!-- stale-recovery-progress:merged-pr -->'

# Tick state after the latest trusted release marker. Numeric ticks count
# each. GH#40027: launch-failure ticks count once per runner, because one
# runner's failing launch path says nothing about the issue. A merged-PR
# progress marker restarts the count at its own tick.
# shellcheck disable=SC2016 # jq program text, not shell expansion.
_STALE_RECOVERY_JQ_TICK_STATE='
	def text: .body // "";
	def launch_failure_runner:
		first(text | capture("<!-- stale-recovery-tick:launch-failure runner=(?<r>[A-Za-z0-9][A-Za-z0-9-]*(\\[bot\\])?) -->") | .r) // "";
	def numeric_tick: text | test("<!-- stale-recovery-tick:[1-9]");
	def maintainer: any(.author_association | strings; test("^(OWNER|MEMBER)$"));
	([.[] | .[]?] | sort_by(.created_at, .id))
	| reduce .[] as $comment ({ticks: 0, runners: []};
		($comment | text) as $body
		| ($comment | launch_failure_runner) as $runner
		| if ($body | contains($release_marker)) and ($comment | maintainer) then {ticks: 0, runners: []}
		elif ($body | contains($progress_marker)) and ($comment | numeric_tick) then {ticks: 1, runners: []}
		elif ($body | contains($progress_marker)) and $runner != "" then {ticks: 0, runners: [$runner]}
		elif ($comment | numeric_tick) and (($body | contains("reset")) | not) then .ticks += 1
		elif $runner != "" then .runners = ((.runners + [$runner]) | unique)
		else . end)
'

#######################################
# Count stale recovery ticks after the latest trusted release marker.
# Args: $1 = slurped comments pages JSON
# Output: integer tick count
#######################################
_stale_recovery_count_ticks_from_pages() {
	local comments_pages="$1"
	local prior_ticks
	prior_ticks=$(printf '%s' "$comments_pages" | jq \
		--arg release_marker "$_STALE_RECOVERY_RELEASE_MARKER" \
		--arg progress_marker "$_STALE_RECOVERY_PROGRESS_MARKER" \
		"${_STALE_RECOVERY_JQ_TICK_STATE}"' | .ticks + (.runners | length)' \
		2>/dev/null) || prior_ticks=0
	[[ "$prior_ticks" =~ ^[0-9]+$ ]] || prior_ticks=0
	printf '%s' "$prior_ticks"
	return 0
}

#######################################
# GH#40027: true when a launch-failure tick for this runner already counts
# toward the current threshold window.
# Args: $1 = slurped comments pages JSON, $2 = runner login
#######################################
_stale_recovery_launch_failure_counted_from_pages() {
	local comments_pages="$1"
	local runner="$2"
	[[ -n "$runner" ]] || return 1
	printf '%s' "$comments_pages" | jq -e \
		--arg release_marker "$_STALE_RECOVERY_RELEASE_MARKER" \
		--arg progress_marker "$_STALE_RECOVERY_PROGRESS_MARKER" --arg runner "$runner" \
		"${_STALE_RECOVERY_JQ_TICK_STATE}"' | .runners | index($runner) != null' >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# GH#40027: name the runner whose latest dispatch claim never launched.
# Prints the login when the newest claim (dispatch or interactive) is a leased
# DISPATCH_CLAIM authored by its own runner= login, that runner is one of the
# stale assignees, and the same login posted no later DISPATCH_LEASE
# phase=ready for that lease. A ready lease is what protects a running worker
# from stale recovery, so its absence means the worker never started.
# Prints nothing for interactive claims, legacy claims without a lease, or any
# shape doubt, which keeps ordinary counting.
# Args: $1 = slurped comments pages JSON, $2 = stale assignees (comma-separated)
# Output: runner login or empty
#######################################
_stale_recovery_launch_failure_runner_from_pages() {
	local comments_pages="$1"
	local stale_assignees="$2"
	local runner=""
	# shellcheck disable=SC2016 # jq program text, not shell expansion.
	runner=$(printf '%s' "$comments_pages" | jq -r --arg assignees "$stale_assignees" '
		def field($name): first(capture("(^|[[:space:]])" + $name + "=(?<v>[^[:space:]]+)") | .v) // "";
		def login: .user.login // .author // "";
		def text: .body // "";
		def lines: text | split("\n")[];
		def claim_event: text | test("(^|\n)(DISPATCH_CLAIM nonce=|(> )?Interactive session claimed)");
		def trusted_writer: any(.author_association | strings; test("^(OWNER|MEMBER|COLLABORATOR)$"));
		([.[] | .[]?] | sort_by(.created_at, .id)) as $c
		| ($assignees | split(",") | map(select(. != ""))) as $stale
		| ([$c | to_entries[] | select(.value | claim_event)] | last) as $latest
		| select($latest != null)
		| [$latest.value | lines | select(startswith("DISPATCH_CLAIM nonce="))] as $claim_lines
		| select(($claim_lines | length) == 1)
		| $claim_lines[0] as $line
		| ($line | field("runner")) as $runner
		| ($line | field("lease_token")) as $token
		| ($line | field("device")) as $device
		| ($line | field("session")) as $session
		| select($runner != "" and $token != "" and $device != "" and $session != "")
		#aidevops:trust-boundary -- only trusted comments by the claim runner describe its launch.
		| select(($latest.value | login) == $runner and ($latest.value | trusted_writer))
		| select($stale | index($runner) != null)
		| select(any($c[($latest.key + 1):][]; login == $runner and any(lines;
			startswith("DISPATCH_LEASE phase=ready ") and field("lease_token") == $token and
			field("device") == $device and field("session") == $session)) | not)
		| $runner' 2>/dev/null) || runner=""
	[[ "$runner" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$ ]] || runner=""
	printf '%s' "$runner"
	return 0
}

#######################################
# Find the latest stale-recovery tick timestamp in slurped GitHub comments.
# Numeric ticks win over launch-failure ticks: a launch-failure cursor is newer
# than a merged partial PR that landed after the numeric tick (GH#42304).
# Args: $1 = slurped comments pages JSON
# Output: ISO timestamp or empty
#######################################
_stale_recovery_latest_tick_ts_from_pages() {
	local comments_pages="$1"
	printf '%s' "$comments_pages" | jq -r '
		[.[] | .[]? | select(.body // "" | test("<!-- stale-recovery-tick:([1-9]|launch-failure )"))] as $ticks
		| ([$ticks[] | select(.body | test("<!-- stale-recovery-tick:[1-9]"))]) as $numeric
		| (if ($numeric | length) > 0 then $numeric else $ticks end)
		| sort_by(.created_at, .id) | last
		| if . == null then empty else
			(.body // "" | capture("<!-- stale-recovery-checked-through:(?<ts>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) -->")? | .ts) // .created_at // empty
		end
	' 2>/dev/null || true
	return 0
}

#######################################
# GH#40882: merged-PR lookup lower bound = the earlier non-empty of the last
# tick timestamp and the latest claim timestamp (ISO-8601 UTC sorts lexically).
# Args: $1 = last tick ts (may be empty), $2 = latest dispatch ts (may be empty)
# Output: ISO timestamp or empty when both are unknown
#######################################
_stale_recovery_progress_since() {
	local tick_ts="${1:-}"
	local dispatch_ts="${2:-}"
	if [[ -z "$tick_ts" ]]; then
		printf '%s' "$dispatch_ts"
	elif [[ -z "$dispatch_ts" || "$tick_ts" < "$dispatch_ts" ]]; then
		printf '%s' "$tick_ts"
	else
		printf '%s' "$dispatch_ts"
	fi
	return 0
}

#######################################
# Merged-PR progress check for the stale-recovery counter (GH#40759, GH#40882).
# Args: $1 = issue number, $2 = repo slug, $3 = lookup lower bound,
#   $4 = slurped comments pages JSON
# Sets: _STALE_RECOVERY_MERGED_PR, _STALE_RECOVERY_LOOKUP_MARKER
# Returns: 1 when evidence is incomplete (caller must preserve the assignment)
#######################################
_stale_recovery_check_merged_progress() {
	local issue_number="$1"
	local repo_slug="$2"
	local since_ts="$3"
	local comments_pages="$4"
	local _merged_lookup="" _fallback=""
	if [[ -z "$since_ts" ]]; then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — no tick or claim timestamp for merged PR lookup; preserving assignment\n' \
			"$issue_number" "$repo_slug"
		return 1
	fi
	if ! _merged_lookup=$(_stale_recovery_find_merged_pr_since "$issue_number" "$repo_slug" "$since_ts" stats); then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — merged PR lookup incomplete; preserving assignment\n' \
			"$issue_number" "$repo_slug"
		return 1
	fi
	_stale_recovery_parse_merged_lookup "$_merged_lookup"
	_STALE_RECOVERY_MERGED_PR="$_STALE_RECOVERY_LOOKUP_PR"
	[[ "$_STALE_RECOVERY_MERGED_PR" =~ ^[0-9]+$ ]] || _STALE_RECOVERY_MERGED_PR=""
	# GH#40759: an empty search is not proof of no progress; cross-check.
	if [[ -z "$_STALE_RECOVERY_MERGED_PR" ]]; then
		if ! _fallback=$(_stale_recovery_progress_fallback "$issue_number" "$repo_slug" "$since_ts" "$comments_pages"); then
			printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — merged PR search empty and timeline cross-check failed; preserving assignment\n' \
				"$issue_number" "$repo_slug"
			return 1
		fi
		[[ -z "$_fallback" ]] || _STALE_RECOVERY_MERGED_PR="${_fallback#* }"
	fi
	_STALE_RECOVERY_LOOKUP_MARKER=$(_stale_recovery_lookup_marker "$since_ts" "${_fallback:-none}")
	return 0
}

_STALE_RECOVERY_LOOKUP_UNKNOWN="unknown"

# A PR body line that references the issue: For/Ref/Resolves #N or slug#N.
# shellcheck disable=SC2016 # jq program text, not shell expansion.
_STALE_RECOVERY_JQ_REF_DEFS='
	def refs_issue($n; $slug):
		ascii_downcase | test("\\b(for|ref|refs|resolves|closes|fixes|close|fix|resolve):?\\s+(" + ($slug | gsub("[.]"; "[.]")) + ")?#" + $n + "\\b");
'

#######################################
# Find a merged PR referencing the issue (For/Ref/Resolves #N) merged after
# a timestamp. A merged partial PR is productive progress, not a no-PR stall,
# so it must break the consecutive stale-recovery count.
# Args: $1 = issue number, $2 = repo slug, $3 = ISO timestamp lower bound,
#   $4 = "stats" to print "match=<pr> count=<n> matched=<m>" (GH#40759)
# Output: merged PR number or empty (or the stats line)
# Returns: 1 when the lookup failed or hit the result cap (incomplete), so the
#   caller must not escalate on it; 0 on a complete search (match or none).
#######################################
_stale_recovery_find_merged_pr_since() {
	local issue_number="$1"
	local repo_slug="$2"
	local since_ts="$3"
	local mode="${4:-}"
	# gh paginates the search results up to GitHub's 1000-result search bound.
	local _limit=1000 _json="" _count="" _slug_lc="" _result="" _match="" _matched=""
	if [[ -z "$since_ts" ]]; then
		[[ "$mode" != "stats" ]] || printf 'match= count=skipped matched=skipped'
		return 0
	fi
	_slug_lc=$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')
	_json=$(_stale_run_bounded "$STALE_OPEN_PR_TIMEOUT_SECONDS" gh pr list --repo "$repo_slug" --state merged --limit "$_limit" \
		--search "${issue_number} in:body merged:>=${since_ts}" \
		--json number,body,mergedAt 2>/dev/null) || return 1
	_count=$(printf '%s' "$_json" | jq -er 'length' 2>/dev/null) || return 1
	_result=$(printf '%s' "$_json" | jq -r \
		--arg n "$issue_number" --arg since "$since_ts" --arg slug "$_slug_lc" "${_STALE_RECOVERY_JQ_REF_DEFS}"'
		[.[]? | select((.mergedAt // "") >= $since)
			| select(.body // "" | refs_issue($n; $slug))]
		| "\(length) \(sort_by(.mergedAt) | last | .number // "")"
	' 2>/dev/null) || return 1
	_matched="${_result%% *}"
	_match="${_result#* }"
	[[ "$_matched" =~ ^[0-9]+$ ]] || return 1
	[[ -n "$_match" || "$_count" -lt "$_limit" ]] || return 1
	if [[ "$mode" == "stats" ]]; then
		printf 'match=%s count=%s matched=%s' "$_match" "$_count" "$_matched"
	else
		printf '%s' "$_match"
	fi
	return 0
}

#######################################
# Parse _stale_recovery_find_merged_pr_since output into globals (GH#40759).
# Accepts the stats line or a bare PR number (legacy callers and test stubs).
# Args: $1 = lookup output
# Sets: _STALE_RECOVERY_LOOKUP_PR, _STALE_RECOVERY_LOOKUP_COUNT,
#   _STALE_RECOVERY_LOOKUP_MATCHED
#######################################
_stale_recovery_parse_merged_lookup() {
	local lookup="$1"
	_STALE_RECOVERY_LOOKUP_PR=""
	_STALE_RECOVERY_LOOKUP_COUNT="$_STALE_RECOVERY_LOOKUP_UNKNOWN"
	_STALE_RECOVERY_LOOKUP_MATCHED="$_STALE_RECOVERY_LOOKUP_UNKNOWN"
	if [[ "$lookup" =~ ^[0-9]+$ ]]; then
		_STALE_RECOVERY_LOOKUP_PR="$lookup"
		return 0
	fi
	[[ "$lookup" =~ (^|[[:space:]])match=([0-9]*)([[:space:]]|$) ]] && _STALE_RECOVERY_LOOKUP_PR="${BASH_REMATCH[2]}"
	[[ "$lookup" =~ (^|[[:space:]])count=([a-z0-9]+)([[:space:]]|$) ]] && _STALE_RECOVERY_LOOKUP_COUNT="${BASH_REMATCH[2]}"
	[[ "$lookup" =~ (^|[[:space:]])matched=([a-z0-9]+)([[:space:]]|$) ]] && _STALE_RECOVERY_LOOKUP_MATCHED="${BASH_REMATCH[2]}"
	return 0
}

#######################################
# GH#40759: find merge progress in trusted comment markers posted after a
# timestamp. A merged-PR search can exit 0 with [] (rate limits, routing,
# index lag); these markers come from the merge and worker-release paths.
# Args: $1 = slurped comments pages JSON, $2 = ISO timestamp lower bound
# Output: PR number from the newest marker, or empty
#######################################
_stale_recovery_merged_marker_pr_since() {
	local comments_pages="$1"
	local since_ts="$2"
	[[ -n "$comments_pages" && -n "$since_ts" ]] || return 0
	# shellcheck disable=SC2016 # jq program text, not shell expansion.
	printf '%s' "$comments_pages" | jq -r --arg since "$since_ts" '
		def text: .body // "";
		#aidevops:trust-boundary -- only write-authorized authors can credit merge progress.
		def trusted: any(.author_association | strings; test("^(OWNER|MEMBER|COLLABORATOR)$"));
		def marker_pr:
			(text | [scan("<!-- (?:PARTIAL_PARENT_CLOSEOUT|COMPLETION_CHECK):PR#([0-9]+) -->") | .[0]]
				+ [scan("<!-- aidevops:ops kind=merged-partial-continuation pr=([0-9]+) -->") | .[0]]
				+ (if test("worker_merged_partial_no_progress") then []
					else [scan("(?m)^MERGED_PARTIAL_DELIVERY key=([0-9]+):") | .[0]] end))
			| last // empty;
		def marker_ts:
			if (text | contains("<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->")) then
				(.updated_at // .created_at // "")
			else
				(.created_at // "")
			end;
		[.[] | .[]? | select(trusted and (marker_ts >= $since))
			| {ts: marker_ts, id, pr: marker_pr}]
		| sort_by(.ts, .id) | last | .pr // empty
	' 2>/dev/null || true
	return 0
}

#######################################
# GH#40759: find a merged same-repo PR that references the issue through the
# issue timeline (cross-referenced events), independent of the search index.
# Args: $1 = issue number, $2 = repo slug, $3 = ISO timestamp lower bound
# Output: merged PR number or empty
# Returns: 1 when the timeline read failed
#######################################
_stale_recovery_timeline_merged_pr_since() {
	local issue_number="$1"
	local repo_slug="$2"
	local since_ts="$3"
	local _slug_lc="" _pages=""
	[[ -n "$since_ts" ]] || return 0
	_slug_lc=$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')
	_pages=$(_stale_run_bounded "$STALE_OPEN_PR_TIMEOUT_SECONDS" gh api "repos/${repo_slug}/issues/${issue_number}/timeline?per_page=100" \
		--paginate --slurp 2>/dev/null) || return 1
	printf '%s' "$_pages" | jq -er --arg n "$issue_number" --arg since "$since_ts" \
		--arg slug "$_slug_lc" "${_STALE_RECOVERY_JQ_REF_DEFS}"'
		def repo_name: (.repository.full_name // (.repository_url // "" | sub("^.*/repos/"; ""))) | ascii_downcase;
		[.[] | .[]? | select(.event == "cross-referenced") | .source.issue // empty
			| select((.pull_request.merged_at // "") >= $since and (.pull_request.merged_at // "") != "")
			| select(repo_name == $slug)
			| select(.body // "" | refs_issue($n; $slug))]
		| sort_by(.pull_request.merged_at) | last | (.number // "" | tostring)
	' 2>/dev/null || return 1
	return 0
}

#######################################
# GH#40759: second-source merge progress check for an empty merged-PR search.
# Args: $1 = issue number, $2 = repo slug, $3 = ISO lower bound,
#   $4 = slurped comments pages JSON
# Output: "<source> <pr>" (source: marker|timeline) or empty
# Returns: 1 when no marker exists and the timeline read failed
#######################################
_stale_recovery_progress_fallback() {
	local issue_number="$1"
	local repo_slug="$2"
	local since_ts="$3"
	local comments_pages="$4"
	local pr=""
	[[ -n "$since_ts" ]] || return 0
	pr=$(_stale_recovery_merged_marker_pr_since "$comments_pages" "$since_ts")
	if [[ "$pr" =~ ^[0-9]+$ ]]; then
		printf 'marker %s' "$pr"
		return 0
	fi
	pr=$(_stale_recovery_timeline_merged_pr_since "$issue_number" "$repo_slug" "$since_ts") || return 1
	[[ "$pr" =~ ^[0-9]+$ ]] || return 0
	printf 'timeline %s' "$pr"
	return 0
}

#######################################
# GH#40759: diagnosable audit marker for the merged-PR lookup.
# Args: $1 = since, $2 = fallback source/PR description (or "none")
#######################################
_stale_recovery_lookup_marker() {
	local since_ts="$1"
	local fallback="${2:-none}"
	printf '<!-- stale-recovery-merged-lookup since=%s count=%s matched=%s pr=%s fallback=%s -->' \
		"${since_ts:-none}" "${_STALE_RECOVERY_LOOKUP_COUNT:-$_STALE_RECOVERY_LOOKUP_UNKNOWN}" \
		"${_STALE_RECOVERY_LOOKUP_MATCHED:-$_STALE_RECOVERY_LOOKUP_UNKNOWN}" \
		"${_STALE_RECOVERY_LOOKUP_PR:-none}" "${fallback// /:}"
	return 0
}

#######################################
# Find the latest dispatch/claim timestamp in slurped GitHub comments.
# GitHub comments remain the multi-user/multi-machine coordination source.
# Args: $1 = slurped comments pages JSON
# Output: ISO timestamp or empty
#######################################
_stale_recovery_latest_dispatch_ts_from_pages() {
	local comments_pages="$1"
	printf '%s' "$comments_pages" | jq -r '
		[
			.[] | .[]?
			| select((.body // "") | test("Dispatching worker|DISPATCH_CLAIM|Worker \\(PID|Interactive session claimed"; "i"))
		] | sort_by(.created_at) | last | .created_at // empty
	' 2>/dev/null || true
	return 0
}

_stale_recovery_final_evidence_recheck() {
	local issue_number="$1"
	local repo_slug="$2"
	local expected_dispatch_ts="$3"
	local recheck_branches="${4:-false}"
	local pages="" latest_dispatch_ts="" now_epoch=""
	pages=$(_stale_recovery_fetch_comments_pages "$issue_number" "$repo_slug" fresh)
	[[ -n "$pages" ]] || return 1
	latest_dispatch_ts=$(_stale_recovery_latest_dispatch_ts_from_pages "$pages")
	[[ "$latest_dispatch_ts" == "$expected_dispatch_ts" ]] || return 1
	now_epoch=$(date +%s)
	local comments="" claims="" parsed="" permission_trusted_authors=""
	comments=$(printf '%s' "$pages" | jq -c '[.[] | .[]?]' 2>/dev/null) || return 1
	permission_trusted_authors=$(_claim_permission_trusted_authors "$comments" "$repo_slug") || return 1
	claims=$(printf '%s' "$comments" | jq -c '[.[] | select((.body // "") | contains("DISPATCH_CLAIM nonce="))]' 2>/dev/null) || return 1
	parsed=$(printf '%s\n%s\n' "$claims" "$comments" | jq -nc --argjson now "$now_epoch" --argjson max_age 2147483647 \
		--argjson include_terminal false \
		--argjson permission_trusted_authors "$permission_trusted_authors" \
		-f "${SCRIPT_DIR}/dispatch-lease-claims.jq" 2>/dev/null) || return 1
	if printf '%s' "$parsed" | jq -e 'any(.lease_phase == "ready")' >/dev/null 2>&1; then
		return 1
	fi
	# Re-read remote tips immediately before takeover, including pushes that
	# arrived after the initial age check. Unknown branch evidence protects ownership.
	if [[ "$recheck_branches" == "true" ]] && _stale_assignment_has_recent_branch_activity "$issue_number" "$repo_slug" "$now_epoch" "${_STALE_CONTEXT_THRESHOLD:-$STALE_ASSIGNMENT_THRESHOLD_SECONDS}" "$comments"; then
		return 1
	fi
	# PID exit is deliberately absent: remote completion requires durable evidence.
	return 0
}

#######################################
# Check for terminal worker-failure evidence after a dispatch timestamp.
# Stale escalation should not infer failure from GitHub silence alone; in a
# multi-runner system, the issue comment stream must contain an explicit worker
# terminal marker before historical stale ticks suspend future dispatch.
# Args: $1 = slurped comments pages JSON, $2 = dispatch timestamp
# Returns: 0 if terminal evidence exists, 1 otherwise
#######################################
_stale_recovery_has_terminal_evidence_since() {
	local comments_pages="$1"
	local since_ts="$2"
	[[ -z "$since_ts" ]] && return 1
	if printf '%s' "$comments_pages" | jq -e --arg since "$since_ts" '
		[
			.[] | .[]?
			| select((.created_at // "") > $since)
			| select((.body // "") | test("CLAIM_RELEASED reason=worker_failed|Worker Watchdog Kill|provider is backed off|reason=rate_limit|headless-runtime state DB"; "i"))
		] | length > 0
	' >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

#######################################
# Classify every open PR whose authoritative GitHub closing metadata includes
# this same-repository stale issue. A PR is exact only when that issue is its
# sole closing identity; all multi-issue linkage remains durable but ambiguous.
# A non-closing checkpoint draft (_pr_checkpoint_nonclosing_draft_links_issue:
# an orphan-recovery `For #N` draft, GH#34008, or a worker `For #N`/`Ref #N`
# draft) is also exact.
# Args: $1=issue number, $2=repo slug, $3=open PR list JSON
# Output: matching "PR number|exact|ambiguous" rows, one per line
#######################################
_stale_recovery_linked_pr_rows() {
	local issue_number="$1"
	local repo_slug="$2"
	local open_pr_json="$3"
	local repo_owner=""
	local repo_name=""

	[[ "$issue_number" =~ ^[1-9][0-9]*$ && "$repo_slug" =~ ^[^/]+/[^/]+$ ]] || return 1
	repo_owner="${repo_slug%%/*}"
	repo_name="${repo_slug#*/}"
	# gh 2.96 does not expose nested pageInfo or preload later closing-reference
	# pages for `pr list`. A full 100-node array is therefore indeterminate: the
	# target issue or another closing identity may exist on a hidden next page.
	printf '%s' "$open_pr_json" | jq -e \
		--argjson closing_page_size "$_DDS_CLOSING_REFERENCE_PAGE_SIZE" '
		type == "array" and all(.[];
			(.number | type) == "number" and .number > 0 and
			(.closingIssuesReferences | type) == "array" and
			(.closingIssuesReferences | length) < $closing_page_size and
			all(.closingIssuesReferences[]?;
				(.number | type) == "number" and .number > 0 and
				(.repository.name | type) == "string" and
				(.repository.owner.login | type) == "string"))
	' >/dev/null 2>&1 || return 1
	# GH#34008: an orphan-recovery `For #N` draft has no closing identity by
	# design, nor does a worker For/Ref checkpoint draft; the shared exact rule
	# links both so the checkpoint is preserved for continuation, not reset.
	printf '%s' "$open_pr_json" | jq -r --argjson issue "$issue_number" \
		--arg owner "$repo_owner" --arg name "$repo_name" "${_PR_CHECKPOINT_FOR_LINK_JQ_DEFS}"'
		def matches_target:
			.number == $issue and
			((.repository.name | ascii_downcase) == ($name | ascii_downcase)) and
			((.repository.owner.login | ascii_downcase) == ($owner | ascii_downcase));
		.[] |
		(.closingIssuesReferences | map(select(matches_target))) as $matches |
		if ($matches | length) > 0 then
			"\(.number)|\(if ((.closingIssuesReferences | length) == 1 and ($matches | length) == 1) then "exact" else "ambiguous" end)"
		elif checkpoint_draft_links($issue) then
			"\(.number)|exact"
		else empty end
	' 2>/dev/null || return 1
	return 0
}

#######################################
# GH#42868: classify a multi-PR link set. Prints
# "primary|draft_checkpoint_set|A,B" when every linked PR is an open,
# unprotected worker draft (primary prefers the default-branch base, then the
# lowest number); prints nothing otherwise (caller keeps linked_ambiguous).
# Args: $1 open PR json, $2 newline PR numbers, $3 default base branch
#######################################
_stale_recovery_draft_set() {
	local open_pr_json="$1"
	local pr_numbers="$2"
	local default_base="${3:-}"
	printf '%s' "$open_pr_json" | jq -r --arg numbers "$pr_numbers" \
		--argjson held '["hold-for-review","no-auto-dispatch","needs-maintainer-review"]' \
		--arg base "$default_base" --arg kind "$_DDS_KIND_DRAFT_SET" '
		def names: [.labels[]?.name];
		def protected: names | any(. as $n | ($held | index($n)) != null or $n == "origin:" + "interactive");
		def worker_owned: names | any(. == "origin:worker" or . == "origin:worker-takeover");
		($numbers | split("\n") | map(select(length > 0) | tonumber)) as $set |
		[.[] | select(.number as $n | ($set | index($n)) != null)] as $rows |
		if ($rows | length) > 1 and ($rows | length) == ($set | length) and
			($rows | all(.isDraft == true and worker_owned and (protected | not))) then
			($rows | sort_by([(if ($base != "" and .baseRefName == $base) then 0 else 1 end), .number])) as $sorted |
			"\($sorted[0].number)|\($kind)|\($sorted | map(.number) | sort | map(tostring) | join(","))"
		else "" end' 2>/dev/null
	return $?
}

#######################################
# Classify an open PR referencing this issue for stale recovery.
# Output: "number|ready|ready_failed|draft_checkpoint|protected_draft|linked_ambiguous|draft_checkpoint_set"
# (draft_checkpoint_set carries a third field: comma-separated PR numbers).
# Args: $1 = issue number, $2 = repo slug
# Output: PR number (or empty) on stdout
#######################################
_stale_recovery_find_open_pr() {
	local issue_number="$1"
	local repo_slug="$2"
	local _open_pr="" _open_pr_json="" _linked_rows="" _exact_pr_numbers=""
	local _default_base="" _set_result=""
	local _linked_count=0 _open_pr_count=0 _scan_limit="$STALE_RECOVERY_OPEN_PR_SCAN_LIMIT"
	[[ "$_scan_limit" =~ ^[1-9][0-9]*$ ]] || _scan_limit=1000
	_open_pr_json=$(_stale_run_bounded "$STALE_OPEN_PR_TIMEOUT_SECONDS" gh pr list --repo "$repo_slug" --state open \
		--limit "$_scan_limit" \
		--json number,closingIssuesReferences,isDraft,isCrossRepository,headRefName,baseRefName,labels,body,statusCheckRollup 2>/dev/null) || return 1
	_open_pr_count=$(printf '%s' "$_open_pr_json" | jq -er 'length' 2>/dev/null) || return 1
	# Reaching the bound means authoritative linkage may exist outside this page.
	[[ "$_open_pr_count" -lt "$_scan_limit" ]] || return 1
	_linked_rows=$(_stale_recovery_linked_pr_rows "$issue_number" "$repo_slug" "$_open_pr_json") || return 1
	[[ -n "$_linked_rows" ]] || {
		printf '%s' ""
		return 0
	}
	_linked_count=$(printf '%s\n' "$_linked_rows" | grep -c . 2>/dev/null || true)
	if [[ "$_linked_rows" == *"|ambiguous"* ]]; then
		printf '%s|%s' "${_linked_rows%%|*}" "$_DDS_KIND_LINKED_AMBIGUOUS"
		return 0
	fi
	if [[ "$_linked_count" -ne 1 ]]; then
		# GH#42868: several exact links are safe only when every one is an
		# unprotected worker draft; otherwise keep the ambiguous block.
		_default_base=$(gh repo view "$repo_slug" --json defaultBranchRef --jq '.defaultBranchRef.name // ""' 2>/dev/null || true)
		_exact_pr_numbers=$(printf '%s\n' "$_linked_rows" | cut -d'|' -f1)
		_set_result=$(_stale_recovery_draft_set "$_open_pr_json" "$_exact_pr_numbers" "$_default_base") || return 1
		if [[ -n "$_set_result" ]]; then
			printf '%s' "$_set_result"
		else
			printf '%s|%s' "${_linked_rows%%|*}" "$_DDS_KIND_LINKED_AMBIGUOUS"
		fi
		return 0
	fi
	_exact_pr_numbers="${_linked_rows%%|*}"
	_open_pr=$(printf '%s' "$_open_pr_json" | jq -r \
		--arg ready_failed "$_DDS_KIND_READY_FAILED" \
		--arg ready "$_DDS_KIND_READY" \
		--arg draft "$_DDS_KIND_DRAFT" --arg exact_pr_numbers "$_exact_pr_numbers" '
			def names: [.labels[]?.name];
			def protected: names | any(
				. == "origin:interactive" or . == "hold-for-review" or
				. == "no-auto-dispatch" or . == "needs-maintainer-review"
			);
			def worker_owned: names | any(. == "origin:worker" or . == "origin:worker-takeover");
			def successful_review_status:
				[.statusCheckRollup[]? |
					select((.__typename // "") == "StatusContext" and
						((.context // "") | ascii_downcase) == "review-bot-gate") |
					(.state // "" | ascii_upcase)] | any(. == "SUCCESS");
			def terminal_failure:
				successful_review_status as $review_pass |
				[.statusCheckRollup[]? |
					select((
						$review_pass and (.__typename // "") == "CheckRun" and
						((.name // "") | ascii_downcase | contains("review-bot-gate"))
					) | not)] |
				# Keep only the newest run per check identity so superseded
				# CANCELLED/FAILURE runs do not mask a later SUCCESS (GH#39598).
				group_by([(.__typename // ""), (.workflowName // ""), (.name // .context // "")]) |
				# Order by completedAt, then startedAt, then createdAt. A run with no
				# usable timestamp is still pending, so it ranks newest.
				map(max_by(
					[.completedAt, .startedAt, .createdAt] |
					map(select(. != null and . != "" and (startswith("0001-") | not))) |
					.[0] // "9999-12-31T23:59:59Z"
				)) |
				[.[] | (.conclusion // .status // .state // empty) | ascii_upcase] |
				any(. == "FAILURE" or . == "ERROR" or . == "CANCELLED" or
					. == "TIMED_OUT" or . == "ACTION_REQUIRED" or . == "STALE");
			def kind:
				if (.isDraft != true) and terminal_failure then $ready_failed
				elif .isDraft != true then $ready
				elif worker_owned and (protected | not) then $draft
				else "protected_draft" end;
			($exact_pr_numbers | split("\n") | map(select(length > 0) | tonumber)) as $exact |
			map(select(.number as $number | ($exact | index($number)) != null)) |
			map(. + {lifecycle_kind: kind}) |
			sort_by(if .lifecycle_kind == $ready_failed then 0
				elif .lifecycle_kind == $ready then 1
				elif .lifecycle_kind == $draft then 2 else 3 end) |
			.[0] | if . then "\(.number)|\(.lifecycle_kind)" else "" end' \
		2>/dev/null) || return 1
	printf '%s' "$_open_pr"
	return 0
}

#######################################
# Preserve a stale worker draft for exact-branch continuation.
#
# A draft PR is durable implementation progress, so stale recovery must not
# unassign its issue owner or convert it into a permanent structural hold. The pulse
# caller consumes this signal and launches a bounded direct-PR continuation
# worker whose runtime ownership fence is bound to the exact open PR head.
#
# Args: issue number, repo slug, PR number, expected dispatch timestamp,
#       exact stale assignee contract
#######################################
_stale_recovery_preserve_draft_checkpoint() {
	local issue_number="$1"
	local repo_slug="$2"
	local pr_number="$3"
	local expected_dispatch_ts="$4"
	local stale_assignees="$5"
	if ! _stale_recovery_final_evidence_recheck "$issue_number" "$repo_slug" "$expected_dispatch_ts"; then
		printf 'STALE_RECHECK_BLOCKED: issue #%s in %s — evidence changed before draft continuation\n' \
			"$issue_number" "$repo_slug"
		return 0
	fi
	printf 'STALE_PR_CONTINUATION: issue #%s in %s — PR #%s preserved for exact-head continuation assignee=%s\n' \
		"$issue_number" "$repo_slug" "$pr_number" "$stale_assignees"
	return 0
}

#######################################
# Verify that a structural stale-recovery block is visible before releasing ownership.
# Args: issue number, repo slug, stale assignees CSV
#######################################
_stale_recovery_verify_blocking_transition() {
	local issue_number="$1"
	local repo_slug="$2"
	local stale_assignees="$3"
	local issue_json=""

	issue_json=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json state,labels,assignees 2>/dev/null) || return 1
	printf '%s' "$issue_json" | jq -e --arg blocked "$_DDS_STRUCTURAL_BLOCK_LABEL" --arg stale "$stale_assignees" '
		($stale | split(",") | map(select(length > 0))) as $stale_users |
		([.labels[]?.name]) as $labels |
		([.assignees[]?.login]) as $current_users |
		.state == "OPEN" and
		($labels | index($blocked)) != null and
		($labels | index("status:queued")) == null and
		($labels | index("status:in-progress")) == null and
		([ $stale_users[] as $user | select(($current_users | index($user)) != null) ] | length == 0)
	' >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Escalate a terminally failed ready PR. Worker draft checkpoints use
# _stale_recovery_preserve_draft_checkpoint instead so their existing branch can
# be continued without a permanent review hold. Protected drafts never call
# this path. Ownership is retained unless the blocking label and
# assignee/status transition can be read back from GitHub.
# Args: issue, repo, stale assignees, reason, PR number, dispatch ts, kind
#######################################
_stale_recovery_escalate_pr_checkpoint() {
	local issue_number="$1"
	local repo_slug="$2"
	local stale_assignees="$3"
	local reason="$4"
	local pr_number="$5"
	local expected_dispatch_ts="${6:-}"
	local checkpoint_kind="${7:-$_DDS_KIND_DRAFT}"
	local description="worker draft PR"
	local event="STALE_DRAFT_ESCALATED"
	local old_ifs="${IFS-}"
	local ifs_was_set=0
	local assignee=""
	local -a assignees=()
	local -a transition_args=(--remove-label "auto-dispatch")

	if [[ "$checkpoint_kind" == "$_DDS_KIND_READY_FAILED" ]]; then
		description="ready PR with terminally failed checks"
		event="STALE_READY_FAILED_ESCALATED"
	fi
	if ! _stale_recovery_final_evidence_recheck "$issue_number" "$repo_slug" "$expected_dispatch_ts"; then
		printf 'STALE_RECHECK_BLOCKED: issue #%s in %s — evidence changed before PR escalation\n' "$issue_number" "$repo_slug"
		return 0
	fi

	[[ -n "${IFS+x}" ]] && ifs_was_set=1
	IFS=',' read -ra assignees <<<"$stale_assignees"
	if [[ "$ifs_was_set" -eq 1 ]]; then
		IFS="$old_ifs"
	else
		unset IFS
	fi
	for assignee in "${assignees[@]}"; do
		[[ -n "$assignee" ]] && transition_args+=(--remove-assignee "$assignee")
	done

	if ! set_issue_status "$issue_number" "$repo_slug" "$_DDS_STATUS_BLOCKED" "${transition_args[@]}"; then
		printf 'STALE_PR_ESCALATION_FAILED: issue #%s in %s — blocking transition failed; ownership retained\n' "$issue_number" "$repo_slug"
		return 1
	fi
	if ! _stale_recovery_verify_blocking_transition "$issue_number" "$repo_slug" "$stale_assignees"; then
		printf 'STALE_PR_ESCALATION_FAILED: issue #%s in %s — blocking transition not visible; ownership retained\n' "$issue_number" "$repo_slug"
		return 1
	fi

	gh_issue_comment "$issue_number" --repo "$repo_slug" \
		--body "$(aidevops_ops_marker stale-pr-checkpoint)"$'\n'"<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- stale-pr-checkpoint:escalated pr=${pr_number} kind=${checkpoint_kind} -->
**PR checkpoint requires structural repair**

The ${description} #${pr_number} preserves committed progress but is not completion evidence. Ordinary redispatch remains blocked to avoid a competing implementation.

Previously assigned to: ${stale_assignees}
Stale reason: ${reason}

Applied \`${_DDS_STRUCTURAL_BLOCK_LABEL}\`. Continue or repair the existing PR, then return the linked issue to \`status:available\`.
<!-- ops:end -->" 2>/dev/null || true
	printf '%s: issue #%s in %s — PR #%s preserved, applied %s\n' \
		"$event" "$issue_number" "$repo_slug" "$pr_number" "$_DDS_STRUCTURAL_BLOCK_LABEL"
	return 0
}

#######################################
# Look up the most recent open PR activity referencing this issue.
# This is a targeted fallback only used after issue comments look stale, so
# branch pushes / draft PR updates can act as natural liveness signals without
# posting extra heartbeat comments on the issue.
# Args: $1 = issue number, $2 = repo slug
# Output: "<number>|<updatedAt>" (or empty)
#######################################
_stale_recovery_find_open_pr_activity() {
	local issue_number="$1"
	local repo_slug="$2"
	local _open_pr="" _rc=0
	_open_pr=$(_stale_run_bounded "$STALE_OPEN_PR_TIMEOUT_SECONDS" gh pr list --repo "$repo_slug" --state open \
		--search "#${issue_number} in:body" --limit 1 \
		--json number,updatedAt --jq '.[0] | if . then "\(.number)|\(.updatedAt // "")" else "" end' 2>/dev/null) || _rc=$?
	if [[ "$_rc" -ne 0 ]]; then
		return "$_rc"
	fi
	printf '%s' "$_open_pr"
	return 0
}

#######################################
# Apply a structural block after the stale-recovery threshold is reached (t2008).
#
# Unassigns stale workers, sets status:blocked via set_issue_status, and posts
# an explanatory comment. Emits
# STALE_ESCALATED on stdout for caller pattern matching.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = stale assignees (comma-separated)
#   $4 = reason for latest stale
#   $5 = threshold
#   $6 = prior tick count
# Returns: 0 on a verified transition, 1 when the block cannot be verified
#######################################
_stale_recovery_escalate() {
	local issue_number="$1"
	local repo_slug="$2"
	local stale_assignees="$3"
	local reason="$4"
	local _threshold="$5"
	local _prior_ticks="$6"
	local expected_dispatch_ts="${7:-}"
	local progress_since="${8:-}"
	if ! _stale_recovery_final_evidence_recheck "$issue_number" "$repo_slug" "$expected_dispatch_ts"; then
		printf 'STALE_RECHECK_BLOCKED: issue #%s in %s — evidence changed before escalation\n' "$issue_number" "$repo_slug"
		return 0
	fi
	local merged_pr="" merged_lookup="" fallback="" fallback_pages="" lookup_marker=""
	if ! merged_lookup=$(_stale_recovery_find_merged_pr_since "$issue_number" "$repo_slug" "$progress_since" stats); then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — final merged PR lookup incomplete; preserving assignment\n' "$issue_number" "$repo_slug"
		return 1
	fi
	_stale_recovery_parse_merged_lookup "$merged_lookup"
	merged_pr="$_STALE_RECOVERY_LOOKUP_PR"
	if [[ -n "$merged_pr" ]]; then
		printf 'STALE_PROGRESS_PRESERVED: issue #%s in %s — merged PR #%s appeared before escalation\n' "$issue_number" "$repo_slug" "$merged_pr"
		return 0
	fi
	# GH#40759: a successful but empty search must not suspend an issue whose
	# comment markers or timeline show a merge since the last tick.
	if [[ -n "$progress_since" ]]; then
		fallback_pages=$(_stale_recovery_fetch_comments_pages "$issue_number" "$repo_slug" fresh)
		if [[ -z "$fallback_pages" ]] ||
			! fallback=$(_stale_recovery_progress_fallback "$issue_number" "$repo_slug" "$progress_since" "$fallback_pages"); then
			printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — merged PR search empty and progress cross-check failed; preserving assignment\n' "$issue_number" "$repo_slug"
			return 1
		fi
		if [[ -n "$fallback" ]]; then
			printf 'STALE_PROGRESS_PRESERVED: issue #%s in %s — merged PR #%s found by %s cross-check; merged PR search returned none\n' \
				"$issue_number" "$repo_slug" "${fallback#* }" "${fallback%% *}"
			return 0
		fi
	fi
	lookup_marker=$(_stale_recovery_lookup_marker "$progress_since" "${fallback:-none}")

	# Unassign stale workers (still needed to clean up the assignment)
	local _esc_ifs="${IFS:-}"
	local -a _esc_assignee_arr=()
	IFS=',' read -ra _esc_assignee_arr <<<"$stale_assignees"
	IFS="$_esc_ifs"
	# t2033: build remove-assignee flags and set the structural blocker in one
	# atomic edit via set_issue_status. Remove auto-dispatch in the same mutation;
	# otherwise a racing recovery can restore status:available and make the
	# held issue look runnable to idle-backoff even though dispatch rejects it.
	local -a _esc_extra=(
		--remove-label "auto-dispatch"
	)
	for _esc_assignee in "${_esc_assignee_arr[@]}"; do
		_esc_extra+=(--remove-assignee "$_esc_assignee")
	done
	if ! set_issue_status "$issue_number" "$repo_slug" "$_DDS_STATUS_BLOCKED" "${_esc_extra[@]}"; then
		printf 'STALE_ESCALATION_FAILED: issue #%s in %s — structural block transition failed; ownership retained\n' "$issue_number" "$repo_slug"
		return 1
	fi
	if ! _stale_recovery_verify_blocking_transition "$issue_number" "$repo_slug" "$stale_assignees"; then
		printf 'STALE_ESCALATION_FAILED: issue #%s in %s — structural block not visible; ownership retained\n' "$issue_number" "$repo_slug"
		return 1
	fi

	# Post escalation comment explaining the suspension
	gh_issue_comment "$issue_number" --repo "$repo_slug" \
		--body "$(aidevops_ops_marker stale-recovery-escalated)"$'\n'"<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- stale-recovery-tick:escalated (threshold=${_threshold}) -->
${lookup_marker}
**Stale recovery threshold reached** (t2008)

This issue has been stale-recovered **${_prior_ticks}** consecutive time(s) without producing a PR. Further automated dispatch is suspended until a human reviews the root cause.

Previously assigned to: ${stale_assignees}
Reason for latest stale: ${reason}
Recovery count: ${_prior_ticks} (threshold: ${_threshold})

Marked \`status:blocked\`. Review worker logs, salvageable branches and linked PRs first. Once the root cause is addressed and no worker owns the issue, a maintainer can run \`dispatch-dedup-helper.sh release-stale-recovery ${issue_number} ${repo_slug} 'reviewed reason'\`. The reason must be nonempty, at most 160 characters, and use only letters, digits, spaces, comma, period, underscore, colon, or hyphen. The command records an audit marker and restores dispatch eligibility; it does not clear independent security/review holds or replace cryptographic approval.

_This escalation is the \"no-progress fail-safe\" from t2008 (paired with t1986 parent-task guard and t2007 cost circuit breaker)._
<!-- ops:end -->" \
		2>/dev/null || true
	printf 'STALE_ESCALATED: issue #%s in %s — unassigned %s, applied status:blocked (threshold %s reached after %s ticks)\n' \
		"$issue_number" "$repo_slug" "$stale_assignees" "$_threshold" "$_prior_ticks"
	return 0
}

#######################################
# Re-check declared blocked-by dependencies before stale relaunch.
#
# Stale recovery may remove an abandoned assignment, but it must not convert
# an issue with open/unknown declared blockers back to status:available. The
# normal dispatch path also checks blocked-by before launch; this earlier gate
# prevents stale/no_work recovery from re-amplifying blocked issues into the
# ranked candidate pool.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
# Returns: 0 if declared dependency is open/unknown; 1 otherwise.
#######################################
_stale_recovery_has_unresolved_blocked_by() {
	local issue_number="$1"
	local repo_slug="$2"

	if [[ "$(type -t is_blocked_by_unresolved 2>/dev/null)" != "function" ]]; then
		local dep_graph_lib="${SCRIPT_DIR}/pulse-dep-graph.sh"
		# shellcheck source=/dev/null
		[[ -f "$dep_graph_lib" ]] && source "$dep_graph_lib" 2>/dev/null || true
	fi
	[[ "$(type -t is_blocked_by_unresolved 2>/dev/null)" == "function" ]] || return 1

	local issue_body=""
	issue_body=$(gh issue view "$issue_number" --repo "$repo_slug" --json body --jq '.body // ""' 2>/dev/null) || issue_body=""
	[[ -n "$issue_body" ]] || return 1

	if is_blocked_by_unresolved "$issue_body" "$repo_slug" "$issue_number"; then
		return 0
	fi
	return 1
}

# Preserve the assignment and labels when an unresolved input circuit exists;
# the recovery owner alone projects a revision/retry rearm with its receipt.
_stale_recovery_has_input_circuit() {
	local issue_number="$1" repo_slug="$2" pages="${3:-}" issue_json="" comments="" rc=0
	# The recovery scan already fetched all comment pages. An explicit valid
	# snapshot without any circuit needs no further circuit-specific reads.
	if [[ -n "$pages" ]] && jq -e 'arrays | all(.[]; arrays | true) and
		(all(.[][]; ((.body // "") | contains("aidevops:terminal-blocker-circuit revision=")) | not))' <<<"$pages" >/dev/null 2>&1; then
		return 1
	fi
	# shellcheck source=terminal-blocker-circuit.sh
	source "${SCRIPT_DIR}/terminal-blocker-circuit.sh" || return 0
	comments=$(terminal_blocker_fetch_trusted_comments "$issue_number" "$repo_slug") || return 0
	if ! jq -e 'any(.[]; (.body // "") | contains("aidevops:terminal-blocker-circuit revision="))' <<<"$comments" >/dev/null 2>&1; then
		return 1
	fi
	issue_json=$(gh api "repos/${repo_slug}/issues/${issue_number}" --jq '{title: (.title // ""), body: (.body // ""), labels: (.labels // [])}' 2>/dev/null) || return 0
	# A blocked-to-available transition belongs to rearm, which records the
	# receipt; stale recovery must not silently release even a rearmed hold.
	if jq -e 'any(.labels[]?; .name == "status:blocked")' <<<"$issue_json" >/dev/null 2>&1; then
		return 0
	fi
	terminal_blocker_input_circuit_active "$comments" "$issue_json" "$repo_slug" "$issue_number" "" || rc=$?
	[[ "$rc" -eq 1 ]] && return 1
	return 0
}

#######################################
# Verify a stale-recovery status transition before publishing success.
# Args: issue number, repo slug, target status, stale assignees CSV
#######################################
_stale_recovery_verify_transition() {
	local issue_number="$1"
	local repo_slug="$2"
	local target_status="$3"
	local stale_assignees="$4"
	local issue_meta_json=""

	issue_meta_json=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json state,labels,assignees 2>/dev/null) || return 1
	printf '%s' "$issue_meta_json" | jq -e --arg target "status:${target_status}" --arg stale "$stale_assignees" '
		($stale | split(",") | map(select(length > 0))) as $stale_users |
		([.assignees[].login] // []) as $current_users |
		.state == "OPEN" and
		(([.labels[].name] | index("status:queued")) == null) and
		(([.labels[].name] | index("status:in-progress")) == null) and
		(([.labels[].name] | index($target)) != null) and
		([ $stale_users[] as $stale_user |
			select(($current_users | index($stale_user)) != null) ] | length == 0)
	' >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Apply stale recovery as dependency-blocked instead of available.
# Args mirror _stale_recovery_apply.
#######################################
_stale_recovery_apply_blocked_by_hold() {
	local issue_number="$1"
	local repo_slug="$2"
	local stale_assignees="$3"
	local reason="$4"
	local expected_dispatch_ts="$5"
	shift 5
	local -a recov_extra=("$@")

	if ! _stale_recovery_final_evidence_recheck "$issue_number" "$repo_slug" "$expected_dispatch_ts"; then
		printf 'STALE_RECHECK_BLOCKED: issue #%s in %s — evidence changed before blocked takeover\n' "$issue_number" "$repo_slug"
		return 0
	fi
	if ! set_issue_status "$issue_number" "$repo_slug" "$_DDS_STATUS_BLOCKED" "${recov_extra[@]}"; then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — blocked transition failed\n' "$issue_number" "$repo_slug"
		return 1
	fi
	if ! _stale_recovery_verify_transition "$issue_number" "$repo_slug" "$_DDS_STATUS_BLOCKED" "$stale_assignees"; then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — blocked transition verification failed\n' "$issue_number" "$repo_slug"
		return 1
	fi

	local _now_ts=""
	_now_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	gh_issue_comment "$issue_number" --repo "$repo_slug" \
		--body "$(aidevops_ops_marker stale-recovery-tick)"$'\n'"<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- WORKER_SUPERSEDED runners=${stale_assignees} ts=${_now_ts} -->
<!-- stale-recovery-blocked-by-unresolved -->
**Stale assignment recovered, but re-dispatch remains blocked** (GH#23932)

Previously assigned to: ${stale_assignees}
Reason: ${reason}
Threshold: ${STALE_ASSIGNMENT_THRESHOLD_SECONDS}s

The stale assignment was unassigned, but the issue still declares an open or unknown \`blocked-by\` dependency. Kept the issue at \`status:blocked\` instead of \`status:available\` so stale/no_work recovery cannot relaunch it until every declared blocker is positively clear.

_This is the stale-recovery dependency re-check for GH#23932._
<!-- ops:end -->" 2>/dev/null || true

	printf 'STALE_BLOCKED_BY_DEPENDENCY: issue #%s in %s — unassigned %s but kept status:blocked due to unresolved blocked-by (%s)\n' \
		"$issue_number" "$repo_slug" "$stale_assignees" "$reason"
	return 0
}

#######################################
# Detect a trusted blocked release newer than the latest dispatch marker whose
# status:blocked label write was lost (GH#41004). Only the newest trusted
# CLAIM_RELEASED comment decides; runner-local classes project
# status:available and keep the normal recovery path.
# Args: $1 = slurped comments pages JSON, $2 = latest dispatch timestamp
# Output: matching needs-* label, or "-" when the observation names none
# Returns: 0 if a blocked release applies, 1 otherwise
#######################################
_stale_recovery_blocked_release_from_pages() {
	local comments_pages="$1"
	local since_ts="${2:-}"
	local repo_slug="${3:-}"
	local result="" flat="" perm_authors="[]"
	[[ -n "$since_ts" && -n "$comments_pages" ]] || return 1
	if [[ -n "$repo_slug" ]]; then
		flat=$(printf '%s' "$comments_pages" | jq -c '[.[] | .[]?]' 2>/dev/null) || return 1
		perm_authors=$(_claim_permission_trusted_authors "$flat" "$repo_slug") || perm_authors="[]"
		[[ -n "$perm_authors" ]] || perm_authors="[]"
	fi
	result=$(printf '%s' "$comments_pages" | jq -r --arg since "$since_ts" --argjson perm "$perm_authors" '
		[
			.[] | .[]?
			| select((.created_at // "") > $since)
			| select(((.author_association // "") as $a | ["OWNER", "MEMBER", "COLLABORATOR"] | index($a) != null)
				or ((.author // .user.login // "") as $l | $perm | index($l) != null))
			| select((.body // "") | test("(^|\\n)CLAIM_RELEASED reason="))
		] | sort_by(.created_at) | last // empty
		| .body
		| select(test("(^|\\n)CLAIM_RELEASED reason=blocked( |\\n)")
			and test("<!-- aidevops:terminal-blocker-observation ")
			and test("(^|\\n)Projected state: status:blocked\\."))
		| (capture("(^|\\n)Unblock label: `(?<l>needs-[a-z-]{1,40})`").l // "-")
	' 2>/dev/null) || return 1
	[[ -n "$result" ]] || return 1
	printf '%s\n' "$result"
	return 0
}

#######################################
# Apply the projected blocked state of a trusted blocked release instead of
# resetting to status:available. Unassigns stale users and audits the reason.
# Args: issue, slug, stale assignees, reason, expected dispatch ts, needs label
#######################################
_stale_recovery_apply_blocked_release() {
	local issue_number="$1"
	local repo_slug="$2"
	local stale_assignees="$3"
	local reason="$4"
	local expected_dispatch_ts="$5"
	local needs_label="${6:--}"

	local saved_ifs="${IFS:-}"
	local -a assignee_arr=()
	IFS=',' read -ra assignee_arr <<<"$stale_assignees"
	IFS="$saved_ifs"
	local -a recov_extra=()
	local assignee
	for assignee in "${assignee_arr[@]}"; do
		[[ -n "$assignee" ]] && recov_extra+=(--remove-assignee "$assignee")
	done
	[[ "$needs_label" =~ ^needs-[a-z-]{1,40}$ ]] && recov_extra+=(--add-label "$needs_label")

	if ! _stale_recovery_final_evidence_recheck "$issue_number" "$repo_slug" "$expected_dispatch_ts"; then
		printf 'STALE_RECHECK_BLOCKED: issue #%s in %s — evidence changed before blocked-release takeover\n' "$issue_number" "$repo_slug"
		return 0
	fi
	# Re-run the newest-release selection on a fresh snapshot: a newer release
	# may have changed the outcome. Leave state untouched for the next sweep.
	local fresh_pages="" fresh_label=""
	fresh_pages=$(_stale_recovery_fetch_comments_pages "$issue_number" "$repo_slug" fresh)
	if ! fresh_label=$(_stale_recovery_blocked_release_from_pages "$fresh_pages" "$expected_dispatch_ts" "$repo_slug") ||
		[[ "$fresh_label" != "$needs_label" ]]; then
		printf 'STALE_RECHECK_BLOCKED: issue #%s in %s — blocked release changed before takeover\n' "$issue_number" "$repo_slug"
		return 0
	fi
	if ! set_issue_status "$issue_number" "$repo_slug" "$_DDS_STATUS_BLOCKED" "${recov_extra[@]}"; then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — blocked transition failed\n' "$issue_number" "$repo_slug"
		return 1
	fi
	if ! _stale_recovery_verify_transition "$issue_number" "$repo_slug" "$_DDS_STATUS_BLOCKED" "$stale_assignees"; then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — blocked transition verification failed\n' "$issue_number" "$repo_slug"
		return 1
	fi

	local _now_ts=""
	_now_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	gh_issue_comment "$issue_number" --repo "$repo_slug" \
		--body "$(aidevops_ops_marker stale-recovery-tick)"$'\n'"<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- WORKER_SUPERSEDED runners=${stale_assignees} ts=${_now_ts} -->
<!-- stale-recovery-blocked-release -->
**Stale assignment recovered, blocked release applied** (GH#41004)

Previously assigned to: ${stale_assignees}
Reason: ${reason}
Threshold: ${STALE_ASSIGNMENT_THRESHOLD_SECONDS}s

The worker's newest trusted release was \`CLAIM_RELEASED reason=blocked\` projecting \`status:blocked\`, but the label write never landed. Applied \`status:blocked\` instead of \`status:available\` so the known terminal blocker is not redispatched.

_This is the stale-recovery check for lost blocked-release label writes (GH#41004)._
<!-- ops:end -->" 2>/dev/null || true

	printf 'STALE_BLOCKED_RELEASE_APPLIED: issue #%s in %s — unassigned %s and applied status:blocked (%s)\n' \
		"$issue_number" "$repo_slug" "$stale_assignees" "$reason"
	return 0
}

#######################################
# Apply normal stale recovery: unassign stale users, transition to
# status:available, post the audit comment with WORKER_SUPERSEDED marker.
#
# t2033: atomically unassign all stale users and transition to status:available
# via set_issue_status — previously two separate gh edits could race and leave
# conflicting labels (e.g., status:available + status:queued on #18444).
#
# The WORKER_SUPERSEDED marker (t1955) is a structured HTML comment that
# workers can detect before creating PRs. If a worker's runner login matches
# the superseded runner, it knows its assignment was revoked and should
# abort or re-claim.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = stale assignees (comma-separated)
#   $4 = reason
#   $5-$9 = expected dispatch ts, tick, threshold, comments pages, checked-through
#   $10 = launch-failure runner (optional, GH#40027): write a per-runner tick
# Returns: 0 (always)
#######################################
_stale_recovery_apply() {
	local issue_number="$1"
	local repo_slug="$2"
	local stale_assignees="$3"
	local reason="$4"
	local expected_dispatch_ts="${5:-}"
	local recovery_tick="${6:-}"
	local recovery_threshold="${7:-}"
	local recovery_pages="${8:-}"
	local checked_through="${9:-}"
	local launch_failure_runner="${10:-}"
	local tick_marker="<!-- stale-recovery-tick:${recovery_tick:-1} -->" launch_failure_note=""
	if [[ "$launch_failure_runner" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$ ]]; then
		tick_marker="<!-- stale-recovery-tick:launch-failure runner=${launch_failure_runner} -->"
		launch_failure_note="The claim by ${launch_failure_runner} never reached a ready worker launch. Repeated launch failures by one runner count once toward the threshold (GH#40027).
"
	fi

	local saved_ifs="${IFS:-}"
	local -a assignee_arr=()
	IFS=',' read -ra assignee_arr <<<"$stale_assignees"
	IFS="$saved_ifs"

	local -a _recov_extra=()
	local assignee
	for assignee in "${assignee_arr[@]}"; do
		[[ -n "$assignee" ]] && _recov_extra+=(--remove-assignee "$assignee")
	done
	if _stale_recovery_has_input_circuit "$issue_number" "$repo_slug" "$recovery_pages"; then
		printf 'STALE_CIRCUIT_HOLD: issue #%s in %s — preserving status and assignment\n' "$issue_number" "$repo_slug"
		return 0
	fi
	if _stale_recovery_has_unresolved_blocked_by "$issue_number" "$repo_slug"; then
		_stale_recovery_apply_blocked_by_hold "$issue_number" "$repo_slug" "$stale_assignees" "$reason" "$expected_dispatch_ts" "${_recov_extra[@]}"
		return 0
	fi
	if ! _stale_recovery_final_evidence_recheck "$issue_number" "$repo_slug" "$expected_dispatch_ts" true; then
		printf 'STALE_RECHECK_BLOCKED: issue #%s in %s — evidence changed before takeover\n' "$issue_number" "$repo_slug"
		return 0
	fi
	if ! set_issue_status "$issue_number" "$repo_slug" "available" "${_recov_extra[@]}"; then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — available transition failed\n' "$issue_number" "$repo_slug"
		return 1
	fi
	if ! _stale_recovery_verify_transition "$issue_number" "$repo_slug" "available" "$stale_assignees"; then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — available transition verification failed\n' "$issue_number" "$repo_slug"
		return 1
	fi

	local _now_ts
	_now_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	gh_issue_comment "$issue_number" --repo "$repo_slug" \
		--body "$(aidevops_ops_marker stale-recovery-tick)"$'\n'"<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- WORKER_SUPERSEDED runners=${stale_assignees} ts=${_now_ts} -->
${tick_marker}
<!-- stale-recovery-checked-through:${checked_through} -->
${_STALE_RECOVERY_LOOKUP_MARKER:+${_STALE_RECOVERY_LOOKUP_MARKER}
}${_STALE_RECOVERY_MERGED_PR:+<!-- stale-recovery-progress:merged-pr -->
Merged PR #${_STALE_RECOVERY_MERGED_PR} since the previous tick counts as progress; consecutive count restarted.
}**Stale assignment recovered** (GH#15060)

Previously assigned to: ${stale_assignees}
Reason: ${reason}
Threshold: ${STALE_ASSIGNMENT_THRESHOLD_SECONDS}s
Global recovery attempt: ${recovery_tick:-1}/${recovery_threshold:-unknown}
Last pushed issue branch: ${_STALE_BRANCH_CHECKPOINT:-none found}
${launch_failure_note}
Resume from that remote branch when present; inspect and reuse its commits before starting new work.

The assigned runner had no active worker process and produced no progress within the threshold. Unassigned and relabeled \`status:available\` for re-dispatch.

_This recovery prevents the orphaned-assignment deadlock where offline runners permanently block all dispatch._
<!-- ops:end -->" 2>/dev/null || true

	printf 'STALE_RECOVERED: issue #%s in %s — unassigned %s (%s)\n' \
		"$issue_number" "$repo_slug" "$stale_assignees" "$reason"
	return 0
}

#######################################
# Recover a stale assignment.
#
# Decision flow (t2008 escalation check):
#   1. Load threshold from config (default 2).
#   2. Count prior non-reset tick comments from the GitHub issue comment log.
#   3. Find the latest dispatch marker in that same GitHub comment log.
#   4. Look up any open PR referencing this issue.
#      - Worker draft: preserve ownership and emit an exact-head continuation
#        signal for the pulse caller.
#      - Ready PR: preserve ownership and stop; the PR is durable progress.
#      - Ready PR with terminal code/check failure: apply a structural block.
#      - Else increment the global recovery count. At the threshold, escalate
#        immediately. A stale assignment is itself terminal no-progress evidence.
#      - Under threshold, record the tick inside the single recovery comment.
#   5. Normal recovery: unassign stale users, set status:available, post audit.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = stale assignees (comma-separated)
#   $4 = reason
#######################################
_recover_stale_assignment() {
	local issue_number="$1"
	local repo_slug="$2"
	local stale_assignees="$3"
	local reason="$4"

	# ── Stale-recovery escalation check (t2008) ──────────────────────────
	# After STALE_RECOVERY_THRESHOLD consecutive recoveries without a PR, stop
	# resetting to status:available and apply status:blocked instead.
	# Counter is stored as structured comment markers for cross-runner correctness.
	# Config: .agents/configs/dispatch-stale-recovery.conf
	local _threshold _prior_ticks _open_pr _open_pr_number _open_pr_kind _comments_pages _latest_dispatch_ts _next_tick
	local _last_tick_ts="" _checked_through="" _launch_failure_runner=""
	_checked_through=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
	_threshold=$(_stale_recovery_load_threshold)
	_comments_pages=$(_stale_recovery_load_comments_pages "$issue_number" "$repo_slug")
	_prior_ticks=$(_stale_recovery_count_ticks_from_pages "$_comments_pages")
	_latest_dispatch_ts=$(_stale_recovery_latest_dispatch_ts_from_pages "$_comments_pages")
	if ! _open_pr=$(_stale_recovery_find_open_pr "$issue_number" "$repo_slug"); then
		printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — open PR lookup failed; preserving assignment\n' \
			"$issue_number" "$repo_slug"
		return 1
	fi
	if [[ -n "$_open_pr" ]]; then
		_open_pr_number="${_open_pr%%|*}"
		_open_pr_kind="${_open_pr#*|}"
		if [[ "$_open_pr_kind" == "$_DDS_KIND_DRAFT" ]]; then
			_stale_recovery_preserve_draft_checkpoint "$issue_number" "$repo_slug" \
				"$_open_pr_number" "$_latest_dispatch_ts" "$stale_assignees"
			return 0
		fi
		if [[ "$_open_pr_kind" == "$_DDS_KIND_READY_FAILED" ]]; then
			if printf '%s' "$_comments_pages" | jq -e --arg marker "stale-pr-checkpoint:escalated pr=${_open_pr_number} kind=${_open_pr_kind}" \
				'any(.[] | .[]?; (.body // "") | contains($marker))' >/dev/null 2>&1; then
				printf 'STALE_PR_ESCALATED: issue #%s in %s — PR #%s already escalated\n' \
					"$issue_number" "$repo_slug" "$_open_pr_number"
				return 0
			fi
			_stale_recovery_escalate_pr_checkpoint "$issue_number" "$repo_slug" "$stale_assignees" \
				"$reason" "$_open_pr_number" "$_latest_dispatch_ts" "$_open_pr_kind" || return 1
			return 0
		fi
		if [[ "$_open_pr_kind" == "protected_draft" ]]; then
			printf 'STALE_DRAFT_PROTECTED: issue #%s in %s — draft PR #%s is held or not worker-owned; no automated mutation\n' \
				"$issue_number" "$repo_slug" "$_open_pr_number"
			return 0
		fi
		if [[ "$_open_pr_kind" == "$_DDS_KIND_LINKED_AMBIGUOUS" ]]; then
			printf 'STALE_PR_LINKAGE_AMBIGUOUS: issue #%s in %s — PR #%s is durable but not safe for exact continuation; no automated mutation\n' \
				"$issue_number" "$repo_slug" "$_open_pr_number"
			return 0
		fi
		printf 'STALE_PROGRESS_PRESERVED: issue #%s in %s — open PR #%s is durable progress\n' \
			"$issue_number" "$repo_slug" "$_open_pr_number"
		return 0
	fi
	# GH#41004: a newer trusted blocked release wins over reset-to-available.
	local _blocked_needs_label=""
	if _blocked_needs_label=$(_stale_recovery_blocked_release_from_pages "$_comments_pages" "$_latest_dispatch_ts" "$repo_slug"); then
		_stale_recovery_apply_blocked_release "$issue_number" "$repo_slug" "$stale_assignees" \
			"$reason" "$_latest_dispatch_ts" "$_blocked_needs_label" || return 1
		return 0
	fi
	_STALE_RECOVERY_MERGED_PR=""
	_STALE_RECOVERY_LOOKUP_MARKER=""
	# GH#40882: lower bound = earlier of last tick and latest claim, never now.
	_last_tick_ts=$(_stale_recovery_progress_since "$(_stale_recovery_latest_tick_ts_from_pages "$_comments_pages")" "$_latest_dispatch_ts")
	if [[ "$_prior_ticks" -gt 0 ]]; then
		_stale_recovery_check_merged_progress "$issue_number" "$repo_slug" "$_last_tick_ts" "$_comments_pages" || return 1
		# Merged partial PR since the previous tick = progress: restart the count.
		[[ -z "$_STALE_RECOVERY_MERGED_PR" ]] || _prior_ticks=0
	fi
	_next_tick=$((_prior_ticks + 1))
	# GH#40027: a claim that never launched describes its runner, not the
	# issue. That runner's repeated launch failures count once per window.
	_launch_failure_runner=$(_stale_recovery_launch_failure_runner_from_pages "$_comments_pages" "$stale_assignees")
	if [[ -n "$_launch_failure_runner" && -z "$_STALE_RECOVERY_MERGED_PR" ]] &&
		_stale_recovery_launch_failure_counted_from_pages "$_comments_pages" "$_launch_failure_runner"; then
		_next_tick="$_prior_ticks"
	fi
	if [[ "$_next_tick" -ge "$_threshold" ]]; then
		# GH#40882: never use "now" as the final lookup bound.
		if [[ -z "$_last_tick_ts" ]]; then
			printf 'STALE_RECOVERY_UNCERTAIN: issue #%s in %s — no tick or claim timestamp for final merged PR lookup; preserving assignment\n' \
				"$issue_number" "$repo_slug"
			return 1
		fi
		_stale_recovery_escalate "$issue_number" "$repo_slug" "$stale_assignees" "$reason" "$_threshold" "$_next_tick" "$_latest_dispatch_ts" "$_last_tick_ts" || return 1
		return 0
	fi
	# ── End stale-recovery escalation check ──────────────────────────────

	_stale_recovery_apply "$issue_number" "$repo_slug" "$stale_assignees" "$reason" "$_latest_dispatch_ts" \
		"$_next_tick" "$_threshold" "$_comments_pages" "$_checked_through" "$_launch_failure_runner" || return 1
	return 0
}

#######################################
# Stale assignment detection.
#
# When an issue is assigned to a blocking user (another runner), check
# whether that assignment is stale: no active worker process, dispatch
# claim comment is >1h old, and no progress (comments) in the last hour.
#
# If stale, calls _recover_stale_assignment. No-PR recovery unassigns blocking
# users and returns the issue to dispatch. A worker draft instead preserves the
# assignment and emits STALE_PR_CONTINUATION for bounded direct-PR repair.
#
# Args:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   $3 = comma-separated blocking assignee logins
# Returns:
#   exit 0 = stale assignment recovered (safe to dispatch)
#   exit 1 = assignment is NOT stale (genuine active claim, block dispatch)
#
# GH#18816: gh comments API failure → fail-CLOSED (return 1, block dispatch).
# jq and timestamp parse failures → fail-OPEN (unreadable ≠ stale).
#######################################

#######################################
# t2132: Resolve the effective stale threshold for an issue.
# Interactive sessions use a longer threshold because human-driven sessions
# routinely go 30-60+ minutes between actions. Creation provenance remains one
# signal, but a recent interactive claim paired with live in-review ownership is
# authoritative even when immutable provenance is origin:worker.
#
# t2153 (GH#19424): Also returns the issue's createdAt timestamp so the
# caller can apply the age-floor guard. A single `gh issue view --json
# labels,createdAt,updatedAt` round-trip serves the age-floor and issue-level
# timeline liveness checks — no extra API call.
#
# Args: $1 = issue number, $2 = repo slug, $3 = normalized comments JSON,
#       $4 = current epoch
# Stdout: four lines —
#   1. "is_interactive" ("true"/"false")
#   2. threshold (seconds)
#   3. createdAt (ISO 8601, or empty when absent)
#   4. updatedAt (ISO 8601, or empty when absent)
#######################################
_stale_assignment_has_live_interactive_claim() {
	local issue_meta_json="$1"
	local comments_json="$2"
	local now_epoch="$3"
	local claim_record=""
	claim_record=$(printf '%s' "$comments_json" | jq -r '
		[.[] | select((.body_start // "") | contains("Interactive session claimed"))]
		| first
		| if . == null then empty else [.created_at, .author] | @tsv end
	' 2>/dev/null) || return 1
	[[ -n "$claim_record" ]] || return 1

	local claim_timestamp=""
	local claim_author=""
	IFS=$'\t' read -r claim_timestamp claim_author <<<"$claim_record"
	[[ -n "$claim_timestamp" && -n "$claim_author" ]] || return 1
	local claim_epoch=0
	claim_epoch=$(_ts_to_epoch "$claim_timestamp")
	[[ "$claim_epoch" -gt 0 ]] || return 1
	local claim_age=$((now_epoch - claim_epoch))
	if [[ "$claim_age" -lt 0 || "$claim_age" -ge "$INTERACTIVE_STALE_THRESHOLD_SECONDS" ]]; then
		return 1
	fi

	printf '%s' "$issue_meta_json" | jq -e --arg claimant "$claim_author" \
		--arg in_progress 'status:in-progress' '
		(.state | ascii_downcase) == "open" and
		([.labels[]?.name] | any(. == "status:claimed" or
			. == $in_progress or . == "status:in-review")) and
		([.assignees[]?.login] | index($claimant) != null)
	' >/dev/null 2>&1 || return 1
	return 0
}

# The audit marker alone is not ownership: require a matching comment author,
# status:claimed and the claimant as the sole assignee. A released claim loses
# that status/assignment. Keep the interactive threshold even after the claim
# ages out; the normal activity check then recovers a genuinely quiet session
# at the interactive threshold, never at the worker threshold.
_stale_assignment_has_owned_interactive_claim() {
	local issue_meta_json="$1"
	local comments_json="$2"
	local claim_record="" claim_author=""
	claim_record=$(printf '%s' "$comments_json" | jq -r '
		[.[] | select((.body_start // "") | contains("aidevops-interactive-claim/v1"))
		| select(. as $comment | ($comment.body_start // "") | contains("Interactive session claimed by @" + ($comment.author // "")))]
		| first | if . == null then empty else .author end
	' 2>/dev/null) || return 1
	[[ -n "$claim_record" ]] || return 1
	claim_author="$claim_record"
	printf '%s' "$issue_meta_json" | jq -e --arg claimant "$claim_author" '
		(.state | ascii_downcase) == "open" and
		([.labels[]?.name] | index("status:claimed") != null) and
		([.assignees[]?.login] == [$claimant])
	' >/dev/null 2>&1 || return 1
	return 0
}

_resolve_stale_threshold() {
	local issue_number="$1"
	local repo_slug="$2"
	local comments_json="${3:-[]}"
	local now_epoch="${4:-}"
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=$(date +%s)
	local _issue_meta_json _meta_rc=0
	_issue_meta_json=$(gh_issue_view "$issue_number" --repo "$repo_slug" \
		--json state,labels,assignees,createdAt,updatedAt 2>/dev/null) || _meta_rc=$?
	if [[ "$_meta_rc" -ne 0 || -z "$_issue_meta_json" ]]; then
		return 1
	fi

	local is_interactive='false'
	local threshold="$STALE_ASSIGNMENT_THRESHOLD_SECONDS"
	local created_at=''
	local updated_at=''

	if _stale_assignment_has_owned_interactive_claim "$_issue_meta_json" "$comments_json"; then
		is_interactive='true'
		threshold="$INTERACTIVE_CLAIM_STALE_THRESHOLD_SECONDS"
	elif printf '%s' "$_issue_meta_json" | jq -e '.labels | map(.name) | index("origin:interactive")' >/dev/null 2>&1 ||
		_stale_assignment_has_live_interactive_claim "$_issue_meta_json" "$comments_json" "$now_epoch"; then
		is_interactive='true'
		threshold="$INTERACTIVE_STALE_THRESHOLD_SECONDS"
	fi
	created_at=$(printf '%s' "$_issue_meta_json" | jq -r '.createdAt // empty' 2>/dev/null) || created_at=''
	updated_at=$(printf '%s' "$_issue_meta_json" | jq -r '.updatedAt // empty' 2>/dev/null) || updated_at=''
	printf '%s\n%s\n%s\n%s\n' "$is_interactive" "$threshold" "$created_at" "$updated_at"
	return 0
}

#######################################
# t2153 (GH#19424): Age-floor guard. An issue cannot be "stale" if it is
# itself younger than the staleness threshold. Without this guard, freshly
# created issues with assignees but no comments yet (the common case for
# issues created via issue-sync from TODO entries) fall through to
# _recover_stale_assignment within seconds — both last_dispatch_ts and
# last_activity_ts are empty, so the inner activity-age check is skipped
# and _is_stale_assignment reports stale.
#
# Production case: #19414 was stale-recovered 4 min 53s after creation
# despite carrying origin:interactive (threshold=7200s). The threshold was
# never compared against issue age — only against (non-existent) comment
# timestamps.
#
# Fail-open on missing/unparseable createdAt — the caller's downstream
# fail-CLOSED stance (return 1, block dispatch) handles transient gh errors.
#
# Args: $1 = issue createdAt (ISO 8601, may be empty)
#       $2 = effective threshold seconds
#       $3 = now epoch
# Returns: 0 if too young to be stale; 1 otherwise (caller continues).
#######################################
_issue_too_young_for_staleness() {
	local issue_created_at="$1"
	local effective_threshold="$2"
	local now_epoch="$3"
	[[ -z "$issue_created_at" ]] && return 1
	local epoch
	epoch=$(_ts_to_epoch "$issue_created_at")
	[[ "$epoch" -le 0 ]] && return 1
	if [[ "$((now_epoch - epoch))" -lt "$effective_threshold" ]]; then
		return 0
	fi
	return 1
}

#######################################
# Fetch and normalize issue comments for stale-assignment checks.
# Args: $1 = issue number, $2 = repo slug, $3 = optional path to persist raw pages
# Output: normalized comments JSON sorted newest-first
# Returns: 0 on success, 1 on API/jq failure
#######################################
_stale_assignment_fetch_comments_json() {
	local issue_number="$1"
	local repo_slug="$2"
	local pages_file="${3:-}"
	local comments_pages="" comments_json=""
	if dispatch_comment_thread_active "$repo_slug" "$issue_number"; then
		comments_pages=$(dispatch_comment_thread_fetch "$repo_slug" "$issue_number" 2>/dev/null) || return 1
	else
		comments_pages=$(_stale_fetch_comments_bounded "$issue_number" "$repo_slug" "$STALE_COMMENTS_FETCH_TIMEOUT_SECONDS") || return 1
	fi
	if [[ -n "$pages_file" && ! -L "$pages_file" ]]; then
		printf '%s' "$comments_pages" >"$pages_file" 2>/dev/null || true
	fi
	comments_json=$(printf '%s' "$comments_pages" | jq \
		'[.[] | .[]? | {created_at: .created_at, author: .user.login, author_association: .author_association, body: .body, body_start: ((.body // "")[:200])}] | sort_by(.created_at) | reverse' \
		2>/dev/null) || return 1
	printf '%s' "$comments_json"
	return 0
}

#######################################
# Find the most recent worker dispatch or interactive claim comment.
# Args: $1 = normalized comments JSON
# Output: ISO timestamp or empty
#######################################
_stale_assignment_latest_dispatch_ts() {
	local comments_json="$1"
	printf '%s' "$comments_json" | jq -r '
		[.[] | select(
			(.body_start | test("Dispatching worker"; "i")) or
			(.body_start | test("DISPATCH_CLAIM"; "i")) or
			(.body_start | test("Worker \\(PID"; "i")) or
			(.body_start | test("Interactive session claimed"; "i"))
		)] | first | .created_at // empty
	' 2>/dev/null || true
	return 0
}

#######################################
# Find the latest GitHub-visible issue activity timestamp.
# Args: $1 = normalized comments JSON, $2 = issue updatedAt timestamp
# Output: ISO timestamp or empty
#######################################
_stale_assignment_latest_activity_ts() {
	local comments_json="$1"
	local issue_updated_at="$2"
	local last_activity_ts=""
	last_activity_ts=$(printf '%s' "$comments_json" | jq -r '
		first | .created_at // empty
	' 2>/dev/null) || last_activity_ts=""
	if [[ -n "$issue_updated_at" && ( -z "$last_activity_ts" || "$issue_updated_at" > "$last_activity_ts" ) ]]; then
		last_activity_ts="$issue_updated_at"
	fi
	printf '%s' "$last_activity_ts"
	return 0
}

#######################################
# Determine whether recent issue activity protects an assignment without a claim.
# Args: $1 = last activity timestamp, $2 = now epoch, $3 = effective threshold
# Returns: 0 if recent activity should block stale recovery, 1 otherwise
#######################################
_stale_assignment_has_recent_activity() {
	local last_activity_ts="$1"
	local now_epoch="$2"
	local effective_threshold="$3"
	local activity_epoch activity_age
	[[ -z "$last_activity_ts" ]] && return 1
	activity_epoch=$(_ts_to_epoch "$last_activity_ts")
	activity_age=$((now_epoch - activity_epoch))
	if [[ "$activity_age" -lt "$effective_threshold" ]]; then
		return 0
	fi
	return 1
}

#######################################
# Determine whether recent open PR activity protects a stale-looking assignment.
# Args: $1 = issue number, $2 = repo slug, $3 = now epoch, $4 = threshold seconds,
#       $5 = optional precomputed "<number>|<updatedAt>" open PR activity
# Returns: 0 if recent PR activity exists, 1 otherwise
#######################################
_stale_assignment_has_recent_open_pr_activity() {
	local issue_number="$1"
	local repo_slug="$2"
	local now_epoch="$3"
	local effective_threshold="$4"
	local open_pr_activity="${5:-}"
	local open_pr_number open_pr_updated_at open_pr_epoch open_pr_age
	if [[ "$#" -lt 5 ]]; then
		# GH#43948: fail closed on API error or timeout so indeterminate PR state
		# preserves existing ownership rather than unassigning an active owner.
		open_pr_activity=$(_stale_recovery_find_open_pr_activity "$issue_number" "$repo_slug") || return 0
	fi
	[[ -z "$open_pr_activity" ]] && return 1
	open_pr_number="${open_pr_activity%%|*}"
	open_pr_updated_at="${open_pr_activity#*|}"
	[[ -z "$open_pr_number" || -z "$open_pr_updated_at" ]] && return 1
	open_pr_epoch=$(_ts_to_epoch "$open_pr_updated_at")
	[[ "$open_pr_epoch" -le 0 ]] && return 1
	open_pr_age=$((now_epoch - open_pr_epoch))
	if [[ "$open_pr_age" -lt "$effective_threshold" ]]; then
		return 0
	fi
	return 1
}

# GH#43653: attempt-local "<repo>|<sha><TAB><committer date>" entries, each
# prefixed by a newline. A commit SHA names immutable content, so its date can
# be reused between the cold scan and the final fence; ref listings and stale
# decisions are never cached. _is_stale_assignment discards it on return.
_STALE_COMMIT_DATE_CACHE=""
_STALE_COMMIT_DATE_HIT=""

# Sets _STALE_COMMIT_DATE_HIT without a subshell. Returns 0 on hit, 1 on miss.
_stale_commit_date_cache_get() {
	local key="$1"
	local rest=""
	_STALE_COMMIT_DATE_HIT=""
	case "$_STALE_COMMIT_DATE_CACHE" in
	*$'\n'"$key"$'\t'*) ;;
	*) return 1 ;;
	esac
	rest="${_STALE_COMMIT_DATE_CACHE#*$'\n'"$key"$'\t'}"
	_STALE_COMMIT_DATE_HIT="${rest%%$'\n'*}"
	[[ -n "$_STALE_COMMIT_DATE_HIT" ]] && return 0
	return 1
}

_stale_commit_date_cache_put() {
	local key="$1"
	local commit_ts="$2"
	[[ -n "$key" && -n "$commit_ts" && "$commit_ts" != *[[:space:]]* ]] || return 0
	_stale_commit_date_cache_get "$key" && return 0
	_STALE_COMMIT_DATE_CACHE="${_STALE_COMMIT_DATE_CACHE}"$'\n'"${key}"$'\t'"${commit_ts}"
	return 0
}

# Read one bounded group of commit dates with a single GraphQL request and
# cache only well-formed answers. Returns 1 when the request yields no data so
# the caller stops batching; missing SHAs fall back to per-commit REST reads.
_stale_commit_date_fetch_group() {
	local repo_slug="$1"
	local fields="$2"
	local response="" parsed="" oid="" commit_ts=""
	response=$(_stale_run_bounded "$STALE_BRANCH_REFS_TIMEOUT_SECONDS" gh api graphql -f query="query(\$o:String!,\$r:String!){repository(owner:\$o,name:\$r){${fields}}}" \
		-f o="${repo_slug%%/*}" -f r="${repo_slug#*/}" 2>/dev/null) || true
	parsed=$(printf '%s' "$response" | jq -r '
		(.data.repository // {}) | to_entries[] | .value | select(type == "object")
		| select((.oid // "" | tostring) | test("^[a-fA-F0-9]{40,64}$"))
		| select((.committedDate // "" | tostring) | test("^\\S+$"))
		| [.oid, .committedDate] | @tsv
	' 2>/dev/null) || return 1
	[[ -n "$parsed" ]] || return 1
	while IFS=$'\t' read -r oid commit_ts; do
		[[ -n "$oid" && -n "$commit_ts" ]] || continue
		[[ "$(_ts_to_epoch "$commit_ts")" -gt 0 ]] || continue
		_stale_commit_date_cache_put "${repo_slug}|${oid}" "$commit_ts"
	done <<<"$parsed"
	return 0
}

# Prefetch uncached tip dates in groups of STALE_COMMIT_DATE_BATCH_SIZE
# (default 50, max 100). Best effort; never decides staleness by itself.
_stale_commit_date_prefetch() {
	local repo_slug="$1"
	local rows="$2"
	local batch_size="${STALE_COMMIT_DATE_BATCH_SIZE:-50}"
	local branch="" sha="" fields="" count=0
	[[ "$batch_size" =~ ^[1-9][0-9]*$ ]] || batch_size=50
	[[ "$batch_size" -gt 100 ]] && batch_size=100
	while IFS=$'\t' read -r branch sha; do
		[[ -n "$branch" && "$sha" =~ ^[a-fA-F0-9]{40,64}$ ]] || continue
		_stale_commit_date_cache_get "${repo_slug}|${sha}" && continue
		[[ "$fields" == *"\"${sha}\""* ]] && continue
		fields="${fields}c${count}:object(oid:\"${sha}\"){...on Commit{oid committedDate}} "
		count=$((count + 1))
		if [[ "$count" -ge "$batch_size" ]]; then
			_stale_commit_date_fetch_group "$repo_slug" "$fields" || return 0
			fields=""
			count=0
		fi
	done <<<"$rows"
	[[ -n "$fields" ]] && _stale_commit_date_fetch_group "$repo_slug" "$fields"
	return 0
}

# GH#33383: remote issue branches are progress even before a PR exists.
# Returns 0 for recent OR indeterminate evidence (protect ownership), 1 only
# after all matching remote tips are known to be old. Committer time is a proxy
# for push time; GitHub's refs API does not expose an actual pushed-at timestamp.
# Also leaves the newest old tip in _STALE_BRANCH_CHECKPOINT for salvage.
_stale_assignment_has_recent_branch_activity() {
	local issue_number="$1"
	local repo_slug="$2"
	local now_epoch="$3"
	local effective_threshold="$4"
	local comments_json="${5:-[]}"
	local refs="" rows="" named_branch=""
	local branch="" sha="" commit_ts="" commit_epoch="" newest_epoch=0
	local _refs_timeout="${STALE_BRANCH_REFS_TIMEOUT_SECONDS:-45}" _loop_deadline=0 _rem=0
	[[ "$_refs_timeout" =~ ^[1-9][0-9]*$ ]] || _refs_timeout=45
	_STALE_BRANCH_CHECKPOINT=""
	# Only the latest trusted dispatch comment can name a nonstandard branch.
	named_branch=$(printf '%s' "$comments_json" | jq -r '
		[.[] | select(.author_association | IN("OWNER", "MEMBER", "COLLABORATOR"))
		| select((.body // empty) | test("Dispatching worker|DISPATCH_CLAIM|Worker \\(PID"; "i"))]
		| sort_by(.created_at) | last | (.body // empty)
		| [scan("(?:branch=|\\*\\*Branch\\*\\*:[ \\t]*`?)([A-Za-z0-9_./-]+)") | .[0]] | first // empty
	' 2>/dev/null) || return 0
	# GH#43948: bound matching-refs/heads/ pagination; timeout fails closed (return 0).
	refs=$(_stale_run_bounded "$_refs_timeout" gh api --paginate --slurp "repos/${repo_slug}/git/matching-refs/heads/" 2>/dev/null) || return 0
	rows=$(printf '%s' "$refs" | jq -r --arg issue "$issue_number" --arg named "$named_branch" '
		.[] | .[] | (.ref | ltrimstr("refs/heads/")) as $branch
		| select(($branch | test("gh" + $issue + "([^0-9]|$)")) or ($named != "" and $branch == $named))
		| [$branch, .object.sha] | @tsv
	' 2>/dev/null) || return 0
	# GH#43653: refs above are always live; only immutable SHA dates are reused.
	_stale_commit_date_prefetch "$repo_slug" "$rows"
	_loop_deadline=$((SECONDS + _refs_timeout))
	while IFS=$'\t' read -r branch sha; do
		[[ -n "$branch" ]] || continue
		[[ "$sha" =~ ^[a-fA-F0-9]{40,64}$ ]] || return 0
		if _stale_commit_date_cache_get "${repo_slug}|${sha}"; then
			commit_ts="$_STALE_COMMIT_DATE_HIT"
		else
			_rem=$((_loop_deadline - SECONDS))
			[[ "$_rem" -gt 0 ]] || return 0
			commit_ts=$(_stale_run_bounded "$_rem" gh api "repos/${repo_slug}/git/commits/${sha}" --jq '.committer.date // empty' 2>/dev/null) || return 0
		fi
		commit_epoch=$(_ts_to_epoch "$commit_ts")
		[[ "$commit_epoch" -gt 0 ]] || return 0
		_stale_commit_date_cache_put "${repo_slug}|${sha}" "$commit_ts"
		if [[ "$commit_epoch" -gt "$newest_epoch" ]]; then
			newest_epoch="$commit_epoch"
			_STALE_BRANCH_CHECKPOINT="${branch} (commit ${sha}, committed ${commit_ts})"
		fi
		[[ $((now_epoch - commit_epoch)) -lt "$effective_threshold" ]] && return 0
	done <<<"$rows"
	return 1
}

_stale_assignment_load_threshold_context() {
	local issue_number="$1"
	local repo_slug="$2"
	local comments_json="$3"
	local now_epoch="$4"
	local threshold_output=""
	if ! threshold_output=$(_resolve_stale_threshold "$issue_number" "$repo_slug" "$comments_json" "$now_epoch"); then
		return 1
	fi
	local -a threshold_fields=()
	local threshold_line=""
	while IFS= read -r threshold_line; do
		threshold_fields[${#threshold_fields[@]}]="$threshold_line"
	done <<<"$threshold_output"
	_STALE_CONTEXT_INTERACTIVE="${threshold_fields[0]:-false}"
	_STALE_CONTEXT_THRESHOLD="${threshold_fields[1]:-$STALE_ASSIGNMENT_THRESHOLD_SECONDS}"
	_STALE_CONTEXT_CREATED_AT="${threshold_fields[2]:-}"
	_STALE_CONTEXT_UPDATED_AT="${threshold_fields[3]:-}"
	return 0
}

# GH#30274: a live interactive stamp + owned worktree outranks age and absent
# headless-worker evidence, so the function checks that fence before API reads.
# GH#43653: one call is one attempt; its commit-date cache is discarded on return.
# GH#43948: raw comment pages fetched during evaluation are persisted to a
# private attempt-local file so _recover_stale_assignment reuses them without
# re-paginating, and deleted on return.
_STALE_EVAL_COMMENTS_PAGES_FILE=""
_STALE_EVAL_COMMENTS_KEY=""

_is_stale_assignment() {
	local issue_number="${1:-}"
	local repo_slug="${2:-}"
	local rc=0
	local _pages_base="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	_STALE_COMMIT_DATE_CACHE=""
	_STALE_EVAL_COMMENTS_PAGES_FILE=""
	_STALE_EVAL_COMMENTS_KEY=""
	if [[ -n "$issue_number" && -n "$repo_slug" ]] && mkdir -p "$_pages_base" 2>/dev/null; then
		_STALE_EVAL_COMMENTS_PAGES_FILE=$(umask 077 && mktemp "${_pages_base}/stale-comments.XXXXXX" 2>/dev/null) || _STALE_EVAL_COMMENTS_PAGES_FILE=""
		[[ -n "$_STALE_EVAL_COMMENTS_PAGES_FILE" ]] && _STALE_EVAL_COMMENTS_KEY="${repo_slug}#${issue_number}"
	fi
	_is_stale_assignment_evaluate "$@" || rc=$?
	if [[ -n "${_STALE_EVAL_COMMENTS_PAGES_FILE:-}" && -f "$_STALE_EVAL_COMMENTS_PAGES_FILE" && ! -L "$_STALE_EVAL_COMMENTS_PAGES_FILE" ]]; then
		rm -f "$_STALE_EVAL_COMMENTS_PAGES_FILE" 2>/dev/null || true
	fi
	_STALE_EVAL_COMMENTS_PAGES_FILE=""
	_STALE_EVAL_COMMENTS_KEY=""
	_STALE_COMMIT_DATE_CACHE=""
	return "$rc"
}

_is_stale_assignment_evaluate() {
	local issue_number="$1"
	local repo_slug="$2"
	local blocking_assignees="$3"
	local now_epoch
	now_epoch=$(date +%s)
	_STALE_BRANCH_CHECKPOINT=""

	# GH#3894/t2769: slurp all comment pages before sorting, not per-page --jq.
	# GH#18816: API failure is not staleness; protect ownership this pulse cycle.
	local comments_json
	if _interactive_claim_fence_blocks_dispatch "$issue_number" "$repo_slug" || ! comments_json=$(_stale_check_timed comments_fetch _stale_assignment_fetch_comments_json "$issue_number" "$repo_slug" "$_STALE_EVAL_COMMENTS_PAGES_FILE"); then
		# Cannot fetch comments — cannot determine staleness. Fail-CLOSED:
		# keep the existing assignment protection for this pulse cycle.
		return 1
	fi

	# t2132+t2153: resolve interactive ownership after comments are available so
	# origin:worker issues can still honor a live interactive takeover. Metadata
	# lookup failures fail closed instead of silently falling back to 600 seconds.
	if ! _stale_check_timed threshold_context _stale_assignment_load_threshold_context "$issue_number" "$repo_slug" "$comments_json" "$now_epoch"; then
		return 1
	fi
	local is_interactive="$_STALE_CONTEXT_INTERACTIVE"
	local effective_threshold="$_STALE_CONTEXT_THRESHOLD"
	local issue_created_at="$_STALE_CONTEXT_CREATED_AT"
	local issue_updated_at="$_STALE_CONTEXT_UPDATED_AT"
	# t2153 age-floor guard: issue cannot be stale before it could signal.
	_issue_too_young_for_staleness "$issue_created_at" "$effective_threshold" "$now_epoch" && return 1

	# t2132 Fix D: include both worker dispatch and "Interactive session claimed"
	# comments from interactive-session-helper.sh when finding the latest claim.
	local last_dispatch_ts=""
	last_dispatch_ts=$(_stale_assignment_latest_dispatch_ts "$comments_json")

	# Find the most recent GitHub-visible activity. Comments are the detailed
	# event log; issue updatedAt covers lightweight timeline events such as label,
	# assignee, cross-reference, or state transitions without an extra API call.
	local last_activity_ts=""
	last_activity_ts=$(_stale_assignment_latest_activity_ts "$comments_json" "$issue_updated_at")

	# If no dispatch comment exists at all, the assignment is from a
	# non-worker source (e.g., auto-assignment at issue creation). Treat
	# as stale since there's no worker claim to protect.
	# (now_epoch already computed above for the t2153 age-floor guard.)
	local dispatch_epoch

	if [[ -z "$last_dispatch_ts" ]]; then
		# No dispatch comment — check if the last activity is also old
		if _stale_assignment_has_recent_activity "$last_activity_ts" "$now_epoch" "$effective_threshold"; then
			# Recent activity but no dispatch comment — could be manual work
			return 1
		fi
		# No dispatch comment AND no recent activity — stale
		if _stale_check_timed branch_activity _stale_assignment_has_recent_branch_activity "$issue_number" "$repo_slug" "$now_epoch" "$effective_threshold" "$comments_json"; then
			return 1
		fi
		_stale_check_timed recovery _recover_stale_assignment "$issue_number" "$repo_slug" "$blocking_assignees" \
			"no dispatch claim comment found, no recent activity (threshold=${effective_threshold}s, interactive=${is_interactive})" || return 1
		return 0
	fi

	# Dispatch comment exists — check its age against the effective threshold
	dispatch_epoch=$(_ts_to_epoch "$last_dispatch_ts")
	local dispatch_age=$((now_epoch - dispatch_epoch))

	if [[ "$dispatch_age" -lt "$effective_threshold" ]]; then
		# Dispatch claim is recent (< threshold) — honour it
		return 1
	fi

	# Dispatch claim is old. Check if there's been any progress since.
	local activity_age_msg="unknown"
	if [[ -n "$last_activity_ts" ]]; then
		local activity_epoch activity_age
		activity_epoch=$(_ts_to_epoch "$last_activity_ts")
		activity_age=$((now_epoch - activity_epoch))
		activity_age_msg="${activity_age}s"
		if [[ "$activity_age" -lt "$effective_threshold" ]]; then
			# Old dispatch but recent activity — worker may still be alive
			return 1
		fi
	fi

	# Issue comments/updatedAt are quiet. Check for an open PR only now so normal
	# dispatch checks do not burn PR-list API budget; branch pushes and draft PR
	# updates are better liveness signals than synthetic issue heartbeats.
	if _stale_check_timed open_pr_check _stale_assignment_has_recent_open_pr_activity "$issue_number" "$repo_slug" "$now_epoch" "$effective_threshold"; then
		return 1
	fi
	if _stale_check_timed branch_activity _stale_assignment_has_recent_branch_activity "$issue_number" "$repo_slug" "$now_epoch" "$effective_threshold" "$comments_json"; then
		return 1
	fi

	# Both dispatch claim and last activity are older than threshold — stale
	_stale_check_timed recovery _recover_stale_assignment "$issue_number" "$repo_slug" "$blocking_assignees" \
		"dispatch claim ${dispatch_age}s old, last activity ${activity_age_msg} old (threshold=${effective_threshold}s, interactive=${is_interactive})" || return 1
	return 0
}
