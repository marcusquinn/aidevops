#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Operator-local per-member model pins for Buzz remote-interactive agents (GH#42798).

A pin names the exact `provider/model` one Buzz member's OpenCode V2 ACP
sessions use, including native compaction. Other members keep the shared V2
`model`. The store holds names only, never credentials. `aidevops buzz acp`
reads it; the launcher then verifies the pinned route and fails closed.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys
import tempfile

STORE_ENV = "AIDEVOPS_TEAM_MODEL_PINS_FILE"
SCHEMA_VERSION = 1
MEMBER_PATTERN = re.compile(r"^[a-z0-9][a-z0-9._-]{0,127}$")
MODEL_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}/[A-Za-z0-9][A-Za-z0-9._:@+/-]{0,191}$")


class PinError(Exception):
    """A pin request or the pin store is invalid."""


def store_path() -> Path:
    configured = os.environ.get(STORE_ENV, "").strip()
    if configured:
        return Path(configured)
    return Path.home() / ".config" / "aidevops" / "buzz-model-pins.json"


def normalize_member(member: str) -> str:
    # Buzz Desktop matches member names case-insensitively (GH#41973).
    value = (member or "").strip().lower()
    if not MEMBER_PATTERN.match(value):
        raise PinError("member must be the Buzz agent's aidevops name (letters, digits, '.', '_' or '-')")
    return value


def validate_model(model: str) -> str:
    value = (model or "").strip()
    if not MODEL_PATTERN.match(value):
        raise PinError("model must be a full provider/model ID")
    return value


def load_pins(path: Path) -> dict[str, str]:
    if path.is_symlink():
        raise PinError("model pin store must not be a symlink")
    if not path.exists():
        return {}
    if not path.is_file():
        raise PinError("model pin store is not a regular file")
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise PinError("model pin store is unreadable") from error
    if not isinstance(document, dict):
        raise PinError("model pin store has an unsupported format")
    pins = document.get("pins")
    if document.get("version") != SCHEMA_VERSION or not isinstance(pins, dict):
        raise PinError("model pin store has an unsupported format")
    result = {}
    for member, model in pins.items():
        if not isinstance(member, str) or not isinstance(model, str):
            raise PinError("model pin store has an unsupported format")
        result[normalize_member(member)] = validate_model(model)
    return result


def save_pins(path: Path, pins: dict[str, str]) -> None:
    if path.is_symlink():
        raise PinError("model pin store must not be a symlink")
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    document = {"version": SCHEMA_VERSION, "pins": dict(sorted(pins.items()))}
    handle, temporary = tempfile.mkstemp(prefix=".buzz-model-pins.", dir=str(path.parent))
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            json.dump(document, stream, indent=2)
            stream.write("\n")
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def command_get(args: argparse.Namespace) -> int:
    pins = load_pins(store_path())
    try:
        member = normalize_member(args.member)
    except PinError:
        # `set` only stores valid names, so an unusual name simply has no pin.
        return 0
    pin = pins.get(member, "")
    if pin:
        print(pin)
    return 0


def command_set(args: argparse.Namespace) -> int:
    path = store_path()
    pins = load_pins(path)
    member = normalize_member(args.member)
    pins[member] = validate_model(args.model)
    save_pins(path, pins)
    print(f"Pinned {member} to {pins[member]}. Restart that Buzz agent to apply it.")
    return 0


def command_unset(args: argparse.Namespace) -> int:
    path = store_path()
    pins = load_pins(path)
    member = normalize_member(args.member)
    if pins.pop(member, None) is None:
        print(f"No model pin for {member}.")
        return 0
    save_pins(path, pins)
    print(f"Removed the model pin for {member}. Restart that Buzz agent to use the shared V2 model.")
    return 0


def command_list(args: argparse.Namespace) -> int:
    pins = load_pins(store_path())
    if args.json:
        print(json.dumps({"pins": pins}, sort_keys=True))
        return 0
    if not pins:
        print("No Buzz member model pins; every member uses the shared V2 model.")
        return 0
    for member, model in sorted(pins.items()):
        print(f"{member}\t{model}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="aidevops buzz model-pin",
        description="Pin one Buzz remote-interactive member to an exact provider/model (OpenCode V2).",
    )
    commands = parser.add_subparsers(dest="command", required=True)
    get = commands.add_parser("get", help="print a member's pin, or nothing")
    get.add_argument("--member", required=True)
    get.set_defaults(handler=command_get)
    pin = commands.add_parser("set", help="pin a member to provider/model")
    pin.add_argument("--member", required=True)
    pin.add_argument("--model", required=True)
    pin.set_defaults(handler=command_set)
    unset = commands.add_parser("unset", help="remove a member's pin")
    unset.add_argument("--member", required=True)
    unset.set_defaults(handler=command_unset)
    listing = commands.add_parser("list", help="list pins")
    listing.add_argument("--json", action="store_true")
    listing.set_defaults(handler=command_list)
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    try:
        return args.handler(args)
    except PinError as error:
        print(f"aidevops buzz model-pin: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
