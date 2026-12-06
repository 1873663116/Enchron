import RealityKit
import Testing
import simd
@testable import TidalEnvironment

@MainActor
struct DebrisOrbitTests {
    @Test func groupsCarryTheAuthoredAxisAndRate() {
        #expect(DebrisGroup.near.axis == SIMD3<Float>(0, 1, 0))
        #expect(DebrisGroup.mid.axis == SIMD3<Float>(0, 0.7071068, 0.7071068))
        #expect(DebrisGroup.far.axis == SIMD3<Float>(0, 0, 1))
        #expect(DebrisGroup.near.baseRate == 0.070)
        #expect(DebrisGroup.mid.baseRate == 0.045)
        #expect(DebrisGroup.far.baseRate == 0.025)
        #expect(DebrisGroup.allCases.count == 3)
        #expect(DebrisOrbit.classCount == 8)
        #expect(DebrisOrbit.spread == 0.05)
    }

    @Test func regionNameAndMemberNameSeparateTheThreeGroups() {
        #expect(DebrisGroup(region: "Debris_Near") == .near)
        #expect(DebrisGroup(region: "Debris_Mid") == .mid)
        #expect(DebrisGroup(region: "Debris_Far") == .far)
        #expect(DebrisGroup(region: "Debris_Close") == nil)
        #expect(DebrisGroup(region: "SkyPoolRoot") == nil)
        #expect(DebrisGroup.isMember("SM_Debris_001"))
        #expect(!DebrisGroup.isMember("SM_Debris_001_Mesh"))
        #expect(!DebrisGroup.isMember("BuildingFragment02"))
    }

    @Test func nearestRegionAncestorOwnsTheMember() {
        let world = Entity()
        world.name = "world"
        let outer = Entity()
        outer.name = "Debris_Mid"
        world.addChild(outer)
        let inner = Entity()
        inner.name = "Debris_Mid"
        outer.addChild(inner)
        let debris = Entity()
        debris.name = "SM_Debris_009"
        inner.addChild(debris)
        let mesh = Entity()
        mesh.name = "SM_Debris_009_Mesh"
        debris.addChild(mesh)
        let skyPool = Entity()
        skyPool.name = "SkyPoolRoot"
        world.addChild(skyPool)
        let building = Entity()
        building.name = "BuildingFragment02"
        skyPool.addChild(building)
        #expect(DebrisGroup.region(of: debris) == .mid)
        #expect(DebrisGroup.region(of: mesh) == .mid)
        #expect(DebrisGroup.region(of: building) == nil)
        #expect(DebrisGroup.region(of: world) == nil)
    }

    @Test func classIsTheRankOfTheNameHashWithinTheGroup() {
        let names = ["SM_Debris_HC8S7", "SM_Debris_C7I6F", "SM_Debris_001"]
        #expect(DebrisClass.hash("SM_Debris_HC8S7") == DebrisClass.hash("SM_Debris_C7I6F"))
        #expect(DebrisClass.hash("SM_Debris_HC8S7") == 0x20B7_06D7)
        #expect(DebrisClass.indices(for: names) == [1, 0, 2])
        #expect(DebrisClass.indices(for: ["SM_Debris_001"]) == [0])
    }

    @Test func everyClassHoldsWithinOneMemberOfTheOthers() throws {
        for count in [85, 124, 92] {
            let indices = DebrisClass.indices(for: (1 ... count).map { "SM_Debris_\($0)" })
            let sizes = (0 ..< DebrisOrbit.classCount).map { index in
                indices.count { $0 == index }
            }
            let largest = try #require(sizes.max())
            let smallest = try #require(sizes.min())
            #expect(sizes.reduce(0, +) == count)
            #expect(largest - smallest <= 1)
        }
    }

    @Test func zeroSecondsKeepsTheAuthoredPose() {
        for group in DebrisGroup.allCases {
            for index in 0 ..< DebrisOrbit.classCount {
                let quaternion = group.quaternion(classIndex: index, seconds: 0)
                #expect(abs(quaternion.real - 1) < 1e-6)
                #expect(simd_length(quaternion.imag) < 1e-6)
            }
        }
    }

    @Test func angleIsTheClassMultiplierTimesTheBaseRate() {
        let seconds = 100.0
        let multipliers = (0 ..< DebrisOrbit.classCount).map { DebrisGroup.near.multiplier($0) }
        #expect(abs(multipliers.reduce(0, +) / Double(multipliers.count) - 1) < 1e-12)
        #expect(abs(DebrisGroup.near.multiplier(0) - 0.95) < 1e-12)
        #expect(abs(DebrisGroup.near.multiplier(7) - 1.05) < 1e-12)
        for group in DebrisGroup.allCases {
            for index in 0 ..< DebrisOrbit.classCount {
                let expected = group.multiplier(index) * group.baseRate * seconds
                let quaternion = group.quaternion(classIndex: index, seconds: seconds)
                let degrees = Double(quaternion.angle) * 180 / .pi
                #expect(abs(degrees - expected) < 1e-3)
                let axis = simd_normalize(quaternion.imag)
                #expect(simd_length(axis - simd_normalize(group.axis)) < 1e-5)
            }
        }
        #expect(abs(DebrisGroup.near.quaternion(classIndex: 4, seconds: seconds).angle
            * 180 / .pi - 7.05) < 1e-3)
    }

    @Test func membersOfOneClassShareOneQuaternionAndKeepTheirPosition() {
        let group = Entity()
        group.name = "Debris_Near"
        let entities = (1 ... 9).map { index -> Entity in
            let entity = Entity()
            entity.name = "SM_Debris_\(index)"
            entity.position = [Float(index), 0, 0]
            group.addChild(entity)
            return entity
        }
        let orbit = DebrisOrbit(groups: [.near: entities])
        let table = orbit.quaternions(at: 60)
        #expect(table.count == DebrisGroup.allCases.count)
        #expect(table.allSatisfy { $0.count == DebrisOrbit.classCount })
        #expect(orbit.members.count == 9)
        let classes = Dictionary(grouping: orbit.members, by: \.classIndex)
        #expect(classes.values.contains { $0.count > 1 })
        orbit.write(at: 60)
        for (classIndex, members) in classes {
            let expected = DebrisGroup.near.quaternion(classIndex: classIndex, seconds: 60)
            let roots = Set(members.compactMap { $0.entity.parent.map(ObjectIdentifier.init) })
            #expect(roots.count == 1)
            #expect(members.allSatisfy { $0.entity.parent?.orientation == expected })
            #expect(members.allSatisfy { abs($0.entity.orientation.real - 1) < 1e-6 })
        }
        for (index, entity) in entities.enumerated() {
            #expect(entity.position == SIMD3<Float>(Float(index + 1), 0, 0))
        }
        #expect(orbit.members.allSatisfy { $0.group == .near })
    }

    @Test func clockWritesTenTimesASecond() throws {
        let origin = ContinuousClock.now
        var clock = DebrisClock(origin: origin)
        var writes: [Double] = []
        for frame in 1 ... 100 {
            if let seconds = clock.tick(origin.advanced(by: .milliseconds(10) * frame)) {
                writes.append(seconds)
            }
        }
        #expect(writes.count == 10)
        #expect(abs(try #require(writes.first) - 0.1) < 1e-9)
        #expect(abs(try #require(writes.last) - 1) < 1e-9)
    }

    @Test func clockCadenceIgnoresTheFrameRate() {
        let origin = ContinuousClock.now
        for step in [Duration.milliseconds(1000) / 60, .milliseconds(12), .milliseconds(7)] {
            var clock = DebrisClock(origin: origin)
            var writes: [ContinuousClock.Instant] = []
            var frame = 0
            var now = origin
            while now < origin.advanced(by: .seconds(1)) {
                frame += 1
                now = origin.advanced(by: step * frame)
                if clock.tick(now) != nil { writes.append(now) }
            }
            let gaps = zip(writes, writes.dropFirst()).map { $0.duration(to: $1) }
            #expect(!gaps.isEmpty)
            #expect(gaps.allSatisfy { $0 >= DebrisClock.interval && $0 < DebrisClock.interval + step * 2 })
        }
    }

    @Test func timeScaleOnlyMultipliesTheElapsedTime() throws {
        let origin = ContinuousClock.now
        var clock = DebrisClock(origin: origin)
        clock.timeScale = 3600
        #expect(clock.tick(origin.advanced(by: .milliseconds(99))) == nil)
        let tick = clock.tick(origin.advanced(by: .milliseconds(200)))
        let seconds = try #require(tick)
        #expect(abs(seconds - 720) < 1e-6)
        let degrees = Double(DebrisGroup.near.quaternion(classIndex: 4, seconds: seconds).angle) * 180 / .pi
        #expect(abs(degrees - 1.007142857142857 * 0.07 * 720) < 1e-3)
    }
}
