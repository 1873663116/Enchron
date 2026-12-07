import Playback
import Testing

@Test("unmet capability classification covers blocking ProRes, flattened multiview, retired audio, and coexistence")
@MainActor
func unmetCapabilityClassification() {
    let blocked = UnmetCapability.all(from: PlaybackCapabilityFacts(codecName: "prores", rendererFailedToDecode: true))
    #expect(blocked.count == 1 && blocked.first?.preventsPlayback == true && blocked.first?.reason.contains("no ProRes decoder") == true)
    #expect(UnmetCapability.all(from: PlaybackCapabilityFacts(codecName: "prores", rendererFailedToDecode: false)).isEmpty)

    let flattened = UnmetCapability.all(from: PlaybackCapabilityFacts(codecName: "hevc", sourceIsMultiview: true, deliveredIsMultiview: false))
    #expect(flattened.map(\.id) == ["video.multiviewFlattened"] && flattened.allSatisfy { !$0.preventsPlayback })
    #expect(UnmetCapability.all(from: PlaybackCapabilityFacts(codecName: "hevc", sourceIsMultiview: true, deliveredIsMultiview: true)).isEmpty)

    let audio = UnmetCapability.all(from: PlaybackCapabilityFacts(audioRetired: true, audioRetirementReason: "The audio track is DTS, which this device cannot decode."))
    #expect(audio.map(\.id) == ["audio.retired"] && audio.first?.reason.contains("DTS") == true)

    let combined = UnmetCapability.all(from: PlaybackCapabilityFacts(codecName: "prores", sourceIsMultiview: true, deliveredIsMultiview: false, audioRetired: true, rendererFailedToDecode: true))
    #expect(combined.count == 3 && combined.filter(\.preventsPlayback).count == 1)
}
