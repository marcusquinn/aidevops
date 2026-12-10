#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Strict SVG validator for deterministic Star History routine PRs (GH#42162).

Verifies docs/assets/star-history.svg matches star_history.py's exact template,
style block, axis geometry, repository slug, and monotonic chart bounds.
Nothing from the PR is executed; any deviation fails closed.
"""
import datetime as dt
import math
import re

REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
POINT_RE = re.compile(r"^([0-9]+\.[0-9]),([0-9]+\.[0-9])$")
MONTHS = (
    "", "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
)
SVG_OPEN = (
    '<svg xmlns="http://www.w3.org/2000/svg" width="1000" height="520" '
    'viewBox="0 0 1000 520" role="img" aria-labelledby="title desc">'
)
STYLE_LINES = [
    "  <style>",
    "    .background { fill: #ffffff; } .heading { fill: #1f2328; } .axis { fill: #59636e; font: 12px -apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif; }",
    "    .grid { stroke: #d8dee4; stroke-width: 1; } .area { fill: #58a6ff; opacity: .12; } .line { fill: none; stroke: #238636; stroke-width: 4; stroke-linecap: round; stroke-linejoin: round; }",
    "    .point { fill: #238636; stroke: #ffffff; stroke-width: 3; }",
    "    @media (prefers-color-scheme: dark) { .background { fill: #0d1117; } .heading { fill: #f0f6fc; } .axis { fill: #8b949e; } .grid { stroke: #30363d; } .area { fill: #58a6ff; opacity: .16; } .line { stroke: #2ea043; } .point { fill: #2ea043; stroke: #0d1117; } }",
    "  </style>",
]


def _nice_ceiling(value):
    if value <= 5:
        return 5
    magnitude = 10 ** int(math.floor(math.log10(value)))
    for multiplier in (1, 2, 4, 5, 10):
        candidate = multiplier * magnitude
        if candidate >= value:
            return candidate
    return 10 * magnitude


def _empty_svg(repo):
    return (
        f"{SVG_OPEN}\n"
        f'  <title id="title">{repo} star history</title>\n'
        '  <desc id="desc">No stargazer history is currently available.</desc>\n'
        "  <style>\n"
        "    .background { fill: #ffffff; } .title { fill: #1f2328; } .muted { fill: #59636e; }\n"
        "    @media (prefers-color-scheme: dark) { .background { fill: #0d1117; } .title { fill: #f0f6fc; } .muted { fill: #8b949e; } }\n"
        "  </style>\n"
        '  <rect class="background" width="1000" height="520" rx="12"/>\n'
        f'  <text class="title" x="500" y="230" text-anchor="middle" font-family="-apple-system,BlinkMacSystemFont,\'Segoe UI\',sans-serif" font-size="26" font-weight="600">{repo}</text>\n'
        '  <text class="muted" x="500" y="272" text-anchor="middle" font-family="-apple-system,BlinkMacSystemFont,\'Segoe UI\',sans-serif" font-size="16">No star history available</text>\n'
        "</svg>\n"
    )


def _expected_grids(first_day, last_day, total):
    maximum = _nice_ceiling(total)
    y_grid = []
    for index in range(5):
        value = round(maximum * index / 4)
        y = 92 + (1 - value / maximum) * 362
        y_grid.append(f'  <line class="grid" x1="78" y1="{y:.1f}" x2="966" y2="{y:.1f}"/>')
        y_grid.append(f'  <text class="axis" x="64" y="{y + 5:.1f}" text-anchor="end">{value}</text>')
    axis_last = last_day if last_day > first_day else first_day + dt.timedelta(days=1)
    span_days = max((axis_last - first_day).days, 1)
    x_grid, seen = [], set()
    for index in range(6):
        day = first_day + dt.timedelta(days=round(span_days * index / 5))
        label = f"{MONTHS[day.month]} {day.year:04d}"
        if label in seen:
            continue
        seen.add(label)
        x = 78 + ((day - first_day).days / span_days) * 888
        x_grid.append(f'  <text class="axis" x="{x:.1f}" y="486" text-anchor="middle">{label}</text>')
    last_y = f"{92 + (1 - total / maximum) * 362:.1f}"
    return y_grid + x_grid, last_y


def _parse_description(repo, desc_line):
    desc_re = re.compile(
        rf'^  <desc id="desc">{re.escape(repo)} grew from its first recorded star on '
        r'([0-9]{4}-[0-9]{2}-[0-9]{2}) to ([1-9][0-9]*) (stars?) on '
        r'([0-9]{4}-[0-9]{2}-[0-9]{2})\.</desc>$'
    )
    match = desc_re.fullmatch(desc_line)
    if not match:
        raise ValueError("star-history description does not match repository or format")
    first_day = dt.date.fromisoformat(match.group(1))
    total = int(match.group(2))
    star_label = "star" if total == 1 else "stars"
    last_day = dt.date.fromisoformat(match.group(4))
    if match.group(3) != star_label or last_day < first_day:
        raise ValueError("star-history description counts or dates inconsistent")
    return first_day, last_day, total, star_label


def _validate_polyline(polyline, expected_last_y):
    tokens = polyline.split(" ")
    if len(tokens) < 2:
        raise ValueError("star-history polyline needs at least two points")
    prev_x, prev_y = 78.0, 454.0
    parsed = []
    for token in tokens:
        match = POINT_RE.fullmatch(token)
        if not match:
            raise ValueError("star-history polyline contains invalid coordinates")
        x_val, y_val = float(match.group(1)), float(match.group(2))
        if not (78.0 <= x_val <= 966.0 and 92.0 <= y_val <= 454.0):
            raise ValueError("star-history coordinate out of chart bounds")
        if x_val < prev_x or y_val > prev_y:
            raise ValueError("star-history curve must be monotonic")
        prev_x, prev_y = x_val, y_val
        parsed.append((match.group(1), match.group(2)))
    if parsed[0][0] != "78.0" or parsed[-1] != ("966.0", expected_last_y):
        raise ValueError("star-history endpoints do not match declared bounds")
    return parsed[-1]


def _validate_trailer(tail, expected_last_y):
    if len(tail) != 4 or tail[3] != "</svg>":
        raise ValueError("star-history SVG trailer differs from generator")
    poly_match = re.fullmatch(r'  <polyline class="line" points="([^"]+)"/>', tail[1])
    if not poly_match:
        raise ValueError("star-history polyline element differs from generator")
    polyline = poly_match.group(1)
    last_x, last_y = _validate_polyline(polyline, expected_last_y)
    if tail[0] != f'  <polygon class="area" points="78,454 {polyline} 966,454"/>':
        raise ValueError("star-history area polygon does not match polyline")
    if tail[2] != f'  <circle class="point" cx="{last_x}" cy="{last_y}" r="6"/>':
        raise ValueError("star-history end marker does not match final point")


def validate_star_history(repo, raw_bytes):
    if not REPO_RE.fullmatch(repo):
        raise ValueError("invalid star-history repository slug")
    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError("star-history SVG is not valid UTF-8") from error
    if text == _empty_svg(repo):
        return ""
    if "\r" in text or not text.endswith("\n"):
        raise ValueError("star-history SVG line endings invalid")
    lines = text[:-1].split("\n")
    if len(lines) < 27:
        raise ValueError("star-history SVG too short")
    first_day, last_day, total, star_label = _parse_description(repo, lines[2])
    first_fmt = f"{first_day.day:02d} {MONTHS[first_day.month]} {first_day.year:04d}"
    last_fmt = f"{last_day.day:02d} {MONTHS[last_day.month]} {last_day.year:04d}"
    grid_lines, expected_last_y = _expected_grids(first_day, last_day, total)
    expected_prefix = [
        SVG_OPEN,
        f'  <title id="title">{repo} star history</title>',
        lines[2],
        *STYLE_LINES,
        '  <rect class="background" width="1000" height="520" rx="12"/>',
        f'  <text class="heading" x="78" y="42" font-family="-apple-system,BlinkMacSystemFont,\'Segoe UI\',sans-serif" font-size="24" font-weight="600">{repo}</text>',
        f'  <text class="axis" x="78" y="68">{total} {star_label} · {first_fmt} – {last_fmt}</text>',
        *grid_lines,
    ]
    if lines[:len(expected_prefix)] != expected_prefix:
        raise ValueError("star-history SVG header, style, or axes differ from generator")
    _validate_trailer(lines[len(expected_prefix):], expected_last_y)
    return ""
