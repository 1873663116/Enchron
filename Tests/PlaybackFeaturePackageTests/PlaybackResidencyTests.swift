import Foundation
import MediaSource
import PlaybackCore
import Testing

@testable import Playback

@MainActor
@Suite("Playback residency", .serialized)
struct PlaybackResidencyTests {
    @Test("remote playback exits and reopens through a fresh stream while old requests remain retained")
    func remotePlaybackReopensAfterExit() async throws {
        let fixture = try Self.audioFixture("residency-remote-reopen")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = ReopenByteSource(payload: try Data(contentsOf: fixture))
        let runtime = Self.makeRuntime()
        let firstHandle = try await MediaByteStreamServer().register(source: source, filename: "first.wav")
        let first = PlaybackLaunchRequest(source: PlaybackAddress(byteStreamHandle: firstHandle), displayName: "first")
        try await runtime.open(first)
        let firstSession = runtime.activeSessionID
        #expect(firstSession != nil)
        await runtime.leavePlaybackAndWait(reason: .backButton)
        #expect(runtime.residency == .browsing)

        let nextHandle = try await MediaByteStreamServer().register(source: source, filename: "next.wav")
        let next = PlaybackLaunchRequest(source: PlaybackAddress(byteStreamHandle: nextHandle), displayName: "next")
        firstHandle.release()
        try await runtime.open(next)
        #expect(runtime.residency == .playing(host: .window) && runtime.activeSessionID != nil && runtime.activeSessionID != firstSession && runtime.userVisibleIssue == nil)
        await runtime.leavePlaybackAndWait(reason: .backButton)
        withExtendedLifetime(first) {}
    }

    @Test("leaving playback lands in browsing with no session behind it")
    func leavingPlaybackReachesBrowsingWithNoSession() async throws {
        let fixture = try Self.audioFixture("residency-leave")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let runtime = Self.makeRuntime()
        try await runtime.open(try Self.request(for: fixture))
        #expect(runtime.residency == .playing(host: .window))
        await runtime.leavePlaybackAndWait(reason: .backButton)
        #expect(runtime.residency == .browsing && runtime.liveTechnicalSessionCount == 0 && runtime.retiringTechnicalSessionCount == 0 && runtime.activeSessionID == nil)
        try await runtime.open(try Self.request(for: fixture))
        #expect(runtime.residency == .playing(host: .window) && runtime.activeSessionID != nil)
        await runtime.leavePlaybackAndWait(reason: .backButton)
    }

    @Test("a close that cannot finish overruns its budget and releases the next open")
    func aCloseThatCannotFinishOverrunsAndReleasesTheNextOpen() async throws {
        let fixture = try Self.audioFixture("residency-overrun")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let audioSession = StubAudioSession(stallsDeactivation: true)
        defer { audioSession.finishDeactivation() }
        let runtime = Self.makeRuntime(session: audioSession)
        try await runtime.open(try Self.request(for: fixture))
        #expect(runtime.residency == .playing(host: .window))
        let trace = TraceRecorder(); trace.install(); defer { trace.uninstall() }

        let leftAt = ContinuousClock.now
        runtime.leavePlayback(reason: .backButton)
        #expect(await waitUntil { runtime.residency == .browsing })
        let elapsed = ContinuousClock.now - leftAt
        #expect(elapsed >= PlaybackCloseBudget.deadline && elapsed <= .milliseconds(1_500))
        #expect(trace.events.contains { $0.contains("runtime.close.overran") })

        var finished = false
        let nextOpen = Task { @MainActor in
            try? await runtime.open(try Self.request(for: fixture))
            finished = true
        }
        #expect(await waitUntil(timeout: .seconds(5)) { finished })
        #expect(runtime.activeSessionID != nil && runtime.residency == .playing(host: .window))
        audioSession.finishDeactivation()
        _ = await nextOpen.value
        await runtime.leavePlaybackAndWait(reason: .backButton)
    }

    @Test("stalled driver close is abandoned on budget overrun and late settle cannot deactivate next audio")
    func stalledDriverCloseAbandonAndLateSettle() async throws {
        let fixture = try Self.audioFixture("residency-driver")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let d1 = StalledCloseMediaSessionDriver(); defer { d1.releaseClose() }
        let r1 = PlaybackRuntime(openingDriver: d1, audioSessionLifecycle: PlaybackAudioSessionLifecycle(session: StubAudioSession()))
        try await r1.open(try Self.request(for: fixture))
        let t1 = TraceRecorder(); t1.install(); defer { t1.uninstall() }
        r1.leavePlayback(reason: .backButton)
        #expect(await waitUntil { r1.residency == .browsing })
        #expect(d1.abandonCount == 1 && d1.closeIsStalled)
        #expect(t1.events.contains { $0.contains("abandonedDrivers=1") } && t1.events.contains { $0.contains("controller.close.abandoned") })
        d1.releaseClose()
        try await r1.open(try Self.request(for: fixture))
        #expect(r1.residency == .playing(host: .window) && r1.activeSessionID != nil)
        await r1.leavePlaybackAndWait(reason: .backButton)

        let d2 = StalledCloseMediaSessionDriver(); defer { d2.releaseClose() }
        let audio = StubAudioSession()
        let r2 = PlaybackRuntime(openingDriver: d2, audioSessionLifecycle: PlaybackAudioSessionLifecycle(session: audio))
        let t2 = TraceRecorder(); t2.install(); defer { t2.uninstall() }
        try await r2.open(try Self.request(for: fixture))
        r2.leavePlayback(reason: .backButton)
        #expect(await waitUntil { r2.residency == .browsing })
        try await r2.open(try Self.request(for: fixture))
        let nextID = r2.activeSessionID
        let deactivations = audio.deactivationCount
        d2.releaseClose()
        #expect(await waitUntil { t2.events.contains { $0.contains("runtime.close.lateSettled") } })
        #expect(audio.deactivationCount == deactivations && r2.activeSessionID == nextID)
        await r2.leavePlaybackAndWait(reason: .backButton)
    }

    @Test("replacement, failed open, and immersive host residency contracts")
    func replacementFailedOpenAndImmersiveContracts() async throws {
        let first = try Self.audioFixture("residency-replace-first")
        let second = try Self.audioFixture("residency-replace-second")
        let corrupt = try Self.corruptFixture("residency-failed-open")
        defer { [first, second, corrupt].forEach { try? FileManager.default.removeItem(at: $0) } }

        let r1 = Self.makeRuntime()
        try await r1.open(try Self.request(for: first))
        r1.stopForNextRequest(releasingSourceAccess: true)
        #expect(r1.residency == .playing(host: .window))
        let replacement = try Self.request(for: second)
        r1.prepareForPlayback(replacement)
        #expect(r1.residency == .playing(host: .window))
        try await r1.open(replacement)
        #expect(r1.residency == .playing(host: .window) && r1.activeSessionID != nil)
        r1.recordPlaybackHost(.immersiveSpace)
        #expect(r1.residency == .playing(host: .immersiveSpace))
        #expect(SpatialPlatformPlaybackWindowPolicy.pushedWindow(for: r1.residency) == .immersiveSpace)
        #expect(!SpatialPlatformPlayerWindowClosurePolicy.awaitsUserDismissalConfirmation(hasActivePlaybackRequest: r1.hasActivePlaybackRequest, playerWindowStateBeforeDisconnect: .closing))
        await r1.leavePlaybackAndWait(reason: .backButton)
        #expect(r1.residency == .browsing)

        let r2 = Self.makeRuntime()
        await #expect(throws: Error.self) { try await r2.open(try Self.request(for: corrupt)) }
        #expect(r2.residency == .playing(host: .window) && r2.hasActivePlaybackRequest && r2.activeSessionID == nil && r2.userVisibleIssue != nil)
        await r2.leavePlaybackAndWait(reason: .failure)
        #expect(r2.residency == .browsing && !r2.hasActivePlaybackRequest)
    }

    @Test("every leave reason lands in browsing", arguments: [PlaybackLeaveReason.backButton, .windowClosedByWearer, .failure])
    func leavingFromEveryReasonLandsInBrowsing(reason: PlaybackLeaveReason) async throws {
        let fixture = try Self.audioFixture("residency-reason-\(reason.rawValue)")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let runtime = Self.makeRuntime()
        try await runtime.open(try Self.request(for: fixture))
        #expect(runtime.residency == .playing(host: .window))
        await runtime.leavePlaybackAndWait(reason: reason)
        #expect(runtime.residency == .browsing && !runtime.hasActivePlaybackRequest)
    }

    @Test("delayed subtitle discovery starts playback early, honors off override, and protects next session leases")
    func delayedSubtitleDiscoveryContracts() async throws {
        let audio1 = try Self.audioFixture("subtitle-bg-1")
        let sub1 = audio1.deletingPathExtension().appendingPathExtension("srt")
        try Data("1\n00:00:00,000 --> 00:00:10,000\nReady subtitle\n".utf8).write(to: sub1)
        let audio2 = try Self.audioFixture("subtitle-bg-2")
        defer { [audio1, sub1, audio2].forEach { try? FileManager.default.removeItem(at: $0) } }

        let g1 = SubtitleDiscoveryGate()
        let r1 = Self.makeRuntime()
        var obs: [PlaybackRuntimeObservation.Event] = []
        r1.onPlaybackObservation = { obs.append($0.event) }
        try await r1.open(PlaybackLaunchRequest(
            source: try PlaybackAddress(localFileURL: audio1), displayName: "Movie",
            externalSubtitleDiscovery: ExternalSubtitleDiscovery { await g1.wait(); return [ResolvedExternalSubtitleSource(id: "delayed", url: sub1, displayName: "Movie.srt")] },
            initialTrackSelection: TrackSelectionPreference(subtitleTrack: .externalSource(id: "delayed"))
        ))
        #expect(await waitUntil { r1.productLifecycle == .playing } && r1.currentSubtitleTrackID == nil)
        #expect(await waitUntil { g1.waiting } && r1.availableSubtitleTracks.isEmpty)
        g1.release()
        #expect(await waitUntil { r1.currentSubtitleTrackID == "external.subtitle.delayed.0" && obs.contains(.subtitleSelectionChanged) })
        #expect(r1.availableSubtitleTracks.map(\.id) == ["external.subtitle.delayed.0"] && r1.userVisibleIssue == nil)
        await r1.leavePlaybackAndWait(reason: .backButton)

        let g2 = SubtitleDiscoveryGate(); let c2 = AtomicCounter()
        let r2 = Self.makeRuntime()
        try await r2.open(PlaybackLaunchRequest(
            source: try PlaybackAddress(localFileURL: audio1), displayName: "Movie",
            externalSubtitleSources: [ResolvedExternalSubtitleSource(
                id: "broken", url: audio1.appendingPathExtension("missing.srt"), displayName: "Missing.srt", accessLease: MediaAccessLease { c2.increment() }
            )],
            externalSubtitleDiscovery: ExternalSubtitleDiscovery { await g2.wait(); return [ResolvedExternalSubtitleSource(id: "delayed", url: sub1, displayName: "Movie.srt")] },
            initialTrackSelection: TrackSelectionPreference(subtitleTrack: .externalSource(id: "delayed"))
        ))
        #expect(await waitUntil { g2.waiting })
        try await r2.selectSubtitleTrack(nil)
        g2.release()
        #expect(await waitUntil { r2.availableSubtitleTracks.map(\.id) == ["external.subtitle.delayed.0"] })
        #expect(r2.currentSubtitleTrackID == nil && r2.userVisibleIssue == nil && c2.value == 0)
        await r2.leavePlaybackAndWait(reason: .backButton)
        #expect(c2.value == 1)

        let g3 = SubtitleDiscoveryGate(); let c3 = AtomicCounter()
        let r3 = Self.makeRuntime()
        try await r3.open(PlaybackLaunchRequest(
            source: try PlaybackAddress(localFileURL: audio1), displayName: "Old",
            externalSubtitleDiscovery: ExternalSubtitleDiscovery {
                await g3.wait()
                return [ResolvedExternalSubtitleSource(id: "late", url: audio1.appendingPathExtension("srt"), displayName: "Old.srt", accessLease: MediaAccessLease { c3.increment() })]
            }
        ))
        #expect(await waitUntil { g3.waiting })
        await r3.leavePlaybackAndWait(reason: .backButton)
        try await r3.open(try Self.request(for: audio2))
        let nextSession = r3.activeSessionID
        g3.release()
        #expect(await waitUntil { c3.value == 1 })
        #expect(r3.currentLaunchRequest?.displayName == audio2.lastPathComponent && r3.activeSessionID == nextSession && r3.availableSubtitleTracks.isEmpty && r3.userVisibleIssue == nil)
        await r3.leavePlaybackAndWait(reason: .backButton)

        let g4 = SubtitleDiscoveryGate(); let c4 = AtomicCounter()
        let sharedSource = ResolvedExternalSubtitleSource(id: "shared", url: sub1, displayName: "Shared.srt", accessLease: MediaAccessLease { c4.increment() })
        let r4 = Self.makeRuntime()
        try await r4.open(PlaybackLaunchRequest(
            source: try PlaybackAddress(localFileURL: audio1), displayName: "Old",
            externalSubtitleDiscovery: ExternalSubtitleDiscovery { await g4.wait(); return [sharedSource] }
        ))
        #expect(await waitUntil { g4.waiting })
        await r4.leavePlaybackAndWait(reason: .backButton)
        try await r4.open(PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: audio2), displayName: "Next", externalSubtitleSources: [sharedSource]))
        #expect(await waitUntil { r4.availableSubtitleTracks.map(\.id) == ["external.subtitle.shared.0"] })
        g4.release()
        #expect(await waitUntil { g4.didReturn })
        await Task.yield()
        #expect(c4.value == 0 && r4.availableSubtitleTracks.map(\.id) == ["external.subtitle.shared.0"] && r4.currentLaunchRequest?.displayName == "Next")
        await r4.leavePlaybackAndWait(reason: .backButton)
        #expect(c4.value == 1)
    }

    @Test("failed request subtitles keep their loopback handles available for video recovery")
    func failedRequestSubtitleDoesNotBreakLoopbackRefresh() async throws {
        let audioPayload = makePCMWaveData()
        let subPayload = Data("broken subtitle without any cues".utf8)
        let audioHandle = try await MediaByteStreamServer().register(source: ReopenByteSource(payload: audioPayload), filename: "Movie.wav")
        let subHandle = try await MediaByteStreamServer().register(source: ReopenByteSource(payload: subPayload), filename: "Broken.srt")
        let driver = SubtitleCompletionDriver()
        let runtime = PlaybackRuntime(openingDriver: driver, audioSessionLifecycle: PlaybackAudioSessionLifecycle(session: StubAudioSession()))
        let request = PlaybackLaunchRequest(
            source: PlaybackAddress(byteStreamHandle: audioHandle), displayName: "Movie",
            externalSubtitleSources: [ResolvedExternalSubtitleSource(id: "broken", url: subHandle.url, displayName: "Broken.srt", byteStreamHandle: subHandle)]
        )
        try await runtime.open(request)
        #expect(await waitUntil { driver.failedSourceIDs.contains("broken") })
        #expect(runtime.userVisibleIssue == nil && runtime.availableSubtitleTracks.isEmpty)
        let refreshed = try #require(await request.refreshedLoopbackEndpoints())
        let (audioBytes, _) = try await URLSession.shared.data(from: refreshed.url)
        let (subBytes, _) = try await URLSession.shared.data(from: #require(refreshed.externalSubtitleSources.first).url)
        #expect(audioBytes == audioPayload && subBytes == subPayload && refreshed.externalSubtitleSources.map(\.id) == ["broken"])
        await runtime.leavePlaybackAndWait(reason: .backButton)
        refreshed.source.byteStreamHandle?.release()
        refreshed.externalSubtitleSources.forEach { $0.byteStreamHandle?.release() }
    }

    private static func makeRuntime(session: StubAudioSession = StubAudioSession()) -> PlaybackRuntime {
        PlaybackRuntime(controller: PlaybackCoreController(), audioSessionLifecycle: PlaybackAudioSessionLifecycle(session: session))
    }

    private static func request(for url: URL) throws -> PlaybackLaunchRequest {
        PlaybackLaunchRequest(source: try PlaybackAddress(localFileURL: url), displayName: url.lastPathComponent)
    }

    private static func corruptFixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name)-\(UUID().uuidString)").appendingPathExtension("wav")
        try Data(repeating: 0x41, count: 4_096).write(to: url, options: .atomic)
        return url
    }

    private static func audioFixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name)-\(UUID().uuidString)").appendingPathExtension("wav")
        try makePCMWaveData().write(to: url, options: .atomic)
        return url
    }
}

@MainActor
private final class StalledCloseMediaSessionDriver: PlaybackMediaSessionDriver {
    private(set) var abandonCount = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var isReleased = false
    var closeIsStalled: Bool { continuation != nil }
    override func close(clearSource: Bool) async {
        if !isReleased { await withCheckedContinuation { self.continuation = $0 } }
        await super.close(clearSource: clearSource)
    }
    override func abandon() { abandonCount += 1; super.abandon() }
    func releaseClose() { isReleased = true; continuation?.resume(); continuation = nil }
}

@MainActor
private final class StubAudioSession: PlaybackAudioSessionManaging {
    private(set) var deactivationCount = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var isFinished: Bool
    init(stallsDeactivation: Bool = false) { self.isFinished = !stallsDeactivation }
    func activateForMoviePlayback() async throws {}
    func deactivate() async throws {
        deactivationCount += 1
        guard !isFinished else { return }
        await withCheckedContinuation { self.continuation = $0 }
    }
    func finishDeactivation() { isFinished = true; continuation?.resume(); continuation = nil }
}

private final class TraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var events: [String] { lock.withLock { recorded } }
    func install() { PlaybackTrace.installSink { [weak self] e in self?.lock.withLock { self?.recorded.append(e) } } }
    func uninstall() { PlaybackTrace.installSink(nil) }
}

private final class ReopenByteSource: MediaByteRangeSource {
    let payload: Data
    init(payload: Data) { self.payload = payload }
    var byteStreamAttributes: MediaByteStreamAttributes { .init(contentLength: Int64(payload.count), supportsSeeking: true, isLive: false) }
    func read(in range: Range<Int64>) async throws -> MediaByteRangeRead {
        let lo = min(max(0, range.lowerBound), Int64(payload.count))
        let hi = min(max(lo, range.upperBound), Int64(payload.count))
        return .init(data: Data(payload[Int(lo)..<Int(hi)]), contentLength: Int64(payload.count), supportsSeeking: true)
    }
}

@MainActor
private final class SubtitleDiscoveryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var didReturn = false
    var waiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 }; didReturn = true }
    func release() { continuation?.resume(); continuation = nil }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

@MainActor
private final class SubtitleCompletionDriver: PlaybackMediaSessionDriver {
    private(set) var failedSourceIDs: Set<String> = []
    override func addExternalSubtitleSource(_ source: PlaybackExternalSubtitleSource) async throws -> [PlaybackSubtitleTrack] {
        do { return try await super.addExternalSubtitleSource(source) } catch { failedSourceIDs.insert(source.id); throw error }
    }
}
