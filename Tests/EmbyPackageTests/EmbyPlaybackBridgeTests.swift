import Foundation
import MediaSource
import Playback
import Synchronization
import Testing
@testable import MediaServer

struct MediaServerPlaybackBridgeTests {
    @Test("launch requests carry server track choices for embedded, external, and disabled subtitles", arguments: [-1, 3, 7])
    func serverTrackChoicesReachLaunchRequest(subtitleIndex: Int) async throws {
        let item = EmbyFixture.movie(id: "movie", name: "Movie", resumeTicks: 50_000_000)
        let source = EmbyFixture.source(
            id: "source",
            streams: [
                EmbyFixture.stream(index: 3, kind: .subtitle, external: false),
                EmbyFixture.stream(index: 7, kind: .subtitle, external: true, deliveryURL: "/subtitle/7")
            ],
            defaults: MediaServerDefaultStreamIndexes(video: 0, audio: 2, subtitle: subtitleIndex)
        )
        let bridge = MediaServerPlaybackBridge(client: EmbyFixture.client(item: item, sources: [source]), server: EmbyFixture.bridgeServer)
        let request = try await bridge.request(for: MediaServerPlaybackSelection(item: item, mediaSourceID: source.id, startAction: .resume))
        let expectedSubtitle: SubtitleTrackSelectionPreference = switch subtitleIndex {
        case -1:
            .off
        case 7:
            .externalSource(id: "emby.subtitle.7")
        default:
            .track(id: "ffmpeg.subtitle.3")
        }
        #expect(request.initialTrackSelection == TrackSelectionPreference(audioTrackID: "2", subtitleTrack: expectedSubtitle))
        #expect(request.updating(metadata: nil).initialTrackSelection == request.initialTrackSelection)
    }

    @Test("a codec the server declares is left for the playback core to judge from the bytes")
    func declaredCodecDoesNotGatePlayback() async throws {
        let item = EmbyFixture.movie(id: "movie", name: "Movie")
        let source = EmbyFixture.source(id: "source", streams: [EmbyFixture.stream(index: 0, kind: .video, external: false, codec: "vc1")])
        let bridge = MediaServerPlaybackBridge(client: EmbyFixture.client(item: item, sources: [source]), server: EmbyFixture.bridgeServer)
        let request = try await bridge.request(for: MediaServerPlaybackSelection(item: item, mediaSourceID: source.id, startAction: .fromBeginning))
        #expect(request.url.host == "127.0.0.1")
        #expect(request.source.byteStreamHandle != nil)
    }

    @Test("playback requests use fresh server state and the selected direct-play source")
    func requestConstruction() async throws {
        let item = EmbyFixture.movie(id: "movie", name: "Movie", resumeTicks: 50_000_000)
        let firstSource = EmbyFixture.source(id: "source-1", container: "mp4")
        let selectedSource = EmbyFixture.source(id: "source-2", streams: [
            EmbyFixture.stream(index: 3, kind: .subtitle, external: false),
            EmbyFixture.stream(index: 17, kind: .subtitle, external: true, deliveryURL: "/subtitle/17")
        ])
        let bridge = MediaServerPlaybackBridge(client: EmbyFixture.client(item: item, sources: [firstSource, selectedSource], sessionID: "play-session"), server: EmbyFixture.bridgeServer)
        let resumed = try await bridge.request(for: MediaServerPlaybackSelection(item: item, mediaSourceID: selectedSource.id, startAction: .resume))
        let restarted = try await bridge.request(for: MediaServerPlaybackSelection(item: item, mediaSourceID: selectedSource.id, startAction: .fromBeginning))
        #expect(resumed.viewingStateAuthority == .mediaServer)
        #expect(resumed.startPositionSeconds == 5)
        #expect(restarted.startPositionSeconds == 0)
        #expect(resumed.url.scheme == "http")
        #expect(resumed.url.host == "127.0.0.1")
        #expect(resumed.source.byteStreamHandle != nil)
        #expect(resumed.url != selectedSource.directPlayURL)
        #expect(resumed.versionedIdentity == selectedSource.versionedIdentity)
        #expect(resumed.externalSubtitleSources.map(\.id) == ["emby.subtitle.17"])
        #expect(resumed.collectionOrigin == .standalone)
        #expect(resumed.externalSubtitleSources.map(\.url.host) == ["127.0.0.1"])
        #expect(resumed.externalSubtitleSources.allSatisfy { $0.byteStreamHandle != nil })
    }

    @Test("an external subtitle without a delivery URL is skipped instead of failing the request")
    func externalSubtitleWithoutDeliveryURLIsSkipped() async throws {
        let item = EmbyFixture.movie(id: "movie", name: "Movie")
        let source = EmbyFixture.source(id: "source", streams: [
            EmbyFixture.stream(index: 7, kind: .subtitle, external: true, deliveryURL: nil),
            EmbyFixture.stream(index: 9, kind: .subtitle, external: true, deliveryURL: "/subtitle/9")
        ])
        let bridge = MediaServerPlaybackBridge(client: EmbyFixture.client(item: item, sources: [source], sessionID: "play-session"), server: EmbyFixture.bridgeServer)
        let request = try await bridge.request(for: MediaServerPlaybackSelection(item: item, mediaSourceID: source.id, startAction: .fromBeginning))
        #expect(request.source.byteStreamHandle != nil)
        #expect(request.externalSubtitleSources.map(\.id) == ["emby.subtitle.9"])
    }

    @Test("prepared playback evidence preserves the requested action, fresh progress, and applied start")
    func preparedPlaybackEvidence() async throws {
        let item = EmbyFixture.movie(id: "movie", name: "Movie", resumeTicks: 50_000_000)
        let source = EmbyFixture.source(id: "source")
        let observations = Mutex<[MediaServerPreparedPlaybackEvidence]>([])
        let bridge = MediaServerPlaybackBridge(client: EmbyFixture.client(item: item, sources: [source], sessionID: "play-session"))
        await bridge.configure(server: EmbyFixture.bridgeServer, onPreparedPlayback: { observation in observations.withLock { $0.append(observation) } })
        _ = try await bridge.request(for: MediaServerPlaybackSelection(item: item, mediaSourceID: source.id, startAction: .resume))
        _ = try await bridge.request(for: MediaServerPlaybackSelection(item: item, mediaSourceID: source.id, startAction: .fromBeginning))
        let recorded = observations.withLock { $0 }
        #expect(recorded.map(\.requestedAction) == [.resume, .fromBeginning])
        #expect(recorded.map(\.freshServerProgressTicks) == [50_000_000, 50_000_000])
        #expect(recorded.map(\.appliedStartTicks) == [50_000_000, 0])
        #expect(recorded.map(\.itemID) == [item.metadata.id, item.metadata.id])
        #expect(recorded.map(\.mediaSourceID) == [source.id, source.id])
        #expect(recorded.map(\.playSessionID.rawValue) == ["play-session", "play-session"])
    }

    @Test("the reporter preserves callback order and maps runtime track IDs")
    func orderedReporting() async throws {
        let client = FakeMediaServerClient()
        let accepted = Mutex<[MediaServerAcceptedPlaybackReport]>([])
        let reporter = MediaServerPlaybackSessionReporter(
            client: client, server: EmbyFixture.bridgeServer, itemID: .init(rawValue: "movie"),
            mediaSourceID: .init(rawValue: "source"), playSessionID: .init(rawValue: "session"),
            externalSubtitleStreamIndexBySourceID: ["emby.subtitle.4": 4],
            onAcceptedReport: { report in accepted.withLock { $0.append(report) } }
        )
        reporter.playbackStarted(.init(positionSeconds: 1.25, isPaused: false, selectedAudioTrackID: "2", selectedSubtitleTrackID: "ffmpeg.subtitle.3"))
        reporter.playbackProgressed(.init(positionSeconds: 2, isPaused: true, selectedAudioTrackID: "2", selectedSubtitleTrackID: "external.subtitle.emby.subtitle.4.0"), reason: .subtitleTrackChange)
        reporter.playbackStopped(.init(positionSeconds: 3, isPaused: false, selectedAudioTrackID: nil, selectedSubtitleTrackID: nil))
        await reporter.waitForPendingReports()
        let reports = client.reports
        #expect(reports.map(\.event) == [.started, .progress, .stopped])
        #expect(reports.map(\.report.positionTicks) == [12_500_000, 20_000_000, 30_000_000])
        #expect(reports[0].report.audioStreamIndex == 2)
        #expect(reports[0].report.subtitleStreamIndex == 3)
        #expect(reports[1].report.subtitleStreamIndex == 4)
        #expect(reports[1].report.isPaused)
        #expect(reports[1].report.progressEvent == .subtitleTrackChange)
        #expect(reports[2].report.subtitleStreamIndex == -1)
        #expect(accepted.withLock { $0.map(\.event) } == [.started, .progress, .stopped])
        #expect(accepted.withLock { $0.map(\.serverID) } == [EmbyFixture.bridgeServer.id, EmbyFixture.bridgeServer.id, EmbyFixture.bridgeServer.id])
    }

    @Test("rejected reports never become accepted product evidence")
    func rejectedReportsAreNotEvidence() async {
        let client = FakeMediaServerClient(failingReportEvent: .progress)
        let accepted = Mutex<[MediaServerAcceptedPlaybackReport]>([])
        let reporter = MediaServerPlaybackSessionReporter(
            client: client, server: EmbyFixture.bridgeServer, itemID: .init(rawValue: "movie"),
            mediaSourceID: .init(rawValue: "source"), playSessionID: .init(rawValue: "session"),
            onAcceptedReport: { report in accepted.withLock { $0.append(report) } }
        )
        reporter.playbackProgressed(.init(positionSeconds: 2, isPaused: false, selectedAudioTrackID: nil, selectedSubtitleTrackID: nil), reason: .timeUpdate)
        await reporter.waitForPendingReports()
        #expect(client.reports.isEmpty)
        #expect(accepted.withLock { $0 }.isEmpty)
    }

    @Test("accepted playback evidence retains the ordered report positions")
    func acceptedReportSequence() {
        func report(_ event: MediaServerAcceptedPlaybackReport.Event, _ position: Int64) -> MediaServerAcceptedPlaybackReport {
            .init(event: event, serverID: EmbyFixture.bridgeServer.id, userID: EmbyFixture.bridgeServer.userID,
                  itemID: .init(rawValue: "movie"), mediaSourceID: .init(rawValue: "source"), playSessionID: .init(rawValue: "session"), positionTicks: position)
        }
        var evidence = MediaServerPlaybackEvidence(report: report(.started, 10_000_000))
        evidence.record(report(.progress, 20_000_000))
        evidence.record(report(.stopped, 30_000_000))
        #expect(evidence.acceptedReports.map(\.event) == [.started, .progress, .stopped])
        #expect(evidence.acceptedReports.map(\.positionTicks) == [10_000_000, 20_000_000, 30_000_000])
        #expect(evidence.latestPositionTicks == 30_000_000)
        #expect(evidence.totalAcceptedReportCount == 3)
        #expect(evidence.acceptedReportsWereTruncated == false)
    }

    @Test("the UUID queue stays inside one season")
    func seasonQueue() async throws {
        let episodes = (1...3).map {
            EmbyFixture.episode(id: "episode-\($0)", name: "Episode \($0)", seasonID: "season", seasonNumber: 1, episodeNumber: $0, resumeTicks: Int64($0) * 10_000_000, entityTag: "etag-\($0)")
        }
        let items = Dictionary(uniqueKeysWithValues: episodes.map { ($0.metadata.id, MediaServerLibraryItem.episode($0)) })
        let playback = Dictionary(uniqueKeysWithValues: episodes.enumerated().map { idx, ep in
            (ep.metadata.id, MediaServerPlaybackSession(id: .init(rawValue: "session-\(idx + 1)"), mediaSources: [EmbyFixture.source(id: "source")]))
        })
        let bridge = MediaServerPlaybackBridge(client: FakeMediaServerClient(itemByID: items, playbackByID: playback), server: EmbyFixture.bridgeServer)
        let initial = try await bridge.request(for: .init(episode: episodes[1], mediaSourceID: .init(rawValue: "source"), startAction: .resume, seasonEpisodes: episodes))
        let initialSnapshot = await bridge.queueSnapshot
        let next = await bridge.nextRequest()
        let end = await bridge.nextRequest()
        let selected = await bridge.request(for: initialSnapshot.entries[0].id)
        let selectedSnapshot = await bridge.queueSnapshot
        #expect(initial.collectionOrigin == .mediaServer)
        #expect(initialSnapshot.entries.count == 3)
        #expect(initialSnapshot.entries.map(\.isCurrent) == [false, true, false])
        #expect(next?.displayName == "Episode 3")
        #expect(end == nil)
        #expect(selected?.displayName == "Episode 1")
        #expect(selectedSnapshot.entries.map(\.isCurrent) == [true, false, false])
    }
}

enum FakeReportEvent: Equatable, Sendable {
    case started
    case progress
    case stopped
}

struct FakeReport: Equatable, Sendable {
    let event: FakeReportEvent
    let report: MediaServerPlaybackReport
}

final class FakeMediaServerClient: MediaServerClientProtocol, Sendable {
    private struct State: Sendable {
        var viewsCallCount = 0
        var itemQueries: [MediaServerItemQuery] = []
        var searchTerms: [String] = []
        var reports: [FakeReport] = []
    }

    private let state = Mutex(State())
    private let authenticatedServer: MediaServerAuthenticatedServer?
    private let authenticationError: (any Error & Sendable)?
    private let viewValues: [MediaServerLibraryView]
    private let itemValues: [MediaServerLibraryItem]
    private let resumeValues: [MediaServerLibraryItem]
    private let nextUpValues: [MediaServerLibraryItem]
    private let latestValues: [MediaServerItemID: [MediaServerLibraryItem]]
    private let itemByID: [MediaServerItemID: MediaServerLibraryItem]
    private let childrenByID: [MediaServerItemID: [MediaServerLibraryItem]]
    private let playbackByID: [MediaServerItemID: MediaServerPlaybackSession]
    private let failingReportEvent: FakeReportEvent?
    private let searchResponse: (@Sendable (String) async -> MediaServerItemPage)?
    private let beforeChildren: (@Sendable (MediaServerLibraryItem) async -> Void)?
    private let beforeItem: (@Sendable (MediaServerItemID) async -> Void)?

    init(
        authenticatedServer: MediaServerAuthenticatedServer? = nil,
        authenticationError: (any Error & Sendable)? = nil,
        views: [MediaServerLibraryView] = [],
        items: [MediaServerLibraryItem] = [],
        resume: [MediaServerLibraryItem] = [],
        nextUp: [MediaServerLibraryItem] = [],
        latest: [MediaServerItemID: [MediaServerLibraryItem]] = [:],
        itemByID: [MediaServerItemID: MediaServerLibraryItem] = [:],
        childrenByID: [MediaServerItemID: [MediaServerLibraryItem]] = [:],
        playbackByID: [MediaServerItemID: MediaServerPlaybackSession] = [:],
        failingReportEvent: FakeReportEvent? = nil,
        searchResponse: (@Sendable (String) async -> MediaServerItemPage)? = nil,
        beforeChildren: (@Sendable (MediaServerLibraryItem) async -> Void)? = nil,
        beforeItem: (@Sendable (MediaServerItemID) async -> Void)? = nil
    ) {
        self.authenticatedServer = authenticatedServer
        self.authenticationError = authenticationError
        viewValues = views
        itemValues = items
        resumeValues = resume
        nextUpValues = nextUp
        latestValues = latest
        self.itemByID = itemByID
        self.childrenByID = childrenByID
        self.playbackByID = playbackByID
        self.failingReportEvent = failingReportEvent
        self.searchResponse = searchResponse
        self.beforeChildren = beforeChildren
        self.beforeItem = beforeItem
    }

    var viewsCallCount: Int { state.withLock(\.viewsCallCount) }
    var itemQueries: [MediaServerItemQuery] { state.withLock(\.itemQueries) }
    var searchTerms: [String] { state.withLock(\.searchTerms) }
    var reports: [FakeReport] { state.withLock(\.reports) }

    func authenticate(_ login: MediaServerLogin) async throws -> MediaServerAuthenticatedServer {
        if let authenticationError { throw authenticationError }
        return authenticatedServer ?? EmbyFixture.server
    }

    func views(on server: MediaServerAuthenticatedServer) async throws -> [MediaServerLibraryView] {
        state.withLock { $0.viewsCallCount += 1 }
        return viewValues
    }

    func items(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        state.withLock { $0.itemQueries.append(query) }
        return .init(items: itemValues, totalRecordCount: itemValues.count)
    }

    func item(withID itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer) async throws -> MediaServerLibraryItem {
        await beforeItem?(itemID)
        guard let item = itemByID[itemID] else { throw MediaServerError.invalidResponse }
        return item
    }

    func children(of parent: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        await beforeChildren?(parent)
        let items = childrenByID[parent.metadata.id] ?? []
        return .init(items: items, totalRecordCount: items.count)
    }

    func resumeItems(on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        .init(items: resumeValues, totalRecordCount: resumeValues.count)
    }

    func latestItems(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, limit: Int?) async throws -> [MediaServerLibraryItem] {
        latestValues[viewID] ?? []
    }

    func nextUp(on server: MediaServerAuthenticatedServer, seriesID: MediaServerItemID?, startIndex: Int?, limit: Int?) async throws -> MediaServerItemPage {
        .init(items: nextUpValues, totalRecordCount: nextUpValues.count)
    }

    func search(_ searchTerm: String, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        state.withLock { $0.searchTerms.append(searchTerm) }
        if let searchResponse { return await searchResponse(searchTerm) }
        return .init(items: itemValues, totalRecordCount: itemValues.count)
    }

    func specialFeatures(for itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer) async throws -> [MediaServerLibraryItem] { [] }
    func similarItems(to itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer, limit: Int?) async throws -> MediaServerItemPage { .init(items: [], totalRecordCount: 0) }
    func imageURL(for itemID: MediaServerItemID, type: MediaServerImageType, tag: MediaServerImageTag?, size: MediaServerImageSize?, on server: MediaServerAuthenticatedServer) throws -> URL {
        EmbyFixture.url("http://example.test/image")
    }

    func playbackInfo(for item: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer) async throws -> MediaServerPlaybackSession {
        guard let playback = playbackByID[item.metadata.id] else { throw MediaServerError.directPlayUnavailable(item.metadata.id) }
        return playback
    }

    func externalSubtitleURL(for stream: MediaServerMediaStream, on server: MediaServerAuthenticatedServer) throws -> URL {
        guard let deliveryURL = stream.deliveryURL else { throw MediaServerError.externalSubtitleUnavailable(stream.index) }
        return EmbyFixture.url("http://example.test/emby\(deliveryURL)?api_key=token")
    }

    func sendPlayingStarted(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try record(.started, report) }
    func sendProgress(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try record(.progress, report) }
    func sendStopped(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try record(.stopped, report) }

    private func record(_ event: FakeReportEvent, _ report: MediaServerPlaybackReport) throws {
        if failingReportEvent == event { throw MediaServerError.httpStatus(500) }
        state.withLock { $0.reports.append(.init(event: event, report: report)) }
    }
}

final class InMemoryMediaServerStore: MediaServerServerStoring, Sendable {
    private let value: Mutex<MediaServerAuthenticatedServer?>
    private let saveError: (any Error & Sendable)?

    init(server: MediaServerAuthenticatedServer? = nil, saveError: (any Error & Sendable)? = nil) {
        value = Mutex(server)
        self.saveError = saveError
    }

    var savedServer: MediaServerAuthenticatedServer? { value.withLock { $0 } }
    func loadServer() throws -> MediaServerAuthenticatedServer? { value.withLock { $0 } }
    func saveServer(_ server: MediaServerAuthenticatedServer) throws {
        if let saveError { throw saveError }
        value.withLock { $0 = server }
    }
    func deleteServer() throws { value.withLock { $0 = nil } }
}

enum EmbyFixture {
    static let server = MediaServerAuthenticatedServer(
        id: .init(rawValue: "server"), name: "Server", baseAddress: url("http://example.test:8096"), accessToken: "token", userID: .init(rawValue: "user")
    )
    static let bridgeServer = MediaServerAuthenticatedServer(
        id: .init(rawValue: "server"), name: "Server", baseAddress: url("http://example.test"), accessToken: "token", userID: .init(rawValue: "user")
    )

    static func url(_ raw: String) -> URL {
        guard let resolved = URL(string: raw) else { preconditionFailure("Invalid test URL: \(raw)") }
        return resolved
    }

    @MainActor
    static func session(client: any MediaServerClientProtocol, server: MediaServerAuthenticatedServer = server) -> MediaServerSessionViewModel {
        MediaServerSessionViewModel(client: client, store: InMemoryMediaServerStore(server: server))
    }

    static func client(item: MediaServerLibraryItem, sources: [MediaServerMediaSource], sessionID: String = "session") -> FakeMediaServerClient {
        FakeMediaServerClient(itemByID: [item.metadata.id: item], playbackByID: [item.metadata.id: .init(id: .init(rawValue: sessionID), mediaSources: sources)])
    }

    static func movie(id: String, name: String? = nil, resumeTicks: Int64 = 0, mediaSourceID: String? = nil) -> MediaServerLibraryItem {
        .movie(.init(metadata: metadata(id: id, name: name, resumeTicks: resumeTicks, mediaSourceID: mediaSourceID)))
    }

    static func series(id: String) -> MediaServerLibraryItem { .series(.init(metadata: metadata(id: id))) }
    static func boxSet(id: String) -> MediaServerLibraryItem { .boxSet(.init(metadata: metadata(id: id))) }

    static func season(id: String, name: String? = nil, seriesID: String = "series", indexNumber: Int? = 1) -> MediaServerSeason {
        .init(metadata: metadata(id: id, name: name), seriesID: .init(rawValue: seriesID), indexNumber: indexNumber)
    }

    static func episode(
        id: String, name: String? = nil, seriesID: String = "series", seasonID: String? = "season-1",
        seasonNumber: Int? = 1, episodeNumber: Int? = nil, resumeTicks: Int64 = 0, mediaSourceID: String? = nil, entityTag: String? = nil
    ) -> MediaServerEpisode {
        .init(
            metadata: metadata(id: id, name: name, resumeTicks: resumeTicks, mediaSourceID: mediaSourceID, entityTag: entityTag),
            seriesID: .init(rawValue: seriesID),
            seasonID: seasonID.map(MediaServerItemID.init(rawValue:)),
            seasonNumber: seasonNumber,
            episodeNumber: episodeNumber
        )
    }

    static func metadata(
        id: String, name: String? = nil, resumeTicks: Int64 = 0, mediaSourceID: String? = nil, entityTag: String? = nil, runTimeTicks: Int64? = 900_000_000, sizeInBytes: Int64? = 1_000
    ) -> MediaServerItemMetadata {
        .init(
            id: .init(rawValue: id), name: name ?? id, imageTags: .init(), overview: nil, runTimeTicks: runTimeTicks,
            userData: .init(playbackPositionTicks: resumeTicks, played: false, unplayedItemCount: nil),
            entityTag: entityTag ?? "etag-\(id)", sizeInBytes: sizeInBytes,
            mediaSources: mediaSourceID.map { [.init(id: .init(rawValue: $0), displayName: "Version", container: "mkv", mediaStreams: [])] } ?? []
        )
    }

    static func source(
        id: String, itemID: String = "movie", container: String = "mkv", streams: [MediaServerMediaStream] = [],
        defaults: MediaServerDefaultStreamIndexes = .init(video: 0, audio: 1, subtitle: nil)
    ) -> MediaServerMediaSource {
        .init(
            id: .init(rawValue: id), displayName: id, container: container, sizeInBytes: 1_000, mediaStreams: streams,
            defaultStreamIndexes: defaults, directPlayURL: url("http://example.test/video/\(id).\(container)"),
            versionedIdentity: .emby(serverID: "server", itemID: itemID, mediaSourceID: id, itemEntityTag: "etag-\(itemID)", sizeInBytes: 1_000, runTimeTicks: 900_000_000)
        )
    }

    static func stream(index: Int, kind: MediaServerMediaStreamKind, external: Bool, deliveryURL: String? = nil, codec: String = "srt") -> MediaServerMediaStream {
        .init(index: index, kind: kind, codec: codec, language: "eng", displayTitle: "English", channels: nil, isDefault: false, isForced: false, isExternal: external, deliveryURL: deliveryURL)
    }
}
