import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

public struct ArtworkKey: Sendable, Equatable, Hashable {
    fileprivate let storageKey: String

    private static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public init(serverID: String, itemID: String, imageTag: String) {
        storageKey = Self.sha256Hex("emby|\(serverID)|\(itemID)|\(imageTag)")
    }

    public init(namespace: String, identity: String) {
        storageKey = Self.sha256Hex("\(namespace)|\(identity)")
    }

    public init(mediaStorageKey: String) { storageKey = "media-\(mediaStorageKey)" }

    public init(remoteImageURL: URL) {
        storageKey = Self.sha256Hex("alpha-aware|\(remoteImageURL.absoluteString)")
    }

    #if DEBUG
    public init?(debugStorageKey: String) {
        guard debugStorageKey.hasPrefix("media-"), debugStorageKey.count == 70,
              debugStorageKey.dropFirst(6).allSatisfy(\.isHexDigit) else { return nil }
        storageKey = debugStorageKey
    }
    public var debugStorageKey: String { storageKey }
    #endif
}

#if DEBUG
public struct ArtworkDebugIdentity: Sendable, Equatable {
    public let artworkKey, digest: String
    public let bytes, width, height: Int
    public init(artworkKey: String, digest: String, bytes: Int, width: Int, height: Int) {
        self.artworkKey = artworkKey; self.digest = digest; self.bytes = bytes; self.width = width; self.height = height
    }
}

public struct ArtworkStoreDebugEntry: Codable, Sendable, Equatable {
    public let artworkKey, digest: String
    public let bytes: Int64
    public let hasValidStorageName: Bool
    public init(artworkKey: String, digest: String, bytes: Int64, hasValidStorageName: Bool) {
        self.artworkKey = artworkKey; self.digest = digest; self.bytes = bytes; self.hasValidStorageName = hasValidStorageName
    }
}

public struct ArtworkStoreDebugSnapshot: Codable, Sendable, Equatable {
    public static let schemaValue = "enchron.regression.artwork-store-state@1"
    public let schema, storeIdentity, digest: String
    public let entryCount, invalidFileCount: Int
    public let entries: [ArtworkStoreDebugEntry]
    public let totalBytes: Int64

    public init(storeIdentity: String, digest: String, entries: [ArtworkStoreDebugEntry], invalidFileCount: Int) {
        self.schema = Self.schemaValue; self.storeIdentity = storeIdentity; self.digest = digest
        self.entryCount = entries.count; self.entries = entries
        self.totalBytes = entries.reduce(0) { $0 + $1.bytes }; self.invalidFileCount = invalidFileCount
    }
}
#endif

public final class ArtworkStore: @unchecked Sendable {
    public enum StoreError: Error { case encodingFailed }
    public static let shared = ArtworkStore()
    public static let memoryCostLimit = 64 * 1024 * 1024

    struct RawPayload: Sendable {
        let key: ArtworkKey
        let data: Data
        let typeIdentifier: String?
        let orientation: Int
    }

    @TaskLocal static var pendingRawPayload: RawPayload?

    private final class ImageBox: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let memory: NSCache<NSString, ImageBox> = {
        let cache = NSCache<NSString, ImageBox>()
        cache.totalCostLimit = ArtworkStore.memoryCostLimit
        return cache
    }()
    private let rootURL: URL
    private let queue = DispatchQueue(label: "app.enchron.artwork-store", qos: .utility, attributes: .concurrent)

    var memoryTotalCostLimit: Int { memory.totalCostLimit }

    public init(fileManager: FileManager = .default) {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        rootURL = caches.appending(path: "artwork", directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    #if DEBUG
    public init(debugRootURL: URL) {
        rootURL = debugRootURL.standardizedFileURL
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }
    #endif

    public func image(for key: ArtworkKey, maxPixelSize: Int? = nil) -> CGImage? {
        if let cached = cachedMemoryImage(for: key, maxPixelSize: maxPixelSize) { return cached }
        let image = queue.sync { () -> CGImage? in
            guard let data = try? Data(contentsOf: diskURL(for: key)) else { return nil }
            return Self.decode(data, maxPixelSize: maxPixelSize)
        }
        if let image {
            storeInMemory(image, for: key, maxPixelSize: maxPixelSize)
        }
        return image
    }

    public func loadImage(for key: ArtworkKey, maxPixelSize: Int? = nil) async -> CGImage? {
        if let cached = cachedMemoryImage(for: key, maxPixelSize: maxPixelSize) { return cached }
        let url = diskURL(for: key)
        let image = await withCheckedContinuation { continuation in
            queue.async {
                let decoded: CGImage? = (try? Data(contentsOf: url)).flatMap { Self.decode($0, maxPixelSize: maxPixelSize) }
                continuation.resume(returning: decoded)
            }
        }
        if let image {
            storeInMemory(image, for: key, maxPixelSize: maxPixelSize)
        }
        return image
    }

    public func fileURL(for key: ArtworkKey) -> URL? {
        let url = diskURL(for: key)
        return queue.sync {
            Self.stampedFileURL(url)
        }
    }

    public func loadFileURL(for key: ArtworkKey) async -> URL? {
        let url = diskURL(for: key)
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Self.stampedFileURL(url))
            }
        }
    }

    public func store(_ image: CGImage, for key: ArtworkKey) throws {
        let data: Data
        if let pending = Self.pendingRawPayload,
           pending.key == key,
           Self.rawDataMatchesContract(typeIdentifier: pending.typeIdentifier, orientation: pending.orientation, image: image) {
            data = pending.data
        } else {
            data = try Self.encodedData(image)
        }
        try writeEncodedData(data, image: image, for: key)
    }

    public func store(_ image: CGImage, rawData: Data, for key: ArtworkKey) throws {
        let data: Data
        if let source = CGImageSourceCreateWithData(rawData as CFData, nil) {
            let meta = Self.imageMetadata(from: source)
            if Self.rawDataMatchesContract(typeIdentifier: meta.typeIdentifier, orientation: meta.orientation, image: image) {
                data = rawData
            } else {
                data = try Self.encodedData(image)
            }
        } else {
            data = try Self.encodedData(image)
        }
        try writeEncodedData(data, image: image, for: key)
    }

    public func persist(_ image: CGImage, rawData: Data? = nil, for key: ArtworkKey) async throws {
        let data: Data
        if let rawData,
           let source = CGImageSourceCreateWithData(rawData as CFData, nil) {
            let meta = Self.imageMetadata(from: source)
            data = Self.rawDataMatchesContract(typeIdentifier: meta.typeIdentifier, orientation: meta.orientation, image: image)
                ? rawData
                : try Self.encodedData(image)
        } else {
            data = try Self.encodedData(image)
        }
        let targetURL = diskURL(for: key)
        let root = rootURL
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async(flags: .barrier) {
                do {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    try data.write(to: targetURL, options: .atomic)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        storeInMemory(image, for: key, maxPixelSize: nil)
    }

    private func writeEncodedData(_ data: Data, image: CGImage, for key: ArtworkKey) throws {
        try queue.sync(flags: .barrier) {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            try data.write(to: diskURL(for: key), options: .atomic)
        }
        storeInMemory(image, for: key, maxPixelSize: nil)
    }

    private func cachedMemoryImage(for key: ArtworkKey, maxPixelSize: Int?) -> CGImage? {
        if let maxPixelSize {
            if let scaled = memory.object(forKey: Self.memoryKey(for: key, maxPixelSize: maxPixelSize))?.image {
                return scaled
            }
            if let full = memory.object(forKey: key.storageKey as NSString)?.image,
               max(full.width, full.height) <= maxPixelSize {
                return full
            }
            return nil
        }
        return memory.object(forKey: key.storageKey as NSString)?.image
    }

    private func storeInMemory(_ image: CGImage, for key: ArtworkKey, maxPixelSize: Int?) {
        memory.setObject(
            ImageBox(image),
            forKey: Self.memoryKey(for: key, maxPixelSize: maxPixelSize),
            cost: Self.pixelCost(of: image)
        )
    }

    private static func memoryKey(for key: ArtworkKey, maxPixelSize: Int?) -> NSString {
        if let maxPixelSize {
            return "\(key.storageKey)|\(maxPixelSize)" as NSString
        }
        return key.storageKey as NSString
    }

    static func pixelCost(of image: CGImage) -> Int {
        max(1, image.width * image.height * 4)
    }

    static func decode(_ data: Data, maxPixelSize: Int?) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: true
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    static func imageMetadata(from source: CGImageSource) -> (typeIdentifier: String?, orientation: Int) {
        let typeIdentifier = CGImageSourceGetType(source) as String?
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
        return (typeIdentifier, orientation)
    }

    static func rawDataMatchesContract(typeIdentifier: String?, orientation: Int, image: CGImage) -> Bool {
        guard orientation == 1 else { return false }
        return carriesAlpha(image) ? typeIdentifier == "public.png" : typeIdentifier == "public.jpeg"
    }

    private static func stampedFileURL(_ url: URL) -> URL? {
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = String(Int(modified.timeIntervalSince1970 * 1000))
        return components?.url ?? url
    }

    public static func carriesAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    private static func encodedData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let alpha = carriesAlpha(image)
        guard let destination = CGImageDestinationCreateWithData(data, (alpha ? "public.png" : "public.jpeg") as CFString, 1, nil) else {
            throw StoreError.encodingFailed
        }
        let options: [CFString: Any] = alpha ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.72]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw StoreError.encodingFailed }
        return data as Data
    }

    #if DEBUG
    public func debugEncodedIdentity(_ image: CGImage, for key: ArtworkKey) throws -> ArtworkDebugIdentity {
        let data = try Self.encodedData(image)
        return ArtworkDebugIdentity(artworkKey: key.storageKey, digest: Self.digest(data), bytes: data.count, width: image.width, height: image.height)
    }

    public func debugStoredIdentity(for key: ArtworkKey) -> ArtworkDebugIdentity? {
        queue.sync {
            guard let data = try? Data(contentsOf: diskURL(for: key)),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return ArtworkDebugIdentity(artworkKey: key.storageKey, digest: Self.digest(data), bytes: data.count, width: image.width, height: image.height)
        }
    }

    public func debugSnapshot(fileManager: FileManager = .default) -> ArtworkStoreDebugSnapshot {
        queue.sync { [rootURL] in
            let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
            let files = (try? fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: Array(resourceKeys), options: [.skipsHiddenFiles])) ?? []
            let entries = files.compactMap { fileURL -> ArtworkStoreDebugEntry? in
                guard (try? fileURL.resourceValues(forKeys: resourceKeys).isRegularFile) == true,
                      let data = try? Data(contentsOf: fileURL) else { return nil }
                let isJPEG = fileURL.pathExtension == "jpg"
                let key = isJPEG ? fileURL.deletingPathExtension().lastPathComponent : fileURL.lastPathComponent
                let digestPart = key.hasPrefix("media-") ? key.dropFirst("media-".count) : key[...]
                let valid = isJPEG && digestPart.utf8.count == 64 && digestPart.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                return ArtworkStoreDebugEntry(artworkKey: key, digest: Self.digest(data), bytes: Int64(data.count), hasValidStorageName: valid)
            }.sorted { $0.artworkKey < $1.artworkKey }
            var hasher = SHA256()
            for entry in entries {
                hasher.update(data: Data("\(entry.artworkKey)\0\(entry.digest)\0\(entry.bytes)\0\(entry.hasValidStorageName)\n".utf8))
            }
            return ArtworkStoreDebugSnapshot(
                storeIdentity: Self.digest(SHA256.hash(data: Data(rootURL.standardizedFileURL.path.utf8))),
                digest: Self.digest(hasher.finalize()), entries: entries,
                invalidFileCount: entries.count { !$0.hasValidStorageName }
            )
        }
    }

    private static func digest(_ data: Data) -> String { digest(SHA256.hash(data: data)) }
    private static func digest(_ digest: SHA256.Digest) -> String { "sha256:" + digest.map { String(format: "%02x", $0) }.joined() }
    #endif

    public func diskUsageInBytes() async -> Int64 {
        await withCheckedContinuation { continuation in
            queue.async { [rootURL] in
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
                let urls = (try? FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: Array(keys))) ?? []
                let total = urls.reduce(into: Int64(0)) { result, url in
                    if let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true { result += Int64(v.fileSize ?? 0) }
                }
                continuation.resume(returning: total)
            }
        }
    }

    public func clear() async {
        memory.removeAllObjects()
        await withCheckedContinuation { continuation in
            queue.async(flags: .barrier) { [rootURL] in
                try? FileManager.default.removeItem(at: rootURL)
                try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
                continuation.resume()
            }
        }
    }

    private func diskURL(for key: ArtworkKey) -> URL { rootURL.appending(path: "\(key.storageKey).jpg") }
}
