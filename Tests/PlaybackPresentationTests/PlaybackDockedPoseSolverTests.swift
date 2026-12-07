import EnvironmentSceneContract
import RealityKit
import Testing
@testable import Playback
import simd

@MainActor
@Suite("Playback docked pose solver")
struct PlaybackDockedPoseSolverTests {
    private static func restPose(bottomHeight: Float, distance: Float, screenHeight: Float, yawRadians: Float = 0, halfWidth: Float = 4) -> EnvironmentScreenRestPose {
        let halfH = screenHeight / 2
        let rot = simd_quatf(angle: yawRadians, axis: [0, 1, 0])
        return EnvironmentScreenRestPose(center: rot.act([0, bottomHeight + halfH, -distance]), right: rot.act([1, 0, 0]), up: [0, 1, 0], normal: rot.act([0, 0, 1]), halfWidth: halfWidth,
            halfHeight: halfH)
    }

    @Test("docked pose solver handles zero elevation, scaling, rigid pitch, viewer height, yaw, and mesh scale")
    func dockedPoseSolverContracts() {
        let ocean = EnvironmentSceneMapping.geometry(for: .ocean)
        let quiet = EnvironmentSceneMapping.geometry(for: .quietRoom)
        let oceanRest = Self.restPose(bottomHeight: 0.75, distance: 15, screenHeight: 9)
        let quietRest = Self.restPose(bottomHeight: 0.75, distance: 15.98, screenHeight: 4.5)

        let p0 = PlaybackDockedPoseSolver.solve(transform: .init(distance: 10, elevationDegrees: 0, scale: 4.5), geometry: ocean, restPose: oceanRest, meshSize: .zero)
        #expect(abs(p0.bottomEdgeCenter.y - 0.75) < 0.0001 && abs(p0.bottomEdgeCenter.z - -10) < 0.0001)
        #expect(abs(p0.center.x) < 0.0001 && abs(p0.center.y - 3) < 0.0001 && abs(p0.center.z - -10) < 0.0001)
        #expect(simd_length(p0.up - [0, 1, 0]) < 0.0001 && simd_length(p0.normal - [0, 0, 1]) < 0.0001 && simd_length(p0.right - [1, 0, 0]) < 0.0001)
        #expect(abs(p0.effectiveDistance - 10) < 0.0001 && abs(p0.roomPosition.x) < 0.0001 && abs(p0.roomPosition.y) < 0.0001 && abs(p0.roomPosition.z - 5) < 0.0001)
        #expect(abs((p0.center.z - p0.roomPosition.z) - -15) < 0.0001 && abs(p0.roomRotation.real - 1) < 0.0001)

        for h in [4.5, 9.0, 12.0] {
            let p = PlaybackDockedPoseSolver.solve(transform: .init(distance: 15, elevationDegrees: 0, scale: h), geometry: ocean, restPose: oceanRest, meshSize: .zero)
            #expect(abs(p.bottomEdgeCenter.y - 0.75) < 0.0001 && abs(p.halfHeight - Float(h) / 2) < 0.0001 && abs(p.center.y - (0.75 + Float(h) / 2)) < 0.0001)
        }

        let p90 = PlaybackDockedPoseSolver.solve(transform: .init(distance: 12, elevationDegrees: 90, scale: 4.5), geometry: quiet, restPose: quietRest, meshSize: .zero)
        #expect(abs(p90.effectiveDistance - 12) < 0.0001 && simd_length(p90.bottomEdgeCenter - [0, 12.75, 0]) < 0.001)
        #expect(simd_length(p90.up - [0, 0, 1]) < 0.001 && simd_length(p90.normal - [0, -1, 0]) < 0.001)
        #expect(simd_length(p90.roomRotation.act([0, 1, 0]) - [0, 0, 1]) < 0.001 && simd_length(p90.roomPosition - [0, -3.23, -0.75]) < 0.01)

        let mv = PlaybackDockedPoseSolver.solve(transform: .init(distance: 8, elevationDegrees: 0, scale: 4.5), geometry: quiet, restPose: quietRest, meshSize: .zero)
        #expect(abs(mv.effectiveDistance - 8) < 0.0001 && abs(mv.center.z - -8) < 0.0001 && abs(mv.roomPosition.z - (15.98 - 8)) < 0.0001)
        #expect(abs((mv.center.z - mv.roomPosition.z) - -15.98) < 0.0001 && abs(mv.roomPosition.x) < 0.0001 && abs(mv.roomPosition.y) < 0.0001)

        let lvl = PlaybackDockedPoseSolver.solve(transform: .init(distance: 10, elevationDegrees: 0, scale: 4.5), geometry: quiet, restPose: quietRest, meshSize: .zero)
        let rsd = PlaybackDockedPoseSolver.solve(transform: .init(distance: 10, elevationDegrees: 0, scale: 4.5, viewerHeight: 1.5), geometry: quiet, restPose: quietRest, meshSize: .zero)
        #expect(abs(rsd.center.y - (lvl.center.y - 1.5)) < 0.0001 && abs(rsd.roomPosition.y - (lvl.roomPosition.y - 1.5)) < 0.0001 && abs(rsd.center.z - lvl.center.z) < 0.0001
            && abs(rsd.roomPosition.z - lvl.roomPosition.z) < 0.0001)

        let p30 = PlaybackDockedPoseSolver.solve(transform: .init(distance: 8, elevationDegrees: 30, scale: 9), geometry: ocean, restPose: oceanRest, meshSize: .zero)
        let pivot = SIMD3<Float>(0, 0.75, 0)
        #expect(simd_length(p30.roomPosition - (p30.roomRotation.act(SIMD3<Float>(0, 0, 7) - pivot) + pivot)) < 0.001)
        #expect(abs(p30.roomPosition.y - (0.75 - 0.75 * cos(.pi / 6) - 3.5)) < 0.001 && abs(p30.roomPosition.z - (-0.375 + 7 * cos(.pi / 6))) < 0.001 && abs(p30.effectiveDistance - 8) < 0.0001)

        let yawed = PlaybackDockedPoseSolver.solve(transform: .init(distance: 10, elevationDegrees: 0, scale: 4.5), geometry: ocean, restPose: Self.restPose(bottomHeight: 0.75, distance: 15,
            screenHeight: 9, yawRadians: .pi / 2), meshSize: .zero)
        #expect(simd_length(yawed.center - [-10, 3, 0]) < 0.001 && simd_length(yawed.right - [0, 0, -1]) < 0.001 && simd_length(yawed.up - [0, 1, 0]) < 0.001 && simd_length(yawed.normal - [1, 0,
            0]) < 0.001)

        let scaled = PlaybackDockedPoseSolver.solve(transform: .init(distance: 10, elevationDegrees: 0, scale: 3.6), geometry: ocean, restPose: oceanRest, meshSize: [4, 2])
        #expect(abs(scaled.meshScale - 1.8) < 0.0001 && abs(scaled.halfHeight - 1.8) < 0.0001 && abs(scaled.halfWidth - 3.6) < 0.0001)
    }
}

@MainActor
@Suite("Environment screen rest pose")
struct EnvironmentScreenRestPoseTests {
    @Test("docking regions resolve wall screens through scene roots and flip backward-facing regions")
    func dockingRegionsResolveScreenRestPoses() {
        let qPose = EnvironmentScreenRestPose(dockingRegionWorldTransform: Transform(scale: .one, rotation: simd_quatf(angle: 0, axis: [0, 1, 0]), translation: [0, 3.5, -7.98]).matrix,
            width: 14.23, screenHeight: 8)
        #expect(abs(qPose.screenWidth - 14.23) < 0.001 && abs(qPose.screenHeight - 8) < 0.001 && abs(qPose.bottomHeight - -0.5) < 0.001 && abs(qPose.distance - 7.98) < 0.001
            && abs(qPose.yawRadians) < 0.001)
        #expect(simd_length(qPose.normal - [0, 0, 1]) < 0.001 && simd_length(qPose.up - [0, 1, 0]) < 0.001 && simd_length(qPose.right - [1, 0, 0]) < 0.001)

        let root = Transform(scale: .one, rotation: simd_quatf(angle: -.pi / 2, axis: [0, 1, 0]), translation: [0, -5, 0])
        let region = Transform(scale: .one, rotation: simd_quatf(angle: .pi / 2, axis: [0, 1, 0]), translation: [-15, 5.2, 0])
        let oPose = EnvironmentScreenRestPose(dockingRegionWorldTransform: root.matrix * region.matrix, width: 14.23, screenHeight: 8)
        #expect(
            simd_length(oPose.center - [0, 0.2, -15]) < 0.001
                && abs(oPose.screenWidth - 14.23) < 0.001 && abs(oPose.screenHeight - 8) < 0.001
                && abs(oPose.distance - 15) < 0.001 && abs(oPose.bottomHeight - -3.8) < 0.001
                && abs(oPose.yawRadians) < 0.001 && simd_length(oPose.normal - [0, 0, 1]) < 0.001
        )

        let back = EnvironmentScreenRestPose(dockingRegionWorldTransform: Transform(scale: .one, rotation: simd_quatf(angle: .pi, axis: [0, 1, 0]), translation: [0, 3.5, -7.98]).matrix,
            width: 14.23, screenHeight: 8)
        #expect(simd_length(back.normal - [0, 0, 1]) < 0.001 && simd_length(back.right - [1, 0, 0]) < 0.001 && abs(back.screenHeight - 8) < 0.001 && abs(back.screenWidth - 14.23) < 0.001)
    }
}
