import RealityKit
import Testing
import simd
@testable import TidalEnvironment

@MainActor
struct DebrisOrbitTests {
    @Test func debrisGroupsClassificationOrbitsAndClockContracts() throws {
        #expect(DebrisGroup.near.axis == [0, 1, 0] && DebrisGroup.mid.axis == [0, 0.7071068, 0.7071068] && DebrisGroup.far.axis == [0, 0, 1])
        #expect(DebrisGroup.near.baseRate == 0.070 && DebrisGroup.mid.baseRate == 0.045 && DebrisGroup.far.baseRate == 0.025)
        #expect(DebrisGroup.allCases.count == 3 && DebrisOrbit.classCount == 8 && DebrisOrbit.spread == 0.05)

        #expect(DebrisGroup(region: "Debris_Near") == .near && DebrisGroup(region: "Debris_Mid") == .mid && DebrisGroup(region: "Debris_Far") == .far)
        #expect(DebrisGroup(region: "Debris_Close") == nil && DebrisGroup(region: "SkyPoolRoot") == nil)
        #expect(DebrisGroup.isMember("SM_Debris_001") && !DebrisGroup.isMember("SM_Debris_001_Mesh") && !DebrisGroup.isMember("BuildingFragment02"))

        let world = Entity(); world.name = "world"
        let outer = Entity(); outer.name = "Debris_Mid"; world.addChild(outer)
        let inner = Entity(); inner.name = "Debris_Mid"; outer.addChild(inner)
        let debris = Entity(); debris.name = "SM_Debris_009"; inner.addChild(debris)
        let mesh = Entity(); mesh.name = "SM_Debris_009_Mesh"; debris.addChild(mesh)
        let skyPool = Entity(); skyPool.name = "SkyPoolRoot"; world.addChild(skyPool)
        let building = Entity(); building.name = "BuildingFragment02"; skyPool.addChild(building)
        #expect(DebrisGroup.region(of: debris) == .mid && DebrisGroup.region(of: mesh) == .mid && DebrisGroup.region(of: building) == nil && DebrisGroup.region(of: world) == nil)

        #expect(DebrisClass.hash("SM_Debris_HC8S7") == DebrisClass.hash("SM_Debris_C7I6F") && DebrisClass.hash("SM_Debris_HC8S7") == 0x20B7_06D7)
        #expect(DebrisClass.indices(for: ["SM_Debris_HC8S7", "SM_Debris_C7I6F", "SM_Debris_001"]) == [1, 0, 2] && DebrisClass.indices(for: ["SM_Debris_001"]) == [0])

        for count in [85, 124, 92] {
            let idx = DebrisClass.indices(for: (1 ... count).map { "SM_Debris_\($0)" })
            let sizes = (0 ..< DebrisOrbit.classCount).map { i in idx.count { $0 == i } }
            let maxS = try #require(sizes.max())
            let minS = try #require(sizes.min())
            #expect(sizes.reduce(0, +) == count && maxS - minS <= 1)
        }

        let multipliers = (0 ..< DebrisOrbit.classCount).map { DebrisGroup.near.multiplier($0) }
        #expect(abs(multipliers.reduce(0, +) / Double(multipliers.count) - 1) < 1e-12 && abs(DebrisGroup.near.multiplier(0) - 0.95) < 1e-12 && abs(DebrisGroup.near.multiplier(7) - 1.05) < 1e-12)
        for g in DebrisGroup.allCases {
            for i in 0 ..< DebrisOrbit.classCount {
                let q0 = g.quaternion(classIndex: i, seconds: 0)
                #expect(abs(q0.real - 1) < 1e-6 && simd_length(q0.imag) < 1e-6)
                let q100 = g.quaternion(classIndex: i, seconds: 100)
                #expect(abs(Double(q100.angle) * 180 / .pi - g.multiplier(i) * g.baseRate * 100) < 1e-3)
                #expect(simd_length(simd_normalize(q100.imag) - simd_normalize(g.axis)) < 1e-5)
            }
        }
        #expect(abs(DebrisGroup.near.quaternion(classIndex: 4, seconds: 100).angle * 180 / .pi - 7.05) < 1e-3)

        let group = Entity(); group.name = "Debris_Near"
        let entities = (1 ... 9).map { i -> Entity in
            let e = Entity(); e.name = "SM_Debris_\(i)"; e.position = [Float(i), 0, 0]; group.addChild(e); return e
        }
        let orbit = DebrisOrbit(groups: [.near: entities])
        let table = orbit.quaternions(at: 60)
        #expect(table.count == DebrisGroup.allCases.count && table.allSatisfy { $0.count == DebrisOrbit.classCount } && orbit.members.count == 9)
        let classes = Dictionary(grouping: orbit.members, by: \.classIndex)
        #expect(classes.values.contains { $0.count > 1 })
        orbit.write(at: 60)
        for (cls, members) in classes {
            let expected = DebrisGroup.near.quaternion(classIndex: cls, seconds: 60)
            #expect(Set(members.compactMap { $0.entity.parent.map(ObjectIdentifier.init) }).count == 1)
            #expect(members.allSatisfy { $0.entity.parent?.orientation == expected && abs($0.entity.orientation.real - 1) < 1e-6 })
        }
        for (i, e) in entities.enumerated() { #expect(e.position == SIMD3<Float>(Float(i + 1), 0, 0)) }
        #expect(orbit.members.allSatisfy { $0.group == .near })

        let origin = ContinuousClock.now
        var c1 = DebrisClock(origin: origin)
        let writes = (1 ... 100).compactMap { c1.tick(origin.advanced(by: .milliseconds(10) * $0)) }
        let firstWrite = try #require(writes.first)
        let lastWrite = try #require(writes.last)
        #expect(writes.count == 10 && abs(firstWrite - 0.1) < 1e-9 && abs(lastWrite - 1) < 1e-9)

        for step in [Duration.milliseconds(1000) / 60, .milliseconds(12), .milliseconds(7)] {
            var c = DebrisClock(origin: origin); var ts: [ContinuousClock.Instant] = []; var f = 0; var now = origin
            while now < origin.advanced(by: .seconds(1)) { f += 1; now = origin.advanced(by: step * f); if c.tick(now) != nil { ts.append(now) } }
            let gaps = zip(ts, ts.dropFirst()).map { $0.duration(to: $1) }
            #expect(!gaps.isEmpty && gaps.allSatisfy { $0 >= DebrisClock.interval && $0 < DebrisClock.interval + step * 2 })
        }

        var c3 = DebrisClock(origin: origin); c3.timeScale = 3600
        let t99 = c3.tick(origin.advanced(by: .milliseconds(99)))
        #expect(t99 == nil)
        let t200 = c3.tick(origin.advanced(by: .milliseconds(200)))
        let secs = try #require(t200)
        #expect(abs(secs - 720) < 1e-6 && abs(Double(DebrisGroup.near.quaternion(classIndex: 4, seconds: secs).angle) * 180 / .pi - 1.007142857142857 * 0.07 * 720) < 1e-3)
    }
}
