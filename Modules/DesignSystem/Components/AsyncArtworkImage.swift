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
        guard let url, let cached = ArtworkImageLoader.cachedImage(at: url) else { return nil }
        return (url, cached)
    }
}

public enum ArtworkNetworkConfiguration {
    public typealias ImageProvider = @Sendable (URL) -> CGImage?
    public typealias ImageStorer = @Sendable (URL, CGImage) throws -> Void

    nonisolated(unsafe) fileprivate static var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache.shared
        config.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: config)
    }()
    nonisolated(unsafe) fileprivate static var imageProvider: ImageProvider?
    nonisolated(unsafe) fileprivate static var imageStorer: ImageStorer?

    public static func use(session: URLSession, imageProvider: ImageProvider? = nil, imageStorer: ImageStorer? = nil) {
        self.session = session; self.imageProvider = imageProvider; self.imageStorer = imageStorer
    }
}

public enum ArtworkImageLoader {
    public static let decodedMaxPixelSize: Int = 1024
    nonisolated(unsafe) private static let decoded: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    static func cachedImage(at url: URL) -> CGImage? { decoded.object(forKey: url as NSURL) }

    static func image(at url: URL, maxPixelSize: Int? = decodedMaxPixelSize) async throws -> CGImage {
        if let cached = decoded.object(forKey: url as NSURL) { return cached }
        let image: CGImage
        if url.isFileURL {
            let path = url.path
            image = try await Task.detached(priority: .utility) {
                try decode(try Data(contentsOf: URL(fileURLWithPath: path)), maxPixelSize: maxPixelSize)
            }.value
            try Task.checkCancellation()
        } else {
            if let persisted = ArtworkNetworkConfiguration.imageProvider?(url) { return persisted }
            let (data, response) = try await ArtworkNetworkConfiguration.session.data(for: URLRequest(url: url, cachePolicy: .useProtocolCachePolicy))
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) else { throw LoadError.invalidResponse }
            image = try await Task.detached(priority: .utility) { try decode(data, maxPixelSize: maxPixelSize) }.value
            try Task.checkCancellation()
            try ArtworkNetworkConfiguration.imageStorer?(url, image)
        }
        decoded.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }

    private static func decode(_ data: Data, maxPixelSize: Int?) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw LoadError.invalidImage }
        let image: CGImage?
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        guard let image else { throw LoadError.invalidImage }
        return image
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
