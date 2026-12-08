from __future__ import annotations


import contextlib
import hashlib
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from model import TIER_ORDER
import transport

RUNNER_BUNDLE = "com.xiongzhipeng.EnchronAppUITests.xctrunner"
SESSION_RECORD = ".console/session-{target}.json"
from vocab import VERBS


IDLE_EXIT_SECONDS = 900.0
START_DEADLINE_SECONDS = 15.0
BUILD_PRODUCTS = Path(".scratch/build/Build/Products")
DEVICE_BUILD_PRODUCTS = Path(".scratch/derived-data-device/Build/Products")
DEVELOPER_DIR = "/Volumes/Cortisol/Applications/Xcode27.2RC.app/Contents/Developer"
RUNNER_SPEC = "InteractiveDeviceSession"
CHANNEL_ROOT = "Documents/EnchronInteractiveUI"
RECOVERABLE_STAGES = frozenset({"runnerGone", "responseTimeout"})

READY_TIMEOUT_SECONDS = 300.0


def socket_path(root: Path, target: str) -> Path:
    label = hashlib.sha256(f"{root}|{target}".encode()).hexdigest()[:12]
    return Path(tempfile.gettempdir()) / f"enchron-console-{label}.sock"


def state_path(root: Path, target: str) -> Path:
    return root / ".console" / f"daemon-{target}.json"


def log_path(root: Path) -> Path:
    return root / ".console" / "daemon.log"


class Channel:
    def __init__(self, root: Path, target: str) -> None:
        self.root = root
        self.target = target
        self.session_ready = False
        self.ready: dict[str, Any] | None = None
        self.runner: subprocess.Popen | None = None
        self._adopted_pid: int | None = None
        self._adopted_pid_path: str | None = None

    def _arguments(self, action: str, extra: list[str] | None = None):
        argv = [action, "--device", self.target]
        if action in transport.SCREENSHOT_FREE_ACTIONS:
            argv.append("--no-screenshot")
        if extra:
            argv.extend(extra)
        return transport.parse_arguments(argv)

    def _ready(self) -> dict[str, Any] | None:
        try:
            found = transport.read_ready_state(self._arguments("snapshot"), fresh=True)
        except (OSError, RuntimeError, ValueError, json.JSONDecodeError):
            return None
        return found if isinstance(found, dict) else None

    def _is_simulator(self) -> bool:
        return transport.is_simulator(self.target)

    def _lane(self) -> str:
        return "simulator" if self._is_simulator() else "device"

    def scoped(self) -> list[int]:
        matched: list[int] = []
        for pid, command in transport.scoped_processes():
            if f"id={self.target}" in command or f"--device {self.target}" in command:
                matched.append(pid)
            elif "id=" not in command and "--device " not in command:
                matched.append(pid)
        return matched

    def _record_path(self) -> Path:
        return self.root / SESSION_RECORD.format(target=self.target)

    def _record(self) -> dict[str, Any] | None:
        path = self._record_path()
        if not path.is_file():
            return None
        try:
            record = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return None
        return record if isinstance(record, dict) else None

    def _remember(self, pid: int, session: str) -> None:
        path = self._record_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            json.dumps({"pid": pid, "sessionID": session}), encoding="utf-8"
        )

    def _forget_record(self) -> None:
        path = self._record_path()
        if path.is_file():
            path.unlink()

    def _pid_owned_alive(self, pid: int) -> bool:
        if pid <= 0:
            return False
        if self.runner is not None and self.runner.pid == pid:
            return self.runner.poll() is None
        if self._adopted_pid == pid:
            if not transport.pid_is_alive(pid):
                return False
            if self._adopted_pid_path is not None:
                return transport.process_executable(pid) == self._adopted_pid_path
            return pid in self.scoped()
        if pid not in self.scoped():
            return False
        self._adopted_pid = pid
        self._adopted_pid_path = transport.process_executable(pid)
        return True

    def alive(self) -> bool:
        if not self.session_ready or self.ready is None:
            return False
        record = self._record()
        if record is None:
            self._forget()
            return False
        if record.get("sessionID") != self.ready.get("sessionID"):
            self._forget()
            return False
        if not self._pid_owned_alive(int(record.get("pid", -1))):
            self._forget()
            return False
        found = self._ready()
        if found is None or found.get("sessionID") != self.ready.get("sessionID"):
            self._forget()
            return False
        self.ready = found
        return True

    def _forget(self) -> None:
        self.session_ready = False
        self.ready = None
        self._adopted_pid = None
        self._adopted_pid_path = None
        transport.close_tcp_clients(self.target)

    def halt(self) -> int:
        terminated = 0
        transport.invalidate_scoped_processes_cache()
        for pid in self.scoped():
            subprocess.run(["kill", "-TERM", str(pid)], capture_output=True)
            terminated += 1
        transport.invalidate_scoped_processes_cache()
        container = self._container()
        if container is not None:
            stale = container / CHANNEL_ROOT / "ready.json"
            if stale.exists():
                stale.unlink()
        self._forget()
        self._forget_record()
        transport.invalidate_simulator_container(self.target)
        return terminated

    def _container(self) -> Path | None:
        if not self._is_simulator():
            return None
        return transport.simulator_container(self.target, RUNNER_BUNDLE)

    def ensure_session(self, lane: str) -> tuple[dict[str, Any], bool, str]:
        if self.alive():
            return {"lane": lane, "reused": True, "ready": self.ready}, True, "session already held"
        record = self._record()
        if record is not None:
            recorded_pid = int(record.get("pid", -1))
            if recorded_pid in self.scoped():
                found = self._ready()
                if found is not None and found.get("sessionID") == record.get("sessionID"):
                    self.ready = found
                    self.session_ready = True
                    self._adopted_pid = recorded_pid
                    self._adopted_pid_path = transport.process_executable(recorded_pid)
                    return {"lane": lane, "reused": True, "ready": found}, True, "session adopted"
        self.halt()
        previous_session = None if self._is_simulator() else (self._ready() or {}).get("sessionID")
        spec = self._runner_spec()
        if spec is None:
            return {"lane": lane, "reused": False}, False, "no test bundle; build for testing first"
        self.runner = self._launch(spec)
        deadline = time.monotonic() + READY_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            found = self._ready()
            if found is not None and (
                previous_session is None or found.get("sessionID") != previous_session
            ):
                self.ready = found
                self.session_ready = True
                if self.runner is not None:
                    self._remember(self.runner.pid, str(found.get("sessionID")))
                return {"lane": lane, "reused": False, "ready": found}, True, "session started"
            if self.runner.poll() is not None:
                return {"lane": lane, "reused": False}, False, "the runner exited before publishing a session"
            time.sleep(0.25)
        return {"lane": lane, "reused": False}, False, f"the runner published no session within {READY_TIMEOUT_SECONDS:.0f} s"

    def _runner_spec(self) -> Path | None:
        is_sim = self._is_simulator()
        products = self.root / (BUILD_PRODUCTS if is_sim else DEVICE_BUILD_PRODUCTS)
        if not products.is_dir():
            return None
        platform_tag = "xrsimulator" if is_sim else "xros"
        matches = sorted(products.glob(f"*{RUNNER_SPEC}*{platform_tag}*.xctestrun"))
        if not matches:
            matches = sorted(products.glob(f"*{RUNNER_SPEC}*.xctestrun"))
        return matches[0] if matches else None

    def _launch(self, spec: Path) -> subprocess.Popen:
        log = self.root / ".console" / f"runner-{self.target}.log"
        log.parent.mkdir(parents=True, exist_ok=True)
        handle = log.open("a", encoding="utf-8")
        is_sim = self._is_simulator()
        destination = (
            f"platform=visionOS Simulator,id={self.target}"
            if is_sim
            else f"platform=visionOS,id={self.target}"
        )
        command = [
            "xcodebuild",
            "test-without-building",
            "-xctestrun",
            str(spec),
            "-destination",
            destination,
            "-parallel-testing-enabled",
            "NO",
        ]
        if not is_sim:
            command.append("-allowProvisioningUpdates")
        env = dict(os.environ)
        env.setdefault("DEVELOPER_DIR", DEVELOPER_DIR)
        return subprocess.Popen(
            command,
            cwd=str(self.root),
            env=env,
            stdout=handle,
            stderr=handle,
            start_new_session=True,
        )

    def _relaunch_target(self) -> dict[str, Any]:
        if self._is_simulator():
            return transport.relaunch_by_simctl(self.target)
        completed = transport.run_devicectl(
            [
                "device",
                "process",
                "launch",
                "--device",
                self.target,
                "--terminate-existing",
                "-e",
                json.dumps(transport.APP_CHANNEL_ENVIRONMENT),
                transport.APP_BUNDLE_ID,
            ]
        )
        return {
            "success": completed.returncode == 0,
            "message": (completed.stdout or completed.stderr).strip(),
        }

    def invoke(
        self,
        action: str,
        identifier: str | None,
        text: str | None,
        app_verb: str | None = None,
        app_arguments: dict[str, str] | None = None,
        flags: list[str] | None = None,
        identifiers: list[str] | None = None,
        label: str | None = None,
        label_prefix: str | None = None,
        hierarchy: bool = False,
        wait_milliseconds: int | None = None,
        identifier_prefix: str | None = None,
        index: int | None = None,
        trailing_label: str | None = None,
        duration: float | None = None,
        normalized_x: float | None = None,
        normalized_y: float | None = None,
    ) -> tuple[dict[str, Any], bool, str]:
        if action == "relaunch":
            answer = self._relaunch_target()
            if not answer.get("success"):
                return {}, False, str(answer.get("message", "the app did not relaunch"))
            payload, ok, detail = self.ensure_session(self._lane())
            return payload, ok, detail
        if not self.alive():
            self.ensure_session(self._lane())
            if not self.alive():
                return {}, False, "the session is gone; ensure it again"
        extra: list[str] = []
        if identifier is not None:
            extra.extend(["--identifier", identifier])
        if identifiers:
            extra.append("--identifiers")
            extra.extend(identifiers)
        if identifier_prefix is not None:
            extra.extend(["--identifier-prefix", identifier_prefix])
        if index is not None:
            extra.extend(["--index", str(index)])
        if trailing_label is not None:
            extra.extend(["--trailing-label", trailing_label])
        if duration is not None:
            extra.extend(["--duration", str(duration)])
        if normalized_x is not None:
            extra.extend(["--normalized-x", str(normalized_x)])
        if normalized_y is not None:
            extra.extend(["--normalized-y", str(normalized_y)])
        if label is not None:
            extra.extend(["--label", label])
        if label_prefix is not None:
            extra.extend(["--label-prefix", label_prefix])
        if hierarchy:
            extra.append("--hierarchy")
        if wait_milliseconds:
            extra.extend(["--wait-milliseconds", str(wait_milliseconds)])
        if text is not None:
            extra.extend(["--text", text])
        if app_verb is not None:
            extra.extend(["--verb", app_verb, "--app-bundle-id", transport.APP_BUNDLE_ID])
        for key, value in sorted((app_arguments or {}).items()):
            extra.extend(["--arg", f"{key}={value}"])
        extra.extend(flags or [])
        arguments = self._arguments(action, extra)
        send = (
            transport.app_command
            if action == "app-command"
            else transport.send_command
        )
        answer = send(arguments)
        if not answer.get("success") and str(answer.get("stage")) in RECOVERABLE_STAGES:
            recovered = self._recover()
            if recovered is not None:
                answer = send(self._arguments(action, extra))
                answer["recovery"] = recovered
        if (
            not answer.get("success")
            and action == "app-command"
            and "did not respond" in str(answer.get("message") or "")
        ):
            relaunched = self.relaunch_app()
            if relaunched:
                answer = send(self._arguments(action, extra))
                answer["recovery"] = {"relaunched": True}
        if not answer.get("success") and answer.get("message") == "the session is gone; ensure it again":
            payload, ok, detail = self.ensure_session(self._lane())
            if ok:
                answer = send(self._arguments(action, extra))
                answer["recovery"] = {"session": payload}
        ok = bool(answer.get("success", False))
        detail = str(answer.get("message") or answer.get("error") or f"{action} answered")
        return answer, ok, detail

    def relaunch_app(self) -> bool:
        answer = self._relaunch_target()
        if not answer.get("success"):
            return False
        payload, ok, _ = self.ensure_session(self._lane())
        return bool(ok)

    def _recover(self) -> dict[str, Any] | None:
        self.halt()
        payload, ok, detail = self.ensure_session(self._lane())
        if not ok:
            return None
        return {"restarted": True, "detail": detail, "payload": payload}

class Server:
    def __init__(self, root: Path, target: str) -> None:
        self.root = root
        self.lock = threading.Lock()
        self.channel = Channel(root, target)
        self.started = time.time()
        self.last_request = self.started
        self.stopping = False

    def serve(self) -> None:
        path = socket_path(self.root, self.channel.target)
        path.parent.mkdir(parents=True, exist_ok=True)
        if request(self.root, {"op": "ping"}, self.channel.target, timeout=2).get("kind") == "result":
            return
        if path.exists():
            path.unlink()
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(path))
        server.listen(8)
        path.chmod(0o600)
        state_path(self.root, self.channel.target).write_text(
            json.dumps({"pid": os.getpid(), "started": self.started, "target": self.channel.target}),
            encoding="utf-8",
        )
        server.settimeout(5.0)
        try:
            self._accept(server)
        finally:
            self.channel.halt()
            server.close()
            for leftover in (path, state_path(self.root, self.channel.target)):
                if leftover.exists():
                    leftover.unlink()

    def _accept(self, server: socket.socket) -> None:
        while not self.stopping:
            if time.time() - self.last_request > IDLE_EXIT_SECONDS:
                return
            try:
                connection, _ = server.accept()
            except TimeoutError:
                continue
            self.last_request = time.time()
            with connection:
                try:
                    self._serve_one(connection)
                except (OSError, ValueError, json.JSONDecodeError):
                    pass
            self.last_request = time.time()

    def _serve_one(self, connection: socket.socket) -> None:
        buffer = b""
        while b"\n" not in buffer:
            chunk = connection.recv(65536)
            if not chunk:
                return
            buffer += chunk
        request = json.loads(buffer.split(b"\n", 1)[0])
        with self.lock:
            try:
                response = self._handle(request)
            except Exception as error:
                response = {"kind": "error", "message": str(error)}
        try:
            connection.sendall(json.dumps(response).encode() + b"\n")
        except OSError:
            return

    def _handle(self, request: dict[str, Any]) -> dict[str, Any]:
        operation = request.get("op")
        if operation == "ping":
            return {"kind": "result", "value": {"pid": os.getpid()}}
        if operation == "stop":
            self.started = -1e12
            self.stopping = True
            return {"kind": "result", "value": {"stopped": True}}
        if operation == "ensure":
            payload, ok, detail = self.channel.ensure_session(request.get("lane", "simulator"))
            return {"kind": "result", "value": {"ok": ok, "detail": detail, "payload": payload}}
        if operation == "restart":
            self.channel.halt()
            payload, ok, detail = self.channel.ensure_session(request.get("lane", "simulator"))
            return {"kind": "result", "value": {"ok": ok, "detail": detail, "payload": payload}}
        if operation == "invoke":
            payload, ok, detail = self.channel.invoke(
                request.get("action", "snapshot"),
                request.get("identifier"),
                request.get("text"),
                request.get("verb"),
                request.get("arguments"),
                request.get("flags"),
                request.get("identifiers"),
                request.get("label"),
                request.get("labelPrefix"),
                bool(request.get("hierarchy")),
                request.get("waitMilliseconds"),
                request.get("identifierPrefix"),
                request.get("index"),
                request.get("trailingLabel"),
                request.get("duration"),
                request.get("normalizedX"),
                request.get("normalizedY"),
            )
            return {"kind": "result", "value": {"ok": ok, "detail": detail, "payload": payload}}
        return {"kind": "error", "message": f"unknown op {operation!r}"}


def record_path(root: Path, target: str) -> Path:
    label = hashlib.sha256(f"{root}|{target}".encode()).hexdigest()[:12]
    return root / ".console" / f"daemon-{target}.json"


def read_record(root: Path, target: str) -> dict[str, Any] | None:
    path = record_path(root, target)
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None


def wait_for_exit(root: Path, target: str, timeout: float) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        record = read_record(root, target)
        if record is None:
            return True
        pid = int(record.get("pid", 0))
        try:
            os.kill(pid, 0)
        except OSError:
            record_path(root, target).unlink(missing_ok=True)
            return True
        time.sleep(0.2)
    return False


def force_stop(root: Path, target: str) -> None:
    record = read_record(root, target)
    if record is not None:
        pid = int(record.get("pid", 0))
        if pid:
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)
    record_path(root, target).unlink(missing_ok=True)


def request(
    root: Path, payload: dict[str, Any], target: str, timeout: float = 1200
) -> dict[str, Any]:
    path = socket_path(root, target)
    if not path.exists():
        return {"kind": "error", "message": "no daemon socket", "socketUnavailable": True}
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    client.settimeout(timeout)
    try:
        client.connect(str(path))
        client.sendall(json.dumps(payload).encode() + b"\n")
        buffer = b""
        while b"\n" not in buffer:
            chunk = client.recv(65536)
            if not chunk:
                break
            buffer += chunk
        return json.loads(buffer.split(b"\n", 1)[0]) if buffer else {"kind": "error", "message": "empty"}
    except (FileNotFoundError, ConnectionRefusedError) as error:
        return {"kind": "error", "message": str(error), "socketUnavailable": True}
    except OSError as error:
        return {"kind": "error", "message": str(error)}
    finally:
        client.close()


def spawn(root: Path, target: str) -> None:
    directory = root / ".console"
    directory.mkdir(parents=True, exist_ok=True)
    lock = directory / "launch.lock"
    descriptor = os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        os.close(descriptor)
    except OSError:
        pass
    try:
        with (directory / "daemon.log").open("a", encoding="utf-8") as log:
            subprocess.Popen(
                [sys.executable, str(Path(__file__).resolve()), "--serve", "--root", str(root), "--target", target],
                stdout=log,
                stderr=log,
                start_new_session=True,
                cwd=str(root),
            )
        deadline = time.time() + 30
        while time.time() < deadline:
            if socket_path(root, target).exists():
                return
            time.sleep(0.05)
    finally:
        if lock.exists():
            lock.unlink()


def ensure_running(root: Path, target: str) -> bool:
    if request(root, {"op": "ping"}, target, timeout=2).get("kind") == "result":
        return True
    spawn(root, target)
    deadline = time.time() + START_DEADLINE_SECONDS
    while time.time() < deadline:
        if request(root, {"op": "ping"}, target, timeout=2).get("kind") == "result":
            return True
        time.sleep(0.2)
    return False


def main(argv: list[str]) -> int:
    if "--serve" in argv:
        root = Path(argv[argv.index("--root") + 1]).resolve()
        target = argv[argv.index("--target") + 1]
        Server(root, target).serve()
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))