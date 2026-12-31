#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Exercise real command renderers in an isolated HOME, never the live install.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRATION_TEST_REPO="$(cd "$SCRIPT_DIR/../../.." && pwd)"
export REGISTRATION_TEST_REPO
python3 - <<'PY'
import os
from pathlib import Path
import re
import subprocess
import tempfile

repo = Path(os.environ["REGISTRATION_TEST_REPO"])
with tempfile.TemporaryDirectory(prefix="command-registration-", dir=os.environ.get("AIDEVOPS_TEMP_DIR")) as temporary:
    home = Path(temporary) / "home"
    old = home / ".aidevops/runtime-bundles/old/agents"
    new = home / ".aidevops/runtime-bundles/new/agents"
    for root, message in ((old, "old source"), (new, "active source")):
        (root / "scripts/commands").mkdir(parents=True)
        for entry in (repo / ".agents/scripts").iterdir():
            if entry.name != "commands":
                (root / "scripts" / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
        (root / "commands").mkdir()
        (root / "AGENTS.md").write_text("Fixture guidance\n")
        (root / "build-plus.md").write_text("Fixture build\n")
        (root / "VERSION").write_text("1.0.0\n")
        (root / "scripts/commands/existing.md").write_text("---\ndescription: Fixture\n---\n" + message + "\n")
    (new / "scripts/commands/new-command.md").write_text("---\ndescription: New command\n---\nactive new command\n")
    for directory in (".config/opencode", ".config/Claude", ".claude", ".codex", ".gemini/config"):
        (home / directory).mkdir(parents=True)
    active = home / ".aidevops/agents"
    active.symlink_to(old)
    env = dict(os.environ, HOME=str(home), CODEX_HOME=str(home / ".codex"),
               ANTIGRAVITY_CONFIG_DIR=str(home / ".gemini/config"),
               AIDEVOPS_AGENTS_DIR=str(old), AGENTS_DIR=str(old),
               AIDEVOPS_RUNTIME_BUNDLE_ROOT=str(old))
    for runtime in ("OPENCODE", "CLAUDE_CODE", "CODEX", "ANTIGRAVITY"):
        env["AIDEVOPS_FEATURE_COMMANDS_" + runtime] = "yes"
    helper = old / "scripts/command-registration-helper.sh"

    def run(mode, expected=0, **overrides):
        result = subprocess.run(["bash", str(helper), mode], env=env | overrides, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode != expected:
            raise AssertionError(f"{mode} returned {result.returncode}, expected {expected}\n{result.stdout}")
        return result.stdout

    run("reconcile")
    run("verify")
    # Interruption boundary: activation is durable, no registration has run yet.
    replacement = active.with_name("agents.next")
    replacement.symlink_to(new)
    replacement.replace(active)
    assert "incomplete" in run("verify", 1)
    assert not (home / ".config/opencode/command/aidevops-new-command.md").exists()

    # Personal bare aliases and skill overrides must survive the repair.
    personal = home / "personal.md"
    personal.write_text("personal override\n")
    (home / ".config/opencode/command/new-command.md").symlink_to(personal)
    personal_skill = home / ".agents/skills/aidevops-new-command/SKILL.md"
    personal_skill.parent.mkdir(parents=True)
    personal_skill.write_text("personal skill\n")
    plugin_custom = home / ".gemini/config/plugins/aidevops/hooks.json"
    plugin_custom.parent.mkdir(parents=True, exist_ok=True)
    plugin_custom.write_text("personal hook\n")

    disabled = dict(AIDEVOPS_FEATURE_COMMANDS_CLAUDE_CODE="no", AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY="no")
    run("reconcile", **disabled)
    assert not (home / ".claude/commands/aidevops-new-command.md").exists()
    assert not (plugin_custom.parent / "skills/aidevops-new-command/SKILL.md").exists()
    run("verify", **disabled)
    run("reconcile")
    run("verify")
    assert "active new command" in (home / ".config/opencode/command/aidevops-new-command.md").read_text()
    assert "active new command" in (home / ".claude/commands/aidevops-new-command.md").read_text()
    assert str(new) in (plugin_custom.parent / "skills/aidevops-new-command/SKILL.md").read_text()
    assert str(new) in (home / ".agents/skills/aidevops-existing/SKILL.md").read_text()
    assert (home / ".config/opencode/command/new-command.md").is_symlink()
    assert personal_skill.read_text() == "personal skill\n"
    assert plugin_custom.read_text() == "personal hook\n"
    # Verify a deleted output is detected with unchanged source/cache, then fixed.
    missing = home / ".claude/commands/aidevops-new-command.md"
    missing.unlink()
    run("verify", 1)
    run("reconcile")
    # An already-converged repeat must not rewrite installed outputs.
    before = {p: (p.read_bytes(), p.stat().st_mtime_ns) for folder in
              (home / ".claude", home / ".config/opencode", home / ".agents/skills", plugin_custom.parent)
              for p in folder.rglob("*") if p.is_file()}
    assert "incomplete" not in run("reconcile")
    assert all((p.read_bytes(), p.stat().st_mtime_ns) == state for p, state in before.items())
    assert not (home / ".aidevops/repos.json").exists()
    print("PASS: interrupted activation detects missing registrations; active-source repair, opt-outs, overrides and idempotence")

    # Orphaned marker-owned aidevops-* skills must fail verify, archive on reconcile, and converge.
    orphan_skill = home / ".agents/skills/aidevops-no-such-command/SKILL.md"
    orphan_skill.parent.mkdir(parents=True)
    orphan_skill.write_text("---\nname: aidevops-no-such-command\n---\n\n<!-- aidevops:codex:start -->\nStale\n<!-- aidevops:codex:end -->\n")
    personal_orphan = home / ".agents/skills/aidevops-user-only/SKILL.md"
    personal_orphan.parent.mkdir(parents=True)
    personal_orphan.write_text("user-authored skill\n")
    agy_orphan = plugin_custom.parent / "skills/aidevops-no-such-command/SKILL.md"
    agy_orphan.parent.mkdir(parents=True)
    agy_orphan.write_text("stale antigravity skill\n")
    verify_orphan = run("verify", 1)
    assert "aidevops-no-such-command" in verify_orphan, verify_orphan
    run("reconcile")
    run("verify")
    assert not orphan_skill.parent.exists()
    assert personal_orphan.read_text() == "user-authored skill\n"
    assert not agy_orphan.parent.exists()
    assert plugin_custom.read_text() == "personal hook\n"
    archived_orphans = list((home / ".aidevops/.agent-workspace/backups/retired-skills").glob("aidevops-no-such-command.*"))
    assert len(archived_orphans) == 1, archived_orphans
    assert "incomplete" not in run("reconcile")
    assert len(list((home / ".aidevops/.agent-workspace/backups/retired-skills").glob("aidevops-no-such-command.*"))) == 1
    print("PASS: orphaned generated aidevops-* workflow skills fail verify, archive on reconcile, and preserve personal skills")
    # Also exercise the full current command catalog, including hardcoded aliases.
    for directory in ("commands", "scripts/commands"):
        for source in (repo / ".agents" / directory).glob("*.md"):
            if source.is_file():
                (new / directory / source.name).write_bytes(source.read_bytes())
    run("reconcile")
    run("verify")
    print("PASS: complete current command catalog converges with the installed adapters")

    inline = home / ".config/opencode/command/onboarding.md"
    inline.unlink()
    run("verify", 1)
    run("reconcile")
    inline.write_text("partial inline command\n")
    run("verify", 1)
    run("reconcile")
    print("PASS: deleted and partial inline command registrations are repaired")

    # A real adapter invocation failure must propagate through the helper.
    generator = new / "scripts/generate-runtime-config.sh"
    generator.unlink()
    generator.write_text("exit 7\n")
    missing.unlink()
    run("reconcile", 1)
    generator.unlink()
    generator.symlink_to(repo / ".agents/scripts/generate-runtime-config.sh")
    run("reconcile")

    # Exercise the actual update finish entrypoint with external operations stubbed.
    cli = (repo / "aidevops.sh").read_text()
    finish = "_update_finish() {" + cli.split("_update_finish() {", 1)[1].split("\n}\n", 1)[0] + "\n}\n"
    functions = set(re.findall(r"^\s+(_[a-zA-Z_]+)(?: |$)", finish, re.MULTILINE))
    stubs = "\n".join(f"{name}() {{ return 0; }}" for name in functions if name != "_update_sync_projects")
    driver = (stubs + '\nget_version() { printf "1.0.0"; }\n'
              '_update_sync_projects() { [[ "$1" == true ]] || exit 99; printf "PROJECT_SYNC=skipped\\n"; }\n'
              'print_error() { printf "%s\\n" "$*"; }\n_AIDEVOPS_UPDATE_TRUE=true\n'
              + finish + '\n_update_finish true\n')
    missing.unlink()
    result = subprocess.run(["bash", "-c", driver], env=env, text=True, capture_output=True)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "PROJECT_SYNC=skipped" in result.stdout
    assert missing.is_file()
    # An interrupted/failed renderer cannot be reported as a successful update.
    installed_helper = new / "scripts/command-registration-helper.sh"
    installed_helper.unlink()
    installed_helper.write_text("exit 7\n")
    result = subprocess.run(["bash", "-c", driver], env=env, text=True, capture_output=True)
    assert result.returncode == 1, result.stdout + result.stderr
    assert "PROJECT_SYNC=skipped" not in result.stdout
    cmd_update = "cmd_update() {" + cli.split("cmd_update() {", 1)[1].split("\n}\n", 1)[0] + "\n}\n"
    update_driver = (driver + cmd_update + '\n_update_install_framework() { return 0; }\n'
                     'print_header() { return 0; }\nprint_info() { return 0; }\n'
                     'cmd_update --skip-project-sync --compact\n')
    result = subprocess.run(["bash", "-c", update_driver], env=env, text=True, capture_output=True)
    assert result.returncode == 1, result.stdout + result.stderr
    print("PASS: update finish repairs registrations with project sync skipped and propagates recovery failure")
PY
