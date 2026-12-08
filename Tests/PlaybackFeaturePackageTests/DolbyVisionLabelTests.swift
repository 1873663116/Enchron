import Playback
import Testing

@Test("Dolby Vision labels, user fallback eligibility, HDR labels, and MediaProfile preference")
func dolbyVisionAndHDRLabels() {
    #expect(PlaybackModel.DolbyVision(profile: 8, crossCompatibilityID: 1).label == "Dolby Vision Profile 8.1")
    #expect(PlaybackModel.DolbyVision(profile: 7, crossCompatibilityID: 6, fallbackTo: .hdr10).label == "Dolby Vision Profile 7.6 Fallback to HDR10")
    #expect(PlaybackModel.DolbyVision(profile: 7, crossCompatibilityID: 6, fallbackTo: .hlg).label == "Dolby Vision Profile 7.6 Fallback to HLG")
    #expect(PlaybackModel.DolbyVision(profile: 8, crossCompatibilityID: 4).label == "Dolby Vision Profile 8.4")
    #expect(PlaybackModel.DolbyVision(profile: 5, crossCompatibilityID: 0).label == "Dolby Vision Profile 5")
    #expect(PlaybackModel.DolbyVision(profile: 5, crossCompatibilityID: 0, fallbackTo: .hdr10).label == "Dolby Vision Profile 5 Fallback to HDR10")

    #expect(PlaybackModel.DolbyVision(profile: 8, crossCompatibilityID: 1).offersUserSelectableFallback)
    #expect(!PlaybackModel.DolbyVision(profile: 5, crossCompatibilityID: 0).offersUserSelectableFallback)
    #expect(!PlaybackModel.DolbyVision(profile: 7, crossCompatibilityID: 6, fallbackTo: .hdr10).offersUserSelectableFallback)

    #expect(PlaybackModel.HDRType.hdr10.label == "HDR10" && PlaybackModel.HDRType.hlg.label == "HLG" && PlaybackModel.HDRType.dolbyVision.label == "Dolby Vision")

    let profile = PlaybackModel.MediaProfile(
        projectionType: .flat, hdrType: .hdr10,
        dolbyVision: PlaybackModel.DolbyVision(profile: 7, crossCompatibilityID: 6, fallbackTo: .hdr10),
        resolution: .init(width: 3840, height: 2160)
    )
    #expect(profile.dolbyVision?.label == "Dolby Vision Profile 7.6 Fallback to HDR10" && profile.hdrType == .hdr10)
}
