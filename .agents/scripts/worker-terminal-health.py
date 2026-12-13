#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""Project recent worker health through durable attempt outcomes."""

import json
import math
import sys
import time
from collections import defaultdict, deque


KNOWN_OUTCOMES = {'success', 'failed', 'deferred', 'escalated'}
EFFECTIVE_COUNTS = {
    'success': (1, 0),
    'failed': (0, 1),
    'deferred': (0, 0),
    'escalated': (0, 0),
}
NOOP_RESULTS = {'worker_noop', 'no_work', 'noop', 'verification_deferred'}
DEFERRED_OUTCOME_CLASSES = {'deferred'}
RATE_LIMIT_RESULTS = {'rate_limit', 'rate_limit_fast', 'quota_exceeded'}
PROVIDER_5XX = {'500', '502', '503', '504'}
# t19351: task outcomes that fewer concurrent workers cannot prevent. The
# capacity cap (--capacity-pressure) ignores them; guardrails and pacing do not.
TASK_OUTCOME_RESULTS = {'blocked', 'permission_required'}
COORDINATION_REASONS = {'worker_ownership_lost', 'worker_claim_ready_transition_failed',
                        'worker_claim_ready_deferred', 'merged_pr_reap'}
CAPACITY_PRESSURE_FLAG = '--capacity-pressure'


def recent_json_rows(path, limit):
    """Read a bounded JSONL tail, skipping malformed or unavailable rows."""
    rows = []
    try:
        with open(path, 'r', encoding='utf-8', errors='replace') as handle:
            raw_rows = deque(handle, maxlen=limit)
    except OSError:
        return rows
    for raw in raw_rows:
        try:
            item = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if isinstance(item, dict):
            rows.append(item)
    return rows


def numeric_timestamp(item):
    """Return a valid durable evidence timestamp, or None."""
    try:
        timestamp = float(item.get('evidence_timestamp'))
    except (TypeError, ValueError):
        return None
    return timestamp if math.isfinite(timestamp) and timestamp > 0 else None


def issue_identity(value):
    """Normalize a positive issue number used in an exact identity tuple."""
    try:
        number = int(value)
    except (TypeError, ValueError):
        return None
    return number if number > 0 else None


def outcome_index(path, limit):
    """Index bounded durable attempt outcomes by stable attempt identity."""
    outcomes = defaultdict(list)
    for item in recent_json_rows(path, limit):
        attempt_id = str(item.get('attempt_id') or '')
        effective = str(item.get('effective_outcome') or '')
        timestamp = numeric_timestamp(item)
        if item.get('record_type') != 'attempt_outcome' or not attempt_id or effective not in KNOWN_OUTCOMES or timestamp is None:
            continue
        outcomes[attempt_id].append(item)
    return outcomes


def matching_outcome(metric, outcomes):
    """Return the latest exact outcome compatible with metric scope."""
    attempt_id = str(metric.get('attempt_id') or '')
    repo_slug = str(metric.get('repo_slug') or '')
    issue_number = issue_identity(metric.get('issue_number'))
    if not attempt_id or not repo_slug or issue_number is None:
        return None
    matches = []
    for outcome in outcomes.get(attempt_id, []):
        if str(outcome.get('repo') or '') != repo_slug:
            continue
        if issue_identity(outcome.get('issue_number')) != issue_number:
            continue
        matches.append(outcome)
    return sorted(matches, key=numeric_timestamp)[-1] if matches else None


def provider_signals(item, result):
    """Return raw provider and progress safety signals for one metric."""
    failure_reason = str(item.get('failure_reason') or '')
    provider_type = str(item.get('provider_error_type') or '')
    provider_status = str(item.get('provider_status') or '')
    rate_limited = (
        result in RATE_LIMIT_RESULTS
        or provider_type in {'rate_limit', 'quota_exceeded'}
        or provider_status == '429'
        or 'rate_limit' in failure_reason
        or 'quota_exceeded' in failure_reason
    )
    progressing = (
        result in {'watchdog_stall_continue', 'service_interruption_continue'}
        or str(item.get('activity_detected') or '0') == '1'
    )
    return (
        int(rate_limited),
        int(result == 'service_interruption_exhausted'),
        int(provider_type == 'server_error' or provider_status in PROVIDER_5XX),
        int(progressing),
    )


def terminal_counts(item, outcomes, result):
    """Return reconciled generic success and failure counts."""
    outcome = matching_outcome(item, outcomes)
    effective = EFFECTIVE_COUNTS.get(outcome.get('effective_outcome')) if outcome else None
    if effective is not None:
        return effective
    if result in NOOP_RESULTS or item.get('outcome_class') in DEFERRED_OUTCOME_CLASSES:
        return 0, 0
    raw_success = result == 'success' and item.get('exit_code') == 0
    return int(raw_success), int(not raw_success)


def task_outcome_failure(item, result):
    """Return whether a failure is a task or coordination outcome (t19351).

    A clean exit means the host and provider worked even when reconciliation
    later failed the objective; blockers, claim coordination and a merged-PR
    reap are not relieved by fewer concurrent workers.
    """
    return (
        item.get('exit_code') == 0
        or result in TASK_OUTCOME_RESULTS
        or str(item.get('failure_reason') or '') in COORDINATION_REASONS
    )


def counted_terminal(item, outcomes, result, pressure_only):
    """Return terminal counts; pressure mode drops task-outcome failures."""
    successes, failures = terminal_counts(item, outcomes, result)
    if pressure_only and failures and task_outcome_failure(item, result):
        return successes, 0
    return successes, failures


def project_health(metrics_path, evidence_path, window_seconds, evidence_limit, pressure_only=False):
    """Return terminal success/failure and raw provider-health counters."""
    now = time.time()
    since = now - window_seconds
    outcomes = outcome_index(evidence_path, evidence_limit)
    totals = [0, 0, 0, 0, 0, 0]
    for item in recent_json_rows(metrics_path, 2000):
        try:
            timestamp = float(item.get('ts') or 0)
        except (TypeError, ValueError):
            timestamp = 0
        if not math.isfinite(timestamp) or timestamp < since or timestamp > now + 300 or str(item.get('role') or '') != 'worker':
            continue
        result = str(item.get('result') or '')
        rate_limits, service_interruptions, provider_5xx, progress = provider_signals(item, result)
        totals[5] += progress
        if result.endswith('_continue') or result == 'brief_recovery':
            continue
        successes, failures = counted_terminal(item, outcomes, result, pressure_only)
        totals[0] += successes
        totals[1] += failures
        totals[2] += rate_limits
        totals[3] += service_interruptions
        totals[4] += provider_5xx
    return tuple(totals)


def parse_args(argv):
    """Return (metrics, evidence, window, limit, pressure_only), or None."""
    if len(argv) not in (5, 6) or (len(argv) == 6 and argv[5] != CAPACITY_PRESSURE_FLAG):
        return None
    try:
        return argv[1], argv[2], int(argv[3]), int(argv[4]), len(argv) == 6
    except ValueError:
        return None


def main():
    """Print stable space-delimited counters for shell consumers.

    Usage: worker-terminal-health.py METRICS EVIDENCE WINDOW LIMIT [--capacity-pressure]
    """
    args = parse_args(sys.argv)
    if args is None:
        print('0 0 0 0 0 0')
        return 2
    print(*project_health(*args))
    return 0


if __name__ == '__main__':
    sys.exit(main())
