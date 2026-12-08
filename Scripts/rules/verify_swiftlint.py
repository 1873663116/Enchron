#!/usr/bin/env python3

"""SwiftLint runs on every Xcode build and no gate has ever read its output.

The custom architecture guards in .swiftlint.yml are already errors and already
pass. What accumulated unseen was the built-in style set. This holds the count
against a baseline the same way the design source rule does: a finding outside
the baseline fails, a baseline entry that no longer occurs fails, and the
baseline can only be rewritten smaller.
"""

from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import shutil
import subprocess
import sys

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
CONFIGURATION = REPOSITORY_ROOT / ".swiftlint.yml"
BASELINE = REPOSITORY_ROOT / "Config/swiftlint_baseline.json"


def run(arguments: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["swiftlint", "lint", "--quiet", "--config", str(CONFIGURATION), *arguments],
        cwd=REPOSITORY_ROOT,
        capture_output=True,
        text=True,
    )


def load_baseline(path: Path = BASELINE) -> list[dict[str, object]]:
    if not path.is_file():
        return []
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, list):
        raise ValueError(f"baseline {path} must be a JSON list")
    return data


def baseline_size() -> int:
    return len(load_baseline())


def relative_file_path(raw_file: str, root: Path = REPOSITORY_ROOT) -> str:
    candidate = Path(raw_file)
    try:
        return candidate.relative_to(root).as_posix()
    except ValueError:
        pass
    try:
        return candidate.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return raw_file


def source_line_text(
    raw_file: str,
    line_number: int,
    line_cache: dict[str, list[str]],
    root: Path = REPOSITORY_ROOT,
) -> str:
    lines = line_cache.get(raw_file)
    if lines is None:
        path = Path(raw_file)
        if not path.is_absolute():
            path = root / path
        try:
            lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            lines = []
        line_cache[raw_file] = lines
    if 1 <= line_number <= len(lines):
        return lines[line_number - 1]
    return ""


def format_violation(violation: dict[str, object]) -> str:
    raw_file = str(violation.get("file") or "<unknown>")
    line = violation.get("line")
    character = violation.get("character")
    severity = str(violation.get("severity") or "warning").lower()
    kind = str(violation.get("type") or violation.get("rule_id") or "SwiftLint")
    reason = str(violation.get("reason") or "")
    rule_id = str(violation.get("rule_id") or "")
    location = f"{raw_file}:{line}:{character}" if character is not None else f"{raw_file}:{line}"
    return f"{location}: {severity}: {kind} Violation: {reason} ({rule_id})"


def diff_violations(
    violations: list[dict[str, object]],
    baseline_entries: list[dict[str, object]],
    root: Path = REPOSITORY_ROOT,
) -> tuple[list[str], int, int]:
    remaining: Counter[tuple[str, str, str, str]] = Counter()
    for entry in baseline_entries:
        violation = entry.get("violation")
        if not isinstance(violation, dict):
            continue
        location = violation.get("location")
        if not isinstance(location, dict):
            continue
        key = (
            str(location.get("file") or ""),
            str(violation.get("ruleIdentifier") or ""),
            str(violation.get("severity") or "").lower(),
            str(entry.get("text") or ""),
        )
        remaining[key] += 1

    line_cache: dict[str, list[str]] = {}
    arriving: list[str] = []
    for violation in violations:
        raw_file = str(violation.get("file") or "")
        line_value = violation.get("line")
        line_number = line_value if isinstance(line_value, int) else 0
        key = (
            relative_file_path(raw_file, root),
            str(violation.get("rule_id") or ""),
            str(violation.get("severity") or "").lower(),
            source_line_text(raw_file, line_number, line_cache, root),
        )
        if remaining[key] > 0:
            remaining[key] -= 1
        else:
            arriving.append(format_violation(violation))
    return arriving, len(violations), len(baseline_entries)


def parse_json_violations(completed: subprocess.CompletedProcess[str]) -> list[dict[str, object]] | None:
    stdout = completed.stdout.strip()
    if not stdout:
        if completed.returncode == 0:
            return []
        return None
    try:
        parsed = json.loads(stdout)
    except json.JSONDecodeError:
        return None
    if not isinstance(parsed, list):
        return None
    if completed.returncode != 0 and not parsed:
        return None
    return parsed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--write-baseline",
        action="store_true",
        help="rewrite the baseline, refusing any rewrite that would grow it",
    )
    arguments = parser.parse_args(argv)

    if shutil.which("swiftlint") is None:
        print("swiftlint is not installed; brew install swiftlint", file=sys.stderr)
        return 1

    baseline_entries = load_baseline()
    recorded = len(baseline_entries)
    completed = run(["--reporter", "json"])
    violations = parse_json_violations(completed)
    if violations is None:
        detail = completed.stderr.strip() or completed.stdout.strip() or f"swiftlint exited {completed.returncode}"
        print(detail, file=sys.stderr)
        return 1

    occurring = len(violations)
    if arguments.write_baseline:
        if occurring > recorded:
            print(
                f"refusing to widen the baseline from {recorded} to {occurring}; "
                "fix the code or turn the rule off with a reason",
                file=sys.stderr,
            )
            return 1
        written = run(["--write-baseline", str(BASELINE)])
        if written.returncode != 0:
            detail = written.stderr.strip() or written.stdout.strip()
            if detail:
                print(detail, file=sys.stderr)
            return 1
        print(f"Wrote {occurring} baselined violation(s) to {BASELINE}")
        return 0

    arriving, occurring, recorded = diff_violations(violations, baseline_entries)
    if arriving:
        print("\n".join(arriving), file=sys.stderr)
        print(f"{len(arriving)} violation(s) outside the baseline", file=sys.stderr)
        return 1
    if occurring < recorded:
        print(
            f"baseline records {recorded} violation(s) but only {occurring} remain; "
            f"run {Path(__file__).name} --write-baseline to shrink it",
            file=sys.stderr,
        )
        return 1
    print(f"SwiftLint passed: {recorded} baselined violation(s), none new")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
