# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only Hugging Face metadata/config checkers for model-artifact-check.py."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from _model_artifact_formats import (
    DEFAULT_MAX_HEADER_BYTES,
    PICKLE_EXTENSIONS,
    CheckState,
    inspect_template_text,
)


def _load_json_object(
    path: Path,
    skip_prefix: str,
    state: CheckState,
    require_exists: bool,
) -> dict[str, Any] | None:
    if not path.is_file() or path.is_symlink():
        if require_exists:
            state.skipped.append(f"{skip_prefix}_unreadable")
        return None
    try:
        if path.stat().st_size > DEFAULT_MAX_HEADER_BYTES:
            state.skipped.append(f"{skip_prefix}_exceeds_cap")
            return None
        data: Any = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
        state.skipped.append(f"{skip_prefix}_parse_error:{exc}")
        return None
    if not isinstance(data, dict):
        state.skipped.append(f"{skip_prefix}_not_object")
        return None
    return data


def check_config_json(config_path: Path, state: CheckState) -> None:
    data = _load_json_object(config_path, "config_json", state, require_exists=False)
    if data is None:
        return
    state.coverage.append("hf_config_json")
    if data.get("auto_map"):
        state.add_finding(
            "hf_config_auto_map",
            "high",
            "config.json declares auto_map (requires trust_remote_code custom Python execution)",
            json.dumps(data.get("auto_map"), sort_keys=True),
        )


def check_tokenizer_config_json(tok_path: Path, state: CheckState) -> None:
    data = _load_json_object(tok_path, "tokenizer_config", state, require_exists=False)
    if data is None:
        return
    state.coverage.append("hf_tokenizer_config")
    tmpl = data.get("chat_template")
    if isinstance(tmpl, str):
        inspect_template_text(tmpl, "tokenizer_config.json:chat_template", "tokenizer", state)
    elif isinstance(tmpl, list):
        for entry in tmpl:
            if isinstance(entry, dict) and isinstance(entry.get("template"), str):
                inspect_template_text(
                    entry["template"],
                    f"tokenizer_config.json:chat_template[{entry.get('name', 'unnamed')}]",
                    "tokenizer",
                    state,
                )


def _collect_repo_siblings(siblings: Any) -> tuple[list[str], list[str]]:
    py_files: list[str] = []
    pickle_files: list[str] = []
    if not isinstance(siblings, list):
        return py_files, pickle_files
    for item in siblings:
        rfilename = item.get("rfilename") if isinstance(item, dict) else None
        if not isinstance(rfilename, str):
            continue
        lower = rfilename.lower()
        if lower.endswith(".py"):
            py_files.append(rfilename)
        elif any(lower.endswith(ext) for ext in PICKLE_EXTENSIONS):
            pickle_files.append(rfilename)
    return py_files, pickle_files


def check_repo_metadata(meta_path: Path, target_format: str, state: CheckState) -> None:
    data = _load_json_object(meta_path, "repo_metadata", state, require_exists=True)
    if data is None:
        return
    state.coverage.append("hf_repo_metadata")
    py_files, pickle_files = _collect_repo_siblings(data.get("siblings"))
    if py_files:
        state.add_finding(
            "hf_repo_python_files",
            "medium",
            "Hugging Face repository contains Python files (review before enabling trust_remote_code)",
            ", ".join(sorted(py_files)[:5]),
        )
    if pickle_files and target_format != "gguf":
        state.add_finding(
            "hf_repo_pickle_siblings",
            "medium",
            "Hugging Face repository contains pickle/PyTorch weight files",
            ", ".join(sorted(pickle_files)[:5]),
        )
