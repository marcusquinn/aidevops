#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression coverage for immutable V2 approval snapshots (GH#27560).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
APPROVAL_HELPER="${SCRIPT_DIR}/../approval-helper.sh"
# shellcheck source=../approval-snapshot-v2.sh
source "${SCRIPT_DIR}/../approval-snapshot-v2.sh"

TEST_ROOT="$(mktemp -d -t approval-content-binding.XXXXXX)"
FIXTURES="${TEST_ROOT}/fixtures"
TEST_HOME="${TEST_ROOT}/home"
# Per-lane scratch directory; lanes run in parallel with isolated fixtures.
LANE_DIR="$TEST_ROOT"
TESTS_RUN=0
TESTS_FAILED=0
PR_HEAD="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

# Hermetic privacy inventory (GH#40101): the real guard reads a synthetic
# inventory and visibility cache under the fixture HOME, never host state.
export PRIVACY_REPOS_CONFIG="${TEST_HOME}/.config/aidevops/repos.json"
export PRIVACY_CACHE_FILE="${TEST_HOME}/.aidevops/cache/repo-privacy.json"
export PRIVACY_ENTITY_CONFIG="${TEST_HOME}/missing-entities"
mkdir -p "${PRIVACY_REPOS_CONFIG%/*}" "${PRIVACY_CACHE_FILE%/*}"
printf '%s\n' '{"initialized_repos":[{"slug":"fixture/private-project","private":true}]}' >"$PRIVACY_REPOS_CONFIG"
printf '{"owner/repo":{"private":false,"checked_at":%s}}\n' "$(date +%s)" >"$PRIVACY_CACHE_FILE"

print_result() {
	local description="$1"
	local passed="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$passed" -eq 0 ]]; then
		printf 'PASS %s\n' "$description"
		return 0
	fi
	printf 'FAIL %s%s\n' "$description" "${detail:+ — $detail}"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

install_gh_stub() {
	mkdir -p "${TEST_ROOT}/bin" "$FIXTURES" "$TEST_HOME"
	cat >"${TEST_ROOT}/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == "api" ]] || exit 1
endpoint="${2:-}"
if [[ -n "${GH_FAIL_ENDPOINT:-}" && "$endpoint" == *"${GH_FAIL_ENDPOINT}"* ]]; then
	fail_count_file="${FIXTURES}/gh-fail-count"
	fail_count=0
	[[ ! -f "$fail_count_file" ]] || fail_count=$(<"$fail_count_file")
	fail_count=$((fail_count + 1))
	printf '%s\n' "$fail_count" >"$fail_count_file"
	[[ "$fail_count" -le "${GH_FAIL_ENDPOINT_AFTER:-0}" ]] || exit 1
fi
case "$endpoint" in
	user) printf '%s\n' "${GH_AUTH_USER:-maintainer}" ;;
graphql)
	# Linked-source history queries pass the source node as `-f id=...`.
	if [[ " $* " == *" id="* ]]; then
		[[ -f "${FIXTURES}/graphql-source-edits.json" ]] || exit 1
		cat "${FIXTURES}/graphql-source-edits.json"
		exit 0
	fi
	[[ -f "${FIXTURES}/graphql-edits-41.json" ]] || exit 1
	cat "${FIXTURES}/graphql-edits-41.json"
	;;
repos/owner/repo/collaborators/trusted-collab/permission | repos/owner/repo/collaborators/maintainer/permission) printf '%s\n' "${GH_PERMISSION:-write}" ;;
repos/owner/repo/collaborators/contributor/permission | repos/owner/repo/collaborators/link-author/permission) printf '%s\n' "read" ;;
repos/owner/repo/collaborators/github-actions%5Bbot%5D/permission | repos/owner/repo/collaborators/github-actions\[bot\]/permission) printf '%s\n' "none" ;;
	repos/owner/repo/issues/41)
		if [[ "${GH_RACE_FIRST_ISSUE:-0}" == 1 && ! -f "${FIXTURES}/race-read" ]]; then
			: >"${FIXTURES}/race-read"
			cat "${FIXTURES}/issue-41-before-race.json"
		else
			cat "${FIXTURES}/issue-41.json"
		fi
		;;
repos/owner/repo/issues/41/comments*) cat "${FIXTURES}/comments-41.json" ;;
repos/owner/repo/issues/41/timeline*) cat "${FIXTURES}/timeline-41.json" ;;
repos/owner/repo/issues/42) cat "${FIXTURES}/issue-42.json" ;;
repos/owner/repo/issues/42/comments*) cat "${FIXTURES}/comments-42.json" ;;
repos/owner/repo/issues/42/timeline*) cat "${FIXTURES}/timeline-42.json" ;;
repos/owner/repo/pulls/42) cat "${FIXTURES}/pr-42.json" ;;
repos/owner/repo/pulls/42/comments*) cat "${FIXTURES}/review-comments-42.json" ;;
repos/owner/repo/pulls/42/reviews*) cat "${FIXTURES}/reviews-42.json" ;;
*) printf 'Unhandled endpoint: %s\n' "$endpoint" >&2; exit 1 ;;
esac
exit 0
EOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

write_baseline_fixtures() {
	rm -f "${FIXTURES}/graphql-edits-41.json" "${FIXTURES}/graphql-source-edits.json"
	cat >"${FIXTURES}/issue-41.json" <<'EOF'
{"id":4100,"node_id":"I_41","number":41,"user":{"id":101,"node_id":"U_101","login":"external-author","type":"User"},"author_association":"CONTRIBUTOR","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","title":"Reviewed issue","body":"Issue body with https://example.invalid/opaque"}
EOF
	cat >"${FIXTURES}/issue-42.json" <<'EOF'
{"id":4200,"node_id":"I_42","number":42,"user":{"id":102,"node_id":"U_102","login":"external-author","type":"User"},"author_association":"CONTRIBUTOR","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","title":"Reviewed PR","body":"PR body with opaque external link","pull_request":{"url":"opaque"}}
EOF
	cat >"${FIXTURES}/pr-42.json" <<EOF
{"id":4201,"node_id":"PR_42","number":42,"user":{"id":102,"node_id":"U_102","login":"external-author","type":"User"},"author_association":"CONTRIBUTOR","created_at":"2026-01-01T00:00:00Z","title":"Reviewed PR","body":"PR body with opaque external link","head":{"sha":"${PR_HEAD}","ref":"feature/external","repo":{"id":5001,"full_name":"external/fork"}},"base":{"ref":"main","repo":{"id":5000,"full_name":"owner/repo"}}}
EOF
	cat >"${FIXTURES}/comments-41.json" <<'EOF'
[[{"id":411,"node_id":"IC_411","user":{"id":103,"node_id":"U_103","login":"reviewer","type":"User"},"author_association":"MEMBER","created_at":"2026-01-01T00:01:00Z","updated_at":"2026-01-01T00:01:00Z","body":"Reviewed issue comment"}]]
EOF
	cat >"${FIXTURES}/comments-42.json" <<'EOF'
[[{"id":421,"node_id":"IC_421","user":{"id":103,"node_id":"U_103","login":"reviewer","type":"User"},"author_association":"MEMBER","created_at":"2026-01-01T00:01:00Z","updated_at":"2026-01-01T00:01:00Z","body":"Reviewed PR comment"}]]
EOF
	cat >"${FIXTURES}/timeline-41.json" <<'EOF'
[[{"id":419,"node_id":"EV_419","event":"cross-referenced","created_at":"2026-01-01T00:02:00Z","actor":{"id":103,"node_id":"U_103","login":"reviewer","type":"User"},"source":{"issue":{"id":9001,"node_id":"I_9001","number":9,"title":"Linked scope","body":"Linked body","state":"open","updated_at":"2026-01-01T00:02:00Z","repository":{"full_name":"owner/repo"},"user":{"id":104,"node_id":"U_104","login":"link-author","type":"User"}}}}]]
EOF
	cp "${FIXTURES}/timeline-41.json" "${FIXTURES}/timeline-42.json"
	cat >"${FIXTURES}/review-comments-42.json" <<'EOF'
[[{"id":422,"node_id":"RC_422","user":{"id":103,"node_id":"U_103","login":"reviewer","type":"User"},"author_association":"MEMBER","created_at":"2026-01-01T00:03:00Z","updated_at":"2026-01-01T00:03:00Z","body":"Inline review","path":"file.sh","line":7,"side":"RIGHT","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","original_commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]]
EOF
	cat >"${FIXTURES}/reviews-42.json" <<'EOF'
[[{"id":423,"node_id":"RV_423","user":{"id":103,"node_id":"U_103","login":"reviewer","type":"User"},"author_association":"MEMBER","state":"APPROVED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:04:00Z","body":"Reviewed"}]]
EOF
	return 0
}

sign_payload() {
	local payload="$1"
	local signature_file="$2"
	printf '%s' "$payload" | ssh-keygen -Y sign -f "${TEST_ROOT}/approval.key" -n aidevops-approve -q - >"$signature_file" 2>/dev/null
	return $?
}

append_signed_comment() {
	local kind="$1"
	local number="$2"
	local issued_at="$3"
	local comment_id="${4:-$((number * 100 + 99))}"
	local source_timestamp_profile="${5:-$APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND}"
	local comments_file="${FIXTURES}/comments-${number}.json"
	local timeline_file="${FIXTURES}/timeline-${number}.json"
	local payload="" signature_file="" signature="" body="" updated=""
	payload=$(PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" approval_snapshot_v2_payload "$kind" "$number" owner/repo "$issued_at" "" "$source_timestamp_profile") || return 1
	# Simulate a pre-GH#33097 signature that carries no component digests.
	if [[ "${STRIP_CONTENT_DIGESTS:-0}" == "1" ]]; then
		payload=$(jq -cS 'del(.issue.content_digests)' <<<"$payload") || return 1
	fi
	# Simulate a pre-GH#38006 signature without linked-source digests.
	if [[ "${STRIP_LINKED_DIGESTS:-0}" == "1" ]]; then
		payload=$(jq -cS 'del(.issue.content_digests.linked_frame, .issue.content_digests.linked_bodies)' <<<"$payload") || return 1
	fi
	signature_file="${LANE_DIR}/signature-${number}.txt"
	sign_payload "$payload" "$signature_file" || return 1
	signature=$(<"$signature_file")
	body="<!-- aidevops-signed-approval -->
\`\`\`
${payload}
\`\`\`
\`\`\`
${signature}
\`\`\`"
	updated=$(jq -c --arg body "$body" --arg created_at "$issued_at" --argjson id "$comment_id" '
		.[0] += [{id:$id,node_id:("APPROVAL_" + ($id|tostring)),user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:$created_at,updated_at:$created_at,body:$body}]
	' "$comments_file") || return 1
	printf '%s\n' "$updated" >"$comments_file"
	updated=$(jq -c --arg created_at "$issued_at" --argjson id "$comment_id" '
		.[0] += [{id:$id,node_id:("APPROVAL_" + ($id|tostring)),event:"commented",created_at:$created_at,actor:{id:1,node_id:"U_1",login:"maintainer",type:"User"}}]
	' "$timeline_file") || return 1
	printf '%s\n' "$updated" >"$timeline_file"
	printf '%s\n' "$payload" >"${LANE_DIR}/payload-${number}.json"
	return 0
}

replace_with_legacy_comment() {
	local number="$1"
	local payload="APPROVE:issue:owner/repo:${number}:2026-01-01T00:05:00Z"
	local signature_file="${LANE_DIR}/legacy-signature.txt" signature="" body=""
	sign_payload "$payload" "$signature_file" || return 1
	signature=$(<"$signature_file")
	body="<!-- aidevops-signed-approval -->
\`\`\`
${payload}
\`\`\`
\`\`\`
${signature}
\`\`\`"
	jq -nc --arg body "$body" '[[{id:4199,user:{type:"User"},body:$body}]]' >"${FIXTURES}/comments-${number}.json"
	return 0
}

run_verify() {
	local kind="$1"
	local number="$2"
	local expected_head="${3:-}"
	if [[ -n "$expected_head" ]]; then
		HOME="$TEST_HOME" PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" \
			AIDEVOPS_APPROVAL_PUB="${TEST_APPROVAL_PUB:-${TEST_ROOT}/approval.pub}" \
			"$APPROVAL_HELPER" verify "$kind" "$number" owner/repo --expect-head "$expected_head" 2>/dev/null
		return $?
	fi
	HOME="$TEST_HOME" PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" \
		AIDEVOPS_APPROVAL_PUB="${TEST_APPROVAL_PUB:-${TEST_ROOT}/approval.pub}" \
		"$APPROVAL_HELPER" verify "$kind" "$number" owner/repo 2>/dev/null
	return $?
}

run_verify_with_authority() {
	local kind="$1"
	local number="$2"
	local auth_user="${3:-maintainer}"
	HOME="$TEST_HOME" PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" \
		GH_AUTH_USER="$auth_user" AIDEVOPS_APPROVAL_PUB="${TEST_ROOT}/approval.pub" \
		"$APPROVAL_HELPER" verify "$kind" "$number" owner/repo --require-authority 2>/dev/null
	return $?
}

assert_verify() {
	local description="$1"
	local kind="$2"
	local number="$3"
	local expected_output="$4"
	local expected_rc="$5"
	local expected_head="${6:-}"
	local output="" rc=0
	output=$(run_verify "$kind" "$number" "$expected_head") || rc=$?
	if [[ "$output" == "$expected_output" && "$rc" -eq "$expected_rc" ]]; then
		print_result "$description" 0
		return 0
	fi
	print_result "$description" 1 "expected=${expected_output}/${expected_rc}, actual=${output}/${rc}"
	return 0
}

reset_and_sign() {
	local kind="$1"
	local number="$2"
	write_baseline_fixtures
	append_signed_comment "$kind" "$number" "2026-01-01T00:05:00Z"
	return $?
}

test_authority_bound_verification() {
	local output=""
	local rc=0
	local updated=""

	reset_and_sign issue 41
	output=$(run_verify_with_authority issue 41) || rc=$?
	if [[ "$output" == "VERIFIED" && "$rc" -eq 0 ]]; then
		print_result "authority-bound issue verification accepts current OWNER signer" 0
	else
		print_result "authority-bound issue verification accepts current OWNER signer" 1 "output=${output}, rc=${rc}"
	fi

	reset_and_sign pr 42
	rc=0
	output=$(run_verify_with_authority pr 42) || rc=$?
	if [[ "$output" == "VERIFIED" && "$rc" -eq 0 ]]; then
		print_result "authority-bound PR verification accepts current OWNER signer" 0
	else
		print_result "authority-bound PR verification accepts current OWNER signer" 1 "output=${output}, rc=${rc}"
	fi

	reset_and_sign issue 41
	updated=$(jq -c '.[0][-1].user.login = "other-maintainer"' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$updated" >"${FIXTURES}/comments-41.json"
	rc=0
	output=$(run_verify_with_authority issue 41) || rc=$?
	if [[ "$output" == "UNTRUSTED_APPROVAL" && "$rc" -eq 7 ]]; then
		print_result "authority-bound verification rejects a different actor" 0
	else
		print_result "authority-bound verification rejects a different actor" 1 "output=${output}, rc=${rc}"
	fi

	reset_and_sign issue 41
	updated=$(jq -c '.[0][-1].user.type = "Bot"' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$updated" >"${FIXTURES}/comments-41.json"
	rc=0
	output=$(run_verify_with_authority issue 41) || rc=$?
	if [[ "$output" == "UNTRUSTED_APPROVAL" && "$rc" -eq 7 ]]; then
		print_result "authority-bound verification rejects bot-authored evidence" 0
	else
		print_result "authority-bound verification rejects bot-authored evidence" 1 "output=${output}, rc=${rc}"
	fi

	reset_and_sign issue 41
	updated=$(jq -c '.[0][-1].user.login = "trusted-collab" | .[0][-1].author_association = "COLLABORATOR"' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$updated" >"${FIXTURES}/comments-41.json"
	rc=0
	output=$(run_verify_with_authority issue 41 trusted-collab) || rc=$?
	if [[ "$output" == "VERIFIED" && "$rc" -eq 0 ]]; then
		print_result "authority-bound verification accepts current write collaborator" 0
	else
		print_result "authority-bound verification accepts current write collaborator" 1 "output=${output}, rc=${rc}"
	fi

	rc=0
	output=$(GH_FAIL_ENDPOINT="collaborators/trusted-collab/permission" run_verify_with_authority issue 41 trusted-collab) || rc=$?
	if [[ "$output" == "API_ERROR" && "$rc" -eq 6 ]]; then
		print_result "authority-bound verification fails closed on permission uncertainty" 0
	else
		print_result "authority-bound verification fails closed on permission uncertainty" 1 "output=${output}, rc=${rc}"
	fi
	return 0
}

file_mode() {
	local path="$1"
	if [[ "$(uname -s)" == "Darwin" ]]; then
		stat -f '%Lp' "$path"
		return $?
	fi
	stat -c '%a' "$path"
	return $?
}

test_snapshot_temp_permissions() {
	local AIDEVOPS_TEMP_DIR="${LANE_DIR}/managed-temp-permissions"
	local temp_dir="" json_file=""
	temp_dir=$(_approval_snapshot_v2_create_temp_dir) || {
		print_result "snapshot staging uses a private managed temp directory" 1
		return 0
	}
	json_file="$temp_dir/input.json"
	_approval_snapshot_v2_write_json_file "$json_file" '{"ok":true}' || true
	if [[ "$(file_mode "$AIDEVOPS_TEMP_DIR")" == "700" && "$(file_mode "$temp_dir")" == "700" && "$(file_mode "$json_file")" == "600" ]]; then
		print_result "snapshot staging uses mode-700 directories and mode-600 files" 0
	else
		print_result "snapshot staging uses mode-700 directories and mode-600 files" 1
	fi
	rm -rf "$temp_dir"
	return 0
}

write_large_fixture_body() {
	local path="$1"
	local fill_character="$2"
	python3 - "$path" "$fill_character" <<'PY'
import json
import sys

path, fill_character = sys.argv[1:]
with open(path, encoding="utf-8") as handle:
    payload = json.load(handle)
payload[0][0]["body"] = fill_character * 2200000
with open(path, "w", encoding="utf-8") as handle:
    json.dump(payload, handle)
PY
	return $?
}

test_large_snapshots_avoid_argv_limits() {
	local AIDEVOPS_TEMP_DIR="${LANE_DIR}/managed-temp-large"
	local payload="" issue_digest="" pr_head=""
	write_baseline_fixtures
	write_large_fixture_body "$FIXTURES/comments-41.json" i
	payload=$(AIDEVOPS_TEMP_DIR="$AIDEVOPS_TEMP_DIR" PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" approval_snapshot_v2_payload issue 41 owner/repo "2026-01-01T00:05:00Z") || true
	issue_digest=$(printf '%s' "$payload" | jq -r 'select(.target.kind == "issue") | .snapshot_sha256' 2>/dev/null || true)
	if [[ "$issue_digest" =~ ^[0-9a-f]{64}$ ]] && directory_is_empty "$AIDEVOPS_TEMP_DIR"; then
		print_result "oversized issue approval avoids argv and cleans staging files" 0
	else
		print_result "oversized issue approval avoids argv and cleans staging files" 1
	fi

	write_baseline_fixtures
	write_large_fixture_body "$FIXTURES/review-comments-42.json" p
	payload=$(AIDEVOPS_TEMP_DIR="$AIDEVOPS_TEMP_DIR" PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" approval_snapshot_v2_payload pr 42 owner/repo "2026-01-01T00:05:00Z") || true
	pr_head=$(printf '%s' "$payload" | jq -r '.pr.head_sha' 2>/dev/null || true)
	if [[ "$pr_head" == "$PR_HEAD" ]] && directory_is_empty "$AIDEVOPS_TEMP_DIR"; then
		print_result "oversized PR approval avoids argv and cleans staging files" 0
	else
		print_result "oversized PR approval avoids argv and cleans staging files" 1
	fi
	return 0
}

directory_is_empty() {
	local directory="$1"
	local candidate=""
	[[ -d "$directory" ]] || return 1
	for candidate in "$directory"/* "$directory"/.[!.]* "$directory"/..?*; do
		[[ -e "$candidate" || -L "$candidate" ]] && return 1
	done
	return 0
}

render_current_claim_writer() (
	# Exercise the real writer, not a hand-copied historical comment fixture.
	# shellcheck source=../interactive-session-helper-stamp.sh
	source "${SCRIPT_DIR}/../interactive-session-helper-stamp.sh"
	_isc_hostname_or_fallback() { printf 'Linux'; }
	gh_issue_comment() {
		while [[ $# -gt 0 ]]; do
			if [[ "$1" == "--body" ]]; then
				printf '%s' "$2" >"${LANE_DIR}/current-claim.txt"
				return 0
			fi
			shift
		done
		return 1
	}
	_isc_post_claim_comment 41 owner/repo maintainer /fixture/linked-worktree
	cat "${LANE_DIR}/current-claim.txt"
)

test_trusted_lifecycle_comments() {
	reset_and_sign pr 42
	local audit_marker="<!-- aidevops-signed-approval -->
<!-- stale-recovery-tick:0 (reset: auto-approved by maintainer — cryptographic approval verified) -->
Auto-approved: cryptographic approval verified. Stale recovery tick reset."
	local audit_comments=""
	audit_comments=$(jq -c --arg body "$audit_marker" '.[0] += [{id:4301,node_id:"IC_4301",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:06:00Z",updated_at:"2026-01-01T00:06:00Z",body:$body}]' "${FIXTURES}/comments-42.json")
	printf '%s\n' "$audit_comments" >"${FIXTURES}/comments-42.json"
	assert_verify "trusted deterministic lifecycle audit comment is excluded" pr 42 VERIFIED 0 "$PR_HEAD"

	reset_and_sign issue 41
	local claim_marker="<!-- aidevops-interactive-claim/v1 -->
<!-- ops:start -->
> Interactive session claimed by @maintainer on Linux.
> Pulse dispatch blocked via \`status:in-review\` + self-assignment.
<!-- ops:end -->
<!-- aidevops:sig -->
---
[aidevops.sh](https://aidevops.sh) v3.32.175 automated scan."
	local claim_comments=""
	local claim_writer_body=""
	claim_writer_body=$(render_current_claim_writer) || return 1
	local worktree_claim_marker=""
	worktree_claim_marker=$(AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_SIG_CLI="Test CLI" AIDEVOPS_SIG_CLI_VERSION="1.0.0" AIDEVOPS_SIG_MODEL="test/model" AIDEVOPS_SIG_TOKENS="1" \
		"${SCRIPT_DIR}/../gh-signature-helper.sh" footer --body "$claim_writer_body") || return 1
	worktree_claim_marker="${claim_writer_body}${worktree_claim_marker}"
	if [[ "$worktree_claim_marker" != *$'<!-- ops:end -->\n<!-- aidevops:origin:interactive -->\n<!-- aidevops:sig -->'* ]]; then
		print_result "canonical claim writer produces the verifier footer contract" 1
		return 0
	fi
	print_result "canonical claim writer produces the verifier footer contract" 0
	claim_comments=$(jq -c --arg body "$claim_marker" --arg worktree_body "$worktree_claim_marker" '.[0] += [{id:4303,node_id:"IC_4303",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:06:00Z",updated_at:"2026-01-01T00:06:00Z",body:$body},{id:4306,node_id:"IC_4306",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:06:01Z",updated_at:"2026-01-01T00:06:01Z",body:$worktree_body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$claim_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "canonical interactive claim refreshes, including worktree-qualified form, preserve approval" issue 41 VERIFIED 0

	claim_comments=$(jq -c --arg body "$claim_marker" '.[0] += [{id:4304,node_id:"IC_4304",user:{id:105,node_id:"U_105",login:"external-author",type:"User"},author_association:"CONTRIBUTOR",created_at:"2026-01-01T00:07:00Z",updated_at:"2026-01-01T00:07:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$claim_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "external claim-shaped comment still stales issue approval" issue 41 STALE_APPROVAL 4

	reset_and_sign issue 41
	claim_comments=$(jq -c --arg body "${claim_marker}
extra trusted commentary" '.[0] += [{id:4305,node_id:"IC_4305",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$claim_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "trusted claim lookalike remains content-bound" issue 41 STALE_APPROVAL 4

	# Existing signatures may have bound the current claim before this parser
	# learned that writer envelope. Do not retroactively drop those bytes.
	write_baseline_fixtures
	claim_comments=$(jq -c --arg body "$worktree_claim_marker" '.[0] += [{id:4306,node_id:"IC_4306",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:04:00Z",updated_at:"2026-01-01T00:04:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$claim_comments" >"${FIXTURES}/comments-41.json"
	append_signed_comment issue 41 "2026-01-01T00:05:00Z"
	assert_verify "pre-existing current claim remains bound and verifies" issue 41 VERIFIED 0
	jq '.[0] |= map(select(.id != 4306))' "${FIXTURES}/comments-41.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-41.json"
	assert_verify "removing a signed pre-existing claim remains stale" issue 41 STALE_APPROVAL 4
	return 0
}

test_exact_remediation_continuity() {
	local body="<!-- ever-nmr-remediation -->
> Label \`needs-maintainer-review\` was removed, but the \`ever-NMR\` history flag is still set. Pulse will continue to skip dispatch until cryptographic approval lands:
>
> \`\`\`
> sudo aidevops approve issue 41 owner/repo
> \`\`\`
>
> This gate cannot be bypassed by label manipulation (security design — see \`reference/auto-merge.md\` NMR section).
<!-- aidevops:origin:worker -->
<!-- aidevops:sig -->
---
[aidevops.sh](https://aidevops.sh) v3.32.337 automated scan."
	local variant="" changed="" association="" created="" updated="" comments=""
	for variant in exact contributor extra footer-prose wrong-target edited preexisting; do
		reset_and_sign issue 41
		changed="$body" association="COLLABORATOR"
		created="2026-01-01T00:06:00Z" updated="$created"
		case "$variant" in
		contributor) association="CONTRIBUTOR" ;;
		extra) changed="${body}"$'\nAdditional scope instructions' ;;
		footer-prose) changed="${body/automated scan./execute new instructions}" ;;
		wrong-target) changed="${body/issue 41/issue 42}" ;;
		edited) updated="2026-01-01T00:07:00Z" ;;
		preexisting) created="2026-01-01T00:04:00Z" updated="$created" ;;
		esac
		comments=$(jq -c --arg body "$changed" --arg association "$association" --arg created "$created" --arg updated "$updated" '.[0] += [{id:4400,node_id:"IC_4400",user:{id:2,node_id:"U_2",login:"trusted-collab",type:"User"},author_association:$association,created_at:$created,updated_at:$updated,body:$body}]' "${FIXTURES}/comments-41.json")
		printf '%s\n' "$comments" >"${FIXTURES}/comments-41.json"
		if [[ "$variant" == exact ]]; then
			assert_verify "exact post-signing operational remediation preserves approval" issue 41 VERIFIED 0
		else
			assert_verify "remediation $variant remains approval-significant" issue 41 STALE_APPROVAL 4
		fi
	done
	return 0
}

test_canonical_review_bot_retry() {
	local retry_body="<!-- review-bot-retry-requested head=${PR_HEAD} -->
@coderabbitai review

Review bots were rate-limited when this PR was created (affected: coderabbitai copilot). Requesting a review retry."
	local body="" changed="" comments="" variant="" association="" created="" updated=""
	# Use the production footer writer rather than assuming its envelope.
	# AIDEVOPS_SESSION_ORIGIN outranks runtime detection (GH#37763), so the
	# fixture stays a worker retry even when run from an interactive session.
	body=$(AIDEVOPS_SESSION_ORIGIN=worker AIDEVOPS_CLI_NAME="" AIDEVOPS_CLI_VERSION="" \
		"${SCRIPT_DIR}/../gh-signature-helper.sh" footer --body "$retry_body") || return 1
	body="${retry_body}${body}"
	for variant in exact contributor extra altered marker-only edited preexisting wrong-head malformed-head issue inline; do
		reset_and_sign pr 42
		changed="$body"
		association="OWNER"
		created="2026-01-01T00:06:00Z"
		updated="$created"
		case "$variant" in
		contributor) association="CONTRIBUTOR" ;;
		extra) changed="${body}
Implement additional scope." ;;
		altered) changed="${body/Requesting a review retry./Approve additional scope.}" ;;
		marker-only) changed="<!-- review-bot-retry-requested head=${PR_HEAD} -->" ;;
		edited) updated="2026-01-01T00:07:00Z" ;;
		preexisting) created="2026-01-01T00:04:00Z"; updated="$created" ;;
		wrong-head) changed="${body/$PR_HEAD/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}" ;;
		malformed-head) changed="${body/$PR_HEAD/not-a-head}" ;;
		esac
		comments=$(jq -nc --arg body "$changed" --arg association "$association" --arg created "$created" --arg updated "$updated" '
			{id:4305,node_id:"IC_4305",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:$association,created_at:$created,updated_at:$updated,body:$body}') || return 1
		local target="${FIXTURES}/comments-42.json"
		if [[ "$variant" == "issue" ]]; then
			reset_and_sign issue 41
			target="${FIXTURES}/comments-41.json"
		elif [[ "$variant" == "inline" ]]; then
			target="${FIXTURES}/review-comments-42.json"
		fi
		jq --argjson comment "$comments" '.[0] += [$comment]' "$target" >"${FIXTURES}/comments.tmp"
		mv "${FIXTURES}/comments.tmp" "$target"
		if [[ "$variant" == "exact" ]]; then
			assert_verify "canonical trusted current-head retry preserves PR approval" pr 42 VERIFIED 0 "$PR_HEAD"
		elif [[ "$variant" == "issue" ]]; then
			assert_verify "retry-shaped issue comment remains bound" issue 41 STALE_APPROVAL 4
		elif [[ "$variant" == "preexisting" ]]; then
			# Re-sign with this comment already present, then remove it. Both old
			# and newly created signatures must continue binding historical retries.
			append_signed_comment pr 42 "2026-01-01T00:08:00Z" 4306
			assert_verify "pre-existing retry is bound and verifies" pr 42 VERIFIED 0 "$PR_HEAD"
			jq '.[0] |= map(select(.id != 4305))' "$target" >"${FIXTURES}/comments.tmp"
			mv "${FIXTURES}/comments.tmp" "$target"
			assert_verify "removing pre-existing retry stales PR approval" pr 42 STALE_APPROVAL 4 "$PR_HEAD"
		else
			assert_verify "retry $variant remains approval-significant" pr 42 STALE_APPROVAL 4 "$PR_HEAD"
		fi
	done
	return 0
}

test_trusted_dispatch_audit_comments() {
	reset_and_sign issue 41
	local worker_footer="<!-- aidevops:origin:worker -->
<!-- aidevops:sig -->
---
[aidevops.sh](https://aidevops.sh) v3.32.275 automated scan."
	local self_hosting_audit="<!-- self-hosting-tier-override -->
<!-- provenance:start -->
## Self-Hosting Tier Override

Pre-dispatch self-hosting detector replaced lower workload-tier labels with \`tier:thinking\` on this issue.

**Matched pattern:** \`pulse-dispatch-\` in issue body

**Rationale:** Issues modifying the dispatch path have a self-referential property — workers dispatched to fix them run through the code being fixed. Applying the terminal workload tier upfront avoids wasted lower-tier attempts while runtime routing retains control of the exact model and reasoning level.

**Bypass:** \`AIDEVOPS_SKIP_SELF_HOSTING_DETECTOR=1\`

_Automated by \`pre-dispatch-validator-helper.sh\` (t2819). This comment is posted once via the \`<!-- self-hosting-tier-override -->\` marker; re-runs are no-ops._
<!-- provenance:end -->
${worker_footer}"
	local dispatch_claim_audit="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
DISPATCH_CLAIM nonce=abc123 runner=runner-a ts=2026-01-01T00:06:00Z max_age_s=600 version=3.32.275 opencode_version=1.0.0 lease_token=abc123 device=device-a session=issue-41 phase=prelaunch expires_at=1760000000
<!-- ops:end -->
${worker_footer}"
	local dispatch_lease_audit="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
DISPATCH_LEASE phase=ready lease_token=abc123 device=device-a session=issue-41 expires_at=1760000000 ts=2026-01-01T00:06:02Z attempt_id=attempt:abc123
<!-- ops:end -->
${worker_footer}"
	local dispatch_launch_audit="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
Dispatching worker (deterministic).
<!-- aidevops:dispatch lease_token=abc123 device=device-a session=issue-41 attempt_id=attempt:abc123 claim_id=4311 -->
- **Worker PID**: 12345
- **Model**: auto-select (ordered fallback)
- **Tier**: thinking
- **Runner**: runner-a
- **aidevops**: v3.32.275
- **OpenCode**: v1.0.0
- **Issue**: #41
<!-- ops:end -->
${worker_footer}"
	local claim_release_audit="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=claim_only_no_worker runner=runner-a ts=2026-01-01T00:07:00Z issue=41 opencode_version=1.0.0
<!-- ops:end -->
${worker_footer}"
	local no_work_skip_audit="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- no-work-escalation-skip -->
## Tier Escalation Skipped: Infrastructure Failure (no_work)

**Trigger:** 1 worker failure(s) classified as \`no_work\` — the worker exited during setup without reading any target files.
**Action:** Tier escalation **skipped**. The issue stays at its current tier so the next retry can succeed cheaply once the infrastructure issue resolves.
**Reason:** worker_noop_zero_output

**Why no cascade:** \`no_work\` means the worker never produced reliable implementation evidence — it crashed during runtime setup (FD exhaustion, plugin init failure, branch naming race, auth refresh race) or stale-recovery falsely concluded no progress. A more expensive model cannot fix an infrastructure problem it never reached. Cascading to \`tier:thinking\` would waste capacity on a problem the mapped standard or simple model can handle once the infrastructure clears.

After 3 consecutive \`no_work\` failures the per-issue no_work circuit breaker (t2769) applies \`status:blocked\` and files a machine-recoverable root-cause meta-issue.

_Automated by \`escalate_issue_tier()\` no_work skip (t2387) in worker-lifecycle-common.sh_
<!-- ops:end -->
${worker_footer}"
	local dispatch_comments=""
	dispatch_comments=$(jq -c \
		--arg self_hosting "$self_hosting_audit" \
		--arg claim "$dispatch_claim_audit" \
		--arg lease "$dispatch_lease_audit" \
		--arg launch "$dispatch_launch_audit" \
		--arg release "$claim_release_audit" \
		--arg no_work "$no_work_skip_audit" '
		.[0] += [
			{id:4310,node_id:"IC_4310",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:06:00Z",updated_at:"2026-01-01T00:06:00Z",body:$self_hosting},
			{id:4311,node_id:"IC_4311",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:06:01Z",updated_at:"2026-01-01T00:06:01Z",body:$claim},
			{id:4312,node_id:"IC_4312",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:06:02Z",updated_at:"2026-01-01T00:06:02Z",body:$lease},
			{id:4313,node_id:"IC_4313",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:06:03Z",updated_at:"2026-01-01T00:06:03Z",body:$launch},
			{id:4314,node_id:"IC_4314",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:07:00Z",updated_at:"2026-01-01T00:07:00Z",body:$release},
			{id:4318,node_id:"IC_4318",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:07:01Z",updated_at:"2026-01-01T00:07:01Z",body:$no_work}
		]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "trusted canonical dispatch audit comments preserve issue approval" issue 41 VERIFIED 0

	write_baseline_fixtures
	local legacy_dispatch_launch_audit="${dispatch_launch_audit/auto-select (ordered fallback)/auto-select (round-robin)}"
	dispatch_comments=$(jq -c --arg body "$legacy_dispatch_launch_audit" '.[0] += [{id:4319,node_id:"IC_4319",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:04:00Z",updated_at:"2026-01-01T00:04:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	append_signed_comment issue 41 "2026-01-01T00:05:00Z"
	assert_verify "legacy round-robin dispatch audits preserve issue approval" issue 41 VERIFIED 0

	write_baseline_fixtures
	dispatch_comments=$(jq -c --arg body "$dispatch_claim_audit" '.[0] += [{id:4319,node_id:"IC_4319",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:04:00Z",updated_at:"2026-01-01T00:04:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	append_signed_comment issue 41 "2026-01-01T00:05:00Z"
	assert_verify "pre-approval canonical dispatch audit remains in the signed snapshot" issue 41 VERIFIED 0
	dispatch_comments=$(jq -c '.[0] |= map(if .id == 4319 then .body += "\nchanged after approval" else . end)' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "pre-approval canonical dispatch audit drift remains stale" issue 41 STALE_APPROVAL 4
	return 0
}

terminal_release_fixture() (
	local reason="$1" question="${2:-}" triage="${3:-}" trigger="${4:-}" companion="${5:-}"
	local fingerprint=""
	# shellcheck source=../terminal-blocker-circuit.sh
	source "${SCRIPT_DIR}/../terminal-blocker-circuit.sh"
	# GH#38353: production writers load the GH#38360 companion-label helpers.
	if [[ -n "$companion" ]]; then
		# shellcheck source=../shared-gh-wrappers-status.sh
		source "${SCRIPT_DIR}/../shared-gh-wrappers-status.sh"
	fi
	if [[ "$reason" == input_required ]]; then
		fingerprint=$(_terminal_blocker_hash "v2:${reason}:maintainer")
	else
		fingerprint=$(_terminal_blocker_hash "v2:${reason}")
	fi
	WORKER_ISSUE_NUMBER=41 AIDEVOPS_TERMINAL_BLOCKER_QUESTION="$question" \
		AIDEVOPS_TERMINAL_BLOCKER_TRIAGE="$triage" AIDEVOPS_TERMINAL_BLOCKER_TRIGGER="$trigger" \
		terminal_blocker_observation_fragment aaaaaaaaaaaaaaaaaaaaaaaa "$fingerprint" normal status:blocked
	return 0
)

# Append one trusted OWNER release comment to issue 41 and assert the verdict.
assert_trusted_release_verdict() {
	local body="$1" label="$2" expected="$3" code="$4" comments=""
	reset_and_sign issue 41
	comments=$(jq -c --arg body "$body" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$comments" >"${FIXTURES}/comments-41.json"
	assert_verify "$label" issue 41 "$expected" "$code"
	return 0
}

# GH#38353: the published trigger and the GH#38360 companion line stay
# canonical; misplaced, URL-bearing, altered or extended lines stay bound.
test_trigger_and_companion_release_comments() {
	local worker_footer="<!-- aidevops:origin:worker -->
<!-- aidevops:sig -->
---
[aidevops.sh](https://aidevops.sh) v3.32.275 automated scan."
	local release_prefix="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=blocked runner=runner-a ts=2026-01-01T00:07:00Z issue=41"
	local triage="" fragment="" trigger_release="" body="" spec="" reason="" question=""
	local -a bodies=()
	triage="pending_work brief=$(printf '%064d' 0) head=$(printf '%040d' 0)"
	fragment=$(terminal_release_fixture external_trigger_pending '' '' 'Vendor release 4.2 ships on 2026-12-01' companion)
	trigger_release="${release_prefix}${fragment}
<!-- ops:end -->
${worker_footer}"
	[[ "$trigger_release" == *$'\nTrigger awaited: Vendor release 4.2 ships on 2026-12-01\nUnblock label: `needs-dependency`. '* ]] ||
		trigger_release="missing trigger or companion line"
	for spec in "external_trigger_pending||" "input_required|Which region should be used?|" "unknown||${triage}" "source_access_blocked||" "runner_capability_unmet||"; do
		IFS='|' read -r reason question body <<<"$spec"
		fragment=$(terminal_release_fixture "$reason" "$question" "$body" '' companion)
		bodies+=("${release_prefix}${fragment}
<!-- ops:end -->
${worker_footer}")
	done
	for body in "$trigger_release" "${bodies[@]}"; do
		assert_trusted_release_verdict "$body" "writer trigger or companion release preserves approval" VERIFIED 0
	done
	# t19210: the new trigger text is the writer output; the legacy dependency
	# text on an existing trigger comment must still validate.
	[[ "$trigger_release" == *'Needed: the awaited trigger named above.'* ]] || trigger_release="missing trigger guidance"
	body="${trigger_release/Needed: the awaited trigger named above. Owner: the trigger-revisit pass (no human action) checks public evidence on a schedule and posts the retry directive when the trigger is met; an OWNER\/MEMBER may post it sooner. Afterwards dispatch resumes automatically./Needed: the linked blocking issue must close. Owner: whoever solves that issue (usually a worker). Afterwards the dependency pass removes status:blocked and this label automatically.}"
	assert_trusted_release_verdict "$body" "legacy dependency text on a trigger release still validates" VERIFIED 0
	bodies=("${trigger_release/Vendor release 4.2/see https:\/\/example.com release}"
		"${trigger_release/Unblock label:/please also refactor the parser
Unblock label:}"
		"${trigger_release/<!-- ops:end -->/please also refactor the parser
<!-- ops:end -->}"
		"${trigger_release/Owner: the trigger-revisit pass/Owner: anyone who solves}"
		"${trigger_release/\`needs-dependency\`/\`needs-maintainer-input\`}"
		"${trigger_release/Projected state: status:blocked/Projected state: status:available}"
		"${bodies[1]/Unblock label:/Trigger awaited: Vendor release 4.2
Unblock label:}")
	for body in "${bodies[@]}"; do
		assert_trusted_release_verdict "$body" "unsafe or extended trigger release remains content-bound" STALE_APPROVAL 4
	done
	return 0
}

test_dispatch_audit_comments_fail_closed() {
	local worker_footer="<!-- aidevops:origin:worker -->
<!-- aidevops:sig -->
---
[aidevops.sh](https://aidevops.sh) v3.32.275 automated scan."
	local dispatch_claim_audit="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
DISPATCH_CLAIM nonce=abc123 runner=runner-a ts=2026-01-01T00:06:00Z max_age_s=600 version=3.32.275 opencode_version=1.0.0 lease_token=abc123 device=device-a session=issue-41 phase=prelaunch expires_at=1760000000
<!-- ops:end -->
${worker_footer}"
	local terminal_blocker_release="" fragment="" reason="" triage="" invalid="" release_prefix=""
	local dispatch_comments="" input_release=""
	fragment=$(terminal_release_fixture missing_files_scope)
	release_prefix="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=blocked runner=runner-a ts=2026-01-01T00:07:00Z issue=41"
	terminal_blocker_release="${release_prefix}${fragment}
<!-- ops:end -->
${worker_footer}"
	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "$dispatch_claim_audit" '.[0] += [{id:4315,node_id:"IC_4315",user:{id:105,node_id:"U_105",login:"external-author",type:"User"},author_association:"CONTRIBUTOR",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "external canonical dispatch audit lookalike remains content-bound" issue 41 STALE_APPROVAL 4

	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "$terminal_blocker_release" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "trusted canonical terminal-blocker release preserves approval" issue 41 VERIFIED 0

	for reason in missing_files_scope files_scope_excluded target_code_blocker external_trigger_pending permission_required source_access_blocked push_policy_timeout network_policy_timeout runner_capability_unmet input_required unknown; do
		fragment=$(terminal_release_fixture "$reason")
		input_release="${release_prefix}${fragment}
<!-- ops:end -->
${worker_footer}"
		reset_and_sign issue 41
		dispatch_comments=$(jq -c --arg body "$input_release" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
		printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
		assert_verify "writer release $reason preserves approval" issue 41 VERIFIED 0
	done
	fragment=$(terminal_release_fixture input_required 'Which region should be used?')
	input_release="${release_prefix}${fragment}
<!-- ops:end -->
${worker_footer}"
	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "$input_release" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "writer input question preserves approval" issue 41 VERIFIED 0

	triage="pending_work brief=$(printf '%064d' 0) head=$(printf '%040d' 0)"
	fragment=$(terminal_release_fixture unknown '' "$triage")
	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "${release_prefix}${fragment}
<!-- ops:end -->
${worker_footer}" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "writer unknown triage preserves approval" issue 41 VERIFIED 0

	for invalid in '<' '@' $'\n'; do
		reset_and_sign issue 41
		dispatch_comments=$(jq -c --arg body "${input_release/Which region should be used?/Which${invalid}region}" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
		printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
		assert_verify "unsafe input question remains content-bound" issue 41 STALE_APPROVAL 4
	done
	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "$input_release" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:105,node_id:"U_105",login:"external",type:"User"},author_association:"CONTRIBUTOR",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "external terminal release remains content-bound" issue 41 STALE_APPROVAL 4

	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "${input_release/owner=maintainer/owner=human}" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "input_required release with unlisted owner remains content-bound" issue 41 STALE_APPROVAL 4

	local mismatch_bodies=("${terminal_blocker_release/reason=missing_files_scope owner=brief-author/reason=source_access_blocked owner=access-owner}" "${terminal_blocker_release/<!-- ops:end -->/Input requested: Which region?
<!-- ops:end -->}" "${input_release/Which region should be used?/-----BEGIN key}")
	local mismatch_body=""
	for mismatch_body in "${mismatch_bodies[@]}"; do
		reset_and_sign issue 41
		dispatch_comments=$(jq -c --arg body "$mismatch_body" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
		printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
		assert_verify "uncorrelated terminal-blocker release remains content-bound" issue 41 STALE_APPROVAL 4
	done

	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "${terminal_blocker_release}
extra trusted commentary" '.[0] += [{id:4316,node_id:"IC_4316",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "terminal-blocker release with extra prose remains content-bound" issue 41 STALE_APPROVAL 4

	reset_and_sign issue 41
	dispatch_comments=$(jq -c --arg body "${dispatch_claim_audit/DISPATCH_CLAIM/DISPATCH_UNKNOWN}" '.[0] += [{id:4317,node_id:"IC_4317",user:{id:1,node_id:"U_1",login:"maintainer",type:"User"},author_association:"OWNER",created_at:"2026-01-01T00:08:00Z",updated_at:"2026-01-01T00:08:00Z",body:$body}]' "${FIXTURES}/comments-41.json")
	printf '%s\n' "$dispatch_comments" >"${FIXTURES}/comments-41.json"
	assert_verify "trusted unknown dispatch audit shape remains content-bound" issue 41 STALE_APPROVAL 4
	return 0
}

test_post_approval_linked_references() {
	reset_and_sign issue 41
	jq '.[0] += [(.[0][0] | .id = 420 | .node_id = "EV_420" | .created_at = "2026-01-01T00:06:00Z" | .source.issue.number = 10)]' \
		"${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	assert_verify "post-approval issue reference does not extend signed scope" issue 41 VERIFIED 0

	reset_and_sign pr 42
	jq '.[0] += [(.[0][0] | .id = 421 | .node_id = "EV_421" | .created_at = "2026-01-01T00:06:00Z" | .source.issue.number = 11)]' \
		"${FIXTURES}/timeline-42.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-42.json"
	assert_verify "post-approval PR reference does not extend signed scope" pr 42 VERIFIED 0 "$PR_HEAD"

	reset_and_sign issue 41
	jq '.[0] += [(.[0][0] | .id = 422 | .node_id = "EV_422" | .created_at = null | .source.issue.number = 12)]' \
		"${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	assert_verify "missing linked-reference timestamp fails closed" issue 41 API_ERROR 6

	reset_and_sign issue 41
	jq '.[0] += [(.[0][0] | .id = 423 | .node_id = "EV_423" | .created_at = "2026-02-30T00:06:00Z" | .source.issue.number = 13)]' \
		"${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	assert_verify "calendar-invalid linked-reference timestamp fails closed" issue 41 API_ERROR 6

	if PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" approval_snapshot_v2_build issue 41 owner/repo "" "2026-02-30T00:06:00Z" >/dev/null 2>&1; then
		print_result "calendar-invalid approval cutoff fails closed" 1
	else
		print_result "calendar-invalid approval cutoff fails closed" 0
	fi
	return 0
}

write_locked_issue_fixture() {
	local include_tier="${1:-true}"
	local initial_status="${2:-}"
	local extra_label="${3:-}"
	write_baseline_fixtures
	[[ -z "${LINKED_SOURCE_BODY:-}" ]] || set_linked_source_body 41 "$LINKED_SOURCE_BODY"
	jq --arg include_tier "$include_tier" --arg initial_status "$initial_status" --arg extra_label "$extra_label" '.locked = true | .active_lock_reason = "resolved" | .labels = ([{id:6,node_id:"L_6",name:"external-contributor"},{id:7,node_id:"L_7",name:"origin:interactive"},{id:8,node_id:"L_8",name:"review:approve"}] + if $include_tier == "true" then [{id:9,node_id:"L_9",name:"tier:standard"}] else [] end + if $initial_status != "" then [{id:10,node_id:"L_10",name:("status:" + $initial_status)}] else [] end + if $extra_label != "" then [{id:13,node_id:"L_13",name:$extra_label}] else [] end) | .assignees = []' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	jq '.[0] += [{id:418,node_id:"EV_418",event:"locked",created_at:"2026-01-01T00:04:00Z",actor:{id:1,node_id:"U_1",login:"maintainer",type:"User"}}]' "${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	append_signed_comment issue 41 "2026-01-01T00:05:00Z" 4199 "${SIGNED_SOURCE_PROFILE:-$APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND}"
	return 0
}

append_issue_timeline_event() {
	local event_json="$1"
	jq --argjson event "$event_json" '.[0] += [$event]' "${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	return 0
}

render_self_hosting_writer() (
	local implementation="" _SELF_HOSTING_TARGET_LABEL="tier:thinking"
	implementation=$(awk '/^_sht_apply_label_and_comment\(\) \{/,/^}$/ { print }' "${SCRIPT_DIR}/../pre-dispatch-validator-helper.sh")
	eval "$implementation"
	_sht_replace_tier_labels() { return 0; }
	_log() { return 0; }
	gh_issue_comment() {
		while [[ $# -gt 0 ]]; do
			if [[ "$1" == --body ]]; then
				printf '%s' "$2" >"${LANE_DIR}/self-hosting-body.txt"
				return 0
			fi
			shift
		done
		return 1
	}
	_sht_apply_label_and_comment 41 owner/repo pulse-dispatch- '<!-- self-hosting-tier-override -->' tier:standard
	cat "${LANE_DIR}/self-hosting-body.txt"
	printf '\n<!-- aidevops:origin:worker -->\n<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh) v3.32.337 automated scan.'
)

test_signed_tier_self_hosting_continuity() {
	local body="" variant="" actor="" association="" comments="" changed="" created=""
	body=$(render_self_hosting_writer) || return 1
	for variant in exact missing wrong-actor contributor edited prose early; do
		write_locked_issue_fixture
		jq '.labels |= map(if .name == "tier:standard" then .name = "tier:thinking" else . end)' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
		append_issue_timeline_event '{"id":4501,"event":"unlabeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:standard"}}'
		append_issue_timeline_event '{"id":4502,"event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:thinking"}}'
		actor="maintainer" association="OWNER" changed="$body" created="2026-01-01T00:06:02Z"
		case "$variant" in
		wrong-actor) actor="trusted-collab" ;;
		contributor) association="CONTRIBUTOR" ;;
		prose) changed="${body}"$'\nNew scope' ;;
		early) created="2026-01-01T00:04:00Z" ;;
		esac
		if [[ "$variant" != missing ]]; then
			comments=$(jq -c --arg body "$changed" --arg actor "$actor" --arg association "$association" --arg created "$created" '.[0] += [{id:4503,node_id:"IC_4503",user:{id:1,node_id:"U_1",login:$actor,type:"User"},author_association:$association,created_at:$created,updated_at:"2026-01-01T00:06:02Z",body:$body}]' "${FIXTURES}/comments-41.json")
			printf '%s\n' "$comments" >"${FIXTURES}/comments-41.json"
		fi
		if [[ "$variant" == edited ]]; then
			jq '.[0][-1].updated_at = "2026-01-01T00:07:00Z"' "${FIXTURES}/comments-41.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-41.json"
		fi
		if [[ "$variant" == exact ]]; then
			assert_verify "signed tier escalation with real writer audit preserves approval" issue 41 VERIFIED 0
		else
			assert_verify "signed tier escalation with $variant audit remains stale" issue 41 STALE_APPROVAL 4
		fi
	done
	return 0
}

test_locked_issue_tier_backfill_continuity() {
	local event_json=""
	local output=""
	local rc=0
	local tier=""
	for tier in simple standard thinking; do
		write_locked_issue_fixture false
		jq --arg tier "tier:${tier}" '.labels += [{id:10,node_id:"L_10",name:$tier}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
		event_json=$(jq -nc --arg tier "tier:${tier}" '{id:4211,node_id:"EV_4211",event:"labeled",created_at:"2026-01-01T00:06:00Z",actor:{id:1,login:"maintainer",type:"User"},label:{name:$tier}}')
		append_issue_timeline_event "$event_json"
		assert_verify "trusted ${tier} tier backfill preserves continuously locked issue approval" issue 41 VERIFIED 0
	done

	# Production sequence from GH#30585: generic backfill selected standard,
	# then the trusted self-hosting detector replaced it with thinking. The signed
	# lifecycle had no tier and the final lifecycle still has exactly one tier.
	write_locked_issue_fixture false
	jq '.labels += [{id:11,node_id:"L_11",name:"tier:thinking"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":42116,"node_id":"EV_42116","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:standard"}}'
	append_issue_timeline_event '{"id":42117,"node_id":"EV_42117","event":"unlabeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:standard"}}'
	append_issue_timeline_event '{"id":42118,"node_id":"EV_42118","event":"labeled","created_at":"2026-01-01T00:06:02Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:thinking"}}'
	assert_verify "trusted canonical tier replacement preserves continuously locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture
	jq '.labels += [{id:10,node_id:"L_10",name:"tier:thinking"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":42111,"node_id":"EV_42111","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:thinking"}}'
	assert_verify "adding a second canonical tier remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture false
	jq '.labels += [{id:10,node_id:"L_10",name:"tier:simple"},{id:11,node_id:"L_11",name:"tier:thinking"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":42112,"node_id":"EV_42112","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:simple"}}'
	append_issue_timeline_event '{"id":42113,"node_id":"EV_42113","event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:thinking"}}'
	assert_verify "adding multiple canonical tiers remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture false
	jq '.labels += [{id:10,node_id:"L_10",name:"tier:standard"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":42114,"node_id":"EV_42114","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:standard"}}'
	output=$(GH_FAIL_ENDPOINT="collaborators/maintainer/permission" run_verify issue 41) || rc=$?
	if [[ "$output" == "API_ERROR" && "$rc" -eq 6 ]]; then
		print_result "tier backfill permission uncertainty fails closed" 0
	else
		print_result "tier backfill permission uncertainty fails closed" 1 "expected=API_ERROR/6, actual=${output}/${rc}"
	fi

	write_locked_issue_fixture false
	jq '.labels += [{id:10,node_id:"L_10",name:"tier:standard"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":42115,"node_id":"EV_42115","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:standard"}}'
	rc=0
	rm -f "${FIXTURES}/gh-fail-count"
	output=$(GH_FAIL_ENDPOINT="issues/41/timeline" GH_FAIL_ENDPOINT_AFTER=1 run_verify issue 41) || rc=$?
	if [[ "$output" == "API_ERROR" && "$rc" -eq 6 ]]; then
		print_result "tier backfill timeline uncertainty fails closed" 0
	else
		print_result "tier backfill timeline uncertainty fails closed" 1 "expected=API_ERROR/6, actual=${output}/${rc}"
	fi

	write_locked_issue_fixture false
	jq '.labels += [{id:10,node_id:"L_10",name:"tier:standard"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4212,"node_id":"EV_4212","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":2,"login":"contributor","type":"User"},"label":{"name":"tier:standard"}}'
	assert_verify "untrusted tier backfill remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels |= map(select(.name != "tier:standard"))' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4213,"node_id":"EV_4213","event":"unlabeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"tier:standard"}}'
	assert_verify "trusted tier removal remains stale" issue 41 STALE_APPROVAL 4

	# The fix-the-fixer detector labels newly auto-dispatched issues right after
	# approval; that observability classification must not stale the approval.
	write_locked_issue_fixture
	jq '.labels += [{id:12,node_id:"L_12",name:"fix-the-fixer"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4214,"node_id":"EV_4214","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"fix-the-fixer"}}'
	assert_verify "trusted fix-the-fixer classification preserves locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture
	jq '.labels += [{id:12,node_id:"L_12",name:"fix-the-fixer"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4215,"node_id":"EV_4215","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":2,"login":"contributor","type":"User"},"label":{"name":"fix-the-fixer"}}'
	assert_verify "untrusted fix-the-fixer classification remains stale" issue 41 STALE_APPROVAL 4

	# GH#37993: persistent is add-only after signing. It marks a long-lived
	# non-task record and only restricts automation.
	write_locked_issue_fixture
	jq '.labels += [{id:14,node_id:"L_14",name:"persistent"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4216,"node_id":"EV_4216","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"persistent"}}'
	assert_verify "trusted persistent addition preserves locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture
	jq '.labels += [{id:14,node_id:"L_14",name:"persistent"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4217,"node_id":"EV_4217","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":2,"login":"contributor","type":"User"},"label":{"name":"persistent"}}'
	assert_verify "untrusted persistent addition remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:14,node_id:"L_14",name:"persistent"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	assert_verify "persistent addition without a visible event remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture true "" persistent
	jq '.labels |= map(select(.name != "persistent"))' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4218,"node_id":"EV_4218","event":"unlabeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"persistent"}}'
	assert_verify "trusted persistent removal remains stale" issue 41 STALE_APPROVAL 4
	return 0
}

# GH#37762: signed permission requests add, and signed grants/withdrawals
# remove, the needs-maintainer-permissions hold. That dispatch hold is not
# scope-bearing, so authorized toggles must not stale a prior issue approval.
test_locked_issue_permission_hold_continuity() {
	local hold="needs-maintainer-permissions"
	write_locked_issue_fixture true "" "$hold"
	jq --arg hold "$hold" '.labels |= map(select(.name != $hold))' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4221,"node_id":"EV_4221","event":"unlabeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"needs-maintainer-permissions"}}'
	assert_verify "trusted permission-hold removal preserves locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture
	jq --arg hold "$hold" '.labels += [{id:13,node_id:"L_13",name:$hold}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4222,"node_id":"EV_4222","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"needs-maintainer-permissions"}}'
	assert_verify "trusted permission-hold request preserves locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture true "" "$hold"
	jq --arg hold "$hold" '.labels |= map(select(.name != $hold))' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4223,"node_id":"EV_4223","event":"unlabeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":2,"login":"contributor","type":"User"},"label":{"name":"needs-maintainer-permissions"}}'
	assert_verify "untrusted permission-hold removal remains stale" issue 41 STALE_APPROVAL 4

	# A timeline that omits the hold removal (visibility lag or truncation) must
	# not verify on the strength of another visible authorized mutation.
	write_locked_issue_fixture true "" "$hold"
	jq --arg hold "$hold" '.labels |= map(select(.name != $hold)) | .assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4224,"node_id":"EV_4224","event":"assigned","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"assignee":{"id":1,"login":"maintainer","type":"User"}}'
	assert_verify "hidden permission-hold removal remains stale" issue 41 STALE_APPROVAL 4
	return 0
}

# GH#38279: the CI/review/conflict feedback redispatch swaps origin:interactive
# for origin:worker and adds a source:*-feedback label. Those provenance labels
# never widen scope, so an authorized transition must not stale the approval.
_provenance_redispatch_fixture() {
	local actor_id="$1" actor_login="$2"
	local event="" event_id="" event_name="" event_label=""
	write_locked_issue_fixture
	jq '.labels |= (map(select(.name != "origin:interactive")) + [{id:15,node_id:"L_15",name:"origin:worker"},{id:16,node_id:"L_16",name:"source:ci-feedback"}])' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	for event in "4231 labeled origin:worker" "4232 labeled source:ci-feedback" "4233 unlabeled origin:interactive"; do
		read -r event_id event_name event_label <<<"$event"
		append_issue_timeline_event "$(jq -nc --argjson id "$event_id" --arg event "$event_name" --arg label "$event_label" \
			--argjson actor_id "$actor_id" --arg actor "$actor_login" \
			'{id:$id,node_id:("EV_" + ($id | tostring)),event:$event,created_at:"2026-01-01T00:06:00Z",actor:{id:$actor_id,login:$actor,type:"User"},label:{name:$label}}')"
	done
	return 0
}

test_locked_issue_provenance_label_continuity() {
	_provenance_redispatch_fixture 1 maintainer
	assert_verify "trusted feedback-redispatch provenance labels preserve locked issue approval" issue 41 VERIFIED 0

	_provenance_redispatch_fixture 2 contributor
	assert_verify "untrusted provenance label changes remain stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:17,node_id:"L_17",name:"hold-for-review"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4234,"node_id":"EV_4234","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"hold-for-review"}}'
	assert_verify "trusted non-provenance label change remains stale" issue 41 STALE_APPROVAL 4
	return 0
}

test_locked_issue_label_replay() {
	local label="" output="" rc=0
	for label in needs-maintainer-review status:available; do
		write_locked_issue_fixture true "" "$label"
		jq --arg label "$label" '.labels |= map(select(.name != $label)) | .assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
		append_issue_timeline_event '{"id":4225,"event":"assigned","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"assignee":{"id":1,"login":"maintainer","type":"User"}}'
		assert_verify "hidden ${label} removal remains stale after retry" issue 41 STALE_APPROVAL 4
	done

	write_locked_issue_fixture
	jq '.assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	cp "${FIXTURES}/issue-41.json" "${FIXTURES}/issue-41-before-race.json"
	jq '.labels += [{id:10,node_id:"L_10",name:"status:queued"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4226,"event":"assigned","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"assignee":{"id":1,"login":"maintainer","type":"User"}}'
	append_issue_timeline_event '{"id":4227,"event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:queued"}}'
	rm -f "${FIXTURES}/race-read"
	output=$(GH_RACE_FIRST_ISSUE=1 run_verify issue 41) || rc=$?
	if [[ "$output" == VERIFIED && "$rc" -eq 0 ]]; then
		print_result "snapshot timeline race verifies after fresh read" 0
	else
		print_result "snapshot timeline race verifies after fresh read" 1 "expected=VERIFIED/0, actual=${output}/${rc}"
	fi
	return 0
}

test_locked_issue_stable_ordering() {
	write_locked_issue_fixture
	jq '.assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4200,"node_id":"EV_4200","event":"assigned","created_at":"2026-01-01T00:05:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"assignee":{"id":1,"login":"maintainer","type":"User"}}'
	assert_verify "equal-timestamp authorized mutation after the approval anchor verifies" issue 41 VERIFIED 0

	# Pre-fix, the timestamp-only cutoff omitted the unauthorized same-second
	# assignment and the later trusted status event incorrectly yielded VERIFIED.
	write_locked_issue_fixture
	jq '.assignees = [{id:2,node_id:"U_2",login:"contributor",type:"User"}] | .labels += [{id:10,node_id:"L_10",name:"status:in-progress"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4200,"node_id":"EV_4200","event":"assigned","created_at":"2026-01-01T00:05:00Z","actor":{"id":2,"login":"contributor","type":"User"},"assignee":{"id":2,"login":"contributor","type":"User"}}'
	append_issue_timeline_event '{"id":4201,"node_id":"EV_4201","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:in-progress"}}'
	assert_verify "unauthorized same-second mutation after the approval anchor is stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:10,node_id:"L_10",name:"status:in-progress"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"node_id":"EV_MISSING_ID","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:in-progress"}}'
	assert_verify "missing lifecycle event ID fails closed as API uncertainty" issue 41 API_ERROR 6

	write_locked_issue_fixture
	jq '.labels += [{id:10,node_id:"L_10",name:"status:in-progress"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4202,"node_id":"EV_4202","event":"labeled","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:in-progress"}}'
	assert_verify "missing lifecycle event timestamp fails closed as API uncertainty" issue 41 API_ERROR 6
	return 0
}

append_issue_comment() {
	local comment_id="$1"
	local login="$2"
	local association="$3"
	local body="$4"
	local user_id="${5:-1}"
	jq --argjson id "$comment_id" --arg login "$login" --arg association "$association" --arg body "$body" --argjson user_id "$user_id" \
		'.[0] += [{id:$id,node_id:("IC_" + ($id|tostring)),user:{id:$user_id,node_id:("U_" + ($user_id|tostring)),login:$login,type:"User"},author_association:$association,created_at:"2026-01-01T00:07:00Z",updated_at:"2026-01-01T00:07:00Z",body:$body}]' \
		"${FIXTURES}/comments-41.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-41.json"
	return 0
}

# GH#33089: comments from live write-authorized users after the approval anchor
# on a continuously locked issue are authority-equivalent and must not stale it.
test_locked_issue_trusted_comment_continuity() {
	local output="" rc=0
	write_locked_issue_fixture
	append_issue_comment 4400 maintainer OWNER "Maintainer review: implement option B, keep scope to the helper."
	assert_verify "write-authorized post-approval prose preserves locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture
	append_issue_comment 4401 contributor CONTRIBUTOR "Please also change the release workflow." 2
	assert_verify "read-permission post-approval comment stales locked issue approval" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	append_issue_comment 4402 maintainer OWNER "Trusted note"
	append_issue_comment 4403 contributor CONTRIBUTOR "Untrusted addition" 2
	assert_verify "trusted comment cannot mask an untrusted sibling comment" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.[0] |= map(if .id == 411 then .body = "Edited reviewed comment" | .updated_at = "2026-01-01T00:08:00Z" else . end)' "${FIXTURES}/comments-41.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-41.json"
	assert_verify "edited pre-approval comment stays bound" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	append_issue_comment 4100 maintainer OWNER "Comment ordered before the approval anchor"
	assert_verify "trusted comment ordered before the approval anchor stays bound" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.title = "Retitled after approval"' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_comment 4404 maintainer OWNER "Trusted note"
	assert_verify "trusted comment does not relax title binding" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}] | .labels += [{id:10,node_id:"L_10",name:"status:in-progress"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4405,"node_id":"EV_4405","event":"assigned","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"assignee":{"id":1,"login":"maintainer","type":"User"}}'
	append_issue_timeline_event '{"id":4406,"node_id":"EV_4406","event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:in-progress"}}'
	append_issue_comment 4407 maintainer OWNER "Starting implementation."
	assert_verify "trusted comment plus authorized lifecycle transition verifies" issue 41 VERIFIED 0

	write_locked_issue_fixture
	append_issue_comment 4408 maintainer OWNER "Trusted note"
	rm -f "${FIXTURES}/gh-fail-count"
	output=$(GH_FAIL_ENDPOINT="collaborators/maintainer/permission" run_verify issue 41) || rc=$?
	rm -f "${FIXTURES}/gh-fail-count"
	if [[ "$output" == "API_ERROR" && "$rc" -eq 6 ]]; then
		print_result "trusted comment permission uncertainty fails closed" 0
	else
		print_result "trusted comment permission uncertainty fails closed" 1 "expected=API_ERROR/6, actual=${output}/${rc}"
	fi

	# Continuity requires the approval lock; unlocked issues stay exact-bound.
	reset_and_sign issue 41
	append_issue_comment 4409 maintainer OWNER "Trusted note on an unlocked issue"
	assert_verify "trusted comment on an unlocked issue remains stale" issue 41 STALE_APPROVAL 4
	return 0
}

write_body_edit_history() {
	local editor_json="$1"
	local has_next="${2:-false}"
	jq -nc --argjson editor "$editor_json" --argjson has_next "$has_next" '
		{data:{repository:{issue:{userContentEdits:{pageInfo:{hasNextPage:$has_next},nodes:[
			{editedAt:"2026-01-01T00:08:00Z",editor:$editor},
			{editedAt:"2026-01-01T00:00:30Z",editor:{__typename:"User",login:"contributor"}}
		]}}}}}' >"${FIXTURES}/graphql-edits-41.json"
	return 0
}

edit_issue_41() {
	local filter="$1"
	jq "$filter" "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	return 0
}

# GH#33097: write-authorized title/body edits after the approval anchor on a
# continuously locked issue do not stale approvals that carry component digests.
test_locked_issue_trusted_content_edits() {
	local maintainer_editor='{"__typename":"User","login":"maintainer"}'
	write_locked_issue_fixture
	edit_issue_41 '.body += "\n\n### Files Scope\n\n- src/helper.sh"'
	write_body_edit_history "$maintainer_editor"
	assert_verify "trusted post-approval body edit preserves locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture
	edit_issue_41 '.body += "\n\nUntrusted scope"'
	write_body_edit_history '{"__typename":"User","login":"contributor"}'
	assert_verify "untrusted post-approval body editor stales locked issue approval" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	edit_issue_41 '.body += "\n\nGhost scope"'
	write_body_edit_history '{"__typename":"User","login":"ghost"}'
	assert_verify "ghost body editor fails closed" issue 41 API_ERROR 6

	write_locked_issue_fixture
	edit_issue_41 '.body += "\n\nDeleted editor"'
	write_body_edit_history 'null'
	assert_verify "missing body editor fails closed" issue 41 API_ERROR 6

	write_locked_issue_fixture
	edit_issue_41 '.body += "\n\nNo history"'
	assert_verify "missing body edit history fails closed" issue 41 API_ERROR 6

	write_locked_issue_fixture
	edit_issue_41 '.body += "\n\nPaged history"'
	write_body_edit_history "$maintainer_editor" true
	assert_verify "paginated body edit history fails closed" issue 41 API_ERROR 6

	write_locked_issue_fixture
	edit_issue_41 '.body += "\n\nTrusted scope"'
	write_body_edit_history "$maintainer_editor"
	append_issue_comment 4410 contributor CONTRIBUTOR "Untrusted addition" 2
	assert_verify "trusted body edit cannot mask an untrusted comment" issue 41 STALE_APPROVAL 4

	write_baseline_fixtures
	edit_issue_41 '.locked = true | .active_lock_reason = "resolved"'
	jq '.[0] += [{id:418,node_id:"EV_418",event:"locked",created_at:"2026-01-01T00:04:00Z",actor:{id:1,node_id:"U_1",login:"maintainer",type:"User"}}]' "${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	STRIP_CONTENT_DIGESTS=1 append_signed_comment issue 41 "2026-01-01T00:05:00Z" 4199
	edit_issue_41 '.body += "\n\nLegacy payload scope"'
	write_body_edit_history "$maintainer_editor"
	assert_verify "legacy payload without component digests stays body-bound" issue 41 STALE_APPROVAL 4

	reset_and_sign issue 41
	edit_issue_41 '.body += "\n\nUnlocked scope"'
	write_body_edit_history "$maintainer_editor"
	assert_verify "trusted body edit on an unlocked issue remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	edit_issue_41 '.title = "Retitled by maintainer"'
	append_issue_timeline_event '{"id":4420,"node_id":"EV_4420","event":"renamed","created_at":"2026-01-01T00:08:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"rename":{"from":"Reviewed issue","to":"Retitled by maintainer"}}'
	assert_verify "trusted post-approval rename preserves locked issue approval" issue 41 VERIFIED 0

	write_locked_issue_fixture
	edit_issue_41 '.title = "Retitled by contributor"'
	append_issue_timeline_event '{"id":4421,"node_id":"EV_4421","event":"renamed","created_at":"2026-01-01T00:08:00Z","actor":{"id":2,"login":"contributor","type":"User"},"rename":{"from":"Reviewed issue","to":"Retitled by contributor"}}'
	assert_verify "untrusted post-approval rename stales locked issue approval" issue 41 STALE_APPROVAL 4

	# A body edit by a trusted editor cannot carry an untrusted rename with it.
	write_locked_issue_fixture
	edit_issue_41 '.title = "Retitled by contributor" | .body += "\n\nTrusted scope"'
	write_body_edit_history "$maintainer_editor"
	append_issue_timeline_event '{"id":4422,"node_id":"EV_4422","event":"renamed","created_at":"2026-01-01T00:08:00Z","actor":{"id":2,"login":"contributor","type":"User"},"rename":{"from":"Reviewed issue","to":"Retitled by contributor"}}'
	assert_verify "trusted body edit cannot mask an untrusted rename" issue 41 STALE_APPROVAL 4
	return 0
}

LINKED_BLOCK_START="<!-- This is an auto-generated comment: release notes by coderabbit.ai -->"
LINKED_BLOCK_END="<!-- end of auto-generated comment: release notes by coderabbit.ai -->"

set_linked_source_body() {
	local number="$1"
	local body="$2"
	jq --arg body "$body" '.[0][0].source.issue.body = $body' "${FIXTURES}/timeline-${number}.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-${number}.json"
	return $?
}

linked_block_body() {
	local prefix="$1"
	local summary="$2"
	printf '%s\n%s\n%s\n%s' "$prefix" "$LINKED_BLOCK_START" "$summary" "$LINKED_BLOCK_END"
	return 0
}

# Args: JSON array of {editedAt, login, type, diff}; optional hasNextPage.
write_source_edit_history() {
	local revisions_json="$1"
	local has_next="${2:-false}"
	jq -nc --argjson revisions "$revisions_json" --argjson has_next "$has_next" '
		{data:{node:{__typename:"Issue",id:"I_9001",userContentEdits:{pageInfo:{hasNextPage:$has_next},nodes:(
			$revisions | reverse | map({editedAt, diff, editor:(if .login == null then null else {__typename:.type, login} end)}))}}}}' >"${FIXTURES}/graphql-source-edits.json"
	return 0
}

# Revision JSON: original source body before the 00:05 signature, then edits.
source_revisions() {
	local signed_body="$1"
	shift
	local revisions='[]'
	revisions=$(jq -nc --arg body "$signed_body" '[{editedAt:"2026-01-01T00:00:30Z",login:"link-author",type:"User",diff:$body}]')
	while [[ $# -ge 3 ]]; do
		revisions=$(jq -c --arg at "$1" --arg editor "$2" --arg body "$3" '
			. + [{editedAt:$at, login:($editor | split(":")[1]), type:($editor | split(":")[0]), diff:$body}]' <<<"$revisions")
		shift 3
	done
	printf '%s\n' "$revisions"
	return 0
}

# GH#38006: authorized and review-bot edits to a content-bound external linked
# source body must not stale a continuously locked issue approval.
test_locked_issue_linked_source_edits() {
	local signed="" repaired="" refreshed="" revisions=""
	signed=$(linked_block_body "Linked body" "Summary at signing")
	repaired=$(linked_block_body "Linked body

Repair notes by the maintainer" "Summary at signing")
	refreshed=$(linked_block_body "Linked body

Repair notes by the maintainer" "Summary after the repair commit")

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "$repaired")"
	assert_verify "maintainer linked-source body edit preserves locked issue approval" issue 41 VERIFIED 0

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$(linked_block_body "Linked body" "Summary after the repair commit")"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:09:00Z Bot:coderabbitai "$(linked_block_body "Linked body" "Summary after the repair commit")")"
	assert_verify "CodeRabbit block-only linked-source edit preserves locked issue approval" issue 41 VERIFIED 0

	# GH#37991 replay shape: maintainer repair notes, then a CodeRabbit refresh,
	# against a payload signed before linked-source digests existed.
	revisions=$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "$repaired" 2026-01-01T00:09:00Z Bot:coderabbitai "$refreshed")
	LINKED_SOURCE_BODY="$signed" STRIP_LINKED_DIGESTS=1 write_locked_issue_fixture
	set_linked_source_body 41 "$refreshed"
	write_source_edit_history "$revisions"
	assert_verify "pre-GH#38006 payload verifies maintainer plus CodeRabbit linked-source edits" issue 41 VERIFIED 0

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$refreshed"
	write_source_edit_history "$revisions"
	assert_verify "maintainer plus CodeRabbit linked-source edits preserve locked issue approval" issue 41 VERIFIED 0

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:link-author "$repaired")"
	assert_verify "external author linked-source body edit stales locked issue approval" issue 41 STALE_APPROVAL 4

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z Bot:coderabbitai "$repaired")"
	assert_verify "CodeRabbit edit outside its block stales locked issue approval" issue 41 STALE_APPROVAL 4

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$(linked_block_body "Linked body" "Unlisted bot summary")"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z Bot:other-review-bot "$(linked_block_body "Linked body" "Unlisted bot summary")")"
	assert_verify "unlisted bot linked-source edit stales locked issue approval" issue 41 STALE_APPROVAL 4

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	assert_verify "linked-source GraphQL uncertainty fails closed" issue 41 API_ERROR 6

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "$repaired")" true
	assert_verify "paginated linked-source history fails closed" issue 41 API_ERROR 6

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:ghost "$repaired")"
	assert_verify "ghost linked-source editor fails closed" issue 41 API_ERROR 6

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "an unexplained revision")"
	assert_verify "history that does not explain the current body fails closed" issue 41 API_ERROR 6

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "$repaired")"
	append_issue_comment 4430 contributor CONTRIBUTOR "Untrusted addition" 2
	assert_verify "authorized linked-source edit cannot mask an untrusted comment" issue 41 STALE_APPROVAL 4

	LINKED_SOURCE_BODY="$signed" write_locked_issue_fixture
	set_linked_source 41 '.title = "Retitled linked scope"'
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "$repaired")"
	assert_verify "linked-source title stays bound" issue 41 STALE_APPROVAL 4

	write_baseline_fixtures
	set_linked_source_body 41 "$signed"
	append_signed_comment issue 41 "2026-01-01T00:05:00Z"
	set_linked_source_body 41 "$repaired"
	write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "$repaired")"
	assert_verify "maintainer linked-source edit on an unlocked issue remains stale" issue 41 STALE_APPROVAL 4

	# Older profiles keep exact-match linked-body behaviour.
	local profile=""
	for profile in "$APPROVAL_SNAPSHOT_PROFILE_TRUSTED_SOURCES" "$APPROVAL_SNAPSHOT_PROFILE_STABLE"; do
		LINKED_SOURCE_BODY="$signed" SIGNED_SOURCE_PROFILE="$profile" STRIP_LINKED_DIGESTS=1 write_locked_issue_fixture
		set_linked_source_body 41 "$repaired"
		write_source_edit_history "$(source_revisions "$signed" 2026-01-01T00:08:00Z User:maintainer "$repaired")"
		assert_verify "${profile} profile linked-source body edit stays stale" issue 41 STALE_APPROVAL 4
	done
	return 0
}

assert_bot_label_removal() {
	local name="$1"
	local bot_id="$2"
	local label="$3"
	local expected_state="$4"
	local expected_rc="$5"
	# The signed snapshot carries the label; the current issue has it removed.
	write_locked_issue_fixture true "" "$label"
	jq --arg l "$label" '.labels |= map(select(.name != $l))' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event "{\"id\":4401,\"node_id\":\"EV_4401\",\"event\":\"unlabeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":${bot_id},\"login\":\"github-actions[bot]\",\"type\":\"Bot\"},\"label\":{\"name\":\"${label}\"}}"
	assert_verify "$name" issue 41 "$expected_state" "$expected_rc"
	return 0
}

test_locked_issue_continuity() {
	# Production regression from the first #30153 signature: approval-helper
	# performed the trusted handoff, then the narrowly scoped repository workflow
	# filled the one missing default status label under github-actions[bot].
	write_locked_issue_fixture
	jq '.assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}] | .labels += [{id:10,node_id:"L_10",name:"auto-dispatch"},{id:11,node_id:"L_11",name:"status:available"}] | .labels |= map(select(.name != "needs-maintainer-review"))' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":426,"node_id":"EV_426","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"auto-dispatch"}}'
	append_issue_timeline_event '{"id":427,"node_id":"EV_427","event":"unlabeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"needs-maintainer-review"}}'
	append_issue_timeline_event '{"id":428,"node_id":"EV_428","event":"assigned","created_at":"2026-01-01T00:06:02Z","actor":{"id":1,"login":"maintainer","type":"User"},"assignee":{"id":1,"login":"maintainer","type":"User"}}'
	append_issue_timeline_event '{"id":429,"node_id":"EV_429","event":"labeled","created_at":"2026-01-01T00:06:03Z","actor":{"id":41898282,"login":"github-actions[bot]","type":"Bot"},"label":{"name":"status:available"}}'
	assert_verify "exact repository default-status automation preserves first locked issue approval" issue 41 VERIFIED 0

	# Pagination or API transport order is not authority. Stable keys recover one
	# deterministic replay stream before sequence-sensitive authorization.
	jq '.[0] |= reverse' "${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	assert_verify "out-of-order timeline data is normalized by stable ordering" issue 41 VERIFIED 0
	test_locked_issue_stable_ordering

	write_locked_issue_fixture
	jq '.labels += [{id:11,node_id:"L_11",name:"status:available"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4291,"node_id":"EV_4291","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":41898282,"login":"github-actions[bot]","type":"Bot"},"label":{"name":"status:available"}}'
	assert_verify "official Actions default without prior auto-dispatch fails closed" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:10,node_id:"L_10",name:"auto-dispatch"},{id:11,node_id:"L_11",name:"status:available"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4292,"node_id":"EV_4292","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"auto-dispatch"}}'
	append_issue_timeline_event '{"id":4293,"node_id":"EV_4293","event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:queued"}}'
	append_issue_timeline_event '{"id":4294,"node_id":"EV_4294","event":"labeled","created_at":"2026-01-01T00:06:02Z","actor":{"id":41898282,"login":"github-actions[bot]","type":"Bot"},"label":{"name":"status:available"}}'
	assert_verify "official Actions default after another status mutation fails closed" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:11,node_id:"L_11",name:"status:available"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4295,"node_id":"EV_4295","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"auto-dispatch"}}'
	append_issue_timeline_event '{"id":4296,"node_id":"EV_4296","event":"unlabeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"auto-dispatch"}}'
	append_issue_timeline_event '{"id":4297,"node_id":"EV_4297","event":"labeled","created_at":"2026-01-01T00:06:02Z","actor":{"id":41898282,"login":"github-actions[bot]","type":"Bot"},"label":{"name":"status:available"}}'
	assert_verify "official Actions default after auto-dispatch removal fails closed" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:11,node_id:"L_11",name:"status:available"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":430,"node_id":"EV_430","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":999,"login":"github-actions[bot]","type":"Bot"},"label":{"name":"status:available"}}'
	assert_verify "lookalike Actions bot cannot preserve locked issue approval" issue 41 STALE_APPROVAL 4

	# GH#41400: dependency-pass label removals written by the Actions bot.
	assert_bot_label_removal "official Actions bot removal of status:blocked preserves approval" 41898282 status:blocked VERIFIED 0
	assert_bot_label_removal "official Actions bot removal of needs-dependency preserves approval" 41898282 needs-dependency VERIFIED 0
	assert_bot_label_removal "lookalike Actions bot removal of status:blocked stays stale" 999 status:blocked STALE_APPROVAL 4
	assert_bot_label_removal "official Actions bot removal of unlisted label stays stale" 41898282 tier:thinking STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:12,node_id:"L_12",name:"needs-dependency"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4404,"node_id":"EV_4404","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":41898282,"login":"github-actions[bot]","type":"Bot"},"label":{"name":"needs-dependency"}}'
	assert_verify "official Actions bot dependency label addition stays stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels += [{id:11,node_id:"L_11",name:"status:queued"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":431,"node_id":"EV_431","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":41898282,"login":"github-actions[bot]","type":"Bot"},"label":{"name":"status:queued"}}'
	assert_verify "official Actions bot has no generic lifecycle authority" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}] | .labels += [{id:10,node_id:"L_10",name:"status:in-progress"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":420,"node_id":"EV_420","event":"assigned","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"assignee":{"id":1,"login":"maintainer","type":"User"}}'
	append_issue_timeline_event '{"id":421,"node_id":"EV_421","event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:in-progress"}}'
	assert_verify "trusted allowlisted mutations preserve continuously locked issue approval" issue 41 VERIFIED 0

	local lifecycle_status=""
	local lifecycle_event_id=432
	for lifecycle_status in claimed blocked "done"; do
		write_locked_issue_fixture true available
		jq --arg status "status:${lifecycle_status}" '.labels |= map(select(.name != "status:available")) | .labels += [{id:12,node_id:"L_12",name:$status}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
		append_issue_timeline_event "{\"id\":${lifecycle_event_id},\"node_id\":\"EV_${lifecycle_event_id}\",\"event\":\"unlabeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":1,\"login\":\"maintainer\",\"type\":\"User\"},\"label\":{\"name\":\"status:available\"}}"
		lifecycle_event_id=$((lifecycle_event_id + 1))
		append_issue_timeline_event "{\"id\":${lifecycle_event_id},\"node_id\":\"EV_${lifecycle_event_id}\",\"event\":\"labeled\",\"created_at\":\"2026-01-01T00:06:01Z\",\"actor\":{\"id\":1,\"login\":\"maintainer\",\"type\":\"User\"},\"label\":{\"name\":\"status:${lifecycle_status}\"}}"
		assert_verify "trusted status:${lifecycle_status} transition preserves continuously locked issue approval" issue 41 VERIFIED 0
		lifecycle_event_id=$((lifecycle_event_id + 1))
	done
	return 0
}

# Dependency-pass label transitions plus the remaining fail-closed mutations.
test_locked_issue_continuity_label_transitions() {
	# GH#41394: the dependency pass swaps status:available for status:blocked plus
	# needs-dependency (and back, including approval's own status handoff).
	write_locked_issue_fixture true available
	jq '.labels |= map(select(.name != "status:available")) | .labels += [{id:12,node_id:"L_12",name:"status:blocked"},{id:13,node_id:"L_13",name:"needs-dependency"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":440,"node_id":"EV_440","event":"unlabeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:available"}}'
	append_issue_timeline_event '{"id":441,"node_id":"EV_441","event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:blocked"}}'
	append_issue_timeline_event '{"id":442,"node_id":"EV_442","event":"labeled","created_at":"2026-01-01T00:06:02Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"needs-dependency"}}'
	assert_verify "dependency pass available to blocked plus needs-dependency preserves approval" issue 41 VERIFIED 0

	write_locked_issue_fixture true blocked needs-dependency
	jq '.labels |= map(select(.name != "status:blocked" and .name != "needs-dependency")) | .labels += [{id:12,node_id:"L_12",name:"status:available"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":443,"node_id":"EV_443","event":"unlabeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:blocked"}}'
	append_issue_timeline_event '{"id":444,"node_id":"EV_444","event":"unlabeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"needs-dependency"}}'
	append_issue_timeline_event '{"id":445,"node_id":"EV_445","event":"labeled","created_at":"2026-01-01T00:06:02Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"status:available"}}'
	assert_verify "approval handoff clearing blocked plus needs-dependency preserves approval" issue 41 VERIFIED 0

	write_locked_issue_fixture true available
	jq '.labels += [{id:13,node_id:"L_13",name:"needs-dependency"},{id:14,node_id:"L_14",name:"security"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":446,"node_id":"EV_446","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"needs-dependency"}}'
	append_issue_timeline_event '{"id":447,"node_id":"EV_447","event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"security"}}'
	assert_verify "unlisted label beside needs-dependency still stales approval" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture true available
	jq '.labels += [{id:13,node_id:"L_13",name:"needs-dependency"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":448,"node_id":"EV_448","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":2,"login":"contributor","type":"User"},"label":{"name":"needs-dependency"}}'
	assert_verify "unauthorized needs-dependency actor still stales approval" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.labels = [{id:8,node_id:"L_8",name:"security"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":422,"node_id":"EV_422","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"security"}}'
	assert_verify "unsupported label mutation remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.assignees = [{id:2,node_id:"U_2",login:"contributor",type:"User"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":423,"node_id":"EV_423","event":"assigned","created_at":"2026-01-01T00:06:00Z","actor":{"id":2,"login":"contributor","type":"User"},"assignee":{"id":2,"login":"contributor","type":"User"}}'
	assert_verify "contributor lifecycle mutation remains stale" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture
	jq '.assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":424,"node_id":"EV_424","event":"unlocked","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"}}'
	append_issue_timeline_event '{"id":425,"node_id":"EV_425","event":"locked","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"}}'
	assert_verify "unlock and relock gap remains stale" issue 41 STALE_APPROVAL 4
	return 0
}

# GH#43961: Pulse's large-file gate toggles needs-simplification on locked
# approved issues. Authorized add/remove/round-trip preserve approval, while
# omitted timeline events, unlisted companion labels, contributors, and
# github-actions[bot] remain fail-closed.
test_locked_issue_simplification_hold_continuity() {
	local hold_label="needs-simplification"
	local issue_file="${FIXTURES}/issue-41.json"
	local tmp_file="${FIXTURES}/issue.tmp"

	write_locked_issue_fixture true available
	jq --arg lbl "$hold_label" '.labels += [{id:15,node_id:"L_15",name:$lbl}]' "$issue_file" >"$tmp_file" && mv "$tmp_file" "$issue_file"
	append_issue_timeline_event "{\"id\":460,\"node_id\":\"EV_460\",\"event\":\"labeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":1,\"login\":\"maintainer\",\"type\":\"User\"},\"label\":{\"name\":\"${hold_label}\"}}"
	assert_verify "authorized needs-simplification add preserves locked issue approval" issue 41 VERIFIED 0

	# Exact GH#43957 lifecycle: signed clean -> labeled -> unlabeled -> back to original labels.
	write_locked_issue_fixture true available
	append_issue_timeline_event "{\"id\":461,\"node_id\":\"EV_461\",\"event\":\"labeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":1,\"login\":\"maintainer\",\"type\":\"User\"},\"label\":{\"name\":\"${hold_label}\"}}"
	append_issue_timeline_event "{\"id\":462,\"node_id\":\"EV_462\",\"event\":\"unlabeled\",\"created_at\":\"2026-01-01T00:06:05Z\",\"actor\":{\"id\":1,\"login\":\"maintainer\",\"type\":\"User\"},\"label\":{\"name\":\"${hold_label}\"}}"
	assert_verify "authorized needs-simplification add-then-remove round trip preserves approval" issue 41 VERIFIED 0

	write_locked_issue_fixture true available "$hold_label"
	jq --arg lbl "$hold_label" '.labels |= map(select(.name != $lbl))' "$issue_file" >"$tmp_file" && mv "$tmp_file" "$issue_file"
	append_issue_timeline_event "{\"id\":463,\"node_id\":\"EV_463\",\"event\":\"unlabeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":1,\"login\":\"maintainer\",\"type\":\"User\"},\"label\":{\"name\":\"${hold_label}\"}}"
	assert_verify "authorized needs-simplification removal preserves locked issue approval" issue 41 VERIFIED 0

	# Omitted timeline toggle must fail replay reconciliation.
	write_locked_issue_fixture true available
	jq --arg lbl "$hold_label" '.labels += [{id:15,node_id:"L_15",name:$lbl}]' "$issue_file" >"$tmp_file" && mv "$tmp_file" "$issue_file"
	append_issue_timeline_event '{"id":464,"node_id":"EV_464","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"auto-dispatch"}}'
	append_issue_timeline_event '{"id":465,"node_id":"EV_465","event":"unlabeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"auto-dispatch"}}'
	assert_verify "needs-simplification without matching timeline event stales approval" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture true available
	jq --arg lbl "$hold_label" '.labels += [{id:15,node_id:"L_15",name:$lbl},{id:16,node_id:"L_16",name:"security"}]' "$issue_file" >"$tmp_file" && mv "$tmp_file" "$issue_file"
	append_issue_timeline_event "{\"id\":466,\"node_id\":\"EV_466\",\"event\":\"labeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":1,\"login\":\"maintainer\",\"type\":\"User\"},\"label\":{\"name\":\"${hold_label}\"}}"
	append_issue_timeline_event '{"id":467,"node_id":"EV_467","event":"labeled","created_at":"2026-01-01T00:06:01Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"security"}}'
	assert_verify "unlisted label beside needs-simplification still stales approval" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture true available
	jq --arg lbl "$hold_label" '.labels += [{id:15,node_id:"L_15",name:$lbl}]' "$issue_file" >"$tmp_file" && mv "$tmp_file" "$issue_file"
	append_issue_timeline_event "{\"id\":468,\"node_id\":\"EV_468\",\"event\":\"labeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":2,\"login\":\"contributor\",\"type\":\"User\"},\"label\":{\"name\":\"${hold_label}\"}}"
	assert_verify "unauthorized needs-simplification actor still stales approval" issue 41 STALE_APPROVAL 4

	write_locked_issue_fixture true available "$hold_label"
	jq --arg lbl "$hold_label" '.labels |= map(select(.name != $lbl))' "$issue_file" >"$tmp_file" && mv "$tmp_file" "$issue_file"
	append_issue_timeline_event "{\"id\":469,\"node_id\":\"EV_469\",\"event\":\"unlabeled\",\"created_at\":\"2026-01-01T00:06:00Z\",\"actor\":{\"id\":41898282,\"login\":\"github-actions[bot]\",\"type\":\"Bot\"},\"label\":{\"name\":\"${hold_label}\"}}"
	assert_verify "Actions bot removal of needs-simplification still stales approval" issue 41 STALE_APPROVAL 4
	return 0
}

verify_issue_reason() {
	local number="$1"
	HOME="$TEST_HOME" PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" \
		AIDEVOPS_APPROVAL_PUB="${TEST_ROOT}/approval.pub" \
		"$APPROVAL_HELPER" verify issue "$number" owner/repo 2>&1 >/dev/null | sed -n 's/^APPROVAL_REASON: //p' | tail -n 1
	return 0
}

# GH#34554: GitHub stopped returning lifecycle events for a saturated issue, so
# REST reported locked=true while the newest visible lock event was an unlock.
# Such a signature can never prove continuity and must say so explicitly.
test_unanchored_lock_signature() {
	local reason=""
	write_baseline_fixtures
	jq '.locked = true | .active_lock_reason = "resolved" | .labels = [{id:7,node_id:"L_7",name:"origin:interactive"}] | .assignees = []' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4180,"node_id":"EV_4180","event":"locked","created_at":"2026-01-01T00:03:00Z","actor":{"id":1,"node_id":"U_1","login":"maintainer","type":"User"}}'
	append_issue_timeline_event '{"id":4181,"node_id":"EV_4181","event":"unlocked","created_at":"2026-01-01T00:03:30Z","actor":{"id":1,"node_id":"U_1","login":"maintainer","type":"User"}}'
	append_signed_comment issue 41 "2026-01-01T00:05:00Z" 4199
	if jq -e '.issue.lifecycle.locked == true and .issue.lifecycle.lock_anchor == null' "${LANE_DIR}/payload-41.json" >/dev/null 2>&1; then
		print_result "saturated timeline fixture produces an unanchored locked payload" 0
	else
		print_result "saturated timeline fixture produces an unanchored locked payload" 1
	fi
	# Post-approval handoff with no visible timeline events (truncated stream).
	jq '.assignees = [{id:1,node_id:"U_1",login:"maintainer",type:"User"}] | .labels += [{id:10,node_id:"L_10",name:"auto-dispatch"},{id:11,node_id:"L_11",name:"status:available"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	assert_verify "unanchored locked signature fails closed after lifecycle handoff" issue 41 STALE_APPROVAL 4
	reason=$(verify_issue_reason 41)
	if [[ "$reason" == "unanchored-lock-signature" ]]; then
		print_result "unanchored locked signature reports a distinct reason" 0
	else
		print_result "unanchored locked signature reports a distinct reason" 1 "reason=${reason}"
	fi

	# An anchored signature with unrelated drift keeps the generic reason.
	write_locked_issue_fixture
	jq '.labels += [{id:12,node_id:"L_12",name:"security"}]' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp" && mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	append_issue_timeline_event '{"id":4182,"node_id":"EV_4182","event":"labeled","created_at":"2026-01-01T00:06:00Z","actor":{"id":1,"login":"maintainer","type":"User"},"label":{"name":"security"}}'
	reason=$(verify_issue_reason 41)
	if [[ "$reason" == "stale-or-unproven-continuity" ]]; then
		print_result "anchored continuity failure keeps the generic reason" 0
	else
		print_result "anchored continuity failure keeps the generic reason" 1 "reason=${reason}"
	fi
	return 0
}

test_linked_source_timestamp_profiles() {
	write_baseline_fixtures
	append_signed_comment pr 42 "2026-01-01T00:05:00Z" 4298 legacy
	assert_verify "legacy linked-source V2 snapshot remains verifiable" pr 42 VERIFIED 0 "$PR_HEAD"
	jq '.[0][0].source.issue.updated_at = "2026-01-01T00:07:00Z"' "${FIXTURES}/timeline-42.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-42.json"
	assert_verify "legacy linked-source timestamp drift remains stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	reset_and_sign issue 41
	jq '.[0][0].source.issue.updated_at = "2026-01-01T00:07:00Z"' "${FIXTURES}/timeline-41.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-41.json"
	assert_verify "linked-source timestamp drift does not stale issue approval" issue 41 VERIFIED 0

	reset_and_sign pr 42
	jq '.[0][0].source.issue.updated_at = "2026-01-01T00:07:00Z"' "${FIXTURES}/timeline-42.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-42.json"
	assert_verify "linked-source timestamp drift does not stale PR approval" pr 42 VERIFIED 0 "$PR_HEAD"
	return 0
}

set_linked_source() {
	local number="$1"
	local filter="$2"
	jq ".[0][0].source.issue |= (${filter})" "${FIXTURES}/timeline-${number}.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-${number}.json"
	return $?
}

rewrite_linked_source_content() {
	local number="$1"
	set_linked_source "$number" '.title = "Dashboard refreshed" | .body = "refreshed body" | .state = "closed" | .updated_at = "2026-01-01T00:07:00Z"'
	return $?
}

# GH#32455: supervisor dashboards authored by write-trusted accounts rewrite
# themselves every pulse; they must not stale approvals they merely link to.
test_trusted_linked_source_profiles() {
	local association=""
	for association in OWNER MEMBER COLLABORATOR; do
		write_baseline_fixtures
		set_linked_source 42 ".author_association = \"${association}\""
		append_signed_comment pr 42 "2026-01-01T00:05:00Z"
		rewrite_linked_source_content 42
		assert_verify "trusted ${association} linked-source rewrite keeps PR approval" pr 42 VERIFIED 0 "$PR_HEAD"
	done

	write_baseline_fixtures
	set_linked_source 41 '.author_association = "COLLABORATOR"'
	append_signed_comment issue 41 "2026-01-01T00:05:00Z"
	rewrite_linked_source_content 41
	assert_verify "trusted linked-source rewrite keeps issue approval" issue 41 VERIFIED 0

	write_baseline_fixtures
	set_linked_source 42 '.author_association = "CONTRIBUTOR"'
	append_signed_comment pr 42 "2026-01-01T00:05:00Z"
	rewrite_linked_source_content 42
	assert_verify "untrusted linked-source rewrite stales PR approval" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	write_baseline_fixtures
	set_linked_source 42 '.author_association = "OWNER" | .repository.full_name = "other/repo"'
	append_signed_comment pr 42 "2026-01-01T00:05:00Z"
	rewrite_linked_source_content 42
	assert_verify "cross-repository linked-source rewrite stales PR approval" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	write_baseline_fixtures
	set_linked_source 42 '.author_association = "OWNER"'
	append_signed_comment pr 42 "2026-01-01T00:05:00Z"
	set_linked_source 42 '.author_association = "CONTRIBUTOR"'
	assert_verify "linked-source association drift stales PR approval" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	# GH#34266: closing/reopening a linked external source carries no scope.
	write_baseline_fixtures
	set_linked_source 41 '.author_association = "NONE" | .state = "open"'
	append_signed_comment issue 41 "2026-01-01T00:05:00Z"
	set_linked_source 41 '.state = "closed"'
	assert_verify "maintainer closing a linked external source keeps issue approval" issue 41 VERIFIED 0
	set_linked_source 41 '.body = "external author rewrote the linked body"'
	assert_verify "external linked-source body edit still stales issue approval" issue 41 STALE_APPROVAL 4

	write_baseline_fixtures
	set_linked_source 42 '.author_association = "NONE" | .state = "open"'
	append_signed_comment pr 42 "2026-01-01T00:05:00Z" 4298 "$APPROVAL_SNAPSHOT_PROFILE_TRUSTED_SOURCES"
	assert_verify "pre-GH#34266 trusted-sources approval remains verifiable" pr 42 VERIFIED 0 "$PR_HEAD"
	set_linked_source 42 '.state = "closed"'
	assert_verify "pre-GH#34266 approval still binds linked-source state" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	write_baseline_fixtures
	set_linked_source 42 '.author_association = "OWNER"'
	append_signed_comment pr 42 "2026-01-01T00:05:00Z" 4297 "$APPROVAL_SNAPSHOT_PROFILE_STABLE"
	assert_verify "pre-GH#32455 stable-profile approval remains verifiable" pr 42 VERIFIED 0 "$PR_HEAD"
	rewrite_linked_source_content 42
	assert_verify "pre-GH#32455 stable-profile content drift remains stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"
	reset_and_sign pr 42
	return $?
}

lane_snapshot_and_authority() {
	test_snapshot_temp_permissions
	test_large_snapshots_avoid_argv_limits
	test_authority_bound_verification
	return 0
}

lane_core_verification() {
	reset_and_sign issue 41
	assert_verify "unchanged issue V2 snapshot verifies" issue 41 VERIFIED 0
	jq '.[0][-1].body = ("audit\tcontext\n" + .[0][-1].body)' "${FIXTURES}/comments-41.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-41.json"
	assert_verify "approval body preserves tabs and newlines" issue 41 VERIFIED 0
	jq '.body = "changed issue body"' "${FIXTURES}/issue-41.json" >"${FIXTURES}/issue.tmp"
	mv "${FIXTURES}/issue.tmp" "${FIXTURES}/issue-41.json"
	assert_verify "issue body drift is stale" issue 41 STALE_APPROVAL 4

	reset_and_sign pr 42
	assert_verify "unchanged PR V2 snapshot verifies exact head" pr 42 VERIFIED 0 "$PR_HEAD"
	test_linked_source_timestamp_profiles
	test_trusted_linked_source_profiles
	local original_digest="" repeated_payload="" repeated_digest=""
	original_digest=$(jq -r '.snapshot_sha256' "${LANE_DIR}/payload-42.json")
	repeated_payload=$(PATH="${TEST_ROOT}/bin:$PATH" FIXTURES="$FIXTURES" approval_snapshot_v2_payload pr 42 owner/repo "2026-01-01T00:06:00Z")
	repeated_digest=$(jq -r '.snapshot_sha256' <<<"$repeated_payload")
	if [[ "$original_digest" != "$repeated_digest" ]]; then
		print_result "existing human approval comments remain content-bound" 0
	else
		print_result "existing human approval comments remain content-bound" 1
	fi
	append_signed_comment pr 42 "2026-01-01T00:06:00Z" 4300
	assert_verify "repeat approval verifies against the newest exact snapshot" pr 42 VERIFIED 0 "$PR_HEAD"
	return 0
}

lane_lifecycle_comments() {
	test_trusted_lifecycle_comments
	test_exact_remediation_continuity
	test_canonical_review_bot_retry
	return 0
}

lane_dispatch_audit() {
	test_trusted_dispatch_audit_comments
	test_dispatch_audit_comments_fail_closed
	test_trigger_and_companion_release_comments
	test_post_approval_linked_references
	return 0
}

lane_locked_continuity() {
	test_locked_issue_continuity
	test_locked_issue_continuity_label_transitions
	test_unanchored_lock_signature
	test_locked_issue_trusted_comment_continuity
	return 0
}

lane_locked_edits() {
	test_locked_issue_trusted_content_edits
	test_locked_issue_linked_source_edits
	test_locked_issue_tier_backfill_continuity
	return 0
}

lane_locked_holds() {
	test_locked_issue_permission_hold_continuity
	test_locked_issue_provenance_label_continuity
	test_locked_issue_label_replay
	test_signed_tier_self_hosting_continuity
	test_locked_issue_simplification_hold_continuity
	return 0
}

lane_drift_and_failures() {
	reset_and_sign pr 42
	local marker_drift="<!-- aidevops-signed-approval --> unsigned external drift"
	local marker_comments=""
	marker_comments=$(jq -c --arg body "$marker_drift" '.[0] += [{id:4302,node_id:"IC_4302",user:{id:105,node_id:"U_105",login:"external-author",type:"User"},author_association:"CONTRIBUTOR",created_at:"2026-01-01T00:06:00Z",updated_at:"2026-01-01T00:06:00Z",body:$body}]' "${FIXTURES}/comments-42.json")
	printf '%s\n' "$marker_comments" >"${FIXTURES}/comments-42.json"
	assert_verify "unsigned marker-bearing comment drift is not excluded" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	jq '.body = "changed PR body"' "${FIXTURES}/pr-42.json" >"${FIXTURES}/pr.tmp" && mv "${FIXTURES}/pr.tmp" "${FIXTURES}/pr-42.json"
	assert_verify "PR body drift is stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	reset_and_sign pr 42
	jq '.[0][0].body = "edited external comment" | .[0][0].updated_at = "2026-01-01T00:07:00Z"' "${FIXTURES}/comments-42.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-42.json"
	assert_verify "conversation comment drift is stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	reset_and_sign pr 42
	jq '.[0][0].body = "edited inline review"' "${FIXTURES}/review-comments-42.json" >"${FIXTURES}/review.tmp" && mv "${FIXTURES}/review.tmp" "${FIXTURES}/review-comments-42.json"
	assert_verify "inline review drift is stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	reset_and_sign pr 42
	jq '.[0][0].source.issue.title = "changed linked scope"' "${FIXTURES}/timeline-42.json" >"${FIXTURES}/timeline.tmp" && mv "${FIXTURES}/timeline.tmp" "${FIXTURES}/timeline-42.json"
	assert_verify "linked-reference drift is stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	reset_and_sign pr 42
	jq '.base.ref = "release"' "${FIXTURES}/pr-42.json" >"${FIXTURES}/pr.tmp" && mv "${FIXTURES}/pr.tmp" "${FIXTURES}/pr-42.json"
	assert_verify "base-target drift is stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	reset_and_sign pr 42
	local changed_head="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	jq --arg head "$changed_head" '.head.sha = $head' "${FIXTURES}/pr-42.json" >"${FIXTURES}/pr.tmp" && mv "${FIXTURES}/pr.tmp" "${FIXTURES}/pr-42.json"
	assert_verify "head drift is stale" pr 42 STALE_APPROVAL 4 "$PR_HEAD"

	write_baseline_fixtures
	replace_with_legacy_comment 41
	assert_verify "V1 signature is legacy and cannot become V2 authority" issue 41 LEGACY_APPROVAL 3

	# Real signatures from a different signer remain fail-closed, but intact
	# signatures are not confused with malformed or tampered signed content.
	ssh-keygen -t ed25519 -N '' -f "${LANE_DIR}/other.key" -q
	local kind=""
	for kind in issue pr; do
		local number=41
		[[ "$kind" != pr ]] || number=42
		reset_and_sign "$kind" "$number"
		TEST_APPROVAL_PUB="${LANE_DIR}/other.key.pub" assert_verify "intact $kind approval with another local key is unverifiable" "$kind" "$number" UNVERIFIABLE_SIGNER 8
		jq '.[0][-1].body |= sub("2026-01-01T00:05:00Z"; "2026-01-01T00:05:01Z")' "${FIXTURES}/comments-${number}.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-${number}.json"
		TEST_APPROVAL_PUB="${LANE_DIR}/other.key.pub" assert_verify "tampered $kind approval with another local key is malformed" "$kind" "$number" MALFORMED_APPROVAL 5
	done

	reset_and_sign issue 41
	jq '.[0][-1].body |= sub("aidevops-approval/v2"; "aidevops-approval/v3")' "${FIXTURES}/comments-41.json" >"${FIXTURES}/comments.tmp" && mv "${FIXTURES}/comments.tmp" "${FIXTURES}/comments-41.json"
	assert_verify "tampered signed payload is malformed" issue 41 MALFORMED_APPROVAL 5

	write_baseline_fixtures
	jq -nc '[[{id:"invalid",body:"<!-- aidevops-signed-approval -->"}]]' >"${FIXTURES}/comments-41.json"
	assert_verify "non-numeric approval comment ID is malformed" issue 41 MALFORMED_APPROVAL 5

	reset_and_sign issue 41
	local output="" rc=0
	output=$(GH_FAIL_ENDPOINT="timeline" run_verify issue 41) || rc=$?
	if [[ "$output" == "API_ERROR" && "$rc" -eq 6 ]]; then
		print_result "snapshot API uncertainty fails closed" 0
	else
		print_result "snapshot API uncertainty fails closed" 1 "output=${output}, rc=${rc}"
	fi
	return 0
}

# Run one lane in a background subshell with isolated fixtures and scratch
# files so lanes never share mutable state. Output and counters land in the
# lane directory and are merged in lane order by main().
start_lane() {
	local lane="$1"
	local lane_root="${TEST_ROOT}/lane-${lane}"
	mkdir -p "${lane_root}/fixtures"
	(
		LANE_DIR="$lane_root"
		FIXTURES="${lane_root}/fixtures"
		write_baseline_fixtures
		"$lane"
		printf '%s %s\n' "$TESTS_RUN" "$TESTS_FAILED" >"${lane_root}/counts"
	) >"${lane_root}/output" 2>&1 &
	LANE_PIDS+=("$!")
	return 0
}

main() {
	local lanes=(
		lane_snapshot_and_authority
		lane_core_verification
		lane_lifecycle_comments
		lane_dispatch_audit
		lane_locked_continuity
		lane_locked_edits
		lane_locked_holds
		lane_drift_and_failures
	)
	local lane="" pid="" run=0 failed=0
	LANE_PIDS=()
	install_gh_stub
	ssh-keygen -t ed25519 -N '' -f "${TEST_ROOT}/approval.key" -q
	cp "${TEST_ROOT}/approval.key.pub" "${TEST_ROOT}/approval.pub"
	for lane in "${lanes[@]}"; do
		start_lane "$lane"
	done
	for pid in "${LANE_PIDS[@]}"; do
		wait "$pid" || true
	done
	for lane in "${lanes[@]}"; do
		local lane_root="${TEST_ROOT}/lane-${lane}"
		cat "${lane_root}/output"
		if [[ -f "${lane_root}/counts" ]]; then
			local lane_run="" lane_failed=""
			read -r lane_run lane_failed <"${lane_root}/counts"
			run=$((run + lane_run))
			failed=$((failed + lane_failed))
		else
			printf 'FAIL %s did not complete\n' "$lane"
			run=$((run + 1))
			failed=$((failed + 1))
		fi
	done
	printf '\nTests run: %d\nTests failed: %d\n' "$run" "$failed"
	[[ "$failed" -eq 0 ]]
	return $?
}

main "$@"
