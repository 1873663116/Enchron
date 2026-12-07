import Foundation
import PlaybackCore
import Testing

@testable import Playback

@MainActor
struct PlaybackMediaSessionDriverTests {
    @Test("failed open leaves no detached session, repeated close unbinds once, and runtime delegates callbacks")
    func driverLifecycleAndDelegationContracts() async throws {
        let c1 = PlaybackCoreController()
        let d1 = PlaybackMediaSessionDriver(controller: c1)
        let missingURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        await #expect(throws: Error.self) { try await d1.open(.init(url: missingURL)) }
        #expect(c1.activeSession == nil && d1.sessionID == nil && d1.debugSnapshot() == nil)

        let c2 = PlaybackCoreController()
        let d2 = PlaybackMediaSessionDriver(controller: c2)
        var statuses: [PlaybackStatus] = []
        var continuity: [PlaybackDeliveryContinuityPhase] = []
        d2.bindCallbacks(.init(onStatusChange: { statuses.append($0) }, onDeliveryContinuityChange: { continuity.append($0.phase) }))
        c2.onStatusChange?(.loading)
        c2.onDeliveryContinuityChange?(.init(phase: .inactive))
        await d2.close()
        let countAfterFirst = statuses.count
        await d2.close()
        #expect(countAfterFirst >= 1 && statuses.count == countAfterFirst && continuity == [.inactive])
        #expect(c2.onStatusChange == nil && c2.onDiagnosticsChange == nil && c2.onDeliveryContinuityChange == nil && c2.onAcceptedVideoFormatRevisionChange == nil)
        #expect(c2.onSessionChange == nil && c2.onSubtitleCuesChange == nil && c2.onSubtitleFrameChange == nil && c2.onAudioSpectrumFrameChange == nil)

        let c3 = PlaybackCoreController()
        let runtime = PlaybackRuntime(controller: c3)
        let req = PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: URL(fileURLWithPath: "/tmp/driver-delegation.mp4")), displayName: "driver-delegation.mp4")
        runtime.prepareForPlayback(req)
        var diagnostics = PlaybackDiagnostics(); diagnostics.currentSeconds = 12; diagnostics.durationSeconds = 30
        var obs: [PlaybackRuntimeObservation] = []
        runtime.onPlaybackObservation = { obs.append($0) }
        c3.onStatusChange?(.playing); c3.onDiagnosticsChange?(diagnostics); c3.onAcceptedVideoFormatRevisionChange?(4)
        let output = runtime.outputObservation()
        #expect(runtime.lifecycle == .playing && runtime.productLifecycle == .playing && runtime.playbackPosition.seconds == 12 && runtime.playbackPosition.duration == 30)
        #expect(runtime.effectiveVideoFormatRevision == 4 && output.lifecycle == .playing && output.positionSeconds == 12)
        #expect(obs.map(\.event) == [.lifecycle(.playing), .diagnostics(position: .init(seconds: 12, duration: 30), actualPlaybackSeconds: 0)])
        await runtime.leavePlaybackAndWait(reason: .backButton)
    }
}
