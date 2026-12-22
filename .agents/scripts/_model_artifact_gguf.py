# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only, byte-capped GGUF v2/v3 header and chat-template parser."""

from __future__ import annotations

import struct
from pathlib import Path
from typing import BinaryIO

from _model_artifact_formats import CheckState, inspect_template_text

MAX_GGUF_KV_COUNT = 100_000
MAX_GGUF_ARRAY_ITEMS = 1_000_000
GGUF_TYPE_STRING = 8
GGUF_TYPE_ARRAY = 9

# GGUF scalar type byte widths (GGUF v2/v3 spec).
GGUF_SCALAR_SIZES: dict[int, int] = {
    0: 1,  # UINT8
    1: 1,  # INT8
    2: 2,  # UINT16
    3: 2,  # INT16
    4: 4,  # UINT32
    5: 4,  # INT32
    6: 4,  # FLOAT32
    7: 1,  # BOOL
    10: 8,  # UINT64
    11: 8,  # INT64
    12: 8,  # FLOAT64
}


class HeaderCapExceeded(Exception):
    """Raised when static header parsing exceeds the configured byte budget."""


class HeaderFormatError(Exception):
    """Raised when a binary artifact header is truncated or malformed."""


class BoundedReader:
    """Read-only file wrapper enforcing a strict upper bound on bytes read."""

    def __init__(self, handle: BinaryIO, limit: int) -> None:
        self._handle = handle
        self._limit = limit
        self.bytes_read = 0

    def read_exact(self, size: int) -> bytes:
        if size < 0:
            raise HeaderFormatError("negative read length")
        if self.bytes_read + size > self._limit:
            raise HeaderCapExceeded(f"header exceeds {self._limit} byte cap")
        data = self._handle.read(size)
        self.bytes_read += len(data)
        if len(data) < size:
            raise HeaderFormatError("unexpected EOF in header")
        return data

    def skip_exact(self, size: int) -> None:
        if size < 0:
            raise HeaderFormatError("negative skip length")
        if self.bytes_read + size > self._limit:
            raise HeaderCapExceeded(f"header exceeds {self._limit} byte cap")
        remaining = size
        while remaining > 0:
            chunk = self._handle.read(min(remaining, 65536))
            if not chunk:
                raise HeaderFormatError("unexpected EOF while skipping header value")
            self.bytes_read += len(chunk)
            remaining -= len(chunk)


def _gguf_read_string(reader: BoundedReader) -> str:
    (length,) = struct.unpack("<Q", reader.read_exact(8))
    return reader.read_exact(length).decode("utf-8", errors="replace")


def _gguf_skip_array(reader: BoundedReader, depth: int) -> None:
    elem_type, count = struct.unpack("<IQ", reader.read_exact(12))
    if count > MAX_GGUF_ARRAY_ITEMS:
        raise HeaderCapExceeded(f"GGUF array length {count} exceeds safety cap")
    if elem_type in GGUF_SCALAR_SIZES:
        reader.skip_exact(GGUF_SCALAR_SIZES[elem_type] * count)
        return
    for _ in range(count):
        _gguf_skip_value(reader, elem_type, depth + 1)


def _gguf_skip_value(reader: BoundedReader, value_type: int, depth: int = 0) -> None:
    if depth > 4:
        raise HeaderFormatError("nested GGUF array depth exceeded")
    if value_type in GGUF_SCALAR_SIZES:
        reader.skip_exact(GGUF_SCALAR_SIZES[value_type])
    elif value_type == GGUF_TYPE_STRING:
        (length,) = struct.unpack("<Q", reader.read_exact(8))
        reader.skip_exact(length)
    elif value_type == GGUF_TYPE_ARRAY:
        _gguf_skip_array(reader, depth)
    else:
        raise HeaderFormatError(f"unsupported GGUF metadata type {value_type}")


def _inspect_gguf_kv(reader: BoundedReader, kv_count: int, state: CheckState) -> None:
    templates_checked = 0
    for _ in range(kv_count):
        key = _gguf_read_string(reader)
        (val_type,) = struct.unpack("<I", reader.read_exact(4))
        if val_type == GGUF_TYPE_STRING and (key == "tokenizer.chat_template" or "chat_template" in key):
            templates_checked += 1
            inspect_template_text(_gguf_read_string(reader), f"GGUF:{key}", "gguf", state)
        else:
            _gguf_skip_value(reader, val_type)
    state.coverage.append(f"gguf_kv_metadata:{kv_count}")
    state.coverage.append(f"gguf_chat_templates:{templates_checked}")


def check_gguf(path: Path, max_header_bytes: int, state: CheckState) -> None:
    try:
        with path.open("rb") as handle:
            reader = BoundedReader(handle, max_header_bytes)
            if reader.read_exact(4) != b"GGUF":
                state.skipped.append("gguf_invalid_magic")
                return
            (version,) = struct.unpack("<I", reader.read_exact(4))
            if version not in (2, 3):
                state.skipped.append(f"gguf_unsupported_version:{version}")
                return
            _tensor_count, kv_count = struct.unpack("<QQ", reader.read_exact(16))
            if kv_count > MAX_GGUF_KV_COUNT:
                state.skipped.append(f"gguf_kv_count_exceeds_cap:{kv_count}")
                return
            state.coverage.append("gguf_header")
            _inspect_gguf_kv(reader, kv_count, state)
    except HeaderCapExceeded as exc:
        state.skipped.append(f"gguf_header_cap_exceeded:{exc}")
    except (HeaderFormatError, struct.error, OSError) as exc:
        state.skipped.append(f"gguf_parse_error:{exc}")
