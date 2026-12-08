import Foundation
import Testing
@testable import MediaLibrary

struct ExternalSubtitleAssociationTests {
    @MainActor
    @Test("source-directory playback resolves only matching external subtitle files")
    func sourceDirectoryPlaybackResolvesMatchingExternalSubtitles() async throws {
        let source = FakeFileDataSource(catalog: .init(filesByPath: ["/": [
            .init("Movie.mkv", gigabytes: 1, daysAgo: 1), .init("Movie.srt", gigabytes: 0.001, daysAgo: 1),
            .init("Movie.zh-CN.ass", gigabytes: 0.001, daysAgo: 1), .init("Movie.forced.VTT", gigabytes: 0.001, daysAgo: 1),
            .init("Movie2.srt", gigabytes: 0.001, daysAgo: 1), .init("Movie notes.ssa", gigabytes: 0.001, daysAgo: 1),
            .init("Other.Movie.srt", gigabytes: 0.001, daysAgo: 1)
        ]], folderNamesByPath: [:]))
        let viewModel = FileBrowsingViewModel(localDataSource: source, savedDataSourceStore: EmptySavedDataSourceStore(), onPlayFile: { _ in })
        let video = try #require(try await source.listContents(at: "/").first { $0.name == "Movie.mkv" })
        let sources = try await #require(try await viewModel.playbackItem(for: video).externalSubtitleDiscovery).resolve()
        #expect(sources.map(\.displayName) == ["Movie.forced.VTT", "Movie.srt", "Movie.zh-CN.ass"])
        #expect(sources.allSatisfy { $0.url.deletingLastPathComponent() == video.url.deletingLastPathComponent() })
    }

    @MainActor
    @Test("directory-imported playback keeps matching subtitle access with the media session")
    func folderBookmarkPlaybackResolvesMatchingExternalSubtitles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "enchron-sidecars-\(UUID().uuidString)", directoryHint: .isDirectory)
        let season = root.appending(path: "Season 1", directoryHint: .isDirectory)
        let matchingSRT = season.appending(path: "Episode 01.zh-CN.srt")
        let matchingASS = season.appending(path: "Episode 01.styled.ass")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        try Data("video".utf8).write(to: season.appending(path: "Episode 01.mkv"))
        try Data("srt subtitle".utf8).write(to: matchingSRT)
        try Data("ass subtitle".utf8).write(to: matchingASS)
        try Data("unrelated".utf8).write(to: season.appending(path: "Episode 02.srt"))
        defer { try? FileManager.default.removeItem(at: root) }

        var capturedItem: MediaPlaybackItem?
        let viewModel = MediaLibraryViewModel(store: StubMediaLibraryStore(), resolver: MediaReferenceResolver(), onPlay: { capturedItem = $0 })
        await viewModel.addFolder(root)
        #expect(viewModel.lastErrorMessage == nil && viewModel.folders.count == 1)
        viewModel.open(try #require(viewModel.folders.first))
        #expect(viewModel.folders.count == 1)
        viewModel.open(try #require(viewModel.folders.first))
        #expect(viewModel.references.count == 1)
        let reference = try #require(viewModel.references.first)
        guard case .file(let bookmark, let relativePath) = reference.locator else {
            Issue.record("The imported media did not retain its directory bookmark locator.")
            return
        }
        #expect(relativePath == "Season 1/Episode 01.mkv")
        var bookmarkIsStale = false
        let bookmarkRoot = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &bookmarkIsStale)
        #expect(bookmarkIsStale == false && bookmarkRoot.standardizedFileURL == root.standardizedFileURL)

        let playbackItem = try await playAndCapture(reference, on: viewModel, capture: { capturedItem })
        let sources = try await #require(playbackItem.externalSubtitleDiscovery).resolve()
        #expect(sources.map(\.displayName) == ["Episode 01.styled.ass", "Episode 01.zh-CN.srt"])
        #expect(sources.map(\.url.standardizedFileURL) == [matchingASS.standardizedFileURL, matchingSRT.standardizedFileURL])
        #expect(Set(sources.map(\.id)).count == 2)
        #expect(sources.allSatisfy { !$0.id.isEmpty && $0.versionedIdentity != nil })
        playbackItem.accessLease?.release()
        sources.forEach { $0.accessLease?.release() }
    }

    @MainActor
    @Test("single-file bookmark cannot claim sibling subtitle authorization")
    func singleFileBookmarkDoesNotResolveSiblingExternalSubtitles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "enchron-single-file-\(UUID().uuidString)", directoryHint: .isDirectory)
        let video = root.appending(path: "Movie.mkv")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("video".utf8).write(to: video)
        try Data("subtitle".utf8).write(to: root.appending(path: "Movie.srt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let reference = FileBrowsingDomain.MediaReference(
            name: video.lastPathComponent,
            locator: .file(bookmark: try video.bookmarkData(options: SecurityScopedFileReferenceResolver.bookmarkCreationOptions), relativePath: "")
        )
        var library = FileBrowsingDomain.MediaLibrary()
        try library.add(reference)
        var capturedItem: MediaPlaybackItem?
        let viewModel = MediaLibraryViewModel(store: StubMediaLibraryStore(), resolver: MediaReferenceResolver(), initialLibrary: library, onPlay: { capturedItem = $0 })
        let playbackItem = try await playAndCapture(reference, on: viewModel, capture: { capturedItem })
        #expect(playbackItem.url.standardizedFileURL == video.standardizedFileURL)
        #expect(playbackItem.externalSubtitleSources.isEmpty && playbackItem.externalSubtitleDiscovery == nil)
        playbackItem.accessLease?.release()
    }

    @MainActor
    @Test("saved source playback resolves sidecars through the source adapter")
    func savedSourcePlaybackResolvesExternalSubtitles() async throws {
        let sourceID = UUID()
        let source = FakeFileDataSource(ownerDataSourceID: sourceID, catalog: .init(filesByPath: ["/": [
            .init("Remote Movie.mkv", gigabytes: 1, daysAgo: 1),
            .init("Remote Movie.en.srt", gigabytes: 0.001, daysAgo: 1),
            .init("Remote Movie commentary.srt", gigabytes: 0.001, daysAgo: 1)
        ]], folderNamesByPath: [:]))
        let browser = FileBrowsingViewModel(localDataSource: source, savedDataSourceStore: EmptySavedDataSourceStore(), localDataSourceID: sourceID, onPlayFile: { _ in })
        let resolver = MediaReferenceResolver()
        resolver.resolveSourceItem = { try await browser.resolveSourceItem(dataSourceID: $0, path: $1, reference: $2) }
        resolver.makeExternalSubtitleDiscovery = { try browser.externalSubtitleDiscovery(dataSourceID: $0, path: $1, reference: $2) }
        let reference = FileBrowsingDomain.MediaReference(name: "Remote Movie.mkv", locator: .sourceItem(dataSourceID: sourceID, path: "fake://local/Remote%20Movie.mkv"))
        var library = FileBrowsingDomain.MediaLibrary()
        try library.add(reference)
        var capturedItem: MediaPlaybackItem?
        let viewModel = MediaLibraryViewModel(store: StubMediaLibraryStore(), resolver: resolver, initialLibrary: library, onPlay: { capturedItem = $0 })
        let playbackItem = try await playAndCapture(reference, on: viewModel, capture: { capturedItem })
        #expect(try await #require(playbackItem.externalSubtitleDiscovery).resolve().map(\.displayName) == ["Remote Movie.en.srt"])
    }

    @MainActor
    @Test("subtitle discovery failure remains separate from the playable media source")
    func subtitleDiscoveryFailureDoesNotRejectPlaybackItem() async throws {
        let viewModel = FileBrowsingViewModel(
            localDataSource: FakeFileDataSource(failureMode: .listingFails(message: "directory unavailable")),
            savedDataSourceStore: EmptySavedDataSourceStore(), onPlayFile: { _ in }
        )
        let video = FileBrowsingDomain.MediaFile(name: "Movie.mkv", sizeInBytes: 1_024, modifiedAt: .now, fileExtension: "mkv", url: try #require(URL(string: "fake://local/Movie.mkv")))
        let playbackItem = try await viewModel.playbackItem(for: video)
        #expect(playbackItem.url == video.url && playbackItem.externalSubtitleSources.isEmpty)
        #expect(try await #require(playbackItem.externalSubtitleDiscovery).resolve().isEmpty)
    }

    @MainActor
    private func playAndCapture(_ reference: FileBrowsingDomain.MediaReference, on viewModel: MediaLibraryViewModel, capture: () -> MediaPlaybackItem?) async throws -> MediaPlaybackItem {
        viewModel.play(reference)
        let deadline = ContinuousClock.now + .seconds(10)
        while capture() == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return try #require(capture())
    }
}
