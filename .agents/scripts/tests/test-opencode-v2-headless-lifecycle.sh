#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for OpenCode 2 (session_v2 / session_message) headless
# worker DB merge/seed/replay, failure classification, watchdogs, and
# pulse-cleanup orphan detection.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."

if ! command -v sqlite3 >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
	printf 'SKIP: sqlite3 or python3 not available\n'
	exit 0
fi

PASS=0
FAIL=0

_pass() {
	PASS=$((PASS + 1))
	printf '  PASS: %s\n' "$1"
	return 0
}

_fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL: %s\n' "$1" >&2
	return 0
}

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

_seed_v2_worker_db() {
	local db="$1"
	local sid="$2"
	local title="$3"
	local now_ms=$(($(date +%s) * 1000))
	mkdir -p "${db%/*}"
	sqlite3 "$db" <<SQL
CREATE TABLE project (id text PRIMARY KEY, worktree text NOT NULL, name text, time_created integer NOT NULL, time_updated integer NOT NULL, sandboxes text NOT NULL);
CREATE TABLE session_v2 (
  id text PRIMARY KEY,
  project_id text NOT NULL,
  parent_id text,
  slug text NOT NULL,
  directory text NOT NULL,
  title text NOT NULL,
  version text NOT NULL,
  cost real NOT NULL DEFAULT 0,
  tokens_input integer NOT NULL DEFAULT 0,
  tokens_output integer NOT NULL DEFAULT 0,
  tokens_reasoning integer NOT NULL DEFAULT 0,
  tokens_cache_read integer NOT NULL DEFAULT 0,
  tokens_cache_write integer NOT NULL DEFAULT 0,
  time_created integer NOT NULL,
  time_updated integer NOT NULL
);
CREATE TABLE session_message (
  id text PRIMARY KEY,
  session_id text NOT NULL,
  type text NOT NULL,
  seq integer NOT NULL,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  data text NOT NULL
);
CREATE TABLE event_sequence (aggregate_id text PRIMARY KEY, seq integer NOT NULL);
CREATE TABLE event (id text PRIMARY KEY, aggregate_id text NOT NULL, seq integer NOT NULL, type text NOT NULL, data text NOT NULL, created integer DEFAULT 0 NOT NULL);

INSERT INTO project VALUES ('proj_w', '/repo/worktree', 'Worktree', ${now_ms}, ${now_ms}, '[]');
INSERT INTO session_v2 VALUES ('${sid}', 'proj_w', NULL, 'w1', '/repo/worktree', '${title}', '2.4.6', 0.12, 120, 45, 10, 30, 5, ${now_ms}, ${now_ms});
INSERT INTO session_message VALUES ('m_u1', '${sid}', 'user', 1, ${now_ms}, ${now_ms}, '{"text":"Implement fix"}');
INSERT INTO session_message VALUES ('m_a1', '${sid}', 'assistant', 2, ${now_ms}, ${now_ms}, '{"model":{"providerID":"openai","id":"gpt-5.4"},"tokens":{"input":120,"output":45,"reasoning":10,"cache":{"read":30,"write":5}},"cost":0.12,"finish":"stop","content":[{"type":"tool","id":"t1","name":"bash","state":{"status":"completed","input":{"command":"pytest"},"output":"ok"}},{"type":"text","text":"Done"}]}');
INSERT INTO event_sequence VALUES ('${sid}', 1);
INSERT INTO event VALUES ('e1', '${sid}', 1, 'session.updated', '{}', ${now_ms});
SQL
	return 0
}

# 1. worker_lifecycle_resolve_session.py and worker_lifecycle_count_messages.py on pure V2 DB
V2_DB="${SANDBOX}/worker/opencode/opencode.db"
_seed_v2_worker_db "$V2_DB" "ses_v2_worker_1" "t9999: V2 worker test"
resolved=$(DB_PATH="$V2_DB" TITLE="t9999: V2 worker" python3 "${SCRIPTS_DIR}/worker_lifecycle_resolve_session.py")
if [[ "$resolved" == "ses_v2_worker_1" ]]; then
	_pass "worker_lifecycle_resolve_session.py resolves session_v2"
else
	_fail "worker_lifecycle_resolve_session.py mismatch: '$resolved'"
fi

msg_count=$(DB_PATH="$V2_DB" MODE="recent" MATCH="t9999: V2 worker" WINDOW=600 python3 "${SCRIPTS_DIR}/worker_lifecycle_count_messages.py")
if [[ "$msg_count" == "2" ]]; then
	_pass "worker_lifecycle_count_messages.py counts recent session_message rows"
else
	_fail "worker_lifecycle_count_messages.py mismatch: '$msg_count'"
fi

# 2. worker-watchdog-checks.sh reads recent V2 session_message activity
# shellcheck source=../worker-watchdog-checks.sh
source "${SCRIPTS_DIR}/worker-watchdog-checks.sh"
_opencode_db_path() {
	printf '%s\n' "$V2_DB"
	return 0
}
_resolve_session_id_from_cmd() {
	printf 'ses_v2_worker_1\n'
	return 0
}
WORKER_PROGRESS_TIMEOUT=600
wd_active=$(_stall_has_recent_session_activity "opencode2 run --title test")
if [[ "$wd_active" == "true" ]]; then
	_pass "worker-watchdog-checks.sh detects recent V2 session_message activity"
else
	_fail "worker-watchdog-checks.sh mismatch: '$wd_active'"
fi

# 3. worker-activity-watchdog.sh detects V2 running tool deadline and part activity
# shellcheck source=../worker-activity-watchdog.sh
source "${SCRIPTS_DIR}/worker-activity-watchdog.sh"
now_s=$(date +%s)
now_ms=$((now_s * 1000))
sqlite3 "$V2_DB" "INSERT INTO session_message VALUES ('m_run', 'ses_v2_worker_1', 'assistant', 3, ${now_ms}, ${now_ms}, '{\"content\":[{\"type\":\"tool\",\"id\":\"t_run\",\"name\":\"bash\",\"state\":{\"status\":\"running\",\"input\":{\"command\":\"sleep 5\",\"timeout\":180000},\"time\":{\"start\":${now_ms}}}}]}');"
WORKER_DB="$V2_DB"
DB_ACTIVITY_WINDOW=120
_MONITOR_START_EPOCH=$((now_s - 5))
if _watchdog_db_part_activity && [[ "$_MONITOR_DB_ACTIVITY_AGE" =~ ^[0-9]+$ ]]; then
	_pass "worker-activity-watchdog.sh detects recent V2 session_message activity (age=${_MONITOR_DB_ACTIVITY_AGE}s)"
else
	_fail "worker-activity-watchdog.sh part activity failed (age='${_MONITOR_DB_ACTIVITY_AGE:-}')"
fi
if _watchdog_inflight_tool_deadline && [[ "$_MONITOR_INFLIGHT_DEADLINE" =~ ^[0-9]+$ && "$_MONITOR_INFLIGHT_DEADLINE" -gt "$now_s" ]]; then
	_pass "worker-activity-watchdog.sh reads V2 in-flight tool deadline (${_MONITOR_INFLIGHT_DEADLINE})"
else
	_fail "worker-activity-watchdog.sh in-flight tool deadline failed ('${_MONITOR_INFLIGHT_DEADLINE:-}')"
fi

# 4. headless-runtime-failure.sh V2 activity count and lifecycle refusal check
# shellcheck source=../headless-runtime-failure.sh
source "${SCRIPTS_DIR}/headless-runtime-failure.sh"
act_cnt=$(_hrff_attempt_activity_count "$V2_DB" 1 "ses_v2_worker_1")
if [[ "$act_cnt" -ge 2 ]]; then
	_pass "headless-runtime-failure.sh counts V2 attempt activity ($act_cnt)"
else
	_fail "headless-runtime-failure.sh V2 activity count mismatch: '$act_cnt'"
fi
mkdir -p "${SANDBOX}/fake-home/.aidevops/logs/lifecycle-admission"
if ! HOME="${SANDBOX}/fake-home" _WORKER_ISOLATED_DB_PATH="$V2_DB" _hrff_lifecycle_refusal_only "ses_v2_worker_1"; then
	_pass "headless-runtime-failure.sh recognises completed V2 tool calls (not refusal-only)"
else
	_fail "headless-runtime-failure.sh misclassified completed V2 tool session as refusal-only"
fi

# 5. headless-runtime-database.sh V2 merge + seed + shared DB routing
export HOME="${SANDBOX}/fake-home"
# Dispatch-context variables set by a worker/dispatcher session leak into the
# fixtures (e.g. runner-health keys); tests derive them from their own inputs.
unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH
export AIDEVOPS_HEADLESS_RUNTIME_DIR="${SANDBOX}/headless-state"
export AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-runtime"
export AIDEVOPS_OPENCODE_PROFILE="v2"
mkdir -p "${HOME}/.local/share/opencode" "${AIDEVOPS_HEADLESS_RUNTIME_DIR}" "${AIDEVOPS_OPENCODE_V2_ROOT}/data/opencode"

# Source headless-runtime-helper.sh functions cleanly in a subshell test
SHARED_V2_DB="${AIDEVOPS_OPENCODE_V2_ROOT}/data/opencode/opencode.db"
WORKER_DATA_DIR="${SANDBOX}/isolated-worker-data"
WORKER_DB="${WORKER_DATA_DIR}/opencode/opencode.db"
_seed_v2_worker_db "$WORKER_DB" "ses_v2_merge_1" "Merge V2 worker"
sqlite3 "$WORKER_DB" .schema | sqlite3 "$SHARED_V2_DB"

merge_check=$(bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	shared=$(_headless_shared_opencode_db)
	[[ "$shared" == "'"${SHARED_V2_DB}"'" ]] || { echo "wrong-shared:$shared"; exit 1; }
	_merge_worker_db "'"${WORKER_DATA_DIR}"'"
	SEED_DIR="'"${SANDBOX}"'/seeded-worker"
	mkdir -p "${SEED_DIR}/opencode"
	sqlite3 "'"${SHARED_V2_DB}"'" .schema | sqlite3 "${SEED_DIR}/opencode/opencode.db"
	_seed_worker_db_session_context "$SEED_DIR" "ses_v2_merge_1"
	echo "shared=$(sqlite3 "'"${SHARED_V2_DB}"'" "SELECT COUNT(*) FROM session_v2 WHERE id=\"ses_v2_merge_1\";") seeded=$(sqlite3 "${SEED_DIR}/opencode/opencode.db" "SELECT COUNT(*) FROM session_message WHERE session_id=\"ses_v2_merge_1\";")"
')
if [[ "$merge_check" == "shared=1 seeded=2" ]]; then
	_pass "headless-runtime-database.sh routes V2 shared DB, merges, and seeds V2 sessions"
else
	_fail "headless-runtime-database.sh V2 merge/seed mismatch: '$merge_check'"
fi

# 6. pulse-cleanup.sh orphan mode matching opencode2/opencode-cli and V2 activity age
pulse_check=$(bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/worker-lifecycle-common.sh" >/dev/null
	source "'"${SCRIPTS_DIR}"'/pulse-cleanup.sh" >/dev/null
	m1=$(_pulse_orphan_command_mode "/opt/test/.local/bin/opencode2 run --format json")
	m2=$(_pulse_orphan_command_mode "/opt/test/.aidevops/runtimes/opencode-v2/bin/opencode-cli serve --port 4096")
	OPENCODE_DB_PATH="'"${V2_DB}"'" age=$(_pulse_orphan_activity_age "opencode2 run --title \"t9999: V2 worker test\"")
	echo "${m1}|${m2}|${age}"
')
if [[ "$pulse_check" == "run|serve|"[0-9]* ]]; then
	_pass "pulse-cleanup.sh recognizes opencode2/opencode-cli and reads V2 activity age ($pulse_check)"
else
	_fail "pulse-cleanup.sh V2 check mismatch: '$pulse_check'"
fi

# 7. Default V2 profile (when configured with auth + model) resolves V2 shared DB,
#    separate template, standalone flag, sandbox V2 passthrough, and clears
#    time_suspended/session_inbox on merge.
V2_RESUME_DIR="${SANDBOX}/resume-worker"
V2_RESUME_DB="${V2_RESUME_DIR}/opencode/opencode.db"
V2_RESUME_SHARED="${SANDBOX}/v2-runtime-default/data/opencode/opencode.db"
mkdir -p "${V2_RESUME_DB%/*}" "${V2_RESUME_SHARED%/*}" "${SANDBOX}/v2-runtime-default/config/opencode"
printf '{"anthropic":{"type":"api","key":"test-v2-key"}}\n' >"${SANDBOX}/v2-runtime-default/data/opencode/auth.json"
printf '{"model":"anthropic/claude-sonnet-5-5"}\n' >"${SANDBOX}/v2-runtime-default/config/opencode/opencode.json"
now_ms=$(($(date +%s) * 1000))
sqlite3 "$V2_RESUME_DB" <<SQL
CREATE TABLE project (id text PRIMARY KEY, worktree text NOT NULL, name text, time_created integer NOT NULL, time_updated integer NOT NULL, sandboxes text NOT NULL);
CREATE TABLE session_v2 (
  id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL,
  directory text NOT NULL, title text NOT NULL, version text NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL,
  time_suspended integer, resume_attempts integer DEFAULT 0 NOT NULL
);
CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE session_inbox (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, payload text NOT NULL, delivery text NOT NULL, enqueued_seq integer NOT NULL, time_created integer NOT NULL);
INSERT INTO project VALUES ('proj_r', '/repo/wt', 'WT', ${now_ms}, ${now_ms}, '[]');
INSERT INTO session_v2 VALUES ('ses_killed_1', 'proj_r', NULL, 'k1', '/repo/wt', 'Killed worker', '2.4.6', ${now_ms}, ${now_ms}, ${now_ms}, 2);
INSERT INTO session_message VALUES ('m_k1', 'ses_killed_1', 'user', 1, ${now_ms}, ${now_ms}, '{"text":"go"}');
INSERT INTO session_inbox VALUES ('inb_1', 'ses_killed_1', 'prompt', '{}', 'steer', 1, ${now_ms});
SQL
sqlite3 "$V2_RESUME_DB" .schema | sqlite3 "$V2_RESUME_SHARED"

v2_iso_check=$(
	unset AIDEVOPS_OPENCODE_PROFILE
	AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
		AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-runtime-default" \
		AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_WORKER_DB_TEMPLATE="" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	shared=$(_headless_shared_opencode_db)
	tmpl=$(_worker_db_schema_template_path)
	_merge_worker_db "'"${V2_RESUME_DIR}"'"
	_verify_worker_db_merge "'"${V2_RESUME_DB}"'" "'"${V2_RESUME_SHARED}"'"
	susp=$(sqlite3 "'"${V2_RESUME_SHARED}"'" "SELECT COALESCE(time_suspended, 0) || \":\" || resume_attempts FROM session_v2 WHERE id = '\''ses_killed_1'\'';")
	inbox=$(sqlite3 "'"${V2_RESUME_SHARED}"'" "SELECT COUNT(*) FROM session_inbox;")
	_oc_cmd=(opencode2 run "hello")
	_invoke_opencode_ensure_v2_standalone
	triage_csv=$(
		export AIDEVOPS_OPENCODE_V2_DATA_HOME=/tmp/x AIDEVOPS_OPENCODE_V2_CONFIG_HOME=/tmp/c
		build_sandbox_passthrough_csv anthropic triage 1
	)
	printf "%s|%s|%s|%s|%s|%s\n" "$shared" "$(basename "$tmpl")" "$susp" "$inbox" "${_oc_cmd[*]}" "$triage_csv"
'
)
if [[ "$v2_iso_check" == "${V2_RESUME_SHARED}|opencode-v2-worker-db-template.db|0:0|0|opencode2 run --standalone hello|"*AIDEVOPS_OPENCODE_V2_DATA_HOME* && "$v2_iso_check" == *AIDEVOPS_OPENCODE_V2_CONFIG_HOME* ]]; then
	_pass "V2 default profile resolves V2 shared DB, V2 template, --standalone, triage passthrough, and clears resume claims on merge"
else
	_fail "V2 isolation check mismatch: '$v2_iso_check'"
fi

# GH#42877: a raw pinned binary consumes XDG/OPENCODE paths, not shim overrides.
if (
	export AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-runtime-default"
	unset AIDEVOPS_OPENCODE_V2_CONFIG_HOME AIDEVOPS_OPENCODE_V2_CONFIG_DIR AIDEVOPS_OPENCODE_V2_CONFIG AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE
	export XDG_CONFIG_HOME="${SANDBOX}/v1" OPENCODE_CONFIG_DIR="${SANDBOX}/v1/opencode" OPENCODE_CONFIG="${SANDBOX}/v1/opencode/opencode.json"
	SCRIPT_DIR="$SCRIPTS_DIR"
	source "$SCRIPTS_DIR/headless-runtime-lib.sh"
	source "$SCRIPTS_DIR/headless-runtime-invoke.sh"
	public_triage=0 private_workload=0 isolated_data_dir="${SANDBOX}/worker"
	cmd=(/pin/opencode run hello)
	_invoke_opencode_prepare_child_command || exit 1
	[[ "$XDG_CONFIG_HOME" == "$AIDEVOPS_OPENCODE_V2_ROOT/config" && "$OPENCODE_CONFIG_DIR" == "$XDG_CONFIG_HOME/opencode" &&
		"$OPENCODE_CONFIG" == "$OPENCODE_CONFIG_DIR/opencode.json" && "$AIDEVOPS_OPENCODE_V2_DATA_HOME" == "$isolated_data_dir" &&
		"$AIDEVOPS_OAUTH_POOL_FILE" == "$AIDEVOPS_OPENCODE_V2_ROOT/auth/oauth-pool.json" ]] || exit 1
	export AIDEVOPS_OPENCODE_V2_CONFIG="${SANDBOX}/override.json" AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="${SANDBOX}/pool"
	_invoke_opencode_export_v2_child_isolation
	[[ "$OPENCODE_CONFIG" == "$SANDBOX/override.json" && "$AIDEVOPS_OAUTH_POOL_FILE" == "$SANDBOX/pool" ]]
); then
	_pass "Pinned V2 worker ignores V1 config and honors explicit V2 overrides"
else
	_fail "Pinned V2 worker profile isolation"
fi

# GH#42902: the pinned V2 path must keep gh on the caller's auth location, as
# the opencode2 shim does, while XDG_CONFIG_HOME moves to the V2 root.
v2_gh_config_check=$(
	export AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-runtime-default"
	unset AIDEVOPS_OPENCODE_V2_CONFIG_HOME AIDEVOPS_OPENCODE_V2_CONFIG_DIR AIDEVOPS_OPENCODE_V2_CONFIG
	SCRIPT_DIR="$SCRIPTS_DIR"
	source "$SCRIPTS_DIR/headless-runtime-lib.sh"
	source "$SCRIPTS_DIR/headless-runtime-invoke.sh"
	public_triage=0 private_workload=0 isolated_data_dir="${SANDBOX}/worker"
	derived=$(
		unset GH_CONFIG_DIR AIDEVOPS_CALLER_XDG_CONFIG_HOME
		export XDG_CONFIG_HOME="${SANDBOX}/caller"
		_invoke_opencode_export_v2_child_isolation
		printf '%s' "$GH_CONFIG_DIR"
	)
	from_caller=$(
		unset GH_CONFIG_DIR
		export AIDEVOPS_CALLER_XDG_CONFIG_HOME="${SANDBOX}/recorded" XDG_CONFIG_HOME="${SANDBOX}/v2-runtime-default/config"
		_invoke_opencode_export_v2_child_isolation
		printf '%s' "$GH_CONFIG_DIR"
	)
	explicit=$(
		export GH_CONFIG_DIR="${SANDBOX}/custom-gh" XDG_CONFIG_HOME="${SANDBOX}/caller"
		_invoke_opencode_export_v2_child_isolation
		printf '%s' "$GH_CONFIG_DIR"
	)
	triage=$(
		unset GH_CONFIG_DIR AIDEVOPS_CALLER_XDG_CONFIG_HOME
		public_triage=1
		_invoke_opencode_export_v2_child_isolation
		printf '%s' "${GH_CONFIG_DIR:-unset}"
	)
	printf '%s|%s|%s|%s' "$derived" "$from_caller" "$explicit" "$triage"
)
if [[ "$v2_gh_config_check" == "${SANDBOX}/caller/gh|${SANDBOX}/recorded/gh|${SANDBOX}/custom-gh|unset" ]]; then
	_pass "Pinned V2 worker keeps gh on the caller config, honors explicit GH_CONFIG_DIR, and leaves triage isolated"
else
	_fail "Pinned V2 GH_CONFIG_DIR mismatch: '$v2_gh_config_check'"
fi

# 8. GH#42428: Unconfigured implicit default V2 falls back cleanly to V1 across
#    binary, profile, shared DB, OAuth pool, and command builder.
v2_fallback_check=$(env -u AIDEVOPS_OPENCODE_PROFILE -u AIDEVOPS_OAUTH_POOL_FILE \
	-u AIDEVOPS_OPENCODE_V2_CONFIG_HOME -u ANTHROPIC_API_KEY -u OPENAI_API_KEY \
	-u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-unconfigured" \
	AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_OPENCODE_V2_CONFIG="" \
	AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	is_v2="no"
	_headless_opencode_profile_is_v2 && is_v2="yes"
	shared=$(_headless_shared_opencode_db)
	pool=$(oauth_pool_runtime_file)
	printf "%s|%s|%s|%s\n" "$OPENCODE_BIN_DEFAULT" "$is_v2" "$shared" "$pool"
' 2>/dev/null)
if [[ "$v2_fallback_check" == "opencode|no|${SANDBOX}/fake-home/.local/share/opencode/opencode.db|${SANDBOX}/fake-home/.aidevops/oauth-pool.json" ]]; then
	_pass "unconfigured implicit V2 falls back cleanly to V1 across binary, profile, DB, and OAuth pool"
else
	_fail "unconfigured implicit V2 fallback mismatch: '$v2_fallback_check'"
fi

# 8b. GH#42535: Implicit default V2 with usable V2 auth and no model in V2
#     opencode.json stays on V2 for headless invocations (which pass --model).
v2_auth_only_dir="${SANDBOX}/v2-auth-only"
mkdir -p "${v2_auth_only_dir}/auth" "${v2_auth_only_dir}/config/opencode"
printf '{"providers":{"anthropic":{"accounts":[{"email":"a@example.com","enabled":true}]}}}\n' >"${v2_auth_only_dir}/auth/oauth-pool.json"
printf '{"plugins":["file://existing"],"default_agent":"Build+"}\n' >"${v2_auth_only_dir}/config/opencode/opencode.json"
v2_auth_only_check=$(env -u AIDEVOPS_OPENCODE_PROFILE -u ANTHROPIC_API_KEY -u OPENAI_API_KEY \
	-u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_V2_ROOT="$v2_auth_only_dir" \
	AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_OPENCODE_V2_CONFIG="" \
	AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	is_v2="no"
	_headless_opencode_profile_is_v2 && is_v2="yes"
	printf "%s|%s\n" "$OPENCODE_BIN_DEFAULT" "$is_v2"
' 2>/dev/null)
if [[ "$v2_auth_only_check" == "opencode2|yes" ]]; then
	_pass "headless implicit default V2 stays on V2 with usable auth even without model in V2 opencode.json"
else
	_fail "headless auth-only V2 mismatch: '$v2_auth_only_check'"
fi

# 9. GH#42428: Explicit AIDEVOPS_OPENCODE_PROFILE=v2 without V2 auth/model fails
#    closed at prelaunch with exit 86 and classified cause runtime_profile_unconfigured.
v2_explicit_check=$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY \
	-u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-unconfigured" \
	AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_OPENCODE_V2_CONFIG="" \
	AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	output_file="'"${SANDBOX}"'/v2-explicit.out"
	exit_code_file="'"${SANDBOX}"'/v2-explicit.exit"
	: >"$output_file"
	_invoke_work_dir="'"${SANDBOX}"'"
	runtime_role="worker"
	private_workload=0
	public_triage=0
	rc=0
	_invoke_opencode_validate_context 2>/dev/null || rc=$?
	code=$(<"$exit_code_file")
	guard=$(<"${exit_code_file}.prelaunch_guard")
	classified=$(classify_failure_reason "$output_file" "$code")
	evidence=$(_derive_worker_failure_evidence "$classified" "$code" "0" "natural" "$classified")
	cause="${evidence%%$'\''\t'\''*}"
	printf "%s|%s|%s|%s|%s|%s\n" "$rc" "$code" "$guard" "$classified" "$cause" "${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
')
if [[ "$v2_explicit_check" == "1|86|runtime_profile_unconfigured|runtime_profile_unconfigured|runtime_profile_unconfigured|runtime_profile_unconfigured" ]]; then
	_pass "explicit unconfigured V2 fails closed with exit 86 and runtime_profile_unconfigured classification"
else
	_fail "explicit unconfigured V2 check mismatch: '$v2_explicit_check'"
fi

# 10. GH#42428: Configured V2 runner with absent V2 shared DB skips schema pre-seed
#     instead of burning 30s and failing with exit 86.
v2_fresh_db_dir="${SANDBOX}/v2-configured-no-db"
mkdir -p "${v2_fresh_db_dir}/config/opencode" "${v2_fresh_db_dir}/data/opencode" "${SANDBOX}/v2-fresh-worker/opencode"
printf '{"anthropic":{"type":"api","key":"test-v2-key"}}\n' >"${v2_fresh_db_dir}/data/opencode/auth.json"
printf '{"model":"anthropic/claude-sonnet-5-5"}\n' >"${v2_fresh_db_dir}/config/opencode/opencode.json"
v2_fresh_check=$(HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="$v2_fresh_db_dir" \
	AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_WORKER_DB_TEMPLATE="${SANDBOX}/missing-template.db" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	isolated_data_dir="'"${SANDBOX}"'/v2-fresh-worker"
	runtime_role="worker"
	public_triage=0
	private_workload=0
	exit_code_file="'"${SANDBOX}"'/v2-fresh.exit"
	output_file="'"${SANDBOX}"'/v2-fresh.out"
	_invoke_persisted_session=""
	_invoke_opencode_export_isolation >/dev/null
	printf "ok"
')
if [[ "$v2_fresh_check" == "ok" ]]; then
	_pass "configured V2 with absent shared DB skips schema pre-seed without exit 86"
else
	_fail "configured V2 absent shared DB check mismatch: '$v2_fresh_check'"
fi

# 11. GH#42433: 0-byte V2 shared opencode.db skips schema pre-seed without exit
#     86, read probes never create a 0-byte file, and _merge_worker_db bootstraps
#     a 0-byte V2 shared DB atomically from a healthy worker DB.
v2_zero_db_dir="${SANDBOX}/v2-zero-byte-db"
mkdir -p "${v2_zero_db_dir}/config/opencode" "${v2_zero_db_dir}/data/opencode" "${SANDBOX}/v2-zero-worker/opencode"
printf '{"anthropic":{"type":"api","key":"test-v2-key"}}\n' >"${v2_zero_db_dir}/data/opencode/auth.json"
printf '{"model":"anthropic/claude-sonnet-5-5"}\n' >"${v2_zero_db_dir}/config/opencode/opencode.json"
: >"${v2_zero_db_dir}/data/opencode/opencode.db"
v2_zero_check=$(HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="$v2_zero_db_dir" \
	AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_WORKER_DB_TEMPLATE="${SANDBOX}/missing-template.db" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	# Read probes on an absent path must never create a 0-byte DB file.
	absent_probe="'"${SANDBOX}"'/probe-must-not-exist.db"
	_opencode_db_has_table "$absent_probe" "session_v2" && exit 1 || true
	[[ ! -e "$absent_probe" ]] || exit 1
	_initialize_worker_db_from_shared_schema_once "'"${SANDBOX}"'/probe-worker.db" "$absent_probe" 2>/dev/null && exit 1 || true
	[[ ! -e "$absent_probe" ]] || exit 1
	# 0-byte shared V2 DB must skip schema pre-seed cleanly without exit 86.
	isolated_data_dir="'"${SANDBOX}"'/v2-zero-worker"
	runtime_role="worker"
	public_triage=0
	private_workload=0
	exit_code_file="'"${SANDBOX}"'/v2-zero.exit"
	output_file="'"${SANDBOX}"'/v2-zero.out"
	_invoke_persisted_session=""
	skip_log=$(_invoke_opencode_export_isolation 2>&1)
	[[ "$skip_log" == *"reason=v2_shared_db_uninitialized"* ]] || { printf "bad_log=%s\n" "$skip_log"; exit 1; }
	# Populate worker DB as opencode2 standalone would, then merge into 0-byte shared DB.
	sqlite3 "${isolated_data_dir}/opencode/opencode.db" "
		CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL);
		CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, time_suspended INTEGER, resume_attempts INTEGER DEFAULT 0);
		INSERT INTO project VALUES ('\''proj_boot'\'', '\''/tmp/p'\'');
		INSERT INTO session_v2 VALUES ('\''ses_boot_1'\'', '\''proj_boot'\'', 123456, 2);
	"
	_merge_worker_db "$isolated_data_dir" >/dev/null 2>&1
	shared=$(_headless_shared_opencode_db)
	row=$(sqlite3 -readonly "$shared" "SELECT id || '\'':'\'' || COALESCE(time_suspended, '\''null'\'') || '\'':'\'' || resume_attempts FROM session_v2 WHERE id='\''ses_boot_1'\'';")
	printf "ok|%s\n" "$row"
')
if [[ "$v2_zero_check" == "ok|ses_boot_1:null:0" ]]; then
	_pass "0-byte V2 shared DB skips pre-seed, read probes never create 0-byte files, and merge bootstraps cleanly (GH#42433)"
else
	_fail "0-byte V2 shared DB check mismatch: '$v2_zero_check'"
fi

# 12. GH#42495: Inherited V2 OPENCODE_BIN is rejected when implicit V2 falls back
#     to V1 (both in pulse-wrapper-config.sh and headless-runtime-helper.sh).
STUB_BIN_DIR="${SANDBOX}/stub-bins"
mkdir -p "$STUB_BIN_DIR"
printf '#!/usr/bin/env bash\nprintf "1.19.6\\n"\n' >"${STUB_BIN_DIR}/opencode"
printf '#!/usr/bin/env bash\nprintf "opencode v2.4.6\\n"\n' >"${STUB_BIN_DIR}/opencode2"
chmod +x "${STUB_BIN_DIR}/opencode" "${STUB_BIN_DIR}/opencode2"

v1_reject_v2_bin=$(
	env -u AIDEVOPS_OPENCODE_PROFILE -u ANTHROPIC_API_KEY -u OPENAI_API_KEY \
		-u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
		HOME="${SANDBOX}/fake-home" PATH="${STUB_BIN_DIR}:${PATH}" \
		OPENCODE_BIN="${STUB_BIN_DIR}/opencode2" \
		AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
		AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-unconfigured" \
		AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_OPENCODE_V2_CONFIG="" \
		AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="" \
		TEST_SCRIPTS_DIR="${SCRIPTS_DIR}" bash 2>/dev/null <<'EOF'
	set -euo pipefail
	source "${TEST_SCRIPTS_DIR}/headless-runtime-helper.sh" >/dev/null
	printf '%s|%s|%s\n' "$OPENCODE_BIN_DEFAULT" "$HEADLESS_OPENCODE_BIN" "${OPENCODE_BIN:-}"
EOF
)
if [[ "$v1_reject_v2_bin" == "opencode|opencode|opencode" ]]; then
	_pass "headless-runtime rejects inherited opencode2 when unconfigured V2 falls back to V1"
else
	_fail "headless-runtime V1 fallback did not reject opencode2: '$v1_reject_v2_bin'"
fi

pulse_reject_v2_bin=$(
	env -u AIDEVOPS_OPENCODE_PROFILE -u ANTHROPIC_API_KEY -u OPENAI_API_KEY \
		-u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
		HOME="${SANDBOX}/fake-home" PATH="${STUB_BIN_DIR}:${PATH}" \
		OPENCODE_BIN="${STUB_BIN_DIR}/opencode2" \
		AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
		AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-unconfigured" \
		AIDEVOPS_OPENCODE_V2_DATA_HOME="" AIDEVOPS_OPENCODE_V2_CONFIG="" \
		AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="" \
		TEST_SCRIPTS_DIR="${SCRIPTS_DIR}" bash 2>/dev/null <<'EOF'
	set -euo pipefail
	SCRIPT_DIR="${TEST_SCRIPTS_DIR}"
	source "${TEST_SCRIPTS_DIR}/shared-constants.sh"
	source "${TEST_SCRIPTS_DIR}/worker-lifecycle-common.sh"
	config_get() { printf '%s\n' "$2"; }
	source "${TEST_SCRIPTS_DIR}/pulse-wrapper-config.sh"
	printf '%s\n' "$OPENCODE_BIN"
EOF
)
if [[ "$pulse_reject_v2_bin" == "${STUB_BIN_DIR}/opencode" ]]; then
	_pass "pulse-wrapper-config resolves V1 opencode and rejects mismatched opencode2 on V2 fallback"
else
	_fail "pulse-wrapper-config V1 fallback mismatch: '$pulse_reject_v2_bin'"
fi

# 13. GH#42495: Reverse split-brain — configured V2 rejects inherited V1 OPENCODE_BIN.
v2_reject_v1_bin=$(HOME="${SANDBOX}/fake-home" PATH="${STUB_BIN_DIR}:${PATH}" \
	OPENCODE_BIN="${STUB_BIN_DIR}/opencode" \
	AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_V2_ROOT="$v2_fresh_db_dir" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	printf "%s|%s|%s\n" "$OPENCODE_BIN_DEFAULT" "$HEADLESS_OPENCODE_BIN" "${OPENCODE_BIN:-}"
' 2>/dev/null)
if [[ "$v2_reject_v1_bin" == "opencode2|opencode2|opencode2" ]]; then
	_pass "headless-runtime rejects inherited V1 opencode under V2 profile"
else
	_fail "headless-runtime V2 profile did not reject V1 opencode: '$v2_reject_v1_bin'"
fi

# 14. GH#42495: _invoke_opencode_validate_context fails closed with exit 86
#     runtime_binary_profile_mismatch and clears canary-last-pass if a wrong
#     binary still reaches invocation.
mismatch_state_dir="${SANDBOX}/mismatch-state"
mkdir -p "$mismatch_state_dir"
printf '%s\n' "$(date +%s)" >"${mismatch_state_dir}/canary-last-pass"
mismatch_guard_check=$(HOME="${SANDBOX}/fake-home" PATH="${STUB_BIN_DIR}:${PATH}" \
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$mismatch_state_dir" \
	AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	output_file="'"${SANDBOX}"'/mismatch.out"
	exit_code_file="'"${SANDBOX}"'/mismatch.exit"
	: >"$output_file"
	_invoke_work_dir="'"${SANDBOX}"'"
	runtime_role="worker"
	private_workload=0
	public_triage=0
	cmd=("'"${STUB_BIN_DIR}"'/opencode2" run "hi")
	rc=0
	_invoke_opencode_validate_context 2>/dev/null || rc=$?
	code=$(<"$exit_code_file")
	guard=$(<"${exit_code_file}.prelaunch_guard")
	classified=$(classify_failure_reason "$output_file" "$code")
	canary_exists="yes"
	[[ -f "'"${mismatch_state_dir}"'/canary-last-pass" ]] || canary_exists="no"
	printf "%s|%s|%s|%s|%s\n" "$rc" "$code" "$guard" "$classified" "$canary_exists"
')
if [[ "$mismatch_guard_check" == "1|86|runtime_binary_profile_mismatch|runtime_binary_profile_mismatch|no" ]]; then
	_pass "_invoke_opencode_validate_context fails closed on binary-profile mismatch and clears canary-last-pass"
else
	_fail "binary-profile mismatch guard check failed: '$mismatch_guard_check'"
fi

# 15. GH#42495: _headless_heal_opencode_binary_for_profile heals a mismatched
#     HEADLESS_OPENCODE_BIN through _find_alternative_opencode_binary.
heal_check=$(HOME="${SANDBOX}/fake-home" PATH="${STUB_BIN_DIR}:${PATH}" \
	AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	HEADLESS_OPENCODE_BIN="'"${STUB_BIN_DIR}"'/opencode2"
	_find_alternative_opencode_binary() { printf "%s\n" "'"${STUB_BIN_DIR}"'/opencode"; return 0; }
	_headless_heal_opencode_binary_for_profile 2>/dev/null
	printf "%s|%s\n" "$HEADLESS_OPENCODE_BIN" "${OPENCODE_BIN:-}"
')
if [[ "$heal_check" == "${STUB_BIN_DIR}/opencode|${STUB_BIN_DIR}/opencode" ]]; then
	_pass "_headless_heal_opencode_binary_for_profile heals mismatched HEADLESS_OPENCODE_BIN"
else
	_fail "binary self-heal check mismatch: '$heal_check'"
fi

# 16. GH#42495: Confirmed incompatible fallback binary on PATH fails resolution
#     instead of returning the rejected executable, while a missing binary keeps
#     the bare-name fallback.
BAD_V1_BIN_DIR="${SANDBOX}/bad-v1-bin"
EMPTY_BIN_DIR="${SANDBOX}/empty-bin"
mkdir -p "$BAD_V1_BIN_DIR" "$EMPTY_BIN_DIR"
cat >"${BAD_V1_BIN_DIR}/opencode" <<'STUBEOF'
#!/usr/bin/env bash
printf 'opencode v2.4.6\n'
STUBEOF
chmod +x "${BAD_V1_BIN_DIR}/opencode"

bad_pulse_check=$(
	HOME="${SANDBOX}/fake-home" PATH="${BAD_V1_BIN_DIR}:${PATH}" \
		OPENCODE_BIN="${STUB_BIN_DIR}/opencode2" \
		AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
		TEST_SCRIPTS_DIR="${SCRIPTS_DIR}" \
		bash 2>/dev/null <<'EOF'
	set -euo pipefail
	SCRIPT_DIR="${TEST_SCRIPTS_DIR}"
	source "${TEST_SCRIPTS_DIR}/shared-constants.sh"
	source "${TEST_SCRIPTS_DIR}/worker-lifecycle-common.sh"
	config_get() { printf '%s\n' "$2"; }
	source "${TEST_SCRIPTS_DIR}/pulse-wrapper-config.sh"
	pulse_exported="no"
	[[ "$(env | grep -c '^OPENCODE_BIN=' || true)" -eq 0 ]] || pulse_exported="yes"
	printf '%s|%s\n' "$OPENCODE_BIN" "$pulse_exported"
EOF
)
bad_hr_check=$(
	HOME="${SANDBOX}/fake-home" PATH="${BAD_V1_BIN_DIR}:${PATH}" \
		OPENCODE_BIN="${STUB_BIN_DIR}/opencode2" \
		AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
		TEST_SCRIPTS_DIR="${SCRIPTS_DIR}" TEST_EMPTY_DIR="${EMPTY_BIN_DIR}" \
		bash 2>/dev/null <<'EOF'
	set -euo pipefail
	source "${TEST_SCRIPTS_DIR}/headless-runtime-helper.sh" >/dev/null
	hr_exported="no"
	[[ "$(env | grep -c '^OPENCODE_BIN=' || true)" -eq 0 ]] || hr_exported="yes"
	aidevops_opencode_profile_value() { printf 'opencode\n'; return 0; }
	# The missing-binary path uses only Bash builtins and the profile stub.
	PATH="${TEST_EMPTY_DIR}" _headless_resolve_profile_opencode_bin "v1" "" "path"
	printf '%s|%s|%s|%s\n' "$OPENCODE_BIN_DEFAULT" "$HEADLESS_OPENCODE_BIN" "$hr_exported" "$_HEADLESS_RESOLVED_OPENCODE_BIN"
EOF
)
if [[ "${bad_pulse_check}|${bad_hr_check}" == "|no|||no|opencode" ]]; then
	_pass "confirmed incompatible fallback on PATH is rejected while missing binary keeps bare-name fallback"
else
	_fail "incompatible fallback resolution check mismatch: '${bad_pulse_check}|${bad_hr_check}'"
fi

# 17. GH#42495: Failed _headless_heal_opencode_binary_for_profile in
#     _prepare_cmd_run_dispatch aborts with runtime_binary_profile_mismatch,
#     records worker_prelaunch_guard into runner-health, and skips canary.
failed_heal_rh_log="${SANDBOX}/failed-heal-rh.log"
failed_heal_rh_stub="${SANDBOX}/failed-heal-rh-stub.sh"
cat >"$failed_heal_rh_stub" <<'STUBEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAILED_HEAL_RH_LOG:?}"
exit 0
STUBEOF
chmod +x "$failed_heal_rh_stub"

failed_heal_check=$(
	HOME="${SANDBOX}/fake-home" PATH="${BAD_V1_BIN_DIR}:${PATH}" \
		AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
		FAILED_HEAL_RH_LOG="$failed_heal_rh_log" \
		TEST_SCRIPTS_DIR="${SCRIPTS_DIR}" TEST_RH_STUB="$failed_heal_rh_stub" \
		bash 2>/dev/null <<'EOF'
	set -euo pipefail
	source "${TEST_SCRIPTS_DIR}/headless-runtime-helper.sh" >/dev/null
	_HRFF_RUNNER_HEALTH_HELPER_OVERRIDE="${TEST_RH_STUB}"
	_enforce_opencode_version_pin() { return 0; }
	_find_alternative_opencode_binary() { return 1; }
	canary_called=0
	_run_role_safe_canary() { canary_called=1; return 0; }
	terminal_recorded=""
	_hrw_record_terminal_outcome() { terminal_recorded="$2:$3"; }
	external_recorded=""
	_hrff_write_external_outcome() { external_recorded="$2:$4"; return 0; }
	headless_runtime="opencode"
	session_key="issue-42495"
	DISPATCH_REPO_SLUG="owner/repo"
	role="worker"
	selected_model="anthropic/claude-sonnet-5-5"
	rc=0
	_prepare_cmd_run_dispatch || rc=$?
	rh_entry=$(cat "${FAILED_HEAL_RH_LOG}" 2>/dev/null || true)
	printf '%s|%s|%s|%s|%s\n' "$rc" "$canary_called" "$terminal_recorded" "$external_recorded" "$rh_entry"
EOF
)
if [[ "$failed_heal_check" == "1|0|deferred:runtime_binary_profile_mismatch|runtime_binary_profile_mismatch:retryable_infrastructure|record-outcome worker_prelaunch_guard owner/repo#42495" ]]; then
	_pass "_prepare_cmd_run_dispatch preserves failed heal as runtime_binary_profile_mismatch and records runner-health"
else
	_fail "failed heal preflight handling mismatch: '$failed_heal_check'"
fi

# 18. GH#42495: _invoke_opencode_validate_context resolves relative ./opencode
#     against _invoke_work_dir (not caller cwd) under V2 profile, and rewrites
#     cmd[0] to the resolved absolute path.
rel_caller_dir="${SANDBOX}/rel-caller"
rel_work_dir="${SANDBOX}/rel-workdir"
mkdir -p "$rel_caller_dir" "$rel_work_dir"
cp "${STUB_BIN_DIR}/opencode2" "${rel_caller_dir}/opencode"
cp "${STUB_BIN_DIR}/opencode" "${rel_work_dir}/opencode"
chmod +x "${rel_caller_dir}/opencode" "${rel_work_dir}/opencode"

rel_mismatch_check=$(
	HOME="${SANDBOX}/fake-home" PATH="${STUB_BIN_DIR}:${PATH}" \
		AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
		AIDEVOPS_OPENCODE_V2_ROOT="$v2_fresh_db_dir" \
		TEST_SCRIPTS_DIR="${SCRIPTS_DIR}" TEST_CALLER_DIR="$rel_caller_dir" \
		TEST_WORK_DIR="$rel_work_dir" TEST_SANDBOX="${SANDBOX}" \
		bash 2>/dev/null <<'EOF'
	set -euo pipefail
	cd "${TEST_CALLER_DIR}"
	source "${TEST_SCRIPTS_DIR}/headless-runtime-helper.sh" >/dev/null
	output_file="${TEST_SANDBOX}/rel-mismatch.out"
	exit_code_file="${TEST_SANDBOX}/rel-mismatch.exit"
	: >"$output_file"
	_invoke_work_dir="${TEST_WORK_DIR}"
	runtime_role="worker"
	private_workload=0
	public_triage=0
	cmd=("./opencode" run "hi")
	rc=0
	_invoke_opencode_validate_context 2>/dev/null || rc=$?
	code=$(<"$exit_code_file")
	guard=$(<"${exit_code_file}.prelaunch_guard")
	printf '%s|%s|%s|%s\n' "$rc" "$code" "$guard" "${cmd[0]}"
EOF
)
expected_rel_work_bin="$(cd "$rel_work_dir" && pwd -P)/opencode"
if [[ "$rel_mismatch_check" == "1|86|runtime_binary_profile_mismatch|${expected_rel_work_bin}" ]]; then
	_pass "_invoke_opencode_validate_context resolves relative binary against _invoke_work_dir"
else
	_fail "relative launch-dir binary guard check mismatch: '$rel_mismatch_check'"
fi

# 19. GH#42556: A version-skewed opencode-runtime-profile.py (printing Usage: on
#     unsupported v2-readiness subcommand) must NOT silently downgrade headless
#     V2 to V1; it must fail closed with exit 86 and runtime_profile_helper_incompatible.
skewed_helper="${SANDBOX}/skewed-opencode-runtime-profile.py"
cat >"$skewed_helper" <<'PY'
#!/usr/bin/env python3
import sys
if len(sys.argv) > 1 and sys.argv[1] == "selected":
    print("v2")
    sys.exit(0)
print("Usage: opencode-runtime-profile.py {selected|resolve|show|set} [args...]", file=sys.stderr)
sys.exit(2)
PY
chmod +x "$skewed_helper"
skewed_guard_check=$(HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_PROFILE_HELPER="$skewed_helper" \
	AIDEVOPS_OPENCODE_PROFILE="" \
	bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	_headless_resolve_effective_opencode_profile
	profile="${_HEADLESS_EFFECTIVE_OPENCODE_PROFILE:-}"
	output_file="'"${SANDBOX}"'/skewed.out"
	exit_code_file="'"${SANDBOX}"'/skewed.exit"
	: >"$output_file"
	_invoke_work_dir="'"${SANDBOX}"'"
	runtime_role="worker"
	private_workload=0
	public_triage=0
	rc=0
	_invoke_opencode_validate_context 2>/dev/null || rc=$?
	code=$(<"$exit_code_file")
	guard=$(<"${exit_code_file}.prelaunch_guard")
	cause_field=$(_hrff_not_launched_cause_field worker_not_launched)
	printf "%s|%s|%s|%s|%s\n" "$profile" "$rc" "$code" "$guard" "$cause_field"
')
if [[ "$skewed_guard_check" == "v2|1|86|runtime_profile_helper_incompatible| cause=runtime_profile_helper_incompatible" ]]; then
	_pass "skewed opencode-runtime-profile.py refuses V1 fallback and fails closed with runtime_profile_helper_incompatible"
else
	_fail "skewed opencode-runtime-profile.py check mismatch: '$skewed_guard_check'"
fi

# 20. GH#42556: _hrw_finish_not_launched preserves config-error cause + excerpt
#     (never cause=unknown) and launch-worker prefers co-located deployed helper.
config_finish_check=$(HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	source "'"${SCRIPTS_DIR}"'/headless-runtime-worker.sh" >/dev/null
	output_file="'"${SANDBOX}"'/config-err.out"
	warn_file="'"${SANDBOX}"'/config-err.warn"
	printf "Error: Configuration is invalid at opencode.json: V2 permissions are not supported by V1\n" >"$output_file"
	_WORKER_PRELAUNCH_FAILURE_REASON=""
	_WORKER_PRELAUNCH_LAST_STAGE="runtime_exec"
	_hrff_log_prelaunch_abort() { return 0; }
	_hrff_release_prelaunch_generation() { return 0; }
	_hrff_record_runner_health_failure() { return 0; }
	_hrw_release_dispatch_claim() { return 0; }
	_report_failure_to_fast_fail() { return 0; }
	_hrw_finish_not_launched "issue-42556" >"$warn_file" 2>&1
	warn_out=$(<"$warn_file")
	cause_field=$(_hrff_not_launched_cause_field worker_not_launched)
	printf "%s|%s\n" "${_WORKER_PRELAUNCH_FAILURE_REASON}" "${cause_field}"
	[[ "$warn_out" == *"cause=runtime_config_invalid"* && "$warn_out" == *"Configuration is invalid"* ]] || exit 1
')
if [[ "$config_finish_check" == "runtime_config_invalid| cause=runtime_config_invalid" ]]; then
	_pass "_hrw_finish_not_launched classifies config failure as runtime_config_invalid with excerpt"
else
	_fail "_hrw_finish_not_launched config check mismatch: '$config_finish_check'"
fi

lw_skew_dir="${SANDBOX}/lw-skew"
mkdir -p "${lw_skew_dir}/deployed/scripts/aidevops-cli" "${lw_skew_dir}/repo/.agents/scripts"
printf '#!/usr/bin/env bash\nexit 0\n' >"${lw_skew_dir}/deployed/scripts/dispatch-single-issue-helper.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"${lw_skew_dir}/repo/.agents/scripts/dispatch-single-issue-helper.sh"
cp "${SCRIPTS_DIR}/aidevops-cli/aidevops-launch-worker-lib.sh" "${lw_skew_dir}/deployed/scripts/aidevops-cli/"
lw_resolved=$(AGENTS_DIR="${lw_skew_dir}/deployed" INSTALL_DIR="${lw_skew_dir}/repo" bash -c '
	set -euo pipefail
	source "'"${lw_skew_dir}"'/deployed/scripts/aidevops-cli/aidevops-launch-worker-lib.sh"
	_launch_worker_helper_path
')
if [[ "$lw_resolved" == "${lw_skew_dir}/deployed/scripts/dispatch-single-issue-helper.sh" ]]; then
	_pass "_launch_worker_helper_path prefers deployed co-located helper over undeployed INSTALL_DIR"
else
	_fail "_launch_worker_helper_path precedence mismatch: '$lw_resolved'"
fi

# GH#43139: _invoke_opencode_export_isolation preserves GOPASS_HOMEDIR across
# trusted worker passthrough, keeps private workloads isolated (including UV dirs),
# and preserves custom caller XDG without fabricating GOPASS_HOMEDIR on retry.
gopass_iso_check=$(env -u GOPASS_HOMEDIR -u GOPASS_CONFIG -u XDG_CONFIG_HOME -u XDG_DATA_HOME \
	-u AIDEVOPS_CALLER_XDG_CONFIG_HOME -u AIDEVOPS_CALLER_XDG_DATA_HOME \
	-u OPENCODE_PURE -u AIDEVOPS_SANDBOXED -u AIDEVOPS_PRIVATE_WORKLOAD -u UV_TOOL_DIR \
	HOME="${SANDBOX}/fake-home" AIDEVOPS_AGENTS_DIR="${SCRIPTS_DIR}/.." \
	AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/v2-configured-no-db" \
	AIDEVOPS_WORKER_DB_TEMPLATE="${SANDBOX}/missing-template.db" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	mkdir -p "'"${SANDBOX}"'/gh43139-worker/opencode" "'"${SANDBOX}"'/gh43139-private/opencode"
	trusted_res=$(
		isolated_data_dir="'"${SANDBOX}"'/gh43139-worker"
		runtime_role="worker" public_triage=0 private_workload=0 _invoke_persisted_session=""
		exit_code_file="'"${SANDBOX}"'/gh43139-w.exit" output_file="'"${SANDBOX}"'/gh43139-w.out"
		_invoke_opencode_export_isolation >/dev/null
		csv=$(build_sandbox_passthrough_csv "openai" "worker")
		passed=0
		[[ ",${csv}," == *",GOPASS_HOMEDIR,"* ]] && passed=1
		printf "%s|%s" "${GOPASS_HOMEDIR:-unset}" "$passed"
	)
	private_res=$(
		isolated_data_dir="'"${SANDBOX}"'/gh43139-private"
		runtime_role="triage" public_triage=0 private_workload=1 _invoke_persisted_session=""
		exit_code_file="'"${SANDBOX}"'/gh43139-p.exit" output_file="'"${SANDBOX}"'/gh43139-p.out"
		_invoke_opencode_export_isolation >/dev/null
		printf "%s|%s|%s" "${GOPASS_HOMEDIR:-unset}" "${AIDEVOPS_CALLER_XDG_DATA_HOME:-unset}" "${UV_TOOL_DIR:-unset}"
	)
	retry_custom_res=$(
		export XDG_DATA_HOME="'"${SANDBOX}"'/custom-xdg-data"
		aidevops_export_user_tool_dirs
		unset XDG_DATA_HOME
		aidevops_export_user_tool_dirs
		printf "%s|%s" "${GOPASS_HOMEDIR:-unset}" "${AIDEVOPS_CALLER_XDG_DATA_HOME:-unset}"
	)
	printf "%s::%s::%s" "$trusted_res" "$private_res" "$retry_custom_res"
')
if [[ "$gopass_iso_check" == "${SANDBOX}/fake-home|1::unset|unset|unset::unset|${SANDBOX}/custom-xdg-data" ]]; then
	_pass "_invoke_opencode_export_isolation passes GOPASS_HOMEDIR to trusted workers, isolates private workloads, and keeps custom XDG on retry (GH#43139)"
else
	_fail "_invoke_opencode_export_isolation gopass isolation mismatch: '$gopass_iso_check'"
fi

# GH#43170: shared pnpm store preserved for trusted workers only.
# shellcheck disable=SC2016
_pnpm_probe() {
	env -u PNPM_HOME -u npm_config_store_dir -u XDG_DATA_HOME -u OPENCODE_PURE \
		-u AIDEVOPS_SANDBOXED -u AIDEVOPS_PRIVATE_WORKLOAD -u AIDEVOPS_OPENCODE_ISOLATED_DB \
		HOME="${SANDBOX}/fake-home" "$@" bash -c '
		source "$1/shared-constants.sh" >/dev/null
		aidevops_export_user_tool_dirs
		printf "%s|%s" "${PNPM_HOME:-unset}" "${npm_config_store_dir:-unset}"
	' _ "${SCRIPTS_DIR}"
	return 0
}
pnpm_want="${SANDBOX}/fake-home/.local/share/pnpm"
[[ "$(uname -s)" == "Darwin" ]] && pnpm_want="${SANDBOX}/fake-home/Library/pnpm"
pnpm_trusted=$(_pnpm_probe AIDEVOPS_OPENCODE_ISOLATED_DB=1 XDG_DATA_HOME="${SANDBOX}/iso")
pnpm_kept=$(_pnpm_probe PNPM_HOME=/x npm_config_store_dir=/y)
# GH#43202: caller hints win over a runtime-root XDG_DATA_HOME.
pnpm_caller=$(_pnpm_probe XDG_DATA_HOME="${SANDBOX}/v2-runtime/data" AIDEVOPS_CALLER_XDG_DATA_HOME="${SANDBOX}/fake-home/.local/share")
pnpm_untrusted=""
for pnpm_v in OPENCODE_PURE=1 AIDEVOPS_SANDBOXED=true AIDEVOPS_PRIVATE_WORKLOAD=1; do
	pnpm_untrusted="${pnpm_untrusted}$(_pnpm_probe "$pnpm_v");"
done
if [[ "$pnpm_trusted" == "${pnpm_want}|${pnpm_want}/store" && "$pnpm_kept" == "/x|/y" &&
	"$pnpm_caller" == "${pnpm_want}|${pnpm_want}/store" &&
	"$pnpm_untrusted" == "unset|unset;unset|unset;unset|unset;" ]]; then
	_pass "aidevops_export_user_tool_dirs preserves shared pnpm store for trusted workers only (GH#43170)"
else
	_fail "pnpm store preservation mismatch: '$pnpm_trusted' '$pnpm_kept' '$pnpm_untrusted'"
fi

# GH#43212: finished headless V2 sessions are reversibly archived on merge
# (via loopback PATCH /api/session/{id} when service is up, or SQLite fallback
# when offline), interactive sessions are never touched, opt-out disables it,
# and bounded catch-up sweep archives stale (>2h) ledger-owned sessions only.
GH43212_DIR="${SANDBOX}/gh43212"
GH43212_SHARED="${GH43212_DIR}/v2/data/opencode/opencode.db"
GH43212_SVC="${GH43212_DIR}/v2/state/opencode/service.json"
GH43212_STATE="${GH43212_DIR}/headless/state.db"
GH43212_W1_DIR="${GH43212_DIR}/worker1"
GH43212_W2_DIR="${GH43212_DIR}/worker2"
GH43212_W3_DIR="${GH43212_DIR}/worker3"
GH43212_PATCH_LOG="${GH43212_DIR}/patch.log"
GH43212_PORT_FILE="${GH43212_DIR}/port.txt"
mkdir -p "${GH43212_SHARED%/*}" "${GH43212_SVC%/*}" "${GH43212_STATE%/*}" \
	"${GH43212_W1_DIR}/opencode" "${GH43212_W2_DIR}/opencode" "${GH43212_W3_DIR}/opencode"

python3 - "$GH43212_SHARED" "$GH43212_STATE" "${GH43212_W1_DIR}/opencode/opencode.db" \
	"${GH43212_W2_DIR}/opencode/opencode.db" "${GH43212_W3_DIR}/opencode/opencode.db" <<'PY'
import sqlite3, sys, time
shared_db, state_db, w1_db, w2_db, w3_db = sys.argv[1:6]
now_ms = int(time.time() * 1000)
old_ms = now_ms - 10_000_000  # ~2.7h ago
recent_ms = now_ms - 600_000  # 10m ago

SCHEMA = """
CREATE TABLE project (id text PRIMARY KEY, worktree text NOT NULL, name text, time_created integer NOT NULL, time_updated integer NOT NULL, sandboxes text NOT NULL);
CREATE TABLE session_v2 (
  id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL,
  directory text NOT NULL, title text NOT NULL, version text NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL,
  time_archived integer, time_busy integer
);
CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
"""

with sqlite3.connect(shared_db) as c:
    c.executescript(SCHEMA)
    c.execute("INSERT INTO project VALUES ('p1', '/repo', 'Repo', ?, ?, '[]')", (old_ms, now_ms))
    c.executemany(
        "INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?,?,?,?,?)",
        [
            ("ses_interactive_old", "p1", None, "int1", "/repo", "Interactive chat", "2.4.6", old_ms, old_ms, None, None),
            ("ses_stale_worker", "p1", None, "sw1", "/repo", "Supervisor Pulse", "2.4.6", old_ms, old_ms, None, None),
            ("ses_recent_worker", "p1", None, "rw1", "/repo", "Recent Pulse", "2.4.6", recent_ms, recent_ms, None, None),
            ("ses_busy_worker", "p1", None, "bw1", "/repo", "Busy Worker", "2.4.6", old_ms, old_ms, None, now_ms),
            ("ses_active_worker", "p1", None, "aw1", "/repo", "Active Worker", "2.4.6", old_ms, old_ms, None, None),
        ],
    )

with sqlite3.connect(state_db) as c:
    c.execute("CREATE TABLE worker_sessions (session_id TEXT PRIMARY KEY, merged_at INTEGER)")
    c.executemany(
        "INSERT INTO worker_sessions VALUES (?, ?)",
        [("ses_stale_worker", old_ms), ("ses_recent_worker", recent_ms), ("ses_busy_worker", old_ms), ("ses_active_worker", old_ms)],
    )

for db_path, sid, title in (
    (w1_db, "ses_worker_api_1", "Issue #101: API archived worker"),
    (w2_db, "ses_worker_optout_2", "Issue #102: Opt-out worker"),
    (w3_db, "ses_worker_offline_3", "Issue #103: Offline fallback worker"),
):
    with sqlite3.connect(db_path) as c:
        c.executescript(SCHEMA)
        c.execute("INSERT INTO project VALUES ('p1', '/repo', 'Repo', ?, ?, '[]')", (now_ms, now_ms))
        c.execute("INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?,?,?,?,?)", (sid, "p1", None, "w", "/repo", title, "2.4.6", now_ms, now_ms, None, None))
        c.execute("INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?,?,?,?,?)", (sid + "_child", "p1", sid, "wc", "/repo", "Subagent", "2.4.6", now_ms, now_ms, None, None))
        c.execute("INSERT INTO session_message VALUES (?,?,?,?,?,?,?)", ("m_" + sid, sid, "user", 1, now_ms, now_ms, '{"text":"done"}'))
PY

GH43212_SERVER_PID=""
python3 - "$GH43212_PORT_FILE" "$GH43212_PATCH_LOG" "$GH43212_SHARED" <<'PY' &
import base64, http.server, json, sqlite3, sys, time
from pathlib import Path
port_file, patch_log, shared_db = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
expected_auth = "Basic " + base64.b64encode(b"opencode:pw43212").decode("ascii")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        if self.headers.get("Authorization") != expected_auth or self.path != "/api/session/active":
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "ses_active_worker"}]}).encode("utf-8"))
    def do_PATCH(self):
        if self.headers.get("Authorization") != expected_auth or not self.path.startswith("/api/session/"):
            self.send_response(404)
            self.end_headers()
            return
        sid = self.path.rsplit("/", 1)[-1]
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode("utf-8"))
        with patch_log.open("a", encoding="utf-8") as fh:
            fh.write(f"{sid}:{json.dumps(body, sort_keys=True)}\n")
        val = int(time.time() * 1000) if body.get("archived") is True else None
        with sqlite3.connect(shared_db) as conn:
            conn.execute("UPDATE session_v2 SET time_archived = ? WHERE id = ?", (val, sid))
        self.send_response(204)
        self.end_headers()

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY
GH43212_SERVER_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[[ -s "$GH43212_PORT_FILE" ]] && break
	sleep 0.1
done
GH43212_PORT="$(cat "$GH43212_PORT_FILE")"
printf '{"url":"http://127.0.0.1:%s","password":"pw43212","pid":%s,"version":"2.4.6"}\n' "$GH43212_PORT" "$GH43212_SERVER_PID" >"$GH43212_SVC"
chmod 600 "$GH43212_SVC"

# Run merge 1 (API archive + one-time sweep), merge 2 (opt-out = 0), then stop mock service and run merge 3 (SQLite fallback)
bash -c '
	set -euo pipefail
	export AIDEVOPS_OPENCODE_PROFILE="v2"
	export AIDEVOPS_OPENCODE_V2_ROOT="'"${GH43212_DIR}"'/v2"
	export AIDEVOPS_HEADLESS_RUNTIME_DIR="'"${GH43212_DIR}"'/headless"
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	_merge_worker_db "'"${GH43212_W1_DIR}"'"
	AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE=0 _merge_worker_db "'"${GH43212_W2_DIR}"'"
'
kill "$GH43212_SERVER_PID" 2>/dev/null || true
wait "$GH43212_SERVER_PID" 2>/dev/null || true
rm -f "$GH43212_SVC"
bash -c '
	set -euo pipefail
	export AIDEVOPS_OPENCODE_PROFILE="v2"
	export AIDEVOPS_OPENCODE_V2_ROOT="'"${GH43212_DIR}"'/v2"
	export AIDEVOPS_HEADLESS_RUNTIME_DIR="'"${GH43212_DIR}"'/headless"
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	_merge_worker_db "'"${GH43212_W3_DIR}"'"
'

if python3 - "$GH43212_SHARED" "$GH43212_PATCH_LOG" "${GH43212_DIR}/headless/v2-headless-archive-sweep.done" <<'PY'; then
import sqlite3, sys
from pathlib import Path
shared_db, patch_log, stamp = sys.argv[1:4]
with sqlite3.connect(shared_db) as c:
    rows = {r[0]: r[1] for r in c.execute("SELECT id, time_archived FROM session_v2")}
assert rows["ses_worker_api_1"] is not None, rows
assert rows["ses_worker_api_1_child"] is None, rows
assert rows["ses_stale_worker"] is not None, rows
assert rows["ses_worker_optout_2"] is None, rows
assert rows["ses_worker_offline_3"] is not None, rows
assert rows["ses_interactive_old"] is None, rows
assert rows["ses_recent_worker"] is None, rows
assert rows["ses_busy_worker"] is None, rows
assert rows["ses_active_worker"] is None, rows
patched = Path(patch_log).read_text(encoding="utf-8").splitlines()
assert 'ses_worker_api_1:{"archived": true}' in patched, patched
assert 'ses_stale_worker:{"archived": true}' in patched, patched
assert not any("ses_interactive_old" in line for line in patched), patched
assert Path(stamp).is_file(), "one-time sweep stamp missing"
PY
	_pass "finished V2 worker sessions archive via API and offline fallback; opt-out and sweep guard interactive/recent/busy/active sessions (GH#43212)"
else
	_fail "GH#43212 V2 auto-archive / sweep assertions failed"
fi

# GH#43214: OpenCode V2 supports --private-workload and translates --pure into
# OPENCODE_PURE=1 + OPENCODE_DISABLE_DEFAULT_PLUGINS=1 + --standalone (stripping
# --pure from opencode2 argv) while validating pinned V2 profiles fail-closed.
GH43214_DIR="${SANDBOX}/gh43214-private-v2"
mkdir -p "${GH43214_DIR}/.opencode/plugins"
chmod 700 "$GH43214_DIR" "${GH43214_DIR}/.opencode" "${GH43214_DIR}/.opencode/plugins"
GH43214_SHA=$(
	python3 - "$GH43214_DIR" <<'PY'
import hashlib, json, os, sys
from pathlib import Path
root = Path(sys.argv[1])
denied = [
    "bash", "edit", "external_directory", "glob", "grep", "list", "lsp",
    "question", "read", "skill", "task", "todowrite", "webfetch", "websearch",
]
perms = [{"permission": "*", "action": "deny"}]
perms += [{"permission": name, "action": "deny"} for name in denied]
perms += [{"permission": "provisional_fetch", "action": "allow"}, {"permission": "provisional_submit", "action": "allow"}]
cfg = {
    "$schema": "https://opencode.ai/config.json",
    "autoupdate": False,
    "default_agent": "provisional-adjudicator",
    "enabled_providers": ["openai"],
    "formatter": False,
    "instructions": ["instructions.md"],
    "lsp": False,
    "model": "openai/gpt-5.6-sol",
    "plugins": [],
    "share": "disabled",
    "snapshot": False,
    "agents": {
        "provisional-adjudicator": {
            "description": "Adjudicates one protected award batch through fixed, capability-restricted tools.",
            "mode": "primary",
            "model": "openai/gpt-5.6-sol",
            "permissions": perms,
            "steps": 12,
        }
    },
}
files = {
    ".opencode/opencode.json": json.dumps(cfg, indent=2) + "\n",
    ".opencode/plugins/provisional_tools.mjs": "export default { id: 'provisional-tools', async setup() {} };\n",
    "instructions.md": "Private instructions.\n",
    "jobs.jsonl": "{\"id\":\"job-1\"}\n",
    "fetch-audit.jsonl": "",
    "results.pending.jsonl": "",
}
for rel, content in files.items():
    p = root / rel
    p.write_text(content, encoding="utf-8")
    os.chmod(p, 0o600)
digest = hashlib.sha256()
for rel in (".opencode/opencode.json", ".opencode/plugins/provisional_tools.mjs", "instructions.md", "jobs.jsonl"):
    data = (root / rel).read_bytes()
    digest.update(rel.encode("utf-8") + b"\0" + str(len(data)).encode("ascii") + b"\0" + data)
print(digest.hexdigest())
PY
)

gh43214_res=$(bash -c '
	set -euo pipefail
	export AIDEVOPS_OPENCODE_PROFILE="v2"
	export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="openai"
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	_headless_opencode_profile_is_v2() { return 0; }

	# 1. Arg validation accepts --pure and --standalone on V2, rejects --print-logs
	private_workload=1 role="triage"
	session_key="private-0123456789abcdef0123456789abcdef"
	title="Private workload" prompt="$PRIVATE_WORKLOAD_PROMPT" prompt_file=""
	model_override="openai/gpt-5.6-sol" agent_name="provisional-adjudicator"
	variant_override="" headless_runtime="opencode" detach=0
	private_profile_sha256="'"${GH43214_SHA}"'"
	extra_args=("--pure"); rc_pure=0; _validate_private_workload_args >/dev/null 2>&1 || rc_pure=$?
	extra_args=("--standalone"); rc_standalone=0; _validate_private_workload_args >/dev/null 2>&1 || rc_standalone=$?
	extra_args=("--print-logs"); rc_bad=0; _validate_private_workload_args >/dev/null 2>&1 || rc_bad=$?

	# 2. --pure translation strips --pure, injects --standalone, exports OPENCODE_PURE + no default plugins
	unset OPENCODE_PURE OPENCODE_DISABLE_DEFAULT_PLUGINS
	_oc_cmd=(opencode2 run --pure --agent provisional-adjudicator "hi")
	_invoke_opencode_translate_v2_pure_flag
	_invoke_opencode_ensure_v2_standalone
	translated="${_oc_cmd[*]}"
	pure_env="${OPENCODE_PURE:-unset}:${OPENCODE_DISABLE_DEFAULT_PLUGINS:-unset}"

	# 3. Private sandbox passthrough lets V2 pure/no-plugins toggles cross without leaking credentials
	csv=$(
		AIDEVOPS_PRIVATE_WORKLOAD=1 OPENCODE_PURE=1 OPENCODE_DISABLE_DEFAULT_PLUGINS=1 \
			OPENAI_API_KEY="secret-must-not-pass" XDG_DATA_HOME="/tmp/iso" \
			build_sandbox_passthrough_csv "openai" "triage"
	)
	csv_ok=0
	if [[ ",${csv}," == *",OPENCODE_PURE,"* && ",${csv}," == *",OPENCODE_DISABLE_DEFAULT_PLUGINS,"* && ",${csv}," != *",OPENAI_API_KEY,"* ]]; then
		csv_ok=1
	fi

	# 4. V2 profile validator accepts pinned profile and rejects bad hash
	rc_val=0
	_validate_private_workload_profile "'"${GH43214_DIR}"'" "openai/gpt-5.6-sol" "provisional-adjudicator" "'"${GH43214_SHA}"'" >/dev/null 2>&1 || rc_val=$?
	rc_bad_hash=0
	_validate_private_workload_profile "'"${GH43214_DIR}"'" "openai/gpt-5.6-sol" "provisional-adjudicator" "0000000000000000000000000000000000000000000000000000000000000000" >/dev/null 2>&1 || rc_bad_hash=$?

	printf "%s|%s|%s|%s|%s|%s|%s|%s\n" "$rc_pure" "$rc_standalone" "$rc_bad" "$translated" "$pure_env" "$csv_ok" "$rc_val" "$rc_bad_hash"
')
if [[ "$gh43214_res" == "0|0|1|opencode2 run --standalone --agent provisional-adjudicator hi|1:1|1|0|1" ]]; then
	_pass "OpenCode V2 private-workload translates --pure to OPENCODE_PURE+--standalone and validates pinned V2 profile fail-closed (GH#43214)"
else
	_fail "GH#43214 V2 private workload mismatch: '$gh43214_res'"
fi

# Verify V2 profile validator rejects non-empty external plugins array even with valid hash
if python3 - "$GH43214_DIR" "${SCRIPTS_DIR}/headless-private-profile-validator.py" <<'PY'; then
import hashlib, json, os, subprocess, sys
from pathlib import Path
root, validator = Path(sys.argv[1]), sys.argv[2]
cfg_path = root / ".opencode/opencode.json"
cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
cfg["plugins"] = ["untrusted-external-plugin"]
cfg_path.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
os.chmod(cfg_path, 0o600)
digest = hashlib.sha256()
for rel in (".opencode/opencode.json", ".opencode/plugins/provisional_tools.mjs", "instructions.md", "jobs.jsonl"):
    data = (root / rel).read_bytes()
    digest.update(rel.encode("utf-8") + b"\0" + str(len(data)).encode("ascii") + b"\0" + data)
res = subprocess.run([sys.executable, validator, "--profile", "v2", str(root), "openai/gpt-5.6-sol", "provisional-adjudicator", "openai", digest.hexdigest()], capture_output=True)
assert res.returncode == 1, res.returncode
PY
	_pass "OpenCode V2 private profile validator rejects non-empty external plugins array (GH#43214)"
else
	_fail "GH#43214 V2 validator allowed non-empty plugins array"
fi

# GH#43482: _merge_worker_db, _verify_worker_db_merge, and _seed_worker_db_session_context
# preserve instruction_blob, blob, codemode_repl_blob, and unowned blob_v2 rows, and
# _verify_worker_db_merge fails closed when a merged instruction_state hash is missing.
GH43482_SHARED="${SANDBOX}/gh43482-v2/data/opencode/opencode.db"
GH43482_WORKER_DIR="${SANDBOX}/gh43482-worker"
GH43482_WORKER_DB="${GH43482_WORKER_DIR}/opencode/opencode.db"
GH43482_SEED_DIR="${SANDBOX}/gh43482-seeded"
mkdir -p "${GH43482_SHARED%/*}" "${GH43482_WORKER_DB%/*}" "${GH43482_SEED_DIR}/opencode"
gh43482_h1="a111111111111111111111111111111111111111111111111111111111111111"
gh43482_h2="b222222222222222222222222222222222222222222222222222222222222222"
gh43482_h_shared="c333333333333333333333333333333333333333333333333333333333333333"
gh43482_now=$(($(date +%s) * 1000))
sqlite3 "$GH43482_WORKER_DB" <<SQL
CREATE TABLE project (id text PRIMARY KEY, worktree text NOT NULL, name text, time_created integer NOT NULL, time_updated integer NOT NULL, sandboxes text NOT NULL);
CREATE TABLE session_v2 (id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL, directory text NOT NULL, title text NOT NULL, version text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE instruction_state (session_id text PRIMARY KEY, epoch_start integer NOT NULL, through_seq integer NOT NULL, initial_values text NOT NULL, current_values text NOT NULL);
CREATE TABLE instruction_blob (hash text PRIMARY KEY, value text NOT NULL);
CREATE TABLE blob (hash text PRIMARY KEY, mime text NOT NULL, bytes integer NOT NULL, data blob NOT NULL, time_created integer NOT NULL);
CREATE TABLE blob_ref (session_id text NOT NULL, message_id text NOT NULL, hash text NOT NULL, seq integer NOT NULL, PRIMARY KEY(session_id, message_id, hash));
CREATE TABLE codemode_repl_blob (hash text PRIMARY KEY, bytes integer NOT NULL, data blob NOT NULL);
CREATE TABLE codemode_repl_blob_ref (session_id text NOT NULL, hash text NOT NULL, PRIMARY KEY(session_id, hash));
CREATE TABLE blob_v2 (id text PRIMARY KEY, session_id text, hash text NOT NULL, mime text NOT NULL, bytes integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE blob_ref_v2 (session_id text NOT NULL, message_id text NOT NULL, blob_id text NOT NULL, seq integer NOT NULL, PRIMARY KEY(session_id, message_id, blob_id));

INSERT INTO project VALUES ('p_43482', '/repo/43482', 'P43482', ${gh43482_now}, ${gh43482_now}, '[]');
INSERT INTO session_v2 VALUES ('ses_43482', 'p_43482', NULL, 's43482', '/repo/43482', 'GH43482 worker', '2.6.6', ${gh43482_now}, ${gh43482_now});
INSERT INTO session_message VALUES ('m_43482', 'ses_43482', 'user', 1, ${gh43482_now}, ${gh43482_now}, '{"text":"hi"}');
INSERT INTO instruction_blob VALUES ('${gh43482_h1}', 'initial instruction payload');
INSERT INTO instruction_blob VALUES ('${gh43482_h2}', 'current instruction payload');
INSERT INTO instruction_state VALUES ('ses_43482', 1, 2, '{"core/instructions":"${gh43482_h1}"}', '{"core/instructions":"${gh43482_h2}"}');
INSERT INTO blob VALUES ('blob_h1', 'text/plain', 5, X'68656c6c6f', ${gh43482_now});
INSERT INTO blob_ref VALUES ('ses_43482', 'm_43482', 'blob_h1', 1);
INSERT INTO codemode_repl_blob VALUES ('repl_h1', 3, X'616263');
INSERT INTO codemode_repl_blob_ref VALUES ('ses_43482', 'repl_h1');
INSERT INTO blob_v2 VALUES ('bv2_unowned', NULL, 'sha_unowned', 'text/plain', 4, ${gh43482_now}, ${gh43482_now});
INSERT INTO blob_ref_v2 VALUES ('ses_43482', 'm_43482', 'bv2_unowned', 1);
SQL
sqlite3 "$GH43482_WORKER_DB" .schema | sqlite3 "$GH43482_SHARED"
# Pre-populate a shared blob that must never be deleted by a worker merge
sqlite3 "$GH43482_SHARED" "INSERT INTO instruction_blob VALUES ('${gh43482_h_shared}', 'other session shared blob');"
sqlite3 "$GH43482_WORKER_DB" .schema | sqlite3 "${GH43482_SEED_DIR}/opencode/opencode.db"

gh43482_res=$(
	AIDEVOPS_OPENCODE_PROFILE="v2" AIDEVOPS_OPENCODE_V2_ROOT="${SANDBOX}/gh43482-v2" \
		AIDEVOPS_OPENCODE_V2_DATA_HOME="" \
		GH43482_H_SHARED="${gh43482_h_shared}" GH43482_H2="${gh43482_h2}" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/headless-runtime-helper.sh" >/dev/null
	_merge_worker_db "'"${GH43482_WORKER_DIR}"'"
	_verify_worker_db_merge "'"${GH43482_WORKER_DB}"'" "'"${GH43482_SHARED}"'"
	missing_after_merge=$(sqlite3 "'"${GH43482_SHARED}"'" "SELECT COUNT(*) FROM instruction_state i, json_each(i.current_values) j LEFT JOIN instruction_blob b ON b.hash = j.value WHERE i.session_id = '\''ses_43482'\'' AND length(j.value) = 64 AND b.hash IS NULL;")
	shared_kept=$(sqlite3 "'"${GH43482_SHARED}"'" "SELECT COUNT(*) FROM instruction_blob WHERE hash = '\''${GH43482_H_SHARED}'\'';")
	blobs_merged=$(sqlite3 "'"${GH43482_SHARED}"'" "SELECT (SELECT COUNT(*) FROM instruction_blob) || \":\" || (SELECT COUNT(*) FROM blob) || \":\" || (SELECT COUNT(*) FROM codemode_repl_blob) || \":\" || (SELECT COUNT(*) FROM blob_v2 WHERE id = '\''bv2_unowned'\'');")
	_seed_worker_db_session_context "'"${GH43482_SEED_DIR}"'" "ses_43482"
	blobs_seeded=$(sqlite3 "'"${GH43482_SEED_DIR}"'/opencode/opencode.db" "SELECT (SELECT COUNT(*) FROM instruction_blob) || \":\" || (SELECT COUNT(*) FROM blob) || \":\" || (SELECT COUNT(*) FROM codemode_repl_blob) || \":\" || (SELECT COUNT(*) FROM blob_v2 WHERE id = '\''bv2_unowned'\'');")
	sqlite3 "'"${GH43482_SHARED}"'" "DELETE FROM instruction_blob WHERE hash = '\''${GH43482_H2}'\'';"
	verify_missing_rc=0
	_verify_worker_db_merge "'"${GH43482_WORKER_DB}"'" "'"${GH43482_SHARED}"'" >/dev/null 2>&1 || verify_missing_rc=$?
	printf "%s|%s|%s|%s|%s\n" "$missing_after_merge" "$shared_kept" "$blobs_merged" "$blobs_seeded" "$verify_missing_rc"
'
)
if [[ "$gh43482_res" == "0|1|3:1:1:1|2:1:1:1|1" ]]; then
	_pass "worker DB merge, verify, and resume seed preserve instruction_blob and sibling blobs and fail closed on missing blob (GH#43482)"
else
	_fail "GH#43482 blob preservation mismatch: '$gh43482_res'"
fi

printf '\nV2 headless lifecycle tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
