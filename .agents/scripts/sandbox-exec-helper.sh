#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# sandbox-exec-helper.sh — Lightweight execution sandbox for tool/command isolation
# Commands: run | audit | config | help
#
# Wraps command execution with environment clearing, timeout enforcement,
# temp directory isolation, optional network restriction, and network tiering.
# Inspired by OpenFang's WASM sandbox — adapted for shell-native use.
#
# Network tiering (t1412.3): recognized direct network clients have target
# domains classified into tiers (1-5). Tier 5 and direct DNS-exfiltration
# commands are blocked before execution. Tier 4 domains are allowed but flagged.
# Arbitrary interpreter scripts/custom binaries require a lower-layer egress
# backend; command classification is not whole-process network containment.
# See network-tier-helper.sh for the full tier model.
#
# Usage:
#   sandbox-exec-helper.sh run command [args...]
#   sandbox-exec-helper.sh run --timeout 60 --no-network curl example.com
#   sandbox-exec-helper.sh run --network-tiering --worker-id w123 curl example.com
#   sandbox-exec-helper.sh run --allow-secret-io gopass show path  # explicit override
#   sandbox-exec-helper.sh run --passthrough "GITHUB_TOKEN,NPM_TOKEN" npm publish
#   sandbox-exec-helper.sh audit [--last N]
#   sandbox-exec-helper.sh config --show
#   sandbox-exec-helper.sh help
#
# Note: command and its arguments are passed as separate shell words (not a
# single quoted string). This avoids bash -c eval and correctly handles
# arguments containing spaces.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=process-safety-lib.sh
source "${SCRIPT_DIR}/process-safety-lib.sh"
set -euo pipefail

LOG_PREFIX="SANDBOX"

# =============================================================================
# Constants
# =============================================================================

readonly SANDBOX_DIR="${HOME}/.aidevops/.agent-workspace/sandbox"
readonly SANDBOX_LOG="${SANDBOX_DIR}/executions.jsonl"
readonly SANDBOX_TMP_BASE="${SANDBOX_DIR}/tmp"
readonly SANDBOX_DEFAULT_TIMEOUT=120
readonly SANDBOX_MAX_TIMEOUT=21600
readonly SANDBOX_MAX_OUTPUT_BYTES=10485760 # 10MB per stream
readonly SECRET_IO_GUARD_DEFAULT="true"
readonly SANDBOX_ERROR_LEVEL="ERROR"
readonly SANDBOX_ATTEMPT_UNKNOWN="unknown"

# Minimal environment passthrough — only what's needed for basic operation.
# __NIXOS_SET_ENVIRONMENT_DONE (GH#41900): NixOS /etc/zshenv re-sources
# set-environment when this marker is absent, and that replaces PATH, so a
# worker's `$SHELL -c` lost nvm node and ~/.local/bin that the parent PATH had.
# It is passed only when the parent set it; other platforms never do.
readonly DEFAULT_PASSTHROUGH="PATH HOME USER LANG TERM SHELL __NIXOS_SET_ENVIRONMENT_DONE"

# Runtime-neutral shell-command policy helper
readonly COMMAND_POLICY_HELPER="${AIDEVOPS_COMMAND_POLICY_HELPER:-${SCRIPT_DIR}/command-policy-helper.py}"
readonly NETWORK_TIER_HELPER="${AIDEVOPS_NETWORK_TIER_HELPER:-${SCRIPT_DIR}/network-tier-helper.sh}"

# =============================================================================
# Helpers
# =============================================================================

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

sys.stdout.write(text)
PY
	return 0
}

# Redact likely secret values from a captured output file.
# Arguments: $1=file path, $2=stream name (stdout|stderr), $3=tainted_flag
_sandbox_emit_redacted_output() {
	local output_file="$1"
	local stream_name="$2"
	local tainted_flag="$3"

	if [[ ! -f "$output_file" ]] || [[ ! -s "$output_file" ]]; then
		return 0
	fi

	local truncated_file
	truncated_file="$(mktemp)"
	head -c "$SANDBOX_MAX_OUTPUT_BYTES" "$output_file" >"$truncated_file"

	if [[ "$tainted_flag" == "true" ]]; then
		local warning_msg="[sandbox] WARNING: secret-tainted command detected — output is redacted"
		if [[ "$stream_name" == "stderr" ]]; then
			printf '%s\n' "$warning_msg" >&2
		else
			printf '%s\n' "$warning_msg"
		fi
	fi

	if command -v python3 >/dev/null 2>&1; then
		if [[ "$stream_name" == "stderr" ]]; then
			_sandbox_redact_with_python "$truncated_file" >&2
		else
			_sandbox_redact_with_python "$truncated_file"
		fi
	else
		if [[ "$stream_name" == "stderr" ]]; then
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
_sandbox_check_command_policy() {
	local argv_json="$1"
	local worker_id="$2"
	local result=""
	local status=0
	local decision=""
	local rule_id=""
	local reason=""

	if [[ ! -f "$COMMAND_POLICY_HELPER" ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Required command policy helper is unavailable: ${COMMAND_POLICY_HELPER}"
		return 1
	fi
	result="$(python3 "$COMMAND_POLICY_HELPER" check-command --worker --worker-id "$worker_id" --cwd "$PWD" --argv-json "$argv_json")" || status=$?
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

# Identities already appended to the current snapshot file
# (" pid:pgid:start "), so each descendant is written once per process group
# it is observed in instead of once per poll tick.
_SANDBOX_SNAPSHOT_SEEN=" "
_SANDBOX_SNAPSHOT_SEEN_FILE=""
# Fields set by _sandbox_read_proc_stat and _sandbox_child_state.
_SANDBOX_STAT_STATE=""
_SANDBOX_STAT_PGID=""
_SANDBOX_STAT_START=""
_SANDBOX_CHILD_STATE=""

# Read /proc/<pid>/stat with shell builtins only (no fork). Sets
# _SANDBOX_STAT_STATE, _SANDBOX_STAT_PGID and _SANDBOX_STAT_START (field 22,
# the same identity value _sandbox_get_proc_starttime returns on Linux).
# Returns 1 when the process is gone or its stat is unreadable.
# Arguments: $1 - PID
_sandbox_read_proc_stat() {
	local rps_pid="${1:-}"
	local rps_line=""
	local -a rps_fields=()

	_SANDBOX_STAT_STATE=""
	_SANDBOX_STAT_PGID=""
	_SANDBOX_STAT_START=""
	{ IFS= read -r rps_line <"/proc/${rps_pid}/stat"; } 2>/dev/null || return 1
	# comm (field 2) may contain spaces and parentheses; drop through the last ") ".
	read -r -a rps_fields <<<"${rps_line##*) }"
	_SANDBOX_STAT_STATE="${rps_fields[0]:-}"
	_SANDBOX_STAT_PGID="${rps_fields[2]:-}"
	_SANDBOX_STAT_START="${rps_fields[19]:-}"
	[[ -n "$_SANDBOX_STAT_STATE" ]] || return 1
	return 0
}

# Set _SANDBOX_CHILD_STATE to the process state, or empty when it is gone.
# Linux reads /proc without forking; other platforms use ps.
# Arguments: $1 - PID
_sandbox_child_state() {
	local cs_pid="${1:-}"

	_SANDBOX_CHILD_STATE=""
	if [[ -d /proc/self ]]; then
		_sandbox_read_proc_stat "$cs_pid" && _SANDBOX_CHILD_STATE="$_SANDBOX_STAT_STATE"
		return 0
	fi
	# Strip whitespace with an expansion: a `tr` fork per poll per worker is
	# measurable on a saturated macOS runner (GH#38858).
	_SANDBOX_CHILD_STATE="$(ps -o stat= -p "$cs_pid" 2>/dev/null)" || true
	_SANDBOX_CHILD_STATE="${_SANDBOX_CHILD_STATE//[[:space:]]/}"
	return 0
}

# Append one descendant identity unless it is already in the snapshot.
# The PGID is part of the key: a descendant first seen between fork() and its
# own setsid()/setpgid() must get a second row once it has escaped, or cleanup
# only holds the stale PGID, fails revalidation and leaves the escaped group
# running (GH#38858). Cleanup skips rows whose PGID no longer matches.
# Arguments: $1 - snapshot file, $2 - PID, $3 - PGID, $4 - start identity
_sandbox_snapshot_record() {
	local rec_file="$1"
	local rec_pid="$2"
	local rec_pgid="$3"
	local rec_start="$4"

	[[ -n "$rec_start" ]] || return 0
	case "$_SANDBOX_SNAPSHOT_SEEN" in
	*" ${rec_pid}:${rec_pgid}:${rec_start} "*) return 0 ;;
	esac
	_SANDBOX_SNAPSHOT_SEEN="${_SANDBOX_SNAPSHOT_SEEN}${rec_pid}:${rec_pgid}:${rec_start} "
	printf '%s\t%s\t%s\n' "$rec_pid" "$rec_pgid" "$rec_start" >>"$rec_file"
	return 0
}

# Linux: walk only the root's subtree through /proc/<pid>/task/<tid>/children
# (CONFIG_PROC_CHILDREN) using builtins. The cost depends on the subtree, not
# on how many processes run on the host (GH#36843).
# Arguments: $1 - root PID, $2 - snapshot file
_sandbox_snapshot_descendants_proc() {
	local sp_file="$2"
	local sp_queue="$1"
	local sp_next=""
	local sp_pid=""
	local sp_child=""
	local sp_children_file=""
	local sp_line=""
	local sp_depth=0

	while [[ -n "$sp_queue" && "$sp_depth" -lt 64 ]]; do
		sp_next=""
		for sp_pid in $sp_queue; do
			for sp_children_file in "/proc/${sp_pid}/task/"*/children; do
				sp_line=""
				{ IFS= read -r sp_line <"$sp_children_file"; } 2>/dev/null || true
				[[ -n "$sp_line" ]] && sp_next="${sp_next} ${sp_line}"
			done
		done
		sp_queue=""
		for sp_child in $sp_next; do
			[[ "$sp_child" =~ ^[0-9]+$ ]] || continue
			_sandbox_read_proc_stat "$sp_child" || continue
			[[ "$_SANDBOX_STAT_STATE" == "Z" ]] && continue
			_sandbox_snapshot_record "$sp_file" "$sp_child" "$_SANDBOX_STAT_PGID" "$_SANDBOX_STAT_START"
			sp_queue="${sp_queue} ${sp_child}"
		done
		sp_depth=$((sp_depth + 1))
	done
	return 0
}

# Fallback (macOS, or no CONFIG_PROC_CHILDREN): one process-table read and one
# awk pass per snapshot (GH#38858). The previous bash walk re-scanned every row
# once per tree level and forked `ps -o stat=`/`ps -o lstart=` (plus `tr`) for
# every descendant on every 0.5 s poll, which saturated macOS runners. Start
# identities now come from the same read as the parent links, joined with
# single spaces so they stay byte-identical to _sandbox_get_proc_starttime's
# `ps -o lstart= | tr -s ' '` + trim, which cleanup revalidates against.
# Zombies and rows without a start time are skipped, as before.
# Both lstart readers use the POSIX zone string TZ=UTC0: macOS libc reloads a
# zone file (local or TZ=UTC) for every row, which made a ~1,000-row read cost
# ~195 ms CPU and ~0.6 s wall versus ~22 ms CPU with TZ=UTC0.
# awk function shared by the descendant walk and the cleanup sanitizer
# (GH#41029). start_key() maps a start identity to a string that sorts in start
# order: a Linux /proc tick count ("N" + zero-padded digits) or a TZ=UTC0
# lstart "Www Mmm d hh:mm:ss yyyy" ("L" + yyyymmddhhmmss). Anything else, such
# as a row spliced from two process-table reads, maps to "" (invalid).
_SANDBOX_AWK_START_KEY='
	function start_key(s,   f, t, n, mon) {
		if (s ~ /^[0-9]+$/) {
			while (length(s) < 20) s = "0" s
			return "N" s
		}
		n = split(s, f, " ")
		if (n != 5) return ""
		if (f[1] !~ /^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$/) return ""
		mon = index("JanFebMarAprMayJunJulAugSepOctNovDec", f[2])
		if (length(f[2]) != 3 || mon == 0 || (mon - 1) % 3 != 0) return ""
		if (f[3] !~ /^[0-9][0-9]?$/ || f[5] !~ /^[0-9][0-9][0-9][0-9]$/) return ""
		if (f[4] !~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/) return ""
		split(f[4], t, ":")
		# Field ranges only; ps never prints a real row outside them.
		if (f[3] + 0 < 1 || f[3] + 0 > 31 || t[1] + 0 > 23 || t[2] + 0 > 59 || t[3] + 0 > 60) return ""
		return sprintf("L%04d%02d%02d%02d%02d%02d", f[5], (mon + 2) / 3, f[3], t[1], t[2], t[3])
	}
'

# Read `ps -axo pid=,ppid=,pgid=,stat=,lstart=` rows (stdin, or the files
# given) and print the root's live descendants as PID, PGID, start tab rows.
# Rows are only indexed by parent; the cost per host process stays small on a
# ~1,500-process runner (GH#40332).
#
# #aidevops:trust-boundary (GH#41029): a torn shared-table row such as
# `1 3763 S Tue Dec 1 16:27:02 2026` (PID 1, PGID "S") once made launchd a
# "descendant", so cleanup TERMed every app on the host. The table is now
# trusted only when every row is a well-formed 9-column row with a unique PID;
# otherwise the whole read is rejected (exit 3) and this poll records nothing.
# The root's own row must exist (and match $2 when given). A descendant that
# started before the root, or has PID <= 1 or PGID <= 1, cannot be real: the
# walk is rejected (exit 5) rather than trusted around it. A walk that yields
# more than AIDEVOPS_SANDBOX_MAX_DESCENDANTS (default 1024) live descendants
# is treated as corrupt (exit 4). Only the `#ts=` header line is ignored.
# Arguments: $1 - root PID, $2 - root start identity (may be empty),
#   $3.. - optional input files
_sandbox_descendant_rows() {
	local rows_root_pid="$1"
	local rows_root_start="${2:-}"
	local rows_cap="${AIDEVOPS_SANDBOX_MAX_DESCENDANTS:-1024}"
	shift 2 || shift $#
	[[ "$rows_cap" =~ ^[1-9][0-9]*$ ]] || rows_cap=1024
	awk -v root="$rows_root_pid" -v root_start="$rows_root_start" -v cap="$rows_cap" -v errf=/dev/stderr "${_SANDBOX_AWK_START_KEY}"'
		/^#ts=[0-9]+$/ && FNR == 1 { next }
		NF == 0 { next }
		{
			if (NF != 9 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[^0-9:]+$/) { bad++; next }
			start = $5 " " $6 " " $7 " " $8 " " $9
			key = start_key(start)
			if (key == "") { bad++; next }
			if ($1 in at) { dup++; next }
			n++; at[$1] = n; pid[n] = $1; pgid[n] = $3; stat[n] = $4; st[n] = start; sk[n] = key
			kids[$2] = kids[$2] " " n
		}
		END {
			if (bad > 0 || dup > 0) {
				printf "sandbox-exec: rejected corrupt process table (%d malformed, %d duplicate rows)\n", bad, dup > errf
				exit 3
			}
			if (!(root in at)) exit 0
			r = at[root]
			# A /proc tick token (Linux) is not comparable with lstart rows.
			if (root_start != "" && root_start !~ /^[0-9]+$/ && st[r] != root_start) exit 0
			floor = sk[r]
			seen[root] = 1
			queue = kids[root]
			while (queue != "") {
				m = split(queue, idx, " ")
				queue = ""
				for (k = 1; k <= m; k++) {
					i = idx[k]
					if (pid[i] in seen) continue
					seen[pid[i]] = 1
					if (pid[i] + 0 <= 1 || pgid[i] + 0 <= 1 || sk[i] < floor) { rejected++; continue }
					wanted[i] = 1
					if (stat[i] !~ /Z/) live++
					if (pid[i] in kids) queue = queue kids[pid[i]]
				}
			}
			if (rejected > 0) {
				printf "sandbox-exec: rejected process table with %d impossible descendant rows of %s\n", rejected, root > errf
				exit 5
			}
			if (live > cap) {
				printf "sandbox-exec: %d descendants of %s exceed cap %d; snapshot rejected\n", live, root, cap > errf
				exit 4
			}
			for (i = 1; i <= n; i++) {
				if (!(i in wanted) || stat[i] ~ /Z/) continue
				printf "%s\t%s\t%s\n", pid[i], pgid[i], st[i]
			}
		}' "$@"
	return $?
}

# Circuit breaker before any signal is sent (GH#41029). A snapshot row that
# cannot be a descendant of the sandbox child (malformed, PID or PGID <= 1, or
# started before the child's start token when known) proves the snapshot was
# built from a corrupt process table. In the incident such a table also put
# every host process started after the worker into the snapshot, so filtering
# the impossible rows alone is not enough: the whole snapshot is discarded and
# cleanup falls back to the owned process group. Loud by design.
# #aidevops:trust-boundary (GH#41029)
# Arguments: $1 - snapshot file, $2 - child start token (may be empty)
# Returns 0 when the snapshot may be used (or is absent), 1 when it was
# rejected. Rejection does not depend on removing the file: the caller must
# drop the path, so a file that survives a failed `rm` is never read.
_sandbox_snapshot_sanitize() {
	local san_file="$1"
	local san_floor="${2:-}"
	local san_rejected=""

	[[ -n "$san_file" && -f "$san_file" ]] || return 0
	if [[ ! -L "$san_file" ]]; then
		san_rejected="$(awk -F'\t' -v floor_start="$san_floor" "${_SANDBOX_AWK_START_KEY}"'
			BEGIN { floor = start_key(floor_start) }
			NF == 0 { next }
			{
				key = start_key($3)
				ok = (NF == 3 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1 + 0 > 1 && $2 + 0 > 1 && key != "")
				if (ok && floor != "" && substr(key, 1, 1) == substr(floor, 1, 1) && key < floor) ok = 0
				if (!ok) rejected++
			}
			END { print rejected + 0 }' "$san_file" 2>/dev/null)" || san_rejected=""
	fi
	[[ "$san_rejected" == "0" ]] && return 0
	log_sandbox "WARN" "GH#41029: descendant snapshot failed validation (${san_rejected:-unreadable} impossible rows: malformed, PID/PGID <= 1, or started before the sandbox child); signalling no snapshot PIDs"
	rm -f "$san_file" 2>/dev/null || true
	return 1
}

# Set _SANDBOX_PS_TABLE_AGE_US to the age in microseconds of a table file's
# `#ts=` header, or -1 when it is unreadable, malformed or stamped in the future.
# Arguments: $1 - table file, $2 - now in microseconds
_sandbox_ps_table_age() {
	local age_file="$1"
	local age_now_us="$2"
	local age_header=""
	local age_stamp_us=""

	_SANDBOX_PS_TABLE_AGE_US=-1
	{ IFS= read -r age_header <"$age_file"; } 2>/dev/null || return 0
	age_stamp_us="${age_header#\#ts=}"
	[[ "$age_stamp_us" =~ ^[0-9]+$ ]] && ((age_stamp_us <= age_now_us)) || return 0
	_SANDBOX_PS_TABLE_AGE_US=$((age_now_us - age_stamp_us))
	return 0
}

# Exclusively create a file holding only a `#ts=` header (noclobber, no fork).
# Arguments: $1 - file, $2 - now in microseconds
_sandbox_ps_table_create() {
	local create_file="$1"
	local create_now_us="$2"
	local create_restore_noclobber=1
	local create_status=1

	[[ "$-" == *C* ]] && create_restore_noclobber=0
	set -C
	{ printf '#ts=%s\n' "$create_now_us" >"$create_file"; } 2>/dev/null && create_status=0
	((create_restore_noclobber == 0)) || set +C
	return "$create_status"
}

# Claim the refresh lock (a `#ts=` stamped file). The lock only deduplicates
# refreshes; it is never a write target, so reclaiming a lock whose writer
# stalled for two seconds can at worst allow a second concurrent read, never
# two writers sharing one file (GH#41029).
# Arguments: $1 - lock file, $2 - now in microseconds
_sandbox_ps_table_claim() {
	local claim_file="$1"
	local claim_now_us="$2"
	local claim_attempt=""

	for claim_attempt in first retry; do
		_sandbox_ps_table_create "$claim_file" "$claim_now_us" && return 0
		[[ "$claim_attempt" == "first" && -f "$claim_file" && -O "$claim_file" && ! -L "$claim_file" ]] || break
		_sandbox_ps_table_age "$claim_file" "$claim_now_us"
		((_SANDBOX_PS_TABLE_AGE_US < 0 || _SANDBOX_PS_TABLE_AGE_US >= 2000000)) || break
		rm -f "$claim_file" 2>/dev/null || break
	done
	return 1
}

# Release the refresh lock only while it still carries this writer's stamp, so
# a slow writer never drops a lock another writer reclaimed.
# Arguments: $1 - lock file, $2 - this writer's stamp (microseconds)
_sandbox_ps_table_release() {
	local release_file="$1"
	local release_now_us="$2"
	local release_header=""

	{ IFS= read -r release_header <"$release_file"; } 2>/dev/null || return 0
	[[ "$release_header" == "#ts=${release_now_us}" ]] || return 0
	rm -f "$release_file" 2>/dev/null || true
	return 0
}

# Host-wide process table shared by concurrent wait loops (GH#40332). A
# full-table ps costs ~45 ms CPU per ~1,500 processes whatever the columns,
# and every worker's loop read it every 0.5 s, so the watchers' cost grew with
# workers x host processes (~1.3 cores for 16 workers on a saturated runner).
# A table younger than the TTL (default 500 ms = one poll interval, so sampling
# density is unchanged) is reused. Otherwise one loop claims the refresh lock,
# writes a full-table read into its own exclusively created file and renames
# that into place; loops that find a refresh in progress reuse a table up to
# four TTLs old rather than duplicating the read. Writers never share a write
# target: GH#41029 traced host-wide SIGTERMs to two `ps` outputs appended to
# one reclaimed staging file, whose spliced rows made PID 1 look like a
# descendant. The header records the time before ps ran, so the age
# is never understated. Same-user writers could forge rows, but cleanup
# revalidates every PID's PGID and start token live, and such a writer can
# already signal those processes directly. Bash without EPOCHREALTIME, a TTL
# of 0, or a path not owned by this user falls back to direct reads.
# Prints the path of a table the caller should read, or nothing.
_sandbox_shared_ps_table() {
	local table_ttl_ms="${AIDEVOPS_SANDBOX_PS_TABLE_TTL_MS:-500}"
	local table_dir="${AIDEVOPS_SANDBOX_PS_TABLE_DIR:-$SANDBOX_DIR}"
	# Versioned name (GH#41029): long-running workers still on the old
	# shared-staging writer keep publishing `ps-table`; never read theirs.
	local table_file="${table_dir}/ps-table-v2"
	local table_lock="${table_file}.lock"
	local table_now_us="${EPOCHREALTIME:-}"
	local table_tmp=""
	local table_ttl_us=0
	local table_age_us=-1

	[[ "$table_ttl_ms" =~ ^[0-9]+$ ]] && ((table_ttl_ms > 0)) || return 0
	table_ttl_us=$((table_ttl_ms * 1000))
	table_now_us="${table_now_us//[!0-9]/}"
	[[ -n "$table_now_us" ]] || return 0
	table_tmp="${table_file}.tmp.${BASHPID:-$$}.${table_now_us}"
	[[ -d "$table_dir" && -O "$table_dir" && ! -L "$table_dir" ]] || return 0
	if [[ -e "$table_file" || -L "$table_file" ]]; then
		[[ -f "$table_file" && -O "$table_file" && ! -L "$table_file" ]] || return 0
		_sandbox_ps_table_age "$table_file" "$table_now_us"
		table_age_us="$_SANDBOX_PS_TABLE_AGE_US"
		if ((table_age_us >= 0 && table_age_us < table_ttl_us)); then
			printf '%s\n' "$table_file"
			return 0
		fi
	fi
	if ! _sandbox_ps_table_claim "$table_lock" "$table_now_us"; then
		if ((table_age_us >= 0 && table_age_us < table_ttl_us * 4)); then
			printf '%s\n' "$table_file"
		fi
		return 0
	fi
	# Never remove a temp path this call did not create.
	if ! _sandbox_ps_table_create "$table_tmp" "$table_now_us"; then
		_sandbox_ps_table_release "$table_lock" "$table_now_us"
		return 0
	fi
	if TZ=UTC0 LC_ALL=C ps -axo pid=,ppid=,pgid=,stat=,lstart= >>"$table_tmp" 2>/dev/null &&
		mv -f "$table_tmp" "$table_file" 2>/dev/null; then
		_sandbox_ps_table_release "$table_lock" "$table_now_us"
		printf '%s\n' "$table_file"
		return 0
	fi
	rm -f "$table_tmp" 2>/dev/null || true
	_sandbox_ps_table_release "$table_lock" "$table_now_us"
	return 0
}

# Arguments: $1 - root PID, $2 - snapshot file, $3 - "fresh" bypasses the
# shared table (cleanup's last look before signalling must not be stale),
# $4 - root start identity (may be empty)
# A rejected (corrupt or over-cap) read records nothing for this sample; its
# reason goes to stderr (GH#41029).
_sandbox_snapshot_descendants_ps() {
	local ps_root_pid="$1"
	local ps_file="$2"
	local ps_mode="${3:-shared}"
	local ps_root_start="${4:-}"
	local ps_rows=""
	local ps_pid=""
	local ps_pgid=""
	local ps_start=""
	local ps_table=""

	[[ "$ps_mode" == "fresh" ]] || ps_table="$(_sandbox_shared_ps_table)"
	if [[ -n "$ps_table" ]]; then
		ps_rows="$(_sandbox_descendant_rows "$ps_root_pid" "$ps_root_start" "$ps_table")" || return 0
	else
		ps_rows="$(TZ=UTC0 LC_ALL=C ps -axo pid=,ppid=,pgid=,stat=,lstart= 2>/dev/null |
			_sandbox_descendant_rows "$ps_root_pid" "$ps_root_start")" || return 0
	fi
	[[ -n "$ps_rows" ]] || return 0
	while IFS=$'\t' read -r ps_pid ps_pgid ps_start; do
		_sandbox_snapshot_record "$ps_file" "$ps_pid" "$ps_pgid" "$ps_start"
	done <<<"$ps_rows"
	return 0
}

# Record descendant identities while the original parent still owns them.
# Entries are append-only because a detached descendant may be reparented before
# the next sample. Cleanup revalidates every PID against its start token.
# Arguments: $1 - root PID, $2 - snapshot file, $3 - optional "fresh" (the
# macOS fallback then skips the shared process table), $4 - optional root
# start identity (the ps fallback then ignores a table whose root row is a
# different process, GH#41029)
_sandbox_snapshot_descendants() {
	local snapshot_root_pid="${1:-}"
	local snapshot_file="${2:-}"
	local snapshot_mode="${3:-shared}"
	local snapshot_root_start="${4:-}"

	# #aidevops:trust-boundary (GH#40830): a root of 0/1 or this shell would
	# record every launchd/init child (or our own ancestry) as "descendants".
	[[ "$snapshot_root_pid" =~ ^[1-9][0-9]*$ && "$snapshot_root_pid" != "1" && -n "$snapshot_file" ]] || return 0
	[[ "$snapshot_root_pid" != "$$" && "$snapshot_root_pid" != "${BASHPID:-$$}" ]] || return 0
	if [[ "$_SANDBOX_SNAPSHOT_SEEN_FILE" != "$snapshot_file" ]]; then
		_SANDBOX_SNAPSHOT_SEEN=" "
		_SANDBOX_SNAPSHOT_SEEN_FILE="$snapshot_file"
	fi
	if [[ -r "/proc/$$/task/$$/children" ]]; then
		_sandbox_snapshot_descendants_proc "$snapshot_root_pid" "$snapshot_file"
		return 0
	fi
	_sandbox_snapshot_descendants_ps "$snapshot_root_pid" "$snapshot_file" "$snapshot_mode" "$snapshot_root_start"
	return 0
}

_sandbox_snapshot_identity_matches() {
	local identity_pid="${1:-}"
	local identity_pgid="${2:-}"
	local identity_token="${3:-}"
	local identity_current_pgid=""
	local identity_current_token=""
	local identity_stat_content=""
	local identity_after_comm=""
	local -a identity_fields=()

	[[ "$identity_pid" =~ ^[1-9][0-9]*$ && "$identity_pid" != "1" && -n "$identity_token" ]] || return 1
	[[ "$identity_pgid" =~ ^[1-9][0-9]*$ && "$identity_pgid" != "1" ]] || return 1
	if [[ -f "/proc/${identity_pid}/stat" ]]; then
		IFS= read -r identity_stat_content <"/proc/${identity_pid}/stat" || return 1
		identity_after_comm="${identity_stat_content##*) }"
		read -r -a identity_fields <<<"$identity_after_comm"
		[[ "${identity_fields[2]:-}" == "$identity_pgid" && "${identity_fields[19]:-}" == "$identity_token" ]] || return 1
	else
		identity_current_token="$(_sandbox_get_proc_starttime "$identity_pid")"
		[[ -n "$identity_current_token" && "$identity_current_token" == "$identity_token" ]] || return 1
		identity_current_pgid="$(ps -o pgid= -p "$identity_pid" 2>/dev/null | tr -d '[:space:]')" || return 1
		[[ -n "$identity_current_pgid" && "$identity_current_pgid" == "$identity_pgid" ]] || return 1
	fi
	return 0
}

# Return 0 when a snapshot row in process group $1 still matches its recorded
# identity, proving the group is the one this sandbox spawned (GH#40830).
# Arguments: $1 - PGID, $2 - descendant identity snapshot file
_sandbox_group_has_verified_member() {
	local member_pgid="${1:-}"
	local member_file="${2:-}"
	local member_pid="" member_row_pgid="" member_token=""
	[[ -n "$member_pgid" && -n "$member_file" && -f "$member_file" ]] || return 1
	while IFS=$'\t' read -r member_pid member_row_pgid member_token; do
		[[ "$member_row_pgid" == "$member_pgid" ]] || continue
		_sandbox_snapshot_identity_matches "$member_pid" "$member_row_pgid" "$member_token" && return 0
	done <"$member_file"
	return 1
}

# Terminate the sandbox child's process group, or the direct child when no
# owned group exists. TERM, brief grace, then KILL survivors.
# Arguments: $1 - child PGID (may be empty), $2 - child PID (may be empty),
#   $3 - "true" when the child PID is a verified live descendant,
#   $4 - descendant identity snapshot file, $5 - this shell's PGID
_sandbox_kill_owned_child() {
	local kc_pgid="${1:-}"
	local kc_pid="${2:-}"
	local kc_owned="${3:-false}"
	local kc_snapshot_file="${4:-}"
	local kc_self_pgid="${5:-}"

	if [[ -n "$kc_pgid" && -n "$kc_self_pgid" && "$kc_pgid" == "$kc_self_pgid" ]]; then
		kc_pgid=""
	fi
	# #aidevops:trust-boundary (GH#40830): `kill -- -1` targets every process
	# we may signal; only a PGID > 1 whose leader is still ours, or that has an
	# identity-verified snapshot member, is a group this sandbox owns.
	if [[ -n "$kc_pgid" ]]; then
		if [[ ! "$kc_pgid" =~ ^[1-9][0-9]*$ || "$kc_pgid" == "1" ]]; then
			kc_pgid=""
		elif [[ "$kc_owned" != "true" ]] &&
			! _sandbox_group_has_verified_member "$kc_pgid" "$kc_snapshot_file"; then
			kc_pgid=""
		fi
	fi

	if [[ -n "$kc_pgid" ]]; then
		local kc_group_target="-${kc_pgid}"
		# SIGTERM first — allow graceful shutdown
		kill -- "$kc_group_target" 2>/dev/null || true
		# Brief grace period, then SIGKILL any survivors
		sleep 0.5
		kill -0 -- "$kc_group_target" 2>/dev/null &&
			kill -9 -- "$kc_group_target" 2>/dev/null || true
	elif [[ "$kc_owned" == "true" ]]; then
		# Fallback: setsid unavailable — kill direct child process only
		kill "$kc_pid" 2>/dev/null || true
		sleep 0.5
		kill -0 "$kc_pid" 2>/dev/null &&
			kill -9 "$kc_pid" 2>/dev/null || true
	fi
	return 0
}

# Kill a child process group, verified detached descendants, and its watchdog.
# Standalone cleanup function — called explicitly on all exit paths and
# as an EXIT trap safety net. Takes explicit arguments instead of relying
# on closure variables (extracted from nested _pgkill_cleanup in GH#6429).
#
# Arguments:
#   $1 - watchdog_pid (may be empty)
#   $2 - child_pgid (may be empty)
#   $3 - child_pid (may be empty)
#   $4 - descendant identity snapshot file (may be empty)
#   $5 - child start identity captured at spawn (may be empty)
_sandbox_pgkill_cleanup() {
	local cleanup_watchdog_pid="$1"
	local cleanup_child_pgid="$2"
	local cleanup_child_pid="$3"
	local cleanup_snapshot_file="${4:-}"
	local cleanup_child_start="${5:-}"

	# Kill the secondary watchdog first to prevent it from firing
	# after we've already cleaned up the child.
	if [[ -n "$cleanup_watchdog_pid" ]]; then
		kill "$cleanup_watchdog_pid" 2>/dev/null || true
		local cleanup_wait_start cleanup_wait_elapsed
		cleanup_wait_start=$(date +%s)
		while kill -0 "$cleanup_watchdog_pid" 2>/dev/null; do
			cleanup_wait_elapsed=$(($(date +%s) - cleanup_wait_start))
			if [[ "$cleanup_wait_elapsed" -ge 5 ]]; then
				kill -9 "$cleanup_watchdog_pid" 2>/dev/null || true
				break
			fi
			sleep 1
		done
		wait "$cleanup_watchdog_pid" 2>/dev/null || true
	fi

	# #aidevops:trust-boundary (GH#40830): never signal non-descendants. Once
	# the child has been reaped its PID may belong to an unrelated process, so
	# the child PID is trusted only while it is a live descendant of this shell.
	local cleanup_child_owned=false
	if [[ -n "$cleanup_child_pid" ]] &&
		aidevops_pid_is_live_descendant "$cleanup_child_pid" "$$"; then
		cleanup_child_owned=true
	fi

	# Final descendant snapshot BEFORE any signal (GH#38861). Without setsid(1)
	# (macOS) there is no child PGID, so cleanup depends on snapshots that the
	# poll loop only refreshes every 0.5s. A cancellation inside that window
	# would kill the direct child first, orphan the tree to init/launchd, and
	# leave descendants the snapshot never saw. Read the table fresh: a shared
	# one may predate the newest descendants (GH#40332). Skip it for a reaped
	# child: a recycled PID's descendants are not ours (GH#40830).
	if [[ "$cleanup_child_owned" == "true" && -n "$cleanup_snapshot_file" && -f "$cleanup_snapshot_file" ]]; then
		_sandbox_snapshot_descendants "$cleanup_child_pid" "$cleanup_snapshot_file" fresh "$cleanup_child_start"
	fi
	# #aidevops:trust-boundary (GH#41029): every consumer below (group
	# ownership proof and per-PID signals) reads only rows that could be
	# descendants: well formed, PID/PGID > 1, not started before the child.
	# A rejected snapshot is dropped here even if its removal failed.
	_sandbox_snapshot_sanitize "$cleanup_snapshot_file" "$cleanup_child_start" ||
		cleanup_snapshot_file=""

	local cleanup_self_pgid=""
	cleanup_self_pgid="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d '[:space:]')" || true
	_sandbox_kill_owned_child "$cleanup_child_pgid" "$cleanup_child_pid" \
		"$cleanup_child_owned" "$cleanup_snapshot_file" "$cleanup_self_pgid"

	# Descendants may have escaped the original PGID with setsid/setpgid. Only
	# signal entries whose PID, PGID, and start token still match the snapshot.
	if [[ -n "$cleanup_snapshot_file" && -f "$cleanup_snapshot_file" ]]; then
		local cleanup_pid=""
		local cleanup_pgid=""
		local cleanup_token=""
		local cleanup_index=0
		local -a cleanup_pids=()
		local -a cleanup_pgids=()
		local -a cleanup_tokens=()
		while IFS=$'\t' read -r cleanup_pid cleanup_pgid cleanup_token; do
			[[ -n "$cleanup_pid" ]] || continue
			cleanup_pids+=("$cleanup_pid")
			cleanup_pgids+=("$cleanup_pgid")
			cleanup_tokens+=("$cleanup_token")
			_sandbox_snapshot_identity_matches "$cleanup_pid" "$cleanup_pgid" "$cleanup_token" || continue
			# A group signal is safe only when its verified leader was descended
			# from the sandbox and our own PGID is known. Otherwise terminate the
			# verified PID individually to prevent a defensive self-kill.
			if [[ "$cleanup_pid" == "$cleanup_pgid" && -n "$cleanup_self_pgid" && "$cleanup_pgid" != "$cleanup_self_pgid" ]]; then
				kill -TERM -- "-${cleanup_pgid}" 2>/dev/null || true
			else
				kill -TERM "$cleanup_pid" 2>/dev/null || true
			fi
		done <"$cleanup_snapshot_file"
		# Consume the snapshot before the grace period. A concurrent/repeated
		# cleanup cannot act on stale identities while PIDs are being recycled.
		rm -f "$cleanup_snapshot_file" 2>/dev/null || true
		cleanup_snapshot_file=""
		sleep 0.5
		for ((cleanup_index = 0; cleanup_index < ${#cleanup_pids[@]}; cleanup_index++)); do
			cleanup_pid="${cleanup_pids[$cleanup_index]}"
			cleanup_pgid="${cleanup_pgids[$cleanup_index]}"
			cleanup_token="${cleanup_tokens[$cleanup_index]}"
			_sandbox_snapshot_identity_matches "$cleanup_pid" "$cleanup_pgid" "$cleanup_token" || continue
			if [[ "$cleanup_pid" == "$cleanup_pgid" && -n "$cleanup_self_pgid" && "$cleanup_pgid" != "$cleanup_self_pgid" ]]; then
				kill -KILL -- "-${cleanup_pgid}" 2>/dev/null || true
			else
				kill -KILL "$cleanup_pid" 2>/dev/null || true
			fi
		done
	fi
	return 0
}

# Set caller-scoped child_pgid to the sandbox child's PGID after its setsid().
# `setsid cmd &` forks first and calls setsid() only after exec'ing setsid,
# so an immediate read races the syscall and returns this wrapper's own PGID.
# Cleanup then (safely) refuses the group kill and the tree depends on
# descendant snapshots alone (GH#38858). setsid() makes the child its own
# group leader, so re-read briefly until PGID == PID or the child is gone; a
# persistent mismatch keeps the last read and the self-PGID guard applies.
# Arguments: $1 - child PID
_sandbox_await_child_pgid() {
	local ap_pid="$1"
	local ap_attempt=0

	child_pgid=""
	while ((ap_attempt < 25)); do
		if [[ -d /proc/self ]]; then
			_sandbox_read_proc_stat "$ap_pid" || {
				child_pgid=""
				return 0
			}
			child_pgid="$_SANDBOX_STAT_PGID"
		else
			child_pgid="$(ps -o pgid= -p "$ap_pid" 2>/dev/null)" || child_pgid=""
			child_pgid="${child_pgid//[[:space:]]/}"
			[[ -n "$child_pgid" ]] || return 0
		fi
		[[ "$child_pgid" == "$ap_pid" ]] && return 0
		sleep 0.02
		ap_attempt=$((ap_attempt + 1))
	done
	return 0
}

# Start a command in a new process group via setsid.
# Sets caller-scoped variables: child_pid, child_pgid, child_start_token
# (uses bash dynamic scoping — caller must declare these as local).
#
# Arguments: stdout_file stderr_file cmd [args...]
# Fallback: if setsid is unavailable, runs directly and leaves child_pgid
# empty so _sandbox_pgkill_cleanup falls back to killing child_pid.
_sandbox_spawn_child() {
	local sc_stdout_file="$1"
	local sc_stderr_file="$2"
	shift 2

	# setsid creates a new session (and process group) so the child and all
	# its descendants share a PGID distinct from the wrapper's PGID.
	# stdout/stderr are redirected here so the redirection applies to the
	# backgrounded child process, not to the polling loop.
	#
	# --stream-stdout mode (GH#15180 bug #4): when stream_stdout=true (set
	# by sandbox_run via dynamic scoping), stdout is NOT redirected to the
	# capture file. Instead it flows to the caller's stdout (e.g., through
	# a pipe to tee in headless-runtime-helper.sh) so external watchdogs
	# can monitor activity in real-time. Stderr is still captured. The
	# capture file remains empty; _sandbox_emit_redacted_output handles
	# this gracefully (returns early on empty/missing files).
	if command -v setsid &>/dev/null; then
		if [[ "${stream_stdout:-false}" == "true" ]]; then
			if [[ "${private_output:-false}" == "true" ]]; then
				setsid "$@" 2>&1 &
			else
				setsid "$@" 2>"$sc_stderr_file" &
			fi
		else
			setsid "$@" >"$sc_stdout_file" 2>"$sc_stderr_file" &
		fi
		child_pid=$!
		# Retrieve the process group ID of the child once setsid() has run.
		# If the child is already gone, clear pgid to fall back to killing
		# child_pid directly in _sandbox_pgkill_cleanup.
		_sandbox_await_child_pgid "$child_pid"
		if [[ -z "$child_pgid" ]] || [[ "$child_pgid" == "0" ]]; then
			child_pgid=""
		fi
	else
		if [[ "${stream_stdout:-false}" == "true" ]]; then
			if [[ "${private_output:-false}" == "true" ]]; then
				"$@" 2>&1 &
			else
				"$@" 2>"$sc_stderr_file" &
			fi
		else
			"$@" >"$sc_stdout_file" 2>"$sc_stderr_file" &
		fi
		child_pid=$!
		# setsid not available — child shares the script's process group.
		# Do NOT read the PGID here: ps would return the script's own PGID,
		# causing _sandbox_pgkill_cleanup to kill the wrapper itself.
		child_pgid=""
	fi

	# PID recycling safety: capture a stable identity token at spawn time.
	# On Linux, use /proc/<pid>/stat field 22 (starttime in clock ticks since
	# boot). On macOS/other, use 'ps -o lstart=' for absolute start timestamp.
	# If the lookup fails (child already exited), token is empty — the watchdog
	# will skip signal delivery (safe: child already gone).
	child_start_token="$(_sandbox_get_proc_starttime "$child_pid")"
	return 0
}

# Poll until a child process exits or the timeout deadline is reached.
# Returns 0 if the child exited on its own, 124 if the timeout was reached.
#
# Arguments:
#   $1 - timeout in seconds
#   $2 - child_pid to monitor
#   $3 - descendant identity snapshot file
#   $4 - child start identity (may be empty)
_sandbox_poll_child() {
	local poll_timeout="$1"
	local poll_child_pid="$2"
	local poll_snapshot_file="$3"
	local poll_child_start="${4:-}"
	local poll_start=$SECONDS poll_elapsed=0 poll_left=0 poll_step="0.5"
	local poll_state=""

	while kill -0 "$poll_child_pid" 2>/dev/null; do
		_sandbox_child_state "$poll_child_pid"
		poll_state="$_SANDBOX_CHILD_STATE"
		# The child can disappear between kill -0 and the state read (GH#33671).
		if [[ -z "$poll_state" || "$poll_state" == *Z* ]]; then
			return 0
		fi
		_sandbox_snapshot_descendants "$poll_child_pid" "$poll_snapshot_file" shared "$poll_child_start"
		poll_elapsed=$((SECONDS - poll_start))
		poll_left=$((poll_timeout - poll_elapsed))
		# SECONDS is integer-truncated: only expire once strictly past the
		# deadline (never early); timeout<=0 expires immediately.
		if ((poll_timeout <= 0 || poll_left < 0)); then
			return 124
		fi
		# 0.5s cadence for the first 10s, then 2s (clamped to the deadline).
		poll_step="0.5"
		if ((poll_elapsed >= 10)); then
			poll_step=2
			((poll_left >= 1 && poll_left < 2)) && poll_step="$poll_left"
		fi
		sleep "$poll_step"
	done
	return 0
}

# Runs cmd in a new process group (via setsid) and kills the entire group
# when the timeout expires or the function exits. This ensures that worker
# child processes (MCP servers, node workers, etc.) are also terminated —
# a plain `timeout` only kills its direct child (GH#5530).
#
# Arguments: t_secs stdout_file stderr_file cmd [args...]
# stdout/stderr are passed as file paths (not via shell redirection on the
# function call) so the redirection applies to the backgrounded child, not
# to the polling loop in this function.
#
# Process group lifecycle (GH#5530):
# The worker process spawns its own child processes. A plain `timeout` only
# kills its direct child — grandchildren survive indefinitely. Fix: run the
# command in a new process group via `setsid`, then kill the entire group
# (kill -- -PGID) on timeout or exit. Cleanup is called explicitly on all
# exit paths — the EXIT trap is a safety net for unexpected exits only.
#
# Secondary watchdog (GH#6413):
# The primary polling loop uses sleep 0.5 + counter decrement. If the parent
# process crashes, gets OOM-killed, or the sleep drifts, the child (in its
# own session via setsid) survives indefinitely. Fix: spawn a background
# watchdog process that independently tracks wall-clock time via date(1) and
# kills the child process group if the deadline is exceeded. The watchdog is
# killed on normal exit to avoid orphaned watchers.
_sandbox_exec_with_pgkill() {
	local t_secs="$1"
	local t_stdout_file="$2"
	local t_stderr_file="$3"
	shift 3
	local child_pid=""
	local child_pgid=""
	local child_start_token=""
	local t_exit_code=0
	local watchdog_pid=""
	local descendant_snapshot_file="${t_stderr_file}.descendants"
	: >"$descendant_snapshot_file"

	# EXIT trap uses a closure-style wrapper to pass current variable values
	# to the standalone cleanup function.
	trap '_sandbox_pgkill_cleanup "$watchdog_pid" "$child_pgid" "$child_pid" "$descendant_snapshot_file" "$child_start_token"' EXIT

	# Spawn the child in a new process group (sets child_pid, child_pgid,
	# child_start_token via dynamic scoping).
	_sandbox_spawn_child "$t_stdout_file" "$t_stderr_file" "$@"
	_sandbox_snapshot_descendants "$child_pid" "$descendant_snapshot_file" shared "$child_start_token"

	# Marker file for watchdog-initiated kills (GH#6414, CodeRabbit review).
	# Derived from t_stderr_file path to avoid collisions across concurrent
	# sandbox invocations (unlike a global /tmp/ path with PID suffix).
	local t_watchdog_marker="${t_stderr_file}.watchdog_timeout"

	# Secondary watchdog (GH#6413): independent wall-clock timeout enforcement.
	# 10% grace period avoids racing with the primary loop's normal timeout.
	# GH#6538: use _sandbox_spawn_watchdog_bg so the watchdog process appears
	# as "bash -c ... sandbox-watchdog" in ps, not as "sandbox-exec-helper.sh
	# run ... opencode run ... /full-loop ..." — preventing it from being
	# counted as a duplicate active worker by list_active_worker_processes().
	_sandbox_spawn_watchdog_bg "$t_secs" "$child_pid" "$child_pgid" "$child_start_token" "$t_watchdog_marker"
	watchdog_pid=$!

	# Poll until the child exits or the deadline is reached.
	if ! _sandbox_poll_child "$t_secs" "$child_pid" "$descendant_snapshot_file" "$child_start_token"; then
		log_sandbox "WARN" "Command timed out after ${t_secs}s — killing process group ${child_pgid}"
		_sandbox_pgkill_cleanup "$watchdog_pid" "$child_pgid" "$child_pid" "$descendant_snapshot_file" "$child_start_token"
		watchdog_pid=""
		# Reap the child after killing it
		wait "$child_pid" 2>/dev/null || true
		trap - EXIT
		return 124
	fi

	wait "$child_pid" 2>/dev/null
	t_exit_code=$?

	# Watchdog exit status override (GH#6414, CodeRabbit review): if the
	# secondary watchdog killed the child, it will have touched the marker
	# file. Override the exit code to 124 (standard timeout) so callers can
	# distinguish a watchdog-killed process from a normal non-zero exit.
	if [[ -f "$t_watchdog_marker" ]]; then
		log_sandbox "WARN" "Secondary watchdog marker detected for PID ${child_pid} — overriding exit code to 124"
		t_exit_code=124
		rm -f "$t_watchdog_marker" 2>/dev/null || true
	fi

	# Emit captured stderr to our stderr so callers (headless-runtime-helper)
	# can see errors from the child process. Always emit for headless workers
	# (opencode exits 0 even on silent failures). Truncate to 8KB.
	if [[ -s "$t_stderr_file" ]]; then
		local _stderr_size
		_stderr_size=$(wc -c <"$t_stderr_file" | tr -d ' ')
		log_sandbox "INFO" "Child exited $t_exit_code — captured stderr (${_stderr_size}B):"
		head -c 8192 "$t_stderr_file" >&2
		echo >&2
	fi

	# Explicitly clean up any remaining descendants in the process group.
	# The EXIT trap is cleared below, so cleanup must be called explicitly
	# here — the trap does not fire on a normal function return.
	_sandbox_pgkill_cleanup "$watchdog_pid" "$child_pgid" "$child_pid" "$descendant_snapshot_file" "$child_start_token"
	watchdog_pid=""
	trap - EXIT
	return "$t_exit_code"
}

# Get the start time of a process for PID recycling detection (GH#6414).
# On Linux, reads /proc/<pid>/stat field 22 (starttime in clock ticks since
# boot) — this is the most reliable identity token: monotonic, kernel-sourced,
# and avoids forking ps. On macOS/other, uses ps -o lstart= which returns the
# process start date/time string. Returns empty string if the process doesn't
# exist, is a zombie, or the start time can't be determined. Watchdogs stop
# monitoring when identity is unavailable rather than waiting out the timeout.
# Arguments: $1 - PID
_sandbox_get_proc_starttime() {
	local gps_pid="$1"
	local gps_starttime=""

	if [[ -d /proc/self ]]; then
		# Linux: field 22 of /proc/<pid>/stat is starttime (clock ticks since boot).
		# Fields are space-separated but field 2 (comm) can contain spaces and
		# parentheses, so we strip it first: remove everything from the first
		# '(' to the last ')' to get clean space-separated fields, then pick
		# field 20 (which is original field 22 after removing the 2-field comm).
		local gps_stat_content=""
		# A missing Linux stat file means a dead target, not another platform.
		# Builtin read also avoids forking for every identity lookup.
		{ IFS= read -r gps_stat_content <"/proc/${gps_pid}/stat"; } 2>/dev/null || return 0
		if [[ -n "$gps_stat_content" ]]; then
			# Remove comm field: everything from first '(' to last ')'
			local gps_after_comm=""
			gps_after_comm="${gps_stat_content##*) }"
			# Field 20 in the remaining string = original field 22 (starttime)
			local -a gps_fields=()
			read -r -a gps_fields <<<"$gps_after_comm"
			[[ "${gps_fields[0]:-}" == "Z" ]] && return 0
			gps_starttime="${gps_fields[19]:-}"
		fi
	else
		# macOS / other: use ps -o lstart= for process start time string.
		# Example output: "Wed Mar 25 14:30:00 2026". Keep the zone and locale
		# identical to _sandbox_snapshot_descendants_ps, which records tokens
		# that cleanup revalidates here.
		local gps_state=""
		gps_state="$(ps -o stat= -p "$gps_pid" 2>/dev/null | tr -d '[:space:]')" || true
		[[ -z "$gps_state" || "$gps_state" == *Z* ]] && return 0
		gps_starttime="$(TZ=UTC0 LC_ALL=C ps -o lstart= -p "$gps_pid" 2>/dev/null | tr -s ' ')" || true
		# Trim leading/trailing whitespace
		gps_starttime="${gps_starttime#"${gps_starttime%%[![:space:]]*}"}"
		gps_starttime="${gps_starttime%"${gps_starttime##*[![:space:]]}"}"
	fi

	printf '%s' "$gps_starttime"
	return 0
}

# Secondary watchdog for _sandbox_exec_with_pgkill (GH#6413).
# Runs as a background process. Sleeps for timeout + 10% grace, then verifies
# wall-clock elapsed time via date(1) and kills the child process group if
# the deadline has been exceeded. This is defense-in-depth: if the primary
# polling loop in _sandbox_exec_with_pgkill fails (parent crash, OOM, sleep
# drift), this watchdog independently enforces the timeout.
#
# Exit status override (GH#6414): before sending TERM/KILL, the watchdog
# touches the marker file passed as $5. The parent checks for this marker
# after 'wait "$child_pid"' returns and overrides the exit code to 124
# (standard timeout exit code) so callers can distinguish watchdog-killed
# from normal exit. The marker path is derived from t_stderr_file to avoid
# collisions across concurrent sandbox invocations.
#
# PID recycling safety (GH#6414): $4 (child_start_token) is the process
# start time captured at spawn via _sandbox_get_proc_starttime (Linux:
# /proc/<pid>/stat field 22, macOS: ps -o lstart=). Before sending any
# signal, the watchdog re-reads the start time and compares. If they differ,
# the PID has been recycled — the watchdog logs and exits without signalling.
#
# Process identity (GH#6538): the watchdog is spawned via
# _sandbox_spawn_watchdog_bg which uses "( exec bash -c '...' sandbox-watchdog )"
# so the resulting process appears as "bash -c ... sandbox-watchdog" in ps,
# NOT as "sandbox-exec-helper.sh run ... opencode run ... /full-loop ...".
# This prevents list_active_worker_processes() in pulse-wrapper.sh from
# counting the watchdog as a second active worker for the same issue.
#
# Arguments:
#   $1 - timeout_secs (original timeout)
#   $2 - child_pid (PID to monitor)
#   $3 - child_pgid (process group ID, may be empty)
#   $4 - child_start_token (process start time captured at spawn, may be empty)
#   $5 - marker_file (touched before kill to signal timeout to parent)
_sandbox_spawn_watchdog() {
	local wd_timeout="$1"
	local wd_pid="$2"
	local wd_pgid="$3"
	local wd_start_token="$4"
	local wd_marker="$5"
	local wd_start
	wd_start="$(date +%s)"

	# Grace period: 10% of timeout, minimum 5s, maximum 60s.
	# This avoids racing with the primary loop which fires at exactly t_secs.
	local wd_grace=$((wd_timeout / 10))
	if ((wd_grace < 5)); then
		wd_grace=5
	fi
	if ((wd_grace > 60)); then
		wd_grace=60
	fi
	local wd_deadline=$((wd_timeout + wd_grace))

	# Check identity before every sleep, including the first one (GH#33671).
	# An orphaned watchdog must stop for dead/zombie/recycled targets even
	# when kill -0 succeeds for a zombie or an already-reused PID.
	local wd_slept=0
	local wd_current_token=""
	while ((wd_slept < wd_deadline)); do
		if ! kill -0 "$wd_pid" 2>/dev/null; then
			return 0
		fi
		wd_current_token="$(_sandbox_get_proc_starttime "$wd_pid")"
		if [[ -z "$wd_current_token" || -z "$wd_start_token" || "$wd_current_token" != "$wd_start_token" ]]; then
			return 0
		fi
		# Match the primary poll interval so parent death cannot leave a
		# secondary watchdog sleeping for another 30 seconds.
		local wd_chunk=1
		if ((wd_slept + wd_chunk > wd_deadline)); then
			wd_chunk=$((wd_deadline - wd_slept))
		fi
		sleep "$wd_chunk" 2>/dev/null || return 0
		wd_slept=$((wd_slept + wd_chunk))

		# Check if child is still alive — if not, our job is done
		if ! kill -0 "$wd_pid" 2>/dev/null; then
			return 0
		fi
	done

	# Verify wall-clock elapsed time to guard against sleep drift
	local wd_now
	wd_now="$(date +%s)"
	local wd_elapsed=$((wd_now - wd_start))

	if ((wd_elapsed < wd_timeout)); then
		# Sleep returned early (spurious wakeup) — not actually timed out
		return 0
	fi

	# Child is still alive past the deadline — verify PID identity before killing.
	if kill -0 "$wd_pid" 2>/dev/null; then
		# PID recycling safety: re-read the process start time via the same
		# platform-aware helper used at spawn. If the PID has been recycled
		# (new process with the same PID), the start times will differ.
		if [[ -n "$wd_start_token" ]]; then
			wd_current_token="$(_sandbox_get_proc_starttime "$wd_pid")"
			if [[ -z "$wd_current_token" ]]; then
				# Lookup returned nothing — process already exited between kill -0 and now
				return 0
			fi
			if [[ "$wd_current_token" != "$wd_start_token" ]]; then
				log_sandbox "WARN" "Secondary watchdog: PID ${wd_pid} start time changed (token mismatch) — PID recycled, skipping kill"
				return 0
			fi
		fi

		log_sandbox "WARN" "Secondary watchdog: child PID ${wd_pid} still alive after ${wd_elapsed}s (timeout=${wd_timeout}s) — killing"

		# Touch marker file before sending signals so the parent can detect
		# that this watchdog (not a normal exit) caused the child's termination.
		# The parent checks for this file after 'wait "$child_pid"' and overrides
		# the exit code to 124.
		touch "$wd_marker" 2>/dev/null || true

		if [[ -n "$wd_pgid" ]]; then
			local wd_group_target="-${wd_pgid}"
			kill -- "$wd_group_target" 2>/dev/null || true
			sleep 1
			kill -0 -- "$wd_group_target" 2>/dev/null &&
				kill -9 -- "$wd_group_target" 2>/dev/null || true
		else
			kill "$wd_pid" 2>/dev/null || true
			sleep 1
			kill -0 "$wd_pid" 2>/dev/null &&
				kill -9 "$wd_pid" 2>/dev/null || true
		fi
	fi

	return 0
}

# Spawn the secondary watchdog as a background process with a distinct process
# name (GH#6538). Using "( exec bash -c '...' sandbox-watchdog )" replaces the
# forked subshell's process image so ps shows "bash -c ... sandbox-watchdog"
# instead of inheriting the parent's execve() command line
# ("sandbox-exec-helper.sh run ... -- opencode run ... /full-loop ...").
#
# Without this, list_active_worker_processes() in pulse-wrapper.sh matches the
# watchdog on /full-loop + opencode and counts it as a second active worker for
# the same issue — causing duplicate dispatch, git conflicts, and inflated
# struggle ratios (GH#6538).
#
# The watchdog body is sourced from the parent script so all helper functions
# (_sandbox_get_proc_starttime, log_sandbox, etc.) are available in the child.
# BASH_SOURCE[0] is the canonical path to this script file.
#
# Arguments: same as _sandbox_spawn_watchdog ($1-$5)
# Returns: 0 always (background job; caller captures PID via $!)
_sandbox_spawn_watchdog_bg() {
	local bg_timeout="$1"
	local bg_pid="$2"
	local bg_pgid="$3"
	local bg_start_token="$4"
	local bg_marker="$5"
	local bg_script="${BASH_SOURCE[0]}"

	# exec replaces the subshell's process image. The resulting process shows
	# as "bash -c <body> sandbox-watchdog <args>" in ps — no sandbox-exec-helper.sh,
	# no opencode, no /full-loop — so worker-counting filters skip it.
	(
		exec bash --norc --noprofile -c '
			script="$1"; shift
			# shellcheck source=/dev/null
			source "$script" 2>/dev/null || true
			_sandbox_spawn_watchdog "$@"
		' sandbox-watchdog "$bg_script" "$bg_timeout" "$bg_pid" "$bg_pgid" "$bg_start_token" "$bg_marker"
	) &
	return 0
}

# Maximum child TMPDIR length: Chrome's ProcessSingleton appends ~46 chars
# (/.org.chromium.Chromium.XXXXXX/SingletonSocket) and macOS sun_path is 103.
readonly SANDBOX_TMPDIR_MAX_LEN=53

# Create a short, private (0700, owner-checked) per-exec TMPDIR for the child.
# Prints the path on success; returns 1 when no short base is usable.
_sandbox_make_short_tmpdir() {
	local base candidate
	local uid
	uid="$(id -u)"
	for base in "${XDG_RUNTIME_DIR:-}" "/tmp"; do
		[[ -n "$base" && -d "$base" && -w "$base" ]] || continue
		candidate="${base%/}/aidevops-sbx-${uid}"
		mkdir -p "$candidate" 2>/dev/null || continue
		chmod 700 "$candidate" 2>/dev/null || continue
		[[ -O "$candidate" && ! -L "$candidate" ]] || continue
		candidate="$(mktemp -d "${candidate}/x.XXXXXX" 2>/dev/null)" || continue
		if ((${#candidate} <= SANDBOX_TMPDIR_MAX_LEN)); then
			printf '%s\n' "$candidate"
			return 0
		fi
		rm -rf "$candidate"
	done
	return 1
}

# Print the child TMPDIR: short dir when available, else the long exec dir.
_sandbox_resolve_child_tmpdir() {
	local exec_tmpdir="$1"
	local short_dir
	if short_dir="$(_sandbox_make_short_tmpdir)" && [[ -n "$short_dir" ]]; then
		printf '%s\n' "$short_dir"
		return 0
	fi
	log_sandbox "WARN" "No short TMPDIR available; using ${exec_tmpdir} (Unix sockets may exceed sun_path)" >&2
	printf '%s\n' "$exec_tmpdir"
	return 0
}

# Remove the short child TMPDIR (no-op when it is the long fallback dir).
# Arguments: $1 - child tmpdir, $2 - exec tmpdir
_sandbox_cleanup_short_tmpdir() {
	local child_tmpdir="$1"
	local exec_tmpdir="$2"
	if [[ -n "$child_tmpdir" && "$child_tmpdir" != "$exec_tmpdir" ]]; then
		rm -rf "$child_tmpdir"
	fi
	return 0
}

# Build the env -i argument list for sandboxed execution.
# Appends to the caller's env_args array (visible via bash dynamic scoping).
# Arguments:
#   $1 - exec_tmpdir path (used to set TMPDIR)
#   $2 - extra_passthrough (comma-separated list of additional env var names)
#   $3 - optional isolated HOME override
# Caller must declare: local -a env_args=() before calling this function.
_sandbox_build_env_args() {
	local exec_tmpdir="$1"
	local extra_passthrough="$2"
	local home_override="${3:-}"

	# Seed with env -i to clear the environment
	env_args=("env" "-i")

	# Add default passthrough vars (only if they exist in current env)
	local var
	for var in $DEFAULT_PASSTHROUGH; do
		if [[ "$var" == "HOME" && -n "$home_override" ]]; then
			env_args+=("HOME=${home_override}")
		elif [[ -n "${!var:-}" ]]; then
			env_args+=("${var}=${!var}")
		fi
	done

	# Override TMPDIR to isolated directory
	env_args+=("TMPDIR=${exec_tmpdir}")

	# Add extra passthrough vars (comma-separated list)
	if [[ -n "$extra_passthrough" ]]; then
		local extra_var
		while IFS= read -r extra_var; do
			# trim whitespace
			extra_var="${extra_var#"${extra_var%%[![:space:]]*}"}"
			extra_var="${extra_var%"${extra_var##*[![:space:]]}"}"
			if [[ -n "${!extra_var:-}" ]]; then
				env_args+=("${extra_var}=${!extra_var}")
			else
				log_sandbox "WARN" "Passthrough var '${extra_var}' not set in environment, skipping"
			fi
		done < <(printf '%s\n' "$extra_passthrough" | tr ',' '\n')
	fi
	return 0
}

# GH#41904: resolve command names the way a sandboxed worker's shell tool does:
# the same cleared environment (_sandbox_build_env_args), then `$SHELL -c`, so
# shell startup files (NixOS /etc/zshenv, ~/.zshenv) run exactly as for a
# worker. `command -v` only: nothing named here is executed. With no names, a
# baseline every worker relies on is used. Names the caller's own PATH cannot
# resolve are skipped: this compares the two environments, it does not
# require tools. Stdout: the first name the worker shell cannot resolve.
# Returns 0 parity, 1 a name is missing, 2 invalid name or probe failure.
sandbox_worker_shell_which() {
	local -a names=("$@") visible=() env_args=()
	local name="" shell_bin="${SHELL:-}" output="" rc=0
	[[ ${#names[@]} -gt 0 ]] || names=(node aidevops git gh)
	for name in "${names[@]}"; do
		[[ "$name" =~ ^[a-z][a-z0-9._-]{0,63}$ ]] || return 2
		command -v "$name" >/dev/null 2>&1 && visible+=("$name")
	done
	[[ ${#visible[@]} -gt 0 ]] || return 0
	# OpenCode's shell tool falls back to bash for fish and nu.
	case "${shell_bin##*/}" in
	'' | fish | nu) shell_bin=$(command -v bash 2>/dev/null) || return 2 ;;
	esac
	[[ -x "$shell_bin" ]] || return 2
	_sandbox_build_env_args "${TMPDIR:-/tmp}" ""
	# shellcheck disable=SC2016 # $n is expanded by the probed shell.
	local probe='for n in "$@"; do command -v "$n" >/dev/null 2>&1 || { printf "%s\n" "$n"; exit 1; }; done; exit 0'
	if command -v timeout >/dev/null 2>&1; then
		output=$(timeout 15 "${env_args[@]}" "$shell_bin" -c "$probe" sh "${visible[@]}" </dev/null 2>/dev/null) || rc=$?
	else
		output=$("${env_args[@]}" "$shell_bin" -c "$probe" sh "${visible[@]}" </dev/null 2>/dev/null) || rc=$?
	fi
	[[ "$rc" -eq 0 ]] && return 0
	# Startup files may print; the probe's own answer is its last line.
	output="${output##*$'\n'}"
	if [[ "$rc" -eq 1 && "$output" =~ ^[a-z][a-z0-9._-]{0,63}$ ]]; then
		printf '%s\n' "$output"
		return 1
	fi
	return 2
}

# Resolve the trusted whole-process egress backend configured by the operator.
# The path must be absolute so a worker-controlled PATH cannot select a backend.
# Output: absolute executable path. Returns 1 when no usable backend is set.
_sandbox_resolve_egress_backend() {
	local configured_backend="${AIDEVOPS_WORKER_EGRESS_BACKEND:-}"
	[[ -n "$configured_backend" && "$configured_backend" == /* && -f "$configured_backend" && -x "$configured_backend" ]] || return 1
	printf '%s' "$configured_backend"
	return 0
}

# Calculate a portable SHA-256 digest for backend policy binding.
# Arguments: $1=file path. Output: lowercase hex digest.
_sandbox_file_sha256() {
	local input_file="$1"
	python3 - "$input_file" <<'PY'
import hashlib
import sys

with open(sys.argv[1], "rb") as handle:
    print(hashlib.sha256(handle.read()).hexdigest())
PY
	return $?
}

# Prepare and verify process-tree egress containment.
# Backend contract:
#   probe --policy FILE
#     emits {"schema":"aidevops.worker-egress-backend.v1","ready":true,
#            "scope":"process-tree","enforcement":"kernel",
#            "policy_sha256":"...","backend_id":"safe-id",
#            "capabilities":["direct-socket-deny","hostname-policy",
#            "private-network-deny"],"cleanup":"automatic"}
#   run --policy FILE --worker-id ID -- COMMAND [ARG...]
#     binds COMMAND and all descendants to the policy before exec.
# Arguments: $1=mode (off|auto|required), $2=policy file, $3=worker ID,
#            $4=policy profile (default or provider:NAME).
# Sets caller-scoped: egress_state, egress_backend, egress_backend_id.
_sandbox_prepare_worker_egress() {
	local mode="$1"
	local policy_file="$2"
	local worker_id_value="$3"
	local policy_profile="${4:-default}"
	local candidate=""
	local probe_output=""
	local expected_policy_sha256=""

	egress_state="command-policy-only"
	egress_backend=""
	egress_backend_id="none"
	if [[ "$mode" == "off" ]]; then
		egress_state="off"
		return 0
	fi

	if ! candidate="$(_sandbox_resolve_egress_backend)"; then
		if [[ "$mode" == "required" ]]; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Whole-process worker egress is required but AIDEVOPS_WORKER_EGRESS_BACKEND is not an executable absolute path"
			return 1
		fi
		log_sandbox "WARN" "Whole-process worker egress backend unavailable; state=command-policy-only"
		return 0
	fi

	if [[ ! -x "$NETWORK_TIER_HELPER" ]]; then
		if [[ "$mode" == "required" ]]; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Required network policy authority is unavailable: ${NETWORK_TIER_HELPER}"
			return 1
		fi
		log_sandbox "WARN" "Network policy export unavailable; state=command-policy-only"
		return 0
	fi
	local policy_export_status=0
	case "$policy_profile" in
	default)
		"$NETWORK_TIER_HELPER" export-policy >"$policy_file" || policy_export_status=$?
		;;
	provider:*)
		local provider_name="${policy_profile#provider:}"
		"$NETWORK_TIER_HELPER" export-provider-policy "$provider_name" \
			>"$policy_file" || policy_export_status=$?
		;;
	*) policy_export_status=2 ;;
	esac
	if [[ "$policy_export_status" -ne 0 ]]; then
		if [[ "$mode" == "required" ]]; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Required worker egress policy export failed (profile=${policy_profile})"
			return 1
		fi
		log_sandbox "WARN" "Worker egress policy export failed (profile=${policy_profile}); state=command-policy-only"
		return 0
	fi
	expected_policy_sha256="$(_sandbox_file_sha256 "$policy_file")" || {
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Unable to digest normalized worker egress policy"
		return 1
	}

	if ! probe_output="$("$candidate" probe --policy "$policy_file" 2>/dev/null)"; then
		if [[ "$mode" == "required" ]]; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Required worker egress backend probe failed"
			return 1
		fi
		log_sandbox "WARN" "Worker egress backend probe failed; state=command-policy-only"
		return 0
	fi
	if ! printf '%s' "$probe_output" | jq -e \
		--arg policy_sha256 "$expected_policy_sha256" \
		'.schema == "aidevops.worker-egress-backend.v1" and .ready == true and .scope == "process-tree" and (.enforcement == "kernel" or .enforcement == "equivalent") and .policy_sha256 == $policy_sha256 and (.backend_id | type == "string") and .cleanup == "automatic" and (["direct-socket-deny", "hostname-policy", "private-network-deny"] - .capabilities | length == 0)' \
		>/dev/null 2>&1; then
		if [[ "$mode" == "required" ]]; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Required worker egress backend returned an invalid readiness contract"
			return 1
		fi
		log_sandbox "WARN" "Worker egress backend readiness contract invalid; state=command-policy-only"
		return 0
	fi

	egress_backend_id="$(printf '%s' "$probe_output" | jq -r '.backend_id')"
	if [[ ! "$egress_backend_id" =~ ^[A-Za-z0-9._-]+$ ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Worker egress backend_id contains unsupported characters"
		return 1
	fi
	egress_backend="$candidate"
	egress_state="enforced"
	log_sandbox "INFO" "Whole-process worker egress ready (backend=${egress_backend_id}, worker=${worker_id_value})"
	return 0
}

# Dispatch the sandboxed command via _sandbox_exec_with_pgkill.
# Handles optional macOS seatbelt network blocking.
# Arguments:
#   $1 - block_network (true|false)
#   $2 - timeout_secs
#   $3 - stdout_file
#   $4 - stderr_file
#   $5 - egress backend path (empty for none)
#   $6 - normalized egress policy file
#   $7 - worker ID
# Remaining args: env_args elements followed by "--" followed by cmd_args elements.
# Caller passes: "${env_args[@]}" "--" "${cmd_args[@]}"
_sandbox_already_sandboxed() {
	# A trivial profile fails to apply when a Seatbelt profile is already active.
	if sandbox-exec -p '(version 1)(allow default)' true >/dev/null 2>&1; then
		return 1
	fi
	return 0
}

# Shared dispatch/probe decision: Seatbelt is macOS-only and cannot nest.
_sandbox_dispatch_uses_seatbelt() {
	command -v sandbox-exec >/dev/null 2>&1 || return 1
	_sandbox_already_sandboxed && return 1
	return 0
}

# True only when the marker is set AND a loopback connect is denied by policy
# (EPERM) rather than refused (ECONNREFUSED). Never trusts the marker alone.
_sandbox_outer_blocks_network() {
	[[ "${AIDEVOPS_SANDBOX_NET_BLOCKED:-}" == "1" ]] || return 1
	local probe_out
	probe_out=$(bash -c 'exec 3<>/dev/tcp/127.0.0.1/9' 2>&1) || true
	[[ "$probe_out" == *"Operation not permitted"* ]] || return 1
	return 0
}

_sandbox_run_dispatch() {
	local block_network="$1"
	local timeout_secs="$2"
	local stdout_file="$3"
	local stderr_file="$4"
	local egress_backend_path="$5"
	local egress_policy_file="$6"
	local dispatch_worker_id="$7"
	shift 7
	local dispatch_exit=0

	# Split remaining args into env_args and cmd_args at the "--" separator
	local -a d_env_args=()
	local -a d_cmd_args=()
	local past_sep=false
	local arg
	for arg in "$@"; do
		if [[ "$past_sep" == false ]] && [[ "$arg" == "--" ]]; then
			past_sep=true
		elif [[ "$past_sep" == false ]]; then
			d_env_args+=("$arg")
		else
			d_cmd_args+=("$arg")
		fi
	done

	# Original argv has already passed command/secret/egress admission. Keep
	# the observer INSIDE env clearing, egress containment and seatbelt below.
	# Do not rewrite policy input to the Python wrapper or widen passthrough.
	# Private workloads must not emit lifecycle metadata to the observer store.
	local lifecycle_entry="${SCRIPT_DIR}/../worker-lifecycle/worker-launch.py"
	# shellcheck source=worker-lifecycle-state.sh
	source "${SCRIPT_DIR}/worker-lifecycle-state.sh"
	local lifecycle_status=0
	worker_lifecycle_prepare_launch "${AIDEVOPS_LIFECYCLE_WORKTREE:-}" "$lifecycle_entry" "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" || lifecycle_status=$?
	if [[ "$lifecycle_status" -ne 0 ]]; then
		return "$lifecycle_status"
	fi
	d_cmd_args=(${WORKER_LIFECYCLE_PREFIX[@]+"${WORKER_LIFECYCLE_PREFIX[@]}"} "${d_cmd_args[@]}")

	# Marker for nested runs; trusted only after _sandbox_outer_blocks_network probes it.
	if [[ "$block_network" == true ]] && [[ "${#d_env_args[@]}" -gt 0 ]]; then
		d_env_args+=("AIDEVOPS_SANDBOX_NET_BLOCKED=1")
	fi

	local -a d_exec_args=()
	if [[ -n "$egress_backend_path" ]]; then
		d_exec_args=("$egress_backend_path" run --policy "$egress_policy_file" --worker-id "$dispatch_worker_id" -- "${d_env_args[@]}" "${d_cmd_args[@]}")
	else
		d_exec_args=("${d_env_args[@]}" "${d_cmd_args[@]}")
	fi

	if command -v sandbox-exec &>/dev/null; then
		# macOS seatbelt (GH#41037): every dispatch gets signal containment;
		# network denial is added only for --block-network. Verified profile
		# syntax on macOS 26: (deny signal)(allow signal (target same-sandbox)).
		if ! _sandbox_dispatch_uses_seatbelt; then
			# Seatbelt cannot nest (sandbox_apply: Operation not permitted).
			# Reuse outer containment; network blocking must be proven, never assumed.
			if [[ "$block_network" == true ]] && ! _sandbox_outer_blocks_network; then
				log_sandbox "$SANDBOX_ERROR_LEVEL" "Network blocking requested inside a sandbox that does not verifiably deny network"
				return 126
			fi
			_sandbox_exec_with_pgkill "$timeout_secs" "$stdout_file" "$stderr_file" \
				"${d_exec_args[@]}" || dispatch_exit=$?
			return "$dispatch_exit"
		fi
		# GH#41059: Seatbelt refuses to exec setuid binaries, and /bin/ps is
		# setuid root. The OpenCode plugin proves its runtime owner with
		# `ps -o lstart=`; without it every worker tool call fails with
		# runtime-owner-unresolved. ps only reads the process table and cannot
		# deliver signals, so running it outside the sandbox keeps containment.
		local seatbelt_profile="(version 1)(allow default)(deny signal)(allow signal (target same-sandbox))(allow process-exec (literal \"/bin/ps\") (with no-sandbox))"
		if [[ "$block_network" == true ]]; then
			seatbelt_profile="${seatbelt_profile}(deny network*)"
		fi
		_sandbox_exec_with_pgkill "$timeout_secs" "$stdout_file" "$stderr_file" \
			sandbox-exec -p "$seatbelt_profile" \
			"${d_exec_args[@]}" || dispatch_exit=$?
	else
		if [[ "$block_network" == true ]]; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Network blocking requested but no enforcing deny-all backend is available"
			return 126
		fi
		_sandbox_exec_with_pgkill "$timeout_secs" "$stdout_file" "$stderr_file" \
			"${d_exec_args[@]}" || dispatch_exit=$?
	fi

	return "$dispatch_exit"
}

# Handle post-execution steps: timeout warning, output emission, audit log, cleanup.
# Arguments:
#   $1 - exit_code
#   $2 - timeout_secs
#   $3 - stdout_file
#   $4 - stderr_file
#   $5 - command_tainted (true|false)
#   $6 - cmd_str
#   $7 - duration (seconds)
#   $8 - block_network (true|false)
#   $9 - extra_passthrough
#   $10 - egress_state
#   $11 - egress_backend_id
_sandbox_run_post_exec() {
	local exit_code="$1"
	local timeout_secs="$2"
	local stdout_file="$3"
	local stderr_file="$4"
	local command_tainted="$5"
	local cmd_str="$6"
	local duration="$7"
	local block_network="$8"
	local extra_passthrough="$9"
	local egress_state_value="${10}"
	local egress_backend_value="${11}"

	# Handle timeout (exit code 124 from _sandbox_exec_with_pgkill)
	if [[ $exit_code -eq 124 ]]; then
		log_sandbox "WARN" "Command timed out after ${timeout_secs}s"
	fi

	# Output results with redaction and taint-aware handling.
	# In --stream-stdout mode, stdout was already sent to the caller in
	# real-time (not captured to file), so skip its emission here.
	if [[ "${stream_stdout:-false}" != "true" ]]; then
		_sandbox_emit_redacted_output "$stdout_file" "stdout" "$command_tainted"
	fi
	_sandbox_emit_redacted_output "$stderr_file" "stderr" "$command_tainted"

	# Audit log
	log_execution "$cmd_str" "$exit_code" "$duration" "$timeout_secs" "$block_network" "$extra_passthrough" "$egress_state_value" "$egress_backend_value"

	# Async cleanup of old temp dirs (older than 60 minutes).
	# stderr is not suppressed so permission errors or other persistent failures
	# remain visible for debugging rather than silently consuming disk space.
	find "$SANDBOX_TMP_BASE" -maxdepth 1 -type d -mmin +60 -exec rm -rf {} + &

	return 0
}

# Check the secret IO guard for a command string.
# Returns 0 (proceed) or 126 (blocked). Logs and records the blocked execution.
# Arguments:
#   $1 - secret_io_guard (true|false)
#   $2 - allow_secret_io (true|false)
#   $3 - cmd_str
#   $4 - timeout_secs
#   $5 - block_network (true|false)
#   $6 - extra_passthrough
#   $7 - audit-safe command text
_sandbox_run_check_secret_guard() {
	local secret_io_guard="$1"
	local allow_secret_io="$2"
	local cmd_str="$3"
	local timeout_secs="$4"
	local block_network="$5"
	local extra_passthrough="$6"
	local audit_cmd_str="${7:-$cmd_str}"

	if [[ "$secret_io_guard" == "true" ]] && [[ "$allow_secret_io" != "true" ]]; then
		local block_reason
		if block_reason="$(_sandbox_secret_block_reason "$cmd_str")"; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Blocked command due to secret leak risk: ${block_reason}"
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Use --allow-secret-io only for explicit user-approved local operations"
			log_execution "$audit_cmd_str" 126 0 "$timeout_secs" "$block_network" "$extra_passthrough"
			return 126
		fi
	fi
	return 0
}

# Log execution intent and detect secret-tainted output.
# Prints "true" or "false" to stdout to indicate whether the command is tainted.
# Arguments:
#   $1 - display command string
#   $2 - timeout_secs
#   $3 - block_network (true|false)
#   $4 - network_tiering (true|false)
#   $5 - heuristic-only command text
#   $6 - egress state
#   $7 - egress backend ID
_sandbox_run_pre_exec() {
	local cmd_str="$1"
	local timeout_secs="$2"
	local block_network="$3"
	local network_tiering="$4"
	local heuristic_text="$5"
	local egress_state_value="$6"
	local egress_backend_value="$7"

	log_sandbox "INFO" "Executing (timeout=${timeout_secs}s, network_blocked=${block_network}, tiering=${network_tiering}, egress=${egress_state_value}, backend=${egress_backend_value}): ${cmd_str:0:200}"

	local command_tainted=false
	if _sandbox_is_secret_tainted_command "$heuristic_text"; then
		command_tainted=true
	fi
	printf '%s' "$command_tainted"
	return 0
}

# Parse sandbox_run flags into caller-scoped variables (bash dynamic scoping).
# Caller must declare all target variables as local before calling this function:
#   timeout_secs, block_network, network_tiering, allow_secret_io,
#   worker_id, extra_passthrough, stream_stdout, egress_mode,
#   egress_policy_profile, home_override, cmd_args (array).
# Returns 0 on success, 1 if no command was provided after flag parsing.
_sandbox_run_parse_args() {
	while [[ $# -gt 0 ]]; do
		case $1 in
		--timeout)
			timeout_secs="$2"
			if ((timeout_secs > SANDBOX_MAX_TIMEOUT)); then
				log_sandbox "WARN" "Timeout capped at ${SANDBOX_MAX_TIMEOUT}s (requested ${timeout_secs}s)"
				timeout_secs=$SANDBOX_MAX_TIMEOUT
			fi
			shift 2
			;;
		--no-network)
			block_network=true
			shift
			;;
		--network-tiering)
			network_tiering=true
			shift
			;;
		--egress-mode)
			egress_mode="$2"
			shift 2
			;;
		--egress-policy-profile)
			egress_policy_profile="$2"
			shift 2
			;;
		--home-dir)
			home_override="$2"
			shift 2
			;;
		--allow-secret-io)
			allow_secret_io=true
			shift
			;;
		--worker-id)
			worker_id="$2"
			shift 2
			;;
		--passthrough)
			extra_passthrough="$2"
			shift 2
			;;
		--stream-stdout)
			stream_stdout=true
			shift
			;;
		--private-output)
			private_output=true
			stream_stdout=true
			shift
			;;
		--)
			shift
			cmd_args=("$@")
			return 0
			;;
		*)
			cmd_args=("$@")
			return 0
			;;
		esac
	done
	return 0
}

_sandbox_validate_private_output_mode() {
	local private_output_value="$1"
	if [[ "$private_output_value" == "true" && "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" != "1" ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Private output requires an active private workload"
		return 2
	fi
	return 0
}

_sandbox_validate_run_options() {
	local private_output_value="$1"
	local egress_mode_value="$2"
	local policy_profile="$3"
	local home_override_value="$4"

	_sandbox_validate_private_output_mode "$private_output_value" || return $?
	case "$egress_mode_value" in
	off | auto | required) ;;
	*)
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Invalid worker egress mode '${egress_mode_value}' (expected off, auto, or required)"
		return 2
		;;
	esac
	if [[ "$policy_profile" != "default" &&
		! "$policy_profile" =~ ^provider:[A-Za-z0-9._-]+$ ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Invalid worker egress policy profile '${policy_profile}'"
		return 2
	fi
	if [[ -n "$home_override_value" &&
		("$home_override_value" != /* || ! -d "$home_override_value" || -L "$home_override_value") ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Isolated HOME must be an existing absolute non-symlink directory"
		return 2
	fi
	return 0
}

sandbox_run() {
	local timeout_secs="$SANDBOX_DEFAULT_TIMEOUT"
	local block_network=false
	local network_tiering=true
	local allow_secret_io=false
	local worker_id="sandbox-$$"
	local extra_passthrough=""
	local egress_mode="${AIDEVOPS_WORKER_EGRESS_MODE:-auto}"
	local egress_state="command-policy-only"
	local egress_backend=""
	local egress_backend_id="none"
	local egress_policy_profile="default"
	local home_override=""
	local secret_io_guard="${AIDEVOPS_BLOCK_SECRET_IO:-$SECRET_IO_GUARD_DEFAULT}"
	# Stream stdout mode (GH#15180 bug #4): when true, child stdout flows to
	# the caller's stdout in real-time instead of being captured to a file and
	# replayed after exit. This allows external watchdogs (e.g., the headless
	# activity watchdog) to monitor output as it's produced. Stderr is still
	# captured. Post-exec stdout emission is skipped (already streamed).
	local stream_stdout=false
	# Private output mode streams both stdout and stderr to the caller without
	# writing either stream to the sandbox temp directory. The caller must apply
	# a non-content filter before persistence.
	local private_output=false
	# cmd_args is an array — preserves spaces, avoids bash -c eval risks
	local -a cmd_args=()

	_sandbox_run_parse_args "$@"

	if [[ ${#cmd_args[@]} -eq 0 ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "No command provided"
		return 1
	fi
	_sandbox_validate_run_options \
		"$private_output" "$egress_mode" "$egress_policy_profile" "$home_override" || return $?

	local argv_json=""
	argv_json="$(_sandbox_argv_json "${cmd_args[@]}")" || return 126
	local cmd_str=""
	cmd_str="$(_sandbox_argv_display "${cmd_args[@]}")" || return 126
	local audit_cmd_str="$cmd_str"
	if [[ "$private_output" == "true" ]]; then
		audit_cmd_str="[private workload command suppressed]"
	fi
	local heuristic_text=""
	heuristic_text="$(_sandbox_argv_heuristic_text "${cmd_args[@]}")" || return 126

	_sandbox_run_check_secret_guard \
		"$secret_io_guard" "$allow_secret_io" "$heuristic_text" \
		"$timeout_secs" "$block_network" "$extra_passthrough" "$audit_cmd_str" || return $?
	if ! _sandbox_check_command_policy "$argv_json" "$worker_id"; then
		log_execution "$audit_cmd_str" 126 0 "$timeout_secs" "$block_network" "$extra_passthrough"
		return 126
	fi

	# Create isolated temp directory
	local exec_tmpdir child_tmpdir
	exec_tmpdir="${SANDBOX_TMP_BASE}/$(date +%s)-$$"
	mkdir -p "$exec_tmpdir"
	# Short child TMPDIR so Unix socket paths fit sun_path (GH#35571).
	child_tmpdir="$(_sandbox_resolve_child_tmpdir "$exec_tmpdir")"

	local -a env_args=()
	_sandbox_build_env_args "$child_tmpdir" "$extra_passthrough" "$home_override"
	local egress_policy_file="${exec_tmpdir}/egress-policy.json"
	if ! _sandbox_prepare_worker_egress "$egress_mode" "$egress_policy_file" "$worker_id" "$egress_policy_profile"; then
		log_execution "$audit_cmd_str" 126 0 "$timeout_secs" "$block_network" "$extra_passthrough" "unavailable" "none"
		rm -rf "$exec_tmpdir"
		_sandbox_cleanup_short_tmpdir "$child_tmpdir" "$exec_tmpdir"
		return 126
	fi

	local stdout_file="${exec_tmpdir}/stdout"
	local stderr_file="${exec_tmpdir}/stderr"
	local command_tainted
	command_tainted="$(_sandbox_run_pre_exec \
		"$audit_cmd_str" "$timeout_secs" "$block_network" "$network_tiering" "$heuristic_text" \
		"$egress_state" "$egress_backend_id")"

	local start_time exit_code=0
	start_time="$(date +%s)"

	_sandbox_run_dispatch \
		"$block_network" "$timeout_secs" "$stdout_file" "$stderr_file" \
		"$egress_backend" "$egress_policy_file" "$worker_id" \
		"${env_args[@]}" "--" "${cmd_args[@]}" || exit_code=$?
	rm -f "$egress_policy_file"
	_sandbox_cleanup_short_tmpdir "$child_tmpdir" "$exec_tmpdir"

	local end_time duration
	end_time="$(date +%s)"
	duration=$((end_time - start_time))

	_sandbox_run_post_exec \
		"$exit_code" "$timeout_secs" "$stdout_file" "$stderr_file" \
		"$command_tainted" "$audit_cmd_str" "$duration" "$block_network" "$extra_passthrough" \
		"$egress_state" "$egress_backend_id"

	return "$exit_code"
}

# =============================================================================
# Audit
# =============================================================================

sandbox_audit() {
	local last_n=20

	while [[ $# -gt 0 ]]; do
		case $1 in
		--last)
			last_n="$2"
			shift 2
			;;
		*) shift ;;
		esac
	done

	if [[ ! -f "$SANDBOX_LOG" ]]; then
		echo "No sandbox executions logged yet."
		return 0
	fi

	echo "Last ${last_n} sandboxed executions:"
	echo "---"
	# Single jq call per line extracts all four fields at once via @tsv,
	# replacing four separate jq invocations and significantly reducing overhead
	# for large log files.
	tail -n "$last_n" "$SANDBOX_LOG" | while IFS= read -r line; do
		local ts cmd exit_code duration
		IFS=$'\t' read -r ts cmd exit_code duration < <(
			printf '%s' "$line" | jq -r '[.ts, .cmd, .exit, .duration_s] | map(. // "?") | @tsv'
		)
		# Truncate command display to 80 chars
		cmd="${cmd:0:80}"
		printf '%s  exit=%s  %ss  %s\n' "$ts" "$exit_code" "$duration" "$cmd"
	done
	return 0
}

# =============================================================================
# Config
# =============================================================================

sandbox_config() {
	echo "Sandbox configuration:"
	echo "  Log:          ${SANDBOX_LOG}"
	echo "  Tmp base:     ${SANDBOX_TMP_BASE}"
	echo "  Timeout:      ${SANDBOX_DEFAULT_TIMEOUT}s (max ${SANDBOX_MAX_TIMEOUT}s)"
	echo "  Max output:   $((SANDBOX_MAX_OUTPUT_BYTES / 1048576))MB per stream"
	echo "  Secret guard: ${AIDEVOPS_BLOCK_SECRET_IO:-$SECRET_IO_GUARD_DEFAULT}"
	echo "  Passthrough:  ${DEFAULT_PASSTHROUGH}"
	echo "  Net tiering:  enforced by shared worker command policy"
	echo "  Egress mode:  ${AIDEVOPS_WORKER_EGRESS_MODE:-auto}"
	echo "  Egress backend: $([[ -n "${AIDEVOPS_WORKER_EGRESS_BACKEND:-}" ]] && echo configured || echo none)"
	echo ""
	if [[ -f "$SANDBOX_LOG" ]]; then
		local count
		count="$(wc -l <"$SANDBOX_LOG" | xargs)"
		echo "  Executions logged: ${count}"
	else
		echo "  Executions logged: 0"
	fi
	return 0
}

# =============================================================================
# Help
# =============================================================================

sandbox_help() {
	cat <<'HELP'
sandbox-exec-helper.sh — Lightweight execution sandbox

Commands:
  run command [args...]      Execute command in sandboxed environment
  dispatch-sandbox-needed    Exit 0 if dispatch would apply Seatbelt, 1 otherwise
  worker-shell-which [name...]
                             Exit 1 and print the first name this PATH resolves
                             but a sandboxed worker's $SHELL -c cannot (default:
                             node aidevops git gh); 0 parity, 2 probe failure
  audit [--last N]           Show recent sandboxed executions
  config --show              Show sandbox configuration
  help                       Show this help

Run options:
HELP
	printf '  --timeout N                Timeout in seconds (default: %ss, max: %ss)\n' \
		"$SANDBOX_DEFAULT_TIMEOUT" "$SANDBOX_MAX_TIMEOUT"
	cat <<'HELP'
  --no-network               Block network access (macOS only, uses seatbelt)
  --network-tiering          Compatibility flag; enforcement is enabled by default
  --egress-mode MODE         Whole-process backend mode: off|auto|required
  --egress-policy-profile P  Policy profile: default|provider:NAME
  --home-dir PATH            Override HOME inside the clean environment
  --allow-secret-io          Bypass secret-output guard for this command only
  --worker-id ID             Worker identifier for network tier logs
  --passthrough "VAR1,VAR2"  Additional env vars to pass through

  Command and its arguments are passed as separate shell words — not a single
  quoted string. This correctly handles arguments containing spaces and avoids
  shell injection via bash -c evaluation.

Examples:
  sandbox-exec-helper.sh run ls -la /tmp
  sandbox-exec-helper.sh run --timeout 60 npm test
  sandbox-exec-helper.sh run --no-network python3 script.py
  sandbox-exec-helper.sh run --network-tiering --worker-id w123 curl https://api.github.com/repos
  sandbox-exec-helper.sh run --allow-secret-io gopass show aidevops/EXAMPLE
  sandbox-exec-helper.sh run --passthrough "GITHUB_TOKEN" gh pr list
  sandbox-exec-helper.sh audit --last 10

Security model:
  - Environment cleared (env -i) with minimal passthrough
  - Each execution gets isolated TMPDIR
  - Configurable timeout with hard kill
  - Secret-output command guard blocks likely credential leakage patterns
  - Optional network blocking (macOS seatbelt)
  - Recognized direct network clients block Tier 5 and DNS-exfiltration targets
  - Configured backends wrap the complete process tree before command execution
  - required mode fails closed when no verified process-tree backend is ready
  - auto mode reports command-policy-only when containment is unavailable
  - All executions logged to JSONL audit trail (jq-safe JSON, injection-proof)
  - Output capped at 10MB per stream

Backend contract:
  Set AIDEVOPS_WORKER_EGRESS_BACKEND to an absolute executable path. The backend
  must implement `probe --policy FILE` and `run --policy FILE --worker-id ID --
  COMMAND...` using the v1 JSON contracts documented in this script.
HELP
	return 0
}

# =============================================================================
# Main
# =============================================================================

main() {
	local cmd="${1:-help}"
	local status=0
	shift || true

	case "$cmd" in
	run) sandbox_run "$@" || status=$? ;;
	dispatch-sandbox-needed) _sandbox_dispatch_uses_seatbelt || status=$? ;;
	worker-shell-which) sandbox_worker_shell_which "$@" || status=$? ;;
	audit) sandbox_audit "$@" || status=$? ;;
	config) sandbox_config "$@" || status=$? ;;
	help) sandbox_help || status=$? ;;
	*)
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Unknown command: ${cmd}"
		sandbox_help
		return 1
		;;
	esac
	return "$status"
}

# Source guard: only call main() when executed directly, not when sourced.
# This prevents the secondary watchdog (_sandbox_spawn_watchdog_bg) from
# triggering help output when it sources this script to load helper functions.
# Without this guard, sourcing the script would call main() with the watchdog's
# positional args (e.g., a numeric timeout), which falls through to the *)
# case in main() → sandbox_help() → help text printed to the sandbox's stdout
# pipe → contaminating the opencode output file → output_has_activity() returns
# "0" → headless-runtime-helper.sh records a backoff and never launches the
# worker. This was the root cause of GH#6617. (GH#6550)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
fi
