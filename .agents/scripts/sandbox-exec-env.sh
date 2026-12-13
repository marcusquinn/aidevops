#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Sandbox Exec -- Environment, TMPDIR and Egress
# =============================================================================
# Per-exec short TMPDIR, env arg construction and worker egress preparation.
# Split verbatim from sandbox-exec-helper.sh (GH#42444).
#
# Usage: source "${SCRIPT_DIR}/sandbox-exec-env.sh"
#
# Dependencies:
#   - shared-constants.sh, process-safety-lib.sh and the constants defined in
#     sandbox-exec-helper.sh (sourced by the orchestrator)
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
declare -F _sandbox_make_short_tmpdir >/dev/null && return 0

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

# GH#42867: when the parent lacks __NIXOS_SET_ENVIRONMENT_DONE and the cleared
# worker shell then cannot resolve a tool the parent resolves, retry once with
# the marker set. Only a demonstrated recovery appends it (never blind), so
# hosts without the problem see no change. Shared by probe and launch via
# _sandbox_build_env_args; appends to the caller's env_args.
_sandbox_nixos_marker_fallback() {
	[[ -z "${__NIXOS_SET_ENVIRONMENT_DONE:-}" ]] || return 0
	[[ "${_SANDBOX_NIXOS_FALLBACK_ACTIVE:-}" != "1" ]] || return 0
	local shell_bin="${SHELL:-}" name="" rc=0
	[[ -n "$shell_bin" && -x "$shell_bin" ]] || return 0
	local -a visible=()
	for name in ${_SANDBOX_FALLBACK_NAMES:-node git gh aidevops}; do
		command -v "$name" >/dev/null 2>&1 && visible+=("$name")
	done
	[[ ${#visible[@]} -gt 0 ]] || return 0
	# shellcheck disable=SC2016 # $n is expanded by the probed shell.
	local probe='for n in "$@"; do command -v "$n" >/dev/null 2>&1 || exit 1; done; exit 0'
	local -a base=("${env_args[@]}" "TMPDIR=${TMPDIR:-/tmp}")
	local -a runner=()
	command -v timeout >/dev/null 2>&1 && runner=(timeout 15)
	"${runner[@]}" "${base[@]}" "$shell_bin" -c "$probe" sh "${visible[@]}" </dev/null >/dev/null 2>&1 && return 0
	"${runner[@]}" "${base[@]}" "__NIXOS_SET_ENVIRONMENT_DONE=1" "$shell_bin" -c "$probe" sh "${visible[@]}" </dev/null >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 0 ]] && env_args+=("__NIXOS_SET_ENVIRONMENT_DONE=1")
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

	# GH#42867: absent marker + zsh startup replacing PATH hides parent tools.
	_sandbox_nixos_marker_fallback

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
# Returns 0 parity, 1 a name is missing, 2 invalid name or probe failure,
# 3 no requested name resolves in the caller (nothing compared; not parity).
sandbox_worker_shell_which() {
	local -a names=("$@") visible=() env_args=()
	local name="" shell_bin="${SHELL:-}" output="" rc=0
	[[ ${#names[@]} -gt 0 ]] || names=(node aidevops git gh)
	for name in "${names[@]}"; do
		[[ "$name" =~ ^[a-z][a-z0-9._-]{0,63}$ ]] || return 2
		command -v "$name" >/dev/null 2>&1 && visible+=("$name")
	done
	# Nothing to compare: not verified parity (GH#42848); callers must not
	# record this as a recovery.
	[[ ${#visible[@]} -gt 0 ]] || return 3
	# OpenCode's shell tool falls back to bash for fish and nu.
	case "${shell_bin##*/}" in
	'' | fish | nu) shell_bin=$(command -v bash 2>/dev/null) || return 2 ;;
	esac
	[[ -x "$shell_bin" ]] || return 2
	local _SANDBOX_FALLBACK_NAMES="${visible[*]}"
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

# Probe whether an existing Seatbelt profile prevents applying another profile.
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
