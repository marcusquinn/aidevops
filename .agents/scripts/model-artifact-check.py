#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only, byte-capped static security checker for local model artifacts.

Inspects GGUF metadata headers (including tokenizer.chat_template), safetensors
JSON headers, pickle/PyTorch serialization magic bytes, and optional Hugging
Face repo metadata/config.json without executing or deserializing untrusted
model code. Emits structured JSON with decision/findings/coverage/skipped and
fails closed with `insufficient` whenever required coverage is missing.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import sys
import zipfile
from pathlib import Path
from typing import Any, BinaryIO

SCHEMA_VERSION = "aidevops.model-artifact-check/v1"
DEFAULT_MAX_HEADER_BYTES = 4 * 1024 * 1024
MAX_CHAT_TEMPLATE_BYTES = 64 * 1024
MAX_GGUF_KV_COUNT = 100_000
MAX_GGUF_ARRAY_ITEMS = 1_000_000
MAX_ZIP_ENTRIES = 50_000
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")

# Suspicious Jinja2 / Python sandbox-escape patterns in chat templates.
SUSPICIOUS_TEMPLATE_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("dunder_class_access", re.compile(r"__(?:class|mro|bases|subclasses|globals|builtins|import|init|getattribute)__")),
    ("jinja_gadget_access", re.compile(r"\b(?:cycler|joiner|namespace|lipsum)\s*\.\s*(?:__init__|__globals__)")),
    ("os_or_subprocess_call", re.compile(r"\b(?:os\s*\.\s*(?:system|popen|exec\w*|spawn\w*)|subprocess\s*\.)")),
    ("python_eval_exec", re.compile(r"\b(?:eval|exec|compile|__import__)\s*\(")),
]

# GGUF scalar type byte widths (GGUF v2/v3 spec).
GGUF_SCALAR_SIZES: dict[int, int] = {
    0: 1,  # UINT8
    1: 1,  # INT8
    2: 2,  # UINT16
    3: 2,  # INT16
    4: 4,  # UINT32
    5: 4,  # INT32
    6: 4,  # FLOAT32
    7: 1,  # BOOL
    10: 8,  # UINT64
    11: 8,  # INT64
    12: 8,  # FLOAT64
}
GGUF_TYPE_STRING = 8
GGUF_TYPE_ARRAY = 9

PICKLE_EXTENSIONS = {".pkl", ".pickle", ".pt", ".pth", ".bin", ".ckpt"}


class HeaderCapExceeded(Exception):
    """Raised when static header parsing exceeds the configured byte budget."""


class HeaderFormatError(Exception):
    """Raised when a binary artifact header is truncated or malformed."""


class BoundedReader:
    """Read-only file wrapper enforcing a strict upper bound on bytes read."""

    def __init__(self, handle: BinaryIO, limit: int) -> None:
        self._handle = handle
        self._limit = limit
        self.bytes_read = 0

    def read_exact(self, size: int) -> bytes:
        if size < 0:
            raise HeaderFormatError("negative read length")
        if self.bytes_read + size > self._limit:
            raise HeaderCapExceeded(f"header exceeds {self._limit} byte cap")
        data = self._handle.read(size)
        self.bytes_read += len(data)
        if len(data) < size:
            raise HeaderFormatError("unexpected EOF in header")
        return data

    def skip_exact(self, size: int) -> None:
        if size < 0:
            raise HeaderFormatError("negative skip length")
        if self.bytes_read + size > self._limit:
            raise HeaderCapExceeded(f"header exceeds {self._limit} byte cap")
        remaining = size
        while remaining > 0:
            chunk = self._handle.read(min(remaining, 65536))
            if not chunk:
                raise HeaderFormatError("unexpected EOF while skipping header value")
            self.bytes_read += len(chunk)
            remaining -= len(chunk)


def add_finding(
    findings: list[dict[str, str]],
    finding_id: str,
    severity: str,
    message: str,
    evidence: str = "",
) -> None:
    entry = {"id": finding_id, "severity": severity, "message": message}
    if evidence:
        entry["evidence"] = evidence[:240]
    findings.append(entry)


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
    findings: list[dict[str, str]],
) -> None:
    if len(text.encode("utf-8", errors="replace")) > MAX_CHAT_TEMPLATE_BYTES:
        add_finding(
            findings,
            f"{finding_prefix}_oversized_chat_template",
            "medium",
            f"{source_label} exceeds {MAX_CHAT_TEMPLATE_BYTES} bytes",
            f"bytes={len(text.encode('utf-8', errors='replace'))}",
        )
    for pattern_name, pattern in SUSPICIOUS_TEMPLATE_PATTERNS:
        match = pattern.search(text)
        if match:
            add_finding(
                findings,
                f"{finding_prefix}_suspicious_chat_template",
                "high",
                f"Suspicious template expression ({pattern_name}) in {source_label}",
                match.group(0),
            )


def _gguf_read_string(reader: BoundedReader) -> str:
    (length,) = struct.unpack("<Q", reader.read_exact(8))
    raw = reader.read_exact(length)
    return raw.decode("utf-8", errors="replace")


def _gguf_skip_value(reader: BoundedReader, value_type: int, depth: int = 0) -> None:
    if depth > 4:
        raise HeaderFormatError("nested GGUF array depth exceeded")
    if value_type in GGUF_SCALAR_SIZES:
        reader.skip_exact(GGUF_SCALAR_SIZES[value_type])
        return
    if value_type == GGUF_TYPE_STRING:
        (length,) = struct.unpack("<Q", reader.read_exact(8))
        reader.skip_exact(length)
        return
    if value_type == GGUF_TYPE_ARRAY:
        elem_type, count = struct.unpack("<IQ", reader.read_exact(12))
        if count > MAX_GGUF_ARRAY_ITEMS:
            raise HeaderCapExceeded(f"GGUF array length {count} exceeds safety cap")
        if elem_type in GGUF_SCALAR_SIZES:
            reader.skip_exact(GGUF_SCALAR_SIZES[elem_type] * count)
            return
        for _ in range(count):
            _gguf_skip_value(reader, elem_type, depth + 1)
        return
    raise HeaderFormatError(f"unsupported GGUF metadata type {value_type}")


def check_gguf(
    path: Path,
    max_header_bytes: int,
    findings: list[dict[str, str]],
    coverage: list[str],
    skipped: list[str],
) -> None:
    try:
        with path.open("rb") as handle:
            reader = BoundedReader(handle, max_header_bytes)
            magic = reader.read_exact(4)
            if magic != b"GGUF":
                skipped.append("gguf_invalid_magic")
                return
            (version,) = struct.unpack("<I", reader.read_exact(4))
            if version not in (2, 3):
                skipped.append(f"gguf_unsupported_version:{version}")
                return
            _tensor_count, kv_count = struct.unpack("<QQ", reader.read_exact(16))
            if kv_count > MAX_GGUF_KV_COUNT:
                skipped.append(f"gguf_kv_count_exceeds_cap:{kv_count}")
                return
            coverage.append("gguf_header")
            templates_checked = 0
            for _ in range(kv_count):
                key = _gguf_read_string(reader)
                (val_type,) = struct.unpack("<I", reader.read_exact(4))
                if val_type == GGUF_TYPE_STRING and (
                    key == "tokenizer.chat_template" or "chat_template" in key
                ):
                    template_val = _gguf_read_string(reader)
                    templates_checked += 1
                    inspect_template_text(template_val, f"GGUF:{key}", "gguf", findings)
                else:
                    _gguf_skip_value(reader, val_type)
            coverage.append(f"gguf_kv_metadata:{kv_count}")
            coverage.append(f"gguf_chat_templates:{templates_checked}")
    except HeaderCapExceeded as exc:
        skipped.append(f"gguf_header_cap_exceeded:{exc}")
    except (HeaderFormatError, struct.error, OSError) as exc:
        skipped.append(f"gguf_parse_error:{exc}")


def check_safetensors(
    path: Path,
    max_header_bytes: int,
    findings: list[dict[str, str]],
    coverage: list[str],
    skipped: list[str],
) -> None:
    try:
        file_size = path.stat().st_size
        if file_size < 8:
            skipped.append("safetensors_truncated_header_length")
            return
        with path.open("rb") as handle:
            (header_len,) = struct.unpack("<Q", handle.read(8))
            if header_len == 0 or header_len > file_size - 8:
                add_finding(
                    findings,
                    "safetensors_invalid_header_length",
                    "high",
                    "Safetensors header length is invalid for file size",
                    f"header_len={header_len} file_size={file_size}",
                )
                return
            if header_len > max_header_bytes:
                skipped.append(f"safetensors_header_cap_exceeded:{header_len}")
                return
            raw_header = handle.read(header_len)
        parsed: Any = json.loads(raw_header.decode("utf-8"))
        if not isinstance(parsed, dict):
            add_finding(
                findings,
                "safetensors_invalid_header_json",
                "high",
                "Safetensors header JSON is not an object",
            )
            return
        coverage.append("safetensors_header")
        metadata = parsed.get("__metadata__")
        if isinstance(metadata, dict):
            for key, value in metadata.items():
                if isinstance(value, str) and ("template" in str(key).lower() or "{{" in value or "{%" in value):
                    inspect_template_text(value, f"safetensors:__metadata__.{key}", "safetensors", findings)
            coverage.append("safetensors_metadata")
    except (json.JSONDecodeError, UnicodeDecodeError, struct.error, OSError) as exc:
        skipped.append(f"safetensors_parse_error:{exc}")


def _looks_like_pickle(leading: bytes) -> bool:
    if len(leading) >= 2 and leading[0] == 0x80 and 2 <= leading[1] <= 5:
        return True
    return False


def _zip_contains_pickle(path: Path) -> tuple[bool, str]:
    try:
        with zipfile.ZipFile(path, "r") as zf:
            names = zf.namelist()
            if len(names) > MAX_ZIP_ENTRIES:
                return False, "zip_entry_cap_exceeded"
            for name in names:
                lower = name.lower()
                if lower.endswith(".pkl") or lower.endswith(".pickle") or lower.endswith("/data.pkl") or lower == "data.pkl":
                    return True, name
            return False, ""
    except (zipfile.BadZipFile, OSError):
        return False, "zip_unreadable"


def detect_format(path: Path) -> str:
    suffix = path.suffix.lower()
    try:
        with path.open("rb") as handle:
            leading = handle.read(16)
    except OSError:
        return "unreadable"
    if leading.startswith(b"GGUF"):
        return "gguf"
    if suffix == ".safetensors":
        return "safetensors"
    if _looks_like_pickle(leading):
        return "pickle"
    if leading.startswith(b"PK\x03\x04"):
        has_pkl, _detail = _zip_contains_pickle(path)
        if has_pkl:
            return "pytorch_zip_pickle"
    if suffix == ".gguf":
        return "gguf"
    if suffix in PICKLE_EXTENSIONS:
        return "pickle_extension"
    return "unknown"


def check_config_json(
    config_path: Path,
    findings: list[dict[str, str]],
    coverage: list[str],
    skipped: list[str],
) -> None:
    if not config_path.is_file() or config_path.is_symlink():
        return
    try:
        if config_path.stat().st_size > DEFAULT_MAX_HEADER_BYTES:
            skipped.append("config_json_exceeds_cap")
            return
        data = json.loads(config_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
        skipped.append(f"config_json_parse_error:{exc}")
        return
    coverage.append("hf_config_json")
    if isinstance(data, dict) and data.get("auto_map"):
        add_finding(
            findings,
            "hf_config_auto_map",
            "high",
            "config.json declares auto_map (requires trust_remote_code custom Python execution)",
            json.dumps(data.get("auto_map"), sort_keys=True),
        )


def check_tokenizer_config_json(
    tok_path: Path,
    findings: list[dict[str, str]],
    coverage: list[str],
    skipped: list[str],
) -> None:
    if not tok_path.is_file() or tok_path.is_symlink():
        return
    try:
        if tok_path.stat().st_size > DEFAULT_MAX_HEADER_BYTES:
            skipped.append("tokenizer_config_exceeds_cap")
            return
        data = json.loads(tok_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
        skipped.append(f"tokenizer_config_parse_error:{exc}")
        return
    coverage.append("hf_tokenizer_config")
    if isinstance(data, dict):
        tmpl = data.get("chat_template")
        if isinstance(tmpl, str):
            inspect_template_text(tmpl, "tokenizer_config.json:chat_template", "tokenizer", findings)
        elif isinstance(tmpl, list):
            for entry in tmpl:
                if isinstance(entry, dict) and isinstance(entry.get("template"), str):
                    inspect_template_text(
                        entry["template"],
                        f"tokenizer_config.json:chat_template[{entry.get('name', 'unnamed')}]",
                        "tokenizer",
                        findings,
                    )


def check_repo_metadata(
    meta_path: Path,
    target_format: str,
    findings: list[dict[str, str]],
    coverage: list[str],
    skipped: list[str],
) -> None:
    if not meta_path.is_file() or meta_path.is_symlink():
        skipped.append("repo_metadata_unreadable")
        return
    try:
        if meta_path.stat().st_size > DEFAULT_MAX_HEADER_BYTES:
            skipped.append("repo_metadata_exceeds_cap")
            return
        data = json.loads(meta_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
        skipped.append(f"repo_metadata_parse_error:{exc}")
        return
    if not isinstance(data, dict):
        skipped.append("repo_metadata_not_object")
        return
    coverage.append("hf_repo_metadata")
    siblings = data.get("siblings")
    if isinstance(siblings, list):
        py_files: list[str] = []
        pickle_files: list[str] = []
        for item in siblings:
            if not isinstance(item, dict):
                continue
            rfilename = item.get("rfilename")
            if not isinstance(rfilename, str):
                continue
            lower = rfilename.lower()
            if lower.endswith(".py"):
                py_files.append(rfilename)
            elif any(lower.endswith(ext) for ext in PICKLE_EXTENSIONS):
                pickle_files.append(rfilename)
        if py_files:
            add_finding(
                findings,
                "hf_repo_python_files",
                "medium",
                "Hugging Face repository contains Python files (review before enabling trust_remote_code)",
                ", ".join(sorted(py_files)[:5]),
            )
        if pickle_files and target_format != "gguf":
            add_finding(
                findings,
                "hf_repo_pickle_siblings",
                "medium",
                "Hugging Face repository contains pickle/PyTorch weight files",
                ", ".join(sorted(pickle_files)[:5]),
            )


def decide(findings: list[dict[str, str]], coverage: list[str], skipped: list[str]) -> str:
    if any(f["severity"] == "high" for f in findings):
        return "block"
    if skipped or not coverage:
        return "insufficient"
    if findings:
        return "warn"
    return "clean"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Static, read-only, byte-capped security checker for local model artifacts."
    )
    parser.add_argument("target", help="Path to the model artifact file (GGUF, safetensors, etc.)")
    parser.add_argument("--expected-sha256", default="", help="Expected 64-hex SHA-256 digest to verify")
    parser.add_argument("--require-sha256", action="store_true", help="Mark insufficient if --expected-sha256 is empty")
    parser.add_argument("--repo-metadata", default="", help="Optional path to HF Hub model metadata JSON")
    parser.add_argument("--config-json", default="", help="Optional path to model config.json")
    parser.add_argument("--tokenizer-config", default="", help="Optional path to tokenizer_config.json")
    parser.add_argument("--max-header-bytes", type=int, default=DEFAULT_MAX_HEADER_BYTES, help="Max header bytes to read")
    parser.add_argument("--json", action="store_true", dest="json_output", help="Emit structured JSON report")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    target = Path(args.target)
    findings: list[dict[str, str]] = []
    coverage: list[str] = []
    skipped: list[str] = []

    if not target.exists() or not target.is_file() or target.is_symlink():
        add_finding(findings, "target_not_regular_file", "high", f"Target is not a regular file: {target}")
        report = {
            "schema": SCHEMA_VERSION,
            "target": str(target),
            "format": "invalid",
            "sha256": "",
            "decision": "block",
            "findings": findings,
            "coverage": coverage,
            "skipped": skipped,
        }
        print(json.dumps(report, indent=2) if args.json_output else f"BLOCK: {findings[0]['message']}")
        return 2

    max_bytes = max(1024, args.max_header_bytes)
    artifact_format = detect_format(target)
    computed_sha256 = compute_sha256(target)

    if args.expected_sha256:
        if not SHA256_RE.match(args.expected_sha256):
            add_finding(
                findings,
                "sha256_invalid_expected",
                "high",
                "Expected SHA-256 is not a valid 64-character hex digest",
                args.expected_sha256,
            )
        elif computed_sha256.lower() != args.expected_sha256.lower():
            add_finding(
                findings,
                "sha256_mismatch",
                "high",
                "Downloaded artifact SHA-256 does not match expected digest",
                f"expected={args.expected_sha256.lower()} actual={computed_sha256}",
            )
        else:
            coverage.append("sha256")
    elif args.require_sha256:
        skipped.append("sha256_missing_expected")

    if artifact_format == "gguf":
        check_gguf(target, max_bytes, findings, coverage, skipped)
    elif artifact_format == "safetensors":
        check_safetensors(target, max_bytes, findings, coverage, skipped)
    elif artifact_format in ("pickle", "pytorch_zip_pickle", "pickle_extension"):
        add_finding(
            findings,
            "pickle_artifact_detected",
            "high",
            f"Artifact uses unsafe pickle/PyTorch serialization ({artifact_format}); prefer GGUF or safetensors",
            str(target.name),
        )
        coverage.append("pickle_magic")
    else:
        skipped.append(f"unsupported_artifact_format:{artifact_format}")

    if args.config_json:
        check_config_json(Path(args.config_json), findings, coverage, skipped)
    if args.tokenizer_config:
        check_tokenizer_config_json(Path(args.tokenizer_config), findings, coverage, skipped)
    if args.repo_metadata:
        check_repo_metadata(Path(args.repo_metadata), artifact_format, findings, coverage, skipped)

    decision = decide(findings, coverage, skipped)
    report = {
        "schema": SCHEMA_VERSION,
        "target": os.fspath(target),
        "format": artifact_format,
        "sha256": computed_sha256,
        "decision": decision,
        "findings": findings,
        "coverage": coverage,
        "skipped": skipped,
    }
    if args.json_output:
        print(json.dumps(report, indent=2))
    else:
        print(f"Decision: {decision} (format={artifact_format}, sha256={computed_sha256[:16]}...)")
        for item in findings:
            print(f"  [{item['severity'].upper()}] {item['id']}: {item['message']}")
        for item in skipped:
            print(f"  [SKIPPED] {item}")

    if decision == "block":
        return 2
    if decision == "insufficient":
        return 3
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
