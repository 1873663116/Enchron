import Foundation
@testable import Playback
@testable import PlaybackCore
import Testing

/// Bug 6: a tap that lands while a video is still opening (`.loading`/`.ready`)
/// must never be replayed as a play/pause transport command once it starts.
@MainActor
@Suite("Playback surface gesture transport gating")
struct PlaybackSurfaceGestureTransportTests {
    @Test("double tap while the video is opening only summons controls")
    func doubleTapDuringOpeningSummonsControls() {
        var state = PlaybackSurfaceGestureState()
        let opening = context(isPlaying: false, transportSettled: false)
        #expect(state.begin(at: 0, width: 600, context: opening).isEmpty)
        #expect(state.end(at: 0.05, context: opening).isEmpty)
        #expect(state.begin(at: 0.15, width: 600, context: opening).isEmpty)
        let effects = state.end(at: 0.2, context: opening)
        #expect(effects == [.toggleControls])
        #expect(!effects.contains(.togglePlayback))
    }

    @Test("single tap while the video is opening never pauses it")
    func singleTapDuringOpeningNeverPauses() {
        var state = PlaybackSurfaceGestureState()
        let opening = context(isPlaying: false, transportSettled: false)
        #expect(state.begin(at: 0, width: 600, context: opening).isEmpty)
        #expect(state.end(at: 0.05, context: opening).isEmpty)
        let effects = state.advance(to: 0.4, context: opening)
        #expect(effects == [.toggleControls])
        #expect(!effects.contains(.togglePlayback))
    }

    @Test("double tap on a settled video still toggles playback")
    func doubleTapWhenSettledTogglesPlayback() {
        var state = PlaybackSurfaceGestureState()
        let paused = context(isPlaying: false, transportSettled: true)
        #expect(!state.begin(at: 0, width: 600, context: paused).contains(.togglePlayback))
        #expect(state.end(at: 0.05, context: paused).isEmpty)
        _ = state.begin(at: 0.15, width: 600, context: paused)
        #expect(state.end(at: 0.2, context: paused) == [.togglePlayback])

        let playing = context(isPlaying: true, transportSettled: true)
        _ = state.begin(at: 1, width: 600, context: playing)
        _ = state.end(at: 1.05, context: playing)
        _ = state.begin(at: 1.15, width: 600, context: playing)
        #expect(state.end(at: 1.2, context: playing) == [.togglePlayback])
    }

    @Test("an unsettled transport refuses a toggle intent instead of queueing a pause")
    func unsettledTransportRefusesToggleIntent() {
        var intent = PlaybackSurfaceTransportIntent()
        #expect(intent.toggle(isPlaying: false, settled: false) == nil)
        #expect(intent.desiredPlaying == nil && intent.revision == 0)
        intent.preservePlayback(isPlaying: false, settled: false)
        #expect(intent.desiredPlaying == nil)

        #expect(intent.toggle(isPlaying: false) == true)
        #expect(intent.desiredPlaying == true)
        #expect(intent.toggle(isPlaying: true) == false)
        #expect(intent.desiredPlaying == false)

        intent.clear()
        #expect(intent.desiredPlaying == nil && intent.desiredRate == nil)
    }

    @Test("a double tap during opening summons controls and leaves the runtime playing")
    func doubleTapDuringOpeningDoesNotPauseRuntime() async throws {
        let core = PlaybackCoreController()
        let runtime = PlaybackRuntime(controller: core)
        let request = PlaybackLaunchRequest(
            source: try PlaybackAddress(localFileURL: try openingFixtureURL()),
            displayName: "gesture-opening"
        )
        runtime.prepareForPlayback(request)
        #expect(!runtime.surfaceTransportIsSettled)
        #expect(runtime.productLifecycle != .playing && runtime.productLifecycle != .paused)

        let session = PlaybackSessionModel()
        let controller = runtime.surfaceGestureController(session: session)
        let owner = UUID()
        #expect(controller.begin(owner: owner))
        controller.end(owner: owner)
        #expect(controller.begin(owner: owner))
        controller.end(owner: owner)
        #expect(session.showControls)

        core.onStatusChange?(.ready)
        #expect(runtime.productLifecycle == .ready)
        core.onStatusChange?(.playing)
        #expect(runtime.productLifecycle == .playing)
        try await Task.sleep(for: .milliseconds(30))
        #expect(runtime.productLifecycle == .playing)
        #expect(runtime.userVisibleIssue == nil)
    }

    private func context(isPlaying: Bool, transportSettled: Bool) -> PlaybackSurfaceGestureContext {
        PlaybackSurfaceGestureContext(
            controlsVisible: false,
            enabled: true,
            isPlaying: isPlaying,
            positionSeconds: 0,
            durationSeconds: 0,
            playbackRate: 1,
            holdPlaybackRate: 2,
            transportSettled: transportSettled
        )
    }

    private func openingFixtureURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "gesture-opening-\(UUID().uuidString).wav")
        try Data(repeating: 0, count: 44).write(to: url)
        return url
    }
}
