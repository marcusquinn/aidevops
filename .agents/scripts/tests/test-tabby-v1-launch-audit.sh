#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-tabby-v1-launch-audit.sh — Regression tests for GH#42528.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1
AUDIT_HELPER="${SCRIPTS_DIR}/tabby_v1_launch_audit.py"
SWITCH_HELPER="${SCRIPTS_DIR}/opencode-runtime-switch-helper.sh"

# shellcheck source=../tabby-python-lib.sh
source "${SCRIPTS_DIR}/tabby-python-lib.sh"

PYTHON_BIN=""
if ! PYTHON_BIN=$(tabby_python 2>/dev/null); then
	printf 'SKIP: PyYAML not available in system python3 or tabby venv\n'
	exit 0
fi

pass_count=0
fail_count=0

_pass() {
	local msg="$1"
	printf 'PASS: %s\n' "$msg"
	pass_count=$((pass_count + 1))
	return 0
}

_fail() {
	local msg="$1"
	printf 'FAIL: %s\n' "$msg" >&2
	fail_count=$((fail_count + 1))
	return 0
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

FIXTURE="${TMP_DIR}/config.yaml"
cat >"$FIXTURE" <<'EOF'
profiles:
  - name: ManagedV2
    id: 'local:custom:11111111-1111-1111-1111-111111111111'
    type: local
    group: group-1
    color: '#ff00aa'
    options:
      command: /bin/zsh
      args:
        - '-l'
        - '-c'
        - 'exec aidevops opencode --tabby-shell'
      cwd: /tmp/tabby-fixture/managed
      env: {}
  - name: HandEditedTitle
    id: 'local:custom:22222222-2222-2222-2222-222222222222'
    type: local
    group: group-1
    color: '#00ffaa'
    options:
      command: /bin/zsh
      args:
        - '-l'
        - '-c'
        - 'DISABLE_AUTO_TITLE=true; opencode; exec zsh'
      cwd: /tmp/tabby-fixture/edited
      env: {}
  - name: InlineAbsV1
    id: 'local:custom:33333333-3333-3333-3333-333333333333'
    type: local
    group: group-1
    color: '#aaff00'
    options:
      command: /bin/zsh
      args: ['-l', '-c', '/opt/homebrew/bin/opencode; exec zsh']
      cwd: /tmp/tabby-fixture/abs-v1
  - name: CustomWrapper
    id: 'local:custom:44444444-4444-4444-4444-444444444444'
    type: local
    group: group-1
    options:
      command: /bin/zsh
      args:
        - '-l'
        - '-c'
        - 'DISABLE_AUTO_TITLE=true; /usr/local/bin/custom-opencode-wrapper; exec zsh'
      cwd: /tmp/tabby-fixture/wrapper
  - name: OptedOutComment
    # aidevops:keep-v1
    id: 'local:custom:55555555-5555-5555-5555-555555555555'
    type: local
    group: group-1
    options:
      command: /bin/zsh
      args:
        - '-l'
        - '-c'
        - 'DISABLE_AUTO_TITLE=true; opencode; exec zsh'
      cwd: /tmp/tabby-fixture/pinned-v1
  - name: OptedOutEnv
    id: 'local:custom:66666666-6666-6666-6666-666666666666'
    type: local
    group: group-1
    options:
      command: /bin/zsh
      args:
        - '-l'
        - '-c'
        - 'opencode; exec zsh'
      cwd: /tmp/tabby-fixture/env-v1
      env:
        AIDEVOPS_OPENCODE_PROFILE: v1
  - name: PlainShell
    type: local
    options:
      command: /bin/zsh
      args: ['-l']
      cwd: /tmp/tabby-fixture/shell
groups:
  - id: group-1
    name: Projects
EOF

# 1. Dry-run classifies exactly the 2 migratable + 1 custom wrapper and leaves config unchanged.
before_cksum=$(cksum "$FIXTURE")
dry_out=$("$PYTHON_BIN" "$AUDIT_HELPER" --tabby-config "$FIXTURE" migrate --dry-run 2>&1)
after_dry_cksum=$(cksum "$FIXTURE")
if [[ "$before_cksum" == "$after_dry_cksum" && "$dry_out" == *"2 profile(s) would be migrated"* && "$dry_out" == *"HandEditedTitle"* && "$dry_out" == *"InlineAbsV1"* && "$dry_out" == *"CustomWrapper"* && "$dry_out" != *"ManagedV2"* && "$dry_out" != *"OptedOutComment"* ]]; then
	_pass "dry-run lists exact migratable and wrapper profiles without modifying config"
else
	_fail "dry-run mismatch: $dry_out"
fi

# 2. Verify tabby_managed_profile.py STILL does NOT claim HandEditedTitle (reconciliation safety invariant).
managed_check=$(PYTHONPATH="$SCRIPTS_DIR" "$PYTHON_BIN" -c '
import yaml
from tabby_managed_profile import is_aidevops_managed_profile
doc = yaml.safe_load(open("'"$FIXTURE"'"))
by_name = {p["name"]: p for p in doc["profiles"]}
assert is_aidevops_managed_profile(by_name["ManagedV2"], "group-1") is True
assert is_aidevops_managed_profile(by_name["HandEditedTitle"], "group-1") is False
assert is_aidevops_managed_profile(by_name["CustomWrapper"], "group-1") is False
print("ok")
')
if [[ "$managed_check" == "ok" ]]; then
	_pass "is_aidevops_managed_profile continues excluding custom profiles from reconciliation"
else
	_fail "managed-profile invariant check failed: $managed_check"
fi

# 3. Real migrate rewrites only migratable profiles, preserves DISABLE_AUTO_TITLE/colours/cwd/group,
#    creates a timestamped backup, keeps custom wrapper + opted-out untouched, and validates YAML.
mig_out=$(TABBY_CONFIG="$FIXTURE" bash "$SWITCH_HELPER" migrate-tabby --tabby-config "$FIXTURE" 2>&1)
backup_count=$(find "$TMP_DIR" -maxdepth 1 -name 'config.yaml.v1-tabby-backup-*' | wc -l | tr -d ' ')
yaml_check=$(PYTHONPATH="$SCRIPTS_DIR" "$PYTHON_BIN" -c '
import yaml
doc = yaml.safe_load(open("'"$FIXTURE"'"))
by_name = {p["name"]: p for p in doc["profiles"]}
assert by_name["HandEditedTitle"]["options"]["args"] == ["-l", "-c", "DISABLE_AUTO_TITLE=true; exec aidevops opencode --tabby-shell"], by_name["HandEditedTitle"]
assert by_name["HandEditedTitle"]["color"] == "#00ffaa"
assert by_name["HandEditedTitle"]["options"]["cwd"] == "/tmp/tabby-fixture/edited"
assert by_name["InlineAbsV1"]["options"]["args"] == ["-l", "-c", "exec aidevops opencode --tabby-shell"], by_name["InlineAbsV1"]
assert by_name["CustomWrapper"]["options"]["args"][2] == "DISABLE_AUTO_TITLE=true; /usr/local/bin/custom-opencode-wrapper; exec zsh"
assert by_name["OptedOutComment"]["options"]["args"][2] == "DISABLE_AUTO_TITLE=true; opencode; exec zsh"
assert by_name["OptedOutEnv"]["options"]["args"][2] == "opencode; exec zsh"
print("ok")
')
if [[ "$backup_count" -eq 1 && "$yaml_check" == "ok" && "$mig_out" == *"Migrated 2 Tabby profile(s)"* ]]; then
	_pass "migrate-tabby rewrites only migratable profiles, creates backup, and preserves YAML/fields"
else
	_fail "migrate-tabby mismatch: backups=$backup_count yaml=$yaml_check out=$mig_out"
fi

# 4. Second run is an idempotent no-op (no second backup, config byte-identical).
post_mig_cksum=$(cksum "$FIXTURE")
rerun_out=$(bash "$SWITCH_HELPER" migrate-tabby --tabby-config "$FIXTURE" 2>&1)
after_rerun_cksum=$(cksum "$FIXTURE")
backup_count_after=$(find "$TMP_DIR" -maxdepth 1 -name 'config.yaml.v1-tabby-backup-*' | wc -l | tr -d ' ')
if [[ "$post_mig_cksum" == "$after_rerun_cksum" && "$backup_count_after" -eq 1 && "$rerun_out" == *"0 migratable Tabby profiles found"* ]]; then
	_pass "second migrate-tabby run is an idempotent no-op"
else
	_fail "rerun mismatch: backups=$backup_count_after out=$rerun_out"
fi

# 5. opencode-runtime status reports the remaining custom wrapper when V2 is active.
FAKE_HOME="${TMP_DIR}/fake-home"
mkdir -p "$FAKE_HOME"
TABBY_VENV_DIR="${AIDEVOPS_TABBY_PYTHON_ENV:-${HOME}/.aidevops/.agent-workspace/python-env/tabby}"
status_out=$(HOME="$FAKE_HOME" AIDEVOPS_TABBY_PYTHON_ENV="$TABBY_VENV_DIR" TABBY_CONFIG="$FIXTURE" AIDEVOPS_OPENCODE_PROFILE=v2 bash "$SWITCH_HELPER" status 2>&1)
if [[ "$status_out" == *"Tabby V1 launch: 1 Tabby profile(s) still launch V1 (0 migratable, 1 custom wrapper)"* && "$status_out" == *"CustomWrapper"* ]]; then
	_pass "opencode-runtime status reports remaining Tabby V1 custom wrapper profile"
else
	_fail "status output mismatch: $status_out"
fi

# 6. Edge-case hardening: empty --tabby-config, inline keep-v1 comment, quoted
# semicolon, mismatched post-session shell, V2 token in assignment, quoted comma
# in inline args, and folded YAML >- retention.
if bash "$SWITCH_HELPER" migrate-tabby --tabby-config "" >/dev/null 2>&1 || bash "$SWITCH_HELPER" migrate-tabby --tabby-config= >/dev/null 2>&1; then
	_fail "empty --tabby-config value was not rejected"
else
	_pass "empty --tabby-config value rejected without falling back to default config"
fi

EDGE_FIXTURE="${TMP_DIR}/edge-config.yaml"
cat >"$EDGE_FIXTURE" <<'EOF'
profiles:
  - name: InlineKeepV1
    type: local
    options:
      command: /bin/zsh
      args:
        - -l
        - -c
        - 'opencode; exec zsh' # aidevops:keep-v1
  - name: QuotedSemicolon
    type: local
    options:
      command: /bin/zsh
      args:
        - -l
        - -c
        - 'export NOTE="a;b=c"; opencode; exec zsh'
  - name: MismatchedShell
    type: local
    options:
      command: /bin/zsh
      args:
        - -l
        - -c
        - 'opencode; exec bash'
  - name: AssignMentionsV2
    type: local
    options:
      command: /bin/zsh
      args:
        - -l
        - -c
        - 'export NOTE="opencode2"; opencode; exec zsh'
  - name: InlineCommaArg
    type: local
    options:
      command: /bin/zsh
      args: ['-l', '-c', 'opencode; exec zsh', 'tabby,project']
  - name: FoldedScalar
    type: local
    options:
      command: /bin/zsh
      args:
        - -l
        - -c
        - >-
          opencode; exec zsh
EOF

edge_check=$("$PYTHON_BIN" - "$SCRIPTS_DIR" "$EDGE_FIXTURE" <<'PY'
import sys, yaml
sys.path.insert(0, sys.argv[1])
from tabby_v1_launch_audit import migrate_tabby_config

text = open(sys.argv[2], encoding="utf-8").read()
updated, migrated, wrappers, opted_out = migrate_tabby_config(text)
assert {f.name for f in opted_out} == {"InlineKeepV1"}, opted_out
assert {f.name for f in migrated} == {"AssignMentionsV2", "InlineCommaArg"}, migrated
assert {f.name for f in wrappers} == {"QuotedSemicolon", "MismatchedShell", "FoldedScalar"}, wrappers
doc = yaml.safe_load(updated)
by_name = {p["name"]: p for p in doc["profiles"]}
assert by_name["InlineCommaArg"]["options"]["args"] == [
    "-l", "-c", "exec aidevops opencode --tabby-shell", "tabby,project"
], by_name["InlineCommaArg"]
assert by_name["InlineKeepV1"]["options"]["args"][2] == "opencode; exec zsh"
print("ok")
PY
)
if [[ "$edge_check" == "ok" ]]; then
	_pass "edge cases: inline keep-v1, quoted semicolon, mismatched shell, V2-in-assignment, inline comma, folded YAML"
else
	_fail "edge cases failed: $edge_check"
fi

printf '\nResults: %d passed, %d failed\n' "$pass_count" "$fail_count"
[[ "$fail_count" -eq 0 ]]
