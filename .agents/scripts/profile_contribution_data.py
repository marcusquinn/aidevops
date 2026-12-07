# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Pure cache validation and SVG rendering for aggregate contribution data."""

import datetime as dt
import html
import re
import time


def _valid_month_totals(points, through, expected_total):
    """Validate ordered cached months and their aggregate without rendering them."""
    cumulative, previous = 0, ""
    for point in points:
        month = point["month"]
        if not re.fullmatch(r"[0-9]{4}-(0[1-9]|1[0-2])", month) or not previous < month <= through.strftime("%Y-%m"):
            return False
        if type(point["total"]) is not int or point["total"] < 0:
            return False
        cumulative += point["total"]
        if type(point["cumulative"]) is not int or point["cumulative"] != cumulative:
            return False
        previous = month
    return type(expected_total) is int and expected_total == cumulative


def valid_history(data, login, today):
    """Do not trust repository-cached strings as SVG markup or freshness proof."""
    try:
        if data["schema"] != "aidevops.total-contributions/v1" or data["user"] != login:
            return False
        updated = dt.date.fromisoformat(data["updated"])
        through = dt.date.fromisoformat(data["through"])
        if updated > today or through != updated - dt.timedelta(days=1):
            return False
        if not isinstance(data["months"], list) or len(data["months"]) > 400:
            return False
        return _valid_month_totals(data["months"], through, data["total"])
    except (KeyError, TypeError, ValueError):
        return False


def compact(value):
    if value >= 1_000_000:
        return f"{value / 1_000_000:.1f}M"
    if value >= 1000:
        return f"{value / 1000:.0f}K"
    return str(round(value))


def render_svg(data, dark=False):
    bg, fg, muted, grid = ("#0d1117", "#e6edf3", "#8b949e", "#30363d") if dark else ("#ffffff", "#24292f", "#57606a", "#d0d7de")
    user = html.escape(data["user"], quote=True)
    points = data["months"]
    values = [point["cumulative"] for point in points] or [0]
    maximum = max(max(values), 1)
    left, top, width, height = 76, 100, 848, 250
    coords = [(left + i * width / max(len(values) - 1, 1), top + height * (1 - value / maximum)) for i, value in enumerate(values)]
    line = " ".join(f'{"M" if i == 0 else "L"}{x:.1f},{y:.1f}' for i, (x, y) in enumerate(coords))
    area = line + f" L{coords[-1][0]:.1f},{top + height} L{left},{top + height} Z"
    parts = [
        '<svg xmlns="http://www.w3.org/2000/svg" width="960" height="420" viewBox="0 0 960 420" role="img" aria-labelledby="title desc">',
        f'<title id="title">{user}: Total Contributions</title>',
        f'<desc id="desc">{data["total"]:,} cumulative GitHub contributions through {data["through"]}. Updated {data["updated"]} UTC.</desc>',
        '<defs><linearGradient id="area" x2="0" y2="1"><stop stop-color="#16a34a" stop-opacity=".2"/><stop offset="1" stop-color="#16a34a" stop-opacity=".02"/></linearGradient></defs>',
        f'<rect width="960" height="420" fill="{bg}"/>',
        f'<g font-family="-apple-system,BlinkMacSystemFont,Segoe UI,sans-serif" fill="{fg}">',
        '<text x="32" y="39" font-size="26" font-weight="600">Total Contributions</text>',
        f'<text x="924" y="39" text-anchor="end" font-size="26" font-weight="600">{data["total"]:,}</text>',
        f'<text x="32" y="66" font-size="14" fill="{muted}">@{user} · Cumulative monthly totals · Through {data["through"]} UTC</text>',
    ]
    for index in range(5):
        y = top + height * index / 4
        parts.extend([
            f'<path d="M{left},{y} H924" stroke="{grid}" stroke-width="1"/>',
            f'<text x="64" y="{y + 5}" text-anchor="end" font-size="13" fill="{muted}">{compact(maximum * (1 - index / 4))}</text>',
        ])
    for index in sorted({round(i * (len(points) - 1) / 5) for i in range(6)}) if points else []:
        x = coords[index][0]
        parts.append(f'<text x="{x:.1f}" y="377" text-anchor="middle" font-size="13" fill="{muted}">{points[index]["month"]}</text>')
    parts.extend([
        f'<path d="{area}" fill="url(#area)"/>',
        f'<path d="{line}" fill="none" stroke="#16a34a" stroke-width="3" stroke-linejoin="round"/>',
        f'<circle cx="{coords[-1][0]:.1f}" cy="{coords[-1][1]:.1f}" r="4" fill="#16a34a"/>',
        f'<text x="32" y="406" font-size="12" fill="{muted}">Source: GitHub · Includes all six contribution types · Updated {data["updated"]} UTC</text>',
        '</g></svg>',
    ])
    return "\n".join(parts) + "\n"


class FetchError(Exception):
    """Unverified or unavailable remote data; retain the published chart."""


class TransientFetchError(FetchError):
    """GitHub gateway timeout/overload; a smaller query may succeed."""


MAX_CONTRIBUTION_REQUESTS = 120  # identity + batches + split retries; bounded
# Stop retrying well inside the managed runner's 300s limit (one request can take up to 60s)
# so README statistics still publish when the chart cannot finish.
MAX_CONTRIBUTION_SECONDS = 200


class RequestBudget:
    """Bound total GraphQL requests per refresh so hourly retries stay cheap."""

    def __init__(self, limit=MAX_CONTRIBUTION_REQUESTS, seconds=MAX_CONTRIBUTION_SECONDS):
        self.remaining = limit
        self.deadline = time.monotonic() + seconds

    def spend(self):
        if self.remaining <= 0:
            raise FetchError("Contribution request budget exhausted")
        if time.monotonic() > self.deadline:
            raise FetchError("Contribution time budget exhausted")
        self.remaining -= 1


def _batch_query(windows):
    aliases = [
        f'm{i}:contributionsCollection(from:"{begin}",to:"{end}")'
        + "{contributionCalendar{totalContributions}}"
        for i, (_, begin, end) in enumerate(windows)
    ]
    return "query($login:String!){user(login:$login){login " + " ".join(aliases) + "}}"


def _split_by_date(window):
    """Split a (label, begin, end) window at a UTC midnight; None for a single day."""
    label, begin, end = window
    first, last = dt.date.fromisoformat(begin[:10]), dt.date.fromisoformat(end[:10])
    days = (last - first).days + 1
    if days < 2:
        return None
    mid = first + dt.timedelta(days=(days - 1) // 2)
    return [
        (label, begin, mid.isoformat() + "T23:59:59Z"),
        (label, (mid + dt.timedelta(days=1)).isoformat() + "T00:00:00Z", end),
    ]


def _validated_total(response, alias):
    collection = response.get(alias)
    if not isinstance(collection, dict):
        raise FetchError("Missing contribution month")
    calendar = collection.get("contributionCalendar")
    total = calendar.get("totalContributions") if isinstance(calendar, dict) else None
    if type(total) is not int or total < 0:
        raise FetchError("Incomplete contribution totals")
    return total


def window_totals(login, windows, client, budget):
    """Sequential, fail-closed totals for windows; split on transient errors."""
    budget.spend()
    try:
        response = client(_batch_query(windows), login)
    except TransientFetchError:
        if len(windows) > 1:
            middle = len(windows) // 2
            return window_totals(login, windows[:middle], client, budget) + \
                window_totals(login, windows[middle:], client, budget)
        halves = _split_by_date(windows[0])
        if halves is None:
            raise
        return [sum(window_totals(login, halves, client, budget))]
    return [_validated_total(response, f"m{i}") for i in range(len(windows))]
