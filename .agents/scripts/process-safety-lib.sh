#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# process-safety-lib.sh — shared signal-target guard (GH#40830, t19446).
#
# #aidevops:trust-boundary invariant: aidevops cleanup NEVER signals a process
# it does not own. A macOS cleanup once sent SIGTERM to every launchd-parented
# process (all GUI apps). Every tree-kill helper must ask this guard first:
#   - the target must be a canonical decimal PID greater than 1;
#   - it must not be the caller ($$ / BASHPID) or any ancestor of the caller;
#   - when an owner is given, it must be a live descendant of that owner in
#     one `ps -axo pid=,ppid=` snapshot taken at signal time.
# Failure to read the process table fails closed (no signal).
#
# Bash 3.2 compatible; dependencies: ps, awk, tr.

[[ -n "${_AIDEVOPS_PROCESS_SAFETY_LOADED:-}" ]] && return 0
_AIDEVOPS_PROCESS_SAFETY_LOADED=1

# Print one "pid ppid" row per live process (one snapshot).
aidevops_proc_table() {
	LC_ALL=C ps -axo pid=,ppid= 2>/dev/null || true
	return 0
}

# Print every descendant of $1 (excluding $1), parents before children.
# A root that is not a PID > 1 yields nothing: descendants of launchd/init
# are never a valid cleanup set.
# Arguments: $1 - root PID, $2 - process table (aidevops_proc_table output)
aidevops_proc_descendants() {
	local root_pid="${1:-}"
	local table="${2:-}"
	[[ "$root_pid" =~ ^[1-9][0-9]*$ && "$root_pid" != "1" && -n "$table" ]] || return 0
	printf '%s\n' "$table" | awk -v root="$root_pid" '
		$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1 != $2 { kids[$2] = kids[$2] " " $1 }
		END {
			seen[root] = 1
			queue = kids[root]
			while (queue != "") {
				m = split(queue, ids, " ")
				queue = ""
				for (k = 1; k <= m; k++) {
					p = ids[k]
					if (p in seen) continue
					seen[p] = 1
					print p
					if (p in kids) queue = queue kids[p]
				}
			}
		}'
	return 0
}

# Print the ancestor chain of $1 (excluding $1, including PID 1/0).
# Arguments: $1 - PID, $2 - process table
aidevops_proc_ancestors() {
	local start_pid="${1:-}"
	local table="${2:-}"
	[[ "$start_pid" =~ ^[0-9]+$ && -n "$table" ]] || return 0
	printf '%s\n' "$table" | awk -v start="$start_pid" '
		$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { parent[$1] = $2 }
		END {
			p = start
			seen[p] = 1
			while (p in parent) {
				p = parent[p]
				if (p in seen) break
				seen[p] = 1
				print p
				if (p <= 1) break
			}
		}'
	return 0
}

# Quiet predicate: is $1 a live descendant of owner $2 (PID > 1)?
# Use it to decide whether to act at all (e.g. a reaped child whose PID may be
# recycled); use aidevops_signal_target_allowed immediately before signalling.
# Arguments: $1 - PID, $2 - owner PID, $3 - optional process table
aidevops_pid_is_live_descendant() {
	local pid="${1:-}"
	local owner="${2:-}"
	local table="${3:-}"
	[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "1" ]] || return 1
	[[ "$owner" =~ ^[1-9][0-9]*$ && "$owner" != "1" ]] || return 1
	[[ -n "$table" ]] || table="$(aidevops_proc_table)"
	[[ -n "$table" ]] || return 1
	_aidevops_pid_in_lines "$pid" "$(aidevops_proc_descendants "$owner" "$table")"
	return $?
}

# Exact whole-line membership without a pipe (no SIGPIPE under pipefail, which
# could otherwise turn a refusal into an allow).
# Arguments: $1 - PID, $2 - newline-separated PID list
_aidevops_pid_in_lines() {
	local needle="${1:-}"
	local haystack="${2:-}"
	[[ -n "$needle" && -n "$haystack" ]] || return 1
	case $'\n'"${haystack}"$'\n' in
	*$'\n'"${needle}"$'\n'*) return 0 ;;
	esac
	return 1
}

_aidevops_signal_refusal_log() {
	local target="$1"
	local owner="$2"
	local reason="$3"
	local log_file="${AIDEVOPS_PROCESS_SAFETY_LOG:-${HOME}/.aidevops/logs/process-safety.log}"
	local log_dir="${log_file%/*}"
	[[ -d "$log_dir" && -w "$log_dir" ]] || return 0
	printf '%s refused-signal target=%s owner=%s reason=%s caller_pid=%s script=%s stack=%s\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" "$target" "${owner:-none}" "$reason" \
		"${BASHPID:-$$}" "${0##*/}" "${FUNCNAME[*]:2}" >>"$log_file" 2>/dev/null || true
	return 0
}

# Decide whether a cleanup may signal a PID. Returns 0 only when allowed.
# #aidevops:trust-boundary — never signal non-descendants (GH#40830).
# Arguments:
#   $1 - target PID
#   $2 - optional owner PID; when set the target must be its live descendant
#   $3 - optional process table (reuse one snapshot across many decisions)
aidevops_signal_target_allowed() {
	local target="${1:-}"
	local owner="${2:-}"
	local table="${3:-}"
	local self_pid="${BASHPID:-$$}"
	local reason=""

	if [[ ! "$target" =~ ^[1-9][0-9]*$ ]]; then
		reason="invalid-pid"
	elif [[ "$target" == "1" ]]; then
		reason="pid-1"
	elif [[ "$target" == "$$" || "$target" == "$self_pid" ]]; then
		reason="self"
	elif [[ -n "$owner" && (! "$owner" =~ ^[1-9][0-9]*$ || "$owner" == "1") ]]; then
		reason="invalid-owner"
	fi
	if [[ -z "$reason" ]]; then
		[[ -n "$table" ]] || table="$(aidevops_proc_table)"
		if [[ -z "$table" ]]; then
			reason="no-process-table"
		elif _aidevops_pid_in_lines "$target" "$(aidevops_proc_ancestors "$self_pid" "$table")" ||
			_aidevops_pid_in_lines "$target" "$(aidevops_proc_ancestors "$$" "$table")"; then
			reason="ancestor"
		elif [[ -n "$owner" ]] && ! _aidevops_pid_in_lines "$target" "$(aidevops_proc_descendants "$owner" "$table")"; then
			reason="not-descendant"
		fi
	fi
	[[ -z "$reason" ]] && return 0
	_aidevops_signal_refusal_log "$target" "$owner" "$reason"
	return 1
}

# Signal a verified root and its live descendants, children first.
# Every PID is checked against one snapshot; the caller and its ancestors are
# never signalled even if they appear under the root.
# Arguments:
#   $1 - signal name (TERM, KILL, ...)
#   $2 - root PID
#   $3 - optional owner PID (root must be its live descendant)
#   $4 - optional process table
aidevops_signal_process_tree() {
	local signal_name="${1:-TERM}"
	local root_pid="${2:-}"
	local owner="${3:-}"
	local table="${4:-}"
	local self_pid="${BASHPID:-$$}"
	local protected=""
	local pid=""
	local tree_list=""

	[[ -n "$table" ]] || table="$(aidevops_proc_table)"
	aidevops_signal_target_allowed "$root_pid" "$owner" "$table" || return 0
	protected=" $$ ${self_pid} $(
		{
			aidevops_proc_ancestors "$self_pid" "$table"
			aidevops_proc_ancestors "$$" "$table"
		} | tr '\n' ' '
	) "
	# Deepest first so parents cannot respawn children mid-sweep.
	tree_list=$(aidevops_proc_descendants "$root_pid" "$table" |
		awk '{ row[NR] = $0 } END { for (i = NR; i >= 1; i--) print row[i] }')
	for pid in $tree_list; do
		[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "1" ]] || continue
		[[ "$protected" == *" ${pid} "* ]] && continue
		kill "-${signal_name}" "$pid" 2>/dev/null || true
	done
	kill "-${signal_name}" "$root_pid" 2>/dev/null || true
	return 0
}
