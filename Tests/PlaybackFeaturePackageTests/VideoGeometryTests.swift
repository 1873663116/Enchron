import Foundation
import Playback
import Testing

@Suite("Video display geometry")
struct VideoGeometryTests {
    @Test("sample aspect ratio derives display dimensions, stays separate from encoded size, and round-trips through JSON")
    func displayGeometryAndPersistence() throws {
        let tall = PlaybackModel.MediaProfile.PixelAspectRatio(horizontalSpacing: 1, verticalSpacing: 4)
        #expect(PlaybackModel.StereoLayout.sideBySide.outputDisplayDimensions(inputWidth: 8_192, inputHeight: 4_096, pixelAspectRatio: .square) == .init(width: 4_096, height: 4_096))
        #expect(PlaybackModel.StereoLayout.topBottom.outputDisplayDimensions(inputWidth: 8_192, inputHeight: 4_096, pixelAspectRatio: tall) == .init(width: 2_048, height: 2_048))

        let profile = PlaybackModel.MediaProfile(projectionType: .equirectangular180, stereoLayout: .topBottom, hdrType: .sdr, resolution: .init(width: 8_192, height: 4_096), pixelAspectRatio: tall)
        #expect(profile.resolution == .init(width: 8_192, height: 4_096) && profile.displayDimensions(for: .topBottom) == .init(width: 2_048, height: 2_048))
        let roundTripped = try JSONDecoder().decode(PlaybackModel.MediaProfile.self, from: JSONEncoder().encode(profile))
        #expect(roundTripped == profile && roundTripped.pixelAspectRatio == tall)

        let legacy = PlaybackModel.MediaProfile(projectionType: .flat, hdrType: .sdr, resolution: .init(width: 1_920, height: 1_080))
        var obj = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        obj.removeValue(forKey: "sampleAspectRatio")
        let decodedLegacy = try JSONDecoder().decode(PlaybackModel.MediaProfile.self, from: JSONSerialization.data(withJSONObject: obj))
        #expect(decodedLegacy.pixelAspectRatio == .square)
    }
}
