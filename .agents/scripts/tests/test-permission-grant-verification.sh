#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

ORIGINAL_HOME="$HOME"
TEST_ROOT=$(mktemp -d)
export HOME="${TEST_ROOT}/home"
mkdir -p "$HOME/.aidevops/approval-keys/private" "$TEST_ROOT/bin"
trap 'rm -rf "$TEST_ROOT"; export HOME="$ORIGINAL_HOME"' EXIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../approval-helper.sh
source "${SCRIPT_DIR}/approval-helper.sh"

ssh-keygen -t ed25519 -N '' -q -f "$APPROVAL_KEY"
cp "${APPROVAL_KEY}.pub" "$APPROVAL_PUB"

resume_worktree="${TEST_ROOT}/preserved worker"
git init -q --initial-branch=feature/auto-gh123 --separate-git-dir="${TEST_ROOT}/worker-git" "$resume_worktree"
git -C "$resume_worktree" remote add origin https://github.com/owner/repo.git
resume_digest=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$resume_worktree")
request_base=$(jq -cnS --arg worktree "$resume_digest" '{
  schema: "aidevops-permission-request/v1",
  target: {kind: "issue", repository: "owner/repo", number: 123},
  worker: {session: "manual-cli-123-100", branch: "feature/auto-gh123", worktree_sha256: $worktree},
  context: {stage: "worker tool execution", changed_files: [], alternatives: "none", resume_auto_dispatch: true},
  capabilities: [{
    permission: "external_directory",
    patterns: ["~/.cache/opencode/node_modules/@opencode-ai/sdk/**"],
    tool: "read",
    intent: "Inspect generated SDK declarations",
    risk: {level: "medium", grantable: true, reason: "external boundary"},
    opencode: {request_id: "oc-1", session_id: "ses-1"}
  }],
  created_at: "2026-07-14T00:00:00Z"
}')
request_digest=$(_permission_request_digest "$request_base")
request_id="perm-${request_digest:0:16}"
request_json=$(jq -cS --arg id "$request_id" --arg digest "$request_digest" \
  '. + {request_id: $id, request_sha256: $digest}' <<<"$request_base")

issued_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
expires_at=$(_permission_grant_expiry)
payload=$(jq -cS --arg issued "$issued_at" --arg expires "$expires_at" '
  {
    schema: "aidevops-permission-grant/v1",
    authority: "worker-permissions",
    target,
    request_id,
    request_sha256,
    worker,
    capabilities,
    issued_at: $issued,
    expires_at: $expires
  }
' <<<"$request_json")
signature_file=$(mktemp)
_sign_approval_payload "$payload" "$APPROVAL_KEY" "$signature_file"
grant_comment=$(_build_permission_grant_comment "$payload" "$signature_file")
rm -f "$signature_file"
request_comment=$(printf '%s\n~~~json\n%s\n~~~\n' "$PERMISSION_REQUEST_MARKER" "$request_json")
fake_request_comment=$(printf '%s\n~~~json\n{}\n~~~\n' "$PERMISSION_REQUEST_MARKER")
fake_grant_comment=$(printf '%s\nmalformed\n' "$PERMISSION_GRANT_MARKER")

comments_file="${TEST_ROOT}/comments.json"
events_file="${TEST_ROOT}/events.json"
jq -cn --arg request "$request_comment" --arg grant "$grant_comment" \
	--arg fake_request "$fake_request_comment" --arg fake_grant "$fake_grant_comment" \
	'[[
		{id: 1, author_association: "MEMBER", body: $request},
		{id: 2, author_association: "OWNER", body: $grant},
		{id: 3, author_association: "CONTRIBUTOR", user: {login: "outside-user"}, body: $fake_request},
		{id: 4, author_association: "NONE", user: {login: "outside-user"}, body: $fake_grant}
	]]' >"$comments_file"
jq -cn '[[{event: "labeled", label: {name: "needs-maintainer-permissions"}}]]' >"$events_file"

cat >"${TEST_ROOT}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
if [[ "$args" == *"/collaborators/"* ]]; then
	[[ "${PERMISSION_GH_MODE:-success}" != "collaborators-fail" ]] || exit 75
	printf '%s\n' "${PERMISSION_COLLABORATOR_PERMISSION:-read}"
elif [[ "$args" == *"repos/owner/repo/issues/123 --jq"* ]]; then
	[[ "${PERMISSION_GH_MODE:-success}" != "labels-fail" ]] || exit 75
	printf '%s\n' "${PERMISSION_LABELS_CSV:-}"
elif [[ "$args" == *"/events?"* ]]; then
	printf 'event\n' >>"$PERMISSION_GH_CALLS_FILE"
	call_count=$(wc -l <"$PERMISSION_GH_CALLS_FILE" | tr -d ' ')
	case "${PERMISSION_GH_MODE:-success}" in
	events-fail-first)
		[[ "$call_count" -gt 1 ]] || exit 75
		;;
	events-always-fail)
		exit 75
		;;
	events-malformed)
		printf '{malformed\n'
		exit 0
		;;
	esac
  command cat "$PERMISSION_EVENTS_FILE"
else
	[[ "${PERMISSION_GH_MODE:-success}" != "comments-always-fail" ]] || exit 75
  command cat "$PERMISSION_COMMENTS_FILE"
fi
STUB
chmod +x "${TEST_ROOT}/bin/gh"
export PATH="${TEST_ROOT}/bin:${PATH}"
export PERMISSION_COMMENTS_FILE="$comments_file"
export PERMISSION_EVENTS_FILE="$events_file"
export PERMISSION_GH_CALLS_FILE="${TEST_ROOT}/gh-calls"
export AIDEVOPS_PERMISSION_HISTORY_RETRY_DELAY=0

verification=$(cmd_verify_permissions issue 123 owner/repo)
[[ "$verification" == "VERIFIED" ]] || {
	printf 'valid permission grant did not verify: %s\n' "$verification" >&2
	exit 1
}

[[ "$(cmd_verify_permissions issue 123 owner/repo "$request_id" manual-cli-123-100 feature/auto-gh123 "$resume_digest")" == VERIFIED ]]
# GH#33589: a later trusted review quoting the marker and request id must not
# shadow either latest-request discovery or explicit request-id lookup.
jq --arg marker "$PERMISSION_REQUEST_MARKER" --arg request "$request_id" \
	'.[0] += [{id: 5, author_association: "OWNER", body: ("Review quotes " + $marker + " for " + $request)}]' \
	"$comments_file" >"${comments_file}.quoted"
mv "${comments_file}.quoted" "$comments_file"
[[ "$(cmd_verify_permissions issue 123 owner/repo)" == VERIFIED ]]
[[ "$(_fetch_permission_request_json 123 owner/repo "$request_id" | jq -r '.request_id')" == "$request_id" ]]
for binding in request session branch worktree; do
	expected_request="$request_id" expected_session=manual-cli-123-100
	expected_branch=feature/auto-gh123 expected_digest="$resume_digest"
	case "$binding" in
	request) expected_request=perm-0000000000000000 ;;
	session) expected_session=manual-cli-123-101 ;;
	branch) expected_branch=feature/replacement ;;
	worktree) expected_digest=invalid ;;
	esac
	verification=$(cmd_verify_permissions issue 123 owner/repo "$expected_request" "$expected_session" "$expected_branch" "$expected_digest") && exit 1
	[[ "$verification" == BINDING_MISMATCH ]]
done

# Exercise production resume discovery against the real signed comments and Git
# metadata, then the unchanged runtime request/grant environment preparation.
(
	# shellcheck source=../dispatch-single-issue-helper.sh
	source "${SCRIPT_DIR}/dispatch-single-issue-helper.sh"
	# shellcheck source=../headless-runtime-worker-prepare.sh
	source "${SCRIPT_DIR}/headless-runtime-worker-prepare.sh"
	_dsi_repo_path_for_slug() {
		printf '%s\n' "$resume_worktree"
		return 0
	}
	git() {
		local args="$*"
		if [[ "$args" == *'worktree list --porcelain' ]]; then
			printf 'worktree %s\n' "$resume_worktree"
			return 0
		fi
		command git "$@"
		return $?
	}
	jq -cn --arg request "$request_id" '{issue:123,session:"manual-cli-123-100",request_id:$request}' \
		>"${TEST_ROOT}/worker-git/aidevops-permission-pending"
	_dsi_resolve_permission_resume 123 owner/repo
	[[ "$_DSI_WORKTREE_PATH" == "$resume_worktree" && "$_DSI_RESUME_SESSION" == manual-cli-123-100 ]]
	export WORKER_ISSUE_NUMBER=123 WORKER_SESSION_KEY="$_DSI_RESUME_SESSION"
	_hrw_prepare_role_context worker "$_DSI_WORKTREE_PATH"
	_hrw_prepare_permission_grant_path owner/repo
	[[ "$AIDEVOPS_PERMISSION_REQUEST_ID" == "$request_id" ]]
	[[ "$AIDEVOPS_PERMISSION_GRANT_FILE" == "$HOME/.aidevops/permission-grants/owner_repo/123.json" ]]
	command git -C "$resume_worktree" symbolic-ref HEAD refs/heads/feature/replacement
	if _dsi_resolve_permission_resume 123 owner/repo; then exit 1; fi
	command git -C "$resume_worktree" symbolic-ref HEAD refs/heads/feature/auto-gh123
	jq '.session = "manual-cli-123-101"' "${TEST_ROOT}/worker-git/aidevops-permission-pending" >"${TEST_ROOT}/changed-marker"
	mv "${TEST_ROOT}/changed-marker" "${TEST_ROOT}/worker-git/aidevops-permission-pending"
	if _dsi_resolve_permission_resume 123 owner/repo; then exit 1; fi
)

# shellcheck source=../pulse-dispatch-core.sh
source "${SCRIPT_DIR}/pulse-dispatch-core.sh"

: >"$PERMISSION_GH_CALLS_FILE"
export PERMISSION_GH_MODE="events-fail-first"
if _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch remained blocked after a transient permission-history failure: %s\n' "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "VERIFIED" ]]
[[ "$(wc -l <"$PERMISSION_GH_CALLS_FILE" | tr -d ' ')" == "2" ]]

: >"$PERMISSION_GH_CALLS_FILE"
export PERMISSION_GH_MODE="events-always-fail"
if ! _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch was allowed after repeated permission-history failures\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "API_ERROR" ]]
[[ "$(wc -l <"$PERMISSION_GH_CALLS_FILE" | tr -d ' ')" == "2" ]]

export PERMISSION_GH_MODE="events-malformed"
if ! _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch was allowed after malformed permission-history data\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "API_ERROR" ]]

export PERMISSION_GH_MODE="success"
if _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch remained blocked despite a matching valid grant: %s\n' "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "VERIFIED" ]]

cp "$comments_file" "${comments_file}.with-request"
jq '.[0] = [.[0][1], .[0][2], .[0][3]]' "$comments_file" >"${comments_file}.pending"
mv "${comments_file}.pending" "$comments_file"
if _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'label-only legacy history still required a grant: %s\n' "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "NO_REQUEST" ]]
mv "${comments_file}.with-request" "$comments_file"

export PERMISSION_GH_MODE="comments-always-fail"
if ! _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch was allowed when permission-request history could not be read\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "API_ERROR" ]]

export PERMISSION_GH_MODE="success"
jq '.[0] = [.[0][0], .[0][2], .[0][3]]' "$comments_file" >"${comments_file}.pending"
mv "${comments_file}.pending" "$comments_file"
if ! _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch was allowed after the signed grant disappeared\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "NO_APPROVAL" ]]

# GH#33330: signed withdrawal releases only the withdrawn request.
build_withdrawal_comment() {
	local source_request="$1"
	local withdrawal_payload withdrawal_sig
	withdrawal_payload=$(jq -cS --arg schema "$PERMISSION_WITHDRAWAL_SCHEMA" --arg issued "$issued_at" '
		{schema: $schema, authority: "worker-permissions", decision: "withdrawn", target,
		 request_id, request_sha256, worker, issued_at: $issued}' <<<"$source_request")
	withdrawal_sig=$(mktemp)
	_sign_approval_payload "$withdrawal_payload" "$APPROVAL_KEY" "$withdrawal_sig"
	_build_permission_withdrawal_comment "$withdrawal_payload" "$withdrawal_sig"
	rm -f "$withdrawal_sig"
	return 0
}
withdrawal_comment=$(build_withdrawal_comment "$request_json")
jq -cn --arg request "$request_comment" --arg withdrawal "$withdrawal_comment" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 5, author_association: "OWNER", body: $withdrawal}]]' >"$comments_file"
withdrawn_rc=0
withdrawn=$(cmd_verify_permissions issue 123 owner/repo) || withdrawn_rc=$?
[[ "$withdrawn" == "WITHDRAWN" && "$withdrawn_rc" -ne 0 ]] || {
	printf 'withdrawal verified as %s (rc=%s); expected non-success WITHDRAWN\n' "$withdrawn" "$withdrawn_rc" >&2
	exit 1
}
if _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch remained blocked after a signed withdrawal: %s\n' "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "WITHDRAWN" ]]

# GH#42072: an intact signed withdrawal or grant from another host's keypair
# fails closed locally as UNVERIFIABLE_SIGNER (exit 8) instead of
# MALFORMED_APPROVAL, so runners lacking the signer's key do not re-apply
# needs-maintainer-permissions onto the shared GitHub issue.
other_key="${TEST_ROOT}/other_approval_key"
ssh-keygen -t ed25519 -N '' -q -f "$other_key"
other_withdrawal_payload=$(jq -cS --arg schema "$PERMISSION_WITHDRAWAL_SCHEMA" --arg issued "$issued_at" '
	{schema: $schema, authority: "worker-permissions", decision: "withdrawn", target,
	 request_id, request_sha256, worker, issued_at: $issued}' <<<"$request_json")
other_sig=$(mktemp)
_sign_approval_payload "$other_withdrawal_payload" "$other_key" "$other_sig"
other_withdrawal_comment=$(_build_permission_withdrawal_comment "$other_withdrawal_payload" "$other_sig")
rm -f "$other_sig"
jq -cn --arg request "$request_comment" --arg withdrawal "$other_withdrawal_comment" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 5, author_association: "OWNER", body: $withdrawal}]]' >"$comments_file"
unverifiable_rc=0
unverifiable=$(cmd_verify_permissions issue 123 owner/repo) || unverifiable_rc=$?
[[ "$unverifiable" == "UNVERIFIABLE_SIGNER" && "$unverifiable_rc" -eq 8 ]] || {
	printf 'other-key withdrawal verified as %s (rc=%s); expected UNVERIFIABLE_SIGNER (8)\n' "$unverifiable" "$unverifiable_rc" >&2
	exit 1
}
if _dispatch_permission_history_requires_grant 123 owner/repo; then :; else
	printf 'other-key withdrawal released local dispatch instead of failing closed\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "UNVERIFIABLE_SIGNER" ]]
other_grant_sig=$(mktemp)
_sign_approval_payload "$payload" "$other_key" "$other_grant_sig"
other_grant_comment=$(_build_permission_grant_comment "$payload" "$other_grant_sig")
rm -f "$other_grant_sig"
jq -cn --arg request "$request_comment" --arg grant "$other_grant_comment" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 2, author_association: "OWNER", body: $grant}]]' >"$comments_file"
unverifiable_grant_rc=0
unverifiable_grant=$(cmd_verify_permissions issue 123 owner/repo) || unverifiable_grant_rc=$?
[[ "$unverifiable_grant" == "UNVERIFIABLE_SIGNER" && "$unverifiable_grant_rc" -eq 8 ]] || {
	printf 'other-key grant verified as %s (rc=%s); expected UNVERIFIABLE_SIGNER (8)\n' "$unverifiable_grant" "$unverifiable_grant_rc" >&2
	exit 1
}
# Tampered signature still fails as MALFORMED_APPROVAL even under another key.
tampered_withdrawal=$(sed 's/"withdrawn"/"withdrawn "/' <<<"$other_withdrawal_comment")
jq -cn --arg request "$request_comment" --arg withdrawal "$tampered_withdrawal" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 5, author_association: "OWNER", body: $withdrawal}]]' >"$comments_file"
tampered_rc=0
tampered_result=$(cmd_verify_permissions issue 123 owner/repo) || tampered_rc=$?
[[ "$tampered_result" == "MALFORMED_APPROVAL" && "$tampered_rc" -eq 5 ]] || {
	printf 'tampered other-key withdrawal verified as %s (rc=%s); expected MALFORMED_APPROVAL (5)\n' "$tampered_result" "$tampered_rc" >&2
	exit 1
}
# Restore withdrawal comments fixture for the subsequent tests.
jq -cn --arg request "$request_comment" --arg withdrawal "$withdrawal_comment" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 5, author_association: "OWNER", body: $withdrawal}]]' >"$comments_file"

# A withdrawal replayed against a different request digest is not accepted.
other_base=$(jq -cS '.created_at = "2026-07-15T00:00:00Z"' <<<"$request_base")
other_digest=$(_permission_request_digest "$other_base")
other_request=$(jq -cS --arg id "perm-${other_digest:0:16}" --arg digest "$other_digest" \
	'. + {request_id: $id, request_sha256: $digest}' <<<"$other_base")
forged=$(build_withdrawal_comment "$other_request" | sed "s/perm-${other_digest:0:16}/${request_id}/")
jq -cn --arg request "$request_comment" --arg withdrawal "$forged" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 5, author_association: "OWNER", body: $withdrawal}]]' >"$comments_file"
if _dispatch_permission_history_requires_grant 123 owner/repo; then :; else
	printf 'dispatch was allowed by a withdrawal bound to another request\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "MALFORMED_APPROVAL" ]]

# A newer request after the withdrawal still blocks.
other_comment=$(printf '%s\n~~~json\n%s\n~~~\n' "$PERMISSION_REQUEST_MARKER" "$other_request")
jq -cn --arg request "$request_comment" --arg withdrawal "$withdrawal_comment" --arg newer "$other_comment" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 5, author_association: "OWNER", body: $withdrawal},
	   {id: 6, author_association: "MEMBER", body: $newer}]]' >"$comments_file"
if _dispatch_permission_history_requires_grant 123 owner/repo; then :; else
	printf 'a newer request was released by an older withdrawal\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "NO_APPROVAL" ]]

# GH#35676: a non-grantable (task) request blocks until a signed withdrawal
# releases it; it can never verify as a grant.
task_base=$(jq -cS '.capabilities = [.capabilities[0] | .permission = "task" | .tool = "task" | .patterns = ["playwright"]]' <<<"$request_base")
task_digest=$(_permission_request_digest "$task_base")
task_request=$(jq -cS --arg id "perm-${task_digest:0:16}" --arg digest "$task_digest" \
	'. + {request_id: $id, request_sha256: $digest}' <<<"$task_base")
task_comment=$(printf '%s\n~~~json\n%s\n~~~\n' "$PERMISSION_REQUEST_MARKER" "$task_request")
_validate_permission_request_identity "$task_request" issue 123 owner/repo "perm-${task_digest:0:16}"
if _permission_request_is_grantable "$task_request"; then
	printf 'task request was classified as grantable\n' >&2
	exit 1
fi
jq -cn --arg request "$task_comment" '[[{id: 7, author_association: "MEMBER", body: $request}]]' >"$comments_file"
if _dispatch_permission_history_requires_grant 123 owner/repo; then :; else
	printf 'an unwithdrawn non-grantable request released dispatch\n' >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "MALFORMED_REQUEST" ]]
task_withdrawal=$(build_withdrawal_comment "$task_request")
jq -cn --arg request "$task_comment" --arg withdrawal "$task_withdrawal" \
	'[[{id: 7, author_association: "MEMBER", body: $request},
	   {id: 8, author_association: "OWNER", body: $withdrawal}]]' >"$comments_file"
if _dispatch_permission_history_requires_grant 123 owner/repo; then
	printf 'dispatch remained blocked after withdrawing a non-grantable request: %s\n' "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
	exit 1
fi
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "WITHDRAWN" ]]

# Withdrawal removes only the local grant bound to the withdrawn request.
grant_path=$(_permission_grant_path owner/repo 123)
mkdir -p "$(dirname "$grant_path")"
jq -n --arg payload "$payload" '{payload: $payload, signature: "x"}' >"$grant_path"
_revoke_local_permission_grant owner/repo 123 "perm-${other_digest:0:16}"
[[ -f "$grant_path" ]]
_revoke_local_permission_grant owner/repo 123 "$request_id"
[[ ! -e "$grant_path" ]]

# GH#40722: the hold must be enforced identically on every runner and every
# worker-launch path. Fixture: hold label applied once (and since removed by
# hand), latest trusted request unanswered, no signed grant or withdrawal.
export PERMISSION_GH_MODE="success" PERMISSION_LABELS_CSV="bug"
labeled_events='[[{"event":"labeled","label":{"name":"needs-maintainer-permissions"}}]]'
printf '%s\n' "$labeled_events" >"$events_file"
jq -cn --arg request "$request_comment" '[[{id: 1, author_association: "MEMBER", body: $request}]]' >"$comments_file"
pending_comments=$(<"$comments_file")
withdrawn_comments=$(jq -cn --arg request "$request_comment" --arg withdrawal "$withdrawal_comment" \
	'[[{id: 1, author_association: "MEMBER", body: $request}, {id: 5, author_association: "OWNER", body: $withdrawal}]]')

expect_history_blocked() {
	local case_name="$1" expected="$2"
	if ! _dispatch_permission_history_requires_grant 123 owner/repo; then
		printf '%s: hold released (%s)\n' "$case_name" "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
		exit 1
	fi
	[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "$expected" ]] || {
		printf '%s: expected %s, got %s\n' "$case_name" "$expected" "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
		exit 1
	}
	return 0
}
expect_history_released() {
	local case_name="$1" expected="$2"
	if _dispatch_permission_history_requires_grant 123 owner/repo; then
		printf '%s: hold still blocks (%s)\n' "$case_name" "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
		exit 1
	fi
	[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "$expected" ]] || {
		printf '%s: expected %s, got %s\n' "$case_name" "$expected" "${_DISPATCH_PERMISSION_VERIFY_RESULT:-}" >&2
		exit 1
	}
	return 0
}

expect_history_blocked "unanswered request with hand-removed label" NO_APPROVAL
# Unexpected event-history shapes can never prove the absence of hold history.
for bad_events in '{}' '[]' 'null' '"x"' '[{"event":"labeled"}]' '[[1]]' '[[{"event":"commented"}],5]'; do
	printf '%s\n' "$bad_events" >"$events_file"
	expect_history_blocked "malformed events ${bad_events}" API_ERROR
done
printf '%s\n' '[[{"event":"labeled","label":{"name":"Needs-Maintainer-Permissions"}}]]' >"$events_file"
expect_history_blocked "label name case differs" NO_APPROVAL
for clean_events in '[[]]' '[[{"event":"commented"},{"event":"labeled","label":{"name":"bug"}}]]'; do
	printf '%s\n' "$clean_events" >"$events_file"
	expect_history_released "no hold history ${clean_events}" ""
done
printf '%s\n' "$labeled_events" >"$events_file"

# author_association is viewer-relative: a maintainer whose organisation
# membership is private reads as CONTRIBUTOR to a runner outside it. Such a
# request is attributed by the author's repository permission, never ignored.
masked_request=$(jq -cn --arg request "$request_comment" \
	'[[{id: 1, author_association: "CONTRIBUTOR", user: {login: "maintainer-user"}, body: $request}]]')
printf '%s\n' "$masked_request" >"$comments_file"
export PERMISSION_COLLABORATOR_PERMISSION=write
expect_history_blocked "masked-association request by a writer" NO_APPROVAL
PERMISSION_GH_MODE="collaborators-fail" expect_history_blocked "masked-association author lookup fails" API_ERROR
export PERMISSION_COLLABORATOR_PERMISSION=read
expect_history_released "marker comment by a non-writer is ignored" NO_REQUEST
export PERMISSION_COLLABORATOR_PERMISSION=write
jq -cn --arg request "$request_comment" --arg withdrawal "$withdrawal_comment" \
	'[[{id: 1, author_association: "CONTRIBUTOR", user: {login: "maintainer-user"}, body: $request},
	   {id: 5, author_association: "OWNER", body: $withdrawal}]]' >"$comments_file"
expect_history_released "signed withdrawal of a masked request" WITHDRAWN
# The signed decision is re-attributed the same way as the request it releases.
jq -cn --arg request "$request_comment" --arg withdrawal "$withdrawal_comment" \
	'[[{id: 1, author_association: "CONTRIBUTOR", user: {login: "maintainer-user"}, body: $request},
	   {id: 5, author_association: "CONTRIBUTOR", user: {login: "maintainer-user"}, body: $withdrawal}]]' >"$comments_file"
expect_history_released "masked signed withdrawal of a masked request" WITHDRAWN
jq -cn --arg request "$request_comment" --arg withdrawal "$withdrawal_comment" \
	'[[{id: 1, author_association: "MEMBER", body: $request},
	   {id: 5, author_association: "CONTRIBUTOR", user: {login: "reader-user"}, body: $withdrawal}]]' >"$comments_file"
PERMISSION_COLLABORATOR_PERMISSION="read" expect_history_blocked "withdrawal posted by a non-writer" NO_APPROVAL
# An unreadable or unknown permission value cannot clear a masked request.
printf '%s\n' "$masked_request" >"$comments_file"
for odd_permission in null unknown-role; do
	PERMISSION_COLLABORATOR_PERMISSION="$odd_permission" \
		expect_history_blocked "masked request with permission ${odd_permission}" API_ERROR
done
# A login that cannot be safely looked up blocks instead of being skipped;
# EMU-style logins with an underscore are still looked up.
jq -cn --arg request "$request_comment" \
	'[[{id: 1, author_association: "CONTRIBUTOR", user: {login: "bad/login"}, body: $request}]]' >"$comments_file"
expect_history_blocked "masked request with an unverifiable login" API_ERROR
for missing_user in 'null' '{"login": ""}'; do
	jq -cn --arg request "$request_comment" --argjson user "$missing_user" \
		'[[{id: 1, author_association: "NONE", user: $user, body: $request}]]' >"$comments_file"
	expect_history_blocked "masked request with user ${missing_user}" API_ERROR
done
jq -cn --arg request "$request_comment" \
	'[[{id: 1, author_association: "CONTRIBUTOR", user: {login: "maintainer_emu"}, body: $request}]]' >"$comments_file"
expect_history_blocked "masked request by an EMU writer" NO_APPROVAL

# The full launch check reads live labels, then history, and logs the reason.
export LOGFILE="${TEST_ROOT}/launch.log"
printf '%s\n' "$pending_comments" >"$comments_file"
: >"$LOGFILE"
PERMISSION_LABELS_CSV="bug,needs-maintainer-permissions" _permission_hold_blocks_issue 123 owner/repo test_caller
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "LABEL_PRESENT" ]]
grep -Fq '[test_caller] DISPATCH_BLOCK_REASON reason=needs_maintainer_permissions signal=needs-maintainer-permissions issue=#123 repo=owner/repo' "$LOGFILE"
: >"$LOGFILE"
_permission_hold_blocks_issue 123 owner/repo test_caller
grep -Fq '[test_caller] DISPATCH_BLOCK_REASON reason=permission_grant_unverified signal=NO_APPROVAL issue=#123 repo=owner/repo' "$LOGFILE"
# GH#40890: a real verifier answer marks the result as proof for label restore.
[[ "${_PHG_VERIFY_OUTPUT_PRESENT:-0}" == "1" ]]
PERMISSION_GH_MODE="labels-fail" _permission_hold_blocks_issue 123 owner/repo test_caller
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "API_ERROR" ]]
_permission_hold_blocks_issue abc owner/repo test_caller
[[ "$_DISPATCH_PERMISSION_VERIFY_RESULT" == "MALFORMED_TARGET" ]]
printf '%s\n' "$withdrawn_comments" >"$comments_file"
if _permission_hold_blocks_issue 123 owner/repo test_caller; then
	printf 'a signed withdrawal did not release the launch check\n' >&2
	exit 1
fi
printf '%s\n' "$pending_comments" >"$comments_file"

# Helper resolution survives a symlinked module, and a missing helper blocks.
mkdir -p "${TEST_ROOT}/linked" "${TEST_ROOT}/lonely"
ln -s "${SCRIPT_DIR}/permission-history-guard.sh" "${TEST_ROOT}/linked/permission-history-guard.sh"
resolved_helper=$(bash -c 'source "$1"; _phg_resolve_approval_helper' _ "${TEST_ROOT}/linked/permission-history-guard.sh")
[[ "$resolved_helper" == "$(cd "$SCRIPT_DIR" && pwd -P)/approval-helper.sh" ]]
cp "${SCRIPT_DIR}/permission-history-guard.sh" "${TEST_ROOT}/lonely/permission-history-guard.sh"
# Isolate the missing approval helper, not the read helper added by GH#42756.
cp "${SCRIPT_DIR}/dispatch-preflight-read.sh" "${TEST_ROOT}/lonely/dispatch-preflight-read.sh"
cp "${SCRIPT_DIR}/dispatch-claim-runtime.sh" "${TEST_ROOT}/lonely/dispatch-claim-runtime.sh"
lonely_result=$(bash -c 'source "$1"; _permission_history_requires_grant 123 owner/repo && printf "%s" "$_DISPATCH_PERMISSION_VERIFY_RESULT"' _ "${TEST_ROOT}/lonely/permission-history-guard.sh")
[[ "$lonely_result" == "HELPER_MISSING" ]]

# GH#40890: a definite unsigned hold with no label is projected back through
# the sibling worker-permission-helper.sh; uncertain results never write.
mkdir -p "${TEST_ROOT}/restore"
cp "${SCRIPT_DIR}/permission-history-guard.sh" "${TEST_ROOT}/restore/permission-history-guard.sh"
cat >"${TEST_ROOT}/restore/worker-permission-helper.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${RESTORE_CALLS_FILE}"
exit "${RESTORE_HELPER_RC:-0}"
STUB
chmod +x "${TEST_ROOT}/restore/worker-permission-helper.sh"
restore_probe() {
	local result="$1" writable="$2" output_present="${3:-1}"
	bash -c '
		source "$1"
		pulse_writable="$3"
		repo_allows_pulse_write_actions() { [[ "$pulse_writable" == true ]]; }
		_DISPATCH_PERMISSION_VERIFY_RESULT="$2"
		_PHG_VERIFY_OUTPUT_PRESENT="$4"
		_permission_hold_restore_label 123 owner/repo restore_test
	' _ "${TEST_ROOT}/restore/permission-history-guard.sh" "$result" "$writable" "$output_present"
	return $?
}
export RESTORE_CALLS_FILE="${TEST_ROOT}/restore-calls" LOGFILE="${TEST_ROOT}/restore.log"
: >"$RESTORE_CALLS_FILE"
: >"$LOGFILE"
for definite in NO_APPROVAL UNTRUSTED_APPROVAL LEGACY_APPROVAL MALFORMED_APPROVAL STALE_APPROVAL; do
	restore_probe "$definite" true
done
[[ "$(wc -l <"$RESTORE_CALLS_FILE" | tr -d ' ')" -eq 5 ]]
grep -Fxq 'block --issue 123 --repo owner/repo' "$RESTORE_CALLS_FILE"
grep -Fq '[restore_test] permission_hold_label_restored signal=STALE_APPROVAL issue=#123 repo=owner/repo' "$LOGFILE"
: >"$RESTORE_CALLS_FILE"
for uncertain in API_ERROR HELPER_MISSING MALFORMED_TARGET VERIFIED WITHDRAWN NO_REQUEST UNVERIFIABLE_SIGNER ""; do
	if restore_probe "$uncertain" true; then
		printf 'label restore ran for non-definite result %s\n' "$uncertain" >&2
		exit 1
	fi
done
# GH#42072: negative cache records UNVERIFIABLE_SIGNER deterministically so a
# non-verifying runner does not re-poll the same issue revision every cycle.
(
	# shellcheck source=../pulse-dispatch-lib-negative-cache.sh
	source "${SCRIPT_DIR}/pulse-dispatch-lib-negative-cache.sh"
	gate_reason=$(_dispatch_maintainer_gate_from_lines '[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=permission_grant_unverified signal=UNVERIFIABLE_SIGNER issue=#123 repo=owner/repo')
	[[ "$gate_reason" == "permission_grant_unverified" ]]
)
if restore_probe NO_APPROVAL false; then
	printf 'label restore ran on a repo that disallows pulse writes\n' >&2
	exit 1
fi
# An empty verifier output blocks as NO_APPROVAL but is not proof: no write.
if restore_probe NO_APPROVAL true 0; then
	printf 'label restore ran for an empty verifier output\n' >&2
	exit 1
fi
[[ ! -s "$RESTORE_CALLS_FILE" ]]
if RESTORE_HELPER_RC=1 restore_probe NO_APPROVAL true; then
	printf 'a failed label write reported success\n' >&2
	exit 1
fi
grep -Fq 'permission_hold_label_restore_failed signal=NO_APPROVAL' "$LOGFILE"

# Every worker-launch entry point refuses the held issue and honours a signed
# withdrawal. Fresh shells exercise each module's own guard loading.
entry_probe() {
	local probe="$1" comments="$2"
	printf '%s\n' "$comments" >"$comments_file"
	bash -c '
		set -o pipefail
		export LOGFILE="$2/entry.log" TRIAGE_CACHE_DIR="$2/triage-cache"
		export ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS=50 ISSUE_CONSOLIDATION_COMMENT_THRESHOLD=2
		mkdir -p "$TRIAGE_CACHE_DIR"
		: >"$LOGFILE"
		case "$3" in
		consolidation)
			source "$1/pulse-triage.sh"
			_consolidation_defers_for_permission_hold 123 owner/repo
			;;
		ci_repair)
			source "$1/pulse-merge-feedback-ci-repair.sh"
			_ci_repair_permission_hold_blocks 123 owner/repo
			;;
		continuation)
			source "$1/pr-checkpoint-continuation-helper.sh"
			set +e
			_pcc_permission_hold_gate owner/repo 5 123 >"$2/pcc.out"
			pcc_rc=$?
			[[ "$pcc_rc" -ne 0 ]]
			;;
		esac
	' _ "$SCRIPT_DIR" "$TEST_ROOT" "$probe"
	return $?
}
for entry_point in consolidation ci_repair continuation; do
	entry_probe "$entry_point" "$pending_comments" || {
		printf '%s launch path did not refuse an unanswered permission request\n' "$entry_point" >&2
		exit 1
	}
	if entry_probe "$entry_point" "$withdrawn_comments"; then
		printf '%s launch path stayed blocked after a signed withdrawal\n' "$entry_point" >&2
		exit 1
	fi
done
entry_probe continuation "$pending_comments"
grep -Fq 'reason=permission_grant_unverified signal=NO_APPROVAL issue=#123' "${TEST_ROOT}/pcc.out"

# dispatch_with_dedup's single pre-launch chokepoint rechecks live hold state.
(
	launch_calls=0 release_reason=""
	_dispatch_launch_worker() { launch_calls=$((launch_calls + 1)); return 0; }
	_release_dispatch_claim_on_abort() { release_reason="$4"; return 0; }
	_ds_record() { return 0; }
	_ds_now_ns() { printf '0\n'; return 0; }
	issue_meta_json='{}' _ds_ceremony_t0=0
	printf '%s\n' "$pending_comments" >"$comments_file"
	launch_rc=0
	_dispatch_launch_checked_worker 123 owner/repo title title login /repo prompt key model || launch_rc=$?
	[[ "$launch_rc" -eq 1 && "$launch_calls" -eq 0 && "$release_reason" == permission_grant_unverified ]]
	printf '%s\n' "$withdrawn_comments" >"$comments_file"
	_dispatch_launch_checked_worker 123 owner/repo title title login /repo prompt key model
	[[ "$launch_calls" -eq 1 ]]
)
printf '%s\n' "$pending_comments" >"$comments_file"

permission_retry_result=$(bash -c '
	set -euo pipefail
	source "$1"
	export AIDEVOPS_PERMISSION_PERSISTENCE_ATTEMPTS=3
	export AIDEVOPS_PERMISSION_PERSISTENCE_RETRY_DELAY=0
	edit_calls=0
	edit_args=""
	block_visible=false
	gh_issue_view() {
		if [[ "$block_visible" == true ]]; then
			printf "%s\n" "{\"labels\":[{\"name\":\"needs-maintainer-permissions\"},{\"name\":\"status:blocked\"}]}"
		else
			printf "%s\n" "{\"labels\":[{\"name\":\"status:in-progress\"}]}"
		fi
	}
	gh_issue_edit_safe() {
		edit_calls=$((edit_calls + 1))
		edit_args="$*"
		if [[ "$edit_calls" -eq 1 ]]; then
			return 1
		fi
		block_visible=true
		return 0
	}
	permission_apply_block 123 owner/repo
	permission_apply_block 123 owner/repo
	# GH#40890: a restored hold must not keep status:available.
	[[ "$edit_args" == *"--remove-label status:available"* ]] || exit 1

	capture_file=$(mktemp)
	jq -cn '\''{
		schema: "aidevops-permission-capture/v1",
		issue: "123",
		repo: "owner/repo",
		requests: [{
			permission: "network",
			patterns: ["example.invalid"],
			tool: "webfetch",
			intent: "test non-grantable boundary",
			risk: {level: "critical", grantable: false, reason: "not representable"}
		}]
	}'\'' >"$capture_file"
	recorded_event=""
	post_calls=0
	block_calls=0
	permission_record_blocker() { recorded_event="$1"; }
	permission_post_request() { post_calls=$((post_calls + 1)); }
	permission_apply_block() { block_calls=$((block_calls + 1)); }
	non_grantable_rc=0
	cmd_request --file "$capture_file" --issue 123 --repo owner/repo --session issue-123 --work-dir "" || non_grantable_rc=$?
	rm -f "$capture_file"
	printf "calls=%s visible=%s nongrantable_rc=%s event=%s post=%s block=%s\n" \
		"$edit_calls" "$block_visible" "$non_grantable_rc" "$recorded_event" "$post_calls" "$block_calls"
' _ "${SCRIPT_DIR}/worker-permission-helper.sh")
[[ "$permission_retry_result" == "calls=2 visible=true nongrantable_rc=1 event=permission_request_non_grantable post=1 block=0" ]] || {
	printf 'permission blocker retry was not idempotent: %s\n' "$permission_retry_result" >&2
	exit 1
}

printf 'permission grant verification tests passed\n'
