import Foundation
@testable import MediaLibrary
import Testing

struct LocalDataSourceAdapterTests {
    @Test("local adapter navigates nested folders without copying and stops serving after disconnect")
    func nestedNavigationAndDisconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "enchron-local-source-\(UUID().uuidString)", directoryHint: .isDirectory)
        let season = root.appending(path: "Season 1", directoryHint: .isDirectory)
        let episode = season.appending(path: "Episode 01.mkv")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        try Data("episode".utf8).write(to: episode)
        try Data("notes".utf8).write(to: season.appending(path: "notes.txt"))
        try Data("feature".utf8).write(to: root.appending(path: "Feature.mp4"))
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceID = UUID()
        let adapter = LocalDataSourceAdapter()
        adapter.ownerDataSourceID = sourceID
        try await adapter.connect(with: .init(sourceType: .local, rootPath: root.path))

        let rootFolders = try await adapter.listFolders(at: ".")
        let listedSeason = try #require(rootFolders.first)
        #expect(rootFolders.map(\.name) == ["Season 1"] && listedSeason.dataSourceID == sourceID)
        #expect(abs(try #require(listedSeason.modifiedAt).timeIntervalSinceNow) < 600)
        #expect(listedSeason.url.standardizedFileURL == season.standardizedFileURL)
        #expect(try await adapter.listContents(at: ".").map(\.name) == ["Feature.mp4"])

        let nested = try await adapter.listContents(at: listedSeason.path)
        let listedEpisode = try #require(nested.first)
        #expect(nested.map(\.name) == ["Episode 01.mkv"] && listedEpisode.url.standardizedFileURL == episode.standardizedFileURL)
        #expect(try await adapter.resolvePlayableSource(for: listedEpisode).url.standardizedFileURL == episode.standardizedFileURL)

        adapter.disconnect()
        await #expect(throws: LocalDataSourceError.self) { _ = try await adapter.listContents(at: ".") }
    }
}
