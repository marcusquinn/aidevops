#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Headless Runtime Library -- Stable Utility Functions (t2013)
# =============================================================================
# Shared functions extracted from headless-runtime-helper.sh that provide
# stable utility capabilities: state DB, provider auth, backoff, output
# parsing, metrics, sandbox passthrough, worker contract, watchdog, database
# lifecycle, dispatch ledger, failure reporting, canary, model choice, and cmd
# builders.
#
# Large function groups are split into sub-libraries (GH#19699):
#   - headless-runtime-provider.sh  (auth + backoff)
#   - headless-runtime-contract.sh  (worker continuation rules)
#   - headless-runtime-database.sh  (database lifecycle)
#   - headless-runtime-failure.sh   (dispatch claim + fast-fail)
#   - headless-runtime-canary.sh    (isolated health probes + cache)
#   - headless-runtime-model.sh     (model choice + cmd builders)
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-lib.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, print_warning, timeout_sec)
#   - worker-lifecycle-common.sh (escalate_issue_tier, resolve_model_tier)
#   - Constants from headless-runtime-helper.sh (STATE_DIR, STATE_DB, etc.)
#   - bash 3.2+, sqlite3, python3, jq
#
# Mirrors the issue-sync-helper.sh + issue-sync-lib.sh split precedent.
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_HEADLESS_RUNTIME_LIB_LOADED:-}" ]] && return 0
readonly _HEADLESS_RUNTIME_LIB_LOADED=1

# Resolve SCRIPT_DIR if not set by caller, so sub-library sourcing works when
# the lib is sourced directly (e.g. from a test harness). Matches the
# issue-sync-lib.sh precedent; a no-op when the caller has already set it.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# --- Section 1: State DB ---

init_state_db() {
	mkdir -p "$STATE_DIR" 2>/dev/null || true
	sqlite3 "$STATE_DB" <<'SQL' >/dev/null 2>&1
PRAGMA journal_mode=WAL;
PRAGMA busy_timeout=5000;

CREATE TABLE IF NOT EXISTS provider_backoff (
    provider       TEXT PRIMARY KEY,
    reason         TEXT NOT NULL,
    retry_after    TEXT DEFAULT '',
    auth_signature TEXT DEFAULT '',
    details        TEXT DEFAULT '',
    updated_at     TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
);

CREATE TABLE IF NOT EXISTS provider_sessions (
    provider     TEXT NOT NULL,
    session_key  TEXT NOT NULL,
    session_id   TEXT NOT NULL,
    model        TEXT NOT NULL,
    updated_at   TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    head_sha     TEXT NOT NULL DEFAULT '',
    head_branch  TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (provider, session_key)
);

-- Every OpenCode session a headless worker merged into the shared DB,
-- including subagent children (GH#35492). opencode-db-archive.sh reads this
-- to apply the shorter worker retention; provider_sessions keeps only the
-- latest resumable ID per key, so it cannot classify historical sessions.
CREATE TABLE IF NOT EXISTS worker_sessions (
    session_id   TEXT PRIMARY KEY,
    recorded_at  TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
);

CREATE TABLE IF NOT EXISTS provider_rotation (
    role         TEXT PRIMARY KEY,
    last_provider TEXT NOT NULL,
    updated_at   TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
);

CREATE TABLE IF NOT EXISTS provider_startup_failures (
    provider   TEXT NOT NULL,
    model      TEXT NOT NULL,
    count      INTEGER NOT NULL DEFAULT 0,
    first_seen TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    PRIMARY KEY (provider, model)
);

CREATE TABLE IF NOT EXISTS private_workload_locks (
    lock_key        TEXT PRIMARY KEY,
    owner_pid       INTEGER NOT NULL,
    owner_argv_hash TEXT NOT NULL DEFAULT '',
    updated_at      TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
);
SQL
	_migrate_provider_sessions_head_columns "$STATE_DB"
	return 0
}

# GH#38982: older state DBs predate the attempt-head columns that let a
# continuation refuse to resume a session whose delivered head already merged.
# Probe first so steady-state startup takes no write lock; a concurrent
# migration losing the race to a duplicate-column error is harmless.
# Args: [db_path] (defaults to STATE_DB)
_migrate_provider_sessions_head_columns() {
	local db_path="${1:-$STATE_DB}"
	local column=""
	for column in head_sha head_branch; do
		if ! sqlite3_with_timeout "$db_path" "SELECT ${column} FROM provider_sessions LIMIT 0;" >/dev/null 2>&1; then
			sqlite3_with_timeout "$db_path" \
				"ALTER TABLE provider_sessions ADD COLUMN ${column} TEXT NOT NULL DEFAULT '';" >/dev/null 2>&1 || true
		fi
	done
	return 0
}

db_query() {
	local query="$1"
	sqlite3_with_timeout "$STATE_DB" "$query" 2>/dev/null
	return $?
}

sqlite3_with_timeout() {
	sqlite3 -cmd ".timeout 5000" "$@"
	return $?
}

sql_escape() {
	local value="$1"
	printf '%s' "${value//\'/\'\'}"
	return 0
}

trim_spaces() {
	local value="$1"
	value="${value#"${value%%[![:space:]]*}"}"
	value="${value%"${value##*[![:space:]]}"}"
	printf '%s' "$value"
	return 0
}

# --- Sub-library sourcing (GH#19699) ---
# Provider auth + backoff (Sections 2-3)
# shellcheck source=./headless-runtime-provider.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-provider.sh"

# --- Section 4: Output Parsing ---

_HR_OPENCODE_RUNTIME_SOURCE="opencode_runtime"

_classify_trusted_provider_failure() {
	local file_path="$1"
	local classifier="${SCRIPT_DIR}/headless-runtime-provider-classifier.py"
	if [[ -f "$classifier" ]] && python3 "$classifier" "$file_path"; then
		return 0
	fi
	return 1
}

# Only top-level OpenCode error events establish a statement interruption.
# Tool output/docs can quote the same text; a generic server wrapper alone is
# inconclusive. Keep provider attribution in the canonical provider classifier.
_output_has_opencode_statement_failure() {
	local file_path="$1"
	python3 - "$file_path" <<'PY'
import json
import sys

statement_failure = False
try:
    with open(sys.argv[1], errors="replace") as stream:
        for line in stream:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            if event.get('type') != "error":
                statement_failure = False
                continue
            error = event.get("error")
            if not isinstance(error, dict):
                statement_failure = False
                continue
            data = error.get("data")
            message = data.get("message") if isinstance(data, dict) else None
            if error.get("name") == "UnknownError" and message == "Failed to execute statement":
                statement_failure = True
            elif not (error.get("name") == "UnknownError" and message ==
                      "Unexpected server error. Check server logs for details."):
                statement_failure = False
except OSError:
    sys.exit(1)
sys.exit(0 if statement_failure else 1)
PY
	return $?
}

_read_failure_output_lowercase() {
	local file_path="$1"
	if python3 - "$file_path" <<'PY'; then
from pathlib import Path
import sys
print(Path(sys.argv[1]).read_text(errors="ignore").lower())
PY
		return 0
	fi
	return 1
}

# GH#43258: runtime-owned failure text only. Structured JSON transcripts embed
# worker tool output (curl/sed stderr, file reads) that can quote "no such file
# or directory" or "command not found"; those must not look like a missing
# runtime binary. Keep non-JSON lines (runtime/launcher stderr) and the message
# fields of top-level `type:error` events; drop every other JSON event.
_read_runtime_failure_signal_lowercase() {
	local file_path="$1"
	if python3 - "$file_path" <<'PY'; then
import json
import sys


def messages(value, depth=0):
    if depth > 4:
        return
    if isinstance(value, dict):
        for key, item in value.items():
            if key in ('message', 'name') and isinstance(item, str):
                yield item
            elif isinstance(item, (dict, list)):
                yield from messages(item, depth + 1)
    elif isinstance(value, list):
        for item in value[:20]:
            yield from messages(item, depth + 1)


out = []
try:
    with open(sys.argv[1], errors="ignore") as stream:
        for line in stream:
            stripped = line.strip()
            if not stripped:
                continue
            try:
                event = json.loads(stripped)
            except ValueError:
                out.append(stripped)
                continue
            if isinstance(event, dict) and event.get('type') == 'error':
                out.extend(messages(event))
except OSError:
    sys.exit(1)
print("\n".join(out).lower())
PY
		return 0
	fi
	return 1
}

_emit_local_runtime_failure() {
	local runtime_type="$1"
	local classification_source="$2"
	local classification_pattern="$3"
	_failure_runtime_error_type="$runtime_type"
	_failure_classification_source="$classification_source"
	_failure_classification_pattern="$classification_pattern"
	printf '%s' "local_error"
	return 0
}

# GH#43258: a headless run cannot answer a permission/input prompt, so OpenCode
# cancels it ("cancelled a request for input this run cannot answer: web
# search"). Emit the requested tool as a sanitized pattern suffix.
# Args: $1=lowercased runtime signal text
_classify_input_request_cancelled() {
	local signal="$1"
	local marker="cancelled a request for input this run cannot answer"
	[[ "$signal" == *"$marker"* ]] || return 1
	local tool="" tail="${signal#*"$marker"}"
	tail="${tail%%$'\n'*}"
	tail="${tail#:}"
	tool=$(printf '%s' "$tail" | tr -c 'a-z0-9' '_' | tr -s '_')
	tool="${tool#_}"
	tool="${tool%_}"
	tool="${tool:0:40}"
	local pattern="input_request_cancelled"
	[[ -z "$tool" ]] || pattern="${pattern}:${tool}"
	_emit_local_runtime_failure "runtime_input_request_cancelled" "$_HR_OPENCODE_RUNTIME_SOURCE" "$pattern"
	return 0
}

# Args: $1=lowercased whole output, $2=optional lowercased runtime signal text
# (_read_runtime_failure_signal_lowercase). When $2 is supplied, the input
# cancellation and missing-command checks use only that runtime-owned text.
_classify_local_runtime_failure() {
	local lowered="$1"
	local signal="${2-$1}"
	if [[ "$lowered" == *"sqliteerror: disk i/o error"* ]] || [[ "$lowered" == *"sqlite_error"* && "$lowered" == *"disk i/o"* ]]; then
		_emit_local_runtime_failure "opencode_sqlite_io" "$_HR_OPENCODE_RUNTIME_SOURCE" "sqlite_disk_io"
		return 0
	fi
	if [[ "$lowered" == *"failed to list snapshot files"* ]] || { [[ "$lowered" == *"fatal: not a git repository"* ]] && [[ "$lowered" == *"snapshot"* ]]; }; then
		_emit_local_runtime_failure "opencode_snapshot_git" "$_HR_OPENCODE_RUNTIME_SOURCE" "snapshot_git_failure"
		return 0
	fi
	if _classify_input_request_cancelled "$signal"; then
		return 0
	fi
	if [[ "$signal" == *"spawn"* && "$signal" == *"enoent"* ]] || [[ "$signal" == *"command not found"* ]] || [[ "$signal" == *"no such file or directory"* && "$signal" == *"opencode"* ]]; then
		_emit_local_runtime_failure "runtime_command_missing" "local_runtime" "command_missing|spawn_enoent"
		return 0
	fi
	if [[ "$lowered" == *"permission denied"* ]] || [[ "$lowered" == *"eacces"* ]]; then
		_emit_local_runtime_failure "runtime_permission_denied" "local_runtime" "permission_denied|eacces"
		return 0
	fi
	if [[ "$lowered" == *"no space left on device"* ]] || [[ "$lowered" == *"enospc"* ]]; then
		_emit_local_runtime_failure "runtime_storage_full" "local_runtime" "no_space_left|enospc"
		return 0
	fi
	return 1
}

# GH#41346: the worker-lifecycle launcher exits 75 (EX_TEMPFAIL) with
# `admission-denied ... category=contention` when the registry writer stayed busy
# past its bounded wait. The child never started, so this is a transient launch
# deferral, not a worker failure. Other denial reasons (for example
# incomplete-or-excluded-context) carry no contention category and stay hard
# local failures. The exit code comes from $2 when given, otherwise from the
# runtime's own diagnostics line; the denial must be a line of its own, so tool
# output that merely quotes the text (JSON-embedded) never matches.
# Args: $1=lowercased output, $2=exit code (optional)
_classify_lifecycle_admission_contention() {
	local lowered="$1"
	local exit_code="${2:-}"
	if [[ -n "$exit_code" ]]; then
		[[ "$exit_code" == "75" ]] || return 1
	else
		grep -Eq '^\[worker_exit_diagnostics\] exit_code=75( |$)' <<<"$lowered" || return 1
	fi
	grep -Eq '^[[:space:]]*\[worker-lifecycle\] admission-denied reason=[a-z0-9_.-]+( code=[a-z0-9-]+)? category=contention[[:space:]]*$' <<<"$lowered" || return 1
	_failure_reason="admission_contention"
	_failure_classification_source="worker_lifecycle_admission"
	_failure_classification_pattern="admission_denied_contention"
	printf '%s' "admission_contention"
	return 0
}

classify_failure_reason() {
	local file_path="$1"
	local exit_code="${2:-}"
	# Same-shell callers retain this reason alongside the structured fields.
	# Keep stdout unchanged for legacy reason-only command substitutions.
	_failure_reason="local_error"
	_failure_provider_error_type=""
	_failure_provider_status=""
	_failure_runtime_error_type=""
	_failure_classification_source="output_pattern"
	_failure_classification_pattern=""
	local classification=""
	local classified_reason="" classified_provider_type="" classified_status="" classified_source="" classified_pattern=""
	classification=$(_classify_trusted_provider_failure "$file_path")
	if [[ -n "$classification" ]]; then
		IFS=$'\t' read -r classified_reason classified_provider_type classified_status classified_source classified_pattern <<<"$classification"
		if [[ "$classified_reason" == "local_error" ]]; then
			# GH#40693: trusted local failures (provider_credential_missing) carry a
			# runtime type, not a provider error.
			_failure_runtime_error_type="$classified_provider_type"
			classified_provider_type=""
			classified_status=""
		fi
		_failure_provider_error_type="$classified_provider_type"
		_failure_provider_status="$classified_status"
		_failure_classification_source="$classified_source"
		_failure_classification_pattern="$classified_pattern"
		_failure_reason="$classified_reason"
		printf '%s' "$classified_reason"
		return 0
	fi
	local lowered
	lowered=$(_read_failure_output_lowercase "$file_path")
	if _classify_lifecycle_admission_contention "$lowered" "$exit_code"; then
		return 0
	fi
	if declare -F _classify_prelaunch_guard_failure >/dev/null 2>&1 &&
		_classify_prelaunch_guard_failure "$lowered" "$exit_code"; then
		return 0
	fi
	if declare -F _classify_runtime_cli_flag_failure >/dev/null 2>&1 && _classify_runtime_cli_flag_failure "$lowered" "$exit_code"; then
		return 0
	fi
	local runtime_signal=""
	runtime_signal=$(_read_runtime_failure_signal_lowercase "$file_path") || runtime_signal="$lowered"
	if _classify_local_runtime_failure "$lowered" "$runtime_signal"; then
		return 0
	fi
	if _output_has_opencode_statement_failure "$file_path"; then
		_emit_local_runtime_failure "opencode_statement_failure" "$_HR_OPENCODE_RUNTIME_SOURCE" "structured_statement_failure"
		return 0
	fi
	# Provider/rate-limit/auth/server classification intentionally uses only
	# trusted chunks above. Generic tool output, file reads, docs, and skill
	# content can mention provider failures and must not trigger backoff.
	# Default: local_error -- do NOT record provider backoff for this
	_failure_classification_source="default_local"
	_failure_classification_pattern="default_local"
	printf '%s' "local_error"
	return 0
}

service_interruption_continue_candidate() {
	local failure_reason="$1"
	local exit_code="$2"
	local activity_detected="$3"
	local session_id="$4"
	: "${5:-}"
	local output_file="${6:-}"

	# GH#43943: structured provider.auth / 401 rejections (e.g. invalid x-api-key)
	# and startup auth failures without substantive model output (step_start alone
	# is not mid-session work) must fail fast to auth_error / pool recovery /
	# provider rotation rather than looping in service_interruption_continue.
	if [[ "$failure_reason" == "auth_error" ]]; then
		case "${_failure_classification_pattern:-}" in
		"structured_provider_event|auth" | "structured_api_error|401" | "structured_agy_error|auth" | "trusted_auth_error|401|invalid_api_key")
			return 1
			;;
		esac
		if [[ -n "$output_file" && -f "$output_file" ]] &&
			[[ "$(output_has_activity "$output_file" "substantive")" != "1" ]]; then
			return 1
		fi
	fi

	# GH#41341: reuse the bounded same-session interruption path, not provider
	# backoff or an unbounded retry of every local DB/configuration failure.
	if [[ "$failure_reason" == "provider_error" || "$failure_reason" == "auth_error" ]] ||
		[[ "$failure_reason" == "local_error" && "${_failure_runtime_error_type:-}" == "opencode_statement_failure" ]]; then
		if [[ "$activity_detected" == "1" || -n "$session_id" ]]; then
			return 0
		fi
	fi

	if [[ "$activity_detected" == "1" ]]; then
		case "$exit_code" in
		137)
			return 0
			;;
		esac
	fi

	return 1
}

runtime_signal_terminated_candidate() {
	local output_file="$1"
	local exit_code="$2"
	local activity_detected="$3"

	if [[ "$activity_detected" != "1" ]]; then
		return 1
	fi
	if [[ "${exit_code:-}" == "143" ]]; then
		return 0
	fi
	if [[ ! -f "$output_file" ]]; then
		return 1
	fi
	python3 - "$output_file" <<'PY'
import sys
from pathlib import Path

try:
    lines = [line.strip() for line in Path(sys.argv[1]).read_text(errors="ignore").splitlines() if line.strip()]
except OSError:
    sys.exit(1)
if not lines:
    sys.exit(1)
tail = "\n".join(lines[-5:]).lower()
if lines[-1].lower() == "terminated" or "sigterm" in tail or "received sigterm" in tail:
    sys.exit(0)
sys.exit(1)
PY
	return $?
}

extract_session_id_from_output() {
	local file_path="$1"
	python3 - "$file_path" <<'PY'
import json
import sys
from pathlib import Path

session_id = ""
for line in Path(sys.argv[1]).read_text(errors="ignore").splitlines():
    line = line.strip()
    if not line or not line.startswith("{"):
        continue
    try:
        obj = json.loads(line)
    except Exception:
        continue
    if obj.get("sessionID"):
        session_id = obj["sessionID"]
        continue
    part = obj.get("part") or {}
    if part.get("sessionID"):
        session_id = part["sessionID"]
        continue
    # Antigravity (agy) --output-format json / stream-json emits conversation_id
    conv_key = "conversation" "_id"
    step_key = "step" "_update"
    conv_id = (
        obj.get(conv_key)
        or (obj.get("result") or {}).get(conv_key)
        or (obj.get(step_key) or {}).get(conv_key)
    )
    if isinstance(conv_id, str) and conv_id:
        session_id = conv_id
print(session_id)
PY
	return 0
}

output_has_activity() {
	local file_path="$1"
	local mode="${2:-all}"
	python3 - "$file_path" "$mode" <<'PY'
import json
import sys
from pathlib import Path

substantive_only = sys.argv[2] == "substantive"
substantive_types = {"text", "tool", "tool-invocation", "tool-result", "reasoning"}
target_types = substantive_types if substantive_only else (substantive_types | {"step_start", "step_finish"})
activity = False
for line in Path(sys.argv[1]).read_text(errors="ignore").splitlines():
    line = line.strip()
    if not line or not line.startswith("{"):
        continue
    try:
        obj = json.loads(line)
    except Exception:
        continue
    event_type = obj.get("type", "")
    if event_type in target_types:
        activity = True
        break
    if substantive_only:
        continue
    # Antigravity (agy) --output-format stream-json / json activity signals
    agy_event = obj.get("event", "")
    step_key = "step" "_update"
    if agy_event == step_key:
        step = obj.get(step_key) or {}
        if isinstance(step, dict) and step.get("step_type") not in ("", "user_input", "system_message"):
            activity = True
            break
    if agy_event == "result":
        res = obj.get("result") or {}
        if isinstance(res, dict) and (res.get("status") == "SUCCESS" or (res.get("num_turns") or 0) > 0 or res.get("response")):
            activity = True
            break
    if obj.get("status") == "SUCCESS" and (obj.get("conversation" "_id") or obj.get("response") or (obj.get("num_turns") or 0) > 0):
        activity = True
        break

print("1" if activity else "0")
PY
	return 0
}

#######################################
# _log_empty_result_gaps: scan worker output for empty tool results that
# preceded the model stopping. Each is a gap (wrong path, missing prefix)
# that can be closed with better hints or fallback patterns.
# Logs to ~/.aidevops/logs/worker-empty-results.log for pattern analysis.
# Args: $1=output_file $2=model $3=session_key
#######################################
_log_empty_result_gaps() {
	local output_file="$1"
	local model="$2"
	local session_key="$3"

	[[ -f "$output_file" ]] || return 0

	local diag_log="${HOME}/.aidevops/logs/worker-empty-results.log"
	mkdir -p "$(dirname "$diag_log")" 2>/dev/null || true

	local _py_script
	# t2997: drop .py — XXXXXX must be at end for BSD mktemp; python doesn't
	# need .py to execute via `python "$path"`.
	_py_script=$(mktemp "${TMPDIR:-/tmp}/aidevops-empty-gaps-XXXXXX") || return 0
	cat >"$_py_script" <<'EMPTYPY'
import json, sys, os, datetime
from pathlib import Path
of = os.environ.get("ER_OUTPUT_FILE", "")
md = os.environ.get("ER_MODEL", "")
sk = os.environ.get("ER_SESSION_KEY", "")
dl = os.environ.get("ER_DIAG_LOG", "")
if not of or not dl:
    sys.exit(0)
lines = Path(of).read_text(errors="ignore").splitlines()
gaps, tc = [], 0
for ln in lines:
    ln = ln.strip()
    if not ln.startswith("{"):
        continue
    try:
        o = json.loads(ln)
    except Exception:
        continue
    if o.get("type") == "tool_use":
        tc += 1
        st = o.get("part", {}).get("state", {})
        ip = st.get("input", {})
        out = (st.get("output", "") or "").strip()
        empty = (out == "" or out == "0" or out == "\n"
                 or ("grep" == o["part"].get("tool", "") and "Found 0 matches" in out))
        if empty:
            det = ((ip.get("command", "") or "")[:120]
                   or (ip.get("pattern", "") or "")[:80]
                   or (ip.get("filePath", "") or "")[:120]
                   or (ip.get("description", "") or "")[:80])
            gaps.append({"t": o["part"].get("tool", ""), "d": det, "i": tc})
if not gaps:
    sys.exit(0)
ts = datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")
with open(dl, "a") as f:
    f.write("\n[%s] model=%s session=%s tools=%d empty=%d\n" % (ts, md, sk, tc, len(gaps)))
    for g in gaps:
        f.write("  #%d/%d %s -> EMPTY: %s\n" % (g["i"], tc, g["t"], g["d"]))
print("[empty-result-gaps] %d empty in %d tool calls:" % (len(gaps), tc))
for g in gaps:
    print("  [%d/%d] %s -> EMPTY: %s" % (g["i"], tc, g["t"], g["d"][:100]))
EMPTYPY
	ER_OUTPUT_FILE="$output_file" ER_MODEL="$model" ER_SESSION_KEY="$session_key" ER_DIAG_LOG="$diag_log" \
		python3 "$_py_script" 2>/dev/null || true
	rm -f "$_py_script" 2>/dev/null || true
	return 0
}

# --- Section 5: Metrics ---

append_runtime_metric() {
	local role="$1"
	local session_key="$2"
	local model="$3"
	local provider="$4"
	local result="$5"
	local exit_code="$6"
	local failure_reason="$7"
	local activity="$8"
	local duration_ms="$9"
	local issue_number="${10:-}"
	local repo_slug="${11:-}"
	local work_dir="${12:-}"
	local output_file="${13:-}"
	local session_id="${14:-}"
	local provider_error_type="${15:-}"
	local provider_status="${16:-}"
	local runtime_error_type="${17:-}"
	local classification_source="${18:-}"
	local classification_pattern="${19:-}"
	local launch_failure_cause="${20:-}"
	local kill_reason="${21:-}"
	local next_action="${22:-}"
	mkdir -p "$METRICS_DIR" 2>/dev/null || true
	ROLE="$role" SESSION_KEY="$session_key" MODEL="$model" PROVIDER="$provider" \
		RESULT="$result" EXIT_CODE="$exit_code" FAILURE_REASON="$failure_reason" \
		ACTIVITY="$activity" DURATION_MS="$duration_ms" ISSUE_NUMBER="$issue_number" \
		REPO_SLUG="$repo_slug" WORK_DIR="$work_dir" OUTPUT_FILE="$output_file" \
		SESSION_ID="$session_id" PROVIDER_ERROR_TYPE="$provider_error_type" \
		PROVIDER_STATUS="$provider_status" RUNTIME_ERROR_TYPE="$runtime_error_type" \
		CLASSIFICATION_SOURCE="$classification_source" CLASSIFICATION_PATTERN="$classification_pattern" \
		LAUNCH_FAILURE_CAUSE="$launch_failure_cause" KILL_REASON="$kill_reason" NEXT_ACTION="$next_action" \
		WORKER_ID="${AIDEVOPS_WORKER_ID:-}" PARENT_WORKER_ID="${AIDEVOPS_PARENT_WORKER_ID:-}" \
		ROOT_WORKER_ID="${AIDEVOPS_ROOT_WORKER_ID:-}" CORRELATION_ID="${AIDEVOPS_CORRELATION_ID:-}" \
		ATTEMPT_ID="${AIDEVOPS_ATTEMPT_ID:-}" RUN_ID="${AIDEVOPS_RUN_ID:-}" \
		ROUTING_TIER="${AIDEVOPS_DISPATCH_TIER:-}" ROUTING_CANDIDATE_INDEX="${AIDEVOPS_ROUTING_CANDIDATE_INDEX:-}" \
		ROUTING_ATTEMPT="${AIDEVOPS_ROUTING_ATTEMPT:-}" ROUTING_REASON="${AIDEVOPS_ROUTING_REASON:-}" \
		ROUTING_ESCALATED="${AIDEVOPS_ROUTING_ESCALATED:-}" ROUTING_VARIANT="${AIDEVOPS_ROUTING_VARIANT:-}" \
		OBSERVED_MODEL="${_MODEL_REPLAY_OBSERVED_MODEL:-}" OBSERVED_VARIANT="${_MODEL_REPLAY_OBSERVED_VARIANT:-}" \
		OBSERVED_REQUEST_COUNT="${_MODEL_REPLAY_REQUEST_COUNT:-}" OBSERVED_USAGE_COUNT="${_MODEL_REPLAY_USAGE_COUNT:-}" \
		OBSERVED_TOKENS_TOTAL="${_MODEL_REPLAY_TOKENS_TOTAL:-}" OBSERVED_COST_COUNT="${_MODEL_REPLAY_COST_COUNT:-}" \
		OBSERVED_COST_USD="${_MODEL_REPLAY_COST_USD:-}" \
		METRICS_PATH="$METRICS_FILE" python3 - <<'PY' >/dev/null 2>&1 || return 0
import json
import os
import time

record = {
    "ts": int(time.time()),
    "role": os.environ.get("ROLE", ""),
    "session_key": os.environ.get("SESSION_KEY", ""),
    "model": os.environ.get("MODEL", ""),
    "provider": os.environ.get("PROVIDER", ""),
    "result": os.environ.get("RESULT", "unknown"),
    "exit_code": int(os.environ.get("EXIT_CODE", "1") or 1),
    "failure_reason": os.environ.get("FAILURE_REASON", ""),
    "activity": os.environ.get("ACTIVITY", "0") == "1",
    "duration_ms": int(os.environ.get("DURATION_MS", "0") or 0),
}
optional_fields = {
    "issue_number": os.environ.get("ISSUE_NUMBER", ""),
    "repo_slug": os.environ.get("REPO_SLUG", ""),
    "work_dir": os.environ.get("WORK_DIR", ""),
    "output_file": os.environ.get("OUTPUT_FILE", ""),
    "session_id": os.environ.get("SESSION_ID", ""),
    "provider_error_type": os.environ.get("PROVIDER_ERROR_TYPE", ""),
    "provider_status": os.environ.get("PROVIDER_STATUS", ""),
    "runtime_error_type": os.environ.get("RUNTIME_ERROR_TYPE", ""),
    "classification_source": os.environ.get("CLASSIFICATION_SOURCE", ""),
    "classification_pattern": os.environ.get("CLASSIFICATION_PATTERN", ""),
    "launch_failure_cause": os.environ.get("LAUNCH_FAILURE_CAUSE", ""),
    "kill_reason": os.environ.get("KILL_REASON", ""),
    "next_action": os.environ.get("NEXT_ACTION", ""),
    "worker_id": os.environ.get("WORKER_ID", ""),
    "parent_worker_id": os.environ.get("PARENT_WORKER_ID", ""),
    "root_worker_id": os.environ.get("ROOT_WORKER_ID", ""),
    "correlation_id": os.environ.get("CORRELATION_ID", ""),
    "attempt_id": os.environ.get("ATTEMPT_ID", ""),
    "run_id": os.environ.get("RUN_ID", ""),
    "routing_tier": os.environ.get("ROUTING_TIER", ""),
    "routing_candidate_index": os.environ.get("ROUTING_CANDIDATE_INDEX", ""),
    "routing_attempt": os.environ.get("ROUTING_ATTEMPT", ""),
    "routing_reason": os.environ.get("ROUTING_REASON", ""),
    "routing_escalated": os.environ.get("ROUTING_ESCALATED", ""),
    "variant": os.environ.get("ROUTING_VARIANT", ""),
    "observed_model": os.environ.get("OBSERVED_MODEL", ""),
    "observed_variant": os.environ.get("OBSERVED_VARIANT", ""),
    "observed_request_count": os.environ.get("OBSERVED_REQUEST_COUNT", ""),
    "observed_usage_count": os.environ.get("OBSERVED_USAGE_COUNT", ""),
    "observed_tokens_total": os.environ.get("OBSERVED_TOKENS_TOTAL", ""),
    "observed_cost_count": os.environ.get("OBSERVED_COST_COUNT", ""),
    "observed_cost_usd": os.environ.get("OBSERVED_COST_USD", ""),
}
for key, value in optional_fields.items():
    if value != "":
        if key in {"issue_number", "routing_candidate_index", "routing_attempt", "observed_request_count", "observed_usage_count", "observed_tokens_total", "observed_cost_count"}:
            try:
                record[key] = int(value)
            except ValueError:
                record[key] = value
        elif key == "observed_cost_usd":
            try:
                record[key] = float(value)
            except ValueError:
                record[key] = value
        elif key == "routing_escalated":
            record[key] = value == "1"
        else:
            record[key] = value
try:
    load_1min, _load_5min, _load_15min = os.getloadavg()
    cpu_count = os.cpu_count() or 0
    record["load_1min"] = round(load_1min, 2)
    record["cpu_count"] = cpu_count
    record["load_per_cpu"] = round(load_1min / cpu_count, 3) if cpu_count else None
except (AttributeError, OSError):
    record["load_1min"] = None
    record["cpu_count"] = os.cpu_count() or 0
    record["load_per_cpu"] = None
# GH#39185: one O_APPEND write per record under an advisory lock, so
# concurrent producers cannot interleave records (O_APPEND alone is only
# atomic below PIPE_BUF; records can reach 2 KB+).
import fcntl
line = (json.dumps(record, separators=(",", ":")) + "\n").encode("utf-8")
fd = os.open(os.environ["METRICS_PATH"], os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    view = memoryview(line)
    while view:
        view = view[os.write(fd, view):]
finally:
    os.close(fd)
PY
	# A later EXIT trap must not duplicate an already persisted invocation metric.
	_HEADLESS_RUNTIME_LAST_METRIC_KEY="${AIDEVOPS_RUN_ID:-${_WORKER_START_EPOCH_MS:-0}}:${session_key}"
	return 0
}

_execute_metrics_analysis() {
	local role_filter="$1"
	local hours="$2"
	local model_filter="$3"
	local fast_threshold_secs="$4"

	ROLE_FILTER="$role_filter" HOURS="$hours" MODEL_FILTER="$model_filter" FAST_THRESHOLD_SECS="$fast_threshold_secs" METRICS_PATH="$METRICS_FILE" python3 - <<'PY'
import json
import os
import time
from collections import defaultdict

metrics_path = os.environ["METRICS_PATH"]
role_filter = os.environ.get("ROLE_FILTER", "pulse")
hours = int(os.environ.get("HOURS", "24"))
model_filter = os.environ.get("MODEL_FILTER", "")
fast_threshold_secs = int(os.environ.get("FAST_THRESHOLD_SECS", "120"))
cutoff = int(time.time()) - (hours * 3600)

def is_expensive_model(model: str) -> bool:
    normalized = (model or "").lower()
    return any(token in normalized for token in (
        "gpt-5.4",
        "claude-opus",
        "gemini-2.5-pro",
        "cursor/composer-2",
    )) or normalized in {"opus", "pro"}

rows = []
with open(metrics_path) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            row = json.loads(line)
        except Exception:
            continue
        if int(row.get("ts", 0)) < cutoff:
            continue
        if role_filter and row.get("role") != role_filter:
            continue
        model = row.get("model", "")
        if model_filter and model_filter not in model:
            continue
        rows.append(row)

if not rows:
    print("No matching runtime metrics in selected window")
    raise SystemExit(0)

agg = defaultdict(lambda: {"runs": 0, "success": 0, "productive": 0, "retry_recovered": 0, "sum_duration": 0, "fast_productive": 0})
for row in rows:
    model = row.get("model", "unknown")
    item = agg[model]
    item["runs"] += 1
    if row.get("result") == "success":
        item["success"] += 1
    if row.get("result") == "success" and bool(row.get("activity", False)):
        item["productive"] += 1
        if int(row.get("duration_ms", 0) or 0) <= (fast_threshold_secs * 1000):
            item["fast_productive"] += 1
    if int(row.get("exit_code", 1)) == 76:
        item["retry_recovered"] += 1
    item["sum_duration"] += int(row.get("duration_ms", 0) or 0)

print(f"Headless runtime metrics (window={hours}h, role={role_filter}, fast_threshold={fast_threshold_secs}s)")
review_candidates = []
for model in sorted(agg.keys()):
    item = agg[model]
    runs = item["runs"]
    success_pct = (item["success"] / runs) * 100 if runs else 0
    productive_pct = (item["productive"] / runs) * 100 if runs else 0
    avg_sec = (item["sum_duration"] / runs) / 1000 if runs else 0
    print(f"- {model}: runs={runs}, success={item['success']} ({success_pct:.1f}%), productive={item['productive']} ({productive_pct:.1f}%), fast_productive={item['fast_productive']} (<={fast_threshold_secs}s), pool-recovered={item['retry_recovered']}, avg_duration={avg_sec:.1f}s")
    if item["fast_productive"] > 0 and is_expensive_model(model):
        review_candidates.append((model, item["fast_productive"], item["productive"]))

if review_candidates:
    print("Review candidates:")
    for model, fast_count, productive_count in review_candidates:
        print(f"- {model}: {fast_count}/{productive_count} productive successful runs finished within {fast_threshold_secs}s; review tier labels for simplification/doc work and prefer a cheaper default where possible")
PY
	return 0
}

# --- Section 6: Sandbox Passthrough ---

_headless_provider_env_allowed() {
	local provider="$1"
	local name="$2"

	case "$name" in
	OPENAI_*) [[ "$provider" == "openai" ]] && return 0 ;;
	ANTHROPIC_* | CLAUDE_*) [[ "$provider" == "anthropic" ]] && return 0 ;;
	GOOGLE_*) [[ "$provider" == "google" ]] && return 0 ;;
	esac

	return 1
}

# GH#43943: V1 OAuth pool exports raw access tokens into *_API_KEY alongside
# AIDEVOPS_*_API_KEY_SOURCE=oauth-pool. Strip those parent-session tokens
# across worker/canary/sandbox boundaries while preserving explicit static keys.
_headless_env_is_oauth_pool_var() {
	local name="$1"
	local pool_source="oauth-pool"
	local pool_marker="aidevops-oauth-pool"
	case "$name" in
	ANTHROPIC_API_KEY | AIDEVOPS_ANTHROPIC_API_KEY_SOURCE)
		[[ "${AIDEVOPS_ANTHROPIC_API_KEY_SOURCE:-}" == "$pool_source" || "${ANTHROPIC_API_KEY:-}" == "$pool_marker" ]]
		return $?
		;;
	OPENAI_API_KEY | AIDEVOPS_OPENAI_API_KEY_SOURCE)
		[[ "${AIDEVOPS_OPENAI_API_KEY_SOURCE:-}" == "$pool_source" || "${OPENAI_API_KEY:-}" == "$pool_marker" ]]
		return $?
		;;
	XAI_API_KEY | AIDEVOPS_XAI_API_KEY_SOURCE)
		[[ "${AIDEVOPS_XAI_API_KEY_SOURCE:-}" == "$pool_source" || "${XAI_API_KEY:-}" == "$pool_marker" ]]
		return $?
		;;
	esac
	return 1
}

# Public triage receives only the selected provider's minimal authentication
# variables. Provider-prefixed endpoint, proxy, organization, and administrative
# controls must not cross this untrusted-content boundary.
_headless_triage_provider_env_allowed() {
	local provider="$1"
	local name="$2"

	if _headless_env_is_oauth_pool_var "$name"; then
		return 1
	fi
	case "${provider}:${name}" in
	openai:OPENAI_API_KEY) return 0 ;;
	anthropic:ANTHROPIC_API_KEY | anthropic:CLAUDE_CODE_OAUTH_TOKEN) return 0 ;;
	google:GOOGLE_API_KEY | google:GEMINI_API_KEY | google:GOOGLE_OAUTH_ACCESS_TOKEN) return 0 ;;
	esac

	return 1
}

copy_scoped_opencode_auth() {
	local source_auth="$1"
	local dest_auth="$2"
	local provider="${3:-}"
	local strict_scope="${4:-false}"
	local dest_dir

	[[ -f "$source_auth" ]] || return 0
	dest_dir=$(dirname "$dest_auth")
	mkdir -p "$dest_dir"

	if [[ -n "$provider" ]] && command -v jq >/dev/null 2>&1; then
		local tmp_auth="${dest_auth}.tmp.$$"
		if jq --arg p "$provider" 'if has($p) then {($p): .[$p]} else {} end' \
			"$source_auth" >"$tmp_auth" 2>/dev/null; then
			mv "$tmp_auth" "$dest_auth"
			chmod 600 "$dest_auth" 2>/dev/null || true
			return 0
		fi
		rm -f "$tmp_auth" 2>/dev/null || true
	fi
	if [[ "$strict_scope" == "true" ]]; then
		return 1
	fi

	cp "$source_auth" "$dest_auth" 2>/dev/null || true
	chmod 600 "$dest_auth" 2>/dev/null || true
	return 0
}

run_without_opencode_session_env() {
	local -a unset_args=(
		-u AIDEVOPS_OPENCODE_SESSION_ID
		-u OPENCODE_SESSION_ID
		-u OPENCODE_PID
		-u OPENCODE_RUN_ID
		-u OPENCODE_PROCESS_ROLE
		-u OPENCODE
		-u OPENCODE_SERVER_PASSWORD
	)
	local _p="" _key_var="" _src_var=""
	for _p in ANTHROPIC OPENAI XAI; do
		_key_var="${_p}_API_KEY"
		_src_var="AIDEVOPS_${_p}_API_KEY_SOURCE"
		if _headless_env_is_oauth_pool_var "$_key_var"; then
			unset_args+=(-u "$_key_var" -u "$_src_var")
		fi
	done
	env "${unset_args[@]}" "$@"
	return $?
}

# Replace the inherited process-scoped Git config with the three signing
# entries added by _configure_headless_worker_signing_env. The clean sandbox
# can then inherit a contiguous GIT_CONFIG_* set without admitting unrelated
# ambient Git configuration that happened to precede those entries.
_headless_git_config_env_value() {
	local variable_name="$1"
	printf '%s' "${!variable_name:-}"
	return 0
}

prepare_headless_signing_sandbox_env() {
	local role="${1:-worker}"
	local format_key="gpg.format" signing_key_name="user.signingkey"
	local required_key="commit.gpgsign" format_value="ssh" required_value="true"
	[[ "$role" == "worker" ]] || return 0
	[[ "${_AIDEVOPS_HEADLESS_SIGNING_ENV_CONFIGURED:-0}" == "1" ]] || return 0
	local config_start="${_AIDEVOPS_HEADLESS_SIGNING_GIT_CONFIG_START:-}"
	# A proven pre-existing signing setup does not add dynamic entries and needs
	# no sandbox passthrough. Preserve that migration path (GH#29902).
	[[ -n "$config_start" ]] || return 0
	local config_count="${GIT_CONFIG_COUNT:-}"
	[[ "$config_start" =~ ^[0-9]+$ && "$config_count" =~ ^[0-9]+$ ]] || return 1
	[[ "$config_count" -eq $((config_start + 3)) ]] || return 1

	local source_key_var="" source_value_var="" source_key="" source_value=""
	local signing_format="" signing_key="" signing_required=""
	printf -v source_key_var 'GIT_CONFIG_KEY_%s' "$config_start"
	printf -v source_value_var 'GIT_CONFIG_VALUE_%s' "$config_start"
	source_key=$(_headless_git_config_env_value "$source_key_var")
	source_value=$(_headless_git_config_env_value "$source_value_var")
	[[ "$source_key" == "$format_key" && "$source_value" == "$format_value" ]] || return 1
	signing_format="$source_value"
	config_start=$((config_start + 1))
	printf -v source_key_var 'GIT_CONFIG_KEY_%s' "$config_start"
	printf -v source_value_var 'GIT_CONFIG_VALUE_%s' "$config_start"
	source_key=$(_headless_git_config_env_value "$source_key_var")
	source_value=$(_headless_git_config_env_value "$source_value_var")
	[[ "$source_key" == "$signing_key_name" && -n "$source_value" ]] || return 1
	signing_key="$source_value"
	config_start=$((config_start + 1))
	printf -v source_key_var 'GIT_CONFIG_KEY_%s' "$config_start"
	printf -v source_value_var 'GIT_CONFIG_VALUE_%s' "$config_start"
	source_key=$(_headless_git_config_env_value "$source_key_var")
	source_value=$(_headless_git_config_env_value "$source_value_var")
	[[ "$source_key" == "$required_key" && "$source_value" == "$required_value" ]] || return 1
	signing_required="$source_value"

	export GIT_CONFIG_COUNT=3
	export GIT_CONFIG_KEY_0="$format_key" GIT_CONFIG_VALUE_0="$signing_format"
	export GIT_CONFIG_KEY_1="$signing_key_name" GIT_CONFIG_VALUE_1="$signing_key"
	export GIT_CONFIG_KEY_2="$required_key" GIT_CONFIG_VALUE_2="$signing_required"
	export _AIDEVOPS_HEADLESS_SIGNING_GIT_CONFIG_START=0
	return 0
}

_headless_signing_sandbox_env_is_normalized() {
	[[ "${_AIDEVOPS_HEADLESS_SIGNING_ENV_CONFIGURED:-0}" == "1" ]] || return 1
	[[ "${_AIDEVOPS_HEADLESS_SIGNING_GIT_CONFIG_START:-}" == "0" ]] || return 1
	[[ "${GIT_CONFIG_COUNT:-}" == "3" ]] || return 1
	local normalized_signature=""
	normalized_signature="${GIT_CONFIG_KEY_0:-}=${GIT_CONFIG_VALUE_0:-}|${GIT_CONFIG_KEY_1:-}|${GIT_CONFIG_KEY_2:-}=${GIT_CONFIG_VALUE_2:-}"
	[[ "$normalized_signature" == "gpg.format=ssh|user.signingkey|commit.gpgsign=true" ]] || return 1
	[[ -n "${GIT_CONFIG_VALUE_1:-}" ]] || return 1
	return 0
}

_normalize_headless_github_origin() {
	local origin="$1"
	origin="${origin%.git}"
	[[ "$origin" =~ ^https://github\.com/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$ ]] || return 1
	printf 'https://github.com/%s/%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
	return 0
}

_headless_git_auth_reject() {
	# Reasons and details are fixed literals from local gates, never credential/metadata values.
	local reason="$1"
	local detail="${2:-}"
	_HEADLESS_GIT_AUTH_REJECTION="$reason"
	_HEADLESS_GIT_AUTH_REJECTION_DETAIL="$detail"
	if [[ -n "$detail" ]]; then
		printf 'worker_git_auth_rejected reason=%s detail=%s\n' "$_HEADLESS_GIT_AUTH_REJECTION" "$_HEADLESS_GIT_AUTH_REJECTION_DETAIL" >&2
	else
		printf 'worker_git_auth_rejected reason=%s\n' "$_HEADLESS_GIT_AUTH_REJECTION" >&2
	fi
	return 1
}

_sanitize_headless_token_validation_detail() {
	# #aidevops:trust-boundary — closed allowlist of fixed local-validation
	# literals; never pass through raw helper stdout, paths, or metadata values.
	local raw_output="${1:-}"
	local candidate="" line=""
	while IFS= read -r line; do
		case "$line" in
		token_validation_failed\ reason=*)
			candidate="${line#token_validation_failed reason=}"
			;;
		esac
	done <<<"$raw_output"
	case "$candidate" in
	missing | path | meta_missing | uid | mode | meta_shape | repo | expiry | helper_error)
		printf '%s' "$candidate"
		;;
	*)
		printf '%s' "helper_error"
		;;
	esac
	return 0
}

prepare_headless_git_auth_sandbox_env() {
	local role="${1:-worker}"
	local token_file="${AIDEVOPS_GIT_AUTH_TOKEN_FILE:-}"
	unset _AIDEVOPS_HEADLESS_GIT_AUTH_ENV_CONFIGURED
	_HEADLESS_GIT_AUTH_REJECTION=""
	_HEADLESS_GIT_AUTH_REJECTION_DETAIL=""
	[[ "$role" == "worker" ]] || return 0
	[[ -n "$token_file" ]] || return 0
	local expected_origin="${AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN:-}"
	local repo_slug="${WORKER_REPO_SLUG:-}"
	local askpass="${GIT_ASKPASS:-}"
	local expected_askpass="${SCRIPT_DIR}/github-auth-askpass.sh"
	local token_helper="${SCRIPT_DIR}/worker-token-helper.sh"
	local normalized_origin=""
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || {
		_headless_git_auth_reject repository_invalid
		return 1
	}
	normalized_origin=$(_normalize_headless_github_origin "$expected_origin") || {
		_headless_git_auth_reject origin_invalid
		return 1
	}
	[[ "$normalized_origin" == "https://github.com/${repo_slug}" ]] || {
		_headless_git_auth_reject repository_mismatch
		return 1
	}
	# aidevops:trust-boundary — accept path aliases only for the very same trusted
	# helper, then pin the sandbox value to the runtime's own path. Never execute
	# the incoming path to establish its identity.
	[[ -x "$askpass" && -x "$expected_askpass" && "$askpass" -ef "$expected_askpass" ]] || {
		_headless_git_auth_reject askpass_mismatch
		return 1
	}
	[[ -x "$token_helper" ]] || {
		_headless_git_auth_reject validator_unavailable
		return 1
	}
	[[ "${GIT_TERMINAL_PROMPT:-}" == "0" ]] || {
		_headless_git_auth_reject terminal_prompt_enabled
		return 1
	}
	[[ -n "${GIT_AUTHOR_NAME:-}" && -n "${GIT_AUTHOR_EMAIL:-}" &&
		"${GIT_COMMITTER_NAME:-}" == "$GIT_AUTHOR_NAME" &&
		"${GIT_COMMITTER_EMAIL:-}" == "$GIT_AUTHOR_EMAIL" &&
		"$GIT_AUTHOR_NAME" != *$'\n'* && "$GIT_AUTHOR_EMAIL" != *$'\n'* &&
		"$GIT_AUTHOR_NAME" != *$'\r'* && "$GIT_AUTHOR_EMAIL" != *$'\r'* ]] || {
		_headless_git_auth_reject identity_invalid
		return 1
	}
	# aidevops:trust-boundary — only a locally validated, repository-bound token
	# contract may cross the clean worker sandbox.
	local token_validation_output="" token_validation_detail=""
	if ! token_validation_output=$("$token_helper" validate --token-file "$token_file" --repo "$repo_slug" --local-only 2>/dev/null); then
		token_validation_detail=$(_sanitize_headless_token_validation_detail "$token_validation_output")
		_headless_git_auth_reject token_invalid "$token_validation_detail"
		return 1
	fi
	export GIT_ASKPASS="$expected_askpass"
	export _AIDEVOPS_HEADLESS_GIT_AUTH_ENV_CONFIGURED=1
	return 0
}

_headless_git_auth_sandbox_env_is_normalized() {
	[[ "${_AIDEVOPS_HEADLESS_GIT_AUTH_ENV_CONFIGURED:-0}" == "1" ]] || return 1
	[[ -n "${AIDEVOPS_GIT_AUTH_TOKEN_FILE:-}" ]] || return 1
	[[ "${GIT_ASKPASS:-}" == "${SCRIPT_DIR}/github-auth-askpass.sh" ]] || return 1
	[[ "${GIT_TERMINAL_PROMPT:-}" == "0" ]] || return 1
	return 0
}

cleanup_headless_git_auth() {
	local token_file="${AIDEVOPS_GIT_AUTH_TOKEN_FILE:-}"
	local token_helper="${SCRIPT_DIR}/worker-token-helper.sh"
	if [[ -n "$token_file" && -x "$token_helper" ]]; then
		"$token_helper" revoke --token-file "$token_file" >/dev/null 2>&1 || true
	fi
	unset AIDEVOPS_GIT_AUTH_TOKEN_FILE AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN
	unset GIT_ASKPASS GIT_TERMINAL_PROMPT GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
	unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL _AIDEVOPS_HEADLESS_GIT_AUTH_ENV_CONFIGURED
	return 0
}

#######################################
# GH#41835: resolve the per-worker child tool concurrency cap.
# AIDEVOPS_WORKER_TOOL_CONCURRENCY is a non-negative integer (default 2);
# 0 disables default injection. Invalid values fall back to the default so a
# typo never fails a worker launch.
# Outputs: the cap on stdout. Returns: 0 always.
#######################################
_headless_worker_tool_concurrency_cap() {
	local raw="${AIDEVOPS_WORKER_TOOL_CONCURRENCY:-2}"
	if [[ "$raw" =~ ^[0-9]{1,4}$ ]]; then
		printf '%s' "$((10#$raw))"
	else
		printf '%s' "2"
	fi
	return 0
}

#######################################
# GH#41835: bound child test/build fan-out for trusted headless workers.
# Vitest, Turborepo and Rayon default to one process or thread per core, so a
# single worker running a test suite can saturate a many-core host. Export
# tool-recognized caps only when unset, so caller env and explicit CLI flags
# (vitest --maxWorkers, turbo --concurrency) still win. This bounds fan-out
# without lowering scheduling priority (#38455 keeps workers at normal QoS).
# Triage, model-replay and private workloads never receive these values.
# Arguments: $1=runtime role. Returns: 0 always.
#######################################
_headless_configure_worker_tool_concurrency() {
	local role="${1:-}"
	[[ "$role" == "${HEADLESS_ROLE_WORKER:-worker}" ]] || return 0
	if declare -F _headless_private_workload_enabled >/dev/null 2>&1 &&
		_headless_private_workload_enabled; then
		return 0
	fi
	local cap=""
	cap="$(_headless_worker_tool_concurrency_cap)"
	[[ "$cap" -gt 0 ]] || return 0
	[[ -n "${VITEST_MAX_WORKERS+x}" ]] || export VITEST_MAX_WORKERS="$cap"
	[[ -n "${TURBO_CONCURRENCY+x}" ]] || export TURBO_CONCURRENCY="$cap"
	[[ -n "${RAYON_NUM_THREADS+x}" ]] || export RAYON_NUM_THREADS="$cap"
	# libuv's I/O pool is not CPU fan-out; pin its documented default of 4.
	[[ -n "${UV_THREADPOOL_SIZE+x}" ]] || export UV_THREADPOOL_SIZE=4
	return 0
}

#######################################
# Decide whether one ambient env name may cross the sandbox boundary for a
# trusted (non-triage, non-replay, non-private) run.
# Arguments: $1=env name, $2=selected provider (may be empty).
# Returns: 0 to pass the name through, 1 to drop it.
#######################################
_headless_trusted_sandbox_env_allowed() {
	local name="$1"
	local provider="${2:-}"
	if _headless_env_is_oauth_pool_var "$name"; then
		return 1
	fi
	case "$name" in
	# Session-bound OpenCode env makes isolated canary/worker runs attach to
	# the parent TUI session and fail with "Session not found" (GH#23065).
	AIDEVOPS_OPENCODE_SESSION_ID | OPENCODE_SESSION_ID | OPENCODE_PID | OPENCODE_RUN_ID | OPENCODE_PROCESS_ROLE | OPENCODE | OPENCODE_SERVER_PASSWORD) return 1 ;;
	OPENAI_* | ANTHROPIC_* | GOOGLE_* | CLAUDE_*)
		if [[ -n "$provider" ]] && ! _headless_provider_env_allowed "$provider" "$name"; then
			return 1
		fi
		;;
	# Permission and blocker tooling needs this bounded worker identity set.
	# Keep it explicit: arbitrary WORKER_* values may carry unrelated runtime
	# configuration and must not cross the clean sandbox boundary.
	WORKER_ISSUE_NUMBER | WORKER_REPO_SLUG | DISPATCH_REPO_SLUG | WORKER_SESSION_KEY | WORKER_WORKTREE_PATH | WORKER_GITHUB_LOGIN) ;;
	# Only the normalized signing-specific process config may cross the
	# sandbox boundary; arbitrary ambient GIT_CONFIG_* remains excluded.
	GIT_CONFIG_COUNT | GIT_CONFIG_KEY_0 | GIT_CONFIG_VALUE_0 | GIT_CONFIG_KEY_1 | GIT_CONFIG_VALUE_1 | GIT_CONFIG_KEY_2 | GIT_CONFIG_VALUE_2)
		_headless_signing_sandbox_env_is_normalized || return 1
		;;
	GIT_ASKPASS | GIT_TERMINAL_PROMPT | GIT_AUTHOR_NAME | GIT_AUTHOR_EMAIL | GIT_COMMITTER_NAME | GIT_COMMITTER_EMAIL)
		_headless_git_auth_sandbox_env_is_normalized || return 1
		;;
	# GH#43139: caller XDG hints and non-secret gopass location paths exported
	# before worker XDG isolation (GH#42526). Keep exact names before AIDEVOPS_*
	# so other GOPASS_* vars (for example GOPASS_AGE_PASSWORD) stay excluded, and
	# pure/sandboxed/private invocations never inherit host store paths.
	# GH#43174: the shared pnpm store paths exported by
	# aidevops_export_user_tool_dirs() (GH#43170) follow the same guard. Exact
	# names only: other npm_config_* vars can carry auth tokens.
	#aidevops:trust-boundary
	AIDEVOPS_CALLER_XDG_CONFIG_HOME | AIDEVOPS_CALLER_XDG_DATA_HOME | GOPASS_HOMEDIR | GOPASS_CONFIG | PNPM_HOME | npm_config_store_dir)
		[[ "${OPENCODE_PURE:-}" != "1" ]] || return 1
		[[ "${AIDEVOPS_SANDBOXED:-}" != true ]] || return 1
		[[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" != "1" ]] || return 1
		;;
	# OTEL_* is passed through so headless workers under the sandbox
	# can export OTLP traces when OTEL_EXPORTER_OTLP_ENDPOINT is set.
	# Without this, opencode never initialises its OTLP exporter and
	# all aidevops.* plugin span enrichment is silently dropped (t2186).
	AIDEVOPS_* | PULSE_* | GH_* | GITHUB_* | OPENCODE_* | XDG_* | OTEL_* | REAL_HOME | TMPDIR | TMP | TEMP | RTK_* | VERIFY_*) ;;
	# GH#38587: user uv tool/Python dirs exported for trusted workers;
	# triage and private workloads never reach this helper or receive them.
	UV_TOOL_DIR | UV_TOOL_BIN_DIR | UV_PYTHON_INSTALL_DIR | UV_PYTHON_BIN_DIR) ;;
	# GH#40566: host npm global config (NixOS /etc/npmrc) and rootless
	# Docker socket, both non-secret paths, for trusted workers only. Keep
	# exact names: NPM_CONFIG_* can carry credentials (NPM_CONFIG__AUTH),
	# and nvm rejects NPM_CONFIG_PREFIX outside NVM_DIR.
	NPM_CONFIG_GLOBALCONFIG | DOCKER_HOST) ;;
	# GH#41835: non-secret child tool concurrency caps, exact names only.
	VITEST_MAX_WORKERS | TURBO_CONCURRENCY | RAYON_NUM_THREADS | UV_THREADPOOL_SIZE) ;;
	*) return 1 ;;
	esac
	return 0
}

build_sandbox_passthrough_csv() {
	local provider="${1:-}"
	local role="${2:-worker}"
	local scoped_auth_ready="${3:-0}"
	local names=()
	local seen_names=" "
	local name

	while IFS='=' read -r name _; do
		if _headless_private_workload_enabled; then
			case "$name" in
			OPENCODE_PURE | OPENCODE_DISABLE_DEFAULT_PLUGINS | OPENCODE_DISABLE_EXTERNAL_SKILLS | OPENCODE_DISABLE_CLAUDE_CODE_SKILLS | OPENCODE_DISABLE_FILEWATCHER | XDG_CACHE_HOME | XDG_CONFIG_HOME | XDG_DATA_HOME | XDG_STATE_HOME | AIDEVOPS_OPENCODE_V2_CACHE_HOME | AIDEVOPS_OPENCODE_V2_CONFIG_HOME | AIDEVOPS_OPENCODE_V2_DATA_HOME | AIDEVOPS_OPENCODE_V2_STATE_HOME)
				names+=("$name")
				;;
			esac
			continue
		fi
		if [[ "$role" == "triage" || "$role" == "model-replay" ]]; then
			# Prefer the isolated provider entry over ambient credentials. This
			# prevents a stale API key from overriding a copied OAuth session while
			# preserving environment-only authentication when no entry was copied.
			if [[ "$scoped_auth_ready" != "1" && -n "$provider" ]] &&
				_headless_triage_provider_env_allowed "$provider" "$name"; then
				names+=("$name")
				continue
			fi
			case "$name" in
			AIDEVOPS_HEADLESS | AIDEVOPS_HEADLESS_AUTH_ISOLATION | AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST | AIDEVOPS_SESSION_ORIGIN | OPENCODE_DISABLE_CLAUDE_CODE_SKILLS | OPENCODE_DISABLE_EXTERNAL_SKILLS | OPENCODE_DISABLE_FILEWATCHER | OPENCODE_MODELS_PATH | OPENCODE_PURE | XDG_CACHE_HOME | XDG_CONFIG_HOME | XDG_DATA_HOME | XDG_STATE_HOME | AIDEVOPS_OPENCODE_V2_CACHE_HOME | AIDEVOPS_OPENCODE_V2_CONFIG_HOME | AIDEVOPS_OPENCODE_V2_DATA_HOME | AIDEVOPS_OPENCODE_V2_STATE_HOME)
				names+=("$name")
				;;
			OPENCODE_CONFIG | OPENCODE_CONFIG_DIR | OPENCODE_DISABLE_AUTOCOMPACT | OPENCODE_DISABLE_AUTOUPDATE | OPENCODE_DISABLE_CLAUDE_CODE | OPENCODE_DISABLE_CLAUDE_CODE_PROMPT | OPENCODE_DISABLE_LSP_DOWNLOAD | OPENCODE_DISABLE_MODELS_FETCH | OPENCODE_DISABLE_PROJECT_CONFIG | OPENCODE_DISABLE_SHARE)
				[[ "$role" == "model-replay" ]] && names+=("$name")
				;;
			esac
			continue
		fi
		_headless_trusted_sandbox_env_allowed "$name" "$provider" || continue
		if [[ "$seen_names" == *" ${name} "* ]]; then
			continue
		fi
		seen_names+="${name} "
		names+=("$name")
	done < <(env)

	local IFS=,
	printf '%s' "${names[*]}"
	return 0
}

# --- Section 7: Worker Contract ---

# shellcheck source=./headless-runtime-contract.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-contract.sh"

# --- Section 8: Activity Watchdog (inline fallback) ---

#######################################
# Return whether the latest output records a trusted provider failure.
# GH#34067: delegates to the trusted classifier shared with the standalone
# watchdog; free text mentioning "rate limit" is not provider evidence.
# Returns: 0 if a trusted provider failure is present, 1 otherwise.
#######################################
_activity_output_has_provider_rate_limit() {
	local output_file="$1"
	_worker_output_has_fresh_provider_failure "$output_file"
	return $?
}

#######################################
# Return whether output shows an intentional CI/review wait.
# Returns: 0 if a marker is present, 1 otherwise.
#######################################
_activity_output_has_ci_wait() {
	local output_file="$1"
	[[ -f "$output_file" ]] || return 1
	grep -Eqi 'gh pr checks|wait-checks|review-bot-gate|pre-merge-gate|CI check|checks? (are )?(still )?(running|pending)|waiting (for|on) (CI|checks|review|merge)|merge (is )?(slow|pending)' "$output_file" 2>/dev/null
}

#######################################
# Handle a Phase 2 quiet-window threshold crossing.
# Returns: 0 if watchdog action is complete, 1 if caller should defer.
#######################################
_activity_watchdog_handle_stall() {
	local output_file="$1"
	local worker_pid="$2"
	local exit_code_file="$3"
	local session_key="$4"
	local stall_seconds="$5"
	local current_size="$6"
	local start_epoch="$7"
	local hard_kill_seconds="$8"

	local now_epoch elapsed_total
	now_epoch=$(date +%s)
	elapsed_total=$((now_epoch - start_epoch))

	if [[ "$hard_kill_seconds" -gt 0 && "$elapsed_total" -ge "$hard_kill_seconds" ]]; then
		_watchdog_kill "$worker_pid" "$exit_code_file" "$output_file" \
			"hard_kill: stall confirmed and total elapsed ${elapsed_total}s ≥ hard-kill threshold ${hard_kill_seconds}s (stuck at ${current_size}b) -- slot freed for re-dispatch" \
			"$session_key" "stall_killed"
		return 0
	fi
	if _activity_output_has_provider_rate_limit "$output_file"; then
		_watchdog_kill "$worker_pid" "$exit_code_file" "$output_file" \
			"provider_rate_limit: provider/rate-limit marker visible after ${stall_seconds}s stall (stuck at ${current_size}b, total elapsed ${elapsed_total}s)" "$session_key"
		return 0
	fi
	if _activity_output_has_ci_wait "$output_file"; then
		print_warning "Activity watchdog: CI-wait evidence found after ${stall_seconds}s quiet window -- deferring kill until hard backstop"
		return 1
	fi
	_watchdog_kill "$worker_pid" "$exit_code_file" "$output_file" \
		"stall: no output growth for ${stall_seconds}s (stuck at ${current_size}b, total elapsed ${elapsed_total}s)" "$session_key"
	return 0
}

#######################################
# Activity watchdog for _invoke_opencode.
#
# Runs as a background process alongside the worker. Polls the output file for
# growth. Timing thresholds are recovery backstops, not strict success/failure
# policy: output-active and CI-wait states continue, while the hard elapsed
# threshold applies only after a confirmed stall. Explicit provider failures
# recover promptly.
#
# The initial output always contains the sandbox startup line (~300 bytes).
# This is NOT activity -- it's just the executor logging. Real activity
# starts when the LLM responds with structured JSON events.
#
# Args:
#   $1 - output file path
#   $2 - worker PID to kill on timeout
#   $3 - exit code file (written with 124 on timeout)
#######################################
_run_activity_watchdog() {
	local output_file="$1"
	local worker_pid="$2"
	local exit_code_file="$3"
	local session_key="${4:-}"
	local stall_timeout="${HEADLESS_ACTIVITY_TIMEOUT_SECONDS:-600}"
	[[ "$stall_timeout" =~ ^[0-9]+$ ]] || stall_timeout=600

	# GH#17549: Continuous activity watchdog.
	#
	# Phase 1 (startup, default 180s): any output at all. Zero bytes = dead runtime.
	# Phase 2 (continuous): monitors file growth. If the output file stops
	#   growing for stall_timeout seconds, classify the stall before killing it.
	#
	# Previous design (broken): returned 0 after first LLM activity event,
	# never monitoring again. Workers that stalled mid-session were invisible.
	local phase1_timeout="${HEADLESS_PHASE1_TIMEOUT_SECONDS:-180}"
	[[ "$phase1_timeout" =~ ^[0-9]+$ ]] || phase1_timeout=180

	# t2956 / Issue #21231: Hard-kill threshold (default 1500s = 25 min).
	# When stall is detected AND total elapsed since watchdog start ≥ this,
	# escalate from passive kill (78 / continue) to proactive hard-kill
	# (79 / killed) — slot freed for re-dispatch instead of held through
	# repeated continuations. Set 0 to disable (legacy behaviour).
	local hard_kill_seconds="${WORKER_STALL_HARD_KILL_SECONDS:-1500}"
	[[ "$hard_kill_seconds" =~ ^[0-9]+$ ]] || hard_kill_seconds=1500

	local poll_interval=10
	local phase1_passed=0
	local phase1_elapsed=0
	local last_size=0
	local stall_seconds=0
	# t2956: Wall-clock start so hard_kill_seconds is measured against the
	# total time the watchdog has been monitoring this worker.
	local start_epoch
	start_epoch=$(date +%s)

	while true; do
		# Worker exited on its own -- watchdog not needed
		if ! kill -0 "$worker_pid" 2>/dev/null; then
			return 0
		fi

		local current_size=0
		if [[ -f "$output_file" ]]; then
			current_size=$(wc -c <"$output_file" 2>/dev/null || echo "0")
			current_size="${current_size##* }"
		fi

		# Phase 1: any output at all
		if [[ "$phase1_passed" -eq 0 ]]; then
			if [[ "$current_size" -gt 0 ]]; then
				phase1_passed=1
				last_size="$current_size"
				stall_seconds=0
			else
				phase1_elapsed=$((phase1_elapsed + poll_interval))
				if [[ "$phase1_elapsed" -ge "$phase1_timeout" ]]; then
					_watchdog_kill "$worker_pid" "$exit_code_file" "$output_file" \
						"phase1: zero output in ${phase1_timeout}s -- runtime failed to start" "$session_key"
					return 0
				fi
			fi
			sleep "$poll_interval"
			continue
		fi

		# Phase 2: continuous growth monitoring
		if [[ "$current_size" -gt "$last_size" ]]; then
			# File is growing -- worker is output-active
			last_size="$current_size"
			stall_seconds=0
		else
			# No growth -- increment stall counter
			stall_seconds=$((stall_seconds + poll_interval))
		fi

		if [[ "$stall_seconds" -ge "$stall_timeout" ]]; then
			if ! _activity_watchdog_handle_stall "$output_file" "$worker_pid" "$exit_code_file" \
				"$session_key" "$stall_seconds" "$current_size" "$start_epoch" "$hard_kill_seconds"; then
				stall_seconds=0
				sleep "$poll_interval"
				continue
			fi
			return 0
		fi

		sleep "$poll_interval"
	done
}

#######################################
# Kill a stalled worker and all its children.
# Extracted from _run_activity_watchdog for reuse by both phases.
#
# Args:
#   $1 - worker PID
#   $2 - exit code file
#   $3 - output file
#   $4 - reason string (logged)
#   $5 - session key (optional)
#   $6 - kill kind (optional): "stall_killed" emits the additional
#        .watchdog_stall_killed sentinel for hard-kill classification
#        (exit 79 / watchdog_stall_killed) per t2956 / Issue #21231.
#        Empty/anything else preserves the legacy 78 / watchdog_stall_continue
#        path so callers that don't pass a kill kind keep working.
#
# Exit code conventions consumed by `headless-runtime-helper.sh`:
#   - exit_code_file always written as 124 (timeout convention).
#   - .watchdog_killed sentinel always written before SIGTERM (race-safe).
#   - .watchdog_stall_killed sentinel ONLY written when $kill_kind ==
#     "stall_killed" — caller maps to helper exit 79 (no continuation,
#     slot freed) instead of 78 (stall-continue retry).
#######################################
_watchdog_kill() {
	local worker_pid="$1"
	local exit_code_file="$2"
	local output_file="$3"
	local reason="$4"
	local session_key="${5:-}"
	local kill_kind="${6:-}"

	print_warning "Activity watchdog: ${reason} -- killing worker (PID $worker_pid)"
	# Write the marker BEFORE killing -- the dying subshell may overwrite
	# exit_code_file with its own exit code (race condition). The marker
	# file survives because only the watchdog writes to it.
	touch "${exit_code_file}.watchdog_killed"
	# GH#34067: persist the actual kill path, not a hard-coded stall class.
	printf '%s\n' "$(_worker_kill_reason_class "$reason")" >"${exit_code_file}.kill_reason" 2>/dev/null || true
	# t2956 / Issue #21231: Hard-kill sentinel for proactive elapsed-time
	# kills. Helper reads this and returns 79 instead of 78 — no continuation,
	# slot freed for re-dispatch. The .watchdog_killed sentinel is still
	# written above so existing exit-code-124 detection paths keep working.
	if [[ "$kill_kind" == "stall_killed" ]]; then
		touch "${exit_code_file}.watchdog_stall_killed"
		printf '%s\n' "hard_kill_stall" >"${exit_code_file}.kill_reason" 2>/dev/null || true
	fi
	# GH#42216: Terminate the full descendant process tree (TERM -> bounded wait
	# -> KILL) via process-safety-lib.sh instead of single-level pkill -P.
	# #aidevops:trust-boundary (GH#40830): never signal PID 1, self, or ancestors.
	local inline_grace="${WATCHDOG_INLINE_TERM_GRACE_SECONDS:-2}"
	local inline_survivors=""
	if declare -F aidevops_terminate_process_tree >/dev/null 2>&1; then
		aidevops_terminate_process_tree "$worker_pid" "$inline_grace" || true
		inline_survivors="${_AIDEVOPS_TREE_SURVIVORS:-}"
	elif [[ "$worker_pid" =~ ^[1-9][0-9]*$ && "$worker_pid" != "1" && "$worker_pid" != "$$" ]]; then
		pkill -P "$worker_pid" 2>/dev/null || true
		kill "$worker_pid" 2>/dev/null || true
		sleep "$inline_grace"
		pkill -9 -P "$worker_pid" 2>/dev/null || true
		kill -9 "$worker_pid" 2>/dev/null || true
	fi
	if [[ -n "$inline_survivors" ]]; then
		printf '%s\n' "$inline_survivors" >"${exit_code_file}.watchdog_survivors" 2>/dev/null || true
		printf '[WORKER_EXIT_DIAGNOSTICS] watchdog_tree_survivors=%s worker_pid=%s\n' \
			"$inline_survivors" "$worker_pid" >>"$output_file" 2>/dev/null || true
	fi
	printf '124' >"$exit_code_file"
	printf '\n[WATCHDOG_KILL] timestamp=%s worker_pid=%s reason="%s"\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$worker_pid" "$reason" >>"$output_file" 2>/dev/null || true

	# Release the dispatch claim so the issue is immediately available
	# for re-dispatch instead of waiting for the 30-min TTL.
	# GH#37984: this inline watchdog is only the fallback when the standalone
	# worker-activity-watchdog.sh is missing (headless-runtime-invoke.sh
	# _invoke_opencode_start_monitors). The standalone _release_claim posts an
	# unbound best-effort audit comment (no claim_id/lease, runner=whoami) that
	# checkpoint approval cannot trust and that may not be posted at all. The
	# authoritative lease-bound release for a hard-kill is
	# headless-runtime-worker.sh _hrw_finish_failed_run, which releases
	# watchdog_kill:hard_kill_stall. Keep both under the watchdog_kill: prefix so
	# they stay stall-class (STALL_RELEASE_PATTERN); never use worker_failed here.
	if [[ -n "$session_key" ]]; then
		_release_dispatch_claim "$session_key" "watchdog_kill:${reason}"
	fi
	return 0
}

# --- Sub-library sourcing ---
# Database lifecycle (Section 9)
# shellcheck source=./headless-runtime-database.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-database.sh"

# --- Section 10: Dispatch Ledger / Session Locks ---

# _register_dispatch_ledger: register this dispatch in the in-flight ledger (GH#6696).
# Extracts the issue number from the session key and registers the dispatch so
# the pulse and `dispatch-single-issue-helper.sh status` can detect in-flight
# workers before they create PRs.
#
# Accepted identities (GH#33916):
#   issue-N               pulse workers
#   manual-cli-N-<epoch>  manual workers, only when N equals the launcher's
#                         WORKER_ISSUE_NUMBER (same binding as
#                         _run_result_is_issue_worker); timestamps alone are
#                         never treated as issue numbers.
# A lease-less manual dispatch registers here first, and the dispatcher's
# later registration for the same session key is an idempotent no-op, so this
# entry must carry the full issue + repository identity.
#
# Args: $1 = session_key, $2 = work_dir (used to resolve repo slug)
_register_dispatch_ledger() {
	local ledger_session_key="$1"
	local ledger_work_dir="$2"

	[[ -x "$DISPATCH_LEDGER_HELPER" ]] || return 0

	local ledger_issue=""
	local ledger_repo=""

	if [[ "$ledger_session_key" =~ ^issue-([0-9]+)$ ]]; then
		ledger_issue="${BASH_REMATCH[1]}"
	elif [[ "$ledger_session_key" =~ ^manual-cli-([1-9][0-9]*)-[0-9]+$ &&
		"${WORKER_ISSUE_NUMBER:-}" == "${BASH_REMATCH[1]}" ]]; then
		ledger_issue="${BASH_REMATCH[1]}"
	fi

	# Resolve owner/repo from work_dir's origin. Strip a trailing slash and
	# `.git` first: a greedy capture would otherwise record `owner/repo.git`,
	# which never matches `check-issue --repo owner/repo` (GH#33916).
	if [[ -n "$ledger_work_dir" && -d "$ledger_work_dir" ]]; then
		local ledger_origin=""
		ledger_origin=$(git -C "$ledger_work_dir" remote get-url origin 2>/dev/null || true)
		ledger_origin="${ledger_origin%/}"
		ledger_origin="${ledger_origin%.git}"
		if [[ "$ledger_origin" =~ [:/]([^/:]+/[^/]+)$ ]]; then
			ledger_repo="${BASH_REMATCH[1]}"
		fi
	fi

	local ledger_args=(register --session-key "$ledger_session_key" --pid "$$")
	if [[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" ]]; then
		ledger_args+=(--lease-token "$AIDEVOPS_DISPATCH_LEASE_TOKEN" --device-id "${AIDEVOPS_DISPATCH_LEASE_DEVICE:-}")
	fi
	[[ -n "$ledger_issue" ]] && ledger_args+=(--issue "$ledger_issue")
	[[ -n "$ledger_repo" ]] && ledger_args+=(--repo "$ledger_repo")
	[[ -n "$ledger_work_dir" ]] && ledger_args+=(--worktree "$ledger_work_dir")
	[[ -n "${AIDEVOPS_DISPATCH_TIER:-}" ]] && ledger_args+=(--tier "$AIDEVOPS_DISPATCH_TIER")
	[[ -n "${AIDEVOPS_DISPATCH_MODEL:-}" ]] && ledger_args+=(--model "$AIDEVOPS_DISPATCH_MODEL")
	[[ -n "${AIDEVOPS_ATTEMPT_ID:-}" ]] && ledger_args+=(--attempt-id "$AIDEVOPS_ATTEMPT_ID")
	if [[ -n "${AIDEVOPS_ATTEMPT_STATE_ROOT:-}" && -n "${AIDEVOPS_ATTEMPT_STATE_FILE:-}" &&
		-n "${AIDEVOPS_HEADLESS_OUTCOME_FILE:-}" ]]; then
		ledger_args+=(
			--attempt-state-root "$AIDEVOPS_ATTEMPT_STATE_ROOT"
			--attempt-state-file "$AIDEVOPS_ATTEMPT_STATE_FILE"
			--outcome-file "$AIDEVOPS_HEADLESS_OUTCOME_FILE"
		)
	fi

	"$DISPATCH_LEDGER_HELPER" "${ledger_args[@]}" 2>/dev/null || true
	return 0
}

# _update_dispatch_ledger: mark a dispatch as completed or failed (GH#6696).
# Args: $1 = session_key, $2 = status ("completed" or "failed")
_update_dispatch_ledger() {
	local ledger_session_key="$1"
	local ledger_status="$2"

	[[ -x "$DISPATCH_LEDGER_HELPER" ]] || return 0

	local -a ledger_args=("$ledger_status" --session-key "$ledger_session_key")
	[[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" ]] && ledger_args+=(--lease-token "$AIDEVOPS_DISPATCH_LEASE_TOKEN")
	[[ -n "${AIDEVOPS_ATTEMPT_ID:-}" ]] && ledger_args+=(--attempt-id "$AIDEVOPS_ATTEMPT_ID")
	"$DISPATCH_LEDGER_HELPER" "${ledger_args[@]}" 2>/dev/null || true
	return 0
}

_acquire_private_workload_lock() {
	local workload_lock_key="$1"
	local owner_hash=""
	local acquire_result=""
	local existing_raw=""
	local existing_pid=""
	local existing_hash=""
	local takeover_result=""

	[[ "$workload_lock_key" =~ ^private-workload-dir-[a-f0-9]{64}$ ]] || return 1
	owner_hash=$(_compute_argv_hash "$$" 2>/dev/null || printf '')
	[[ "$owner_hash" =~ ^[a-f0-9]{12}$ ]] || return 1

	acquire_result=$(sqlite3_with_timeout "$STATE_DB" \
		"BEGIN IMMEDIATE; INSERT OR IGNORE INTO private_workload_locks (lock_key, owner_pid, owner_argv_hash) VALUES ('${workload_lock_key}', $$, '${owner_hash}'); SELECT changes(); COMMIT;" \
		2>/dev/null) || return 1
	if [[ "$acquire_result" == "1" ]]; then
		return 0
	fi

	existing_raw=$(sqlite3_with_timeout "$STATE_DB" \
		"SELECT owner_pid || '|' || owner_argv_hash FROM private_workload_locks WHERE lock_key = '${workload_lock_key}' LIMIT 1;" \
		2>/dev/null) || return 1
	existing_pid="${existing_raw%%|*}"
	existing_hash="${existing_raw#*|}"
	if [[ ! "$existing_pid" =~ ^[0-9]+$ || ! "$existing_hash" =~ ^[a-f0-9]{12}$ ]]; then
		return 1
	fi
	if [[ "$existing_pid" == "$$" ]] ||
		_is_process_alive_and_matches "$existing_pid" "${FRAMEWORK_PROCESS_PATTERN:-}" "$existing_hash"; then
		print_warning "Duplicate private workload blocked: directory already has an active worker"
		return 1
	fi

	takeover_result=$(sqlite3_with_timeout "$STATE_DB" \
		"BEGIN IMMEDIATE; DELETE FROM private_workload_locks WHERE lock_key = '${workload_lock_key}' AND owner_pid = ${existing_pid} AND owner_argv_hash = '${existing_hash}'; INSERT OR IGNORE INTO private_workload_locks (lock_key, owner_pid, owner_argv_hash) VALUES ('${workload_lock_key}', $$, '${owner_hash}'); SELECT CASE WHEN owner_pid = $$ AND owner_argv_hash = '${owner_hash}' THEN 1 ELSE 0 END FROM private_workload_locks WHERE lock_key = '${workload_lock_key}'; COMMIT;" \
		2>/dev/null) || return 1
	[[ "$takeover_result" == "1" ]] || return 1
	return 0
}

_release_private_workload_lock() {
	local workload_lock_key="$1"

	[[ "$workload_lock_key" =~ ^private-workload-dir-[a-f0-9]{64}$ ]] || return 1
	sqlite3_with_timeout "$STATE_DB" \
		"DELETE FROM private_workload_locks WHERE lock_key = '${workload_lock_key}' AND owner_pid = $$;" \
		>/dev/null 2>&1 || return 1
	return 0
}

# --- Sub-library sourcing (GH#19699) ---
# Failure reporting (Section 11: dispatch claim + fast-fail)
# shellcheck source=./headless-runtime-failure.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-failure.sh"

# --- Section 12: Canary + Version Pin ---

# Module-level variable set by _validate_opencode_binary as a side-effect.
# Callers that need the version string after validation can read this instead
# of re-running "$bin" --version (avoids redundant I/O — GH#21003 finding 2).
_VALIDATE_OC_VERSION=""

CANARY_CACHE_TTL_SECONDS="${CANARY_CACHE_TTL_SECONDS:-1800}"
CANARY_TIMEOUT_SECONDS="${CANARY_TIMEOUT_SECONDS:-180}"
# t2814 (Phase 3, fix #4): Short-lived negative cache. When the canary
# fails, subsequent dispatch attempts within this window short-circuit to
# fail-fast instead of each spending up to CANARY_TIMEOUT_SECONDS on a
# canary that will fail for the same reason (auth token expired, rate
# limit, provider outage). Default 90s — long enough to absorb a typical
# auth/rate-limit blip, short enough to recover quickly when the
# underlying issue clears. The positive cache (1800s default) is
# unaffected; success always wins and clears the negative cache.
CANARY_NEGATIVE_TTL_SECONDS="${CANARY_NEGATIVE_TTL_SECONDS:-90}"

# t2887: Long backoff for STRUCTURAL config errors (wrong binary, missing
# binary, malformed config). Unlike transient API blips, structural errors
# do not self-resolve in 90s — they require either a runner upgrade
# (`aidevops update`) or maintainer intervention. Hammering an issue with
# DISPATCH_CLAIM/CLAIM_RELEASED comment pairs every 90s on a structurally
# broken runner destroys signal in issue threads (~120 spam comments/hour
# on alex-solovyev's runner pre-fix). 1h backoff reduces noise ~40x while
# still allowing recovery within a single pulse-update cycle.
CANARY_CONFIG_ERROR_TTL_SECONDS="${CANARY_CONFIG_ERROR_TTL_SECONDS:-3600}"

# t3558 (GH#22634): CPU/load/saturation is never a dispatch throttle.
# The OS scheduler should arbitrate CPU contention; local RAM/disk capacity,
# auth, provider availability, and runtime health are the meaningful launch
# constraints. Keep this deprecated variable for env compatibility only — it
# is no longer read by the negative-cache TTL logic.
CANARY_OVERLOAD_TTL_SECONDS="${CANARY_OVERLOAD_TTL_SECONDS:-300}"

# t3449: Soft canary failures (timeouts/provider/rate-limit blips) may be
# bypassed by the dispatcher only when there is recent worker evidence. Hard
# failures (auth/runtime/config/local) still block. This window bounds the
# bypass so a stale success cannot mask a real outage indefinitely.
CANARY_SOFT_FAILURE_RECENT_SUCCESS_TTL_SECONDS="${CANARY_SOFT_FAILURE_RECENT_SUCCESS_TTL_SECONDS:-900}"

# t3549/t3558: CPU/load checks are advisory-only. Load average is the wrong
# dispatch signal (counts uninterruptible-IO waits, inflates while CPU sits
# idle), and even real CPU saturation is not a useful launch blocker on a
# RAM-sufficient local runner. The canary tests runtime/model health only.
#
# CANARY_SATURATION_WINDOW_SECONDS / CANARY_SATURATION_PERCENT — deprecated
# env compatibility for the advisory cpu-saturation-helper.sh. The canary
# and dispatch path no longer read these values.
CANARY_SATURATION_WINDOW_SECONDS="${CANARY_SATURATION_WINDOW_SECONDS:-120}"
CANARY_SATURATION_PERCENT="${CANARY_SATURATION_PERCENT:-98}"

# t3549/t3558 (DEPRECATED): kept for env compatibility. CPU/load/saturation
# no longer affects canary preflight, classification, or dispatch throttling.
# Remove from any user shell profile that still exports it.
CANARY_OVERLOAD_LOAD_MULTIPLIER="${CANARY_OVERLOAD_LOAD_MULTIPLIER:-4}"

_headless_opencode_profile_is_v2() {
	# Explicit env wins; otherwise resolve effective profile (falling back from
	# unconfigured default V2 to V1 when headless-runtime-profile.sh is loaded, GH#42428).
	if [[ -n "${AIDEVOPS_OPENCODE_PROFILE:-}" ]]; then
		[[ "$AIDEVOPS_OPENCODE_PROFILE" == "v2" ]] && return 0
		return 1
	fi
	if declare -F _headless_resolve_effective_opencode_profile >/dev/null 2>&1; then
		_headless_resolve_effective_opencode_profile
		[[ "${_HEADLESS_EFFECTIVE_OPENCODE_PROFILE:-v1}" == "v2" ]] && return 0
		return 1
	fi
	if [[ -z "${_HEADLESS_OPENCODE_DEFAULT_PROFILE:-}" ]]; then
		if declare -F aidevops_opencode_profile_id >/dev/null 2>&1; then
			_HEADLESS_OPENCODE_DEFAULT_PROFILE=$(aidevops_opencode_profile_id 2>/dev/null) || _HEADLESS_OPENCODE_DEFAULT_PROFILE="v1"
		fi
		_HEADLESS_OPENCODE_DEFAULT_PROFILE="${_HEADLESS_OPENCODE_DEFAULT_PROFILE:-v1}"
	fi
	[[ "$_HEADLESS_OPENCODE_DEFAULT_PROFILE" == "v2" ]] && return 0
	return 1
}

_headless_opencode_binary_name() {
	if _headless_opencode_profile_is_v2; then
		printf '%s' "opencode2"
	else
		printf '%s' "opencode"
	fi
	return 0
}

#######################################
# t2887: Validate that an opencode binary path is the real anomalyco/opencode.
#
# Distinguishes anomalyco/opencode (the intended runtime) from anthropic's
# `claude` CLI (`@anthropic-ai/claude-code`), which workers may have on
# PATH and which the canary cannot use because it does not accept
# opencode's `-m` flag.
#
# Signatures observed in the wild:
#   anomalyco/opencode --version  -> "1.14.25"          (semver only)
#   anthropic/claude --version    -> "2.1.120 (Claude Code)"
#
# Returns:
#   0 = valid anomalyco/opencode (semver-shaped, no Claude Code marker, major <= 1)
#   1 = wrong binary (Claude Code marker OR major version >= 2)
#   2 = missing or unrunnable binary
# Side-effect: sets _VALIDATE_OC_VERSION to normalized semver (GH#21003).
#######################################
_validate_opencode_binary() {
	local bin="${1:-}"
	local expected_major=1
	_headless_opencode_profile_is_v2 && expected_major=2
	# GH#21505: clear side-effect variable first so callers never see a stale
	# version from a previous successful call when this invocation returns early.
	_VALIDATE_OC_VERSION=""
	[[ -n "$bin" ]] || return 2
	command -v "$bin" >/dev/null 2>&1 || return 2

	local version_output
	version_output=$("$bin" --version 2>/dev/null || echo "")
	[[ -n "$version_output" ]] || return 2

	# Anthropic claude CLI signature -- highest-confidence rejection
	[[ "$version_output" == *"(Claude Code)"* ]] && return 1

	# V1 prints bare semver while V2 prefixes it with "opencode v".
	local semantic_version=""
	if [[ "$version_output" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
		semantic_version="${BASH_REMATCH[1]}"
	else
		return 1
	fi
	# Expose normalized semver so exact-version checks work for both V1's bare
	# output and V2's `opencode vX.Y.Z` prefix.
	_VALIDATE_OC_VERSION="$semantic_version"
	# GH#21003: Extract major version as integer for robust comparison.
	local major="${semantic_version%%.*}"
	[[ "$major" =~ ^[0-9]+$ ]] || return 1
	[[ "$major" -eq "$expected_major" ]] || return 1

	return 0
}

_headless_runtime_is_linux() {
	local platform="${AIDEVOPS_TEST_UNAME_S:-}"
	if [[ -z "$platform" ]]; then
		platform=$(uname -s 2>/dev/null || true)
	fi
	[[ "$platform" == "Linux" ]] && return 0
	return 1
}

_opencode_fixed_candidate_paths() {
	local binary_name=""
	binary_name=$(_headless_opencode_binary_name)
	local fixed_candidates=(
		"/opt/homebrew/bin/${binary_name}"
		"/usr/local/bin/${binary_name}"
		"${HOME}/.local/bin/${binary_name}"
		"${HOME}/.opencode/bin/${binary_name}"
	)
	if _headless_runtime_is_linux; then
		fixed_candidates+=("/snap/bin/${binary_name}")
	fi
	printf '%s\n' "${fixed_candidates[@]}"
	return 0
}

_opencode_fixed_candidate_dirs_for_warning() {
	local fixed_candidate_dirs="/opt/homebrew/bin, /usr/local/bin, ~/.local/bin, ~/.opencode/bin"
	if _headless_runtime_is_linux; then
		fixed_candidate_dirs="${fixed_candidate_dirs}, /snap/bin"
	fi
	printf '%s' "$fixed_candidate_dirs"
	return 0
}

#######################################
# t2887/t2954: Search common installation paths for a real anomalyco/opencode
# binary. Used as a self-heal when $OPENCODE_BIN_DEFAULT resolves to the
# wrong binary (alex-solovyev's runner: `opencode` first on PATH returned
# claude CLI). Echoes the first candidate that passes _validate_opencode_binary;
# returns 0 on success, 1 if no valid binary found. Caller plumbs the result
# through (export OPENCODE_BIN, set local _effective_opencode_bin) since
# $OPENCODE_BIN_DEFAULT is `readonly`.
#
# t2954 (Apr 2026): Node version manager paths (nvm, volta, fnm) added.
# nvm is overwhelmingly the most common Node manager on Linux; the
# absence of nvm here mirrored the gap in .agents/scripts/setup/modules/schedulers.sh
# and silently broke dispatch for ~9 days on alex-solovyev's runner
# every time the persisted scheduler-runtime-bin file got dropped or
# the canary fired against a freshly missing binary.
#######################################
_find_alternative_opencode_binary() {
	# Fixed install paths (Homebrew, npm-global, Snap, etc.).
	local candidate
	local binary_name=""
	binary_name=$(_headless_opencode_binary_name)
	while IFS= read -r candidate; do
		if [[ -x "$candidate" ]] && _validate_opencode_binary "$candidate"; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done < <(_opencode_fixed_candidate_paths)

	# t2954: Node version manager sweep (nvm, volta, fnm). Newest version
	# wins (sort -rV) so users on multiple Node versions get the most-
	# recent opencode build by default.
	local nvm_root version_dir
	for nvm_root in \
		"${HOME}/.nvm/versions/node" \
		"${HOME}/.volta/tools/image/node" \
		"${HOME}/.local/share/fnm/node-versions"; do
		[[ -d "$nvm_root" ]] || continue
		while IFS= read -r version_dir; do
			# nvm + volta: <ver>/bin/<binary>; fnm: <ver>/installation/bin/<binary>
			for candidate in \
				"$version_dir/bin/${binary_name}" \
				"$version_dir/installation/bin/${binary_name}"; do
				if [[ -x "$candidate" ]] && _validate_opencode_binary "$candidate"; then
					printf '%s\n' "$candidate"
					return 0
				fi
			done
		done < <(find "$nvm_root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -rV)
	done

	return 1
}

#######################################
# Resolve the native OpenCode executable from an isolated npm prefix.
#######################################
_resolve_headless_opencode_install_binary() {
	local install_root="$1"
	local expected_version="${2:-}"
	local binary_name=""
	binary_name=$(_headless_opencode_binary_name)
	local package_binary="$install_root/node_modules/.bin/${binary_name}"
	if [[ -x "$package_binary" ]] && _validate_opencode_binary "$package_binary" &&
		[[ -z "$expected_version" || "${_VALIDATE_OC_VERSION#v}" == "$expected_version" ]]; then
		printf '%s\n' "$package_binary"
		return 0
	fi
	local machine_arch="${AIDEVOPS_TEST_UNAME_M:-}"
	if [[ -z "$machine_arch" ]]; then
		machine_arch=$(uname -m 2>/dev/null || true)
	fi
	local package_arch=""
	case "$machine_arch" in
	x86_64 | amd64) package_arch="x64" ;;
	aarch64 | arm64) package_arch="arm64" ;;
	*) return 1 ;;
	esac

	local base="opencode-linux-${package_arch}"
	local suffix_baseline="-baseline"
	local suffix_musl="-musl"
	local suffix_baseline_musl="-baseline-musl"
	local suffixes=("")
	local has_avx2=1
	if [[ "$package_arch" == "x64" ]] && ! grep -qE '(^|[[:space:]])avx2([[:space:]]|$)' /proc/cpuinfo 2>/dev/null; then
		has_avx2=0
		suffixes=("$suffix_baseline" "")
	fi
	# Here-string: piping into grep -q races SIGPIPE under pipefail (SC2337, GH#41380).
	if grep -qi musl <<<"$(ldd --version 2>&1)"; then
		if [[ "$package_arch" == "x64" ]]; then
			if [[ "$has_avx2" -eq 1 ]]; then
				suffixes=("$suffix_musl" "$suffix_baseline_musl" "" "$suffix_baseline")
			else
				suffixes=("$suffix_baseline_musl" "$suffix_musl" "$suffix_baseline" "")
			fi
		else
			suffixes=("$suffix_musl" "")
		fi
	fi

	local suffix=""
	for suffix in "${suffixes[@]}"; do
		local binary="$install_root/node_modules/${base}${suffix}/bin/opencode"
		if [[ -x "$binary" ]] && _validate_opencode_binary "$binary" &&
			[[ -z "$expected_version" || "${_VALIDATE_OC_VERSION#v}" == "$expected_version" ]]; then
			printf '%s\n' "$binary"
			return 0
		fi
	done
	return 1
}

#######################################
# Install an exact OpenCode release into an isolated, versioned prefix and
# publish it atomically. The runtime uses the normal HOME only after install so
# existing provider authentication remains available to workers.
#######################################
_provision_headless_opencode_runtime() {
	local pin="$1"
	local package="opencode-ai"
	_headless_opencode_profile_is_v2 && package="@opencode/cli"
	local runtime_root="${STATE_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}/opencode-runtimes"
	local install_root="$runtime_root/$pin"
	local existing_bin=""
	if existing_bin=$(_resolve_headless_opencode_install_binary "$install_root" "$pin" 2>/dev/null) &&
		_validate_opencode_binary "$existing_bin" && [[ "${_VALIDATE_OC_VERSION#v}" == "$pin" ]]; then
		HEADLESS_OPENCODE_BIN="$existing_bin"
		return 0
	fi

	command -v npm >/dev/null 2>&1 || {
		print_error "Cannot provision pinned OpenCode ${pin}: npm is unavailable"
		return 1
	}
	mkdir -p "$runtime_root" || return 1
	local temp_root="$runtime_root/.${pin}.install.$$"
	local isolated_home="$temp_root/home"
	local isolated_cache="$temp_root/cache"
	local -a install_args=(install --no-audit --no-fund --prefix "$temp_root/prefix")
	# OpenCode V2 installs its platform executable in postinstall. This exact,
	# pinned package is contained in a disposable isolated prefix; V1 retains
	# the established script-free installation path.
	if ! _headless_opencode_profile_is_v2; then
		install_args=(install --ignore-scripts --no-audit --no-fund --prefix "$temp_root/prefix")
	fi
	mkdir -p "$temp_root/prefix" "$isolated_home" "$isolated_cache" || return 1
	if ! env -i HOME="$isolated_home" PATH="$PATH" \
		GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
		npm_config_userconfig=/dev/null npm_config_cache="$isolated_cache" \
		npm "${install_args[@]}" \
		"${package}@${pin}" >/dev/null 2>&1; then
		print_error "Failed to provision isolated OpenCode ${pin}; general installation was not changed"
		rm -rf "$temp_root"
		return 1
	fi
	local candidate_bin=""
	if ! candidate_bin=$(_resolve_headless_opencode_install_binary "$temp_root/prefix" "$pin") ||
		! _validate_opencode_binary "$candidate_bin" || [[ "${_VALIDATE_OC_VERSION#v}" != "$pin" ]]; then
		print_error "Isolated OpenCode ${pin} failed exact-version verification (subtype=no-compatible-install-binary)"
		rm -rf "$temp_root"
		return 1
	fi

	local stale_root="$runtime_root/.${pin}.stale.$$"
	if [[ -e "$install_root" ]]; then
		mv "$install_root" "$stale_root" || {
			rm -rf "$temp_root"
			return 1
		}
	fi
	if ! mv "$temp_root/prefix" "$install_root"; then
		[[ ! -e "$stale_root" ]] || mv "$stale_root" "$install_root" 2>/dev/null || true
		rm -rf "$temp_root"
		return 1
	fi
	rm -rf "$temp_root" "$stale_root"
	HEADLESS_OPENCODE_BIN=$(_resolve_headless_opencode_install_binary "$install_root" "$pin") || return 1
	print_info "OpenCode headless runtime ready at pinned version ${pin}"
	return 0
}

_clear_stale_opencode_pin_repair_lock() {
	local repair_lock_dir="$1"
	local pin="$2"
	local runtime_root="$3"
	local installer_pid=""
	local install_root=""
	local live_installer=0

	if [[ ! -d "$repair_lock_dir" ]]; then
		return 1
	fi
	for install_root in "$runtime_root"/."$pin".install.*; do
		[[ -e "$install_root" ]] || continue
		installer_pid="${install_root##*.install.}"
		if [[ "$installer_pid" =~ ^[0-9]+$ ]] && kill -0 "$installer_pid" 2>/dev/null; then
			live_installer=1
			continue
		fi
		rm -rf "$install_root"
	done
	if [[ "$live_installer" -eq 1 ]]; then
		return 1
	fi
	if rmdir "$repair_lock_dir" 2>/dev/null; then
		return 0
	fi
	return 1
}

#######################################
# Snapshot of live process command lines plus (on Linux) executable targets
# inside a runtime root, one per line. Returns 1 when the process table cannot
# be read, so callers fail closed and remove nothing (GH#43275).
#######################################
_opencode_runtime_process_snapshot() {
	local runtime_root="$1"
	local listing=""
	listing=$(ps -axo args= 2>/dev/null) || return 1
	[[ -n "$listing" ]] || return 1
	printf '%s\n' "$listing"
	# A binary started through PATH lookup has no runtime path in its args;
	# match executable links instead. One find call bounds the /proc scan.
	if [[ -d /proc/self ]]; then
		local exe_link=""
		while IFS= read -r exe_link; do
			[[ -n "$exe_link" ]] && readlink "$exe_link" 2>/dev/null
		done < <(find /proc/[0-9]*/exe -maxdepth 0 -lname "${runtime_root}/*" 2>/dev/null)
	fi
	return 0
}

# Returns 0 when any process in the snapshot runs from the directory.
_opencode_runtime_dir_in_use() {
	local dir="$1"
	local snapshot="$2"
	local physical=""
	[[ "$snapshot" == *"$dir/"* ]] && return 0
	physical=$(cd "$dir" 2>/dev/null && pwd -P) || physical=""
	[[ -n "$physical" && "$snapshot" == *"$physical/"* ]] && return 0
	return 1
}

# Prints, one per line, the version names to keep: the newest KEEP versions
# of each major line among the arguments (numeric major.minor.patch order).
_opencode_runtime_newest_per_major() {
	local keep="$1"
	shift
	[[ "$#" -gt 0 ]] || return 0
	printf '%s\n' "$@" | sort -t. -k1,1nr -k2,2nr -k3,3nr |
		awk -F. -v keep="$keep" '{ if (++seen[$1] <= keep) print }'
	return 0
}

# Removes (or previews) one prune candidate. Prints one report line.
_opencode_runtime_prune_one() {
	local path="$1"
	local label="$2"
	local apply="$3"
	local snapshot="$4"
	local size_kb=""
	if _opencode_runtime_dir_in_use "$path" "$snapshot"; then
		printf '  skip   %s (%s; live process running from it)\n' "${path##*/}" "$label"
		_OC_RUNTIME_PRUNE_SKIPPED=$((_OC_RUNTIME_PRUNE_SKIPPED + 1))
		return 0
	fi
	size_kb=$(du -sk "$path" 2>/dev/null | awk 'NR==1 { print $1 }') || size_kb=""
	[[ "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
	if [[ "$apply" -ne 1 ]]; then
		printf '  would remove %s (%s, %s KiB)\n' "${path##*/}" "$label" "$size_kb"
	elif rm -rf "$path" && [[ ! -e "$path" ]]; then
		printf '  removed %s (%s, %s KiB)\n' "${path##*/}" "$label" "$size_kb"
	else
		printf '  failed %s (%s)\n' "${path##*/}" "$label"
		_OC_RUNTIME_PRUNE_FAILED=$((_OC_RUNTIME_PRUNE_FAILED + 1))
		return 0
	fi
	_OC_RUNTIME_PRUNE_COUNT=$((_OC_RUNTIME_PRUNE_COUNT + 1))
	_OC_RUNTIME_PRUNE_KB=$((_OC_RUNTIME_PRUNE_KB + size_kb))
	return 0
}

# Prints the protected (always-kept) versions: active V1/V2 pins plus extras.
_opencode_runtime_protected_versions() {
	local version=""
	for version in "${OPENCODE_PINNED_VERSION:-}" "${OPENCODE_V2_PINNED_VERSION:-}" "$@"; do
		[[ -n "$version" && "$version" != "latest" ]] && printf '%s\n' "$version"
	done
	return 0
}

# Collects prune candidates into _OC_RUNTIME_CANDIDATES as "path<TAB>label".
_opencode_runtime_collect_candidates() {
	local runtime_root="$1"
	local keep="$2"
	local protected="$3"
	local entry="" name="" pid=""
	local -a versions=()
	_OC_RUNTIME_CANDIDATES=()
	for entry in "$runtime_root"/*; do
		name="${entry##*/}"
		[[ -d "$entry" && ! -L "$entry" ]] || continue
		[[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] || continue
		versions+=("$name")
	done
	local kept=""
	kept=$(_opencode_runtime_newest_per_major "$keep" ${versions[@]+"${versions[@]}"})
	for name in ${versions[@]+"${versions[@]}"}; do
		if grep -qxF -- "$name" <<<"$protected"$'\n'"$kept"; then
			_OC_RUNTIME_PRUNE_KEPT=$((_OC_RUNTIME_PRUNE_KEPT + 1))
			continue
		fi
		_OC_RUNTIME_CANDIDATES+=("$runtime_root/$name"$'\t'"superseded")
	done
	# Interrupted install/publish staging left by a dead provisioning process.
	for entry in "$runtime_root"/.*.install.* "$runtime_root"/.*.stale.*; do
		[[ -d "$entry" && ! -L "$entry" ]] || continue
		pid="${entry##*.}"
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		if kill -0 "$pid" 2>/dev/null; then
			printf '  skip   %s (installer PID %s is live)\n' "${entry##*/}" "$pid"
			_OC_RUNTIME_PRUNE_SKIPPED=$((_OC_RUNTIME_PRUNE_SKIPPED + 1))
			continue
		fi
		_OC_RUNTIME_CANDIDATES+=("$entry"$'\t'"dead-PID staging")
	done
	return 0
}

#######################################
# Prune superseded pinned OpenCode runtime prefixes (GH#43275).
# Each pin upgrade publishes opencode-runtimes/<version> and leaves the old
# prefix behind. Keeps the active V1/V2 pins, every --protect version and the
# newest N versions per major line (AIDEVOPS_HEADLESS_OPENCODE_RUNTIMES_KEEP,
# default 1). Other version directories and dead-PID .install/.stale staging
# are removed only when no live process runs from them; an unreadable process
# table removes nothing. Preview by default.
# Usage: prune_superseded_opencode_runtimes [--dry-run|--apply] [--lock]
#        [--protect VERSION]... [--keep N] [--runtime-root DIR]
# --lock takes the provisioning repair lock (skip when held); callers that
# already hold it, such as _enforce_opencode_version_pin, omit it.
#######################################
prune_superseded_opencode_runtimes() {
	local apply=0 take_lock=0
	local keep="${AIDEVOPS_HEADLESS_OPENCODE_RUNTIMES_KEEP:-1}"
	local runtime_root="${STATE_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}/opencode-runtimes"
	local -a extra_protect=()
	while [[ "$#" -gt 0 ]]; do
		local option="$1"
		case "$option" in
		--apply) apply=1 ;;
		--dry-run) apply=0 ;;
		--lock) take_lock=1 ;;
		--protect) extra_protect+=("${2:-}"); shift ;;
		--keep) keep="${2:-}"; shift ;;
		--runtime-root) runtime_root="${2:-}"; shift ;;
		*) print_error "prune_superseded_opencode_runtimes: unknown option $option"; return 1 ;;
		esac
		shift
	done
	[[ "$keep" =~ ^[0-9]+$ ]] || { print_error "Invalid runtime keep count: $keep"; return 1; }
	[[ -n "$runtime_root" ]] || return 1
	if [[ ! -d "$runtime_root" ]]; then
		printf 'OpenCode headless runtimes: none at %s\n' "$runtime_root"
		return 0
	fi
	local lock_dir="${runtime_root%/*}/opencode-pin-repair.lock"
	if [[ "$apply" -eq 1 && "$take_lock" -eq 1 ]] && ! mkdir "$lock_dir" 2>/dev/null; then
		printf 'OpenCode headless runtimes: provisioning lock held; skipped this pass\n'
		return 0
	fi
	local rc=0
	_prune_superseded_opencode_runtimes_locked "$runtime_root" "$keep" "$apply" ${extra_protect[@]+"${extra_protect[@]}"} || rc=$?
	[[ "$apply" -eq 1 && "$take_lock" -eq 1 ]] && rmdir "$lock_dir" 2>/dev/null
	return "$rc"
}

_prune_superseded_opencode_runtimes_locked() {
	local runtime_root="$1"
	local keep="$2"
	local apply="$3"
	shift 3
	local protected="" snapshot="" candidate=""
	_OC_RUNTIME_PRUNE_COUNT=0 _OC_RUNTIME_PRUNE_KB=0 _OC_RUNTIME_PRUNE_KEPT=0
	_OC_RUNTIME_PRUNE_SKIPPED=0 _OC_RUNTIME_PRUNE_FAILED=0
	protected=$(_opencode_runtime_protected_versions "$@")
	_opencode_runtime_collect_candidates "$runtime_root" "$keep" "$protected"
	if [[ "${#_OC_RUNTIME_CANDIDATES[@]}" -gt 0 ]]; then
		if ! snapshot=$(_opencode_runtime_process_snapshot "$runtime_root"); then
			printf 'OpenCode headless runtimes: process table unavailable; removed nothing\n'
			return 0
		fi
		for candidate in "${_OC_RUNTIME_CANDIDATES[@]}"; do
			_opencode_runtime_prune_one "${candidate%%$'\t'*}" "${candidate#*$'\t'}" "$apply" "$snapshot"
		done
	fi
	local verb="removable"
	[[ "$apply" -eq 1 ]] && verb="removed"
	printf 'OpenCode headless runtimes: kept %d, %s %d (%d KiB), skipped %d (keep newest %d per major plus pins: %s)\n' \
		"$_OC_RUNTIME_PRUNE_KEPT" "$verb" "$_OC_RUNTIME_PRUNE_COUNT" "$_OC_RUNTIME_PRUNE_KB" \
		"$_OC_RUNTIME_PRUNE_SKIPPED" "$keep" "$(printf '%s' "$protected" | tr '\n' ' ' | sed 's/ $//')"
	[[ "$_OC_RUNTIME_PRUNE_FAILED" -eq 0 ]] || return 1
	return 0
}

#######################################
# Version guard -- bind affected worker launches to an isolated exact-version
# OpenCode runtime. General/interactive installs remain free to track latest.
#######################################
_enforce_opencode_version_pin() {
	local pin="${OPENCODE_PINNED_VERSION:-}"
	if _headless_opencode_profile_is_v2; then
		pin="${OPENCODE_V2_PINNED_VERSION:-latest}"
	fi
	# No pin or pin is "latest" -> nothing to enforce
	if [[ -z "$pin" || "$pin" == "latest" ]]; then
		HEADLESS_OPENCODE_BIN="$OPENCODE_BIN_DEFAULT"
		return 0
	fi
	# The scheduled compatibility evaluator must exercise its isolated candidate,
	# not repair it back to the current pin before the canary starts.
	if [[ "${AIDEVOPS_OPENCODE_PIN_CANDIDATE_EVALUATION:-0}" == "1" ]]; then
		HEADLESS_OPENCODE_BIN="$OPENCODE_BIN_DEFAULT"
		return 0
	fi
	local pin_platform="${AIDEVOPS_OPENCODE_PIN_PLATFORM_OVERRIDE:-$(uname -s 2>/dev/null || printf 'unknown')}"
	if ! aidevops_opencode_pin_applies "$pin_platform" "headless"; then
		HEADLESS_OPENCODE_BIN="$OPENCODE_BIN_DEFAULT"
		return 0
	fi

	# Multiple Pulse candidates can hit the canary at once. Serialize isolated
	# provisioning so workers never race while publishing the pinned runtime.
	local repair_lock_base="${STATE_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
	local repair_lock_dir="${repair_lock_base}/opencode-pin-repair.lock"
	local runtime_root="${repair_lock_base}/opencode-runtimes"
	local repair_lock_wait_limit="${AIDEVOPS_OPENCODE_PIN_REPAIR_LOCK_WAIT_LIMIT:-30}"
	mkdir -p "$repair_lock_base" 2>/dev/null || true
	local repair_lock_acquired=0
	local repair_lock_waited=0
	while ! mkdir "$repair_lock_dir" 2>/dev/null; do
		if [[ "$repair_lock_waited" -ge "$repair_lock_wait_limit" ]]; then
			if _clear_stale_opencode_pin_repair_lock "$repair_lock_dir" "$pin" "$runtime_root"; then
				repair_lock_waited=0
				continue
			fi
			print_error "Timed out waiting for OpenCode ${pin} repair lock -- refusing headless launch"
			return 1
		fi
		sleep 1
		repair_lock_waited=$((repair_lock_waited + 1))
	done
	repair_lock_acquired=1

	if ! _provision_headless_opencode_runtime "$pin"; then
		print_error "OpenCode ${pin} isolated runtime provisioning failed -- refusing headless launch"
		[[ "$repair_lock_acquired" -eq 0 ]] || rmdir "$repair_lock_dir" 2>/dev/null || true
		return 1
	fi
	# Bound opencode-runtimes/ growth across pin upgrades while the repair lock
	# is held; in-use prefixes are skipped and retried next launch (GH#43275).
	if [[ "${AIDEVOPS_HEADLESS_OPENCODE_RUNTIMES_PRUNE:-1}" != "0" ]]; then
		prune_superseded_opencode_runtimes --apply --protect "$pin" --runtime-root "$runtime_root" >/dev/null 2>&1 || true
	fi
	rmdir "$repair_lock_dir" 2>/dev/null || true
	return 0
}

# Canary health probes + cache (GH#33448); preserve the original source order.
# shellcheck source=./headless-runtime-canary.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-canary.sh"

# --- Sub-library sourcing (GH#19699) ---
# Model choice + cmd builders (Sections 13-14)
# shellcheck source=./headless-runtime-model.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-model.sh"
