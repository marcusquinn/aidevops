#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Exercise the Python 3.9 compatibility checker through its CLI."""

from __future__ import annotations

import io
import runpy
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

CHECKER = Path(__file__).resolve().parents[1] / "python-annotation-compat-check.py"
FUTURE = "from __future__ import annotations\n"


class CompatibilityTests(unittest.TestCase):
    def check_source(self, source: str, hint: str = "") -> None:
        stdout, stderr = io.StringIO(), io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "sample.py"
            path.write_text(source, encoding="utf-8")
            with patch.object(sys, "path", [str(CHECKER.parent), *sys.path]):
                main = runpy.run_path(str(CHECKER))["main"]
            with redirect_stdout(stdout), redirect_stderr(stderr):
                status = main([str(path)])
        self.assertEqual(stderr.getvalue(), "")
        self.assertEqual(status, int(bool(hint)), stdout.getvalue())
        if hint:
            self.assertIn(hint, stdout.getvalue())
        else:
            self.assertEqual(stdout.getvalue(), "")

    def test_runtime_aliases(self) -> None:
        for source in (
            "Alias = dict[str, Any] | None",
            "Alias = Callable[[str], tuple[int, dict[str, Any] | None]]",
            "Alias: TypeAlias = ApiResult | dict[str, Any]",
            "class C:\n    Alias = str | None",
            "if TYPE_CHECKING:\n    pass\nelse:\n    Alias = int | str",
        ):
            with self.subTest(source=source):
                self.check_source(FUTURE + source, "if TYPE_CHECKING:")

    def test_runtime_calls(self) -> None:
        for call in ("isinstance(x, int | str)", "issubclass(cls, Foo | Bar)"):
            with self.subTest(call=call):
                self.check_source(FUTURE + f"def f():\n    return {call}", "tuple of types")
        self.check_source("T = TypeVar('T', bound=int | str)", "typing.Union")
        self.check_source(FUTURE + "x = typing.cast(str | None, y)", "typing.Union")

    def test_guarded_and_postponed(self) -> None:
        self.check_source(FUTURE + """
if TYPE_CHECKING:
    Alias = dict[str, Any] | None
if typing.TYPE_CHECKING:
    from typing import TypeGuard
if sys.version_info >= (3, 10):
    Alias = int | str
    isinstance(x, int | str)
class C:
    value: str | None
def f(x: int | str) -> 'str | None':
    y: str | None = None
""")

    def test_value_operations(self) -> None:
        self.check_source("""
flags = re.IGNORECASE | re.MULTILINE
mode = os.O_CREAT | os.O_WRONLY
mask = 1 | 2
merged = a | b
combined = {"a"} | {"b"}
data = {"a": 1} | {"b": 2}
indexed = values[0] | values[1]
""")

    def test_existing_checks(self) -> None:
        self.check_source("def f(x: int | str): pass", "from __future__ import annotations")
        self.check_source("def f():\n    local: int | str")
        self.check_source(FUTURE + "from typing import TypeGuard", "typing.TypeGuard")


if __name__ == "__main__":
    unittest.main()
