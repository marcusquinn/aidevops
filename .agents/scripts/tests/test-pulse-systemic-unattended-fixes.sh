#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for GH#42546 systemic pulse and worker fixes:
#   1. Partial assignment_failed rollback + status-less assigned zombie sweep
#   2. Pinned OpenCode invocation profile across XDG_DATA_HOME export + V1 usage exit classification
#   3. Enrichment active-label deferral + fail-closed enrichment target verification
#   4. Active canonical consolidated spec hygiene (no false hold_label_present anomaly)
#   5. Parent phase-nudge workflow recognition of ## Children bullet/table declarations
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${TEST_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPTS_DIR}/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

assert_eq() {
	local name="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS %s\n' "$name"
		PASS=$((PASS + 1))
	else
		printf 'FAIL %s: expected [%s], got [%s]\n' "$name" "$expected" "$actual"
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_contains() {
	local name="$1" needle="$2" haystack="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		printf 'PASS %s\n' "$name"
		PASS=$((PASS + 1))
	else
		printf 'FAIL %s: expected substring [%s] in [%s]\n' "$name" "$needle" "$haystack"
		FAIL=$((FAIL + 1))
	fi
	return 0
}

test_fix1_partial_assignment_rollback() {
	local out=""
	out=$(
		set -euo pipefail
		LOGFILE="${WORK}/fix1a.log"
		: >"$LOGFILE"
		# shellcheck source=../pulse-dispatch-core.sh
		source "${SCRIPTS_DIR}/pulse-dispatch-core.sh"
		_PULSE_DISPATCH_OPEN_STATE="OPEN"
		STATE_FILE="${WORK}/fix1a.state"
		STATUS_CALLS="${WORK}/fix1a.calls"
		: >"$STATUS_CALLS"
		gh() {
			if [[ "$1" == "api" ]]; then
				printf '[[{"id":7001,"user":{"login":"runner-a"},"body":"DISPATCH_CLAIM nonce=abc runner=runner-a"}]]\n'
				return 0
			fi
			return 1
		}
		gh_issue_view() {
			cat "$STATE_FILE"
			return 0
		}
		set_issue_status() {
			printf '%s\n' "$*" >>"$STATUS_CALLS"
			printf '{"state":"OPEN","labels":[{"name":"status:available"},{"name":"auto-dispatch"}],"assignees":[],"locked":true}\n' >"$STATE_FILE"
			return 0
		}
		unlock_issue_after_worker() { return 0; }
		_auto_dispatch_lock_required() { return 0; }

		# Case A: partial assignment_failed removed status:available before adding status:queued
		printf '{"state":"OPEN","labels":[{"name":"auto-dispatch"}],"assignees":[{"login":"runner-a"}],"locked":true}\n' >"$STATE_FILE"
		rc_a=0
		_rollback_prelaunch_ownership 42467 "o/r" "runner-a" "7001" "worker_launch_rc_2:assignment_failed" || rc_a=$?

		# Case B: partial assignment_failed added assignee while status:available remained
		printf '{"state":"OPEN","labels":[{"name":"status:available"},{"name":"auto-dispatch"}],"assignees":[{"login":"runner-a"}],"locked":true}\n' >"$STATE_FILE"
		rc_b=0
		_rollback_prelaunch_ownership 42467 "o/r" "runner-a" "7001" "worker_launch_rc_2:assignment_failed" || rc_b=$?

		# Case C: active status:in-progress must never be rolled back
		printf '{"state":"OPEN","labels":[{"name":"status:in-progress"},{"name":"auto-dispatch"}],"assignees":[{"login":"runner-a"}],"locked":true}\n' >"$STATE_FILE"
		rc_c=0
		_rollback_prelaunch_ownership 42467 "o/r" "runner-a" "7001" "worker_launch_rc_2:assignment_failed" || rc_c=$?

		printf '%s|%s|%s|%s\n' "$rc_a" "$rc_b" "$rc_c" "$(wc -l <"$STATUS_CALLS" | tr -d ' ')"
	)
	assert_eq "Fix 1a: partial assignment_failed rolls back status-less and available+assigned, skips in-progress" "0|0|0|2" "$out"
	return 0
}

test_fix1_statusless_zombie_reconcile() {
	local out=""
	out=$(
		set -euo pipefail
		LOGFILE="${WORK}/fix1b.log"
		: >"$LOGFILE"
		# shellcheck source=../pulse-issue-reconcile-stale.sh
		source "${SCRIPTS_DIR}/pulse-issue-reconcile-stale.sh"
		REPOS_FILE="${WORK}/repos.json"
		printf '{"initialized_repos":[{"slug":"o/r","local_only":false}]}\n' >"$REPOS_FILE"
		DEDUP_CALLS="${WORK}/fix1b.dedup"
		STATUS_CALLS="${WORK}/fix1b.status"
		: >"$DEDUP_CALLS"
		: >"$STATUS_CALLS"
		cat >"${WORK}/fake-dedup.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DEDUP_CALLS"
exit 0
EOF
		chmod +x "${WORK}/fake-dedup.sh"
		export DEDUP_CALLS
		repo_allows_pulse_write_actions() { return 0; }
		_normalize_repo_listing() {
			printf '[{"number":101,"assignees":[{"login":"runner-a"}],"labels":[{"name":"auto-dispatch"}],"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"},{"number":102,"assignees":[{"login":"runner-b"}],"labels":[{"name":"auto-dispatch"}],"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]\n'
			return 0
		}
		_pir_prior_lifecycle_assignees() {
			if [[ "$2" == "102" ]]; then
				printf 'runner-b\n'
			fi
			return 0
		}
		set_issue_status() {
			printf '%s\n' "$*" >>"$STATUS_CALLS"
			return 0
		}
		_normalize_unassign_available_stale "runner-a" "$REPOS_FILE" "1796900000" "${WORK}/fake-dedup.sh"
		printf '%s|%s\n' "$(tr '\n' ';' <"$DEDUP_CALLS")" "$(tr '\n' ';' <"$STATUS_CALLS")"
	)
	assert_eq "Fix 1b: Pass 2c recovers status-less assigned zombies via is-assigned and status restore" \
		"is-assigned 101 o/r runner-a;|102 o/r available --remove-assignee runner-b;" "$out"
	return 0
}

test_fix2_pinned_profile_and_cli_usage() {
	local out=""
	out=$(
		set -euo pipefail
		STUB_BIN="${WORK}/fix2-bin"
		mkdir -p "$STUB_BIN" "${WORK}/fix2-wd" "${WORK}/fix2-iso"
		cat >"${STUB_BIN}/opencode" <<'EOF'
#!/usr/bin/env bash
printf '1.19.6\n'
EOF
		chmod +x "${STUB_BIN}/opencode"
		export PATH="${STUB_BIN}:${PATH}"
		export HOME="${WORK}/fix2-home"
		mkdir -p "$HOME"
		unset AIDEVOPS_OPENCODE_PROFILE
		# shellcheck source=../headless-runtime-helper.sh
		source "${SCRIPTS_DIR}/headless-runtime-helper.sh" >/dev/null
		V2_READY_NOW=0
		aidevops_opencode_profile_id() { printf 'v2\n'; }
		_headless_v2_readiness_check() {
			[[ "$V2_READY_NOW" == "1" ]] && return 0
			_HEADLESS_V2_NOT_READY_REASON="no model"
			return 1
		}
		_HEADLESS_EFFECTIVE_OPENCODE_PROFILE=""
		_HEADLESS_EFFECTIVE_OPENCODE_PROFILE_KEY=""
		_headless_resolve_effective_opencode_profile 2>/dev/null

		output_file="${WORK}/fix2.out"
		exit_code_file="${WORK}/fix2.exit"
		: >"$output_file"
		_invoke_work_dir="${WORK}/fix2-wd"
		runtime_role="worker"
		private_workload=0
		public_triage=0
		HEADLESS=1
		isolated_data_dir="${WORK}/fix2-iso"
		cmd=("${STUB_BIN}/opencode" run "hello")
		_invoke_opencode_validate_context

		# Now flip V2 readiness to ready AND change XDG_DATA_HOME as isolation does.
		V2_READY_NOW=1
		export XDG_DATA_HOME="$isolated_data_dir"
		_oc_cmd=()
		_invoke_opencode_prepare_child_command
		printf '%s\n' "${_oc_cmd[*]}"
	)
	assert_contains "Fix 2a: pinned V1 profile keeps uppercase WARN after XDG_DATA_HOME export" "--log-level WARN" "$out"
	if [[ "$out" == *"--standalone"* || "$out" == *"--log-level warn"* ]]; then
		printf 'FAIL Fix 2a: V2 flags leaked into pinned V1 command: [%s]\n' "$out"
		FAIL=$((FAIL + 1))
	else
		printf 'PASS Fix 2a: pinned V1 profile never injects --standalone or lowercase warn\n'
		PASS=$((PASS + 1))
	fi

	local classify_out=""
	classify_out=$(
		set -euo pipefail
		# shellcheck source=../headless-runtime-profile.sh
		source "${SCRIPTS_DIR}/headless-runtime-profile.sh"
		_failure_reason="" _failure_runtime_error_type="" _failure_classification_source="" _failure_classification_pattern=""
		v1_usage=$'opencode run [message..]\n\nrun opencode with a message\n\npositionals:\n  message  message to send\n\noptions:\n  --print-logs  print logs to stderr\n  --log-level   log level  [choices: "debug", "info", "warn", "error"]\n'
		_classify_runtime_cli_flag_failure "$v1_usage" "1" >/dev/null
		res1="$_failure_reason"
		type1="$_failure_runtime_error_type"
		pat1="$_failure_classification_pattern"

		json_wrapped=$'{"type":"text","part":{"text":"opencode run [message..]"}}\nopencode run [message..]\noptions:\n  --log-level   log level\n'
		rc2=0
		_classify_runtime_cli_flag_failure "$json_wrapped" "1" >/dev/null || rc2=$?
		printf '%s|%s|%s|%s\n' "$res1" "$type1" "$pat1" "$rc2"
	)
	assert_eq "Fix 2b: V1 help-only usage exit classifies as runtime_cli_flag_error and ignores JSON-bearing output" \
		"local_error|runtime_cli_flag_error|opencode_cli_usage_exit|1" "$classify_out"
	return 0
}

test_fix3_enrichment_guard_and_ownership() {
	local out=""
	out=$(
		set -euo pipefail
		LOGFILE="${WORK}/fix3a.log"
		: >"$LOGFILE"
		MARKED="${WORK}/fix3a.marked"
		: >"$MARKED"
		# shellcheck source=../pulse-quality-debt.sh
		source "${SCRIPTS_DIR}/pulse-quality-debt.sh"
		_enrichment_should_skip_for_objective() { return 1; }
		_ff_with_lock() {
			shift
			printf '%s\n' "$*" >>"$MARKED"
			return 0
		}
		gh() {
			if [[ "$3" == "501" ]]; then
				printf '{"title":"t","body":"b","state":"OPEN","labels":[{"name":"status:in-progress"}]}\n'
			elif [[ "$3" == "502" ]]; then
				printf '{"title":"t","body":"b","state":"OPEN","labels":[{"name":"parent-task"}]}\n'
			elif [[ "$3" == "503" ]]; then
				printf '{"title":"t","body":"b","state":"OPEN","labels":[{"name":"status:available"}]}\n'
			fi
			return 0
		}
		rc1=0; _enrichment_fetch_actionable_issue_data 501 "o/r" >/dev/null || rc1=$?
		rc2=0; _enrichment_fetch_actionable_issue_data 502 "o/r" >/dev/null || rc2=$?
		rc3=0; data3=$(_enrichment_fetch_actionable_issue_data 503 "o/r") || rc3=$?
		label3=$(printf '%s' "$data3" | jq -r '.labels[0] // ""')
		printf '%s|%s|%s|%s|%s\n' "$rc1" "$rc2" "$rc3" "$label3" "$(tr '\n' ';' <"$MARKED")"
	)
	assert_eq "Fix 3a: enrichment defers in-progress, retires parent-task, accepts available" \
		"1|1|0|status:available|502 o/r;" "$out"

	local fence_out=""
	fence_out=$(
		set -euo pipefail
		# shellcheck source=../headless-runtime-worker-prepare.sh
		source "${SCRIPTS_DIR}/headless-runtime-worker-prepare.sh"
		print_error() { :; }
		print_warning() { :; }
		print_info() { :; }
		export WORKER_ISSUE_NUMBER=42502
		export DISPATCH_REPO_SLUG="o/r"
		unset WORKER_GITHUB_LOGIN AIDEVOPS_WORKER_GITHUB_LOGIN
		export AIDEVOPS_WORKER_ENRICHMENT_TARGET=1
		gh() {
			printf '%s\n' "$MOCK_ISSUE_JSON"
			return 0
		}

		MOCK_ISSUE_JSON='{"state":"OPEN","labels":[{"name":"status:available"}]}'
		session_key="enrichment-42502-20261210-12345-1"
		rc_ok=0; _hrw_verify_dispatch_ownership || rc_ok=$?

		MOCK_ISSUE_JSON='{"state":"OPEN","labels":[{"name":"status:in-progress"}]}'
		rc_busy=0; _hrw_verify_dispatch_ownership || rc_busy=$?
		outcome_busy="$_HRW_OWNERSHIP_FENCE_OUTCOME"

		MOCK_ISSUE_JSON='{"state":"OPEN","labels":[{"name":"status:available"}]}'
		session_key="issue-42502"
		rc_spoof=0; _hrw_verify_dispatch_ownership || rc_spoof=$?

		printf '%s|%s|%s|%s\n' "$rc_ok" "$rc_busy" "$outcome_busy" "$rc_spoof"
	)
	assert_eq "Fix 3b: enrichment target fence passes open available, rejects in-progress and non-enrichment session" \
		"0|1|lost|1" "$fence_out"
	return 0
}

test_fix4_active_consolidated_spec_hygiene() {
	local out=""
	out=$(
		set -euo pipefail
		export HOME="${WORK}/fix4-home"
		mkdir -p "$HOME"
		LOGFILE="${WORK}/fix4.log"
		: >"$LOGFILE"
		# shellcheck source=../pulse-issue-reconcile-actions.sh
		source "${SCRIPTS_DIR}/pulse-issue-reconcile-actions.sh"
		_action_reconcile_stranded_consolidated "o/r" 42455 "consolidated,status:in-review,origin:worker" \
			"_Supersedes #42445 — this issue is the consolidated spec._" "OWNER" || true
		anomalies_after_spec=$(grep -c 'CONSOLIDATED_HYGIENE_ANOMALY #42455' "$LOGFILE" || true)

		_action_reconcile_stranded_consolidated "o/r" 42456 "consolidated,status:in-review,origin:worker" \
			"Plain consolidated original without supersedes marker" "OWNER" || true
		anomalies_after_orig=$(grep -c 'CONSOLIDATED_HYGIENE_ANOMALY #42456' "$LOGFILE" || true)

		printf '%s|%s\n' "$anomalies_after_spec" "$anomalies_after_orig"
	)
	assert_eq "Fix 4b: active canonical consolidated spec emits no anomaly while unmarked consolidated original still alerts" \
		"0|1" "$out"
	return 0
}

_find_bash4_binary() {
	local candidate="" major=""
	for candidate in /opt/homebrew/bin/bash /usr/local/bin/bash bash; do
		if command -v "$candidate" >/dev/null 2>&1; then
			# shellcheck disable=SC2016 # Intentionally evaluated by the candidate bash subprocess.
			major=$("$candidate" -c 'printf "%s" "${BASH_VERSINFO[0]}"' 2>/dev/null || printf '0')
			if [[ "$major" =~ ^[0-9]+$ && "$major" -ge 4 ]]; then
				printf '%s\n' "$candidate"
				return 0
			fi
		fi
	done
	return 1
}

_prepare_phase_nudge_harness() {
	local dst="$1"
	local snippet="${WORK}/phase-nudge-snippet.sh"
	python3 - "${REPO_ROOT}/.github/workflows/issue-sync-reusable.yml" "$snippet" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
lines = open(src, encoding="utf-8").read().splitlines()
start = next(i for i, l in enumerate(lines) if "PARENT_BODY=$(gh api" in l)
end = next(i for i in range(start, len(lines)) if "# Post the checkbox-form nudge" in lines[i])
body = [l[12:] if l.startswith("            ") else l for l in lines[start:end]]
with open(dst, "w", encoding="utf-8") as fh:
    fh.write("\n".join(body) + "\n")
    fh.write('printf "%s||%s\\n" "$DONE_PROGRESS" "$NEXT_STEP"\n')
PY
	cat >"$dst" <<EOF
#!/usr/bin/env bash
set -euo pipefail
REPO="o/r"
PARENT_NUM=999
PR_NUMBER=500
PR_TITLE="test pr"
gh() {
	if [[ "\$1" == "api" ]]; then
		case "\$2" in
		repos/o/r/issues/999) cat "\$BODY_FILE" ;;
		repos/o/r/issues/999/comments) printf '0\n' ;;
		repos/o/r/issues/41957|repos/o/r/issues/41958|repos/o/r/issues/41980|repos/o/r/issues/42173|repos/o/r/issues/42174|repos/o/r/issues/42175) printf 'true\n' ;;
		*) printf 'false\n' ;;
		esac
		return 0
	fi
	return 0
}
for _once in 1; do
$(cat "$snippet")
done
EOF
	chmod +x "$dst"
	return 0
}

test_fix5_phase_nudge_workflow() {
	local bash4=""
	bash4=$(_find_bash4_binary) || {
		printf 'PASS Fix 5: skipped workflow bash-5 harness (bash 4+ unavailable)\n'
		PASS=$((PASS + 1))
		return 0
	}
	local run_case="${WORK}/run-phase-case.sh"
	_prepare_phase_nudge_harness "$run_case"

	# Case 1: #41956-shaped parent (phase checkboxes + ## Children bullets, 3 closed + 1 open #41982)
	cat >"${WORK}/body-41956.md" <<'EOF'
## Decomposition
- [ ] Phase 1 (filed, auto-dispatch): one
- [ ] Phase 2 (filed, auto-dispatch): two
- [ ] Phase 3 (needs maintainer decision): three
- [ ] Phase 4 (needs maintainer decision): four

## Children
- #41957 — one
- #41958 — two
- #41980 — three
- #41982 — four
EOF
	local r1=""
	r1=$(BODY_FILE="${WORK}/body-41956.md" "$bash4" "$run_case")
	assert_contains "Fix 5a: #41956-shaped parent reports 3/4 declared children closed" "3/4 declared children closed" "$r1"
	assert_contains "Fix 5a: #41956-shaped parent waits on open child #41982 instead of asking to file" \
		"wait for open child issue(s) (#41982) to close before reconciling parent acceptance criteria." "$r1"

	# Case 2: #41982-shaped parent (## Children Markdown table + acceptance checkboxes)
	cat >"${WORK}/body-41982.md" <<'EOF'
## Children
| # | Scope | Gate |
|---|---|---|
| 4a | #42173 — restore proof | none |
| 4b | #42174 — junk admissions | none |
| 4c | #42502 — git-ref preservation | 4a |
| 4d | #42504 — trash rename | 4c |
| 4e | #42505 — delete legacy | 4d |
| 4f | #42175 — attribution | none |

## Acceptance Criteria
- [ ] Criterion one
- [ ] Criterion two
EOF
	local r2=""
	r2=$(BODY_FILE="${WORK}/body-41982.md" "$bash4" "$run_case")
	assert_contains "Fix 5b: #41982-shaped table parent reports 3/6 declared children closed" "3/6 declared children closed" "$r2"
	assert_contains "Fix 5b: #41982-shaped table parent lists open children instead of asking to file" \
		"wait for open child issue(s) (#42502, #42504, #42505) to close before reconciling parent acceptance criteria." "$r2"

	# Case 3: all declared children closed, only acceptance criteria unchecked
	cat >"${WORK}/body-ready.md" <<'EOF'
## Children
- #41957 — one
- #41958 — two

## Acceptance Criteria
- [ ] Verify final metrics
EOF
	local r3=""
	r3=$(BODY_FILE="${WORK}/body-ready.md" "$bash4" "$run_case")
	assert_contains "Fix 5c: parent with all declared children closed asks to reconcile acceptance criteria" \
		"reconcile the parent acceptance criteria." "$r3"

	# Case 4: genuinely unfiled phases without ## Children still ask to file next phase
	cat >"${WORK}/body-unfiled.md" <<'EOF'
## Phases
- [ ] Phase 1: not filed yet
- [ ] Phase 2: not filed yet
EOF
	local r4=""
	r4=$(BODY_FILE="${WORK}/body-unfiled.md" "$bash4" "$run_case")
	assert_contains "Fix 5d: parent with unfiled phases still asks to file next phase child issue" \
		"file the next phase child issue" "$r4"
	return 0
}

test_fix6_pass2c_skips_open_pr_and_api_error() {
	local out=""
	out=$(
		set -euo pipefail
		LOGFILE="${WORK}/fix6.log"
		: >"$LOGFILE"
		# shellcheck source=../pulse-issue-reconcile-stale.sh
		source "${SCRIPTS_DIR}/pulse-issue-reconcile-stale.sh"
		REPOS_FILE="${WORK}/repos-fix6.json"
		printf '{"initialized_repos":[{"slug":"o/r","local_only":false}]}\n' >"$REPOS_FILE"
		DEDUP_CALLS="${WORK}/fix6.dedup"
		GH_CALLS="${WORK}/fix6.gh"
		: >"$DEDUP_CALLS"
		: >"$GH_CALLS"
		cat >"${WORK}/fake-dedup-fix6.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DEDUP_CALLS"
exit 0
EOF
		chmod +x "${WORK}/fake-dedup-fix6.sh"
		export DEDUP_CALLS GH_CALLS
		repo_allows_pulse_write_actions() { return 0; }
		_normalize_repo_listing() {
			printf '[{"number":201,"assignees":[{"login":"runner-a"}],"labels":[{"name":"status:available"},{"name":"auto-dispatch"}],"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"},{"number":202,"assignees":[{"login":"runner-b"}],"labels":[{"name":"status:available"},{"name":"auto-dispatch"}],"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"},{"number":203,"assignees":[{"login":"runner-c"}],"labels":[{"name":"status:available"},{"name":"auto-dispatch"}],"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]\n'
			return 0
		}
		gh_pr_list() {
			local search_num=""
			while [[ $# -gt 0 ]]; do
				if [[ "$1" == "--search" ]]; then
					search_num="${2:-}"
					shift 2
					continue
				fi
				shift
			done
			if [[ "$search_num" == "201" ]]; then
				printf '1\n'
				return 0
			elif [[ "$search_num" == "202" ]]; then
				return 1
			fi
			printf '0\n'
			return 0
		}
		_pir_prior_lifecycle_assignees() {
			if [[ "$2" == "201" ]]; then
				printf 'runner-a\n'
			elif [[ "$2" == "202" ]]; then
				printf 'runner-b\n'
			elif [[ "$2" == "203" ]]; then
				printf 'runner-c\n'
			fi
			return 0
		}
		gh() {
			printf '%s\n' "$*" >>"$GH_CALLS"
			return 0
		}
		_normalize_unassign_available_stale "runner-a" "$REPOS_FILE" "1796900000" "${WORK}/fake-dedup-fix6.sh"
		printf '%s|%s\n' "$(tr '\n' ';' <"$GH_CALLS")" "$(tr '\n' ';' <"$DEDUP_CALLS")"
	)
	assert_eq "Fix 6 (GH#42606): Pass 2c skips open-PR and API-failure issues, releases verified 0-PR stale issue" \
		"issue edit 203 --repo o/r --remove-assignee runner-c;|" "$out"
	return 0
}

test_fix1_partial_assignment_rollback
test_fix1_statusless_zombie_reconcile
test_fix2_pinned_profile_and_cli_usage
test_fix3_enrichment_guard_and_ownership
test_fix4_active_consolidated_spec_hygiene
test_fix5_phase_nudge_workflow
test_fix6_pass2c_skips_open_pr_and_api_error

printf '\nSystemic pulse/worker fixes tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
