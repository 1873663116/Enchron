import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

private struct ArtworkLoadsWhenVisibleKey: EnvironmentKey { static let defaultValue = false }

public extension EnvironmentValues {
    var artworkLoadsWhenVisible: Bool {
        get { self[ArtworkLoadsWhenVisibleKey.self] }
        set { self[ArtworkLoadsWhenVisibleKey.self] = newValue }
    }
}

public struct AsyncArtworkImage: View {
    private let url: URL?
    private let contentMode: ContentMode
    private let maxPixelSize: Int?
    private let onLoad: (() -> Void)?

    @Environment(\.artworkLoadsWhenVisible) private var loadsWhenVisible
    @State private var loadedImage: (url: URL, image: CGImage)?
    @State private var isVisible = false

    public init(url: URL?, contentMode: ContentMode = .fill, maxPixelSize: Int? = ArtworkImageLoader.decodedMaxPixelSize, onLoad: (() -> Void)? = nil) {
        self.url = url; self.contentMode = contentMode; self.maxPixelSize = maxPixelSize; self.onLoad = onLoad
    }

    public var body: some View {
        Group {
            if contentMode == .fill { Color.clear.overlay { artwork }.clipped() } else { artwork }
        }
        .animation(DesignTokens.AnimationToken.fadeIn, value: displayedImage?.url)
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            isVisible = visible
        }
        .task(id: activeURL) {
            loadedImage = nil
            guard let url = activeURL else { return }
            do {
                let image = try await ArtworkImageLoader.image(at: url, maxPixelSize: maxPixelSize)
                try Task.checkCancellation()
                loadedImage = (url, image)
                onLoad?()
            } catch {
                if !Task.isCancelled { loadedImage = nil }
            }
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if let displayedImage {
            Image(decorative: displayedImage.image, scale: 1).resizable().aspectRatio(contentMode: contentMode)
        } else if url == nil {
            ZStack {
                LinearGradient(
                    colors: [
                        DesignTokens.Theme.accent.opacity(DesignTokens.Surface.artworkPlaceholderOpacity),
                        DesignTokens.Surface.overlay,
                        DesignTokens.Theme.surfaceContainerHighest
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Image(systemName: "film.stack.fill").font(DesignTokens.SymbolSize.giant).foregroundStyle(DesignTokens.Surface.accessoryText)
            }
            .accessibilityHidden(true)
        }
    }

    private var activeURL: URL? { loadsWhenVisible && isVisible == false ? nil : url }

    private var displayedImage: (url: URL, image: CGImage)? {
        if let loadedImage, loadedImage.url == url { return loadedImage }
        guard let url, let cached = ArtworkImageLoader.cachedImage(at: url, maxPixelSize: maxPixelSize) else { return nil }
        return (url, cached)
    }
}

public enum ArtworkNetworkConfiguration {
    public typealias ImageProvider = @Sendable (URL) -> CGImage?
    public typealias ImageStorer = @Sendable (URL, CGImage) throws -> Void
    public typealias RawImageStorer = @Sendable (URL, Data, CGImage) throws -> Void

    nonisolated(unsafe) fileprivate static var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache.shared
        config.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: config)
    }()
    nonisolated(unsafe) fileprivate static var imageProvider: ImageProvider?
    nonisolated(unsafe) fileprivate static var imageStorer: ImageStorer?
    nonisolated(unsafe) fileprivate static var rawImageStorer: RawImageStorer?

    public static func use(
        session: URLSession,
        imageProvider: ImageProvider? = nil,
        imageStorer: ImageStorer? = nil,
        rawImageStorer: RawImageStorer? = nil
    ) {
        self.session = session
        self.imageProvider = imageProvider
        self.imageStorer = imageStorer
        self.rawImageStorer = rawImageStorer
    }
}

private struct ArtworkLoadKey: Hashable, Sendable {
    let url: URL
    let maxPixelSize: Int?
}

private actor ArtworkLoadCoalescer {
    private struct Entry {
        let id: UUID
        let task: Task<CGImage, Error>
        var waiters: Set<UUID>
    }

    private var inFlight: [ArtworkLoadKey: Entry] = [:]

    func load(for key: ArtworkLoadKey, operation: @escaping @Sendable () async throws -> CGImage) async throws -> CGImage {
        let waiterID = UUID()
        let taskID: UUID
        let task: Task<CGImage, Error>
        if var existing = inFlight[key] {
            existing.waiters.insert(waiterID)
            inFlight[key] = existing
            taskID = existing.id
            task = existing.task
        } else {
            let id = UUID()
            let created = Task<CGImage, Error>(priority: .utility) {
                try await operation()
            }
            inFlight[key] = Entry(id: id, task: created, waiters: [waiterID])
            taskID = id
            task = created
        }
        return try await withTaskCancellationHandler {
            do {
                let image = try await task.value
                finishWaiter(waiterID, key: key, taskID: taskID, cancelIfEmpty: false)
                try Task.checkCancellation()
                return image
            } catch {
                finishWaiter(waiterID, key: key, taskID: taskID, cancelIfEmpty: false)
                throw error
            }
        } onCancel: {
            Task { await self.finishWaiter(waiterID, key: key, taskID: taskID, cancelIfEmpty: true) }
        }
    }

    private func finishWaiter(_ waiterID: UUID, key: ArtworkLoadKey, taskID: UUID, cancelIfEmpty: Bool) {
        guard var entry = inFlight[key], entry.id == taskID else { return }
        entry.waiters.remove(waiterID)
        if entry.waiters.isEmpty {
            if cancelIfEmpty { entry.task.cancel() }
            inFlight[key] = nil
        } else {
            inFlight[key] = entry
        }
    }
}

private struct DecodedArtwork: Sendable {
    let image: CGImage
    let typeIdentifier: String?
    let orientation: Int
}

public enum ArtworkImageLoader {
    public static let decodedMaxPixelSize: Int = 1024
    public static let decodedMemoryCostLimit: Int = 64 * 1024 * 1024

    nonisolated(unsafe) private static let decoded: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = decodedMemoryCostLimit
        return cache
    }()
    private static let coalescer = ArtworkLoadCoalescer()
    private static let ioQueue = DispatchQueue(label: "app.enchron.artwork-loader.io", qos: .utility, attributes: .concurrent)

    static var decodedCostLimit: Int { decoded.totalCostLimit }

    static func clearCache() {
        decoded.removeAllObjects()
    }

    static func cachedImage(at url: URL, maxPixelSize: Int? = decodedMaxPixelSize) -> CGImage? {
        if let maxPixelSize {
            if let scaled = decoded.object(forKey: cacheKey(for: url, maxPixelSize: maxPixelSize)) {
                return scaled
            }
            if let full = decoded.object(forKey: url.absoluteString as NSString),
               max(full.width, full.height) <= maxPixelSize {
                return full
            }
            return nil
        }
        return decoded.object(forKey: url.absoluteString as NSString)
    }

    public static func image(at url: URL, maxPixelSize: Int? = decodedMaxPixelSize) async throws -> CGImage {
        if let cached = cachedImage(at: url, maxPixelSize: maxPixelSize) { return cached }
        return try await coalescer.load(for: ArtworkLoadKey(url: url, maxPixelSize: maxPixelSize)) {
            if let cached = cachedImage(at: url, maxPixelSize: maxPixelSize) { return cached }
            let image: CGImage
            if url.isFileURL {
                let path = url.path
                image = try await runThrowingIO {
                    try decode(try Data(contentsOf: URL(fileURLWithPath: path)), maxPixelSize: maxPixelSize).image
                }
                try Task.checkCancellation()
            } else {
                if let provider = ArtworkNetworkConfiguration.imageProvider,
                   let persisted = await runIO({ provider(url) }) {
                    cache(persisted, for: url, maxPixelSize: maxPixelSize)
                    return persisted
                }
                let (data, response) = try await ArtworkNetworkConfiguration.session.data(for: URLRequest(url: url, cachePolicy: .useProtocolCachePolicy))
                try Task.checkCancellation()
                guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) else { throw LoadError.invalidResponse }
                let decodedResult = try await runThrowingIO {
                    try decode(data, maxPixelSize: maxPixelSize)
                }
                image = decodedResult.image
                try Task.checkCancellation()
                if let rawStorer = ArtworkNetworkConfiguration.rawImageStorer {
                    try await runThrowingIO { try rawStorer(url, data, image) }
                } else if let storer = ArtworkNetworkConfiguration.imageStorer {
                    let payload = ArtworkStore.RawPayload(
                        key: ArtworkKey(remoteImageURL: url),
                        data: data,
                        typeIdentifier: decodedResult.typeIdentifier,
                        orientation: decodedResult.orientation
                    )
                    try await runThrowingIO {
                        try ArtworkStore.$pendingRawPayload.withValue(payload) {
                            try storer(url, image)
                        }
                    }
                }
            }
            cache(image, for: url, maxPixelSize: maxPixelSize)
            return image
        }
    }

    private static func cache(_ image: CGImage, for url: URL, maxPixelSize: Int?) {
        decoded.setObject(
            image,
            forKey: cacheKey(for: url, maxPixelSize: maxPixelSize),
            cost: ArtworkStore.pixelCost(of: image)
        )
    }

    private static func cacheKey(for url: URL, maxPixelSize: Int?) -> NSString {
        if let maxPixelSize {
            return "\(url.absoluteString)#\(maxPixelSize)" as NSString
        }
        return url.absoluteString as NSString
    }

    private static func runThrowingIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do { continuation.resume(returning: try work()) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func runIO<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private static func decode(_ data: Data, maxPixelSize: Int?) throws -> DecodedArtwork {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw LoadError.invalidImage }
        let metadata = ArtworkStore.imageMetadata(from: source)
        let image: CGImage?
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            let options: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldCache: true
            ]
            image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        }
        guard let image else { throw LoadError.invalidImage }
        return DecodedArtwork(image: image, typeIdentifier: metadata.typeIdentifier, orientation: metadata.orientation)
    }

    private enum LoadError: Error { case invalidResponse, invalidImage }
}

public enum ArtworkPrefetch {
    public static let budget = 60
    private static let concurrency = 4

    public static func warm(_ urls: [URL]) async {
        var seen = Set<URL>()
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            for url in urls.filter({ seen.insert($0).inserted }).prefix(budget) {
                if running == concurrency { await group.next(); running -= 1 }
                group.addTask { _ = try? await ArtworkImageLoader.image(at: url) }
                running += 1
            }
        }
    }
}
