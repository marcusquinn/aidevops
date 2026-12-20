# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Shared report model and format detection/safetensors/pickle helpers."""

from __future__ import annotations

import hashlib
import json
import re
import struct
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

DEFAULT_MAX_HEADER_BYTES = 4 * 1024 * 1024
MAX_CHAT_TEMPLATE_BYTES = 64 * 1024
MAX_ZIP_ENTRIES = 50_000
PICKLE_EXTENSIONS = {".pkl", ".pickle", ".pt", ".pth", ".bin", ".ckpt"}

# Suspicious Jinja2 / Python sandbox-escape patterns in chat templates.
SUSPICIOUS_TEMPLATE_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("dunder_class_access", re.compile(r"__(?:class|mro|bases|subclasses|globals|builtins|import|init|getattribute)__")),
    ("jinja_gadget_access", re.compile(r"\b(?:cycler|joiner|namespace|lipsum)\s*\.\s*(?:__init__|__globals__)")),
    ("os_or_subprocess_call", re.compile(r"\b(?:os\s*\.\s*(?:system|popen|exec\w*|spawn\w*)|subprocess\s*\.)")),
    ("python_eval_exec", re.compile(r"\b(?:eval|exec|compile|__import__)\s*\(")),
]


@dataclass
class CheckState:
    """Accumulated static inspection findings, coverage, and skipped checks."""

    findings: list[dict[str, str]] = field(default_factory=list)
    coverage: list[str] = field(default_factory=list)
    skipped: list[str] = field(default_factory=list)

    def add_finding(self, finding_id: str, severity: str, message: str, evidence: str = "") -> None:
        entry = {"id": finding_id, "severity": severity, "message": message}
        if evidence:
            entry["evidence"] = evidence[:240]
        self.findings.append(entry)


def compute_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def inspect_template_text(
    text: str,
    source_label: str,
    finding_prefix: str,
    state: CheckState,
) -> None:
    byte_len = len(text.encode("utf-8", errors="replace"))
    if byte_len > MAX_CHAT_TEMPLATE_BYTES:
        state.add_finding(
            f"{finding_prefix}_oversized_chat_template",
            "medium",
            f"{source_label} exceeds {MAX_CHAT_TEMPLATE_BYTES} bytes",
            f"bytes={byte_len}",
        )
    for pattern_name, pattern in SUSPICIOUS_TEMPLATE_PATTERNS:
        match = pattern.search(text)
        if match:
            state.add_finding(
                f"{finding_prefix}_suspicious_chat_template",
                "high",
                f"Suspicious template expression ({pattern_name}) in {source_label}",
                match.group(0),
            )


def _read_safetensors_header(path: Path, max_header_bytes: int, state: CheckState) -> bytes | None:
    file_size = path.stat().st_size
    if file_size < 8:
        state.skipped.append("safetensors_truncated_header_length")
        return None
    with path.open("rb") as handle:
        (header_len,) = struct.unpack("<Q", handle.read(8))
        if header_len == 0 or header_len > file_size - 8:
            state.add_finding(
                "safetensors_invalid_header_length",
                "high",
                "Safetensors header length is invalid for file size",
                f"header_len={header_len} file_size={file_size}",
            )
            return None
        if header_len > max_header_bytes:
            state.skipped.append(f"safetensors_header_cap_exceeded:{header_len}")
            return None
        return handle.read(header_len)


def check_safetensors(path: Path, max_header_bytes: int, state: CheckState) -> None:
    try:
        raw_header = _read_safetensors_header(path, max_header_bytes, state)
        if raw_header is None:
            return
        parsed: Any = json.loads(raw_header.decode("utf-8"))
        if not isinstance(parsed, dict):
            state.add_finding(
                "safetensors_invalid_header_json",
                "high",
                "Safetensors header JSON is not an object",
            )
            return
        state.coverage.append("safetensors_header")
        metadata = parsed.get("__metadata__")
        if isinstance(metadata, dict):
            for key, value in metadata.items():
                if isinstance(value, str) and ("template" in str(key).lower() or "{{" in value or "{%" in value):
                    inspect_template_text(value, f"safetensors:__metadata__.{key}", "safetensors", state)
            state.coverage.append("safetensors_metadata")
    except (json.JSONDecodeError, UnicodeDecodeError, struct.error, OSError) as exc:
        state.skipped.append(f"safetensors_parse_error:{exc}")


def _looks_like_pickle(leading: bytes) -> bool:
    return len(leading) >= 2 and leading[0] == 0x80 and 2 <= leading[1] <= 5


def _zip_contains_pickle(path: Path) -> bool:
    try:
        with zipfile.ZipFile(path, "r") as zf:
            names = zf.namelist()
            if len(names) > MAX_ZIP_ENTRIES:
                return False
            return any(
                lower.endswith((".pkl", ".pickle", "/data.pkl")) or lower == "data.pkl"
                for lower in (name.lower() for name in names)
            )
    except (zipfile.BadZipFile, OSError):
        return False


def detect_format(path: Path) -> str:
    suffix = path.suffix.lower()
    detected = "unknown"
    try:
        with path.open("rb") as handle:
            leading = handle.read(16)
    except OSError:
        return "unreadable"

    if leading.startswith(b"GGUF"):
        detected = "gguf"
    elif suffix == ".safetensors":
        detected = "safetensors"
    elif _looks_like_pickle(leading):
        detected = "pickle"
    elif leading.startswith(b"PK\x03\x04") and _zip_contains_pickle(path):
        detected = "pytorch_zip_pickle"
    elif suffix == ".gguf":
        detected = "gguf"
    elif suffix in PICKLE_EXTENSIONS:
        detected = "pickle_extension"
    return detected
