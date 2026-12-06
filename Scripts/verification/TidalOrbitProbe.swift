import Foundation
import RealityKit
import simd

@main struct TidalOrbitProbe {
    @MainActor static func main() async throws {
        let root = try await Entity(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        var groups: [DebrisGroup: [Entity]] = [:]
        var paths: [ObjectIdentifier: String] = [:]
        func visit(_ entity: Entity, _ path: String) {
            let path = path + "/" + entity.name
            if DebrisGroup.isMember(entity.name), let group = DebrisGroup.region(of: entity) {
                groups[group, default: []].append(entity)
                paths[ObjectIdentifier(entity)] = path
            }
            for child in entity.children { visit(child, path) }
        }
        visit(root, "")
        var snapshot: [ObjectIdentifier: (SIMD3<Float>, simd_quatf)] = [:]
        for entity in groups.values.flatMap({ $0 }) {
            snapshot[ObjectIdentifier(entity)] = (
                entity.position(relativeTo: nil), entity.orientation(relativeTo: nil)
            )
        }
        let orbit = DebrisOrbit(groups: groups)
        func vector(_ value: SIMD3<Float>) -> [Float] { [value.x, value.y, value.z] }
        var members: [[String: Any]] = []
        for member in orbit.members {
            guard let parent = member.entity.parent else { continue }
            let matrix = member.entity.transform.matrix
            let bounds = member.entity.visualBounds(relativeTo: parent)
            let recorded = snapshot[ObjectIdentifier(member.entity)]
            let worldShift = recorded.map {
                simd_length(member.entity.position(relativeTo: nil) - $0.0)
            } ?? 0
            let worldRotationShift = recorded.map { value -> Float in
                let delta = member.entity.orientation(relativeTo: nil) * value.1.inverse
                return simd_length(delta.imag) + abs(delta.real - 1)
            } ?? 0
            members.append([
                "path": paths[ObjectIdentifier(member.entity)] ?? member.entity.name,
                "name": member.entity.name,
                "group": String(describing: member.group),
                "class": member.classIndex,
                "parent": member.entity.parent?.name ?? "",
                "transform": (0 ..< 4).flatMap { column in
                    (0 ..< 4).map { Float(matrix[column][$0]) }
                },
                "center": vector(bounds.center),
                "radius": simd_length(bounds.center),
                "boundMinimum": vector(bounds.min),
                "boundMaximum": vector(bounds.max),
                "worldShiftPosition": worldShift,
                "worldShiftOrientation": worldRotationShift
            ])
        }
        var classRoots: [[String: Any]] = []
        var known = Set<ObjectIdentifier>()
        for member in orbit.members {
            guard let parent = member.entity.parent, known.insert(ObjectIdentifier(parent)).inserted,
                  let region = parent.parent else { continue }
            classRoots.append([
                "group": String(describing: member.group),
                "class": member.classIndex,
                "name": parent.name,
                "region": region.name,
                "position": vector(parent.position),
                "orientation": [
                    parent.orientation.imag.x, parent.orientation.imag.y,
                    parent.orientation.imag.z, parent.orientation.real
                ],
                "memberCount": orbit.members.count { $0.entity.parent === parent }
            ])
        }
        var modelGroups: [String: Any] = [:]
        for group in DebrisGroup.allCases {
            var degrees: [Double] = []
            var directions: [[Float]] = []
            var deviations: [Double] = []
            for index in 0 ..< DebrisOrbit.classCount {
                let quaternion = group.quaternion(classIndex: index, seconds: 100)
                degrees.append(Double(quaternion.angle) * 180 / .pi)
                directions.append(vector(quaternion.imag))
                let zero = group.quaternion(classIndex: index, seconds: 0)
                deviations.append(abs(Double(zero.real) - 1) + Double(simd_length(zero.imag)))
            }
            modelGroups[String(describing: group)] = [
                "axis": vector(group.axis),
                "baseRate": group.baseRate,
                "multipliers": (0 ..< DebrisOrbit.classCount).map { group.multiplier($0) },
                "degreesAt100Seconds": degrees,
                "imaginaryAt100Seconds": directions,
                "zeroDeviation": deviations
            ]
        }
        let payload: [String: Any] = [
            "members": members,
            "classRoots": classRoots,
            "model": [
                "classCount": DebrisOrbit.classCount,
                "spread": DebrisOrbit.spread,
                "groups": modelGroups
            ]
        ]
        try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            .write(to: output)
        print("probe members=\(members.count) groups=\(modelGroups.keys.sorted())")
    }
}
