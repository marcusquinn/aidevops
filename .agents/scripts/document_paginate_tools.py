# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""External-tool wrappers for document-paginate.py (soffice, pandoc, input conversion)."""

import shutil
import subprocess  # nosec B404 - fixed argv lists, no shell
import sys
from pathlib import Path

TOOL_TIMEOUT = 300


def eprint(msg):
    print(msg, file=sys.stderr)


def soffice_cmd():
    found = shutil.which("soffice") or shutil.which("libreoffice")
    if not found:
        raise SystemExit("ERROR: LibreOffice (soffice) not found")
    return found


def run_tool(cmd):
    try:
        # List argv, no shell, resolved executable.
        return subprocess.run(  # nosec B603
            cmd, capture_output=True, text=True, timeout=TOOL_TIMEOUT
        )
    except subprocess.TimeoutExpired as exc:
        raise SystemExit("ERROR: %s timed out after %d seconds" % (Path(cmd[0]).name, TOOL_TIMEOUT)) from exc


def lo_convert(src, fmt, outdir, profile):
    cmd = [
        soffice_cmd(),
        "--headless",
        "-env:UserInstallation=" + Path(profile).resolve().as_uri(),
        "--convert-to",
        fmt,
        "--outdir",
        str(outdir),
        str(src),
    ]
    out = Path(outdir) / (Path(src).stem + "." + fmt)
    if out.resolve() == Path(src).resolve():
        raise SystemExit("ERROR: conversion output would overwrite its input")
    out.unlink(missing_ok=True)
    res = run_tool(cmd)
    if res.returncode != 0 or not out.is_file():
        raise SystemExit("ERROR: LibreOffice conversion to %s failed: %s" % (fmt, res.stderr.strip()))
    return out


def run_pandoc(src, dest):
    pandoc = shutil.which("pandoc")
    if not pandoc:
        raise SystemExit("ERROR: pandoc required for Markdown input")
    res = run_tool([pandoc, str(src), "-o", str(dest)])
    if res.returncode != 0:
        raise SystemExit("ERROR: pandoc failed: " + res.stderr.strip())


def docx_to_odt(src, dest, work, profile):
    tmp = work / "in"
    tmp.mkdir()
    local = tmp / ("doc" + src.suffix.lower())
    shutil.copyfile(src, local)
    shutil.move(str(lo_convert(local, "odt", tmp, profile)), dest)


def to_odt(src, work, profile):
    """Return a working ODT copy of the input (md, odt or docx)."""
    ext = src.suffix.lower().lstrip(".")
    dest = work / "doc.odt"
    if ext in ("md", "markdown"):
        run_pandoc(src, dest)
    elif ext == "odt":
        shutil.copyfile(src, dest)
    elif ext in ("docx", "doc"):
        docx_to_odt(src, dest, work, profile)
    else:
        raise SystemExit("ERROR: unsupported input type: ." + ext + " (use md, odt or docx)")
    return dest
