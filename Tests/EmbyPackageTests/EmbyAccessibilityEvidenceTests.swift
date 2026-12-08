import Foundation
import Testing
@testable import MediaServer

#if DEBUG
@Suite("Emby accessibility evidence")
struct EmbyAccessibilityEvidenceTests {
    @MainActor
    @Test("structured evidence retains Home routes and a season transition")
    func routeAndSeasonEvidence() throws {
        let server = MediaServerAuthenticatedServer(
            id: .init(rawValue: "server-regression"), name: "Regression",
            baseAddress: try #require(URL(string: "http://192.0.2.10:8096")),
            accessToken: "secret-token-that-must-not-leak", userID: .init(rawValue: "user-regression")
        )
        let library = MediaServerLibraryView(id: .init(rawValue: "library-regression"), name: "Regression Library", collectionType: "tvshows", imageTags: .init())
        let series = EmbyFixture.series(id: "series-regression")
        let firstSeason = EmbyFixture.season(id: "season-1", seriesID: "series-regression", indexNumber: 1)
        let secondSeason = EmbyFixture.season(id: "season-2", seriesID: "series-regression", indexNumber: 2)
        let firstEpisode = EmbyFixture.episode(id: "episode-1", seriesID: "series-regression", seasonID: "season-1", seasonNumber: 1, episodeNumber: 1)
        let secondEpisode = EmbyFixture.episode(id: "episode-2", seriesID: "series-regression", seasonID: "season-2", seasonNumber: 2, episodeNumber: 1)
        let shelves = [
            MediaServerHomeShelf(kind: .nextUp, title: "Next Up", items: [.episode(firstEpisode)]),
            MediaServerHomeShelf(kind: .recentlyAdded(library.id), title: "Recently Added", items: [series])
        ]
        var journal = MediaServerEvidenceJournal()
        journal.recordHomeActivation(surface: .poster, cardIdentifier: "Emby-PosterCard-series-regression", item: series, resultingItemID: series.metadata.id)
        journal.recordHomeActivation(surface: .nextUp, cardIdentifier: "Emby-PosterCard-episode-1", item: .episode(firstEpisode), resultingItemID: firstEpisode.metadata.id)
        journal.recordDetail(item: series, children: .seasons(all: [firstSeason, secondSeason], selected: secondSeason.metadata.id, episodes: [secondEpisode]), primaryPlaybackItem: nil)
        journal.recordSeasonTransition(
            seriesID: series.metadata.id, declaredSeasons: [firstSeason, secondSeason], requestedSeasonID: secondSeason.metadata.id,
            beforeSelectedSeasonID: firstSeason.metadata.id, beforeEpisodes: [firstEpisode], afterSelectedSeasonID: secondSeason.metadata.id, afterEpisodes: [secondEpisode]
        )
        let evidence = MediaServerAccessibilityEvidence(
            server: server, navigation: MediaServerNavigationModel(destination: .home, path: [series]),
            libraries: [library], shelves: shelves, homeIsLoading: false, homeErrorMessage: nil, journal: journal
        )
        #expect(evidence.document.schema == "enchron.emby.accessibility-evidence@2")
        #expect(evidence.document.account.serverID == "server-regression")
        #expect(evidence.document.account.userID == "user-regression")
        #expect(evidence.document.home.shelves.map(\.kind) == ["nextUp", "recentlyAdded"])
        #expect(evidence.document.home.activations.map(\.surface) == ["poster", "nextUp"])
        #expect(evidence.document.home.activations.map(\.resultingItemID) == ["series-regression", "episode-1"])
        #expect(evidence.document.detail.value?.seriesID == "series-regression")
        #expect(evidence.document.detail.value?.declaredSeasonIDs == ["season-1", "season-2"])
        #expect(evidence.document.seasonTransitions.last?.beforeEpisodeIDs == ["episode-1"])
        #expect(evidence.document.seasonTransitions.last?.afterEpisodeIDs == ["episode-2"])
        #expect(evidence.document.fixtureDigest.status == .unavailable)
        #expect(evidence.document.localViewingStateWriteCount.status == .unavailable)
        #expect(evidence.accessibilityValue.contains("secret-token") == false)
    }

    @Test("series resume evidence identifies the display series and original playback episode")
    func seriesResumeEvidence() {
        let series = EmbyFixture.series(id: "series-regression")
        let season = EmbyFixture.season(id: "season-2", seriesID: "series-regression", indexNumber: 2)
        let episode = EmbyFixture.episode(id: "episode-20", seriesID: "series-regression", seasonID: "season-2", seasonNumber: 2, episodeNumber: 1)
        var journal = MediaServerEvidenceJournal()
        journal.recordDetail(item: series, children: .seasons(all: [season], selected: season.metadata.id, episodes: [episode]), primaryPlaybackItem: .episode(episode))
        #expect(journal.detail?.itemID == "series-regression")
        #expect(journal.detail?.itemKind == "series")
        #expect(journal.detail?.selectedSeasonID == "season-2")
        #expect(journal.detail?.primaryPlaybackItemID == "episode-20")
        #expect(journal.detail?.playbackActionIDs == ["Emby-Detail-Play"])
    }

    @Test("zero and unavailable are distinct evidence states")
    func observationStates() throws {
        let zero = MediaServerObservation<Int>.observed(0)
        let missing = MediaServerObservation<Int>.unavailable("not-observed")
        #expect(zero.status == .observed)
        #expect(zero.value == 0)
        #expect(zero.reason == nil)
        #expect(missing.status == .unavailable)
        #expect(missing.value == nil)
        #expect(missing.reason == "not-observed")
        #expect(try JSONEncoder().encode(zero) != JSONEncoder().encode(missing))
    }

    @MainActor
    @Test("playback projection retains requested starts and every server-accepted report")
    func playbackProjection() throws {
        let server = EmbyFixture.server
        let itemID = MediaServerItemID(rawValue: "episode")
        let sourceID = MediaServerMediaSourceID(rawValue: "source")
        let playSessionID = MediaServerPlaySessionID(rawValue: "play-session")
        var journal = MediaServerEvidenceJournal()
        journal.recordPreparedPlayback(.init(
            serverID: server.id, userID: server.userID, itemID: itemID, mediaSourceID: sourceID, playSessionID: playSessionID,
            requestedAction: .resume, freshServerProgressTicks: 50_000_000, appliedStartTicks: 50_000_000
        ))
        for (event, pos): (MediaServerAcceptedPlaybackReport.Event, Int64) in [(.started, 50_000_000), (.progress, 60_000_000), (.stopped, 70_000_000)] {
            journal.recordAcceptedPlaybackReport(.init(
                event: event, serverID: server.id, userID: server.userID, itemID: itemID, mediaSourceID: sourceID, playSessionID: playSessionID, positionTicks: pos
            ))
        }
        let document = MediaServerAccessibilityEvidence(
            server: server, navigation: .init(), libraries: [], shelves: [], homeIsLoading: false, homeErrorMessage: nil, journal: journal
        ).document
        #expect(document.preparedPlaybacks.map(\.requestedAction) == ["resume"])
        #expect(document.preparedPlaybacks.map(\.freshServerProgressTicks.value) == [50_000_000])
        #expect(document.preparedPlaybacks.map(\.appliedStartTicks) == [50_000_000])
        #expect(document.playbackSessions.first?.acceptedReports.map(\.event) == ["started", "progress", "stopped"])
        #expect(document.playbackSessions.first?.acceptedReports.map(\.positionTicks) == [50_000_000, 60_000_000, 70_000_000])
        #expect(document.playbackSessions.first?.latestPositionTicks == 70_000_000)
        #expect(document.playbackSessions.first?.serverReadbackProgressTicks.status == .unavailable)
    }
}
#endif
