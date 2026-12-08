import AMSMB2
import BluRayDisc
import CryptoKit
import Foundation
import MediaSource

public nonisolated enum SMBError: LocalizedError, Sendable {
    case notConnected, invalidConnectionInfo, authenticationFailed, noShareSelected
    case networkFailed(String)
    case protocolFailed(String)
    case streamingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: "SMB data source is not connected."
        case .invalidConnectionInfo: "Invalid SMB connection information."
        case .authenticationFailed: "SMB authentication failed. Check username and password."
        case .networkFailed(let reason): "SMB network failed: \(reason)"
        case .protocolFailed(let reason): "SMB protocol failed: \(reason)"
        case .streamingFailed(let reason): "SMB playback stream failed: \(reason)"
        case .noShareSelected: "No SMB share selected. Please select a share first."
        }
    }
}

nonisolated final class SMBDataSourceAdapter: DataSourceConnecting, FileProviding, @unchecked Sendable {
    private(set) public var connectionStatus: FileBrowsingDomain.ConnectionStatus = .disconnected
    private let credentialStore: CredentialStoring?
    private let connectionFactory: (@Sendable (SMBSession) throws -> any SMBConnectionProviding)?
    private let filter = FileBrowsingDomain.FileFilter.playable
    private let stateLock = NSLock()
    private var serverConnection: (any SMBConnectionProviding)?
    private var initialShares: [String]?
    public var ownerDataSourceID = UUID()
    public private(set) var currentConnectionInfo: FileBrowsingDomain.ConnectionInfo?
    private var connectedShareName: String?

    init(
        credentialStore: CredentialStoring? = nil,
        connectionFactory: (@Sendable (SMBSession) throws -> any SMBConnectionProviding)? = nil
    ) {
        self.credentialStore = credentialStore
        self.connectionFactory = connectionFactory
    }
    deinit { disconnect() }

    public func connect(with info: FileBrowsingDomain.ConnectionInfo) async throws {
        connectionStatus = .connecting
        do {
            let session = try resolveSession(for: info)
            let connection: any SMBConnectionProviding
            if let connectionFactory {
                connection = try connectionFactory(session)
            } else {
                connection = try SMBConnectionPool.shared.connection(for: session.identity) { try Self.makeManager(for: session) }
            }
            let shares = try await connection.listShares().map(\.name).filter { !$0.hasSuffix("$") }.sorted()
            serverConnection = connection
            stateLock.withLock { initialShares = shares }
            currentConnectionInfo = info
            connectionStatus = .connected
        } catch {
            disconnect()
            let failure = Self.connectionFailure(for: Self.classify(error))
            connectionStatus = .failed(failure)
            throw failure
        }
    }

    public func listShares() async throws -> [String] {
        guard let connection = serverConnection else { throw SMBError.notConnected }
        return try await connection.listShares().map(\.name).filter { !$0.hasSuffix("$") }.sorted()
    }

    public func selectShare(_ shareName: String) async throws {
        guard let connection = serverConnection else { throw SMBError.notConnected }
        try await connection.connectShare(name: shareName)
        connectedShareName = shareName
    }

    public func disconnect() {
        serverConnection = nil
        currentConnectionInfo = nil
        connectedShareName = nil
        stateLock.withLock { initialShares = nil }
        connectionStatus = .disconnected
    }

    public func listDirectory(at path: String) async throws -> (files: [FileBrowsingDomain.MediaFile], folders: [FileBrowsingDomain.MediaFolder]) {
        guard let connection = serverConnection, currentConnectionInfo != nil else { throw SMBError.notConnected }
        if Self.normalizeAbsolutePath(path) == "/" {
            let cachedShares = stateLock.withLock { () -> [String]? in
                let value = initialShares
                initialShares = nil
                return value
            }
            let shares: [String]
            if let cachedShares {
                shares = cachedShares
            } else {
                shares = try await listShares()
            }
            let folders = shares.map { shareName in
                let folderPath = "/\(shareName)"
                return FileBrowsingDomain.MediaFolder(
                    name: shareName, dataSourceID: ownerDataSourceID, path: folderPath,
                    url: URL(string: "smb://placeholder\(folderPath)") ?? URL(fileURLWithPath: folderPath)
                )
            }
            return (files: [], folders: folders)
        }
        let smbPath = try await prepareShare(for: path)
        let items = try await connection.directoryItems(atPath: smbPath)
        var files: [FileBrowsingDomain.MediaFile] = []
        var folders: [FileBrowsingDomain.MediaFolder] = []
        for item in items {
            if item.isDirectory {
                guard item.name != ".", item.name != ".." else { continue }
                let folderPath = Self.childPath(named: item.name, in: path)
                folders.append(FileBrowsingDomain.MediaFolder(
                    name: item.name, dataSourceID: ownerDataSourceID, path: folderPath,
                    url: URL(string: "smb://placeholder\(folderPath)") ?? URL(fileURLWithPath: folderPath),
                    modifiedAt: item.modifiedAt
                ))
            } else {
                let fullPath = Self.childPath(named: item.name, in: path)
                let fileURL = URL(string: "smb://placeholder\(fullPath)") ?? URL(fileURLWithPath: fullPath)
                guard filter.matches(fileURL: fileURL) else { continue }
                files.append(FileBrowsingDomain.MediaFile(
                    name: item.name, sizeInBytes: item.sizeInBytes, modifiedAt: item.modifiedAt,
                    fileExtension: (item.name as NSString).pathExtension, url: fileURL
                ))
            }
        }
        return (files: files, folders: folders)
    }

    public func listContents(at path: String) async throws -> [FileBrowsingDomain.MediaFile] { try await listFiles(at: path, matching: filter) }
    public func listSubtitleFiles(at path: String) async throws -> [FileBrowsingDomain.MediaFile] { try await listFiles(at: path, matching: .externalSubtitles) }

    public func listFolders(at path: String) async throws -> [FileBrowsingDomain.MediaFolder] {
        guard let connection = serverConnection, currentConnectionInfo != nil else { throw SMBError.notConnected }
        if Self.normalizeAbsolutePath(path) == "/" {
            return try await listShares().map { shareName in
                let folderPath = "/\(shareName)"
                return FileBrowsingDomain.MediaFolder(
                    name: shareName, dataSourceID: ownerDataSourceID, path: folderPath,
                    url: URL(string: "smb://placeholder\(folderPath)") ?? URL(fileURLWithPath: folderPath)
                )
            }
        }
        let smbPath = try await prepareShare(for: path)
        return try await connection.directoryItems(atPath: smbPath).compactMap { item in
            guard item.isDirectory, item.name != ".", item.name != ".." else { return nil }
            let folderPath = Self.childPath(named: item.name, in: path)
            return FileBrowsingDomain.MediaFolder(
                name: item.name, dataSourceID: ownerDataSourceID, path: folderPath,
                url: URL(string: "smb://placeholder\(folderPath)") ?? URL(fileURLWithPath: folderPath),
                modifiedAt: item.modifiedAt
            )
        }
    }

    public func listFiles(in folder: FileBrowsingDomain.MediaFolder, sortBy: FileBrowsingDomain.SortCriteria) async throws -> [FileBrowsingDomain.MediaFile] {
        sortBy.sorted(try await listContents(at: folder.path))
    }

    private func listFiles(at path: String, matching fileFilter: FileBrowsingDomain.FileFilter) async throws -> [FileBrowsingDomain.MediaFile] {
        guard let connection = serverConnection else { throw SMBError.notConnected }
        guard Self.normalizeAbsolutePath(path) != "/" else { return [] }
        let smbPath = try await prepareShare(for: path)
        return try await connection.directoryItems(atPath: smbPath).compactMap { item in
            guard !item.isDirectory else { return nil }
            let fullPath = Self.childPath(named: item.name, in: path)
            let fileURL = URL(string: "smb://placeholder\(fullPath)") ?? URL(fileURLWithPath: fullPath)
            guard fileFilter.matches(fileURL: fileURL) else { return nil }
            return FileBrowsingDomain.MediaFile(
                name: item.name, sizeInBytes: item.sizeInBytes, modifiedAt: item.modifiedAt,
                fileExtension: (item.name as NSString).pathExtension, url: fileURL
            )
        }
    }

    public func resolveURL(for item: FileBrowsingDomain.MediaFile) async throws -> URL { item.url }

    public func resolvePlayableSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource {
        guard let connection = serverConnection, currentConnectionInfo != nil else { throw SMBError.notConnected }
        guard let (shareName, remotePath) = Self.shareAndRelativePath(for: file.url.path) else { throw SMBError.noShareSelected }
        do {
            try await connection.connectShare(name: shareName)
            let source = SMBByteRangeSource(connection: connection, shareName: shareName, path: remotePath, reportedContentLength: file.sizeInBytes)
            let handle = try await MediaByteStreamServer().register(source: source, filename: file.name, preferredBufferDepth: .automatic)
            return ResolvedMediaSource(byteStreamHandle: handle)
        } catch {
            throw SMBError.streamingFailed(error.localizedDescription)
        }
    }

    public func bluRayDiscSource(for folder: FileBrowsingDomain.MediaFolder) async throws -> BluRayDiscSource? {
        guard let connection = serverConnection, let (shareName, selectedPath) = Self.shareAndRelativePath(for: folder.path) else {
            throw SMBError.notConnected
        }
        let isBDMV = (selectedPath as NSString).lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame
        let rootPath = isBDMV ? (selectedPath as NSString).deletingLastPathComponent : selectedPath
        let rootURL = isBDMV ? folder.url.deletingLastPathComponent() : folder.url
        let fileSystem = SMBBluRayDiscFileSystem(connection: connection, shareName: shareName, rootPath: rootPath)
        guard try await fileSystem.isBluRayRoot(rootLastComponent: (rootPath as NSString).lastPathComponent) else { return nil }
        return .fileSystem(rootURL: rootURL, fileSystem)
    }

    func resolveSession(for info: FileBrowsingDomain.ConnectionInfo) throws -> SMBSession {
        guard let host = info.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { throw SMBError.invalidConnectionInfo }
        let port = info.port ?? 445
        var username = info.username ?? "guest"
        var password = ""
        if let credentialStore, let credential = try credentialStore.loadCredential(for: info) {
            username = credential.username.isEmpty ? "guest" : credential.username
            password = credential.password
        }
        guard let serverURL = URL(string: "smb://\(host):\(port)") else { throw SMBError.invalidConnectionInfo }
        return SMBSession(
            identity: SMBSessionIdentity(host: host.lowercased(), port: port, username: username, secretFingerprint: SMBSessionIdentity.fingerprint(of: password)),
            serverURL: serverURL,
            credential: URLCredential(user: username, password: password, persistence: .forSession)
        )
    }

    static func makeManager(for session: SMBSession) throws -> SMB2Manager {
        guard let manager = SMB2Manager(url: session.serverURL, credential: session.credential) else {
            throw SMBError.protocolFailed("Failed to initialize SMB client.")
        }
        return manager
    }

    private static func classify(_ error: Error) -> SMBError {
        if let smbError = error as? SMBError { return smbError }
        let reason = error.localizedDescription
        let lower = reason.lowercased()
        if (error as NSError).domain == NSURLErrorDomain { return .networkFailed(reason) }
        if lower.contains("auth") || lower.contains("logon") || lower.contains("login") || lower.contains("access denied") { return .authenticationFailed }
        if lower.contains("network") || lower.contains("timed out") || lower.contains("host") || lower.contains("connect") { return .networkFailed(reason) }
        return .protocolFailed(reason)
    }

    static func connectionFailure(for error: SMBError) -> RemoteConnectionFailure {
        switch error {
        case .authenticationFailed: .credentialsRejected
        case .invalidConnectionInfo: .invalidAddress
        case .notConnected, .networkFailed, .protocolFailed, .streamingFailed, .noShareSelected: .serverUnreachable
        }
    }

    private func prepareShare(for path: String) async throws -> String {
        guard let (shareName, relativePath) = Self.shareAndRelativePath(for: path) else { throw SMBError.noShareSelected }
        try await selectShare(shareName)
        return relativePath
    }

    static func shareAndRelativePath(for path: String) -> (share: String, relativePath: String)? {
        let components = normalizeAbsolutePath(path).split(separator: "/", omittingEmptySubsequences: true)
        guard let share = components.first else { return nil }
        let remainder = components.dropFirst().joined(separator: "/")
        return (String(share), remainder.isEmpty ? "/" : "/\(remainder)")
    }

    static func shareRelativePath(for path: String, rootPath: String) -> String {
        let normalizedPath = normalizeAbsolutePath(path)
        guard let shareName = normalizeAbsolutePath(rootPath).split(separator: "/", omittingEmptySubsequences: true).first else { return normalizedPath }
        let prefix = "/\(shareName)"
        guard normalizedPath == prefix || normalizedPath.hasPrefix("\(prefix)/") else { return normalizedPath }
        let relative = String(normalizedPath.dropFirst(prefix.count))
        return relative.isEmpty ? "/" : relative
    }

    static func childPath(named name: String, in parentPath: String) -> String {
        let parent = normalizeAbsolutePath(parentPath)
        return parent == "/" ? "/\(name)" : "\(parent)/\(name)"
    }

    static func normalizeAbsolutePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        let leading = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        return leading.count > 1 && leading.hasSuffix("/") ? String(leading.dropLast()) : leading
    }
}

private nonisolated final class SMBByteRangeSource: MediaByteRangeSource, @unchecked Sendable {
    let byteStreamAttributes: MediaByteStreamAttributes
    private let connection: any SMBConnectionProviding
    private let shareName: String
    private let path: String
    private let lock = NSLock()
    private var currentContentLength: Int64?

    init(connection: any SMBConnectionProviding, shareName: String, path: String, reportedContentLength: Int64) {
        self.connection = connection
        self.shareName = shareName
        self.path = path
        byteStreamAttributes = MediaByteStreamAttributes(contentLength: reportedContentLength > 0 ? reportedContentLength : nil, supportsSeeking: true, isLive: false)
    }

    func read(in range: Range<Int64>) async throws -> MediaByteRangeRead {
        let length: Int64
        if let cached = lock.withLock({ currentContentLength }) {
            length = cached
        } else {
            let size = try await connection.contentLength(shareName: shareName, path: path)
            guard size >= 0 else { throw SMBError.streamingFailed("The server did not report the current file size.") }
            lock.withLock { currentContentLength = size }
            length = size
        }
        let upper = min(range.upperBound, length)
        guard range.lowerBound < upper else { return MediaByteRangeRead(data: Data(), contentLength: length, supportsSeeking: true) }
        let data = try await connection.contents(shareName: shareName, atPath: path, range: UInt64(range.lowerBound)..<UInt64(upper))
        return MediaByteRangeRead(data: data, contentLength: length, supportsSeeking: true)
    }
}

private nonisolated final class SMBBluRayDiscFileSystem: BluRayDiscFileSystem, @unchecked Sendable {
    private let connection: any SMBConnectionProviding
    private let shareName: String
    private let rootPath: String

    init(connection: any SMBConnectionProviding, shareName: String, rootPath: String) {
        self.connection = connection
        self.shareName = shareName
        self.rootPath = rootPath
    }

    func contents(of relativePath: String) async throws -> [String] {
        try await connection.directoryItems(shareName: shareName, atPath: joined(relativePath)).map(\.name)
    }

    func openFile(at relativePath: String) async throws -> any BluRayDiscRandomAccessFile {
        let path = joined(relativePath)
        let size = try await connection.contentLength(shareName: shareName, path: path)
        guard size >= 0 else { throw SMBError.streamingFailed("The server did not report the Blu-ray file size.") }
        return SMBBluRayDiscFile(connection: connection, shareName: shareName, path: path, reportedSize: size)
    }

    private func joined(_ relativePath: String) -> String {
        let relative = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !relative.isEmpty else { return rootPath }
        return rootPath == "/" ? "/\(relative)" : "\(rootPath)/\(relative)"
    }
}

private nonisolated struct SMBBluRayDiscFile: BluRayDiscRandomAccessFile, Sendable {
    let connection: any SMBConnectionProviding
    let shareName: String
    let path: String
    let reportedSize: Int64

    var size: Int64 { get async throws { reportedSize } }

    func read(at offset: Int64, count: Int) async throws -> Data {
        guard offset >= 0, count >= 0, offset <= Int64.max - Int64(count) else { throw MediaSourceReadFailure.invalidData }
        let upper = min(reportedSize, offset + Int64(count))
        guard offset < upper else { return Data() }
        return try await connection.contents(shareName: shareName, atPath: path, range: UInt64(offset)..<UInt64(upper))
    }
}

nonisolated struct SMBSessionIdentity: Hashable, Sendable {
    let host: String
    let port: Int
    let username: String
    let secretFingerprint: String

    static func fingerprint(of secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated struct SMBSession: Sendable {
    let identity: SMBSessionIdentity
    let serverURL: URL
    let credential: URLCredential
}

nonisolated final class SMBConnectionPool: @unchecked Sendable {
    static let shared = SMBConnectionPool()
    private let lock = NSLock()
    private var connections: [SMBSessionIdentity: SMBServerConnection] = [:]

    func connection(for identity: SMBSessionIdentity, makeManager: () throws -> SMB2Manager) throws -> SMBServerConnection {
        if let existing = lock.withLock({ connections[identity] }) { return existing }
        let connection = SMBServerConnection(manager: try makeManager())
        return lock.withLock {
            if let existing = connections[identity] { return existing }
            connections[identity] = connection
            return connection
        }
    }
}

nonisolated protocol SMBConnectionProviding: Sendable {
    func listShares() async throws -> [(name: String, comment: String)]
    func connectShare(name: String) async throws
    func directoryItems(atPath path: String) async throws -> [SMBServerConnection.DirectoryItem]
    func directoryItems(shareName: String, atPath path: String) async throws -> [SMBServerConnection.DirectoryItem]
    func contentLength(shareName: String, path: String) async throws -> Int64
    func contents(shareName: String, atPath path: String, range: Range<UInt64>) async throws -> Data
}

actor SMBServerConnection: SMBConnectionProviding {
    struct DirectoryItem: Sendable {
        let name: String
        let isDirectory: Bool
        let sizeInBytes: Int64
        let modifiedAt: Date
    }

    private let manager: SMB2Manager
    init(manager: SMB2Manager) { self.manager = manager }

    func listShares() async throws -> [(name: String, comment: String)] { try await manager.listShares() }
    func connectShare(name: String) async throws { try await manager.connectShare(name: name) }

    func directoryItems(atPath path: String) async throws -> [DirectoryItem] {
        try await manager.contentsOfDirectory(atPath: path).map { item in
            DirectoryItem(
                name: item[.nameKey] as? String ?? "",
                isDirectory: (item[.fileResourceTypeKey] as? URLFileResourceType) == .directory,
                sizeInBytes: item[.fileSizeKey] as? Int64 ?? (item[.fileSizeKey] as? Int).map(Int64.init) ?? 0,
                modifiedAt: item[.contentModificationDateKey] as? Date ?? .distantPast
            )
        }
    }

    func directoryItems(shareName: String, atPath path: String) async throws -> [DirectoryItem] {
        try await manager.connectShare(name: shareName)
        return try await directoryItems(atPath: path)
    }

    func contentLength(shareName: String, path: String) async throws -> Int64 {
        try await manager.connectShare(name: shareName)
        let attrs = try await manager.attributesOfItem(atPath: path)
        return attrs[.fileSizeKey] as? Int64 ?? (attrs[.fileSizeKey] as? Int).map(Int64.init) ?? -1
    }

    func contents(shareName: String, atPath path: String, range: Range<UInt64>) async throws -> Data {
        try await manager.connectShare(name: shareName)
        return try await manager.contents(atPath: path, range: range)
    }
}
