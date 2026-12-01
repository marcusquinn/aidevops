#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Focused stdlib regressions; PDF geometry is supplied without external tools."""

import argparse
import contextlib
import importlib.util
import io
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1] / ".agents" / "scripts"
sys.path.insert(0, str(SCRIPTS))
SPEC = importlib.util.spec_from_file_location("paginate", SCRIPTS / "document-paginate.py")
pg = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(pg)
odt = pg.odt_xml

STYLES = '''<office:document-styles
 xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
 xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
 xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0">
 <text:outline-style>
 <text:outline-level-style text:level="1" style:num-format="1"/>
 <text:outline-level-style text:level="2" style:num-format="1" text:display-levels="2"/>
 <text:outline-level-style text:level="3" style:num-format="1" text:display-levels="3"/>
 </text:outline-style></office:document-styles>'''
CONTENT = '''<office:document-content xmlns:office="office">
 <office:automatic-styles><style:style style:name="P1"/>
 <style:style style:name="AidevopsPB7"><style:paragraph-properties fo:break-before="page"/></style:style>
 </office:automatic-styles><office:body>
 <text:h text:outline-level="1">Chapter</text:h><text:p>Body</text:p>
 <text:h text:outline-level="2" text:style-name="P1">Introduction</text:h><text:p>Body</text:p>
 <text:h text:outline-level="3" text:style-name="P1">Details</text:h><text:p>Body</text:p>
 </office:body></office:document-content>'''


class PaginateTests(unittest.TestCase):
    def test_stranded_h2_h3_move_numbered_and_unnumbered(self):
        for numbered in (False, True):
            with self.subTest(numbered=numbered), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "doc.odt"
                with zipfile.ZipFile(path, "w") as archive:
                    archive.writestr("content.xml", CONTENT)
                    archive.writestr("styles.xml", STYLES if numbered else STYLES.replace('style:num-format="1"', 'style:num-format=""'))
                labels = ["1 ", "1.1 ", "1.1.1 "] if numbered else ["", "", ""]
                titles = ["Chapter", "Introduction", "Details"]

                def geometry(*_):
                    content = odt.read_content(path)
                    headings = odt.list_headings(content)
                    pages = [[(10, 20, labels[0] + titles[0]), (30, 40, "Body")]]
                    for index in (1, 2):
                        if odt.has_break(content, headings[index]):
                            pages.append([])
                        pages[-1].append((600, 615, labels[index] + titles[index]))
                        pages.append([(10, 25, "Section continues"), (30, 45, "Body")])
                    return pages

                args = argparse.Namespace(footer_pattern=pg.DEFAULT_FOOTER, line_height=15, max_passes=12)
                with patch.object(pg, "pdf_pages", side_effect=geometry), patch.object(pg, "lo_convert", return_value=Path(tmp) / "doc.pdf"), contextlib.redirect_stderr(io.StringIO()):
                    _, content, _, moved = pg.refine(pg.Workspace(path, Path(tmp), Path(tmp) / "profile", None), Path(tmp) / "doc.pdf", args)
                    self.assertEqual(moved, 2)
                    headings = odt.list_headings(content)
                    self.assertTrue(all(odt.has_break(content, h) for h in headings[1:]))
                    self.assertEqual(odt.break_counter(content), 9)
                    self.assertEqual(content.count('style:name="AidevopsPB8"'), 1)
                    self.assertEqual(content.count('style:name="AidevopsPB9"'), 1)

    def test_number_label_is_not_an_arbitrary_prefix(self):
        headings = [{"text": "introduction", "label": "1.1", "level": 2}]
        pages = [[(1, 2, "9.9 Introduction"), (3, 4, "1.1 Introduction")]]
        self.assertEqual(pg.match_headings(headings, pages), [(0, 1, 1)])
        wrapped = [(1, 2, "1.1 Introduction to"), (3, 4, "pagination")]
        self.assertEqual(pg.heading_extent("introduction to pagination", wrapped, 0, "1.1"), 1)

    def test_self_closing_style_does_not_inherit_following_break(self):
        heading = odt.list_headings(CONTENT)[1]
        self.assertFalse(odt.has_break(CONTENT, heading))

    def test_no_fixable_target_warns_with_heading_text(self):
        content = odt.add_break(CONTENT, odt.list_headings(CONTENT)[1], 8)
        headings = odt.list_headings(content)
        pages = [[(10, 20, "Chapter"), (30, 40, "Body"), (600, 615, "Introduction")], [(10, 25, "Section continues")]]
        args = argparse.Namespace(footer_pattern=pg.DEFAULT_FOOTER, line_height=15)
        output = io.StringIO()
        with patch.object(odt, "read_content", return_value=content), patch.object(pg.numbering, "numbered_headings", return_value=headings), patch.object(pg, "pdf_pages", return_value=pages), contextlib.redirect_stderr(output):
            self.assertIsNone(pg.analyse(None, None, args)[3])
        self.assertIn("heading 'introduction' is still stranded", output.getvalue())

    def test_timeout_and_argument_validation(self):
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("soffice", 300)) as run:
            with self.assertRaisesRegex(SystemExit, "soffice timed out"):
                pg.run_tool(["soffice", "--headless"])
            self.assertEqual(run.call_args.kwargs["timeout"], 300)
        for flag, value in (("--max-passes", "-1"), ("--max-passes", "1.5"), ("--line-height", "-1"), ("--line-height", "nan"), ("--line-height", "inf")):
            result = subprocess.run([sys.executable, str(SCRIPTS / "document-paginate.py"), "unused.odt", "-o", "unused.pdf", flag, value], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 2)
            self.assertIn(flag, result.stderr)
            self.assertNotIn("Traceback", result.stderr)
        self.assertEqual(pg.non_negative_int("0"), 0)
        self.assertEqual(pg.non_negative_float("0"), 0.0)


    def test_shell_missing_values(self):
        script = 'source "$1"; die() { printf "%s\\n" "$*"; exit 1; }; shift; cmd_paginate "$@"'
        for option in ("--output", "-o", "--footer-pattern", "--line-height", "--max-passes", "--odt-output"):
            result = subprocess.run(["bash", "-c", script, "test", str(SCRIPTS / "document-creation-convert-lib.sh"), option], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 1)
            self.assertIn(option + " requires a value", result.stdout)

    @unittest.skipUnless((shutil.which("soffice") or shutil.which("libreoffice")) and shutil.which("pdftotext"), "requires LibreOffice and poppler")
    def test_rendered_outline_headings_move(self):
        namespaces = '''xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
 xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
 xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0"
 xmlns:fo="urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0"'''
        styles = '''<office:document-styles %s office:version="1.2"><office:styles>
 <style:default-style style:family="paragraph"><style:paragraph-properties fo:line-height="14pt" fo:margin-top="0pt" fo:margin-bottom="0pt"/><style:text-properties fo:font-size="12pt"/></style:default-style>
 <text:outline-style style:name="Outline"><text:outline-level-style text:level="2" style:num-format="1"/><text:outline-level-style text:level="3" style:num-format="1"/></text:outline-style>
 </office:styles><office:automatic-styles><style:page-layout style:name="Page"><style:page-layout-properties fo:page-width="612pt" fo:page-height="792pt" fo:margin="72pt"/></style:page-layout></office:automatic-styles>
 <office:master-styles><style:master-page style:name="Standard" style:page-layout-name="Page"/></office:master-styles></office:document-styles>''' % namespaces
        for level in (2, 3):
            for numbered in (False, True):
                with self.subTest(level=level, numbered=numbered), tempfile.TemporaryDirectory() as tmp:
                    work = Path(tmp)
                    source = work / "source.odt"
                    content = '''<office:document-content %s office:version="1.2"><office:automatic-styles>
 <style:style style:name="Spacer" style:family="paragraph" style:master-page-name="Standard"><style:paragraph-properties fo:margin-bottom="570pt"/></style:style>
 <style:style style:name="Heading" style:family="paragraph"><style:paragraph-properties fo:keep-with-next="auto" fo:keep-together="auto"/></style:style>
 </office:automatic-styles><office:body><office:text><text:p text:style-name="Spacer">Before heading</text:p>
 <text:h text:style-name="Heading" text:outline-level="%d">Introduction</text:h>%s</office:text></office:body></office:document-content>''' % (namespaces, level, "<text:p>Section continues here.</text:p>" * 40)
                    with zipfile.ZipFile(source, "w") as archive:
                        archive.writestr("mimetype", "application/vnd.oasis.opendocument.text")
                        archive.writestr("content.xml", content)
                        archive.writestr("styles.xml", styles if numbered else styles.replace('style:num-format="1"', 'style:num-format=""'))
                        archive.writestr("META-INF/manifest.xml", '<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0"><manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.text"/><manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/><manifest:file-entry manifest:full-path="styles.xml" manifest:media-type="text/xml"/></manifest:manifest>')
                    args = argparse.Namespace(input=str(source), output=str(work / "final.pdf"), odt_output=str(work / "final.odt"), footer_pattern=pg.DEFAULT_FOOTER, line_height=14, max_passes=12)
                    log = io.StringIO()
                    with contextlib.redirect_stderr(log):
                        self.assertEqual(pg.paginate(args), 0)
                    self.assertIn("1 break(s) inserted", log.getvalue())
                    headings = pg.numbering.numbered_headings(work / "final.odt", odt.read_content(work / "final.odt"))
                    pages = pg.pdf_pages(work / "final.pdf", pg.DEFAULT_FOOTER)
                    matches = pg.match_headings(headings, pages)
                    self.assertEqual(matches[0][0:2], (1, 0))


if __name__ == "__main__":
    unittest.main()
