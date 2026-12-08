import sys
from pathlib import Path
import tempfile
import unittest


sys.path.insert(0, str(Path(__file__).parents[3] / "Scripts" / "verification"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import run_verification as verification
import verify_swiftlint as swiftlint_checker


class VerificationTests(unittest.TestCase):
    def test_structure_check_modes_keep_corpus_identity_full_only(self) -> None:
        full = {check.identifier for check in verification.STRUCTURE_CHECKS}
        quick = {
            check.identifier
            for check in verification.STRUCTURE_CHECKS
            if check.runs_in_quick_mode
        }

        self.assertIn("glass-usage", quick)
        self.assertIn("media-byte-stream-conformance", quick)
        self.assertIn("playback-issue-ownership", quick)
        self.assertIn("format-description-identity", full)
        self.assertNotIn("format-description-identity", quick)
        self.assertIn("ensure-test-services", full)
        self.assertNotIn("ensure-test-services", quick)

    def test_failure_names_deduplicate_issue_and_terminal_lines(self) -> None:
        output = """
Test expectedFailure() recorded an issue at Test.swift:1: failure
Test expectedFailure() failed after 0.1 seconds with 1 issue.
Test anotherFailure() failed after 0.1 seconds with 1 issue.
Test run with 12 tests in 2 suites failed after 1.0 seconds.
"""

        self.assertEqual(
            verification.failure_names(output),
            {"expectedFailure", "anotherFailure"},
        )
        self.assertEqual(
            verification.test_summary(output),
            verification.TestSummary(12, "failed"),
        )

    def test_timeout_marker_must_belong_to_the_intermittent_test_context(self) -> None:
        output = """
Test unrelated() recorded an issue: Timed out waiting for a sample
Test acceptedProResWithoutDisplayedFrameReportsRendererErrorVerbatim() failed after 2 seconds.
"""

        self.assertFalse(verification.test_failure_has_marker(
            output,
            "acceptedProResWithoutDisplayedFrameReportsRendererErrorVerbatim",
            ["Timed out"],
        ))

    def test_parity_accepts_only_named_media_statuses_and_zero_differences(self) -> None:
        results = [
            {"name": "good.mp4", "decode": "ok", "http": {}, "differences": {}},
            {
                "name": "known.mov",
                "decode": "probe_failed",
                "http": {},
                "differences": {},
            },
        ]

        passed, detail = verification.judge_source_parity(
            results,
            [{"name": "known.mov", "decode": "probe_failed"}],
        )

        self.assertTrue(passed)
        self.assertIn("0 transport differences", detail)

    def test_parity_rejects_unknown_status_and_transport_difference(self) -> None:
        results = [
            {
                "name": "unknown.mov",
                "decode": "timeout",
                "http": {},
                "differences": {"decode": ["timeout", "ok"]},
            },
        ]

        passed, detail = verification.judge_source_parity(results, [])

        self.assertFalse(passed)
        self.assertIn("transport differences", detail)
        self.assertIn("unaccepted media states", detail)

    def test_feature_gap_count_distinguishes_gaps_from_checker_failure(self) -> None:
        self.assertEqual(
            verification.feature_gap_count("  10 unguarded:\n", 1),
            10,
        )
        self.assertEqual(
            verification.feature_gap_count(
                "feature evidence coverage: 12 features\n"
                "  every declared evidence has an owner\n",
                0,
            ),
            0,
        )
        self.assertIsNone(verification.feature_gap_count("malformed feature map", 2))

    def test_log_retention_keeps_the_newest_run_directories(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            names = [
                "20260815T030000Z-1",
                "20260816T030000Z-2",
                "20260817T030000Z-3",
            ]
            for name in names:
                (root / name).mkdir()
            unrelated = root / "manual-notes"
            unrelated.mkdir()

            verification.retain_recent_runs(root, 2, root / names[-1])

            self.assertFalse((root / names[0]).exists())
            self.assertTrue((root / names[1]).is_dir())
            self.assertTrue((root / names[2]).is_dir())
            self.assertTrue(unrelated.is_dir())


class SwiftLintBaselineDiffTests(unittest.TestCase):
    def _entry(self, rel: str, rule: str, line_text: str, severity: str = "warning") -> dict[str, object]:
        return {
            "text": line_text,
            "violation": {
                "ruleIdentifier": rule,
                "severity": severity,
                "location": {"file": rel, "line": 1, "character": 1},
            },
        }

    def _violation(self, root: Path, rel: str, line: int, rule: str, severity: str = "Warning") -> dict[str, object]:
        return {
            "file": str(root / rel),
            "line": line,
            "character": 10,
            "rule_id": rule,
            "severity": severity,
            "type": "Rule",
            "reason": "reason",
        }

    def test_diff_detects_exact_match_added_removed_and_multiplicity(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "Sample.swift"
            target.write_text("let a = x!\nlet a = x!\nlet b = y!\n", encoding="utf-8")
            baseline = [
                self._entry("Sample.swift", "force_unwrapping", "let a = x!"),
                self._entry("Sample.swift", "force_unwrapping", "let a = x!"),
            ]
            live_match = [
                self._violation(root, "Sample.swift", 1, "force_unwrapping"),
                self._violation(root, "Sample.swift", 2, "force_unwrapping"),
            ]
            arriving, occurring, recorded = swiftlint_checker.diff_violations(live_match, baseline, root)
            self.assertEqual((arriving, occurring, recorded), ([], 2, 2))

            live_removed = [self._violation(root, "Sample.swift", 1, "force_unwrapping")]
            arriving, occurring, recorded = swiftlint_checker.diff_violations(live_removed, baseline, root)
            self.assertEqual(arriving, [])
            self.assertEqual((occurring, recorded), (1, 2))

            live_swapped = [
                self._violation(root, "Sample.swift", 1, "force_unwrapping"),
                self._violation(root, "Sample.swift", 3, "force_unwrapping"),
            ]
            arriving, occurring, recorded = swiftlint_checker.diff_violations(live_swapped, baseline, root)
            self.assertEqual(len(arriving), 1)
            self.assertIn("Sample.swift:3:10", arriving[0])
            self.assertEqual((occurring, recorded), (2, 2))

            live_extra_dup = [
                self._violation(root, "Sample.swift", 1, "force_unwrapping"),
                self._violation(root, "Sample.swift", 2, "force_unwrapping"),
                self._violation(root, "Sample.swift", 2, "force_unwrapping"),
            ]
            arriving, occurring, recorded = swiftlint_checker.diff_violations(live_extra_dup, baseline, root)
            self.assertEqual(len(arriving), 1)
            self.assertEqual((occurring, recorded), (3, 2))


if __name__ == "__main__":
    unittest.main()
