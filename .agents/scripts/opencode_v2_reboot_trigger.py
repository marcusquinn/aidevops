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
from contextlib import contextmanager
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile


LABEL = "sh.aidevops.opencode2-boot-trigger"
UNIT = "aidevops-opencode2-boot-trigger.service"
SCHEMA = "aidevops.opencode2-boot-trigger/v1"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def command(*args, check=True):
    result = subprocess.run(
        args, capture_output=True, text=True, timeout=30, check=False
    )
    # Service-manager output can include environment values; do not echo it.
    require(
        not check or result.returncode == 0,
        f"{Path(args[0]).name} operation failed",
    )
    return result.stdout.strip() if check else result


def check_write_path(path):
    for component in (path, *path.parents):
        require(not component.is_symlink(), "Refusing a symlinked managed path")


def atomic_write(path, content):
    check_write_path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
            os.chmod(temporary, 0o600)
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def systemd_quote(value, executable=False):
    require(
        not any(ord(char) < 32 or ord(char) == 127 for char in value),
        "Control character in service value",
    )
    value = value.replace("\\", "\\\\").replace("%", "%%").replace('"', '\\"')
    return '"' + (value.replace("$", "$$") if executable else value) + '"'


def systemd_path(value):
    """Path directives (WorkingDirectory=) take the raw value: quotes stay literal."""
    require(
        not any(ord(char) < 32 or ord(char) == 127 for char in value),
        "Control character in service value",
    )
    return value.replace("%", "%%")


@contextmanager
def lifecycle_lock(trigger):
    import fcntl  # Unix only; unsupported platforms are rejected before locking.

    path = trigger.config.with_suffix(".lock")
    check_write_path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    require(not path.is_symlink(), "Refusing a symlinked lifecycle lock")
    descriptor = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "w") as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError(
                "Another opencode2 reboot-trigger operation is in progress"
            ) from error
        yield


class RebootTrigger:
    def __init__(self, home=None, platform=None):
        self.home = Path(home or Path.home())
        self.platform = platform or sys.platform
        self.config = self.home / ".config/aidevops/opencode2-boot-trigger.json"
        self.logs = self.home / ".aidevops/logs"
        self.domain = f"gui/{os.getuid()}" if hasattr(os, "getuid") else ""
        self.target = f"{self.domain}/{LABEL}"
        self.definition = (
            self.home / "Library/LaunchAgents" / f"{LABEL}.plist"
            if self.platform == "darwin"
            else self.home / ".config/systemd/user" / UNIT
        )

    def supported(self):
        require(
            self.platform in ("darwin", "linux"),
            "Native Windows is unsupported; use WSL2 with systemd --user",
        )
        if self.platform == "linux":
            require(
                shutil.which("systemctl") is not None,
                "systemd --user is required",
            )
            require(
                command(
                    "systemctl",
                    "--user",
                    "show",
                    "--property=Version",
                    "--value",
                    check=False,
                ).returncode
                == 0,
                "No systemd user manager; enable it in Linux/WSL2 first",
            )

    def resolve_opencode2(self, explicit=None):
        candidate = explicit
        if not candidate:
            shim = self.home / ".local/bin/opencode2"
            if shim.is_file() and os.access(shim, os.X_OK):
                candidate = str(shim)
            else:
                candidate = shutil.which("opencode2")
        require(
            bool(candidate),
            "opencode2 was not found; install/configure OpenCode 2 first",
        )
        path = Path(candidate)
        require(path.is_absolute(), "opencode2 path must be absolute")
        require(
            not any(ord(char) < 32 or ord(char) == 127 for char in candidate),
            "Control character in opencode2 path",
        )
        require(
            "/_worktrees/" not in candidate
            and "/.aidevops/runtime-bundles/" not in candidate,
            "Persistent reboot trigger must not reference a worktree or runtime bundle",
        )
        require(
            path.is_file() and os.access(path, os.X_OK),
            f"opencode2 executable is missing or not executable: {candidate}",
        )
        return candidate

    def build_path(self, opencode2_bin):
        paths = [
            str(self.home / ".local/bin"),
            str(self.home / ".aidevops/agents/scripts"),
            str(Path(opencode2_bin).parent),
        ]
        for entry in os.environ.get("PATH", "").split(os.pathsep):
            if (
                os.path.isabs(entry)
                and "/.aidevops/runtime-bundles/" not in entry
                and "/_worktrees/" not in entry
                and os.path.isdir(entry)
            ):
                paths.append(entry)
        paths += ["/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return ":".join(dict.fromkeys(paths))

    @staticmethod
    def validate(data):
        require(
            isinstance(data, dict) and data.get("schema") == SCHEMA,
            "Unknown reboot-trigger configuration; leaving it untouched",
        )
        require(
            type(data.get("enabled")) is bool,
            "Invalid enabled setting",
        )
        for key in ("opencode2", "path"):
            value = data.get(key)
            require(
                isinstance(value, str)
                and bool(value)
                and not any(ord(char) < 32 or ord(char) == 127 for char in value),
                f"Invalid reboot-trigger {key}",
            )
        require(
            Path(data["opencode2"]).is_absolute(),
            "opencode2 path must be absolute",
        )

    def load(self):
        require(
            not self.config.is_symlink(),
            "Refusing a symlinked reboot-trigger configuration",
        )
        data = json.loads(self.config.read_text(encoding="utf-8"))
        self.validate(data)
        return data

    def save(self, data):
        self.validate(data)
        atomic_write(self.config, (json.dumps(data, indent=2) + "\n").encode("utf-8"))

    def verify_definition(self):
        check_write_path(self.definition)
        if not self.definition.exists():
            return
        raw = self.definition.read_bytes()
        if self.platform == "darwin":
            try:
                parsed = plistlib.loads(raw)
            except Exception as error:
                raise RuntimeError(
                    "Existing LaunchAgent plist is unreadable; refusing to replace it"
                ) from error
            owned = isinstance(parsed, dict) and parsed.get("AidevopsManaged") == SCHEMA
        else:
            owned = raw.startswith(f"# {SCHEMA}\n".encode("utf-8"))
        require(
            owned,
            "Existing login trigger unit is not aidevops-managed; refusing to modify or remove it",
        )

    def definition_bytes(self, data):
        args = [data["opencode2"], "service", "start"]
        environment = {"HOME": str(self.home), "PATH": data["path"]}
        if self.platform == "darwin":
            return plistlib.dumps(
                {
                    "Label": LABEL,
                    "ProgramArguments": args,
                    "RunAtLoad": True,
                    "KeepAlive": False,
                    "Umask": 0o077,
                    "WorkingDirectory": str(self.home),
                    "EnvironmentVariables": environment,
                    "AidevopsManaged": SCHEMA,
                    "StandardOutPath": str(self.logs / "opencode2-boot-trigger.out.log"),
                    "StandardErrorPath": str(
                        self.logs / "opencode2-boot-trigger.err.log"
                    ),
                }
            )
        env_lines = "\n".join(
            "Environment=" + systemd_quote(f"{key}={val}")
            for key, val in environment.items()
        )
        return (
            f"# {SCHEMA}\n"
            "[Unit]\n"
            "Description=Aidevops OpenCode 2 one-shot login trigger\n"
            "After=network-online.target\n\n"
            "[Service]\n"
            "Type=oneshot\n"
            "RemainAfterExit=no\n"
            "KillMode=process\n"
            f"ExecStart={systemd_quote(args[0], True)} service start\n"
            f"{env_lines}\n"
            f"WorkingDirectory={systemd_path(str(self.home))}\n"
            "UMask=0077\n\n"
            "[Install]\n"
            "WantedBy=default.target\n"
        ).encode("utf-8")

    def status(self):
        installed = self.definition.exists() and not self.definition.is_symlink()
        managed = False
        if installed:
            try:
                self.verify_definition()
                managed = True
            except RuntimeError:
                managed = False
        config_data = None
        if self.config.exists() and not self.config.is_symlink():
            try:
                config_data = self.load()
            except (RuntimeError, json.JSONDecodeError, OSError):
                config_data = None

        systemd_enabled = None
        if self.platform == "linux" and installed and managed and shutil.which("systemctl"):
            res = command("systemctl", "--user", "is-enabled", UNIT, check=False)
            systemd_enabled = res.returncode == 0 and res.stdout.strip() == "enabled"

        enabled = bool(
            installed
            and managed
            and (config_data is None or config_data.get("enabled") is True)
            and (systemd_enabled is not False)
        )
        return {
            "schema": SCHEMA,
            "platform": self.platform,
            "mode": "one-shot-login-trigger",
            "installed": installed,
            "managed": managed,
            "enabled": enabled,
            "definition": str(self.definition),
            "label": LABEL if self.platform == "darwin" else UNIT,
            "opencode2": config_data["opencode2"] if config_data else None,
        }

    def enable(self, opencode2_bin=None, start_now=False, dry_run=False):
        self.supported()
        resolved = self.resolve_opencode2(opencode2_bin)
        data = {
            "schema": SCHEMA,
            "enabled": True,
            "opencode2": resolved,
            "path": self.build_path(resolved),
        }
        self.validate(data)
        self.verify_definition()
        content = self.definition_bytes(data)

        if dry_run:
            return {
                "dry_run": True,
                "action": "enable",
                "platform": self.platform,
                "definition": str(self.definition),
                "label": LABEL if self.platform == "darwin" else UNIT,
                "opencode2": resolved,
                "start_now": start_now,
                "preview": content.decode("utf-8", errors="replace"),
            }

        check_write_path(self.logs)
        self.logs.mkdir(parents=True, exist_ok=True)
        atomic_write(self.definition, content)
        self.save(data)

        if self.platform == "darwin":
            command("launchctl", "enable", self.target, check=False)
            if start_now:
                if command("launchctl", "print", self.target, check=False).returncode == 0:
                    command("launchctl", "bootout", self.target, check=False)
                command("launchctl", "bootstrap", self.domain, str(self.definition))
        else:
            command("systemctl", "--user", "daemon-reload")
            if start_now:
                command("systemctl", "--user", "enable", "--now", UNIT)
            else:
                command("systemctl", "--user", "enable", UNIT)

        result = self.status()
        result["start_now"] = start_now
        return result

    def disable(self, dry_run=False):
        self.supported()
        self.verify_definition()
        existed = self.definition.exists()
        existing_config = self.load() if self.config.exists() else None

        if dry_run:
            return {
                "dry_run": True,
                "action": "disable",
                "platform": self.platform,
                "definition": str(self.definition),
                "would_remove": existed,
            }

        if self.platform == "darwin":
            if command("launchctl", "print", self.target, check=False).returncode == 0:
                command("launchctl", "bootout", self.target, check=False)
            command("launchctl", "disable", self.target, check=False)
            if existed:
                self.definition.unlink()
        else:
            if existed:
                command("systemctl", "--user", "disable", UNIT, check=False)
                self.definition.unlink()
                command("systemctl", "--user", "daemon-reload")

        if existing_config is not None:
            self.save(dict(existing_config, enabled=False))

        result = self.status()
        result["removed"] = existed
        return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "action",
        choices=("status", "enable", "disable"),
        help="Inspect, enable, or disable the opt-in opencode2 one-shot login trigger",
    )
    parser.add_argument(
        "--opencode2",
        help="Explicit absolute path to the opencode2 shim (defaults to ~/.local/bin/opencode2)",
    )
    parser.add_argument(
        "--now",
        action="store_true",
        help="With enable, also trigger one-shot `opencode2 service start` immediately",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Preview changes without writing unit files or calling launchctl/systemctl",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON output",
    )
    args = parser.parse_args(argv)

    if args.now and args.action != "enable":
        parser.error("--now is only supported with enable")

    trigger = RebootTrigger()
    if args.action == "status":
        result = trigger.status()
    elif args.dry_run:
        result = (
            trigger.enable(opencode2_bin=args.opencode2, start_now=args.now, dry_run=True)
            if args.action == "enable"
            else trigger.disable(dry_run=True)
        )
    else:
        with lifecycle_lock(trigger):
            result = (
                trigger.enable(
                    opencode2_bin=args.opencode2,
                    start_now=args.now,
                    dry_run=False,
                )
                if args.action == "enable"
                else trigger.disable(dry_run=False)
            )

    if args.json:
        print(json.dumps(result, indent=2))
        return 0

    if args.action == "status":
        state = "enabled" if result["enabled"] else "disabled"
        print(f"opencode2 reboot-trigger: {state} ({result['label']})")
        print(f"  definition: {result['definition']}")
        if result["opencode2"]:
            print(f"  opencode2:  {result['opencode2']}")
        return 0

    if args.dry_run:
        print(
            f"[dry-run] Would {args.action} {result['definition']} (no files or managers modified)"
        )
        return 0

    if args.action == "enable":
        print(
            f"Enabled opencode2 one-shot login trigger ({result['label']}) at {result['definition']}"
        )
        print(
            "On next login, it runs `opencode2 service start` once without supervising the daemon."
        )
        return 0

    print(
        f"Disabled opencode2 one-shot login trigger ({result['label']}); "
        f"{'removed ' + result['definition'] if result.get('removed') else 'no managed definition was present'}."
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (
        RuntimeError,
        OSError,
        ValueError,
        KeyError,
        subprocess.TimeoutExpired,
    ) as failure:
        print(f"opencode2 reboot-trigger: {failure}", file=sys.stderr)
        sys.exit(1)
