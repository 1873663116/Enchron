import Foundation
import MediaSource
@testable @_spi(Testing) import Playback
import PlaybackCore
import Synchronization
import Testing

@MainActor
struct TrackSelectionPreferenceTests {
    @Test("media server launches restore track choices before reporting playback or background pause", arguments: [false, true], [false, true])
    func serverSelectionsRestoreBeforeStarted(subtitlesOff: Bool, pausesWhileConfiguring: Bool) async throws {
        let suite = makeSuite("server-restore")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let reporter = RecordingPlaybackSessionReporter()
        let runtime = StubPlaybackRuntime(audioTracks: Self.audioTracks, subtitleTracks: Self.subtitleTracks)
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite)
        runtime.suspendNextFormatApplication()
        coordinator.beginPlayback(Self.request(
            revision: "server-restore", authority: .mediaServer,
            initialTrackSelection: TrackSelectionPreference(
                audioTrackID: Self.audioTracks[1].id,
                subtitleTrack: subtitlesOff ? .off : .track(id: Self.subtitleTracks[1].id)
            ), reporter: reporter
        ))
        try await runtime.waitUntilFormatApplicationIsSuspended()
        runtime.emitLifecycle(.playing)
        if pausesWhileConfiguring {
            runtime.emitLifecycle(.paused, positionSeconds: 12)
            coordinator.flushViewingProgress()
        }
        #expect(reporter.calls.isEmpty)
        runtime.resumeSuspendedFormatApplication()
        _ = await waitUntil { !reporter.calls.isEmpty }
        let expectedSub = subtitlesOff ? nil : Self.subtitleTracks[1].id
        #expect(runtime.currentAudioTrackID == Self.audioTracks[1].id)
        #expect(runtime.currentSubtitleTrackID == expectedSub)
        #expect(reporter.calls.first == .started(PlaybackSessionReport(
            positionSeconds: pausesWhileConfiguring ? 12 : 0, isPaused: pausesWhileConfiguring,
            selectedAudioTrackID: Self.audioTracks[1].id, selectedSubtitleTrackID: expectedSub
        )))
        coordinator.stopPlayback(reason: .backButton)
    }

    @Test("media server external subtitles restore by source identity")
    func serverExternalSubtitleRestoresBySourceIdentity() async throws {
        let suite = makeSuite("server-external-restore")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let subtitle = PlaybackModel.SubtitleTrack(id: "external.subtitle.emby.subtitle.7.2", languageCode: "zh", displayName: "Chinese")
        let runtime = StubPlaybackRuntime(subtitleTracks: [subtitle])
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite)
        coordinator.beginPlayback(Self.request(
            revision: "external", authority: .mediaServer,
            initialTrackSelection: TrackSelectionPreference(subtitleTrack: .externalSource(id: "emby.subtitle.7"))
        ))
        try await runtime.waitUntilConfigured()
        #expect(runtime.currentSubtitleTrackID == subtitle.id)
        coordinator.stopPlayback(reason: .backButton)
    }

    @Test("format decoding, retry generation, and format interpretation contracts")
    func formatDecodingRetryAndResolverContracts() throws {
        let format = try JSONDecoder().decode(MediaFormat.self, from: Data(#"{"projection":"flat","stereoLayout":"mono"}"#.utf8))
        #expect(format == .standard && format.usesDolbyVisionFallback == false)

        #expect(PlaybackLaunchCoordinator.retryAttemptIsCurrent(expectedGeneration: 7, currentGeneration: 7, isCancelled: false))
        #expect(!PlaybackLaunchCoordinator.retryAttemptIsCurrent(expectedGeneration: 7, currentGeneration: 8, isCancelled: false))
        #expect(!PlaybackLaunchCoordinator.retryAttemptIsCurrent(expectedGeneration: 7, currentGeneration: 7, isCancelled: true))

        let source = SourceMediaFormatFact(contentKind: .halfEquirectangular, projection: .equirectangular180, stereoLayout: .multiview)
        let automatic = MediaFormatInterpretationResolver.resolve(source: source, override: nil)
        #expect(automatic.provenance == .source && automatic.projection == .equirectangular180 && automatic.stereoLayout == .multiview && automatic.isPanoramic)
        let override = MediaFormatInterpretationResolver.resolve(source: source, override: .standard)
        #expect(override.provenance == .userOverride && override.projection == .flat && override.stereoLayout == .mono && !override.isPanoramic)
    }

    @Test("foreground resume preparation reloads a non-loopback source")
    func foregroundResumePreparationReloadsNonLoopbackSource() async throws {
        let suite = makeSuite("resume-preparation")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let request = PlaybackLaunchRequest(url: URL(fileURLWithPath: "/fixtures/local.mp4"), displayName: "local.mp4")
        let runtime = StubPlaybackRuntime()
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite)
        coordinator.beginPlayback(request)
        try await runtime.waitUntilOpened()
        runtime.productLifecycle = .paused
        #expect(coordinator.preparePausedPlaybackForResume(resumeAt: 12.5, playbackMode: .window))
        _ = await waitUntil { runtime.lastStartTimeSeconds == 12.5 }
        #expect(runtime.lastStartTimeSeconds == 12.5 && runtime.currentLaunchRequest?.url == request.url && runtime.productLifecycle == .paused)
    }

    @Test("playback mode persists independently from Media Format and cold launch delivers persisted panoramic family")
    func playbackModePersistenceAndColdDelivery() async throws {
        let suite = makeSuite("playback-mode")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let request = Self.request(revision: "revision-a")
        let identity = try #require(request.versionedIdentity)
        let store = MediaStateStore(suiteName: suite)

        await store.saveFormat(MediaFormat(projection: .equirectangular180, stereoLayout: .sideBySide), for: identity)
        await store.savePlaybackMode(.window, for: identity)
        await store.resetFormat(for: identity)
        let state = try #require(await store.loadValidated(for: identity))
        #expect(state.formatPreference == nil && state.playbackModePreference == .window)

        await store.savePlaybackMode(.panorama, for: identity)
        let runtime = StubPlaybackRuntime()
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite)
        var resolvedMode: PersistedPlaybackMode?
        coordinator.onPlaybackModeEntryStarted = { mode, isColdLaunch in
            #expect(isColdLaunch)
            resolvedMode = mode
            return mode
        }
        coordinator.beginPlayback(request)
        try await runtime.waitUntilConfigured()
        #expect(resolvedMode == .panorama && runtime.lastAppliedFormat == nil)
    }

    @Test("format persistence covers source default, saved override, automatic reset, and rejected core apply")
    func formatPersistenceScenarios() async throws {
        let suite = makeSuite("format-persist")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let request = Self.request(revision: "revision-a")

        let r0 = try await openConfigured(request, suite: suite)
        #expect(r0.runtime.sourceFormatApplicationCount == 1 && r0.runtime.formatApplicationCount == 0)

        try await r0.coordinator.applyFormat(projection: .customAngle, horizontalFieldOfViewDegrees: 230, stereo: .sideBySide)
        let r1 = try await openConfigured(request, suite: suite)
        #expect(r1.runtime.lastAppliedFormat?.projection == .customAngle)
        #expect(r1.runtime.lastAppliedFormat?.horizontalFieldOfViewDegrees == 230)
        #expect(r1.runtime.lastAppliedFormat?.stereoLayout == .sideBySide)

        try await r1.coordinator.resetFormat()
        let r2 = try await openConfigured(request, suite: suite)
        #expect(r2.runtime.sourceFormatApplicationCount == 1 && r2.runtime.formatApplicationCount == 0)

        r2.runtime.nextFormatApplicationError = StubPlaybackRuntime.TestError.formatRejected
        await #expect(throws: StubPlaybackRuntime.TestError.formatRejected) {
            try await r2.coordinator.applyFormat(projection: .equirectangular360, stereo: .mono)
        }
        let r3 = try await openConfigured(request, suite: suite)
        #expect(r3.runtime.sourceFormatApplicationCount == 1 && r3.runtime.formatApplicationCount == 0)
    }

    @Test("a newer format request supersedes an older request for the same session")
    func newerFormatRequestSupersedesOlderRequest() async throws {
        let suite = makeSuite("superseded-format")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let request = Self.request(revision: "revision-a")
        let (runtime, coordinator) = try await openConfigured(request, suite: suite)
        runtime.suspendNextFormatApplication()

        let older = Task { @MainActor in try await coordinator.applyFormat(projection: .equirectangular180, stereo: .sideBySide) }
        try await runtime.waitUntilFormatApplicationIsSuspended()
        let newer = Task { @MainActor in try await coordinator.applyFormat(projection: .equirectangular360, stereo: .topBottom) }
        await Task.yield()
        runtime.resumeSuspendedFormatApplication()
        try await older.value
        try await newer.value

        let reopened = try await openConfigured(request, suite: suite).runtime
        #expect(reopened.lastAppliedFormat?.projection == .equirectangular360 && reopened.lastAppliedFormat?.stereoLayout == .topBottom)
    }

    @Test("switching media invalidates an unfinished format request without saving either identity")
    func switchingMediaInvalidatesUnfinishedFormatRequest() async throws {
        let suite = makeSuite("switched-format")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let first = Self.request(revision: "revision-a")
        let second = Self.request(revision: "revision-b")
        let (runtime, coordinator) = try await openConfigured(first, suite: suite)
        let firstSessionID = runtime.activeSessionID
        runtime.suspendNextFormatApplication()

        let stale = Task { @MainActor in try await coordinator.applyFormat(projection: .equirectangular180, stereo: .sideBySide) }
        try await runtime.waitUntilFormatApplicationIsSuspended()
        coordinator.beginPlayback(second)
        try await runtime.waitUntilCurrentMediaIs(second, replacing: firstSessionID)
        runtime.resumeSuspendedFormatApplication()
        try await stale.value
        try await runtime.waitUntilConfigurationCountIs(3)

        for req in [first, second] {
            let reopened = try await openConfigured(req, suite: suite).runtime
            #expect(reopened.sourceFormatApplicationCount == 1 && reopened.formatApplicationCount == 0)
        }
    }

    @Test("Start Over begins at zero without deleting saved progress")
    func startOverPreservesSavedProgress() async throws {
        let suite = makeSuite("start-over")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let request = Self.request(revision: "revision-a")
        let firstRuntime = StubPlaybackRuntime()
        let firstCoordinator = Self.coordinator(runtime: firstRuntime, suiteName: suite)
        firstCoordinator.beginPlayback(request)
        try await firstRuntime.waitUntilOpened()
        firstRuntime.playbackPosition = .init(seconds: 120, duration: 1_200)
        firstRuntime.actualPlaybackSeconds = 20
        firstCoordinator.stopPlayback(reason: .backButton)
        let identity = request.versionedIdentity!.mediaIdentity
        _ = await waitUntil { await firstCoordinator.viewingState(for: identity) != nil }

        let resumeRuntime = StubPlaybackRuntime()
        let resumeCoordinator = Self.coordinator(runtime: resumeRuntime, suiteName: suite, resumePolicy: .askEveryTime)
        resumeCoordinator.beginPlayback(request)
        _ = await waitUntil { resumeCoordinator.pendingResumeDecision != nil }
        #expect(resumeCoordinator.pendingResumeDecision?.seconds == 120)
        #expect(resumeCoordinator.resumePromptPresentationCount == 1 && resumeCoordinator.automaticResumeBypassCount == 0)

        resumeCoordinator.startPendingPlaybackFromBeginning()
        try await resumeRuntime.waitUntilOpened()
        #expect(resumeRuntime.lastStartTimeSeconds == 0 && resumeCoordinator.pendingResumeDecision == nil)

        guard case .resumable(let seconds, _) = await resumeCoordinator.viewingState(for: identity) else {
            Issue.record("Start Over removed the saved resumable state")
            return
        }
        #expect(seconds == 120)
    }

    @Test("Playback intent starts only once the resume decision is resolved")
    func playbackIntentWaitsForResumeDecision() async throws {
        let suite = makeSuite("intent-after-decision")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let request = Self.request(revision: "revision-a")
        try await seedResumableProgress(request: request, suite: suite)

        let resumeRuntime = StubPlaybackRuntime()
        let resumeCoordinator = Self.coordinator(runtime: resumeRuntime, suiteName: suite, resumePolicy: .askEveryTime)
        var intentCount = 0
        resumeCoordinator.onPlaybackIntentStarted = { intentCount += 1 }
        resumeCoordinator.beginPlayback(request)
        _ = await waitUntil { resumeCoordinator.pendingResumeDecision != nil }
        #expect(resumeCoordinator.pendingResumeDecision?.seconds == 120 && intentCount == 0)

        resumeCoordinator.resumePendingPlayback()
        try await resumeRuntime.waitUntilOpened()
        #expect(intentCount == 1 && resumeRuntime.lastStartTimeSeconds == 120)
    }

    @Test("Ended Play Next continuation resumes saved progress without presenting an Ask Every Time decision")
    func playNextBypassesAskEveryTimeAndResumesSavedProgress() async throws {
        let suite = makeSuite("play-next-resume")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let nextRequest = Self.request(revision: "next-revision")
        try await seedResumableProgress(request: nextRequest, suite: suite)

        let runtime = StubPlaybackRuntime()
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite, resumePolicy: .askEveryTime, endBehavior: .playNext)
        let currentRequest = PlaybackLaunchRequest(
            url: try #require(URL(string: "https://example.invalid/Current.mkv")),
            displayName: "Current.mkv", viewingStateAuthority: .mediaServer
        )
        coordinator.beginPlayback(currentRequest)
        try await runtime.waitUntilOpened()
        let currentSessionID = runtime.activeSessionID
        coordinator.nextFileProvider = { nextRequest }
        coordinator.hasNextPlaybackItemProvider = { true }

        runtime.emitLifecycle(.ended)
        #expect(runtime.currentLaunchRequest == currentRequest && coordinator.endedAffordance == .playNext(available: true))

        coordinator.playEndedContinuation()
        try await runtime.waitUntilCurrentMediaIs(nextRequest, replacing: currentSessionID)
        #expect(coordinator.pendingResumeDecision == nil && runtime.lastStartTimeSeconds == 120)
        #expect(coordinator.resumePromptPresentationCount == 0 && coordinator.automaticResumeBypassCount == 1)
    }

    @Test("reopening unchanged media restores audio, subtitle, off-subtitle, combined, and stable external subtitle selections")
    func reopeningUnchangedMediaRestoresTrackSelections() async throws {
        let suite = makeSuite("track-selection")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let request = Self.request(revision: "revision-a")

        let a1 = StubPlaybackRuntime(audioTracks: Self.audioTracks)
        let c1 = Self.coordinator(runtime: a1, suiteName: suite)
        c1.beginPlayback(request)
        try await a1.waitUntilOpened()
        try await c1.selectAudioTrack(Self.audioTracks[1])
        #expect(a1.currentAudioTrackID == Self.audioTracks[1].id)
        let a2 = StubPlaybackRuntime(audioTracks: Self.audioTracks)
        let c2 = Self.coordinator(runtime: a2, suiteName: suite)
        c2.beginPlayback(request)
        try await a2.waitUntilOpened()
        _ = await waitUntil { a2.currentAudioTrackID == Self.audioTracks[1].id }
        #expect(a2.currentAudioTrackID == Self.audioTracks[1].id)
        _ = c2

        let s1 = StubPlaybackRuntime(subtitleTracks: Self.subtitleTracks)
        let sc1 = Self.coordinator(runtime: s1, suiteName: suite)
        sc1.beginPlayback(request)
        try await s1.waitUntilOpened()
        try await sc1.selectSubtitleTrack(Self.subtitleTracks[1])
        #expect(s1.currentSubtitleTrackID == Self.subtitleTracks[1].id)
        let s2 = StubPlaybackRuntime(subtitleTracks: Self.subtitleTracks)
        let sc2 = Self.coordinator(runtime: s2, suiteName: suite)
        sc2.beginPlayback(request)
        try await s2.waitUntilOpened()
        _ = await waitUntil { s2.currentSubtitleTrackID == Self.subtitleTracks[1].id }
        #expect(s2.currentSubtitleTrackID == Self.subtitleTracks[1].id)
        _ = sc2

        let off1 = StubPlaybackRuntime(subtitleTracks: [Self.subtitleTracks[0]])
        let offC1 = Self.coordinator(runtime: off1, suiteName: suite)
        offC1.beginPlayback(request)
        try await off1.waitUntilOpened()
        #expect(off1.currentSubtitleTrackID == Self.subtitleTracks[0].id)
        try await offC1.selectSubtitleTrack(nil)
        #expect(off1.currentSubtitleTrackID == nil)
        let off2 = StubPlaybackRuntime(subtitleTracks: [Self.subtitleTracks[0]])
        let offC2 = Self.coordinator(runtime: off2, suiteName: suite)
        offC2.beginPlayback(request)
        try await off2.waitUntilOpened()
        _ = await waitUntil { off2.currentSubtitleTrackID == nil }
        #expect(off2.currentSubtitleTrackID == nil)
        _ = offC2

        let (both1, bothC1) = try await openConfigured(request, suite: suite, audio: Self.audioTracks, subtitles: Self.subtitleTracks)
        try await bothC1.selectAudioTrack(Self.audioTracks[1])
        try await bothC1.selectSubtitleTrack(Self.subtitleTracks[1])
        let both2 = try await openConfigured(request, suite: suite, audio: Self.audioTracks, subtitles: Self.subtitleTracks).runtime
        #expect(both2.currentAudioTrackID == Self.audioTracks[1].id && both2.currentSubtitleTrackID == Self.subtitleTracks[1].id)

        let extTrack = PlaybackModel.SubtitleTrack(id: "external.subtitle.stable-source.0", languageCode: "zh-Hans", displayName: "Movie.zh-Hans.srt")
        let (ext1, extC1) = try await openConfigured(request, suite: suite, subtitles: [Self.subtitleTracks[0], extTrack])
        try await extC1.selectSubtitleTrack(extTrack)
        #expect(ext1.currentSubtitleTrackID == extTrack.id)
        let ext2 = try await openConfigured(request, suite: suite, subtitles: [Self.subtitleTracks[0], extTrack]).runtime
        #expect(ext2.currentSubtitleTrackID == extTrack.id)
    }

    @Test("temporarily unavailable tracks are preserved and replaced revisions reset tracks")
    func unavailableAndReplacedRevisionTracks() async throws {
        let suite = makeSuite("track-availability")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let reqA = Self.request(revision: "revision-a")
        let (_, firstC) = try await openConfigured(reqA, suite: suite, audio: Self.audioTracks, subtitles: Self.subtitleTracks)
        try await firstC.selectAudioTrack(Self.audioTracks[1])
        try await firstC.selectSubtitleTrack(Self.subtitleTracks[1])

        let unavail = try await openConfigured(reqA, suite: suite, audio: [Self.audioTracks[0]], subtitles: [Self.subtitleTracks[0]]).runtime
        #expect(unavail.currentAudioTrackID == Self.audioTracks[0].id && unavail.currentSubtitleTrackID == Self.subtitleTracks[0].id && unavail.userVisibleIssue == nil)

        let returned = try await openConfigured(reqA, suite: suite, audio: Self.audioTracks, subtitles: Self.subtitleTracks).runtime
        #expect(returned.currentAudioTrackID == Self.audioTracks[1].id && returned.currentSubtitleTrackID == Self.subtitleTracks[1].id)

        let replaced = try await openConfigured(Self.request(revision: "revision-b"), suite: suite, audio: Self.audioTracks, subtitles: Self.subtitleTracks).runtime
        #expect(replaced.currentAudioTrackID == Self.audioTracks[0].id && replaced.currentSubtitleTrackID == Self.subtitleTracks[0].id)
    }

    @Test("launch request viewing authority defaults locally and survives metadata updates")
    func launchRequestViewingAuthorityContract() {
        let reporter = RecordingPlaybackSessionReporter()
        let req = Self.request(revision: "revision-a", authority: .mediaServer, startPositionSeconds: 37, reporter: reporter)
        let sameOtherReporter = Self.request(revision: "revision-a", authority: .mediaServer, startPositionSeconds: 37, reporter: RecordingPlaybackSessionReporter())
        let diffStart = Self.request(revision: "revision-a", authority: .mediaServer, startPositionSeconds: 38, reporter: reporter)
        let defReq = Self.request(revision: "revision-a")
        let updated = req.updating(metadata: PlaybackMediaMetadata(fileSizeInBytes: 2_048))

        #expect(defReq.viewingStateAuthority == .enchronPersistence && defReq.startPositionSeconds == nil && defReq.sessionReporter == nil)
        #expect(req == sameOtherReporter && req != diffStart)
        #expect(updated.viewingStateAuthority == .mediaServer && updated.startPositionSeconds == 37 && (updated.sessionReporter as AnyObject?) === reporter)
    }

    @Test("media server authority ignores local viewing and track state")
    func mediaServerAuthorityKeepsOnlyLocalPresentationPreferences() async throws {
        let suite = makeSuite("server-authority")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let reporter = RecordingPlaybackSessionReporter()
        let request = Self.request(revision: "revision-a", authority: .mediaServer, startPositionSeconds: 321, reporter: reporter)
        let identity = try #require(request.versionedIdentity)
        let seededViewing = ViewingStatus.resumable(positionSeconds: 120, durationSeconds: 1_200)
        let store = MediaStateStore(suiteName: suite)
        await store.applyViewingMutation(.save(seededViewing), for: identity)
        await store.saveAudioTrackSelection(id: Self.audioTracks[1].id, for: identity)
        await store.saveSubtitleTrackSelection(.track(id: Self.subtitleTracks[1].id), for: identity)
        await store.saveFormat(MediaFormat(projection: .equirectangular180, stereoLayout: .sideBySide), for: identity)
        await store.savePlaybackMode(.panorama, for: identity)

        let runtime = StubPlaybackRuntime(audioTracks: Self.audioTracks, subtitleTracks: Self.subtitleTracks)
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite, resumePolicy: .askEveryTime)
        var resolvedMode: PersistedPlaybackMode?
        coordinator.onPlaybackModeEntryStarted = { mode, _ in resolvedMode = mode; return mode }
        coordinator.beginPlayback(request)
        try await runtime.waitUntilConfigured()

        #expect(coordinator.pendingResumeDecision == nil && runtime.lastStartTimeSeconds == 321)
        #expect(runtime.currentAudioTrackID == Self.audioTracks[0].id && runtime.currentSubtitleTrackID == Self.subtitleTracks[0].id)
        #expect(runtime.lastAppliedFormat?.projection == .equirectangular180 && resolvedMode == .panorama)

        try await coordinator.selectAudioTrack(Self.audioTracks[0])
        try await coordinator.selectSubtitleTrack(nil)
        try await coordinator.applyFormat(projection: .flat, stereo: .mono)
        coordinator.savePlaybackMode(.window)
        runtime.playbackPosition = .init(seconds: 480, duration: 1_200)
        runtime.actualPlaybackSeconds = 120
        coordinator.stopPlayback(reason: .backButton)
        let persisted = await waitUntil {
            guard let state = await store.loadValidated(for: identity) else { return false }
            return state.formatPreference == .standard && state.playbackModePreference == .window
        }
        #expect(persisted)
        let finalState = try #require(await store.loadValidated(for: identity))
        #expect(finalState.viewingStatus == seededViewing)
        #expect(finalState.trackSelectionPreference?.audioTrackID == Self.audioTracks[1].id)
        #expect(finalState.trackSelectionPreference?.subtitleTrack == .track(id: Self.subtitleTracks[1].id))
        #expect(finalState.formatPreference == .standard && finalState.playbackModePreference == .window)
    }

    @Test("media server reporting covers background pause, cadence, stops, replacement, and terminal lifecycles")
    func mediaServerReportingLifecycleSuite() async throws {
        let suite = makeSuite("server-reporting")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let bgReporter = RecordingPlaybackSessionReporter()
        let (bgRuntime, bgCoord) = try await openConfigured(Self.request(revision: "bg", authority: .mediaServer, reporter: bgReporter), suite: suite)
        bgRuntime.emitLifecycle(.playing, positionSeconds: 42)
        try await bgReporter.waitUntilStarted()
        bgCoord.flushViewingProgress()
        #expect(bgReporter.stoppedCount == 0 && bgReporter.calls.last?.progressedReport?.positionSeconds == 42 && bgReporter.calls.last?.progressedReport?.isPaused == true)
        bgCoord.stopPlayback(reason: .backButton)
        #expect(bgReporter.stoppedCount == 1)

        let cadenceRep = RecordingPlaybackSessionReporter()
        let (cadRuntime, cadCoord) = try await openConfigured(
            Self.request(revision: "cad", authority: .mediaServer, reporter: cadenceRep),
            suite: suite, audio: Self.audioTracks, subtitles: Self.subtitleTracks
        )
        cadRuntime.emitLifecycle(.playing)
        try await cadenceRep.waitUntilStarted()
        cadRuntime.emitDiagnostics(positionSeconds: 9, actualPlaybackSeconds: 9)
        cadRuntime.emitDiagnostics(positionSeconds: 10, actualPlaybackSeconds: 25)
        cadRuntime.emitLifecycle(.paused, positionSeconds: 12)
        cadRuntime.emitSeekCompleted(positionSeconds: 42)
        try await cadCoord.selectAudioTrack(Self.audioTracks[1])
        try await cadCoord.selectSubtitleTrack(Self.subtitleTracks[1])
        cadRuntime.emitLifecycle(.playing)
        cadRuntime.emitDiagnostics(positionSeconds: 49, actualPlaybackSeconds: 29)
        cadRuntime.emitDiagnostics(positionSeconds: 50, actualPlaybackSeconds: 30)
        cadCoord.stopPlayback(reason: .backButton)
        let calls = cadenceRep.calls
        #expect(calls.count == 9)
        #expect(calls[0] == .started(.init(positionSeconds: 0, isPaused: false, selectedAudioTrackID: Self.audioTracks[0].id, selectedSubtitleTrackID: Self.subtitleTracks[0].id)))
        #expect(calls[1].progressedReport?.positionSeconds == 10 && calls[2].progressedReport?.isPaused == true && calls[2].progressedReport?.positionSeconds == 12)
        #expect(calls[3].progressedReport?.positionSeconds == 42 && calls[4].progressedReport?.selectedAudioTrackID == Self.audioTracks[1].id)
        #expect(calls[5].progressedReport?.selectedSubtitleTrackID == Self.subtitleTracks[1].id && calls[6].progressedReport?.isPaused == false)
        #expect(calls[7].progressedReport?.positionSeconds == 50 && calls[8].stoppedReport?.positionSeconds == 50)
        #expect(calls[8].stoppedReport?.selectedAudioTrackID == Self.audioTracks[1].id && calls[8].stoppedReport?.selectedSubtitleTrackID == Self.subtitleTracks[1].id)
        #expect(cadenceRep.progressReasons == [.timeUpdate, .pause, .timeUpdate, .audioTrackChange, .subtitleTrackChange, .unpause, .timeUpdate])

        let cRep = RecordingPlaybackSessionReporter()
        let (cRun, cCoord) = try await openConfigured(Self.request(revision: "coord-stop", authority: .mediaServer, reporter: cRep), suite: suite)
        cRun.emitLifecycle(.playing)
        cCoord.stopPlayback(reason: .backButton)
        cRun.emitStopped()
        cRun.emitLifecycle(.failed)
        #expect(cRep.stoppedCount == 1)

        let dRep = RecordingPlaybackSessionReporter()
        let (dRun, dCoord) = try await openConfigured(Self.request(revision: "direct-stop", authority: .mediaServer, reporter: dRep), suite: suite)
        dRun.emitLifecycle(.playing)
        let gen = dRun.observationGeneration
        dRun.leavePlayback(reason: .backButton)
        dRun.emitStopped(generation: gen)
        dRun.emitLifecycle(.ended, generation: gen)
        #expect(dRep.stoppedCount == 1)
        _ = dCoord

        let r1 = RecordingPlaybackSessionReporter()
        let r2 = RecordingPlaybackSessionReporter()
        let repRun = StubPlaybackRuntime()
        let repCoord = Self.coordinator(runtime: repRun, suiteName: suite)
        repRun.suspendNextOpen()
        repCoord.beginPlayback(Self.request(revision: "first", authority: .mediaServer, reporter: r1))
        try await repRun.waitUntilOpenIsSuspended()
        let staleGen = repRun.observationGeneration
        repCoord.beginPlayback(Self.request(revision: "second", authority: .mediaServer, reporter: r2))
        try await repRun.waitUntilCurrentRevisionIs("second")
        repRun.resumeSuspendedOpen()
        await Task.yield()
        #expect(r1.stoppedCount == 1)
        repRun.emitStopped(generation: staleGen)
        repRun.emitLifecycle(.failed, generation: staleGen)
        #expect(r2.stoppedCount == 0)
        repCoord.stopPlayback(reason: .backButton)
        #expect(r2.stoppedCount == 1)

        for lifecycle in [ProductPlaybackLifecycle.ended, .failed] {
            let tRep = RecordingPlaybackSessionReporter()
            let (tRun, tCoord) = try await openConfigured(Self.request(revision: lifecycle.rawValue, authority: .mediaServer, reporter: tRep), suite: suite)
            tRun.emitLifecycle(.playing)
            tRun.emitLifecycle(lifecycle, positionSeconds: 75)
            tRun.emitStopped()
            tRun.emitLifecycle(lifecycle)
            #expect(tRep.stoppedCount == 1 && tRep.calls.last?.stoppedReport?.positionSeconds == 75)
            _ = tCoord
        }
    }

    @Test("a media-server play choice waits for the resume decision under ask-every-time")
    func mediaServerPlayChoiceWaitsForResumeDecision() {
        let asking = Self.coordinator(runtime: StubPlaybackRuntime(), suiteName: makeSuite("choice-a"), resumePolicy: .askEveryTime)
        var choices: [Bool] = []
        asking.decideResume(fromSeconds: 0) { choices.append($0) }
        #expect(choices == [false] && asking.pendingResumeDecision == nil && asking.resumePromptPresentationCount == 0)
        asking.decideResume(fromSeconds: 95) { choices.append($0) }
        #expect(asking.pendingResumeDecision?.seconds == 95 && asking.resumePromptPresentationCount == 1 && choices == [false])
        asking.resumePendingPlayback()
        #expect(choices == [false, true] && asking.pendingResumeDecision == nil)
        asking.decideResume(fromSeconds: 95) { choices.append($0) }
        asking.startPendingPlaybackFromBeginning()
        #expect(choices == [false, true, false])
        asking.decideResume(fromSeconds: 95) { choices.append($0) }
        asking.cancelPendingResumeDecision()
        #expect(choices == [false, true, false] && asking.pendingResumeDecision == nil)

        let startingOver = Self.coordinator(runtime: StubPlaybackRuntime(), suiteName: makeSuite("choice-b"))
        startingOver.decideResume(fromSeconds: 95) { choices.append($0) }
        #expect(choices == [false, true, false, false] && startingOver.pendingResumeDecision == nil && startingOver.resumePromptPresentationCount == 0)
    }

    @Test("deferred subtitle intent, user override, and delayed server reporting")
    func deferredSubtitleIntentAndDelayedServerReporting() async throws {
        let readyTracks = [
            PlaybackModel.SubtitleTrack(id: "external.subtitle.delayed.0", languageCode: nil, displayName: "Movie.srt"),
            PlaybackModel.SubtitleTrack(id: "chosen", languageCode: nil, displayName: "Chosen")
        ]
        var intent = SubtitleSelectionIntent(preference: .externalSource(id: "delayed"))
        #expect(intent.trackID(in: []) == nil && intent.trackID(in: [readyTracks[0]]) == "external.subtitle.delayed.0")
        intent.select(.off)
        intent.restore(.externalSource(id: "delayed"))
        #expect(intent.preference == .off && intent.trackID(in: readyTracks) == nil)
        intent.select(.track(id: "chosen"))
        intent.restore(.externalSource(id: "delayed"))
        #expect(intent.trackID(in: readyTracks) == "chosen")

        let suite = makeSuite("server-delayed-subtitle")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let reporter = RecordingPlaybackSessionReporter()
        let (runtime, coordinator) = try await openConfigured(
            Self.request(revision: "delayed", authority: .mediaServer, initialTrackSelection: .init(subtitleTrack: .externalSource(id: "delayed")), reporter: reporter),
            suite: suite
        )
        runtime.emitLifecycle(.playing)
        try await reporter.waitUntilStarted()
        let gen = runtime.observationGeneration
        runtime.emitSubtitleSelectionChange(id: "external.subtitle.delayed.0")
        #expect(reporter.calls.last?.progressedReport?.selectedSubtitleTrackID == "external.subtitle.delayed.0" && reporter.progressReasons == [.subtitleTrackChange])
        runtime.emitSubtitleSelectionChange(id: "external.subtitle.stale.0", generation: gen &- 1)
        #expect(reporter.calls.last?.progressedReport?.selectedSubtitleTrackID == "external.subtitle.delayed.0" && reporter.progressReasons == [.subtitleTrackChange])
        coordinator.stopPlayback(reason: .backButton)
    }

    struct EpisodeScopeCase: Sendable {
        let name: String
        let isServer: Bool
        let selectSubtitleNil: Bool
        let useUnmatchedSecond: Bool
        let expectedAudio: String
        let expectedSubtitle: String?
    }

    @Test("episode scope carries track meaning, subtitle off, source defaults, and series scope", arguments: [
        EpisodeScopeCase(name: "inherit", isServer: false, selectSubtitleNil: false, useUnmatchedSecond: false, expectedAudio: "2", expectedSubtitle: "4"),
        EpisodeScopeCase(name: "sub-off", isServer: false, selectSubtitleNil: true, useUnmatchedSecond: false, expectedAudio: "2", expectedSubtitle: nil),
        EpisodeScopeCase(name: "unmatched", isServer: false, selectSubtitleNil: false, useUnmatchedSecond: true, expectedAudio: "0", expectedSubtitle: "5"),
        EpisodeScopeCase(name: "series", isServer: true, selectSubtitleNil: false, useUnmatchedSecond: false, expectedAudio: "2", expectedSubtitle: "4")
    ])
    func episodeScopeTrackInheritance(_ testCase: EpisodeScopeCase) async throws {
        let suite = makeSuite("episode-\(testCase.name)")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let scope: TrackPreferenceScope = testCase.isServer
            ? .mediaServer(provider: "emby", serverID: "server-1", seriesID: "series-7")
            : try #require(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Shows/Paper", fileName: "Paper.S01E01.mkv", itemIdentity: nil))

        let (_, first) = try await openConfigured(
            Self.request(
                revision: "\(testCase.name)-1",
                authority: testCase.isServer ? .mediaServer : .enchronPersistence,
                initialTrackSelection: testCase.isServer ? .init(audioTrackID: "0", subtitleTrack: .track(id: "2")) : nil,
                scope: scope, path: "/Shows/Paper/Paper.S01E01.mkv", displayName: "Paper.S01E01.mkv"
            ),
            suite: suite, audio: Self.episodeOneAudio, subtitles: Self.episodeOneSubtitles
        )
        try await first.selectAudioTrack(Self.episodeOneAudio[1])
        try await first.selectSubtitleTrack(testCase.selectSubtitleNil ? nil : Self.episodeOneSubtitles[0])

        let secondAudio = testCase.useUnmatchedSecond
            ? [PlaybackModel.AudioTrack(id: "0", languageCode: "jpn", displayName: "Japanese", isDefault: true, codecName: "aac", channelCount: 2)]
            : Self.episodeTwoAudio
        let secondSubtitles = testCase.useUnmatchedSecond
            ? [PlaybackModel.SubtitleTrack(id: "5", languageCode: "en", displayName: "English", isDefault: true, codecName: "subrip")]
            : Self.episodeTwoSubtitles
        let secondRuntime = try await openConfigured(
            Self.request(
                revision: "\(testCase.name)-2",
                authority: testCase.isServer ? .mediaServer : .enchronPersistence,
                initialTrackSelection: testCase.isServer ? .init(audioTrackID: "0", subtitleTrack: .off) : nil,
                scope: scope, path: "/Shows/Paper/Paper.S01E02.mkv", displayName: "Paper.S01E02.mkv"
            ),
            suite: suite, audio: secondAudio, subtitles: secondSubtitles
        ).runtime
        #expect(secondRuntime.currentAudioTrackID == testCase.expectedAudio)
        #expect(secondRuntime.currentSubtitleTrackID == testCase.expectedSubtitle)
    }

    @Test("track descriptors resolve by language and separate embedded from external subtitles")
    func trackDescriptorsResolveByLanguageAndSource() {
        #expect(TrackPreferenceResolver.audioTrackID(TrackPreferenceDescriptor.audio(Self.episodeOneAudio[1]), in: Self.episodeTwoAudio) == "2")
        #expect(TrackPreferenceResolver.audioTrackID(TrackPreferenceDescriptor.audio(Self.episodeOneAudio[0]), in: [Self.episodeTwoAudio[1], Self.episodeTwoAudio[2]]) == nil)
        #expect(TrackPreferenceResolver.subtitleSelection(TrackPreferenceDescriptor.subtitle(Self.episodeOneSubtitles[1]), in: Self.episodeTwoSubtitles) == .track(id: "1"))

        let ext = PlaybackModel.SubtitleTrack(id: "external.subtitle.delayed.0", languageCode: "zh-Hans", displayName: "简体中文", isExternal: true)
        #expect(TrackPreferenceResolver.subtitleSelection(TrackPreferenceDescriptor.subtitle(ext), in: [ext]) == .externalSource(id: "delayed"))
        #expect(TrackPreferenceResolver.subtitleSelection(TrackPreferenceDescriptor.subtitle(ext), in: Self.episodeTwoSubtitles) == nil)
    }

    private func makeSuite(_ tag: String) -> String { "app.enchron.tests.\(tag).\(UUID().uuidString)" }

    private func openConfigured(
        _ request: PlaybackLaunchRequest,
        suite: String,
        audio: [PlaybackModel.AudioTrack] = [],
        subtitles: [PlaybackModel.SubtitleTrack] = []
    ) async throws -> (runtime: StubPlaybackRuntime, coordinator: PlaybackLaunchCoordinator) {
        let runtime = StubPlaybackRuntime(audioTracks: audio, subtitleTracks: subtitles)
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite)
        coordinator.beginPlayback(request)
        try await runtime.waitUntilConfigured()
        return (runtime, coordinator)
    }

    private func seedResumableProgress(request: PlaybackLaunchRequest, suite: String) async throws {
        let runtime = StubPlaybackRuntime()
        let coordinator = Self.coordinator(runtime: runtime, suiteName: suite)
        coordinator.beginPlayback(request)
        try await runtime.waitUntilOpened()
        runtime.playbackPosition = .init(seconds: 120, duration: 1_200)
        runtime.actualPlaybackSeconds = 20
        coordinator.stopPlayback(reason: .backButton)
        let identity = try #require(request.versionedIdentity).mediaIdentity
        _ = await waitUntil { await coordinator.viewingState(for: identity) != nil }
    }

    private static let audioTracks = [
        PlaybackModel.AudioTrack(id: "1", languageCode: "en", displayName: "English", isDefault: true),
        PlaybackModel.AudioTrack(id: "2", languageCode: "en", displayName: "English Commentary")
    ]
    private static let subtitleTracks = [
        PlaybackModel.SubtitleTrack(id: "subtitle.english", languageCode: "en", displayName: "English", isDefault: true),
        PlaybackModel.SubtitleTrack(id: "subtitle.zh-hans", languageCode: "zh-Hans", displayName: "简体中文")
    ]
    private static let episodeOneAudio = [
        PlaybackModel.AudioTrack(id: "0", languageCode: "jpn", displayName: "Japanese", isDefault: true, codecName: "aac", channelCount: 2),
        PlaybackModel.AudioTrack(id: "1", languageCode: "eng", displayName: "English", codecName: "ac3", channelCount: 6)
    ]
    private static let episodeOneSubtitles = [
        PlaybackModel.SubtitleTrack(id: "2", languageCode: "zh-Hans", displayName: "简体中文", isDefault: true, codecName: "subrip"),
        PlaybackModel.SubtitleTrack(id: "3", languageCode: "en", displayName: "English", codecName: "subrip")
    ]
    private static let episodeTwoAudio = [
        PlaybackModel.AudioTrack(id: "0", languageCode: "jpn", displayName: "Japanese", isDefault: true, codecName: "aac", channelCount: 2),
        PlaybackModel.AudioTrack(id: "2", languageCode: "eng", displayName: "English", codecName: "eac3", channelCount: 6),
        PlaybackModel.AudioTrack(id: "3", languageCode: "eng", displayName: "English Commentary", codecName: "aac", channelCount: 2)
    ]
    private static let episodeTwoSubtitles = [
        PlaybackModel.SubtitleTrack(id: "1", languageCode: "en", displayName: "English", isDefault: true, codecName: "subrip"),
        PlaybackModel.SubtitleTrack(id: "4", languageCode: "zh-Hans", displayName: "简体中文", codecName: "ass")
    ]

    private static func coordinator(
        runtime: StubPlaybackRuntime,
        suiteName: String,
        resumePolicy: ResumePolicy = .alwaysStartFromBeginning,
        endBehavior: PlaybackEndBehavior = .repeatOne
    ) -> PlaybackLaunchCoordinator {
        PlaybackLaunchCoordinator(
            playbackRuntime: runtime,
            mediaStateSuiteName: suiteName,
            preferencesProvider: StubPlaybackPreferences(resumePolicy: resumePolicy, endBehavior: endBehavior)
        )
    }

    private static func request(
        revision: String,
        authority: ViewingStateAuthority = .enchronPersistence,
        startPositionSeconds: Double? = nil,
        initialTrackSelection: TrackSelectionPreference? = nil,
        reporter: (any PlaybackSessionReporting)? = nil,
        scope: TrackPreferenceScope? = nil,
        path: String = "/Movie.mkv",
        displayName: String = "Movie.mkv"
    ) -> PlaybackLaunchRequest {
        let identity = VersionedMediaIdentity(
            mediaIdentity: .remote(sourceKey: "test-source", canonicalPath: path),
            contentRevision: .remote(entityTag: revision, sizeInBytes: 1_024)
        )
        guard let url = URL(string: "https://example.invalid\(path)") else {
            preconditionFailure("A test request path must form a valid URL.")
        }
        return PlaybackLaunchRequest(
            url: url, displayName: displayName, versionedIdentity: identity,
            trackPreferenceScope: scope, viewingStateAuthority: authority,
            startPositionSeconds: startPositionSeconds,
            initialTrackSelection: initialTrackSelection, sessionReporter: reporter
        )
    }
}

struct StubPlaybackPreferences: PlaybackPreferencesProviding {
    var resumePolicy: ResumePolicy = .alwaysStartFromBeginning
    var endBehavior: PlaybackEndBehavior = .repeatOne
    func loadPlaybackPreferences() -> PlaybackPreferences {
        PlaybackPreferences(resumePolicy: resumePolicy, endBehavior: endBehavior)
    }
}

@MainActor
@discardableResult
func waitUntil(
    timeout: Duration = .seconds(10),
    poll: Duration = .milliseconds(10),
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: poll)
    }
    return await condition()
}

func makePCMWaveData(sampleCount: UInt32 = 8_000) -> Data {
    func appendLE<V: FixedWidthInteger>(_ v: V, to d: inout Data) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    let sampleRate: UInt32 = 8_000
    let audioBytes = sampleCount * 2
    var data = Data()
    data.append(contentsOf: "RIFF".utf8)
    appendLE(36 + audioBytes, to: &data)
    data.append(contentsOf: "WAVEfmt ".utf8)
    appendLE(UInt32(16), to: &data)
    appendLE(UInt16(1), to: &data)
    appendLE(UInt16(1), to: &data)
    appendLE(sampleRate, to: &data)
    appendLE(sampleRate * 2, to: &data)
    appendLE(UInt16(2), to: &data)
    appendLE(UInt16(16), to: &data)
    data.append(contentsOf: "data".utf8)
    appendLE(audioBytes, to: &data)
    data.append(Data(count: Int(audioBytes)))
    return data
}

func playbackTestAudioFixtureURL() -> URL {
    if let env = ProcessInfo.processInfo.environment["ENCHRON_TEST_MEDIA"], !env.isEmpty {
        return URL(fileURLWithPath: env).appending(path: "TestVectors/Enchron/CodecContainer/Audio/he-aac-v1-apple-audio-toolbox.m4a")
    }
    var workspace = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    if workspace.lastPathComponent == ".worktrees" { workspace.deleteLastPathComponent() }
    return workspace.appending(path: "TestMedia/TestVectors/Enchron/CodecContainer/Audio/he-aac-v1-apple-audio-toolbox.m4a")
}

private enum PlaybackSessionReporterCall: Equatable {
    case started(PlaybackSessionReport)
    case progressed(PlaybackSessionReport)
    case stopped(PlaybackSessionReport)
    var progressedReport: PlaybackSessionReport? { if case .progressed(let r) = self { r } else { nil } }
    var stoppedReport: PlaybackSessionReport? { if case .stopped(let r) = self { r } else { nil } }
}

private final class RecordingPlaybackSessionReporter: PlaybackSessionReporting {
    private let recordedCalls = Mutex<[PlaybackSessionReporterCall]>([])
    private let recordedProgressReasons = Mutex<[PlaybackProgressReason]>([])
    var progressReasons: [PlaybackProgressReason] { recordedProgressReasons.withLock { $0 } }
    var calls: [PlaybackSessionReporterCall] { recordedCalls.withLock { $0 } }
    var stoppedCount: Int { calls.count { if case .stopped = $0 { true } else { false } } }
    func playbackStarted(_ report: PlaybackSessionReport) { recordedCalls.withLock { $0.append(.started(report)) } }
    func playbackProgressed(_ report: PlaybackSessionReport, reason: PlaybackProgressReason) {
        recordedProgressReasons.withLock { $0.append(reason) }
        recordedCalls.withLock { $0.append(.progressed(report)) }
    }
    func playbackStopped(_ report: PlaybackSessionReport) { recordedCalls.withLock { $0.append(.stopped(report)) } }
    @MainActor func waitUntilStarted() async throws {
        _ = await waitUntil { !self.calls.isEmpty }
        guard case .started? = calls.first else { Issue.record("Playback did not report its configured start"); return }
    }
}

@MainActor
final class StubPlaybackRuntime: PlaybackRuntimeControlling {
    struct OpenCall: Equatable {
        let request: PlaybackLaunchRequest
        let startTimeSeconds: Double
        let initialFormat: MediaFormat?
    }
    enum TestError: Error { case formatRejected, replacementFailed }

    var productLifecycle: ProductPlaybackLifecycle = .idle
    var playbackPosition = PlaybackModel.PlaybackPosition(seconds: 0, duration: 600)
    var currentLaunchRequest: PlaybackLaunchRequest?
    var externalVideoSessionID: String? { nil }
    var prefetchedMetadata: PlaybackMediaMetadata?
    var displayMediaProfile: PlaybackModel.MediaProfile?
    var displayFileSizeInBytes: Int64?
    var effectiveMediaFormatInterpretation: EffectiveMediaFormatInterpretation {
        MediaFormatInterpretationResolver.resolve(
            source: SourceMediaFormatFact(contentKind: .rectilinear, projection: .flat, stereoLayout: .mono),
            override: lastAppliedFormat
        )
    }
    var mediaKind: PlaybackMediaKind = .video
    var activeSessionID: String?
    var actualPlaybackSeconds: Double = 0
    var didEndNaturally = false
    var userVisibleIssue: PlaybackUserVisibleIssue?
    private(set) var observationGeneration: UInt64 = 0
    var onMediaProfileResolved: ((PlaybackLaunchRequest, PlaybackModel.MediaProfile) -> Void)?
    var onPlaybackObservation: ((PlaybackRuntimeObservation) -> Void)?
    let availableAudioTracks: [PlaybackModel.AudioTrack]
    private(set) var currentAudioTrackID: String?
    let availableSubtitleTracks: [PlaybackModel.SubtitleTrack]
    private(set) var currentSubtitleTrackID: String?
    private(set) var openCalls: [OpenCall] = []
    private(set) var stopCount = 0
    private(set) var failedOpenCount = 0
    private(set) var openReturnCount = 0
    private(set) var lastStartTimeSeconds: Double?
    private(set) var formatApplicationCount = 0
    private(set) var sourceFormatApplicationCount = 0
    private(set) var lastAppliedFormat: MediaFormat?
    var nextFormatApplicationError: TestError?
    var emitStoppedOnStop: Bool
    var resetTracksOnOpen: Bool
    private var suspendsNextFormatApplication = false
    private var suspendedFormatContinuation: CheckedContinuation<Void, Never>?
    private var suspendedOpenNumber: Int?
    private var suspendsNextOpen = false
    private var suspendedOpenContinuation: CheckedContinuation<Void, Never>?
    private var suspendedOpenFinishedCount = 0
    private var failedOpenNumbers: Set<Int> = []
    private var loadingOpenNumbers: Set<Int> = []

    init(
        audioTracks: [PlaybackModel.AudioTrack] = [],
        subtitleTracks: [PlaybackModel.SubtitleTrack] = [],
        emitStoppedOnStop: Bool = true,
        resetTracksOnOpen: Bool = false
    ) {
        self.availableAudioTracks = audioTracks
        self.currentAudioTrackID = audioTracks.first(where: \.isDefault)?.id ?? audioTracks.first?.id
        self.availableSubtitleTracks = subtitleTracks
        self.currentSubtitleTrackID = subtitleTracks.first(where: \.isDefault)?.id
        self.emitStoppedOnStop = emitStoppedOnStop
        self.resetTracksOnOpen = resetTracksOnOpen
    }

    func endExternalVideoSession() {}
    func applyPrefetchedMetadata(_ metadata: PlaybackMediaMetadata) { prefetchedMetadata = metadata }
    func setUserVisibleIssue(_ issue: PlaybackUserVisibleIssue?) { userVisibleIssue = issue }
    func replay() {}

    func prepareForPlayback(_ request: PlaybackLaunchRequest) {
        if currentLaunchRequest == nil || currentLaunchRequest != request { observationGeneration &+= 1 }
        currentLaunchRequest = request
        productLifecycle = .loading
        lastAppliedFormat = nil
    }

    func open(_ request: PlaybackLaunchRequest, startTimeSeconds: Double, initialSpeed: PlaybackModel.PlaybackSpeed, initialFormat: MediaFormat?) async throws {
        try await openLike(request, startTimeSeconds: startTimeSeconds, initialFormat: initialFormat, startsPaused: false)
    }

    func preparePaused(_ request: PlaybackLaunchRequest, startTimeSeconds: Double, initialFormat: MediaFormat?) async throws {
        try await openLike(request, startTimeSeconds: startTimeSeconds, initialFormat: initialFormat, startsPaused: true)
    }

    private func openLike(_ request: PlaybackLaunchRequest, startTimeSeconds: Double, initialFormat: MediaFormat?, startsPaused: Bool) async throws {
        let openNumber = openCalls.count + 1
        openCalls.append(OpenCall(request: request, startTimeSeconds: startTimeSeconds, initialFormat: initialFormat))
        if resetTracksOnOpen {
            currentAudioTrackID = availableAudioTracks.first?.id
            currentSubtitleTrackID = availableSubtitleTracks.first?.id
        }
        applyInitialAudioSelection(from: request)
        if suspendsNextOpen || suspendedOpenNumber == openNumber {
            suspendsNextOpen = false
            await withCheckedContinuation { suspendedOpenContinuation = $0 }
            suspendedOpenFinishedCount += 1
            try Task.checkCancellation()
        }
        if failedOpenNumbers.contains(openNumber) {
            failedOpenCount += 1
            throw TestError.replacementFailed
        }
        currentLaunchRequest = request
        activeSessionID = "session-\(openNumber)"
        productLifecycle = startsPaused ? .paused : (loadingOpenNumbers.contains(openNumber) ? .loading : .ready)
        lastStartTimeSeconds = startTimeSeconds
        if let initialFormat {
            lastAppliedFormat = initialFormat
            formatApplicationCount += 1
        } else if resetTracksOnOpen {
            lastAppliedFormat = nil
        }
        openReturnCount += 1
    }

    private func applyInitialAudioSelection(from request: PlaybackLaunchRequest) {
        guard let selection = request.initialAudioSelection else { return }
        switch selection {
        case .streamIndex(let index):
            if let t = availableAudioTracks.first(where: { $0.id == String(index) }) { currentAudioTrackID = t.id }
        case .preference(let pref):
            if let t = availableAudioTracks.first(where: { Self.norm($0.languageCode) == Self.norm(pref.languageCode) && Self.norm(pref.languageCode) != nil })
                ?? availableAudioTracks.first(where: { Self.norm($0.displayName) == Self.norm(pref.displayName) && Self.norm(pref.displayName) != nil }) {
                currentAudioTrackID = t.id
            }
        }
    }

    private static func norm(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !t.isEmpty, t != "und", t != "unknown" else { return nil }
        return t
    }

    func setFormat(projection: PlaybackModel.ProjectionType, horizontalFieldOfViewDegrees: Int?, stereo: PlaybackModel.StereoLayout, usesDolbyVisionFallback: Bool) async throws {
        formatApplicationCount += 1
        if suspendsNextFormatApplication {
            suspendsNextFormatApplication = false
            await withCheckedContinuation { suspendedFormatContinuation = $0 }
        }
        if let error = nextFormatApplicationError { nextFormatApplicationError = nil; throw error }
        let p: MediaProjection = switch projection {
        case .flat: .flat
        case .equirectangular180: .equirectangular180
        case .equirectangular360: .equirectangular360
        case .customAngle: .customAngle
        }
        let s: MediaStereoLayout = switch stereo {
        case .mono, .multiview: .mono
        case .sideBySide: .sideBySide
        case .topBottom: .topBottom
        }
        lastAppliedFormat = MediaFormat(projection: p, horizontalFieldOfViewDegrees: horizontalFieldOfViewDegrees, stereoLayout: s, usesDolbyVisionFallback: usesDolbyVisionFallback)
    }

    func useSourceFormat() async throws {
        if suspendsNextFormatApplication {
            suspendsNextFormatApplication = false
            await withCheckedContinuation { suspendedFormatContinuation = $0 }
        }
        sourceFormatApplicationCount += 1
        lastAppliedFormat = nil
    }

    func selectAudioTrack(_ track: PlaybackModel.AudioTrack) async throws {
        if availableAudioTracks.contains(track) || resetTracksOnOpen { currentAudioTrackID = track.id }
    }

    func selectSubtitleTrack(_ track: PlaybackModel.SubtitleTrack?) async throws { currentSubtitleTrackID = track?.id }
    func leavePlayback(reason: PlaybackLeaveReason) { stopForNextRequest(releasingSourceAccess: true) }
    func leavePlaybackAndWait(reason: PlaybackLeaveReason) async { leavePlayback(reason: reason) }

    func stopForNextRequest(releasingSourceAccess: Bool) {
        stopCount += 1
        if emitStoppedOnStop, currentLaunchRequest != nil { emitStopped() }
        productLifecycle = .idle
        currentLaunchRequest = nil
        activeSessionID = nil
    }

    func suspendNextFormatApplication() { suspendsNextFormatApplication = true }
    func resumeSuspendedFormatApplication() { suspendedFormatContinuation?.resume(); suspendedFormatContinuation = nil }
    func suspendNextOpen() { suspendsNextOpen = true }
    func suspendOpen(number: Int) { suspendedOpenNumber = number }
    func resumeSuspendedOpen() { suspendedOpenContinuation?.resume(); suspendedOpenContinuation = nil; suspendedOpenNumber = nil }
    func failOpen(number: Int) { failedOpenNumbers.insert(number) }
    func allowOpen(number: Int) { failedOpenNumbers.remove(number) }
    func keepOpenLoading(number: Int) { loadingOpenNumbers.insert(number) }
    func makeCurrentSessionReady() { productLifecycle = .ready; emit(.lifecycle(.ready), generation: nil) }

    @discardableResult
    func emitActiveFailure(cause: PlaybackActiveFailure.Cause, positionSeconds: Double) -> PlaybackActiveFailure {
        playbackPosition = .init(seconds: positionSeconds, duration: playbackPosition.duration)
        productLifecycle = .failed
        let failure = PlaybackActiveFailure(
            cause: cause, causalPosition: playbackPosition, runtimeGeneration: observationGeneration,
            requestID: currentLaunchRequest?.id ?? URL(fileURLWithPath: "/missing"), mediaSessionID: activeSessionID ?? "missing"
        )
        userVisibleIssue = .activePlaybackFailure(failure)
        emit(.activeFailure(failure), generation: observationGeneration)
        return failure
    }

    func emit(_ failure: PlaybackActiveFailure, observationGeneration: UInt64) { emit(.activeFailure(failure), generation: observationGeneration) }
    func emitDiagnostics(positionSeconds: Double, actualPlaybackSeconds: Double, generation: UInt64? = nil) {
        playbackPosition = .init(seconds: positionSeconds, duration: playbackPosition.duration)
        self.actualPlaybackSeconds = actualPlaybackSeconds
        emit(.diagnostics(position: playbackPosition, actualPlaybackSeconds: actualPlaybackSeconds), generation: generation)
    }
    func emitLifecycle(_ lifecycle: ProductPlaybackLifecycle, positionSeconds: Double? = nil, generation: UInt64? = nil) {
        productLifecycle = lifecycle
        if let positionSeconds { playbackPosition = .init(seconds: positionSeconds, duration: playbackPosition.duration) }
        emit(.lifecycle(lifecycle), generation: generation)
    }
    func emitSeekCompleted(positionSeconds: Double, generation: UInt64? = nil) {
        playbackPosition = .init(seconds: positionSeconds, duration: playbackPosition.duration)
        emit(.seekCompleted(positionSeconds: positionSeconds), generation: generation)
    }
    func emitSubtitleSelectionChange(id: String?, generation: UInt64? = nil) {
        currentSubtitleTrackID = id
        emit(.subtitleSelectionChanged, generation: generation)
    }
    func emitStopped(generation: UInt64? = nil) { emit(.stopped, generation: generation) }
    private func emit(_ event: PlaybackRuntimeObservation.Event, generation: UInt64?) {
        onPlaybackObservation?(PlaybackRuntimeObservation(generation: generation ?? observationGeneration, event: event))
    }

    func waitUntilOpened() async throws { _ = await waitUntil { self.openReturnCount > 0 }; #expect(openReturnCount == 1) }
    func waitUntilConfigured() async throws {
        _ = await waitUntil { self.formatApplicationCount + self.sourceFormatApplicationCount > 0 }
        #expect(openReturnCount == 1 && formatApplicationCount + sourceFormatApplicationCount == 1)
    }
    func waitUntilCurrentMediaIs(_ request: PlaybackLaunchRequest, replacing previousSessionID: String?) async throws {
        _ = await waitUntil { self.currentLaunchRequest == request && self.activeSessionID != nil && self.activeSessionID != previousSessionID }
        #expect(currentLaunchRequest == request && activeSessionID != nil && activeSessionID != previousSessionID)
    }
    func waitUntilConfigurationCountIs(_ count: Int) async throws {
        _ = await waitUntil { self.formatApplicationCount + self.sourceFormatApplicationCount >= count }
        #expect(formatApplicationCount + sourceFormatApplicationCount == count)
    }
    func waitUntilFormatApplicationIsSuspended() async throws {
        _ = await waitUntil { self.suspendedFormatContinuation != nil }
        #expect(suspendedFormatContinuation != nil)
    }
    func waitUntilOpenIsSuspended() async throws {
        _ = await waitUntil { self.suspendedOpenContinuation != nil }
        #expect(suspendedOpenContinuation != nil)
    }
    func waitUntilSuspendedOpenFinished() async throws {
        _ = await waitUntil { self.suspendedOpenFinishedCount > 0 }
        #expect(suspendedOpenFinishedCount == 1)
    }
    func waitUntilCurrentRevisionIs(_ revision: String) async throws {
        let target = ContentRevision.remote(entityTag: revision, sizeInBytes: 1_024)
        _ = await waitUntil { self.currentLaunchRequest?.versionedIdentity?.contentRevision == target }
        #expect(currentLaunchRequest?.versionedIdentity?.contentRevision == target)
    }
    func waitUntilOpenCount(_ count: Int, issueIsCleared: Bool = false) async throws {
        let ok = await waitUntil { self.openCalls.count >= count && (!issueIsCleared || self.userVisibleIssue == nil) }
        if !ok { Issue.record("Runtime did not complete \(count) opens") }
    }
    func waitUntilFailedOpenCount(_ count: Int) async throws { _ = await waitUntil { self.failedOpenCount >= count }; #expect(failedOpenCount == count) }
    func waitUntilOpenReturnCount(_ count: Int) async throws { _ = await waitUntil { self.openReturnCount >= count }; #expect(openReturnCount == count) }
    func waitUntilIssue(_ issue: PlaybackUserVisibleIssue) async throws { _ = await waitUntil { self.userVisibleIssue == issue }; #expect(userVisibleIssue == issue) }
    func waitUntilIssueIsCleared() async throws { _ = await waitUntil { self.userVisibleIssue == nil }; #expect(userVisibleIssue == nil) }
}
