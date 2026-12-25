# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Runtime union checks and shared AST predicates for Python 3.9 compatibility."""

from __future__ import annotations

import ast


def uses_union_operator(annotation: ast.expr | None) -> bool:
    if annotation is None:
        return False
    return any(isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr)
               for node in ast.walk(annotation))


def is_guard(test: ast.expr) -> bool:
    """True for `TYPE_CHECKING`, `typing.TYPE_CHECKING` or `sys.version_info >= ...`."""
    if isinstance(test, ast.Name):
        return test.id == "TYPE_CHECKING"
    if isinstance(test, ast.Attribute):
        return test.attr == "TYPE_CHECKING"
    if isinstance(test, ast.Compare) and len(test.ops) == 1:
        left = test.left
        return (isinstance(left, ast.Attribute) and left.attr == "version_info"
                and isinstance(test.ops[0], (ast.Gt, ast.GtE)))
    return False


_TYPE_NAMES = frozenset({
    "object", "str", "int", "float", "complex", "bool", "bytes", "bytearray",
    "dict", "list", "tuple", "set", "frozenset", "type", "Any", "Callable",
    "Path", "Sequence", "Mapping", "Iterable", "Iterator", "Union", "Optional",
    "Type", "Literal", "Final", "ClassVar", "Dict", "List", "Tuple", "Set",
})
_ALIAS_HINT = ("guard the alias under 'if TYPE_CHECKING:' with "
               "'from __future__ import annotations' or use typing.Union/Optional")


def _name(expr: ast.expr) -> str:
    if isinstance(expr, ast.Name):
        return expr.id
    return expr.attr if isinstance(expr, ast.Attribute) else ""


def _type_operand(expr: ast.expr) -> bool:
    if isinstance(expr, ast.Constant):
        return expr.value is None
    if isinstance(expr, ast.Subscript):
        expr = expr.value
    return _name(expr) in _TYPE_NAMES


def _has_type_union(value: ast.expr) -> bool:
    # Do not infer a type from arbitrary names, flag attributes or indexing.
    return any(isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.BitOr)
               and (_type_operand(expr.left) or _type_operand(expr.right))
               for expr in ast.walk(value))


class RuntimeUnionExprFinder(ast.NodeVisitor):
    """Check alias values in module/class scope and runtime calls in all scopes."""

    def __init__(self) -> None:
        self.findings: list[tuple[int, str]] = []
        self._alias_scope = True

    def visit_If(self, node: ast.If) -> None:
        self.visit(node.test)
        if not is_guard(node.test):
            for statement in node.body:
                self.visit(statement)
        for statement in node.orelse:
            self.visit(statement)

    def _scope(self, node: ast.AST, aliases: bool) -> None:
        previous = self._alias_scope
        self._alias_scope = aliases
        self.generic_visit(node)
        self._alias_scope = previous

    def visit_FunctionDef(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        self._scope(node, False)

    visit_AsyncFunctionDef = visit_FunctionDef

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        self._scope(node, True)

    def visit_Assign(self, node: ast.Assign | ast.AnnAssign) -> None:
        value = node.value
        if (self._alias_scope and isinstance(value, (ast.BinOp, ast.Subscript))
                and _has_type_union(value)):
            self.findings.append((value.lineno, _ALIAS_HINT))
        if value is not None:
            self.visit(value)

    visit_AnnAssign = visit_Assign

    def visit_Call(self, node: ast.Call) -> None:
        name = _name(node.func)
        if name in {"isinstance", "issubclass"}:
            self._check_class_check(node, name)
        elif name == "cast" and node.args:
            self._check_type_argument(node.args[0])
        elif name == "TypeVar":
            self._check_typevar_bound(node)
        self.generic_visit(node)

    def _check_class_check(self, node: ast.Call, name: str) -> None:
        if len(node.args) >= 2 and uses_union_operator(node.args[1]):
            self.findings.append((node.lineno, f"use a tuple of types in {name}, e.g. (A, B)"))

    def _check_typevar_bound(self, node: ast.Call) -> None:
        for keyword in node.keywords:
            if keyword.arg == "bound":
                self._check_type_argument(keyword.value)

    def _check_type_argument(self, value: ast.expr) -> None:
        if uses_union_operator(value):
            self.findings.append((value.lineno, "use typing.Union/Optional for runtime type arguments"))
