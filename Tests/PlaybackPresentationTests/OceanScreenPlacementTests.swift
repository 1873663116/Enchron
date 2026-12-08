import EnvironmentSceneContract
import Playback
import Testing
import simd

@MainActor
struct OceanScreenPlacementTests {
    @Test("the loaded ocean screen grows upward and preserves the scene and viewing distances")
    func loadedOceanScreenPreservesBottomEdge() async throws {
        let scene = try #require(EnvironmentSceneMapping.scene(for: .ocean))
        let root = try await scene.load()
        let authored = try #require(EnvironmentScreenRestPose.dockingRegion(in: root, screenHeight: 16))
        let rest = try #require(scene.restPose)
        #expect(abs(rest.screenHeight - 20) < 0.001 && abs(rest.center.y - authored.center.y - 2) < 0.001 && abs(rest.bottomHeight - authored.bottomHeight) < 0.001
            && abs(rest.distance - authored.distance) < 0.001)
        let geo = scene.descriptor.geometry
        for d in [12.0, 13.0, 47.0] {
            for e in [0.0, 30.0, 90.0] {
                for h in [-3.0, -2.0, 5.0] {
                    let orig = PlaybackDockedPoseSolver.solve(transform: .init(distance: d, elevationDegrees: e, scale: 16, viewerHeight: h), geometry: geo, restPose: authored, meshSize: [16, 9])
                    let big = PlaybackDockedPoseSolver.solve(transform: .init(distance: d, elevationDegrees: e, scale: 20, viewerHeight: h), geometry: geo, restPose: rest, meshSize: [16, 9])
                    #expect(simd_distance(big.bottomEdgeCenter, orig.bottomEdgeCenter) < 0.001 && simd_distance(big.roomPosition, orig.roomPosition) < 0.001)
                    #expect(abs(big.effectiveDistance - Float(d)) < 0.001 && abs(big.halfHeight - 10) < 0.001 && abs(big.halfWidth * 2 - 35.555556) < 0.001)
                }
            }
        }
    }
}
