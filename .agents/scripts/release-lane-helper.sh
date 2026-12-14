#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Repository-scoped, remote compare-and-swap lane for aidevops releases.

[[ -n "${_AIDEVOPS_RELEASE_LANE_LOADED:-}" ]] && return 0
_AIDEVOPS_RELEASE_LANE_LOADED=1

_AIDEVOPS_RELEASE_LANE_BRANCH="aidevops/release-lane"
_AIDEVOPS_RELEASE_LANE_FILE=".aidevops-release-lane.json"
_AIDEVOPS_RELEASE_LANE_HEAD=""
_AIDEVOPS_RELEASE_LANE_JSON=""
_AIDEVOPS_RELEASE_LANE_RESULT=""
_AIDEVOPS_RELEASE_LANE_TOKEN=""
_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT=""
_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED="reserved"
_AIDEVOPS_RELEASE_LANE_JSON_STRING_TYPE="string"
_AIDEVOPS_RELEASE_LANE_JSON_OBJECT_TYPE="object"
_AIDEVOPS_RELEASE_LANE_RESULT_ACQUIRED="acquired"
_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX="lane-"
_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX="process-"
_AIDEVOPS_RELEASE_LANE_STALE_PREPUBLICATION_SECONDS=300
_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_RECOVERY="aggregation-recovery"
_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH="aggregation-recovery-refresh"
_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATE_COMMIT="aggregate-publication-committing"
_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH="reserved-authorization-refresh"
_AIDEVOPS_RELEASE_LANE_PHASE_RECONCILE_REQUIRED="reconcile-required"
_AIDEVOPS_RELEASE_LANE_PHASE_PUBLICATION_COMMIT="publication-committing"
_AIDEVOPS_RELEASE_LANE_UTC_STAMP_PATTERN='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
_AIDEVOPS_RELEASE_LANE_PHASE_EXACT_TAG_DEPLOYMENT="exact-tag-deployment"
_AIDEVOPS_RELEASE_LANE_PHASE_SUCCESSOR_PREPARING="aggregation-successor-preparing"
_AIDEVOPS_RELEASE_LANE_PHASE_PREPARING="preparing"
_AIDEVOPS_RELEASE_LANE_STATE_ABSENT="absent"
_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT="fenced-prepublication/v1"
_AIDEVOPS_RELEASE_LANE_FENCED_PREPARING_CONTRACT="fenced-preparing/v1"
_AIDEVOPS_RELEASE_LANE_RECLAIM_CONTRACT="same-source-reclaim/v1"
_AIDEVOPS_RELEASE_LANE_HISTORY_LIMIT=32
_AIDEVOPS_RELEASE_LANE_SHA_PATTERN='^[0-9a-f]{40}$'
_AIDEVOPS_RELEASE_LANE_SEMVER_TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$'
_AIDEVOPS_RELEASE_LANE_TRUE="true"
_AIDEVOPS_RELEASE_LANE_UNKNOWN="unknown"
_AIDEVOPS_RELEASE_LANE_EXECUTOR_DEAD="dead"

_AIDEVOPS_RELEASE_LANE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-lane-liveness.sh
source "${_AIDEVOPS_RELEASE_LANE_LIB_DIR}/release-lane-liveness.sh"

_release_lane_cache_path() {
	local repo="$1"
	local key="${repo//\//-}"
	printf '%s/release-lanes/%s.json\n' "${AIDEVOPS_STATE_DIR:-${HOME}/.aidevops/state}" "$key"
	return 0
}

_release_lane_cache_write() {
	local repo="$1"
	local state_json="$2"
	local cache_path=""
	cache_path=$(_release_lane_cache_path "$repo") || return 1
	mkdir -p "${cache_path%/*}" || return 1
	printf '%s\n' "$state_json" >"${cache_path}.tmp.$$" || return 1
	mv "${cache_path}.tmp.$$" "$cache_path" || return 1
	return 0
}

_release_lane_state_valid() {
	local repo="$1"
	local state_json="$2"
	jq -e --arg repo "$repo" --arg string_type "$_AIDEVOPS_RELEASE_LANE_JSON_STRING_TYPE" '
		.schema_version == 1 and .repository == $repo
		and (.active | type == "boolean") and (.source_pr | type == "number")
		and (.phase | type == $string_type) and (.updated_at | type == $string_type)
		and (.operation_token | type == $string_type) and (.operation_token | length > 0)
		and ((.tag == null) or (.tag | type == $string_type))
	' <<<"$state_json" >/dev/null
	return $?
}

_release_lane_cache_read() {
	local repo="$1"
	local cache_path=""
	local state_json=""
	_AIDEVOPS_RELEASE_LANE_JSON=""
	cache_path=$(_release_lane_cache_path "$repo") || return 1
	[[ -f "$cache_path" && ! -L "$cache_path" ]] || return 1
	IFS= read -r state_json <"$cache_path" || return 1
	_release_lane_state_valid "$repo" "$state_json" || return 1
	_AIDEVOPS_RELEASE_LANE_JSON="$state_json"
	return 0
}

# Exit 76 distinguishes quota exhaustion from permission errors (1) and safe
# server-error deferrals (75). Never retry here or forward response text.
_release_lane_rate_limited() {
	local step="$1"
	local status_code="$2"
	local response="$3"
	local text="" retry_after="$_AIDEVOPS_RELEASE_LANE_UNKNOWN" seconds="" now=""
	text=$(printf '%s' "$response" | tr '[:upper:]' '[:lower:]')
	if [[ "$text" == *"[gh-cooldown]"* && "$text" == *"active=true"* ]]; then
		:
	elif [[ "$status_code" == "403" || "$status_code" == "429" ]]; then
		[[ "$status_code" == "429" || "$text" == *"rate limit"* ||
			"$text" =~ x-ratelimit-remaining:[[:blank:]]*0([[:space:]]|$) ]] || return 1
	else
		return 1
	fi
	if [[ "$text" =~ retry_at=([0-9]+) ]]; then
		retry_after="${BASH_REMATCH[1]}"
	elif [[ "$text" =~ x-ratelimit-reset:[[:blank:]]*([0-9]+) ]]; then
		retry_after="${BASH_REMATCH[1]}"
	elif [[ "$text" =~ retry-after:[[:blank:]]*([0-9]+) ]]; then
		seconds="${BASH_REMATCH[1]}"
		now=$(date +%s) || return 1
		# Bound arithmetic to avoid overflow from malformed server metadata.
		if [[ ${#seconds} -le 8 ]]; then
			retry_after=$((now + 10#$seconds))
		fi
	fi
	printf 'RELEASE_LANE_WRITE step=%s status=%s rate_limited=true retry_after=%s\n' "$step" "$status_code" "$retry_after" >&2
	if [[ "$retry_after" == "unknown" ]]; then
		printf 'GitHub API quota exhausted; rerun after the GitHub cooldown expires (reset time unavailable)\n' >&2
	else
		printf 'GitHub API quota exhausted; rerun after epoch %s\n' "$retry_after" >&2
	fi
	return 0
}

# gh-transport local-admission deferral: the request was never sent
# (attempted=false), so waiting until retry_at and re-reading is safe. Bound
# (seconds) RELEASE_LANE_DEFER_BOUND (default 300, cap 900); per-read cap
# RELEASE_LANE_DEFER_MAX (default 3, cap 10). Returns 0 after waiting, else 1.
_release_lane_defer_wait() {
	local text="$1"
	local used="$2"
	local bound="${RELEASE_LANE_DEFER_BOUND:-300}"
	local cap="${RELEASE_LANE_DEFER_MAX:-3}"
	local retry_at="" now="" wait_secs=0
	# Primary cooldowns share the error kind but must return to the caller.
	[[ "$text" == *"[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission "* ]] || return 1
	[[ "$bound" =~ ^[0-9]{1,3}$ ]] && ((10#$bound <= 900)) || bound=300
	[[ "$cap" =~ ^[0-9]{1,2}$ ]] && ((10#$cap <= 10)) || cap=3
	[[ "$text" =~ retry_at=([0-9]+)([.][0-9]+)? ]] || return 1
	retry_at="${BASH_REMATCH[1]}"
	[[ -z "${BASH_REMATCH[2]}" ]] || retry_at=$((10#$retry_at + 1))
	((used < 10#$cap)) || return 1
	now=$(date +%s) || return 1
	wait_secs=$((10#$retry_at - now))
	((wait_secs >= 0)) || wait_secs=0
	((wait_secs <= 10#$bound)) || return 1
	printf 'RELEASE_LANE_READ deferred_by=local_admission wait=%ss\n' "$wait_secs" >&2
	sleep "$((wait_secs + 1))"
	return 0
}

# Capture errors without ever forwarding GitHub's body or the lane payload.
# Only failures before a ref mutation are safe to defer automatically.
_release_lane_api() {
	local step="$1"
	local safe_to_retry="$2"
	shift 2
	local response="" status_code="$_AIDEVOPS_RELEASE_LANE_UNKNOWN" retryable="false"
	local deferrals=0 is_read="$_AIDEVOPS_RELEASE_LANE_TRUE" arg=""
	for arg in "$@"; do
		[[ "$arg" == "--method" || "$arg" == "--input" ]] && is_read=""
	done
	while :; do
		if response=$(gh api "$@" 2>&1); then
			printf '%s\n' "$response"
			return 0
		fi
		# Only never-sent read deferrals are waited out; mutations are never retried here.
		[[ "$is_read" == "$_AIDEVOPS_RELEASE_LANE_TRUE" ]] && _release_lane_defer_wait "$response" "$deferrals" || break
		deferrals=$((deferrals + 1))
	done
	if [[ "$response" =~ HTTP[^[:space:]]*[[:space:]]+([0-9]{3}) ]]; then
		status_code="${BASH_REMATCH[1]}"
	fi
	_release_lane_rate_limited "$step" "$status_code" "$response" && return 76
	# A rejected non-forced update needs a fresh head check, not a blind retry.
	if [[ "$step" == "ref-update" && "$status_code" == "422" ]]; then
		printf 'RELEASE_LANE_WRITE step=%s status=422 revalidate=true\n' "$step" >&2
		return 74
	fi
	if [[ "$status_code" == 5[0-9][0-9] && "$safe_to_retry" == "$_AIDEVOPS_RELEASE_LANE_TRUE" ]]; then
		retryable="$_AIDEVOPS_RELEASE_LANE_TRUE"
	fi
	printf 'RELEASE_LANE_WRITE step=%s status=%s retryable=%s\n' "$step" "$status_code" "$retryable" >&2
	[[ "$retryable" == "$_AIDEVOPS_RELEASE_LANE_TRUE" ]] && return 75
	return 1
}

_release_lane_remote_head() {
	local repo="$1"
	local endpoint="repos/${repo}/git/ref/heads/${_AIDEVOPS_RELEASE_LANE_BRANCH}"
	local head=""
	local response=""
	local status_line=""
	local status_code=""
	local deferrals=0
	while :; do
		head=$(gh api "$endpoint" --jq '.object.sha // empty' 2>&1) && {
			printf '%s\n' "$head"
			return 0
		}
		_release_lane_defer_wait "$head" "$deferrals" || break
		deferrals=$((deferrals + 1))
	done
	status_code="$_AIDEVOPS_RELEASE_LANE_UNKNOWN"
	if [[ "$head" =~ HTTP[^[:space:]]*[[:space:]]+([0-9]{3}) ]]; then
		status_code="${BASH_REMATCH[1]}"
	fi
	_release_lane_rate_limited lane-head "$status_code" "$head" && return 76
	response=$(gh api --include --silent "$endpoint" 2>&1 || true)
	status_line="${response%%$'\n'*}"
	status_code=$(printf '%s' "$status_line" | cut -d ' ' -f 2)
	# The governed gh transport can omit stdout on HTTP errors. Native gh still
	# reports an explicit status on stderr; do not confuse unknown/auth failures
	# or local cooldowns with a missing ref, and never forward the response body.
	# Match the terminal CLI status, not status-like text inside a server message.
	if [[ ! "$status_code" =~ ^[0-9]{3}$ && "$status_line" =~ ^gh:.*\(HTTP[[:space:]]([0-9]{3})\)$ ]]; then
		status_code="${BASH_REMATCH[1]}"
	fi
	[[ "$status_code" =~ ^[0-9]{3}$ ]] || status_code="$_AIDEVOPS_RELEASE_LANE_UNKNOWN"
	_release_lane_rate_limited lane-head "$status_code" "$response" && return 76
	[[ "$status_code" == "404" ]] && return 2
	if [[ "$status_code" == 2[0-9][0-9] ]]; then
		# The first read failed transiently but the fallback succeeded. The
		# fallback suppresses the body, so reread the SHA once.
		if head=$(gh api "$endpoint" --jq '.object.sha // empty' 2>&1) && [[ -n "$head" ]]; then
			printf '%s\n' "$head"
			return 0
		fi
		printf 'RELEASE_LANE_WRITE step=lane-head status=%s retryable=true\n' "$status_code" >&2
		return 75
	fi
	if [[ "$status_code" == 5[0-9][0-9] ]]; then
		printf 'RELEASE_LANE_WRITE step=lane-head status=%s retryable=true\n' "$status_code" >&2
		return 75
	fi
	printf 'RELEASE_LANE_WRITE step=lane-head status=%s retryable=false\n' "$status_code" >&2
	return 1
}

release_lane_read() {
	local repo="$1"
	local head=""
	local state_json=""
	local head_rc=0
	_AIDEVOPS_RELEASE_LANE_HEAD=""
	_AIDEVOPS_RELEASE_LANE_JSON=""
	head=$(_release_lane_remote_head "$repo") || head_rc=$?
	case "$head_rc" in
	0) ;;
	2) return 2 ;;
	*) return "$head_rc" ;;
	esac
	[[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
	state_json=$(_release_lane_api state-read true "repos/${repo}/contents/${_AIDEVOPS_RELEASE_LANE_FILE}?ref=${head}" \
		--jq '.content | @base64d') || return $?
	_release_lane_state_valid "$repo" "$state_json" || return 1
	_AIDEVOPS_RELEASE_LANE_HEAD="$head"
	_AIDEVOPS_RELEASE_LANE_JSON="$state_json"
	_release_lane_cache_write "$repo" "$state_json" || return 1
	return 0
}

_release_lane_create_commit() {
	local repo="$1"
	local parent="$2"
	local state_json="$3"
	local base_tree="" blob_sha="" tree_sha="" commit_sha="" payload=""
	base_tree=$(_release_lane_api commit-read true "repos/${repo}/git/commits/${parent}" --jq '.tree.sha // empty') || return $?
	[[ "$base_tree" =~ ^[0-9a-f]{40}$ ]] || return 1
	payload=$(jq -cn --arg content "$state_json" '{content:$content,encoding:"utf-8"}') || return 1
	blob_sha=$(_release_lane_api blob true "repos/${repo}/git/blobs" --method POST --input - --jq '.sha // empty' <<<"$payload") || return $?
	[[ "$blob_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	payload=$(jq -cn --arg base "$base_tree" --arg path "$_AIDEVOPS_RELEASE_LANE_FILE" --arg sha "$blob_sha" \
		'{base_tree:$base,tree:[{path:$path,mode:"100644",type:"blob",sha:$sha}]}') || return 1
	tree_sha=$(_release_lane_api tree true "repos/${repo}/git/trees" --method POST --input - --jq '.sha // empty' <<<"$payload") || return $?
	[[ "$tree_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	payload=$(jq -cn --arg message "chore(release): update repository release lane" --arg tree "$tree_sha" \
		--arg parent "$parent" '{message:$message,tree:$tree,parents:[$parent]}') || return 1
	commit_sha=$(_release_lane_api commit true "repos/${repo}/git/commits" --method POST --input - --jq '.sha // empty' <<<"$payload") || return $?
	[[ "$commit_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	printf '%s\n' "$commit_sha"
	return 0
}

_release_lane_write() {
	local repo="$1"
	local state_json="$2"
	local expected_head="${3:-}"
	local parent="$expected_head" commit_sha="" payload="" current_head=""
	local head_rc=0
	local write_rc=0
	local attempt=0
	# Every successful phase/ownership step renews the executor's remote lease.
	state_json=$(jq -c --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '.lease_at=$now' <<<"$state_json") || return 1
	if [[ -z "$parent" ]]; then
		parent=$(_release_lane_api parent-read true "repos/${repo}/git/ref/heads/main" --jq '.object.sha // empty') || return $?
	fi
	[[ "$parent" =~ ^[0-9a-f]{40}$ ]] || return 1
	commit_sha=$(_release_lane_create_commit "$repo" "$parent" "$state_json") || return $?
	if [[ -z "$expected_head" ]]; then
		payload=$(jq -cn --arg ref "refs/heads/${_AIDEVOPS_RELEASE_LANE_BRANCH}" --arg sha "$commit_sha" '{ref:$ref,sha:$sha}') || return 1
		_release_lane_api ref-create false "repos/${repo}/git/refs" --method POST --input - <<<"$payload" >/dev/null || write_rc=$?
	else
		payload=$(jq -cn --arg sha "$commit_sha" '{sha:$sha,force:false}') || return 1
		for attempt in 0 1; do
			current_head=$(_release_lane_remote_head "$repo") || head_rc=$?
			case "$head_rc" in
			0) ;;
			75 | 76) return "$head_rc" ;;
			*) return 2 ;;
			esac
			# Let the caller re-read and rebuild its transition if another writer won.
			[[ "$current_head" == "$expected_head" ]] || return 2
			write_rc=0
			_release_lane_api ref-update false "repos/${repo}/git/refs/heads/${_AIDEVOPS_RELEASE_LANE_BRANCH}" --method PATCH --input - \
				<<<"$payload" >/dev/null || write_rc=$?
			[[ "$write_rc" -eq 74 ]] || break
		done
	fi
	[[ "$write_rc" -eq 76 ]] && return 76
	[[ "$write_rc" -eq 0 ]] || return 2
	_AIDEVOPS_RELEASE_LANE_HEAD="$commit_sha"
	_AIDEVOPS_RELEASE_LANE_JSON="$state_json"
	_release_lane_cache_write "$repo" "$state_json" || return 1
	return 0
}

_release_lane_stale_prepublication() {
	local state_json="$1"
	local phase=""
	local tag_name=""
	local updated_at=""
	local updated_epoch=""
	local now_epoch=""
	local stale_after="${AIDEVOPS_RELEASE_LANE_STALE_SECONDS:-$_AIDEVOPS_RELEASE_LANE_STALE_PREPUBLICATION_SECONDS}"
	[[ "$stale_after" =~ ^[0-9]+$ && "$stale_after" -gt 0 ]] || return 1
	phase=$(jq -r '.phase' <<<"$state_json") || return 1
	tag_name=$(jq -r '.tag // ""' <<<"$state_json") || return 1
	updated_at=$(jq -r '.updated_at // ""' <<<"$state_json") || return 1
	# Only reservation is side-effect free. Once preparation starts, recovery is
	# reconcile-only because the original process may already be publishing.
	[[ "$phase" == "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" ]] || return 1
	[[ -z "$tag_name" ]] || return 1
	jq -e '(.terminal_receipt // null) == null' <<<"$state_json" >/dev/null || return 1
	jq -e '(.prepublication_recovery // null) == null' <<<"$state_json" >/dev/null || return 1
	updated_epoch=$(date -u -d "$updated_at" +%s 2>/dev/null ||
		date -u -jf '%Y-%m-%dT%H:%M:%SZ' "$updated_at" +%s 2>/dev/null || true)
	now_epoch=$(date +%s 2>/dev/null || true)
	[[ "$updated_epoch" =~ ^[0-9]+$ && "$now_epoch" =~ ^[0-9]+$ && "$now_epoch" -ge "$updated_epoch" ]] || return 1
	[[ $((now_epoch - updated_epoch)) -ge "$stale_after" ]]
	return $?
}

_release_lane_history_heads() {
	local repo="$1"
	gh api --method GET "repos/${repo}/commits" -f "sha=${_AIDEVOPS_RELEASE_LANE_BRANCH}" \
		-f "path=${_AIDEVOPS_RELEASE_LANE_FILE}" -f "per_page=${_AIDEVOPS_RELEASE_LANE_HISTORY_LIMIT}" \
		--jq '.[].sha' 2>/dev/null
	return $?
}

_release_lane_state_at_head() {
	local repo="$1"
	local head="$2"
	[[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
	gh api "repos/${repo}/contents/${_AIDEVOPS_RELEASE_LANE_FILE}?ref=${head}" \
		--jq '.content | @base64d' 2>/dev/null
	return $?
}

_release_lane_reclaim_state_matches_current() {
	local previous_state="$1"
	local current_state="$2"
	jq -e --argjson current "$current_state" --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_PREPARING" '
		def entries($manifest):
			$manifest | split(",") | map(select(length > 0) | split("@")
				| {pr:.[0],merge:(.[1] // null)});
		def compatible($old; $new):
			(entries($old)) as $old_entries | (entries($new)) as $new_entries
			| ($old_entries | length) > 0
			and all($old_entries[]; . as $entry | any($new_entries[];
				.pr == $entry.pr and ($entry.merge == null or .merge == $entry.merge)));
		.active == true and (.phase == $reserved or .phase == $preparing)
		and .repository == $current.repository and .source_pr == $current.source_pr
		and ((.snapshot_manifest_bound == true and .expected_sources == $current.expected_sources)
			or ((.snapshot_manifest_bound // false) != true
				and compatible(.expected_sources; $current.expected_sources)))
		and .snapshot_sha == $current.snapshot_sha and .snapshot_base == $current.snapshot_base
		and .snapshot_base_tag == $current.snapshot_base_tag
		and .snapshot_base_object == $current.snapshot_base_object
		and .tag == null and .terminal_receipt == null
		and (.prepublication_recovery // null) == null
		and (.aggregate_recovery // null) == null
		and (.aggregate_successor // null) == null
		and (.reserved_authorization_refresh // null) == null
	' <<<"$previous_state" >/dev/null
	return $?
}

# Prove that a contract-less lane descends from the same fenced reservation.
# Every file-changing revision between the current head and the fenced ancestor
# must retain the immutable source/snapshot identity and remain pre-publication.
#aidevops:trust-boundary
_release_lane_find_reclaimed_contract_ancestor() {
	local repo="$1"
	local current_head="$2"
	local current_state="$3"
	local heads=""
	local head=""
	local state_json=""
	local first=""
	heads=$(_release_lane_history_heads "$repo") || return 1
	[[ -n "$heads" ]] || return 1
	while IFS= read -r head; do
		[[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
		if [[ -z "$first" ]]; then
			[[ "$head" == "$current_head" ]] || return 1
			first="$head"
			continue
		fi
		state_json=$(_release_lane_state_at_head "$repo" "$head") || return 1
		_release_lane_reclaim_state_matches_current "$state_json" "$current_state" || return 1
		if jq -e --arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
			'.reservation_contract == $contract' <<<"$state_json" >/dev/null; then
			jq -cn --arg type "$_AIDEVOPS_RELEASE_LANE_RECLAIM_CONTRACT" \
				--arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
				--arg ancestor "$head" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
				'{type:$type,prior_contract:$contract,ancestor_head:$ancestor,verified_at:$now}'
			return $?
		fi
		jq -e '(.reservation_contract // null) == null' <<<"$state_json" >/dev/null || return 1
	done <<<"$heads"
	return 1
}

_release_lane_resolve_reclaim_evidence() {
	local repo="$1"
	local reclaim_head=""
	local reclaim_state=""
	if jq -e --arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
		'.reservation_contract == $contract' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		printf 'null\n'
		return 0
	fi
	if jq -e --arg type "$_AIDEVOPS_RELEASE_LANE_RECLAIM_CONTRACT" \
		--arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
		--arg sha_pattern "$_AIDEVOPS_RELEASE_LANE_SHA_PATTERN" '
		.reservation_contract_reclaim.type == $type
		and .reservation_contract_reclaim.prior_contract == $contract
		and (.reservation_contract_reclaim.previous_head | test($sha_pattern))
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		reclaim_head=$(jq -r '.reservation_contract_reclaim.previous_head' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		reclaim_state=$(_release_lane_state_at_head "$repo" "$reclaim_head") || {
			printf 'Preparing recovery refused: reclaim predecessor is unreadable\n' >&2
			return 3
		}
		_release_lane_reclaim_state_matches_current "$reclaim_state" \
			"$_AIDEVOPS_RELEASE_LANE_JSON" || {
			printf 'Preparing recovery refused: reclaim predecessor provenance diverged\n' >&2
			return 3
		}
		jq -e --arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
			'.reservation_contract == $contract' <<<"$reclaim_state" >/dev/null || {
			printf 'Preparing recovery refused: reclaim predecessor was not fenced\n' >&2
			return 3
		}
		jq -c '.reservation_contract_reclaim' <<<"$_AIDEVOPS_RELEASE_LANE_JSON"
		return $?
	fi
	_release_lane_find_reclaimed_contract_ancestor "$repo" \
		"$_AIDEVOPS_RELEASE_LANE_HEAD" "$_AIDEVOPS_RELEASE_LANE_JSON" || {
		printf 'Preparing recovery refused: no verified fenced reservation lineage\n' >&2
		return 3
	}
	return 0
}

# Reclaiming a preparing lane is intentionally a separate contract from stale
# reservation recovery. The caller must first prove that the isolated release
# worktree and every remote publication precursor are absent or inert.
#aidevops:trust-boundary
release_lane_recover_dead_preparing() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local attempted_tag="$4"
	local recovery_evidence="$5"
	local operation_token=""
	local state_json=""
	local updated_at=""
	local updated_epoch=""
	local now_epoch=""
	local reclaim_evidence="null"
	local stale_after="${AIDEVOPS_RELEASE_LANE_STALE_SECONDS:-$_AIDEVOPS_RELEASE_LANE_STALE_PREPUBLICATION_SECONDS}"
	[[ "$source_pr" =~ ^[0-9]+$ && -n "$expected_sources" ]] || return 1
	[[ "$attempted_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	[[ "$stale_after" =~ ^[0-9]+$ && "$stale_after" -gt 0 ]] || return 1
	release_lane_read "$repo" || return 1
	reclaim_evidence=$(_release_lane_resolve_reclaim_evidence "$repo") || return $?
	jq -e --argjson source_pr "$source_pr" --arg expected "$expected_sources" \
		--arg attempted_tag "$attempted_tag" --arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
		--argjson reclaim "$reclaim_evidence" \
		--arg sha_pattern '^[0-9a-f]{40}$' --arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_PREPARING" '
		.active == true and .source_pr == $source_pr and .phase == $preparing
		and (.reservation_contract == $contract or $reclaim != null) and .expected_sources == $expected
		and .tag == null and .terminal_receipt == null
		and (.snapshot_manifest_bound == true)
		and (.snapshot_sha | test($sha_pattern)) and (.snapshot_base | test($sha_pattern))
		and (.snapshot_base_object | test($sha_pattern))
		and (.snapshot_base_tag | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))
		and ((.preparing_recovery // null) == null
			or (.preparing_recovery.attempted_tag == $attempted_tag
				and .preparing_recovery.evidence.expected_sources == $expected))
		and (.prepublication_recovery // null) == null
		and (.aggregate_recovery // null) == null
		and (.aggregate_successor // null) == null
		and (.reserved_authorization_refresh // null) == null
		and ($attempted_tag | length) > 0
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || {
		printf 'Preparing recovery refused: lane state no longer matches the authorized recovery\n' >&2
		return 3
	}
	[[ "$(_release_lane_executor_observe "$_AIDEVOPS_RELEASE_LANE_JSON" | jq -r '.state')" == "$_AIDEVOPS_RELEASE_LANE_EXECUTOR_DEAD" ]] || return 3
	updated_at=$(jq -r '.updated_at // ""' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	updated_epoch=$(date -u -d "$updated_at" +%s 2>/dev/null ||
		date -u -jf '%Y-%m-%dT%H:%M:%SZ' "$updated_at" +%s 2>/dev/null || true)
	now_epoch=$(date +%s 2>/dev/null || true)
	[[ "$updated_epoch" =~ ^[0-9]+$ && "$now_epoch" =~ ^[0-9]+$ && "$now_epoch" -ge "$updated_epoch" ]] || return 3
	[[ $((now_epoch - updated_epoch)) -ge "$stale_after" ]] || return 3
	jq -e --arg tag "$attempted_tag" --arg expected "$expected_sources" --arg sha_pattern '^[0-9a-f]{40}$' \
		--arg absent "$_AIDEVOPS_RELEASE_LANE_STATE_ABSENT" '
		.type == "preparing-recovery/v1" and .attempted_tag == $tag
		and .expected_sources == $expected and .remote_tag == $absent
		and .github_release == $absent and .protected_branch == $absent
		and .npm == $absent and .homebrew == $absent
		and .surviving_process == $absent and .worktree_state == "isolated"
		and (.worktree_head | test($sha_pattern))
		and (.checked_at | type) == "string" and (.checked_at | length) > 0
	' <<<"$recovery_evidence" >/dev/null || return 1
	#aidevops:trust-boundary owner_session is advisory: never read it for ownership or recovery.
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(openssl rand -hex 16 2>/dev/null)" || return 1
	state_json=$(jq -c --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_PREPARING" \
		--arg token "$operation_token" --arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg tag "$attempted_tag" \
		--arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
		--argjson reclaim "$reclaim_evidence" --argjson evidence "$recovery_evidence" \
		--argjson executor "$(_release_lane_executor_capture || printf 'null')" \
		--argjson owner_session "$(_release_lane_owner_session_capture)" '
		.updated_at as $previous_updated_at | .executor as $previous_executor
		| (.preparing_recovery // null) as $existing_recovery
		| .phase=$reserved | .operation_token=$token | .owner=$owner | .updated_at=$now
		| .executor=$executor | .owner_session=$owner_session | .reservation_contract=$contract
		| if $reclaim == null then . else .reservation_contract_recovery=$reclaim end
		| .preparing_recovery=(if $existing_recovery == null then
			{previous_phase:$preparing,previous_updated_at:$previous_updated_at,
			 previous_executor:$previous_executor,attempted_tag:$tag,recovered_at:$now,evidence:$evidence}
		  else $existing_recovery
			| .revalidations=((.revalidations // []) +
				[{previous_updated_at:$previous_updated_at,previous_executor:$previous_executor,
				  recovered_at:$now,evidence:$evidence}]) end)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	_AIDEVOPS_RELEASE_LANE_RESULT="$_AIDEVOPS_RELEASE_LANE_RESULT_ACQUIRED"
	printf 'Recovered dead tagless preparing lane for PR #%s at %s\n' "$source_pr" "$attempted_tag"
	return 0
}

_release_lane_reclaim_same_source() {
	local repo="$1"
	local source_pr="$2"
	local state_json=""
	local operation_token=""
	_release_lane_stale_prepublication "$_AIDEVOPS_RELEASE_LANE_JSON" || return 3
	# Modern reservations must not steal a live/foreign executor based on age.
	if jq -e '.executor != null' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		[[ "$(_release_lane_executor_observe "$_AIDEVOPS_RELEASE_LANE_JSON" | jq -r '.state')" == "$_AIDEVOPS_RELEASE_LANE_EXECUTOR_DEAD" ]] || return 3
	fi
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(date +%s)-$$-${RANDOM:-0}"
	state_json=$(jq -c --arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		--arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" --arg token "$operation_token" \
		'.owner=$owner | .operation_token=$token | .updated_at=$now | .phase=$reserved' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	# A resumed transaction may use older code: do not inherit auto-recovery eligibility.
	#aidevops:trust-boundary owner_session is advisory: never read it for ownership or recovery.
	state_json=$(jq -c --argjson executor "$(_release_lane_executor_capture || printf 'null')" \
		--argjson owner_session "$(_release_lane_owner_session_capture)" \
		--arg contract "$_AIDEVOPS_RELEASE_LANE_RESERVATION_CONTRACT" \
		--arg type "$_AIDEVOPS_RELEASE_LANE_RECLAIM_CONTRACT" --arg previous_head "$_AIDEVOPS_RELEASE_LANE_HEAD" \
		--arg sha_pattern "$_AIDEVOPS_RELEASE_LANE_SHA_PATTERN" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		.executor as $previous_executor | (.reservation_contract // null) as $prior_contract
		| (.reservation_contract_reclaim // null) as $existing_reclaim
		| .executor=$executor | .owner_session=$owner_session
		| if $prior_contract == $contract then
			.reservation_contract_reclaim={type:$type,prior_contract:$prior_contract,
				previous_head:$previous_head,previous_executor:$previous_executor,reclaimed_at:$now}
		  elif ($existing_reclaim.type == $type
			and $existing_reclaim.prior_contract == $contract
			and ($existing_reclaim.previous_head | test($sha_pattern))) then
			.reservation_contract_reclaim=$existing_reclaim
		  else del(.reservation_contract_reclaim) end
		| del(.reservation_contract)
	' <<<"$state_json") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	_AIDEVOPS_RELEASE_LANE_RESULT="$_AIDEVOPS_RELEASE_LANE_RESULT_ACQUIRED"
	printf 'Recovered stale pre-publication release lane for PR #%s\n' "$source_pr"
	return 0
}

#aidevops:trust-boundary
# Check already-admitted host work before reserving a new lane. This snapshot
# does not atomically fence GitHub; publication must still verify the exact tree.
_release_lane_queue_preflight() {
	local repo="$1"
	local coordinated_repo="${AIDEVOPS_RELEASE_LANE_COORDINATED_REPO:-marcusquinn/aidevops}"
	local pages=""
	# shellcheck disable=SC2016 # GraphQL variables, not shell interpolation.
	local query='query($owner:String!,$name:String!,$endCursor:String) {
		repository(owner:$owner,name:$name) {
			pullRequests(first:100,after:$endCursor,states:OPEN,baseRefName:"main") {
				nodes { number autoMergeRequest { enabledAt } mergeQueueEntry { id } }
				pageInfo { hasNextPage endCursor }
			}
		}
	}'
	[[ "$repo" == "$coordinated_repo" ]] || return 0
	pages=$(gh api graphql --paginate --slurp -f query="$query" \
		-f owner="${repo%%/*}" -f name="${repo#*/}" 2>/dev/null) || {
		printf 'Cannot verify admitted GitHub merge work; release reservation deferred\n' >&2
		return 75
	}
	if ! jq -e '
		type == "array" and length > 0
		and all(.[]; (.errors // [] | length) == 0
			and (.data.repository.pullRequests.nodes | type) == "array"
			and (.data.repository.pullRequests.pageInfo.hasNextPage | type) == "boolean"
			and all(.data.repository.pullRequests.nodes[];
				(.number | type) == "number" and has("autoMergeRequest") and has("mergeQueueEntry")))
		and .[-1].data.repository.pullRequests.pageInfo.hasNextPage == false
		and all(.[] | .data.repository.pullRequests.nodes[];
			.autoMergeRequest == null and .mergeQueueEntry == null)
	' <<<"$pages" >/dev/null; then
		printf 'Queued or unverifiable GitHub merge work; release reservation deferred (no queue mutation)\n' >&2
		return 75
	fi
	return 0
}

release_lane_acquire() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local selected_head="${4:-}"
	local read_rc=0 active="false" active_pr="" phase="" now="" state_json=""
	local reclaim_rc=0
	local abandoned_snapshot=""
	local operation_token=""
	_AIDEVOPS_RELEASE_LANE_RESULT=""
	release_lane_read "$repo" || read_rc=$?
	if [[ -n "$selected_head" ]] &&
		[[ "$read_rc" -ne 0 || "$_AIDEVOPS_RELEASE_LANE_HEAD" != "$selected_head" ]]; then
		printf 'Snapshot retry refused: selected reservation changed; inspect the lane and rerun the authorized command\n' >&2
		return 75
	fi
	case "$read_rc" in
	0)
		active=$(jq -r '.active' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		active_pr=$(jq -r '.source_pr' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		phase=$(jq -r '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		if [[ "$active" == "$_AIDEVOPS_RELEASE_LANE_TRUE" ]]; then
			printf 'ACTIVE_RELEASE_LANE source_pr=%s phase=%s tag=%s\n' "$active_pr" "$phase" \
				"$(jq -r '.tag // "pending"' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")"
			printf 'Inspect with: aidevops release status %s\n' "$active_pr"
			release_lane_liveness_report "$_AIDEVOPS_RELEASE_LANE_JSON"
			if [[ "$active_pr" == "$source_pr" ]]; then
				_release_lane_reclaim_same_source "$repo" "$source_pr" || reclaim_rc=$?
				case "$reclaim_rc" in
				0) return 0 ;;
				3) ;;
				*) return "$reclaim_rc" ;;
				esac
				_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -r '.operation_token' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
				_AIDEVOPS_RELEASE_LANE_RESULT="adopted"
				return 0
			fi
			release_lane_owner_session_hint "$_AIDEVOPS_RELEASE_LANE_JSON"
			return 75
		fi
		if [[ "$active_pr" == "$source_pr" ]] &&
			jq -e '.snapshot_sha != null' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
			_release_lane_abandoned_snapshot_reservation "$_AIDEVOPS_RELEASE_LANE_JSON" || return 1
			# An assertion rejected before capture is not a reviewed manifest.
			# Keep its pin, but allow a corrected assertion through capture again.
			jq -e --arg expected "$expected_sources" '
				.snapshot_manifest_bound != true or .expected_sources == $expected
			' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
			abandoned_snapshot="$_AIDEVOPS_RELEASE_LANE_JSON"
		fi
		;;
	2) _AIDEVOPS_RELEASE_LANE_HEAD="" ;;
	*) return "$read_rc" ;;
	esac
	# The lane serializes publishers, not ordinary main merges. Snapshot
	# provenance makes queued or concurrently merged PRs independent of it.
	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(date +%s)-$$-${RANDOM:-0}"
	state_json=$(jq -cn --arg repo "$repo" --argjson source_pr "$source_pr" --arg expected_sources "$expected_sources" \
		--arg now "$now" --arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg token "$operation_token" \
		'{schema_version:1,repository:$repo,active:true,
		source_pr:$source_pr,expected_sources:$expected_sources,phase:$reserved,tag:null,owner:$owner,operation_token:$token,
		updated_at:$now,terminal_receipt:null}') || return 1
	#aidevops:trust-boundary owner_session is advisory: never read it for ownership or recovery.
	state_json=$(jq -c --argjson executor "$(_release_lane_executor_capture || printf 'null')" \
		--argjson owner_session "$(_release_lane_owner_session_capture)" \
		'.executor=$executor | .owner_session=$owner_session | .reservation_contract="fenced-prepublication/v1"' \
		<<<"$state_json") || return 1
	if [[ -n "$abandoned_snapshot" ]]; then
		state_json=$(jq -c --argjson prior "$abandoned_snapshot" '
			. + ($prior | {expected_sources,snapshot_sha,snapshot_base,snapshot_base_tag,snapshot_base_object,snapshot_manifest_bound})
			| .reservation_retry={previous:$prior}
		' <<<"$state_json") || return 1
	fi
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	_AIDEVOPS_RELEASE_LANE_RESULT="$_AIDEVOPS_RELEASE_LANE_RESULT_ACQUIRED"
	return 0
}

# Claim the single metadata-only successor slot before creating a branch or PR.
# The exact main tip and immutable source manifest make retries convergent; a
# different target cannot replace an in-flight transaction.
#aidevops:trust-boundary
release_lane_begin_aggregate_successor() {
	local repo="$1"
	local stale_pr="$2"
	local base_sha="$3"
	local expected_sources="$4"
	local branch_name="$5"
	local phase=""
	local operation_token=""
	local previous_state=""
	local state_json=""
	[[ "$stale_pr" =~ ^[0-9]+$ && "$base_sha" =~ ^[0-9a-f]{40}$ && -n "$expected_sources" && -n "$branch_name" ]] || return 1
	release_lane_read "$repo" || return 1
	if jq -e --argjson stale "$stale_pr" --arg base "$base_sha" --arg expected "$expected_sources" \
		--arg branch "$branch_name" --arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_SUCCESSOR_PREPARING" '
		.active == true and .phase == $preparing
		and .aggregate_successor.stale_pr == $stale
		and .aggregate_successor.base_sha == $base
		and .aggregate_successor.expected_sources == $expected
		and .aggregate_successor.branch == $branch
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -er '.operation_token' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		return 0
	fi
	phase=$(jq -er '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	jq -e '.active == true' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	[[ "$phase" != "$_AIDEVOPS_RELEASE_LANE_PHASE_SUCCESSOR_PREPARING" ]] || return 1
	previous_state=$(jq -c 'del(.aggregate_successor)' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(date +%s)-$$-${RANDOM:-0}"
	state_json=$(jq -c --argjson stale "$stale_pr" --arg base "$base_sha" \
		--arg expected "$expected_sources" --arg branch "$branch_name" --arg token "$operation_token" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		--arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_SUCCESSOR_PREPARING" \
		--arg status_preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_PREPARING" --argjson previous "$previous_state" '
		.phase=$preparing | .operation_token=$token | .updated_at=$now
		| .aggregate_successor={status:$status_preparing,stale_pr:$stale,base_sha:$base,
			expected_sources:$expected,branch:$branch,previous_state:$previous}
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	return 0
}

# Persist the allocated PR before the immutable trailer commit is written.
#aidevops:trust-boundary
release_lane_bind_aggregate_successor_pr() {
	local repo="$1"
	local successor_pr="$2"
	local state_json=""
	[[ "$successor_pr" =~ ^[0-9]+$ && -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_SUCCESSOR_PREPARING" \
		--argjson successor "$successor_pr" '
		.active == true and .phase == $preparing and .operation_token == $token
		and ((.aggregate_successor.pr // $successor) == $successor)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	state_json=$(jq -c --argjson successor "$successor_pr" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		.aggregate_successor.pr=$successor | .updated_at=$now
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	return 0
}

# Restore the exact prior lane phase while retaining a durable adoption record.
#aidevops:trust-boundary
release_lane_finish_aggregate_successor() {
	local repo="$1"
	local successor_pr="$2"
	local head_sha="$3"
	local state_json=""
	local previous_state=""
	[[ "$successor_pr" =~ ^[0-9]+$ && "$head_sha" =~ ^[0-9a-f]{40}$ && -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --argjson successor "$successor_pr" \
		--arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_SUCCESSOR_PREPARING" '
		.active == true and .phase == $preparing and .operation_token == $token
		and .aggregate_successor.pr == $successor
		and .aggregate_successor.previous_state.schema_version == 1
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	previous_state=$(jq -ce '.aggregate_successor.previous_state' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	state_json=$(jq -c --argjson successor "$successor_pr" --arg head "$head_sha" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --argjson transaction "$_AIDEVOPS_RELEASE_LANE_JSON" '
		. as $previous
		| $transaction.aggregate_successor as $successor_state
		| .operation_token=$transaction.operation_token | .updated_at=$now
		| .aggregate_successor=($successor_state | del(.previous_state)
			| .status="ready" | .pr=$successor | .head_sha=$head | .completed_at=$now)
	' <<<"$previous_state") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	return 0
}

release_lane_begin_aggregate_recovery() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local lane_sources="$4"
	local previous_sources="$5"
	local expected_sources="$6"
	local provisional_tag_object="${7:-}"
	local operation_token=""
	local state_json=""
	local snapshot_json=""
	local write_rc=0
	[[ -n "$lane_sources" && -n "$previous_sources" && -n "$expected_sources" ]] || return 1
	[[ "$provisional_tag_object" =~ ^[0-9a-f]{40}$ ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" --arg previous "$lane_sources" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .expected_sources == $previous
		and (.phase == "remote-publication" or .phase == "reconcile-required")
		and ((.terminal_receipt // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT="$_AIDEVOPS_RELEASE_LANE_JSON"
	snapshot_json="$_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT"
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(date +%s)-$$-${RANDOM:-0}"
	state_json=$(jq -c --arg expected "$expected_sources" --arg token "$operation_token" \
		--arg prior "$previous_sources" --arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg provisional "$provisional_tag_object" \
		--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" \
		--argjson previous "$snapshot_json" '
		.expected_sources=$expected | .operation_token=$token | .owner=$owner
		| .phase=$refresh | .updated_at=$now
		| .aggregate_recovery={previous_state:$previous,provisional_tag_object:$provisional,
			refresh:{previous_expected_sources:$prior,pending_expected_sources:$expected}}
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" --arg token "$operation_token" \
			--arg expected "$expected_sources" --arg previous "$previous_sources" \
			--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" \
			--arg provisional "$provisional_tag_object" '
			.active == true and .source_pr == $source_pr and .tag == $tag
			and .operation_token == $token and .phase == $refresh
			and .expected_sources == $expected and ((.terminal_receipt // null) == null)
			and .aggregate_recovery.provisional_tag_object == $provisional
			and .aggregate_recovery.refresh.previous_expected_sources == $previous
			and .aggregate_recovery.refresh.pending_expected_sources == $expected
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	return 0
}

release_lane_begin_aggregate_refresh() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local previous_sources="$4"
	local expected_sources="$5"
	local provisional_tag_object="$6"
	local operation_token=""
	local state_json=""
	local write_rc=0
	[[ -n "$previous_sources" && -n "$expected_sources" && "$previous_sources" != "$expected_sources" ]] || return 1
	[[ "$provisional_tag_object" =~ ^[0-9a-f]{40}$ ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" --arg previous "$previous_sources" \
		--arg provisional "$provisional_tag_object" --arg recovery "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_RECOVERY" \
		--arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATE_COMMIT" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .expected_sources == $previous and (.phase == $recovery or .phase == $committing)
		and ((.terminal_receipt // null) == null)
		and .aggregate_recovery.provisional_tag_object == $provisional
		and (.aggregate_recovery.previous_state.schema_version == 1)
		and ((.aggregate_recovery.previous_state.aggregate_recovery // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(date +%s)-$$-${RANDOM:-0}"
	state_json=$(jq -c --arg expected "$expected_sources" --arg token "$operation_token" \
		--arg previous "$previous_sources" --arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" \
		--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		.expected_sources=$expected | .operation_token=$token | .owner=$owner
		| .phase=$refresh | .updated_at=$now
		| .aggregate_recovery.refresh={previous_expected_sources:$previous,pending_expected_sources:$expected}
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" --arg token "$operation_token" \
			--arg expected "$expected_sources" --arg previous "$previous_sources" \
			--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" \
			--arg provisional "$provisional_tag_object" '
			.active == true and .source_pr == $source_pr and .tag == $tag
			and .operation_token == $token and .phase == $refresh
			and .expected_sources == $expected and ((.terminal_receipt // null) == null)
			and .aggregate_recovery.provisional_tag_object == $provisional
			and .aggregate_recovery.refresh.previous_expected_sources == $previous
			and .aggregate_recovery.refresh.pending_expected_sources == $expected
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	return 0
}

release_lane_finish_aggregate_refresh() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local previous_sources="$4"
	local expected_sources="$5"
	local provisional_tag_object="$6"
	local state_json=""
	local write_rc=0
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
		--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --arg previous "$previous_sources" \
		--arg expected "$expected_sources" --arg provisional "$provisional_tag_object" \
		--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .operation_token == $token and .phase == $refresh
		and .expected_sources == $expected and ((.terminal_receipt // null) == null)
		and .aggregate_recovery.provisional_tag_object == $provisional
		and .aggregate_recovery.refresh.previous_expected_sources == $previous
		and .aggregate_recovery.refresh.pending_expected_sources == $expected
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	state_json=$(jq -c --arg recovery "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_RECOVERY" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		.phase=$recovery | .updated_at=$now | del(.aggregate_recovery.refresh)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
			--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --arg expected "$expected_sources" \
			--arg provisional "$provisional_tag_object" \
			--arg recovery "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_RECOVERY" '
			.active == true and .source_pr == $source_pr and .tag == $tag
			and .operation_token == $token and .phase == $recovery
			and .expected_sources == $expected and ((.terminal_receipt // null) == null)
			and .aggregate_recovery.provisional_tag_object == $provisional
			and ((.aggregate_recovery.refresh // null) == null)
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	return 0
}

release_lane_claim_aggregate_publication() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local expected_sources="$4"
	local state_json=""
	local write_rc=0
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	if jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
		--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --arg expected "$expected_sources" \
		--arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATE_COMMIT" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .operation_token == $token and .phase == $committing
		and .expected_sources == $expected and ((.terminal_receipt // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		return 0
	fi
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
		--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --arg expected "$expected_sources" \
		--arg recovery "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_RECOVERY" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .operation_token == $token and .phase == $recovery
		and .expected_sources == $expected and ((.terminal_receipt // null) == null)
		and ((.aggregate_recovery.refresh // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	state_json=$(jq -c --arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATE_COMMIT" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '.phase=$committing | .updated_at=$now' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
			--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --arg expected "$expected_sources" \
			--arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATE_COMMIT" '
			.active == true and .source_pr == $source_pr and .tag == $tag
			and .operation_token == $token and .phase == $committing
			and .expected_sources == $expected and ((.terminal_receipt // null) == null)
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	return 0
}

release_lane_verify_aggregate_publication() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local expected_sources="$4"
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
		--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --arg expected "$expected_sources" \
		--arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATE_COMMIT" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .operation_token == $token and .phase == $committing
		and .expected_sources == $expected and ((.terminal_receipt // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null
	return $?
}

# GH#41636: the fenced launcher records .tag when it claims publication, before
# version-manager runs, so a failed attempt's tag field proves no artifact.
# Print that tag only for the exact claimed-then-failed shape; callers must
# still prove every publication artifact absent.
#aidevops:trust-boundary
release_lane_failed_fenced_claim_tag() {
	local state_json="$1"
	jq -er --arg reconcile "$_AIDEVOPS_RELEASE_LANE_PHASE_RECONCILE_REQUIRED" \
		--arg contract "$_AIDEVOPS_RELEASE_LANE_FENCED_PREPARING_CONTRACT" \
		--arg string_type "$_AIDEVOPS_RELEASE_LANE_JSON_STRING_TYPE" \
		--arg semver "$_AIDEVOPS_RELEASE_LANE_SEMVER_TAG_PATTERN" '
		select(.phase == $reconcile and .preparing_contract == $contract
			and (.prepublication_recovery // null) == null
			and (.tag | type == $string_type and test($semver))
			and .intended_tag == .tag)
		| .tag
	' <<<"$state_json"
	return $?
}

# GH#41643: the parent's reconcile-required write after a failed version-manager
# exit is best effort, so a GitHub quota 403 can leave the claim in
# publication-committing. Replay only that lost write for the exact fenced
# claim, when its executor is dead on this host and this host's failure evidence
# for the claimed tag was recorded at or after the claim (the parent writes it
# only after observing the child's exit). Token, tag and contract are unchanged;
# the GH#41636 recovery still re-proves death, evidence and artifact absence.
# Exit 3 means not eligible and leaves the lane untouched.
#aidevops:trust-boundary
release_lane_replay_lost_failure_transition() {
	local repo="$1"
	local source_pr="$2"
	local evidence_json="$3"
	local observation=""
	local state_json=""
	[[ "$source_pr" =~ ^[0-9]+$ && -n "$evidence_json" ]] || return 1
	release_lane_read "$repo" || return $?
	jq -e --argjson pr "$source_pr" --arg repo "$repo" \
		--arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_PUBLICATION_COMMIT" \
		--arg contract "$_AIDEVOPS_RELEASE_LANE_FENCED_PREPARING_CONTRACT" \
		--arg string_type "$_AIDEVOPS_RELEASE_LANE_JSON_STRING_TYPE" \
		--arg object_type "$_AIDEVOPS_RELEASE_LANE_JSON_OBJECT_TYPE" \
		--arg semver "$_AIDEVOPS_RELEASE_LANE_SEMVER_TAG_PATTERN" \
		--arg stamp "$_AIDEVOPS_RELEASE_LANE_UTC_STAMP_PATTERN" \
		--argjson evidence "$evidence_json" '
		($evidence | type) == $object_type
		and .active == true and .source_pr == $pr and .phase == $committing
		and ((.terminal_receipt // null) == null) and .preparing_contract == $contract
		and (.tag | type == $string_type and test($semver)) and .intended_tag == .tag
		and (.prepublication_recovery // null) == null and (.aggregate_recovery // null) == null
		and (.aggregate_successor // null) == null and (.reserved_authorization_refresh // null) == null
		and (.updated_at | type == $string_type and test($stamp))
		and $evidence.schema_version == 1 and $evidence.status == "failed"
		and $evidence.repository == $repo and $evidence.requested_pr == $pr
		and $evidence.attempted_tag == .tag
		and ($evidence.recorded_at | type == $string_type and test($stamp))
		and $evidence.recorded_at >= .updated_at
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null 2>&1 || return 3
	observation=$(_release_lane_executor_observe "$_AIDEVOPS_RELEASE_LANE_JSON") || return 3
	[[ "$(jq -r '.state // "unknown"' <<<"$observation" 2>/dev/null)" == "$_AIDEVOPS_RELEASE_LANE_EXECUTOR_DEAD" ]] || return 3
	state_json=$(jq -c --arg reconcile "$_AIDEVOPS_RELEASE_LANE_PHASE_RECONCILE_REQUIRED" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --argjson evidence "$evidence_json" '
		.lost_failure_transition={previous_phase:.phase,previous_updated_at:.updated_at,
			evidence_recorded_at:$evidence.recorded_at,replayed_at:$now}
		| .phase=$reconcile | .updated_at=$now
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	printf 'Replayed lost failure transition for PR #%s (%s): publication-committing -> reconcile-required\n' \
		"$source_pr" "$(jq -r '.tag' <<<"$state_json")"
	return 0
}

#aidevops:trust-boundary
release_lane_reopen_failed_prepublication() {
	local repo="$1"
	local source_pr="$2"
	local failed_expected_sources="$3"
	local failed_source_pr="$4"
	local failed_source_merge="$5"
	local attempted_tag="${6:-}"
	local operation_token=""
	local state_json=""
	local fenced_tag=""
	local write_rc=0
	[[ "$source_pr" =~ ^[0-9]+$ && "$failed_source_pr" =~ ^[0-9]+$ ]] || return 1
	[[ "$failed_source_merge" =~ ^[0-9a-f]{40}$ && "$attempted_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	[[ -n "$failed_expected_sources" ]] || return 1
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	fenced_tag=$(release_lane_failed_fenced_claim_tag "$_AIDEVOPS_RELEASE_LANE_JSON") || fenced_tag=""
	[[ -z "$fenced_tag" || "$fenced_tag" == "$attempted_tag" ]] || return 1
	jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg failed_expected "$failed_expected_sources" --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" \
		--arg reconcile "$_AIDEVOPS_RELEASE_LANE_PHASE_RECONCILE_REQUIRED" \
		--arg string_type "$_AIDEVOPS_RELEASE_LANE_JSON_STRING_TYPE" --arg object_type "$_AIDEVOPS_RELEASE_LANE_JSON_OBJECT_TYPE" \
		--argjson failed_source_pr "$failed_source_pr" --arg failed_source_merge "$failed_source_merge" \
		--arg attempted_tag "$attempted_tag" --arg fenced_tag "$fenced_tag" '
		(.prepublication_recovery // null) as $recovery
		| (($recovery != null) and (($recovery | type) == $object_type)
			and $recovery.previous_phase == $reconcile
			and (($recovery.previous_updated_at | type) == $string_type)
			and (($recovery.recovered_at | type) == $string_type)
			and $recovery.failed_source_pr == $failed_source_pr
			and $recovery.failed_source_merge == $failed_source_merge
			and $recovery.attempted_tag == $attempted_tag
			and $recovery.failed_expected_sources == $failed_expected
			and (($recovery.current_expected_sources | type) == $string_type)
			and .expected_sources == $recovery.current_expected_sources) as $recovery_matches
		|
		.active == true and .source_pr == $source_pr and .operation_token == $token
		and (.tag == null or ($fenced_tag != "" and .phase == $reconcile and .tag == $fenced_tag))
		and ((.terminal_receipt // null) == null)
		and ((.phase == $reconcile and .expected_sources == $failed_expected and $recovery == null)
			or (.phase == $reserved and $recovery_matches)
			or (.phase == $refresh and $recovery_matches
				and .reserved_authorization_refresh.previous_expected_sources == $failed_expected
				and .reserved_authorization_refresh.pending_expected_sources == .expected_sources))
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(date +%s)-$$-${RANDOM:-0}"
	state_json=$(jq -c --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg reconcile "$_AIDEVOPS_RELEASE_LANE_PHASE_RECONCILE_REQUIRED" \
		--arg failed_expected "$failed_expected_sources" \
		--arg token "$operation_token" --arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --argjson failed_source_pr "$failed_source_pr" \
		--arg failed_source_merge "$failed_source_merge" --arg attempted_tag "$attempted_tag" \
		--arg fenced_tag "$fenced_tag" '
		(.prepublication_recovery // null) as $existing_recovery
		| .updated_at as $previous_updated_at
		| if $existing_recovery == null then .phase=$reserved else . end
		| .operation_token=$token | .owner=$owner | .updated_at=$now
		| .prepublication_recovery=(if $existing_recovery == null then
			{previous_phase:$reconcile,previous_updated_at:$previous_updated_at,
			 failed_source_pr:$failed_source_pr,failed_source_merge:$failed_source_merge,
			 attempted_tag:$attempted_tag,failed_expected_sources:$failed_expected,
			 current_expected_sources:$failed_expected,recovered_at:$now}
			+ (if $fenced_tag == "" then {} else {fenced_claim_tag:$fenced_tag} end)
		  else $existing_recovery + {revalidated_at:$now} end)
		# The next launcher re-arms a fresh contract from a null tag (GH#41636).
		| if $fenced_tag == "" then . else .tag=null | del(.intended_tag, .preparing_contract) end
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	state_json=$(_release_lane_transfer_executor_identity "$state_json") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson source_pr "$source_pr" --arg token "$operation_token" \
			--arg failed_expected "$failed_expected_sources" --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
			--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" \
			--argjson failed_source_pr "$failed_source_pr" --arg failed_source_merge "$failed_source_merge" \
			--arg attempted_tag "$attempted_tag" '
			.active == true and .source_pr == $source_pr and .operation_token == $token
			and (.phase == $reserved or .phase == $refresh) and .tag == null
			and ((.terminal_receipt // null) == null)
			and .prepublication_recovery.failed_source_pr == $failed_source_pr
			and .prepublication_recovery.failed_source_merge == $failed_source_merge
			and .prepublication_recovery.attempted_tag == $attempted_tag
			and .prepublication_recovery.failed_expected_sources == $failed_expected
			and .prepublication_recovery.current_expected_sources == .expected_sources
			and (.phase != $refresh
				or (.reserved_authorization_refresh.previous_expected_sources == $failed_expected
					and .reserved_authorization_refresh.pending_expected_sources == .expected_sources))
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	_AIDEVOPS_RELEASE_LANE_RESULT="$_AIDEVOPS_RELEASE_LANE_RESULT_ACQUIRED"
	printf 'Recovered verified failed pre-publication release lane for PR #%s\n' "$source_pr"
	return 0
}

release_lane_expand_reserved_authorization() {
	local repo="$1"
	local source_pr="$2"
	# Keep this value byte-exact: supported older lanes may contain PR-only intent,
	# and rollback must restore that representation rather than a resolved manifest.
	local previous_sources="$3"
	local expected_sources="$4"
	local operation_token=""
	local state_json=""
	local snapshot_json=""
	local write_rc=0
	[[ -n "$previous_sources" && -n "$expected_sources" && "$previous_sources" != "$expected_sources" ]] || return 1
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	if jq -e --argjson source_pr "$source_pr" --arg previous "$previous_sources" \
		--arg expected "$expected_sources" --arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" '
		.active == true and .source_pr == $source_pr and .operation_token != ""
		and .phase == $refresh and .tag == null and .expected_sources == $expected
		and ((.terminal_receipt // null) == null)
		and .reserved_authorization_refresh.previous_expected_sources == $previous
		and .reserved_authorization_refresh.pending_expected_sources == $expected
		and (.reserved_authorization_refresh.previous_state.schema_version == 1)
		and ((.prepublication_recovery // null) == null
			or .prepublication_recovery.current_expected_sources == $expected)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -er '.operation_token' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT=$(jq -ce '.reserved_authorization_refresh.previous_state' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		return 0
	fi
	jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg previous "$previous_sources" --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" '
		.active == true and .source_pr == $source_pr and .operation_token == $token
		and .phase == $reserved and .tag == null and .expected_sources == $previous
		and ((.terminal_receipt // null) == null)
		and ((.prepublication_recovery // null) == null
			or .prepublication_recovery.current_expected_sources == $previous)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT="$_AIDEVOPS_RELEASE_LANE_JSON"
	snapshot_json="$_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT"
	operation_token="${_AIDEVOPS_RELEASE_LANE_TOKEN_PREFIX}$(date +%s)-$$-${RANDOM:-0}"
	state_json=$(jq -c --arg expected "$expected_sources" --arg previous "$previous_sources" \
		--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" --arg token "$operation_token" \
		--arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		--argjson snapshot "$snapshot_json" '
		.expected_sources=$expected | .phase=$refresh | .operation_token=$token
		| .owner=$owner | .updated_at=$now
		| if (.prepublication_recovery // null) != null then
			.prepublication_recovery.current_expected_sources=$expected else . end
		| .reserved_authorization_refresh={previous_state:$snapshot,
			previous_expected_sources:$previous,pending_expected_sources:$expected}
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson source_pr "$source_pr" --arg token "$operation_token" \
			--arg previous "$previous_sources" --arg expected "$expected_sources" \
			--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" '
			.active == true and .source_pr == $source_pr and .operation_token == $token
			and .phase == $refresh and .tag == null and .expected_sources == $expected
			and ((.terminal_receipt // null) == null)
			and .reserved_authorization_refresh.previous_expected_sources == $previous
			and .reserved_authorization_refresh.pending_expected_sources == $expected
			and ((.prepublication_recovery // null) == null
				or .prepublication_recovery.current_expected_sources == $expected)
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	_AIDEVOPS_RELEASE_LANE_TOKEN="$operation_token"
	return 0
}

release_lane_finish_reserved_authorization() {
	local repo="$1"
	local source_pr="$2"
	local previous_sources="$3"
	local expected_sources="$4"
	local state_json=""
	local write_rc=0
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg previous "$previous_sources" --arg expected "$expected_sources" \
		--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" '
		.active == true and .source_pr == $source_pr and .operation_token == $token
		and .phase == $refresh and .tag == null and .expected_sources == $expected
		and ((.terminal_receipt // null) == null)
		and .reserved_authorization_refresh.previous_expected_sources == $previous
		and .reserved_authorization_refresh.pending_expected_sources == $expected
		and ((.prepublication_recovery // null) == null
			or .prepublication_recovery.current_expected_sources == $expected)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	state_json=$(jq -c --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		.phase=$reserved | .updated_at=$now | del(.reserved_authorization_refresh)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
			--arg expected "$expected_sources" --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" '
			.active == true and .source_pr == $source_pr and .operation_token == $token
			and .phase == $reserved and .tag == null and .expected_sources == $expected
			and ((.terminal_receipt // null) == null)
			and ((.reserved_authorization_refresh // null) == null)
			and ((.prepublication_recovery // null) == null
				or .prepublication_recovery.current_expected_sources == $expected)
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	return 0
}

release_lane_restore_reserved_authorization() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local snapshot_json="$4"
	local write_rc=0
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg expected "$expected_sources" --arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" '
		.active == true and .source_pr == $source_pr and .operation_token == $token
		and .phase == $refresh and .tag == null and .expected_sources == $expected
		and ((.terminal_receipt // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	jq -e --argjson source_pr "$source_pr" --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" '
		.schema_version == 1 and .active == true and .source_pr == $source_pr
		and .phase == $reserved and .tag == null
	' <<<"$snapshot_json" >/dev/null || return 1
	_release_lane_write "$repo" "$snapshot_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		[[ "$(jq -cS . <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" == "$(jq -cS . <<<"$snapshot_json")" ]] || return "$write_rc"
	fi
	_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -r '.operation_token' <<<"$snapshot_json") || return 1
	return 0
}

release_lane_restore_aggregate_recovery() {
	local repo="$1"
	local source_pr="$2"
	local snapshot_json="$3"
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg recovery "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_RECOVERY" \
		--arg refresh "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" \
		--arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATE_COMMIT" '
		.active == true and .source_pr == $source_pr
		and (.phase == $recovery or .phase == $refresh or .phase == $committing)
		and .operation_token == $token
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	if [[ -z "$snapshot_json" ]]; then
		snapshot_json=$(jq -ce '.aggregate_recovery.previous_state' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	fi
	jq -e --argjson source_pr "$source_pr" '
		.schema_version == 1 and .active == true and .source_pr == $source_pr
	' <<<"$snapshot_json" >/dev/null || return 1
	_release_lane_write "$repo" "$snapshot_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || return $?
	_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -r '.operation_token' <<<"$snapshot_json") || return 1
	return 0
}

release_lane_update() {
	local repo="$1"
	local source_pr="$2"
	local phase="$3"
	local tag_name="${4:-}"
	local state_json=""
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		'.active == true and .source_pr == $source_pr and .operation_token == $token' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	state_json=$(jq -c --arg phase "$phase" --arg tag "$tag_name" \
		--arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_PREPARING" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		.phase=$phase | .tag=(if $tag == "" then .tag else $tag end) | .updated_at=$now
		| if $phase == $preparing then del(.prepublication_recovery) else . end
	' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD"
	return $?
}

release_lane_update_if_owned() {
	local repo="$1"
	local source_pr="$2"
	local phase="$3"
	local tag_name="${4:-}"
	local read_rc=0
	release_lane_read "$repo" || read_rc=$?
	case "$read_rc" in
	2) return 0 ;;
	0) ;;
	*) return 1 ;;
	esac
	if [[ -z "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]]; then
		_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -r '.operation_token' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	fi
	if jq -e --argjson source_pr "$source_pr" '.active == true and .source_pr == $source_pr' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		release_lane_update "$repo" "$source_pr" "$phase" "$tag_name"
		return $?
	fi
	jq -e '.active != true' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null
	return $?
}

# Defer only the exact published attempt after a proven stale-runtime refusal.
#aidevops:trust-boundary
release_lane_defer_stale_runtime_recovery() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local attempt_head="$4"
	local attempt_owner="$5"
	local state_json=""
	[[ "$source_pr" =~ ^[0-9]+$ && "$tag_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	[[ "$attempt_head" =~ $_AIDEVOPS_RELEASE_LANE_SHA_PATTERN ]] || return 1
	[[ "$attempt_owner" == "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}"* ]] || return 1
	release_lane_read "$repo" || return 1
	[[ "$_AIDEVOPS_RELEASE_LANE_HEAD" == "$attempt_head" ]] || return 2
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" --arg owner "$attempt_owner" \
		--arg phase "$_AIDEVOPS_RELEASE_LANE_PHASE_EXACT_TAG_DEPLOYMENT" '
		.active == true and .source_pr == $source_pr and .tag == $tag and .phase == $phase
		and .owner == $owner
		and ((.terminal_receipt // null) == null) and ((.stale_runtime_recovery // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 2
	state_json=$(jq -c --arg phase "$_AIDEVOPS_RELEASE_LANE_PHASE_RECONCILE_REQUIRED" \
		--arg head "$attempt_head" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		--arg exact_phase "$_AIDEVOPS_RELEASE_LANE_PHASE_EXACT_TAG_DEPLOYMENT" '
		.phase=$phase | .updated_at=$now
		| .stale_runtime_recovery={type:"stale-runtime/v1",attempt_head:$head,failed_phase:$exact_phase,deferred_at:$now}
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$attempt_head"
	return $?
}

# True when the cached lane is terminal for the source PR with the given receipt.
_release_lane_is_terminal_for() {
	local source_pr="$1"
	local receipt="$2"
	jq -e --argjson source_pr "$source_pr" --arg receipt "$receipt" '
		.active == false and .source_pr == $source_pr
		and .phase == "terminal" and .terminal_receipt == $receipt
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null
	return $?
}

release_lane_finalize() {
	local repo="$1"
	local source_pr="$2"
	local receipt="$3"
	local state_json=""
	local write_rc=0
	local attempt=0 read_rc=0 expected_head=""
	[[ -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	for attempt in 0 1; do
		# Idempotent: a lane already terminal for this source and receipt needs no second write.
		if _release_lane_is_terminal_for "$source_pr" "$receipt"; then
			return 0
		fi
		jq -e --argjson source_pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
			'.active == true and .source_pr == $source_pr and .operation_token == $token' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
		state_json=$(jq -c --arg receipt "$receipt" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
			'.active=false | .phase="terminal" | .terminal_receipt=$receipt | .updated_at=$now' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		expected_head="$_AIDEVOPS_RELEASE_LANE_HEAD"
		write_rc=0
		_release_lane_write "$repo" "$state_json" "$expected_head" || write_rc=$?
		if [[ "$write_rc" -ne 0 ]]; then
			# A compare-and-swap write can reach GitHub before its transport reports an
			# error. Re-read the exact terminal state so a durable publication does not
			# become a false reconciliation failure.
			read_rc=0
			release_lane_read "$repo" || read_rc=$?
			if [[ "$read_rc" -eq 0 ]] && _release_lane_is_terminal_for "$source_pr" "$receipt"; then
				printf 'RELEASE_LANE_FINALIZE_RECONCILED source_pr=%s receipt=%s write_exit=%s\n' \
					"$source_pr" "$receipt" "$write_rc" >&2
				release_lane_notify "$state_json" "$(_release_lane_notice_event "$receipt")" "$receipt"
				return 0
			fi
			# Rebuild only a raced transition, never replay stale state over a new owner.
			# The next iteration rechecks both source and operation token.
			if [[ "$attempt" -eq 0 && "$write_rc" -eq 2 && "$read_rc" -eq 0 &&
				"$_AIDEVOPS_RELEASE_LANE_HEAD" != "$expected_head" ]]; then
				continue
			fi
			printf 'RELEASE_LANE_FINALIZE_FAILED source_pr=%s receipt=%s write_exit=%s\n' \
				"$source_pr" "$receipt" "$write_rc" >&2
			return "$write_rc"
		fi
		# Only the write that changed the state notifies; an idempotent retry returned above.
		release_lane_notify "$state_json" "$(_release_lane_notice_event "$receipt")" "$receipt"
		return 0
	done
	return 2
}

#aidevops:trust-boundary
_release_lane_pr_is_metadata_only_aggregate() {
	local repo="$1"
	local pr_number="$2"
	local pr_json=""
	local body=""
	local identity_count=0
	local aggregate_count=0
	local files_count=""
	command -v gh >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
	pr_json=$(gh api "repos/${repo}/pulls/${pr_number}" 2>/dev/null) || return 1
	jq -e --argjson pr "$pr_number" --arg sha_pattern "$_AIDEVOPS_RELEASE_LANE_SHA_PATTERN" '
		.state == "open" and .base.ref == "main"
		and (.number == $pr)
		and (.head.sha | test($sha_pattern))
		and (.base.sha | test($sha_pattern))
	' <<<"$pr_json" >/dev/null || return 1
	body=$(jq -er '.body // ""' <<<"$pr_json") || return 1
	identity_count=$(awk -v expected="Aidevops-Release-Aggregator-PR: ${pr_number}" \
		'$0 == expected { count++ } END { print count + 0 }' <<<"$body") || return 1
	[[ "$identity_count" -eq 1 ]] || return 1
	aggregate_count=$(awk '
		/^Aidevops-Release-Aggregates: / {
			value = substr($0, index($0, ": ") + 2)
			if (value !~ /^[0-9]+@[0-9a-f]{40}$/) exit 2
			count++
		}
		END { print count + 0 }
	' <<<"$body") || return 1
	[[ "$aggregate_count" -gt 0 ]] || return 1
	files_count=$(gh api "repos/${repo}/pulls/${pr_number}/files?per_page=1" --jq 'length' 2>/dev/null) || return 1
	[[ "$files_count" == "0" ]]
	return $?
}

release_lane_pin_snapshot() {
	local repo="$1"
	local requested_pr="$2"
	local snapshot="$3"
	local base="$4"
	local base_tag="$5"
	local base_object="$6"
	local state_json=""
	[[ "$snapshot" =~ ^[0-9a-f]{40}$ && "$base" =~ ^[0-9a-f]{40}$ && "$base_object" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ "$base_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	release_lane_read "$repo" || return 1
	#aidevops:trust-boundary
	state_json=$(jq -ce --argjson requested "$requested_pr" --arg snapshot "$snapshot" \
		--arg base "$base" --arg base_tag "$base_tag" --arg object "$base_object" \
		--arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" '
		select(.active == true and .source_pr == $requested and .phase == $reserved
			and .tag == null and .terminal_receipt == null and .operation_token == $token)
		| select(.snapshot_sha == null or (.snapshot_sha == $snapshot and .snapshot_base == $base
			and .snapshot_base_tag == $base_tag and .snapshot_base_object == $object))
		| .snapshot_sha=$snapshot | .snapshot_base=$base | .snapshot_base_tag=$base_tag
		| .snapshot_base_object=$object
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD"
	return $?
}

#aidevops:trust-boundary
release_lane_repin_recovered_snapshot() {
	local repo="$1"
	local requested_pr="$2"
	local expected_sources="$3"
	local snapshot="$4"
	local base="$5"
	local state_json=""
	local write_rc=0
	[[ "$snapshot" =~ ^[0-9a-f]{40}$ && "$base" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ -n "$expected_sources" && -n "$_AIDEVOPS_RELEASE_LANE_TOKEN" ]] || return 1
	release_lane_read "$repo" || return 1
	state_json=$(jq -ce --argjson requested "$requested_pr" --arg expected "$expected_sources" \
		--arg snapshot "$snapshot" --arg base "$base" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg object_type "$_AIDEVOPS_RELEASE_LANE_JSON_OBJECT_TYPE" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg sha_pattern '^[0-9a-f]{40}$' '
		.prepublication_recovery as $recovery
		| select(.active == true and .source_pr == $requested and .phase == $reserved
			and .tag == null and .terminal_receipt == null
			and (.operation_token as $lane_token | $lane_token == $token)
			and .expected_sources == $expected)
		| select(($recovery | type) == $object_type
			and $recovery.current_expected_sources == $expected
			and ($recovery.failed_source_merge | test($sha_pattern)))
		| select((.snapshot_sha == $recovery.failed_source_merge or .snapshot_sha == $snapshot)
			and .snapshot_base == $base
			and (.snapshot_base_tag | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))
			and (.snapshot_base_object | test($sha_pattern)))
		| .snapshot_sha=$snapshot | .snapshot_manifest_bound=true | .updated_at=$now
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD" || write_rc=$?
	if [[ "$write_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$write_rc"
		jq -e --argjson requested "$requested_pr" --arg expected "$expected_sources" \
			--arg snapshot "$snapshot" --arg base "$base" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
			--arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" '
			.active == true and .source_pr == $requested and .phase == $reserved
			and .tag == null and .terminal_receipt == null
			and (.operation_token as $lane_token | $lane_token == $token)
			and .expected_sources == $expected and .snapshot_sha == $snapshot
			and .snapshot_base == $base and .snapshot_manifest_bound == true
			and .prepublication_recovery.current_expected_sources == $expected
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$write_rc"
	fi
	return 0
}

release_lane_bind_snapshot() {
	local repo="$1"
	local requested_pr="$2"
	local snapshot_json="$3"
	local state_json=""
	release_lane_read "$repo" || return 1
	#aidevops:trust-boundary
	state_json=$(jq -ce --argjson requested "$requested_pr" --argjson snapshot "$snapshot_json" \
		--arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" --arg sha_pattern '^[0-9a-f]{40}$' \
		--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" '
		select(.active == true and .source_pr == $requested and .phase == $reserved
			and .tag == null and .terminal_receipt == null and .operation_token == $token)
		| ($snapshot.expected_sources | sort_by(.pr) | map("\(.pr)@\(.merge)") | join(",")) as $sources
		| select($snapshot.mode == "snapshot"
			and ($snapshot.source_merge | test($sha_pattern))
			and ($snapshot.snapshot_base | test($sha_pattern))
			and any($snapshot.expected_sources[]; .pr == $requested))
		| select(.snapshot_sha == null or
			(.snapshot_sha == $snapshot.source_merge and .snapshot_base == $snapshot.snapshot_base
			and (.snapshot_manifest_bound != true or .expected_sources == $sources)))
		| .snapshot_sha=$snapshot.source_merge | .snapshot_base=$snapshot.snapshot_base
		| .expected_sources=$sources | .snapshot_manifest_bound=true
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$_AIDEVOPS_RELEASE_LANE_HEAD"
	return $?
}

release_lane_merge_guard() {
	# Compatibility entry point: review, trust and exact-head CI gates remain
	# the merge callers' responsibility. Release ownership grants no PR approval
	# and an unavailable publication lane must not freeze unrelated development.
	[[ "${2:-}" =~ ^[0-9]+$ ]] || return 1
	return 0
}

_release_lane_allows_pulse_runtime_recovery() {
	[[ "${AIDEVOPS_PULSE_RUNTIME_RECOVERY_ACTIVE:-0}" == "1" ]] || return 1
	[[ -z "${AIDEVOPS_RELEASE_LANE_SOURCE_PR:-}" && -z "${AIDEVOPS_RELEASE_LANE_TAG:-}" ]] || return 1
	jq -e --arg exact_phase "$_AIDEVOPS_RELEASE_LANE_PHASE_EXACT_TAG_DEPLOYMENT" \
		--arg object_type "$_AIDEVOPS_RELEASE_LANE_JSON_OBJECT_TYPE" --arg string_type "$_AIDEVOPS_RELEASE_LANE_JSON_STRING_TYPE" \
		--arg sha_pattern "$_AIDEVOPS_RELEASE_LANE_SHA_PATTERN" \
		--arg timestamp_pattern '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' '
		.phase == $exact_phase
		and (.stale_runtime_recovery | type) == $object_type
		and .stale_runtime_recovery.type == "stale-runtime/v1"
		and .stale_runtime_recovery.failed_phase == $exact_phase
		and (.stale_runtime_recovery.attempt_head | type) == $string_type
		and (.stale_runtime_recovery.attempt_head | test($sha_pattern))
		and (.stale_runtime_recovery.deferred_at | type) == $string_type
		and (.stale_runtime_recovery.deferred_at | test($timestamp_pattern))
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null
	return $?
}

# Return 0 when the generic setup source checkout already contains the lane's
# published release commit. Deploying such a tree is what the exact-tag gate
# accepts as a release descendant, so blocking it only strands every git
# install (auto-update included) behind one publisher's deployment (GH#32512).
_release_lane_source_contains_tag() {
	local source_root="$1"
	local tag_name="$2"
	local tag_commit=""
	local local_tag=""
	local remote_tags=""
	local remote_tag=""
	local remote_ref=""
	[[ -n "$source_root" && -n "$tag_name" ]] || return 1
	[[ "$tag_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	git -C "$source_root" rev-parse --git-dir >/dev/null 2>&1 || return 1
	# #aidevops:trust-boundary — the tag name comes from the remote-verified lane;
	# Compare the tag object itself (including annotated tags), not just its
	# peeled commit. A matching local tag needs no canonical ref mutation.
	remote_tags=$(git -C "$source_root" ls-remote --exit-code origin "refs/tags/${tag_name}" 2>/dev/null) || return 1
	IFS=$'\t' read -r remote_tag remote_ref <<<"$remote_tags"
	[[ "$remote_tag" =~ ^[0-9a-f]{40}$ && "$remote_ref" == "refs/tags/${tag_name}" ]] || return 1
	local_tag=$(git -C "$source_root" rev-parse --verify --quiet "refs/tags/${tag_name}" 2>/dev/null) || local_tag=""
	if [[ "$local_tag" != "$remote_tag" ]]; then
		git -C "$source_root" fetch --quiet --no-tags origin \
			"+refs/tags/${tag_name}:refs/tags/${tag_name}" >/dev/null 2>&1 || return 1
		local_tag=$(git -C "$source_root" rev-parse --verify --quiet "refs/tags/${tag_name}" 2>/dev/null) || return 1
		[[ "$local_tag" == "$remote_tag" ]] || return 1
	fi
	tag_commit=$(git -C "$source_root" rev-parse --verify --quiet "refs/tags/${tag_name}^{commit}" 2>/dev/null) || return 1
	[[ "$tag_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
	git -C "$source_root" merge-base --is-ancestor "$tag_commit" HEAD 2>/dev/null
	return $?
}

release_lane_setup_guard() {
	local repo="$1"
	local source_root="${2:-}"
	local source_pr="${AIDEVOPS_RELEASE_LANE_SOURCE_PR:-}"
	local tag_name="${AIDEVOPS_RELEASE_LANE_TAG:-}"
	local active_pr="" active_tag="" phase=""
	local read_rc=0
	local remote_verified=1
	release_lane_read "$repo" || read_rc=$?
	case "$read_rc" in
	2) return 0 ;;
	0) ;;
	*)
		remote_verified=0
		if ! _release_lane_cache_read "$repo"; then
			if [[ -n "$source_pr" || -n "$tag_name" ]]; then
				printf 'Cannot verify repository release lane; exact-tag setup deployment is blocked\n' >&2
				return 75
			fi
			printf 'Cannot verify repository release lane; continuing generic setup without a locally verified active deployment\n' >&2
			return 0
		fi
		;;
	esac
	if [[ "$remote_verified" -eq 0 && (-n "$source_pr" || -n "$tag_name") ]]; then
		printf 'Cannot verify repository release lane; exact-tag setup deployment is blocked\n' >&2
		return 75
	fi
	[[ "$(jq -r '.active' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" == "$_AIDEVOPS_RELEASE_LANE_TRUE" ]] || return 0
	phase=$(jq -r '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	[[ "$phase" == "exact-tag-deployment" ]] || return 0
	active_pr=$(jq -r '.source_pr' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	active_tag=$(jq -r '.tag // ""' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	if [[ "$remote_verified" -eq 1 ]] && _release_lane_allows_pulse_runtime_recovery; then
		return 0
	fi
	if [[ "$source_pr" == "$active_pr" && -n "$tag_name" && "$tag_name" == "$active_tag" ]]; then
		return 0
	fi
	if [[ "$remote_verified" -eq 1 && -z "$source_pr" && -z "$tag_name" ]] &&
		_release_lane_source_contains_tag "$source_root" "$active_tag"; then
		printf 'Active exact-tag release %s is contained in this setup source; continuing generic setup\n' \
			"$active_tag" >&2
		return 0
	fi
	printf 'Active exact-tag release deployment blocks generic setup: source_pr=%s tag=%s\n' \
		"$active_pr" "${active_tag:-pending}" >&2
	return 75
}
