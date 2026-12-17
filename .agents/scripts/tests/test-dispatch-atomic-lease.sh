#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${TEST_DIR}/.."
CLAIM="${SCRIPTS_DIR}/dispatch-claim-helper.sh"
LEDGER="${SCRIPTS_DIR}/dispatch-ledger-helper.sh"
DEDUP="${SCRIPTS_DIR}/dispatch-dedup-helper.sh"
SCRIPT_DIR="$SCRIPTS_DIR"
# shellcheck source=../dispatch-dedup-stale.sh
source "${SCRIPTS_DIR}/dispatch-dedup-stale.sh"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export AIDEVOPS_TEST_MODE=1
export AIDEVOPS_REPO_STATE_GUARD_TEST_BYPASS=1
# Pulse passes issue metadata separately from comments. These fixtures have no session cap.
export ISSUE_META_JSON='{"body":""}'

fail() { printf 'FAIL %s\n' "$1" >&2; return 1; }
pass() { printf 'PASS %s\n' "$1"; return 0; }

create_mock_gh() {
	local root="$1"
	mkdir -p "$root/bin"
	cat >"$root/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_GH_STATE:?}"
comments="$state/comments.jsonl"
calls="$state/calls.log"
mkdir -p "$state"
touch "$comments"
touch "$calls"
printf '%s\n' "$*" >>"$calls"
if [[ "${1:-}" == api && "${2:-}" == user ]]; then printf 'shared-login\n'; exit 0; fi
if [[ "${1:-}" == issue && "${2:-}" == comment ]]; then exit 0; fi
[[ "${1:-}" == api ]] || exit 1
endpoint="${2:-}"
shift 2
if [[ "$endpoint" == graphql ]]; then
	jq -nc --args '$ARGS.positional | map(select(startswith("ids[]=")) |
		{id:ltrimstr("ids[]="),lastEditedAt:null}) | {data:{nodes:.}}' -- "$@"
	exit 0
fi
if [[ "$endpoint" == repos/*/issues/[0-9]* && "$endpoint" != */comments* ]]; then
	printf '{"assignees":[]}\n'
	exit 0
fi
[[ "$endpoint" == repos/*/issues/*/comments* ]] || exit 1
method=GET
body=""
jq_expr=""
slurp_output=0
while [[ $# -gt 0 ]]; do
	case "$1" in
	--method) method="$2"; shift 2 ;;
	--field) [[ "$2" == body=* ]] && body="${2#body=}"; shift 2 ;;
	--jq) jq_expr="$2"; shift 2 ;;
	--slurp) slurp_output=1; shift ;;
	*) shift ;;
	esac
done
if [[ "$method" == POST && -n "${MOCK_GH_POST_FAIL:-}" ]]; then
	printf 'HTTP 502: synthetic-post-secret-fixture\n' >&2
	exit 1
fi
if [[ "$method" == GET && -n "${MOCK_GH_DEFER_ONCE_FILE:-}" && ! -f "${MOCK_GH_DEFER_ONCE_FILE}" ]]; then
	: >"${MOCK_GH_DEFER_ONCE_FILE}"
	retry_at=$(($(date +%s) + ${MOCK_GH_DEFER_SECONDS:-1}))
	printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s.250 reason="local primary pacing"\n' "$retry_at" >&2
	exit 75
fi
if [[ "$method" == GET && -n "${MOCK_GH_PRIMARY_DEFER_ONCE_FILE:-}" && ! -f "${MOCK_GH_PRIMARY_DEFER_ONCE_FILE}" ]]; then
	: >"${MOCK_GH_PRIMARY_DEFER_ONCE_FILE}"
	retry_at=$(($(date +%s) + ${MOCK_GH_DEFER_SECONDS:-1}))
	printf '[gh-cooldown] primary-core active=true retry_at=%s; unrelated API resources remain available\n' "$retry_at" >&2
	printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=primary_cooldown retry_at=%s resource=core\n' "$retry_at" >&2
	exit 75
fi
if [[ "$method" == GET && -n "${MOCK_GH_DEFER_ALWAYS_SECONDS:-}" ]]; then
	retry_at=$(($(date +%s) + MOCK_GH_DEFER_ALWAYS_SECONDS))
	if [[ "${MOCK_GH_DEFER_KIND:-local_admission}" == primary_cooldown ]]; then
		printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=primary_cooldown retry_at=%s resource=core\n' "$retry_at" >&2
		exit 75
	fi
	printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s reason="local primary pacing"\n' "$retry_at" >&2
	exit 75
fi
if [[ "$method" == POST ]]; then
	lock="$state/lock"
	while ! mkdir "$lock" 2>/dev/null; do sleep 0.01; done
	id=$(($(wc -l <"$comments" | tr -d ' ') + 1))
	created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	jq -cn --argjson id "$id" --arg body "$body" --arg created "$created" \
		--arg login "${MOCK_GH_LOGIN:-shared-login}" \
		--arg association "${MOCK_GH_ASSOCIATION:-MEMBER}" \
		'{id:$id,node_id:("MOCK_NODE_" + ($id|tostring)),body:$body,created_at:$created,updated_at:$created,user:{login:$login},author_association:$association}' >>"$comments"
	rmdir "$lock"
	if [[ "$jq_expr" == '.created_at' ]]; then
		printf '%s\n' "$created"
	else
		printf '%s\n' "$id"
	fi
	exit 0
fi
comments_json=$(jq -sc '.' "$comments")
if [[ -n "$jq_expr" ]]; then
	printf '%s' "$comments_json" | jq -c "$jq_expr"
	return_code=$?
	exit "$return_code"
fi
if [[ "$slurp_output" -eq 1 ]]; then
	printf '[%s]\n' "$comments_json"
	exit 0
fi
printf '%s\n' "$comments_json"
MOCK
	chmod +x "$root/bin/gh"
	return 0
}

claim_token() {
	local output_file="$1"
	sed -n 's/.*lease_token=\([^ ]*\).*/\1/p' "$output_file"
	return 0
}

write_large_claim_history() {
	local comments_file="$1"
	local mode="$2"
	mkdir -p "$(dirname "$comments_file")"
	python3 - "$comments_file" "$mode" <<'PY'
from datetime import datetime, timedelta, timezone
import json
import sys

comments_file, mode = sys.argv[1:]
now = datetime.now(timezone.utc)
claim_at = now - timedelta(seconds=300)
dispatch_at = now - timedelta(seconds=250)
terminal_at = now - timedelta(seconds=200)
expires_at = int((now + timedelta(seconds=600)).timestamp())
stamp = lambda value: value.strftime("%Y-%m-%dT%H:%M:%SZ")
token = "large-token"
comments = [
    {
        "id": 1,
        "body": (
            f"DISPATCH_CLAIM nonce={token} runner=shared-login ts={stamp(claim_at)} "
            f"max_age_s=600 version=test lease_token={token} device=device-large "
            f"session=issue-49 phase=prelaunch expires_at={expires_at}"
        ),
        "created_at": stamp(claim_at),
        "user": {"login": "shared-login"},
        "author_association": "MEMBER",
    },
    {
        "id": 2,
        "body": "Dispatching worker (deterministic). " + ("x" * 2_200_000),
        "created_at": stamp(dispatch_at),
        "user": {"login": "shared-login"},
        "author_association": "MEMBER",
    },
]
if mode == "terminal":
    comments.append(
        {
            "id": 3,
            "body": (
                f"DISPATCH_LEASE phase=terminal lease_token={token} device=device-large "
                f"session=issue-49 expires_at=0 ts={stamp(terminal_at)}"
            ),
            "created_at": stamp(terminal_at),
            "user": {"login": "shared-login"},
            "author_association": "MEMBER",
        }
    )
with open(comments_file, "w", encoding="utf-8") as handle:
    for comment in comments:
        json.dump(comment, handle, separators=(",", ":"))
        handle.write("\n")
PY
	return $?
}

test_local_ledger_guards() {
	local ledger_dir="${TMP_DIR}/ledger"
	export AIDEVOPS_DISPATCH_LEDGER_DIR="$ledger_dir"
	export AIDEVOPS_DEVICE_ID=device-fixture-a
	mkdir -p "$ledger_dir"
	"$LEDGER" register --session-key issue-local --issue 1 --repo owner/repo --pid 99999999 \
		--lease-token token-a --device-id device-fixture-a --lease-ttl 1
	sleep 2
	if "$LEDGER" check --session-key issue-local >/dev/null 2>&1; then fail "expired prelaunch ledger lease blocks"; fi
	if "$LEDGER" check-issue --issue 1 --repo owner/repo >/dev/null 2>&1; then fail "expired issue ledger lease blocks"; fi
	if "$LEDGER" ready --session-key issue-local --lease-token token-a >/dev/null 2>&1; then fail "expired ledger lease transitions ready"; fi
	pass "ledger checks enforce expiry without maintenance"

	"$LEDGER" register --session-key issue-ready --issue 2 --repo owner/repo --pid 99999999 \
		--lease-token token-b --device-id device-fixture-a --lease-ttl 30
	"$LEDGER" ready --session-key issue-ready --lease-token token-b --lease-ttl 30
	"$LEDGER" check --session-key issue-ready >/dev/null || fail "ready lease not protected"
	local before_register="" after_register="" effective_phase=""
	before_register=$(wc -l <"$ledger_dir/dispatch-ledger.jsonl" | tr -d ' ')
	"$LEDGER" register --session-key issue-ready --issue 2 --repo owner/repo --pid $$ \
		--lease-token token-b --device-id device-fixture-a --lease-ttl 30
	after_register=$(wc -l <"$ledger_dir/dispatch-ledger.jsonl" | tr -d ' ')
	effective_phase=$(jq -sr '[.[] | select(.session_key == "issue-ready")] | last.lease_phase' "$ledger_dir/dispatch-ledger.jsonl")
	[[ "$before_register" == "$after_register" && "$effective_phase" == ready ]] || fail "parent register regressed ready lease"
	"$LEDGER" complete --session-key issue-ready --lease-token token-b
	if "$LEDGER" ready --session-key issue-ready --lease-token token-b >/dev/null 2>&1; then fail "late ready overwrote terminal"; fi
	if "$LEDGER" fail --session-key issue-ready --lease-token token-b >/dev/null 2>&1; then fail "terminal lease mutated twice"; fi
	pass "ledger registration is phase-monotonic and terminal is immutable"
	return 0
}

test_concurrent_same_login_devices() {
	local root="${TMP_DIR}/race" rc_a=0 rc_b=0
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=1 "$CLAIM" claim 42 owner/repo shared-login >"$root/a.out" 2>&1 &
	local pid_a=$!
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-b \
		DISPATCH_CLAIM_WINDOW=1 "$CLAIM" claim 42 owner/repo shared-login >"$root/b.out" 2>&1 &
	local pid_b=$!
	wait "$pid_a" || rc_a=$?
	wait "$pid_b" || rc_b=$?
	if ! { [[ "$rc_a" -eq 0 && "$rc_b" -eq 1 ]] || [[ "$rc_a" -eq 1 && "$rc_b" -eq 0 ]]; }; then
		printf 'runner-a: %s\nrunner-b: %s\n' "$(tr '\n' ' ' <"$root/a.out")" "$(tr '\n' ' ' <"$root/b.out")" >&2
		fail "concurrent claims did not elect one winner: a=$rc_a b=$rc_b"
	fi
	grep -Fq 'device=device-a' "$root/state/comments.jsonl" || fail "device-a absent"
	grep -Fq 'device=device-b' "$root/state/comments.jsonl" || fail "device-b absent"
	pass "mock GitHub elects one same-login different-device winner"
	return 0
}

# Move the whole mock history together so a renewal still predates the original
# deadline. Short real sleeps race the time it takes to start the next helper.
age_lease_comments() {
	local root="$1" elapsed="$2"
	jq -c --argjson elapsed "$elapsed" '
		def aged: fromdateiso8601 - $elapsed | todateiso8601;
		.created_at |= aged | .updated_at |= aged
		| .body |= sub("ts=(?<stamp>[^ ]+)"; "ts=\(.stamp | aged)")
		| .body |= sub("expires_at=(?<expiry>[0-9]+)"; "expires_at=\((.expiry | tonumber) - $elapsed)")
	' "$root/state/comments.jsonl" >"$root/state/comments.next"
	mv "$root/state/comments.next" "$root/state/comments.jsonl"
	return 0
}

test_launch_crash_ready_terminal_race() {
	local root="${TMP_DIR}/lifecycle" token="" terminal_rc=0 ready_rc=0
	local forged_token="forged-token" forged_body="" forged_claim="" forged_expires_at=""
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim 43 owner/repo shared-login >"$root/crash.out" 2>&1
	age_lease_comments "$root" 31
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 43 owner/repo >/dev/null 2>&1; then
		fail "launch crash lease did not expire"
	fi
	pass "launch crash expires and becomes reclaimable"
	: >"$root/state/comments.jsonl"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim 44 owner/repo shared-login >"$root/ready.out" 2>&1
	token=$(claim_token "$root/ready.out")
	[[ -n "$token" ]] || fail "ready claim token missing"
	# Keep the lease live through the trust checks: only terminal may retire it.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition ready 44 owner/repo "$token" issue-44 7200
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 44 owner/repo >/dev/null || fail "ready lease not protected"
	forged_expires_at=$(($(date -u '+%s') + 600))
	forged_claim="DISPATCH_CLAIM nonce=${forged_token} runner=attacker ts=$(date -u +%Y-%m-%dT%H:%M:%SZ) max_age_s=600 version=test phase=prelaunch lease_token=${forged_token} device=attacker-device session=issue-44 expires_at=${forged_expires_at}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/44/comments --method POST --field body="$forged_claim" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/44/comments --method POST \
		--field body="Dispatching worker (deterministic)." >/dev/null
	local old_created=""
	old_created=$(python3 - <<'PY'
from datetime import datetime, timedelta, timezone
print((datetime.now(timezone.utc) - timedelta(seconds=1900)).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
	jq -c --arg old "$old_created" 'if (.body | contains("session=issue-44 phase=prelaunch")) then .created_at=$old else . end' \
		"$root/state/comments.jsonl" >"$root/state/comments.next"
	mv "$root/state/comments.next" "$root/state/comments.jsonl"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 44 owner/repo >/dev/null \
		|| fail "ready lease older than legacy max age was dropped"
	pass "ready lease survives legacy max age until explicit expiry"

	forged_body="DISPATCH_LEASE phase=terminal lease_token=${token} device=device-a session=issue-44 expires_at=0 ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/44/comments --method POST --field body="$forged_body" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 44 owner/repo >/dev/null \
		|| fail "untrusted commenter terminated ready lease"
	forged_body="DISPATCH_LEASE phase=terminal lease_token=${token} device=wrong-device session=issue-44 expires_at=0 ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=shared-login \
		gh api repos/owner/repo/issues/44/comments --method POST --field body="$forged_body" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 44 owner/repo >/dev/null \
		|| fail "device-mismatched transition terminated ready lease"
	forged_body="DISPATCH_LEASE phase=terminal lease_token=${forged_token} device=attacker-device session=issue-44 expires_at=0 ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/44/comments --method POST --field body="$forged_body" >/dev/null
	: >"$root/state/calls.log"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 44 owner/repo shared-login >/dev/null \
		|| fail "forged claim identity released dispatch-comment dedup"
	# GH#43085: the shared comment-thread reader passes per_page as a GET field.
	grep -Eq '^api repos/owner/repo/issues/44/comments(\?per_page=100| --method GET -f per_page=100) --paginate --slurp$' \
		"$root/state/calls.log" \
		|| fail "dispatch-comment reconciliation did not fetch every comment page"
	pass "remote transitions require trusted dispatch claim author device and session"
	local dispatch_ts=""
	dispatch_ts=$(jq -sr '[.[] | select(.body | contains("Dispatching worker"))] | first.created_at' "$root/state/comments.jsonl")
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" _stale_recovery_final_evidence_recheck 44 owner/repo "$dispatch_ts"; then
		fail "stale recovery ignored active ready lease"
	fi
	pass "ready transition protects active worker"
	sleep 1
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/44/comments --method POST --field body="TASK_COMPLETE forged" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 44 owner/repo shared-login >/dev/null \
		|| fail "untrusted completion identity released dispatch-comment dedup"
	pass "dispatch dedup ignores untrusted completion identities"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition terminal 44 owner/repo "$token" issue-44 0 >/dev/null 2>&1 &
	local terminal_pid=$!
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition ready 44 owner/repo "$token" issue-44 7200 >/dev/null 2>&1 &
	local ready_pid=$!
	wait "$terminal_pid" || terminal_rc=$?
	wait "$ready_pid" || ready_rc=$?
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 44 owner/repo >/dev/null 2>&1; then
		fail "terminal was resurrected by late ready: terminal=$terminal_rc ready=$ready_rc"
	fi
	if ! PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" _stale_recovery_final_evidence_recheck 44 owner/repo "$dispatch_ts"; then
		fail "terminal did not cancel ready for stale recovery"
	fi
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 44 owner/repo shared-login >/dev/null 2>&1; then
		fail "matching terminal lease did not release dispatch-comment dedup"
	fi
	pass "terminal transition defeats concurrent or late ready"
	return 0
}

test_untrusted_dispatch_identity_cannot_replace_active_lock() {
	local root="${TMP_DIR}/forged-dispatch" expires_at="" trusted_claim="" forged_claim="" forged_terminal=""
	create_mock_gh "$root"
	expires_at=$(($(date -u '+%s') + 600))
	trusted_claim="DISPATCH_CLAIM nonce=trusted-token runner=shared-login ts=$(date -u +%Y-%m-%dT%H:%M:%SZ) max_age_s=600 version=test lease_token=trusted-token device=device-a session=issue-48 phase=prelaunch expires_at=${expires_at}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/48/comments --method POST --field body="$trusted_claim" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/48/comments --method POST \
		--field body="Dispatching worker (deterministic)." >/dev/null
	forged_claim="DISPATCH_CLAIM nonce=forged-token runner=attacker ts=$(date -u +%Y-%m-%dT%H:%M:%SZ) max_age_s=600 version=test lease_token=forged-token device=attacker-device session=issue-48 phase=prelaunch expires_at=${expires_at}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/48/comments --method POST --field body="$forged_claim" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/48/comments --method POST \
		--field body="Dispatching worker (forged)." >/dev/null
	forged_terminal="DISPATCH_LEASE phase=terminal lease_token=forged-token device=attacker-device session=issue-48 expires_at=0 ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/48/comments --method POST --field body="$forged_terminal" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 48 owner/repo shared-login >/dev/null \
		|| fail "untrusted dispatch identity replaced active dispatch-comment dedup"
	pass "untrusted dispatch identity cannot replace an active dispatch lock"
	return 0
}

test_correlated_terminal_before_dispatch_releases_exact_attempt() {
	local root="${TMP_DIR}/terminal-before-dispatch" expires_at=""
	local claim_a="" claim_b="" claim_a_id="" claim_b_id=""
	create_mock_gh "$root"
	expires_at=$(($(date -u '+%s') + 600))
	claim_a="DISPATCH_CLAIM nonce=token-a runner=shared-login ts=$(date -u +%Y-%m-%dT%H:%M:%SZ) max_age_s=600 version=test lease_token=token-a device=device-a session=issue-50 phase=prelaunch expires_at=${expires_at}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/50/comments --method POST --field body="$claim_a" >/dev/null
	claim_a_id=$(jq -sr 'last.id' "$root/state/comments.jsonl")
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a AIDEVOPS_ATTEMPT_ID=attempt-a \
		"$CLAIM" transition terminal 50 owner/repo token-a issue-50 0 >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/50/comments --method POST \
		--field body="Dispatching worker (deterministic).
<!-- aidevops:dispatch lease_token=token-a device=device-a session=issue-50 attempt_id=attempt-wrong claim_id=${claim_a_id} -->" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 50 owner/repo shared-login >/dev/null \
		|| fail "wrong attempt ID released a correlated dispatch marker"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/50/comments --method POST \
		--field body="Dispatching worker (deterministic).
<!-- aidevops:dispatch lease_token=token-a device=device-a session=issue-50 attempt_id=attempt-a claim_id=${claim_a_id} -->" >/dev/null
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 50 owner/repo shared-login >/dev/null 2>&1; then
		fail "correlated terminal-before-dispatch evidence retained the exact attempt lock"
	fi

	claim_b="DISPATCH_CLAIM nonce=token-b runner=shared-login ts=$(date -u +%Y-%m-%dT%H:%M:%SZ) max_age_s=600 version=test lease_token=token-b device=device-b session=issue-50 phase=prelaunch expires_at=${expires_at}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/50/comments --method POST --field body="$claim_b" >/dev/null
	claim_b_id=$(jq -sr 'last.id' "$root/state/comments.jsonl")
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/50/comments --method POST \
		--field body="Dispatching worker (deterministic).
<!-- aidevops:dispatch lease_token=token-b device=device-b session=issue-50 attempt_id=attempt-b claim_id=${claim_b_id} -->" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 50 owner/repo shared-login >/dev/null \
		|| fail "older terminal attempt released a newer correlated dispatch marker"
	pass "correlated terminal-before-dispatch only releases its exact attempt"
	return 0
}

# GH#42979: a release delivered after the prelaunch lease expired (e.g. via the
# claim-release-retry queue) must still retire its exact claim; mismatched or
# untrusted releases must not. Run without ISSUE_META_JSON, as the CLI does.
test_late_release_after_prelaunch_expiry_retires_claim() {
	local root="${TMP_DIR}/late-release-expired" expired_at="" claim="" claim_id="" now=""
	local lease_field="lease_""token"
	create_mock_gh "$root"
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	expired_at=$(($(date -u '+%s') - 180))
	claim="DISPATCH_CLAIM nonce=late-n runner=shared-login ts=${now} max_age_s=600 version=test ${lease_field}=late-n device=device-a session=issue-58 phase=prelaunch expires_at=${expired_at}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/58/comments --method POST --field body="$claim" >/dev/null
	claim_id=$(jq -sr 'last.id' "$root/state/comments.jsonl")
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/58/comments --method POST \
		--field body="Dispatching worker (deterministic).
<!-- aidevops:dispatch ${lease_field}=late-n device=device-a session=issue-58 attempt_id=attempt-late claim_id=${claim_id} -->" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/58/comments --method POST \
		--field body="CLAIM_RELEASED reason=worker_claim_ready_deferred runner=shared-login ts=${now} claim_id=${claim_id} nonce=wrong-n" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/58/comments --method POST \
		--field body="CLAIM_RELEASED reason=forged runner=shared-login ts=${now} claim_id=${claim_id} nonce=late-n" >/dev/null
	env -u ISSUE_META_JSON PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 58 owner/repo shared-login >/dev/null 2>"$root/neg.err" ||
		fail "mismatched or untrusted late release retired an expired claim"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/58/comments --method POST \
		--field body="CLAIM_RELEASED reason=worker_claim_ready_deferred runner=shared-login ts=${now} claim_id=${claim_id} nonce=late-n" >/dev/null
	if env -u ISSUE_META_JSON PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 58 owner/repo shared-login >/dev/null 2>"$root/pos.err"; then
		fail "exact release after prelaunch expiry did not retire the dispatch claim"
	fi
	! grep -q 'Traceback' "$root/neg.err" "$root/pos.err" ||
		fail "has-dispatch-comment emitted a Python traceback without issue metadata"
	pass "exact release after prelaunch expiry retires its claim; mismatched releases do not"
	return 0
}

test_generation_bound_releases_and_exact_tokens() {
	local root="${TMP_DIR}/generation-bound" now expires_at="" claim_a="" claim_b=""
	local claim_a_id="" claim_b_id="" lease_field=""
	create_mock_gh "$root"
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	expires_at=$(($(date -u '+%s') + 600))
	lease_field="lease_""token"
	claim_a="DISPATCH_CLAIM nonce=generation-a runner=shared-login ts=${now} max_age_s=600 ${lease_field}=generation-a device=device-a session=issue-52 phase=prelaunch expires_at=${expires_at}"
	claim_b="DISPATCH_CLAIM nonce=generation-b runner=shared-login ts=${now} max_age_s=600 ${lease_field}=generation-b device=device-b session=issue-52 phase=prelaunch expires_at=${expires_at}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/52/comments --method POST --field body="$claim_a" >/dev/null
	claim_a_id=$(jq -sr 'last.id' "$root/state/comments.jsonl")
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/52/comments --method POST --field body="$claim_b" >/dev/null
	claim_b_id=$(jq -sr 'last.id' "$root/state/comments.jsonl")

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/52/comments --method POST \
		--field body="CLAIM_RELEASED reason=legacy runner=shared-login ts=${now}" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 52 owner/repo >/dev/null ||
		fail "unbound legacy release retired active generations"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/52/comments --method POST \
		--field body="CLAIM_RELEASED reason=exact runner=shared-login ts=${now} claim_id=${claim_a_id} nonce=generation-a" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 52 owner/repo >/dev/null ||
		fail "equal-second exact release retired a newer generation"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_LOGIN=attacker MOCK_GH_ASSOCIATION=NONE \
		gh api repos/owner/repo/issues/52/comments --method POST \
		--field body="CLAIM_RELEASED reason=forged runner=attacker ts=${now} claim_id=${claim_b_id} nonce=generation-b" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 52 owner/repo >/dev/null ||
		fail "untrusted exact release retired active generation"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/52/comments --method POST \
		--field body="DISPATCH_LEASE phase=terminal ${lease_field}=generation-b-extra device=device-b session=issue-52 expires_at=0 ts=${now}" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 52 owner/repo >/dev/null ||
		fail "prefix-matched token retired active generation"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/52/comments --method POST \
		--field body="CLAIM_RELEASED reason=exact runner=shared-login ts=${now} claim_id=${claim_b_id} nonce=generation-b" >/dev/null
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$CLAIM" check 52 owner/repo >/dev/null 2>&1; then
		fail "exact release did not retire matching generation"
	fi
	pass "releases and transitions bind exact authenticated generations"
	return 0
}

test_late_terminal_preserves_new_dispatch() {
	local root="${TMP_DIR}/late-terminal" now="" expires_at="" token_field=""
	create_mock_gh "$root"
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	expires_at=$(($(date -u '+%s') + 600))
	token_field="lease_""token"
	local generation=""
	for generation in a b; do
		PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
			gh api repos/owner/repo/issues/53/comments --method POST \
			--field body="DISPATCH_CLAIM nonce=late-${generation} runner=shared-login ts=${now} ${token_field}=late-${generation} device=device-${generation} session=issue-53 expires_at=${expires_at}" >/dev/null
	done
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/53/comments --method POST \
		--field body="Dispatching worker (deterministic).
<!-- aidevops:dispatch ${token_field}=late-b device=device-b session=issue-53 attempt_id=attempt-b claim_id=2 -->" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/53/comments --method POST \
		--field body="DISPATCH_LEASE phase=terminal ${token_field}=late-a device=device-a session=issue-53 expires_at=0 attempt_id=attempt-a" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 53 owner/repo shared-login >/dev/null ||
		fail "late terminal lease A retired correlated dispatch B through legacy fallback"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/53/comments --method POST \
		--field body="CLAIM_RELEASED reason=exact runner=shared-login claim_id=1 nonce=late-a" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 53 owner/repo shared-login >/dev/null ||
		fail "late exact release A retired correlated dispatch B through prose fallback"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/53/comments --method POST \
		--field body="BLOCKED: old attempt A is complete; MERGE_SUMMARY" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 53 owner/repo shared-login >/dev/null ||
		fail "unbound trusted prose retired correlated dispatch B"
	# Exercise the production abort producer through the same public consumer.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" HOME="$root/home" \
		LOGFILE="$root/abort.log" bash -c '
		source "$1/pulse-dispatch-core.sh"
		AIDEVOPS_UNKNOWN_VERSION=unknown
		_claim_comment_id=2
		_claim_lease_token=""
		if _release_dispatch_claim_on_abort 53 owner/repo shared-login fixture_abort; then
			exit 1
		fi
		[[ "$_claim_comment_id" == 2 ]] || exit 1
		_claim_lease_token=late-b
		_release_dispatch_claim_on_abort 53 owner/repo shared-login fixture_abort
		[[ -z "$_claim_comment_id" ]]
	' _ "$SCRIPTS_DIR" || fail "abort producer did not preserve and release its exact generation"
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 53 owner/repo shared-login >/dev/null 2>&1; then
		fail "exact claim-ID and nonce release did not retire correlated dispatch B"
	fi
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api repos/owner/repo/issues/53/comments --method POST \
		--field body="Dispatching worker (deterministic).
<!-- aidevops:dispatch malformed -->" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 53 owner/repo shared-login >/dev/null ||
		fail "malformed correlated dispatch fell back to older terminal evidence"
	pass "late terminals and prose cannot retire a different dispatch generation"
	return 0
}

test_large_comment_history_avoids_argv_limits() {
	local root="${TMP_DIR}/large-history" output="" exit_code=0 dispatch_ts=""
	create_mock_gh "$root"
	write_large_claim_history "$root/state/comments.jsonl" active

	set +e
	output=$(PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		DISPATCH_CLAIM_MAX_AGE=600 DISPATCH_CLAIM_ORPHAN_GRACE=120 \
		"$CLAIM" check 49 owner/repo 2>&1)
	exit_code=$?
	set -e
	[[ "$exit_code" -eq 0 && "$output" == *"ACTIVE_CLAIM"* ]] ||
		fail "oversized active claim history failed: exit=${exit_code} output=${output}"
	pass "oversized claim history preserves launch evidence without argv transport"

	write_large_claim_history "$root/state/comments.jsonl" terminal
	set +e
	output=$(PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		DISPATCH_CLAIM_MAX_AGE=600 "$CLAIM" check 49 owner/repo 2>&1)
	exit_code=$?
	set -e
	[[ "$exit_code" -eq 1 && "$output" != *"failed to parse claim comments"* ]] ||
		fail "oversized terminal claim history failed: exit=${exit_code} output=${output}"
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 49 owner/repo shared-login >/dev/null 2>&1; then
		fail "oversized terminal history did not release dispatch dedup"
	fi
	dispatch_ts=$(jq -sr '[.[] | select(.body | contains("Dispatching worker"))] | last.created_at' "$root/state/comments.jsonl")
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		_stale_recovery_final_evidence_recheck 49 owner/repo "$dispatch_ts" ||
		fail "oversized terminal history blocked stale final evidence recheck"
	pass "oversized terminal history preserves dedup and stale-recovery semantics"
	return 0
}

test_prelaunch_renewal_covers_slow_startup() {
	local root="${TMP_DIR}/renewal" token="" renewal_call=""
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim 47 owner/repo shared-login >"$root/renew.out" 2>&1
	token=$(claim_token "$root/renew.out")
	[[ -n "$token" ]] || fail "renewal claim token missing"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_OVERRIDE_SHARED_LOGIN=ignore \
		"$CLAIM" transition prelaunch 47 owner/repo "$token" issue-47 60
	age_lease_comments "$root" 31 # Only the renewal can still authorize ready.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_OVERRIDE_SHARED_LOGIN=ignore \
		"$CLAIM" transition ready 47 owner/repo "$token" issue-47 30 ||
		fail "self-preserved prelaunch lease did not survive slow startup"
	# shellcheck disable=SC2016 # Match the literal runtime variable in the helper source.
	renewal_call='_hrw_renew_dispatch_prelaunch_lease "$session_key"'
	grep -Fq "$renewal_call" "${SCRIPTS_DIR}/headless-runtime-run.sh" ||
		fail "worker does not renew its prelaunch lease before canary"
	pass "worker prelaunch renewal preserves self claims across override filtering"
	return 0
}

test_prelaunch_renewal_is_monotonic_and_coalesced() {
	local root="${TMP_DIR}/renewal-coalescing" token="" initial_expiry="" extended_expiry=""
	local comment_count=""
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim 51 owner/repo shared-login >"$root/claim.out" 2>&1
	token=$(claim_token "$root/claim.out")
	[[ -n "$token" ]] || fail "coalescing claim token missing"
	initial_expiry=$(jq -sr 'last.body | capture("expires_at=(?<value>[0-9]+)").value | tonumber' \
		"$root/state/comments.jsonl")

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition prelaunch 51 owner/repo "$token" issue-51 10 ||
		fail "covered prelaunch renewal did not succeed"
	comment_count=$(wc -l <"$root/state/comments.jsonl" | tr -d ' ')
	[[ "$comment_count" == "1" ]] || fail "covered prelaunch renewal posted a redundant comment"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition prelaunch 51 owner/repo "$token" issue-51 60 ||
		fail "extending prelaunch renewal failed"
	comment_count=$(wc -l <"$root/state/comments.jsonl" | tr -d ' ')
	[[ "$comment_count" == "2" ]] || fail "extending prelaunch renewal did not post exactly once"
	extended_expiry=$(jq -sr '[.[] | select(.body | contains("DISPATCH_LEASE phase=prelaunch"))] | last.body | capture("expires_at=(?<value>[0-9]+)").value | tonumber' \
		"$root/state/comments.jsonl")
	[[ "$extended_expiry" -gt "$initial_expiry" ]] || fail "prelaunch renewal did not extend expiry"

	# The warm-up recheck has three seconds of clock/read jitter but still
	# targets exactly the same absolute preparation window (GH#43141).
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		AIDEVOPS_PRELAUNCH_EXPIRY_CAP="$extended_expiry" \
		"$CLAIM" transition prelaunch 51 owner/repo "$token" issue-51 63 ||
		fail "pinned prelaunch recheck failed"
	[[ "$(wc -l <"$root/state/comments.jsonl" | tr -d ' ')" == "2" ]] ||
		fail "prelaunch clock jitter posted a redundant comment"

	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition prelaunch 51 owner/repo "$token" issue-51 5 ||
		fail "regressive prelaunch renewal did not succeed as a no-op"
	comment_count=$(wc -l <"$root/state/comments.jsonl" | tr -d ' ')
	[[ "$comment_count" == "2" ]] || fail "regressive prelaunch renewal posted a comment"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition ready 51 owner/repo "$token" issue-51 90 ||
		fail "ready transition failed after coalesced renewal"
	comment_count=$(wc -l <"$root/state/comments.jsonl" | tr -d ' ')
	[[ "$comment_count" == "3" ]] || fail "ready transition was incorrectly coalesced"
	pass "prelaunch renewals are monotonic and redundant comments are coalesced"
	return 0
}

test_prelaunch_renewal_coalesces_clock_jitter() {
	local root="${TMP_DIR}/renewal-jitter" token="" comment_count=""
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=120 \
		"$CLAIM" claim 58 owner/repo shared-login >"$root/claim.out" 2>&1
	token=$(claim_token "$root/claim.out")
	[[ -n "$token" ]] || fail "jitter claim token missing"

	# +3s jitter when >=60s of prelaunch lease remain must coalesce (GH#43141).
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition prelaunch 58 owner/repo "$token" issue-58 123 ||
		fail "jitter prelaunch renewal failed"
	comment_count=$(wc -l <"$root/state/comments.jsonl" | tr -d ' ')
	[[ "$comment_count" == "1" ]] || fail "jitter prelaunch renewal posted a redundant comment (count=$comment_count)"

	# A genuine extension beyond the 30s slack must still post once.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition prelaunch 58 owner/repo "$token" issue-58 200 ||
		fail "substantial prelaunch extension failed"
	comment_count=$(wc -l <"$root/state/comments.jsonl" | tr -d ' ')
	[[ "$comment_count" == "2" ]] || fail "substantial prelaunch extension did not post once (count=$comment_count)"
	pass "prelaunch renewal coalesces clock-skew jitter when >=60s remain"
	return 0
}

# GH#36771: a slow consensus that consumes most of the initial lease renews it
# once before handoff, so the dispatcher's first renewal still matches.
test_slow_consensus_renews_won_lease_before_handoff() {
	local root="${TMP_DIR}/slow-consensus" token="" initial_expiry="" renewed_expiry=""
	create_mock_gh "$root"
	# Consume more than half the grace, leaving time for the real handoff checks.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=9 DISPATCH_CLAIM_ORPHAN_GRACE=16 \
		"$CLAIM" claim 56 owner/repo shared-login >"$root/claim.out" 2>"$root/claim.err" ||
		fail "slow-consensus claim did not win: $(tr '\n' ' ' <"$root/claim.err")"
	token=$(sed -n 's/.*lease_token=\([^ ]*\).*/\1/p' "$root/claim.out")
	[[ -n "$token" ]] || fail "slow-consensus claim token missing"
	grep -q '^CLAIM_LEASE_RENEWED: issue=#56 ' "$root/claim.err" ||
		fail "slow-consensus winner did not renew its mostly-consumed lease"
	local since=""
	since=$(jq -sr '.[0].created_at | fromdateiso8601 - 1 | todateiso8601' "$root/state/comments.jsonl")
	grep -Fq "&since=$since --paginate --slurp" "$root/state/calls.log" ||
		fail "handoff did not bound the live read to the winning claim and later events"
	grep -Fq 'comments?per_page=100 --paginate --slurp' "$root/state/calls.log" ||
		fail "consensus did not fetch the full timeline"
	initial_expiry=$(jq -sr '[.[] | select(.body | contains("DISPATCH_CLAIM nonce="))] | first.body | capture("expires_at=(?<value>[0-9]+)").value | tonumber' \
		"$root/state/comments.jsonl")
	renewed_expiry=$(jq -sr '[.[] | select(.body | contains("DISPATCH_LEASE phase=prelaunch"))] | last.body | capture("expires_at=(?<value>[0-9]+)").value | tonumber' \
		"$root/state/comments.jsonl")
	[[ "$renewed_expiry" -gt "$initial_expiry" ]] || fail "slow-consensus renewal did not extend expiry"
	age_lease_comments "$root" 8 # 9 + 8 exceeds the initial 16s, not the renewal.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition prelaunch 56 owner/repo "$token" issue-56 30 ||
		fail "dispatcher renewal after slow consensus saw an unmatched lease"
	pass "slow consensus renews the won lease once before dispatcher handoff"
	return 0
}

expect_transition_denial() {
	local root="$1" expected="$2" secret="$3"
	shift 3
	local rc=0
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" "$@" >"$root/denial.out" 2>"$root/denial.err" || rc=$?
	[[ "$rc" -eq 1 ]] || fail "transition ${expected} changed its exit code: rc=${rc}"
	[[ ! -s "$root/denial.out" ]] || fail "transition ${expected} wrote machine-readable stdout"
	[[ "$(grep -c '^DISPATCH_LEASE_TRANSITION_DENIED ' "$root/denial.err")" == 1 ]] ||
		fail "transition ${expected} did not emit exactly one denial reason"
	grep -qx "DISPATCH_LEASE_TRANSITION_DENIED reason=${expected}" "$root/denial.err" ||
		fail "transition denial was not attributed to ${expected}"
	! grep -qF -e "$secret" -e 'synthetic-post-secret-fixture' "$root/denial.err" ||
		fail "transition ${expected} disclosed a secret-like value"
	return 0
}

test_transition_denials_are_attributed() {
	local root="${TMP_DIR}/transition-denials" token="" unmatched="synthetic-unmatched-lease-fixture"
	local post_count_before="" post_count_after=""
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim 54 owner/repo shared-login >"$root/claim.out" 2>&1
	token=$(claim_token "$root/claim.out")
	[[ -n "$token" ]] || fail "attribution claim token missing"

	expect_transition_denial "$root" invalid_arguments "$token" \
		env AIDEVOPS_DEVICE_ID=device-a "$CLAIM" transition prelaunch 54 owner/repo "" issue-54 60
	expect_transition_denial "$root" lease_unmatched "$unmatched" \
		env AIDEVOPS_DEVICE_ID=device-a "$CLAIM" transition prelaunch 54 owner/repo "$unmatched" issue-54 60
	expect_transition_denial "$root" device_mismatch "$token" \
		env AIDEVOPS_DEVICE_ID=device-b "$CLAIM" transition prelaunch 54 owner/repo "$token" issue-54 60
	expect_transition_denial "$root" session_mismatch "$token" \
		env AIDEVOPS_DEVICE_ID=device-a "$CLAIM" transition prelaunch 54 owner/repo "$token" issue-999 60
	post_count_before=$(grep -c -- '--method POST' "$root/state/calls.log")
	expect_transition_denial "$root" mutation_failed "$token" \
		env AIDEVOPS_DEVICE_ID=device-a MOCK_GH_POST_FAIL=1 "$CLAIM" transition prelaunch 54 owner/repo "$token" issue-54 600
	post_count_after=$(grep -c -- '--method POST' "$root/state/calls.log")
	[[ "$post_count_after" -eq $((post_count_before + 1)) ]] || fail "failed lease mutation was retried"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition ready 54 owner/repo "$token" issue-54 30 2>"$root/ready.err" ||
		fail "attribution fixture ready transition failed"
	! grep -q '^DISPATCH_LEASE_TRANSITION_DENIED ' "$root/ready.err" || fail "successful transition emitted a denial"
	expect_transition_denial "$root" phase_disallowed "$token" \
		env AIDEVOPS_DEVICE_ID=device-a "$CLAIM" transition prelaunch 54 owner/repo "$token" issue-54 60
	pass "transition denials keep exit codes and emit one allowlisted reason without secrets"
	return 0
}

# GH#35574: a ready-PR handoff release (worker_ready_missing_linkage/summary)
# must retire its generation-marked dispatch lock through the real release
# path, or merged-partial continuation stays blocked for the active window.
_ready_release_fixture() {
	local root="$1" issue="$2" claim_helper="$3" token="" claim_id="" token_field="lease_""token"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim "$issue" owner/repo shared-login >"$root/claim-${issue}.out" 2>&1
	token=$(claim_token "$root/claim-${issue}.out")
	[[ -n "$token" ]] || fail "ready-release claim token missing for #${issue}"
	claim_id=$(jq -sr 'last.id' "$root/state/comments.jsonl")
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		"$CLAIM" transition ready "$issue" owner/repo "$token" "issue-${issue}" 7200 ||
		fail "ready-release fixture ready transition failed for #${issue}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		gh api "repos/owner/repo/issues/${issue}/comments" --method POST \
		--field body="Dispatching worker (deterministic).
<!-- aidevops:dispatch ${token_field}=${token} device=device-a session=issue-${issue} attempt_id=attempt-${issue} claim_id=${claim_id} -->" >/dev/null
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment "$issue" owner/repo shared-login >/dev/null ||
		fail "ready-release fixture dispatch was not active for #${issue}"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" HOME="$root/home" \
		AIDEVOPS_DEVICE_ID=device-a AIDEVOPS_DISPATCH_LEASE_DEVICE=device-a AIDEVOPS_ATTEMPT_ID="attempt-${issue}" \
		AIDEVOPS_DISPATCH_LEASE_TOKEN="$token" DISPATCH_CLAIM_HELPER="$claim_helper" \
		DISPATCH_REPO_SLUG=owner/repo WORKER_ISSUE_NUMBER="$issue" WORKER_GITHUB_LOGIN=shared-login \
		AIDEVOPS_CLAIM_RELEASE_POST_RETRY_DELAY=0 bash -c '
		print_info() { return 0; }
		print_warning() { printf "WARN %s\n" "$1" >&2; return 0; }
		SCRIPT_DIR="$1"
		source "$1/headless-runtime-failure.sh"
		_release_dispatch_claim "issue-$2" worker_ready_missing_linkage 0 0
	' _ "$SCRIPTS_DIR" "$issue" 2>"$root/release-${issue}.err" ||
		fail "ready-release path failed for #${issue}"
	[[ "$(grep -c "CLAIM_RELEASED reason=worker_ready_missing_linkage" "$root/state/comments.jsonl")" -ge 1 ]] ||
		fail "ready-release did not persist CLAIM_RELEASED for #${issue}"
	! grep -qF "$token" "$root/release-${issue}.err" || fail "ready-release diagnostics disclosed the lease token"
	return 0
}

test_ready_handoff_release_retires_marked_dispatch() {
	local root="${TMP_DIR}/ready-handoff-release"
	create_mock_gh "$root"

	# The producer now emits an exact claim_id/nonce release. The existing
	# reader treats that authenticated release as terminal even without a helper.
	# Unbound-release rejection remains covered by the generation tests above.
	_ready_release_fixture "$root" 55 "${root}/missing-claim-helper"
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 55 owner/repo shared-login >/dev/null; then
		fail "exact bound release left its generation-marked dispatch active"
	fi
	grep -q 'Terminal lease helper unavailable for #55' "$root/release-55.err" ||
		fail "missing terminal lease helper was not surfaced"

	: >"$root/state/comments.jsonl"
	_ready_release_fixture "$root" 56 "$CLAIM"
	grep -q 'CLAIM_RELEASED .*claim_id=[0-9]* nonce=[^ ]* .*session=issue-56' "$root/state/comments.jsonl" ||
		fail "ready-release did not bind its terminal release to the claim generation"
	if PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" DISPATCH_COMMENT_MAX_AGE=600 \
		"$DEDUP" has-dispatch-comment 56 owner/repo shared-login >/dev/null 2>&1; then
		fail "ready-handoff release left the generation-marked dispatch active"
	fi
	pass "ready-handoff release terminalizes its exact claim with or without a lease helper"
	return 0
}

test_takeover_recheck_precedes_mutation() {
	local root="${TMP_DIR}/takeover"
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 "$CLAIM" claim 46 owner/repo shared-login >/dev/null
	MUTATION_CALLED=0
	set_issue_status() { MUTATION_CALLED=1; return 0; }
	_stale_recovery_has_unresolved_blocked_by() { return 1; }
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" \
		_stale_recovery_apply 46 owner/repo shared-login stale "2000-01-01T00:00:00Z" >/dev/null
	[[ "$MUTATION_CALLED" -eq 0 ]] || fail "takeover mutation ran after evidence changed"
	pass "final evidence recheck blocks takeover mutation"
	return 0
}

test_invalid_device_not_public() {
	local root="${TMP_DIR}/device"
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=$'bad device\nINJECTED' \
		AIDEVOPS_DEVICE_ID_FILE="$root/device-id" DISPATCH_CLAIM_WINDOW=0 \
		"$CLAIM" claim 45 owner/repo shared-login >/dev/null 2>&1
	if grep -Fq 'INJECTED' "$root/state/comments.jsonl"; then fail "invalid device reached public marker"; fi
	pass "invalid device IDs are rejected before public output"
	return 0
}

# GH#41626: a live worker renews its ready ledger lease so check-issue and the
# orphan reaper keep seeing it. Renewal extends only and keeps phase ready; a
# foreign token, a terminal lease and an expired lease are refused.
test_ready_lease_renewal_extends_live_owner_only() {
	local ledger_dir="${TMP_DIR}/ready-renewal" file="" before="" after="" phase="" lines_before="" lines_after=""
	export AIDEVOPS_DISPATCH_LEDGER_DIR="$ledger_dir"
	export AIDEVOPS_DEVICE_ID=device-fixture-a
	mkdir -p "$ledger_dir"
	file="$ledger_dir/dispatch-ledger.jsonl"
	"$LEDGER" register --session-key issue-renew --issue 3 --repo owner/repo --pid $$ \
		--lease-token token-r --device-id device-fixture-a --lease-ttl 30
	"$LEDGER" ready --session-key issue-renew --lease-token token-r --lease-ttl 30
	before=$(jq -sr '[.[] | select(.session_key == "issue-renew")] | last.lease_expires_at' "$file")
	"$LEDGER" renew --session-key issue-renew --lease-token token-r --lease-ttl 600 ||
		fail "ready lease renewal failed"
	after=$(jq -sr '[.[] | select(.session_key == "issue-renew")] | last.lease_expires_at' "$file")
	phase=$(jq -sr '[.[] | select(.session_key == "issue-renew")] | last.lease_phase' "$file")
	[[ "$after" -gt "$before" && "$phase" == ready ]] || fail "ready renewal did not extend while keeping phase ready"
	lines_before=$(wc -l <"$file" | tr -d ' ')
	"$LEDGER" renew --session-key issue-renew --lease-token token-r --lease-ttl 30 ||
		fail "regressive ready renewal did not succeed as a no-op"
	lines_after=$(wc -l <"$file" | tr -d ' ')
	[[ "$lines_before" == "$lines_after" ]] || fail "regressive ready renewal shortened or rewrote the lease"
	if "$LEDGER" renew --session-key issue-renew --lease-token token-x --lease-ttl 600 >/dev/null 2>&1; then
		fail "foreign token renewed a ready lease"
	fi
	"$LEDGER" check-issue --issue 3 --repo owner/repo >/dev/null || fail "renewed ready lease not visible to check-issue"
	"$LEDGER" complete --session-key issue-renew --lease-token token-r
	if "$LEDGER" renew --session-key issue-renew --lease-token token-r --lease-ttl 600 >/dev/null 2>&1; then
		fail "terminal lease was renewed"
	fi
	"$LEDGER" register --session-key issue-expired --issue 4 --repo owner/repo --pid $$ \
		--lease-token token-e --device-id device-fixture-a --lease-ttl 30
	"$LEDGER" ready --session-key issue-expired --lease-token token-e --lease-ttl 1
	sleep 2
	if "$LEDGER" renew --session-key issue-expired --lease-token token-e --lease-ttl 600 >/dev/null 2>&1; then
		fail "expired ready lease was revived"
	fi
	grep -Fxq $'\t_invoke_opencode_start_lease_renewer' "${SCRIPTS_DIR}/headless-runtime-invoke.sh" ||
		fail "worker runtime does not start the ready lease renewer with its monitors"
	pass "ready lease renewal extends a live owner only and keeps phase ready"
	return 0
}

# GH#42340: primary_cooldown read deferrals on the ready transition report
# sanitized facts, wait only inside the prelaunch lease deadline, and the
# worker classifies an unrecovered one as a deferred launch.
# Args: $1 fixture root with a ready claim for #57, $2 its lease token.
_ready_transition_primary_cooldown_checks() {
	local root="$1" token="$2" defer_flag=""
	# An unrecovered deferral reports its sanitized kind and epoch.
	expect_transition_denial "$root" claims_unavailable "$token" \
		env AIDEVOPS_DEVICE_ID=device-a DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS=5 \
		MOCK_GH_DEFER_ALWAYS_SECONDS=120 MOCK_GH_DEFER_KIND=primary_cooldown \
		"$CLAIM" transition ready 57 owner/repo "$token" issue-57 60
	grep -Eq '^DISPATCH_CLAIM_READ_DEFERRED op=claim_comments outcome=unrecovered deferred_by=primary_cooldown retry_at=[0-9]+$' \
		"$root/denial.err" || fail "unrecovered primary_cooldown deferral was not reported"
	! grep -q 'resource=core' "$root/denial.err" || fail "raw gh-transport stderr leaked"

	# Without a lease deadline a short primary_cooldown deferral still fails fast.
	defer_flag="$root/primary-deferred-once"
	expect_transition_denial "$root" claims_unavailable "$token" \
		env AIDEVOPS_DEVICE_ID=device-a DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS=15 \
		MOCK_GH_PRIMARY_DEFER_ONCE_FILE="$defer_flag" MOCK_GH_DEFER_SECONDS=1 \
		"$CLAIM" transition ready 57 owner/repo "$token" issue-57 60

	# With a lease deadline inside the budget it waits and succeeds.
	# A fresh prelaunch claim, since claim #57 is already ready.
	local primary_root="${TMP_DIR}/ready-defer-primary" primary_token=""
	create_mock_gh "$primary_root"
	PATH="$primary_root/bin:$PATH" MOCK_GH_STATE="$primary_root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim 58 owner/repo shared-login >"$primary_root/claim.out" 2>&1 ||
		fail "primary-defer claim failed"
	primary_token=$(claim_token "$primary_root/claim.out")
	[[ -n "$primary_token" ]] || fail "primary-defer claim token missing"
	PATH="$primary_root/bin:$PATH" MOCK_GH_STATE="$primary_root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS=15 \
		DISPATCH_CLAIM_READ_DEFER_DEADLINE_EPOCH="$(($(date +%s) + 30))" \
		MOCK_GH_PRIMARY_DEFER_ONCE_FILE="$primary_root/deferred-once" MOCK_GH_DEFER_SECONDS=1 \
		"$CLAIM" transition ready 58 owner/repo "$primary_token" issue-58 60 2>"$primary_root/primary.err" ||
		fail "ready transition failed to wait out a short primary_cooldown deferral"
	grep -q '^DISPATCH_CLAIM_READ_DEFERRED op=claim_comments wait_s=' "$primary_root/primary.err" ||
		fail "primary_cooldown wait was not logged"

	# A wait that would cross the lease deadline fails fast, never waits past it.
	local started=0 elapsed=0
	started=$SECONDS
	expect_transition_denial "$root" claims_unavailable "$token" \
		env AIDEVOPS_DEVICE_ID=device-a DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS=60 \
		DISPATCH_CLAIM_READ_DEFER_DEADLINE_EPOCH="$(($(date +%s) + 2))" \
		MOCK_GH_DEFER_ALWAYS_SECONDS=5 \
		"$CLAIM" transition ready 57 owner/repo "$token" issue-57 60
	elapsed=$((SECONDS - started))
	[[ "$elapsed" -lt 5 ]] || fail "read deferral waited past the lease deadline (${elapsed}s)"
	! grep -q 'wait_s=' "$root/denial.err" || fail "read deferral waited although retry_at is past the deadline"

	# The worker classifies the deferred read as a deferred launch and logs it.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" MOCK_GH_DEFER_ALWAYS_SECONDS=120 \
		MOCK_GH_DEFER_KIND=primary_cooldown bash -c '
		set -euo pipefail
		SCRIPT_DIR="$1"
		print_warning() { printf "WARN:%s\n" "$1"; }
		source "${SCRIPT_DIR}/headless-runtime-worker-prepare.sh"
		WORKER_ISSUE_NUMBER=57
		DISPATCH_REPO_SLUG=owner/repo
		AIDEVOPS_DISPATCH_LEASE_TOKEN="$2"
		AIDEVOPS_DISPATCH_LEASE_DEVICE=device-a
		_HRW_PRELAUNCH_LEASE_EXPIRES_AT=$(($(date +%s) + 20))
		_WORKER_PRELAUNCH_FAILURE_REASON=""
		if _hrw_transition_claim_ready issue-57; then exit 2; fi
		printf "FAILURE_REASON=%s\n" "$_WORKER_PRELAUNCH_FAILURE_REASON"
	' _ "$SCRIPTS_DIR" "$token" >"$root/hrw-deferred.out" 2>&1 ||
		fail "_hrw_transition_claim_ready deferral check failed"
	grep -Eq 'reason=claims_unavailable deferred_by=primary_cooldown retry_at=[0-9]+ outcome=worker_claim_ready_deferred' \
		"$root/hrw-deferred.out" || fail "_hrw_transition_claim_ready did not log the sanitized deferral"
	grep -q 'FAILURE_REASON=worker_claim_ready_deferred' "$root/hrw-deferred.out" ||
		fail "_hrw_transition_claim_ready did not classify the deferred launch"
	! grep -qF "$token" "$root/hrw-deferred.out" ||
		fail "_hrw_transition_claim_ready leaked lease token on deferral"
	return 0
}

test_ready_transition_recovers_local_admission_deferral() {
	local root="${TMP_DIR}/ready-defer" token="" defer_flag="" err_out=""
	create_mock_gh "$root"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_ORPHAN_GRACE=30 \
		"$CLAIM" claim 57 owner/repo shared-login >"$root/claim.out" 2>&1
	token=$(claim_token "$root/claim.out")
	[[ -n "$token" ]] || fail "ready-defer claim token missing"

	# A retry_at outside the bounded budget fails fast as claims_unavailable.
	expect_transition_denial "$root" claims_unavailable "$token" \
		env AIDEVOPS_DEVICE_ID=device-a DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS=5 \
		MOCK_GH_DEFER_ALWAYS_SECONDS=120 \
		"$CLAIM" transition ready 57 owner/repo "$token" issue-57 60

	# A short attempted=false local_admission deferral waits and succeeds cleanly.
	defer_flag="$root/deferred-once"
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" AIDEVOPS_DEVICE_ID=device-a \
		DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS=15 \
		MOCK_GH_DEFER_ONCE_FILE="$defer_flag" MOCK_GH_DEFER_SECONDS=1 \
		"$CLAIM" transition ready 57 owner/repo "$token" issue-57 60 2>"$root/defer.err" ||
		fail "ready transition failed to recover from short local_admission deferral"
	[[ -f "$defer_flag" ]] || fail "deferral fixture did not trigger"
	grep -q '^DISPATCH_CLAIM_READ_DEFERRED op=claim_comments ' "$root/defer.err" ||
		fail "deferral retry did not log DISPATCH_CLAIM_READ_DEFERRED"

	_ready_transition_primary_cooldown_checks "$root" "$token"

	# Worker prepare helper propagates lease device ID and logs allowlisted reason only.
	PATH="$root/bin:$PATH" MOCK_GH_STATE="$root/state" bash -c '
		set -euo pipefail
		SCRIPT_DIR="$1"
		print_warning() { printf "WARN:%s\n" "$1"; }
		source "${SCRIPT_DIR}/headless-runtime-worker-prepare.sh"
		WORKER_ISSUE_NUMBER=57
		DISPATCH_REPO_SLUG=owner/repo
		AIDEVOPS_DISPATCH_LEASE_TOKEN="$2"
		AIDEVOPS_DISPATCH_LEASE_DEVICE=device-wrong
		AIDEVOPS_DISPATCH_READY_DEFER_BUDGET_SECONDS=0
		_WORKER_PRELAUNCH_FAILURE_REASON=""
		if _hrw_transition_claim_ready issue-57; then exit 2; fi
		printf "FAILURE_REASON=%s\n" "$_WORKER_PRELAUNCH_FAILURE_REASON"
	' _ "$SCRIPTS_DIR" "$token" >"$root/hrw.out" 2>&1 ||
		fail "_hrw_transition_claim_ready attribution check failed"
	grep -q 'reason=device_mismatch' "$root/hrw.out" ||
		fail "_hrw_transition_claim_ready did not log allowlisted device_mismatch reason"
	grep -q 'FAILURE_REASON=worker_claim_ready_transition_failed' "$root/hrw.out" ||
		fail "_hrw_transition_claim_ready did not set failure reason"
	! grep -qF "$token" "$root/hrw.out" ||
		fail "_hrw_transition_claim_ready leaked lease token"
	pass "ready transition waits out short local_admission deferrals and attributes denials"
	return 0
}

test_local_ledger_guards
test_concurrent_same_login_devices
test_launch_crash_ready_terminal_race
test_untrusted_dispatch_identity_cannot_replace_active_lock
test_correlated_terminal_before_dispatch_releases_exact_attempt
test_late_release_after_prelaunch_expiry_retires_claim
test_generation_bound_releases_and_exact_tokens
test_late_terminal_preserves_new_dispatch
test_large_comment_history_avoids_argv_limits
test_prelaunch_renewal_covers_slow_startup
test_prelaunch_renewal_is_monotonic_and_coalesced
test_prelaunch_renewal_coalesces_clock_jitter
test_slow_consensus_renews_won_lease_before_handoff
test_transition_denials_are_attributed
test_ready_handoff_release_retires_marked_dispatch
test_invalid_device_not_public
test_takeover_recheck_precedes_mutation
test_ready_lease_renewal_extends_live_owner_only
test_ready_transition_recovers_local_admission_deferral
printf '\nAtomic lease concurrency tests passed\n'
exit 0
