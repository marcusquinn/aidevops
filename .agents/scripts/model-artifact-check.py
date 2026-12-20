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
import json
import os
import re
import sys
from pathlib import Path
from typing import Any

from _model_artifact_formats import (
    DEFAULT_MAX_HEADER_BYTES,
    CheckState,
    check_safetensors,
    compute_sha256,
    detect_format,
)
from _model_artifact_gguf import check_gguf
from _model_artifact_metadata import (
    check_config_json,
    check_repo_metadata,
    check_tokenizer_config_json,
)

SCHEMA_VERSION = "aidevops.model-artifact-check/v1"
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
PICKLE_FORMATS = {"pickle", "pytorch_zip_pickle", "pickle_extension"}


def decide(state: CheckState) -> str:
    if any(f["severity"] == "high" for f in state.findings):
        return "block"
    if state.skipped or not state.coverage:
        return "insufficient"
    return "warn" if state.findings else "clean"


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


def _verify_sha256(
    computed_sha256: str,
    expected_sha256: str,
    require_sha256: bool,
    state: CheckState,
) -> None:
    if not expected_sha256:
        if require_sha256:
            state.skipped.append("sha256_missing_expected")
        return
    if not SHA256_RE.match(expected_sha256):
        state.add_finding(
            "sha256_invalid_expected",
            "high",
            "Expected SHA-256 is not a valid 64-character hex digest",
            expected_sha256,
        )
    elif computed_sha256.lower() != expected_sha256.lower():
        state.add_finding(
            "sha256_mismatch",
            "high",
            "Downloaded artifact SHA-256 does not match expected digest",
            f"expected={expected_sha256.lower()} actual={computed_sha256}",
        )
    else:
        state.coverage.append("sha256")


def _inspect_artifact_body(
    target: Path,
    artifact_format: str,
    max_bytes: int,
    state: CheckState,
) -> None:
    if artifact_format == "gguf":
        check_gguf(target, max_bytes, state)
    elif artifact_format == "safetensors":
        check_safetensors(target, max_bytes, state)
    elif artifact_format in PICKLE_FORMATS:
        state.add_finding(
            "pickle_artifact_detected",
            "high",
            f"Artifact uses unsafe pickle/PyTorch serialization ({artifact_format}); prefer GGUF or safetensors",
            str(target.name),
        )
        state.coverage.append("pickle_magic")
    else:
        state.skipped.append(f"unsupported_artifact_format:{artifact_format}")


def _emit_report(report: dict[str, Any], json_output: bool) -> None:
    if json_output:
        print(json.dumps(report, indent=2))
        return
    sha_prefix = str(report["sha256"])[:16]
    print(f"Decision: {report['decision']} (format={report['format']}, sha256={sha_prefix}...)")
    for item in report["findings"]:
        print(f"  [{item['severity'].upper()}] {item['id']}: {item['message']}")
    for item in report["skipped"]:
        print(f"  [SKIPPED] {item}")


def _exit_code_for_decision(decision: str) -> int:
    return {"block": 2, "insufficient": 3}.get(decision, 0)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    target = Path(args.target)
    state = CheckState()

    if not target.exists() or not target.is_file() or target.is_symlink():
        state.add_finding("target_not_regular_file", "high", f"Target is not a regular file: {target}")
        report: dict[str, Any] = {
            "schema": SCHEMA_VERSION,
            "target": str(target),
            "format": "invalid",
            "sha256": "",
            "decision": "block",
            "findings": state.findings,
            "coverage": state.coverage,
            "skipped": state.skipped,
        }
        _emit_report(report, args.json_output)
        return 2

    artifact_format = detect_format(target)
    computed_sha256 = compute_sha256(target)
    _verify_sha256(computed_sha256, args.expected_sha256, args.require_sha256, state)
    _inspect_artifact_body(target, artifact_format, max(1024, args.max_header_bytes), state)

    if args.config_json:
        check_config_json(Path(args.config_json), state)
    if args.tokenizer_config:
        check_tokenizer_config_json(Path(args.tokenizer_config), state)
    if args.repo_metadata:
        check_repo_metadata(Path(args.repo_metadata), artifact_format, state)

    decision = decide(state)
    report = {
        "schema": SCHEMA_VERSION,
        "target": os.fspath(target),
        "format": artifact_format,
        "sha256": computed_sha256,
        "decision": decision,
        "findings": state.findings,
        "coverage": state.coverage,
        "skipped": state.skipped,
    }
    _emit_report(report, args.json_output)
    return _exit_code_for_decision(decision)


if __name__ == "__main__":
    raise SystemExit(main())
