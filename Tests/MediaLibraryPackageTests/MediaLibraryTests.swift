import Foundation
import Testing
@testable import MediaLibrary

struct MediaLibraryTests {
    @Test("virtual library operations add, move, batch-edit, rename, delete, and advance order without touching sources")
    func virtualLibraryOperations() throws {
        var library = FileBrowsingDomain.MediaLibrary()
        let inbox = try library.createFolder(named: "Inbox")
        let series = try library.createFolder(named: "Untitled")
        let season = try library.createFolder(named: "Season 1", in: series.id)
        let first = FileBrowsingDomain.MediaReference(name: "Episode 01.mkv", locator: .file(bookmark: Data([0x01, 0x02]), relativePath: "Season 1/Episode 01.mkv"))
        let second = FileBrowsingDomain.MediaReference(name: "Episode 02.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "photos-local-id"))
        let keepSourceID = UUID()
        let keep = FileBrowsingDomain.MediaReference(name: "Keep.mov", locator: .sourceItem(dataSourceID: keepSourceID, path: "/Keep.mov"))
        try library.add(first, to: inbox.id)
        try library.add(second, to: inbox.id)
        try library.add(keep, to: inbox.id)
        #expect(library.folders(in: nil) == [inbox, series] && library.references(in: inbox.id).first?.locator == first.locator)

        try library.moveReference(second.id, to: season.id)
        #expect(library.references(in: season.id).first?.locator == second.locator)
        try library.moveReferences([first.id], to: season.id)
        #expect(Set(library.references(in: season.id).map(\.id)) == [first.id, second.id])
        #expect(library.references(in: inbox.id) == [keep])
        #expect(library.nextReference(after: first.id) == second && library.nextReference(after: second.id) == nil)

        try library.renameFolder(series.id, to: "Series")
        #expect(library.folder(id: series.id)?.name == "Series")

        library.removeReference(second.id)
        #expect(library.references(in: season.id) == [first])
        library.removeReferences([first.id])
        #expect(library.references(in: season.id).isEmpty && library.references(in: inbox.id) == [keep])
        #expect(keep.locator == .sourceItem(dataSourceID: keepSourceID, path: "/Keep.mov"))

        library.removeFolder(series.id)
        #expect(library.folder(id: series.id) == nil && library.folder(id: season.id) == nil && library.references(in: season.id).isEmpty)
    }

    @Test("media library persists external locators and drops only unreadable persisted entries")
    func persistenceAndPartialRecovery() throws {
        let suiteName = "app.enchron.tests.media-library.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "enchron.mediaLibrary"
        let store = UserDefaultsMediaLibraryStore(defaults: defaults, key: key)
        var original = FileBrowsingDomain.MediaLibrary()
        let folder = try original.createFolder(named: "Mixed Sources")
        try original.add(.init(name: "Local.mov", locator: .file(bookmark: Data([0xA1]), relativePath: "Local.mov")), to: folder.id)
        try original.add(.init(name: "Remote.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "/Remote.mkv")), to: folder.id)
        try store.save(original)
        #expect(try store.load() == original)

        let json = """
        {"allFolders":[{"id":"11111111-1111-1111-1111-111111111111","name":"Mixed Sources","parentID":null}],
         "entries":[
          {"folderID":"11111111-1111-1111-1111-111111111111","reference":{"id":"22222222-2222-2222-2222-222222222222","name":"Local.mov",
            "locator":{"file":{"bookmark":"AQ==","relativePath":"Local.mov"}},"sizeInBytes":0,"modifiedAt":0,"fileExtension":"mov","remoteEntityTag":null,"remoteSourceKey":null}},
          {"folderID":"11111111-1111-1111-1111-111111111111","reference":{"id":"33333333-3333-3333-3333-333333333333","name":"Photos.mov",
            "locator":{"photoAsset":{"localIdentifier":"asset-id"}},"sizeInBytes":0,"modifiedAt":0,"fileExtension":"mov","remoteEntityTag":null,"remoteSourceKey":null}},
          {"folderID":"11111111-1111-1111-1111-111111111111","reference":{"id":"44444444-4444-4444-4444-444444444444","name":"Remote.mkv",
            "locator":{"sourceItem":{"dataSourceID":"55555555-5555-5555-5555-555555555555","path":"/Remote.mkv"}},"sizeInBytes":0,"modifiedAt":0,"fileExtension":"mkv",
            "remoteEntityTag":null,"remoteSourceKey":null}}],
         "importedDirectories":[]}
        """
        defaults.set(Data(json.utf8), forKey: key)
        let loaded = try store.load()
        let recovered = try #require(loaded.folders(in: nil).first)
        #expect(recovered.name == "Mixed Sources" && Set(loaded.references(in: recovered.id).map(\.name)) == ["Local.mov", "Remote.mkv"])
    }

    @MainActor
    @Test("a folder bookmark uses minimal options and resolves the original child without copying")
    func folderBookmarkResolution() throws {
        #expect(SecurityScopedFileReferenceResolver.bookmarkCreationOptions == .minimalBookmark)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let video = root.appending(path: "Season 1/Episode 01.mkv")
        try fm.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x01, 0x02]).write(to: video)
        defer { try? fm.removeItem(at: root) }
        let resolved = try SecurityScopedFileReferenceResolver().resolve(
            bookmark: root.bookmarkData(options: SecurityScopedFileReferenceResolver.bookmarkCreationOptions),
            relativePath: "Season 1/Episode 01.mkv"
        )
        #expect(resolved.url.standardizedFileURL == video.standardizedFileURL)
        #expect(fm.fileExists(atPath: root.appending(path: "App Library/Episode 01.mkv").path) == false)
    }
}
