import Testing

@testable import Playback

@MainActor
struct MediaFormatInterpreterTests {
    @Test("provider, sample, MV-HEVC signaling and format string normalization")
    func mediaFormatInterpretationContracts() {
        let providerWins = MediaFormatInterpreter.sourceFormat(from: .init(
            providerProjectionKind: "HalfEquirectangular", sampleProjectionKind: "Equirectangular",
            providerViewPackingKind: "SideBySide", sampleViewPackingKind: "OverUnder", isMVHEVC: false
        ))
        #expect(providerWins == SourceMediaFormatFact(contentKind: .halfEquirectangular, projection: .equirectangular180, horizontalFieldOfViewDegrees: 180, stereoLayout: .sideBySide))

        let sampleFallback = MediaFormatInterpreter.sourceFormat(from: .init(
            providerProjectionKind: "Unspecified", sampleProjectionKind: "Parametric Immersive",
            providerViewPackingKind: "Unspecified", sampleViewPackingKind: "Top-Bottom", isMVHEVC: false
        ))
        #expect(sampleFallback.contentKind == .parametricImmersive && sampleFallback.projection == .flat)
        #expect(sampleFallback.horizontalFieldOfViewDegrees == nil && sampleFallback.stereoLayout == .topBottom)

        let mvhevc = MediaFormatInterpreter.sourceFormat(from: .init(providerProjectionKind: nil, sampleProjectionKind: nil, providerViewPackingKind: nil, sampleViewPackingKind: nil,
            isMVHEVC: true))
        #expect(mvhevc.contentKind == .spatialVideo && mvhevc.projection == .flat && mvhevc.horizontalFieldOfViewDegrees == nil && mvhevc.stereoLayout == .multiview)

        let aiv = MediaFormatInterpreter.sourceFormat(from: .init(
            providerProjectionKind: "AppleImmersiveVideo", sampleProjectionKind: nil,
            providerViewPackingKind: nil, sampleViewPackingKind: nil, isMVHEVC: true
        ))
        #expect(aiv.contentKind == .appleImmersiveVideo)

        #expect(MediaFormatInterpreter.projection(from: "Half-Equirectangular") == .equirectangular180)
        #expect(MediaFormatInterpreter.projection(from: "Apple Immersive Video") == .flat)
        #expect(MediaFormatInterpreter.stereoLayout(from: "Left_Right") == .sideBySide)
        #expect(MediaFormatInterpreter.stereoLayout(from: "Over Under") == .topBottom)
        #expect(MediaFormatInterpreter.projection(from: "Unspecified") == nil && MediaFormatInterpreter.stereoLayout(from: "Unspecified") == nil)
        #expect(MediaFormatInterpreter.effectiveHorizontalFieldOfViewDegrees(for: .equirectangular360, explicitDegrees: nil) == 360)
        #expect(MediaFormatInterpreter.effectiveHorizontalFieldOfViewDegrees(for: .customAngle, explicitDegrees: 237) == 240)
    }
}
