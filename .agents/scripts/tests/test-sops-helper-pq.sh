#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Offline tests for SOPS/age post-quantum hybrid recipient handling (GH#41229 Phase 3c).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
SOPS_HELPER="$REPO_ROOT/.agents/scripts/sops-helper.sh"

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/test-sops-pq.XXXXXX")"
trap 'rm -rf "$tmp_root"' EXIT

if ! command -v age-keygen >/dev/null 2>&1; then
	printf 'SKIP: age-keygen not installed\n'
	exit 0
fi

# Test 1: key classification & real age-keygen (-pq and classical) public key extraction
pq_key_file="$tmp_root/pq-keys.txt"
legacy_key_file="$tmp_root/legacy-keys.txt"
age-keygen -o "$legacy_key_file" >/dev/null 2>&1
chmod 600 "$legacy_key_file"

legacy_pub=$(SOPS_AGE_KEY_FILE="$legacy_key_file" bash -c '
	# shellcheck source=/dev/null
	source "$1"
	get_age_public_key
' _ "$SOPS_HELPER")
if [[ "$legacy_pub" != age1* || "$legacy_pub" == age1pq1* ]]; then
	printf 'FAIL: expected classical age1... public key, got: %s\n' "$legacy_pub" >&2
	exit 1
fi
legacy_class=$(bash -c '
	# shellcheck source=/dev/null
	source "$1"
	classify_age_public_key "$2"
' _ "$SOPS_HELPER" "$legacy_pub")
if [[ "$legacy_class" != "legacy-x25519" ]]; then
	printf 'FAIL: expected legacy-x25519 classification, got: %s\n' "$legacy_class" >&2
	exit 1
fi

# Test 2: if age-keygen supports -pq, verify PQ key generation, extraction, and init modes with mock sops
age_help=$(age-keygen --help 2>&1 || true)
if grep -qw -- '-pq' <<<"$age_help"; then
	age-keygen -pq -o "$pq_key_file" >/dev/null 2>&1
	chmod 600 "$pq_key_file"
	pq_pub=$(SOPS_AGE_KEY_FILE="$pq_key_file" bash -c '
		# shellcheck source=/dev/null
		source "$1"
		get_age_public_key
	' _ "$SOPS_HELPER")
	if [[ "$pq_pub" != age1pq1* ]]; then
		printf 'FAIL: expected age1pq1... public key, got: %s\n' "$pq_pub" >&2
		exit 1
	fi
	pq_class=$(bash -c '
		# shellcheck source=/dev/null
		source "$1"
		classify_age_public_key "$2"
	' _ "$SOPS_HELPER" "$pq_pub")
	if [[ "$pq_class" != "hybrid-pq" ]]; then
		printf 'FAIL: expected hybrid-pq classification, got: %s\n' "$pq_class" >&2
		exit 1
	fi

	# Mock sops that rejects age1pq1... (old SOPS reader) -> init --pq must fail closed
	mock_old_bin="$tmp_root/mock-old-bin"
	mkdir -p "$mock_old_bin"
	cat >"$mock_old_bin/sops" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
	echo "sops 3.9.4"
	exit 0
fi
echo "unknown recipient type: age1pq1" >&2
exit 1
EOF
	chmod 755 "$mock_old_bin/sops"

	fail_dir="$tmp_root/fail-pq"
	mkdir -p "$fail_dir"
	if (cd "$fail_dir" && PATH="$mock_old_bin:$PATH" SOPS_AGE_KEY_FILE="$fail_dir/keys.txt" SOPS_CONFIG="$fail_dir/.sops.yaml" \
		bash "$SOPS_HELPER" init --pq) >/dev/null 2>"$fail_dir/err.txt"; then
		printf 'FAIL: init --pq succeeded despite non-PQ sops binary\n' >&2
		exit 1
	fi
	if [[ -f "$fail_dir/keys.txt" || -f "$fail_dir/.sops.yaml" ]]; then
		printf 'FAIL: failed init --pq created key or config file\n' >&2
		exit 1
	fi

	# Auto mode with non-PQ sops falls back cleanly to classical X25519
	auto_legacy_dir="$tmp_root/auto-legacy"
	mkdir -p "$auto_legacy_dir"
	(cd "$auto_legacy_dir" && PATH="$mock_old_bin:$PATH" SOPS_AGE_KEY_FILE="$auto_legacy_dir/keys.txt" SOPS_CONFIG="$auto_legacy_dir/.sops.yaml" \
		bash "$SOPS_HELPER" init) >/dev/null
	if grep -q "age1pq1" "$auto_legacy_dir/.sops.yaml" || ! grep -q "age1" "$auto_legacy_dir/.sops.yaml"; then
		printf 'FAIL: auto init with old sops did not generate classical age1 config\n' >&2
		exit 1
	fi

	# Mock PQ-capable sops (uses real age encrypt/decrypt) -> init --pq and status succeed
	mock_pq_bin="$tmp_root/mock-pq-bin"
	mkdir -p "$mock_pq_bin"
	cat >"$mock_pq_bin/sops" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
--version)
	echo "sops 3.13.3 (mock-pq)"
	;;
encrypt)
	recipient=""
	infile=""
	shift
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--age) recipient="$2"; shift 2 ;;
		--input-type|--output-type) shift 2 ;;
		*) infile="$1"; shift ;;
		esac
	done
	age --encrypt --armor -r "$recipient" "$infile"
	;;
decrypt)
	infile=""
	shift
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--input-type|--output-type) shift 2 ;;
		*) infile="$1"; shift ;;
		esac
	done
	age --decrypt -i "${SOPS_AGE_KEY_FILE}" "$infile"
	;;
esac
EOF
	chmod 755 "$mock_pq_bin/sops"

	pq_init_dir="$tmp_root/pq-init"
	mkdir -p "$pq_init_dir"
	(cd "$pq_init_dir" && PATH="$mock_pq_bin:$PATH" SOPS_AGE_KEY_FILE="$pq_init_dir/keys.txt" SOPS_CONFIG="$pq_init_dir/.sops.yaml" \
		bash "$SOPS_HELPER" init --pq) >/dev/null 2>&1
	if ! grep -q "age1pq1" "$pq_init_dir/.sops.yaml"; then
		printf 'FAIL: init --pq did not write age1pq1 recipient into .sops.yaml\n' >&2
		exit 1
	fi
	status_out=$(cd "$pq_init_dir" && PATH="$mock_pq_bin:$PATH" SOPS_AGE_KEY_FILE="$pq_init_dir/keys.txt" SOPS_CONFIG="$pq_init_dir/.sops.yaml" \
		bash "$SOPS_HELPER" status 2>&1)
	if ! grep -q "hybrid-pq" <<<"$status_out"; then
		printf 'FAIL: status did not report hybrid-pq recipient\n' >&2
		exit 1
	fi

	# Explicit --legacy-x25519 opts out even when sops supports PQ
	optout_dir="$tmp_root/optout-legacy"
	mkdir -p "$optout_dir"
	(cd "$optout_dir" && PATH="$mock_pq_bin:$PATH" SOPS_AGE_KEY_FILE="$optout_dir/keys.txt" SOPS_CONFIG="$optout_dir/.sops.yaml" \
		bash "$SOPS_HELPER" init --legacy-x25519) >/dev/null 2>&1
	if grep -q "age1pq1" "$optout_dir/.sops.yaml" || ! grep -q "age1" "$optout_dir/.sops.yaml"; then
		printf 'FAIL: init --legacy-x25519 did not produce classical age1 recipient\n' >&2
		exit 1
	fi
fi

printf 'sops-helper PQ tests passed\n'
