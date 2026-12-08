#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Private Buzz thread-to-issue handoff bindings and factual milestone outbox (GH#42091)."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
import time
from typing import Any, Callable

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from buzz_handoff_routines import (  # noqa: E402
    bind_routine_watch,
    emit_routine_milestone,
    run_registered_routine,
)
from buzz_handoff_store import (  # noqa: E402
    DEFAULT_TTL_DAYS,
    clean_labels,
    emit_milestone_for_watches,
    load_outbox,
    load_watches,
    prune_records,
    save_outbox,
    save_watches,
    state_dir,
    validate_issue,
    validate_key,
    validate_repo,
)

WATCH_LABEL_RE = re.compile(r"^(status:[a-z-]+|hold-for-review|needs-maintainer-review)$")
BLOCKED_LABELS = frozenset({"hold-for-review", "needs-maintainer-review", "status:blocked"})


def cmd_bind(args: argparse.Namespace) -> int:
    repo = validate_repo(args.repo)
    issue = validate_issue(args.issue)
    agent_key = validate_key(args.agent_key, "agent_key")
    conversation_key = validate_key(args.conversation_key, "conversation_key")
    channel = validate_key(args.channel, "channel") if args.channel else ""
    root = validate_key(args.root, "root") if args.root else ""
    ttl_days = max(1, min(int(args.ttl_days), 30))
    now = int(args.now if args.now is not None else time.time())

    watches_path = state_dir() / "watches.json"
    watches, _ = prune_records(load_watches(watches_path), now)
    binding_id = hashlib.sha256(
        f"{agent_key}|{conversation_key}|{repo}|{issue}".encode("utf-8")
    ).hexdigest()[:16]
    record: dict[str, Any] = {
        "schema_version": 1,
        "id": binding_id,
        "repo": repo,
        "issue": issue,
        "agent_key": agent_key,
        "conversation_key": conversation_key,
        "channel": channel,
        "root": root,
        "created_at": now,
        "expires_at": now + ttl_days * 86400,
        "closed": False,
        "last_state": "open",
        "last_labels": [],
    }
    watches = [row for row in watches if row.get("id") != binding_id]
    watches.append(record)
    save_watches(watches_path, watches)
    print(json.dumps(record, sort_keys=True))
    return 0


def cmd_list(args: argparse.Namespace) -> int:
    now = int(args.now if args.now is not None else time.time())
    watches = load_watches(state_dir() / "watches.json")
    if args.active_only:
        watches, _ = prune_records(watches, now)
    if args.json:
        print(json.dumps(watches, sort_keys=True))
        return 0
    for row in watches:
        if row.get("kind") == "routine":
            print(
                f"{row.get('id', '?')} {row.get('repo')}:{row.get('routine_id')} "
                f"run={row.get('run_id', '?')} agent={row.get('agent_key')} conv={row.get('conversation_key')}"
            )
            continue
        print(
            f"{row.get('id', '?')} {row.get('repo')}#{row.get('issue')} "
            f"agent={row.get('agent_key')} conv={row.get('conversation_key')}"
        )
    return 0


def cmd_unbind(args: argparse.Namespace) -> int:
    repo = validate_repo(args.repo)
    issue = validate_issue(args.issue)
    watches_path = state_dir() / "watches.json"
    watches = load_watches(watches_path)
    remaining = [
        row
        for row in watches
        if not (
            row.get("repo") == repo
            and int(row.get("issue") or 0) == issue
            and (not args.conversation_key or row.get("conversation_key") == args.conversation_key)
        )
    ]
    save_watches(watches_path, remaining)
    print(json.dumps({"removed": len(watches) - len(remaining)}, sort_keys=True))
    return 0


def cmd_prune(args: argparse.Namespace) -> int:
    now = int(args.now if args.now is not None else time.time())
    root = state_dir()
    watches_path = root / "watches.json"
    outbox_path = root / "outbox.jsonl"
    kept_watches, removed_watches = prune_records(load_watches(watches_path), now)
    save_watches(watches_path, kept_watches)
    outbox = load_outbox(outbox_path)
    cutoff = now - DEFAULT_TTL_DAYS * 86400
    kept_outbox = [row for row in outbox if int(row.get("ts") or 0) >= cutoff]
    if outbox_path.exists():
        save_outbox(outbox_path, kept_outbox)
    print(
        json.dumps(
            {
                "watches_removed": removed_watches,
                "outbox_removed": len(outbox) - len(kept_outbox),
            },
            sort_keys=True,
        )
    )
    return 0


def cmd_record_milestone(args: argparse.Namespace) -> int:
    spec = {
        "repo": validate_repo(args.repo),
        "issue": validate_issue(args.issue),
        "event": args.event,
        "state": args.state,
        "pr_number": int(args.pr_number) if args.pr_number else 0,
        "labels": clean_labels(args.labels or ""),
        "now": int(args.now if args.now is not None else time.time()),
    }
    emitted = emit_milestone_for_watches(spec)
    print(json.dumps({"emitted": emitted}, sort_keys=True))
    return 0


def _extract_watch_labels(payload: dict[str, Any]) -> list[str]:
    raw_labels = payload.get("labels") if isinstance(payload.get("labels"), list) else []
    names = {
        str(entry.get("name") or "").strip().lower()
        for entry in raw_labels
        if isinstance(entry, dict)
    }
    return sorted(name for name in names if WATCH_LABEL_RE.fullmatch(name))


def _classify_label_event(cur_labels: list[str]) -> str:
    label_set = set(cur_labels)
    if label_set & BLOCKED_LABELS:
        return "blocked"
    if "status:in-review" in label_set:
        return "pr_opened"
    if "status:in-progress" in label_set:
        return "in_progress"
    return "status_changed"


def _classify_issue_event(
    payload: dict[str, Any], prev_state: str, prev_labels: list[str], cur_labels: list[str]
) -> tuple[str, str, int]:
    cur_state = "closed" if str(payload.get("state") or "") == "closed" else "open"
    pr_obj = payload.get("pull_request")
    is_pr = isinstance(pr_obj, dict)
    if is_pr and pr_obj.get("merged_at"):
        return "pr_merged", cur_state, 1
    if cur_state == "closed" and prev_state != "closed":
        return "issue_closed", cur_state, 1 if is_pr else 0
    if cur_labels != prev_labels:
        return _classify_label_event(cur_labels), cur_state, 1 if is_pr else 0
    return "", cur_state, 0


def cmd_evaluate_issue(args: argparse.Namespace) -> int:
    repo = validate_repo(args.repo)
    issue = validate_issue(args.issue)
    now = int(args.now if args.now is not None else time.time())
    try:
        payload = json.loads(Path(args.issue_file).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"cannot read issue JSON: {exc}") from exc
    if not isinstance(payload, dict):
        raise ValueError("issue JSON must be an object")

    watches, _ = prune_records(load_watches(state_dir() / "watches.json"), now)
    matching = [
        row for row in watches if row.get("repo") == repo and int(row.get("issue") or 0) == issue
    ]
    if not matching:
        print(json.dumps({"emitted": 0}, sort_keys=True))
        return 0
    prev_state = str(matching[0].get("last_state") or "open")
    prev_labels = sorted(str(lbl) for lbl in (matching[0].get("last_labels") or []))
    cur_labels = _extract_watch_labels(payload)
    event_kind, cur_state, is_pr = _classify_issue_event(
        payload, prev_state, prev_labels, cur_labels
    )
    emitted = 0
    if event_kind:
        emitted = emit_milestone_for_watches(
            {
                "repo": repo,
                "issue": issue,
                "event": event_kind,
                "state": cur_state,
                "pr_number": issue if is_pr else 0,
                "labels": cur_labels,
                "now": now,
            }
        )
    print(json.dumps({"emitted": emitted, "event": event_kind}, sort_keys=True))
    return 0


def cmd_bind_routine(args: argparse.Namespace) -> int:
    record = bind_routine_watch(
        {
            "repo": args.repo,
            "routine_id": args.routine,
            "run_id": args.run_id,
            "agent_key": args.agent_key,
            "conversation_key": args.conversation_key,
            "channel": args.channel,
            "root": args.root,
            "ttl_days": args.ttl_days,
            "now": int(args.now if args.now is not None else time.time()),
        }
    )
    print(json.dumps(record, sort_keys=True))
    return 0


def cmd_record_routine_milestone(args: argparse.Namespace) -> int:
    emitted = emit_routine_milestone(
        {
            "repo": args.repo,
            "routine_id": args.routine,
            "run_id": args.run_id,
            "event": args.event,
            "status": args.status,
            "exit_code": args.exit_code,
            "duration_sec": args.duration,
            "receipt_path": args.receipt_path,
            "now": int(args.now if args.now is not None else time.time()),
        }
    )
    print(json.dumps({"emitted": emitted}, sort_keys=True))
    return 0


def cmd_run_routine(args: argparse.Namespace) -> int:
    rc, payload = run_registered_routine(
        {
            "repo": args.repo,
            "routine_id": args.routine,
            "run_id": args.run_id,
            "agent_key": args.agent_key,
            "conversation_key": args.conversation_key,
            "channel": args.channel,
            "root": args.root,
            "ttl_days": args.ttl_days,
            "now": int(args.now if args.now is not None else time.time()),
        }
    )
    print(json.dumps(payload, sort_keys=True))
    return rc


def _add_routine_parsers(sub: argparse._SubParsersAction[argparse.ArgumentParser]) -> None:
    p_br = sub.add_parser("bind-routine", help="Bind a Buzz thread to a registered routine run.")
    p_br.add_argument("--repo", required=True)
    p_br.add_argument("--routine", required=True)
    p_br.add_argument("--run-id", required=True)
    p_br.add_argument("--agent-key", required=True)
    p_br.add_argument("--conversation-key", required=True)
    p_br.add_argument("--channel", default="")
    p_br.add_argument("--root", default="")
    p_br.add_argument("--ttl-days", type=int, default=DEFAULT_TTL_DAYS)
    p_br.add_argument("--now", type=int, default=None)

    p_rm = sub.add_parser(
        "record-routine-milestone", help="Append a factual routine milestone to the Buzz outbox."
    )
    p_rm.add_argument("--repo", default="")
    p_rm.add_argument("--routine", required=True)
    p_rm.add_argument("--run-id", default="")
    p_rm.add_argument("--event", required=True)
    p_rm.add_argument("--status", required=True)
    p_rm.add_argument("--exit-code", type=int, default=0)
    p_rm.add_argument("--duration", type=int, default=0)
    p_rm.add_argument("--receipt-path", default="")
    p_rm.add_argument("--now", type=int, default=None)

    p_run = sub.add_parser(
        "run-routine", help="Explicitly start a registered routine in the background and bind its thread."
    )
    p_run.add_argument("--repo", required=True)
    p_run.add_argument("--routine", required=True)
    p_run.add_argument("--run-id", default="")
    p_run.add_argument("--agent-key", required=True)
    p_run.add_argument("--conversation-key", required=True)
    p_run.add_argument("--channel", default="")
    p_run.add_argument("--root", default="")
    p_run.add_argument("--ttl-days", type=int, default=DEFAULT_TTL_DAYS)
    p_run.add_argument("--now", type=int, default=None)


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="aidevops buzz handoff",
        description="Manage explicit Buzz-to-Pulse background issue handoff watches and milestone callbacks.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_bind = sub.add_parser("bind", help="Bind a Buzz conversation thread to a Pulse issue.")
    p_bind.add_argument("--repo", required=True)
    p_bind.add_argument("--issue", required=True, type=int)
    p_bind.add_argument("--agent-key", required=True)
    p_bind.add_argument("--conversation-key", required=True)
    p_bind.add_argument("--channel", default="")
    p_bind.add_argument("--root", default="")
    p_bind.add_argument("--ttl-days", type=int, default=DEFAULT_TTL_DAYS)
    p_bind.add_argument("--now", type=int, default=None)

    p_list = sub.add_parser("list", help="List Buzz thread-to-issue handoff bindings.")
    p_list.add_argument("--json", action="store_true")
    p_list.add_argument("--active-only", action="store_true")
    p_list.add_argument("--now", type=int, default=None)

    p_unbind = sub.add_parser("unbind", help="Remove a Buzz thread-to-issue handoff binding.")
    p_unbind.add_argument("--repo", required=True)
    p_unbind.add_argument("--issue", required=True, type=int)
    p_unbind.add_argument("--conversation-key", default="")

    p_prune = sub.add_parser("prune", help="Prune expired Buzz thread-to-issue bindings and old outbox entries.")
    p_prune.add_argument("--now", type=int, default=None)

    p_rec = sub.add_parser("record-milestone", help="Append a factual milestone event to the Buzz callback outbox.")
    p_rec.add_argument("--repo", required=True)
    p_rec.add_argument("--issue", required=True, type=int)
    p_rec.add_argument("--event", required=True)
    p_rec.add_argument("--state", required=True)
    p_rec.add_argument("--pr-number", type=int, default=0)
    p_rec.add_argument("--labels", default="")
    p_rec.add_argument("--now", type=int, default=None)

    p_eval = sub.add_parser("evaluate-issue", help="Diff fetched GitHub issue JSON against active Buzz watches.")
    p_eval.add_argument("--repo", required=True)
    p_eval.add_argument("--issue", required=True, type=int)
    p_eval.add_argument("--issue-file", required=True)
    p_eval.add_argument("--now", type=int, default=None)
    _add_routine_parsers(sub)
    return parser


COMMANDS: dict[str, Callable[[argparse.Namespace], int]] = {
    "bind": cmd_bind,
    "bind-routine": cmd_bind_routine,
    "list": cmd_list,
    "unbind": cmd_unbind,
    "prune": cmd_prune,
    "record-milestone": cmd_record_milestone,
    "record-routine-milestone": cmd_record_routine_milestone,
    "run-routine": cmd_run_routine,
    "evaluate-issue": cmd_evaluate_issue,
}


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    handler = COMMANDS.get(args.command)
    if handler is None:
        return 1
    try:
        return handler(args)
    except ValueError as exc:
        print(f"aidevops buzz handoff: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
