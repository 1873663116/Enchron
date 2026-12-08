import CryptoKit
import Foundation
import MediaSource
import Playback
import Testing
@testable import MediaServer

@MainActor
struct EmbyViewModelTests {
    @Test("search normalizes terms and clears results for whitespace")
    func searchNormalizesAndClears() async {
        let client = FakeMediaServerClient(items: [EmbyFixture.movie(id: "match")])
        let viewModel = MediaServerSearchViewModel(client: client, session: EmbyFixture.session(client: client))
        viewModel.query = "  Matrix  "
        await viewModel.refresh()
        #expect(client.searchTerms == ["Matrix"])
        #expect(viewModel.results.map(\.metadata.name) == ["match"])
        viewModel.query = " \n "
        #expect(viewModel.hasQuery == false)
        #expect(viewModel.results.isEmpty)
        #expect(viewModel.isSearching == false)
    }

    @Test("returning to an unchanged search retains its results")
    func searchRetainsResults() async {
        let client = FakeMediaServerClient(items: [EmbyFixture.movie(id: "match")])
        let viewModel = MediaServerSearchViewModel(client: client, session: EmbyFixture.session(client: client))
        viewModel.query = "Matrix"
        await viewModel.refreshIfNeeded()
        await viewModel.refreshIfNeeded()
        #expect(client.searchTerms == ["Matrix"])
        #expect(viewModel.results.map(\.metadata.name) == ["match"])
        #expect(viewModel.isSearching == false)
    }

    @Test("late search responses cannot replace newer results or restore a cleared query", arguments: [false, true])
    func searchRejectsLateResponses(clearQuery: Bool) async {
        let gate = SearchResponseGate()
        let client = FakeMediaServerClient(searchResponse: { term in await gate.response(for: term) })
        let viewModel = MediaServerSearchViewModel(client: client, session: EmbyFixture.session(client: client))
        viewModel.query = "old"
        let oldRequest = Task { await viewModel.refresh() }
        await gate.waitForRequest("old")
        viewModel.query = clearQuery ? "" : "new"
        if !clearQuery {
            let newRequest = Task { await viewModel.refresh() }
            await gate.waitForRequest("new")
            await gate.complete("new", items: [EmbyFixture.movie(id: "new-match")])
            await newRequest.value
        }
        await gate.complete("old", items: [EmbyFixture.movie(id: "old-match")])
        await oldRequest.value
        #expect(viewModel.results.map(\.metadata.name) == (clearQuery ? [] : ["new-match"]))
        #expect(viewModel.isSearching == false)
        #expect(viewModel.errorMessage == nil)
    }

    @Test("home refreshes every time the screen appears")
    func homeRefreshOnAppear() async {
        let library = MediaServerLibraryView(id: .init(rawValue: "library"), name: "Movies", collectionType: "movies", imageTags: .init())
        let client = FakeMediaServerClient(
            views: [library],
            resume: [EmbyFixture.movie(id: "resume")],
            nextUp: [.episode(vmEpisode(id: "next", seasonID: "season"))],
            latest: [library.id: [EmbyFixture.movie(id: "latest")]]
        )
        let viewModel = MediaServerHomeViewModel(client: client, session: EmbyFixture.session(client: client))
        await viewModel.refresh()
        await viewModel.refresh()
        #expect(client.viewsCallCount == 2)
        #expect(viewModel.shelves.map(\.kind) == [.continueWatching, .nextUp, .recentlyAdded(library.id)])
        #expect(viewModel.shelves.map { $0.items.map(\.metadata.name) } == [["resume"], ["next"], ["latest"]])
    }

    @Test("home refresh fetches resume, next up, and library latest shelves concurrently while preserving display order")
    func homeRefreshParallelAndDeterministicOrder() async {
        let libraries = [
            MediaServerLibraryView(id: .init(rawValue: "lib-1"), name: "Movies", collectionType: "movies", imageTags: .init()),
            MediaServerLibraryView(id: .init(rawValue: "lib-2"), name: "Shows", collectionType: "tvshows", imageTags: .init()),
            MediaServerLibraryView(id: .init(rawValue: "lib-3"), name: "Anime", collectionType: "tvshows", imageTags: .init())
        ]
        let tracker = ParallelHomeTracker(expectedWaveOne: 3, expectedLatest: libraries.count)
        let client = ParallelHomeMediaServerClient(
            views: libraries,
            resume: [EmbyFixture.movie(id: "resume-1")],
            nextUp: [.episode(vmEpisode(id: "next-1", seasonID: "season-1"))],
            latest: [
                libraries[0].id: [EmbyFixture.movie(id: "latest-1")],
                libraries[1].id: [EmbyFixture.movie(id: "latest-2")],
                libraries[2].id: [EmbyFixture.movie(id: "latest-3")]
            ],
            tracker: tracker
        )
        let viewModel = MediaServerHomeViewModel(client: client, session: EmbyFixture.session(client: client))
        await viewModel.refresh()

        let metrics = await tracker.snapshot()
        #expect(metrics.maxWaveOneConcurrency == 3)
        #expect(metrics.maxLatestConcurrency == libraries.count)
        #expect(viewModel.libraries.map(\.id) == libraries.map(\.id))
        #expect(viewModel.shelves.map(\.kind) == [
            .continueWatching,
            .nextUp,
            .recentlyAdded(libraries[0].id),
            .recentlyAdded(libraries[1].id),
            .recentlyAdded(libraries[2].id)
        ])
        #expect(viewModel.shelves.map { $0.items.map(\.metadata.name) } == [
            ["resume-1"],
            ["next-1"],
            ["latest-1"],
            ["latest-2"],
            ["latest-3"]
        ])
    }

    @Test("only an accepted stopped report invalidates Continue Watching")
    func acceptedStopInvalidatesContinueWatching() async throws {
        let item = EmbyFixture.movie(id: "movie", mediaSourceID: "source")
        let source = EmbyFixture.source(id: "source", itemID: "movie")
        let playback = MediaServerPlaybackSession(id: .init(rawValue: "session"), mediaSources: [source])
        let selection = MediaServerPlaybackSelection(item: item, mediaSourceID: source.id, startAction: .fromBeginning)
        let report = PlaybackSessionReport(positionSeconds: 30, isPaused: false, selectedAudioTrackID: nil, selectedSubtitleTrackID: nil)

        let session = EmbyFixture.session(client: FakeMediaServerClient(itemByID: [item.metadata.id: item], playbackByID: [item.metadata.id: playback]))
        let reporter = try #require(try await session.playbackRequest(for: selection).sessionReporter as? MediaServerPlaybackSessionReporter)
        reporter.playbackStarted(report)
        reporter.playbackProgressed(report, reason: .timeUpdate)
        await reporter.waitForPendingReports()
        #expect(session.resumeCatalogRevision == 0)
        reporter.playbackStopped(report)
        await reporter.waitForPendingReports()
        #expect(session.resumeCatalogRevision == 1)

        let failingSession = EmbyFixture.session(client: FakeMediaServerClient(
            itemByID: [item.metadata.id: item], playbackByID: [item.metadata.id: playback], failingReportEvent: .stopped
        ))
        let failingReporter = try #require(try await failingSession.playbackRequest(for: selection).sessionReporter as? MediaServerPlaybackSessionReporter)
        failingReporter.playbackStopped(report)
        await failingReporter.waitForPendingReports()
        #expect(failingSession.resumeCatalogRevision == 0)
    }

    @Test("library sort toggles from recently added to alphabetical")
    func librarySortToggle() async {
        let library = MediaServerLibraryView(id: .init(rawValue: "library"), name: "Movies", collectionType: "movies", imageTags: .init())
        let client = FakeMediaServerClient(items: [EmbyFixture.movie(id: "movie")])
        let viewModel = MediaServerLibraryViewModel(library: library, client: client, session: EmbyFixture.session(client: client))
        await viewModel.refresh()
        viewModel.setSort(.alphabetical)
        await viewModel.refresh()
        #expect(client.itemQueries.count == 2)
        #expect(client.itemQueries[0].sortBy == [.dateCreated])
        #expect(client.itemQueries[0].sortOrder == .descending)
        #expect(client.itemQueries[1].sortBy == [.sortName])
        #expect(client.itemQueries[1].sortOrder == .ascending)
    }

    @Test("resume decisions use current server progress instead of the displayed item", arguments: [false, true])
    func freshResumeDecision(isEpisode: Bool) async throws {
        let staleEpisode = vmEpisode(id: "episode-1", seasonID: "season-1")
        let freshEpisode = EmbyFixture.episode(id: "episode-1", seasonID: "season-1", seasonNumber: 1, episodeNumber: 1, resumeTicks: 1_547_000_000)
        let stale: MediaServerLibraryItem = isEpisode ? .episode(staleEpisode) : EmbyFixture.movie(id: "movie")
        let fresh: MediaServerLibraryItem = isEpisode ? .episode(freshEpisode) : EmbyFixture.movie(id: "movie", resumeTicks: 1_547_000_000)
        let detail = makeDetail(id: stale.metadata.id, client: FakeMediaServerClient(itemByID: [fresh.metadata.id: fresh]), knownItem: stale)
        let selection = isEpisode ? try await detail.playbackSelection(for: staleEpisode) : try await detail.playbackSelection(startAction: .resume)
        #expect(selection.resumeCandidateSeconds == 154.7)
        #expect(selection.item.metadata.id == stale.metadata.id)
    }

    @Test("detail resume and restart preserve server authority and choose the server position")
    func detailPlaybackActions() async throws {
        let item = EmbyFixture.movie(id: "movie", resumeTicks: 75_000_000, mediaSourceID: "source")
        let client = EmbyFixture.client(item: item, sources: [EmbyFixture.source(id: "source", itemID: "movie")])
        let session = EmbyFixture.session(client: client)
        let detail = MediaServerDetailViewModel(itemID: item.metadata.id, client: client, session: session)
        await detail.refresh()
        let resumed = try await session.playbackRequest(for: detail.playbackSelection(startAction: .resume))
        let restarted = try await session.playbackRequest(for: detail.playbackSelection(startAction: .fromBeginning))
        #expect(resumed.viewingStateAuthority == .mediaServer)
        #expect(restarted.viewingStateAuthority == .mediaServer)
        #expect(resumed.startPositionSeconds == 7.5)
        #expect(restarted.startPositionSeconds == 0)
    }

    @Test("episode playback builds a queue that ends at the selected season")
    func episodeQueueConstruction() async throws {
        let series = EmbyFixture.series(id: "series")
        let season = EmbyFixture.season(id: "season-1")
        let episodes = [vmEpisode(id: "episode-1", seasonID: "season-1"), vmEpisode(id: "episode-2", seasonID: "season-1")]
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series, episodes[0].metadata.id: .episode(episodes[0])],
            childrenByID: [series.metadata.id: [.season(season)], season.metadata.id: episodes.map(MediaServerLibraryItem.episode)],
            playbackByID: [episodes[0].metadata.id: .init(id: .init(rawValue: "session"), mediaSources: [EmbyFixture.source(id: "episode-source", itemID: "episode-1")])]
        )
        let session = EmbyFixture.session(client: client)
        let detail = MediaServerDetailViewModel(itemID: series.metadata.id, client: client, session: session)
        await detail.refresh()
        let request = try await session.playbackRequest(for: detail.playbackSelection(for: episodes[0]))
        #expect(request.collectionOrigin == .mediaServer)
        #expect(session.playbackQueue.entries.map(\.displayName) == ["episode-1", "episode-2"])
        #expect(session.playbackQueue.entries.map(\.isCurrent) == [true, false])
    }

    @Test("an episode opens its series and selects its season with or without explicit season identity", arguments: [true, false])
    func resumeEpisodeOpensSeriesAndTargetSeason(hasSeasonID: Bool) async {
        let series = EmbyFixture.series(id: "series")
        let first = EmbyFixture.season(id: "season-1")
        let second = EmbyFixture.season(id: "season-2")
        let target = EmbyFixture.episode(
            id: "episode-20", name: "Episode 20",
            seasonID: hasSeasonID ? "season-2" : nil, seasonNumber: hasSeasonID ? 2 : nil, episodeNumber: 20
        )
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series, target.metadata.id: .episode(target)],
            childrenByID: [
                series.metadata.id: [.season(first), .season(second)],
                first.metadata.id: [.episode(vmEpisode(id: "episode-1", seasonID: "season-1"))],
                second.metadata.id: [.episode(target)]
            ]
        )
        let detail = makeDetail(id: target.metadata.id, client: client, knownItem: .episode(target))
        await detail.refresh()
        #expect(detail.item?.metadata.id.rawValue == "series")
        #expect(detail.children.selectedSeasonID?.rawValue == "season-2")
        #expect(detail.children.episodes.map(\.metadata.id.rawValue) == ["episode-20"])
    }

    @Test("unnumbered seasons and episodes use natural title order", arguments: [
        (["第10季", "第2季", "第100季", "第1季"], ["第10集", "第2集", "第100集", "第1集"]),
        (["Season 10", "Season 2", "Season 100", "Season 1"], ["Episode 10", "Episode 2", "Episode 100", "Episode 1"]),
        (["シーズン10", "シーズン2", "シーズン100", "シーズン1"], ["第10話", "第2話", "第100話", "第1話"]),
        (["Saison 10", "Saison 2", "Saison 100", "Saison 1"], ["Épisode 10", "Épisode 2", "Épisode 100", "Épisode 1"]),
        (["Staffel 10", "Staffel 2", "Staffel 100", "Staffel 1"], ["Folge 10", "Folge 2", "Folge 100", "Folge 1"]),
        (["Сезон 10", "Сезон 2", "Сезон 100", "Сезон 1"], ["Серия 10", "Серия 2", "Серия 100", "Серия 1"]),
        (["시즌 10", "시즌 2", "시즌 100", "시즌 1"], ["에피소드 10", "에피소드 2", "에피소드 100", "에피소드 1"])
    ])
    func naturalSeasonAndEpisodeTitleOrder(titles: ([String], [String])) async {
        let numbers = [10, 2, 100, 1]
        await expectSeriesOrder(
            seasons: zip(numbers, titles.0).map { EmbyFixture.season(id: "season-\($0)", name: $1, indexNumber: nil) },
            seasonID: "season-1",
            episodes: zip(numbers, titles.1).map { EmbyFixture.episode(id: "episode-\($0)", name: $1, seasonID: "season-1", seasonNumber: nil, episodeNumber: nil) },
            expectedSeasons: ["season-1", "season-2", "season-10", "season-100"],
            expectedSelected: "season-1",
            expectedEpisodes: ["episode-1", "episode-2", "episode-10", "episode-100"]
        )
    }

    @Test("season and episode metadata numbers take priority over title numbers")
    func numericMetadataPrecedesTitleOrder() async {
        await expectSeriesOrder(
            seasons: [
                EmbyFixture.season(id: "season-second", name: "Season 1", indexNumber: 2),
                EmbyFixture.season(id: "season-first", name: "Season 100", indexNumber: 1)
            ],
            seasonID: "season-first",
            episodes: [
                EmbyFixture.episode(id: "episode-second", name: "Episode 1", seasonID: "season-first", seasonNumber: 1, episodeNumber: 2),
                EmbyFixture.episode(id: "episode-first", name: "Episode 100", seasonID: "season-first", seasonNumber: 1, episodeNumber: 1)
            ],
            expectedSeasons: ["season-first", "season-second"],
            expectedSelected: "season-first",
            expectedEpisodes: ["episode-first", "episode-second"]
        )
    }

    @Test("mixed numbering retains unnumbered positions and equal-number service order")
    func mixedCatalogNumberingKeepsPositionsAndTies() async {
        await expectSeriesOrder(
            seasons: [
                EmbyFixture.season(id: "season-special", name: "Specials", indexNumber: nil),
                EmbyFixture.season(id: "season-2", name: "Season 2", indexNumber: 2),
                EmbyFixture.season(id: "season-extra", name: "Season 100", indexNumber: nil),
                EmbyFixture.season(id: "season-1-b", name: "Season 100", indexNumber: 1),
                EmbyFixture.season(id: "season-1-a", name: "Season 1", indexNumber: 1)
            ],
            seasonID: "season-special",
            episodes: [
                EmbyFixture.episode(id: "episode-film", name: "剧场版", seasonID: "season-special", seasonNumber: nil, episodeNumber: nil),
                EmbyFixture.episode(id: "episode-2", name: "Episode 2", seasonID: "season-special", seasonNumber: nil, episodeNumber: 2),
                EmbyFixture.episode(id: "episode-extra", name: "Episode 100", seasonID: "season-special", seasonNumber: nil, episodeNumber: nil),
                EmbyFixture.episode(id: "episode-1-b", name: "Episode 100", seasonID: "season-special", seasonNumber: nil, episodeNumber: 1),
                EmbyFixture.episode(id: "episode-1-a", name: "Episode 1", seasonID: "season-special", seasonNumber: nil, episodeNumber: 1)
            ],
            expectedSeasons: ["season-special", "season-1-b", "season-extra", "season-1-a", "season-2"],
            expectedSelected: "season-special",
            expectedEpisodes: ["episode-film", "episode-1-b", "episode-extra", "episode-1-a", "episode-2"]
        )
    }

    @Test("unnumbered seasons and episodes with equal titles retain service order")
    func naturalCatalogTitleTiesKeepServiceOrder() async {
        await expectSeriesOrder(
            seasons: [
                EmbyFixture.season(id: "season-10", name: "Season 10", indexNumber: nil),
                EmbyFixture.season(id: "season-2-b", name: "Season 2", indexNumber: nil),
                EmbyFixture.season(id: "season-1", name: "Season 1", indexNumber: nil),
                EmbyFixture.season(id: "season-2-a", name: "Season 2", indexNumber: nil)
            ],
            seasonID: "season-1",
            episodes: [
                EmbyFixture.episode(id: "episode-10", name: "Episode 10", seasonID: "season-1", seasonNumber: nil, episodeNumber: nil),
                EmbyFixture.episode(id: "episode-2-b", name: "Episode 2", seasonID: "season-1", seasonNumber: nil, episodeNumber: nil),
                EmbyFixture.episode(id: "episode-1", name: "Episode 1", seasonID: "season-1", seasonNumber: nil, episodeNumber: nil),
                EmbyFixture.episode(id: "episode-2-a", name: "Episode 2", seasonID: "season-1", seasonNumber: nil, episodeNumber: nil)
            ],
            expectedSeasons: ["season-1", "season-2-b", "season-2-a", "season-10"],
            expectedSelected: "season-1",
            expectedEpisodes: ["episode-1", "episode-2-b", "episode-2-a", "episode-10"]
        )
    }

    @Test("switching seasons keeps the original episode as the primary resume target")
    func primaryResumeTargetSurvivesSeasonChange() async throws {
        let series = EmbyFixture.series(id: "series")
        let first = EmbyFixture.season(id: "season-1")
        let second = EmbyFixture.season(id: "season-2")
        let target = EmbyFixture.episode(id: "episode-20", seasonID: "season-2", seasonNumber: 2, episodeNumber: 20, resumeTicks: 75_000_000, mediaSourceID: "target-source")
        let displayed = EmbyFixture.episode(id: "episode-20", name: "Episode 20", seasonID: "season-2", seasonNumber: 2, episodeNumber: 20)
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series, target.metadata.id: .episode(target)],
            childrenByID: [
                series.metadata.id: [.season(first), .season(second)],
                first.metadata.id: [.episode(vmEpisode(id: "episode-1", seasonID: "season-1"))],
                second.metadata.id: [.episode(displayed)]
            ]
        )
        let detail = makeDetail(id: target.metadata.id, client: client, knownItem: .episode(displayed))
        await detail.refresh()
        await detail.selectSeason(first.metadata.id)
        let selection = try await detail.playbackSelection(startAction: .resume)
        #expect(detail.item?.metadata.id.rawValue == "series")
        #expect(detail.children.selectedSeasonID?.rawValue == "season-1")
        #expect(detail.children.episodes.map(\.metadata.id.rawValue) == ["episode-1"])
        #expect(detail.primaryPlaybackItem?.metadata.id.rawValue == "episode-20")
        #expect(detail.selectedMediaSourceID?.rawValue == "target-source")
        #expect(selection.item.metadata.id.rawValue == "episode-20")
        #expect(selection.mediaSourceID?.rawValue == "target-source")
        #expect(selection.startAction == .resume)
        #expect(selection.resumeCandidateSeconds == 7.5)
        #expect(selection.seasonEpisodes == nil)
    }

    @Test("refresh preserves the selected season for both series and episode entries", arguments: [false, true])
    func refreshPreservesSelectedSeason(isEpisodeEntry: Bool) async {
        let series = EmbyFixture.series(id: "series")
        let first = EmbyFixture.season(id: "season-1")
        let second = EmbyFixture.season(id: "season-2")
        let target = EmbyFixture.episode(id: "episode-20", name: "Episode 20", seasonID: "season-2", seasonNumber: 2, episodeNumber: 20)
        let entry: MediaServerLibraryItem = isEpisodeEntry ? .episode(target) : series
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series, target.metadata.id: .episode(target)],
            childrenByID: [
                series.metadata.id: [.season(first), .season(second)],
                first.metadata.id: [.episode(vmEpisode(id: "episode-1", seasonID: "season-1"))],
                second.metadata.id: [.episode(target)]
            ]
        )
        let detail = makeDetail(id: entry.metadata.id, client: client, knownItem: entry)
        await detail.refresh()
        await detail.selectSeason(isEpisodeEntry ? first.metadata.id : second.metadata.id)
        await detail.refresh()
        #expect(detail.item?.metadata.id.rawValue == "series")
        #expect(detail.children.selectedSeasonID?.rawValue == (isEpisodeEntry ? "season-1" : "season-2"))
        #expect(detail.children.episodes.map(\.metadata.id.rawValue) == (isEpisodeEntry ? ["episode-1"] : ["episode-20"]))
        if isEpisodeEntry {
            #expect(detail.primaryPlaybackItem?.metadata.id.rawValue == "episode-20")
            #expect(detail.initialEpisodeID == nil)
        }
    }

    @Test("the latest detail request wins without mixing a new season with old episodes", arguments: [false, true])
    func latestDetailRequestWins(holdRefresh: Bool) async {
        let gate = ViewModelRequestGate()
        let series = EmbyFixture.series(id: "series")
        let first = EmbyFixture.season(id: "season-1")
        let second = EmbyFixture.season(id: "season-2")
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series],
            childrenByID: [
                series.metadata.id: [.season(first), .season(second)],
                first.metadata.id: [.episode(vmEpisode(id: "episode-1", seasonID: "season-1"))],
                second.metadata.id: [.episode(vmEpisode(id: "episode-2", seasonID: "season-2"))]
            ],
            beforeChildren: { parent in
                if parent.metadata.id.rawValue == (holdRefresh ? "series" : "season-2") { await gate.holdIfArmed() }
            }
        )
        let detail = makeDetail(id: series.metadata.id, client: client)
        await detail.refresh()
        await gate.arm()
        let pending = Task { @MainActor in
            if holdRefresh { await detail.refresh() } else { await detail.selectSeason(second.metadata.id) }
        }
        await gate.waitForArrival()
        #expect(detail.seasonSelectionID?.rawValue == (holdRefresh ? "season-1" : "season-2"))
        #expect(detail.children.selectedSeasonID?.rawValue == "season-1")
        #expect(detail.children.episodes.map(\.metadata.id.rawValue) == ["episode-1"])
        #expect(detail.isLoading)
        await detail.selectSeason(holdRefresh ? second.metadata.id : first.metadata.id)
        #expect(detail.seasonSelectionID?.rawValue == (holdRefresh ? "season-2" : "season-1"))
        #expect(detail.isLoading == false)
        await gate.release()
        await pending.value
        #expect(detail.children.selectedSeasonID?.rawValue == (holdRefresh ? "season-2" : "season-1"))
        #expect(detail.children.episodes.map(\.metadata.id.rawValue) == (holdRefresh ? ["episode-2"] : ["episode-1"]))
        #expect(detail.isLoading == false)
        #expect(detail.errorMessage == nil)
    }

    @Test("episode playback keeps the clicked season queue while another season loads")
    func episodePlaybackQueueSurvivesSeasonChange() async throws {
        let gate = ViewModelRequestGate()
        let series = EmbyFixture.series(id: "series")
        let first = EmbyFixture.season(id: "season-1")
        let second = EmbyFixture.season(id: "season-2")
        let episodes = [vmEpisode(id: "episode-1", seasonID: "season-1"), vmEpisode(id: "episode-2", seasonID: "season-1")]
        let freshEpisode = EmbyFixture.episode(id: "episode-1", seasonID: "season-1", seasonNumber: 1, episodeNumber: 1, resumeTicks: 75_000_000)
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series, freshEpisode.metadata.id: .episode(freshEpisode)],
            childrenByID: [
                series.metadata.id: [.season(first), .season(second)],
                first.metadata.id: episodes.map(MediaServerLibraryItem.episode),
                second.metadata.id: [.episode(vmEpisode(id: "episode-3", seasonID: "season-2"))]
            ],
            beforeItem: { itemID in if itemID.rawValue == "episode-1" { await gate.holdIfArmed() } }
        )
        let detail = makeDetail(id: series.metadata.id, client: client)
        await detail.refresh()
        let card = try #require(detail.children.episodes.first)
        await gate.arm()
        let pending = Task { @MainActor in try await detail.playbackSelection(for: card) }
        await gate.waitForArrival()
        await detail.selectSeason(second.metadata.id)
        await gate.release()
        let selection = try await pending.value
        #expect(detail.children.selectedSeasonID?.rawValue == "season-2")
        #expect(detail.children.episodes.map(\.metadata.id.rawValue) == ["episode-3"])
        #expect(selection.item.metadata.id.rawValue == "episode-1")
        #expect(selection.item.episode?.seasonID?.rawValue == "season-1")
        #expect(selection.seasonEpisodes?.map(\.metadata.id.rawValue) == ["episode-1", "episode-2"])
        #expect(selection.resumeCandidateSeconds == 7.5)
    }

    @Test("episode playback retains its known season when fresh server data omits it")
    func episodePlaybackPreservesKnownSeasonMembership() async throws {
        let series = EmbyFixture.series(id: "series")
        let season = EmbyFixture.season(id: "season-2")
        let target = EmbyFixture.episode(id: "episode-2", seasonID: nil, seasonNumber: nil, episodeNumber: 2, resumeTicks: 100_000_000, mediaSourceID: "source")
        let first = EmbyFixture.episode(id: "episode-1", name: "Episode 1", seasonID: nil, seasonNumber: nil, episodeNumber: 1)
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series, target.metadata.id: .episode(target)],
            childrenByID: [series.metadata.id: [.season(season)], season.metadata.id: [.episode(target), .episode(first)]],
            playbackByID: [target.metadata.id: .init(id: .init(rawValue: "session"), mediaSources: [EmbyFixture.source(id: "source", itemID: "episode-2")])]
        )
        let session = EmbyFixture.session(client: client)
        let detail = MediaServerDetailViewModel(itemID: target.metadata.id, client: client, session: session)
        await detail.refresh()
        let card = try #require(detail.children.episodes.first { $0.metadata.id.rawValue == "episode-2" })
        let selection = try await detail.playbackSelection(for: card)
        let request = try await session.playbackRequest(for: selection)
        #expect(selection.item.episode?.seasonID?.rawValue == "season-2")
        #expect(selection.seasonEpisodes?.map(\.metadata.id.rawValue) == ["episode-1", "episode-2"])
        #expect(request.startPositionSeconds == 10)
        #expect(session.playbackQueue.entries.map(\.displayName) == ["Episode 1", "episode-2"])
        #expect(session.playbackQueue.entries.map(\.isCurrent) == [false, true])
    }

    @Test("a series browses its seasons and follows the selected one")
    func seriesChildren() async {
        let series = EmbyFixture.series(id: "series")
        let first = EmbyFixture.season(id: "season-1")
        let second = EmbyFixture.season(id: "season-2")
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series],
            childrenByID: [
                series.metadata.id: [.season(first), .season(second)],
                first.metadata.id: [.episode(vmEpisode(id: "episode-1", seasonID: "season-1"))],
                second.metadata.id: [.episode(vmEpisode(id: "episode-2", seasonID: "season-2"))]
            ]
        )
        let detail = makeDetail(id: series.metadata.id, client: client)
        await detail.refresh()
        #expect(detail.item?.metadata.id.rawValue == "series")
        #expect(detail.children == .seasons(all: [first, second], selected: first.metadata.id, episodes: [vmEpisode(id: "episode-1", seasonID: "season-1")]))
        await detail.selectSeason(second.metadata.id)
        #expect(detail.children.selectedSeasonID == second.metadata.id)
        #expect(detail.children.episodes.map(\.metadata.id.rawValue) == ["episode-2"])
    }

    @Test("season, collection, and movie items expose their respective child layouts")
    func itemChildLayouts() async {
        let season = EmbyFixture.season(id: "season-1")
        let seasonDetail = makeDetail(
            id: season.metadata.id,
            client: FakeMediaServerClient(itemByID: [season.metadata.id: .season(season)], childrenByID: [season.metadata.id: [.episode(vmEpisode(id: "episode-1", seasonID: "season-1"))]])
        )
        await seasonDetail.refresh()
        #expect(seasonDetail.children == .episodes([vmEpisode(id: "episode-1", seasonID: "season-1")]))

        let collection = EmbyFixture.boxSet(id: "collection")
        let member = EmbyFixture.movie(id: "member")
        let collectionDetail = makeDetail(
            id: collection.metadata.id,
            client: FakeMediaServerClient(itemByID: [collection.metadata.id: collection], childrenByID: [collection.metadata.id: [member]])
        )
        await collectionDetail.refresh()
        #expect(collectionDetail.children == .collection([member]))

        let item = EmbyFixture.movie(id: "movie")
        let movieDetail = makeDetail(id: item.metadata.id, client: FakeMediaServerClient(itemByID: [item.metadata.id: item]))
        await movieDetail.refresh()
        #expect(movieDetail.item?.metadata.id.rawValue == "movie")
        #expect(movieDetail.children == .none)
    }

    @Test("a cleartext address the wearer declines does not connect")
    func aDeclinedCleartextAddressDoesNotConnect() async {
        let policy = isolatedCleartextPolicy()
        policy.approvalHandler = { _ in false }
        let session = MediaServerSessionViewModel(client: FakeMediaServerClient(authenticatedServer: EmbyFixture.server), store: InMemoryMediaServerStore())
        let connection = MediaServerConnectionViewModel(session: session, cleartextExposurePolicy: policy)
        connection.address = "http://example.test:8096"
        connection.username = "TestUser"
        connection.password = "secret"
        #expect(await connection.connect() == false)
        #expect(session.server == nil)
    }

    @Test("connection persists successful authentication and surfaces failure")
    func connectionSuccessAndFailure() async {
        let successStore = InMemoryMediaServerStore()
        let successSession = MediaServerSessionViewModel(client: FakeMediaServerClient(authenticatedServer: EmbyFixture.server), store: successStore)
        let success = MediaServerConnectionViewModel(session: successSession, cleartextExposurePolicy: isolatedCleartextPolicy())
        success.address = "example.test:8096"
        success.username = "TestUser"
        success.password = "secret"
        #expect(await success.connect())
        #expect(successSession.server == EmbyFixture.server)
        #expect(successStore.savedServer == EmbyFixture.server)

        let failureSession = MediaServerSessionViewModel(client: FakeMediaServerClient(authenticationError: MediaServerError.httpStatus(401)), store: InMemoryMediaServerStore())
        let failure = MediaServerConnectionViewModel(session: failureSession, cleartextExposurePolicy: isolatedCleartextPolicy())
        failure.address = "http://example.test:8096"
        failure.username = "TestUser"
        #expect(await failure.connect() == false)
        #expect(failureSession.server == nil)
        #expect(failure.errorMessage != nil)
    }

    @Test("connection presents stable remote failure messages", arguments: [
        (RemoteConnectionFailure.credentialsRejected, "Credentials rejected. Check your username and password."),
        (.requiresHTTPS, "This server requires HTTPS. Add https:// to the address and try again."),
        (.serverUnreachable, "Server unreachable. Check the address and your network connection.")
    ])
    func connectionRemoteFailureMessages(failure: RemoteConnectionFailure, expectedMessage: String) async {
        let session = MediaServerSessionViewModel(client: FakeMediaServerClient(authenticationError: failure), store: InMemoryMediaServerStore())
        let connection = MediaServerConnectionViewModel(session: session, cleartextExposurePolicy: isolatedCleartextPolicy())
        connection.address = "http://example.test:8096"
        #expect(await connection.connect() == false)
        #expect(connection.errorMessage == expectedMessage)
    }

#if DEBUG
    @Test("emby sign-in authenticates, persists, encodes clean receipt, and ignores fixture drift")
    func embySignInSuccessAndReceiptShape() async throws {
        let store = InMemoryMediaServerStore()
        let session = MediaServerSessionViewModel(client: FakeMediaServerClient(authenticatedServer: EmbyFixture.server), store: store)
        let identityData = try automationIdentityData()
        let digest = "sha256:" + SHA256.hash(data: identityData).map { String(format: "%02x", $0) }.joined()
        let receipt = try await session.embySignIn(identityData: identityData, expectedIdentityDigest: digest)
        #expect(receipt.schema == MediaServerSignInReceipt.schemaValue)
        #expect(receipt.identityDigest == digest)
        #expect(receipt.serverID == EmbyFixture.server.id.rawValue)
        #expect(receipt.userID == EmbyFixture.server.userID.rawValue)
        #expect(receipt.persisted)
        #expect(store.savedServer == EmbyFixture.server)
        #expect(session.server == EmbyFixture.server)

        let json = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(receipt)) as? [String: Any])
        #expect(json["schema"] as? String == MediaServerSignInReceipt.schemaValue)
        #expect(json["serverID"] as? String == EmbyFixture.server.id.rawValue)
        #expect(json["userID"] as? String == EmbyFixture.server.userID.rawValue)
        #expect(json["identityDigest"] as? String == digest)
        #expect(json["persisted"] as? Bool == true)
        #expect(json["itemID"] == nil)
        #expect(json["mediaSourceID"] == nil)
        #expect(json["externalSubtitleStreamIndex"] == nil)
        #expect(json["externalSubtitleSourceID"] == nil)
    }

    @Test("emby sign-in rejects digest mismatch before authentication")
    func embySignInRejectsDigestMismatch() async throws {
        let store = InMemoryMediaServerStore()
        let session = MediaServerSessionViewModel(client: FakeMediaServerClient(authenticatedServer: EmbyFixture.server), store: store)
        let wrongDigest = "sha256:" + String(repeating: "0", count: 64)
        await #expect(throws: MediaServerSignInError.self) {
            try await session.embySignIn(identityData: try automationIdentityData(), expectedIdentityDigest: wrongDigest)
        }
        #expect(store.savedServer == nil)
        #expect(session.server == nil)
    }
#endif

    private func makeDetail(id: MediaServerItemID, client: FakeMediaServerClient, knownItem: MediaServerLibraryItem? = nil) -> MediaServerDetailViewModel {
        MediaServerDetailViewModel(itemID: id, client: client, session: EmbyFixture.session(client: client), knownItem: knownItem)
    }

    private func vmEpisode(id: String, seasonID: String) -> MediaServerEpisode {
        EmbyFixture.episode(id: id, seasonID: seasonID, seasonNumber: 1, episodeNumber: id.hasSuffix("2") ? 2 : 1)
    }

    private func isolatedCleartextPolicy() -> CleartextExposurePolicy {
        CleartextExposurePolicy(defaults: UserDefaults(suiteName: "EmbyViewModelTests.cleartext.\(UUID().uuidString)") ?? .standard)
    }

    private func expectSeriesOrder(
        seasons: [MediaServerSeason], seasonID: String, episodes: [MediaServerEpisode],
        expectedSeasons: [String], expectedSelected: String, expectedEpisodes: [String]
    ) async {
        let series = EmbyFixture.series(id: "series")
        let client = FakeMediaServerClient(
            itemByID: [series.metadata.id: series],
            childrenByID: [series.metadata.id: seasons.map(MediaServerLibraryItem.season), .init(rawValue: seasonID): episodes.map(MediaServerLibraryItem.episode)]
        )
        let detail = makeDetail(id: series.metadata.id, client: client)
        await detail.refresh()
        guard case let .seasons(all, selected, shown) = detail.children else {
            Issue.record("Expected series seasons after refresh")
            return
        }
        #expect(detail.item?.metadata.id.rawValue == "series")
        #expect(all.map(\.metadata.id.rawValue) == expectedSeasons)
        #expect(selected?.rawValue == expectedSelected)
        #expect(shown.map(\.metadata.id.rawValue) == expectedEpisodes)
    }
}

private actor ViewModelRequestGate {
    private var armed = false
    private var arrived = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var pending: CheckedContinuation<Void, Never>?

    func arm() { armed = true }

    func holdIfArmed() async {
        guard armed else { return }
        arrived = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { pending = $0 }
    }

    func waitForArrival() async {
        guard arrived == false else { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func release() {
        armed = false
        pending?.resume()
        pending = nil
    }
}

private actor SearchResponseGate {
    private var requests: [String: CheckedContinuation<MediaServerItemPage, Never>] = [:]
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]

    func response(for term: String) async -> MediaServerItemPage {
        await withCheckedContinuation { continuation in
            requests[term] = continuation
            waiters.removeValue(forKey: term)?.resume()
        }
    }

    func waitForRequest(_ term: String) async {
        if requests[term] != nil { return }
        await withCheckedContinuation { waiters[term] = $0 }
    }

    func complete(_ term: String, items: [MediaServerLibraryItem]) {
        requests.removeValue(forKey: term)?.resume(returning: .init(items: items, totalRecordCount: items.count))
    }
}

private actor ParallelHomeTracker {
    private let expectedWaveOne: Int
    private let expectedLatest: Int
    private var activeWaveOne = 0
    private var maxWaveOne = 0
    private var waveOneWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeLatest = 0
    private var maxLatest = 0
    private var latestWaiters: [CheckedContinuation<Void, Never>] = []

    init(expectedWaveOne: Int, expectedLatest: Int) {
        self.expectedWaveOne = expectedWaveOne
        self.expectedLatest = expectedLatest
    }

    func enterWaveOne() async {
        activeWaveOne += 1
        if activeWaveOne > maxWaveOne { maxWaveOne = activeWaveOne }
        if activeWaveOne < expectedWaveOne {
            await withCheckedContinuation { waveOneWaiters.append($0) }
        } else {
            let waiters = waveOneWaiters
            waveOneWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    func leaveWaveOne() {
        activeWaveOne -= 1
    }

    func enterLatest() async {
        activeLatest += 1
        if activeLatest > maxLatest { maxLatest = activeLatest }
        if activeLatest < expectedLatest {
            await withCheckedContinuation { latestWaiters.append($0) }
        } else {
            let waiters = latestWaiters
            latestWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    func leaveLatest() {
        activeLatest -= 1
    }

    func snapshot() -> (maxWaveOneConcurrency: Int, maxLatestConcurrency: Int) {
        (maxWaveOne, maxLatest)
    }
}

private nonisolated final class ParallelHomeMediaServerClient: MediaServerClientProtocol, Sendable {
    private let viewValues: [MediaServerLibraryView]
    private let resumeValues: [MediaServerLibraryItem]
    private let nextUpValues: [MediaServerLibraryItem]
    private let latestValues: [MediaServerItemID: [MediaServerLibraryItem]]
    private let tracker: ParallelHomeTracker

    init(
        views: [MediaServerLibraryView],
        resume: [MediaServerLibraryItem],
        nextUp: [MediaServerLibraryItem],
        latest: [MediaServerItemID: [MediaServerLibraryItem]],
        tracker: ParallelHomeTracker
    ) {
        self.viewValues = views
        self.resumeValues = resume
        self.nextUpValues = nextUp
        self.latestValues = latest
        self.tracker = tracker
    }

    func authenticate(_ login: MediaServerLogin) async throws -> MediaServerAuthenticatedServer { EmbyFixture.server }

    func views(on server: MediaServerAuthenticatedServer) async throws -> [MediaServerLibraryView] {
        await tracker.enterWaveOne()
        await tracker.leaveWaveOne()
        return viewValues
    }

    func items(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        .init(items: [], totalRecordCount: 0)
    }

    func item(withID itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer) async throws -> MediaServerLibraryItem {
        throw MediaServerError.invalidResponse
    }

    func children(of parent: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        .init(items: [], totalRecordCount: 0)
    }

    func resumeItems(on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        await tracker.enterWaveOne()
        await tracker.leaveWaveOne()
        return .init(items: resumeValues, totalRecordCount: resumeValues.count)
    }

    func latestItems(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, limit: Int?) async throws -> [MediaServerLibraryItem] {
        await tracker.enterLatest()
        if viewID.rawValue == "lib-1" {
            try? await Task.sleep(for: .milliseconds(25))
        } else if viewID.rawValue == "lib-2" {
            try? await Task.sleep(for: .milliseconds(10))
        }
        await tracker.leaveLatest()
        return latestValues[viewID] ?? []
    }

    func nextUp(on server: MediaServerAuthenticatedServer, seriesID: MediaServerItemID?, startIndex: Int?, limit: Int?) async throws -> MediaServerItemPage {
        await tracker.enterWaveOne()
        await tracker.leaveWaveOne()
        return .init(items: nextUpValues, totalRecordCount: nextUpValues.count)
    }

    func search(_ searchTerm: String, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        .init(items: [], totalRecordCount: 0)
    }

    func imageURL(for itemID: MediaServerItemID, type: MediaServerImageType, tag: MediaServerImageTag?, size: MediaServerImageSize?, on server: MediaServerAuthenticatedServer) throws -> URL {
        guard let url = URL(string: "http://example.test/Items/\(itemID.rawValue)/Images/\(type.rawValue)?Tag=\(tag?.rawValue ?? "t")") else {
            throw MediaServerError.invalidResponse
        }
        return url
    }

    func playbackInfo(for item: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer) async throws -> MediaServerPlaybackSession {
        throw MediaServerError.invalidResponse
    }

    func externalSubtitleURL(for stream: MediaServerMediaStream, on server: MediaServerAuthenticatedServer) throws -> URL {
        throw MediaServerError.invalidResponse
    }

    func sendPlayingStarted(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws {}
    func sendProgress(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws {}
    func sendStopped(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws {}
}

#if DEBUG
private func automationIdentityData() throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "schema": "enchron.regression.emby-runtime-identity@1",
        "address": "http://example.test:8096",
        "username": "regression-user",
        "password": "runtime-password-that-must-never-leak",
        "serverID": EmbyFixture.server.id.rawValue,
        "userID": EmbyFixture.server.userID.rawValue
    ], options: [.sortedKeys])
}
#endif
