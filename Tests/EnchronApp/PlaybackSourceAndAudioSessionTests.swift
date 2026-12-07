import CoreMedia
import Foundation
@testable import MediaServer
@testable import MediaLibrary
import MediaSource
import PlaybackCore
@_spi(Testing) @testable import Playback
import RealityKit
import SwiftUI
import UIKit
import XCTest
@testable import Enchron

nonisolated final class PlaybackSourceAndAudioSessionTests: XCTestCase {
    private static var workspaceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func requireFixture(_ relativePath: String, absolutePath: String? = nil, skipMessage: String) throws -> URL {
        let url = absolutePath.map(URL.init(fileURLWithPath:)) ?? Self.workspaceRoot.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip(skipMessage) }
        return url
    }

    @MainActor
    private func openMissingMediaUntilFailed(suitePrefix: String) async throws -> (PlaybackRuntime, PlaybackLaunchCoordinator, () -> Void) {
        let suiteName = "app.enchron.tests.\(suitePrefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let runtime = PlaybackRuntime()
        let launcher = PlaybackLaunchCoordinator(playbackRuntime: runtime, preferencesProvider: UserDefaultsStore(defaults: defaults))
        let missingURL = FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString).mkv")
        launcher.beginPlayback(.init(url: missingURL, displayName: "Missing Video"))
        let deadline = ContinuousClock.now + .seconds(5)
        while runtime.userVisibleIssue == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        return (runtime, launcher, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @MainActor
    private func mountEntity(
        in runtime: PlaybackRuntime, presentation: PlaybackPresentation, entityID: String, realityViewID: String,
        claimBeforeAttach: Bool = false, bindRevision: UInt64? = nil
    ) async throws -> (Entity, PlaybackRealityViewTestHost) {
        let entity = Entity()
        PlaybackRealityPresenter.configure(entity, renderer: try XCTUnwrap(runtime.renderer), presentation: presentation, requestsSpatialVideoMode: false)
        let host = try PlaybackRealityViewTestHost(entity: entity)
        try await host.waitUntilReady()
        if claimBeforeAttach {
            try runtime.claimRendererConsumer(presentation: presentation, entityID: entityID)
            try runtime.attach(entityID: entityID, realityViewID: realityViewID, presentation: presentation)
        } else {
            try runtime.attach(entityID: entityID, realityViewID: realityViewID, presentation: presentation)
            try runtime.claimRendererConsumer(presentation: presentation, entityID: entityID)
        }
        if let bindRevision { runtime.videoRendererTargetDidBind(revision: bindRevision, entityID: entityID) }
        return (entity, host)
    }

    @MainActor
    private func openAndStartWindowPlayback(
        fixture: URL, entityPrefix: String, runtime: PlaybackRuntime? = nil
    ) async throws -> (PlaybackRuntime, String, SampleBufferPlaybackSession, Entity, PlaybackRealityViewTestHost) {
        let runtime = runtime ?? PlaybackRuntime()
        addTeardownBlock { @MainActor in await runtime.leavePlaybackAndWait(reason: .backButton) }
        try await runtime.open(PlaybackLaunchRequest(url: fixture, displayName: fixture.lastPathComponent))
        let sessionID = try XCTUnwrap(runtime.activeSessionID)
        let session = try XCTUnwrap(runtime.activeSessionForVerification())
        let (entity, host) = try await mountEntity(
            in: runtime, presentation: .window, entityID: "\(entityPrefix)-video-entity",
            realityViewID: "\(entityPrefix)-reality-view", bindRevision: runtime.videoComponentRevision
        )
        try await runtime.beginPlaybackForPresentationSettlement(mediaSessionID: sessionID)
        _ = try await waitUntilPlaybackAdvances(runtime, session, beyond: .zero)
        return (runtime, sessionID, session, entity, host)
    }

    @MainActor
    func testVideoFormatEditorDefaultsToFlatMonoAndAutomaticDiscardsItsDraft() {
        var state = PlaybackTopActionsState()
        XCTAssertEqual(state.projection, .flat)
        XCTAssertEqual(state.stereoLayout, .mono)
        state.toggleMenu(.videoFormat)
        state.projection = .equirectangular360
        state.stereoLayout = .sideBySide
        XCTAssertTrue(state.restoreAutomaticFormat())
        XCTAssertNil(state.presentedMenu)
        XCTAssertEqual(state.projection, .flat)
        XCTAssertEqual(state.stereoLayout, .mono)
    }

    @MainActor
    func testEachSurfaceTapTogglesControlsExactlyOnce() {
        let appModel = PlaybackSessionModel()
        let firstTap = Date(timeIntervalSinceReferenceDate: 1_000)
        appModel.toggleControlsFromPlaybackSurface(at: firstTap)
        XCTAssertTrue(appModel.showControls)
        appModel.toggleControlsFromPlaybackSurface(at: firstTap.addingTimeInterval(0.01))
        XCTAssertFalse(appModel.showControls)
    }

    @MainActor
    func testTheFirstSurfaceTapAfterASecondaryMenuOnlyClosesTheMenu() {
        let appModel = PlaybackSessionModel()
        let moment = Date(timeIntervalSinceReferenceDate: 3_000)
        appModel.toggleControlsFromPlaybackSurface(at: moment)
        appModel.setWindowSecondaryMenuPresented(true)
        appModel.setControlsFocused(true, at: moment)
        appModel.toggleControlsFromPlaybackSurface(at: moment.addingTimeInterval(1))
        XCTAssertTrue(appModel.showControls)
        XCTAssertFalse(appModel.windowSecondaryMenuIsPresented)
        XCTAssertFalse(appModel.isControlsFocused)
        appModel.toggleControlsFromPlaybackSurface(at: moment.addingTimeInterval(2))
        XCTAssertFalse(appModel.showControls)
    }

    @MainActor
    func testEverySurfaceInputSourceUsesTheSameStableToggleAction() {
        let moment = Date(timeIntervalSinceReferenceDate: 2_000)
        let models = [PlaybackSurfaceInputAction.Source.windowSwiftUI, .spatialTap, .accessibilityActivate].map { source in
            let model = PlaybackSessionModel()
            PlaybackSurfaceInputAction.perform(source, appModel: model, at: moment)
            return model
        }
        XCTAssertEqual(models[0].showControls, models[1].showControls)
        XCTAssertEqual(models[1].showControls, models[2].showControls)
        XCTAssertTrue(models[0].showControls)
        XCTAssertTrue(models[1].showControls)
    }

    @MainActor
    func testAudioSessionLifecycleActivatesMoviePlaybackAndDeactivatesExactlyOnce() async throws {
        let session = TestPlaybackAudioSession()
        let lifecycle = PlaybackAudioSessionLifecycle(session: session)
        try await lifecycle.activateIfNeeded(hasAudio: true)
        try await lifecycle.activateIfNeeded(hasAudio: true)
        await lifecycle.deactivate()
        await lifecycle.deactivate()
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertFalse(lifecycle.isActive)
    }

    @MainActor
    func testAudioSessionLifecycleCanReactivateAfterEndedDeactivation() async throws {
        let session = TestPlaybackAudioSession()
        let lifecycle = PlaybackAudioSessionLifecycle(session: session)
        try await lifecycle.activateIfNeeded(hasAudio: true)
        await lifecycle.deactivate()
        try await lifecycle.activateIfNeeded(hasAudio: true)
        XCTAssertEqual(session.activationCount, 2)
        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertTrue(lifecycle.isActive)
    }

    @MainActor
    func testConcurrentActivationRequestsShareOneSystemActivation() async throws {
        let session = TestPlaybackAudioSession(suspendsActivation: true)
        let lifecycle = PlaybackAudioSessionLifecycle(session: session)
        let first = Task { @MainActor in try await lifecycle.activateIfNeeded(hasAudio: true) }
        while !session.isActivationSuspended { await Task.yield() }
        let second = Task { @MainActor in try await lifecycle.activateIfNeeded(hasAudio: true) }
        await Task.yield()
        session.finishActivation()
        try await first.value
        try await second.value
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertTrue(lifecycle.isActive)
    }

    @MainActor
    func testDeactivationWaitsForPendingActivation() async throws {
        let session = TestPlaybackAudioSession(suspendsActivation: true)
        let lifecycle = PlaybackAudioSessionLifecycle(session: session)
        let activation = Task { @MainActor in try await lifecycle.activateIfNeeded(hasAudio: true) }
        while !session.isActivationSuspended { await Task.yield() }
        let deactivation = Task { @MainActor in await lifecycle.deactivate() }
        await Task.yield()
        XCTAssertEqual(session.deactivationCount, 0)
        session.finishActivation()
        try await activation.value
        await deactivation.value
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertFalse(lifecycle.isActive)
    }

    @MainActor
    func testFileAddedToMediaLibraryResolvesToTheOriginalPlaybackSource() async throws {
        let suiteName = "app.enchron.tests.media-reference.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsMediaLibraryStore(defaults: defaults)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let source = root.appending(path: "original.mp4")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([0x00, 0x01, 0x02]).write(to: source)
        defer { try? FileManager.default.removeItem(at: root) }

        var playbackItem: MediaPlaybackItem?
        let launched = expectation(description: "Media Library emitted a playback request")
        let viewModel = MediaLibraryViewModel(store: store, resolver: MediaReferenceResolver()) { item in
            playbackItem = item
            launched.fulfill()
        }
        viewModel.addFiles([source])
        let reference = try XCTUnwrap(viewModel.references.first)
        viewModel.play(reference)
        await fulfillment(of: [launched], timeout: 2)
        XCTAssertEqual(playbackItem?.url.standardizedFileURL, source.standardizedFileURL)
        XCTAssertEqual(playbackItem?.displayName, source.lastPathComponent)
        XCTAssertNil(viewModel.lastErrorMessage)
        XCTAssertEqual(try store.load().references(in: nil), [reference])
    }

    @MainActor
    func testOpenFailureKeepsPlayerVisibleForRetry() async throws {
        let (runtime, launcher, cleanup) = try await openMissingMediaUntilFailed(suitePrefix: "open-failure")
        defer { cleanup() }
        guard case .failed = runtime.lifecycle else { return XCTFail("Expected PlaybackCore to publish a failed lifecycle, got \(runtime.lifecycle)") }
        XCTAssertEqual(runtime.userVisibleIssue, .mediaOpeningFailed)
        XCTAssertTrue(runtime.hasActivePlaybackRequest)
        XCTAssertEqual(runtime.currentLaunchRequest?.displayName, "Missing Video")
        launcher.stopPlayback(reason: .backButton)
    }

    @MainActor
    func testWaitingForStopAfterOpenFailureClearsThePlaybackProjection() async throws {
        let (runtime, launcher, cleanup) = try await openMissingMediaUntilFailed(suitePrefix: "waiting-stop")
        defer { cleanup() }
        guard case .failed = runtime.lifecycle else { return XCTFail("Expected PlaybackCore to publish a failed lifecycle, got \(runtime.lifecycle)") }
        XCTAssertTrue(runtime.hasActivePlaybackRequest)
        await launcher.stopPlaybackAndWait(reason: .backButton)
        XCTAssertFalse(runtime.hasActivePlaybackRequest)
        XCTAssertNil(runtime.currentLaunchRequest)
        XCTAssertNil(runtime.activeSessionID)
        XCTAssertNil(runtime.renderer)
        XCTAssertNil(runtime.attachedPresentation)
        XCTAssertNil(runtime.rendererConsumerPresentation)
        XCTAssertNil(runtime.rendererConsumerEntityID)
        XCTAssertEqual(runtime.lifecycle, .idle)
    }

    @MainActor
    func testAppleImmersiveVideoOpensWithItsExactSourcePresentationFacts() async throws {
        let fixture = try requireFixture(
            "TestMedia/Samples/Spatial/Apple-Immersive/Apple-Streaming-Examples/Immersive-Video-example.f99766.mp4",
            skipMessage: "Apple Immersive Video fixture is not available in this test process."
        )
        let runtime = PlaybackRuntime()
        defer { runtime.leavePlayback(reason: .backButton) }
        try await runtime.open(PlaybackLaunchRequest(url: fixture, displayName: fixture.lastPathComponent))
        XCTAssertNotNil(runtime.activeSessionID)
        XCTAssertNotNil(runtime.renderer)
        XCTAssertNil(runtime.userVisibleIssue)
        XCTAssertEqual(runtime.activeMediaFormatProvenance, .source)
        XCTAssertEqual(runtime.sourceVideoContentKind, .appleImmersiveVideo)
        XCTAssertEqual(runtime.effectiveProjectionType, .flat)
        XCTAssertEqual(runtime.effectiveStereoLayout, .multiview)
        XCTAssertTrue(runtime.effectiveContentIsPanoramic)
        XCTAssertTrue(runtime.diagnostics.isMVHEVC)
        let snapshot = try XCTUnwrap(runtime.debugSnapshot())
        XCTAssertEqual(snapshot.providerOpen?.formatSignaling.projectionKind.value, "AppleImmersiveVideo")
        XCTAssertEqual(snapshot.providerOpen?.formatSignaling.lhvC.value, true)
        XCTAssertEqual(snapshot.providerOpen?.codecConfigurationSummary.value, "hvcC,lhvC")
        await runtime.leavePlaybackAndWait(reason: .backButton)
        XCTAssertNil(runtime.activeSessionID)
        XCTAssertNil(runtime.renderer)
    }

    @MainActor
    func testPlaybackCoreDimensionSeparatorsProduceTheSameResolution() {
        let ascii = PlaybackRuntime.parseResolution("3840x2160")
        XCTAssertEqual(ascii, .init(width: 3840, height: 2160))
        XCTAssertEqual(PlaybackRuntime.parseResolution("3840×2160"), ascii)
        XCTAssertNil(PlaybackRuntime.parseResolution("unknown"))
    }

    @MainActor
    func testAcceptedCoreFormatRevisionIsObservableSessionIdentityOnly() {
        let controller = PlaybackCoreController()
        let runtime = PlaybackRuntime(controller: controller, audioSessionLifecycle: PlaybackAudioSessionLifecycle())
        let request = PlaybackLaunchRequest(url: URL(fileURLWithPath: "/tmp/format-revision.mp4"), displayName: "format-revision.mp4")
        runtime.prepareForPlayback(request)
        XCTAssertNil(runtime.effectiveVideoFormatRevision)
        controller.onAcceptedVideoFormatRevisionChange?(7)
        XCTAssertEqual(runtime.effectiveVideoFormatRevision, 7)
        controller.onAcceptedVideoFormatRevisionChange?(8)
        XCTAssertEqual(runtime.effectiveVideoFormatRevision, 8)
        controller.onAcceptedVideoFormatRevisionChange?(7)
        XCTAssertEqual(runtime.effectiveVideoFormatRevision, 8, "An out-of-order accepted-input callback must not move a session back to an older format.")
        XCTAssertEqual(runtime.videoComponentRevision, 0)
        runtime.prepareForPlayback(request)
        XCTAssertNil(runtime.effectiveVideoFormatRevision)
    }

    @MainActor
    func testTechnicalSessionReplacementUsesTheFinalCutoverPositionAndPreservesSelections() async throws {
        let fixture = try requireFixture(
            "", absolutePath: "/Volumes/Cortisol/DevSpace/EnchronWorkspace/TestMedia/TestVectors/Enchron/PlaybackBehavior/sdr-bframe-multiaudio-subtitles-30s.mkv",
            skipMessage: "The multi-track playback fixture is not available in this test process."
        )
        let runtime = PlaybackRuntime()
        addTeardownBlock { @MainActor in await runtime.leavePlaybackAndWait(reason: .backButton) }
        try await runtime.open(PlaybackLaunchRequest(url: fixture, displayName: fixture.lastPathComponent))
        let logicalSessionID = try XCTUnwrap(runtime.activeSessionID)
        let sourceTechnicalSessionID = try XCTUnwrap(runtime.activeTechnicalSessionID)
        let selectedAudioTrack = try XCTUnwrap(runtime.availableAudioTracks.first { $0.id != runtime.currentAudioTrackID })
        let selectedSubtitleTrack = try XCTUnwrap(runtime.availableSubtitleTracks.first)
        try await runtime.selectAudioTrack(selectedAudioTrack)
        try await runtime.selectSubtitleTrack(selectedSubtitleTrack)

        let sourceVideoComponentRevision = runtime.videoComponentRevision
        let (sourceEntity, sourceViewHost) = try await mountEntity(
            in: runtime, presentation: .window, entityID: "source-video-entity", realityViewID: "source-reality-view", bindRevision: sourceVideoComponentRevision
        )
        defer { sourceViewHost.close() }
        try await runtime.beginPlaybackForPresentationSettlement(mediaSessionID: logicalSessionID)
        let sourceSession = try XCTUnwrap(runtime.activeSessionForVerification())
        let sourcePositionBeforePreparation = try await waitUntilPlaybackAdvances(runtime, sourceSession, beyond: .zero)
        XCTAssertEqual(runtime.productLifecycle, .playing)

        try await runtime.prepareTechnicalSessionForPresentationConversion()
        XCTAssertGreaterThan(CMTimeCompare(sourceSession.currentTime(), sourcePositionBeforePreparation), 0)
        try await runtime.activatePreparedTechnicalSessionReplacement()

        let firstReplacementSession = try XCTUnwrap(runtime.activeSessionForVerification())
        let firstCutoverPosition = sourceSession.currentTime()
        XCTAssertEqual(runtime.activeSessionID, logicalSessionID)
        XCTAssertNotEqual(runtime.activeTechnicalSessionID, sourceTechnicalSessionID)
        XCTAssertEqual(runtime.currentAudioTrackID, selectedAudioTrack.id)
        XCTAssertEqual(runtime.currentSubtitleTrackID, selectedSubtitleTrack.id)
        XCTAssertNotEqual(runtime.productLifecycle, .playing)
        XCTAssertEqual(runtime.technicalSessionReplacementStage, .installingRenderer)

        let (firstTargetEntity, firstTargetViewHost) = try await mountEntity(
            in: runtime, presentation: .docked, entityID: "first-target-video-entity", realityViewID: "first-target-reality-view", claimBeforeAttach: true
        )
        defer { firstTargetViewHost.close() }
        runtime.videoRendererTargetDidBind(revision: sourceVideoComponentRevision, entityID: "first-target-video-entity")
        XCTAssertNil(runtime.boundVideoComponentRevision)
        runtime.videoRendererTargetDidBind(revision: runtime.videoComponentRevision, entityID: "first-target-video-entity")
        try await runtime.rebaseActivatedTechnicalSessionReplacement(to: .docked)
        try await waitUntilPlaybackLifecycle(runtime, equals: .paused)
        XCTAssertTrue(acceptedVideoSample(in: firstReplacementSession, covers: firstCutoverPosition))
        XCTAssertEqual(runtime.productLifecycle, .paused)
        try await waitUntilDisplayedPixel(in: firstReplacementSession)
        recordSettled(runtime: runtime, session: firstReplacementSession, presentation: .docked, entityID: "first-target-video-entity", realityViewID: "first-target-reality-view")
        let firstSettled = await runtime.waitUntilPresentationSettled(to: .docked)
        XCTAssertTrue(firstSettled)
        XCTAssertEqual(runtime.technicalSessionReplacementStage, .completed)
        try await runtime.beginPlaybackForPresentationSettlement(mediaSessionID: logicalSessionID)
        try await waitUntilPlaybackLifecycle(runtime, equals: .playing)
        XCTAssertEqual(runtime.productLifecycle, .playing)
        sourceViewHost.close()
        await runtime.retireDepartingTechnicalSessionAfterSceneDisappearance()

        try await runtime.performSpatialPlaybackTransport(.pause(mediaSessionID: logicalSessionID))
        try await waitUntilPlaybackLifecycle(runtime, equals: .paused)
        let pausedSourcePosition = firstReplacementSession.currentTime()
        let firstReplacementTechnicalSessionID = try XCTUnwrap(runtime.activeTechnicalSessionID)
        try await runtime.prepareTechnicalSessionForPresentationConversion()
        XCTAssertEqual(CMTimeCompare(firstReplacementSession.currentTime(), pausedSourcePosition), 0)
        try await runtime.activatePreparedTechnicalSessionReplacement()

        let pausedReplacementSession = try XCTUnwrap(runtime.activeSessionForVerification())
        let secondCutoverPosition = firstReplacementSession.currentTime()
        XCTAssertEqual(CMTimeCompare(secondCutoverPosition, pausedSourcePosition), 0)
        XCTAssertEqual(runtime.activeSessionID, logicalSessionID)
        XCTAssertNotEqual(runtime.activeTechnicalSessionID, firstReplacementTechnicalSessionID)
        XCTAssertEqual(runtime.currentAudioTrackID, selectedAudioTrack.id)
        XCTAssertEqual(runtime.currentSubtitleTrackID, selectedSubtitleTrack.id)
        XCTAssertNotEqual(runtime.productLifecycle, .playing)

        let (pausedTargetEntity, pausedTargetViewHost) = try await mountEntity(
            in: runtime, presentation: .window, entityID: "paused-target-video-entity", realityViewID: "paused-target-reality-view",
            claimBeforeAttach: true, bindRevision: runtime.videoComponentRevision
        )
        defer { pausedTargetViewHost.close() }
        try await runtime.rebaseActivatedTechnicalSessionReplacement(to: .window)
        try await waitUntilPlaybackLifecycle(runtime, equals: .paused)
        XCTAssertTrue(acceptedVideoSample(in: pausedReplacementSession, covers: secondCutoverPosition))
        XCTAssertEqual(runtime.productLifecycle, .paused)
        try await waitUntilDisplayedPixel(in: pausedReplacementSession)
        recordSettled(runtime: runtime, session: pausedReplacementSession, presentation: .window, entityID: "paused-target-video-entity", realityViewID: "paused-target-reality-view")
        let pausedSettled = await runtime.waitUntilPresentationSettled(to: .window)
        XCTAssertTrue(pausedSettled)
        XCTAssertNotNil(sourceEntity.components[VideoPlayerComponent.self])
        XCTAssertNotNil(firstTargetEntity.components[VideoPlayerComponent.self])
        XCTAssertNotNil(pausedTargetEntity.components[VideoPlayerComponent.self])
        firstTargetViewHost.close()
        await runtime.retireDepartingTechnicalSessionAfterSceneDisappearance()
    }

    @MainActor
    func testEndedTechnicalSessionReplacementDeliversFinalFrameAndReplayStartsAtZero() async throws {
        let fixture = try requireFixture(
            "", absolutePath: "/Volumes/Cortisol/DevSpace/EnchronWorkspace/TestMedia/TestVectors/Enchron/PlaybackBehavior/sdr-bframe-multiaudio-subtitles-30s.mkv",
            skipMessage: "The multi-track playback fixture is not available in this test process."
        )
        let runtime = PlaybackRuntime()
        var naturalEndCount = 0
        runtime.onPlaybackEnded = { naturalEndCount += 1 }
        let (_, _, sourceSession, _, sourceViewHost) = try await openAndStartWindowPlayback(fixture: fixture, entityPrefix: "ended-source", runtime: runtime)
        defer { sourceViewHost.close() }

        runtime.seek(to: max(0, runtime.playbackPosition.duration - 1))
        try await waitUntilSeekCompletes(runtime)
        try await waitUntilPlaybackLifecycle(runtime, equals: .ended)
        let logicalEndPosition = runtime.playbackPosition.duration
        let finalDisplayTime = try XCTUnwrap(sourceSession.finalDisplayableVideoPresentationTime)
        XCTAssertTrue(runtime.didEndNaturally)
        XCTAssertEqual(naturalEndCount, 1)

        try await runtime.prepareTechnicalSessionForPresentationConversion()
        try await runtime.activatePreparedTechnicalSessionReplacement()
        let replacementSession = try XCTUnwrap(runtime.activeSessionForVerification())
        let (_, targetViewHost) = try await mountEntity(
            in: runtime, presentation: .docked, entityID: "ended-target-video-entity", realityViewID: "ended-target-reality-view",
            claimBeforeAttach: true, bindRevision: runtime.videoComponentRevision
        )
        defer { targetViewHost.close() }
        try await runtime.rebaseActivatedTechnicalSessionReplacement(to: .docked)
        try await waitUntilAcceptedVideoSample(in: replacementSession, covers: finalDisplayTime)
        try await waitUntilDisplayedPixel(in: replacementSession)
        recordSettled(runtime: runtime, session: replacementSession, presentation: .docked, entityID: "ended-target-video-entity", realityViewID: "ended-target-reality-view")
        let endedSettled = await runtime.waitUntilPresentationSettled(to: .docked)
        XCTAssertTrue(endedSettled)
        XCTAssertEqual(runtime.productLifecycle, .ended)
        XCTAssertEqual(runtime.playbackPosition.seconds, logicalEndPosition, accuracy: 0.001)
        XCTAssertTrue(runtime.didEndNaturally)
        XCTAssertEqual(naturalEndCount, 1)

        sourceViewHost.close()
        await runtime.retireDepartingTechnicalSessionAfterSceneDisappearance()
        let endedStreamEpoch = replacementSession.debugSnapshot().streamEpoch
        let replayEvents = replacementSession.debugEvents()
        let replaySeekCompletion = Task {
            for await event in replayEvents {
                if event.kind == "control.seek.completed", let target = event.details["targetSeconds"].flatMap(Double.init) { return target }
            }
            throw PlaybackRealityViewTestHostError.seekDidNotComplete
        }
        defer { replaySeekCompletion.cancel() }
        runtime.replay()
        try await waitUntilPlaybackLifecycle(runtime, equals: .playing)
        _ = try await waitUntilVideoStreamEpochAdvances(in: replacementSession, beyond: endedStreamEpoch)
        let replayTarget = try await replaySeekCompletion.value
        XCTAssertEqual(replayTarget, 0, accuracy: 0.001)
    }

    @MainActor
    func testSeekingToTheEndEndsPlaybackWhilePlayingAndWhilePaused() async throws {
        let fixture = try requireFixture(
            "TestMedia/TestVectors/Enchron/PlaybackBehavior/sdr-bframe-multiaudio-subtitles-30s.mkv",
            skipMessage: "The multi-audio playback fixture is not available in this test process."
        )
        let (runtime, _, sourceSession, _, sourceViewHost) = try await openAndStartWindowPlayback(fixture: fixture, entityPrefix: "seek-to-end")
        defer { sourceViewHost.close() }
        let duration = runtime.playbackPosition.duration
        XCTAssertGreaterThan(duration, 29)
        func describe(_ step: String) -> String {
            "\(step): lifecycle=\(runtime.productLifecycle) session=\(sourceSession.debugSnapshot().lifecycle) "
                + "position=\(runtime.playbackPosition.seconds) issue=\(String(describing: runtime.userVisibleIssue)) "
                + "lastError=\(String(describing: sourceSession.debugSnapshot().lastError))"
        }

        runtime.seek(to: duration, event: .progressBar)
        do { try await waitUntilPlaybackLifecycle(runtime, equals: .ended) } catch { XCTFail(describe("playing seek to the duration did not end")); throw error }
        XCTAssertNil(runtime.userVisibleIssue)
        XCTAssertEqual(runtime.playbackPosition.seconds, duration, accuracy: 0.002)

        runtime.seek(to: 5, event: .progressBar)
        do { try await waitUntilPlaybackLifecycle(runtime, equals: .paused); try await waitUntilSeekCompletes(runtime) } catch { XCTFail(describe("seek back from ended did not pause")); throw error }
        XCTAssertNil(runtime.userVisibleIssue)

        runtime.seek(to: duration, event: .precisionTimeline)
        do { try await waitUntilPlaybackLifecycle(runtime, equals: .ended) } catch { XCTFail(describe("paused seek to the duration did not end")); throw error }
        XCTAssertNil(runtime.userVisibleIssue)

        runtime.seek(to: 5, event: .progressBar)
        try await waitUntilPlaybackLifecycle(runtime, equals: .paused)
        try await waitUntilSeekCompletes(runtime)
        runtime.seek(to: duration - 0.0005, event: .progressBar)
        try await waitUntilSeekCompletes(runtime)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(runtime.productLifecycle, .paused, describe("paused seek inside the last frame"))
        XCTAssertGreaterThan(runtime.playbackPosition.seconds, duration - 0.1, describe("landing"))
        XCTAssertNil(runtime.userVisibleIssue)
        XCTAssertNil(sourceSession.debugSnapshot().lastError)
    }

    @MainActor
    func testWindowSeekPreservesSteadyVideoDelivery() async throws {
        let fixture = URL.documentsDirectory.appending(path: "seek-probe.mp4")
        guard FileManager.default.fileExists(atPath: fixture.path) else {
            throw XCTSkip("Copy the source-preserving seek probe into app Documents first.")
        }
        addTeardownBlock { try FileManager.default.removeItem(at: fixture) }
        let (runtime, _, _, _, host) = try await openAndStartWindowPlayback(fixture: fixture, entityPrefix: "drop-probe")
        defer { host.close() }
        for phase in ["initial", "seek"] {
            if phase == "seek" {
                runtime.seek(to: 17.6135, event: .progressBar)
                try await waitUntilSeekCompletes(runtime)
            }
            var settledDropCount: Int?
            for tick in 0..<20 {
                try await Task.sleep(for: .seconds(1))
                let d = runtime.diagnostics
                if tick == 3 { settledDropCount = try XCTUnwrap(d.rendererDroppedFrameCount) }
                if tick == 19 {
                    let increase = try XCTUnwrap(d.rendererDroppedFrameCount) - (try XCTUnwrap(settledDropCount))
                    XCTAssertLessThanOrEqual(increase, 2, "Sustained frame loss in \(phase)")
                }
                print(
                    "DROP_PROBE phase=\(phase) tick=\(tick) position=\(d.currentSeconds) dropped=\(d.rendererDroppedFrameCount ?? -1) "
                        + "total=\(d.rendererTotalFrameCount ?? -1) lead=\(d.videoEnqueueLeadMinSeconds ?? -999) late=\(d.lateVideoEnqueueCount) gap=\(d.videoEnqueueGapMaxSeconds ?? -999)"
                )
            }
        }
        XCTAssertGreaterThan(runtime.playbackPosition.seconds, 15)
        XCTAssertNil(runtime.userVisibleIssue)
    }

    @MainActor
    func testSeekAndFrameStepPublishTheRequestedPositionUntilTheyLand() async throws {
        let fixture = try requireFixture(
            "TestMedia/TestVectors/Enchron/PlaybackBehavior/sdr-bframe-video-only-15s.mp4",
            skipMessage: "The video-only playback fixture is not available in this test process."
        )
        let (runtime, _, sourceSession, _, sourceViewHost) = try await openAndStartWindowPlayback(fixture: fixture, entityPrefix: "position-hold")
        defer { sourceViewHost.close() }
        runtime.pause()
        try await waitUntilPlaybackLifecycle(runtime, equals: .paused)

        let frameSeconds = runtime.diagnostics.nominalFrameRate > 0 ? 1 / runtime.diagnostics.nominalFrameRate : 1.0 / 30
        var published: [Double] = []
        runtime.onPlaybackObservation = { if case .diagnostics(let pos, _) = $0.event { published.append(pos.seconds) } }
        defer { runtime.onPlaybackObservation = nil }

        let target = 8.4
        runtime.seek(to: target, event: .precisionTimeline)
        XCTAssertEqual(runtime.playbackPosition.seconds, target, accuracy: 0.0005)
        try await waitUntilSeekCompletes(runtime)
        try await waitUntilPausedSession(sourceSession, settlesNear: target, within: frameSeconds + 0.002)
        try await Task.sleep(for: .milliseconds(100))
        let seekLanding = sourceSession.currentTime().seconds
        XCTAssertEqual(runtime.playbackPosition.seconds, seekLanding, accuracy: 0.002)
        XCTAssertFalse(published.isEmpty)
        XCTAssertTrue(published.allSatisfy { $0 >= seekLanding - 0.002 }, "a position below the seek landing was published: \(published)")
        published.removeAll()

        runtime.frameStepBackward()
        XCTAssertEqual(runtime.playbackPosition.seconds, seekLanding - frameSeconds, accuracy: 0.0005)
        try await waitUntilPausedSession(sourceSession, settlesNear: seekLanding - frameSeconds, within: 0.002)
        try await Task.sleep(for: .milliseconds(100))
        let stepLanding = sourceSession.currentTime().seconds
        XCTAssertEqual(runtime.playbackPosition.seconds, stepLanding, accuracy: 0.002)
        XCTAssertTrue(published.allSatisfy { $0 >= stepLanding - 0.002 && $0 <= seekLanding + 0.002 }, "a position outside the step was published: \(published)")
        XCTAssertNil(runtime.userVisibleIssue)
    }

    @MainActor
    func testRapidFrameStepBurstCoalescesIntoOneFurtherStepAndNeverAlerts() async throws {
        let fixture = try requireFixture(
            "TestMedia/TestVectors/Enchron/PlaybackBehavior/sdr-bframe-video-only-15s.mp4",
            skipMessage: "The video-only playback fixture is not available in this test process."
        )
        let (runtime, _, sourceSession, _, sourceViewHost) = try await openAndStartWindowPlayback(fixture: fixture, entityPrefix: "frame-step-burst")
        defer { sourceViewHost.close() }
        runtime.pause()
        try await waitUntilPlaybackLifecycle(runtime, equals: .paused)

        let basePositionSeconds = sourceSession.currentTime().seconds
        let frameSeconds = runtime.diagnostics.nominalFrameRate > 0 ? 1 / runtime.diagnostics.nominalFrameRate : 1.0 / 30
        var completedPositions: [Double] = []
        runtime.onPlaybackObservation = { if case .seekCompleted(let pos) = $0.event { completedPositions.append(pos) } }
        defer { runtime.onPlaybackObservation = nil }

        runtime.frameStepForward()
        await Task.yield()
        for _ in 0..<4 { runtime.frameStepForward() }

        let expectedFinalPosition = (floor(basePositionSeconds / frameSeconds + 0.001) + 5) * frameSeconds
        try await waitUntil(error: .seekDidNotComplete) { completedPositions.last.map { abs($0 - expectedFinalPosition) <= 0.002 } ?? false }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(completedPositions.count, 2)
        XCTAssertEqual(sourceSession.currentTime().seconds, expectedFinalPosition, accuracy: 0.002)
        XCTAssertNil(runtime.userVisibleIssue)
        XCTAssertEqual(sourceSession.debugSnapshot().lastError, nil)
    }

    @MainActor
    func testTheSameFileReachesThePlaybackCoreIdenticallyThroughEveryRoute() async throws {
        let vectors = Self.workspaceRoot.appendingPathComponent("TestMedia/TestVectors/Enchron/PlaybackBehavior")
        let fixtures = ["sdr-bframe-multiaudio-subtitles-30s.mkv", "sdr-bframe-video-only-15s.mp4"].map { vectors.appendingPathComponent($0) }
        guard fixtures.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("The playback behavior fixtures are not available in this test process.")
        }
        for fixture in fixtures {
            let name = fixture.lastPathComponent
            let size = Int64(try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: fixture.path)[.size] as? NSNumber).int64Value)
            let local = try await observePlaybackRoute(PlaybackLaunchRequest(url: fixture, displayName: name))
            XCTAssertNotEqual(local.dimensions, "—", name)
            XCTAssertTrue(local.seekLandedWithinOneSecond, name)
            if fixture.pathExtension == "mkv" {
                XCTAssertGreaterThan(local.audioTracks.count, 1, name)
                XCTAssertFalse(local.subtitleTracks.isEmpty, name)
            }
            let shareHandle = try await MediaByteStreamServer().register(
                source: ParityFileByteRangeSource(fileURL: fixture, length: size), filename: name, preferredBufferDepth: .automatic
            )
            defer { shareHandle.release() }
            let share = try await observePlaybackRoute(PlaybackLaunchRequest(source: PlaybackAddress(byteStreamHandle: shareHandle), displayName: name))
            XCTAssertEqual(share, local, "the SMB/WebDAV shape diverged for \(name)")

            ParityEmbyURLProtocol.serve(fixture, token: "parity-token")
            defer { ParityEmbyURLProtocol.serve(nil, token: "") }
            let embyHandle = try await MediaByteStreamServer().register(
                source: MediaServerByteSource(
                    streamURL: try XCTUnwrap(URL(string: "https://emby.parity.test/emby/Videos/1/stream?Static=true&MediaSourceId=source")),
                    accessToken: "parity-token", contentLength: size, session: ParityEmbyURLProtocol.makeSession()
                ),
                filename: fixture.deletingPathExtension().lastPathComponent, preferredBufferDepth: .automatic
            )
            defer { embyHandle.release() }
            let emby = try await observePlaybackRoute(PlaybackLaunchRequest(
                source: PlaybackAddress(byteStreamHandle: embyHandle), displayName: fixture.deletingPathExtension().lastPathComponent,
                initialMetadata: PlaybackMediaMetadata(fileSizeInBytes: size, overview: nil), viewingStateAuthority: .mediaServer
            ))
            XCTAssertEqual(emby, local, "the Emby shape diverged for \(name)")
        }
    }

    @MainActor
    func testTheSameFileReachesThePlaybackCoreIdenticallyThroughTheLiveShares() async throws {
        let services = Self.workspaceRoot.appendingPathComponent("test-services")
        guard let webDAV = try LiveShareIdentity.load(from: services, subpath: "webdav/runtime.json"),
              let smb = try LiveShareIdentity.load(from: services, subpath: "smb/runtime.json") else {
            throw XCTSkip("Run Scripts/verification/ensure_test_services.py so test-services/{webdav,smb}/runtime.json exist.")
        }
        let name = "sdr-bframe-aggregate-30s.mkv"
        let fixture = try requireFixture(
            "TestMedia/TestVectors/Enchron/PlaybackBehavior/\(name)",
            skipMessage: "The aggregate playback fixture is not available in this test process."
        )
        ServerTrustPolicy.shared.approvalHandler = { _ in true }
        CleartextExposurePolicy.shared.approvalHandler = { _ in true }
        defer { ServerTrustPolicy.shared.approvalHandler = nil; CleartextExposurePolicy.shared.approvalHandler = nil }

        let local = try await observePlaybackRoute(PlaybackLaunchRequest(url: fixture, displayName: name))
        XCTAssertGreaterThan(local.audioTracks.count, 1)
        XCTAssertFalse(local.subtitleTracks.isEmpty)
        XCTAssertNotEqual(local.dimensions, "—")

        let credentials = ParityCredentialStore()
        let webDAVInfo = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .webDAV, address: webDAV.address, username: webDAV.user)
        try credentials.saveCredential(for: webDAVInfo.credentialSourceID, credential: StorageCredential(username: webDAV.user, password: webDAV.password))
        let webDAVAdapter = WebDAVDataSourceAdapter(credentialStore: credentials)
        try await webDAVAdapter.connect(with: webDAVInfo)
        defer { webDAVAdapter.disconnect() }
        let webDAVContents = try await webDAVAdapter.listContents(at: webDAVInfo.rootPath)
        let webDAVFile = try XCTUnwrap(webDAVContents.first { $0.name == name }, "the WebDAV regression collection does not serve \(name)")
        let webDAVSource = try await webDAVAdapter.resolvePlayableSource(for: webDAVFile)
        defer { webDAVSource.byteStreamHandle?.release(); webDAVSource.accessLease?.release() }
        let overWebDAV = try await observePlaybackRoute(PlaybackLaunchRequest(source: PlaybackAddress(byteStreamHandle: try XCTUnwrap(webDAVSource.byteStreamHandle)), displayName: webDAVFile.name))
        XCTAssertEqual(overWebDAV, local, "the live WebDAV route diverged for \(name)")

        let smbInfo = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: smb.address, username: smb.user)
        try credentials.saveCredential(for: smbInfo.credentialSourceID, credential: StorageCredential(username: smb.user, password: smb.password))
        let smbAdapter = SMBDataSourceAdapter(credentialStore: credentials)
        try await smbAdapter.connect(with: smbInfo)
        defer { smbAdapter.disconnect() }
        let smbFolder = "/\(try XCTUnwrap(smb.shareName))/TestVectors/Enchron/PlaybackBehavior"
        let smbContents = try await smbAdapter.listContents(at: smbFolder)
        let smbFile = try XCTUnwrap(smbContents.first { $0.name == name }, "the SMB share does not list \(name) under \(smbFolder)")
        let smbSource = try await smbAdapter.resolvePlayableSource(for: smbFile)
        defer { smbSource.byteStreamHandle?.release(); smbSource.accessLease?.release() }
        let overSMB = try await observePlaybackRoute(PlaybackLaunchRequest(source: PlaybackAddress(byteStreamHandle: try XCTUnwrap(smbSource.byteStreamHandle)), displayName: smbFile.name))
        XCTAssertEqual(overSMB, local, "the live SMB route diverged for \(name)")
    }

    @MainActor
    private func observePlaybackRoute(_ request: PlaybackLaunchRequest) async throws -> PlaybackRouteObservation {
        let runtime = PlaybackRuntime()
        defer { Task { @MainActor in await runtime.leavePlaybackAndWait(reason: .backButton) } }
        try await runtime.open(request)
        let session = try XCTUnwrap(runtime.activeSessionForVerification())
        let (_, host) = try await mountEntity(
            in: runtime, presentation: .window, entityID: "route-video-entity", realityViewID: "route-reality-view", bindRevision: runtime.videoComponentRevision
        )
        defer { host.close() }
        try await runtime.beginPlaybackForPresentationSettlement(mediaSessionID: try XCTUnwrap(runtime.activeSessionID))
        _ = try await waitUntilPlaybackAdvances(runtime, session, beyond: .zero)
        try await waitUntil(error: .playbackDidNotAdvance) { runtime.diagnostics.dimensions != "—" }
        let d = runtime.diagnostics
        let seekTarget = min(8, max(1, d.durationSeconds - 3))
        runtime.seek(to: seekTarget, event: .progressBar)
        try await waitUntilSeekCompletes(runtime)
        let landed = try await waitUntilPlaybackAdvances(runtime, session, beyond: CMTime(seconds: seekTarget - 0.5, preferredTimescale: 600))
        let observation = PlaybackRouteObservation(
            codecName: d.codecName, dimensions: d.dimensions,
            durationTenths: Int((d.durationSeconds * 10).rounded()),
            nominalFrameRateHundredths: Int((d.nominalFrameRate * 100).rounded()),
            audioTracks: runtime.availableAudioTracks.map { "\($0.id)|\($0.languageCode ?? "-")|\($0.displayName)" },
            subtitleTracks: runtime.availableSubtitleTracks.map { "\($0.id)|\($0.languageCode ?? "-")|\($0.displayName)" },
            seekLandedWithinOneSecond: abs(landed.seconds - seekTarget) < 1,
            userVisibleIssue: runtime.userVisibleIssue.map { String(describing: $0) }
        )
        await runtime.leavePlaybackAndWait(reason: .backButton)
        return observation
    }

    @MainActor
    func testTechnicalSessionEndingAfterCutoverRebasesAtTheFinalFrame() async throws {
        let fixture = try requireFixture(
            "", absolutePath: "/Volumes/Cortisol/DevSpace/EnchronWorkspace/TestMedia/TestVectors/Enchron/PlaybackBehavior/sdr-bframe-multiaudio-subtitles-30s.mkv",
            skipMessage: "The multi-track playback fixture is not available in this test process."
        )
        let sourceController = PlaybackCoreController()
        let runtime = PlaybackRuntime(controller: sourceController, audioSessionLifecycle: PlaybackAudioSessionLifecycle())
        var naturalEndCount = 0
        runtime.onPlaybackEnded = { naturalEndCount += 1 }
        let (_, _, sourceSession, _, sourceViewHost) = try await openAndStartWindowPlayback(fixture: fixture, entityPrefix: "late-end-source", runtime: runtime)
        defer { sourceViewHost.close() }

        runtime.seek(to: max(0, runtime.playbackPosition.duration - 8))
        try await waitUntilSeekCompletes(runtime)
        try await runtime.prepareTechnicalSessionForPresentationConversion()
        try await runtime.activatePreparedTechnicalSessionReplacement()
        let replacementSession = try XCTUnwrap(runtime.activeSessionForVerification())
        let (_, targetViewHost) = try await mountEntity(
            in: runtime, presentation: .portal, entityID: "late-end-target-video-entity", realityViewID: "late-end-target-reality-view",
            claimBeforeAttach: true, bindRevision: runtime.videoComponentRevision
        )
        defer { targetViewHost.close() }
        try await runtime.rebaseActivatedTechnicalSessionReplacement(to: .portal)
        try sourceController.play()
        try await waitUntil(error: .playbackLifecycleDidNotSettle) { if case .ended = sourceController.status { return true }; return false }
        let finalDisplayTime = try XCTUnwrap(sourceSession.finalDisplayableVideoPresentationTime)
        let settlement = Task { @MainActor in await runtime.waitUntilPresentationSettled(to: .portal) }
        try await waitUntilAcceptedVideoSample(in: replacementSession, covers: finalDisplayTime)
        try await waitUntilDisplayedPixel(in: replacementSession)
        recordSettled(runtime: runtime, session: replacementSession, presentation: .portal, entityID: "late-end-target-video-entity", realityViewID: "late-end-target-reality-view")
        let lateEndSettled = await settlement.value
        XCTAssertTrue(lateEndSettled)
        XCTAssertEqual(runtime.productLifecycle, .ended)
        XCTAssertEqual(runtime.playbackPosition.seconds, runtime.playbackPosition.duration, accuracy: 0.001)
        XCTAssertTrue(runtime.didEndNaturally)
        XCTAssertEqual(naturalEndCount, 1)
        sourceViewHost.close()
        await runtime.retireDepartingTechnicalSessionAfterSceneDisappearance()
    }

    @MainActor
    func testCrossRealityViewTransferAcceptsANewEntityAfterSourceRelease() throws {
        let runtime = PlaybackRuntime()
        try runtime.claimRendererConsumer(presentation: .window, entityID: "window-source")
        runtime.releaseRendererConsumer(presentation: .window, entityID: "window-source", preservingVideoComponent: true)
        try runtime.claimRendererConsumer(presentation: .docked, entityID: "immersive-target")
        XCTAssertEqual(runtime.videoComponentRevision, 0)
        XCTAssertEqual(runtime.rendererConsumerPresentation, .docked)
        XCTAssertEqual(runtime.rendererConsumerEntityID, "immersive-target")
    }

    @MainActor
    func testOnlyPortalToPanoramaRetiresTheSourceSessionBeforeDelivery() {
        XCTAssertTrue(PlaybackRuntime.shouldRetireDepartingTechnicalSessionBeforeDelivery(from: .portal, to: .panorama))
        XCTAssertFalse(PlaybackRuntime.shouldRetireDepartingTechnicalSessionBeforeDelivery(from: .window, to: .docked))
        XCTAssertFalse(PlaybackRuntime.shouldRetireDepartingTechnicalSessionBeforeDelivery(from: .panorama, to: .portal))
    }

    @MainActor
    func testSecondRequestTakesTheRendererWhenTheSurfaceNeverReleasedIt() throws {
        let runtime = PlaybackRuntime()
        try runtime.claimRendererConsumer(presentation: .window, entityID: "window-entity-first-request")
        runtime.leavePlayback(reason: .backButton)
        runtime.prepareForPlayback(PlaybackLaunchRequest(url: URL(fileURLWithPath: "/dev/null"), displayName: "second.mp4"))
        try runtime.claimRendererConsumer(presentation: .window, entityID: "window-entity-second-request")
        XCTAssertEqual(runtime.rendererConsumerPresentation, .window)
        XCTAssertEqual(runtime.rendererConsumerEntityID, "window-entity-second-request")
    }

    @MainActor
    func testTransferWithinOneRealityViewOwnershipRejectsANewEntity() throws {
        let runtime = PlaybackRuntime()
        try runtime.claimRendererConsumer(presentation: .window, entityID: "window-source")
        runtime.releaseRendererConsumer(presentation: .window, entityID: "window-source", preservingVideoComponent: true)
        XCTAssertThrowsError(try runtime.claimRendererConsumer(presentation: .portal, entityID: "portal-target")) { error in
            guard case .rendererTransferPending = error as? PlaybackRuntime.RuntimeError else {
                return XCTFail("Expected a pending renderer transfer, got \(error)")
            }
        }
    }

    @MainActor
    func testControlsAutoHideCountdownRestartsAfterHoverEnds() {
        let appModel = PlaybackSessionModel()
        appModel.setControlsFocused(true, at: Date(timeIntervalSince1970: 100))
        let exited = Date(timeIntervalSince1970: 105)
        appModel.setControlsFocused(false, at: exited)
        XCTAssertFalse(appModel.isControlsFocused)
        XCTAssertEqual(appModel.lastControlsInteractionAt, exited)
    }

    @MainActor
    private func recordSettled(
        runtime: PlaybackRuntime, session: SampleBufferPlaybackSession, presentation: PlaybackPresentation, entityID: String, realityViewID: String
    ) {
        runtime.recordPresentationState(
            presentation: presentation, phase: .settled, entityID: entityID, technicalSessionID: runtime.activeTechnicalSessionID,
            videoComponentRevision: runtime.videoComponentRevision, streamEpoch: session.debugSnapshot().streamEpoch,
            realityViewID: realityViewID, displayedPixelBuffer: true
        )
    }
}

@MainActor
private final class PlaybackRealityViewTestHost {
    private var isReady = false
    private let controller: UIHostingController<PlaybackRealityViewTestSurface>
    private let window: UIWindow
    private var isClosed = false

    init(entity: Entity) throws {
        var markReady: (@MainActor () -> Void)?
        controller = UIHostingController(rootView: PlaybackRealityViewTestSurface(entity: entity) { markReady?() })
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw PlaybackRealityViewTestHostError.missingWindow
        }
        window = UIWindow(windowScene: windowScene)
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        window.backgroundColor = .clear
        window.isUserInteractionEnabled = false
        window.rootViewController = controller
        window.isHidden = false
        markReady = { [weak self] in self?.isReady = true }
    }

    func waitUntilReady() async throws { try await waitUntil(error: .realityViewDidNotBecomeReady) { self.isReady } }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        window.isHidden = true
        window.rootViewController = nil
    }
}

@MainActor
private func waitUntil(
    error: PlaybackRealityViewTestHostError,
    interval: Duration = .milliseconds(25),
    condition: () -> Bool
) async throws {
    let clock = ContinuousClock(), startedAt = clock.now
    while !condition() {
        guard clock.now - startedAt < PlaybackRuntime.presentationSettlementDeadline else { throw error }
        try await Task.sleep(for: interval)
    }
}

@MainActor
private func waitUntilPlaybackAdvances(_ runtime: PlaybackRuntime, _ session: SampleBufferPlaybackSession, beyond time: CMTime) async throws -> CMTime {
    var result = CMTime.zero
    try await waitUntil(error: .playbackDidNotAdvance) {
        let current = session.currentTime()
        if runtime.productLifecycle == .playing, CMTimeCompare(current, time) > 0 { result = current; return true }
        return false
    }
    return result
}

@MainActor
private func waitUntilPlaybackLifecycle(_ runtime: PlaybackRuntime, equals lifecycle: ProductPlaybackLifecycle) async throws {
    try await waitUntil(error: .playbackLifecycleDidNotSettle) { runtime.productLifecycle == lifecycle }
}

@MainActor
private func waitUntilPausedSession(_ session: SampleBufferPlaybackSession, settlesNear seconds: Double, within tolerance: Double) async throws {
    try await waitUntil(error: .seekDidNotComplete, interval: .milliseconds(10)) { abs(session.currentTime().seconds - seconds) <= tolerance }
}

@MainActor
private func waitUntilSeekCompletes(_ runtime: PlaybackRuntime) async throws {
    try await waitUntil(error: .seekDidNotComplete) { !runtime.seekIsInProgress }
}

@MainActor
private func waitUntilAcceptedVideoSample(in session: SampleBufferPlaybackSession, covers time: CMTime) async throws {
    try await waitUntil(error: .videoSampleWasNotAccepted) {
        session.debugSnapshot().lifecycle == .ended
            && session.finalDisplayableVideoPresentationTime.map { CMTimeCompare($0, time) >= 0 } == true
    }
}

@MainActor
private func waitUntilDisplayedPixel(in session: SampleBufferPlaybackSession) async throws {
    try await waitUntil(error: .displayedPixelDidNotAppear) { session.renderer.displayedPixelBuffer() != nil }
}

@MainActor
private func waitUntilVideoStreamEpochAdvances(in session: SampleBufferPlaybackSession, beyond streamEpoch: UInt64) async throws -> VideoSampleRecord {
    var result: VideoSampleRecord?
    try await waitUntil(error: .videoSampleWasNotAccepted) {
        if let sample = session.debugSnapshot().lastVideoSample, sample.streamEpoch > streamEpoch { result = sample; return true }
        return false
    }
    return try XCTUnwrap(result)
}

private func acceptedVideoSample(in session: SampleBufferPlaybackSession, covers time: CMTime) -> Bool {
    guard let sample = session.debugSnapshot().lastVideoSample, sample.presentationTimeSeconds.isFinite, time.seconds.isFinite else { return false }
    if sample.presentationTimeSeconds >= time.seconds { return true }
    return sample.durationSeconds.isFinite && sample.durationSeconds > 0 && sample.presentationTimeSeconds + sample.durationSeconds >= time.seconds
}

private struct PlaybackRealityViewTestSurface: View {
    let entity: Entity
    let onReady: @MainActor () -> Void
    var body: some View { RealityView { content in content.add(entity); onReady() } }
}

private enum PlaybackRealityViewTestHostError: Error {
    case missingWindow, realityViewDidNotBecomeReady, playbackDidNotAdvance, playbackLifecycleDidNotSettle
    case seekDidNotComplete, videoSampleWasNotAccepted, displayedPixelDidNotAppear
}

@MainActor
private final class TestPlaybackAudioSession: PlaybackAudioSessionManaging {
    private let suspendsActivation: Bool
    private(set) var activationCount = 0
    private(set) var deactivationCount = 0
    private(set) var isActivationSuspended = false
    private var activationContinuation: CheckedContinuation<Void, any Error>?

    init(suspendsActivation: Bool = false) { self.suspendsActivation = suspendsActivation }

    func activateForMoviePlayback() async throws {
        activationCount += 1
        guard suspendsActivation else { return }
        try await withCheckedThrowingContinuation { continuation in
            activationContinuation = continuation
            isActivationSuspended = true
        }
    }

    func deactivate() async throws { deactivationCount += 1 }

    func finishActivation() {
        activationContinuation?.resume()
        activationContinuation = nil
        isActivationSuspended = false
    }
}

private struct PlaybackRouteObservation: Equatable {
    let codecName, dimensions: String
    let durationTenths, nominalFrameRateHundredths: Int
    let audioTracks, subtitleTracks: [String]
    let seekLandedWithinOneSecond: Bool
    let userVisibleIssue: String?
}

nonisolated private final class ParityFileByteRangeSource: MediaByteRangeSource, @unchecked Sendable {
    let byteStreamAttributes: MediaByteStreamAttributes
    private let fileURL: URL
    private let length: Int64

    init(fileURL: URL, length: Int64) {
        self.fileURL = fileURL
        self.length = length
        byteStreamAttributes = MediaByteStreamAttributes(contentLength: length, supportsSeeking: true, isLive: false)
    }

    func read(in range: Range<Int64>) async throws -> MediaByteRangeRead {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let start = min(range.lowerBound, length), end = min(range.upperBound, length)
        try handle.seek(toOffset: UInt64(start))
        let data = end > start ? try handle.read(upToCount: Int(end - start)) ?? Data() : Data()
        return MediaByteRangeRead(data: data, contentLength: length, supportsSeeking: true)
    }
}

nonisolated private final class ParityEmbyURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servedData: Data?
    nonisolated(unsafe) private static var servedToken = ""

    static func serve(_ url: URL?, token: String) {
        let data = url.flatMap { try? Data(contentsOf: $0) }
        lock.withLock { servedData = data; servedToken = token }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ParityEmbyURLProtocol.self]
        return URLSession(configuration: config)
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock { Self.servedData.map { ($0, Self.servedToken) } }
        guard let url = request.url, let (bytes, token) = current,
              request.value(forHTTPHeaderField: "X-Emby-Token") == token,
              let rangeHeader = request.value(forHTTPHeaderField: "Range"), rangeHeader.hasPrefix("bytes="),
              let response = Self.response(url: url, rangeHeader: rangeHeader, bytes: bytes) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response.0, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.1)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func response(url: URL, rangeHeader: String, bytes: Data) -> (HTTPURLResponse, Data)? {
        let bounds = rangeHeader.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]) else { return nil }
        let total = Int64(bytes.count)
        guard start < total else {
            return HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: ["Content-Range": "bytes */\(total)"]).map { ($0, Data()) }
        }
        let end = min(Int64(bounds[1]) ?? total - 1, total - 1)
        let body = bytes[Int(start)...Int(end)]
        return HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes \(start)-\(end)/\(total)", "Content-Length": "\(body.count)", "Content-Type": "application/octet-stream"]
        ).map { ($0, Data(body)) }
    }
}

private struct LiveShareIdentity: Decodable {
    let address, user, password: String
    let shareName: String?

    static func load(from services: URL, subpath: String) throws -> LiveShareIdentity? {
        let file = services.appendingPathComponent(subpath)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(LiveShareIdentity.self, from: Data(contentsOf: file))
    }
}

nonisolated private final class ParityCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: [String: StorageCredential] = [:]
    func saveCredential(for sourceID: String, credential: StorageCredential) throws { lock.withLock { credentials[sourceID] = credential } }
    func loadCredential(for sourceID: String) throws -> StorageCredential? { lock.withLock { credentials[sourceID] } }
    func deleteCredential(for sourceID: String) throws { lock.withLock { credentials[sourceID] = nil } }
}
