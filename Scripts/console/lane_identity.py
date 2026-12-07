from __future__ import annotations

from collections.abc import Callable, Iterator, Mapping
from dataclasses import dataclass, field
from enum import Enum
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from types import MappingProxyType

VISIONOS_SIMULATOR_RUNTIME_PREFIXES = (
    "com.apple.CoreSimulator.SimRuntime.xrOS",
    "com.apple.CoreSimulator.SimRuntime.visionOS",
)


class BoundLane(Enum):
    SIMULATOR = "simulator"
    DEVICE = "device"


class ExecutionIdentityError(ValueError):
    pass


SimulatorUDIDSource = Callable[[], frozenset[str]]


@dataclass(frozen=True)
class PhysicalVisionOSDevice:
    hardware_udid: str
    coredevice_identifier: str

    def __post_init__(self) -> None:
        if not isinstance(self.hardware_udid, str) or not self.hardware_udid.strip():
            raise ExecutionIdentityError("physical device hardware UDID must be non-empty")
        if (
            not isinstance(self.coredevice_identifier, str)
            or not self.coredevice_identifier.strip()
        ):
            raise ExecutionIdentityError(
                "physical device CoreDevice identifier must be non-empty"
            )


@dataclass(frozen=True)
class PhysicalVisionOSDeviceRegistry(Mapping[str, PhysicalVisionOSDevice]):
    devices: tuple[PhysicalVisionOSDevice, ...]
    _by_identifier: Mapping[str, PhysicalVisionOSDevice] = field(
        init=False, repr=False, compare=False
    )

    def __post_init__(self) -> None:
        devices = tuple(self.devices)
        by_identifier: dict[str, PhysicalVisionOSDevice] = {}
        for device in devices:
            if not isinstance(device, PhysicalVisionOSDevice):
                raise ExecutionIdentityError(
                    "physical device registry entries must be device records"
                )
            for identifier in (device.hardware_udid, device.coredevice_identifier):
                existing = by_identifier.get(identifier)
                if existing is not None and existing != device:
                    raise ExecutionIdentityError(
                        "physical device registry maps one identifier to multiple devices"
                    )
                by_identifier[identifier] = existing or device
        object.__setattr__(self, "devices", devices)
        object.__setattr__(self, "_by_identifier", MappingProxyType(by_identifier))

    def __getitem__(self, identifier: str) -> PhysicalVisionOSDevice:
        return self._by_identifier[identifier]

    def __iter__(self) -> Iterator[str]:
        return iter(self._by_identifier)

    def __len__(self) -> int:
        return len(self._by_identifier)


PhysicalVisionOSDeviceRegistrySource = Callable[[], PhysicalVisionOSDeviceRegistry]


@dataclass(frozen=True)
class LaneBuildArtifact:
    lane: BoundLane
    xctestrun_digest: str
    test_products_digest: str
    application_code_digest: str


@dataclass(frozen=True)
class BuildIdentity:
    bundle_identifier: str
    lane_artifacts: tuple[LaneBuildArtifact, ...]


@dataclass(frozen=True)
class FrozenTestLaunch:
    lane: BoundLane
    target_id: str
    xctestrun_path: Path
    destination_specifier: str
    lane_artifact: LaneBuildArtifact


@dataclass(frozen=True)
class FrozenExecutionInput:
    build_identity: BuildIdentity
    launches: tuple[FrozenTestLaunch, ...]


def _destination_specifier(lane: BoundLane, target_id: str) -> str:
    platform = "visionOS Simulator" if lane is BoundLane.SIMULATOR else "visionOS"
    return f"platform={platform},id={target_id}"


def registered_simulator_udids() -> frozenset[str]:
    try:
        listing = subprocess.run(
            ["xcrun", "simctl", "list", "devices", "--json"],
            check=False,
            text=True,
            capture_output=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ExecutionIdentityError(
            f"cannot read the current simctl device registry: {error}"
        ) from error
    if listing.returncode != 0:
        detail = (listing.stderr or listing.stdout).strip()
        raise ExecutionIdentityError(
            detail or "cannot read the current simctl device registry"
        )
    try:
        document = json.loads(listing.stdout)
    except json.JSONDecodeError as error:
        raise ExecutionIdentityError(
            "simctl returned an invalid device registry document"
        ) from error
    if not isinstance(document, dict) or not isinstance(document.get("devices"), dict):
        raise ExecutionIdentityError("simctl returned an invalid device registry document")
    udids: set[str] = set()
    for runtime_identifier, entries in document["devices"].items():
        if not isinstance(runtime_identifier, str):
            raise ExecutionIdentityError(
                "simctl returned an invalid device registry document"
            )
        if not runtime_identifier.startswith(VISIONOS_SIMULATOR_RUNTIME_PREFIXES):
            continue
        if not isinstance(entries, list):
            raise ExecutionIdentityError(
                "simctl returned an invalid device registry document"
            )
        for entry in entries:
            if not isinstance(entry, dict):
                raise ExecutionIdentityError(
                    "simctl returned an invalid device registry document"
                )
            udid = entry.get("udid")
            if not isinstance(udid, str) or not udid.strip():
                raise ExecutionIdentityError(
                    "simctl returned an invalid device registry document"
                )
            udids.add(udid)
    return frozenset(udids)


def registered_physical_visionos_devices() -> PhysicalVisionOSDeviceRegistry:
    with TemporaryDirectory(prefix="enchron-coredevice-registry-") as temporary:
        output_path = Path(temporary).resolve() / "devices.json"
        try:
            listing = subprocess.run(
                [
                    "xcrun",
                    "devicectl",
                    "list",
                    "devices",
                    "--json-output",
                    str(output_path),
                ],
                check=False,
                text=True,
                capture_output=True,
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise ExecutionIdentityError(
                f"cannot read the current CoreDevice registry: {error}"
            ) from error
        if listing.returncode != 0:
            detail = (listing.stderr or listing.stdout).strip()
            raise ExecutionIdentityError(
                detail or "cannot read the current CoreDevice registry"
            )
        try:
            document = json.loads(output_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
            raise ExecutionIdentityError(
                "devicectl returned an invalid device registry document"
            ) from error

    result = document.get("result") if isinstance(document, dict) else None
    if not isinstance(result, dict) or not isinstance(result.get("devices"), list):
        raise ExecutionIdentityError(
            "devicectl returned an invalid device registry document"
        )
    devices: list[PhysicalVisionOSDevice] = []
    for entry in result["devices"]:
        if not isinstance(entry, dict):
            raise ExecutionIdentityError(
                "devicectl returned an invalid device registry document"
            )
        properties = entry.get("properties")
        hardware = properties.get("hardware") if isinstance(properties, dict) else None
        connection = properties.get("connection") if isinstance(properties, dict) else None
        if not isinstance(hardware, dict) or not isinstance(connection, dict):
            raise ExecutionIdentityError(
                "devicectl returned an invalid device registry document"
            )
        if (
            hardware.get("platform") != "visionOS"
            or hardware.get("reality") != "physical"
            or connection.get("pairingState") != "paired"
        ):
            continue
        hardware_udid = hardware.get("udid")
        identifier = entry.get("identifier")
        if not isinstance(hardware_udid, str) or not hardware_udid.strip():
            raise ExecutionIdentityError(
                "a paired physical visionOS device has no hardware UDID"
            )
        if not isinstance(identifier, str) or not identifier.strip():
            raise ExecutionIdentityError(
                "a paired physical visionOS device has no CoreDevice identifier"
            )
        devices.append(PhysicalVisionOSDevice(hardware_udid, identifier))
    return PhysicalVisionOSDeviceRegistry(tuple(devices))


def load_execution_input(path: Path) -> FrozenExecutionInput:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ExecutionIdentityError(f"cannot load execution input {path}: {error}") from error
    if not isinstance(document, dict):
        raise ExecutionIdentityError("execution input must be a JSON object")
    artifact_root = Path(str(document.get("artifactRoot") or path.parent))
    build = document.get("buildIdentity")
    if not isinstance(build, dict):
        raise ExecutionIdentityError("execution input missing buildIdentity")
    bundle_id = str(build.get("bundleIdentifier") or "").strip()
    if not bundle_id:
        raise ExecutionIdentityError("buildIdentity.bundleIdentifier is required")
    artifacts: list[LaneBuildArtifact] = []
    for item in build.get("laneArtifacts") or []:
        if not isinstance(item, dict):
            raise ExecutionIdentityError("invalid laneArtifact entry")
        lane = BoundLane(item["lane"])
        artifacts.append(
            LaneBuildArtifact(
                lane=lane,
                xctestrun_digest=str(item.get("xctestrunDigest") or ""),
                test_products_digest=str(item.get("testProductsDigest") or ""),
                application_code_digest=str(item.get("applicationCodeDigest") or ""),
            )
        )
    by_lane = {item.lane: item for item in artifacts}
    launches: list[FrozenTestLaunch] = []
    for item in document.get("lanes") or []:
        if not isinstance(item, dict):
            raise ExecutionIdentityError("invalid lane entry")
        lane = BoundLane(item["lane"])
        target_id = str(item.get("targetId") or "").strip()
        xctestrun_rel = str(item.get("xctestrunPath") or "").strip()
        if not target_id or not xctestrun_rel or lane not in by_lane:
            raise ExecutionIdentityError("incomplete lane launch entry")
        xctestrun_path = Path(xctestrun_rel)
        if not xctestrun_path.is_absolute():
            xctestrun_path = artifact_root / xctestrun_path
        launches.append(
            FrozenTestLaunch(
                lane=lane,
                target_id=target_id,
                xctestrun_path=xctestrun_path,
                destination_specifier=_destination_specifier(lane, target_id),
                lane_artifact=by_lane[lane],
            )
        )
    return FrozenExecutionInput(
        build_identity=BuildIdentity(bundle_id, tuple(artifacts)),
        launches=tuple(launches),
    )


def load_frozen_test_launch(
    path: Path, lane: BoundLane, target_id: str
) -> FrozenTestLaunch:
    if not isinstance(lane, BoundLane):
        raise ExecutionIdentityError("requested test lane must be concrete")
    if not isinstance(target_id, str) or not target_id.strip():
        raise ExecutionIdentityError("requested test target ID must be non-empty")
    execution = load_execution_input(path)
    for launch in execution.launches:
        if launch.lane is lane:
            if launch.target_id != target_id:
                raise ExecutionIdentityError(
                    "requested test target differs from the frozen lane target"
                )
            return launch
    raise ExecutionIdentityError(f"no frozen test launch for lane {lane.value}")
