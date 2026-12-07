import BluRayDisc
import Foundation
import MediaSource
@testable import MediaLibrary
import Testing

struct BluRayBrowsingTests {
    @Test("authored multi-playlist and single-playlist ISOs keep literal catalog identities and durations")
    func realISOCatalogs() throws {
        let multi = bluRaySampleRoot.appending(path: "AVS-HD-709/HDMV-2d.iso")
        #expect(FileManager.default.fileExists(atPath: multi.path))
        let multiCatalog = try BluRayDisc.catalog(at: multi)
        #expect(multiCatalog.titles.count == 110)
        #expect(multiCatalog.titles.first?.playlistID.rawValue == 0 && multiCatalog.titles.first?.durationSeconds == 0.04171111111111111)
        #expect(multiCatalog.titles[43].playlistID.rawValue == 43 && multiCatalog.titles[43].durationSeconds == 1500.0402222222222)
        #expect(multiCatalog.titles.last?.playlistID.rawValue == 109 && multiCatalog.titles.last?.durationSeconds == 9009.0)
        #expect(multiCatalog.titles.filter(\.isMain).map(\.playlistID.rawValue) == [109])

        let single = bluRaySampleRoot.appending(path: "DolbyVision-Profile7-FEL/FEL_test_for_AVS.iso")
        #expect(FileManager.default.fileExists(atPath: single.path))
        let singleCatalog = try BluRayDisc.catalog(at: single)
        #expect(singleCatalog.titles.map(\.playlistID.rawValue) == [0] && singleCatalog.titles[0].durationSeconds == 119.91144444444444 && singleCatalog.titles[0].isMain)
    }

    @Test("playlist identity, accessibility labels, and reference persistence migration")
    func identityAccessibilityAndPersistence() throws {
        let disc = VersionedMediaIdentity(
            mediaIdentity: .remote(sourceKey: "webdav:https:media.example.test:443:guest", canonicalPath: "/Films/Feature.iso"),
            contentRevision: .directoryManifest(Data("catalog-v1".utf8))
        )
        #expect(VersionedMediaIdentity.bluRayPlaylist(disc: disc, playlistID: 42) == .bluRayPlaylist(disc: disc, playlistID: 42))
        #expect(VersionedMediaIdentity.bluRayPlaylist(disc: disc, playlistID: 42) != .bluRayPlaylist(disc: disc, playlistID: 43))

        let title = BluRayTitleItem(playlistID: .init(rawValue: 42), ordinal: 7, displayName: "Bonus Feature", durationSeconds: 6_005.25, isMain: false)
        #expect(BluRayTitleAccessibility.label(for: title, durationText: "1 hr 40 min") == "Bonus Feature, Duration 1 hr 40 min")
        #expect(FileListGroup.Item.video(title: "Feature", fileSize: "1 GB", duration: "2 hr").resolvedAccessibilityLabel == "Feature")

        let reference = FileBrowsingDomain.MediaReference(name: "Feature.iso", locator: .sourceItem(dataSourceID: UUID(), path: "/Feature.iso"), content: .bluRayDisc)
        let encoded = try JSONEncoder().encode(reference)
        #expect(try JSONDecoder().decode(FileBrowsingDomain.MediaReference.self, from: encoded).content == .bluRayDisc)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "content")
        #expect(try JSONDecoder().decode(FileBrowsingDomain.MediaReference.self, from: try JSONSerialization.data(withJSONObject: legacy)).content == .mediaFile)
    }

    @Test("directory manifests follow authored control bytes and local BDMV detection accepts parent or BDMV")
    func directoryManifestAndLocalDetection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "enchron-manifest-\(UUID().uuidString)", directoryHint: .isDirectory)
        let playlistDir = root.appending(path: "BDMV/PLAYLIST", directoryHint: .isDirectory)
        let clipDir = root.appending(path: "BDMV/CLIPINF", directoryHint: .isDirectory)
        let bdmv = root.appending(path: "BDMV", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: playlistDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: clipDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("INDX0200".utf8).write(to: bdmv.appending(path: "index.bdmv"))
        let playlistURL = playlistDir.appending(path: "00042.mpls")
        try Data("playlist-a".utf8).write(to: playlistURL)
        try Data("clip-info".utf8).write(to: clipDir.appending(path: "00001.clpi"))
        let clip = BluRayClip(clipID: "00001", startTimeSeconds: 0, inTimeSeconds: 1, outTimeSeconds: 11, byteStart: 192, byteEnd: 1_920, packetCount: 10, streams: [])
        let firstTitle = BluRayDiscTitle(playlistID: .init(rawValue: 42), ordinal: 0, durationSeconds: 10, clips: [clip])
        let reorderedTitle = BluRayDiscTitle(playlistID: .init(rawValue: 42), ordinal: 99, durationSeconds: 10, clips: [clip])
        let first = await BluRayCatalogProjectionLoader.canonicalManifest(for: [firstTitle], source: .url(root))
        let reordered = await BluRayCatalogProjectionLoader.canonicalManifest(for: [reorderedTitle], source: .url(root))
        try Data("playlist-b".utf8).write(to: playlistURL)
        let changed = await BluRayCatalogProjectionLoader.canonicalManifest(for: [firstTitle], source: .url(root))
        #expect(first == reordered && first != changed)
        #expect(LocalDataSourceAdapter.bluRayDiscRootURL(for: root) == root)
        #expect(LocalDataSourceAdapter.bluRayDiscRootURL(for: bdmv) == bdmv)
        #expect(LocalDataSourceAdapter.bluRayDiscRootURL(for: root.appending(path: "ordinary", directoryHint: .isDirectory)) == nil)
    }

    @Test("a looping play-all route is excluded while a stream variant stays listed")
    func playAllExcluded() throws {
        func clip(_ id: String, _ seconds: Double, audio: UInt16? = nil) -> BluRayClip {
            var streams = [BluRayStream(pid: 4113, codingType: 27, kind: .video, language: nil)]
            if let audio { streams.append(.init(pid: audio, codingType: 129, kind: .audio, language: nil)) }
            return BluRayClip(clipID: id, startTimeSeconds: 0, inTimeSeconds: 0, outTimeSeconds: seconds, byteStart: 0, byteEnd: 192, packetCount: 1, streams: streams)
        }
        let titles = try LoadedBluRayCatalog(catalog: .init(titles: [
            .init(playlistID: .init(rawValue: 800), ordinal: 0, optionalName: nil, durationSeconds: 8_862, isMain: true, clips: [clip("00340", 8_862)]),
            .init(playlistID: .init(rawValue: 801), ordinal: 1, optionalName: nil, durationSeconds: 8_862, isMain: false, clips: [clip("00340", 8_862, audio: 4353)]),
            .init(playlistID: .init(rawValue: 20), ordinal: 2, optionalName: nil, durationSeconds: 13_346, isMain: false, clips: (0..<8).map { clip($0.isMultiple(of: 2) ? "00336" : "00337", 1_668) })
        ]), manifest: Data()).present(sourceName: "Disc.iso", identity: nil).1
        #expect(titles.map(\.playlistID.rawValue) == [800, 801])
    }

    @MainActor
    @Test("a film disc browses, filters, selects titles, resolves local paths, and survives corrupt ISOs")
    func discBrowsingAndSelection() async throws {
        let image = FileBrowsingDomain.MediaFile(
            name: "Feature.iso", sizeInBytes: 1_024, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
            fileExtension: "iso", url: URL(fileURLWithPath: "/fixture/Feature.iso")
        )
        let source = StubRemoteAdapter(initialStatus: .connected, files: [image])
        var captured: MediaPlaybackItem?
        let viewModel = FileBrowsingViewModel(localDataSource: source, bluRayCatalogAtURL: { _ in
            BluRayDiscCatalog(titles: [Self.rawTitle(id: 8, duration: 6_005.25, main: true), Self.rawTitle(id: 42, name: "Behind the scenes", duration: 602.5)])
        }, onPlayFile: { captured = $0 })
        await viewModel.loadFiles()
        await viewModel.openBluRayDisc(for: image)
        #expect(viewModel.currentBluRayTitles.map(\.playlistID.rawValue) == [8, 42])
        #expect(viewModel.currentBluRayTitles.map(\.durationSeconds) == [6_005.25, 602.5])
        #expect(viewModel.currentBluRayTitles.map(\.displayName) == ["Feature", "Behind the scenes"])
        #expect(viewModel.currentBluRayGroups.isEmpty && viewModel.isBrowsingBluRayDisc && viewModel.canNavigateUp && viewModel.currentLevelHasSettled)

        for (query, expected) in [(" Feature ", [UInt32(8)]), ("BEHIND", [42]), ("unavailable title", []), (" ", [8, 42])] {
            viewModel.searchText = query
            #expect(viewModel.displayedBluRayTitles.map(\.playlistID.rawValue) == expected)
        }
        viewModel.openBluRayGroup(.additional)
        #expect(viewModel.currentBluRayTitles.map(\.playlistID.rawValue) == [8, 42] && viewModel.currentBluRayGroups.isEmpty)
        await viewModel.navigateUp()
        #expect(!viewModel.isBrowsingBluRayDisc)
        await viewModel.navigateForward()
        #expect(viewModel.currentBluRayTitles.map(\.playlistID.rawValue) == [8, 42])

        viewModel.selectBluRayTitle(try #require(viewModel.currentBluRayTitles.last))
        let item = try #require(captured)
        #expect(item.url == image.url && item.selection == .bluRayPlaylist(.init(rawValue: 42), source: .url(image.url)) && item.displayName == "Behind the scenes")

        let sourceID = UUID()
        let resolverVM = FileBrowsingViewModel(localDataSource: source, localDataSourceID: sourceID, onPlayFile: { _ in })
        let ref = FileBrowsingDomain.MediaReference(name: "Disc.iso", locator: .sourceItem(dataSourceID: sourceID, path: "/Volumes/media/Disc.iso"), content: .bluRayDisc)
        let resolved = try await resolverVM.resolveSourceItem(dataSourceID: sourceID, path: "/Volumes/media/Disc.iso", reference: ref)
        #expect(resolved.url.isFileURL && resolved.url.path == "/Volumes/media/Disc.iso")

        let corruptVM = FileBrowsingViewModel(localDataSource: source, bluRayCatalogAtURL: { _ in throw TestDiscError.corrupt }, onPlayFile: { _ in })
        await corruptVM.loadFiles()
        await corruptVM.openBluRayDisc(for: image)
        #expect(corruptVM.isBrowsingBluRayDisc == false && corruptVM.lastErrorMessage == "The Blu-ray disc is damaged or incomplete." && corruptVM.files == [image])
    }

    private nonisolated static func rawTitle(id: UInt32, name: String? = nil, duration: Double, main: Bool = false) -> BluRayDiscTitle {
        bluRayTitle(id, seconds: duration, name: name, isMain: main, clips: [bluRayClip(String(format: "%05u", id), seconds: duration)])
    }
}

private enum TestDiscError: LocalizedError {
    case corrupt
    var errorDescription: String? { "The Blu-ray disc is damaged or incomplete." }
}
