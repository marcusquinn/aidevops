#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only session metrics collector for non-OpenCode AI coding harnesses.

Extracts model, full token usage (including cache and reasoning), session start
timestamp, latest event timestamp, CLI version, and session type from local
transcripts/metadata for:
  - Antigravity App / Antigravity CLI (agy) / Antigravity IDE
  - Claude Code
  - Codex CLI
  - Gemini CLI

All files and SQLite databases are opened strictly read-only, symlinks are
never followed, and any missing or malformed data fails open with empty fields.
"""

from __future__ import annotations

import argparse
from contextlib import closing
import hashlib
import json
import os
import re
import sqlite3
import sys
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterator
from urllib.parse import unquote, urlparse

_RECENT_WINDOW_SECONDS = 600
_SEMVER_RE = re.compile(r"\b(\d+\.\d+\.\d+)\b")


@dataclass
class HarnessMetrics:
    session_id: str = ""
    model: str = ""
    tokens: int = 0
    session_start_ms: int = 0
    latest_event_ms: int = 0
    cli_version: str = ""
    session_type: str = ""


def _to_int(value: Any) -> int:
    if isinstance(value, bool):
        return 0
    if isinstance(value, (int, float)):
        return int(value)
    if isinstance(value, str):
        try:
            return int(float(value.strip()))
        except ValueError:
            return 0
    return 0


def _parse_ts_ms(raw: Any) -> int:
    if raw is None or isinstance(raw, bool):
        return 0
    if isinstance(raw, (int, float)):
        num = int(raw)
        if num <= 0:
            return 0
        if num >= 10**15:
            return num // 10**6 if num >= 10**18 else num // 10**3
        return num if num >= 10**12 else num * 1000
    if not isinstance(raw, str):
        return 0
    text = raw.strip()
    if not text:
        return 0
    if text.isdigit():
        return _parse_ts_ms(int(text))
    try:
        dt = datetime.fromisoformat(text.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return int(dt.timestamp() * 1000)
    except ValueError:
        return 0


def _extract_semver(raw: Any) -> str:
    if not isinstance(raw, str):
        return ""
    match = _SEMVER_RE.search(raw)
    return match.group(1) if match else ""


def _norm_dir(raw: str) -> str:
    if not raw:
        return ""
    try:
        return os.path.realpath(raw)
    except OSError:
        return os.path.normpath(raw)


def _dir_candidates(args: argparse.Namespace) -> list[str]:
    raw_dirs = [args.cwd, args.repo_root, args.main_worktree]
    result: list[str] = []
    seen: set[str] = set()
    for item in raw_dirs:
        if not item:
            continue
        for variant in (item.rstrip("/"), _norm_dir(item).rstrip("/")):
            if variant and variant not in ("/", "/tmp", "/private/tmp", "/var/tmp") and variant not in seen:
                seen.add(variant)
                result.append(variant)
    return result


def _is_regular_file(path: Path) -> bool:
    try:
        return path.is_file() and not path.is_symlink()
    except OSError:
        return False


def _file_mtime_ms(path: Path) -> int:
    try:
        return int(path.stat().st_mtime * 1000)
    except OSError:
        return 0


def _iter_jsonl(path: Path) -> Iterator[dict[str, Any]]:
    if not _is_regular_file(path):
        return
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if not line.strip():
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if isinstance(obj, dict):
                    yield obj
    except OSError:
        return


def _strip_prefix(value: str, prefixes: tuple[str, ...]) -> str:
    for prefix in prefixes:
        if value.startswith(prefix):
            return value[len(prefix):]
    return value


def _sanitize_field(value: Any) -> str:
    text = str(value or "")
    return text.replace("\r", " ").replace("\n", " ").strip()


# ---------------------------------------------------------------------------
# Antigravity App / Antigravity CLI (agy) / Antigravity IDE
# ---------------------------------------------------------------------------


def _antigravity_roots(harness: str) -> list[Path]:
    roots: list[Path] = []
    env_dir = os.environ.get("ANTIGRAVITY_APP_DATA_DIR", "").strip()
    if env_dir:
        roots.append(Path(env_dir).expanduser())
    home = Path.home()
    preferred = {
        "antigravity-cli": [home / ".gemini" / "antigravity-cli", home / ".gemini" / "antigravity"],
        "antigravity-ide": [home / ".gemini" / "antigravity-ide", home / ".gemini" / "antigravity"],
    }.get(harness, [home / ".gemini" / "antigravity", home / ".gemini" / "antigravity-cli"])
    for cand in preferred:
        if cand not in roots:
            roots.append(cand)
    return [root for root in roots if root.is_dir() and not root.is_symlink()]


def _antigravity_transcript_for(root: Path, conv_id: str) -> Path | None:
    if not conv_id or "/" in conv_id or "\\" in conv_id or conv_id in (".", ".."):
        return None
    conv_dir = root / "brain" / conv_id
    if not conv_dir.is_dir() or conv_dir.is_symlink():
        return None
    tr = conv_dir / ".system_generated" / "logs" / "transcript.jsonl"
    return tr if _is_regular_file(tr) else None


def _decode_workspace_uris(raw_uris: str) -> list[str]:
    try:
        items = json.loads(raw_uris) if raw_uris else []
    except ValueError:
        return []
    if not isinstance(items, list):
        return []
    dirs: list[str] = []
    for item in items:
        if not isinstance(item, str) or not item.strip():
            continue
        decoded = unquote(urlparse(item).path) if item.startswith("file://") else item
        norm = _norm_dir(decoded).rstrip("/")
        if norm:
            dirs.append(norm)
    return dirs


def _find_antigravity_by_dir(roots: list[Path], target_dirs: list[str]) -> tuple[Path, str, Path] | None:
    if not target_dirs:
        return None
    target_set = set(target_dirs)
    best: tuple[int, Path, str, Path] | None = None
    for root in roots:
        db_path = root / "conversation_summaries.db"
        if not _is_regular_file(db_path):
            continue
        try:
            with closing(sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.0)) as conn:
                rows = conn.execute(
                    "SELECT conversation_id, workspace_uris, last_modified_time "
                    "FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 50"
                ).fetchall()
        except sqlite3.Error:
            continue
        for conv_id, raw_uris, _mod in rows:
            cid = str(conv_id or "").strip()
            tr = _antigravity_transcript_for(root, cid)
            if tr is None:
                continue
            if any(d in target_set for d in _decode_workspace_uris(str(raw_uris or ""))):
                mtime = _file_mtime_ms(tr)
                if best is None or mtime > best[0]:
                    best = (mtime, root, cid, tr)
    return (best[1], best[2], best[3]) if best else None


def _find_antigravity_recent(roots: list[Path], now_ms: int) -> tuple[Path, str, Path] | None:
    cutoff_ms = now_ms - (_RECENT_WINDOW_SECONDS * 1000)
    best: tuple[int, Path, str, Path] | None = None
    for root in roots:
        brain = root / "brain"
        if not brain.is_dir() or brain.is_symlink():
            continue
        try:
            entries = list(brain.iterdir())
        except OSError:
            continue
        for entry in entries:
            if not entry.is_dir() or entry.is_symlink():
                continue
            tr = entry / ".system_generated" / "logs" / "transcript.jsonl"
            if not _is_regular_file(tr):
                continue
            mtime = _file_mtime_ms(tr)
            if mtime >= cutoff_ms and (best is None or mtime > best[0]):
                best = (mtime, root, entry.name, tr)
    return (best[1], best[2], best[3]) if best else None


def _locate_antigravity(
    harness: str, explicit_id: str, target_dirs: list[str], now_ms: int,
) -> tuple[Path, str, Path] | None:
    roots = _antigravity_roots(harness)
    if not roots:
        return None
    raw_id = explicit_id or os.environ.get("ANTIGRAVITY_CONVERSATION_ID", "") or os.environ.get("AGY_SESSION_ID", "")
    conv_id = _strip_prefix(raw_id.strip(), ("agy_app_", "agy_cli_", "agy_"))
    if conv_id:
        for root in roots:
            tr = _antigravity_transcript_for(root, conv_id)
            if tr is not None:
                return (root, conv_id, tr)
        return (roots[0], conv_id, roots[0] / "brain" / conv_id / ".system_generated" / "logs" / "transcript.jsonl")
    return _find_antigravity_by_dir(roots, target_dirs) or _find_antigravity_recent(roots, now_ms)


def _antigravity_step_tokens(event: dict[str, Any]) -> int:
    total = _to_int(event.get("total_tokens"))
    parts_sum = (
        _to_int(event.get("input_tokens"))
        + _to_int(event.get("output_tokens"))
        + _to_int(event.get("cache_read_tokens"))
        + _to_int(event.get("cache_write_tokens"))
        + _to_int(event.get("reasoning_tokens"))
    )
    return max(total, parts_sum)


def _antigravity_child_ids(root: Path, parent_conv_id: str) -> list[str]:
    db_path = root / "conversation_summaries.db"
    if not _is_regular_file(db_path):
        return []
    try:
        with closing(sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.0)) as conn:
            rows = conn.execute(
                "SELECT conversation_id FROM conversation_parents WHERE parent_id = ?",
                (parent_conv_id,),
            ).fetchall()
        return [str(r[0]).strip() for r in rows if r and r[0]]
    except sqlite3.Error:
        return []


def _parse_antigravity_transcript(tr: Path, since_ms: int) -> tuple[str, int, int, int]:
    model_any = ""
    model_window = ""
    tokens = 0
    start_ms = 0
    latest_ms = 0
    for event in _iter_jsonl(tr):
        ts = _parse_ts_ms(event.get("created_at"))
        if ts > 0:
            if start_ms == 0 or ts < start_ms:
                start_ms = ts
            if ts > latest_ms:
                latest_ms = ts
        if event.get("type") != "PLANNER_RESPONSE":
            continue
        ev_model = str(event.get("model") or "").strip()
        if ev_model:
            model_any = ev_model
        if since_ms > 0 and ts > 0 and ts < since_ms:
            continue
        if ev_model:
            model_window = ev_model
        tokens += _antigravity_step_tokens(event)
    return (model_window or model_any, tokens, start_ms, latest_ms)


def _collect_antigravity(
    harness: str, explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int,
) -> HarnessMetrics:
    located = _locate_antigravity(harness, explicit_id, target_dirs, now_ms)
    if located is None:
        return HarnessMetrics()
    root, conv_id, tr = located
    model, tokens, start_ms, latest_ms = _parse_antigravity_transcript(tr, since_ms)
    for child_id in _antigravity_child_ids(root, conv_id):
        child_tr = _antigravity_transcript_for(root, child_id)
        if child_tr is None:
            continue
        _cm, child_tok, _cs, child_latest = _parse_antigravity_transcript(child_tr, since_ms)
        tokens += child_tok
        if child_latest > latest_ms:
            latest_ms = child_latest
    return HarnessMetrics(
        session_id=f"agy_{conv_id}",
        model=model,
        tokens=tokens,
        session_start_ms=start_ms,
        latest_event_ms=latest_ms,
    )


# ---------------------------------------------------------------------------
# Claude Code
# ---------------------------------------------------------------------------


def _claude_projects_root() -> Path | None:
    override = os.environ.get("SESSION_MINER_CLAUDE_ROOT", "").strip()
    if override:
        root = Path(override).expanduser()
    else:
        cfg = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
        root = (Path(cfg).expanduser() if cfg else Path.home() / ".claude") / "projects"
    return root if root.is_dir() and not root.is_symlink() else None


def _encode_claude_project_dir(path_str: str) -> str:
    return re.sub(r"[^A-Za-z0-9-]", "-", path_str)


def _iter_claude_project_files(project_dir: Path, include_agents: bool = False) -> list[Path]:
    found: list[Path] = []
    if not project_dir.is_dir() or project_dir.is_symlink():
        return found
    try:
        with os.scandir(project_dir) as scan:
            for entry in scan:
                if not entry.name.endswith(".jsonl") or not entry.is_file(follow_symlinks=False):
                    continue
                if not include_agents and entry.name.startswith("agent-"):
                    continue
                found.append(Path(entry.path))
    except OSError:
        return found
    return found


def _locate_claude_by_id(root: Path, sid: str) -> Path | None:
    if not sid or "/" in sid or "\\" in sid or sid in (".", ".."):
        return None
    target_name = f"{sid}.jsonl"
    try:
        with os.scandir(root) as scan:
            for proj in scan:
                if not proj.is_dir(follow_symlinks=False):
                    continue
                cand = Path(proj.path) / target_name
                if _is_regular_file(cand):
                    return cand
                sub = Path(proj.path) / "subagents" / target_name
                if _is_regular_file(sub):
                    return sub
    except OSError:
        return None
    return None


def _locate_claude(explicit_id: str, target_dirs: list[str], now_ms: int) -> Path | None:
    root = _claude_projects_root()
    if root is None:
        return None
    raw_id = explicit_id or os.environ.get("CLAUDE_SESSION_ID", "")
    sid = _strip_prefix(raw_id.strip(), ("claude_",))
    if sid:
        found = _locate_claude_by_id(root, sid)
        if found is not None:
            return found

    best: tuple[int, Path] | None = None
    for d in target_dirs:
        encoded = _encode_claude_project_dir(d)
        for path in _iter_claude_project_files(root / encoded):
            mtime = _file_mtime_ms(path)
            if best is None or mtime > best[0]:
                best = (mtime, path)
    if best is not None:
        return best[1]

    cutoff_ms = now_ms - (_RECENT_WINDOW_SECONDS * 1000)
    try:
        with os.scandir(root) as scan:
            for proj in scan:
                if not proj.is_dir(follow_symlinks=False):
                    continue
                for path in _iter_claude_project_files(Path(proj.path)):
                    mtime = _file_mtime_ms(path)
                    if mtime >= cutoff_ms and (best is None or mtime > best[0]):
                        best = (mtime, path)
    except OSError:
        return None
    return best[1] if best else None


def _claude_usage_tokens(usage: dict[str, Any]) -> int:
    return (
        _to_int(usage.get("input_tokens"))
        + _to_int(usage.get("output_tokens"))
        + _to_int(usage.get("cache_creation_input_tokens"))
        + _to_int(usage.get("cache_read_input_tokens"))
    )


def _claude_cost_state_totals(record: dict[str, Any]) -> tuple[int, str]:
    model_usage = record.get("modelUsage")
    if not isinstance(model_usage, dict):
        return (0, "")
    total = 0
    best_model = ""
    best_score = -1.0
    for model_name, stats in model_usage.items():
        if not isinstance(stats, dict):
            continue
        tok = (
            _to_int(stats.get("inputTokens"))
            + _to_int(stats.get("outputTokens"))
            + _to_int(stats.get("cacheReadInputTokens"))
            + _to_int(stats.get("cacheCreationInputTokens"))
        )
        total += tok
        cost = float(stats.get("costUSD") or 0.0)
        score = cost * 1e9 + tok
        if model_name and not str(model_name).startswith("<") and score > best_score:
            best_score = score
            best_model = str(model_name)
    return (total, best_model)


def _claude_cost_state_window_tokens(
    cost_states: list[tuple[int, int, str]], since_ms: int,
) -> tuple[int, str]:
    if not cost_states:
        return (0, "")
    latest_ts, latest_total, latest_model = cost_states[-1]
    if since_ms <= 0:
        return (latest_total, latest_model)
    before_total = 0
    has_before = False
    for ts, total, _model in cost_states:
        if ts > 0 and ts < since_ms:
            before_total = total
            has_before = True
    if has_before:
        return (max(latest_total - before_total, 0), latest_model)
    if latest_ts > 0 and latest_ts < since_ms:
        return (0, latest_model)
    return (latest_total, latest_model)


def _collect_claude(explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int) -> HarnessMetrics:
    path = _locate_claude(explicit_id, target_dirs, now_ms)
    if path is None:
        return HarnessMetrics()
    session_id = path.stem
    start_ms = 0
    latest_ms = 0
    cli_version = ""
    model_any = ""
    model_window = ""
    # Deduplicate streaming assistant chunks by message.id -> (ts, tokens)
    asst_by_id: dict[str, tuple[int, int]] = {}
    cost_states: list[tuple[int, int, str]] = []

    for idx, record in enumerate(_iter_jsonl(path)):
        if record.get("sessionId"):
            session_id = str(record["sessionId"]).strip()
        ver = _extract_semver(record.get("version"))
        if ver:
            cli_version = ver
        ts = _parse_ts_ms(record.get("timestamp"))
        if ts > 0:
            if start_ms == 0 or ts < start_ms:
                start_ms = ts
            if ts > latest_ms:
                latest_ms = ts
        rec_type = record.get("type")
        if rec_type == "assistant" and isinstance(record.get("message"), dict):
            msg = record["message"]
            m_name = str(msg.get("model") or "").strip()
            if m_name and not m_name.startswith("<"):
                model_any = m_name
                if since_ms == 0 or ts == 0 or ts >= since_ms:
                    model_window = m_name
            usage = msg.get("usage")
            if isinstance(usage, dict):
                tok = _claude_usage_tokens(usage)
                mid = str(msg.get("id") or record.get("uuid") or f"idx_{idx}")
                prev = asst_by_id.get(mid)
                if prev is None or tok >= prev[1]:
                    asst_by_id[mid] = (ts or (prev[0] if prev else 0), tok)
        elif rec_type == "cost-state":
            cs_start = _parse_ts_ms(record.get("startTime"))
            if cs_start > 0 and (start_ms == 0 or cs_start < start_ms):
                start_ms = cs_start
            cs_total, cs_model = _claude_cost_state_totals(record)
            cs_ts = ts or (cs_start + _to_int(record.get("totalDuration")) if cs_start > 0 else _file_mtime_ms(path))
            if cs_ts > latest_ms:
                latest_ms = cs_ts
            cost_states.append((cs_ts, cs_total, cs_model))

    if asst_by_id:
        tokens = sum(
            tok for msg_ts, tok in asst_by_id.values()
            if since_ms == 0 or msg_ts == 0 or msg_ts >= since_ms
        )
        model = model_window or model_any
    else:
        tokens, cs_model = _claude_cost_state_window_tokens(cost_states, since_ms)
        model = model_window or model_any or cs_model

    return HarnessMetrics(
        session_id=f"claude_{session_id}",
        model=model,
        tokens=tokens,
        session_start_ms=start_ms,
        latest_event_ms=latest_ms,
        cli_version=cli_version,
    )


# ---------------------------------------------------------------------------
# Codex CLI
# ---------------------------------------------------------------------------


def _codex_sessions_root() -> Path | None:
    codex_home = os.environ.get("CODEX_HOME", "").strip()
    root = (Path(codex_home).expanduser() if codex_home else Path.home() / ".codex") / "sessions"
    return root if root.is_dir() and not root.is_symlink() else None


def _iter_codex_rollouts(root: Path) -> list[Path]:
    found: list[Path] = []
    for dirpath, _dirnames, filenames in os.walk(root, followlinks=False):
        for name in filenames:
            if name.endswith(".jsonl"):
                p = Path(dirpath) / name
                if _is_regular_file(p):
                    found.append(p)
    found.sort(key=_file_mtime_ms, reverse=True)
    return found


def _codex_meta_cwd(path: Path) -> str:
    for idx, record in enumerate(_iter_jsonl(path)):
        if idx > 12:
            break
        pl = record.get("payload")
        if isinstance(pl, dict) and pl.get("cwd"):
            return _norm_dir(str(pl["cwd"])).rstrip("/")
    return ""


def _locate_codex(explicit_id: str, target_dirs: list[str], now_ms: int) -> Path | None:
    root = _codex_sessions_root()
    if root is None:
        return None
    rollouts = _iter_codex_rollouts(root)
    if not rollouts:
        return None
    raw_id = explicit_id or os.environ.get("CODEX_THREAD_ID", "")
    tid = _strip_prefix(raw_id.strip(), ("codex_",))
    if tid:
        for path in rollouts:
            if tid in path.name:
                return path
    target_set = set(target_dirs)
    if target_set:
        for path in rollouts[:40]:
            if _codex_meta_cwd(path) in target_set:
                return path
    cutoff_ms = now_ms - (_RECENT_WINDOW_SECONDS * 1000)
    newest = rollouts[0]
    return newest if _file_mtime_ms(newest) >= cutoff_ms else None


def _codex_usage_tokens(usage: dict[str, Any]) -> int:
    total = _to_int(usage.get("total_tokens"))
    fallback = (
        _to_int(usage.get("input_tokens"))
        + _to_int(usage.get("output_tokens"))
        + _to_int(usage.get("cache_write_input_tokens"))
    )
    return max(total, fallback)


def _codex_originator_session_type(originator: str) -> str:
    lower = originator.lower()
    if not lower:
        return ""
    if "exec" in lower or "headless" in lower:
        return "worker"
    return "interactive"


def _codex_token_count_window(
    snapshots: list[tuple[int, int]], since_ms: int,
) -> int:
    if not snapshots:
        return 0
    latest_ts, latest_total = snapshots[-1]
    if since_ms <= 0:
        return latest_total
    baseline = 0
    has_baseline = False
    for ts, total in snapshots:
        if ts > 0 and ts < since_ms:
            baseline = total
            has_baseline = True
    if has_baseline:
        return max(latest_total - baseline, 0)
    if latest_ts > 0 and latest_ts < since_ms:
        return 0
    return latest_total


def _collect_codex(explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int) -> HarnessMetrics:
    path = _locate_codex(explicit_id, target_dirs, now_ms)
    if path is None:
        return HarnessMetrics()
    thread_id = path.stem
    start_ms = 0
    latest_ms = 0
    cli_version = ""
    session_type = ""
    model_any = ""
    model_window = ""
    usage_by_resp: dict[str, tuple[int, int]] = {}
    tc_snapshots: list[tuple[int, int]] = []

    for idx, record in enumerate(_iter_jsonl(path)):
        ts = _parse_ts_ms(record.get("timestamp"))
        if ts > 0:
            if start_ms == 0 or ts < start_ms:
                start_ms = ts
            if ts > latest_ms:
                latest_ms = ts
        rec_type = record.get("type")
        pl = record.get("payload")
        if not isinstance(pl, dict):
            continue
        if rec_type == "session_meta":
            if pl.get("id"):
                thread_id = str(pl["id"]).strip()
            meta_ts = _parse_ts_ms(pl.get("timestamp"))
            if meta_ts > 0 and (start_ms == 0 or meta_ts < start_ms):
                start_ms = meta_ts
            cli_version = _extract_semver(pl.get("cli_version")) or cli_version
            session_type = _codex_originator_session_type(str(pl.get("originator") or "")) or session_type
        elif rec_type == "turn_context" and pl.get("model"):
            m_name = str(pl["model"]).strip()
            model_any = m_name
            if since_ms == 0 or ts == 0 or ts >= since_ms:
                model_window = m_name
        elif rec_type == "token_usage_record" and isinstance(pl.get("usage"), dict):
            tok = _codex_usage_tokens(pl["usage"])
            resp_id = str(pl.get("response_id") or f"idx_{idx}")
            prev = usage_by_resp.get(resp_id)
            if prev is None or tok >= prev[1]:
                usage_by_resp[resp_id] = (ts or (prev[0] if prev else 0), tok)
        elif rec_type == "event_msg" and pl.get("type") == "token_count" and isinstance(pl.get("info"), dict):
            ttu = pl["info"].get("total_token_usage")
            if isinstance(ttu, dict):
                tc_snapshots.append((ts, _codex_usage_tokens(ttu)))

    if usage_by_resp:
        tokens = sum(
            tok for msg_ts, tok in usage_by_resp.values()
            if since_ms == 0 or msg_ts == 0 or msg_ts >= since_ms
        )
    else:
        tokens = _codex_token_count_window(tc_snapshots, since_ms)

    return HarnessMetrics(
        session_id=f"codex_{thread_id}",
        model=model_window or model_any,
        tokens=tokens,
        session_start_ms=start_ms,
        latest_event_ms=latest_ms,
        cli_version=cli_version,
        session_type=session_type,
    )


# ---------------------------------------------------------------------------
# Gemini CLI
# ---------------------------------------------------------------------------


def _gemini_tmp_root() -> Path | None:
    gem_home = os.environ.get("GEMINI_CLI_HOME", "").strip()
    root = (Path(gem_home).expanduser() if gem_home else Path.home() / ".gemini") / "tmp"
    return root if root.is_dir() and not root.is_symlink() else None


def _iter_gemini_sessions(base: Path) -> list[Path]:
    found: list[Path] = []
    if not base.is_dir() or base.is_symlink():
        return found
    for dirpath, _dirnames, filenames in os.walk(base, followlinks=False):
        for name in filenames:
            if name.startswith("session-") and name.endswith(".json"):
                p = Path(dirpath) / name
                if _is_regular_file(p):
                    found.append(p)
    found.sort(key=_file_mtime_ms, reverse=True)
    return found


def _locate_gemini(explicit_id: str, target_dirs: list[str], now_ms: int) -> tuple[Path, dict[str, Any]] | None:
    root = _gemini_tmp_root()
    if root is None:
        return None
    raw_id = explicit_id or os.environ.get("GEMINI_SESSION_ID", "")
    sid = _strip_prefix(raw_id.strip(), ("gemini_",))
    candidates: list[Path] = []
    if sid:
        candidates = _iter_gemini_sessions(root)
        for path in candidates:
            try:
                data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
            except (OSError, ValueError):
                continue
            if isinstance(data, dict) and str(data.get("sessionId") or "") == sid:
                return (path, data)
    for d in target_dirs:
        digest = hashlib.sha256(d.encode("utf-8")).hexdigest()
        scoped = _iter_gemini_sessions(root / digest / "chats")
        if scoped:
            try:
                data = json.loads(scoped[0].read_text(encoding="utf-8", errors="replace"))
                if isinstance(data, dict):
                    return (scoped[0], data)
            except (OSError, ValueError):
                pass
    all_sessions = candidates or _iter_gemini_sessions(root)
    cutoff_ms = now_ms - (_RECENT_WINDOW_SECONDS * 1000)
    if all_sessions and _file_mtime_ms(all_sessions[0]) >= cutoff_ms:
        try:
            data = json.loads(all_sessions[0].read_text(encoding="utf-8", errors="replace"))
            if isinstance(data, dict):
                return (all_sessions[0], data)
        except (OSError, ValueError):
            return None
    return None


def _collect_gemini(explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int) -> HarnessMetrics:
    located = _locate_gemini(explicit_id, target_dirs, now_ms)
    if located is None:
        return HarnessMetrics()
    path, data = located
    sid = str(data.get("sessionId") or path.stem).strip()
    start_ms = _parse_ts_ms(data.get("startTime"))
    latest_ms = _parse_ts_ms(data.get("lastUpdated"))
    model_any = ""
    model_window = ""
    tokens = 0
    messages = data.get("messages")
    for msg in messages if isinstance(messages, list) else []:
        if not isinstance(msg, dict):
            continue
        ts = _parse_ts_ms(msg.get("timestamp"))
        if ts > latest_ms:
            latest_ms = ts
        if ts > 0 and (start_ms == 0 or ts < start_ms):
            start_ms = ts
        m_name = str(msg.get("model") or "").strip()
        if m_name:
            model_any = m_name
        if since_ms > 0 and ts > 0 and ts < since_ms:
            continue
        if m_name:
            model_window = m_name
        tok_obj = msg.get("tokens")
        if isinstance(tok_obj, dict):
            total = _to_int(tok_obj.get("total"))
            parts = (
                _to_int(tok_obj.get("input"))
                + _to_int(tok_obj.get("output"))
                + _to_int(tok_obj.get("cached"))
                + _to_int(tok_obj.get("thoughts"))
                + _to_int(tok_obj.get("tool"))
            )
            tokens += max(total, parts)
    return HarnessMetrics(
        session_id=f"gemini_{sid}",
        model=model_window or model_any,
        tokens=tokens,
        session_start_ms=start_ms,
        latest_event_ms=latest_ms,
    )


# ---------------------------------------------------------------------------
# CLI dispatch
# ---------------------------------------------------------------------------


def collect_metrics(
    harness: str,
    explicit_id: str,
    target_dirs: list[str],
    since_ms: int,
    now_ms: int | None = None,
) -> HarnessMetrics:
    current_ms = int(time.time() * 1000) if now_ms is None else now_ms
    if harness in ("antigravity", "antigravity-cli", "antigravity-ide"):
        return _collect_antigravity(harness, explicit_id, target_dirs, since_ms, current_ms)
    if harness == "claude-code":
        return _collect_claude(explicit_id, target_dirs, since_ms, current_ms)
    if harness == "codex":
        return _collect_codex(explicit_id, target_dirs, since_ms, current_ms)
    if harness == "gemini-cli":
        return _collect_gemini(explicit_id, target_dirs, since_ms, current_ms)
    return HarnessMetrics()


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Collect session metrics for AI coding harnesses.")
    parser.add_argument("--harness", required=True)
    parser.add_argument("--cwd", default="")
    parser.add_argument("--repo-root", default="")
    parser.add_argument("--main-worktree", default="")
    parser.add_argument("--session-id", default="")
    parser.add_argument("--since-ms", type=int, default=0)
    parser.add_argument("--resolve-session-id", action="store_true")
    parser.add_argument("--child-tokens", action="store_true")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(sys.argv[1:] if argv is None else argv)
    target_dirs = _dir_candidates(args)
    metrics = collect_metrics(args.harness, args.session_id, target_dirs, max(args.since_ms, 0))
    if args.resolve_session_id:
        if metrics.session_id:
            print(metrics.session_id)
        return 0
    if args.child_tokens:
        print(metrics.tokens if metrics.tokens > 0 else 0)
        return 0
    print(f"session_id={_sanitize_field(metrics.session_id)}")
    print(f"model={_sanitize_field(metrics.model)}")
    print(f"tokens={metrics.tokens if metrics.tokens > 0 else ''}")
    print(f"session_start_ms={metrics.session_start_ms if metrics.session_start_ms > 0 else ''}")
    print(f"latest_event_ms={metrics.latest_event_ms if metrics.latest_event_ms > 0 else ''}")
    print(f"cli_version={_sanitize_field(metrics.cli_version)}")
    print(f"session_type={_sanitize_field(metrics.session_type)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
