import Observation
import PlaybackCore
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

    @Test("steady diagnostics ticks produce zero displayMediaProfile and lightSpillGamma invalidations")
    func steadyDiagnosticsDoNotInvalidateSlowProfileOrGamma() {
        let runtime = PlaybackRuntime()
        var initial = PlaybackDiagnostics()
        initial.dimensions = "3840x2160"
        initial.codecName = "hevc"
        initial.transferFunction = "ITU_R_709_2"
        initial.videoBitDepth = 10
        initial.nominalFrameRate = 24
        initial.durationSeconds = 120
        initial.currentSeconds = 1
        runtime.receive(initial)

        #expect(runtime.displayMediaProfile?.resolution == .init(width: 3_840, height: 2_160))
        #expect(runtime.resolvedLightSpillGamma == 2.2)

        @MainActor
        final class Invalidations {
            var count = 0
            private let read: @MainActor () -> Void

            init(read: @escaping @MainActor () -> Void) {
                self.read = read
            }

            func arm() {
                withObservationTracking {
                    read()
                } onChange: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.count += 1
                        self.arm()
                    }
                }
            }
        }

        let profileTracker = Invalidations { _ = runtime.displayMediaProfile }
        let gammaTracker = Invalidations { _ = runtime.resolvedLightSpillGamma }
        let waitingTracker = Invalidations { _ = runtime.isWaitingForData }
        let unmetTracker = Invalidations { _ = runtime.unmetCapabilities }

        profileTracker.arm()
        gammaTracker.arm()
        waitingTracker.arm()
        unmetTracker.arm()

        for step in 2...101 {
            var tick = initial
            tick.currentSeconds = Double(step) * 0.25
            runtime.receive(tick)
        }

        #expect(profileTracker.count == 0)
        #expect(gammaTracker.count == 0)
        #expect(waitingTracker.count == 0)
        #expect(unmetTracker.count == 0)
        #expect(runtime.playbackPosition.seconds == 25.25)

        var changed = initial
        changed.dimensions = "1920x1080"
        changed.videoBitDepth = 8
        changed.readinessState = "stalled"
        runtime.receive(changed)

        #expect(profileTracker.count == 1)
        #expect(gammaTracker.count == 1)
        #expect(waitingTracker.count == 1)
        #expect(runtime.resolvedLightSpillGamma == 1)
        #expect(runtime.isWaitingForData == true)
    }
}
