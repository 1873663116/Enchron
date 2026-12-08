import CoreGraphics
import DesignSystem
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
}

private final class ArtworkEvidenceStubProtocol: DomainStubURLProtocol {}

private func jpegData() throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}
#endif
