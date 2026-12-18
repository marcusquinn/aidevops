#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Smoke test: verify the two agent-discovery Python scripts import and run to
# completion against a fixture agents directory. Guards against regressions
# like GH#19396 (t2130 refactor shipped a signature mismatch that crashed
# both scripts, leaving user installs with zero deployed agents).
#
# The test is deliberately minimal: we don't assert on the JSON config
# contents (the full deploy path does that). We only assert that both scripts
# exit 0 after touching every line of their discovery + MCP-config paths with
# a non-empty agents directory.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit
SCRIPTS_DIR="$REPO_ROOT/.agents/scripts"

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TEST_DIR=""

print_result() {
	local test_name="$1"
	local status="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$status" -eq 0 ]]; then
		echo "PASS $test_name"
		TESTS_PASSED=$((TESTS_PASSED + 1))
	else
		echo "FAIL $test_name"
		if [[ -n "$message" ]]; then
			echo "  $message"
		fi
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

setup() {
	TEST_DIR=$(mktemp -d)
	trap teardown EXIT

	# Fixture: a minimal agents directory with one primary agent that
	# exercises the subagent validation path (declares a task permission
	# against a known-good subagent and a known-missing one).
	mkdir -p "$TEST_DIR/agents/build-plus"

	cat >"$TEST_DIR/agents/build-plus.md" <<'EOF'
---
mode: primary
subagents:
  - research
  - nonexistent-subagent
---
# Build+
Primary agent for testing.
EOF

	cat >"$TEST_DIR/agents/research.md" <<'EOF'
---
mode: subagent
---
# Research
Fixture subagent.
EOF

	# Opencode config target so the script has somewhere to write.
	# Use printf to emit literal $schema JSON key without shell expansion.
	mkdir -p "$TEST_DIR/opencode-config"
	printf '{"%sschema":"https://opencode.ai/config.json"}\n' '$' \
		>"$TEST_DIR/opencode-config/opencode.json"

	# Claude settings target.
	mkdir -p "$TEST_DIR/claude-home/.claude"
	echo '{}' >"$TEST_DIR/claude-home/.claude/settings.json"

	# GH#38922: without an override, agent-discovery probes the global
	# `opencode`. Keep that probe hermetic instead of reading the host binary.
	mkdir -p "$TEST_DIR/bin"
	cat >"$TEST_DIR/bin/opencode" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${TEST_OPENCODE_VERSION:-1.19.6}"
EOF
	chmod +x "$TEST_DIR/bin/opencode"
	export PATH="$TEST_DIR/bin:$PATH"
	unset AIDEVOPS_OPENCODE_PROFILE OPENCODE_CONFIG

	return 0
}

teardown() {
	if [[ -n "${TEST_DIR:-}" && -d "$TEST_DIR" ]]; then
		rm -rf "$TEST_DIR"
	fi
	return 0
}

# Runs a discovery script with HOME pointed at the fixture tree so that
# `os.path.expanduser("~/.aidevops/agents")` and similar calls resolve into
# our sandbox rather than the real user's deployment.
run_discovery_script() {
	local script_path="$1"
	shift
	local fake_home="$TEST_DIR/fake-home"
	mkdir -p "$fake_home/.aidevops" "$fake_home/.config/opencode" "$fake_home/.claude"

	# Link fixture agents into the fake HOME layout.
	ln -sfn "$TEST_DIR/agents" "$fake_home/.aidevops/agents"
	cp "$TEST_DIR/opencode-config/opencode.json" \
		"$fake_home/.config/opencode/opencode.json"
	cp "$TEST_DIR/claude-home/.claude/settings.json" \
		"$fake_home/.claude/settings.json"

	HOME="$fake_home" python3 "$script_path" "$@"
}

test_agent_discovery_runs() {
	local output
	if output=$(run_discovery_script "$SCRIPTS_DIR/agent-discovery.py" \
		dummy opencode-json 2>&1); then
		print_result "agent-discovery.py completes without TypeError" 0
	else
		print_result "agent-discovery.py completes without TypeError" 1 "$output"
	fi
	return 0
}

test_opencode_config_persists_managed_directory_permissions() {
	local fake_home="$TEST_DIR/fake-home"
	local config_path="$fake_home/.config/opencode/opencode.json"
	local output
	if ! output=$(run_discovery_script "$SCRIPTS_DIR/agent-discovery.py" \
		dummy opencode-json 2>&1); then
		print_result "OpenCode config persists managed external directories" 1 "$output"
		return 0
	fi

	if HOME="$fake_home" python3 - "$config_path" <<'PY'; then
import json
import os
import sys
import tempfile

with open(sys.argv[1], encoding="utf-8") as handle:
    config = json.load(handle)

rules = config["permission"]["external_directory"]
expected = (
    "~/.aidevops",
    "~/.aidevops/**",
    "~/.config/aidevops",
    "~/.config/aidevops/**",
    "~/.config/opencode/command",
    "~/.config/opencode/command/**",
    "~/Git/_worktrees",
    "~/Git/_worktrees/**",
)
assert all(rules.get(path) == "allow" for path in expected)
configured_temp = tempfile.gettempdir().rstrip("/")
temp_dirs = {configured_temp, os.path.realpath(configured_temp)}
if sys.platform == "darwin":
    # _CS_DARWIN_USER_TEMP_DIR from Darwin's unistd.h; Python does not expose
    # this symbolic name in os.confstr_names.
    darwin_temp = os.confstr(65537).rstrip("/")
    temp_dirs.update((darwin_temp, os.path.realpath(darwin_temp)))
assert all(rules.get(path) == "allow" for path in temp_dirs)
assert all(rules.get(f"{path.rstrip('/')}/**") == "allow" for path in temp_dirs)
assert "~/.config/opencode" not in rules
PY
		print_result "OpenCode config persists managed external directories" 0
	else
		print_result "OpenCode config persists managed external directories" 1 \
			"managed rules missing or sensitive OpenCode config was over-allowed"
	fi
	return 0
}

test_opencode_v2_config_and_v1_rollback() {
	local fake_home="$TEST_DIR/fake-home"
	local config_path="$fake_home/.config/opencode/opencode.json"
	local profile_file="$REPO_ROOT/.agents/configs/opencode-runtime-profiles.json"
	local output

	run_discovery_script "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json >/dev/null 2>&1 || true
	cat >"$config_path" <<'JSON'
{
  "autoupdate": false,
  "agent": {"custom": {"prompt": "custom prompt", "temperature": 0.2, "permission": {"bash": "ask"}}},
  "plugin": ["file:///example/plugin.mjs", "file:///old/plugins/opencode-aidevops/index.mjs"],
  "permission": {"read": "allow"},
  "provider": {"custom": {"npm": "custom-provider", "options": {"region": "test"}, "models": {"model": {"options": {"mode": "fast"}}}}},
  "mcp": {"custom": {"type": "local", "command": ["custom-mcp"], "enabled": false, "env": {"MODE": "test"}}}
}
JSON
	if ! output=$(HOME="$fake_home" TEST_OPENCODE_VERSION='opencode v2.0.3' \
		AIDEVOPS_OPENCODE_PROFILE=v2 \
		AIDEVOPS_OPENCODE_PROFILE_FILE="$profile_file" \
		python3 "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json 2>&1); then
		print_result "OpenCode V2 config migration and V1 rollback" 1 "$output"
		return 0
	fi
	if ! python3 - "$config_path" <<'PY'; then
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    config = json.load(handle)

for legacy_key in ("agent", "plugin", "permission", "provider", "autoupdate", "tools"):
    assert legacy_key not in config, legacy_key
assert config["update"] == "disable"
assert config["plugins"][-1].endswith("/v2-plugin")
assert config["agents"]["custom"]["system"] == "custom prompt"
assert config["agents"]["custom"]["request"]["body"]["temperature"] == 0.2
assert {"action": "bash", "resource": "*", "effect": "ask"} in config["agents"]["custom"]["permissions"]
assert config["providers"]["custom"]["package"] == "custom-provider"
assert config["providers"]["custom"]["settings"]["region"] == "test"
assert config["providers"]["custom"]["models"]["model"]["settings"]["mode"] == "fast"
assert "anthropic" not in config["providers"]
assert config["mcp"]["servers"]["custom"]["disabled"] is True
assert config["mcp"]["servers"]["custom"]["environment"] == {"MODE": "test"}
assert any(rule["action"] == "external_directory" for rule in config["permissions"])
PY
		print_result "OpenCode V2 config migration and V1 rollback" 1 "V2 config assertions failed"
		return 0
	fi

	if ! output=$(HOME="$fake_home" TEST_OPENCODE_VERSION='opencode v2.0.3' \
		AIDEVOPS_OPENCODE_PROFILE=v1 \
		AIDEVOPS_OPENCODE_PROFILE_FILE="$profile_file" \
		python3 "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json 2>&1); then
		print_result "OpenCode V2 config migration and V1 rollback" 1 "$output"
		return 0
	fi
	if python3 - "$config_path" <<'PY'; then
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    config = json.load(handle)

for v2_key in ("agents", "plugins", "permissions", "providers", "update"):
    assert v2_key not in config, v2_key
assert config["autoupdate"] is False
assert config["plugin"][-1].endswith("/index.mjs")
assert config["agent"]["custom"]["prompt"] == "custom prompt"
assert config["agent"]["custom"]["temperature"] == 0.2
assert config["agent"]["custom"]["permission"]["bash"] == "ask"
assert config["provider"]["custom"]["npm"] == "custom-provider"
assert config["provider"]["custom"]["options"]["region"] == "test"
assert config["provider"]["custom"]["models"]["model"]["options"]["mode"] == "fast"
assert config["mcp"]["custom"]["enabled"] is False
assert config["mcp"]["custom"]["env"] == {"MODE": "test"}
PY
		print_result "OpenCode V2 config migration and V1 rollback" 0
	else
		print_result "OpenCode V2 config migration and V1 rollback" 1 "V1 rollback assertions failed"
	fi
	return 0
}

test_opencode_installed_v2_without_override() {
	local fake_home="$TEST_DIR/fake-home"
	local config_path="$fake_home/.config/opencode/opencode.json"
	local label="installed OpenCode 2 selects V2 config without override"
	local output

	run_discovery_script "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json >/dev/null 2>&1 || true
	printf '%s\n' '{"autoupdate": false, "plugin": ["file:///example/plugin.mjs"]}' >"$config_path"
	if ! output=$(HOME="$fake_home" TEST_OPENCODE_VERSION='opencode v2.0.3' \
		python3 "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json 2>&1); then
		print_result "$label" 1 "$output"
		return 0
	fi
	if python3 - "$config_path" <<'PY'; then
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    config = json.load(handle)

for legacy_key in ("autoupdate", "agent", "plugin"):
    assert legacy_key not in config, legacy_key
assert config["update"] == "disable"
assert isinstance(config["agents"], dict)
assert config["plugins"][-1].endswith("/v2-plugin")
PY
		print_result "$label" 0
	else
		print_result "$label" 1 "V2 config assertions failed"
	fi
	return 0
}

test_opencode_v1_protected_from_v2_and_backed_up() {
	local fake_home="$TEST_DIR/fake-home-gh42542"
	local config_path="$fake_home/.config/opencode/opencode.json"
	local backup_base="$fake_home/.aidevops/opencode-backups"
	local profile_file="$REPO_ROOT/.agents/configs/opencode-runtime-profiles.json"
	local output snapshot_count first_snapshot

	mkdir -p "$fake_home/.aidevops" "$fake_home/.config/opencode"
	ln -sfn "$TEST_DIR/agents" "$fake_home/.aidevops/agents"
	printf '{"autoupdate": false, "agent": {"custom": {"prompt": "keep-v1"}}}\n' >"$config_path"

	# 1. Global V1 opencode + AIDEVOPS_OPENCODE_PROFILE=v2 must stay V1 and snapshot before rewrite.
	if ! output=$(HOME="$fake_home" TEST_OPENCODE_VERSION='1.19.6' \
		AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_PROFILE_FILE="$profile_file" \
		python3 "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json 2>&1); then
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "$output"
		return 0
	fi
	if ! python3 - "$config_path" <<'PY'; then
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    config = json.load(handle)

for v2_key in ("agents", "plugins", "permissions", "providers", "update"):
    assert v2_key not in config, v2_key
assert config["autoupdate"] is False
assert "agent" in config
assert config["agent"]["custom"]["prompt"] == "keep-v1"
PY
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "V1 config was rewritten to V2"
		return 0
	fi

	snapshot_count=$(find "$backup_base" -mindepth 1 -maxdepth 1 -type d -name '20*_*' 2>/dev/null | wc -l | tr -d ' ')
	if [[ "$snapshot_count" -ne 1 ]]; then
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "Expected 1 backup snapshot, got $snapshot_count"
		return 0
	fi
	local candidate_dir=""
	first_snapshot=""
	for candidate_dir in "$backup_base"/20*_*; do
		if [[ -d "$candidate_dir" ]]; then
			first_snapshot="$candidate_dir"
			break
		fi
	done
	if [[ -z "$first_snapshot" ]] || ! grep -Fq '"keep-v1"' "$first_snapshot/opencode.json"; then
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "Backup snapshot missing prior content"
		return 0
	fi

	# 2. Once steady-state, an unchanged rerun must not create a duplicate snapshot.
	if ! output=$(HOME="$fake_home" TEST_OPENCODE_VERSION='1.19.6' \
		AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_PROFILE_FILE="$profile_file" \
		python3 "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json 2>&1); then
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "$output"
		return 0
	fi
	local steady_snapshot_count
	steady_snapshot_count=$(find "$backup_base" -mindepth 1 -maxdepth 1 -type d -name '20*_*' 2>/dev/null | wc -l | tr -d ' ')
	if ! output=$(HOME="$fake_home" TEST_OPENCODE_VERSION='1.19.6' \
		AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_PROFILE_FILE="$profile_file" \
		python3 "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json 2>&1); then
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "$output"
		return 0
	fi
	snapshot_count=$(find "$backup_base" -mindepth 1 -maxdepth 1 -type d -name '20*_*' 2>/dev/null | wc -l | tr -d ' ')
	if [[ "$snapshot_count" -ne "$steady_snapshot_count" ]]; then
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "Steady-state unchanged rerun created extra snapshot ($steady_snapshot_count -> $snapshot_count)"
		return 0
	fi

	# 3. Missing opencode on PATH (default=v2) must still keep V1 shape.
	local python_bin
	python_bin=$(command -v python3)
	if ! output=$(HOME="$fake_home" PATH="/usr/bin:/bin" \
		AIDEVOPS_OPENCODE_PROFILE_FILE="$profile_file" \
		"$python_bin" "$SCRIPTS_DIR/agent-discovery.py" dummy opencode-json 2>&1); then
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "$output"
		return 0
	fi
	if python3 - "$config_path" <<'PY'; then
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    config = json.load(handle)

for v2_key in ("agents", "plugins", "permissions", "providers", "update"):
    assert v2_key not in config, v2_key
assert config["autoupdate"] is False
PY
		print_result "GH#42542: V1 shared config protected and snapshotted" 0
	else
		print_result "GH#42542: V1 shared config protected and snapshotted" 1 "Missing-PATH run wrote V2 keys"
	fi
	return 0
}

test_opencode_agent_discovery_runs() {
	local output
	if output=$(run_discovery_script \
		"$SCRIPTS_DIR/opencode-agent-discovery.py" 2>&1); then
		print_result "opencode-agent-discovery.py completes without TypeError" 0
	else
		print_result "opencode-agent-discovery.py completes without TypeError" 1 "$output"
	fi
	return 0
}

test_opencode_agent_discovery_cli_is_non_mutating() {
	local fake_home="$TEST_DIR/fake-home"
	local config_path="$fake_home/.config/opencode/opencode.json"
	local before_hash after_help_hash after_unknown_hash output

	# Recreate the fixture because the supported no-argument test mutates it.
	rm -rf "$fake_home"
	mkdir -p "$fake_home/.aidevops" "$fake_home/.config/opencode"
	ln -sfn "$TEST_DIR/agents" "$fake_home/.aidevops/agents"
	cp "$TEST_DIR/opencode-config/opencode.json" "$config_path"

	before_hash=$(sha256sum "$config_path")
	if output=$(HOME="$fake_home" python3 "$SCRIPTS_DIR/opencode-agent-discovery.py" --help 2>&1) \
		&& [[ "$output" == *"usage:"* ]]; then
		after_help_hash=$(sha256sum "$config_path")
		if [[ "$before_hash" == "$after_help_hash" ]]; then
			print_result "opencode-agent-discovery.py help is non-mutating" 0
		else
			print_result "opencode-agent-discovery.py help is non-mutating" 1 \
				"fixture config changed after --help"
		fi
	else
		print_result "opencode-agent-discovery.py help is non-mutating" 1 "$output"
	fi

	if output=$(HOME="$fake_home" python3 "$SCRIPTS_DIR/opencode-agent-discovery.py" --unknown-option 2>&1); then
		print_result "opencode-agent-discovery.py rejects unknown options" 1 \
			"unknown option exited successfully"
	else
		after_unknown_hash=$(sha256sum "$config_path")
		if [[ "$before_hash" == "$after_unknown_hash" ]]; then
			print_result "opencode-agent-discovery.py rejects unknown options" 0
		else
			print_result "opencode-agent-discovery.py rejects unknown options" 1 \
				"fixture config changed after an unknown option"
		fi
	fi
	return 0
}

test_missing_subagent_warning() {
	# The fixture declares a nonexistent subagent; both scripts should surface
	# a warning on stderr but still exit 0. Guards against the validator being
	# silently skipped.
	local output
	output=$(run_discovery_script "$SCRIPTS_DIR/agent-discovery.py" \
		dummy opencode-json 2>&1) || true
	if grep -q "nonexistent-subagent" <<<"$output"; then
		print_result "agent-discovery.py warns about missing subagent refs" 0
	else
		print_result "agent-discovery.py warns about missing subagent refs" 1 \
			"expected 'nonexistent-subagent' warning in output, got: $output"
	fi
	return 0
}

test_validate_subagent_refs_default_arg() {
	# Calling validate_subagent_refs with two positional args (the GH#19396
	# regression shape) must now succeed. Three-arg and explicit-None calls
	# must continue to work.
	local output rc py_out
	py_out=$(mktemp)
	rc=0
	SCRIPTS_DIR="$SCRIPTS_DIR" HOME="$TEST_DIR/fake-home" python3 - >"$py_out" 2>&1 <<'PYEOF' || rc=$?
import os, sys
sys.path.insert(0, os.environ["SCRIPTS_DIR"] + "/lib")
from subagent_validation import validate_subagent_refs
from agent_config import display_to_filename

agents_dir = os.path.expanduser("~/.aidevops/agents")

# 2-arg: the GH#19396 call shape. Must no longer raise TypeError.
r_default = validate_subagent_refs({}, agents_dir)
assert isinstance(r_default, list), "default-arg call returned non-list"

# 3-arg: backward-compat explicit fn.
r_explicit = validate_subagent_refs({}, agents_dir, display_to_filename)
assert isinstance(r_explicit, list), "explicit-fn call returned non-list"

# Explicit None: equivalent to default.
r_none = validate_subagent_refs({}, agents_dir, None)
assert isinstance(r_none, list), "None-fn call returned non-list"

print("OK")
PYEOF
	output=$(cat "$py_out")
	rm -f "$py_out"

	if [[ $rc -eq 0 && "$output" == *"OK"* ]]; then
		print_result "validate_subagent_refs supports 2/3-arg and None call shapes" 0
	else
		print_result "validate_subagent_refs supports 2/3-arg and None call shapes" 1 "$output"
	fi
	return 0
}

test_grep_permission_is_explicit() {
	local output rc py_out
	py_out=$(mktemp)
	rc=0
	SCRIPTS_DIR="$SCRIPTS_DIR" python3 - >"$py_out" 2>&1 <<'PYEOF' || rc=$?
import os
import sys

sys.path.insert(0, os.environ["SCRIPTS_DIR"] + "/lib")
from agent_config import get_agent_config

build = get_agent_config("Build+", "build-plus.md", ["research"])
assert build["tools"]["grep"] is True
assert build["permission"]["grep"] == "allow"
assert build["permission"]["task"] == {"*": "deny", "research": "allow"}

research = get_agent_config("Research", "research.md")
assert research["tools"]["grep"] is True
assert research["tools"]["task"] is True
assert "bash" not in research["tools"]
assert "write" not in research["tools"]
assert "edit" not in research["tools"]
assert research["permission"]["grep"] == "allow"

print("OK")
PYEOF
	output=$(cat "$py_out")
	rm -f "$py_out"

	if [[ $rc -eq 0 && "$output" == *"OK"* ]]; then
		print_result "enabled Grep tools receive explicit allow permission" 0
	else
		print_result "enabled Grep tools receive explicit allow permission" 1 "$output"
	fi
	return 0
}

test_interactive_profiles_preserve_workers_and_overrides() {
	local output rc=0
	output=$(
		SCRIPTS_DIR="$SCRIPTS_DIR" TEST_DIR="$TEST_DIR" python3 - <<'PYEOF'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

scripts = Path(os.environ["SCRIPTS_DIR"])
root = Path(os.environ["TEST_DIR"])
for writer, profile in [("agent-discovery.py", "v1"), ("agent-discovery.py", "v2"),
                        ("opencode-agent-discovery.py", "v1")]:
    home = root / (writer + profile)
    agents = home / ".aidevops/agents"
    shutil.copytree(root / "agents", agents)
    shutil.copyfile(scripts.parent / "subagent-index.toon", agents / "subagent-index.toon")
    (agents / "personal.md").write_text("---\nmode: primary\n---\nPersonal\n")
    config_dir = home / ".config/opencode"
    config_dir.mkdir(parents=True)
    config_path = config_dir / "opencode.json"
    config_path.write_text('{}')
    env = dict(os.environ, HOME=str(home), AIDEVOPS_OPENCODE_PROFILE=profile,
               AIDEVOPS_OPENCODE_PROFILE_FILE=str(scripts.parent / "configs/opencode-runtime-profiles.json"),
               TEST_OPENCODE_VERSION="opencode v2.0.3" if profile == "v2" else "1.19.6",
               OPENCODE_CONFIG=str(config_path), AIDEVOPS_SPECIALIST_VISIBILITY="hide")
    command = [sys.executable, str(scripts / writer)]
    if writer == "agent-discovery.py":
        command += ["dummy", "opencode-json"]
    key = "agents" if profile == "v2" else "agent"
    prompt = "system" if profile == "v2" else "prompt"
    def generate():
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
        return json.loads(config_path.read_text())
    config = generate()
    assert config["default_agent"] == "Build+"
    assert config[key]["Build+"]["hidden"] is False
    assert not config[key]["Personal"].get("hidden")
    research = config[key]["Research"]
    assert research["mode"] == "primary" and research["hidden"] is True
    env["AIDEVOPS_SPECIALIST_VISIBILITY"] = "show"
    shown = generate()
    assert shown[key]["Research"] == dict(research, hidden=False)
    env["AIDEVOPS_SPECIALIST_VISIBILITY"] = "hide"
    assert generate()[key]["Research"] == research
    # GH#43093: settings.json persists visibility without shell env; explicit env still overrides.
    settings_path = home / ".config/aidevops/settings.json"
    settings_path.parent.mkdir(parents=True, exist_ok=True)
    settings_path.write_text(json.dumps({"runtime": {"opencode": {"specialist_visibility": "show"}}}))
    env.pop("AIDEVOPS_SPECIALIST_VISIBILITY", None)
    assert generate()[key]["Research"] == dict(research, hidden=False)
    env["AIDEVOPS_SPECIALIST_VISIBILITY"] = "hide"
    assert generate()[key]["Research"] == research
    settings_path.unlink()
    config = json.loads(config_path.read_text())
    config[key]["Research"]["hidden"] = False
    config_path.write_text(json.dumps(config))
    config = generate()
    assert config[key]["Research"]["hidden"] is False, "visibility-only operator change lost"
    custom = dict(research, description="Operator research", **{prompt: "Operator instructions"})
    config[key]["Research"] = custom
    config[key]["Build+"]["hidden"] = True
    config_path.write_text(json.dumps(config))
    preserved = generate()
    assert preserved[key]["Research"] == custom
    assert preserved[key]["Build+"]["hidden"] is True
    assert preserved.get("default_agent") != "Build+"
    assert not preserved[key].get("build", {}).get("disable")
print("OK")
PYEOF
	) || rc=$?
	print_result "both writers preserve hidden primary workers, visibility rollback and operator profiles" "$rc" "$output"
	return 0
}

test_anthropic_set_cache_key_omitted_v2() {
	local output rc=0
	output=$(
		SCRIPTS_DIR="$SCRIPTS_DIR" TEST_DIR="$TEST_DIR" python3 - <<'PYEOF'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

scripts = Path(os.environ["SCRIPTS_DIR"])
root = Path(os.environ["TEST_DIR"])
profile_file = str(scripts.parent / "configs/opencode-runtime-profiles.json")


def run_v2_twice(home, initial_config):
    agents = home / ".aidevops/agents"
    if not agents.exists():
        shutil.copytree(root / "agents", agents)
    config_dir = home / ".config/opencode"
    config_dir.mkdir(parents=True, exist_ok=True)
    config_path = config_dir / "opencode.json"
    config_path.write_text(json.dumps(initial_config), encoding="utf-8")
    env = dict(os.environ, HOME=str(home), AIDEVOPS_OPENCODE_PROFILE="v2",
               AIDEVOPS_OPENCODE_PROFILE_FILE=profile_file, TEST_OPENCODE_VERSION="opencode v2.6.3")
    env.pop("OPENCODE_CONFIG", None)
    for _ in range(2):
        result = subprocess.run([sys.executable, str(scripts / "agent-discovery.py"), "dummy", "opencode-json"],
                                env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
    return json.loads(config_path.read_text(encoding="utf-8"))


cfg = run_v2_twice(root / "ck-v2-fresh", {})
assert "provider" not in cfg and "anthropic" not in cfg["providers"]

cfg = run_v2_twice(root / "ck-v2-only", {"update": "disable", "providers": {"anthropic": {"settings": {"setCacheKey": True}}}})
assert "anthropic" not in cfg["providers"]

cfg = run_v2_twice(root / "ck-v2-preserve", {
    "update": "disable",
    "providers": {
        "anthropic": {
            "settings": {"setCacheKey": False, "timeout": 60000},
            "models": {"claude-opus-5-5": {"settings": {"setCacheKey": True, "maxTokens": 8192}}},
        },
        "custom": {"npm": "custom-pkg", "options": {"setCacheKey": True, "region": "eu"}},
    },
})
assert cfg["providers"]["anthropic"]["settings"] == {"timeout": 60000}
assert cfg["providers"]["anthropic"]["models"]["claude-opus-5-5"]["settings"] == {"maxTokens": 8192}
assert cfg["providers"]["custom"]["settings"] == {"region": "eu"}
assert cfg["providers"]["custom"]["compatibility"] == {"supportsPromptCacheKey": True}

cfg = run_v2_twice(root / "ck-v2-mixed", {
    "provider": {"anthropic": {"options": {"setCacheKey": True, "baseURL": "https://proxy.example.invalid"}}},
    "providers": {"anthropic": {"settings": {"setCacheKey": True}}},
})
assert "provider" not in cfg
assert cfg["providers"]["anthropic"] == {"settings": {"baseURL": "https://proxy.example.invalid"}}
print("OK")
PYEOF
	) || rc=$?
	print_result "GH#43254: Anthropic setCacheKey omitted and sanitized in V2 configs" "$rc" "$output"
	return 0
}

test_anthropic_set_cache_key_sanitized_v1() {
	local output rc=0
	output=$(
		SCRIPTS_DIR="$SCRIPTS_DIR" TEST_DIR="$TEST_DIR" python3 - <<'PYEOF'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

scripts = Path(os.environ["SCRIPTS_DIR"])
root = Path(os.environ["TEST_DIR"])
profile_file = str(scripts.parent / "configs/opencode-runtime-profiles.json")


def run_v1_twice(home, writer, initial_config):
    agents = home / ".aidevops/agents"
    if not agents.exists():
        shutil.copytree(root / "agents", agents)
    config_dir = home / ".config/opencode"
    config_dir.mkdir(parents=True, exist_ok=True)
    config_path = config_dir / "opencode.json"
    config_path.write_text(json.dumps(initial_config), encoding="utf-8")
    env = dict(os.environ, HOME=str(home), AIDEVOPS_OPENCODE_PROFILE="v1",
               AIDEVOPS_OPENCODE_PROFILE_FILE=profile_file, TEST_OPENCODE_VERSION="1.19.6")
    env.pop("OPENCODE_CONFIG", None)
    command = [sys.executable, str(scripts / writer)]
    if writer == "agent-discovery.py":
        command += ["dummy", "opencode-json"]
    for _ in range(2):
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
    return json.loads(config_path.read_text(encoding="utf-8"))


for writer in ("agent-discovery.py", "opencode-agent-discovery.py"):
    cfg = run_v1_twice(root / f"ck-v1-{writer}-clean", writer,
                       {"provider": {"anthropic": {"options": {"setCacheKey": True, "baseURL": "https://proxy.example.invalid"}}}})
    assert cfg["provider"]["anthropic"]["options"] == {"baseURL": "https://proxy.example.invalid"}
    cfg_empty = run_v1_twice(root / f"ck-v1-{writer}-prune", writer,
                             {"provider": {"anthropic": {"options": {"setCacheKey": True}}}})
    assert "anthropic" not in cfg_empty.get("provider", {})
    cfg_false = run_v1_twice(root / f"ck-v1-{writer}-false", writer,
                             {"provider": {"anthropic": {"options": {"setCacheKey": False}}}})
    assert cfg_false["provider"]["anthropic"]["options"] == {"setCacheKey": False}
print("OK")
PYEOF
	) || rc=$?
	print_result "GH#43254: Anthropic setCacheKey omitted and sanitized in V1 writers" "$rc" "$output"
	return 0
}

main() {
	setup
	test_agent_discovery_runs
	test_opencode_config_persists_managed_directory_permissions
	test_opencode_v2_config_and_v1_rollback
	test_opencode_installed_v2_without_override
	test_opencode_v1_protected_from_v2_and_backed_up
	test_opencode_agent_discovery_runs
	test_opencode_agent_discovery_cli_is_non_mutating
	test_missing_subagent_warning
	test_validate_subagent_refs_default_arg
	test_grep_permission_is_explicit
	test_interactive_profiles_preserve_workers_and_overrides
	test_anthropic_set_cache_key_omitted_v2
	test_anthropic_set_cache_key_sanitized_v1

	echo ""
	echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"

	if [[ $TESTS_FAILED -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
