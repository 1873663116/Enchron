import argparse
import json
import math
import platform
import sys
import tempfile
from pathlib import Path


if str(Path(__file__).parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).parent))
from harness import BudgetProvider, LocalToolRunner

TOOLS = LocalToolRunner("host", budgets=BudgetProvider())

CLASS_COUNT = 8
SPREAD = 0.05
MEMBER_COUNT = 301
DRIFT_SECONDS = 1200.0

DESIGN = {
    "near": {
        "axis": (0.0, 1.0, 0.0),
        "rate": 0.070,
        "period_minutes": 85.7,
        "radius": (84.5, 149.4),
    },
    "mid": {
        "axis": (0.0, 0.7071068, 0.7071068),
        "rate": 0.045,
        "period_minutes": 133.3,
        "radius": (119.4, 259.8),
    },
    "far": {
        "axis": (0.0, 0.0, 1.0),
        "rate": 0.025,
        "period_minutes": 240.0,
        "radius": (262.3, 414.8),
    },
}


def run(verb, command):
    completed = TOOLS.run(verb, command)
    if completed.returncode != 0:
        raise SystemExit(f'{verb} failed with {completed.returncode}: {completed.stderr.strip()}')
    return completed.stdout


def fnv1a32(text):
    value = 0x811C9DC5
    for byte in text.encode():
        value = ((value ^ byte) * 0x01000193) & 0xFFFFFFFF
    return value


def classes_for(names):
    order = sorted(range(len(names)), key=lambda index: (fnv1a32(names[index]), names[index]))
    result = [0] * len(names)
    for rank, index in enumerate(order):
        result[index] = rank % CLASS_COUNT
    return result


def region_of(path):
    names = [part for part in path.split('/') if part][:-1]
    for name in reversed(names):
        if name.startswith('Debris_'):
            return name.removeprefix('Debris_').lower()
    return None


def translation_of(matrix):
    return math.sqrt(matrix[12] ** 2 + matrix[13] ** 2 + matrix[14] ** 2)


def scale_of(matrix):
    return [
        math.sqrt(matrix[0] ** 2 + matrix[1] ** 2 + matrix[2] ** 2),
        math.sqrt(matrix[4] ** 2 + matrix[5] ** 2 + matrix[6] ** 2),
        math.sqrt(matrix[8] ** 2 + matrix[9] ** 2 + matrix[10] ** 2),
    ]


def rotation_of(matrix):
    scale = scale_of(matrix)
    trace = matrix[0] / scale[0] + matrix[5] / scale[1] + matrix[10] / scale[2]
    return math.degrees(math.acos(max(-1.0, min(1.0, (trace - 1) / 2))))


def median(values):
    ordered = sorted(values)
    return ordered[len(ordered) // 2]


class Scope:
    def __init__(self, name):
        self.name = name
        self.failures = []

    def require(self, condition, message):
        if not condition:
            self.failures.append(f'{self.name}: {message}')


def check_model(scope, model):
    scope.require(model['classCount'] == CLASS_COUNT, f"classCount is {model['classCount']}")
    scope.require(abs(model['spread'] - SPREAD) < 1e-12, f"spread is {model['spread']}")
    for name, design in DESIGN.items():
        group = model['groups'][name]
        axis = group['axis']
        scope.require(
            all(abs(a - b) < 1e-6 for a, b in zip(axis, design['axis'])),
            f'{name} axis is {axis}, design {design["axis"]}',
        )
        scope.require(
            abs(math.sqrt(sum(a * a for a in axis)) - 1) < 1e-6,
            f'{name} axis is not unit length: {axis}',
        )
        scope.require(abs(group['baseRate'] - design['rate']) < 1e-12,
                      f'{name} baseRate is {group["baseRate"]}')
        period = 360 / group['baseRate'] / 60
        scope.require(abs(period - design['period_minutes']) < 0.1,
                      f'{name} period is {period:.2f} min, design {design["period_minutes"]}')
        multipliers = group['multipliers']
        scope.require(len(multipliers) == CLASS_COUNT, f'{name} has {len(multipliers)} classes')
        scope.require(abs(multipliers[0] - (1 - SPREAD)) < 1e-12,
                      f'{name} first multiplier is {multipliers[0]}')
        scope.require(abs(multipliers[-1] - (1 + SPREAD)) < 1e-12,
                      f'{name} last multiplier is {multipliers[-1]}')
        scope.require(
            all(abs(multipliers[k] + multipliers[CLASS_COUNT - 1 - k] - 2) < 1e-12
                for k in range(CLASS_COUNT)),
            f'{name} multipliers are not symmetric about 1',
        )
        scope.require(abs(sum(multipliers) / CLASS_COUNT - 1) < 1e-12,
                      f'{name} multipliers do not average 1')
        degrees = group['degreesAt100Seconds']
        for index, value in enumerate(degrees):
            expected = multipliers[index] * group['baseRate'] * 100
            scope.require(abs(value - expected) < 1e-3,
                          f'{name} class {index} turned {value}° in 100 s, expected {expected}°')
            direction = group['imaginaryAt100Seconds'][index]
            length = math.sqrt(sum(component * component for component in direction))
            scope.require(length > 0, f'{name} class {index} has no rotation axis')
            normalized = [component / length for component in direction]
            unit = [component / math.sqrt(sum(a * a for a in axis)) for component in axis]
            scope.require(
                all(abs(a - b) < 1e-5 for a, b in zip(normalized, unit)),
                f'{name} class {index} turns about {normalized}, axis {unit}',
            )
        scope.require(all(value < 1e-6 for value in group['zeroDeviation']),
                      f'{name} is not identity at t=0: {group["zeroDeviation"]}')
        adjacent = [
            abs(multipliers[k + 1] - multipliers[k]) * group['baseRate'] * DRIFT_SECONDS
            for k in range(CLASS_COUNT - 1)
        ]
        scope.require(all(0.4 - 1e-9 <= value <= 1.2 + 1e-9 for value in adjacent),
                      f'{name} adjacent drift over 20 min is {adjacent}')
        ends = (multipliers[-1] - multipliers[0]) * group['baseRate'] * DRIFT_SECONDS
        scope.require(3.0 - 1e-9 <= ends <= 8.4 + 1e-9,
                      f'{name} end-to-end drift over 20 min is {ends:.2f}°')
        step = (1 + SPREAD) * group['baseRate'] / 10
        scope.require(step <= 0.01, f'{name} moves {step}° per 10 Hz tick')


def check_structure(scope, members):
    scope.require(len(members) == MEMBER_COUNT, f'{len(members)} members, design {MEMBER_COUNT}')
    names = [member['name'] for member in members]
    scope.require(len(set(names)) == len(names), 'member names repeat')
    grouped = {}
    for member in members:
        expected = region_of(member['path'])
        scope.require(expected == member['group'],
                      f'{member["path"]} sits in {expected}, reported {member["group"]}')
        grouped.setdefault(member['group'], []).append(member)
    scope.require(sorted(grouped) == sorted(DESIGN), f'groups are {sorted(grouped)}')
    for name, group in grouped.items():
        classes = classes_for([member['name'] for member in group])
        reported = [member['class'] for member in group]
        scope.require(classes == reported,
                      f'{name} classes disagree with fnv1a32 ranks')
        sizes = [reported.count(index) for index in range(CLASS_COUNT)]
        scope.require(max(sizes) - min(sizes) <= 1, f'{name} class sizes are {sizes}')
    return grouped


def check_placement(scope, grouped, members, class_roots):
    scales = {}
    roots = {}
    worst_world_shift = max((member["worldShiftPosition"] for member in members), default=0)
    worst_world_turn = max((member["worldShiftOrientation"] for member in members), default=0)
    scope.require(
        worst_world_shift < 1e-3,
        f'the setup moved a debris {worst_world_shift:.6f} m in world space; t=0 must equal '
        'the authored pose',
    )
    scope.require(
        worst_world_turn < 1e-3,
        f'the setup turned a debris by {worst_world_turn:.6f} in world space; t=0 must equal '
        'the authored pose',
    )
    scope.require(
        len(class_roots) == len(DESIGN) * CLASS_COUNT,
        f'{len(class_roots)} class roots, expected {len(DESIGN) * CLASS_COUNT}',
    )
    for root in class_roots:
        offset = max(abs(value) for value in root["position"])
        x, y, z, w = root["orientation"]
        scope.require(
            offset < 1e-6,
            f'{root["name"]} sits {offset:.6f} m off its region root; the class root must hold '
            'the orbit centre',
        )
        scope.require(
            abs(math.sqrt(x * x + y * y + z * z)) < 1e-6 and abs(w - 1) < 1e-6,
            f'{root["name"]} carries a rotation before the first write',
        )
    for name, group in grouped.items():
        for member in group:
            expected = f'TidalDebrisClass_{name}_{member["class"]}'
            scope.require(
                member.get('parent') == expected,
                f'{member["path"]} sits under {member.get("parent")}, expected {expected}',
            )
            roots.setdefault((name, member['class']), []).append(member)
            scales.setdefault(name, set()).add(tuple(round(value, 4) for value in scale_of(member['transform'])))
    for name in DESIGN:
        counts = [len(roots.get((name, index), ())) for index in range(CLASS_COUNT)]
        scope.require(
            sum(counts) == len(grouped.get(name, ())),
            f'{name} class roots hold {sum(counts)} members, structure has {len(grouped.get(name, ()))}',
        )
        scope.require(max(counts) - min(counts) <= 1, f'{name} class roots hold {counts}')
        scope.require(len(scales.get(name, ())) == 1,
                      f'{name} placements use {len(scales.get(name, ()))} distinct scales')
    return {
        'class_roots': {
            name: [len(roots.get((name, index), ())) for index in range(CLASS_COUNT)]
            for name in DESIGN
        },
        'class_root_names': sorted(root['name'] for root in class_roots),
        'scales': {name: sorted(values) for name, values in sorted(scales.items())},
        'worst_world_shift_m': worst_world_shift,
        'worst_world_turn': worst_world_turn,
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--scene', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    report_path = args.report.resolve()
    report_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='orbit-probe-', dir=report_path.parent) as directory:
        binary = Path(directory) / 'probe'
        probe = Path(directory) / 'probe.json'
        run('host-swift-compile', [
            'xcrun', 'swiftc', '-parse-as-library', '-swift-version', '6',
            '-default-isolation', 'MainActor', '-target', f'{platform.machine()}-apple-macos27.0',
            str(root / 'Packages/TidalEnvironment/Sources/TidalEnvironment/DebrisOrbit.swift'),
            str(Path(__file__).with_name('TidalOrbitProbe.swift')), '-o', str(binary),
        ])
        run('host-swift-run', [str(binary), str(args.scene.resolve()), str(probe)])
        payload = json.loads(probe.read_text())
    members = payload['members']
    class_roots = payload['classRoots']
    model_scope = Scope('model')
    structure_scope = Scope('structure')
    placement_scope = Scope('placement')
    check_model(model_scope, payload['model'])
    grouped = check_structure(structure_scope, members)
    placement = check_placement(placement_scope, grouped, members, class_roots)
    radii = {
        name: {
            'minimum': min(member['radius'] for member in group),
            'median': median([member['radius'] for member in group]),
            'maximum': max(member['radius'] for member in group),
            'design': list(DESIGN[name]['radius']),
        }
        for name, group in sorted(grouped.items())
    }
    scopes = [model_scope, structure_scope, placement_scope]
    failures = [failure for scope in scopes for failure in scope.failures]
    report = {
        'scene': str(args.scene.resolve()),
        'member_count': len(members),
        'group_members': {name: len(group) for name, group in sorted(grouped.items())},
        'class_sizes': {
            name: [sum(1 for member in group if member['class'] == index)
                   for index in range(CLASS_COUNT)]
            for name, group in sorted(grouped.items())
        },
        'radius_m': radii,
        'placement': placement,
        'status': {scope.name: 'failed' if scope.failures else 'passed' for scope in scopes},
        'failures': failures,
    }
    report_path.write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2, sort_keys=True))
    if failures:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
