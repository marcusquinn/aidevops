# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Error-pattern compression helpers for session-miner."""

import re
from collections import Counter, defaultdict
from typing import Any, Iterable


_SEVERITY_RANK = {
    "command_policy": "high",
    "permission": "high",
    "not_read_first": "high",
    "edit_stale_read": "medium",
    "edit_mismatch": "medium",
    "edit_multiple": "medium",
    "workdir_not_found": "medium",
    "file_not_found": "medium",
    "timeout": "low",
    "exit_code": "low",
    "other": "low",
}

_COMMAND_POLICY_RULE_RE = re.compile(
    r"BLOCKED\s+by\s+shared\s+command\s+policy\s*\([^,)]+,\s*([^)]+)\)(?::\s*([^\n]+))?",
    re.IGNORECASE,
)


def extract_command_policy_subkey(error_text: str) -> str:
    """Return a concise `<rule_id>: <reason>` key for shared command policy errors."""
    match = _COMMAND_POLICY_RULE_RE.search(error_text or "")
    if match is None:
        return ""
    rule_id = " ".join(match.group(1).split())
    reason = " ".join((match.group(2) or "").split())[:100]
    return f"{rule_id}: {reason}" if reason else rule_id


def _record_recovery(recovery: Any, recoveries: list[str]) -> None:
    """Append a normalized recovery description when not already recorded."""
    if not recovery:
        return
    recovery_desc = f"{recovery.get('tool', '')}: {recovery.get('approach', '')}"
    if recovery_desc not in recoveries:
        recoveries.append(recovery_desc)


def _accumulate_error_record(record: dict[str, Any], state: dict[str, Any]) -> None:
    """Accumulate one error record into the aggregation state."""
    tool = record.get("tool", "unknown")
    cat = record.get("error_category", "other")
    key = f"{tool}:{cat}"

    state["counts"][key] += 1
    state["models"][key].add(record.get("model") or "unknown")

    if cat == "command_policy":
        subkey = extract_command_policy_subkey(record.get("error_text", ""))
        if subkey:
            state["sub_counts"][key][subkey] += 1

    examples = state["examples"][key]
    if len(examples) < 3:
        user_resp = record.get("user_response")
        examples.append({
            "error": record.get("error_text", "")[:200],
            "input": record.get("tool_input_summary", ""),
            "user_response": user_resp[:200] if user_resp else None,
        })

    _record_recovery(record.get("recovery"), state["recoveries"][key])


def _build_error_patterns(
    pattern_counts: Counter,
    pattern_examples: dict[str, list[dict[str, Any]]],
    recovery_patterns: dict[str, list[str]],
    pattern_models: dict[str, set[str]],
    pattern_sub_counts: Any = None,
) -> list[dict[str, Any]]:
    """Build ranked error-pattern summaries from aggregated counters."""
    error_patterns = []
    for key, count in pattern_counts.most_common():
        tool, cat = key.split(":", 1)
        models = sorted(pattern_models.get(key, set()))
        model_count = len(models)
        entry: dict[str, Any] = {
            "tool": tool,
            "error_category": cat,
            "count": count,
            "models": models,
            "model_count": model_count,
            "cross_model": model_count >= 2,
            "severity": _SEVERITY_RANK.get(cat, "low"),
            "examples": pattern_examples[key],
            "recovery_patterns": recovery_patterns.get(key, [])[:3],
        }
        sub_counts = pattern_sub_counts.get(key) if pattern_sub_counts is not None else None
        if sub_counts:
            entry["rule_breakdown"] = [
                {"rule": rule, "count": sub_count}
                for rule, sub_count in sub_counts.most_common(10)
            ]
        error_patterns.append(entry)
    return error_patterns


def compress_error_records(records: Iterable[dict[str, Any]]) -> dict[str, Any]:
    """Compress error chunk records into ranked pattern summaries."""
    state: dict[str, Any] = {
        "counts": Counter(),
        "examples": defaultdict(list),
        "recoveries": defaultdict(list),
        "models": defaultdict(set),
        "sub_counts": defaultdict(Counter),
    }
    for record in records:
        _accumulate_error_record(record, state)

    return {
        "patterns": _build_error_patterns(
            state["counts"],
            state["examples"],
            state["recoveries"],
            state["models"],
            state["sub_counts"],
        )
    }
