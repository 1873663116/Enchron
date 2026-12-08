#!/usr/bin/env python3

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import io
import json
import os
import re
import sys
import tokenize


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
TOOLS_VERSION = "// swift-tools-version"


@dataclass(frozen=True)
class Comment:
    line: int
    column: int
    token: str


def string_start(source: str, index: int) -> tuple[int, int] | None:
    hashes = 0
    while index + hashes < len(source) and source[index + hashes] == "#":
        hashes += 1
    quote = index + hashes
    if quote >= len(source) or source[quote] != '"':
        return None
    quotes = 3 if source.startswith('"""', quote) else 1
    return hashes, quotes


def skip_string(source: str, index: int, hashes: int, quotes: int) -> int:
    opening = hashes + quotes
    cursor = index + opening
    terminator = '"' * quotes + "#" * hashes
    while cursor < len(source):
        if source.startswith(terminator, cursor):
            return cursor + len(terminator)
        if hashes == 0 and quotes == 1 and source[cursor] == "\\":
            cursor += 2
        else:
            cursor += 1
    return len(source)


def is_doc_comment(source: str, index: int, marker: str) -> bool:
    """Whether the comment opening at `index` documents what it sits above.

    `///` and `/**` are the document-comment spellings for Swift and C. A doc
    comment describes the declaration beneath it - what the interface already
    is - and is the one place a reader looks for it, so it is not the prose this
    gate sends to the constraints documents. A longer run of the same character
    (`////`, `/***`) is a divider and stays reported.
    """
    if marker == "//":
        return source.startswith("///", index) and not source.startswith("////", index)
    return source.startswith("/**", index) and not source.startswith("/***", index)


SWIFT_COMMENT_TOKEN = re.compile(
    r'"""|(?P<hashes>#+)(?P<quotes>"""|")|"(?:\\[\s\S]|[^"\\])*(?:"|$)|//[^\n]*|/\*'
)
SWIFT_BLOCK_TOKEN = re.compile(r"/\*|\*/")
C_COMMENT_TOKEN = re.compile(
    r'"(?:\\[\s\S]|[^"\\])*(?:"|$)|\'(?:\\[\s\S]|[^\'\\])*(?:\'|$)|//[^\n]*|/\*[\s\S]*?(?:\*/|$)'
)
JSON_COMMENT_TOKEN = re.compile(
    r'"(?:\\[\s\S]|[^"\\])*(?:"|$)|(?P<comment>//|/\*)'
)


def _line_and_column(source: str, offset: int, last_offset: int, last_line: int) -> tuple[int, int]:
    line = last_line + source.count("\n", last_offset, offset)
    newline = source.rfind("\n", 0, offset)
    column = offset - newline
    return line, column


def swift_comments(source: str) -> tuple[Comment, ...]:
    if "//" not in source and "/*" not in source:
        return ()
    comments: list[Comment] = []
    cursor = 0
    length = len(source)
    last_offset = 0
    last_line = 1
    while cursor < length:
        match = SWIFT_COMMENT_TOKEN.search(source, cursor)
        if match is None:
            break
        start = match.start()
        token = match.group(0)
        if token.startswith("//"):
            if start == 0 and source.startswith(TOOLS_VERSION):
                cursor = match.end()
                continue
            if not is_doc_comment(source, start, "//"):
                line, column = _line_and_column(source, start, last_offset, last_line)
                last_offset = start
                last_line = line
                comments.append(Comment(line, column, "//"))
            cursor = match.end()
            continue
        if token == "/*":
            if not is_doc_comment(source, start, "/*"):
                line, column = _line_and_column(source, start, last_offset, last_line)
                last_offset = start
                last_line = line
                comments.append(Comment(line, column, "/*"))
            depth = 1
            pos = match.end()
            while depth and pos < length:
                bm = SWIFT_BLOCK_TOKEN.search(source, pos)
                if bm is None:
                    pos = length
                    break
                if bm.group(0) == "/*":
                    depth += 1
                else:
                    depth -= 1
                pos = bm.end()
            cursor = pos
            continue
        if token == '"""':
            close = source.find('"""', match.end())
            cursor = length if close < 0 else close + 3
            continue
        hashes = match.group("hashes")
        if hashes is not None:
            quotes = match.group("quotes")
            terminator = quotes + hashes
            close = source.find(terminator, match.end())
            cursor = length if close < 0 else close + len(terminator)
            continue
        cursor = match.end()
    return tuple(comments)


def python_comments(source: str) -> tuple[Comment, ...]:
    comments: list[Comment] = []
    try:
        tokens = tokenize.generate_tokens(io.StringIO(source).readline)
        for token in tokens:
            if token.type != tokenize.COMMENT:
                continue
            row, column = token.start
            if row == 1 and column == 0 and token.string.startswith("#!"):
                continue
            comments.append(Comment(row, column + 1, "#"))
    except (tokenize.TokenError, SyntaxError) as error:
        comments.append(Comment(1, 1, f"untokenizable source ({error})"))
    return tuple(comments)


GENERATED_PREFIXES = (
    ".scratch/",
    "TestEvidence/",
    "Config/regression/catalog-root/",
)
GENERATED_FILES = frozenset({"Config/regression/catalog-v2.json"})
GENERATED_SEGMENTS = frozenset({".build", ".swiftpm", "DerivedData"})
MACHINE_MANAGED_SUFFIXES = frozenset({".pbxproj"})
SCANNED_SUFFIXES = frozenset(
    {".swift", ".py", ".c", ".h", ".m", ".mm", ".sh", ".yml", ".yaml", ".plist", ".json"}
)
THIRD_PARTY_REGISTRY = REPOSITORY_ROOT / "Config/third_party_sources.json"


def third_party_prefixes() -> tuple[str, ...]:
    if not THIRD_PARTY_REGISTRY.is_file():
        return ()
    recorded = json.loads(THIRD_PARTY_REGISTRY.read_text(encoding="utf-8"))
    return tuple(recorded.get("paths", ()))


PRUNED_DIRECTORIES = frozenset(
    {
        ".git",
        ".build",
        ".swiftpm",
        "DerivedData",
        "node_modules",
        ".scratch",
        "TestEvidence",
        "SourcePackages",
        "checkouts",
    }
)


def read_first_party_files() -> list[tuple[Path, str]]:
    prefixes = third_party_prefixes()
    pruned_prefixes = tuple(
        prefix.rstrip("/") for prefix in (*prefixes, *GENERATED_PREFIXES)
    )
    root_str = str(REPOSITORY_ROOT)
    root_prefix_len = len(root_str) + 1
    selected: list[tuple[Path, str]] = []
    for directory, subdirectories, names in os.walk(root_str):
        rel_dir = "" if directory == root_str else directory[root_prefix_len:].replace(os.sep, "/")
        kept_dirs: list[str] = []
        in_packages = rel_dir == "Packages" or rel_dir.startswith("Packages/")
        for sub in subdirectories:
            if sub in PRUNED_DIRECTORIES:
                continue
            if in_packages and sub == "build":
                continue
            rel_sub = f"{rel_dir}/{sub}" if rel_dir else sub
            if any(
                rel_sub == prefix or rel_sub.startswith(prefix + "/")
                for prefix in pruned_prefixes
            ):
                continue
            kept_dirs.append(sub)
        subdirectories[:] = kept_dirs
        for name in names:
            dot = name.rfind(".")
            if dot <= 0:
                continue
            suffix = name[dot:]
            if suffix in MACHINE_MANAGED_SUFFIXES or suffix not in SCANNED_SUFFIXES:
                continue
            relative = f"{rel_dir}/{name}" if rel_dir else name
            if relative in GENERATED_FILES:
                continue
            if any(relative.startswith(prefix) for prefix in prefixes):
                continue
            if any(relative.startswith(prefix) for prefix in GENERATED_PREFIXES):
                continue
            path = Path(directory) / name
            try:
                source = path.read_text(encoding="utf-8")
            except (UnicodeDecodeError, OSError):
                continue
            selected.append((path, source))
    selected.sort(key=lambda item: item[0])
    return selected


def first_party_files() -> tuple[Path, ...]:
    return tuple(path for path, _ in read_first_party_files())


def c_comments(source: str) -> tuple[Comment, ...]:
    if "//" not in source and "/*" not in source:
        return ()
    comments: list[Comment] = []
    last_offset = 0
    last_line = 1
    for match in C_COMMENT_TOKEN.finditer(source):
        token = match.group(0)
        if token.startswith("//"):
            start = match.start()
            if not is_doc_comment(source, start, "//"):
                line, column = _line_and_column(source, start, last_offset, last_line)
                last_offset = start
                last_line = line
                comments.append(Comment(line, column, "//"))
        elif token.startswith("/*"):
            start = match.start()
            if not is_doc_comment(source, start, "/*"):
                line, column = _line_and_column(source, start, last_offset, last_line)
                last_offset = start
                last_line = line
                comments.append(Comment(line, column, "/*"))
    return tuple(comments)


def shell_comments(source: str) -> tuple[Comment, ...]:
    if "#" not in source:
        return ()
    comments: list[Comment] = []
    quote = ""
    escaped = False
    depth = 0
    for number, line in enumerate(source.splitlines(), start=1):
        index = 0
        while index < len(line):
            character = line[index]
            following = line[index + 1 : index + 2]
            if escaped:
                escaped = False
            elif character == "\\" and quote != "'":
                escaped = True
            elif quote:
                if character == quote:
                    quote = ""
            elif character in ("'", '"'):
                quote = character
            elif character == "$" and following == "{":
                depth += 1
                index += 1
            elif character == "}" and depth:
                depth -= 1
            elif character == "#" and depth == 0:
                if number == 1 and index == 0:
                    break
                if line[index - 1 : index] == "$":
                    index += 1
                    continue
                comments.append(Comment(number, index + 1, "#"))
                break
            index += 1
        quote = ""
        escaped = False
    return tuple(comments)


def yaml_comments(source: str) -> tuple[Comment, ...]:
    if "#" not in source:
        return ()
    comments: list[Comment] = []
    block_indent = -1
    for number, line in enumerate(source.splitlines(), start=1):
        stripped = line.lstrip()
        indent = len(line) - len(stripped)
        if block_indent >= 0:
            if stripped and indent <= block_indent:
                block_indent = -1
            else:
                continue
        quote = ""
        index = 0
        while index < len(line):
            character = line[index]
            if quote:
                if character == quote:
                    quote = ""
            elif character in ("'", '"'):
                quote = character
            elif character == "#" and (index == 0 or line[index - 1].isspace()):
                comments.append(Comment(number, index + 1, "#"))
                break
            index += 1
        if quote == "" and stripped.endswith(("|", ">", "|-", ">-", "|+", ">+")):
            block_indent = indent
    return tuple(comments)


def xml_comments(source: str) -> tuple[Comment, ...]:
    if "<!--" not in source:
        return ()
    comments: list[Comment] = []
    index = 0
    while True:
        start = source.find("<!--", index)
        if start < 0:
            break
        line = source.count("\n", 0, start) + 1
        column = start - source.rfind("\n", 0, start)
        comments.append(Comment(line, column, "<!--"))
        index = start + 4
    return tuple(comments)


def json_comments(source: str) -> tuple[Comment, ...]:
    if "//" not in source and "/*" not in source:
        return ()
    for match in JSON_COMMENT_TOKEN.finditer(source):
        marker = match.group("comment")
        if marker is not None:
            start = match.start()
            line = source.count("\n", 0, start) + 1
            column = start - source.rfind("\n", 0, start)
            return (Comment(line, column, marker),)
    return ()


def comments_for_source(suffix: str, source: str) -> tuple[Comment, ...]:
    if suffix == ".py":
        return python_comments(source)
    if suffix in (".c", ".h", ".m", ".mm"):
        return c_comments(source)
    if suffix == ".sh":
        return shell_comments(source)
    if suffix in (".yml", ".yaml"):
        return yaml_comments(source)
    if suffix == ".plist":
        return xml_comments(source)
    if suffix == ".json":
        return json_comments(source)
    return swift_comments(source)


def comments_in(path: Path) -> tuple[Comment, ...]:
    return comments_for_source(path.suffix, path.read_text(encoding="utf-8"))


def violations(paths: tuple[Path, ...]) -> list[str]:
    found: list[str] = []
    for path in paths:
        for comment in comments_in(path):
            relative = path.relative_to(REPOSITORY_ROOT)
            found.append(
                f"{relative}:{comment.line}:{comment.column}: "
                f"source comment {comment.token} is forbidden"
            )
    return found


LICENSE_HEADER = re.compile(
    r"copyright\s*(\(c\)|©|\d{4})|SPDX-License-Identifier|Licensed under", re.IGNORECASE
)


def _has_license_header(source: str) -> bool:
    pos = 0
    for _ in range(15):
        nxt = source.find("\n", pos)
        if nxt < 0:
            pos = len(source)
            break
        pos = nxt + 1
    return LICENSE_HEADER.search(source, 0, pos) is not None


def unregistered_license_headers(paths: tuple[Path, ...]) -> list[str]:
    found: list[str] = []
    for path in paths:
        if _has_license_header(path.read_text(encoding="utf-8")):
            relative = path.relative_to(REPOSITORY_ROOT)
            found.append(f"{relative}: carries a license header outside the registry")
    return found


def main() -> int:
    entries = read_first_party_files()
    comment_violations: list[str] = []
    license_violations: list[str] = []
    for path, source in entries:
        found_comments = comments_for_source(path.suffix, source)
        if found_comments:
            relative = path.relative_to(REPOSITORY_ROOT)
            for comment in found_comments:
                comment_violations.append(
                    f"{relative}:{comment.line}:{comment.column}: "
                    f"source comment {comment.token} is forbidden"
                )
        if _has_license_header(source):
            relative = path.relative_to(REPOSITORY_ROOT)
            license_violations.append(f"{relative}: carries a license header outside the registry")
    found = comment_violations + license_violations
    if found:
        for violation in found:
            print(f"error: {violation}", file=sys.stderr)
        print(
            "Move external constraints to the owning constraints document, "
            "put measured values behind named constants, and encode invariants "
            "in types or checks. A doc comment (/// or /**) describes the "
            "declaration it sits above and is allowed.",
            file=sys.stderr,
        )
        return 1
    print(f"{len(entries)} first-party text files carry no prose comments")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
