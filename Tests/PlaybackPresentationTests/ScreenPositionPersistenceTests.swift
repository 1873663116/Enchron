import Playback
import XCTest

nonisolated final class ScreenPositionPersistenceTests: XCTestCase {
    func testScreenPositionPersistenceRoundTripIsolationUnclampedAndLegacyFallback() async throws {
        let suite = "enchron.tests.screen-position.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaybackPresentationStorage.makeScreenPositionStore(suiteName: suite)

        await store.savePosition(for: "enchron-environment", distanceMeters: 2.4, elevationDegrees: 12, screenScale: 1.3, viewerHeightMeters: 0.7)
        let savedOpt = await store.loadPosition(for: "enchron-environment")
        let saved = try XCTUnwrap(savedOpt)
        XCTAssertEqual(saved.distanceMeters, 2.4); XCTAssertEqual(saved.elevationDegrees, 12)
        XCTAssertEqual(saved.screenScale, 1.3); XCTAssertEqual(saved.viewerHeightMeters, 0.7)

        await store.savePosition(for: "ocean", distanceMeters: 2.4, elevationDegrees: 12, screenScale: 1.3, viewerHeightMeters: 0)
        await store.savePosition(for: "tidal", distanceMeters: 4.8, elevationDegrees: -18, screenScale: 0.8, viewerHeightMeters: 0)
        let oceanOpt = await store.loadPosition(for: "ocean")
        let tidalOpt = await store.loadPosition(for: "tidal")
        let ocean = try XCTUnwrap(oceanOpt)
        let tidal = try XCTUnwrap(tidalOpt)
        XCTAssertEqual(ocean.distanceMeters, 2.4); XCTAssertEqual(ocean.elevationDegrees, 12); XCTAssertEqual(ocean.screenScale, 1.3)
        XCTAssertEqual(tidal.distanceMeters, 4.8); XCTAssertEqual(tidal.elevationDegrees, -18); XCTAssertEqual(tidal.screenScale, 0.8)

        await store.savePosition(for: "quiet-room", distanceMeters: 200, elevationDegrees: -45, screenScale: 40, viewerHeightMeters: 0)
        let qrOpt = await store.loadPosition(for: "quiet-room")
        let qr = try XCTUnwrap(qrOpt)
        XCTAssertEqual(qr.distanceMeters, 200); XCTAssertEqual(qr.elevationDegrees, -45); XCTAssertEqual(qr.screenScale, 40)

        defaults.set(try JSONSerialization.data(withJSONObject: ["depthOffsetMeters": 1.5, "verticalOffsetMeters": 0.2, "angleDegrees": 3.0]), forKey: "enchron.screenPos.legacy")
        let legOpt = await store.loadPosition(for: "legacy")
        let leg = try XCTUnwrap(legOpt)
        XCTAssertEqual(leg.distanceMeters, PlaybackDockedPlacementLimits.fallback.defaultDistance)
        XCTAssertEqual(leg.elevationDegrees, PlaybackDockedPlacementLimits.fallback.defaultElevationDegrees)
        XCTAssertEqual(leg.screenScale, PlaybackDockedPlacementLimits.fallback.defaultScreenHeight)
    }
}
