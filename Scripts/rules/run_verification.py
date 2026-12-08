#!/usr/bin/env python3

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass, replace
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shlex
from concurrent.futures import ThreadPoolExecutor, as_completed
import shutil
import signal
import subprocess
import sys
import time


if str(Path(__file__).parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "verification"))

from enchron_artifact_paths import artifact_root, evidence_root

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
BASELINE_PATH = REPOSITORY_ROOT / "Config/verification_baseline.json"
DEFAULT_LOG_ROOT = artifact_root() / "Verification/runs"
PLAYBACK_CORE_SCRATCH = artifact_root() / "Verification/PlaybackCore"
TEST_FAILURE = re.compile(
    r"\bTest (?P<name>[A-Za-z_][A-Za-z0-9_]*)"
    r"(?:\([^)]*\))? (?:recorded an issue|failed after)"
)
TEST_SUMMARY = re.compile(
    r"\bTest run with (?P<count>\d+) tests?.*? "
    r"(?P<verdict>passed|failed) after"
)
RUN_DIRECTORY = re.compile(r"^\d{8}T\d{6}Z-\d+$")
LOCK_WAIT_SECONDS = float(os.environ.get("VERIFICATION_LOCK_WAIT_SECONDS", 1800))
STEP_SILENCE_SECONDS = float(os.environ.get("VERIFICATION_STEP_SILENCE_SECONDS", 900))


@dataclass(frozen=True)
class LayerResult:
    name: str
    state: str
    detail: str
    logs: tuple[str, ...] = ()


@dataclass(frozen=True)
class TestSummary:
    count: int
    verdict: str


@dataclass(frozen=True)
class StructureCheck:
    identifier: str
    filename: str
    runs_in_quick_mode: bool = True
    environment: str = ""
    authority: str = ""
    attribution: str = ""


ENVIRONMENTS = frozenset({"text", "toolchain", "simulator", "services"})
AUTHORITIES = frozenset({"blocking", "reporting", "precondition"})
ATTRIBUTIONS = frozenset({"product", "infrastructure", "release"})
DISCOVERED_TAGS = ("text", "blocking", "infrastructure")

SCRIPT_DIRECTORIES = (
    "Scripts/rules",
    "Scripts/verification",
    "Scripts/playback/formal",
)
MINIMUM_PYTHON = (3, 10)


def structure_check_path(filename: str) -> Path:
    for directory in SCRIPT_DIRECTORIES:
        candidate = REPOSITORY_ROOT / directory / filename
        if candidate.exists():
            return candidate
    raise FileNotFoundError(f"structure check not found in any script directory: {filename}")


STRUCTURE_CHECKS = (
    StructureCheck("design-source-architecture", "verify_design_source_architecture.py"),
    StructureCheck("package-membership", "verify_package_membership.py"),
    StructureCheck("playback-surface-structure", "verify_playback_surface_structure.py"),
    StructureCheck("stream-frame-pipeline", "verify_stream_frame_pipeline.py"),
    StructureCheck("browser-surface-structure", "verify_browser_surface_structure.py"),
    StructureCheck("browser-window-visibility", "verify_browser_window_visibility.py"),
    StructureCheck("format-description-ownership", "verify_format_description_ownership.py"),
    StructureCheck(
        "format-description-identity",
        "verify_format_description_identity.py",
        runs_in_quick_mode=False,
    ),
    StructureCheck("media-byte-stream", "verify_media_byte_stream.py"),
    StructureCheck("media-source-resolution", "check_media_source_resolution.py"),
    StructureCheck("lane-model-guards", "check_sync.py"),
    StructureCheck("demux-buffer-policy", "verify_demux_buffer_policy.py"),
    StructureCheck("subtitle-reads-interruptible", "verify_subtitle_reads_interruptible.py"),
    StructureCheck(
        "media-byte-stream-conformance",
        "verify_media_byte_stream_conformance.py",
    ),
    StructureCheck("media-discovery-admission", "verify_media_discovery_admission.py"),
    StructureCheck("glass-usage", "verify_glass_usage.py"),
    StructureCheck("documentation-references", "verify_documentation_references.py"),
    StructureCheck("localization-coverage", "verify_localizations.py"),
    StructureCheck("recording-extractor", "check_recording_extractor.py"),
    StructureCheck("memory-region-walk", "check_memory_region_walk.py"),
    StructureCheck(
        "playback-issue-ownership",
        "verify_playback_issue_ownership.py",
    ),
    StructureCheck(
        "product-source-comments",
        "verify_product_source_comments.py",
    ),
    StructureCheck(
        "test-service-identities",
        "verify_test_service_identities.py",
    ),
    StructureCheck(
        "release-test-channel-absent",
        "verify_release_test_channel_absent.py",
    ),
    StructureCheck(
        "release-surface",
        "verify_release_surface.py",
    ),
    StructureCheck(
        "debug-boundary",
        "verify_debug_boundary.py",
    ),
    StructureCheck(
        "test-target-membership",
        "verify_test_target_membership.py",
    ),
    StructureCheck(
        "playback-runtime-ownership",
        "verify_playback_runtime_ownership.py",
    ),
    StructureCheck("hover-region-clipping", "check_hover_region_clipping.py"),
    StructureCheck("ats-cleartext-policy", "check_ats_cleartext_policy.py"),
    StructureCheck(
        "visionpro-core-regression-plan",
        "verify_visionpro_core_regression_plan.py",
    ),
    StructureCheck(
        "xcodebuild-test-selection",
        "check_xcodebuild_test_selection.py",
    ),
    StructureCheck(
        "vision-test-suite-coverage",
        "check_vision_test_suite_coverage.py",
    ),
    StructureCheck(
        "scripts-inventory",
        "verify_scripts_inventory.py",
    ),
    StructureCheck(
        "ensure-test-services",
        "ensure_test_services.py",
        runs_in_quick_mode=False,
    ),
    StructureCheck("disc-image-format", "check_disc_image_format.py"),
    StructureCheck("bluray-corpus", "../build/verify_bluray_corpus.py", runs_in_quick_mode=False),
    StructureCheck(
        "dolby-vision-premises",
        "check_dolby_vision_premises.py",
        runs_in_quick_mode=False,
    ),
    StructureCheck(
        "media-byte-stream-foundation",
        "verify_media_byte_stream_foundation.py",
    ),
    StructureCheck(
        "organic-architecture-xcode",
        "verify_organic_architecture_xcode.sh",
    ),
    StructureCheck("swiftlint", "verify_swiftlint.py"),
    StructureCheck("unittest-main-guard", "verify_unittest_main_guard.py"),
    StructureCheck("no-literal-rfc1918", "check_no_literal_rfc1918.py"),
    StructureCheck("episode-switch-captures-frames", "check_episode_switch_captures_frames.py"),
)


CHECK_TAGS: dict[str, tuple[str, str, str]] = {
    "design-source-architecture": ("text", "blocking", "product"),
    "package-membership": ("toolchain", "blocking", "product"),
    "playback-surface-structure": ("text", "blocking", "product"),
    "stream-frame-pipeline": ("text", "blocking", "product"),
    "browser-surface-structure": ("text", "blocking", "product"),
    "browser-window-visibility": ("text", "blocking", "product"),
    "format-description-ownership": ("simulator", "blocking", "product"),
    "format-description-identity": ("simulator", "blocking", "product"),
    "media-byte-stream": ("simulator", "blocking", "product"),
    "demux-buffer-policy": ("simulator", "blocking", "product"),
    "subtitle-reads-interruptible": ("simulator", "blocking", "product"),
    "media-byte-stream-conformance": ("toolchain", "blocking", "product"),
    "media-discovery-admission": ("text", "blocking", "product"),
    "glass-usage": ("text", "blocking", "product"),
    "documentation-references": ("text", "blocking", "infrastructure"),
    "localization-coverage": ("text", "blocking", "infrastructure"),
    "recording-extractor": ("simulator", "blocking", "product"),
    "memory-region-walk": ("toolchain", "blocking", "product"),
    "playback-issue-ownership": ("text", "blocking", "product"),
    "product-source-comments": ("text", "blocking", "infrastructure"),
    "test-service-identities": ("text", "blocking", "release"),
    "release-test-channel-absent": ("text", "blocking", "release"),
    "release-surface": ("toolchain", "blocking", "release"),
    "debug-boundary": ("text", "blocking", "product"),
    "test-target-membership": ("toolchain", "blocking", "infrastructure"),
    "playback-runtime-ownership": ("text", "blocking", "product"),
    "hover-region-clipping": ("text", "blocking", "product"),
    "ats-cleartext-policy": ("text", "blocking", "product"),
    "visionpro-core-regression-plan": ("toolchain", "blocking", "infrastructure"),
    "xcodebuild-test-selection": ("toolchain", "blocking", "infrastructure"),
    "vision-test-suite-coverage": ("text", "blocking", "infrastructure"),
    "scripts-inventory": ("text", "blocking", "infrastructure"),
    "ensure-test-services": ("services", "precondition", "infrastructure"),
    "disc-image-format": ("toolchain", "blocking", "product"),
    "bluray-corpus": ("toolchain", "reporting", "product"),
    "dolby-vision-premises": ("toolchain", "blocking", "product"),
    "media-byte-stream-foundation": ("toolchain", "blocking", "product"),
    "organic-architecture-xcode": ("toolchain", "blocking", "product"),
    "swiftlint": ("toolchain", "blocking", "product"),
    "unittest-main-guard": ("text", "blocking", "infrastructure"),
    "no-literal-rfc1918": ("text", "blocking", "release"),
    "episode-switch-captures-frames": ("simulator", "blocking", "product"),
    "media-source-resolution": ("text", "blocking", "product"),
    "lane-model-guards": ("text", "blocking", "product"),
}

DISCOVERED_TAGS_OVERRIDES: dict[str, tuple[str, str, str]] = {
    "test-regression-environment-preflight": ("services", "precondition", "infrastructure"),
    "test-regression-human-session": ("services", "blocking", "infrastructure"),
    "test-regression-remote-faults": ("services", "blocking", "infrastructure"),
    "test-webdav-regression": ("services", "blocking", "infrastructure"),
    "test-regression-smb-source": ("services", "blocking", "infrastructure"),
}


def tagged(check: StructureCheck) -> StructureCheck:
    triple = CHECK_TAGS.get(check.identifier)
    if check.environment:
        return check
    if triple is None:
        return check
    return replace(
        check,
        environment=triple[0],
        authority=triple[1],
        attribution=triple[2],
    )


def untagged(checks: tuple[StructureCheck, ...]) -> list[str]:
    return [
        check.identifier
        for check in checks
        if check.environment not in ENVIRONMENTS
        or check.authority not in AUTHORITIES
        or check.attribution not in ATTRIBUTIONS
    ]


STRUCTURE_CHECKS = tuple(tagged(check) for check in STRUCTURE_CHECKS)


def load_baseline(path: Path = BASELINE_PATH) -> dict[str, object]:
    payload = json.loads(path.read_text(encoding="utf-8"))
    expected = payload.get("playbackCoreExpectedFailures")
    intermittent = payload.get("playbackCoreIntermittentTimeout")
    parity = payload.get("sourceParityKnownStatuses")
    if payload.get("version") != 1:
        raise ValueError("expected baseline version 1")
    if not isinstance(expected, list) or not all(isinstance(x, str) for x in expected):
        raise ValueError("playbackCoreExpectedFailures must be a string list")
    if len(expected) != len(set(expected)):
        raise ValueError("playbackCoreExpectedFailures contains duplicates")
    if not isinstance(intermittent, dict):
        raise ValueError("playbackCoreIntermittentTimeout must be an object")
    if not isinstance(intermittent.get("test"), str):
        raise ValueError("the intermittent timeout test name is missing")
    markers = intermittent.get("markers")
    if not isinstance(markers, list) or not markers or not all(
        isinstance(marker, str) for marker in markers
    ):
        raise ValueError("the intermittent timeout markers must be a string list")
    if not isinstance(parity, list):
        raise ValueError("sourceParityKnownStatuses must be a list")
    pairs: list[tuple[str, str]] = []
    for entry in parity:
        if not isinstance(entry, dict):
            raise ValueError("every source parity status must be an object")
        name = entry.get("name")
        decode = entry.get("decode")
        if not isinstance(name, str) or not isinstance(decode, str):
            raise ValueError("every source parity status needs name and decode strings")
        pairs.append((name, decode))
    if len(pairs) != len(set(pairs)):
        raise ValueError("sourceParityKnownStatuses contains duplicates")
    return payload


def interpreter_refusal(version: tuple[int, ...], executable: str) -> str | None:
    if tuple(version) >= MINIMUM_PYTHON:
        return None
    wanted = ".".join(str(part) for part in MINIMUM_PYTHON)
    found = ".".join(str(part) for part in version)
    return (
        f"the checks call zip(strict=True) and annotate unions as 'X | None', so they "
        f"need Python {wanted} or newer; {executable} is {found}. An interpreter this "
        "old turns one configuration problem into a scatter of unrelated-looking "
        "failures across the structure checks."
    )


def tool_environment() -> dict[str, str]:
    refusal = interpreter_refusal(sys.version_info[:3], sys.executable)
    if refusal is not None:
        raise ValueError(refusal)
    completed = subprocess.run(
        ["/usr/bin/xcode-select", "-p"],
        capture_output=True,
        text=True,
        check=True,
    )
    environment = os.environ.copy()
    environment["DEVELOPER_DIR"] = completed.stdout.strip()
    return environment


def swift_tool(environment: dict[str, str]) -> str:
    completed = subprocess.run(
        ["/usr/bin/xcrun", "--find", "swift"],
        capture_output=True,
        text=True,
        check=True,
        env=environment,
    )
    return completed.stdout.strip()


def run_logged(
    title: str,
    command: list[str],
    log_path: Path,
    environment: dict[str, str],
) -> tuple[int, str]:
    print(f"\n== {title} ==")
    print("$ " + shlex.join(command))
    log_path.parent.mkdir(parents=True, exist_ok=True)
    output: list[str] = []
    with log_path.open("w", encoding="utf-8") as sink:
        sink.write("$ " + shlex.join(command) + "\n")
        sink.flush()
        try:
            process = subprocess.Popen(
                command,
                cwd=REPOSITORY_ROOT,
                env=environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
                bufsize=1,
                start_new_session=True,
            )
        except OSError as error:
            message = f"could not start command: {error}\n"
            print(message, end="", file=sys.stderr)
            sink.write(message)
            return 127, message
        assert process.stdout is not None
        selector = selectors.DefaultSelector()
        selector.register(process.stdout, selectors.EVENT_READ)
        try:
            while True:
                if not selector.select(timeout=STEP_SILENCE_SECONDS):
                    message = (
                        f"no output for {STEP_SILENCE_SECONDS:.0f}s and still running;"
                        " terminating. A shared build directory can wedge a"
                        " subprocess on its own lock after the build completes.\n"
                    )
                    print(message, end="", file=sys.stderr)
                    sink.write(message)
                    output.append(message)
                    terminate(process)
                    return 124, "".join(output)
                line = process.stdout.readline()
                if not line:
                    break
                print(line, end="")
                sink.write(line)
                sink.flush()
                output.append(line)
        finally:
            selector.close()
            process.stdout.close()
        return process.wait(), "".join(output)


def terminate(process: subprocess.Popen[str]) -> None:
    for escalation in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(os.getpgid(process.pid), escalation)
        except (ProcessLookupError, PermissionError):
            try:
                process.send_signal(escalation)
            except ProcessLookupError:
                return
        try:
            process.wait(timeout=10)
            return
        except subprocess.TimeoutExpired:
            continue


def relative_log(path: Path, run_directory: Path) -> str:
    return path.relative_to(run_directory).as_posix()


def structure_check_command(filename: str) -> list[str]:
    path = structure_check_path(filename)
    if path.suffix == ".swift":
        return ["swift", str(path)]
    if path.suffix in (".sh", ".zsh"):
        return ["zsh", str(path)]
    return [sys.executable, str(path)]


def discovered_check(identifier: str, filename: str) -> StructureCheck:
    triple = DISCOVERED_TAGS_OVERRIDES.get(identifier, DISCOVERED_TAGS)
    return StructureCheck(
        identifier,
        filename,
        environment=triple[0],
        authority=triple[1],
        attribution=triple[2],
    )


def discovered_test_checks() -> tuple[StructureCheck, ...]:
    tests_root = REPOSITORY_ROOT / "Scripts/rules/tests"
    verification_tests = REPOSITORY_ROOT / "Scripts/verification/tests"
    console_tests = REPOSITORY_ROOT / "Scripts/console/tests"
    discovered = [
        discovered_check(path.stem.replace("_", "-"), f"tests/{path.name}")
        for path in sorted(tests_root.glob("test_*.py"))
    ]
    discovered.extend(
        discovered_check(path.stem.replace("_", "-"), f"../verification/tests/{path.name}")
        for path in sorted(verification_tests.glob("test_*.py"))
    )
    discovered.extend(
        discovered_check(path.stem.replace("_", "-"), f"../console/tests/{path.name}")
        for path in sorted(console_tests.glob("test_*.py"))
    )
    if not discovered:
        raise ValueError(f"no self-tests found under {tests_root}")
    return tuple(discovered)


def structure_worker_count(total: int) -> int:
    configured = os.environ.get("ENCHRON_STRUCTURE_WORKERS", "").strip()
    if configured.isdigit():
        return max(1, min(int(configured), total))
    available = os.cpu_count() or 8
    return max(1, min(max(8, available), total))


def services_available() -> bool:
    return os.environ.get("ENCHRON_TEST_SERVICES", "").strip() == "1"


def run_one_check(
    check: StructureCheck,
    run_directory: Path,
    environment: dict[str, str],
) -> tuple[StructureCheck, int, float, Path]:
    log = run_directory / "structure" / f"{check.identifier}.log"
    log.parent.mkdir(parents=True, exist_ok=True)
    command = structure_check_command(check.filename)
    started = time.monotonic()
    with log.open("w", encoding="utf-8") as sink:
        sink.write("$ " + shlex.join(command) + "\n")
        sink.flush()
        code = subprocess.run(
            command,
            cwd=REPOSITORY_ROOT,
            env=environment,
            stdout=sink,
            stderr=subprocess.STDOUT,
        ).returncode
    return check, code, time.monotonic() - started, log


INFRASTRUCTURE_PREFIXES = (
    ".github/",
    ".githooks/",
    "Config/",
    "Regression/",
    "Scripts/",
)
INFRASTRUCTURE_FILES = frozenset({".swiftlint.yml"})


def infrastructure_changed(changed: frozenset[str]) -> bool:
    return any(
        path in INFRASTRUCTURE_FILES or path.startswith(INFRASTRUCTURE_PREFIXES)
        for path in changed
    )


def git_output(
    arguments: list[str],
    environment: dict[str, str],
    repository: Path | None = None,
) -> str | None:
    completed = subprocess.run(
        ["git", *arguments],
        cwd=repository or REPOSITORY_ROOT,
        env=environment,
        capture_output=True,
        text=True,
    )
    if completed.returncode != 0:
        return None
    return completed.stdout


def git_changed_paths(
    arguments: list[str],
    environment: dict[str, str],
    repository: Path | None = None,
) -> frozenset[str] | None:
    output = git_output(arguments, environment, repository)
    if output is None:
        return None
    return frozenset(line for line in output.splitlines() if line)


def changed_paths(
    since: str,
    environment: dict[str, str],
    repository: Path | None = None,
) -> frozenset[str] | None:
    if not since:
        return None
    return git_changed_paths(
        ["diff", "--name-only", f"{since}...HEAD"], environment, repository
    )


def git_merge_base(
    first: str,
    second: str,
    environment: dict[str, str],
    repository: Path | None = None,
) -> str | None:
    output = git_output(["merge-base", first, second], environment, repository)
    if output is None or not output.strip():
        return None
    return output.strip()


def git_root_commit(
    revision: str,
    environment: dict[str, str],
    repository: Path | None = None,
) -> str | None:
    output = git_output(["rev-list", "--max-parents=0", revision], environment, repository)
    roots = [line for line in (output or "").splitlines() if line]
    return roots[-1] if roots else None


def staged_changed_paths(
    environment: dict[str, str], repository: Path | None = None
) -> frozenset[str] | None:
    return git_changed_paths(
        ["diff", "--cached", "--name-only"], environment, repository
    )


def event_changed_paths(
    event: str,
    environment: dict[str, str],
    repository: Path | None = None,
    remote_oid: str = "",
    base_ref: str = "main",
    local_oid: str = "HEAD",
) -> frozenset[str] | None:
    root = repository or REPOSITORY_ROOT
    if event == "commit":
        return staged_changed_paths(environment, root)
    if event == "push":
        remote_oid = remote_oid.strip()
        base = remote_oid if remote_oid.strip("0") else ""
        if not base:
            base = git_merge_base(
                "refs/remotes/origin/main", local_oid, environment, root
            ) or git_root_commit(local_oid, environment, root) or ""
        if not base:
            return None
        return git_changed_paths(
            ["diff", "--name-only", base, local_oid], environment, root
        )
    if event == "pr":
        base = git_merge_base(
            f"refs/remotes/origin/{base_ref}", local_oid, environment, root
        )
        if not base:
            return None
        return git_changed_paths(
            ["diff", "--name-only", base, local_oid], environment, root
        )
    if event == "merge":
        return git_changed_paths(
            ["diff", "--name-only", "HEAD", "MERGE_HEAD"], environment, root
        )
    return None


def listed_changed_paths(path: str) -> frozenset[str] | None:
    if not path:
        return None
    try:
        text = Path(path).read_text(encoding="utf-8")
    except OSError:
        return None
    return frozenset(line.strip() for line in text.splitlines() if line.strip())


def self_test_target(check: StructureCheck) -> str | None:
    if not check.identifier.startswith("test-"):
        return None
    name = Path(check.filename).name
    if not name.startswith("test_"):
        return None
    stem = name[len("test_") : -len(".py")]
    if check.filename.startswith("tests/"):
        return f"Scripts/rules/{stem}.py"
    if check.filename.startswith("../verification/tests/"):
        return f"Scripts/verification/{stem}.py"
    if check.filename.startswith("../console/tests/"):
        return f"Scripts/console/{stem}.py"
    return None


def is_self_test(check: StructureCheck) -> bool:
    return self_test_target(check) is not None


def skipped_tooling_self_tests(
    checks: tuple[StructureCheck, ...], changed: frozenset[str] | None
) -> frozenset[str]:
    if changed is None or infrastructure_changed(changed):
        return frozenset()
    return frozenset(
        check.identifier for check in checks if is_self_test(check)
    )


SHARED_LEXER_GROUPS = (
    ("media-discovery-admission", "playback-issue-ownership"),
    ("hover-region-clipping", "design-source-architecture"),
    ("product-source-comments", "test-service-identities"),
)


UNBATCHED_CHECKS = frozenset(
    {
        "vision-test-suite-coverage",
        "no-literal-rfc1918",
        "test-regression-remote-source",
        "test-fixture-registry",
        "test-console-merge-gate",
        "test-console-daemon",
        "test-transport-arguments",
        "test-product-source-comments",
        "test-test-service-identities",
    }
)


CHECK_WEIGHT_MS = {
    "test-regression-remote-source": 1600,
    "vision-test-suite-coverage": 800,
    "test-fixture-registry": 400,
    "no-literal-rfc1918": 320,
    "test-console-merge-gate": 300,
    "test-product-source-comments": 260,
    "product-source-comments": 240,
    "documentation-references": 220,
    "scripts-inventory": 220,
    "design-source-architecture": 200,
    "test-test-service-identities": 180,
    "test-service-identities": 160,
    "hover-region-clipping": 140,
    "media-discovery-admission": 130,
    "test-design-source-architecture": 120,
    "test-console-compiler": 100,
}


def check_weight(check: StructureCheck) -> int:
    return CHECK_WEIGHT_MS.get(check.identifier, 30)


def _batch_domain(check: StructureCheck) -> str:
    if check.filename.startswith("../console/tests/"):
        return "console-tests"
    if check.filename.startswith("../verification/tests/"):
        return "verification-tests"
    if check.filename.startswith("tests/"):
        return "rule-tests"
    return "rules"


def _pack_lpt(
    items: list[tuple[int, tuple[StructureCheck, ...]]],
    bucket_count: int,
) -> list[tuple[StructureCheck, ...]]:
    if not items:
        return []
    count = max(1, min(bucket_count, len(items)))
    buckets: list[list[StructureCheck]] = [[] for _ in range(count)]
    loads = [0] * count
    for weight, bundle in sorted(items, key=lambda entry: entry[0], reverse=True):
        target = min(range(count), key=lambda idx: loads[idx])
        buckets[target].extend(bundle)
        loads[target] += weight
    return [tuple(bucket) for bucket in buckets if bucket]


def structure_groups(
    checks: tuple[StructureCheck, ...], workers: int
) -> list[tuple[StructureCheck, ...]]:
    batched = tuple(check for check in checks if bundled(check))
    by_domain: dict[str, list[StructureCheck]] = {}
    for check in batched:
        by_domain.setdefault(_batch_domain(check), []).append(check)

    groups: list[tuple[StructureCheck, ...]] = []
    for domain, members in by_domain.items():
        if domain == "rules":
            member_by_id = {check.identifier: check for check in members}
            claimed: set[str] = set()
            items: list[tuple[int, tuple[StructureCheck, ...]]] = []
            for partners in SHARED_LEXER_GROUPS:
                present = tuple(
                    member_by_id[name] for name in partners if name in member_by_id
                )
                if present:
                    claimed.update(check.identifier for check in present)
                    items.append((sum(check_weight(c) for c in present), present))
            for check in members:
                if check.identifier not in claimed:
                    items.append((check_weight(check), (check,)))
            groups.extend(_pack_lpt(items, max(1, min(workers, 4))))
        elif domain == "rule-tests":
            items = [(check_weight(check), (check,)) for check in members]
            groups.extend(_pack_lpt(items, max(1, min(workers, 3))))
        else:
            groups.append(tuple(members))

    groups.sort(
        key=lambda group: sum(check_weight(check) for check in group),
        reverse=True,
    )
    return groups


def bundled(check: StructureCheck) -> bool:
    if check.identifier in UNBATCHED_CHECKS:
        return False
    return check.filename.endswith(".py")


def run_batch(
    checks: tuple[StructureCheck, ...],
    run_directory: Path,
    environment: dict[str, str],
) -> dict[str, tuple[int, float, Path]]:
    if not checks:
        return {}
    log_root = run_directory / "structure"
    log_root.mkdir(parents=True, exist_ok=True)
    report = log_root / f"batch-{checks[0].identifier}.json"
    scripts = [str(structure_check_path(check.filename)) for check in checks]
    command = [
        sys.executable,
        str(REPOSITORY_ROOT / "Scripts/rules/batch_runner.py"),
        str(log_root),
        str(report),
        *scripts,
    ]
    started = time.monotonic()
    subprocess.run(
        command,
        cwd=REPOSITORY_ROOT,
        env=environment,
        capture_output=True,
    )
    elapsed = time.monotonic() - started
    try:
        outcomes = json.loads(report.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        outcomes = {}
    found: dict[str, tuple[int, float, Path]] = {}
    for check in checks:
        name = Path(check.filename).name
        entry = outcomes.get(name)
        if isinstance(entry, dict):
            code = int(entry.get("code", 1))
            seconds = float(entry.get("seconds", elapsed))
        elif isinstance(entry, int):
            code = entry
            seconds = elapsed
        else:
            code = 1
            seconds = elapsed
        found[check.identifier] = (code, seconds, log_root / f"{Path(name).stem}.log")
    return found


def run_structure_checks(
    run_directory: Path,
    environment: dict[str, str],
    quick: bool,
    text_only: bool = False,
    changed: frozenset[str] | None = None,
) -> LayerResult:
    failures: list[str] = []
    logs: list[str] = []
    everything = STRUCTURE_CHECKS + discovered_test_checks()
    reachable = tuple(
        check for check in everything if not quick or check.runs_in_quick_mode
    )
    portable = services_available()
    checks = tuple(
        check
        for check in reachable
        if (portable or check.environment != "services")
        and (not text_only or check.environment == "text")
    )
    skipped_tooling = skipped_tooling_self_tests(checks, changed)
    if skipped_tooling:
        checks = tuple(
            check for check in checks if check.identifier not in skipped_tooling
        )
    unevaluated = tuple(check for check in everything if check not in checks)
    workers = structure_worker_count(len(checks))
    separate = sorted(
        (check for check in checks if not bundled(check)),
        key=check_weight,
        reverse=True,
    )
    groups = structure_groups(checks, workers)
    tasks: list[tuple[int, str, object]] = [
        (check_weight(check), "single", check) for check in separate
    ]
    tasks.extend(
        (sum(check_weight(check) for check in group), "batch", group)
        for group in groups
    )
    tasks.sort(key=lambda item: item[0], reverse=True)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [
            pool.submit(run_one_check, payload, run_directory, environment)
            if kind == "single"
            else pool.submit(run_batch, payload, run_directory, environment)
            for _, kind, payload in tasks
        ]
        outcomes: list[tuple[StructureCheck, int, float, Path]] = []
        for future in as_completed(futures):
            result = future.result()
            if isinstance(result, dict):
                for check in checks:
                    if check.identifier in result:
                        code, seconds, log = result[check.identifier]
                        outcomes.append((check, code, seconds, log))
            else:
                outcomes.append(result)
        for check, code, seconds, log in outcomes:
            logs.append(relative_log(log, run_directory))
            mark = "ok  " if code == 0 else "FAIL"
            print(f"  {mark} {check.identifier} {seconds:.1f}s", flush=True)
            if code != 0:
                failures.append(
                    f"{check.attribution}/{check.environment}: {check.identifier} exited {code}"
                )
    order = {name: index for index, name in enumerate(sorted(ATTRIBUTIONS))}
    failures.sort(key=lambda item: order.get(item.split("/", 1)[0], len(order)))
    mode_filtered = frozenset(
        check
        for check in unevaluated
        if (quick and not check.runs_in_quick_mode)
        or (text_only and check.environment != "text")
        or check.identifier in skipped_tooling
    )
    skipped_by_request = tuple(
        check
        for check in unevaluated
        if check in mode_filtered and check.identifier not in skipped_tooling
    )
    deferred_checks = tuple(check for check in unevaluated if check not in mode_filtered)
    if deferred_checks:
        deferred = ", ".join(check.identifier for check in deferred_checks)
        failures.append(f"unevaluated: {deferred}")
    if failures:
        return LayerResult(
            "Structure checks",
            "FAIL",
            "; ".join(failures),
            tuple(logs),
        )
    note = (
        ", ".join(check.identifier for check in skipped_by_request)
        if skipped_by_request
        else ""
    )
    detail = f"all {len(checks)} {'quick ' if quick else ''}checks passed"
    if note:
        detail = f"{detail}; outside this mode ({len(skipped_by_request)}): {note}"
    if skipped_tooling:
        detail = (
            f"{detail}; tooling self-tests skipped, CI and test infrastructure "
            f"unchanged ({len(skipped_tooling)}): "
            + ", ".join(sorted(skipped_tooling))
        )
    return LayerResult(
        "Structure checks",
        "PASS",
        detail,
        tuple(logs),
    )


def failure_names(output: str) -> set[str]:
    return {match.group("name") for match in TEST_FAILURE.finditer(output)}


def test_summary(output: str) -> TestSummary | None:
    matches = list(TEST_SUMMARY.finditer(output.replace("\r", "\n")))
    if not matches:
        return None
    match = matches[-1]
    return TestSummary(int(match.group("count")), match.group("verdict"))


def test_failure_has_marker(
    output: str,
    test_name: str,
    markers: list[str],
) -> bool:
    lines = output.replace("\r", "\n").splitlines()
    for index, line in enumerate(lines):
        if f"Test {test_name}" not in line:
            continue
        context_lines = [line]
        for following in lines[index + 1 : index + 4]:
            if "Test " in following:
                break
            context_lines.append(following)
        context = "\n".join(context_lines)
        if any(marker in context for marker in markers):
            return True
    return False


def discard_playback_core_scratch() -> bool:
    """Throw away the shared build directory after a step failed to report.

    A terminated `swift test` leaves that directory wedged, and every later run
    inherits it: the suite then fails a different handful of timing-sensitive
    tests each time, which reads as a flaky product rather than as stale state.
    Rebuilding costs minutes; a poisoned directory costs every run after it.
    """
    if not PLAYBACK_CORE_SCRATCH.exists():
        return False
    shutil.rmtree(PLAYBACK_CORE_SCRATCH, ignore_errors=True)
    return not PLAYBACK_CORE_SCRATCH.exists()


def run_playback_core_tests(
    run_directory: Path,
    environment: dict[str, str],
    baseline: dict[str, object],
) -> LayerResult:
    swift = swift_tool(environment)
    command = [
        swift,
        "test",
        "--no-parallel",
        "--package-path",
        str(REPOSITORY_ROOT / "Packages/PlaybackCore"),
        "--scratch-path",
        str(PLAYBACK_CORE_SCRATCH),
    ]
    log = run_directory / "playback-core-tests.log"
    code, output = run_logged("PlaybackCore full tests", command, log, environment)
    logs = [relative_log(log, run_directory)]
    summary = test_summary(output)
    if summary is None:
        discarded = discard_playback_core_scratch()
        return LayerResult(
            "PlaybackCore tests",
            "FAIL",
            f"full test summary is missing; command exited {code}"
            + ("; discarded the shared build directory" if discarded else ""),
            tuple(logs),
        )

    failures = failure_names(output)
    intermittent = baseline["playbackCoreIntermittentTimeout"]
    assert isinstance(intermittent, dict)
    intermittent_name = intermittent["test"]
    markers = intermittent["markers"]
    assert isinstance(intermittent_name, str) and isinstance(markers, list)
    if intermittent_name in failures:
        if not test_failure_has_marker(output, intermittent_name, markers):
            return LayerResult(
                "PlaybackCore tests",
                "FAIL",
                f"{intermittent_name} failed without the accepted timeout signature",
                tuple(logs),
            )
        rerun_log = run_directory / "playback-core-intermittent-rerun.log"
        rerun_code, rerun_output = run_logged(
            f"PlaybackCore retry: {intermittent_name}",
            [*command, "--skip-build", "--filter", intermittent_name],
            rerun_log,
            environment,
        )
        logs.append(relative_log(rerun_log, run_directory))
        rerun_summary = test_summary(rerun_output)
        if (
            rerun_code != 0
            or rerun_summary is None
            or rerun_summary.verdict != "passed"
            or intermittent_name in failure_names(rerun_output)
        ):
            return LayerResult(
                "PlaybackCore tests",
                "FAIL",
                f"{intermittent_name} did not pass its isolated timeout rerun",
                tuple(logs),
            )
        failures.remove(intermittent_name)

    expected = set(baseline["playbackCoreExpectedFailures"])
    unknown = sorted(failures - expected)
    missing = sorted(expected - failures)
    if unknown or missing:
        details: list[str] = []
        if unknown:
            details.append("new failures: " + ", ".join(unknown))
        if missing:
            details.append("baseline failures now absent: " + ", ".join(missing))
        return LayerResult(
            "PlaybackCore tests",
            "FAIL",
            "; ".join(details),
            tuple(logs),
        )

    expected_verdict = "failed" if expected else "passed"
    expected_zero = not expected
    if summary.verdict != expected_verdict or (code == 0) != expected_zero:
        return LayerResult(
            "PlaybackCore tests",
            "FAIL",
            f"test summary and exit code disagree with the baseline: {summary}, exit {code}",
            tuple(logs),
        )
    return LayerResult(
        "PlaybackCore tests",
        "PASS",
        f"{summary.count} tests completed; {len(expected)} expected failure names matched",
        tuple(logs),
    )


def judge_source_parity(
    results: object,
    known_statuses: list[dict[str, str]],
) -> tuple[bool, str]:
    if not isinstance(results, list) or not results:
        return False, "parity output has no media results"
    known = {(entry["name"], entry["decode"]) for entry in known_statuses}
    differences: list[str] = []
    unknown: list[str] = []
    accepted = 0
    for entry in results:
        if not isinstance(entry, dict):
            return False, "parity output contains a non-object result"
        name = entry.get("name")
        decode = entry.get("decode")
        if not isinstance(name, str) or not isinstance(decode, str):
            return False, "parity result is missing a name or decode status"
        if not isinstance(entry.get("http"), dict) or "differences" not in entry:
            return False, f"parity result lacks its HTTP comparison: {name}"
        if entry.get("differences"):
            differences.append(name)
        if decode in ("ok", "not_video"):
            continue
        if (name, decode) in known:
            accepted += 1
        else:
            unknown.append(f"{name} ({decode})")
    if differences or unknown:
        details: list[str] = []
        if differences:
            details.append(
                f"{len(differences)} transport differences: " + ", ".join(differences)
            )
        if unknown:
            details.append("unaccepted media states: " + ", ".join(unknown))
        return False, "; ".join(details)
    return (
        True,
        f"{len(results)} media results, 0 transport differences, "
        f"{accepted} known media states",
    )


def visionos_simulator_identifier(environment: dict[str, str]) -> str | None:
    listing = subprocess.run(
        ["xcrun", "simctl", "list", "devices", "available", "--json"],
        env=environment,
        capture_output=True,
        text=True,
    )
    if listing.returncode != 0:
        return None
    catalogue = json.loads(listing.stdout).get("devices", {})
    booted = None
    shutdown = None
    for runtime, devices in catalogue.items():
        if "xrOS" not in runtime and "visionOS" not in runtime:
            continue
        for device in devices:
            if device.get("state") == "Booted" and booted is None:
                booted = device["udid"]
            elif shutdown is None:
                shutdown = device["udid"]
    return booted or shutdown


def run_domain_tests(run_directory: Path, environment: dict[str, str]) -> LayerResult:
    log = run_directory / "domain-tests.log"
    identifier = visionos_simulator_identifier(environment)
    if identifier is None:
        return LayerResult(
            "Domain tests",
            "FAIL",
            "no visionOS simulator is available to run EnchronDomainTests",
        )
    command = [
        "xcodebuild",
        "test",
        "-project",
        str(REPOSITORY_ROOT / "Enchron.xcodeproj"),
        "-scheme",
        "EnchronDomainTests",
        "-testPlan",
        "EnchronDomain",
        "-destination",
        f"id={identifier}",
        "-derivedDataPath",
        str(artifact_root() / "DerivedData/DomainTests"),
    ]
    code, output = run_logged("domain tests", command, log, environment)
    summary = TEST_SUMMARY.search(output)
    logs = (relative_log(log, run_directory),)
    if summary is None:
        return LayerResult("Domain tests", "FAIL", f"no test summary; exited {code}", logs)
    if summary.group("verdict") != "passed":
        failures = sorted({match.group("name") for match in TEST_FAILURE.finditer(output)})
        detail = ", ".join(failures) if failures else "see the log"
        return LayerResult("Domain tests", "FAIL", f"failures: {detail}", logs)
    return LayerResult(
        "Domain tests", "PASS", f"{summary.group('count')} tests passed", logs
    )


"""Names that must not survive into the shipping Release binary. Each is a
whole-#if-DEBUG subsystem or a test seam: finding one as a symbol or as a
string means gating was removed or a new surface leaked past the source
checks."""
RELEASE_BINARY_FORBIDDEN = (
    "ENCHRON_",
    "PLAYBACKLAB_",
    "TestCommandChannel",
    "FakeFileDataSource",
    "AcousticCalibration",
    "ViewingStorageDiagnostics",
    "PlaybackSwitchStateRing",
    "MediaServerPlaybackEvidence",
    "SystemImportDeliveryDiagnostics",
    "ContainerIndexDebug",
    "DebugProbeJournal",
    "PlaybackAutomationStateProbe",
)


def run_release_binary_surface(
    run_directory: Path, environment: dict[str, str]
) -> LayerResult:
    """Build Enchron.app Release for a concrete visionOS simulator and scan
    the binary for forbidden names. A concrete destination matters:
    generic/platform=visionOS Simulator builds an x86_64+arm64 fat binary,
    and the x86_64 slice fails inside RealityKitScriptingMacros with
    'Unable to resolve module dependency' under explicit module builds."""
    log = run_directory / "release-binary-surface.log"
    identifier = visionos_simulator_identifier(environment)
    if identifier is None:
        return LayerResult(
            "Release binary surface",
            "FAIL",
            "no visionOS simulator is available for the Release build",
        )
    derived = artifact_root() / "DerivedData/ReleaseSurface"
    build = [
        "xcodebuild",
        "-project",
        str(REPOSITORY_ROOT / "Enchron.xcodeproj"),
        "-scheme",
        "Enchron",
        "-configuration",
        "Release",
        "-destination",
        f"id={identifier}",
        "build",
        "CODE_SIGNING_ALLOWED=NO",
        "-derivedDataPath",
        str(derived),
    ]
    code, output = run_logged("release binary surface", build, log, environment)
    logs = (relative_log(log, run_directory),)
    if code != 0:
        return LayerResult(
            "Release binary surface", "FAIL", f"release build exited {code}", logs
        )
    binary = (
        derived / "Build/Products/Release-xrsimulator/Enchron.app/Enchron"
    )
    if not binary.is_file():
        return LayerResult(
            "Release binary surface",
            "FAIL",
            f"built binary missing at {binary}",
            logs,
        )
    strings = subprocess.run(
        ["strings", "-a", str(binary)],
        env=environment,
        capture_output=True,
        text=True,
        errors="replace",
    )
    symbols = subprocess.run(
        ["nm", "-gU", str(binary)],
        env=environment,
        capture_output=True,
        text=True,
        errors="replace",
    )
    blob = strings.stdout + "\n" + symbols.stdout
    hits = sorted(
        {name for name in RELEASE_BINARY_FORBIDDEN if name in blob}
    )
    with log.open("a", encoding="utf-8") as sink:
        sink.write(f"binary: {binary}\n")
        sink.write(f"forbidden names found: {len(hits)}\n")
        for hit in hits:
            sink.write(f"  {hit}\n")
    if hits:
        return LayerResult(
            "Release binary surface",
            "FAIL",
            "shipping binary carries: " + ", ".join(hits),
            logs,
        )
    return LayerResult(
        "Release binary surface",
        "PASS",
        f"{len(RELEASE_BINARY_FORBIDDEN)} forbidden names absent from "
        "the Release binary",
        logs,
    )


def run_source_parity(
    run_directory: Path,
    environment: dict[str, str],
    baseline: dict[str, object],
) -> LayerResult:
    output_path = run_directory / "source-parity.json"
    log = run_directory / "source-parity.log"
    command = [
        sys.executable,
        str(REPOSITORY_ROOT / "Scripts/rules/verify_source_parity_matrix.py"),
        "--mode",
        "parity",
        "--scratch-path",
        str(PLAYBACK_CORE_SCRATCH),
        "--output",
        str(output_path),
    ]
    code, _ = run_logged("source parity", command, log, environment)
    logs = [relative_log(log, run_directory)]
    if output_path.is_file():
        logs.append(relative_log(output_path, run_directory))
    else:
        return LayerResult(
            "Source parity",
            "FAIL",
            f"result JSON is missing; command exited {code}",
            tuple(logs),
        )
    try:
        results = json.loads(output_path.read_text(encoding="utf-8"))
        known = baseline["sourceParityKnownStatuses"]
        assert isinstance(known, list)
        passed, detail = judge_source_parity(results, known)
    except (OSError, ValueError, json.JSONDecodeError, KeyError) as error:
        return LayerResult(
            "Source parity",
            "FAIL",
            f"could not judge parity output: {error}",
            tuple(logs),
        )
    if code not in (0, 1):
        passed = False
        detail = f"parity command exited unexpectedly with {code}; {detail}"
    return LayerResult(
        "Source parity",
        "PASS" if passed else "FAIL",
        detail,
        tuple(logs),
    )


def run_media_discovery_capability_matrix(
    run_directory: Path,
    environment: dict[str, str],
) -> LayerResult:
    log = run_directory / "media-discovery-capability-matrix.log"
    code, _ = run_logged(
        "media discovery capability matrix",
        [
            sys.executable,
            str(
                REPOSITORY_ROOT
                / "Scripts/rules/verify_media_discovery_capability_matrix.py"
            ),
            "--scratch-path",
            str(PLAYBACK_CORE_SCRATCH),
        ],
        log,
        environment,
    )
    return LayerResult(
        "Media discovery capability matrix",
        "PASS" if code == 0 else "FAIL",
        "all proven source combinations replayed" if code == 0 else f"checker exited {code}",
        (relative_log(log, run_directory),),
    )


def feature_gap_count(output: str, code: int) -> int | None:
    if code == 0 and "every declared evidence has an owner" in output:
        return 0
    match = re.search(r"^\s*(\d+) unguarded:$", output, flags=re.MULTILINE)
    if code == 1 and match:
        return int(match.group(1))
    return None


def run_feature_coverage(
    run_directory: Path,
    environment: dict[str, str],
) -> LayerResult:
    log = run_directory / "feature-evidence-coverage.log"
    code, output = run_logged(
        "feature evidence coverage",
        [
            sys.executable,
            str(REPOSITORY_ROOT / "Scripts/rules/verify_feature_evidence_coverage.py"),
        ],
        log,
        environment,
    )
    count = feature_gap_count(output, code)
    if count is None:
        return LayerResult(
            "Feature evidence coverage",
            "FAIL",
            f"checker did not produce a valid gap count; exit {code}",
            (relative_log(log, run_directory),),
        )
    return LayerResult(
        "Feature evidence coverage",
        "PASS",
        f"counted {count} unguarded evidence promises",
        (relative_log(log, run_directory),),
    )


def run_guard_selftests(
    run_directory: Path,
    environment: dict[str, str],
) -> LayerResult:
    log = run_directory / "guard-selftests.log"
    code, _ = run_logged(
        "guard self-tests",
        [
            sys.executable,
            str(REPOSITORY_ROOT / "Scripts/rules/verify_guard_selftests.py"),
        ],
        log,
        environment,
    )
    return LayerResult(
        "Guard self-tests",
        "PASS" if code == 0 else "FAIL",
        "all known bad samples were rejected" if code == 0 else f"checker exited {code}",
        (relative_log(log, run_directory),),
    )


def tracked_tree_fingerprint(environment: dict[str, str]) -> dict[str, str]:
    listing = subprocess.run(
        ["git", "status", "--porcelain", "--untracked-files=normal", "-z"],
        cwd=REPOSITORY_ROOT,
        env=environment,
        capture_output=True,
        text=True,
        check=True,
    )
    fingerprint: dict[str, str] = {}
    for entry in listing.stdout.split("\0"):
        if len(entry) < 4:
            continue
        relative = entry[3:]
        candidate = REPOSITORY_ROOT / relative
        if candidate.is_file():
            fingerprint[relative] = hashlib.sha256(candidate.read_bytes()).hexdigest()
        else:
            fingerprint[relative] = entry[:2]
    return fingerprint


def tree_hygiene(before: dict[str, str], after: dict[str, str]) -> LayerResult:
    changed = sorted(
        path for path in set(before) | set(after) if before.get(path) != after.get(path)
    )
    if changed:
        return LayerResult(
            "Tree hygiene",
            "FAIL",
            "the run changed files under version control: " + ", ".join(changed),
        )
    return LayerResult("Tree hygiene", "PASS", "the run left the worktree as it found it")


def install_git_hooks(environment: dict[str, str]) -> LayerResult:
    hook = REPOSITORY_ROOT / ".githooks/pre-push"
    if not hook.is_file() or not os.access(hook, os.X_OK):
        return LayerResult(
            "Git hook installation",
            "FAIL",
            f"pre-push hook is missing or not executable: {hook}",
        )
    read = subprocess.run(
        ["git", "config", "--local", "--get", "core.hooksPath"],
        cwd=REPOSITORY_ROOT,
        env=environment,
        capture_output=True,
        text=True,
    )
    current = read.stdout.strip() if read.returncode == 0 else None
    if current != ".githooks":
        configured = subprocess.run(
            ["git", "config", "--local", "core.hooksPath", ".githooks"],
            cwd=REPOSITORY_ROOT,
            env=environment,
            capture_output=True,
            text=True,
        )
        if configured.returncode != 0:
            return LayerResult(
                "Git hook installation",
                "FAIL",
                configured.stderr.strip() or "git config failed",
            )
        action = f"set core.hooksPath from {current!r} to '.githooks'"
    else:
        action = "core.hooksPath already points to '.githooks'"
    return LayerResult("Git hook installation", "PASS", action)


def skipped(name: str) -> LayerResult:
    return LayerResult(name, "SKIP", "omitted by --quick")


def retain_recent_runs(log_root: Path, retain: int, current: Path) -> None:
    candidates = sorted(
        path
        for path in log_root.iterdir()
        if path.is_dir() and RUN_DIRECTORY.fullmatch(path.name)
    )
    removable = [path for path in candidates if path != current]
    while len(candidates) > retain and removable:
        target = removable.pop(0)
        if target.parent.resolve() != log_root.resolve():
            raise RuntimeError(f"refusing to remove log directory outside {log_root}: {target}")
        shutil.rmtree(target)
        candidates.remove(target)


def write_summary(
    run_directory: Path,
    started_at: str,
    quick: bool,
    environment: dict[str, str],
    results: list[LayerResult],
) -> None:
    payload = {
        "version": 1,
        "startedAt": started_at,
        "finishedAt": datetime.now(timezone.utc).isoformat(),
        "mode": "quick" if quick else "full",
        "repository": str(REPOSITORY_ROOT),
        "developerDirectory": environment["DEVELOPER_DIR"],
        "layers": [asdict(result) for result in results],
        "verdict": "failed" if any(result.state == "FAIL" for result in results) else "passed",
    }
    (run_directory / "summary.json").write_text(
        json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )


def print_summary(results: list[LayerResult], run_directory: Path) -> bool:
    print("\n== Verification summary ==")
    for result in results:
        print(f"[{result.state}] {result.name}: {result.detail}")
    failed = any(result.state == "FAIL" for result in results)
    print(f"[{'FAIL' if failed else 'PASS'}] Overall verdict")
    print(f"Logs: {run_directory}")
    return not failed


def requested_changes(
    arguments: argparse.Namespace, environment: dict[str, str]
) -> frozenset[str] | None:
    if arguments.changed_list:
        return listed_changed_paths(arguments.changed_list)
    if arguments.event:
        return event_changed_paths(
            arguments.event,
            environment,
            remote_oid=arguments.remote_oid,
            base_ref=arguments.base_ref,
            local_oid=arguments.local_oid,
        )
    if arguments.changed_staged:
        return staged_changed_paths(environment)
    return changed_paths(arguments.changed_since, environment)


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run Enchron's layered local verification gate."
    )
    parser.add_argument(
        "--quick",
        action="store_true",
        help=(
            "run quick structure checks and PlaybackCore full tests only; "
            "the media-corpus format identity check runs only in full mode"
        ),
    )
    parser.add_argument(
        "--text-only",
        action="store_true",
        help="run only the checks that need nothing but the repository text",
    )
    parser.add_argument(
        "--changed-since",
        default="",
        help=(
            "a revision to diff against; the tooling self-tests run only when "
            "CI or test infrastructure paths changed"
        ),
    )
    parser.add_argument(
        "--changed-staged",
        action="store_true",
        help="take the changed paths from the index; used by the commit hook",
    )
    parser.add_argument(
        "--changed-list",
        default="",
        help="a file listing changed repository paths; used by the push hook",
    )
    parser.add_argument(
        "--event",
        choices=("commit", "push", "pr", "merge"),
        default="",
        help="take the changed paths from a CI event and its comparison base",
    )
    parser.add_argument("--remote-oid", default="", help="the remote tip for a push")
    parser.add_argument("--base-ref", default="main", help="the PR target branch name")
    parser.add_argument("--local-oid", default="HEAD", help="the pushed or head revision")
    parser.add_argument("--log-root", type=Path, default=DEFAULT_LOG_ROOT)
    parser.add_argument("--retain-runs", type=int, default=14)
    arguments = parser.parse_args()
    if arguments.retain_runs < 1:
        parser.error("--retain-runs must be at least 1")
    return arguments


def lock_holders(lock_path: Path) -> str:
    try:
        listing = subprocess.run(
            ["/usr/sbin/lsof", "-t", str(lock_path)],
            capture_output=True,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    holders = listing.stdout.split()
    return ", ".join(holders) if holders else "unknown"


def acquire_lock(lock, lock_path: Path) -> bool:
    """Take the gate's exclusive lock, naming the holder rather than hanging.

    Every worktree shares one lock and one build directory, so a wedged run
    blocks every later run and every push through the pre-push hook. Waiting
    forever in silence makes that indistinguishable from slow work.
    """
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except OSError as error:
        if error.errno not in (errno.EACCES, errno.EAGAIN):
            raise
    print(
        f"Verification lock held by pid {lock_holders(lock_path)}:"
        f" {lock_path}\nWaiting up to {LOCK_WAIT_SECONDS:.0f}s.",
        flush=True,
    )
    deadline = time.monotonic() + LOCK_WAIT_SECONDS
    while time.monotonic() < deadline:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            print("Verification lock acquired.", flush=True)
            return True
        except OSError as error:
            if error.errno not in (errno.EACCES, errno.EAGAIN):
                raise
        time.sleep(2)
    print(
        f"FAIL Verification lock still held by pid {lock_holders(lock_path)}"
        f" after {LOCK_WAIT_SECONDS:.0f}s. Inspect or kill that run, then retry.",
        file=sys.stderr,
        flush=True,
    )
    return False


def main() -> int:
    sys.stdout.reconfigure(line_buffering=True)
    arguments = parse_arguments()
    log_root = arguments.log_root.resolve()
    log_root.mkdir(parents=True, exist_ok=True)
    lock_path = log_root / ".verification.lock"
    started = datetime.now(timezone.utc)
    run_id = started.strftime("%Y%m%dT%H%M%SZ") + f"-{os.getpid()}"
    run_directory = log_root / run_id

    with lock_path.open("a+", encoding="utf-8") as lock:
        if not acquire_lock(lock, lock_path):
            return 1
        run_directory.mkdir()
        print(f"Mode: {'quick' if arguments.quick else 'full'}")
        print(f"Repository: {REPOSITORY_ROOT}")
        print(f"Run logs: {run_directory}")
        try:
            environment = tool_environment()
            timings_directory = run_directory / "timings"
            timings_directory.mkdir()
            environment["ENCHRON_TIMINGS_DIRECTORY"] = str(timings_directory)
            baseline = load_baseline()
        except (OSError, ValueError, json.JSONDecodeError, subprocess.SubprocessError) as error:
            result = LayerResult("Gate configuration", "FAIL", str(error))
            results = [result]
            write_summary(
                run_directory,
                started.isoformat(),
                arguments.quick,
                {"DEVELOPER_DIR": "unknown"},
                results,
            )
            print_summary(results, run_directory)
            return 1

        tree_before = tracked_tree_fingerprint(environment)
        results = [install_git_hooks(environment)]
        results.append(
            run_structure_checks(
                run_directory,
                environment,
                arguments.quick,
                arguments.text_only,
                requested_changes(arguments, environment),
            )
        )
        if arguments.text_only:
            write_summary(
                run_directory,
                started.isoformat(),
                arguments.quick,
                {"DEVELOPER_DIR": environment.get("DEVELOPER_DIR", "unknown")},
                results,
            )
            print_summary(results, run_directory)
            return 0 if all(result.state != "FAIL" for result in results) else 1
        try:
            results.append(
                run_playback_core_tests(run_directory, environment, baseline)
            )
        except (OSError, subprocess.SubprocessError) as error:
            results.append(LayerResult("PlaybackCore tests", "FAIL", str(error)))
        results.append(run_guard_selftests(run_directory, environment))
        if arguments.quick:
            results.extend(
                [
                    skipped("Domain tests"),
                    skipped("Release binary surface"),
                    skipped("Source parity"),
                    skipped("Media discovery capability matrix"),
                    skipped("Feature evidence coverage"),
                ]
            )
        else:
            try:
                results.append(run_domain_tests(run_directory, environment))
            except (OSError, subprocess.SubprocessError) as error:
                results.append(LayerResult("Domain tests", "FAIL", str(error)))
            try:
                results.append(
                    run_release_binary_surface(run_directory, environment)
                )
            except (OSError, subprocess.SubprocessError) as error:
                results.append(
                    LayerResult("Release binary surface", "FAIL", str(error))
                )
            results.append(run_source_parity(run_directory, environment, baseline))
            results.append(
                run_media_discovery_capability_matrix(run_directory, environment)
            )
            results.append(run_feature_coverage(run_directory, environment))
        results.append(tree_hygiene(tree_before, tracked_tree_fingerprint(environment)))

        write_summary(
            run_directory,
            started.isoformat(),
            arguments.quick,
            environment,
            results,
        )
        retain_recent_runs(log_root, arguments.retain_runs, run_directory)
        passed = print_summary(results, run_directory)
        return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
