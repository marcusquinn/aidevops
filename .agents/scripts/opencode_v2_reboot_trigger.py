#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Opt-in one-shot login trigger for the isolated OpenCode 2 (`opencode2`) service.

Runs `opencode2 service start` once at user login via a macOS LaunchAgent
(`RunAtLoad: true, KeepAlive: false`) or a Linux `systemd --user` unit
(`Type=oneshot`, `RemainAfterExit=no`, `KillMode=process`) so OpenCode Mobile
can reach the host after reboot without conflicting with `Service.ensure` or
`opencode2 service restart` (GH#42892 / anomalyco/opencode#65544).
"""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess  # nosec B404 -- TimeoutExpired exception type only
import sys

# Keep sibling imports rooted at the invoked deployment alias.
sys.path.insert(0, str(Path(__file__).absolute().parent))
import opencode_service_state as service_state
from opencode_service_state import (
    atomic_write,
    check_write_path,
    command,
    lifecycle_lock,
    require,
    systemd_path,
    systemd_quote,
)


LABEL = "sh.aidevops.opencode2-boot-trigger"
UNIT = "aidevops-opencode2-boot-trigger.service"
SCHEMA = "aidevops.opencode2-boot-trigger/v1"
_CTRL_RE = re.compile(r"[\x00-\x1f\x7f]")
_BAD_SEG_RE = re.compile(r"/(?:_worktrees|\.aidevops/runtime-bundles)/")


def _render_plist(home, logs, executable, environment):
    return plistlib.dumps(
        {
            "Label": LABEL,
            "ProgramArguments": [executable, "service", "start"],
            "RunAtLoad": True,
            "KeepAlive": False,
            "Umask": 0o077,
            "WorkingDirectory": str(home),
            "EnvironmentVariables": environment,
            "AidevopsManaged": SCHEMA,
            "StandardOutPath": str(logs / "opencode2-boot-trigger.out.log"),
            "StandardErrorPath": str(logs / "opencode2-boot-trigger.err.log"),
        }
    )


def _render_systemd(home, executable, environment):
    env_lines = "\n".join(
        "Environment=" + systemd_quote(f"{key}={val}")
        for key, val in environment.items()
    )
    return (
        f"# {SCHEMA}\n[Unit]\n"
        "Description=Aidevops OpenCode 2 one-shot login trigger\n"
        "After=network-online.target\n\n[Service]\n"
        "Type=oneshot\nRemainAfterExit=no\nKillMode=process\n"
        f"ExecStart={systemd_quote(executable, True)} service start\n"
        f"{env_lines}\nWorkingDirectory={systemd_path(str(home))}\n"
        "UMask=0077\n\n[Install]\nWantedBy=default.target\n"
    ).encode("utf-8")


class RebootTrigger:
    def __init__(self, home=None, platform=None):
        self.home = Path(home or Path.home())
        self.platform = platform or sys.platform
        self.config = self.home / ".config/aidevops/opencode2-boot-trigger.json"
        self.logs = self.home / ".aidevops/logs"
        self.domain = f"gui/{os.getuid()}" if hasattr(os, "getuid") else ""
        self.target = f"{self.domain}/{LABEL}"
        is_darwin = self.platform == "darwin"
        self.label = {True: LABEL, False: UNIT}[is_darwin]
        self.definition = {
            True: self.home / "Library/LaunchAgents" / f"{LABEL}.plist",
            False: self.home / ".config/systemd/user" / UNIT,
        }[is_darwin]

    def supported(self, probe_manager=True):
        require(
            self.platform in ("darwin", "linux"),
            "Native Windows is unsupported; use WSL2 with systemd --user",
        )
        if probe_manager:
            service_state.ServiceState.supported(self)

    def resolve_opencode2(self, explicit=None):
        shim = self.home / ".local/bin/opencode2"
        candidate = explicit or (str(shim) if shim.is_file() else shutil.which("opencode2"))
        require(bool(candidate), "opencode2 was not found; install/configure OpenCode 2 first")
        path = Path(candidate)
        require(path.is_absolute(), "opencode2 path must be absolute")
        require(_CTRL_RE.search(candidate) is None, "Control character in opencode2 path")
        require(path.is_file() and os.access(path, os.X_OK), f"opencode2 executable is missing or not executable: {candidate}")
        require(
            _BAD_SEG_RE.search(candidate) is None and _BAD_SEG_RE.search(str(path.resolve())) is None,
            "Persistent reboot trigger must not reference a worktree or runtime bundle",
        )
        return candidate

    def build_path(self, opencode2_bin):
        env_dirs = [
            entry for entry in os.environ.get("PATH", "").split(os.pathsep)
            if os.path.isabs(entry) and os.path.isdir(entry) and _BAD_SEG_RE.search(entry) is None
        ]
        paths = [
            str(self.home / ".local/bin"),
            str(self.home / ".aidevops/agents/scripts"),
            str(Path(opencode2_bin).parent),
            *env_dirs,
            "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        return ":".join(dict.fromkeys(paths))

    @staticmethod
    def validate(data):
        require(isinstance(data, dict) and data.get("schema") == SCHEMA, "Unknown reboot-trigger configuration; leaving it untouched")
        require(isinstance(data.get("enabled"), bool), "Invalid enabled setting")
        for key in ("opencode2", "path"):
            value = data.get(key)
            require(isinstance(value, str) and bool(value) and _CTRL_RE.search(value) is None, f"Invalid reboot-trigger {key}")
        require(Path(data["opencode2"]).is_absolute(), "opencode2 path must be absolute")

    def load(self):
        require(not self.config.is_symlink(), "Refusing a symlinked reboot-trigger configuration")
        data = json.loads(self.config.read_text(encoding="utf-8"))
        self.validate(data)
        return data

    def save(self, data):
        self.validate(data)
        atomic_write(self.config, (json.dumps(data, indent=2) + "\n").encode("utf-8"))

    def _is_owned(self, raw):
        if self.platform != "darwin":
            return raw.startswith(f"# {SCHEMA}\n".encode("utf-8"))
        try:
            parsed = plistlib.loads(raw)
        except Exception as error:
            raise RuntimeError("Existing LaunchAgent plist is unreadable; refusing to replace it") from error
        return isinstance(parsed, dict) and parsed.get("AidevopsManaged") == SCHEMA

    def verify_definition(self):
        check_write_path(self.definition)
        if self.definition.exists():
            require(
                self._is_owned(self.definition.read_bytes()),
                "Existing login trigger unit is not aidevops-managed; refusing to modify or remove it",
            )

    def definition_bytes(self, data):
        environment = {"HOME": str(self.home), "PATH": data["path"]}
        if self.platform == "darwin":
            return _render_plist(self.home, self.logs, data["opencode2"], environment)
        return _render_systemd(self.home, data["opencode2"], environment)

    def _safe_status_inputs(self):
        managed = False
        try:
            self.verify_definition()
            managed = self.definition.exists()
        except RuntimeError:
            managed = False
        config_data = None
        try:
            if self.config.exists():
                config_data = self.load()
        except (RuntimeError, json.JSONDecodeError, OSError):
            config_data = None
        return managed, config_data

    def _systemd_active(self, managed):
        if self.platform != "linux" or not managed or not shutil.which("systemctl"):
            return True
        res = command("systemctl", "--user", "is-enabled", UNIT, check=False)
        return res.returncode == 0 and res.stdout.strip() == "enabled"

    def status(self):
        installed = self.definition.exists() and not self.definition.is_symlink()
        managed, config_data = self._safe_status_inputs()
        managed = installed and managed
        config_enabled = config_data.get("enabled", True) if config_data else True
        return {
            "schema": SCHEMA,
            "platform": self.platform,
            "mode": "one-shot-login-trigger",
            "installed": installed,
            "managed": managed,
            "enabled": bool(managed and config_enabled and self._systemd_active(managed)),
            "definition": str(self.definition),
            "label": self.label,
            "opencode2": (config_data or {}).get("opencode2"),
        }

    def _apply_enable(self, start_now):
        if self.platform == "darwin":
            command("launchctl", "enable", self.target)
            if start_now:
                if command("launchctl", "print", self.target, check=False).returncode == 0:
                    command("launchctl", "bootout", self.target, check=False)
                command("launchctl", "bootstrap", self.domain, str(self.definition))
            return
        command("systemctl", "--user", "daemon-reload")
        command("systemctl", "--user", "enable", *(("--now", UNIT) if start_now else (UNIT,)))

    def enable(self, opencode2_bin=None, start_now=False, dry_run=False):
        self.supported(probe_manager=not dry_run)
        resolved = self.resolve_opencode2(opencode2_bin)
        data = {"schema": SCHEMA, "enabled": True, "opencode2": resolved, "path": self.build_path(resolved)}
        self.validate(data)
        self.verify_definition()
        content = self.definition_bytes(data)
        if dry_run:
            return {
                "dry_run": True, "action": "enable", "platform": self.platform,
                "definition": str(self.definition), "label": self.label,
                "opencode2": resolved, "start_now": start_now,
                "preview": content.decode("utf-8", errors="replace"),
            }
        check_write_path(self.logs)
        check_write_path(self.config)
        self.logs.mkdir(parents=True, exist_ok=True)
        atomic_write(self.definition, content)
        self._apply_enable(start_now)
        self.save(data)
        return dict(self.status(), start_now=start_now)

    def _apply_disable(self, existed):
        if self.platform == "darwin":
            if command("launchctl", "print", self.target, check=False).returncode == 0:
                command("launchctl", "bootout", self.target, check=False)
            command("launchctl", "disable", self.target, check=False)
            self.definition.unlink(missing_ok=True)
            return
        if existed:
            command("systemctl", "--user", "disable", UNIT, check=False)
            self.definition.unlink()
            command("systemctl", "--user", "daemon-reload")

    def disable(self, dry_run=False):
        self.supported(probe_manager=not dry_run)
        self.verify_definition()
        existed = self.definition.exists()
        existing_config = self.load() if self.config.exists() else None
        if dry_run:
            return {
                "dry_run": True, "action": "disable", "platform": self.platform,
                "definition": str(self.definition), "would_remove": existed,
            }
        self._apply_disable(existed)
        if existing_config is not None:
            self.save(dict(existing_config, enabled=False))
        return dict(self.status(), removed=existed)


def _format_human(args, result):
    if args.dry_run:
        return f"[dry-run] Would {args.action} {result['definition']} (no files or managers modified)"
    state = {True: "enabled", False: "disabled"}[bool(result.get("enabled"))]
    removed = result.get("removed")
    detail = {True: f"removed {result['definition']}", False: "no managed definition was present"}[bool(removed)]
    extra = f"\n  opencode2:  {result['opencode2']}" if result.get("opencode2") else ""
    messages = {
        "status": f"opencode2 reboot-trigger: {state} ({result['label']})\n  definition: {result['definition']}{extra}",
        "enable": (
            f"Enabled opencode2 one-shot login trigger ({result['label']}) at {result['definition']}\n"
            "On next login, it runs `opencode2 service start` once without supervising the daemon."
        ),
        "disable": f"Disabled opencode2 one-shot login trigger ({result['label']}); {detail}.",
    }
    return messages[args.action]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("status", "enable", "disable"))
    parser.add_argument("--opencode2", help="Explicit absolute path to the opencode2 shim")
    parser.add_argument("--now", action="store_true", help="With enable, run `opencode2 service start` now")
    parser.add_argument("--dry-run", action="store_true", help="Preview without modifying files or service managers")
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    args = parser.parse_args(argv)
    if args.now and args.action != "enable":
        parser.error("--now is only supported with enable")
    trigger = RebootTrigger()
    actions = {
        "status": trigger.status,
        "enable": lambda: trigger.enable(args.opencode2, args.now, args.dry_run),
        "disable": lambda: trigger.disable(args.dry_run),
    }
    if args.action == "status" or args.dry_run:
        result = actions[args.action]()
    else:
        with lifecycle_lock(trigger):
            result = actions[args.action]()
    print(json.dumps(result, indent=2) if args.json else _format_human(args, result))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as failure:
        print(f"opencode2 reboot-trigger: {failure}", file=sys.stderr)
        sys.exit(1)
