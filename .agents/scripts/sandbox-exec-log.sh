#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Sandbox Exec -- Logging, Secret Guard and Command Policy
# =============================================================================
# Execution logging, secret-IO guard, output redaction and command policy.
# Split verbatim from sandbox-exec-helper.sh (GH#42444).
#
# Usage: source "${SCRIPT_DIR}/sandbox-exec-log.sh"
#
# Dependencies:
#   - shared-constants.sh, process-safety-lib.sh and the constants defined in
#     sandbox-exec-helper.sh (sourced by the orchestrator)
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
declare -F _sandbox_attempt_id >/dev/null && return 0

_sandbox_attempt_id() {
	local raw_attempt_id="${AIDEVOPS_ATTEMPT_ID:-}"
	if [[ "$raw_attempt_id" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]]; then
		printf '%s' "$raw_attempt_id"
	else
		printf '%s' "$SANDBOX_ATTEMPT_UNKNOWN"
	fi
	return 0
}

log_sandbox() {
	local level="$1"
	local msg="$2"
	local attempt_id=""
	attempt_id=$(_sandbox_attempt_id)
	printf '[%s] [%s] [%s] %s attempt_id=%s\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$LOG_PREFIX" "$level" "$msg" "$attempt_id" >&2
	return 0
}

# Log execution to JSONL audit trail
log_execution() {
	local command="$1"
	local exit_code="$2"
	local duration="$3"
	local timeout_used="$4"
	local network_blocked="${5:-false}"
	local passthrough_vars="${6:-}"
	local egress_state="${7:-not-evaluated}"
	local egress_backend="${8:-none}"
	local timestamp=""
	local attempt_id=""
	timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	attempt_id=$(_sandbox_attempt_id)

	mkdir -p "$(dirname "$SANDBOX_LOG")"

	# Truncate command for logging (no secrets, max 500 chars)
	local logged_cmd="${command:0:500}"

	# Use jq to safely generate the JSON log entry — prevents JSON/log injection
	# via backslashes, newlines, or other special characters in the command string.
	local log_entry
	log_entry=$(jq -n \
		--arg ts "$timestamp" \
		--arg cmd "$logged_cmd" \
		--argjson exit "$exit_code" \
		--argjson duration "$duration" \
		--argjson timeout "$timeout_used" \
		--argjson network_blocked "$network_blocked" \
		--arg passthrough "$passthrough_vars" \
		--arg egress_state "$egress_state" \
		--arg egress_backend "$egress_backend" \
		--arg attempt_id "$attempt_id" \
		'{ts: $ts, cmd: $cmd, exit: $exit, duration_s: $duration, timeout: $timeout, network_blocked: $network_blocked, passthrough: $passthrough, egress_state: $egress_state, egress_backend: $egress_backend, attempt_id: $attempt_id}')

	printf '%s\n' "$log_entry" >>"$SANDBOX_LOG"
	return 0
}

# Detect high-risk commands that could expose secret values in transcript output.
# Returns 0 and prints a reason when command should be blocked.
# Returns 1 when command appears safe.
_sandbox_secret_block_reason() {
	local command="$1"
	local normalized
	normalized="$(printf '%s' "$command" | tr '[:upper:]' '[:lower:]')"

	if [[ "$normalized" =~ (^|[[:space:];|&])(gopass|pass)[[:space:]]+(show|cat)([[:space:]]|$) ]]; then
		echo "password manager value read command"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])op[[:space:]]+read([[:space:]]|$) ]]; then
		echo "1Password secret read command"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])(cat|less|more|tail|head|sed|awk)[[:space:]].*(^|[[:space:]/])((id_(rsa|dsa|ecdsa|ed25519))|\.env([^[:space:]]*)?|credentials\.(sh|json|ya?ml)|[^[:space:]]*secret[^[:space:]]*|[^[:space:]]*password[^[:space:]]*|[^[:space:]]*passwd[^[:space:]]*|[^[:space:]]*\.(pem|key|p12|pfx|kdbx|age|asc|gpg))($|[[:space:];|&]) ]]; then
		echo "file read command targeting likely secret material"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])(cat|less|more|tail|head|sed|awk)[[:space:]].*(^|[[:space:]/])(\.ssh|\.gnupg|\.aws|\.azure|\.kube|password-store|1password|op-vault)(/|[[:space:];|&]) ]] && [[ ! "$normalized" =~ \.pub($|[[:space:];|&]) ]]; then
		echo "file read command targeting credential-store path"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])(echo|printenv)[[:space:]]+\$?[a-z_][a-z0-9_]*(secret|token|key|password|passwd|pwd|credential|client_secret|access_token)([[:space:];|&]|$) ]]; then
		echo "environment variable value print command"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])env[[:space:]]*\|[[:space:]]*(grep|rg)([[:space:];|&]|$) ]]; then
		echo "environment dump piped to search command"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])kubectl[[:space:]]+get[[:space:]]+secret([[:space:]]|$) ]]; then
		echo "kubernetes secret read command"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])docker[[:space:]]+inspect([[:space:]]|$) ]] || [[ "$normalized" =~ (^|[[:space:];|&])docker[[:space:]]+exec[[:space:]].*[[:space:]]env([[:space:];|&]|$) ]]; then
		echo "docker environment inspection command"
		return 0
	fi

	if [[ "$normalized" =~ (^|[[:space:];|&])pm2[[:space:]]+env([[:space:]]|$) ]]; then
		echo "pm2 environment dump command"
		return 0
	fi

	return 1
}

# Determine whether command/output should be treated as secret-tainted.
# Tainted commands get stronger output handling (warning + redaction).
_sandbox_is_secret_tainted_command() {
	local command="$1"
	local normalized
	normalized="$(printf '%s' "$command" | tr '[:upper:]' '[:lower:]')"

	if _sandbox_secret_block_reason "$command" >/dev/null 2>&1; then
		return 0
	fi

	if [[ "$normalized" =~ oauth/access_token|client_secret|access_token|refresh_token|authorization:[[:space:]]*bearer ]]; then
		return 0
	fi

	return 1
}

# Apply Python-based secret redaction to a file, writing result to stdout.
# Arguments: $1=file path
# Caller is responsible for redirecting stdout to stderr if needed.
_sandbox_redact_with_python() {
	local input_file="$1"
	python3 - "$input_file" <<'PY'
import os
import re
import select
import sys

path = sys.argv[1]
try:
    text = open(path, "r", encoding="utf-8", errors="replace").read()
except Exception:
    sys.exit(0)

candidate_values = []
for key, value in os.environ.items():
    upper = key.upper()
    if any(token in upper for token in ["SECRET", "TOKEN", "PASSWORD", "API_KEY", "ACCESS_KEY", "PRIVATE_KEY", "CLIENT_SECRET", "AUTH"]):
        if value and len(value) >= 8:
            candidate_values.append(value)

for value in sorted(set(candidate_values), key=len, reverse=True):
    text = text.replace(value, "[REDACTED_SECRET]")

patterns = [
    (re.compile(r'(?i)(authorization\s*:\s*bearer\s+)([A-Za-z0-9._~+/=-]+)'), r'\1[REDACTED_SECRET]'),
    (re.compile(r'(?i)(access_token|refresh_token|client_secret|api[_-]?key|password|token|secret)(\s*[:=]\s*)("?[^"\s,}]+"?)'), r'\1\2"[REDACTED_SECRET]"'),
]

for pattern, repl in patterns:
    text = pattern.sub(repl, text)

# GH#42433: write in a non-blocking-safe loop without mutating O_NONBLOCK on
# an inherited pipe descriptor (which would alter the parent process's FD).
sys.stdout.flush()
data = memoryview(text.encode("utf-8", errors="surrogateescape"))
fd = sys.stdout.fileno()
written = 0
while written < len(data):
    try:
        n = os.write(fd, data[written:])
    except BlockingIOError:
        select.select([], [fd], [])
        continue
    except BrokenPipeError:
        break
    if n == 0:
        break
    written += n
PY
	return 0
}

# Redact likely secret values from a captured output file.
# Arguments: $1=file path, $2=stream name (stdout|stderr), $3=tainted_flag
_sandbox_emit_redacted_output() {
	local output_file="$1"
	local stream_name="$2"
	local tainted_flag="$3"
	local stderr_stream="stderr"

	if [[ ! -f "$output_file" ]] || [[ ! -s "$output_file" ]]; then
		return 0
	fi

	local truncated_file
	truncated_file="$(mktemp)"
	head -c "$SANDBOX_MAX_OUTPUT_BYTES" "$output_file" >"$truncated_file"

	if [[ "$tainted_flag" == "true" ]]; then
		local warning_msg="[sandbox] WARNING: secret-tainted command detected — output is redacted"
		if [[ "$stream_name" == "$stderr_stream" ]]; then
			printf '%s\n' "$warning_msg" >&2
		else
			printf '%s\n' "$warning_msg"
		fi
	fi

	if command -v python3 >/dev/null 2>&1; then
		if [[ "$stream_name" == "$stderr_stream" ]]; then
			_sandbox_redact_with_python "$truncated_file" >&2
		else
			_sandbox_redact_with_python "$truncated_file"
		fi
	else
		if [[ "$stream_name" == "$stderr_stream" ]]; then
			cat "$truncated_file" >&2
		else
			cat "$truncated_file"
		fi
	fi

	rm -f "$truncated_file"
	return 0
}

# Enforce the shared runtime-neutral command safety floor.
# Arguments:
#   $1 - exact argv JSON array
#   $2 - worker ID
#   $3 - allow_secret_io ("true" when operator passed --allow-secret-io)
_sandbox_check_command_policy() {
	local argv_json="$1"
	local worker_id="$2"
	local allow_secret_io="${3:-false}"
	local result=""
	local status=0
	local decision=""
	local rule_id=""
	local reason=""
	local -a policy_args=(
		"$COMMAND_POLICY_HELPER"
		check-command
		--worker
		--worker-id "$worker_id"
		--cwd "$PWD"
		--argv-json "$argv_json"
	)

	if [[ ! -f "$COMMAND_POLICY_HELPER" ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Required command policy helper is unavailable: ${COMMAND_POLICY_HELPER}"
		return 1
	fi
	if [[ "$allow_secret_io" == "true" ]]; then
		policy_args+=(--allow-secret-io)
	fi
	result="$(python3 "${policy_args[@]}")" || status=$?
	decision="$(printf '%s' "$result" | jq -r '.decision // empty' 2>/dev/null)" || decision=""
	rule_id="$(printf '%s' "$result" | jq -r '.rule_id // "policy.invalid-response"' 2>/dev/null)" || rule_id="policy.invalid-response"
	reason="$(printf '%s' "$result" | jq -r '.reason // "command policy returned an invalid response"' 2>/dev/null)" || reason="command policy returned an invalid response"
	if [[ "$status" -eq 0 && "$decision" == "allow" ]]; then
		return 0
	fi
	log_sandbox "$SANDBOX_ERROR_LEVEL" "Command policy denied execution (${decision:-forbid}, ${rule_id}): ${reason}"
	return 1
}

# Serialize exact argv without shell joining or delimiter ambiguity.
_sandbox_argv_json() {
	python3 - "$@" <<'PY'
import json
import sys

print(json.dumps(sys.argv[1:]))
PY
	return 0
}

# Produce a display-only, shell-escaped command string for logs and legacy
# secret-output heuristics. It is never used for policy decisions or execution.
_sandbox_argv_display() {
	python3 - "$@" <<'PY'
import shlex
import sys

print(" ".join(shlex.quote(arg) for arg in sys.argv[1:]))
PY
	return 0
}

# Produce heuristic-only text for legacy secret-output pattern matching. This
# never feeds policy decisions or command execution; exact argv remains the
# authority for both.
_sandbox_argv_heuristic_text() {
	python3 - "$@" <<'PY'
import sys

print(" ".join(sys.argv[1:]))
PY
	return 0
}

# =============================================================================
# Sandbox Execution
# =============================================================================
