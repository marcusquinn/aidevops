#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Byte-exact content evidence for deterministic routine PR admission.

Callers fetch each blob from the Git blobs API by the object ID recorded in a
complete tree pinned to the verified commit, so the content is bound to that
regular tree entry without re-deriving Git object IDs here.
"""
import base64
import datetime as dt
import json
import math
from pathlib import Path
import re
import sys

BADGE_START = b"<!-- aidevops:badges:start -->"
BADGE_END = b"<!-- aidevops:badges:end -->"


def blob(value):
    """Decode a Git blob API response; reject truncated or non-base64 evidence."""
    if value is None:
        return b""
    if value.get("encoding") != "base64":
        raise ValueError("not a complete base64 blob")
    data = base64.b64decode("".join(value["content"].split()), validate=True)
    if len(data) != value["size"]:
        raise ValueError("blob evidence truncated")
    return data


def outside_badges(data, required):
    if data.count(BADGE_START) == data.count(BADGE_END) == 0 and not required:
        return data
    if data.count(BADGE_START) != 1 or data.count(BADGE_END) != 1:
        raise ValueError("ambiguous badge block")
    start, end = data.index(BADGE_START), data.index(BADGE_END)
    if end < start:
        raise ValueError("reversed badge block")
    return data[:start] + data[end + len(BADGE_END):]


def validate_readme(head, base):
    head_outside = outside_badges(head, True)
    base_outside = outside_badges(base, False)
    if BADGE_START not in base and BADGE_END not in base:
        # Match inject_block's first-install whitespace exactly, without
        # stripping/normalising any existing README content.
        block = head[head.index(BADGE_START):head.index(BADGE_END) + len(BADGE_END)]
        heading = re.search(rb"^# .*\n", base, re.M)
        if heading:
            offset = heading.end()
            expected = base[:offset] + b"\n" + block + b"\n" + base[offset:]
        else:
            expected = block + b"\n\n" + base
        if head != expected:
            raise ValueError("README differs from deterministic block insertion")
    elif head_outside != base_outside:
        raise ValueError("README changed outside badge block")
    return ""


def validate_workflow(head, template):
    # Reproduce the installer's two substitutions, including optional tag comment.
    match = re.search(rb"^      aidevops_ref: ([0-9a-f]{40})(?: # [^\r\n]+)?$", head, re.M)
    if not match:
        raise ValueError("workflow must pin a commit")
    ref_line = match.group(0).split(b": ", 1)[1]
    expected = Path(template).read_bytes()
    expected = re.sub(rb"^([ \t]*uses:.*loc-badge-reusable.yml)@[^\s]+.*$",
                      lambda m: m[1] + b"@" + ref_line, expected, flags=re.M)
    expected = re.sub(rb"^(      aidevops_ref:).*$",
                      lambda m: m[1] + b" " + ref_line, expected, flags=re.M)
    if head != expected:
        raise ValueError("workflow differs from canonical template")
    return match[1].decode()


def validate(path, template, evidence):
    head, base = blob(evidence["head"]), blob(evidence["base"])
    if path == "README.md":
        return validate_readme(head, base)
    return validate_workflow(head, template)


# --- sync-workflows (GH#39793) ------------------------------------------------
# A pure port of sync-workflows-helper.sh _render_template_with_target,
# _inject_mirror_read_secret, _inject_runner_in_content and
# _rewrite_content_branch_filter. It only reads bytes: nothing from the PR is
# executed, and the template comes from a main-reachable aidevops commit.
SYNC_WORKFLOWS = {
    "issue-sync", "review-bot-gate", "review-bot-gate-fork-review",
    "maintainer-gate", "loc-badge", "issue-triage-gate",
}
# Workflows whose reusable fetches framework helpers from the configured repo.
SYNC_HELPER_WORKFLOWS = {
    "issue-sync", "review-bot-gate", "review-bot-gate-fork-review",
    "loc-badge", "issue-triage-gate",
}
DEFAULT_REPO = b"marcusquinn/aidevops"
REPO_RE = re.compile(rb"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
RUNNER_RE = re.compile(rb"^[A-Za-z0-9._-]+$")
BRANCH_RE = re.compile(rb"^[A-Za-z0-9._/-]+$")
PIN = rb"[0-9a-f]{40}(?: # v[0-9]+\.[0-9]+\.[0-9]+)?"
REF_RE = re.compile(rb"^[ \t]*uses:[ \t]*[^ \t@]+/\.github/workflows/[^ \t@]+@(" + PIN + rb")$", re.M)
READ_SECRET = (b"      AIDEVOPS_READ_TOKEN: "
               b"${{ secrets.AIDEVOPS_READ_TOKEN }}")


def sync_ref(head):
    """Return the one 40-hex framework ref (with optional release comment) that
    every executable `uses:` line pins. aidevops_ref lines, when a template has
    them, are covered by the exact re-render comparison."""
    found = set(REF_RE.findall(head))
    if len(found) != 1:
        raise ValueError("workflow must pin one framework commit on every uses line")
    return found.pop()


def inject_mirror(text, repo):
    if not re.search(rb"^      aidevops_ref:", text, re.M):
        raise ValueError("mirror render needs aidevops_ref")
    text = re.sub(rb"^(      aidevops_ref:.*)$",
                  lambda m: b"      aidevops_repository: " + repo + b"\n" + m[1],
                  text, flags=re.M)
    blocks = len(re.findall(rb"^    secrets:( inherit)?$", text, re.M))
    tokens = len(re.findall(rb"^      AIDEVOPS_READ_TOKEN:", text, re.M))
    if blocks > 0 and tokens >= blocks:
        return text
    pattern = rb"^    secrets: inherit$" if re.search(
        rb"^    secrets: inherit$", text, re.M) else rb"^    secrets:$"
    return re.sub(pattern, lambda m: b"    secrets:\n" + READ_SECRET, text, flags=re.M)


def inject_runner(text, runner):
    if re.search(rb"^    with:$", text, re.M):
        return re.sub(rb"^(    with:)$",
                      lambda m: m[1] + b"\n      runner: " + runner, text, flags=re.M)
    return re.sub(rb"^(    uses:[ \t]*[^ \t]+/\.github/workflows/.+)$",
                  lambda m: m[1] + b"\n    with:\n      runner: " + runner,
                  text, flags=re.M)


def render_sync(template, name, ref, policy, base):
    repo = policy["repo"].encode()
    if not REPO_RE.match(repo):
        raise ValueError("invalid reusable repository policy")
    runner = policy.get("runner")
    if runner is None:
        previous = re.search(rb"^      runner: (.+)$", base or b"", re.M)
        runner = previous[1].decode() if previous else None
    text = re.sub(rb"^([ \t]*uses:[ \t]*)marcusquinn/aidevops(/\.github/workflows/[^@\s]+)@\S+",
                  lambda m: m[1] + repo + m[2] + b"@" + ref, template, flags=re.M)
    text = re.sub(rb"marcusquinn/aidevops(/\.github/workflows/\S+)",
                  lambda m: repo + m[1], text)
    text = re.sub(rb"^(      aidevops_ref:).*$", lambda m: m[1] + b" " + ref, text, flags=re.M)
    if repo != DEFAULT_REPO and name in SYNC_HELPER_WORKFLOWS:
        text = inject_mirror(text.rstrip(b"\n") + b"\n", repo)
    text = text.rstrip(b"\n") + b"\n"
    if runner is not None:
        runner = runner.encode() if isinstance(runner, str) else runner
        if not RUNNER_RE.match(runner):
            raise ValueError("runner policy is not a plain label")
        text = inject_runner(text, runner).rstrip(b"\n") + b"\n"
    branch = policy["base_branch"].encode()
    if not BRANCH_RE.match(branch):
        raise ValueError("unsupported base branch name")
    if branch != b"main":
        text = re.sub(rb"^([ \t]+branches:) \[main\]$",
                      lambda m: m[1] + b" [" + branch + b"]", text, flags=re.M)
    return text.rstrip(b"\n") + b"\n"


def validate_sync(name, evidence):
    if name not in SYNC_WORKFLOWS:
        raise ValueError("unknown managed workflow")
    head = blob(evidence["head"])
    base = blob(evidence["base"]) if evidence.get("base") is not None else None
    ref = sync_ref(head)
    if render_sync(blob(evidence["template"]), name, ref, evidence["policy"], base) != head:
        raise ValueError("workflow differs from exact trusted re-render")
    return ref[:40].decode()


# --- star-history (GH#42162) --------------------------------------------------
# Verify docs/assets/star-history.svg matches star_history.py's exact template,
# style block, axis geometry, repository slug and monotonic curve bounds.
# Nothing from the PR is executed; any extra element, attribute, style edit or
# non-monotonic/out-of-bounds coordinate fails closed.
STAR_MONTHS = (
    "", "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
)
STAR_POINT_RE = re.compile(r"^([0-9]+\.[0-9]),([0-9]+\.[0-9])$")
STAR_SVG_OPEN = (
    '<svg xmlns="http://www.w3.org/2000/svg" width="1000" height="520" '
    'viewBox="0 0 1000 520" role="img" aria-labelledby="title desc">'
)
STAR_STYLE_LINES = [
    "  <style>",
    "    .background { fill: #ffffff; } .heading { fill: #1f2328; } .axis { fill: #59636e; font: 12px -apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif; }",
    "    .grid { stroke: #d8dee4; stroke-width: 1; } .area { fill: #58a6ff; opacity: .12; } .line { fill: none; stroke: #238636; stroke-width: 4; stroke-linecap: round; stroke-linejoin: round; }",
    "    .point { fill: #238636; stroke: #ffffff; stroke-width: 3; }",
    "    @media (prefers-color-scheme: dark) { .background { fill: #0d1117; } .heading { fill: #f0f6fc; } .axis { fill: #8b949e; } .grid { stroke: #30363d; } .area { fill: #58a6ff; opacity: .16; } .line { stroke: #2ea043; } .point { fill: #2ea043; stroke: #0d1117; } }",
    "  </style>",
]


def _star_nice_ceiling(value):
    if value <= 5:
        return 5
    magnitude = 10 ** int(math.floor(math.log10(value)))
    for multiplier in (1, 2, 4, 5, 10):
        candidate = multiplier * magnitude
        if candidate >= value:
            return candidate
    return 10 * magnitude


def _star_empty_svg(repo):
    return (
        f"{STAR_SVG_OPEN}\n"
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


def _star_expected_grids(first_day, last_day, total):
    maximum = _star_nice_ceiling(total)
    y_grid = []
    for index in range(5):
        value = round(maximum * index / 4)
        y = 92 + (1 - value / maximum) * 362
        y_grid.append(f'  <line class="grid" x1="78" y1="{y:.1f}" x2="966" y2="{y:.1f}"/>')
        y_grid.append(f'  <text class="axis" x="64" y="{y + 5:.1f}" text-anchor="end">{value}</text>')
    axis_last = last_day if last_day > first_day else first_day + dt.timedelta(days=1)
    span_days = max((axis_last - first_day).days, 1)
    x_grid = []
    seen = set()
    for index in range(6):
        day = first_day + dt.timedelta(days=round(span_days * index / 5))
        label = f"{STAR_MONTHS[day.month]} {day.year:04d}"
        if label in seen:
            continue
        seen.add(label)
        x = 78 + ((day - first_day).days / span_days) * 888
        x_grid.append(f'  <text class="axis" x="{x:.1f}" y="486" text-anchor="middle">{label}</text>')
    last_y = f"{92 + (1 - total / maximum) * 362:.1f}"
    return y_grid + x_grid, last_y


def _star_validate_polyline(polyline, expected_last_y):
    tokens = polyline.split(" ")
    if len(tokens) < 2:
        raise ValueError("star-history polyline needs at least two points")
    prev_x, prev_y = 78.0, 454.0
    parsed = []
    for token in tokens:
        match = STAR_POINT_RE.fullmatch(token)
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


def validate_star_history(repo, evidence):
    if not REPO_RE.fullmatch(repo.encode()):
        raise ValueError("invalid star-history repository slug")
    try:
        text = blob(evidence["head"]).decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError("star-history SVG is not valid UTF-8") from error
    if text == _star_empty_svg(repo):
        return ""
    if "\r" in text or not text.endswith("\n"):
        raise ValueError("star-history SVG line endings invalid")
    lines = text[:-1].split("\n")
    if len(lines) < 27:
        raise ValueError("star-history SVG too short")
    desc_re = re.compile(
        rf'^  <desc id="desc">{re.escape(repo)} grew from its first recorded star on '
        r'([0-9]{4}-[0-9]{2}-[0-9]{2}) to ([1-9][0-9]*) (stars?) on '
        r'([0-9]{4}-[0-9]{2}-[0-9]{2})\.</desc>$'
    )
    match = desc_re.fullmatch(lines[2])
    if not match:
        raise ValueError("star-history description does not match repository or format")
    first_day = dt.date.fromisoformat(match.group(1))
    total = int(match.group(2))
    star_label = "star" if total == 1 else "stars"
    last_day = dt.date.fromisoformat(match.group(4))
    if match.group(3) != star_label or last_day < first_day:
        raise ValueError("star-history description counts or dates inconsistent")
    first_fmt = f"{first_day.day:02d} {STAR_MONTHS[first_day.month]} {first_day.year:04d}"
    last_fmt = f"{last_day.day:02d} {STAR_MONTHS[last_day.month]} {last_day.year:04d}"
    grid_lines, expected_last_y = _star_expected_grids(first_day, last_day, total)
    expected_prefix = [
        STAR_SVG_OPEN,
        f'  <title id="title">{repo} star history</title>',
        lines[2],
        *STAR_STYLE_LINES,
        '  <rect class="background" width="1000" height="520" rx="12"/>',
        f'  <text class="heading" x="78" y="42" font-family="-apple-system,BlinkMacSystemFont,\'Segoe UI\',sans-serif" font-size="24" font-weight="600">{repo}</text>',
        f'  <text class="axis" x="78" y="68">{total} {star_label} · {first_fmt} – {last_fmt}</text>',
        *grid_lines,
    ]
    if lines[:len(expected_prefix)] != expected_prefix:
        raise ValueError("star-history SVG header, style, or axes differ from generator")
    tail = lines[len(expected_prefix):]
    if len(tail) != 4 or tail[3] != "</svg>":
        raise ValueError("star-history SVG trailer differs from generator")
    poly_match = re.fullmatch(r'  <polyline class="line" points="([^"]+)"/>', tail[1])
    if not poly_match:
        raise ValueError("star-history polyline element differs from generator")
    polyline = poly_match.group(1)
    last_x, last_y = _star_validate_polyline(polyline, expected_last_y)
    if tail[0] != f'  <polygon class="area" points="78,454 {polyline} 966,454"/>':
        raise ValueError("star-history area polygon does not match polyline")
    if tail[2] != f'  <circle class="point" cx="{last_x}" cy="{last_y}" r="6"/>':
        raise ValueError("star-history end marker does not match final point")
    return ""


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--sync-ref":
            print(sync_ref(blob(json.load(sys.stdin)["head"]))[:40].decode())
        elif sys.argv[1] == "--sync-validate":
            print(validate_sync(sys.argv[2], json.load(sys.stdin)))
        elif sys.argv[1] == "--star-history-validate":
            print(validate_star_history(sys.argv[2], json.load(sys.stdin)))
        else:
            print(validate(sys.argv[1], sys.argv[2], json.load(sys.stdin)))
    except (ValueError, KeyError, TypeError, OSError, IndexError) as error:
        print(f"Routine content refused: {error}", file=sys.stderr)
        sys.exit(1)
