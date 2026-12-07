#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

readonly PERMISSION_REQUEST_MARKER="<!-- aidevops-permission-request -->"
readonly PERMISSION_REQUEST_SCHEMA="aidevops-permission-request/v1"
readonly PERMISSION_BLOCKER_STATUS="blocked"
readonly PERMISSION_BLOCKER_TRUE="true"
readonly PERMISSION_PERSISTENCE_FAILED_EVENT="permission_request_persistence_failed"
# GH#35128: exit status of `request` when the capture is an owned temp-dir recovery.
readonly PERMISSION_OWNED_RECOVERY_RC=3
readonly PERMISSION_EXTERNAL_DIRECTORY="external_directory"

permission_persistence_attempts() {
	local attempts="${AIDEVOPS_PERMISSION_PERSISTENCE_ATTEMPTS:-3}"
	[[ "$attempts" =~ ^[1-9][0-9]*$ ]] || attempts=3
	printf '%s\n' "$attempts"
	return 0
}

permission_persistence_retry_delay() {
	local delay="${AIDEVOPS_PERMISSION_PERSISTENCE_RETRY_DELAY:-1}"
	[[ "$delay" =~ ^[0-9]+$ ]] || delay=1
	printf '%s\n' "$delay"
	return 0
}

permission_record_blocker() {
	local event="$1"
	local status="$2"
	local reason="$3"
	local blocking="$4"
	local issue_number="$5"
	local repo_slug="$6"
	local session_key="$7"
	local request_id="${8:-}"
	local detail="${9:-}"
	local permission="${10:-}"
	local tool="${11:-}"
	local risk_level="${12:-}"
	local grantable="${13:-}"
	local logger="${SCRIPT_DIR}/worker-blocker-log.mjs"
	[[ -f "$logger" ]] || return 0
	command -v node >/dev/null 2>&1 || return 0
	local blocker_args=(append
		--event "$event"
		--status "$status"
		--reason "$reason"
		--blocking "$blocking"
		--source "worker-permission-helper"
		--issue-number "$issue_number"
		--repo-slug "$repo_slug"
		--session-key "$session_key"
		--request-id "$request_id"
		--permission "$permission"
		--tool "$tool"
		--risk-level "$risk_level"
		--detail "$detail")
	[[ -z "$grantable" ]] || blocker_args+=(--grantable "$grantable")
	node "$logger" "${blocker_args[@]}" >/dev/null 2>&1 || true
	return 0
}

permission_sha256() {
	local source_file="$1"
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$source_file" | awk '{print $1}'
	else
		sha256sum "$source_file" | awk '{print $1}'
	fi
	return 0
}

permission_sha256_text() {
	local value="$1"
	local source_file
	source_file=$(mktemp)
	printf '%s' "$value" >"$source_file"
	permission_sha256 "$source_file"
	rm -f "$source_file"
	return 0
}

permission_validate_capture() {
	local capture_file="$1"
	local issue_number="$2"
	local repo_slug="$3"
	jq -e --arg issue "$issue_number" --arg repo "$repo_slug" '
		def is_array: type == "array";
		def is_string: type == "string";
		.schema == "aidevops-permission-capture/v1"
		and .issue == $issue
		and (.repo | ascii_downcase) == ($repo | ascii_downcase)
		and (.requests | is_array and length > 0 and length <= 20)
		and all(.requests[];
			(.permission | is_string and length > 0 and length <= 100)
			and (.patterns | is_array and length <= 20)
			and all(.patterns[]; is_string and length <= 500)
			and (.risk.level as $level | ["low", "medium", "high", "critical"] | index($level) != null)
			and (.risk.grantable | type == "boolean")
			and ((.concrete_device_targets // []) | is_array and length <= 20)
			and all((.concrete_device_targets // [])[];
				is_string and test("^/dev/(null|stdin|stdout|stderr|fd/[0-9]+|u?random|tty[0-9]*|[shv]d[a-z][0-9]*|nvme[0-9]+n[0-9]+(p[0-9]+)?)$"))
		)
		and all(.requests[];
			all((.patterns[]?), .intent;
				(test("^/(Users|home)/[^/]+/") | not)
				and (test("(?i)(api[_-]?key|token|secret|password|authorization)[[:space:]]*[:=][[:space:]]*(?!\\[REDACTED\\])[^[:space:],;]+") | not)
			)
		)
	' "$capture_file" >/dev/null
	return $?
}

# Summarize validated requests without exposing patterns, intent, or raw tool
# metadata. Counts retain multiplicity while scalar fields stay schema-safe.
permission_blocker_capability_json() {
	local capture_file="$1"
	jq -c --slurpfile policy "${SCRIPT_DIR}/../configs/worker-permission-policy.json" '
		def counted:
			map(strings | select(length > 0))
			| sort
			| group_by(.)
			| map(.[0] + if length > 1 then "×\(length)" else "" end)
			| join(",")
			| .[0:100];
		.requests as $requests
		| {
			permission: ([$requests[].permission] | counted),
			tool: ([$requests[].tool // ""] | counted),
			risk_level: (["critical", "high", "medium", "low"]
				| map(. as $level | select(any($requests[]; .risk.level == $level)))
				| .[0]),
			grantable: all($requests[];
				.risk.grantable == true
				and (.permission as $permission | $policy[0].pattern_capable_permissions | index($permission) != null))
		}
	' "$capture_file"
	return $?
}

# GH#35128: True when every captured request is an external_directory access to
# a scratch/temp path (not a repo, credential, or secret location). Such requests
# are redirected to AIDEVOPS_TEMP_DIR instead of a maintainer hold.
# GH#35676: bash and read on tmp/temp paths are included. Such paths are
# ephemeral and a grant binds to one expired session/worktree, so a hold could
# never be usefully approved; owned recovery grants nothing and redispatches.
# Caches are excluded for bash/read: they hold real dependency content and keep
# the node_modules provisioning route and maintainer hold.
# GH#38567: bash/read on OS-owned binary directories (/bin, /sbin, /usr/bin,
# /usr/sbin, and GH#42048 NixOS /run/current-system/sw/bin) are owned recovery
# too. They come from an inline restricted PATH in a bash command (GH#38523);
# those binaries already run via PATH, so the worker is told to set PATH inside
# a worktree script. Nothing is granted. User-writable bin dirs (/usr/local/bin,
# /opt/homebrew/bin) remain excluded.
# GH#40719: bash/read on /dev/* and /proc/* pseudo-paths (usually a 2>/dev/null
# redirect or a system probe) are owned recovery too; never for write/edit.
permission_capture_is_temp_write_recovery() {
	local capture_file="$1"
	jq -e --arg perm "$PERMISSION_EXTERNAL_DIRECTORY" '
		def unsafe:
			test("(^|/)([.]ssh|[.]gnupg|[.]aws|[.]git|[.]env[^/]*|credentials[^/]*|secrets?)(/|$)|[.][.]");
		def scratch:
			test("(^|/)(tmp|temp|[.]cache)(/|$)") and (unsafe | not);
		def system_bin:
			test("^/(usr/|run/current-system/sw/)?s?bin(/[*]{1,2})?$");
		def pseudo_fs:
			test("^/(dev|proc)(/[^/]+)*/?$") and (unsafe | not);
		def ephemeral:
			(test("(^|/)(tmp|temp)(/|$)") and (test("/node_modules(/|$)") | not) and (unsafe | not))
			or system_bin
			or pseudo_fs;
		(.requests | length > 0)
		and all(.requests[];
			.permission == $perm
			and (.patterns | length > 0)
			and (
				((.tool // "" | test("^(write|edit)$")) and all(.patterns[]; scratch))
				or ((.tool // "" | test("^(bash|read)$")) and all(.patterns[]; ephemeral))
			)
		)
	' "$capture_file" >/dev/null 2>&1
	return $?
}

permission_changed_files_json() {
	local work_dir="$1"
	if [[ -z "$work_dir" || ! -d "$work_dir" ]]; then
		printf '[]\n'
		return 0
	fi
	local status_output=""
	if ! status_output=$(git -C "$work_dir" status --short 2>/dev/null); then
		printf '[]\n'
		return 0
	fi
	printf '%s\n' "$status_output" |
		jq -Rsc 'split("\n") | map(select(length >= 4) | .[3:]) | map(select(length > 0)) | .[:20]'
	return 0
}

permission_issue_resume_json() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_json=""
	issue_json=$(gh_issue_view "$issue_number" --repo "$repo_slug" --json labels 2>/dev/null) || {
		printf '{"auto_dispatch":false}\n'
		return 0
	}
	jq -c '{auto_dispatch: ((.labels // []) | map(.name) | index("auto-dispatch") != null)}' <<<"$issue_json"
	return 0
}

permission_build_envelope() {
	local capture_file="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local session_key="$4"
	local work_dir="$5"
	local resume_json="${6:-}"
	[[ -n "$resume_json" ]] || resume_json='{"auto_dispatch":false}'
	local changed_files branch worktree_digest created_at base_file digest request_id
	changed_files=$(permission_changed_files_json "$work_dir")
	branch=$(git -C "$work_dir" branch --show-current 2>/dev/null || true)
	worktree_digest=$(permission_sha256_text "$work_dir")
	created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	base_file=$(mktemp)
	jq -cS \
		--arg schema "$PERMISSION_REQUEST_SCHEMA" \
		--arg issue "$issue_number" \
		--arg repo "$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')" \
		--arg session "$session_key" \
		--arg branch "$branch" \
		--arg worktree_digest "$worktree_digest" \
		--arg created "$created_at" \
		--argjson changed "$changed_files" \
		--argjson resume "$resume_json" '
		{
			schema: $schema,
			target: {kind: "issue", repository: $repo, number: ($issue | tonumber)},
			worker: {session: $session, branch: $branch, worktree_sha256: $worktree_digest},
			context: {
				stage: "worker tool execution",
				changed_files: $changed,
				alternatives: "The worker was unable to continue within its current permission boundary.",
				resume_auto_dispatch: $resume.auto_dispatch
			},
			capabilities: [.requests[] | {
				permission, patterns, tool, intent, risk,
				concrete_device_targets: (.concrete_device_targets // []),
				opencode: {request_id: .opencode.request_id, session_id: .opencode.session_id}
			}],
			created_at: $created
		}
	' "$capture_file" >"$base_file"
	digest=$(permission_sha256 "$base_file")
	request_id="perm-${digest:0:16}"
	jq -cS --arg id "$request_id" --arg digest "$digest" \
		'. + {request_id: $id, request_sha256: $digest}' "$base_file"
	rm -f "$base_file"
	return 0
}

permission_request_already_posted() {
	local issue_number="$1"
	local repo_slug="$2"
	local request_id="$3"
	gh api "repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" --paginate \
		--jq "[.[] | select((.body // \"\") | contains(\"${PERMISSION_REQUEST_MARKER}\") and contains(\"${request_id}\"))] | length" \
		2>/dev/null | awk '$1 > 0 { found=1 } END { exit(found ? 0 : 1) }'
	return $?
}

permission_issue_has_block() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_json=""
	issue_json=$(gh_issue_view "$issue_number" --repo "$repo_slug" --json labels 2>/dev/null) || return 1
	jq -e '
		([.labels[]?.name] | index("needs-maintainer-permissions") != null)
		and ([.labels[]?.name] | index("status:blocked") != null)
	' <<<"$issue_json" >/dev/null 2>&1
	return $?
}

permission_render_capabilities() {
	local envelope_file="$1"
	jq -r --arg perm "$PERMISSION_EXTERNAL_DIRECTORY" '.capabilities[] |
		def safe: gsub("<"; "&lt;") | gsub(">"; "&gt;");
		def avoidable_tool_bin_read:
			.permission == $perm
			and .tool == "read"
			and any(.patterns[]?; test("/[.](bun|qlty)/bin/[*][*]?$|/[.]local/bin/[*][*]?$"));
		"- **" + .permission + "** via `" + .tool + "` — "
		+ (if (.patterns | length) == 0 then "(no pattern supplied)" else (.patterns | map(tojson | safe) | join(", ")) end)
		+ (if .permission == $perm and any(.patterns[]?; startswith("/dev/"))
			then "\n  - Concrete device targets: " + (if ((.concrete_device_targets // []) | length) == 0 then "(not recorded)"
			else (.concrete_device_targets | map(select(test("^/dev/(null|stdin|stdout|stderr|fd/[0-9]+|u?random|tty[0-9]*|[shv]d[a-z][0-9]*|nvme[0-9]+n[0-9]+(p[0-9]+)?)$"))) | map(tojson) | join(", ")) end)
			else "" end)
		+ "\n  - Reason: " + (if .intent == "" then "No additional model rationale was available." else (.intent | safe) end)
		+ "\n  - Risk: **" + .risk.level + "** — " + (.risk.reason | safe)
		+ (if avoidable_tool_bin_read then "\n  - Recovery: Routine tool discovery should use `command -v TOOL`, `TOOL --version`, or a repository wrapper instead of reading the install directory." else "" end)
		+ (if .permission == $perm and .tool == "read"
			and (.patterns | length > 0) and all(.patterns[]; contains("/node_modules/"))
			then "\n  - Owned recovery: The AI controller should evaluate bounded in-worktree dependency provisioning (`reference/dispatch-blockers.md`). This is a candidate, not permission to read or copy the requested external path. Preserve this request, branch, PR and session; prove the original process terminal or transfer ownership before provisioning. The current signed permission-history contract has no unsigned supersession path: retain the hold and route this exact checkpoint to the existing AI brief owner/coordinator. Never retry the denied tool, clear the hold, or launch a replacement worker under an implied grant."
			else "" end)
		+ (if .risk.grantable then "" else "\n  - **Not grantable:** sensitive scope requires an alternative approach." end)' \
		"$envelope_file"
	return $?
}

#######################################
# GH#34040: Render commit durability from runtime evidence. Preservation is
# claimed only for a pushed branch or a verified recovery bundle.
# Args: $1=durability token from the headless runtime (may be empty)
#######################################
permission_durability_text() {
	local durability="$1"
	local value="${durability#*:}"
	local home_label='~'
	value="${value//\`/}"
	value="${value//$'\n'/ }"
	if [[ -n "${HOME:-}" && "$value" == "${HOME}/"* ]]; then
		value="${home_label}${value#"${HOME}"}"
	fi
	case "$durability" in
	none)
		printf '%s\n' "**Commit durability:** no unpushed commits were present."
		;;
	pushed:?*)
		printf '%s\n' "**Commit durability:** committed work is pushed to \`origin/${value}\`."
		;;
	bundle:?*)
		printf '%s\n' "**Commit durability:** the branch push failed; unpushed commits are in a verified recovery bundle at \`${value}\`."
		;;
	work_lost)
		printf '%s\n' "**Commit durability: work_lost** — unpushed commits could not be pushed or bundled and are not durably preserved."
		;;
	*)
		printf '%s\n' "**Commit durability:** not verified by the runtime; do not assume unpushed commits survive worktree cleanup."
		;;
	esac
	return 0
}

permission_approval_text() {
	local capture_file="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local approve_cli
	approve_cli=$(approval_cli_prefix)
	if [[ "$(permission_blocker_capability_json "$capture_file" | jq -r '.grantable')" == "$PERMISSION_BLOCKER_TRUE" ]]; then
		printf '%s\n' "Review the exact scope above, then run:

    ${approve_cli} approve permissions issue ${issue_number} ${repo_slug} --request REQUEST_ID

This signs only the listed capabilities for this issue. It does not approve the issue scope, clear needs-maintainer-review, or authorize merge/release.

Stale-session policy: a request does not become approved when its worker exits. Keep broad home, private-temp and /proc requests held; do not auto-withdraw or consume retries on an unsigned replacement session. Surface the request for a signed withdrawal after preserving its branch/PR checkpoint.

To decline instead (for example, the requesting session has ended), sign a withdrawal that grants nothing and lets dispatch resume without this capability:

    ${approve_cli} approve permissions issue ${issue_number} ${repo_slug} --request REQUEST_ID --withdraw"
	else
		printf '%s\n' "permission_non_grantable: this request cannot be represented as a scoped maintainer grant. For task denials, the owning agent's static subagent allowlist/routing must be corrected; signing a permission grant cannot override it. Other non-grantable capabilities require an authorized alternative, not a signature.

If this request holds dispatch, release it with a signed withdrawal that grants nothing:

    ${approve_cli} approve permissions issue ${issue_number} ${repo_slug} --request REQUEST_ID --withdraw"
	fi
	return 0
}

permission_post_request() {
	local capture_file="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local session_key="$4"
	local work_dir="$5"
	local durability="${6:-}"
	local envelope_file comment_file request_id capability_text changed_text branch resume_json target worker_session
	local durability_text="" approval_text heading="Maintainer permission required"
	approval_text=$(permission_approval_text "$capture_file" "$issue_number" "$repo_slug") || return 1
	[[ "$approval_text" != permission_non_grantable:* ]] || heading="Non-grantable permission blocker"
	durability_text=$(permission_durability_text "$durability")
	envelope_file=$(mktemp)
	comment_file=$(mktemp)
	resume_json=$(permission_issue_resume_json "$issue_number" "$repo_slug")
	permission_build_envelope "$capture_file" "$issue_number" "$repo_slug" "$session_key" "$work_dir" "$resume_json" >"$envelope_file"
	request_id=$(jq -r '.request_id' "$envelope_file")
	approval_text="${approval_text//REQUEST_ID/$request_id}"
	if permission_request_already_posted "$issue_number" "$repo_slug" "$request_id"; then
		rm -f "$envelope_file" "$comment_file"
		printf '%s\n' "$request_id"
		return 0
	fi
	if ! capability_text=$(permission_render_capabilities "$envelope_file"); then
		rm -f "$envelope_file" "$comment_file"
		return 1
	fi
	if [[ -z "$capability_text" ]]; then
		rm -f "$envelope_file" "$comment_file"
		return 1
	fi
	changed_text=$(jq -r 'if (.context.changed_files | length) == 0 then "- No uncommitted repository files detected." else (.context.changed_files[] | "- " + tojson) end' "$envelope_file")
	branch=$(jq -r '(.worker.branch // "") | tojson' "$envelope_file")
	target=$(jq -r '.target.repository + "#" + (.target.number | tostring)' "$envelope_file")
	worker_session=$(jq -r '.worker.session // "not available"' "$envelope_file")
	cat >"$comment_file" <<EOF
${PERMISSION_REQUEST_MARKER}
## ${heading}

Background work paused instead of waiting indefinitely for an unavailable interactive permission response.

**Request:** ${request_id}

**Target:** \`${target}\`

**Worker session:** \`${worker_session}\`

**Worker stage:** tool execution

**Branch:** ${branch:-not available}

### Requested capabilities

${capability_text}

### Preserved work context

${changed_text}

${durability_text}

Paths are home/worktree-normalized, credential-like values are redacted, and raw tool metadata is intentionally omitted.

### Approval

${approval_text}

~~~json
$(jq . "$envelope_file")
~~~
EOF
	local attempt=1 attempts delay
	attempts=$(permission_persistence_attempts)
	delay=$(permission_persistence_retry_delay)
	while ! gh_issue_comment "$issue_number" --repo "$repo_slug" --body-file "$comment_file" >/dev/null; do
		# A timed-out write may still have reached GitHub. Verify before retrying so
		# request-specific evidence remains exactly-once.
		if permission_request_already_posted "$issue_number" "$repo_slug" "$request_id"; then
			break
		fi
		if [[ "$attempt" -ge "$attempts" ]]; then
			rm -f "$envelope_file" "$comment_file"
			return 1
		fi
		attempt=$((attempt + 1))
		[[ "$delay" -eq 0 ]] || sleep "$delay"
	done
	rm -f "$envelope_file" "$comment_file"
	printf '%s\n' "$request_id"
	return 0
}

permission_apply_block() {
	local issue_number="$1"
	local repo_slug="$2"
	local attempt=1 attempts delay
	attempts=$(permission_persistence_attempts)
	delay=$(permission_persistence_retry_delay)
	permission_issue_has_block "$issue_number" "$repo_slug" && return 0
	while true; do
		if gh_issue_edit_safe "$issue_number" --repo "$repo_slug" \
			--add-label "needs-maintainer-permissions" \
			--add-label "status:blocked" \
			--remove-label "status:available" \
			--remove-label "status:queued" \
			--remove-label "status:claimed" \
			--remove-label "status:in-progress" \
			--remove-label "status:in-review" >/dev/null; then
			return 0
		fi
		# Re-read after an ambiguous failure. A successful first write must not be
		# repeated merely because the response was lost.
		permission_issue_has_block "$issue_number" "$repo_slug" && return 0
		[[ "$attempt" -lt "$attempts" ]] || return 1
		attempt=$((attempt + 1))
		[[ "$delay" -eq 0 ]] || sleep "$delay"
	done
}

readonly PERMISSION_CANONICAL_REDIRECT_RC=3
readonly PERMISSION_CANONICAL_REDIRECT_TEXT="Canonical checkouts are not grantable to workers. Read the same tracked path in your own worktree; install dependencies worktree-locally."

# Succeeds when every captured pattern targets a registered canonical checkout
# path from repos.json (GH#35139). Patterns are home-sanitized (~/...) in the
# capture, so both sides are normalized to ~-relative form before comparing.
permission_targets_canonical_checkout() {
	local capture_file="$1"
	local repos_file="${AIDEVOPS_REPOS_FILE:-${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}}"
	[[ -f "$repos_file" ]] || return 1
	jq -e -n --arg home "$HOME" --slurpfile repos "$repos_file" --slurpfile capture "$capture_file" '
		def norm: sub("^" + $home; "~") | sub("/(\\*+)?$"; "") | sub("/\\*+$"; "");
		def canon: [($repos[0].initialized_repos // [])[] | .path | strings | norm | select(length > 1)];
		canon as $roots
		| [$capture[0].requests[].patterns[]?] as $patterns
		| ($patterns | length) > 0
		and all($patterns[]; . as $p | ($p | norm) as $n
			| ($n | contains("/../") | not)
			and any($roots[]; . as $r | $n == $r or ($n | startswith($r + "/"))))
	' >/dev/null 2>&1
	return $?
}

permission_write_pending_marker() {
	local work_dir="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local session_key="$4"
	local request_id="$5"
	[[ -n "$work_dir" && -d "$work_dir" ]] || return 0
	local git_dir="" pending_file=""
	if ! git_dir=$(git -C "$work_dir" rev-parse --absolute-git-dir 2>/dev/null); then
		permission_record_blocker "$PERMISSION_PERSISTENCE_FAILED_EVENT" "$PERMISSION_BLOCKER_STATUS" \
			"git_directory_lookup_failed" "$PERMISSION_BLOCKER_TRUE" "$issue_number" "$repo_slug" "$session_key" "$request_id" \
			"Permission pending marker location could not be resolved"
		return 1
	fi
	pending_file="${git_dir}/aidevops-permission-pending"
	if ! jq -cn --arg request "$request_id" --arg issue "$issue_number" --arg session "$session_key" \
		'{request_id: $request, issue: ($issue | tonumber), session: $session}' >"$pending_file"; then
		permission_record_blocker "$PERMISSION_PERSISTENCE_FAILED_EVENT" "$PERMISSION_BLOCKER_STATUS" \
			"pending_marker_write_failed" "$PERMISSION_BLOCKER_TRUE" "$issue_number" "$repo_slug" "$session_key" "$request_id" \
			"Permission pending marker could not be persisted"
		return 1
	fi
	return 0
}

cmd_request() {
	local capture_file="" issue_number="" repo_slug="" session_key="" work_dir="" durability=""
	local request_id="" capability_json="" permission="" tool="" risk_level="" grantable=""
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--file)
			capture_file="${2:-}"
			shift 2
			;;
		--issue)
			issue_number="${2:-}"
			shift 2
			;;
		--repo)
			repo_slug="${2:-}"
			shift 2
			;;
		--session)
			session_key="${2:-}"
			shift 2
			;;
		--work-dir)
			work_dir="${2:-}"
			shift 2
			;;
		--durability)
			durability="${2:-}"
			shift 2
			;;
		*)
			printf 'Unknown option: %s\n' "$arg" >&2
			return 1
			;;
		esac
	done
	[[ -f "$capture_file" && "$issue_number" =~ ^[0-9]+$ && "$repo_slug" == */* ]] || return 1
	if ! permission_validate_capture "$capture_file" "$issue_number" "$repo_slug"; then
		permission_record_blocker "$PERMISSION_PERSISTENCE_FAILED_EVENT" "$PERMISSION_BLOCKER_STATUS" \
			"capture_validation_failed" "$PERMISSION_BLOCKER_TRUE" "$issue_number" "$repo_slug" "$session_key" "" \
			"Captured permission request failed validation"
		return 1
	fi
	if permission_targets_canonical_checkout "$capture_file"; then
		permission_record_blocker "permission_request_redirected" "redirected" \
			"canonical_checkout_redirect" "false" "$issue_number" "$repo_slug" "$session_key" "" \
			"$PERMISSION_CANONICAL_REDIRECT_TEXT"
		printf '%s\n' "$PERMISSION_CANONICAL_REDIRECT_TEXT"
		return "$PERMISSION_CANONICAL_REDIRECT_RC"
	fi
	capability_json="$(permission_blocker_capability_json "$capture_file")" || return 1
	if permission_capture_is_temp_write_recovery "$capture_file"; then
		permission_record_blocker "permission_temp_dir_recovery" "recovering" \
			"use_aidevops_temp_dir" "false" "$issue_number" "$repo_slug" "$session_key" "" \
			"Temp/scratch access redirected to AIDEVOPS_TEMP_DIR; no maintainer approval requested" \
			"$PERMISSION_EXTERNAL_DIRECTORY" "$(jq -r '.tool' <<<"$capability_json")" \
			"$(jq -r '.risk_level' <<<"$capability_json")" "false"
		# shellcheck disable=SC2016 # Markdown backticks are intentional literals.
		printf '%s\n' 'Recovery: use `AIDEVOPS_TEMP_DIR` (default `$HOME/.aidevops/.agent-workspace/tmp`) for temp artifacts, and set PATH or stub directories inside a worktree script instead of naming absolute paths in bash commands; drop shell redirects such as `2>/dev/null` and do not probe `/proc`. The requested path is not granted; no needs-maintainer-permissions hold applied.'
		return "$PERMISSION_OWNED_RECOVERY_RC"
	fi
	permission="$(jq -r '.permission' <<<"$capability_json")"
	tool="$(jq -r '.tool' <<<"$capability_json")"
	risk_level="$(jq -r '.risk_level' <<<"$capability_json")"
	grantable="$(jq -r '.grantable' <<<"$capability_json")"
	if [[ "$grantable" != "true" ]]; then
		permission_post_request "$capture_file" "$issue_number" "$repo_slug" "$session_key" "$work_dir" "$durability" >/dev/null || return 1
		permission_record_blocker "permission_request_non_grantable" "$PERMISSION_BLOCKER_STATUS" \
			"permission_non_grantable" "$PERMISSION_BLOCKER_TRUE" "$issue_number" "$repo_slug" "$session_key" "" \
			"Permission request is not grantable; task denials require owning agent allowlist/routing correction" \
			"$permission" "$tool" "$risk_level" "$grantable"
		return 1
	fi
	if ! request_id=$(permission_post_request "$capture_file" "$issue_number" "$repo_slug" "$session_key" "$work_dir" "$durability"); then
		permission_record_blocker "$PERMISSION_PERSISTENCE_FAILED_EVENT" "$PERMISSION_BLOCKER_STATUS" \
			"github_request_comment_failed" "$PERMISSION_BLOCKER_TRUE" "$issue_number" "$repo_slug" "$session_key" "" \
			"Maintainer permission request comment could not be persisted"
		return 1
	fi
	if ! permission_apply_block "$issue_number" "$repo_slug"; then
		permission_record_blocker "$PERMISSION_PERSISTENCE_FAILED_EVENT" "$PERMISSION_BLOCKER_STATUS" \
			"github_block_label_failed" "$PERMISSION_BLOCKER_TRUE" "$issue_number" "$repo_slug" "$session_key" "$request_id" \
			"Maintainer permission blocker label could not be persisted"
		return 1
	fi
	permission_write_pending_marker "$work_dir" "$issue_number" "$repo_slug" "$session_key" "$request_id" || return 1
	permission_record_blocker "permission_awaiting_approval" "$PERMISSION_BLOCKER_STATUS" \
		"needs_maintainer_permissions" "$PERMISSION_BLOCKER_TRUE" "$issue_number" "$repo_slug" "$session_key" "$request_id" \
		"Worker paused until the exact scoped permission request is approved" \
		"$permission" "$tool" "$risk_level" "$grantable"
	return 0
}

cmd_block() {
	local issue_number="" repo_slug=""
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--issue)
			issue_number="${2:-}"
			shift 2
			;;
		--repo)
			repo_slug="${2:-}"
			shift 2
			;;
		*)
			printf 'Unknown option: %s\n' "$arg" >&2
			return 1
			;;
		esac
	done
	[[ "$issue_number" =~ ^[0-9]+$ && "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	permission_apply_block "$issue_number" "$repo_slug"
	return $?
}

main() {
	local command="${1:-help}"
	shift 2>/dev/null || true
	case "$command" in
	request) cmd_request "$@" ;;
	block) cmd_block "$@" ;;
	*)
		printf '%s\n' \
			'Usage: worker-permission-helper.sh request --file FILE --issue N --repo OWNER/REPO --session KEY --work-dir PATH [--durability TOKEN]' \
			'       worker-permission-helper.sh block --issue N --repo OWNER/REPO' >&2
		return 1
		;;
	esac
	return $?
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
