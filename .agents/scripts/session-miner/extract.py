#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""
Session Miner — Phase 1: Extract high-signal data from coding assistant sessions.

Extracts four categories of learning signal from local session history:
1. User steerage: corrections, preferences, guidance, workflow patterns
2. Model errors: tool failures with surrounding context (what failed, what fixed it)
3. Git correlation: cross-references sessions with git commit outcomes
4. Instruction candidates: persistent guidance/corrections that should be saved to
   instruction files (AGENTS.md, build.txt, style guides)

Extraction runs over a harness-agnostic normalized session stream (see
``harness_schema.py``) produced by pluggable per-harness readers (``readers/``):
OpenCode SQLite, Antigravity App/CLI transcripts and Claude Code JSONL. All
sources are opened read-only.

All data stays local. Output goes to ~/.aidevops/.agent-workspace/work/session-miner/

Usage:
    python3 extract.py                    # Extract from default OpenCode DB
    python3 extract.py --db /path/to.db   # Custom OpenCode DB path
    python3 extract.py --harness antigravity          # Antigravity App + CLI (default roots)
    python3 extract.py --harness claude-code          # Claude Code ~/.claude/projects
    python3 extract.py --harness claude-code --source /path/to/projects
    python3 extract.py --format jsonl     # JSONL output (default: chunks)
    python3 extract.py --limit 100        # Limit records extracted per category
    python3 extract.py --no-git           # Skip git correlation extraction
    python3 extract.py --harness H --since-ms N --probe   # exit 0 changed, 3 unchanged, 4 absent
"""

import argparse
import json
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path
from typing import Iterator, Optional

from extract_chunking import ChunkConfig, build_chunks
from extract_error_stats import ErrorStatsCollector
from extract_errors import ErrorCollector
from extract_git import GitCorrelationCollector
from extract_instructions import (
    INSTRUCTION_REDACTION_PLACEHOLDER as INSTRUCTION_REDACTION_PLACEHOLDER,
    INSTRUCTION_SECRET_ADJACENT_PATTERN as INSTRUCTION_SECRET_ADJACENT_PATTERN,
    INSTRUCTION_SIGNAL_PATTERNS as INSTRUCTION_SIGNAL_PATTERNS,
    TASK_SPECIFIC_DISQUALIFIERS as TASK_SPECIFIC_DISQUALIFIERS,
    InstructionCollector,
    _build_instruction_candidate_record as _build_instruction_candidate_record,
    _extract_message_instruction_candidates as _extract_message_instruction_candidates,
    _infer_target_file as _infer_target_file,
    _mark_instruction_text_seen as _mark_instruction_text_seen,
    _score_instruction_candidate as _score_instruction_candidate,
    classify_instruction_candidate as classify_instruction_candidate,
    extract_instruction_candidates as extract_instruction_candidates,
    extract_instruction_windows as extract_instruction_windows,
    redact_instruction_candidate_text as redact_instruction_candidate_text,
)
from extract_steerage import STEERAGE_PATTERNS, SteerageCollector
from harness_schema import NormalizedSession, ReadOptions, merge_options
from readers import (
    PROBE_ABSENT,
    PROBE_CHANGED,
    PROBE_UNCHANGED,
    HarnessReader,
    VaultDenied,
    available_harnesses,
    get_reader,
    vault_gate,
)
from readers.opencode_reader import (
    DEFAULT_DB as DEFAULT_DB,
    connect_db as connect_db,
    resolve_managed_history_db as resolve_managed_history_db,
)


# --- Configuration ---

OUTPUT_DIR = Path.home() / ".aidevops/.agent-workspace/work/session-miner"
DEFAULT_HARNESS = "opencode"
PROBE_EXIT_CODES = {PROBE_CHANGED: 0, PROBE_UNCHANGED: 3, PROBE_ABSENT: 4}


def write_output(
    data: list[dict], output_dir: Path, fmt: str = "jsonl",
    extraction_metadata: Optional[dict[str, Optional[int]]] = None,
) -> Path:
    """Write extracted data to output files."""
    output_dir.mkdir(parents=True, exist_ok=True)
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")

    out_path = output_dir / f"extraction_{timestamp}.jsonl"  # default

    if fmt == "jsonl":
        out_path = output_dir / f"extraction_{timestamp}.jsonl"
        with open(out_path, "w", encoding="utf-8") as f:
            for record in data:
                f.write(json.dumps(record, ensure_ascii=False) + "\n")
    elif fmt == "chunks":
        out_path = output_dir / f"chunks_{timestamp}"
        out_path.mkdir(parents=True, exist_ok=True)
        for i, chunk in enumerate(data):
            chunk_path = out_path / f"{chunk.get('chunk_id', f'chunk_{i}')}.json"
            with open(chunk_path, "w", encoding="utf-8") as f:
                json.dump(chunk, f, indent=2, ensure_ascii=False)
        # Also write a manifest
        manifest = {
            "chunk_count": len(data),
            "chunks": [
                {
                    "id": c.get("chunk_id"),
                    "type": c.get("chunk_type"),
                    "category": c.get("category", ""),
                    "records": c.get("record_count", 0),
                }
                for c in data
            ],
            "created": timestamp,
            "extraction_metadata": extraction_metadata or {},
        }
        with open(out_path / "manifest.json", "w", encoding="utf-8") as f:
            json.dump(manifest, f, indent=2)

    return out_path


def _nonnegative_epoch_ms(value: str) -> int:
    """Parse a nonnegative epoch timestamp, rejecting unsafe silent fallbacks."""
    try:
        parsed = int(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("--since-ms must be an integer epoch in milliseconds") from error
    if parsed < 0:
        raise argparse.ArgumentTypeError("--since-ms must be a nonnegative epoch in milliseconds")
    return parsed


def _extraction_metadata(
    since_ms: Optional[int], steerage: list[dict], errors: list[dict],
    instruction_candidates: list[dict], git_correlations: Optional[list[dict]],
) -> dict[str, Optional[int]]:
    """Return an additive run watermark without mutating any scheduler state."""
    timestamps = [
        record["timestamp"] for record in steerage + errors + instruction_candidates
        if record.get("timestamp") is not None
    ]
    if git_correlations:
        timestamps.extend(record["session_end"] for record in git_correlations if record.get("session_end") is not None)
    high_water = max(timestamps) if timestamps else None
    return {
        "window_start_ms": since_ms,
        "window_end_ms": high_water,
        "source_high_water_ms": high_water,
    }


def _parse_args(argv: Optional[list[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Extract learning signals from coding sessions")
    parser.add_argument("--db", type=Path, default=DEFAULT_DB,
                        help=f"Path to an OpenCode session database (default: {DEFAULT_DB})")
    parser.add_argument("--harness", choices=available_harnesses(), default=None,
                        help=f"Harness to read (default: {DEFAULT_HARNESS}; --db selects the OpenCode store)")
    parser.add_argument("--source", type=Path, action="append", default=[],
                        help="Harness source location (repeatable): OpenCode DB, Antigravity root, "
                             "or Claude Code projects directory. Defaults to the harness's own roots")
    parser.add_argument("--probe", action="store_true",
                        help="Only report whether the source has data newer than --since-ms "
                             "(exit 0 changed, 3 unchanged, 4 absent); extracts nothing")
    parser.add_argument("--format", choices=["jsonl", "chunks"], default="chunks",
                        help="Output format (default: chunks)")
    parser.add_argument("--limit", type=int, default=None,
                        help="Limit records extracted per category")
    parser.add_argument("--output", type=Path, default=OUTPUT_DIR,
                        help=f"Output directory (default: {OUTPUT_DIR})")
    parser.add_argument("--no-git", action="store_true",
                        help="Skip git correlation extraction")
    parser.add_argument("--repo-dir", type=str, default=None,
                        help="Only extract sessions whose directory is this repo or a subdirectory")
    parser.add_argument("--since-ms", type=_nonnegative_epoch_ms, default=None,
                        help="Only process records newer than this epoch timestamp in milliseconds")
    return parser.parse_args(argv)


def _gate_history(harness: str, sources: list[Path]) -> list[Path]:
    """Apply the Vault read gate; managed history may relocate the source."""
    if harness == "opencode":
        return [resolve_managed_history_db(sources[0])]
    try:
        managed = vault_gate(harness)
    except VaultDenied as denied:
        print(denied.message, file=sys.stderr)
        sys.exit(denied.returncode)
    # Only the Claude Code JSONL directory can be relocated into the Vault; the
    # helper's path for other runtimes names a different layout.
    if harness == "claude-code" and managed is not None and managed.is_dir():
        return [managed]
    return sources


def _resolve_sources(args: argparse.Namespace, reader: HarnessReader) -> list[Path]:
    if reader.name == "opencode":
        return [args.source[0] if args.source else args.db]
    return list(args.source) or reader.default_sources()


def _session_stream(
    reader: HarnessReader, sources: list[Path], repo_dir: Optional[str],
    since_ms: Optional[int], options: ReadOptions,
) -> Iterator[NormalizedSession]:
    for source in sources:
        yield from reader.iter_sessions(source, repo_dir, since_ms, options)


def _probe(reader: HarnessReader, sources: list[Path], since_ms: Optional[int]) -> int:
    """Report change state across *sources*; absent only when every source is absent."""
    states = [reader.probe(source, since_ms) for source in sources]
    if PROBE_CHANGED in states:
        state = PROBE_CHANGED
    elif PROBE_UNCHANGED in states:
        state = PROBE_UNCHANGED
    else:
        state = PROBE_ABSENT
    print(state)
    return PROBE_EXIT_CODES[state]


def _print_run_header(args: argparse.Namespace, reader: HarnessReader, sources: list[Path]) -> None:
    label = ", ".join(str(source) for source in sources)
    print(f"Session Miner — Extracting from {reader.name}: {label}", file=sys.stderr)
    if reader.name == "opencode":
        if not sources[0].exists():
            print(f"Error: Database not found at {sources[0]}", file=sys.stderr)
            sys.exit(1)
        print(f"  DB size: {sources[0].stat().st_size / 1024 / 1024:.1f} MB", file=sys.stderr)
    if args.repo_dir:
        print(f"  Repo scope: {args.repo_dir}", file=sys.stderr)
    if args.since_ms is not None:
        print(f"  High-water start: {args.since_ms}", file=sys.stderr)


def _write_chunks_or_jsonl(
    args: argparse.Namespace, results: dict, extraction_metadata: dict,
) -> Path:
    steerage, errors = results["steerage"], results["errors"]
    git_correlations, instruction_candidates = results["git"], results["instructions"]
    stats = results["stats"]
    if args.format == "chunks":
        chunk_config = ChunkConfig(
            stats=stats,
            git_correlations=git_correlations,
            instruction_candidates=instruction_candidates,
        )
        chunks = build_chunks(steerage, errors, chunk_config)
        out_path = write_output(
            chunks, args.output, fmt="chunks", extraction_metadata=extraction_metadata,
        )
        print(f"\nOutput: {out_path}/", file=sys.stderr)
        print(f"  {len(chunks)} chunks written", file=sys.stderr)
        print(f"  {len(steerage)} steerage signals", file=sys.stderr)
        print(f"  {len(errors)} error sequences", file=sys.stderr)
        print(f"  {len(instruction_candidates)} instruction candidates", file=sys.stderr)
        if git_correlations is not None:
            productive = sum(1 for c in git_correlations if c["commits_count"] > 0)
            print(f"  {len(git_correlations)} git correlations ({productive} productive)", file=sys.stderr)
        return out_path

    all_records = [{"type": "stats", **stats}] + steerage + errors
    if git_correlations:
        all_records.extend(git_correlations)
    all_records.extend(instruction_candidates)
    out_path = write_output(
        all_records, args.output, fmt="jsonl", extraction_metadata=extraction_metadata,
    )
    print(f"\nOutput: {out_path}", file=sys.stderr)
    print(f"  {len(steerage)} steerage + {len(errors)} errors + {len(instruction_candidates)} instruction candidates", file=sys.stderr)
    return out_path


def _build_summary(results: dict, out_path: Path, extraction_metadata: dict) -> dict:
    steerage, instruction_candidates = results["steerage"], results["instructions"]
    git_correlations, stats = results["git"], results["stats"]
    summary = {
        "steerage_count": len(steerage),
        "error_count": len(results["errors"]),
        "instruction_candidates_count": len(instruction_candidates),
        "steerage_categories": dict(
            sorted(
                defaultdict(int, {
                    cat: sum(1 for s in steerage if any(c["category"] == cat for c in s["classifications"]))
                    for cat in STEERAGE_PATTERNS
                }).items(),
                key=lambda x: -x[1],
            )
        ),
        "error_categories": stats.get("error_categories", {}),
        "output": str(out_path),
        "extraction_metadata": extraction_metadata,
    }
    if git_correlations is not None:
        productive = [c for c in git_correlations if c["commits_count"] > 0]
        summary["git_correlation"] = {
            "total_sessions": len(git_correlations),
            "productive_sessions": len(productive),
            "total_commits": sum(c["commits_count"] for c in git_correlations),
            "avg_commits_per_message": round(
                sum(c["commits_per_message"] for c in productive) / max(len(productive), 1), 3,
            ),
        }
    if instruction_candidates:
        by_target: dict[str, int] = defaultdict(int)
        by_category: dict[str, int] = defaultdict(int)
        for c in instruction_candidates:
            by_target[c["target_file"]] += 1
            by_category[c["category"]] += 1
        summary["instruction_candidates"] = {
            "count": len(instruction_candidates),
            "by_target_file": dict(sorted(by_target.items(), key=lambda x: -x[1])),
            "by_category": dict(sorted(by_category.items(), key=lambda x: -x[1])),
            "avg_confidence": round(
                sum(c["confidence"] for c in instruction_candidates) / len(instruction_candidates), 2,
            ),
        }
    return summary


def _run_extraction(args: argparse.Namespace, reader: HarnessReader, sources: list[Path]) -> dict:
    """Stream each session once through every collector; return the category results."""
    steerage = SteerageCollector(args.limit, args.repo_dir, args.since_ms)
    errors = ErrorCollector(args.limit, args.repo_dir, args.since_ms)
    stats = ErrorStatsCollector(args.repo_dir, args.since_ms)
    git = None if args.no_git else GitCorrelationCollector(args.limit, args.repo_dir, args.since_ms)
    instructions = InstructionCollector(args.limit, args.repo_dir, args.since_ms)
    collectors = [c for c in (steerage, errors, stats, git, instructions) if c is not None]
    options = merge_options(collector.needs for collector in collectors)

    print("Extracting steerage, errors, git correlation and instruction candidates...", file=sys.stderr)
    for session in _session_stream(reader, sources, args.repo_dir, args.since_ms, options):
        for collector in collectors:
            collector.feed(session)

    return {
        "steerage": steerage.finish(),
        "errors": errors.finish(),
        "stats": stats.finish(),
        "git": git.finish() if git is not None else None,
        "instructions": instructions.finish(),
    }


def main(argv: Optional[list[str]] = None) -> None:
    args = _parse_args(argv)
    reader = get_reader(args.harness or DEFAULT_HARNESS)
    sources = _gate_history(reader.name, _resolve_sources(args, reader))

    if args.probe:
        sys.exit(_probe(reader, sources, args.since_ms))
    if not sources:
        print(f"Error: no {reader.name} session sources found", file=sys.stderr)
        sys.exit(1)

    _print_run_header(args, reader, sources)
    results = _run_extraction(args, reader, sources)
    extraction_metadata = _extraction_metadata(
        args.since_ms, results["steerage"], results["errors"], results["instructions"], results["git"],
    )
    results["stats"]["extraction_metadata"] = extraction_metadata
    out_path = _write_chunks_or_jsonl(args, results, extraction_metadata)
    print(json.dumps(_build_summary(results, out_path, extraction_metadata), indent=2))


if __name__ == "__main__":
    main()
