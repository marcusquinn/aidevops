#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# =============================================================================
# fixture-dependency-derive.sh — Derive transitive fixture copy sets (GH#41328)
#
# Walks literal shell `source`/`.`/`_source_shared_module_with_retry` statements
# (plus non-/dev/null `# shellcheck source=` hints) and ES relative `import`
# statements from one or more entry files under --root, producing a
# deterministic, deduplicated transitive file set.
#
# Fails loudly (exit 1) naming the missing dependency and referencing file:line
# whenever a literal dependency cannot be resolved under --root (or when
# --strict-dynamic encounters an unannotated dynamic `source`).
#
# Usage:
#   fixture-dependency-derive.sh list  --root DIR [--extra REL]... [--strict-dynamic] ENTRY...
#   fixture-dependency-derive.sh copy  --root DIR --dest DIR [--extra REL]... [--strict-dynamic] ENTRY...
#   fixture-dependency-derive.sh check --root DIR [--extra REL]... [--strict-dynamic] ENTRY...
#
# Options:
#   --root DIR        Base directory containing entry files and sibling modules
#   --dest DIR        Destination directory for `copy` (preserves relative paths)
#   --extra REL       Additional explicit file relative to --root (repeatable)
#   --strict-dynamic  Fail if any script contains an unannotated dynamic `source`
#   --help            Show this help
# =============================================================================

set -euo pipefail

_FDD_SELF_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_FDD_SELF_DIR" == "${BASH_SOURCE[0]}" ]] && _FDD_SELF_DIR="."
_FDD_ENGINE="${_FDD_SELF_DIR}/fixture-dependency-derive.py"

usage() {
	sed -n '5,27p' "$0" | sed -E 's/^# ?//'
	return 0
}

main() {
	if [[ $# -eq 0 ]]; then
		usage >&2
		exit 2
	fi
	local first_arg="$1"
	if [[ "$first_arg" == "--help" || "$first_arg" == "-h" ]]; then
		usage
		exit 0
	fi
	if ! command -v python3 >/dev/null 2>&1; then
		printf '[fixture-dependency-derive] ERROR: python3 is required to derive fixture dependencies\n' >&2
		exit 2
	fi
	if [[ ! -r "$_FDD_ENGINE" ]]; then
		printf '[fixture-dependency-derive] ERROR: missing engine script: %s\n' "$_FDD_ENGINE" >&2
		exit 2
	fi
	python3 "$_FDD_ENGINE" "$@" || exit $?
	return 0
}

main "$@"
