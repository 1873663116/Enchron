#!/usr/bin/env python3

"""One Swift lexer for every checker that has to look past comments and strings.

The offsets and the newlines survive masking, so a caller can report a position
in the original file while reading the masked copy.
"""

from __future__ import annotations

from functools import lru_cache
import re


STRING_START_PATTERN = re.compile(r'(?P<hashes>#+)?(?P<quotes>"""|")')
SIMPLE_MASK_PATTERN = re.compile(r'//[^\n]*|"[^"]*(?:"|$)')
NONCODE_TOKEN_PATTERN = re.compile(r'//[^\n]*|/\*|(?P<hashes>#+)?(?P<quotes>"""|")')
BLOCK_COMMENT_TOKEN_PATTERN = re.compile(r"/\*|\*/")


def _mask_preserving_newlines(segment: str) -> str:
    if "\n" not in segment:
        return " " * len(segment)
    return "\n".join(" " * len(line) for line in segment.split("\n"))


def _sub_mask_preserving_newlines(match: re.Match[str]) -> str:
    segment = match.group(0)
    if "\n" not in segment:
        return " " * len(segment)
    return "\n".join(" " * len(line) for line in segment.split("\n"))


def _advance_block_comment(source: str, position: int) -> int:
    depth = 1
    length = len(source)
    while depth and position < length:
        token = BLOCK_COMMENT_TOKEN_PATTERN.search(source, position)
        if token is None:
            return length
        if token.group(0) == "/*":
            depth += 1
        else:
            depth -= 1
        position = token.end()
    return position


@lru_cache(maxsize=None)
def mask_noncode(source: str) -> str:
    if "/*" not in source and '"""' not in source and '#"' not in source:
        if "//" not in source and '"' not in source:
            return source
        return SIMPLE_MASK_PATTERN.sub(_sub_mask_preserving_newlines, source)
    chunks: list[str] = []
    cursor = 0
    length = len(source)
    while cursor < length:
        match = NONCODE_TOKEN_PATTERN.search(source, cursor)
        if match is None:
            chunks.append(source[cursor:])
            break
        start = match.start()
        if start > cursor:
            chunks.append(source[cursor:start])
        token = match.group(0)
        if token.startswith("//"):
            chunks.append(" " * len(token))
            cursor = match.end()
        elif token == "/*":
            end = _advance_block_comment(source, match.end())
            chunks.append(_mask_preserving_newlines(source[start:end]))
            cursor = end
        else:
            hashes = match.group("hashes") or ""
            quotes = match.group("quotes")
            closing = quotes + hashes
            close_index = source.find(closing, match.end())
            end = length if close_index < 0 else close_index + len(closing)
            chunks.append(_mask_preserving_newlines(source[start:end]))
            cursor = end
    return "".join(chunks)


@lru_cache(maxsize=None)
def mask_comments_only(source: str) -> str:
    if "//" not in source and "/*" not in source:
        return source
    chunks: list[str] = []
    cursor = 0
    length = len(source)
    while cursor < length:
        match = NONCODE_TOKEN_PATTERN.search(source, cursor)
        if match is None:
            chunks.append(source[cursor:])
            break
        start = match.start()
        if start > cursor:
            chunks.append(source[cursor:start])
        token = match.group(0)
        if token.startswith("//"):
            chunks.append(" " * len(token))
            cursor = match.end()
        elif token == "/*":
            end = _advance_block_comment(source, match.end())
            chunks.append(_mask_preserving_newlines(source[start:end]))
            cursor = end
        else:
            hashes = match.group("hashes") or ""
            quotes = match.group("quotes")
            closing = quotes + hashes
            pos = match.end()
            if not hashes and quotes == '"':
                while pos < length:
                    ch = source[pos]
                    if ch == "\\":
                        pos += 2
                        continue
                    if ch == '"':
                        pos += 1
                        break
                    pos += 1
                end = min(pos, length)
            else:
                close_index = source.find(closing, pos)
                end = length if close_index < 0 else close_index + len(closing)
            chunks.append(source[start:end])
            cursor = end
    return "".join(chunks)
