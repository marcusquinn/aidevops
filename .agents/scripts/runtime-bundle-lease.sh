#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Runtime-bundle PID leases for long-lived Pulse and worker processes.

_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE="${_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE:-}"

# Lease-publication lock shared by lease writers and the bundle pruner. It
# closes the check-then-delete race: a lease written under the lock is always
# seen by a pruner holding it, and a writer re-checks its bundle under it.
# The lock dir sits beside (not inside) the per-bundle lease dirs.
_AIDEVOPS_RUNTIME_BUNDLE_LEASE_LOCK_HELD=""

aidevops_runtime_bundle_lease_lock_acquire() {
	local bundles_root="$1"
	local wait_ds="${AIDEVOPS_RUNTIME_BUNDLE_LEASE_LOCK_WAIT_DS:-30}"
	local lock_dir="${bundles_root}/.leases/.lock.d"
	local waited=0
	local owner_pid=""
	local missing=0

	[[ "$wait_ds" =~ ^[0-9]+$ ]] || wait_ds=30
	mkdir -p "${bundles_root}/.leases" 2>/dev/null || return 1
	while ! mkdir "$lock_dir" 2>/dev/null; do
		owner_pid=""
		if [[ -r "$lock_dir/pid" ]]; then
			IFS= read -r owner_pid <"$lock_dir/pid" || owner_pid=""
		fi
		if [[ "$owner_pid" =~ ^[0-9]+$ ]]; then
			missing=0
			if ! kill -0 "$owner_pid" 2>/dev/null && [[ ! -d "/proc/$owner_pid" ]] && ! ps -p "$owner_pid" >/dev/null 2>&1; then
				rm -f "$lock_dir/pid" || return 1
				rmdir "$lock_dir" 2>/dev/null || true
				continue
			fi
		else
			missing=$((missing + 1))
			if [[ "$missing" -ge 10 ]]; then
				rm -f "$lock_dir/pid"
				rmdir "$lock_dir" 2>/dev/null || true
				missing=0
				continue
			fi
		fi
		[[ "$waited" -lt "$wait_ds" ]] || return 1
		sleep 0.1 2>/dev/null || sleep 1
		waited=$((waited + 1))
	done
	if ! printf '%s\n' "$$" >"$lock_dir/pid"; then
		rmdir "$lock_dir" 2>/dev/null || true
		return 1
	fi
	_AIDEVOPS_RUNTIME_BUNDLE_LEASE_LOCK_HELD="$lock_dir"
	return 0
}

aidevops_runtime_bundle_lease_lock_release() {
	local lock_dir="${_AIDEVOPS_RUNTIME_BUNDLE_LEASE_LOCK_HELD:-}"
	[[ -n "$lock_dir" ]] || return 0
	_AIDEVOPS_RUNTIME_BUNDLE_LEASE_LOCK_HELD=""
	rm -f "$lock_dir/pid"
	rmdir "$lock_dir" 2>/dev/null || true
	return 0
}

# Caller holds the lease lock. Refuses to lease a bundle that was pruned.
_aidevops_runtime_bundle_lease_write_locked() {
	local agents_root="$1"
	local lease_dir="$2"
	local lease_file="$3"
	local lease_tmp="$4"
	[[ -d "$agents_root" ]] || return 1
	mkdir -p "$lease_dir" || return 1
	: >"$lease_tmp" || return 1
	chmod 600 "$lease_tmp" 2>/dev/null || {
		rm -f "$lease_tmp"
		return 1
	}
	if ! printf '%s\n' "$agents_root" >"$lease_tmp" || ! mv "$lease_tmp" "$lease_file"; then
		rm -f "$lease_tmp"
		return 1
	fi
	return 0
}

aidevops_runtime_bundle_lease_acquire() {
	local requested_root="${1:-${AIDEVOPS_AGENTS_DIR:-}}"
	local bundles_root="${AIDEVOPS_RUNTIME_BUNDLES_DIR:-${HOME:-}/.aidevops/runtime-bundles}"
	local agents_root=""
	local physical_bundles_root=""
	local bundle_dir=""
	local bundle_id=""
	local lease_dir=""
	local lease_file=""
	local lease_tmp=""

	if [[ -n "$_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE" && -f "$_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE" ]]; then
		return 0
	fi
	_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE=""
	[[ -n "$requested_root" && -d "$requested_root" ]] || return 0
	[[ -n "$bundles_root" && -d "$bundles_root" ]] || return 0
	agents_root=$(cd "$requested_root" && pwd -P) || return 0
	physical_bundles_root=$(cd "$bundles_root" && pwd -P) || return 0
	[[ "${agents_root##*/}" == "agents" ]] || return 0
	bundle_dir="${agents_root%/agents}"
	[[ "$bundle_dir" != "$agents_root" && "${bundle_dir%/*}" == "$physical_bundles_root" ]] || return 0
	bundle_id="${bundle_dir##*/}"
	case "$bundle_id" in
	"" | .*) return 0 ;;
	esac

	lease_dir="${physical_bundles_root}/.leases/${bundle_id}"
	lease_file="${lease_dir}/$$"
	lease_tmp="${lease_dir}/.$$-${RANDOM}.tmp"
	aidevops_runtime_bundle_lease_lock_acquire "$physical_bundles_root" || return 1
	if ! _aidevops_runtime_bundle_lease_write_locked "$agents_root" "$lease_dir" "$lease_file" "$lease_tmp"; then
		aidevops_runtime_bundle_lease_lock_release
		return 1
	fi
	aidevops_runtime_bundle_lease_lock_release
	_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE="$lease_file"
	return 0
}

aidevops_runtime_bundle_lease_release() {
	local lease_file="${_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE:-}"
	local lease_dir=""
	local leases_root=""
	[[ -n "$lease_file" ]] || return 0
	_AIDEVOPS_RUNTIME_BUNDLE_LEASE_FILE=""
	if [[ "${lease_file##*/}" != "$$" ]]; then
		return 1
	fi
	lease_dir="${lease_file%/*}"
	leases_root="${lease_dir%/*}"
	rm -f "$lease_file" 2>/dev/null || return 1
	rmdir "$lease_dir" 2>/dev/null || true
	rmdir "$leases_root" 2>/dev/null || true
	return 0
}
