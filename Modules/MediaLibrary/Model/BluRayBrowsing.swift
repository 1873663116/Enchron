import BluRayDisc
import CryptoKit
import Foundation
import MediaSource

enum BluRayDiscBrowsingError: LocalizedError {
    case remoteDirectoryCatalogUnavailable

    var errorDescription: String? {
        switch self {
        case .remoteDirectoryCatalogUnavailable: "This Blu-ray folder cannot be read from the selected source."
        }
    }
}

enum BluRayDiscErrorPresentation {
    static func message(for error: any Error) -> String {
        guard let discError = error as? BluRayDiscError else { return error.localizedDescription }
        switch discError {
        case .encrypted: return "This encrypted Blu-ray disc is unsupported."
        case .corrupt: return "The Blu-ray disc is damaged or incomplete."
        case .unsupported: return "This item is not a supported Blu-ray disc."
        case .io(let message): return message
        }
    }
}

actor BluRayCatalogCache {
    static let shared = BluRayCatalogCache()

    private struct PersistedCatalog: Codable {
        let catalog: BluRayDiscCatalog
        let manifest: Data
    }

    private var entries: [VersionedMediaIdentity: LoadedBluRayCatalog] = [:]
    private var order: [VersionedMediaIdentity] = []
    private let limit = 8
    private let directory: URL?

    init() {
        let target = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("BluRayCatalogs", isDirectory: true)
        if let target { try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
        directory = target
    }

    func value(for identity: VersionedMediaIdentity) -> LoadedBluRayCatalog? {
        if let catalog = entries[identity] {
            touch(identity)
            return catalog
        }
        guard let url = fileURL(for: identity),
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(PersistedCatalog.self, from: data) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        let catalog = LoadedBluRayCatalog(catalog: payload.catalog, manifest: payload.manifest)
        entries[identity] = catalog
        touch(identity)
        return catalog
    }

    func store(_ catalog: LoadedBluRayCatalog, for identity: VersionedMediaIdentity) {
        entries[identity] = catalog
        touch(identity)
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        guard let url = fileURL(for: identity),
              let data = try? JSONEncoder().encode(PersistedCatalog(catalog: catalog.catalog, manifest: catalog.manifest)) else { return }
        try? data.write(to: url, options: .atomic)
        guard let directory,
              let listing = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else { return }
        let ordered = listing.compactMap { file -> (URL, Date)? in
            guard let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
            return (file, date)
        }.sorted { $0.1 > $1.1 }
        for (file, _) in ordered.dropFirst(limit) { try? FileManager.default.removeItem(at: file) }
    }

    private func touch(_ identity: VersionedMediaIdentity) {
        if let index = order.firstIndex(of: identity) { order.remove(at: index) }
        order.append(identity)
    }

    private func fileURL(for identity: VersionedMediaIdentity) -> URL? {
        guard let directory else { return nil }
        let name = SHA256.hash(data: Data(String(describing: identity).utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }
}

nonisolated struct LoadedBluRayCatalog: Sendable {
    let catalog: BluRayDiscCatalog
    let manifest: Data

    func present(sourceName: String, identity: VersionedMediaIdentity?) throws -> (content: BluRayDiscContent, titles: [BluRayTitleItem]) {
        let content = try BluRayDiscContent.project(catalog, sourceName: sourceName)
        let cloneIDs = BluRayDiscContent.exactDuplicateIDs(in: catalog.titles)
        let byID = Dictionary(catalog.titles.map { ($0.playlistID, $0) }, uniquingKeysWith: { first, _ in first })
        let programs = (content.primaryTitles + content.groups.flatMap(\.titles))
            .filter { !cloneIDs.contains($0.playlistID) && (byID[$0.playlistID].map { isPlayable($0, among: catalog.titles) } ?? false) }
            .sorted { lhs, rhs in
                let leftMain = byID[lhs.playlistID]?.isMain ?? lhs.isMain
                let rightMain = byID[rhs.playlistID]?.isMain ?? rhs.isMain
                if leftMain != rightMain { return leftMain }
                if lhs.durationSeconds != rhs.durationSeconds { return lhs.durationSeconds > rhs.durationSeconds }
                return lhs.playlistID.rawValue < rhs.playlistID.rawValue
            }
        let titles = programs.enumerated().map { ordinal, program in
            BluRayTitleItem(
                playlistID: program.playlistID,
                ordinal: ordinal,
                displayName: program.displayName,
                durationSeconds: program.durationSeconds,
                isMain: byID[program.playlistID]?.isMain ?? program.isMain,
                versionedIdentity: identity.map { .bluRayPlaylist(disc: $0, playlistID: program.playlistID.rawValue) },
                catalogManifest: manifest
            )
        }
        return (content, titles)
    }

    private func isPlayable(_ title: BluRayDiscTitle, among titles: [BluRayDiscTitle]) -> Bool {
        guard title.durationSeconds >= 20,
              title.clips.contains(where: { $0.streams.contains { $0.kind == .video } }),
              !title.clips.allSatisfy({ $0.stillMode != 0 }) else { return false }
        let clipIDs = Set(title.clips.map(\.clipID))
        if clipIDs.count <= 4 && title.clips.count >= 8 { return false }
        guard title.clips.count > 1 else { return true }
        return titles.filter { $0.playlistID != title.playlistID && !$0.clips.isEmpty && Set($0.clips.map(\.clipID)).isSubset(of: clipIDs) }.count < 2
    }
}

nonisolated enum BluRayCatalogProjectionLoader {
    private static let maximumControlFileBytes = 16 * 1_024 * 1_024

    static func load(from source: BluRayDiscSource) async throws -> LoadedBluRayCatalog {
        let catalog = try await BluRayDisc.catalog(source: source)
        return LoadedBluRayCatalog(catalog: catalog, manifest: await canonicalManifest(for: catalog.titles, source: source))
    }

    static func canonicalManifest(for titles: [BluRayDiscTitle], source: BluRayDiscSource) async -> Data {
        var lines: [String] = []
        for title in titles.sorted(by: { $0.playlistID.rawValue < $1.playlistID.rawValue }) {
            lines.append("p|\(title.playlistID.rawValue)|\(title.durationSeconds.bitPattern)|\(title.isMain)")
            for clip in title.clips {
                lines.append(
                    "c|\(clip.clipID)|\(clip.startTimeSeconds.bitPattern)|\(clip.inTimeSeconds.bitPattern)"
                        + "|\(clip.outTimeSeconds.bitPattern)|\(clip.byteStart)|\(clip.byteEnd)|\(clip.packetCount)"
                )
                for stream in clip.streams {
                    let kind = switch stream.kind {
                    case .video: "v"
                    case .audio: "a"
                    case .subtitle: "s"
                    }
                    lines.append("s|\(stream.pid)|\(stream.codingType)|\(kind)|\(stream.language ?? "")")
                }
            }
        }
        let mediaPaths = Set(titles.flatMap(\.clips).map { "BDMV/STREAM/\($0.clipID).m2ts" }).sorted()
        let controlPaths = Set(
            titles.map { String(format: "BDMV/PLAYLIST/%05u.mpls", $0.playlistID.rawValue) }
                + titles.flatMap(\.clips).map { "BDMV/CLIPINF/\($0.clipID).clpi" }
        ).sorted()
        lines.append(contentsOf: await fileManifestLines(paths: mediaPaths, source: source, includeDigest: false))
        lines.append(contentsOf: await fileManifestLines(paths: controlPaths, source: source, includeDigest: true))
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func fileManifestLines(paths: [String], source: BluRayDiscSource, includeDigest: Bool) async -> [String] {
        switch source {
        case .url(let url):
            guard url.isFileURL, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return [] }
            let root = url.lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame ? url.deletingLastPathComponent() : url
            return paths.compactMap { path in
                let fileURL = root.appending(path: path, directoryHint: .notDirectory)
                guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { return nil }
                let modified = values.contentModificationDate?.timeIntervalSince1970.bitPattern
                guard includeDigest else { return "m|\(path)|\(size)|\(modified.map(String.init) ?? "")" }
                let modStr = String(modified ?? 0)
                guard size <= maximumControlFileBytes, let data = try? Data(contentsOf: fileURL) else { return "f|\(path)|\(size)|\(modStr)|" }
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return "f|\(path)|\(size)|\(modStr)|\(digest)"
            }
        case .fileSystem(_, let files):
            var lines: [String] = []
            for path in paths {
                guard let file = try? await files.openFile(at: path), let size = try? await file.size, size >= 0 else { continue }
                guard includeDigest else {
                    lines.append("m|\(path)|\(size)|")
                    continue
                }
                guard size <= Int64(maximumControlFileBytes), size <= Int64(Int.max), let data = try? await file.read(at: 0, count: Int(size)) else {
                    lines.append("f|\(path)|\(size)||")
                    continue
                }
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                lines.append("f|\(path)|\(size)||\(digest)")
            }
            return lines
        }
    }

    static func fallbackManifest(for titles: [BluRayDiscTitle]) -> Data {
        Data(titles.sorted { $0.playlistID.rawValue < $1.playlistID.rawValue }.map { "p|\($0.playlistID.rawValue)|\($0.durationSeconds.bitPattern)|\($0.isMain)" }.joined(separator: "\n").utf8)
    }

    static func makeLoader(
        catalogAtURL: (@Sendable (URL) async throws -> BluRayDiscCatalog)?
    ) -> @Sendable (BluRayDiscSource) async throws -> LoadedBluRayCatalog {
        guard let catalogAtURL else { return load }
        return { source in
            guard case .url(let url) = source else { throw BluRayDiscBrowsingError.remoteDirectoryCatalogUnavailable }
            let catalog = try await catalogAtURL(url)
            return LoadedBluRayCatalog(catalog: catalog, manifest: fallbackManifest(for: catalog.titles))
        }
    }
}

nonisolated enum BluRayDiscIdentityBasis: Sendable {
    case versioned(VersionedMediaIdentity?)
    case directory(MediaIdentity)
}

public nonisolated struct BluRayTitleItem: Identifiable, Sendable, Equatable {
    public let playlistID: BluRayPlaylistID
    public let ordinal: Int
    public let displayName: String
    public let durationSeconds: Double
    public let isMain: Bool
    public let versionedIdentity: VersionedMediaIdentity?
    let mediaItemID: UUID
    let catalogManifest: Data?

    public var id: BluRayPlaylistID { playlistID }

    public init(
        playlistID: BluRayPlaylistID,
        ordinal: Int,
        displayName: String,
        durationSeconds: Double,
        isMain: Bool,
        versionedIdentity: VersionedMediaIdentity? = nil,
        mediaItemID: UUID = UUID(),
        catalogManifest: Data? = nil
    ) {
        self.playlistID = playlistID
        self.ordinal = ordinal
        self.displayName = displayName
        self.durationSeconds = durationSeconds
        self.isMain = isMain
        self.versionedIdentity = versionedIdentity
        self.mediaItemID = mediaItemID
        self.catalogManifest = catalogManifest
    }
}

extension BluRayDiscCatalog {
    var streamLanguagesByPlaylist: [BluRayPlaylistID: [Int: String]] {
        titles.reduce(into: [:]) { result, title in
            var languages: [Int: String] = [:]
            for stream in title.clips.flatMap(\.streams) where stream.kind != .video {
                if let language = stream.language, !language.isEmpty { languages[Int(stream.pid)] = language }
            }
            if !languages.isEmpty { result[title.playlistID] = languages }
        }
    }
}

nonisolated struct BluRayBrowseLevel: @unchecked Sendable {
    nonisolated enum Source: @unchecked Sendable {
        case image(file: FileBrowsingDomain.MediaFile, resolved: ResolvedMediaSource)
        case localFolder(folder: FileBrowsingDomain.MediaFolder, rootURL: URL, accessLease: MediaAccessLease?)
        case remoteFolder(folder: FileBrowsingDomain.MediaFolder, source: BluRayDiscSource)

        var url: URL {
            switch self {
            case .image(_, let resolved): resolved.url
            case .localFolder(_, let rootURL, _): rootURL
            case .remoteFolder(_, let source): source.rootURL
            }
        }

        var displayName: String {
            switch self {
            case .image(let file, _): (file.name as NSString).deletingPathExtension
            case .localFolder(let folder, _, _), .remoteFolder(let folder, _):
                folder.name.caseInsensitiveCompare("BDMV") == .orderedSame ? folder.url.deletingLastPathComponent().lastPathComponent : folder.name
            }
        }

        var accessLease: MediaAccessLease? {
            switch self {
            case .image(_, let resolved): resolved.accessLease
            case .localFolder(_, _, let accessLease): accessLease
            case .remoteFolder: nil
            }
        }

        var byteStreamHandle: MediaByteStreamHandle? {
            if case .image(_, let resolved) = self { resolved.byteStreamHandle } else { nil }
        }

        var discSource: BluRayDiscSource {
            switch self {
            case .image(_, let resolved): .url(resolved.url)
            case .localFolder(_, let rootURL, _): .url(rootURL)
            case .remoteFolder(_, let source): source
            }
        }

        var sizeInBytes: Int64? {
            if case .image(let file, _) = self { file.sizeInBytes } else { nil }
        }
    }

    let source: Source
    let content: BluRayDiscContent
    let titles: [BluRayTitleItem]
    let streamLanguages: [BluRayPlaylistID: [Int: String]]
    let parentFiles: [FileBrowsingDomain.MediaFile]
    let parentFolders: [FileBrowsingDomain.MediaFolder]
    let parentCanNavigateUp: Bool
    let parentRootDisplayName: String

    var identityComponent: String { "bluray:\(source.url.absoluteString)" }
}

nonisolated struct LibraryBluRayBrowseLevel: @unchecked Sendable {
    let reference: FileBrowsingDomain.MediaReference
    let resolved: ResolvedMediaSource
    let source: BluRayDiscSource
    let content: BluRayDiscContent
    let titles: [BluRayTitleItem]
    let streamLanguages: [BluRayPlaylistID: [Int: String]]
}

nonisolated extension BluRayDiscFileSystem {
    func isBluRayRoot(rootLastComponent: String) async throws -> Bool {
        let rootNames = try await contents(of: "")
        if rootLastComponent.caseInsensitiveCompare("BDMV") == .orderedSame {
            return rootNames.contains { $0.caseInsensitiveCompare("index.bdmv") == .orderedSame }
        }
        guard rootNames.contains(where: { $0.caseInsensitiveCompare("BDMV") == .orderedSame }) else { return false }
        return try await contents(of: "BDMV").contains { $0.caseInsensitiveCompare("index.bdmv") == .orderedSame }
    }
}
