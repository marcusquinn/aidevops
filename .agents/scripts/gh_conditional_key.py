#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Canonical cache-key normalization for governed conditional GETs (GH#42257)."""

from __future__ import annotations

from gh_native_response import BOOL_FLAGS, VALUE_FLAGS

_METHOD_OPTIONS = {"-X", "--method"}


def _consume_cache_arg(args: list[str], index: int, endpoint_seen: bool) -> tuple[list[str], int, bool]:
    arg = args[index]
    option, sep, value = arg.partition("=")
    if option in VALUE_FLAGS:
        step = 1 if sep or index + 1 >= len(args) else 2
        val = value if sep else (args[index + 1] if step == 2 else "")
        omitted = option in _METHOD_OPTIONS and val.upper() == "GET"
        return ([] if omitted else args[index:index + step]), index + step, endpoint_seen
    if arg.startswith("-X") and len(arg) > 2:
        return ([] if arg[2:].upper() == "GET" else [arg]), index + 1, endpoint_seen
    if arg in BOOL_FLAGS or arg.startswith("-") or endpoint_seen:
        return [arg], index + 1, endpoint_seen
    return [arg.lstrip("/")], index + 1, True


def canonical_cache_args(args: list[str]) -> list[str]:
    """Normalize equivalent GET argv spellings without altering native gh argv."""
    if args[:1] != ["api"]:
        return args
    result, index, endpoint_seen = ["api"], 1, False
    while index < len(args):
        chunk, index, endpoint_seen = _consume_cache_arg(args, index, endpoint_seen)
        result.extend(chunk)
    return result
