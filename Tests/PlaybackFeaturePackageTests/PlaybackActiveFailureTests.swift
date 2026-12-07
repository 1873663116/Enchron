import Foundation
import MediaSource
@testable @_spi(Testing) import Playback
import PlaybackCore
import Testing

@MainActor
struct PlaybackActiveFailureTests {
    @Test("terminal lifecycle publishes failure, emits observation, retains active diagnosis, and delegates resume healing")
    func terminalLifecycleFailureAndRecovery() async throws {
        let c1 = PlaybackCoreController()
        let r1 = PlaybackRuntime(controller: c1)
        let req1 = try Self.localRequest("undiagnosed-failure.mkv")
        r1.prepareForPlayback(req1)
        var events: [PlaybackRuntimeObservation.Event] = []
        r1.onPlaybackObservation = { events.append($0.event) }
        c1.onStatusChange?(.playing)
        c1.onStatusChange?(.failed("No structured failure context"))
        #expect(r1.productLifecycle == .failed && r1.userVisibleIssue == .playbackFailed)
        #expect(events.contains(.lifecycle(.playing)) && events.contains(.lifecycle(.failed)))
        var recoveryRequests = 0
        r1.onResumeHealingRequired = { recoveryRequests += 1; return true }
        r1.resume()
        await Task.yield()
        #expect(recoveryRequests == 1 && r1.userVisibleIssue == .playbackFailed)
        await r1.leavePlaybackAndWait(reason: .backButton)

        let c2 = PlaybackCoreController()
        let r2 = PlaybackRuntime(controller: c2)
        let req2 = try Self.localRequest("specific-failure.mkv")
        r2.prepareForPlayback(req2)
        let failure = PlaybackActiveFailure(
            cause: .connectionInterrupted, causalPosition: .init(seconds: 19, duration: 120),
            runtimeGeneration: r2.observationGeneration, requestID: req2.id, mediaSessionID: "specific-session"
        )
        r2.setUserVisibleIssue(.activePlaybackFailure(failure))
        c2.onStatusChange?(.failed("Duplicate terminal callback"))
        #expect(r2.userVisibleIssue == .activePlaybackFailure(failure))
        await r2.leavePlaybackAndWait(reason: .backButton)
    }

    @Test("external URL, HTTP, Cocoa, and POSIX boundaries map to MediaSourceReadFailure")
    func externalBoundariesMapToReadFailure() {
        #expect(MediaSourceReadFailure(classifying: URLError(.networkConnectionLost)) == .transportInterrupted)
        #expect(MediaSourceReadFailure(httpStatusCode: 503) == .transportInterrupted)
        #expect(MediaSourceReadFailure(classifying: POSIXError(.ECONNRESET)) == .transportInterrupted)

        #expect(MediaSourceReadFailure(classifying: URLError(.fileDoesNotExist)) == .resourceMissing)
        #expect(MediaSourceReadFailure(httpStatusCode: 404) == .resourceMissing)
        #expect(MediaSourceReadFailure(classifying: CocoaError(.fileReadNoSuchFile)) == .resourceMissing)
        #expect(MediaSourceReadFailure(classifying: NSError(domain: "test.wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOENT)])) == .resourceMissing)

        #expect(MediaSourceReadFailure(classifying: URLError(.noPermissionsToReadFile)) == .accessDenied)
        #expect(MediaSourceReadFailure(httpStatusCode: 403) == .accessDenied)
        #expect(MediaSourceReadFailure(classifying: CocoaError(.fileReadNoPermission)) == .accessDenied)
        #expect(MediaSourceReadFailure(classifying: POSIXError(.EACCES)) == .accessDenied)

        #expect(MediaSourceReadFailure(classifying: URLError(.cannotDecodeContentData)) == .invalidData)
        #expect(MediaSourceReadFailure(httpStatusCode: 416) == .invalidData)
        #expect(MediaSourceReadFailure(classifying: CocoaError(.fileReadCorruptFile)) == .invalidData)
        #expect(MediaSourceReadFailure(classifying: POSIXError(.EBADMSG)) == .invalidData)

        #expect(MediaSourceReadFailure(classifying: URLError(.cancelled)) == nil)
        #expect(MediaSourceReadFailure(httpStatusCode: 418) == nil)
        #expect(MediaSourceReadFailure(classifying: POSIXError(.EIO)) == nil)
    }

    @Test("Runtime maps only causal source and Core failure facts")
    func runtimeMapsOnlyCausalSourceAndCoreFacts() {
        let cases: [(MediaSourceReadFailure?, PlaybackCoreActiveFailureContext?, PlaybackActiveFailure.Cause?)] = [
            (.transportInterrupted, .sourceRead(nil), .connectionInterrupted),
            (.resourceMissing, .sourceRead(nil), .sourceFileMissing),
            (.accessDenied, .sourceRead(nil), .sourceAccessDenied),
            (.invalidData, .sourceRead(nil), .mediaDataCorrupt),
            (nil, .sourceRead(.connectionInterrupted), .connectionInterrupted),
            (nil, .sourceRead(.sourceFileMissing), .sourceFileMissing),
            (nil, .sourceRead(.sourceAccessDenied), .sourceAccessDenied),
            (nil, .decoder(.mediaDataCorrupt), .mediaDataCorrupt),
            (nil, .decoder(.rendererRequiresFlush), .rendererRequiresFlush),
            (nil, .decoder(.mediaServicesReset), .mediaServicesReset),
            (nil, .decoder(.rendererFailed), .rendererFailed),
            (nil, nil, nil),
            (.transportInterrupted, nil, nil)
        ]
        for (source, core, expected) in cases {
            #expect(PlaybackRuntime.activeFailureCause(sourceFailure: source, coreContext: core) == expected)
        }
    }

    @Test("Retry uses causal position and choices, retains failure until usable, rejects stale, and clears on close")
    func activeFailureRetryLifecycle() async throws {
        let (r1, c1, s1) = Self.harness("retry")
        defer { UserDefaults.standard.removePersistentDomain(forName: s1) }
        var enteredModes: [PersistedPlaybackMode] = []
        c1.onPlaybackModeEntryStarted = { mode, _ in enteredModes.append(mode); return mode }
        let reqA = Self.request(named: "movie-a")
        c1.beginPlayback(reqA)
        try await r1.waitUntilOpenCount(1)
        let format = MediaFormat(projection: .equirectangular180, stereoLayout: .sideBySide)
        try await c1.applyFormat(projection: .equirectangular180, stereo: .sideBySide)
        c1.savePlaybackMode(.panorama)
        try await c1.selectAudioTrack(r1.availableAudioTracks[1])
        try await c1.selectSubtitleTrack(r1.availableSubtitleTracks[1])
        let f1 = r1.emitActiveFailure(cause: .connectionInterrupted, positionSeconds: 137.25)
        r1.suspendOpen(number: 2)
        c1.retryPlayback()
        try await r1.waitUntilOpenIsSuspended()
        #expect(r1.userVisibleIssue == .activePlaybackFailure(f1) && c1.pendingResumeDecision == nil)
        r1.resumeSuspendedOpen()
        try await r1.waitUntilOpenCount(2, issueIsCleared: true)
        let retry = try #require(r1.openCalls.last)
        #expect(retry.request == reqA && retry.startTimeSeconds == 137.25 && retry.initialFormat == format)
        #expect(enteredModes.last == .panorama && r1.currentAudioTrackID == r1.availableAudioTracks[1].id && r1.currentSubtitleTrackID == r1.availableSubtitleTracks[1].id)
        #expect(c1.resumePromptPresentationCount == 0)

        let (r2, c2, s2) = Self.harness("replacement")
        defer { UserDefaults.standard.removePersistentDomain(forName: s2) }
        c2.beginPlayback(reqA)
        try await r2.waitUntilOpenCount(1)
        let f2 = r2.emitActiveFailure(cause: .sourceFileMissing, positionSeconds: 61)
        r2.failOpen(number: 2)
        c2.retryPlayback()
        try await r2.waitUntilFailedOpenCount(1)
        #expect(r2.userVisibleIssue == .activePlaybackFailure(f2))
        r2.allowOpen(number: 2)
        c2.retryPlayback()
        try await r2.waitUntilOpenCount(3, issueIsCleared: true)
        #expect(r2.openCalls.last?.startTimeSeconds == 61)

        let (r3, c3, s3) = Self.harness("usable")
        defer { UserDefaults.standard.removePersistentDomain(forName: s3) }
        c3.beginPlayback(reqA)
        try await r3.waitUntilOpenCount(1)
        let f3 = r3.emitActiveFailure(cause: .connectionInterrupted, positionSeconds: 73)
        r3.keepOpenLoading(number: 2)
        c3.retryPlayback()
        try await r3.waitUntilOpenReturnCount(2)
        #expect(r3.userVisibleIssue == .activePlaybackFailure(f3))
        r3.makeCurrentSessionReady()
        try await r3.waitUntilIssueIsCleared()
        #expect(r3.currentLaunchRequest?.displayName == "movie-a.mkv")

        let (r4, c4, s4) = Self.harness("stale")
        defer { UserDefaults.standard.removePersistentDomain(forName: s4) }
        let reqB = Self.request(named: "movie-b")
        c4.beginPlayback(reqA)
        try await r4.waitUntilOpenCount(1)
        r4.emitActiveFailure(cause: .mediaDataCorrupt, positionSeconds: 88)
        r4.suspendOpen(number: 2)
        c4.retryPlayback()
        try await r4.waitUntilOpenIsSuspended()
        c4.beginPlayback(reqB)
        try await r4.waitUntilOpenCount(3, issueIsCleared: true)
        r4.resumeSuspendedOpen()
        try await r4.waitUntilSuspendedOpenFinished()
        #expect(r4.currentLaunchRequest == reqB && r4.userVisibleIssue == nil)
        let openCount = r4.openCalls.count
        let staleFailure = PlaybackActiveFailure(cause: .sourceAccessDenied, causalPosition: .init(seconds: 12, duration: 600), runtimeGeneration: 1, requestID: reqA.id, mediaSessionID: "session-1")
        r4.userVisibleIssue = .activePlaybackFailure(staleFailure)
        r4.emit(staleFailure, observationGeneration: 1)
        c4.retryPlayback()
        await Task.yield()
        #expect(r4.openCalls.count == openCount && r4.currentLaunchRequest == reqB)

        let (r5, c5, s5) = Self.harness("close")
        defer { UserDefaults.standard.removePersistentDomain(forName: s5) }
        c5.beginPlayback(reqA)
        try await r5.waitUntilOpenCount(1)
        r5.emitActiveFailure(cause: .sourceAccessDenied, positionSeconds: 24)
        c5.stopPlayback(reason: .backButton)
        c5.retryPlayback()
        await Task.yield()
        #expect(r5.userVisibleIssue == nil && r5.currentLaunchRequest == nil && r5.stopCount == 2 && r5.openCalls.count == 1)
    }

    @Test("Request resolution errors, retries, close, timeout, and classification")
    func requestResolutionRecoveryAndTimeout() async throws {
        let (r1, c1, s1) = Self.harness("req-err")
        defer { UserDefaults.standard.removePersistentDomain(forName: s1) }
        c1.requestPlayback { throw URLError(.cannotConnectToHost) }
        try await r1.waitUntilIssue(.connectionFailed)
        #expect(r1.userVisibleIssue?.allowedActions == [.retry, .close] && r1.openCalls.isEmpty)

        let (r2, c2, s2) = Self.harness("req-retry")
        defer { UserDefaults.standard.removePersistentDomain(forName: s2) }
        let req = Self.request(named: "movie-a")
        var attempts2 = 0
        c2.requestPlayback { attempts2 += 1; if attempts2 == 1 { throw URLError(.notConnectedToInternet) }; return req }
        try await r2.waitUntilIssue(.connectionFailed)
        c2.retryPlayback()
        try await r2.waitUntilOpenCount(1, issueIsCleared: true)
        #expect(attempts2 == 2 && r2.openCalls.last?.request == req)

        let (r3, c3, s3) = Self.harness("req-close")
        defer { UserDefaults.standard.removePersistentDomain(forName: s3) }
        var attempts3 = 0
        c3.requestPlayback { attempts3 += 1; throw URLError(.timedOut) }
        try await r3.waitUntilIssue(.connectionFailed)
        c3.stopPlayback(reason: .backButton)
        c3.retryPlayback()
        await Task.yield()
        #expect(attempts3 == 1 && r3.userVisibleIssue == nil && r3.openCalls.isEmpty)

        let (r4, c4, s4) = Self.harness("req-timeout", timeout: .milliseconds(200))
        defer { UserDefaults.standard.removePersistentDomain(forName: s4) }
        c4.requestPlayback { try await Task.sleep(for: .seconds(60)); return req }
        #expect(c4.isResolvingPlaybackRequest)
        try await r4.waitUntilIssue(.connectionFailed)
        #expect(await waitUntil { !c4.isResolvingPlaybackRequest } && r4.openCalls.isEmpty)

        let (r5, c5, s5) = Self.harness("req-timeout-retry", timeout: .milliseconds(200))
        defer { UserDefaults.standard.removePersistentDomain(forName: s5) }
        var attempts5 = 0
        c5.requestPlayback { attempts5 += 1; if attempts5 == 1 { try await Task.sleep(for: .seconds(60)) }; return req }
        try await r5.waitUntilIssue(.connectionFailed)
        c5.retryPlayback()
        try await r5.waitUntilOpenCount(1, issueIsCleared: true)
        #expect(attempts5 == 2 && r5.openCalls.last?.request == req)

        #expect(PlaybackLaunchCoordinator.requestResolutionIssue(for: URLError(.networkConnectionLost)) == .connectionFailed)
        #expect(PlaybackLaunchCoordinator.requestResolutionIssue(for: NSError(domain: NSURLErrorDomain, code: -1009)) == .connectionFailed)
        #expect(PlaybackLaunchCoordinator.requestResolutionIssue(for: CocoaError(.coderInvalidValue)) == .mediaRequestFailed)
    }

    private static func harness(_ tag: String, timeout: Duration = .seconds(15)) -> (StubPlaybackRuntime, PlaybackLaunchCoordinator, String) {
        let suite = "app.enchron.tests.active-failure-\(tag).\(UUID().uuidString)"
        let runtime = StubPlaybackRuntime(
            audioTracks: [.init(id: "1", languageCode: "en", displayName: "English", isDefault: true), .init(id: "2", languageCode: "ja", displayName: "Japanese")],
            subtitleTracks: [.init(id: "subtitle-default", languageCode: "en", displayName: "English", isDefault: true), .init(id: "subtitle-selected", languageCode: "ja", displayName: "Japanese")],
            emitStoppedOnStop: false, resetTracksOnOpen: true
        )
        let coordinator = PlaybackLaunchCoordinator(
            playbackRuntime: runtime, mediaStateSuiteName: suite,
            preferencesProvider: StubPlaybackPreferences(resumePolicy: .askEveryTime),
            requestResolutionTimeout: timeout
        )
        return (runtime, coordinator, suite)
    }

    private static func request(named name: String) -> PlaybackLaunchRequest {
        PlaybackLaunchRequest(url: URL(fileURLWithPath: "/tests/\(name).mkv"), displayName: "\(name).mkv")
    }

    private static func localRequest(_ name: String) throws -> PlaybackLaunchRequest {
        PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: URL(fileURLWithPath: "/tests/\(name)")), displayName: name)
    }
}
