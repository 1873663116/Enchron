import Foundation
import MediaSource
import Testing

struct TrackPreferenceScopeTests {
    @Test("series name parser normalizes episodes, movies, and numbered files", arguments: [
        ("Paper.S01E02.1080p.mkv", MediaSeriesName?.some(.series("paper"))),
        ("Paper - 03.mkv", .series("paper")),
        ("Paper 第05集.mkv", .series("paper")),
        ("Paper 1x06.mkv", .series("paper")),
        ("[Group] Paper 07 [1080p].mkv", .series("paper")),
        ("Paper EP08.mkv", .series("paper")),
        ("The Matrix.mkv", nil),
        ("Blade Runner 2049.mkv", nil),
        ("Trailer.1920x1080.mkv", nil),
        ("01.mkv", .episodeOnly),
        ("E02.mkv", .episodeOnly),
        ("第03集.mkv", .episodeOnly)
    ])
    func seriesNameParsing(fileName: String, expected: MediaSeriesName?) {
        #expect(MediaSeriesName.parse(fileName: fileName) == expected)
    }

    @Test("file and media server preference scopes group by source, directory, and series")
    func preferenceScopeEquality() throws {
        let ep1 = try #require(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Shows/Paper/", fileName: "Paper.S01E01.mkv", itemIdentity: nil))
        let ep2 = try #require(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Shows/Paper", fileName: "Paper.S01E02.mkv", itemIdentity: nil))
        #expect(ep1 == ep2)

        let otherSeries = try #require(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Shows", fileName: "Other.S01E01.mkv", itemIdentity: nil))
        let sameDirPaper = try #require(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Shows", fileName: "Paper.S01E01.mkv", itemIdentity: nil))
        #expect(sameDirPaper != otherSeries)

        let otherDir = try #require(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Archive/Paper", fileName: "Paper.S01E01.mkv", itemIdentity: nil))
        let otherSource = try #require(TrackPreferenceScope.file(sourceKey: "smb:nas", directoryPath: "/Shows/Paper", fileName: "Paper.S01E01.mkv", itemIdentity: nil))
        #expect(ep1 != otherDir && ep1 != otherSource)

        let identity = MediaIdentity.remote(sourceKey: "local", canonicalPath: "/Movies/The Matrix.mkv")
        #expect(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Movies", fileName: "The Matrix.mkv", itemIdentity: identity) == .item(identity))
        #expect(TrackPreferenceScope.file(sourceKey: "local", directoryPath: "/Movies", fileName: "The Matrix.mkv", itemIdentity: nil) == nil)

        let serverScope = TrackPreferenceScope.mediaServer(provider: "emby", serverID: "server", seriesID: "series")
        #expect(serverScope == .mediaServer(provider: "emby", serverID: "server", seriesID: "series"))
        #expect(serverScope != .mediaServer(provider: "emby", serverID: "server", seriesID: "other"))
    }
}
