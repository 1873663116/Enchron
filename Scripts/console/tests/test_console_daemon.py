import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

CONSOLE_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CONSOLE_ROOT))

import build_tier as build_tier_module
import cli as cli_module
import daemon as daemon_module
import engine as engine_module
import known as known_module
import machine as machine_module
from model import Step


class DaemonProtocolTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.target = "SIM-TEST-UDID"
        (self.root / ".console").mkdir(parents=True, exist_ok=True)

    def tearDown(self) -> None:
        self.directory.cleanup()

    def test_a_missing_socket_reports_an_error_instead_of_raising(self) -> None:
        answer = daemon_module.request(self.root, {"op": "ping"}, self.target, timeout=1)
        self.assertEqual(answer["kind"], "error")

    def test_an_unknown_op_is_refused(self) -> None:
        server = daemon_module.Server(self.root, "target")
        answer = server._handle({"op": "rearrange-everything"})
        self.assertEqual(answer["kind"], "error")
        self.assertIn("rearrange-everything", answer["message"])

    def test_ping_answers_with_the_pid(self) -> None:
        server = daemon_module.Server(self.root, "target")
        answer = server._handle({"op": "ping"})
        self.assertEqual(answer["kind"], "result")
        self.assertIn("pid", answer["value"])

    def test_each_target_gets_its_own_short_socket_path(self) -> None:
        first = daemon_module.socket_path(self.root, "SIM-ONE")
        second = daemon_module.socket_path(self.root, "SIM-TWO")
        self.assertNotEqual(first, second)
        self.assertLess(len(str(first)), 100)
        self.assertEqual(first.suffix, ".sock")

    def test_the_same_target_resolves_to_the_same_socket(self) -> None:
        first = daemon_module.socket_path(self.root, self.target)
        second = daemon_module.socket_path(self.root, self.target)
        self.assertEqual(first, second)


class KnownFailureTests(unittest.TestCase):
    def test_a_declared_phrase_turns_a_failure_into_a_known_one(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Config/console").mkdir(parents=True)
            (root / "Config/console/known-failures.md").write_text(
                '---\n' + json.dumps({
                    "schema": "enchron.console.known-failures",
                    "schemaVersion": 1,
                    "failures": [
                        {"id": "known:tidal", "unit": "unit:example@1", "match": "CancellationError"}
                    ],
                }) + '\n---\n',
                encoding="utf-8",
            )
            step = SimpleNamespace(ok=False, detail="step threw CancellationError")
            found = known_module.matching(root, "unit:example@1", [step])
            self.assertIsNotNone(found)
            self.assertEqual(found["id"], "known:tidal")

    def test_an_undeclared_unit_stays_a_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Config/console").mkdir(parents=True)
            (root / "Config/console/known-failures.md").write_text(
                '---\n' + json.dumps({"failures": []}) + '\n---\n', encoding="utf-8"
            )
            step = SimpleNamespace(ok=False, detail="something broke")
            self.assertIsNone(known_module.matching(root, "unit:example@1", [step]))


class AwaitFieldTests(unittest.TestCase):
    def test_one_probe_can_check_several_fields(self) -> None:
        observed = {"presentation": "window", "mediaName": "clip.mkv"}
        self.assertTrue(
            engine_module._await_matches(
                observed, "", {"presentation": "window", "mediaName": "clip.mkv"}, "equals"
            )
        )

    def test_one_mismatched_field_refuses_the_wait(self) -> None:
        observed = {"presentation": "window", "mediaName": "other.mkv"}
        self.assertFalse(
            engine_module._await_matches(
                observed, "", {"presentation": "window", "mediaName": "clip.mkv"}, "equals"
            )
        )


class SettlingTests(unittest.TestCase):
    def test_a_transient_miss_is_retried(self) -> None:
        answer = {"kind": "result", "value": {"ok": False, "detail": "The requested element exists but is not currently hittable."}}
        self.assertFalse(engine_module._settled(answer))

    def test_a_real_failure_is_not_retried(self) -> None:
        answer = {"kind": "result", "value": {"ok": False, "detail": "The identifier is not in the allowlist."}}
        self.assertTrue(engine_module._settled(answer))

    def test_a_healthy_journal_is_not_recovered(self) -> None:
        answer = {"kind": "result", "value": {"ok": True, "detail": "App command probeStatus completed."}}
        self.assertFalse(engine_module._journal_unhealthy(answer))

    def test_an_unhealthy_journal_is_recovered(self) -> None:
        answer = {"kind": "result", "value": {"ok": False, "detail": "The DEBUG probe journal is unhealthy."}}
        self.assertTrue(engine_module._journal_unhealthy(answer))


class RecoveryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        (self.root / ".console").mkdir(parents=True, exist_ok=True)
        self.channel = daemon_module.Channel(self.root, "SIM-TEST-UDID")
        self.channel.session_ready = True
        self.channel.ready = {"sessionID": "session-1"}
        self.calls: list[str] = []
        self.original_send = daemon_module.transport.send_command
        self.original_alive = self.channel.alive
        self.original_recover = self.channel._recover

    def tearDown(self) -> None:
        daemon_module.transport.send_command = self.original_send
        self.channel.alive = self.original_alive
        self.channel._recover = self.original_recover
        self.directory.cleanup()

    def test_a_dead_runner_is_recovered_once_and_the_call_retried(self) -> None:
        answers = [
            {"success": False, "stage": "runnerGone", "message": "runner gone"},
            {"success": True, "message": "Element tapped."},
        ]

        def send(_arguments):
            self.calls.append("send")
            return answers.pop(0)

        self.channel.alive = lambda: True
        self.channel._recover = lambda: {"restarted": True}
        daemon_module.transport.send_command = send
        answer, ok, detail = self.channel.invoke("tap", "X", None)
        self.assertTrue(ok)
        self.assertEqual(detail, "Element tapped.")
        self.assertEqual(len(self.calls), 2)
        self.assertEqual(answer["recovery"], {"restarted": True})

    def test_a_second_failure_is_reported_without_another_retry(self) -> None:
        def send(_arguments):
            self.calls.append("send")
            return {"success": False, "stage": "runnerGone", "message": "runner gone"}

        self.channel.alive = lambda: True
        self.channel._recover = lambda: {"restarted": True}
        daemon_module.transport.send_command = send
        _, ok, detail = self.channel.invoke("tap", "X", None)
        self.assertFalse(ok)
        self.assertEqual(detail, "runner gone")
        self.assertEqual(len(self.calls), 2)

    def test_a_non_recoverable_failure_is_not_retried(self) -> None:
        self.channel.alive = lambda: True
        self.channel._recover = lambda: self.fail("recovery must not run")

        def send(_arguments):
            self.calls.append("send")
            return {"success": False, "stage": "refused", "message": "no such identifier"}

        daemon_module.transport.send_command = send
        _, ok, detail = self.channel.invoke("tap", "X", None)
        self.assertFalse(ok)
        self.assertEqual(detail, "no such identifier")
        self.assertEqual(len(self.calls), 1)


class DaemonSocketTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.target = "SIM-TEST-UDID"
        (self.root / ".console").mkdir(parents=True, exist_ok=True)
        self.server = daemon_module.Server(self.root, self.target)
        self.thread = threading.Thread(target=self.server.serve, daemon=True)

    def tearDown(self) -> None:
        daemon_module.request(self.root, {"op": "stop"}, self.target, timeout=2)
        self.thread.join(timeout=5)
        self.directory.cleanup()

    def test_a_ping_travels_over_the_socket(self) -> None:
        self.thread.start()
        self._await_socket()
        answer = daemon_module.request(self.root, {"op": "ping"}, self.target, timeout=5)
        self.assertEqual(answer["kind"], "result")

    def test_the_socket_is_private_to_the_owner(self) -> None:
        self.thread.start()
        path = self._await_socket()
        mode = path.stat().st_mode & 0o777
        self.assertEqual(mode, 0o600)

    def _await_socket(self) -> Path:
        import time

        path = daemon_module.socket_path(self.root, self.target)
        deadline = time.time() + 10
        while time.time() < deadline:
            if path.exists():
                return path
            time.sleep(0.02)
        self.fail("the daemon socket never appeared")


if __name__ == "__main__":
    unittest.main()


class AwaitComparisonTests(unittest.TestCase):
    def test_equality_matches_only_the_same_value(self) -> None:
        self.assertTrue(
            engine_module._await_matches({"mode": "playing"}, "mode", "playing", "equals")
        )
        self.assertFalse(
            engine_module._await_matches({"mode": "playing"}, "mode", "paused", "equals")
        )

    def test_a_threshold_compares_numbers(self) -> None:
        self.assertTrue(
            engine_module._await_matches({"position": "12.5"}, "position", 10, "atLeast")
        )
        self.assertFalse(
            engine_module._await_matches({"position": "9.5"}, "position", 10, "atLeast")
        )

    def test_a_threshold_rejects_an_unparsable_value(self) -> None:
        self.assertFalse(
            engine_module._await_matches({"position": "unknown"}, "position", 10, "atLeast")
        )

    def test_an_empty_field_compares_the_whole_value(self) -> None:
        self.assertTrue(engine_module._await_matches({"": "grid"}, "", "grid", "equals"))
        self.assertFalse(
            engine_module._await_matches({"": "grid"}, "", "list", "equals")
        )

    def test_a_dotted_path_walks_into_nested_payloads(self) -> None:
        payload = {"matchedElement": {"value": "alpha=1;beta=2"}}
        self.assertEqual(
            engine_module._resolve_field(payload, "matchedElement.value"),
            "alpha=1;beta=2",
        )
        self.assertIsNone(engine_module._resolve_field(payload, "matchedElement.absent"))


class FastAliveTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.channel = daemon_module.Channel(self.root, "SIM-ALIVE-TEST")

    def test_self_launched_runner_checks_poll_without_calling_scoped(self) -> None:
        fake_runner = SimpleNamespace(pid=42424, poll=lambda: None)
        self.channel.runner = fake_runner
        self.channel.session_ready = True
        self.channel.ready = {"sessionID": "sess-live"}
        self.channel._remember(42424, "sess-live")
        self.channel.scoped = lambda: self.fail("scoped() must not run for self-launched runner")
        self.channel._ready = lambda: {"sessionID": "sess-live"}
        self.assertTrue(self.channel.alive())

        fake_runner.poll = lambda: 0
        self.assertFalse(self.channel.alive())
        self.assertFalse(self.channel.session_ready)

    def test_foreign_runner_session_mismatch_invalidates_alive(self) -> None:
        fake_runner = SimpleNamespace(pid=42424, poll=lambda: None)
        self.channel.runner = fake_runner
        self.channel.session_ready = True
        self.channel.ready = {"sessionID": "sess-owned"}
        self.channel._remember(42424, "sess-owned")
        self.channel._ready = lambda: {"sessionID": "sess-foreign"}
        self.assertFalse(self.channel.alive())

    def test_adopted_pid_uses_fast_liveness_after_adoption(self) -> None:
        current_pid = os.getpid()
        self.channel._remember(current_pid, "sess-adopted")
        scoped_calls = 0

        def fake_scoped() -> list[int]:
            nonlocal scoped_calls
            scoped_calls += 1
            return [current_pid]

        self.channel.scoped = fake_scoped
        self.channel._ready = lambda: {"sessionID": "sess-adopted"}
        payload, ok, detail = self.channel.ensure_session("simulator")
        self.assertTrue(ok)
        self.assertEqual(detail, "session adopted")
        self.assertEqual(scoped_calls, 1)
        self.assertTrue(self.channel.alive())
        self.assertTrue(self.channel.alive())
        self.assertEqual(scoped_calls, 1)


class LazyProbeAndEngineTests(unittest.TestCase):
    def test_cli_lazy_probe_skips_device_subprocesses_for_static_and_list(self) -> None:
        parser = cli_module.build_parser()
        with mock.patch.object(
            machine_module, "physical_vision_pro", side_effect=AssertionError("devicectl called")
        ), mock.patch.object(
            machine_module, "_booted_simulator", side_effect=AssertionError("simctl called")
        ):
            for argv in (
                ["list"],
                ["inspect", "unit:example@1"],
                ["plan", "check", "--tier", "static"],
                ["tier", "static"],
            ):
                profile = cli_module._profile_for(parser.parse_args(argv))
                self.assertIn("python", profile.capabilities)

    def test_cli_doctor_performs_full_device_probe(self) -> None:
        parser = cli_module.build_parser()
        with mock.patch.object(
            machine_module, "physical_vision_pro", return_value="00008142-0000000000000000"
        ) as physical_mock, mock.patch.object(
            machine_module, "_booted_simulator", return_value="SIM-UUID"
        ) as sim_mock:
            profile = cli_module._profile_for(parser.parse_args(["doctor"]))
        self.assertEqual(physical_mock.call_count, 1)
        self.assertEqual(sim_mock.call_count, 1)
        self.assertEqual(profile.target, "SIM-UUID")
        self.assertEqual(profile.physical, "00008142-0000000000000000")

    def test_clear_session_state_uses_batched_verb_and_skips_hierarchy_when_clean(self) -> None:
        requests: list[dict] = []

        def fake_request(_root, payload, _target, timeout=1200):
            requests.append(payload)
            return {
                "kind": "result",
                "value": {
                    "ok": True,
                    "payload": {
                        "payload": [
                            "exitedSpatial=false",
                            "leftPlayback=false",
                            "hasModal=false",
                            "sceneCount=1",
                        ]
                    },
                },
            }

        with mock.patch.object(engine_module, "_daemon_request", side_effect=fake_request), mock.patch.object(
            engine_module, "_hierarchy_ready", side_effect=AssertionError("must not dump hierarchy")
        ):
            engine_module._clear_session_state(Path("/tmp"), "SIM-1")
        self.assertEqual(len(requests), 1)
        self.assertEqual(requests[0]["verb"], "clearSessionState")

    def test_clear_session_state_falls_back_on_unknown_verb(self) -> None:
        verbs: list[str] = []

        def fake_request(_root, payload, _target, timeout=1200):
            verbs.append(str(payload.get("verb")))
            if payload.get("verb") == "clearSessionState":
                return {
                    "kind": "result",
                    "value": {
                        "ok": False,
                        "detail": "Unknown app command verb: clearSessionState.",
                    },
                }
            return {"kind": "result", "value": {"ok": True, "payload": {}}}

        with mock.patch.object(engine_module, "_daemon_request", side_effect=fake_request), mock.patch.object(
            engine_module, "_hierarchy_ready", return_value=True
        ) as ready_mock:
            engine_module._clear_session_state(Path("/tmp"), "SIM-1")
        self.assertEqual(
            verbs,
            ["clearSessionState", "exitSpatial", "leavePlayback", "resetMediaNavigation"],
        )
        self.assertEqual(ready_mock.call_count, 1)

    def test_device_await_viewing_storage_skips_snapshot(self) -> None:
        requests: list[dict] = []

        def fake_request(_root, payload, _target, timeout=1200):
            requests.append(payload)
            return {
                "kind": "result",
                "value": {
                    "ok": True,
                    "payload": {
                        "viewingStorageSnapshot": {
                            "viewingState": {"viewingRecordCount": 2, "persistedRecordCount": 2},
                            "containerIndex": {"entryCount": 1},
                        }
                    },
                },
            }

        step = Step(
            index=1,
            verb="device.await",
            args={
                "probe": "viewing-storage",
                "field": "persistedRecordCount",
                "equals": "2",
                "timeoutMs": 1000,
            },
            expect=None,
            evidence=None,
        )
        with mock.patch.object(engine_module, "_daemon_request", side_effect=fake_request):
            payload, ok, _ = engine_module._dispatch_daemon(step, Path("/tmp"), "SIM-1", Path("/tmp"))
        self.assertTrue(ok)
        self.assertEqual(len(requests), 1)
        self.assertEqual(requests[0]["action"], "app-command")
        self.assertEqual(requests[0]["verb"], "viewingStorageProbe")

    def test_device_probe_and_targeted_await_disable_hierarchy(self) -> None:
        requests: list[dict] = []

        def fake_request(_root, payload, _target, timeout=1200):
            requests.append(payload)
            return {
                "kind": "result",
                "value": {
                    "ok": True,
                    "payload": {"matchedElement": {"identifier": "P", "value": "state=ready"}},
                },
            }

        await_step = Step(
            index=1,
            verb="device.await",
            args={"probe": "P", "field": "state", "equals": "ready", "timeoutMs": 1000},
            expect=None,
            evidence=None,
        )
        probe_step = Step(
            index=2,
            verb="device.probe",
            args={"probe": "P"},
            expect=None,
            evidence=None,
        )
        with mock.patch.object(engine_module, "_daemon_request", side_effect=fake_request):
            _, ok_await, _ = engine_module._dispatch_daemon(await_step, Path("/tmp"), "SIM-1", Path("/tmp"))
            _, ok_probe, _ = engine_module._dispatch_daemon(probe_step, Path("/tmp"), "SIM-1", Path("/tmp"))
        self.assertTrue(ok_await)
        self.assertTrue(ok_probe)
        self.assertEqual(len(requests), 2)
        self.assertIs(requests[0]["hierarchy"], False)
        self.assertIs(requests[1]["hierarchy"], False)

    def test_build_fingerprint_tracks_xcstrings_and_localization_rules(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
            xcstrings = root / "Apps/Enchron/Resources/Localizable.xcstrings"
            rules = root / "Scripts/localization/rules.json"
            xcstrings.parent.mkdir(parents=True)
            rules.parent.mkdir(parents=True)
            xcstrings.write_text('{"strings":{}}', encoding="utf-8")
            rules.write_text('{"rules":[]}', encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            first = build_tier_module.unit_build_fingerprint(root)
            xcstrings.write_text('{"strings":{"hello":{}}}', encoding="utf-8")
            second = build_tier_module.unit_build_fingerprint(root)
            rules.write_text('{"rules":["a"]}', encoding="utf-8")
            third = build_tier_module.unit_build_fingerprint(root)
            self.assertNotEqual(first, second)
            self.assertNotEqual(second, third)
