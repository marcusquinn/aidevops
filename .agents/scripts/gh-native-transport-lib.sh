#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gh shim native transport library
# =============================================================================
# Native gh resolution, endpoint classification, and instrumented transport.
# Usage: source "${_SHIM_DIR}/gh-native-transport-lib.sh"

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_GH_NATIVE_TRANSPORT_LIB_LOADED:-}" ]] && return 0
_GH_NATIVE_TRANSPORT_LIB_LOADED=1
if ! declare -F _shim_timing >/dev/null 2>&1; then
	_shim_timing() { return 0; }
fi

if [[ -z "${_SHIM_DIR:-}" ]]; then
	_gh_native_transport_path="${BASH_SOURCE[0]%/*}"
	[[ "$_gh_native_transport_path" == "${BASH_SOURCE[0]}" ]] && _gh_native_transport_path="."
	_SHIM_DIR="$(cd "$_gh_native_transport_path" && pwd)"
	unset _gh_native_transport_path
fi

# gh >= 2.105 enters agent mode when any of these variables is non-empty
# (cli/cli internal/agents/detect.go at v2.105.0): it appends `gh event listen`
# hints to stderr and prints full help on flag errors. aidevops parses gh output,
# so native gh children must not inherit them (GH#38966). Of the value-only
# signals, TERM_PROGRAM is hidden only when it is `kiro` (other terminals keep
# it); a /.pi/agent PATH segment is out of scope because rewriting PATH would
# change command resolution for every child, and Pi is not an aidevops runtime.
_SHIM_AGENT_DETECTION_VARS=(AI_AGENT AGENT CODEX_SANDBOX CODEX_CI CODEX_THREAD_ID
	GEMINI_CLI COPILOT_CLI OPENCODE ANTIGRAVITY_AGENT AUGMENT_AGENT REPL_ID
	CLAUDE_CODE_IS_COWORK CLAUDECODE CLAUDE_CODE CURSOR_TRACE_ID CURSOR_AGENT
	CURSOR_EXTENSION_HOST_ROLE GOOSE_PROVIDER)
_SHIM_HIDDEN_AGENT_VARS=()

# Drop the export attribute, not the value: in-process shim code still reads
# them, but no child inherits them. Called once, before any native gh child, so
# every current and future native call site is covered without per-site edits.
_shim_hide_agent_env() {
	local var_name=""
	for var_name in "${_SHIM_AGENT_DETECTION_VARS[@]}"; do
		[[ -n "${!var_name+x}" ]] || continue
		export -n "${var_name?}"
		_SHIM_HIDDEN_AGENT_VARS+=("$var_name")
	done
	if [[ "${TERM_PROGRAM:-}" == "kiro" ]]; then
		export -n TERM_PROGRAM
		_SHIM_HIDDEN_AGENT_VARS+=(TERM_PROGRAM)
	fi
	return 0
}

# Run a child that detects the runtime (gh-signature-helper.sh) with the hidden
# variables re-exported for that child only.
_shim_with_agent_env() {
	(
		local var_name=""
		for var_name in ${_SHIM_HIDDEN_AGENT_VARS[@]+"${_SHIM_HIDDEN_AGENT_VARS[@]}"}; do
			export "${var_name?}"
		done
		"$@"
	)
	return $?
}

_shim_is_aidevops_gh() {
	local candidate_real="$1"
	case "$candidate_real" in
	*/.aidevops/agents/scripts/gh | \
		*/.aidevops/bin/gh | \
		*/.aidevops/runtime-bundles/*/agents/scripts/gh | \
		*/runtime-bundles/*/agents/scripts/gh | \
		*/aidevops/.agents/scripts/gh | \
		*/.agents/scripts/gh | \
		*/.agents/scripts/safe-bin/gh | \
		*/agents/scripts/gh-shim/gh | \
		*/agents/scripts/gh) return 0 ;;
	esac
	return 1
}

# POSIX dirname/basename via parameter expansion: _find_real_gh resolves every
# PATH candidate on each shim call, and two execs per hop were measurable
# overhead (GH#39187). Trailing slashes are ignored as dirname(1) does.
_shim_path_strip_trailing_slashes_into() {
	local _sps_var="$1"
	local _sps_path="$2"
	while [[ "$_sps_path" == */ && "$_sps_path" != / ]]; do
		_sps_path="${_sps_path%/}"
	done
	printf -v "$_sps_var" '%s' "$_sps_path"
	return 0
}

_shim_path_dirname_into() {
	local _spd_var="$1"
	local _spd_input="$2"
	local _spd_path=""
	_shim_path_strip_trailing_slashes_into _spd_path "$_spd_input"
	if [[ "$_spd_path" != */* ]]; then
		_spd_path="."
	elif [[ "$_spd_path" != / ]]; then
		_spd_path="${_spd_path%/*}"
		_shim_path_strip_trailing_slashes_into _spd_path "$_spd_path"
		[[ -n "$_spd_path" ]] || _spd_path="/"
	fi
	printf -v "$_spd_var" '%s' "$_spd_path"
	return 0
}

_shim_path_basename_into() {
	local _spb_var="$1"
	local _spb_input="$2"
	local _spb_path=""
	_shim_path_strip_trailing_slashes_into _spb_path "$_spb_input"
	[[ "$_spb_path" == / ]] || _spb_path="${_spb_path##*/}"
	printf -v "$_spb_var" '%s' "$_spb_path"
	return 0
}

_shim_canonical_path() {
	local candidate="$1"
	local candidate_dir=""
	local candidate_name=""
	local link_dir=""
	local parent_dir=""
	while [[ -L "$candidate" ]]; do
		_shim_path_dirname_into parent_dir "$candidate"
		link_dir=$(cd "$parent_dir" 2>/dev/null && pwd -P) || return 1
		candidate=$(readlink "$candidate") || return 1
		[[ "$candidate" == /* ]] || candidate="${link_dir}/${candidate}"
	done
	_shim_path_dirname_into parent_dir "$candidate"
	candidate_dir=$(cd "$parent_dir" 2>/dev/null && pwd -P) || return 1
	_shim_path_basename_into candidate_name "$candidate"
	printf '%s/%s\n' "$candidate_dir" "$candidate_name"
	return 0
}

# Resolve a trusted native gh executable. Merely excluding this shim's own
# directory is insufficient: hot deployment can leave several aidevops shim
# generations on PATH, each of which would otherwise select the next one.
_find_real_gh() {
	local path_dir=""
	local candidate=""
	local candidate_real=""
	local IFS=:
	for path_dir in $PATH; do
		[[ -n "$path_dir" ]] || path_dir="."
		candidate="${path_dir}/gh"
		[[ -x "$candidate" ]] || continue
		candidate_real=$(_shim_canonical_path "$candidate" 2>/dev/null || true)
		[[ -n "$candidate_real" ]] || continue
		[[ "$candidate_real" -ef "$_SHIM_SOURCE" ]] && continue
		_shim_is_aidevops_gh "$candidate_real" && continue
		printf '%s\n' "$candidate_real"
		return 0
	done
	for candidate in /opt/homebrew/bin/gh /usr/local/bin/gh /usr/bin/gh; do
		[[ -x "$candidate" ]] || continue
		candidate_real=$(_shim_canonical_path "$candidate" 2>/dev/null || true)
		[[ -n "$candidate_real" ]] || continue
		_shim_is_aidevops_gh "$candidate_real" && continue
		printf '%s\n' "$candidate_real"
		return 0
	done
	return 1
}

# Explain a missing native GitHub CLI (GH#34415). The shim is on PATH, so
# `command -v gh` succeeds; tell the user the CLI itself must be installed.
_shim_report_missing_native_gh() {
	local reason="$1"
	printf '[aidevops] gh shim: %s\n' "$reason" >&2
	printf '[aidevops] GitHub CLI (gh) is not installed. Install it (macOS: brew install gh; Linux: the official GitHub CLI package repository at https://cli.github.com/), then run: gh auth login\n' >&2
	return 0
}

# _shim_classify_endpoint <sub1> [<sub2>]
# Classify a gh invocation for instrumentation. Returns one of:
#   graphql | rest | search-rest | other
_shim_classify_endpoint() {
	local sub1="${1:-}" sub2="${2:-}"
	case "$sub1" in
	search)
		printf 'search-rest'
		return 0
		;;
	api)
		if [[ "$sub2" == "graphql" || "$sub2" == graphql/* ]]; then
			printf 'graphql'
		else
			printf 'rest'
		fi
		return 0
		;;
	run | workflow | cache | secret | variable | attestation)
		printf 'rest'
		return 0
		;;
	release | label | ruleset)
		if [[ "$sub2" == "list" ]]; then
			printf 'graphql'
		else
			printf 'rest'
		fi
		return 0
		;;
	*)
		printf 'graphql'
		return 0
		;;
	esac
}

_shim_caller_label() {
	local sub1="${1:-}" sub2="${2:-}"
	case "${sub1}:${sub2}" in
	issue:list) printf 'gh_issue_list' ;;
	issue:view) printf 'gh_issue_view' ;;
	pr:list) printf 'gh_pr_list' ;;
	pr:view) printf 'gh_pr_view' ;;
	api:graphql | api:graphql/*) printf 'gh_api_graphql' ;;
	api:*) printf 'gh_api_rest' ;;
	search:issues) printf 'gh_search_issues' ;;
	search:prs) printf 'gh_search_prs' ;;
	search:*) printf 'gh_search' ;;
	*) printf 'gh_%s%s' "${sub1:-unknown}" "${sub2:+_${sub2}}" ;;
	esac
	return 0
}

# Assign a validated framework script label without a capture fork (GH#39187).
# The target variable is untouched when the candidate is not a framework script.
_shim_framework_caller_label_into() {
	local _sfc_var="$1"
	local _sfc_candidate="${2:-}"
	_sfc_candidate="${_sfc_candidate##*/}"
	[[ -n "${_SHIM_DIR:-}" ]] || return 1
	[[ "$_sfc_candidate" =~ ^[A-Za-z0-9_.+-]+$ ]] || return 1
	[[ -f "${_SHIM_DIR}/${_sfc_candidate}" ]] || return 1
	printf -v "$_sfc_var" '%s' "$_sfc_candidate"
	return 0
}

_shim_framework_caller_label() {
	local candidate="${1:-}"
	local label=""
	_shim_framework_caller_label_into label "$candidate" || return 1
	printf '%s' "$label"
	return 0
}

# Resolve a framework script from one process command line: either the command
# itself or the first script operand of a shell/env launcher.
_shim_command_framework_caller() {
	local word=""
	local caller=""
	local -a words=("$@")
	[[ ${#words[@]} -gt 0 ]] || return 1
	if _shim_framework_caller_label_into caller "${words[0]}"; then
		printf '%s' "$caller"
		return 0
	fi
	case "${words[0]##*/}" in
	env | bash | dash | ksh | sh | zsh) ;;
	*) return 1 ;;
	esac
	for word in "${words[@]:1}"; do
		case "$word" in
		-* | *=*) continue ;;
		esac
		case "${word##*/}" in
		env | bash | dash | ksh | sh | zsh) continue ;;
		esac
		if _shim_framework_caller_label_into caller "$word"; then
			printf '%s' "$caller"
			return 0
		fi
	done
	return 1
}

# GH#33068: process wrappers whose argv names only the wrapped command. Framework
# scripts commonly run `timeout 30 gh api ...`; without walking past the wrapper
# ~44% of REST-core attempts were logged under the generic gh_api_rest label.
_shim_is_transparent_process_wrapper() {
	case "${1##*/}" in
	timeout | gtimeout | nice | nohup | stdbuf | caffeinate) return 0 ;;
	esac
	return 1
}

# Pulse repository auth re-enters this shim through
# `exec python3 github_auth_runtime.py exec-gh <shim> ...`, so the child shim's
# parent is the resolver (macOS framework builds show `Python`), not the
# framework script that called gh. Without walking past exactly this hop, ~82%
# of REST-core attempts were logged under the generic gh_api_rest label.
_shim_is_auth_runtime_hop() {
	local -a words=("$@")
	local index=1
	local resolver=""
	local resolver_dir="" shim_dir=""
	case "${words[0]##*/}" in
	python | python3 | python3.* | Python) ;;
	*) return 1 ;;
	esac
	while [[ "$index" -lt ${#words[@]} && "${words[index]}" == -* ]]; do
		index=$((index + 1))
	done
	resolver="${words[index]:-}"
	if [[ "$resolver" != */github_auth_runtime.py && "$resolver" != github_auth_runtime.py ]]; then
		# ps flattens argv, so read splits resolver paths containing spaces.
		# Reassemble only the known resolver path, not arbitrary Python args.
		while [[ "$resolver" != */github_auth_runtime.py ]]; do
			index=$((index + 1))
			[[ "$index" -lt ${#words[@]} ]] || return 1
			resolver+=" ${words[index]}"
		done
		# The resolver launches the child through a resolved shim path. Compare
		# physical directories so a spaced directory symlink is the same hop.
		resolver_dir=$(cd -- "${resolver%/*}" 2>/dev/null && pwd -P) || return 1
		shim_dir=$(cd -- "$_SHIM_DIR" 2>/dev/null && pwd -P) || return 1
		[[ "$resolver_dir" == "$shim_dir" ]] || return 1
	fi
	[[ "${words[index + 1]:-}" == exec-gh ]] || return 1
	return 0
}

_shim_parent_framework_caller() {
	local pid="$PPID"
	local depth=0
	local line=""
	local next_pid=""
	local parent_command=""
	local word=""
	local -a parent_words=()
	# Bounded walk: the direct parent plus at most two wrapper or auth-hop levels.
	while [[ "$depth" -lt 3 ]]; do
		[[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 ]] || return 1
		if [[ "$OSTYPE" == linux* ]]; then
			IFS= read -r line <"/proc/$pid/stat" || return 1
			# comm can contain spaces and parentheses; fields start after its last ')'.
			line="${line##*) }"
			read -r _ next_pid _ <<<"$line"
			parent_command=""
			while IFS= read -r -d '' word; do
				parent_command+="${parent_command:+ }${word}"
			done <"/proc/$pid/cmdline" || return 1
		else
			line=$(command ps -p "$pid" -o ppid=,command= 2>/dev/null) || return 1
			read -r next_pid parent_command <<<"$line"
		fi
		[[ -n "$parent_command" ]] || return 1
		read -r -a parent_words <<<"$parent_command"
		[[ ${#parent_words[@]} -gt 0 ]] || return 1
		if _shim_is_transparent_process_wrapper "${parent_words[0]}" ||
			_shim_is_auth_runtime_hop "${parent_words[@]}"; then
			pid="$next_pid"
			depth=$((depth + 1))
			continue
		fi
		_shim_command_framework_caller "${parent_words[@]}"
		return $?
	done
	return 1
}

# GH#33068: bounded session-role label for model-driven or ad-hoc calls whose
# parent is a runtime shell, not a framework script. Values come only from this
# allowlist, never verbatim from the environment, so telemetry cannot be injected.
_shim_session_caller_label() {
	case "${AIDEVOPS_SESSION_ORIGIN:-}" in
	worker | interactive | pulse | routine | conversation)
		printf 'session-%s' "$AIDEVOPS_SESSION_ORIGIN"
		return 0
		;;
	esac
	return 1
}

_shim_transport_caller_label() {
	local sub1="${1:-}"
	local sub2="${2:-}"
	local caller=""
	if _shim_framework_caller_label_into caller "${AIDEVOPS_GH_CALLER:-}"; then
		printf '%s' "$caller"
		return 0
	fi
	if caller=$(_shim_parent_framework_caller); then
		printf '%s' "$caller"
		return 0
	fi
	if caller=$(_shim_session_caller_label); then
		printf '%s' "$caller"
		return 0
	fi
	_shim_caller_label "$sub1" "$sub2"
	return 0
}

# Return a reviewed, bounded gh JSON field list or fail closed. Future gh fields
# remain classified as dynamic until added here so arbitrary pre-validation
# argument values can never influence telemetry digests.
_shim_read_json_fields() {
	local sub1="$1"
	local sub2="$2"
	local fields="$3"
	local field=""
	local -a field_list=()
	[[ -n "$fields" && ${#fields} -le 1024 ]] || return 1
	[[ "$fields" != ,* && "$fields" != *, && "$fields" != *,,* ]] || return 1
	IFS=',' read -r -a field_list <<<"$fields"
	[[ ${#field_list[@]} -gt 0 ]] || return 1
	for field in "${field_list[@]}"; do
		case "${sub1}:${sub2}:${field}" in
		issue:list:assignees | issue:list:author | issue:list:blockedBy | issue:list:blocking | \
			issue:list:body | issue:list:closed | issue:list:closedAt | issue:list:closedByPullRequestsReferences | \
			issue:list:comments | issue:list:createdAt | issue:list:id | issue:list:isPinned | issue:list:issueType | \
			issue:list:labels | issue:list:milestone | issue:list:number | issue:list:parent | issue:list:projectCards | \
			issue:list:projectItems | issue:list:reactionGroups | issue:list:state | issue:list:stateReason | \
			issue:list:subIssues | issue:list:subIssuesSummary | issue:list:title | issue:list:updatedAt | issue:list:url | \
			issue:view:assignees | issue:view:author | issue:view:blockedBy | issue:view:blocking | \
			issue:view:body | issue:view:closed | issue:view:closedAt | issue:view:closedByPullRequestsReferences | \
			issue:view:comments | issue:view:createdAt | issue:view:id | issue:view:isPinned | issue:view:issueType | \
			issue:view:labels | issue:view:milestone | issue:view:number | issue:view:parent | issue:view:projectCards | \
			issue:view:projectItems | issue:view:reactionGroups | issue:view:state | issue:view:stateReason | \
			issue:view:subIssues | issue:view:subIssuesSummary | issue:view:title | issue:view:updatedAt | issue:view:url | \
			pr:list:additions | pr:list:assignees | pr:list:author | pr:list:autoMergeRequest | pr:list:baseRefName | \
			pr:list:baseRefOid | pr:list:body | pr:list:changedFiles | pr:list:closed | pr:list:closedAt | \
			pr:list:closingIssuesReferences | pr:list:comments | pr:list:commits | pr:list:createdAt | pr:list:deletions | \
			pr:list:files | pr:list:fullDatabaseId | pr:list:headRefName | pr:list:headRefOid | pr:list:headRepository | \
			pr:list:headRepositoryOwner | pr:list:id | pr:list:isCrossRepository | pr:list:isDraft | pr:list:labels | \
			pr:list:latestReviews | pr:list:maintainerCanModify | pr:list:mergeCommit | pr:list:mergeStateStatus | \
			pr:list:mergeable | pr:list:mergedAt | pr:list:mergedBy | pr:list:milestone | pr:list:number | \
			pr:list:potentialMergeCommit | pr:list:projectCards | pr:list:projectItems | pr:list:reactionGroups | \
			pr:list:reviewDecision | pr:list:reviewRequests | pr:list:reviews | pr:list:state | \
			pr:list:statusCheckRollup | pr:list:title | pr:list:updatedAt | pr:list:url | \
			pr:view:additions | pr:view:assignees | pr:view:author | pr:view:autoMergeRequest | pr:view:baseRefName | \
			pr:view:baseRefOid | pr:view:body | pr:view:changedFiles | pr:view:closed | pr:view:closedAt | \
			pr:view:closingIssuesReferences | pr:view:comments | pr:view:commits | pr:view:createdAt | pr:view:deletions | \
			pr:view:files | pr:view:fullDatabaseId | pr:view:headRefName | pr:view:headRefOid | pr:view:headRepository | \
			pr:view:headRepositoryOwner | pr:view:id | pr:view:isCrossRepository | pr:view:isDraft | pr:view:labels | \
			pr:view:latestReviews | pr:view:maintainerCanModify | pr:view:mergeCommit | pr:view:mergeStateStatus | \
			pr:view:mergeable | pr:view:mergedAt | pr:view:mergedBy | pr:view:milestone | pr:view:number | \
			pr:view:potentialMergeCommit | pr:view:projectCards | pr:view:projectItems | pr:view:reactionGroups | \
			pr:view:reviewDecision | pr:view:reviewRequests | pr:view:reviews | pr:view:state | \
			pr:view:statusCheckRollup | pr:view:title | pr:view:updatedAt | pr:view:url) ;;
		*) return 1 ;;
		esac
	done
	printf '%s' "$fields"
	return 0
}

# Return a stable, privacy-safe digest for one native issue/pr read shape.
# Repository names, references, jq/template expressions, and other argument
# values never enter the digest input. JSON field names are retained because
# they define the transport contract and are bounded gh identifiers.
_shim_read_shape_digest() {
	local sub1="${1:-}"
	local sub2="${2:-}"
	shift 2 2>/dev/null || true
	local json_fields="none"
	local has_jq=0
	local has_template=0
	local has_comments=0
	local has_web=0
	local unknown_flags=0
	local positional_count=0
	local expect_value=""
	local arg=""
	local shape=""
	local digest=""

	while [[ $# -gt 0 ]]; do
		arg="$1"
		shift
		if [[ -n "$expect_value" ]]; then
			case "$expect_value" in
			json)
				json_fields=$(_shim_read_json_fields "$sub1" "$sub2" "$arg" 2>/dev/null) || json_fields="dynamic"
				;;
			jq) has_jq=1 ;;
			template) has_template=1 ;;
			esac
			expect_value=""
			continue
		fi
		case "$arg" in
		--repo | -R) expect_value="private" ;;
		--repo=* | -R?*) ;;
		--json) expect_value="json" ;;
		--json=*)
			json_fields=$(_shim_read_json_fields "$sub1" "$sub2" "${arg#--json=}" 2>/dev/null) || json_fields="dynamic"
			;;
		--jq | -q) expect_value="jq" ;;
		--jq=* | -q=*) has_jq=1 ;;
		--template | -t) expect_value="template" ;;
		--template=* | -t=*) has_template=1 ;;
		--comments | -c) has_comments=1 ;;
		--web | -w) has_web=1 ;;
		-*) unknown_flags=$((unknown_flags + 1)) ;;
		*) positional_count=$((positional_count + 1)) ;;
		esac
	done
	shape="${sub1}:${sub2}:json=${json_fields}:jq=${has_jq}:template=${has_template}:comments=${has_comments}:web=${has_web}:unknown_flags=${unknown_flags}:positionals=${positional_count}"
	if command -v shasum >/dev/null 2>&1; then
		digest=$(printf '%s' "$shape" | shasum -a 256 2>/dev/null) || return 1
		digest="${digest%% *}"
	elif command -v sha256sum >/dev/null 2>&1; then
		digest=$(printf '%s' "$shape" | sha256sum 2>/dev/null) || return 1
		digest="${digest%% *}"
	elif command -v openssl >/dev/null 2>&1; then
		digest=$(printf '%s' "$shape" | openssl dgst -sha256 2>/dev/null) || return 1
		digest="${digest##* }"
	else
		return 1
	fi
	[[ "$digest" =~ ^[A-Fa-f0-9]{64}$ ]] || return 1
	printf 'shape-%s' "${digest:0:12}"
	return 0
}

_shim_transport_page() {
	local arg=""
	local page=1
	if [[ "${AIDEVOPS_GH_PAGE_NUMBER:-}" =~ ^[0-9]+$ && "${AIDEVOPS_GH_PAGE_NUMBER}" -gt 0 ]]; then
		printf '%s' "$AIDEVOPS_GH_PAGE_NUMBER"
		return 0
	fi
	for arg in "$@"; do
		if [[ "$arg" == "--paginate" ]]; then
			printf '0'
			return 0
		fi
		if [[ "$arg" =~ (^|[?\&])page=([0-9]+)($|\&) ]]; then
			page="${BASH_REMATCH[2]}"
		fi
	done
	printf '%s' "$page"
	return 0
}

_shim_graphql_query_requests_rate_limit_cost() {
	local -a arguments=("$@")
	local command_name="${arguments[0]:-}"
	local subcommand="${arguments[1]:-}"
	local arg=""
	local query=""
	local cost_pattern='rateLimit[[:space:]]*(\([^)]*\)[[:space:]]*)?\{[^}]*cost([[:space:]}(]|$)'
	[[ "$command_name" == "api" && "$subcommand" == "graphql" ]] || return 1
	for arg in "${arguments[@]:2}"; do
		case "$arg" in
		--include | --paginate | --silent | --slurp | -i | -q | --jq | -t | --template) return 1 ;;
		--jq=* | --template=* | -q?* | -t?*) return 1 ;;
		query=*) query="${arg#query=}" ;;
		-fquery=* | -Fquery=* | --field=query=* | --raw-field=query=*) query="${arg#*=}" ;;
		esac
	done
	[[ -n "$query" && "$query" =~ $cost_pattern ]] || return 1
	return 0
}

_shim_run_response_metered_graphql() {
	local response_rc=0
	(
		local executable="$1"; shift
		local path="$1"; shift
		local caller="$1"; shift
		local retry="$1"; shift
		local temp_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
		local output_file="" start_ms="" end_ms="" elapsed_ms="" quota_cost=""
		local quota_state_file="" quota_lock_dir=""
		local rc=0 replay_rc=0 outcome="success"

		[[ "${AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE:-0}" == "1" && "$path" == "graphql" ]] || return 125
		_shim_graphql_query_requests_rate_limit_cost "$@" || return 125
		declare -F gh_record_attempt >/dev/null 2>&1 || return 125
		declare -F _ghqa_prepare_private_dir >/dev/null 2>&1 || return 125
		declare -F _ghqa_response_meter_lock_acquire >/dev/null 2>&1 || return 125
		declare -F _ghqa_response_meter_lock_invalidate_release >/dev/null 2>&1 || return 125
		command -v jq >/dev/null 2>&1 || return 125
		_ghqa_response_meter_lock_acquire "$executable" "$@" || return 125
		quota_state_file="$_GHQA_RESPONSE_METER_STATE_FILE"
		quota_lock_dir="$_GHQA_RESPONSE_METER_LOCK_DIR"
		trap '_ghqa_response_meter_lock_invalidate_release "$quota_state_file" "$quota_lock_dir"; [[ -z "$output_file" ]] || rm -f -- "$output_file" 2>/dev/null || true' EXIT
		_ghqa_prepare_private_dir "$temp_dir" || return 125
		output_file=$(mktemp "${temp_dir}/gh-graphql-cost-response.XXXXXX" 2>/dev/null) || return 125
		trap 'exit 129' HUP
		trap 'exit 130' INT
		trap 'exit 143' TERM
		chmod 0600 "$output_file" 2>/dev/null || return 125

		start_ms=$(_gh_now_ms 2>/dev/null || true)
		if "$executable" "$@" >"$output_file"; then
			rc=0
		else
			rc=$?
			outcome="error"
		fi
		end_ms=$(_gh_now_ms 2>/dev/null || true)
		elapsed_ms=$(_ghqa_elapsed_ms "$start_ms" "$end_ms" 2>/dev/null || true)
		quota_cost=$(jq -r 'try (.data.rateLimit.cost // empty) catch empty' "$output_file" 2>/dev/null) || quota_cost=""
		[[ "$quota_cost" =~ ^[0-9]+$ ]] || quota_cost=""

		command cat "$output_file" || replay_rc=$?
		gh_record_attempt graphql "$caller" "$AIDEVOPS_GH_LOGICAL_ID" "" 1 "$retry" "$outcome" \
			"" "$elapsed_ms" "$quota_cost" "${AIDEVOPS_GH_AUTH_MODE:-}" graphql \
			"${AIDEVOPS_GH_ROUTE_DECISION:-graphql-response-metered}" "" 2>/dev/null || true
		[[ "$rc" -ne 0 ]] && return "$rc"
		[[ "$replay_rc" -ne 0 ]] && return "$replay_rc"
		return 0
	) || response_rc=$?
	return "$response_rc"
}

_shim_run_single_transport() {
	local executable="$1"; shift
	local path="$1"; shift
	local caller="$1"; shift
	local retry="$1"; shift
	if declare -F _ghqa_command_is_local_only >/dev/null 2>&1 && _ghqa_command_is_local_only "$executable" "$@"; then
		"$executable" "$@"
		return $?
	fi
	if declare -F _gh_transport_preflight >/dev/null 2>&1; then
		_gh_transport_preflight "$@" || return $?
	fi
	_shim_timing transport_preflight
	if declare -F _gh_transport_run_rest >/dev/null 2>&1; then
		local governed_rc=0
		_gh_transport_run_rest "$executable" "$path" "$caller" "$retry" "$@" || governed_rc=$?
		[[ "${_GHGT_HANDLED:-0}" -eq 0 && "$governed_rc" -eq 125 ]] || return "$governed_rc"
	fi
	local page=1
	local decision="${AIDEVOPS_GH_ROUTE_DECISION:-}"
	local exact_success_cost=""
	page=$(_shim_transport_page "$@")
	if [[ "$page" == "0" ]]; then
		decision="native-pagination-opaque"
	fi
	local response_metered_rc=0
	_shim_run_response_metered_graphql "$executable" "$path" "$caller" "$retry" "$@" || response_metered_rc=$?
	if [[ "$response_metered_rc" -ne 125 ]]; then
		return "$response_metered_rc"
	fi
	exact_success_cost=$(_ghqa_exact_success_cost "$path" "$@" 2>/dev/null || true)
	AIDEVOPS_GH_ROUTE_DECISION="$decision" \
		AIDEVOPS_GH_QUOTA_COST_ON_SUCCESS="$exact_success_cost" gh_run_transport_attempt \
		"$path" "$caller" "$AIDEVOPS_GH_LOGICAL_ID" "$page" "$retry" -- "$executable" "$@"
	return $?
}

# GH#42257 (Wave 19): Non-paginated single-GET local --jq offload so callers
# querying the same REST resource with different pure --jq filters share one
# raw-JSON ETag cache entry in gh_conditional_cache.py.
_SHIM_SINGLE_JQ_ENABLED=0
_SHIM_SINGLE_JQ_FILTER=""
_SHIM_SINGLE_JQ_WIRE_ARGS=()

_shim_single_jq_header_is_validator() {
	local header_value="$1"
	local header_name=""
	header_name=$(printf '%s' "${header_value%%:*}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
	case "$header_name" in
	if-none-match | if-modified-since | if-match | if-unmodified-since | if-range | cache-control)
		return 0
		;;
	esac
	return 1
}

_shim_single_jq_filter_is_impure() {
	local filter="$1"
	local impure_re='(^|[^[:alnum:]_])(now|env|inputs?|debug|stderr|input_)([^[:alnum:]_]|$)|[$]ENV|[$]__loc__'
	[[ "$filter" =~ $impure_re ]]
}

# gh's built-in gojq decodes the contents API's 60-column wrapped base64, but
# system jq 1.7+/1.8 @base64d rejects embedded newlines (GH#39029). Filters that
# decode base64 keep native gh --jq semantics instead of local offload.
_shim_single_jq_filter_diverges() {
	local filter="$1"
	[[ "$filter" == *"@base64d"* ]]
}

_shim_single_jq_validate_target() {
	local method="$1"
	local endpoint="$2"
	local filter="$3"
	local normalized_endpoint=""

	case "$(printf '%s' "$method" | tr '[:lower:]' '[:upper:]')" in
	GET) ;;
	*) return 1 ;;
	esac
	normalized_endpoint="${endpoint#/}"
	normalized_endpoint="${normalized_endpoint%%\?*}"
	# Preserve native identity / GraphQL fallback semantics for user & graphql endpoints (#aidevops:trust-boundary).
	case "$normalized_endpoint" in
	"" | graphql | graphql/* | rate_limit | user | user/*) return 1 ;;
	esac
	_shim_single_jq_filter_is_impure "$filter" && return 1
	_shim_single_jq_filter_diverges "$filter" && return 1
	jq -n "empty | (${filter}"$'\n'")" >/dev/null 2>&1 || return 1
	return 0
}

_shim_single_jq_prepare() {
	local path="$1"
	shift
	local -a args=("$@")
	local index=1 arg="" expect="" method="GET"
	local jq_count=0 candidate_filter="" endpoint="" endpoint_count=0
	local expect_header="header" expect_jq="jq" expect_method="method" expect_other="other"

	_SHIM_SINGLE_JQ_ENABLED=0
	_SHIM_SINGLE_JQ_FILTER=""
	_SHIM_SINGLE_JQ_WIRE_ARGS=()

	[[ "${AIDEVOPS_GH_SINGLE_LOCAL_JQ_DISABLE:-0}" != "1" ]] || return 1
	[[ "$path" == "rest" && "${args[0]:-}" == "api" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1

	_SHIM_SINGLE_JQ_WIRE_ARGS=("api")
	while [[ "$index" -lt "${#args[@]}" ]]; do
		arg="${args[$index]}"
		if [[ -n "$expect" ]]; then
			if [[ "$expect" == "$expect_jq" ]]; then
				candidate_filter="$arg"
			elif [[ "$expect" == "$expect_method" ]]; then
				method="$arg"
				_SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg")
			elif [[ "$expect" == "$expect_header" ]]; then
				_shim_single_jq_header_is_validator "$arg" && return 1
				_SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg")
			else
				_SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg")
			fi
			expect=""
			index=$((index + 1))
			continue
		fi
		case "$arg" in
		--paginate | --slurp | --include | -i | --silent | --verbose | --template | -t | --template=* | -t* | -F | --field | -F* | --field=* | -f | --raw-field | -f* | --raw-field=* | --input | --input=* | --cache | --cache=*)
			return 1 ;;
		--jq | -q) jq_count=$((jq_count + 1)); expect="$expect_jq" ;;
		--jq=*) jq_count=$((jq_count + 1)); candidate_filter="${arg#--jq=}" ;;
		-q*) jq_count=$((jq_count + 1)); candidate_filter="${arg#-q}" ;;
		-X | --method) expect="$expect_method"; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		--method=*) method="${arg#--method=}"; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		-X*) method="${arg#-X}"; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		-H | --header) expect="$expect_header"; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		--header=*) _shim_single_jq_header_is_validator "${arg#--header=}" && return 1; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		-H*) _shim_single_jq_header_is_validator "${arg#-H}" && return 1; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		--hostname | -p | --preview) expect="$expect_other"; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		--hostname=* | -p* | --preview=*) _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		-*) return 1 ;;
		*) endpoint_count=$((endpoint_count + 1)); endpoint="$arg"; _SHIM_SINGLE_JQ_WIRE_ARGS+=("$arg") ;;
		esac
		index=$((index + 1))
	done

	[[ -z "$expect" && "$endpoint_count" -eq 1 && "$jq_count" -eq 1 && -n "$candidate_filter" ]] || return 1
	_shim_single_jq_validate_target "$method" "$endpoint" "$candidate_filter" || return 1
	_SHIM_SINGLE_JQ_ENABLED=1
	_SHIM_SINGLE_JQ_FILTER="$candidate_filter"
	return 0
}

_shim_run_single_local_jq() {
	local executable="$1"; shift
	local path="$1"; shift
	local caller="$1"; shift
	local retry="$1"; shift
	local filter="$1"; shift
	local response_rc=0
	(
		local temp_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
		local out_file=""
		local rc=0
		local first_char=""
		local jq_program=""
		mkdir -p "$temp_dir" 2>/dev/null || return 125
		out_file=$(mktemp "${temp_dir}/gh-single-jq.XXXXXX" 2>/dev/null) || return 125
		trap 'if declare -F _gh_transport_cleanup_live_temps >/dev/null 2>&1; then _gh_transport_cleanup_live_temps; fi; rm -f -- "$out_file" 2>/dev/null || true' EXIT
		trap 'exit 129' HUP
		trap 'exit 130' INT
		trap 'exit 143' TERM
		chmod 0600 "$out_file" 2>/dev/null || return 125

		_shim_run_single_transport "$executable" "$path" "$caller" "$retry" "$@" >"$out_file" || rc=$?
		if [[ "$rc" -ne 0 ]]; then
			[[ -s "$out_file" ]] && command cat "$out_file"
			return "$rc"
		fi
		[[ -s "$out_file" ]] || return 0
		first_char=$(awk '/[^ \t\r\n]/ { sub(/^[ \t\r\n]+/, ""); print substr($0, 1, 1); exit }' "$out_file" 2>/dev/null || true)
		if [[ "$first_char" == "{" || "$first_char" == "[" ]]; then
			jq_program="(${filter}"$'\n'") | if . == null then \"\" else . end"
			if ! jq -rc "$jq_program" "$out_file"; then
				return 1
			fi
			return 0
		fi
		command cat "$out_file"
		return 0
	) || response_rc=$?
	return "$response_rc"
}

_shim_run_transport() {
	local executable="$1"; shift
	local path="$1"; shift
	local caller="$1"; shift
	local retry="$1"; shift
	local rc=0
	local -a transport_args=("$@")
	if [[ "$_GHRP_LOADED" -eq 1 ]] && _ghrp_prepare "$path" "${transport_args[@]}"; then
		_ghrp_run "$executable" "$path" "$caller" "$retry" "${transport_args[@]}"
		rc=$?
		if [[ "$rc" -eq 125 && "${_GHRP_FALLBACK_SAFE:-0}" -eq 1 ]]; then
			_shim_run_single_transport "$executable" "$path" "$caller" "$retry" "${transport_args[@]}"
			return $?
		fi
		return "$rc"
	fi
	if [[ "${_GHRP_PREFLIGHT_ONLY:-0}" -eq 1 ]]; then
		"$executable" "${transport_args[@]}"
		return $?
	fi
	if _shim_single_jq_prepare "$path" "${transport_args[@]}" && [[ "$_SHIM_SINGLE_JQ_ENABLED" -eq 1 ]]; then
		_shim_run_single_local_jq "$executable" "$path" "$caller" "$retry" "$_SHIM_SINGLE_JQ_FILTER" "${_SHIM_SINGLE_JQ_WIRE_ARGS[@]}"
		rc=$?
		if [[ "$rc" -ne 125 ]]; then
			return "$rc"
		fi
	fi
	_shim_run_single_transport "$executable" "$path" "$caller" "$retry" "${transport_args[@]}"
	return $?
}
