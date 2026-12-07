import CoreGraphics
import DesignSystem
import Foundation
import MediaSource
import Synchronization
import Testing

struct MediaSourceDomainContractTests {
    #if DEBUG
    @Test("artwork debug identity, snapshot, clear, and file URL modification stamps stay accurate")
    func artworkStoreIdentityAndModificationStamps() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtworkStore(debugRootURL: root)
        let key = ArtworkKey(mediaStorageKey: MediaIdentity.localPathFallback(canonicalPath: "/regression/artwork.mkv").storageKey)
        #expect(store.fileURL(for: key) == nil)
        let image = try makeTestImage(fillWidth: 4, color: CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        let current = try store.debugEncodedIdentity(image, for: key)
        try store.store(image, for: key)
        let stored = try #require(store.debugStoredIdentity(for: key))
        #expect(current == stored && current.artworkKey == key.debugStorageKey && current.width == 4 && current.height == 4 && current.bytes > 0)

        let populated = store.debugSnapshot()
        #expect(populated.schema == ArtworkStoreDebugSnapshot.schemaValue && populated.entryCount == 1 && populated.invalidFileCount == 0 && populated.totalBytes == Int64(stored.bytes))
        #expect(populated.entries == [ArtworkStoreDebugEntry(artworkKey: key.debugStorageKey, digest: stored.digest, bytes: Int64(stored.bytes), hasValidStorageName: true)])

        let firstURL = try #require(store.fileURL(for: key))
        #expect(firstURL.isFileURL && FileManager.default.fileExists(atPath: firstURL.path))
        let firstStamp = try #require(firstURL.fragment.flatMap(Int.init))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: firstURL.path)
        let secondURL = try #require(store.fileURL(for: key))
        #expect(secondURL.path == firstURL.path && secondURL.fragment == "1700000000000" && secondURL.fragment.flatMap(Int.init) != firstStamp)

        await store.clear()
        let empty = store.debugSnapshot()
        #expect(empty.storeIdentity == populated.storeIdentity && empty.entryCount == 0 && empty.entries.isEmpty && empty.totalBytes == 0 && empty.digest != populated.digest)
    }

    @Test("container index debug snapshot binds exact revision files and clears cleanly")
    func containerIndexDebugSnapshotBindsExactRevisionFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ContainerIndexCache(debugRootURL: root)
        let revisionKey = String(repeating: "a", count: 64)
        let revisionRoot = root.appending(path: revisionKey, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: revisionRoot, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: revisionRoot.appending(path: "0-3.bin"))
        try Data("3".utf8).write(to: revisionRoot.appending(path: "length.txt"))

        let populated = cache.debugSnapshot()
        #expect(populated.schema == ContainerIndexDebugSnapshot.schemaValue && populated.entryCount == 1 && populated.entries.count == 1)
        #expect(populated.entries[0].contentRevision == "sha256:\(revisionKey)" && populated.entries[0].bytes == 4 && populated.entries[0].contentLength == 3)
        #expect(populated.entries[0].ranges == [ContainerIndexDebugRange(lowerBound: 0, upperBoundExclusive: 3, bytes: 3)])
        #expect(populated.entries[0].invalidFileCount == 0 && populated.entries[0].digest.hasPrefix("sha256:") && populated.digest.hasPrefix("sha256:"))

        await cache.clear()
        let empty = cache.debugSnapshot()
        #expect(empty.cacheIdentity == populated.cacheIdentity && empty.entryCount == 0 && empty.entries.isEmpty && empty.totalBytes == 0 && empty.digest != populated.digest)
    }
    #endif

    @Test("natural media ordering, idempotent lease release, and alpha artwork round-trip")
    func orderingLeaseAndAlphaArtwork() throws {
        let collection = try ["Episode 10", "Episode 2", "Episode 01"].enumerated().map { idx, name in
            (name: name, id: try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000\(idx)")))
        }
        let ordered = collection.sorted { NaturalMediaNameOrder.lessThan($0.name, id: $0.id, $1.name, id: $1.id) }
        #expect(ordered.map(\.name) == ["Episode 01", "Episode 2", "Episode 10"])

        let releases = Mutex(0)
        let lease = MediaAccessLease { releases.withLock { $0 += 1 } }
        lease.release()
        lease.release()
        #expect(releases.withLock { $0 } == 1)

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtworkStore(debugRootURL: root)
        let key = ArtworkKey(remoteImageURL: try #require(URL(string: "https://emby.test/Items/1/Images/Logo")))
        let image = try makeTestImage(fillWidth: 2, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        #expect(ArtworkStore.carriesAlpha(image))
        try store.store(image, for: key)
        let restored = try #require(store.image(for: key))
        #expect(ArtworkStore.carriesAlpha(restored))
        let pixels = try #require(restored.dataProvider?.data as Data?)
        #expect(pixels[3] == 255 && pixels[3 * restored.bitsPerPixel / 8 + 3] == 0)
    }

    private func makeTestImage(fillWidth: CGFloat, color: CGColor) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: fillWidth, height: 4))
        return try #require(context.makeImage())
    }
}
