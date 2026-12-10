#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# approval-pq-helper.sh — ML-DSA-65 dual-signature helpers for approval-helper.
# =============================================================================
# Companion module sourced by approval-helper.sh (GH#41230 Phase 4b).

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_APPROVAL_PQ_HELPER_LOADED:-}" ]] && return 0
_APPROVAL_PQ_HELPER_LOADED=1

_APPROVAL_PQ_BEGIN_MARKER="-----BEGIN AIDEVOPS ML-DSA-65 SIGNATURE-----"

# Never execute user-writable Python environments when running as root (sudo).
_approval_pq_run_python() {
	local pq_lib="$1"
	shift
	if [[ "$(id -u)" -eq 0 ]]; then
		local sys_py=""
		for sys_py in /usr/bin/python3 /usr/local/bin/python3; do
			if [[ -x "$sys_py" && ! -L "$sys_py" ]]; then
				env -i PATH="/usr/bin:/bin" LC_ALL="C" HOME="${HOME:-/root}" \
					"$sys_py" -I -B "$pq_lib" "$@"
				return $?
			fi
		done
		return 1
	fi
	local candidate=""
	local approval_home="${_APPROVAL_HOME:-$HOME}"
	if [[ "${AIDEVOPS_APPROVAL_TEST_MODE:-0}" == "1" && -n "${AIDEVOPS_VAULT_PYTHON:-}" && -x "${AIDEVOPS_VAULT_PYTHON}" ]]; then
		"${AIDEVOPS_VAULT_PYTHON}" "$pq_lib" "$@"
		return $?
	fi
	for candidate in \
		"${approval_home}/.aidevops/.agent-workspace/python-env/vault/bin/python3" \
		"${HOME}/.aidevops/.agent-workspace/python-env/vault/bin/python3"; do
		if [[ -n "$candidate" && -x "$candidate" ]]; then
			"$candidate" "$pq_lib" "$@"
			return $?
		fi
	done
	python3 -I -B "$pq_lib" "$@"
	return $?
}

_approval_pq_lib() {
	printf '%s/pq_signature_lib.py\n' "${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
	return 0
}

_approval_pq_pub_for() {
	local ed_pub="$1"
	if [[ -n "${AIDEVOPS_APPROVAL_PQ_PUB:-}" && "$(id -u)" -ne 0 ]]; then
		printf '%s\n' "$AIDEVOPS_APPROVAL_PQ_PUB"
		return 0
	fi
	printf '%s/approval-mldsa65.pub\n' "$(dirname "$ed_pub")"
	return 0
}

_approval_pq_key_for() {
	local ed_key="$1"
	if [[ -n "${AIDEVOPS_APPROVAL_PQ_KEY:-}" && "$(id -u)" -ne 0 ]]; then
		printf '%s\n' "$AIDEVOPS_APPROVAL_PQ_KEY"
		return 0
	fi
	printf '%s/approval-mldsa65.key\n' "$(dirname "$ed_key")"
	return 0
}

_approval_pq_checkpoint_for() {
	local ed_pub="$1"
	if [[ -n "${AIDEVOPS_APPROVAL_PQ_CHECKPOINT:-}" && "$(id -u)" -ne 0 ]]; then
		printf '%s\n' "$AIDEVOPS_APPROVAL_PQ_CHECKPOINT"
		return 0
	fi
	printf '%s/approval-pq-checkpoint.json\n' "$(dirname "$ed_pub")"
	return 0
}

_approval_pq_temp_file() {
	local temp_base="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	if [[ "$(id -u)" -eq 0 ]]; then
		mktemp -t aidevops-pq-sig.XXXXXX
		return $?
	fi
	mkdir -p "$temp_base"
	chmod 700 "$temp_base"
	mktemp "${temp_base}/aidevops-pq-sig.XXXXXX"
	return $?
}

_approval_iso_to_epoch() {
	local iso_ts="$1"
	local py_bin="python3"
	[[ -n "$iso_ts" ]] || return 1
	[[ -x /usr/bin/python3 ]] && py_bin="/usr/bin/python3"
	"$py_bin" -I -B - "$iso_ts" <<'PY' 2>/dev/null || return 1
import sys
from datetime import datetime, timezone

raw = sys.argv[1].strip()
if raw.endswith("Z"):
    raw = raw[:-1] + "+00:00"
dt = datetime.fromisoformat(raw)
if dt.tzinfo is None:
    raise SystemExit(1)
print(int(dt.astimezone(timezone.utc).timestamp()))
PY
	return 0
}

_approval_sign_pq_payload() {
	local payload="$1"
	local ed_key="$2"
	local out_file="$3"
	local pq_key=""
	local pq_pub=""
	local pq_lib=""

	pq_key=$(_approval_pq_key_for "$ed_key")
	pq_pub="$(dirname "$(dirname "$ed_key")")/approval-mldsa65.pub"
	if [[ -L "$pq_key" || -L "$pq_pub" ]]; then
		_print_error "Refusing symlinked ML-DSA-65 approval key material"
		return 1
	fi
	if [[ ! -f "$pq_key" ]]; then
		if [[ -e "$pq_pub" || "${AIDEVOPS_REQUIRE_PQ_SIGNATURES:-0}" == "1" ]]; then
			_print_error "ML-DSA-65 approval private key missing while PQ policy/anchor is active: $pq_key"
			return 1
		fi
		: >"$out_file"
		return 0
	fi
	pq_lib=$(_approval_pq_lib)
	if ! printf '%s' "$payload" | _approval_pq_run_python "$pq_lib" sign \
		--key "$pq_key" --namespace "$APPROVAL_NAMESPACE" --armored >"$out_file" 2>/dev/null; then
		_print_error "ML-DSA-65 approval signing failed"
		return 1
	fi
	[[ -s "$out_file" ]] || return 1
	return 0
}

# #aidevops:trust-boundary — Historical pre-checkpoint exemption requires GitHub
# server-authenticated comment timestamps (created_at == updated_at < checkpoint_at)
# in addition to payload.issued_at < checkpoint_at. A quantum attacker with only
# Ed25519 cannot forge server-side comment creation timestamps.
_approval_pq_historical_exempt() {
	local payload="$1"
	local ed_pub="$2"
	local pq_pub="$3"
	local comment_created_at="${4:-}"
	local comment_updated_at="${5:-}"
	local checkpoint_file=""
	local pq_lib=""
	local checkpoint_at=""
	local issued_iso=""
	local issued_epoch=""
	local comment_epoch=""

	[[ -n "$comment_created_at" && -n "$comment_updated_at" ]] || return 1
	[[ "$comment_created_at" == "$comment_updated_at" ]] || return 1
	checkpoint_file=$(_approval_pq_checkpoint_for "$ed_pub")
	[[ -f "$checkpoint_file" && ! -L "$checkpoint_file" ]] || return 1
	pq_lib=$(_approval_pq_lib)
	checkpoint_at=$(_approval_pq_run_python "$pq_lib" verify-checkpoint \
		--checkpoint "$checkpoint_file" --ssh-pub "$ed_pub" --pq-pub "$pq_pub" 2>/dev/null) || return 1
	[[ "$checkpoint_at" =~ ^[1-9][0-9]*$ ]] || return 1
	comment_epoch=$(_approval_iso_to_epoch "$comment_created_at") || return 1
	((comment_epoch < checkpoint_at)) || return 1
	issued_iso=$(jq -r '.issued_at // empty' <<<"$payload" 2>/dev/null) || return 1
	issued_epoch=$(_approval_iso_to_epoch "$issued_iso") || return 1
	((issued_epoch < checkpoint_at))
	return $?
}

_approval_verify_pq_comment() {
	local body="$1"
	local payload="$2"
	local ed_pub="$3"
	local mode="${4:-verify}"
	local comment_created_at="${5:-}"
	local comment_updated_at="${6:-}"
	local pq_pub=""
	local block3=""
	local require_pq="${AIDEVOPS_REQUIRE_PQ_SIGNATURES:-0}"
	local pq_lib=""
	local sig_file=""

	pq_pub=$(_approval_pq_pub_for "$ed_pub")
	if [[ -L "$pq_pub" ]]; then
		return 1
	fi
	block3=$(_extract_fenced_block "$body" 3)
	if [[ -n "$block3" && "$block3" != "${_APPROVAL_PQ_BEGIN_MARKER}"* ]]; then
		return 1
	fi
	if [[ "$mode" == "integrity" ]]; then
		return 0
	fi
	if [[ "$require_pq" != "1" && ! -e "$pq_pub" && -z "$block3" ]]; then
		return 0
	fi
	if [[ -f "$pq_pub" && "$require_pq" != "1" && -z "$block3" ]]; then
		if _approval_pq_historical_exempt "$payload" "$ed_pub" "$pq_pub" "$comment_created_at" "$comment_updated_at"; then
			return 0
		fi
		return 1
	fi
	if [[ ! -f "$pq_pub" || -z "$block3" ]]; then
		return 1
	fi
	pq_lib=$(_approval_pq_lib)
	sig_file=$(_approval_pq_temp_file) || return 1
	printf '%s\n' "$block3" >"$sig_file"
	local rc=0
	printf '%s' "$payload" | _approval_pq_run_python "$pq_lib" verify \
		--pub "$pq_pub" --namespace "$APPROVAL_NAMESPACE" --signature "$sig_file" >/dev/null 2>&1 || rc=$?
	rm -f "$sig_file"
	return "$rc"
}

cmd_setup_pq() {
	local real_user="${SUDO_USER:-$(whoami)}"
	local real_home=""
	real_home=$(_resolve_real_home)
	local actual_dir="${real_home}/.aidevops/approval-keys"
	if [[ "${AIDEVOPS_APPROVAL_TEST_MODE:-0}" == "1" && -n "${AIDEVOPS_APPROVAL_DIR:-}" ]]; then
		actual_dir="$AIDEVOPS_APPROVAL_DIR"
	fi
	local actual_priv="${actual_dir}/private"
	local ed_key="${actual_priv}/approval.key"
	local ed_pub="${actual_dir}/approval.pub"
	local pq_key="${actual_priv}/approval-mldsa65.key"
	local pq_pub="${actual_dir}/approval-mldsa65.pub"
	local checkpoint="${actual_dir}/approval-pq-checkpoint.json"
	local pq_lib=""
	local owner_uid=""

	if [[ "$(id -u)" -ne 0 && "${AIDEVOPS_APPROVAL_TEST_MODE:-0}" != "1" ]]; then
		_print_error "This command must be run with sudo"
		echo "Usage: $(approval_cli_prefix) approve setup-pq"
		return 1
	fi
	local path_item=""
	for path_item in "$actual_dir" "$actual_priv" "$ed_key" "$ed_pub" "$pq_key" "$pq_pub" "$checkpoint"; do
		if [[ -L "$path_item" ]]; then
			_print_error "Refusing symlinked approval key directory or files"
			return 1
		fi
	done
	if [[ ! -f "$ed_key" || ! -f "$ed_pub" ]]; then
		_print_error "Ed25519 approval key pair must exist first; run: $(approval_cli_prefix) approve setup"
		return 1
	fi
	pq_lib=$(_approval_pq_lib)
	if ! _approval_pq_run_python "$pq_lib" runtime-check >/dev/null 2>&1; then
		_print_error "ML-DSA-65 requires trusted OpenSSL 3.5+ (under sudo) or managed Vault Python (cryptography 50+)"
		return 1
	fi
	if [[ "$(id -u)" -eq 0 ]]; then
		owner_uid=$(id -u "$real_user" 2>/dev/null || true)
	fi
	local -a keygen_args=(keygen --private "$pq_key" --public "$pq_pub")
	[[ -n "$owner_uid" ]] && keygen_args+=(--public-owner-uid "$owner_uid")
	if [[ ! -f "$pq_key" ]]; then
		_approval_pq_run_python "$pq_lib" "${keygen_args[@]}" >/dev/null || return 1
		_print_ok "Generated companion ML-DSA-65 approval key pair"
	else
		_print_info "Companion ML-DSA-65 approval key already exists: $pq_key"
	fi
	if [[ ! -f "$checkpoint" ]]; then
		local -a cp_args=(
			write-checkpoint
			--ssh-key "$ed_key" --ssh-pub "$ed_pub"
			--pq-key "$pq_key" --pq-pub "$pq_pub"
			--output "$checkpoint"
		)
		[[ -n "$owner_uid" ]] && cp_args+=(--owner-uid "$owner_uid")
		_approval_pq_run_python "$pq_lib" "${cp_args[@]}" >/dev/null || return 1
		_print_ok "Recorded dual-signed PQ migration checkpoint: $checkpoint"
	fi
	_print_ok "ML-DSA-65 companion approval key configured: $pq_pub"
	return 0
}
