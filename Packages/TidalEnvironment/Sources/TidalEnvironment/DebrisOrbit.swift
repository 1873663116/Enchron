import RealityKit
import simd

nonisolated enum DebrisGroup: Int, CaseIterable {
    case near
    case mid
    case far

    var axis: SIMD3<Float> {
        switch self {
        case .near: [0, 1, 0]
        case .mid: [0, 0.7071068, 0.7071068]
        case .far: [0, 0, 1]
        }
    }

    var baseRate: Double {
        switch self {
        case .near: 0.070
        case .mid: 0.045
        case .far: 0.025
        }
    }

    init?(region name: String) {
        switch name {
        case "Debris_Near": self = .near
        case "Debris_Mid": self = .mid
        case "Debris_Far": self = .far
        default: return nil
        }
    }

    static func isMember(_ name: String) -> Bool {
        name.hasPrefix("SM_Debris_") && !name.hasSuffix("_Mesh")
    }

    @MainActor static func region(of entity: Entity) -> DebrisGroup? {
        regionRoot(of: entity).flatMap { DebrisGroup(region: $0.name) }
    }

    @MainActor static func regionRoot(of entity: Entity) -> Entity? {
        var node = entity.parent
        while let current = node {
            if DebrisGroup(region: current.name) != nil { return current }
            node = current.parent
        }
        return nil
    }

    func multiplier(_ classIndex: Int) -> Double {
        1 + DebrisOrbit.spread * (2 * Double(classIndex) / Double(DebrisOrbit.classCount - 1) - 1)
    }

    func quaternion(classIndex: Int, seconds: Double) -> simd_quatf {
        let degrees = (multiplier(classIndex) * baseRate * seconds)
            .truncatingRemainder(dividingBy: 360)
        return simd_quatf(angle: Float(degrees * .pi / 180), axis: simd_normalize(axis))
    }
}

nonisolated enum DebrisClass {
    static func hash(_ name: String) -> UInt32 {
        var value: UInt32 = 0x811C_9DC5
        for byte in name.utf8 {
            value ^= UInt32(byte)
            value = value &* 0x0100_0193
        }
        return value
    }

    static func indices(for names: [String]) -> [Int] {
        let ranked = names.indices.sorted {
            let left = hash(names[$0])
            let right = hash(names[$1])
            return left == right ? names[$0] < names[$1] : left < right
        }
        var indices = [Int](repeating: 0, count: names.count)
        for (rank, index) in ranked.enumerated() {
            indices[index] = rank % DebrisOrbit.classCount
        }
        return indices
    }
}

nonisolated struct DebrisMember {
    let entity: Entity
    let group: DebrisGroup
    let classIndex: Int
}

nonisolated struct DebrisOrbit {
    nonisolated static let classCount = 8
    nonisolated static let spread = 0.05

    let members: [DebrisMember]
    private let classRoots: [DebrisGroup: [Entity]]

    private init(members: [DebrisMember], classRoots: [DebrisGroup: [Entity]]) {
        self.members = members
        self.classRoots = classRoots
    }

    @MainActor static func make(groups: [DebrisGroup: [Entity]]) async throws -> DebrisOrbit {
        var members: [DebrisMember] = []
        var roots: [DebrisGroup: [Entity]] = [:]
        var processed = 0
        for group in DebrisGroup.allCases {
            let entities = groups[group] ?? []
            guard let first = entities.first,
                  let region = DebrisGroup.regionRoot(of: first) else {
                roots[group] = []
                continue
            }
            let classRoots = (0 ..< Self.classCount).map { index in
                let name = "TidalDebrisClass_\(group)_\(index)"
                if let existing = region.children.first(where: { $0.name == name }) {
                    existing.position = .zero
                    existing.orientation = .init()
                    existing.scale = .one
                    return existing
                }
                let root = Entity()
                root.name = name
                region.addChild(root)
                return root
            }
            let indices = DebrisClass.indices(for: entities.map(\.name))
            for (entity, classIndex) in zip(entities, indices) {
                entity.setParent(classRoots[classIndex], preservingWorldTransform: true)
                members.append(DebrisMember(entity: entity, group: group, classIndex: classIndex))
                processed += 1
                if processed.isMultiple(of: 24) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
            roots[group] = classRoots
        }
        return DebrisOrbit(members: members, classRoots: roots)
    }

    @MainActor init(groups: [DebrisGroup: [Entity]]) {
        var members: [DebrisMember] = []
        var roots: [DebrisGroup: [Entity]] = [:]
        for group in DebrisGroup.allCases {
            let entities = groups[group] ?? []
            guard let first = entities.first,
                  let region = DebrisGroup.regionRoot(of: first) else {
                roots[group] = []
                continue
            }
            let classRoots = (0 ..< Self.classCount).map { index in
                let name = "TidalDebrisClass_\(group)_\(index)"
                if let existing = region.children.first(where: { $0.name == name }) {
                    existing.position = .zero
                    existing.orientation = .init()
                    existing.scale = .one
                    return existing
                }
                let root = Entity()
                root.name = name
                region.addChild(root)
                return root
            }
            let indices = DebrisClass.indices(for: entities.map(\.name))
            for (entity, classIndex) in zip(entities, indices) {
                entity.setParent(classRoots[classIndex], preservingWorldTransform: true)
                members.append(DebrisMember(entity: entity, group: group, classIndex: classIndex))
            }
            roots[group] = classRoots
        }
        self.members = members
        classRoots = roots
    }

    func quaternions(at seconds: Double) -> [[simd_quatf]] {
        DebrisGroup.allCases.map { group in
            (0 ..< Self.classCount).map { group.quaternion(classIndex: $0, seconds: seconds) }
        }
    }

    @MainActor func write(at seconds: Double) {
        let table = quaternions(at: seconds)
        for group in DebrisGroup.allCases {
            guard let roots = classRoots[group] else { continue }
            for (root, rotation) in zip(roots, table[group.rawValue]) {
                root.orientation = rotation
            }
        }
    }
}

nonisolated struct DebrisClock {
    static let interval: Duration = .milliseconds(100)

    private let origin: ContinuousClock.Instant
    private var lastWrite: ContinuousClock.Instant
    var timeScale = 1.0

    init(origin: ContinuousClock.Instant = .now) {
        self.origin = origin
        lastWrite = origin
    }

    mutating func tick(_ now: ContinuousClock.Instant) -> Double? {
        guard lastWrite.duration(to: now) >= Self.interval else { return nil }
        lastWrite = now
        let elapsed = origin.duration(to: now).components
        return (Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18) * timeScale
    }
}
