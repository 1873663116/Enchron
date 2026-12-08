import Foundation
import MediaSource

public nonisolated enum LocalDataSourceError: Error, Sendable {
    case notConnected, unsupportedSourceType, fileNotPlayable, itemNotReachable
}

nonisolated final class LocalDataSourceAdapter: LocalFileSource, @unchecked Sendable {
    private let fileManager: FileManager
    private let filter: FileBrowsingDomain.FileFilter
    private let ioQueue = DispatchQueue(label: "enchron.localdatasource.io", qos: .userInitiated)
    private var rootURL: URL?
    public private(set) var connectionStatus: FileBrowsingDomain.ConnectionStatus = .disconnected
    public var ownerDataSourceID = UUID()

    init(fileManager: FileManager = .default, filter: FileBrowsingDomain.FileFilter = .playable) {
        self.fileManager = fileManager
        self.filter = filter
    }

    public func connect(with info: FileBrowsingDomain.ConnectionInfo) async throws {
        guard info.sourceType == .local else { throw LocalDataSourceError.unsupportedSourceType }
        connectionStatus = .connecting
        rootURL = URL(fileURLWithPath: info.rootPath.isEmpty ? "/" : info.rootPath, isDirectory: true)
        connectionStatus = .connected
    }

    public func disconnect() {
        rootURL = nil
        connectionStatus = .disconnected
    }

    public func listDirectory(at path: String) async throws -> (files: [FileBrowsingDomain.MediaFile], folders: [FileBrowsingDomain.MediaFolder]) {
        struct DirectoryListing: Sendable {
            let files: [FileBrowsingDomain.MediaFile]
            let folders: [FileBrowsingDomain.MediaFolder]
        }
        let dir = try directoryURL(for: path)
        let listing = try await onIO {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            let keySet = Set(keys)
            let contents = try self.fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
            )
            var files: [FileBrowsingDomain.MediaFile] = []
            var folders: [FileBrowsingDomain.MediaFolder] = []
            for url in contents {
                let values = try? url.resourceValues(forKeys: keySet)
                if values?.isDirectory == true {
                    folders.append(FileBrowsingDomain.MediaFolder(
                        name: url.lastPathComponent,
                        dataSourceID: self.ownerDataSourceID,
                        path: url.path,
                        url: url,
                        modifiedAt: values?.contentModificationDate
                    ))
                } else if values?.isRegularFile == true, self.filter.matches(fileURL: url) {
                    files.append(FileBrowsingDomain.MediaFile(
                        name: url.lastPathComponent,
                        sizeInBytes: Int64(values?.fileSize ?? 0),
                        modifiedAt: values?.contentModificationDate ?? .distantPast,
                        fileExtension: url.pathExtension,
                        url: url
                    ))
                }
            }
            return DirectoryListing(files: files, folders: folders)
        }
        return (files: listing.files, folders: listing.folders)
    }

    public func listContents(at path: String) async throws -> [FileBrowsingDomain.MediaFile] {
        let dir = try directoryURL(for: path)
        return try await onIO { try self.loadMediaFiles(in: dir, filter: self.filter) }
    }

    public func listSubtitleFiles(at path: String) async throws -> [FileBrowsingDomain.MediaFile] {
        let dir = try directoryURL(for: path)
        return try await onIO { try self.loadMediaFiles(in: dir, filter: .externalSubtitles) }
    }

    public func listFolders(at path: String) async throws -> [FileBrowsingDomain.MediaFolder] {
        let dir = try directoryURL(for: path)
        return try await onIO {
            let contents = try self.fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles]
            )
            return contents.compactMap { url -> FileBrowsingDomain.MediaFolder? in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                guard values?.isDirectory == true else { return nil }
                return FileBrowsingDomain.MediaFolder(
                    name: url.lastPathComponent,
                    dataSourceID: self.ownerDataSourceID,
                    path: url.path,
                    url: url,
                    modifiedAt: values?.contentModificationDate
                )
            }
        }
    }

    public func resolveURL(for item: FileBrowsingDomain.MediaFile) async throws -> URL {
        guard try item.url.checkResourceIsReachable() else { throw LocalDataSourceError.itemNotReachable }
        return item.url
    }

    public func listFiles(in folder: FileBrowsingDomain.MediaFolder, sortBy: FileBrowsingDomain.SortCriteria) async throws -> [FileBrowsingDomain.MediaFile] {
        try await onIO { sortBy.sorted(try self.loadMediaFiles(in: folder.url, filter: self.filter)) }
    }

    public func resolvePlayableSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource {
        guard filter.matches(fileURL: file.url) else { throw LocalDataSourceError.fileNotPlayable }
        return ResolvedMediaSource(url: try await resolveURL(for: file))
    }

    public func resolveSubtitleSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource {
        guard FileBrowsingDomain.FileFilter.externalSubtitles.matches(fileURL: file.url) else { throw LocalDataSourceError.fileNotPlayable }
        return ResolvedMediaSource(url: try await resolveURL(for: file))
    }

    private func directoryURL(for path: String) throws -> URL {
        guard case .connected = connectionStatus, let rootURL else { throw LocalDataSourceError.notConnected }
        return URL(fileURLWithPath: path, relativeTo: rootURL).standardizedFileURL
    }

    private func onIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do { continuation.resume(returning: try work()) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func bluRayDiscRootURL(for folderURL: URL, fileManager: FileManager = .default) -> URL? {
        let root = folderURL.standardizedFileURL
        let bdmvURL = root.lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame ? root : root.appending(path: "BDMV", directoryHint: .isDirectory)
        guard let names = try? fileManager.contentsOfDirectory(atPath: bdmvURL.path),
              names.contains(where: { $0.caseInsensitiveCompare("index.bdmv") == .orderedSame }) else { return nil }
        return root
    }

    private func loadMediaFiles(in directoryURL: URL, filter: FileBrowsingDomain.FileFilter) throws -> [FileBrowsingDomain.MediaFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let contents = try fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        return contents.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true, filter.matches(fileURL: url) else { return nil }
            return FileBrowsingDomain.MediaFile(
                name: url.lastPathComponent,
                sizeInBytes: Int64(values?.fileSize ?? 0),
                modifiedAt: values?.contentModificationDate ?? .distantPast,
                fileExtension: url.pathExtension,
                url: url
            )
        }
    }
}
