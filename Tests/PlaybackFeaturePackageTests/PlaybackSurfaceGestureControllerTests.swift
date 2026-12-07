import Foundation
@testable import Playback
@testable import PlaybackCore
import Testing

@MainActor
struct PlaybackSurfaceGestureControllerTests {
    @Test("shared gesture controller enforces owner cancellation, control visibility, and accessibility activation")
    func sharedControllerOwnerAndControlVisibilityContracts() async throws {
        let (core, rt1, session, ctrl) = makeController(current: 100, duration: 1_000)
        let old = UUID(); let new = UUID()
        #expect(ctrl.begin(owner: old))
        ctrl.end(owner: old)
        #expect(ctrl.phase == .waitingForSecondTap && ctrl.begin(owner: new))
        ctrl.update(horizontalTranslation: 300, owner: new)
        #expect(ctrl.preview?.targetSeconds == 121)
        ctrl.update(horizontalTranslation: 600, owner: new)
        #expect(ctrl.phase == .seeking && ctrl.preview?.targetSeconds == 130)
        ctrl.cancel(owner: old); ctrl.end(owner: old)
        #expect(ctrl.phase == .seeking && ctrl.preview?.targetSeconds == 130)
        ctrl.cancel(owner: new)
        #expect(ctrl.phase == .idle && ctrl.preview == nil && !session.showControls)

        #expect(ctrl.begin(owner: old)); ctrl.end(owner: old)
        core.onStatusChange?(.playing)
        #expect(ctrl.begin(owner: new))
        try #require(await waitUntil(poll: .milliseconds(5)) { ctrl.phase == .holding })
        #expect(ctrl.originalPlaybackRate == 1)
        ctrl.cancel(owner: old)
        #expect(ctrl.phase == .holding)
        ctrl.cancel(owner: new)
        #expect(ctrl.phase == .idle)

        let (_, rt2, s2, c2) = makeController()
        #expect(c2.begin(owner: old)); c2.end(owner: old)
        #expect(c2.begin(owner: new)); c2.end(owner: new)
        c2.cancel(owner: old)
        #expect(c2.phase == .waitingForSecondTap)
        try #require(await waitUntil(poll: .milliseconds(5)) { s2.showControls })
        #expect(s2.showControls && c2.phase == .idle)
        _ = (rt1, rt2)

        let (_, rt3, s3, c3) = makeController()
        s3.showControls = true
        #expect(c3.begin(owner: old))
        s3.showControls = false
        c3.end(owner: old)
        #expect(!s3.showControls && c3.phase == .waitingForSecondTap)
        c3.cancel()

        let (_, rt4, s4, c4) = makeController(current: 100, duration: 1_000)
        #expect(c4.begin(owner: old))
        c4.update(horizontalTranslation: 600, owner: old)
        #expect(c4.preview?.targetSeconds == 130)
        s4.showControls = true
        c4.synchronize()
        #expect(c4.preview == nil && c4.phase == .idle)
        c4.end(owner: old)
        #expect(s4.showControls)

        let (_, rt5, s5, c5) = makeController()
        #expect(c5.begin(owner: old)); c5.end(owner: old)
        #expect(c5.phase == .waitingForSecondTap)
        c5.tap()
        #expect(s5.showControls && c5.phase == .idle)
        _ = (rt3, rt4, rt5)
    }

    @Test("slow seek ignores old completion and applies the latest double tap intent")
    func slowSeekPreservesLatestIntent() async throws {
        let runtime = PlaybackRuntime(controller: PlaybackCoreController())
        let request = PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: try fixtureURL()), displayName: "gesture-seek")
        runtime.prepareForPlayback(request)
        try await runtime.open(request, startTimeSeconds: 0, initialSpeed: .default, initialFormat: nil)
        let gate = GestureSeekGate()
        defer { gate.releaseAll(); Task { await runtime.leavePlaybackAndWait(reason: .backButton) } }
        runtime.resume()
        try #require(await waitUntil(poll: .milliseconds(5)) { runtime.productLifecycle == .playing })
        runtime.debugSetSeekGate { await gate.wait() }
        var completed: [Double] = []
        runtime.onPlaybackObservation = { if case .seekCompleted(let t) = $0.event { completed.append(t) } }
        runtime.seekFromSurfaceGesture(to: 0.1, wasPlaying: true)
        try #require(await waitUntil(poll: .milliseconds(5)) { gate.count == 1 })
        runtime.togglePlaybackFromSurfaceGesture()
        runtime.seekFromSurfaceGesture(to: 0.2, wasPlaying: true)
        try #require(await waitUntil(poll: .milliseconds(5)) { gate.count == 2 })
        gate.release(at: 0)
        try await Task.sleep(for: .milliseconds(30))
        #expect(runtime.seekIsInProgress && runtime.playbackPosition.seconds == 0.2 && completed.isEmpty)
        gate.release(at: 1)
        try #require(await waitUntil(poll: .milliseconds(5)) { !runtime.seekIsInProgress && runtime.productLifecycle == .paused })
        #expect(completed == [0.2] && runtime.userVisibleIssue == nil)
        runtime.togglePlaybackFromSurfaceGesture()
        try #require(await waitUntil(poll: .milliseconds(5)) { runtime.productLifecycle == .playing })
        #expect(runtime.productLifecycle == .playing)
    }

    @Test("preview defers natural end, delivers once on cancel, and discards on leave", arguments: [true, false])
    func previewDeferredNaturalEnd(cancelsPreview: Bool) async throws {
        let core = PlaybackCoreController()
        let runtime = PlaybackRuntime(controller: core)
        let request = PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: try fixtureURL()), displayName: "gesture-end")
        runtime.prepareForPlayback(request)
        try await runtime.open(request, startTimeSeconds: 0, initialSpeed: .default, initialFormat: nil)
        defer { if cancelsPreview { Task { await runtime.leavePlaybackAndWait(reason: .backButton) } } }
        try #require(await waitUntil(poll: .milliseconds(5)) { runtime.playbackPosition.duration > 1 })
        runtime.seek(to: runtime.playbackPosition.duration - 1)
        try #require(await waitUntil(poll: .milliseconds(5)) { !runtime.seekIsInProgress })

        let controller = runtime.surfaceGestureController(session: PlaybackSessionModel())
        var endedActions = 0
        runtime.onPlaybackEnded = { endedActions += 1 }
        let owner = UUID()
        #expect(controller.begin(owner: owner))
        controller.update(horizontalTranslation: -100, owner: owner)
        #expect(controller.phase == .seeking)
        let duration = runtime.playbackPosition.duration
        let receipt = try #require(PlaybackEndReceipt.completion(reason: .naturalCompletion, deliveredEndSeconds: duration, declaredDurationSeconds: duration))
        core.onStatusChange?(.ended(receipt))
        try #require(await waitUntil(poll: .milliseconds(5)) { runtime.productLifecycle == .ended })
        #expect(endedActions == 0)

        if cancelsPreview {
            controller.cancel(owner: owner); #expect(endedActions == 1)
            controller.cancel(owner: owner); #expect(endedActions == 1)
        } else {
            await runtime.leavePlaybackAndWait(reason: .backButton)
            #expect(endedActions == 0 && controller.phase == .idle)
        }
    }

    private func makeController(current: Double? = nil, duration: Double? = nil) -> (PlaybackCoreController, PlaybackRuntime, PlaybackSessionModel, PlaybackSurfaceGestureController) {
        let core = PlaybackCoreController()
        let runtime = PlaybackRuntime(controller: core)
        let session = PlaybackSessionModel()
        let controller = runtime.surfaceGestureController(session: session)
        #expect(runtime.surfaceGestureController(session: session) === controller)
        if let current, let duration {
            var d = PlaybackDiagnostics(); d.currentSeconds = current; d.durationSeconds = duration
            core.onDiagnosticsChange?(d)
        }
        return (core, runtime, session, controller)
    }

    private func fixtureURL() throws -> URL {
        let url = playbackTestAudioFixtureURL()
        try #require(FileManager.default.fileExists(atPath: url.path))
        return url
    }
}

@MainActor
private final class GestureSeekGate {
    private var continuations: [CheckedContinuation<Void, Never>?] = []
    var count: Int { continuations.count }
    func wait() async { await withCheckedContinuation { continuations.append($0) } }
    func release(at index: Int) { continuations[index]?.resume(); continuations[index] = nil }
    func releaseAll() { continuations.indices.forEach { release(at: $0) } }
}
