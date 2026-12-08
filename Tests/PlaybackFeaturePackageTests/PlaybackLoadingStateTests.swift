import Foundation
import PlaybackCore
import Testing

@testable import Enchron
@testable import Playback

@MainActor
@Suite(.serialized)
struct PlaybackLoadingStateTests {
    @Test("loading state machine covers opening, starvation, recovery, pause, seek, audio switch, and teardown")
    func loadingStateMachineTransitions() {
        var sm = PlaybackLoadingStateMachine()
        sm.beginOpening(runtimeGeneration: 1, requestID: "request")
        sm.bindTechnicalSession("session", runtimeGeneration: 1)
        #expect(sm.state.visibility == .loading && sm.state.stage == .opening)
        sm.presentationBecameUsable(technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state == .none)

        sm.receive(obs(.starved, id: 7), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .paused)
        #expect(sm.state == .none)
        sm.receive(obs(.starved, id: 7), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state.visibility == .loading && sm.state.stage == .starved)
        sm.receive(obs(.recovered, id: 6), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state.stage == .starved)
        sm.receive(obs(.recovered, id: 7), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state == .none)
        sm.receive(obs(.recovered, id: 4), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state == .none)

        var lag = obs(.starved, id: 9)
        lag.evidence?.detectionSource = .deliveryLag
        lag.evidence?.watchdogCause = nil
        sm.receive(lag, technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state.visibility == .loading && sm.state.stage == .starved)
        sm.receive(.init(phase: .inactive), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state == .none)

        sm.receive(obs(.starved, id: 9), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        sm.clearTransientLoading()
        #expect(sm.state == .none)

        sm.receive(obs(.starved, id: 11), technicalSessionID: "session", runtimeGeneration: 0, lifecycle: .playing)
        #expect(sm.state == .none)

        sm.beginSeek(targetSeconds: 999.9, technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state.stage == .seeking)
        sm.receive(obs(.starved, id: 30), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state.stage == .seeking)
        sm.endSeek(technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state == .none)
        sm.receive(obs(.starved, id: 31), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        sm.endSeek(technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state.stage == .starved)
        sm.clearStage()
        #expect(sm.state == .none)

        sm.beginSeek(targetSeconds: 4, technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state.stage == .seeking)
        sm.endSeek(technicalSessionID: "session", runtimeGeneration: 1)
        sm.beginRecovery(technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state.stage == .recovering)
        sm.endRecovery(technicalSessionID: "session", runtimeGeneration: 1)
        sm.receive(obs(.starved, id: 30), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state.stage == .starved)
        sm.clearStage()

        sm.beginAudioTrackSwitch(fromTrackID: "1", targetSeconds: 42, technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state.visibility == .loading && sm.state.stage == .switchingAudioTrack)
        if case .switchingAudioTrack(let ev) = sm.state.causalEvidence {
            #expect(ev.runtimeGeneration == 1 && ev.technicalSessionID == "session" && ev.fromTrackID == "1" && ev.targetSeconds == 42 && ev.startedAtMillis > 0)
        } else { Issue.record("expected switchingAudioTrack evidence") }
        for p in PlaybackPresentation.allCases where p.usesImmersiveSpace {
            #expect(ImmersivePlaybackStallIndicatorPlacement.isVisible(loadingStage: sm.state.stage, presentation: p, transitionIsActive: false))
        }
        #expect(WindowPlaybackLoadingVisibility.shouldShow(hasPlaybackError: false, loadingVisibility: sm.state.visibility, isPresentationTransitionActive: false))
        sm.receive(obs(.starved, id: 41), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state.stage == .switchingAudioTrack)
        sm.endAudioTrackSwitch(technicalSessionID: "session", runtimeGeneration: 1)
        #expect(sm.state == .none)

        sm.beginOpening(runtimeGeneration: 1, requestID: "request", technicalSessionID: "replacement")
        sm.receive(obs(.starved, id: 10), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state.stage == .opening)
        sm.presentationBecameUsable(technicalSessionID: "replacement", runtimeGeneration: 1)
        #expect(sm.state == .none)

        sm.clear()
        sm.beginSeek(targetSeconds: 4, technicalSessionID: "session", runtimeGeneration: 1)
        sm.beginRecovery(technicalSessionID: "session", runtimeGeneration: 1)
        sm.receive(obs(.starved, id: 31), technicalSessionID: "session", runtimeGeneration: 1, lifecycle: .playing)
        #expect(sm.state == .none)
    }

    @Test("seek indication delay shows seeking, hides fast seeks, clears on completion, and restarts on superseding seek")
    func seekIndicationDelayContracts() async throws {
        let runtime = try await openedAudioRuntime()
        defer { Task { await runtime.leavePlaybackAndWait(reason: .backButton) } }

        let g1 = HeldSeek()
        runtime.debugSetSeekGate { await g1.wait() }
        runtime.seekIndicationDelay = .milliseconds(50)
        runtime.seek(to: 0.1)
        _ = await waitUntil { runtime.loadingState.stage == .seeking }
        #expect(runtime.loadingState.stage == .seeking && runtime.loadingState.visibility == .loading && seekingEvidence(runtime)?.targetSeconds == 0.1)
        for p in PlaybackPresentation.allCases where p.usesImmersiveSpace {
            #expect(ImmersivePlaybackStallIndicatorPlacement.isVisible(loadingStage: runtime.loadingState.stage, presentation: p, transitionIsActive: false))
        }
        g1.release()
        _ = await waitUntil { !runtime.seekIsInProgress }
        #expect(runtime.loadingState == .none)
        #expect(!ImmersivePlaybackStallIndicatorPlacement.isVisible(loadingStage: runtime.loadingState.stage, presentation: .docked, transitionIsActive: false))

        let g2 = HeldSeek()
        runtime.debugSetSeekGate { await g2.wait() }
        runtime.seekIndicationDelay = .seconds(2)
        runtime.seek(to: 0.1)
        var sawSeeking = false
        let end2 = ContinuousClock.now + .milliseconds(800)
        var released = false
        let releaseAt = ContinuousClock.now + .milliseconds(60)
        while ContinuousClock.now < end2 {
            if !released, ContinuousClock.now >= releaseAt { released = true; g2.release() }
            if runtime.loadingState.stage == .seeking { sawSeeking = true }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!sawSeeking && runtime.loadingState == .none)
        _ = await waitUntil { !runtime.seekIsInProgress }

        let g3 = HeldSeek()
        runtime.debugSetSeekGate { await g3.wait() }
        runtime.seekIndicationDelay = .milliseconds(300)
        runtime.seek(to: 0.1)
        let t1 = ContinuousClock.now
        var early = false
        while ContinuousClock.now - t1 < .milliseconds(200) {
            if runtime.loadingState.stage == .seeking { early = true }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!early)
        runtime.seek(to: 0.2)
        let t2 = ContinuousClock.now
        while ContinuousClock.now - t2 < .milliseconds(200) {
            if runtime.loadingState.stage == .seeking { early = true }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!early)
        _ = await waitUntil { runtime.loadingState.stage == .seeking }
        #expect(runtime.loadingState.stage == .seeking && seekingEvidence(runtime)?.targetSeconds == 0.2)
        g3.release()
        _ = await waitUntil { !runtime.seekIsInProgress }
    }

    @Test("a seek back from ended still enters the seeking stage")
    func endedSeekBackEntersSeekingStage() async throws {
        let runtime = try await openedAudioRuntime()
        defer { Task { await runtime.leavePlaybackAndWait(reason: .backButton) } }
        #expect(await waitUntil { runtime.playbackPosition.duration > 0 })
        runtime.resume()
        #expect(await waitUntil { runtime.productLifecycle == .playing })
        runtime.seek(to: runtime.playbackPosition.duration)
        #expect(await waitUntil { runtime.productLifecycle == .ended } && runtime.loadingState == .none)

        let gate = HeldSeek()
        runtime.debugSetSeekGate { await gate.wait() }
        runtime.seekIndicationDelay = .milliseconds(50)
        runtime.seek(to: runtime.playbackPosition.duration / 2)
        #expect(runtime.productLifecycle == .paused)
        #expect(await waitUntil { runtime.loadingState.stage == .seeking })
        gate.release()
        _ = await waitUntil { !runtime.seekIsInProgress }
        #expect(runtime.loadingState == .none)
    }

    @Test("runtime integrates opening, continuity, recovery, pause, audio switch rebuild, and stale callbacks")
    func runtimeIntegrationAndAudioSwitchRebuild() async throws {
        let controller = PlaybackCoreController()
        let runtime = PlaybackRuntime(controller: controller)
        let mediaURL = playbackTestAudioFixtureURL()
        try #require(FileManager.default.fileExists(atPath: mediaURL.path))
        let request = PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: mediaURL), displayName: mediaURL.lastPathComponent)
        runtime.prepareForPlayback(request)
        #expect(runtime.loadingState.stage == .opening)
        try await runtime.open(request, startTimeSeconds: 0, initialSpeed: .default, initialFormat: nil)
        defer { Task { await runtime.leavePlaybackAndWait(reason: .backButton) } }
        #expect(runtime.loadingState == .none)

        controller.onDeliveryContinuityChange?(obs(.recovered, id: 20))
        #expect(runtime.loadingState == .none)
        controller.onStatusChange?(.playing)
        controller.onDeliveryContinuityChange?(obs(.starved, id: 21))
        #expect(runtime.loadingState.stage == .starved)
        controller.onDeliveryContinuityChange?(obs(.recovered, id: 21))
        #expect(runtime.loadingState == .none)
        controller.onDeliveryContinuityChange?(obs(.starved, id: 22))
        controller.onStatusChange?(.paused)
        #expect(runtime.loadingState == .none)

        controller.onAudioTrackSwitchRebuild?(.began(targetSeconds: 3, token: 7))
        #expect(runtime.loadingState.stage == .switchingAudioTrack && runtime.loadingState.visibility == .loading)
        controller.onAudioTrackSwitchRebuild?(.ended(token: 6))
        #expect(runtime.loadingState.stage == .switchingAudioTrack)
        controller.onStatusChange?(.playing)
        controller.onDeliveryContinuityChange?(obs(.starved, id: 42))
        #expect(runtime.loadingState.stage == .switchingAudioTrack)
        controller.onAudioTrackSwitchRebuild?(.ended(token: 7))
        #expect(runtime.loadingState == .none)

        runtime.prepareForPlayback(request)
        controller.onDeliveryContinuityChange?(obs(.starved, id: 23))
        #expect(runtime.loadingState.stage == .opening)
    }

    private func obs(_ phase: PlaybackDeliveryContinuityPhase, id: UInt64) -> PlaybackDeliveryContinuityObservation {
        PlaybackDeliveryContinuityObservation(
            phase: phase,
            evidence: PlaybackDeliveryContinuityEvidence(
                incidentID: id, detectionSource: .hostWatchdog, watchdogCause: .frozenMediaClock,
                requiredLanes: ["audio", "video"], rateApplicationGeneration: 1, videoStreamEpoch: 1, audioStreamEpoch: 1,
                requestedRate: 1, frozenMediaTimeSeconds: 5, exhaustedPresentationEndSeconds: ["audio": 5, "video": 5],
                recoveredMediaTimeSeconds: phase == .recovered ? 6 : nil,
                recoveredPresentationEndSeconds: phase == .recovered ? ["audio": 8, "video": 8] : nil
            )
        )
    }

    private func seekingEvidence(_ runtime: PlaybackRuntime) -> PlaybackSeekingEvidence? {
        if case .seeking(let ev) = runtime.loadingState.causalEvidence { ev } else { nil }
    }

    private func openedAudioRuntime() async throws -> PlaybackRuntime {
        let runtime = PlaybackRuntime(controller: PlaybackCoreController())
        let url = playbackTestAudioFixtureURL()
        let request = PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: url), displayName: url.lastPathComponent)
        runtime.prepareForPlayback(request)
        try await runtime.open(request, startTimeSeconds: 0, initialSpeed: .default, initialFormat: nil)
        return runtime
    }
}

@MainActor
private final class HeldSeek {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false
    func wait() async {
        if isReleased { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        isReleased = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
