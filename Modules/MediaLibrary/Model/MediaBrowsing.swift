import BluRayDisc
import Foundation
import MediaSource

nonisolated extension FileBrowsingDomain {
    public struct MediaFile: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String
        public let sizeInBytes: Int64
        public let modifiedAt: Date
        public let fileExtension: String
        public let url: URL
        public let remoteEntityTag: String?

        public init(id: UUID = UUID(), name: String, sizeInBytes: Int64, modifiedAt: Date, fileExtension: String, url: URL, remoteEntityTag: String? = nil) {
            self.id = id
            self.name = name
            self.sizeInBytes = sizeInBytes
            self.modifiedAt = modifiedAt
            self.fileExtension = fileExtension.lowercased()
            self.url = url
            self.remoteEntityTag = remoteEntityTag
        }
    }

    public struct MediaFolder: Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String
        public let dataSourceID: UUID
        public let path: String
        public let url: URL
        public let modifiedAt: Date?

        public init(id: String? = nil, name: String, dataSourceID: UUID, path: String, url: URL, modifiedAt: Date? = nil) {
            self.id = id ?? "\(dataSourceID.uuidString.lowercased()):\(path.isEmpty ? "/" : path)"
            self.name = name
            self.dataSourceID = dataSourceID
            self.path = path
            self.url = url
            self.modifiedAt = modifiedAt
        }
    }

    public struct MediaDiscoveryAdmissionPolicy: Sendable, Equatable {
        public let allowedExtensions: Set<String>

        public init(allowedExtensions: Set<String>) {
            self.allowedExtensions = Set(allowedExtensions.map { $0.lowercased() })
        }

        public static let mediaFiles = MediaDiscoveryAdmissionPolicy(
            allowedExtensions: [
                "mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "m2ts", "flv", "iso",
                "m4a", "mp3", "flac", "wav", "ogg", "opus", "aiff"
            ]
        )
    }

    public struct FileFilter: Sendable, Equatable {
        public let allowedExtensions: Set<String>

        public init(allowedExtensions: Set<String>) {
            self.allowedExtensions = Set(allowedExtensions.map { $0.lowercased() })
        }

        public func matches(fileURL: URL) -> Bool { allowedExtensions.contains(fileURL.pathExtension.lowercased()) }

        public static let playable = FileFilter(allowedExtensions: MediaDiscoveryAdmissionPolicy.mediaFiles.allowedExtensions)
        public static let externalSubtitles = FileFilter(allowedExtensions: ["srt", "vtt", "ass", "ssa"])
    }

    public struct SortKeyAvailability: Sendable, Equatable {
        public let orderableByDate: Bool
        public let orderableBySize: Bool

        public init(datedItemCount: Int, sizedItemCount: Int) {
            orderableByDate = datedItemCount > 0
            orderableBySize = sizedItemCount > 0
        }

        public func canOrder(by key: SortCriteria.Key) -> Bool {
            switch key {
            case .name: return true
            case .modifiedDate: return orderableByDate
            case .size: return orderableBySize
            }
        }
    }

    public struct SortCriteria: Sendable, Equatable {
        public enum Key: Sendable, Hashable { case name, modifiedDate, size }
        public enum Order: Sendable { case ascending, descending }

        public let key: Key
        public let order: Order

        public init(key: Key, order: Order) {
            self.key = key
            self.order = order
        }

        public func sorted(_ files: [FileBrowsingDomain.MediaFile]) -> [FileBrowsingDomain.MediaFile] {
            let sorted: [FileBrowsingDomain.MediaFile] = switch key {
            case .name: files.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            case .modifiedDate: files.sorted { $0.modifiedAt < $1.modifiedAt }
            case .size: files.sorted { $0.sizeInBytes < $1.sizeInBytes }
            }
            return order == .ascending ? sorted : Array(sorted.reversed())
        }

        public func sorted(_ folders: [FileBrowsingDomain.MediaFolder]) -> [FileBrowsingDomain.MediaFolder] {
            let byName = folders.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if key == .modifiedDate {
                return SortCriteria.dated(byName, order: order) { $0.modifiedAt }
            }
            switch order {
            case .ascending: return byName
            case .descending: return Array(byName.reversed())
            }
        }

        public static func dated<Element>(_ nameOrdered: [Element], order: Order, by date: (Element) -> Date?) -> [Element] {
            let indexed = Array(nameOrdered.enumerated())
            let undated = indexed.filter { date($0.element) == nil }.map(\.element)
            let dated = indexed.filter { date($0.element) != nil }.sorted { left, right in
                guard let leading = date(left.element), let trailing = date(right.element) else { return false }
                guard leading != trailing else { return left.offset < right.offset }
                return order == .ascending ? leading < trailing : leading > trailing
            }.map(\.element)
            return dated + undated
        }

        public static let nameAscending = SortCriteria(key: .name, order: .ascending)
    }
}

public enum MediaLibraryImportError: LocalizedError, Equatable, Sendable {
    case unsupportedMedia(filename: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedMedia(let filename): "\(filename) is not a supported video."
        }
    }
}

public nonisolated protocol FileProviding: Sendable {
    func listFiles(in folder: FileBrowsingDomain.MediaFolder, sortBy: FileBrowsingDomain.SortCriteria) async throws -> [FileBrowsingDomain.MediaFile]
    func listDirectory(at path: String) async throws -> (files: [FileBrowsingDomain.MediaFile], folders: [FileBrowsingDomain.MediaFolder])
    func resolvePlayableSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource
    func listSubtitleFiles(at path: String) async throws -> [FileBrowsingDomain.MediaFile]
    func resolveSubtitleSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource
    func bluRayDiscSource(for folder: FileBrowsingDomain.MediaFolder) async throws -> BluRayDiscSource?
}

public nonisolated extension FileProviding {
    func resolveSubtitleSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource {
        try await resolvePlayableSource(for: file)
    }

    func bluRayDiscSource(for folder: FileBrowsingDomain.MediaFolder) async throws -> BluRayDiscSource? { nil }
}

public nonisolated extension FileProviding where Self: DataSourceConnecting {
    func listDirectory(at path: String) async throws -> (files: [FileBrowsingDomain.MediaFile], folders: [FileBrowsingDomain.MediaFolder]) {
        let files = try await listContents(at: path)
        let folders = try await listFolders(at: path)
        return (files, folders)
    }
}

public nonisolated protocol DataSourceConnecting: Sendable {
    func connect(with info: FileBrowsingDomain.ConnectionInfo) async throws
    func disconnect()
    func listContents(at path: String) async throws -> [FileBrowsingDomain.MediaFile]
    func listFolders(at path: String) async throws -> [FileBrowsingDomain.MediaFolder]
    func resolveURL(for item: FileBrowsingDomain.MediaFile) async throws -> URL
    var connectionStatus: FileBrowsingDomain.ConnectionStatus { get }
}

public nonisolated protocol LocalFileSource: AnyObject, FileProviding, DataSourceConnecting {
    var ownerDataSourceID: UUID { get set }
}
