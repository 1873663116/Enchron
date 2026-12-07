import CoreGraphics
import DesignSystem
import Foundation
import MediaSource
import Testing
@testable import MediaLibrary

struct MediaLibraryBehaviorTests {
    #if DEBUG
    @Test("artwork URLs stay known for folders the user has already visited")
    @MainActor
    func artworkURLsStayKnownAcrossFolderChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let artworkStore = ArtworkStore(debugRootURL: root)
        var library = FileBrowsingDomain.MediaLibrary()
        let first = try library.createFolder(named: "First")
        let second = try library.createFolder(named: "Second")
        let sourceID = UUID()
        let played = FileBrowsingDomain.MediaReference(name: "Played.mkv", locator: .sourceItem(dataSourceID: sourceID, path: "played"))
        let unplayed = FileBrowsingDomain.MediaReference(name: "Unplayed.mkv", locator: .sourceItem(dataSourceID: sourceID, path: "unplayed"))
        try library.add(played, to: first.id)
        try library.add(unplayed, to: second.id)
        let identity = MediaIdentity.remote(sourceKey: played.remoteSourceKey ?? "legacy:\(sourceID.uuidString.lowercased())", canonicalPath: "played")
        let context = try #require(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        try artworkStore.store(try #require(context.makeImage()), for: ArtworkKey(mediaStorageKey: identity.storageKey))

        let viewModel = MediaLibraryViewModel(
            store: UserDefaultsMediaLibraryStore(defaults: .standard), resolver: MediaReferenceResolver(),
            artworkStore: artworkStore, initialLibrary: library, onPlay: { _ in }
        )
        viewModel.open(first)
        await viewModel.loadViewingStatesForCurrentFolder()
        let playedURL = try #require(viewModel.artworkURL(for: played))
        #expect(playedURL.isFileURL)
        viewModel.navigateToRoot()
        viewModel.open(second)
        await viewModel.loadViewingStatesForCurrentFolder()
        #expect(viewModel.artworkURL(for: played) == playedURL && viewModel.artworkURL(for: unplayed) == nil)
        viewModel.forgetArtwork()
        #expect(viewModel.artworkURL(for: played) == nil)
    }
    #endif

    @Test("folder names are normalized, unique per parent, reject blanks, and preserve state on duplicate rename")
    func folderNamingRules() throws {
        var library = FileBrowsingDomain.MediaLibrary()
        #expect(throws: FileBrowsingDomain.MediaLibrary.LibraryError.emptyFolderName) { try library.createFolder(named: " \n ") }
        #expect(library.folders(in: nil).isEmpty)

        let series = try library.createFolder(named: "  Series  ")
        #expect(series.name == "Series")
        #expect(throws: FileBrowsingDomain.MediaLibrary.LibraryError.duplicateFolderName) { try library.createFolder(named: "series") }
        #expect(library.folders(in: nil) == [series])

        let archive = try library.createFolder(named: "Archive")
        #expect(throws: FileBrowsingDomain.MediaLibrary.LibraryError.duplicateFolderName) { try library.renameFolder(archive.id, to: " series ") }
        #expect(library.folder(id: series.id)?.name == "Series" && library.folder(id: archive.id)?.name == "Archive")

        let first = try library.createFolder(named: "Favorites", in: series.id)
        let second = try library.createFolder(named: "favorites", in: archive.id)
        #expect(library.folders(in: series.id) == [first] && library.folders(in: archive.id) == [second])
    }

    @Test("moving, batch-managing, and removing folders preserve identity and rehome subtree references")
    func referenceAndFolderMutations() throws {
        var library = FileBrowsingDomain.MediaLibrary()
        let folder = try library.createFolder(named: "Watch Later")
        let film = FileBrowsingDomain.MediaReference(name: "Film.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "film"))
        try library.add(film)
        try library.moveReference(film.id, to: folder.id)
        #expect(library.references(in: nil).isEmpty && library.references(in: folder.id) == [film])

        let first = FileBrowsingDomain.MediaReference(name: "First.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "first"))
        let second = FileBrowsingDomain.MediaReference(name: "Second.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "second"))
        let keep = FileBrowsingDomain.MediaReference(name: "Keep.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "keep"))
        try library.add(first)
        try library.add(second)
        try library.add(keep)
        try library.moveReferences([first.id, second.id], to: folder.id)
        #expect(library.references(in: nil) == [keep] && library.references(in: folder.id) == [film, first, second])
        library.removeReferences([first.id, second.id])
        #expect(library.references(in: folder.id) == [film] && library.references(in: nil) == [keep])

        let top = try library.createFolder(named: "Series")
        let child = try library.createFolder(named: "Season 1", in: top.id)
        try library.add(.init(name: "Episode 01.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "/Series/Episode 01.mkv")), to: child.id)
        library.removeFolder(top.id)
        #expect(library.folder(id: top.id) == nil && library.folder(id: child.id) == nil && library.references(in: child.id).isEmpty)

        let destination = try library.createFolder(named: "Library")
        let removedRoot = try library.createFolder(named: "Series", in: destination.id)
        let descendant = try library.createFolder(named: "Season 1", in: removedRoot.id)
        let direct = FileBrowsingDomain.MediaReference(name: "Special.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "/Series/Special.mkv"))
        let nested = FileBrowsingDomain.MediaReference(name: "Episode 01.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "/Series/Season 1/Episode 01.mkv"))
        try library.add(direct, to: removedRoot.id)
        try library.add(nested, to: descendant.id)
        library.removeFolder(removedRoot.id)
        #expect(library.folder(id: removedRoot.id) == nil && library.folder(id: descendant.id) == nil)
        #expect(library.references(in: destination.id) == [direct, nested])
    }

    @Test("folder organization persists, legacy libraries decode, and search matches visible names")
    func persistenceAndSearch() throws {
        let suiteName = "app.enchron.tests.media-library.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsMediaLibraryStore(defaults: defaults)
        var library = FileBrowsingDomain.MediaLibrary()
        let parent = try library.createFolder(named: "Series")
        _ = try library.createFolder(named: "Season 1", in: parent.id)
        try store.save(library)
        #expect(try store.load() == library)
        #expect(try JSONDecoder().decode(FileBrowsingDomain.MediaLibrary.self, from: Data(#"{"allFolders":[],"entries":[]}"#.utf8)) == FileBrowsingDomain.MediaLibrary())

        let reference = FileBrowsingDomain.MediaReference(name: "The Matrix.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "matrix"))
        #expect(MediaLibrarySearch.matches(reference, query: " matrix ") && MediaLibrarySearch.matches(reference, query: "MATRIX") && !MediaLibrarySearch.matches(reference, query: "mkv"))
        let folder = FileBrowsingDomain.LibraryFolder(name: "Season 01.mkv")
        #expect(MediaLibrarySearch.matches(folder, query: "01.MKV") && !MediaLibrarySearch.matches(folder, query: "season 02"))
    }

    @MainActor
    @Test("library navigation restores locations through back and forward history")
    func libraryNavigationRestoresLocations() throws {
        var library = FileBrowsingDomain.MediaLibrary()
        let series = try library.createFolder(named: "Series")
        let season = try library.createFolder(named: "Season 1", in: series.id)
        let episode = FileBrowsingDomain.MediaReference(name: "Episode 01.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "episode-01"))
        try library.add(episode, to: season.id)
        let viewModel = MediaLibraryViewModel(store: UserDefaultsMediaLibraryStore(defaults: .standard), resolver: MediaReferenceResolver(), initialLibrary: library, onPlay: { _ in })
        viewModel.open(series)
        viewModel.open(season)
        #expect(viewModel.currentFolderName == "Season 1" && viewModel.references == [episode])
        viewModel.navigateBack()
        #expect(viewModel.currentFolderName == "Series" && viewModel.folders == [season] && viewModel.canNavigateForward)
        viewModel.navigateForward()
        #expect(viewModel.currentFolderName == "Season 1" && viewModel.references == [episode])
    }

    @MainActor
    @Test("directory import preserves hierarchy, stays idempotent, rejects traversal, and saves atomically")
    func directoryImportContracts() async throws {
        let fixture = try DirectoryImportFixture.make()
        defer { fixture.remove() }
        let store = UserDefaultsMediaLibraryStore(defaults: fixture.defaults)
        let viewModel = MediaLibraryViewModel(store: store, resolver: MediaReferenceResolver(), onPlay: { _ in })
        await viewModel.addFolder(fixture.root)
        let importedRoot = try #require(viewModel.folders.count == 1 ? viewModel.folders.first : nil)
        #expect(importedRoot.name == "TestMedia" && viewModel.references.isEmpty)
        let firstLibrary = viewModel.library

        await viewModel.addFolder(fixture.root)
        #expect(viewModel.library == firstLibrary && viewModel.folders == [importedRoot])
        #expect(try store.load() == firstLibrary)
        let relativePaths: [String] = viewModel.allFolders.flatMap { folder in
            viewModel.library.references(in: folder.id).compactMap { if case .file(_, let rel) = $0.locator { rel } else { nil } }
        }
        #expect(relativePaths.count == Set(relativePaths).count && relativePaths.count == 3)

        viewModel.open(importedRoot)
        #expect(Set(viewModel.folders.map(\.name)) == ["Empty", "Season 01"] && viewModel.references.map(\.name) == ["Root Movie.mp4"])
        viewModel.open(try #require(viewModel.folders.first { $0.name == "Season 01" }))
        #expect(viewModel.folders.map(\.name) == ["Bonus"] && viewModel.references.map(\.name) == ["Episode 01.mkv"])
        viewModel.open(try #require(viewModel.folders.first))
        let bonusRef = try #require(viewModel.references.first)
        #expect(bonusRef.name == "Behind the Scenes.mov" && bonusRef.fileExtension == "mov")
        guard case .file(_, let relPath) = bonusRef.locator else {
            Issue.record("The imported video did not retain its folder bookmark locator.")
            return
        }
        #expect(relPath == "Season 01/Bonus/Behind the Scenes.mov")

        let resolver = SecurityScopedFileReferenceResolver()
        #expect(throws: SecurityScopedFileReferenceResolver.ResolutionError.unavailable) {
            try resolver.resolve(bookmark: fixture.root.bookmarkData(options: SecurityScopedFileReferenceResolver.bookmarkCreationOptions), relativePath: "../Outside/Escape.mp4")
        }

        let failingVM = MediaLibraryViewModel(store: StubMediaLibraryStore(shouldFailSave: true), resolver: MediaReferenceResolver(), onPlay: { _ in })
        await failingVM.addFolder(fixture.root)
        #expect(failingVM.library == FileBrowsingDomain.MediaLibrary() && failingVM.lastErrorMessage != nil)
    }
}

private struct DirectoryImportFixture {
    let root: URL
    let defaults: UserDefaults
    let suiteName: String

    static func make() throws -> Self {
        let fm = FileManager.default
        let container = fm.temporaryDirectory.appending(path: "enchron-directory-import-\(UUID().uuidString)", directoryHint: .isDirectory)
        let root = container.appending(path: "TestMedia", directoryHint: .isDirectory)
        let outside = container.appending(path: "Outside", directoryHint: .isDirectory)
        let season = root.appending(path: "Season 01", directoryHint: .isDirectory)
        let bonus = season.appending(path: "Bonus", directoryHint: .isDirectory)
        for dir in [bonus, root.appending(path: "Empty", directoryHint: .isDirectory), outside] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data([0x01]).write(to: root.appending(path: "Root Movie.mp4"))
        try Data([0x02]).write(to: season.appending(path: "Episode 01.mkv"))
        try Data([0x03]).write(to: bonus.appending(path: "Behind the Scenes.mov"))
        try Data([0x04]).write(to: root.appending(path: "Notes.txt"))
        try Data([0x05]).write(to: outside.appending(path: "Escape.mp4"))
        try fm.createSymbolicLink(at: root.appending(path: "Escape", directoryHint: .isDirectory), withDestinationURL: outside)
        let suiteName = "app.enchron.tests.directory-import.\(UUID().uuidString)"
        return Self(root: root, defaults: try #require(UserDefaults(suiteName: suiteName)), suiteName: suiteName)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
        defaults.removePersistentDomain(forName: suiteName)
    }
}

final class StubMediaLibraryStore: MediaLibraryStoring, @unchecked Sendable {
    struct SaveFailure: Error {}
    private let shouldFailSave: Bool
    init(shouldFailSave: Bool = false) { self.shouldFailSave = shouldFailSave }
    func load() throws -> FileBrowsingDomain.MediaLibrary { .init() }
    func save(_: FileBrowsingDomain.MediaLibrary) throws { if shouldFailSave { throw SaveFailure() } }
}
