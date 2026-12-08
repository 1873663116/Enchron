import CoreGraphics
@testable import DesignSystem
import Foundation
import ImageIO
import MediaSource
import Synchronization
import Testing
@testable import MediaServer

#if DEBUG
@Suite("Emby artwork evidence loader", .serialized)
struct EmbyArtworkEvidenceLoaderTests {
    @Test("Plex artwork evidence reads pixels without exposing its token")
    func plexArtwork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = try jpegData()
        ArtworkEvidenceStubProtocol.setHandler { try domainHTTPResponse($0, headers: ["Content-Type": "image/jpeg"], data: payload) }
        defer { ArtworkEvidenceStubProtocol.setHandler(nil) }
        let loader = MediaServerArtworkEvidenceLoader(store: ArtworkStore(debugRootURL: root), session: ArtworkEvidenceStubProtocol.session())
        let url = try #require(URL(string: "http://example.test/library/metadata/21/thumb/100?X-Plex-Token=secret"))
        let evidence = await loader.load(.init(itemID: .init(rawValue: "21"), imageType: .primary, imageTag: .init(rawValue: "/library/metadata/21/thumb/100"), url: url))
        #expect(evidence.network.value?.statusCode == 200)
        #expect(evidence.sanitizedRequestURL == "http://example.test/library/metadata/21/thumb/100")
        #expect(evidence.persistedCache.value?.width == 4)
        #expect(evidence.alternateTagCacheKey != evidence.cacheKey)
    }

    @Test("prefetch stores into the display cache and a repeat load performs no second request", arguments: ["", "/emby"])
    func prefetchAndDisplayShareOneCachePath(prefix: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtworkStore(debugRootURL: root)
        let payload = try jpegData()
        let requestCount = Mutex(0)
        ArtworkEvidenceStubProtocol.setHandler { request in
            requestCount.withLock { $0 += 1 }
            return try domainHTTPResponse(request, headers: ["Content-Type": "image/jpeg"], data: payload)
        }
        defer { ArtworkEvidenceStubProtocol.setHandler(nil) }
        let loader = MediaServerArtworkEvidenceLoader(store: store, session: ArtworkEvidenceStubProtocol.session())
        let url = try #require(URL(string: "http://example.test\(prefix)/Items/episode/Images/Primary?api_key=secret&Tag=tag-a&MaxWidth=420"))
        let request = MediaServerArtworkLoadRequest(itemID: .init(rawValue: "episode"), imageType: .primary, imageTag: .init(rawValue: "tag-a"), url: url)
        let first = await loader.load(request)
        let cacheKey = ArtworkKey(remoteImageURL: url)
        let alternateKey = ArtworkKey(remoteImageURL: try #require(URL(string: "http://example.test\(prefix)/Items/episode/Images/Primary?api_key=secret&Tag=tag-a-alternate&MaxWidth=420")))
        let displayed = store.image(for: cacheKey)
        let second = await loader.load(request)

        #expect(first.cacheHit.value == false)
        #expect(first.network.value?.statusCode == 200)
        #expect(first.network.value?.responseDigest.hasPrefix("sha256:") == true)
        #expect(first.persistedCache.value?.artworkKey == cacheKey.debugStorageKey)
        #expect(first.loopbackHitCount.value == 0)
        #expect(first.sanitizedRequestURL == "http://example.test\(prefix)/Items/episode/Images/Primary?Tag=tag-a&MaxWidth=420")
        #expect(first.cacheKey == cacheKey.debugStorageKey)
        #expect(first.alternateTagCacheKey == alternateKey.debugStorageKey)
        #expect(first.alternateTagCacheKey != first.cacheKey)
        #expect(displayed != nil)
        #expect(second.cacheHit.value == true)
        #expect(second.network.status == .notApplicable)
        #expect(second.persistedCache.value?.artworkKey == cacheKey.debugStorageKey)
        #expect(second.alternateTagCacheKey == first.alternateTagCacheKey)
        #expect(second.loopbackHitCount.status == .notApplicable)
        #expect(requestCount.withLock { $0 } == 1)
        #expect(first.sanitizedRequestURL?.contains("secret") == false)
    }

    @Test("ArtworkStore bounds memory cost, decodes eagerly with thumbnail cap, and preserves raw JPEG/PNG bytes")
    func artworkStoreBoundedCacheAndEagerDecode() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtworkStore(debugRootURL: root)
        #expect(store.memoryTotalCostLimit == 64 * 1024 * 1024)

        let rawJPEG = try jpegData(size: 16)
        let source = try #require(CGImageSourceCreateWithData(rawJPEG as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
        let jpegKey = ArtworkKey(namespace: "test", identity: "raw-jpeg")
        try store.store(decoded, rawData: rawJPEG, for: jpegKey)
        let storedJPEG = try #require(store.debugStoredIdentity(for: jpegKey))
        #expect(storedJPEG.bytes == rawJPEG.count)

        let freshStore = ArtworkStore(debugRootURL: root)
        let eagerFull = try #require(await freshStore.loadImage(for: jpegKey))
        #expect(eagerFull.width == 16 && eagerFull.height == 16)
        #expect(eagerFull.dataProvider?.data != nil)

        let thumb = try #require(freshStore.image(for: jpegKey, maxPixelSize: 8))
        #expect(max(thumb.width, thumb.height) <= 8)

        let rawPNG = try pngDataWithAlpha(size: 8)
        let pngSource = try #require(CGImageSourceCreateWithData(rawPNG as CFData, nil))
        let decodedPNG = try #require(CGImageSourceCreateImageAtIndex(pngSource, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
        let pngKey = ArtworkKey(namespace: "test", identity: "raw-png-alpha")
        try store.store(decodedPNG, rawData: rawPNG, for: pngKey)
        let storedPNG = try #require(store.debugStoredIdentity(for: pngKey))
        #expect(storedPNG.bytes == rawPNG.count)
        let restoredPNG = try #require(freshStore.image(for: pngKey))
        #expect(ArtworkStore.carriesAlpha(restoredPNG))
    }

    @Test("ArtworkImageLoader deduplicates concurrent URL fetches and caches provider disk hits")
    func artworkImageLoaderDeduplicatesAndCachesDiskHits() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtworkStore(debugRootURL: root)
        let payload = try jpegData(size: 8)
        let requestCount = Mutex(0)
        let providerCount = Mutex(0)
        ArtworkEvidenceStubProtocol.setHandler { request in
            requestCount.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.05)
            return try domainHTTPResponse(request, headers: ["Content-Type": "image/jpeg"], data: payload)
        }
        ArtworkImageLoader.clearCache()
        ArtworkNetworkConfiguration.use(
            session: ArtworkEvidenceStubProtocol.session(),
            imageProvider: { url in
                providerCount.withLock { $0 += 1 }
                return store.image(for: ArtworkKey(remoteImageURL: url))
            },
            imageStorer: { url, image in
                try store.store(image, for: ArtworkKey(remoteImageURL: url))
            }
        )
        defer {
            ArtworkEvidenceStubProtocol.setHandler(nil)
            ArtworkImageLoader.clearCache()
            ArtworkNetworkConfiguration.use(
                session: MediaSourceNetwork.shared.session,
                imageProvider: { ArtworkStore.shared.image(for: ArtworkKey(remoteImageURL: $0)) },
                imageStorer: { try ArtworkStore.shared.store($1, for: ArtworkKey(remoteImageURL: $0)) }
            )
        }

        let url = try #require(URL(string: "http://example.test/Items/coalesce/Images/Primary?Tag=v1"))
        let images = try await withThrowingTaskGroup(of: CGImage.self) { group in
            for _ in 0..<6 {
                group.addTask { try await ArtworkImageLoader.image(at: url) }
            }
            var collected: [CGImage] = []
            for try await image in group { collected.append(image) }
            return collected
        }
        #expect(images.count == 6)
        #expect(requestCount.withLock { $0 } == 1)
        #expect(store.debugStoredIdentity(for: ArtworkKey(remoteImageURL: url))?.bytes == payload.count)

        ArtworkImageLoader.clearCache()
        let beforeDiskHit = providerCount.withLock { $0 }
        let fromDisk = try await ArtworkImageLoader.image(at: url)
        let fromDecodedCache = try await ArtworkImageLoader.image(at: url)
        #expect(fromDisk.width == 8 && fromDecodedCache.width == 8)
        #expect(providerCount.withLock { $0 } == beforeDiskHit + 1)
        #expect(requestCount.withLock { $0 } == 1)
    }
}

private final class ArtworkEvidenceStubProtocol: DomainStubURLProtocol {}

private func jpegData(size: Int = 4) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

private func pngDataWithAlpha(size: Int) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: size / 2, height: size))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}
#endif
