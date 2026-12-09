#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# security-scanners-helper.sh - pinned, checksum-verified gitleaks, trivy, zizmor, osv-scanner (t19486)
# Usage: security-scanners-helper.sh <install|status|run|help> [tool|all] [path]
# Binaries live outside PATH and are always called by absolute path; nothing runs from PATH or @latest.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
source "$SCRIPT_DIR/shared-constants.sh" || true

readonly SCANNER_TOOLS="gitleaks trivy zizmor osv-scanner"
readonly SCANNER_OUTPUT_DIR=".security-analysis/scanners"

_scanner_root() {
	printf '%s\n' "${AIDEVOPS_SECURITY_SCANNERS_DIR:-$HOME/.aidevops/tools/security-scanners}"
	return 0
}

_scanner_manifest() {
	printf '%s\n' "${AIDEVOPS_SECURITY_SCANNERS_MANIFEST:-$SCRIPT_DIR/../configs/security-scanners.conf}"
	return 0
}

# Prints linux-x86_64|linux-arm64|darwin-arm64|darwin-x86_64, else returns 1.
_scanner_platform() {
	local os arch
	os=$(uname -s | tr '[:upper:]' '[:lower:]')
	arch=$(uname -m)
	case "$arch" in
	x86_64 | amd64) arch="x86_64" ;;
	arm64 | aarch64) arch="arm64" ;;
	*) return 1 ;;
	esac
	case "$os" in
	linux | darwin) printf '%s-%s\n' "$os" "$arch" ;;
	*) return 1 ;;
	esac
	return 0
}

# Prints "version|asset|sha256" for a tool and platform, else returns 1.
_scanner_manifest_line() {
	local tool="$1"
	local platform="$2"
	local manifest
	manifest=$(_scanner_manifest)
	[[ -r "$manifest" ]] || return 1
	local t v p a s found=""
	while IFS='|' read -r t v p a s; do
		[[ -z "$t" || "$t" == \#* ]] && continue
		if [[ "$t" == "$tool" && "$p" == "$platform" ]]; then
			found="${v}|${a}|${s}"
			break
		fi
	done <"$manifest"
	[[ -n "$found" ]] || return 1
	printf '%s\n' "$found"
	return 0
}

_scanner_url() {
	local tool="$1"
	local version="$2"
	local asset="$3"
	local repo
	case "$tool" in
	gitleaks) repo="gitleaks/gitleaks" ;;
	trivy) repo="aquasecurity/trivy" ;;
	zizmor) repo="zizmorcore/zizmor" ;;
	osv-scanner) repo="google/osv-scanner" ;;
	*) return 1 ;;
	esac
	printf 'https://github.com/%s/releases/download/v%s/%s\n' "$repo" "$version" "$asset"
	return 0
}

_scanner_sha256() {
	local file="$1"
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$file" | cut -d' ' -f1
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$file" | cut -d' ' -f1
	else
		return 1
	fi
	return 0
}

_scanner_is_known() {
	local tool="$1"
	local t
	for t in $SCANNER_TOOLS; do
		[[ "$t" == "$tool" ]] && return 0
	done
	return 1
}

# Prints the absolute pinned binary path; never falls back to PATH.
_scanner_bin() {
	local tool="$1"
	local platform line version bin
	platform=$(_scanner_platform) || return 1
	line=$(_scanner_manifest_line "$tool" "$platform") || return 1
	version="${line%%|*}"
	bin="$(_scanner_root)/${tool}-${version}/${tool}"
	[[ -x "$bin" ]] || return 1
	printf '%s\n' "$bin"
	return 0
}

_scanner_version_ok() {
	local bin="$1"
	local version="$2"
	local out
	out=$("$bin" --version 2>&1) || out=$("$bin" version 2>&1) || return 1
	[[ "$out" == *"$version"* ]]
}

# Finds the tool binary entry inside a tar.gz listing.
_scanner_tar_member() {
	local archive="$1"
	local tool="$2"
	local entry
	while IFS= read -r entry; do
		entry="${entry#./}"
		if [[ "$entry" == "$tool" || "$entry" == */"$tool" ]]; then
			printf '%s\n' "$entry"
			return 0
		fi
	done < <(tar -tzf "$archive")
	return 1
}

_scanner_install_one() {
	local tool="$1"
	local platform line version asset digest root target tmp archive url actual member
	platform=$(_scanner_platform) || {
		echo "SCANNER=${tool} STATUS=failed REASON=unsupported-platform" >&2
		return 1
	}
	line=$(_scanner_manifest_line "$tool" "$platform") || {
		echo "SCANNER=${tool} STATUS=failed REASON=no-manifest-entry" >&2
		return 1
	}
	IFS='|' read -r version asset digest <<<"$line"
	root=$(_scanner_root)
	target="${root}/${tool}-${version}"

	if [[ -x "${target}/${tool}" ]] && _scanner_version_ok "${target}/${tool}" "$version"; then
		echo "SCANNER=${tool} STATUS=installed VERSION=${version} (already present)"
		return 0
	fi

	mkdir -p "$root"
	tmp=$(mktemp -d "${root}/.install-${tool}.XXXXXXXX") || return 1
	archive="${tmp}/${asset}"
	url=$(_scanner_url "$tool" "$version" "$asset") || {
		rm -rf "$tmp"
		return 1
	}

	if ! curl --fail --location --silent --show-error --retry 2 --connect-timeout 10 --max-time 300 \
		"$url" --output "$archive"; then
		echo "SCANNER=${tool} STATUS=failed REASON=download" >&2
		rm -rf "$tmp"
		return 1
	fi

	actual=$(_scanner_sha256 "$archive") || actual=""
	if [[ -z "$actual" || "$actual" != "$digest" ]]; then
		echo "SCANNER=${tool} STATUS=failed REASON=digest-mismatch" >&2
		rm -rf "$tmp"
		return 1
	fi

	mkdir -p "${tmp}/out"
	if [[ "$asset" == *.tar.gz ]]; then
		member=$(_scanner_tar_member "$archive" "$tool") || {
			echo "SCANNER=${tool} STATUS=failed REASON=binary-not-in-archive" >&2
			rm -rf "$tmp"
			return 1
		}
		if ! tar -xzf "$archive" -C "${tmp}/out" "$member"; then
			echo "SCANNER=${tool} STATUS=failed REASON=extract" >&2
			rm -rf "$tmp"
			return 1
		fi
		mv "${tmp}/out/${member#./}" "${tmp}/out/${tool}.bin"
	else
		cp "$archive" "${tmp}/out/${tool}.bin"
	fi
	mv "${tmp}/out/${tool}.bin" "${tmp}/out/${tool}"
	chmod 0755 "${tmp}/out/${tool}"

	if ! _scanner_version_ok "${tmp}/out/${tool}" "$version"; then
		echo "SCANNER=${tool} STATUS=failed REASON=version-mismatch" >&2
		rm -rf "$tmp"
		return 1
	fi

	if [[ -d "$target" ]]; then
		# A concurrent install won: keep it, discard ours.
		rm -rf "$tmp"
	else
		mv "${tmp}/out" "$target" || {
			rm -rf "$tmp"
			return 1
		}
		rm -rf "$tmp"
	fi
	echo "SCANNER=${tool} STATUS=installed VERSION=${version}"
	return 0
}

cmd_install() {
	local target="${1:-all}"
	local tools failed="" tool
	if [[ "$target" == "all" ]]; then
		tools="$SCANNER_TOOLS"
	elif _scanner_is_known "$target"; then
		tools="$target"
	else
		echo "Unknown scanner: ${target} (expected: ${SCANNER_TOOLS} | all)" >&2
		return 1
	fi
	for tool in $tools; do
		_scanner_install_one "$tool" || failed="${failed} ${tool}"
	done
	if [[ -n "$failed" ]]; then
		echo "Install failed for:${failed}" >&2
		return 1
	fi
	return 0
}

cmd_bin() {
	local target="${1:-}"
	if [[ -z "$target" ]] || ! _scanner_is_known "$target"; then
		echo "Unknown scanner: ${target:-<empty>} (expected: ${SCANNER_TOOLS})" >&2
		return 1
	fi
	_scanner_bin "$target"
	return $?
}

cmd_status() {
	local tool bin platform line version
	platform=$(_scanner_platform) || {
		echo "Unsupported platform: $(uname -s)/$(uname -m)" >&2
		return 1
	}
	for tool in $SCANNER_TOOLS; do
		line=$(_scanner_manifest_line "$tool" "$platform") || line=""
		version="${line%%|*}"
		if bin=$(_scanner_bin "$tool"); then
			echo "SCANNER=${tool} STATUS=installed VERSION=${version} BIN=${bin}"
		else
			echo "SCANNER=${tool} STATUS=unavailable VERSION=${version:-unknown}"
		fi
	done
	return 0
}

# Runs one scanner, writes JSON to the output file, sets SCANNER_RC.
_scanner_exec() {
	local tool="$1"
	local bin="$2"
	local path="$3"
	local out="$4"
	local root
	root=$(_scanner_root)
	SCANNER_RC=0
	case "$tool" in
	gitleaks)
		"$bin" dir "$path" --redact --report-format json --report-path "$out" >/dev/null || SCANNER_RC=$?
		;;
	trivy)
		"$bin" fs --scanners vuln,misconfig,secret --format json --output "$out" \
			--cache-dir "${root}/trivy-cache" "$path" >/dev/null || SCANNER_RC=$?
		;;
	zizmor)
		"$bin" --offline --format json "$path" >"$out" || SCANNER_RC=$?
		if [[ "$SCANNER_RC" -eq 3 ]]; then
			# Exit 3 = no auditable inputs (no workflows/actions): a clean, empty result.
			printf '[]\n' >"$out"
			SCANNER_RC=0
		fi
		;;
	osv-scanner)
		"$bin" scan source -r --format json "$path" >"$out" || SCANNER_RC=$?
		if [[ "$SCANNER_RC" -eq 128 ]]; then
			# Exit 128 = no package sources/lockfiles found: a clean, empty result.
			printf '{"results":[]}\n' >"$out"
			SCANNER_RC=0
		fi
		;;
	*) return 1 ;;
	esac
	return 0
}

# Whether an exit code means "ran, findings reported" for the tool.
_scanner_rc_is_findings() {
	local tool="$1"
	local rc="$2"
	case "$tool" in
	gitleaks | osv-scanner) [[ "$rc" -eq 1 ]] ;;
	zizmor) [[ "$rc" -ge 10 && "$rc" -le 14 ]] ;;
	*) return 1 ;;
	esac
}

_scanner_run_one() {
	local tool="$1"
	local path="$2"
	local outdir="$3"
	local out="${outdir}/${tool}.json"
	local bin
	if ! bin=$(_scanner_bin "$tool"); then
		echo "SCANNER=${tool} STATUS=unavailable OUTPUT="
		return 0
	fi
	SCANNER_RC=0
	_scanner_exec "$tool" "$bin" "$path" "$out" || SCANNER_RC=1
	if [[ "$SCANNER_RC" -eq 0 ]] || _scanner_rc_is_findings "$tool" "$SCANNER_RC"; then
		echo "SCANNER=${tool} STATUS=ran OUTPUT=${out}"
		return 0
	fi
	echo "SCANNER=${tool} STATUS=failed EXIT=${SCANNER_RC} OUTPUT=${out}"
	return 1
}

cmd_run() {
	local target="${1:-all}"
	local path="${2:-.}"
	local tools tool outdir failed=0
	if [[ "$target" == "all" ]]; then
		tools="$SCANNER_TOOLS"
	elif _scanner_is_known "$target"; then
		tools="$target"
	else
		echo "Unknown scanner: ${target} (expected: ${SCANNER_TOOLS} | all)" >&2
		return 1
	fi
	[[ -e "$path" ]] || {
		echo "Path not found: ${path}" >&2
		return 1
	}
	outdir="${PWD}/${SCANNER_OUTPUT_DIR}"
	mkdir -p "$outdir"
	for tool in $tools; do
		_scanner_run_one "$tool" "$path" "$outdir" || failed=1
	done
	return "$failed"
}

print_usage() {
	cat <<EOF
Usage: $(basename "$0") <command> [tool|all] [path]

Commands:
  install [tool|all]    Install pinned scanners (SHA-256 verified before extraction)
  status                Show pinned scanner install state
  bin <tool>            Print absolute path to installed pinned scanner binary
  run <tool|all> [path] Run scanners; JSON in ${SCANNER_OUTPUT_DIR}/<tool>.json
  help                  Show this help

Tools: ${SCANNER_TOOLS}
Pins: .agents/configs/security-scanners.conf
EOF
	return 0
}

main() {
	local command="${1:-help}"
	shift || true
	case "$command" in
	install) cmd_install "$@" ;;
	status) cmd_status "$@" ;;
	bin) cmd_bin "$@" ;;
	run) cmd_run "$@" ;;
	help | --help | -h) print_usage ;;
	*)
		echo "Unknown command: ${command}" >&2
		print_usage >&2
		return 1
		;;
	esac
}

main "$@"
