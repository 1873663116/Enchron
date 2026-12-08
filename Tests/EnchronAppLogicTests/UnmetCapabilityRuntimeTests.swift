import Foundation
import PlaybackCore
@_spi(Testing) @testable import Playback
import Testing
@testable import Enchron

@MainActor
@Test("PlaybackRuntime maps capability facts, suppresses diagnostic wording on preventing capability, and resets on new requests")
func unmetCapabilityAndOverviewRuntime() throws {
    var diagnostics = PlaybackDiagnostics()
    diagnostics.codecName = "hevc"
    diagnostics.isMVHEVC = true
    #expect(UnmetCapability.all(from: PlaybackRuntime.capabilityFacts(from: diagnostics)).isEmpty)

    diagnostics.rendererInputIsMultiview = false
    diagnostics.audioRetired = true
    diagnostics.audioRetirementReason = "The selected audio track could not be decoded."
    let facts = PlaybackRuntime.capabilityFacts(from: diagnostics)
    #expect(facts.codecName == "hevc" && facts.sourceIsMultiview && facts.deliveredIsMultiview == false)
    #expect(facts.audioRetired && facts.audioRetirementReason == diagnostics.audioRetirementReason && facts.rendererFailedToDecode == false)

    let controller = PlaybackCoreController()
    let runtime = PlaybackRuntime(controller: controller)
    var prores = PlaybackDiagnostics()
    prores.codecName = "prores"
    prores.rendererFailedToDecode = true
    prores.rendererError = "Cannot Decode"
    controller.onDiagnosticsChange?(prores)
    controller.onStatusChange?(.failed("Cannot Decode"))
    #expect(runtime.unmetCapabilities.first?.reason.contains("ProRes decoder") == true)
    #expect(runtime.unmetCapabilities.first?.preventsPlayback == true)
    #expect(runtime.userVisibleIssue == .capabilityUnavailable(.videoDecoderUnavailable))
    #expect(runtime.diagnostics.rendererError == "Cannot Decode")

    runtime.prepareForPlayback(PlaybackLaunchRequest(
        url: try #require(URL(string: "https://example.invalid/video.mp4")),
        displayName: "Episode", initialMetadata: PlaybackMediaMetadata(overview: "Episode overview")
    ))
    #expect(runtime.unmetCapabilities.isEmpty && runtime.overview == "Episode overview")

    runtime.prepareForPlayback(PlaybackLaunchRequest(url: URL(fileURLWithPath: "/Volumes/Cortisol/Media/local.mp4"), displayName: "local.mp4"))
    #expect(runtime.overview == nil)
}
