#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# approval-helper-permissions.sh — Scoped worker-permission approval domain.
# =============================================================================
# Sourced by approval-helper.sh. Preserves permission request validation, signed
# grant persistence, telemetry, and verification behind the original CLI.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_APPROVAL_HELPER_PERMISSIONS_LOADED:-}" ]] && return 0
_APPROVAL_HELPER_PERMISSIONS_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_permission_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_permission_lib_path" == "${BASH_SOURCE[0]}" ]] && _permission_lib_path="."
	SCRIPT_DIR="$(cd "$_permission_lib_path" && pwd)"
	unset _permission_lib_path
fi

# GH#39027: printed approval commands need approval_cli_prefix even when this
# module is sourced without shared-constants.sh.
if ! declare -F approval_cli_prefix >/dev/null 2>&1; then
	# shellcheck source=./shared-approval-cli.sh
	source "$(dirname "${BASH_SOURCE[0]}")/shared-approval-cli.sh"
fi

readonly PERMISSION_REQUEST_MARKER="<!-- aidevops-permission-request -->"
readonly PERMISSION_GRANT_MARKER="<!-- aidevops-signed-permission-grant -->"
readonly PERMISSION_REQUEST_SCHEMA="aidevops-permission-request/v1"
readonly PERMISSION_GRANT_SCHEMA="aidevops-permission-grant/v1"
# GH#33330: a signed withdrawal is the only supported exit for a request the
# maintainer will not grant. It grants nothing and binds to one request digest.
readonly PERMISSION_WITHDRAWAL_MARKER="<!-- aidevops-signed-permission-withdrawal -->"
readonly PERMISSION_WITHDRAWAL_SCHEMA="aidevops-permission-withdrawal/v1"
readonly PERMISSION_SHA256_PATTERN='^[0-9a-f]{64}$'
readonly PERMISSION_JSON_ARRAY_TYPE="array"
readonly PERMISSION_JSON_STRING_TYPE="string"
readonly _PERMISSION_TARGET_ISSUE="issue"
readonly _PERMISSION_BLOCKER_STATUS="blocked"
readonly _PERMISSION_BLOCKER_TRUE="true"
readonly _PERMISSION_APPROVAL_REJECTED_EVENT="permission_approval_rejected"
readonly _PERMISSION_GRANT_PERSISTENCE_FAILED_EVENT="permission_grant_persistence_failed"
readonly _PERMISSION_HOLD_LABEL="needs-maintainer-permissions"
readonly _PERMISSION_REQUEST_REJECTED_REASON="request_invalid_or_non_grantable"

_run_worker_blocker_logger() {
	local logger="$1"
	shift
	local node_bin
	node_bin=$(command -v node) || return 0
	if [[ -n "${SUDO_USER:-}" && "$(id -u)" -eq 0 ]]; then
		command -v sudo >/dev/null 2>&1 || return 0
		sudo -u "$SUDO_USER" -H -- "$node_bin" "$logger" "$@" >/dev/null 2>&1 || true
		return 0
	fi
	"$node_bin" "$logger" "$@" >/dev/null 2>&1 || true
	return 0
}

_record_permission_blocker_event() {
	local event="$1"
	local status="$2"
	local reason="$3"
	local blocking="$4"
	local target_number="$5"
	local slug="$6"
	local request_id="$7"
	local session_key="${8:-}"
	local detail="${9:-}"
	local logger="${SCRIPT_DIR}/worker-blocker-log.mjs"
	local log_file="${AIDEVOPS_WORKER_BLOCKER_LOG_FILE:-${_APPROVAL_HOME}/.aidevops/logs/worker-progress-blockers.jsonl}"
	[[ -f "$logger" ]] || return 0
	_run_worker_blocker_logger "$logger" append \
		--event "$event" \
		--status "$status" \
		--reason "$reason" \
		--blocking "$blocking" \
		--source "approval-helper" \
		--issue-number "$target_number" \
		--repo-slug "$slug" \
		--request-id "$request_id" \
		--session-key "$session_key" \
		--detail "$detail" \
		--log-file "$log_file"
	return 0
}

_record_permission_approval_rejection() {
	local reason="$1"
	local target_number="$2"
	local slug="$3"
	local request_id="$4"
	local session_key="$5"
	local detail="$6"
	_record_permission_blocker_event "$_PERMISSION_APPROVAL_REJECTED_EVENT" "$_PERMISSION_BLOCKER_STATUS" \
		"$reason" "$_PERMISSION_BLOCKER_TRUE" "$target_number" "$slug" "$request_id" "$session_key" "$detail"
	return 0
}

_record_permission_grant_failure() {
	local reason="$1"
	local target_number="$2"
	local slug="$3"
	local request_id="$4"
	local session_key="$5"
	local detail="$6"
	_record_permission_blocker_event "$_PERMISSION_GRANT_PERSISTENCE_FAILED_EVENT" "$_PERMISSION_BLOCKER_STATUS" \
		"$reason" "$_PERMISSION_BLOCKER_TRUE" "$target_number" "$slug" "$request_id" "$session_key" "$detail"
	return 0
}

_permission_request_session() {
	local request_json="$1"
	jq -r '.worker.session // empty' <<<"$request_json"
	return $?
}

_extract_tilde_fenced_block() {
	local body="$1"
	printf '%s\n' "$body" | awk '
		/^~~~/ {
			if (inside) { exit }
			inside = 1
			next
		}
		inside { print }
	'
	return 0
}

_permission_request_digest() {
	local request_json="$1"
	local canonical_file
	canonical_file=$(mktemp)
	jq -cS 'del(.request_id, .request_sha256)' <<<"$request_json" >"$canonical_file" || {
		rm -f "$canonical_file"
		return 1
	}
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$canonical_file" | awk '{print $1}'
	else
		sha256sum "$canonical_file" | awk '{print $1}'
	fi
	rm -f "$canonical_file"
	return 0
}

_permission_grant_expiry() {
	if date -u -v+4H +%Y-%m-%dT%H:%M:%SZ >/dev/null 2>&1; then
		date -u -v+4H +%Y-%m-%dT%H:%M:%SZ
	else
		date -u -d '+4 hours' +%Y-%m-%dT%H:%M:%SZ
	fi
	return 0
}

_trusted_permission_comments_json() {
	local pages="$1"
	jq -c --arg array_type "$PERMISSION_JSON_ARRAY_TYPE" '
		(if type == $array_type and all(.[]; type == $array_type) then [.[][]?] else [.[]?] end)
		| [ .[] | select(
			(.author_association // "") as $association
			| ["OWNER", "MEMBER", "COLLABORATOR"] | index($association) != null
		) ]
	' <<<"$pages"
	return $?
}

# GH#40722: author_association is relative to the viewer. A maintainer whose
# organisation membership is private reads as CONTRIBUTOR/NONE to a runner token
# outside that organisation, so the same request comment would be trusted on one
# runner and invisible (NO_REQUEST, dispatchable) on another. Permission-marker
# comments (requests and the signed grant/withdrawal decisions that release
# them) whose association is not trusted are therefore re-attributed by the
# author's repository permission (write, maintain or admin), so a masked runner
# reaches the same verdict. A failed lookup or an unexpected permission value
# returns 1, so the caller fails closed instead of ignoring the comment.
# shellcheck disable=SC2016 # jq program: $vars are jq variables, not shell.
_PERMISSION_MARKER_JQ_DEF='def permission_marker: (.body // "") as $b
	| ($b | startswith($request)) or ($b | contains($grant)) or ($b | contains($withdrawal));
def comment_list: if type == $array_type and all(.[]; type == $array_type) then [.[][]?] else [.[]?] end;'

_trusted_permission_comments_with_write_authors() {
	local pages="$1"
	local slug="$2"
	# shellcheck source=./dispatch-preflight-read.sh
	source "${BASH_SOURCE[0]%/*}/dispatch-preflight-read.sh"
	# Underscore admits Enterprise Managed User logins (name_shortcode).
	local login_pattern='^[A-Za-z0-9][A-Za-z0-9_-]*(\[bot\])?$'
	local base candidate_logins login permission trusted_logins_json="[]"
	local -a marker_args=(--arg request "$PERMISSION_REQUEST_MARKER" --arg grant "$PERMISSION_GRANT_MARKER"
		--arg withdrawal "$PERMISSION_WITHDRAWAL_MARKER" --arg array_type "$PERMISSION_JSON_ARRAY_TYPE")
	base=$(_trusted_permission_comments_json "$pages") || return 1
	candidate_logins=$(jq -r "${marker_args[@]}" "${_PERMISSION_MARKER_JQ_DEF}"'
		comment_list
		| [ .[] | select(permission_marker)
			| select((.author_association // "") as $association
				| ["OWNER", "MEMBER", "COLLABORATOR"] | index($association) == null)
			| (.user.login // "") | if length > 0 then . else "<missing-login>" end ]
		| unique | .[]
	' <<<"$pages") || return 1
	if [[ -z "$candidate_logins" ]]; then
		printf '%s' "$base"
		return 0
	fi
	while IFS= read -r login; do
		[[ "$login" =~ $login_pattern ]] || return 1 # cannot look up permission: fail closed
		permission=$(_dispatch_preflight_read gh api "repos/${slug}/collaborators/${login}/permission" --jq '.permission' 2>/dev/null) || return 1
		case "$permission" in
		admin | maintain | write)
			trusted_logins_json=$(jq -c --arg login "$login" '. + [$login]' <<<"$trusted_logins_json") || return 1
			;;
		read | triage | none) ;;
		*) return 1 ;; # empty, null or unknown: cannot prove the author is untrusted
		esac
	done <<<"$candidate_logins"
	jq -c --argjson base "$base" --argjson logins "$trusted_logins_json" "${marker_args[@]}" "${_PERMISSION_MARKER_JQ_DEF}"'
		comment_list
		| [ .[] | select(permission_marker)
			| select((.user.login // "") as $login | $logins | index($login) != null) ] as $rescued
		| ($base + $rescued) | unique_by(.id)
	' <<<"$pages"
	return $?
}

_fetch_permission_request_json() {
	local target_number="$1"
	local slug="$2"
	local request_id="$3"
	# shellcheck source=./dispatch-preflight-read.sh
	source "${BASH_SOURCE[0]%/*}/dispatch-preflight-read.sh"
	local pages comments body endpoint
	endpoint=$(_permission_comments_endpoint "$slug" "$target_number")
	pages=$(_dispatch_preflight_read gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	comments=$(_trusted_permission_comments_with_write_authors "$pages" "$slug") || return 1
	# aidevops:trust-boundary — quoted markers must not shadow real requests.
	body=$(jq -r --arg marker "$PERMISSION_REQUEST_MARKER" --arg request "$request_id" '
		[.[] | select((.body // "") | startswith($marker) and contains($request))]
		| sort_by(.id) | last | .body // ""
	' <<<"$comments") || return 1
	[[ -n "$body" ]] || return 1
	_extract_tilde_fenced_block "$body"
	return 0
}

_fetch_latest_permission_request_json() {
	local target_number="$1"
	local slug="$2"
	# shellcheck source=./dispatch-preflight-read.sh
	source "${BASH_SOURCE[0]%/*}/dispatch-preflight-read.sh"
	local pages comments body endpoint
	endpoint=$(_permission_comments_endpoint "$slug" "$target_number")
	pages=$(_dispatch_preflight_read gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 2
	comments=$(_trusted_permission_comments_with_write_authors "$pages" "$slug") || return 2
	body=$(jq -r --arg marker "$PERMISSION_REQUEST_MARKER" '
		[.[] | select((.body // "") | startswith($marker))]
		| sort_by(.id) | last | .body // ""
	' <<<"$comments") || return 2
	[[ -n "$body" ]] || return 1
	_extract_tilde_fenced_block "$body" || return 3
	return 0
}

# GH#35676: identity proves which request a signed decision binds to (schema,
# target, digest, worker binding). It deliberately says nothing about whether
# the capabilities are grantable, so a withdrawal (which grants nothing) can
# release a non-grantable request such as a `task` denial.
_validate_permission_request_identity() {
	local request_json="$1"
	local target_type="$2"
	local target_number="$3"
	local slug="$4"
	local request_id="$5"
	local normalized_slug digest expected_digest
	normalized_slug=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')
	jq -e --arg schema "$PERMISSION_REQUEST_SCHEMA" --arg type "$target_type" \
		--arg number "$target_number" --arg repo "$normalized_slug" --arg request "$request_id" \
		--arg sha_pattern "$PERMISSION_SHA256_PATTERN" --arg array_type "$PERMISSION_JSON_ARRAY_TYPE" \
		--arg string_type "$PERMISSION_JSON_STRING_TYPE" '
		.schema == $schema
		and .target.kind == $type
		and (.target.number | tostring) == $number
		and .target.repository == $repo
		and .request_id == $request
		and (.request_sha256 | type == $string_type and test($sha_pattern))
		and (.worker.worktree_sha256 | type == $string_type and test($sha_pattern))
		and (.capabilities | type == $array_type and length > 0 and length <= 20)
		and all(.capabilities[]; .permission | type == $string_type and length > 0 and length <= 100)
	' <<<"$request_json" >/dev/null || return 1
	digest=$(_permission_request_digest "$request_json") || return 1
	expected_digest=$(jq -r '.request_sha256' <<<"$request_json")
	[[ "$digest" == "$expected_digest" ]] || return 1
	[[ "$request_id" == "perm-${digest:0:16}" ]] || return 1
	return 0
}

# Grantability: only exact-pattern bash/external_directory scope outside
# credential locations may ever be signed as a capability grant.
_permission_request_is_grantable() {
	local request_json="$1"
	jq -e --arg array_type "$PERMISSION_JSON_ARRAY_TYPE" --arg string_type "$PERMISSION_JSON_STRING_TYPE" '
		all(.capabilities[];
			(.permission as $permission | ["bash", "external_directory"] | index($permission) != null)
			and (.patterns | type == $array_type and length > 0 and length <= 20)
			and all(.patterns[]; type == $string_type and length <= 500)
			and .risk.grantable == true
			and all(.patterns[]?;
				(test("(?i)(approval-keys/private|/(\\.ssh|\\.gnupg|\\.aws|\\.azure|\\.kube)(/|$)|/(\\.config/(gh|gcloud|glab-cli|hub)|\\.docker)(/|$)|/(\\.netrc|\\.npmrc|\\.pypirc|\\.git-credentials)($|\\*)|auth\\.json($|\\*)|credentials?([./]|$)|(^|/)\\.env([./]|$))") | not)
				and (test("^(\\*|\\*\\*|/\\*\\*|~/\\*\\*|\\$WORKTREE/\\*\\*)$") | not)
			)
		)
	' <<<"$request_json" >/dev/null
	return $?
}

_validate_permission_request_json() {
	local request_json="$1"
	local target_type="$2"
	local target_number="$3"
	local slug="$4"
	local request_id="$5"
	_validate_permission_request_identity "$request_json" "$target_type" "$target_number" "$slug" "$request_id" || return 1
	_permission_request_is_grantable "$request_json" || return 1
	return 0
}

_permission_request_is_latest() {
	local request_json="$1"
	local target_number="$2"
	local slug="$3"
	local latest_json latest_id latest_digest expected_id expected_digest
	latest_json=$(_fetch_latest_permission_request_json "$target_number" "$slug") || return 1
	latest_id=$(jq -r '.request_id // ""' \
		<<<"$latest_json")
	latest_digest=$(jq -r '.request_sha256 // ""' \
		<<<"$latest_json")
	expected_id=$(jq -r '.request_id // ""' \
		<<<"$request_json")
	expected_digest=$(jq -r '.request_sha256 // ""' \
		<<<"$request_json")
	[[ "$latest_id" == "$expected_id" && "$latest_digest" == "$expected_digest" ]]
	return $?
}

_confirm_permission_approval() {
	local request_json="$1"
	local target_type="$2"
	local target_number="$3"
	local slug="$4"
	echo ""
	echo "Approving scoped worker permissions:"
	echo "  Target:  ${target_type} #${target_number}"
	echo "  Repo:    ${slug}"
	echo "  Request: $(jq -r '.request_id' <<<"$request_json")"
	echo "  Session: $(jq -r '.worker.session' <<<"$request_json")"
	echo "  Branch:  $(jq -r '.worker.branch' <<<"$request_json")"
	echo "  Worktree binding: $(jq -r '.worker.worktree_sha256[0:16]' <<<"$request_json")..."
	echo "  Expires: 4 hours after signing"
	echo ""
	jq -r '.capabilities[] | "  - [" + (.risk.level | ascii_upcase) + "] " + .permission + " via " + .tool + ": " + (if (.patterns | length) == 0 then "(no pattern)" else (.patterns | join(", ")) end)' <<<"$request_json"
	echo ""
	printf "Type APPROVE to confirm these exact capabilities: "
	local confirmation=""
	read -r confirmation
	[[ "$confirmation" == "APPROVE" ]] || {
		_print_error "Permission approval cancelled"
		return 1
	}
	return 0
}

_build_permission_grant_comment() {
	local payload="$1"
	local sig_file="$2"
	local signature pq_block=""
	signature=$(<"$sig_file")
	if [[ -s "${sig_file}.pq" ]]; then
		pq_block=$'\n\n```\n'"$(<"${sig_file}.pq")"$'\n```'
	fi
	cat <<EOF
${PERMISSION_GRANT_MARKER}
## Worker permission grant (cryptographically signed)

\`\`\`
${payload}
\`\`\`

\`\`\`
${signature}
\`\`\`${pq_block}

This grant authorizes only the embedded capabilities, target, request digest, and expiry. It does not approve issue scope or merge/release.
EOF
	return 0
}

_permission_grant_path() {
	local slug="$1"
	local target_number="$2"
	local safe_slug
	safe_slug=$(printf '%s' "$slug" | tr '/:' '__')
	printf '%s/.aidevops/permission-grants/%s/%s.json' "$_APPROVAL_HOME" "$safe_slug" "$target_number"
	return 0
}

_set_permission_grant_owner() {
	local real_user="$1"
	local grant_path="$2"
	[[ "$(id -u)" -eq 0 ]] || return 0
	chown "$real_user" "$grant_path" 2>/dev/null || return 1
	return 0
}

_write_local_permission_grant() {
	local payload="$1"
	local sig_file="$2"
	local slug="$3"
	local target_number="$4"
	local grant_path grant_tmp real_user
	grant_path=$(_permission_grant_path "$slug" "$target_number")
	grant_tmp=$(mktemp) || return 1
	real_user=$(_approval_real_user)
	if [[ -s "${sig_file}.pq" ]]; then
		local pq_json=""
		pq_json=$(awk '
			/^schema: / { schema = substr($0, 9) }
			/^algorithm: / { alg = substr($0, 12) }
			/^namespace: / { ns = substr($0, 12) }
			/^signature: / { sig = substr($0, 12) }
			END {
				if (schema != "" && alg != "" && ns != "" && sig != "") {
					printf "{\"schema\":\"%s\",\"algorithm\":\"%s\",\"namespace\":\"%s\",\"signature\":\"%s\"}\n", schema, alg, ns, sig
				}
			}
		' "${sig_file}.pq")
		if [[ -z "$pq_json" ]] || ! jq -n --arg payload "$payload" --rawfile signature "$sig_file" \
			--argjson pq_signature "$pq_json" \
			'{payload: $payload, signature: $signature, signature_algorithm: "ed25519+ml-dsa-65", pq_signature: $pq_signature}' >"$grant_tmp"; then
			rm -f "$grant_tmp"
			return 1
		fi
	elif ! jq -n --arg payload "$payload" --rawfile signature "$sig_file" \
		'{payload: $payload, signature: $signature}' >"$grant_tmp"; then
		rm -f "$grant_tmp"
		return 1
	fi
	if ! mkdir -p "$(dirname "$grant_path")"; then
		rm -f "$grant_tmp"
		return 1
	fi
	if ! install -m 600 "$grant_tmp" "$grant_path"; then
		rm -f "$grant_tmp"
		return 1
	fi
	if ! _set_permission_grant_owner "$real_user" "$grant_path"; then
		rm -f "$grant_tmp" "$grant_path" || true
		return 1
	fi
	rm -f "$grant_tmp"
	return 0
}

_apply_permission_approval_state() {
	local target_type="$1"
	local target_number="$2"
	local slug="$3"
	local request_json="$4"
	if [[ "$target_type" == "$_PERMISSION_TARGET_ISSUE" ]]; then
		local issue_json labels_csv resume_auto
		issue_json=$(gh_issue_view "$target_number" --repo "$slug" --json labels 2>/dev/null) || return 1
		labels_csv=$(jq -r '(.labels // []) | map(.name) | join(",")' <<<"$issue_json") || return 1
		resume_auto=$(jq -r '.context.resume_auto_dispatch == true' <<<"$request_json") || return 1
		local -a edit_args=(--remove-label "$_PERMISSION_HOLD_LABEL")
		if [[ ",${labels_csv}," == *",needs-maintainer-permissions,"* ]]; then
			edit_args+=(--remove-label "status:blocked" --add-label "status:available")
		elif [[ ",${labels_csv}," != *",status:blocked,"* ]]; then
			edit_args+=(--add-label "status:available")
		fi
		if [[ "$resume_auto" == "true" ]]; then
			edit_args+=(--add-label "$_APPROVAL_AUTO_DISPATCH_LABEL")
		fi
		gh_issue_edit_safe "$target_number" --repo "$slug" "${edit_args[@]}" >/dev/null || return 1
	else
		gh pr edit "$target_number" --repo "$slug" --remove-label "$_PERMISSION_HOLD_LABEL" >/dev/null || return 1
	fi
	return 0
}

_kick_pulse_after_permission_approval() {
	local pulse_wrapper="${_APPROVAL_HOME}/.aidevops/agents/scripts/pulse-wrapper.sh"
	local kick_log="${_APPROVAL_HOME}/.aidevops/logs/pulse-approve-kick.log"
	[[ -x "$pulse_wrapper" ]] || return 0
	mkdir -p "$(dirname "$kick_log")" 2>/dev/null || true
	# GH#39028: a full pulse may dispatch workers, so prefer the scheduler-managed
	# unit (correct session env, no competing lock holder); the fallback spawn
	# still carries the real user's session bus under sudo.
	_approval_start_managed_pulse && return 0
	_approval_spawn_user_pulse "$pulse_wrapper" "$kick_log"
	return 0
}

_persist_signed_permission_grant() {
	local target_type="$1"
	local target_number="$2"
	local slug="$3"
	local request_id="$4"
	local request_json="$5"
	local payload="$6"
	local sig_file="$7"
	local expires_at="$8"
	local worker_session="${9:-}"
	local comment_body
	comment_body=$(_build_permission_grant_comment "$payload" "$sig_file")

	if [[ "$target_type" == "$_PERMISSION_TARGET_ISSUE" ]]; then
		if ! gh_issue_comment "$target_number" --repo "$slug" --body "$comment_body"; then
			rm -f "$sig_file" "${sig_file}.pq"
			_record_permission_grant_failure "grant_comment_write_failed" "$target_number" "$slug" \
				"$request_id" "$worker_session" "Signed grant comment could not be persisted"
			return 1
		fi
	elif ! gh_pr_comment "$target_number" --repo "$slug" --body "$comment_body"; then
		rm -f "$sig_file" "${sig_file}.pq"
		_record_permission_grant_failure "grant_comment_write_failed" "$target_number" "$slug" \
			"$request_id" "$worker_session" "Signed grant comment could not be persisted"
		return 1
	fi

	if ! _permission_request_is_latest "$request_json" "$target_number" "$slug"; then
		rm -f "$sig_file" "${sig_file}.pq"
		_record_permission_approval_rejection "request_superseded_after_signing" "$target_number" "$slug" \
			"$request_id" "$worker_session" "Permission request changed after the signed grant comment was posted"
		_print_error "Permission grant was posted, but the request is no longer latest; dispatch remains blocked"
		return 1
	fi

	if ! _write_local_permission_grant "$payload" "$sig_file" "$slug" "$target_number"; then
		rm -f "$sig_file" "${sig_file}.pq"
		_record_permission_grant_failure "grant_file_write_failed" "$target_number" "$slug" \
			"$request_id" "$worker_session" "Local signed grant file could not be persisted"
		return 1
	fi
	rm -f "$sig_file" "${sig_file}.pq"

	if ! _apply_permission_approval_state "$target_type" "$target_number" "$slug" "$request_json"; then
		_record_permission_grant_failure "approval_state_update_failed" "$target_number" "$slug" \
			"$request_id" "$worker_session" "Permission grant exists but the blocking issue state could not be cleared"
		return 1
	fi

	_record_permission_blocker_event "permission_grant_approved" "resuming" \
		"scoped_permission_granted" "false" "$target_number" "$slug" "$request_id" \
		"$worker_session" "Signed permission grant persisted and dispatch block cleared"
	_kick_pulse_after_permission_approval
	_print_ok "Scoped permissions ${request_id} approved for ${target_type} #${target_number} until ${expires_at}"
	return 0
}

_confirm_permission_withdrawal() {
	local request_json="$1"
	local target_type="$2"
	local target_number="$3"
	local slug="$4"
	echo ""
	echo "Withdrawing worker permission request (no capability is granted):"
	echo "  Target:  ${target_type} #${target_number}"
	echo "  Repo:    ${slug}"
	echo "  Request: $(jq -r '.request_id' <<<"$request_json")"
	echo "  Session: $(jq -r '.worker.session' <<<"$request_json")"
	echo ""
	echo "The issue becomes dispatchable again without this grant. A later worker"
	echo "that needs the same capability must raise a new request."
	echo ""
	printf "Type WITHDRAW to confirm: "
	local confirmation=""
	read -r confirmation
	[[ "$confirmation" == "WITHDRAW" ]] || {
		_print_error "Permission withdrawal cancelled"
		return 1
	}
	return 0
}

_build_permission_withdrawal_comment() {
	local payload="$1"
	local sig_file="$2"
	local signature pq_block=""
	signature=$(<"$sig_file")
	if [[ -s "${sig_file}.pq" ]]; then
		pq_block=$'\n\n```\n'"$(<"${sig_file}.pq")"$'\n```'
	fi
	cat <<EOF
${PERMISSION_WITHDRAWAL_MARKER}
## Worker permission request withdrawn (cryptographically signed)

\`\`\`
${payload}
\`\`\`

\`\`\`
${signature}
\`\`\`${pq_block}

This withdrawal grants no capability. It releases only the dispatch hold for the embedded request digest; any newer request still blocks.
EOF
	return 0
}

# A withdrawn request must never leave a consumable local grant behind.
_revoke_local_permission_grant() {
	local slug="$1"
	local target_number="$2"
	local request_id="$3"
	local grant_path granted_request
	grant_path=$(_permission_grant_path "$slug" "$target_number")
	[[ -f "$grant_path" ]] || return 0
	granted_request=$(jq -r '.payload | fromjson | .request_id // ""' "$grant_path" 2>/dev/null || printf '')
	[[ "$granted_request" == "$request_id" ]] || return 0
	rm -f "$grant_path" || return 1
	return 0
}

_persist_signed_permission_withdrawal() {
	local target_type="$1"
	local target_number="$2"
	local slug="$3"
	local request_id="$4"
	local request_json="$5"
	local payload="$6"
	local sig_file="$7"
	local worker_session="${8:-}"
	local comment_body comment_rc=0
	comment_body=$(_build_permission_withdrawal_comment "$payload" "$sig_file")
	rm -f "$sig_file" "${sig_file}.pq"
	if [[ "$target_type" == "$_PERMISSION_TARGET_ISSUE" ]]; then
		gh_issue_comment "$target_number" --repo "$slug" --body "$comment_body" || comment_rc=$?
	else
		gh_pr_comment "$target_number" --repo "$slug" --body "$comment_body" || comment_rc=$?
	fi
	if [[ "$comment_rc" -ne 0 ]]; then
		_record_permission_grant_failure "withdrawal_comment_write_failed" "$target_number" "$slug" \
			"$request_id" "$worker_session" "Signed withdrawal comment could not be persisted"
		return 1
	fi
	if ! _permission_request_is_latest "$request_json" "$target_number" "$slug"; then
		_record_permission_approval_rejection "request_superseded_after_withdrawal" "$target_number" "$slug" \
			"$request_id" "$worker_session" "A newer permission request appeared after the withdrawal was posted"
		_print_error "Withdrawal was posted, but a newer request exists; dispatch remains blocked on that request"
		return 1
	fi
	if ! _revoke_local_permission_grant "$slug" "$target_number" "$request_id"; then
		_record_permission_grant_failure "withdrawal_local_grant_revoke_failed" "$target_number" "$slug" \
			"$request_id" "$worker_session" "Local grant for the withdrawn request could not be removed"
		return 1
	fi
	if ! _apply_permission_approval_state "$target_type" "$target_number" "$slug" "$request_json"; then
		_record_permission_grant_failure "withdrawal_state_update_failed" "$target_number" "$slug" \
			"$request_id" "$worker_session" "Withdrawal exists but the blocking issue state could not be cleared"
		return 1
	fi
	_record_permission_blocker_event "permission_request_withdrawn" "resuming" \
		"permission_request_withdrawn" "false" "$target_number" "$slug" "$request_id" \
		"$worker_session" "Signed withdrawal persisted; dispatch resumes without a grant"
	# A batch kicks pulse once after the last withdrawal instead of per target.
	[[ "${_PERMISSION_BATCH_ACTIVE:-0}" -eq 1 ]] || _kick_pulse_after_permission_approval
	_print_ok "Permission request ${request_id} withdrawn for ${target_type} #${target_number}; no capability granted"
	return 0
}

_sign_permission_withdrawal() {
	local target_type="$1"
	local target_number="$2"
	local slug="$3"
	local request_id="$4"
	local request_json="$5"
	local actual_key="$6"
	local worker_session="${7:-}"
	local payload sig_file
	payload=$(jq -cS --arg schema "$PERMISSION_WITHDRAWAL_SCHEMA" --arg issued "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
		{
			schema: $schema,
			authority: "worker-permissions",
			decision: "withdrawn",
			target,
			request_id,
			request_sha256,
			worker,
			issued_at: $issued
		}
	' <<<"$request_json") || return 1
	sig_file=$(mktemp)
	if ! _sign_approval_payload "$payload" "$actual_key" "$sig_file"; then
		rm -f "$sig_file" "${sig_file}.pq"
		_record_permission_grant_failure "withdrawal_signing_failed" "$target_number" "$slug" "$request_id" \
			"$worker_session" "Signed withdrawal payload could not be signed"
		return 1
	fi
	_persist_signed_permission_withdrawal "$target_type" "$target_number" "$slug" "$request_id" \
		"$request_json" "$payload" "$sig_file" "$worker_session"
	return $?
}

_sign_permission_grant() {
	local target_type="$1"
	local target_number="$2"
	local slug="$3"
	local request_id="$4"
	local request_json="$5"
	local actual_key="$6"
	local worker_session="${7:-}"
	local issued_at expires_at payload sig_file
	issued_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	expires_at=$(_permission_grant_expiry)
	payload=$(jq -cS --arg schema "$PERMISSION_GRANT_SCHEMA" --arg issued "$issued_at" --arg expires "$expires_at" '
		{
			schema: $schema,
			authority: "worker-permissions",
			target,
			request_id,
			request_sha256,
			worker,
			capabilities,
			issued_at: $issued,
			expires_at: $expires
		}
	' <<<"$request_json") || {
		_record_permission_grant_failure "grant_payload_build_failed" "$target_number" "$slug" "$request_id" \
			"$worker_session" "Signed grant payload could not be built"
		return 1
	}
	sig_file=$(mktemp)
	if ! _sign_approval_payload "$payload" "$actual_key" "$sig_file"; then
		rm -f "$sig_file" "${sig_file}.pq"
		_record_permission_grant_failure "grant_signing_failed" "$target_number" "$slug" "$request_id" \
			"$worker_session" "Signed grant payload could not be signed"
		return 1
	fi
	_persist_signed_permission_grant "$target_type" "$target_number" "$slug" "$request_id" \
		"$request_json" "$payload" "$sig_file" "$expires_at" "$worker_session"
	return $?
}

cmd_permissions() {
	if [[ "${1:-}" == "batch" ]]; then
		shift
		_cmd_permissions_batch "$@"
		return $?
	fi
	local target_type="${1:-}"
	local target_number="${2:-}"
	shift 2 2>/dev/null || true
	local slug="" request_id="" withdraw=0
	if [[ $# -gt 0 && "$1" != --* ]]; then
		slug="$1"
		shift
	fi
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--request) request_id="${2:-}"; shift 2 ;;
		--withdraw) withdraw=1; shift ;;
		*) _print_error "Unknown permissions option: $arg"; return 1 ;;
		esac
	done
	local usage
	usage="Usage: $(approval_cli_prefix) approve permissions issue|pr <number> [owner/repo] --request perm-<id> [--withdraw]"
	[[ "$target_type" == "$_PERMISSION_TARGET_ISSUE" || "$target_type" == "pr" ]] || { _print_error "$usage"; return 1; }
	_require_number_arg "$target_number" "$target_type" "$usage" || return 1
	[[ "$request_id" =~ ^perm-[0-9a-f]{16}$ ]] || { _print_error "$usage"; return 1; }
	_require_interactive_root "$usage" || return 1
	local actual_key
	actual_key=$(_approval_private_key_path)
	_require_approval_key "$actual_key" || return 1
	_require_gh_auth || return 1
	slug=$(_resolve_slug_or_fail "$slug" "$usage") || return 1
	_validate_approval_target_kind "$target_type" "$target_number" "$slug" || return 1
	local request_json worker_session
	request_json=$(_fetch_permission_request_json "$target_number" "$slug" "$request_id") || {
		_print_error "Could not find permission request ${request_id} on ${target_type} #${target_number}"
		return 1
	}
	worker_session=$(_permission_request_session "$request_json")
	_validate_permission_request_identity "$request_json" "$target_type" "$target_number" "$slug" "$request_id" || {
		_record_permission_approval_rejection "$_PERMISSION_REQUEST_REJECTED_REASON" "$target_number" "$slug" "$request_id" "" \
			"Permission request was malformed or changed after posting"
		_print_error "Permission request is malformed or changed after posting"
		return 1
	}
	if [[ "$withdraw" -eq 1 ]]; then
		# #aidevops:trust-boundary GH#33330: same root/key/latest-request ceremony
		# as a grant, but the signed payload carries no capabilities. GH#35676:
		# identity alone suffices, so non-grantable requests can be released.
		_confirm_permission_withdrawal "$request_json" "$target_type" "$target_number" "$slug" || return 1
		_permission_request_is_latest "$request_json" "$target_number" "$slug" || {
			_record_permission_approval_rejection "request_superseded" "$target_number" "$slug" "$request_id" \
				"$worker_session" "A newer permission request superseded the request under withdrawal"
			_print_error "A newer permission request exists; review the latest request instead"
			return 1
		}
		_sign_permission_withdrawal "$target_type" "$target_number" "$slug" "$request_id" \
			"$request_json" "$actual_key" "$worker_session"
		return $?
	fi
	_permission_request_is_grantable "$request_json" || {
		_record_permission_approval_rejection "$_PERMISSION_REQUEST_REJECTED_REASON" "$target_number" "$slug" "$request_id" \
			"$worker_session" "Permission request contained non-grantable scope"
		_print_error "Permission request contains a non-grantable capability; release the hold with --withdraw instead"
		return 1
	}
	_confirm_permission_approval "$request_json" "$target_type" "$target_number" "$slug" || return 1
	_permission_request_is_latest "$request_json" "$target_number" "$slug" || {
		_record_permission_approval_rejection "request_superseded" "$target_number" "$slug" "$request_id" \
			"$worker_session" \
			"A newer permission request superseded the request under review"
		_print_error "A newer permission request appeared while approval was pending; review and approve the latest request instead"
		return 1
	}
	_sign_permission_grant "$target_type" "$target_number" "$slug" "$request_id" \
		"$request_json" "$actual_key" "$worker_session"
	return $?
}

# =============================================================================
# GH#35676: batch withdrawal. One root/key/auth ceremony and one WITHDRAW
# confirmation for many stale requests; each request is still preflighted
# (trusted, intact identity, still latest) and signed individually. Grants are
# deliberately not batchable: each grant keeps its own APPROVE review.
# =============================================================================

_permissions_batch_usage() {
	printf 'Usage: %s approve permissions batch --withdraw [--all-blocked] [issue|pr:<number>:perm-<id> ...] [owner/repo]\n' "$(approval_cli_prefix)"
	return 0
}

# Preflight helpers print to stdout only their machine-readable result.
_permissions_batch_warn() {
	local msg="$1"
	_print_warn "$msg" >&2
	return 0
}

# Emit issue:<n>:<latest-request-id> for open issues held by the label.
_permissions_batch_discover_blocked() {
	local slug="$1"
	local number request_json request_id request_rc
	local numbers
	numbers=$(gh issue list --repo "$slug" --state open --label "$_PERMISSION_HOLD_LABEL" \
		--limit 200 --json number --jq '.[].number' 2>/dev/null) || {
		_print_error "Could not list issues labelled needs-maintainer-permissions in ${slug}" >&2
		return 1
	}
	for number in $numbers; do
		request_rc=0
		request_json=$(_fetch_latest_permission_request_json "$number" "$slug") || request_rc=$?
		if [[ "$request_rc" -ne 0 ]]; then
			_permissions_batch_warn "Skipping issue #${number}: no readable trusted permission request (rc=${request_rc})"
			continue
		fi
		request_id=$(jq -r '.request_id // ""' <<<"$request_json" 2>/dev/null || printf '')
		if [[ ! "$request_id" =~ ^perm-[0-9a-f]{16}$ ]]; then
			_permissions_batch_warn "Skipping issue #${number}: latest permission request has no valid request id"
			continue
		fi
		printf 'issue:%s:%s\n' "$number" "$request_id"
	done
	return 0
}

# Preflight one target. Prints the compact request JSON on success.
_permissions_batch_preflight_target() {
	local target_type="$1"
	local target_number="$2"
	local request_id="$3"
	local slug="$4"
	local request_json
	_validate_approval_target_kind "$target_type" "$target_number" "$slug" >/dev/null 2>&1 || {
		_permissions_batch_warn "Skipping ${target_type} #${target_number}: target kind does not match"
		return 1
	}
	request_json=$(_fetch_permission_request_json "$target_number" "$slug" "$request_id") || {
		_permissions_batch_warn "Skipping ${target_type} #${target_number}: request ${request_id} not found in trusted comments"
		return 1
	}
	_validate_permission_request_identity "$request_json" "$target_type" "$target_number" "$slug" "$request_id" || {
		_record_permission_approval_rejection "$_PERMISSION_REQUEST_REJECTED_REASON" "$target_number" "$slug" "$request_id" "" \
			"Permission request was malformed or changed after posting"
		_permissions_batch_warn "Skipping ${target_type} #${target_number}: request ${request_id} is malformed or changed"
		return 1
	}
	_permission_request_is_latest "$request_json" "$target_number" "$slug" || {
		_permissions_batch_warn "Skipping ${target_type} #${target_number}: ${request_id} is not the latest request; review the newer one"
		return 1
	}
	jq -c . <<<"$request_json"
	return 0
}

_permissions_batch_summary_row() {
	local target_type="$1"
	local target_number="$2"
	local request_json="$3"
	jq -r --arg type "$target_type" --arg number "$target_number" '
		"  - \($type) #\($number)  \(.request_id)  session=\(.worker.session // "?")\n"
		+ ([.capabilities[] | "      " + .permission + " via " + (.tool // "?") + ": "
			+ (if ((.patterns // []) | length) == 0 then "(no pattern)" else (.patterns | join(", ")) end)]
			| join("\n"))
	' <<<"$request_json"
	return 0
}

_confirm_permission_batch_withdrawal() {
	local slug="$1"
	local count="$2"
	local confirmation=""
	echo ""
	echo "The ${count} request(s) above will each receive a signed withdrawal in ${slug}."
	echo "No capability is granted. Each issue becomes dispatchable again without its grant;"
	echo "a later worker that needs the same capability must raise a new request."
	echo ""
	printf 'Type WITHDRAW once to confirm all %s withdrawal(s): ' "$count"
	read -r confirmation
	[[ "$confirmation" == "WITHDRAW" ]] || {
		_print_error "Permission batch withdrawal cancelled"
		return 1
	}
	return 0
}

_permissions_batch_parse_specs() {
	local spec="$1"
	[[ "$spec" =~ ^(issue|pr):([0-9]+):(perm-[0-9a-f]{16})$ ]] || return 1
	printf '%s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
	return 0
}

_cmd_permissions_batch() {
	local slug="" withdraw=0 all_blocked=0 spec
	local -a specs=()
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--withdraw) withdraw=1 ;;
		--all-blocked) all_blocked=1 ;;
		issue:* | pr:*) specs+=("$arg") ;;
		*/*) [[ -z "$slug" ]] || { _print_error "Provide only one owner/repo slug"; return 1; }; slug="$arg" ;;
		*) _print_error "Unknown permissions batch argument: $arg"; _permissions_batch_usage; return 1 ;;
		esac
		shift
	done
	[[ "$withdraw" -eq 1 ]] || {
		_print_error "Batch mode only withdraws requests; grants keep the per-request APPROVE review"
		_permissions_batch_usage
		return 1
	}
	[[ "${#specs[@]}" -gt 0 || "$all_blocked" -eq 1 ]] || { _permissions_batch_usage; return 1; }
	for spec in "${specs[@]}"; do
		_permissions_batch_parse_specs "$spec" >/dev/null || { _print_error "Invalid target: $spec"; _permissions_batch_usage; return 1; }
	done
	_require_interactive_root "$(_permissions_batch_usage)" || return 1
	local actual_key
	actual_key=$(_approval_private_key_path)
	_require_approval_key "$actual_key" || return 1
	_require_gh_auth || return 1
	slug=$(_resolve_slug_or_fail "$slug" "$(_permissions_batch_usage)") || return 1
	if [[ "$all_blocked" -eq 1 ]]; then
		local discovered
		discovered=$(_permissions_batch_discover_blocked "$slug") || return 1
		for spec in $discovered; do
			specs+=("$spec")
		done
	fi
	_execute_permissions_batch_withdrawal "$slug" "$actual_key" "${specs[@]}"
	return $?
}

_execute_permissions_batch_withdrawal() {
	local slug="$1"
	local actual_key="$2"
	shift 2
	local spec parsed target_type target_number request_id request_json seen=" " skipped=0
	local -a ready_types=() ready_numbers=() ready_ids=() ready_json=()
	echo ""
	echo "Preflighting $# permission request(s) in ${slug}:"
	for spec in "$@"; do
		parsed=$(_permissions_batch_parse_specs "$spec") || { skipped=$((skipped + 1)); continue; }
		read -r target_type target_number request_id <<<"$parsed"
		# Explicit targets may overlap --all-blocked discovery; keep the first.
		[[ "$seen" != *" ${target_type}:${target_number} "* ]] || continue
		seen="${seen}${target_type}:${target_number} "
		request_json=$(_permissions_batch_preflight_target "$target_type" "$target_number" "$request_id" "$slug") || {
			skipped=$((skipped + 1))
			continue
		}
		_permissions_batch_summary_row "$target_type" "$target_number" "$request_json"
		ready_types+=("$target_type")
		ready_numbers+=("$target_number")
		ready_ids+=("$request_id")
		ready_json+=("$request_json")
	done
	local count="${#ready_ids[@]}"
	if [[ "$count" -eq 0 ]]; then
		_print_error "No withdrawable permission requests (${skipped} skipped)"
		return 1
	fi
	_confirm_permission_batch_withdrawal "$slug" "$count" || return 1
	local index succeeded=0 failed=0 worker_session
	_PERMISSION_BATCH_ACTIVE=1
	for ((index = 0; index < count; index++)); do
		worker_session=$(_permission_request_session "${ready_json[$index]}")
		if _sign_permission_withdrawal "${ready_types[$index]}" "${ready_numbers[$index]}" "$slug" \
			"${ready_ids[$index]}" "${ready_json[$index]}" "$actual_key" "$worker_session"; then
			succeeded=$((succeeded + 1))
		else
			failed=$((failed + 1))
		fi
	done
	_PERMISSION_BATCH_ACTIVE=0
	[[ "$succeeded" -eq 0 ]] || _kick_pulse_after_permission_approval
	if [[ "$failed" -gt 0 || "$skipped" -gt 0 ]]; then
		_print_error "Batch withdrawal: ${succeeded} withdrawn, ${failed} failed, ${skipped} skipped"
		return 1
	fi
	_print_ok "Batch withdrawal: all ${succeeded} request(s) withdrawn; no capability granted"
	return 0
}

# Latest trusted signed decision (grant or withdrawal) for one request. The
# signed payload schema, not the marker, decides how it is interpreted.
_fetch_latest_permission_grant_record() {
	local target_number="$1"
	local slug="$2"
	local request_id="$3"
	# shellcheck source=./dispatch-preflight-read.sh
	source "${BASH_SOURCE[0]%/*}/dispatch-preflight-read.sh"
	local pages comments endpoint
	endpoint=$(_permission_comments_endpoint "$slug" "$target_number")
	pages=$(_dispatch_preflight_read gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	# GH#40722: same masked-association re-attribution as the request lookup.
	comments=$(_trusted_permission_comments_with_write_authors "$pages" "$slug") || return 1
	jq -c --arg marker "$PERMISSION_GRANT_MARKER" --arg withdrawal "$PERMISSION_WITHDRAWAL_MARKER" \
		--arg request "$request_id" '
		[.[] | select((.body // "") | (contains($marker) or contains($withdrawal)) and contains($request))]
		| sort_by(.id) | last // {} | {body: (.body // ""), created_at: (.created_at // ""), updated_at: (.updated_at // .created_at // "")}
	' <<<"$comments"
	return $?
}

_fetch_latest_permission_grant_body() {
	local target_number="$1"
	local slug="$2"
	local request_id="$3"
	local record=""
	record=$(_fetch_latest_permission_grant_record "$target_number" "$slug" "$request_id") || return 1
	jq -r '.body // ""' <<<"$record"
	return $?
}

_validate_permission_withdrawal_payload() {
	local payload="$1"
	local request_json="$2"
	jq -e --argjson request "$request_json" --arg schema "$PERMISSION_WITHDRAWAL_SCHEMA" '
		.schema == $schema
		and .authority == "worker-permissions"
		and .decision == "withdrawn"
		and .target == $request.target
		and .request_id == $request.request_id
		and .request_sha256 == $request.request_sha256
		and .worker == $request.worker
		and (has("capabilities") | not)
		and (has("expires_at") | not)
		and (.issued_at | type == "string")
	' <<<"$payload" >/dev/null || return 1
	python3 - "$payload" <<'PY'
import datetime as dt
import json
import sys

try:
    issued = dt.datetime.fromisoformat(json.loads(sys.argv[1])["issued_at"].replace("Z", "+00:00"))
except (KeyError, TypeError, ValueError, json.JSONDecodeError):
    raise SystemExit(1)
raise SystemExit(0 if issued <= dt.datetime.now(dt.timezone.utc) + dt.timedelta(minutes=5) else 1)
PY
	return $?
}

_permission_grant_time_valid() {
	local payload="$1"
	python3 - "$payload" <<'PY'
import datetime as dt
import json
import sys

try:
    payload = json.loads(sys.argv[1])
    issued = dt.datetime.fromisoformat(payload["issued_at"].replace("Z", "+00:00"))
    expires = dt.datetime.fromisoformat(payload["expires_at"].replace("Z", "+00:00"))
    now = dt.datetime.now(dt.timezone.utc)
except (KeyError, TypeError, ValueError, json.JSONDecodeError):
    raise SystemExit(1)
valid = issued <= now + dt.timedelta(minutes=5) and expires > now and expires > issued
valid = valid and expires - issued <= dt.timedelta(hours=4)
raise SystemExit(0 if valid else 1)
PY
	return $?
}

_validate_permission_grant_payload() {
	local payload="$1"
	local request_json="$2"
	jq -e --argjson request "$request_json" '
		.schema == "aidevops-permission-grant/v1"
		and .authority == "worker-permissions"
		and .target == $request.target
		and .request_id == $request.request_id
		and .request_sha256 == $request.request_sha256
		and .worker == $request.worker
		and .capabilities == $request.capabilities
	' <<<"$payload" >/dev/null || return 1
	_permission_grant_time_valid "$payload"
	return $?
}

_permission_response_payload_matches_request() {
	local payload="$1"
	local request_json="$2"
	local grantable="$3"
	local schema=""
	schema=$(jq -r '.schema // ""' <<<"$payload" 2>/dev/null) || return 1
	if [[ "$schema" == "$PERMISSION_WITHDRAWAL_SCHEMA" ]]; then
		_validate_permission_withdrawal_payload "$payload" "$request_json"
		return $?
	fi
	[[ "$grantable" -eq 1 ]] || return 1
	_validate_permission_grant_payload "$payload" "$request_json"
	return $?
}

cmd_verify_permissions() {
	local target_type="${1:-}"
	local target_number="${2:-}"
	local slug="${3:-}"
	local expected_request="${4:-}" expected_session="${5:-}" expected_branch="${6:-}" expected_worktree="${7:-}"
	local usage="Usage: aidevops approve verify-permissions issue|pr <number> [owner/repo] [request session branch worktree-sha256]"
	[[ "$target_type" == "$_PERMISSION_TARGET_ISSUE" || "$target_type" == "pr" ]] || { printf 'MALFORMED_APPROVAL\n'; return 5; }
	_require_number_arg "$target_number" "$target_type" "$usage" >/dev/null 2>&1 || { printf 'MALFORMED_APPROVAL\n'; return 5; }
	slug=$(_resolve_slug_or_fail "$slug" "$usage") || { printf 'API_ERROR\n'; return 6; }
	local request_json request_id grant_body payload request_rc=0
	request_json=$(_fetch_latest_permission_request_json "$target_number" "$slug") || request_rc=$?
	case "$request_rc" in
	0) ;;
	1) printf 'NO_REQUEST\n'; return 1 ;;
	2) printf 'API_ERROR\n'; return 6 ;;
	*) printf 'MALFORMED_REQUEST\n'; return 5 ;;
	esac
	request_id=$(jq -r '.request_id // ""' \
		<<<"$request_json")
	_validate_permission_request_identity "$request_json" "$target_type" "$target_number" "$slug" "$request_id" || {
		printf 'MALFORMED_REQUEST\n'
		return 5
	}
	# GH#35676: a non-grantable request can only ever be withdrawn; without a
	# withdrawal it keeps the historical MALFORMED_REQUEST (blocking) result.
	local grantable=1
	_permission_request_is_grantable "$request_json" || grantable=0
	local grant_record="" grant_created_at="" grant_updated_at="" verify_rc=0
	grant_record=$(_fetch_latest_permission_grant_record "$target_number" "$slug" "$request_id") || { printf 'API_ERROR\n'; return 6; }
	grant_body=$(jq -r '.body // ""' <<<"$grant_record")
	grant_created_at=$(jq -r '.created_at // ""' <<<"$grant_record")
	grant_updated_at=$(jq -r '.updated_at // ""' <<<"$grant_record")
	if [[ -z "$grant_body" ]]; then
		[[ "$grantable" -eq 1 ]] || { printf 'MALFORMED_REQUEST\n'; return 5; }
		printf 'NO_APPROVAL\n'
		return 1
	fi
	[[ -f "$APPROVAL_PUB" ]] || { printf 'NO_KEY\n'; return 2; }
	payload=$(_extract_fenced_block "$grant_body" 1)
	_verify_comment_signature "$grant_body" "$APPROVAL_PUB" verify "$grant_created_at" "$grant_updated_at" || verify_rc=$?
	if [[ "$verify_rc" -ne 0 ]]; then
		# #aidevops:trust-boundary — embedded-key integrity is diagnostic only.
		# Never mask a PQ policy/signature failure (rc 2) as UNVERIFIABLE_SIGNER.
		if [[ "$verify_rc" -ne 2 ]] && _verify_comment_signature "$grant_body" "$APPROVAL_PUB" integrity &&
			_permission_response_payload_matches_request "$payload" "$request_json" "$grantable"; then
			printf 'UNVERIFIABLE_SIGNER\n'
			return 8
		fi
		printf 'MALFORMED_APPROVAL\n'
		return 5
	fi
	# #aidevops:trust-boundary GH#33330: WITHDRAWN never yields VERIFIED and
	# never authorizes capabilities; it only releases this request's hold.
	if [[ "$(jq -r '.schema // ""' <<<"$payload" 2>/dev/null)" == "$PERMISSION_WITHDRAWAL_SCHEMA" ]]; then
		_validate_permission_withdrawal_payload "$payload" "$request_json" || { printf 'MALFORMED_APPROVAL\n'; return 5; }
		printf 'WITHDRAWN\n'
		return 1
	fi
	# #aidevops:trust-boundary GH#35676: a signed grant over non-grantable
	# scope is never honoured, even if one was somehow posted.
	[[ "$grantable" -eq 1 ]] || { printf 'MALFORMED_REQUEST\n'; return 5; }
	_validate_permission_grant_payload "$payload" "$request_json" || { printf 'STALE_APPROVAL\n'; return 4; }
	# aidevops:trust-boundary -- bind resumes to the verified signed payload,
	# never merely any approval on the issue or an unsigned local marker.
	if [[ -n "$expected_request$expected_session$expected_branch$expected_worktree" ]]; then
		jq -e --arg request "$expected_request" --arg session "$expected_session" \
			--arg branch "$expected_branch" --arg worktree "$expected_worktree" '
			.request_id == $request and .worker.session == $session
			and .worker.branch == $branch and .worker.worktree_sha256 == $worktree
		' <<<"$payload" >/dev/null || {
			printf 'BINDING_MISMATCH\n'
			return 4
		}
	fi
	printf 'VERIFIED\n'
	return 0
}
