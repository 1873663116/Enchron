import json
import os
import socket
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CONSOLE_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CONSOLE_ROOT))

import transport


class ScreenshotDefaultTests(unittest.TestCase):
    def parse(self, *arguments: str):
        return transport.parse_arguments(list(arguments))

    def test_an_interaction_action_starts_without_a_screenshot(self) -> None:
        for action in ("tap", "typeText", "press", "coordinateTap"):
            parsed = self.parse(action, "--device", "SIM", "--identifier", "X")
            self.assertTrue(parsed.no_screenshot, action)

    def test_an_explicit_screenshot_wins_over_the_default(self) -> None:
        parsed = self.parse("tap", "--device", "SIM", "--screenshot")
        self.assertFalse(parsed.no_screenshot)

    def test_a_snapshot_still_carries_its_screenshot(self) -> None:
        parsed = self.parse("snapshot", "--device", "SIM")
        self.assertFalse(parsed.no_screenshot)

    def test_a_snapshot_can_still_ask_not_to(self) -> None:
        parsed = self.parse("snapshot", "--device", "SIM", "--no-screenshot")
        self.assertTrue(parsed.no_screenshot)


class AppCommandLatencyTests(unittest.TestCase):
    def setUp(self) -> None:
        transport._AWAKE_APPS.clear()
        self.addCleanup(transport._AWAKE_APPS.clear)
        original_is_simulator = transport.is_simulator
        self.addCleanup(setattr, transport, "is_simulator", original_is_simulator)

    def test_a_recent_wake_is_reused(self) -> None:
        transport._AWAKE_APPS[("DEVICE", "bundle")] = float("inf")
        calls: list[str] = []

        def probe(device: str) -> bool:
            calls.append(device)
            raise AssertionError("a recent wake must not be revalidated")

        transport.is_simulator = probe
        transport.ensure_app_awake("DEVICE", "bundle")
        self.assertEqual(calls, [])

    def test_an_old_wake_is_revalidated(self) -> None:
        transport._AWAKE_APPS[("DEVICE", "bundle")] = float("-inf")

        def probe(device: str) -> bool:
            raise RuntimeError("the wake is stale")

        transport.is_simulator = probe
        with self.assertRaises(RuntimeError):
            transport.ensure_app_awake("DEVICE", "bundle")

    def test_the_response_poll_is_short(self) -> None:
        self.assertLessEqual(transport.APP_COMMAND_RESPONSE_POLL_SECONDS, 0.05)


class _LoopbackNDJSONServer:
    def __init__(self, handler) -> None:
        self.handler = handler
        self.received: list[dict[str, object]] = []
        self.connections_accepted = 0
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._sock.bind(("127.0.0.1", 0))
        self.port = self._sock.getsockname()[1]
        self._sock.listen(4)
        self._sock.settimeout(0.1)
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._thread.join(timeout=3)
        self._sock.close()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except TimeoutError:
                continue
            except OSError:
                break
            self.connections_accepted += 1
            conn.settimeout(0.2)
            buffer = b""
            try:
                while not self._stop.is_set():
                    while b"\n" not in buffer:
                        try:
                            chunk = conn.recv(65536)
                        except TimeoutError:
                            if self._stop.is_set():
                                break
                            continue
                        if not chunk:
                            buffer = b""
                            break
                        buffer += chunk
                    if b"\n" not in buffer:
                        break
                    line, buffer = buffer.split(b"\n", 1)
                    if not line:
                        continue
                    request = json.loads(line.decode("utf-8"))
                    self.received.append(request)
                    reply = self.handler(request)
                    conn.sendall(
                        (json.dumps(reply, separators=(",", ":")) + "\n").encode("utf-8")
                    )
            except OSError:
                pass
            finally:
                conn.close()


class TCPTransportTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.app_container = self.root / "app"
        self.runner_container = self.root / "runner"
        (self.app_container / "Documents").mkdir(parents=True)
        (self.runner_container / "Documents" / "EnchronInteractiveUI" / "responses").mkdir(parents=True)
        self.device = "SIM-TCP-TEST"
        transport.close_tcp_clients(self.device)
        transport._CONTAINERS[(self.device, transport.APP_BUNDLE_ID)] = self.app_container
        transport._CONTAINERS[(self.device, transport.RUNNER_BUNDLE_ID)] = self.runner_container
        transport._AWAKE_APPS.clear()
        self.addCleanup(transport.close_tcp_clients, self.device)
        self.addCleanup(transport.invalidate_simulator_container, self.device)
        self.addCleanup(transport._AWAKE_APPS.clear)

    def test_app_command_uses_persistent_tcp_and_skips_awake(self) -> None:
        token = "secret-token"
        server = _LoopbackNDJSONServer(
            lambda req: {
                "id": req["id"],
                "ok": req.get("token") == token,
                "detail": None if req.get("token") == token else "bad token",
                "payload": [f"verb={req['verb']}"],
            }
        )
        server.start()
        self.addCleanup(server.stop)
        (self.app_container / "Documents" / "test-channel.json").write_text(
            json.dumps({"port": server.port, "token": token, "pid": os.getpid()}),
            encoding="utf-8",
        )
        args = transport.parse_arguments(
            [
                "app-command",
                "--device",
                self.device,
                "--app-bundle-id",
                transport.APP_BUNDLE_ID,
                "--verb",
                "ping",
            ]
        )
        with mock.patch.object(transport, "is_simulator", return_value=True), mock.patch.object(
            transport, "ensure_app_awake", side_effect=AssertionError("must not call ensure_app_awake")
        ):
            first = transport.app_command(args)
            second = transport.app_command(args)
        self.assertTrue(first["success"])
        self.assertTrue(second["success"])
        self.assertEqual(server.connections_accepted, 1)
        self.assertEqual(len(server.received), 2)
        self.assertEqual(server.received[0]["token"], token)

    def test_app_command_falls_back_to_file_channel_when_tcp_absent(self) -> None:
        args = transport.parse_arguments(
            [
                "app-command",
                "--device",
                self.device,
                "--app-bundle-id",
                transport.APP_BUNDLE_ID,
                "--verb",
                "ping",
                "--timeout-seconds",
                "2",
            ]
        )
        responses = self.app_container / "Documents" / "test-responses"
        responses.mkdir(parents=True, exist_ok=True)

        def write_reply(*, device, runner_bundle_id, local_path, remote_path):
            command = json.loads(local_path.read_text(encoding="utf-8"))
            (responses / f"{command['id']}.json").write_text(
                json.dumps({"id": command["id"], "ok": True, "detail": "file-fallback"}),
                encoding="utf-8",
            )

        with mock.patch.object(transport, "is_simulator", return_value=True), mock.patch.object(
            transport, "ensure_app_awake"
        ) as awake_mock, mock.patch.object(transport, "copy_to_device", side_effect=write_reply):
            result = transport.app_command(args)
        self.assertTrue(result["success"])
        self.assertEqual(result["message"], "file-fallback")
        self.assertGreaterEqual(awake_mock.call_count, 1)

    def test_send_command_tcp_explicit_include_hierarchy_false_and_true(self) -> None:
        server = _LoopbackNDJSONServer(
            lambda req: {
                "id": req["id"],
                "sessionID": req["sessionID"],
                "success": True,
                "message": "ok",
                "appState": "runningForeground",
                "hierarchy": "Window (Main)" if req.get("includeHierarchy") else "",
                "alsoInspected": [],
                "assertAbsentObservations": [],
                "routeElements": [],
                "attachmentRelativePaths": [],
            }
        )
        server.start()
        self.addCleanup(server.stop)
        ready_file = self.runner_container / "Documents" / "EnchronInteractiveUI" / "ready.json"
        ready_file.write_text(
            json.dumps({"sessionID": "sess-1", "tcpPort": server.port, "commandPollMillis": 20}),
            encoding="utf-8",
        )
        tap_args = transport.parse_arguments(
            ["tap", "--device", self.device, "--identifier", "Btn", "--output-directory", str(self.root / "out")]
        )
        snap_args = transport.parse_arguments(
            ["snapshot", "--device", self.device, "--hierarchy", "--no-screenshot", "--output-directory", str(self.root / "out")]
        )
        with mock.patch.object(transport, "is_simulator", return_value=True):
            tap_reply = transport.send_command(tap_args)
            snap_reply = transport.send_command(snap_args)
        self.assertTrue(tap_reply["success"])
        self.assertTrue(snap_reply["success"])
        self.assertEqual(server.connections_accepted, 1)
        self.assertIn("includeHierarchy", server.received[0])
        self.assertIs(server.received[0]["includeHierarchy"], False)
        self.assertIs(server.received[1]["includeHierarchy"], True)
        self.assertEqual(tap_reply["hierarchy"], "")
        self.assertEqual(snap_reply["hierarchy"], "Window (Main)")

    def test_send_command_falls_back_to_file_channel_when_tcp_refused(self) -> None:
        closed_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        closed_sock.bind(("127.0.0.1", 0))
        unused_port = closed_sock.getsockname()[1]
        closed_sock.close()
        ready_file = self.runner_container / "Documents" / "EnchronInteractiveUI" / "ready.json"
        ready_file.write_text(
            json.dumps({"sessionID": "sess-2", "tcpPort": unused_port, "commandPollMillis": 20}),
            encoding="utf-8",
        )
        responses = self.runner_container / "Documents" / "EnchronInteractiveUI" / "responses"

        def write_reply(*, device, runner_bundle_id, local_path, remote_path):
            command = json.loads(local_path.read_text(encoding="utf-8"))
            self.assertIs(command["includeHierarchy"], False)
            (responses / f"{command['id']}.json").write_text(
                json.dumps(
                    {
                        "id": command["id"],
                        "sessionID": "sess-2",
                        "success": True,
                        "message": "file-runner",
                        "appState": "runningForeground",
                        "hierarchy": "",
                        "alsoInspected": [],
                        "assertAbsentObservations": [],
                        "routeElements": [],
                        "attachmentRelativePaths": [],
                    }
                ),
                encoding="utf-8",
            )

        args = transport.parse_arguments(
            ["tap", "--device", self.device, "--identifier", "Btn", "--output-directory", str(self.root / "out")]
        )
        with mock.patch.object(transport, "is_simulator", return_value=True), mock.patch.object(
            transport, "copy_to_device", side_effect=write_reply
        ):
            reply = transport.send_command(args)
        self.assertTrue(reply["success"])
        self.assertEqual(reply["message"], "file-runner")

    def test_wait_for_response_skips_immediate_liveness_check_on_first_poll(self) -> None:
        liveness_calls = 0

        def liveness() -> bool:
            nonlocal liveness_calls
            liveness_calls += 1
            return True

        attempts = 0

        def fake_copy(*, device, runner_bundle_id, remote_path, local_path, quiet):
            nonlocal attempts
            attempts += 1
            if attempts >= 2:
                local_path.write_text("{}", encoding="utf-8")
                return True
            return False

        args = transport.parse_arguments(["snapshot", "--device", self.device])
        with mock.patch.object(transport, "copy_from_device", side_effect=fake_copy), mock.patch.object(
            transport, "RESPONSE_POLL_INTERVAL_SECONDS", 0.001
        ):
            status = transport.wait_for_response(
                arguments=args,
                command_id="cmd-1",
                response_path=self.root / "resp.json",
                deadline_seconds=2.0,
                liveness=liveness,
            )
        self.assertEqual(status, transport.RESPONSE_ARRIVED)
        self.assertEqual(liveness_calls, 0)
