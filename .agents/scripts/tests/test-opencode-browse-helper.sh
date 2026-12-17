#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#38585: opencode-browse-helper.sh must not treat another command named
# `browse` as the OpenCode browse CLI. Debian/Ubuntu xdg-utils installs
# /usr/bin/browse -> xdg-open; with the CLI absent, every helper command used
# to run xdg-open and `installed` exited 0, so setup/update never installed it.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${TEST_DIR}/../opencode-browse-helper.sh"
TEST_ROOT="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS_COUNT=0

fail() {
	local message="$1"
	printf 'FAIL: %s\n' "$message" >&2
	exit 1
	return 1
}

pass() {
	local message="$1"
	PASS_COUNT=$((PASS_COUNT + 1))
	printf 'PASS: %s\n' "$message"
	return 0
}

# xdg-open stub mirroring xdg-utils argument handling; records any open attempt.
ALIAS_BIN="${TEST_ROOT}/alias-bin"
ALIAS_MARKER="${TEST_ROOT}/xdg-open-invoked"
mkdir -p "$ALIAS_BIN"
cat >"${ALIAS_BIN}/xdg-open" <<STUB
#!/bin/sh
case "\$1" in
--version) echo "xdg-open 1.1.3"; exit 0 ;;
esac
echo "\$*" >>"${ALIAS_MARKER}"
exit 4
STUB
chmod +x "${ALIAS_BIN}/xdg-open"
ln -s xdg-open "${ALIAS_BIN}/browse"

# Fake OpenCode browse CLI: bare semver for --version, like the real CLI.
CLI_BIN="${TEST_ROOT}/cli-bin"
mkdir -p "$CLI_BIN"
cat >"${CLI_BIN}/browse" <<'STUB'
#!/bin/sh
case "$1" in
--version) echo "0.0.17"; exit 0 ;;
esac
echo "fake browse $*"
exit 0
STUB
chmod +x "${CLI_BIN}/browse"

EMPTY_HOME="${TEST_ROOT}/home-empty"
mkdir -p "$EMPTY_HOME"

run_helper() {
	local home_dir="$1"
	local path_prefix="$2"
	shift 2
	if env -u XDG_BIN_HOME -u XDG_CONFIG_HOME -u AIDEVOPS_OPENCODE_V2_ROOT -u AIDEVOPS_OPENCODE_V2_CONFIG_HOME \
		HOME="$home_dir" PATH="${path_prefix}:${PATH}" \
		bash "$HELPER" "$@"; then
		return 0
	fi
	return 1
}

# 1. xdg-open alias on PATH, CLI not installed.
if run_helper "$EMPTY_HOME" "$ALIAS_BIN" installed >/dev/null 2>&1; then
	fail "installed exited 0 with only the xdg-utils browse alias on PATH"
fi
pass "installed exits non-zero when PATH browse is the xdg-open alias"

status_output="$(run_helper "$EMPTY_HOME" "$ALIAS_BIN" status 2>&1)" &&
	fail "status exited 0 with only the xdg-utils browse alias on PATH"
[[ "$status_output" == *"browse CLI: not installed"* ]] ||
	fail "status did not report the CLI as not installed: ${status_output}"
pass "status reports the CLI as not installed"

pair_output="$(run_helper "$EMPTY_HOME" "$ALIAS_BIN" pair --list 2>&1)" &&
	fail "pair --list exited 0 with only the xdg-utils browse alias on PATH"
[[ "$pair_output" == *"browse CLI is not installed"* ]] ||
	fail "pair --list did not print the not-installed guidance: ${pair_output}"
pass "pair --list prints the not-installed guidance"

[[ ! -e "$ALIAS_MARKER" ]] ||
	fail "xdg-open alias was invoked with: $(cat "$ALIAS_MARKER")"
pass "xdg-open alias is never invoked with helper arguments"

# 2. Real CLI reachable only via PATH (e.g. an npm install) is still accepted.
run_helper "$EMPTY_HOME" "$CLI_BIN" installed >/dev/null 2>&1 ||
	fail "installed rejected a PATH browse that reports a bare semver"
pass "installed accepts the browse CLI found on PATH"

# 3. Installer location wins over a PATH alias and is not probed.
INSTALLED_HOME="${TEST_ROOT}/home-installed"
mkdir -p "${INSTALLED_HOME}/.local/bin"
printf '#!/bin/sh\nexit 0\n' >"${INSTALLED_HOME}/.local/bin/browse"
chmod +x "${INSTALLED_HOME}/.local/bin/browse"
run_helper "$INSTALLED_HOME" "$ALIAS_BIN" installed >/dev/null 2>&1 ||
	fail "installed rejected the installer-location browse"
pass "installer-location browse is preferred over the PATH alias"

# 4. GH#43209: detect and reconcile direct `browse install` MCP overrides in V1
# and isolated V2 configs while preserving sibling MCP entries and creating 0600 backups.
COLLISION_HOME="${TEST_ROOT}/home-collision"
V1_CFG="${COLLISION_HOME}/.config/opencode/opencode.json"
V2_CFG="${COLLISION_HOME}/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json"
mkdir -p "${V1_CFG%/*}" "${V2_CFG%/*}"
cat >"$V1_CFG" <<'JSON'
{
  "mcp": {
    "browse": {
      "type": "local",
      "command": ["~/.local/bin/browse", "mcp"],
      "pool": true
    },
    "other-mcp": {
      "type": "local",
      "command": ["echo", "keep-v1"]
    }
  }
}
JSON
cat >"$V2_CFG" <<'JSON'
{
  "mcp": {
    "servers": {
      "browse": {
        "type": "local",
        "command": ["/usr/local/bin/browse", "mcp"]
      },
      "other-v2": {
        "type": "local",
        "command": ["echo", "keep-v2"]
      }
    }
  }
}
JSON

doctor_out="$(run_helper "$COLLISION_HOME" "$CLI_BIN" doctor 2>&1)" &&
	fail "doctor exited 0 despite direct browse MCP overrides in V1 and V2"
[[ "$doctor_out" == *"mcp.browse"* && "$doctor_out" == *"mcp.servers.browse"* && "$doctor_out" == *"doctor --fix"* ]] ||
	fail "doctor did not report both V1 and V2 overrides and fix command: ${doctor_out}"
pass "doctor reports direct browse MCP overrides in V1 and isolated V2 configs (GH#43209)"

fix_out="$(run_helper "$COLLISION_HOME" "$CLI_BIN" doctor --fix 2>&1)" ||
	fail "doctor --fix failed: ${fix_out}"
[[ "$fix_out" == *"Removed conflicting mcp.browse"* && "$fix_out" == *"Removed conflicting mcp.servers.browse"* ]] ||
	fail "doctor --fix did not report both removals: ${fix_out}"

python3 - "$V1_CFG" "$V2_CFG" <<'PY' || fail "reconciled configs did not preserve siblings or remove browse"
import json, glob, os, stat, sys
v1_path, v2_path = sys.argv[1:3]
v1 = json.load(open(v1_path))
v2 = json.load(open(v2_path))
assert "browse" not in v1["mcp"], v1
assert "other-mcp" in v1["mcp"], v1
assert "browse" not in v2["mcp"]["servers"], v2
assert "other-v2" in v2["mcp"]["servers"], v2
for p in (v1_path, v2_path):
    baks = glob.glob(p + ".bak.*")
    assert len(baks) == 1, (p, baks)
    assert stat.S_IMODE(os.stat(baks[0]).st_mode) == 0o600, oct(os.stat(baks[0]).st_mode)
PY
pass "doctor --fix removes overrides, preserves sibling MCPs, and creates 0600 backups (GH#43209)"

clean_out="$(run_helper "$COLLISION_HOME" "$CLI_BIN" doctor 2>&1)" ||
	fail "doctor failed after --fix: ${clean_out}"
[[ "$clean_out" == *"No conflicting browse MCP overrides found"* ]] ||
	fail "doctor did not report clean config state after --fix: ${clean_out}"
pass "doctor passes cleanly after --fix (GH#43209)"

# 5. GH#43209: reconcile --auto-safe warns without deleting custom non-browse entries.
CUSTOM_HOME="${TEST_ROOT}/home-custom"
CUSTOM_V1="${CUSTOM_HOME}/.config/opencode/opencode.json"
mkdir -p "${CUSTOM_V1%/*}"
cat >"$CUSTOM_V1" <<'JSON'
{
  "mcp": {
    "browse": {
      "type": "local",
      "command": ["/opt/custom-browse-proxy", "serve"]
    }
  }
}
JSON
auto_out="$(run_helper "$CUSTOM_HOME" "$CLI_BIN" reconcile --auto-safe 2>&1)" &&
	fail "reconcile --auto-safe should exit non-zero on custom non-browse override"
[[ "$auto_out" == *"custom mcp.browse"* ]] ||
	fail "reconcile --auto-safe did not warn on custom entry: ${auto_out}"
python3 - "$CUSTOM_V1" <<'PY' || fail "reconcile --auto-safe deleted custom browse entry"
import json, sys
d = json.load(open(sys.argv[1]))
assert "browse" in d["mcp"], d
PY
pass "reconcile --auto-safe warns without deleting custom non-browse entries (GH#43209)"

printf 'All %d opencode-browse-helper checks passed\n' "$PASS_COUNT"
exit 0
