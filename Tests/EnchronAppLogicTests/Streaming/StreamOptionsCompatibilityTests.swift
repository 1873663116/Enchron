import GameStreaming
import XCTest

nonisolated final class StreamOptionsCompatibilityTests: XCTestCase {
    func testLegacyDecodingAndMigration() throws {
        let legacy = try JSONDecoder().decode(StreamOptions.self, from: Data("""
        {"resolution":"r1920x1080","frameRate":60,"bitrateKbps":20000,"codec":"hevc","hdrEnabled":true,"framePacing":false,"customBitrateEnabled":true}
        """.utf8))
        XCTAssertEqual(legacy.resolution, .r1920x1080)
        XCTAssertEqual(legacy.frameRate, 60)
        XCTAssertEqual(legacy.bitrateKbps, 20000)
        XCTAssertEqual(legacy.codec, .hevc)
        XCTAssertTrue(legacy.hdrEnabled)
        XCTAssertFalse(legacy.frameBuffer)
        XCTAssertTrue(legacy.customBitrateEnabled)
        XCTAssertFalse(legacy.swapABXYButtons)
        XCTAssertFalse(legacy.playAudioOnPC)
        XCTAssertEqual(legacy.mouseTrackingMode, .relative)
        XCTAssertFalse(legacy.optimizeGameSettings)

        XCTAssertTrue(try JSONDecoder().decode(StreamOptions.self, from: Data(#"{"framePacing":true}"#.utf8)).frameBuffer)
        XCTAssertFalse(try JSONDecoder().decode(StreamOptions.self, from: Data(#"{"framePacing":true,"frameBuffer":false}"#.utf8)).frameBuffer)
        XCTAssertEqual(try JSONDecoder().decode(StreamOptions.self, from: Data(#"{"bluetoothMouseEnabled":false,"absoluteTouchMode":true}"#.utf8)).mouseTrackingMode, .relative)
        XCTAssertEqual(try JSONDecoder().decode(StreamOptions.self, from: Data("{}".utf8)).audioLayout, .stereo)
    }

    func testDefaultsCustomResolutionAudioAndRoundTrip() throws {
        let defaults = StreamOptions()
        XCTAssertEqual(defaults.mouseTrackingMode, .relative)
        XCTAssertFalse(defaults.swapABXYButtons)
        XCTAssertFalse(defaults.playAudioOnPC)
        XCTAssertFalse(defaults.optimizeGameSettings)
        XCTAssertEqual(defaults.audioLayout, .stereo)
        XCTAssertEqual([StreamAudioLayout.stereo, .surround51, .surround71].map(\.channelCount), [2, 6, 8])
        XCTAssertTrue(defaults.playsAudioLocally)
        XCTAssertFalse(StreamOptions(playAudioOnPC: true).playsAudioLocally)
        XCTAssertFalse(defaults.showPerformanceOverlay)

        var custom = StreamOptions()
        custom.resolution = .custom
        custom.customWidth = 1600
        custom.customHeight = 900
        XCTAssertEqual([custom.streamWidth, custom.streamHeight], [1600, 900])
        XCTAssertTrue(custom.readableValue.hasPrefix("resolution=1600x900;"), custom.readableValue)

        var configured = StreamOptions()
        configured.swapABXYButtons = true
        configured.playAudioOnPC = true
        configured.mouseTrackingMode = .absolute
        configured.optimizeGameSettings = true
        XCTAssertTrue(configured.readableValue.hasSuffix(
            "swapABXY=true;audioOnPC=true;mouseTracking=absolute;optimizeGameSettings=true;audioLayout=stereo;statsOverlay=false"
        ), configured.readableValue)
        XCTAssertEqual(try JSONDecoder().decode(StreamOptions.self, from: JSONEncoder().encode(configured)), configured)

        configured.showPerformanceOverlay = true
        configured.audioLayout = .surround51
        let decoded = try JSONDecoder().decode(StreamOptions.self, from: JSONEncoder().encode(configured))
        XCTAssertTrue(decoded.showPerformanceOverlay)
        XCTAssertEqual(decoded.audioLayout, .surround51)
    }
}
