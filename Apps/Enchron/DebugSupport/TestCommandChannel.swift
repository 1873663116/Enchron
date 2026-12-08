#if DEBUG
import AVFoundation
import BluRayDisc
import CryptoKit
import DesignSystem
import Foundation
import GameStreaming
import MediaLibrary
import MediaServer
import MediaSource
import Network
import Playback
import PlaybackCore
#if os(visionOS)
import UIKit
#endif

struct LibraryEvidenceSnapshot: Encodable, Equatable {
    struct Folder: Encodable, Equatable {
        let id: String
        let parentID: String?
        let name: String
    }

    struct Reference: Encodable, Equatable {
        let id: String
        let folderID: String?
        let name: String
        let locatorKind: String
        let sourceIdentity: String
        let sourcePath: String
        let sourceExists: Bool?
        let sourceDigest: String?
        let sizeInBytes: Int64
    }

    struct StagedFile: Encodable, Equatable {
        let name: String
        let sizeInBytes: Int64
        let digest: String
    }

    let folders: [Folder]
    let references: [Reference]
    let stagedFiles: [StagedFile]

    init(library: FileBrowsingDomain.MediaLibrary, folders sourceFolders: [FileBrowsingDomain.LibraryFolder], inboxURL: URL, fileManager: FileManager) {
        folders = sourceFolders
            .map { Folder(id: $0.id.uuidString.lowercased(), parentID: $0.parentID?.uuidString.lowercased(), name: $0.name) }
            .sorted { $0.id < $1.id }
        let locations: [(UUID?, FileBrowsingDomain.MediaReference)] =
            library.references(in: nil).map { (nil, $0) }
            + sourceFolders.flatMap { folder in library.references(in: folder.id).map { (folder.id, $0) } }
        references = locations
            .map { Self.reference($1, folderID: $0, fileManager: fileManager) }
            .sorted { $0.id < $1.id }
        let candidates = (try? fileManager.contentsOfDirectory(at: inboxURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        stagedFiles = candidates.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let digest = Self.fileDigest(url) else { return nil }
            return StagedFile(name: url.lastPathComponent, sizeInBytes: Int64(values.fileSize ?? 0), digest: digest)
        }
        .sorted { $0.name < $1.name }
    }

    private static func reference(_ reference: FileBrowsingDomain.MediaReference, folderID: UUID?, fileManager: FileManager) -> Reference {
        let id = reference.id.uuidString.lowercased()
        let folder = folderID?.uuidString.lowercased()
        switch reference.locator {
        case .sourceItem(let dataSourceID, let path):
            let identity = digest(Data("sourceItem\u{0}\(dataSourceID.uuidString.lowercased())\u{0}\(path)".utf8))
            return Reference(
                id: id, folderID: folder, name: reference.name, locatorKind: "sourceItem",
                sourceIdentity: identity, sourcePath: path, sourceExists: nil, sourceDigest: nil, sizeInBytes: reference.sizeInBytes
            )
        case .file(let bookmark, let relativePath):
            let identity = digest(bookmark + Data([0]) + Data(relativePath.utf8))
            var stale = false
            let root = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            let source = stale ? nil : root.map { relativePath.isEmpty ? $0 : $0.appending(path: relativePath).standardizedFileURL }
            let accessStarted = source?.startAccessingSecurityScopedResource() == true
            defer { if accessStarted { source?.stopAccessingSecurityScopedResource() } }
            return Reference(
                id: id, folderID: folder, name: reference.name, locatorKind: "file",
                sourceIdentity: identity, sourcePath: source?.path ?? "unresolved",
                sourceExists: source.map { fileManager.fileExists(atPath: $0.path) },
                sourceDigest: source.flatMap(Self.fileDigest), sizeInBytes: reference.sizeInBytes
            )
        }
    }

    private static func fileDigest(_ url: URL) -> String? {
        guard let input = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? input.close() }
        var hasher = SHA256()
        do {
            while let data = try input.read(upToCount: 1_048_576), !data.isEmpty { hasher.update(data: data) }
        } catch {
            return nil
        }
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct ProductStateResetReceipt: Encodable, Equatable {
    static let schemaValue = "enchron.regression.product-state-reset@1"

    let schema: String
    let removedReferenceCount: Int
    let removedFolderCount: Int
    let removedManagedDefaultKeys: [String]
    let remainingReferenceCount: Int
    let remainingFolderCount: Int
    let remainingManagedDefaultKeys: [String]
    let createdFolderNames: [String]

    init(
        removedReferenceCount: Int,
        removedFolderCount: Int,
        removedManagedDefaultKeys: [String],
        remainingReferenceCount: Int,
        remainingFolderCount: Int,
        remainingManagedDefaultKeys: [String],
        createdFolderNames: [String]
    ) {
        self.schema = Self.schemaValue
        self.removedReferenceCount = removedReferenceCount
        self.removedFolderCount = removedFolderCount
        self.removedManagedDefaultKeys = removedManagedDefaultKeys.sorted()
        self.remainingReferenceCount = remainingReferenceCount
        self.remainingFolderCount = remainingFolderCount
        self.remainingManagedDefaultKeys = remainingManagedDefaultKeys.sorted()
        self.createdFolderNames = createdFolderNames.sorted()
    }

    static func managedDefaultKeys(in defaults: UserDefaults) -> [String] {
        defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("enchron.") || $0.hasPrefix("server-certificate-fingerprint.") }
            .sorted()
    }
}

struct StagedMediaFolder {
    enum Entry: String {
        case root
        case bdmv
    }

    let url: URL

    init(inbox: URL, directory: String, entry: Entry, fileManager: FileManager = .default) throws {
        _ = fileManager
        guard directory.isEmpty == false, directory != ".", directory != "..",
              (directory as NSString).lastPathComponent == directory else {
            throw TestMediaDirectorySource.SourceError.invalidDirectoryName
        }
        let root = inbox.appending(path: directory, directoryHint: .isDirectory)
        let selected = entry == .root ? root : root.appending(path: "BDMV", directoryHint: .isDirectory)
        for candidate in [root, selected] {
            let values = try candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw TestMediaDirectorySource.SourceError.destinationIsNotDirectory
            }
        }
        url = selected
    }
}

struct TestMediaDirectorySource: Equatable {
    enum SourceError: LocalizedError {
        case invalidDirectoryName
        case invalidMediaFileName
        case invalidMemberFileName(String)
        case duplicateMemberFileName(String)
        case missingMediaFile
        case directoryConflictsWithMember
        case unavailableInbox
        case unavailableMember(String)
        case destinationIsNotDirectory

        var errorDescription: String? {
            switch self {
            case .invalidDirectoryName:
                return "The media directory name must be one direct TestMediaInbox child."
            case .invalidMediaFileName:
                return "The media file name must be one direct TestMediaInbox child."
            case .invalidMemberFileName(let name):
                return "The directory member is not one direct TestMediaInbox file: \(name)."
            case .duplicateMemberFileName(let name):
                return "The media directory contains a duplicate member name: \(name)."
            case .missingMediaFile:
                return "The media directory members must include the requested media file."
            case .directoryConflictsWithMember:
                return "The media directory name conflicts with one of its member files."
            case .unavailableInbox:
                return "TestMediaInbox is unavailable."
            case .unavailableMember(let name):
                return "TestMediaInbox does not contain the regular staged file \(name)."
            case .destinationIsNotDirectory:
                return "The requested TestMediaInbox directory name is occupied by a file."
            }
        }
    }

    let directoryName: String
    let mediaFileName: String
    let memberFileNames: [String]

    init(directoryName: String, mediaFileName: String, memberFileNames: [String]) throws {
        guard Self.isDirectChildName(directoryName) else { throw SourceError.invalidDirectoryName }
        guard Self.isDirectChildName(mediaFileName) else { throw SourceError.invalidMediaFileName }
        var uniqueNames: Set<String> = []
        for name in memberFileNames {
            guard Self.isDirectChildName(name) else { throw SourceError.invalidMemberFileName(name) }
            guard uniqueNames.insert(name).inserted else { throw SourceError.duplicateMemberFileName(name) }
        }
        guard uniqueNames.contains(mediaFileName) else { throw SourceError.missingMediaFile }
        guard uniqueNames.contains(directoryName) == false else { throw SourceError.directoryConflictsWithMember }
        self.directoryName = directoryName
        self.mediaFileName = mediaFileName
        self.memberFileNames = uniqueNames.sorted()
    }

    func materialize(in inboxURL: URL, fileManager: FileManager) throws -> URL {
        let inbox = inboxURL.standardizedFileURL
        let inboxValues = try? inbox.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard inboxValues?.isDirectory == true, inboxValues?.isSymbolicLink != true else { throw SourceError.unavailableInbox }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let members = try memberFileNames.map { name -> URL in
            let url = inbox.appending(path: name, directoryHint: .notDirectory)
            let values = try? url.resourceValues(forKeys: keys)
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { throw SourceError.unavailableMember(name) }
            return url
        }
        let stagingURL = inbox.appending(path: ".enchron-directory-import-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: stagingURL) }
        for memberURL in members {
            try fileManager.copyItem(at: memberURL, to: stagingURL.appending(path: memberURL.lastPathComponent, directoryHint: .notDirectory))
        }
        let directoryURL = inbox.appending(path: directoryName, directoryHint: .isDirectory)
        var destinationIsDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: directoryURL.path, isDirectory: &destinationIsDirectory) {
            guard destinationIsDirectory.boolValue else { throw SourceError.destinationIsNotDirectory }
            try fileManager.removeItem(at: directoryURL)
        }
        try fileManager.moveItem(at: stagingURL, to: directoryURL)
        return directoryURL
    }

    private static func isDirectChildName(_ value: String) -> Bool {
        value.isEmpty == false && value != "." && value != ".."
            && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
            && (value as NSString).lastPathComponent == value
    }
}

struct DirectoryMediaImportReceipt: Encodable, Equatable {
    static let schemaValue = "enchron.regression.directory-media-import@1"

    enum ReceiptError: LocalizedError {
        case mismatchedReference
        case unresolvedBookmark
        case bookmarkRootIsNotDirectory
        case unavailableMember(String)

        var errorDescription: String? {
            switch self {
            case .mismatchedReference:
                return "The imported media reference does not identify the requested directory media."
            case .unresolvedBookmark:
                return "The imported media directory bookmark is unavailable."
            case .bookmarkRootIsNotDirectory:
                return "The imported bookmark does not resolve to a directory."
            case .unavailableMember(let name):
                return "The imported directory does not contain the regular member \(name)."
            }
        }
    }

    let schema: String
    let directoryName: String
    let mediaFileName: String
    let memberFileNames: [String]
    let referenceID: String
    let bookmarkRootPath: String
    let bookmarkRootIsDirectory: Bool
    let mediaRelativePath: String
    let mediaSourcePath: String

    init(source: TestMediaDirectorySource, reference: FileBrowsingDomain.MediaReference, fileManager: FileManager) throws {
        _ = fileManager
        guard reference.name == source.mediaFileName,
              case .file(let bookmark, let relativePath) = reference.locator,
              relativePath == source.mediaFileName,
              relativePath.isEmpty == false else {
            throw ReceiptError.mismatchedReference
        }
        var stale = false
        guard let resolvedRoot = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
              stale == false else {
            throw ReceiptError.unresolvedBookmark
        }
        let root = resolvedRoot.standardizedFileURL
        let accessStarted = root.startAccessingSecurityScopedResource()
        defer { if accessStarted { root.stopAccessingSecurityScopedResource() } }
        let rootValues = try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues?.isDirectory == true, rootValues?.isSymbolicLink != true else {
            throw ReceiptError.bookmarkRootIsNotDirectory
        }
        let memberKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        for name in source.memberFileNames {
            let values = try? root.appending(path: name, directoryHint: .notDirectory).resourceValues(forKeys: memberKeys)
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { throw ReceiptError.unavailableMember(name) }
        }
        schema = Self.schemaValue
        directoryName = source.directoryName
        mediaFileName = source.mediaFileName
        memberFileNames = source.memberFileNames
        referenceID = reference.id.uuidString.lowercased()
        bookmarkRootPath = root.path
        bookmarkRootIsDirectory = true
        mediaRelativePath = relativePath
        mediaSourcePath = root.appending(path: relativePath, directoryHint: .notDirectory).standardizedFileURL.path
    }
}

nonisolated struct EmbyRuntimeIdentityCleanup: @unchecked Sendable {
    enum CleanupError: LocalizedError {
        case removalFailed

        var errorDescription: String? { "The staged Emby runtime identity could not be removed." }
    }

    private let fileURL: URL
    private let removeFile: (URL) throws -> Void

    init(fileURL: URL, fileManager: FileManager) {
        self.init(fileURL: fileURL, removeFile: { try fileManager.removeItem(at: $0) })
    }

    init(fileURL: URL, removeFile: @escaping (URL) throws -> Void) {
        self.fileURL = fileURL
        self.removeFile = removeFile
    }

    @MainActor
    func perform<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        let outcome: Result<T, any Error>
        do {
            outcome = .success(try await operation())
        } catch {
            outcome = .failure(error)
        }
        do {
            try removeFile(fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        } catch {
            throw CleanupError.removalFailed
        }
        return try outcome.get()
    }
}

@MainActor
final class TestCommandChannel {
    private struct Request: Decodable {
        let id: String
        let verb: String
        let args: [String: String]
        let token: String?

        init(id: String, verb: String, args: [String: String], token: String? = nil) {
            self.id = id
            self.verb = verb
            self.args = args
            self.token = token
        }
    }

    private struct Response: Encodable {
        struct MenuItem: Encodable {
            let id: String
            let title: String
            let isSelected: Bool
        }

        let id: String
        let ok: Bool
        let detail: String?
        let payload: [String]?
        var menuItems: [MenuItem]?
        var librarySnapshot: LibraryEvidenceSnapshot?
        var productStateResetReceipt: ProductStateResetReceipt?
        var directoryMediaImportReceipt: DirectoryMediaImportReceipt?
        var systemImportDeliverySnapshot: SystemImportDeliveryDiagnostics.Snapshot?
        var viewingStorageSnapshot: ViewingStorageDiagnosticSnapshot?
        var transitionTraceSnapshot: PlaybackSwitchStateSnapshot?
        var transitionTraceAnalysis: PlaybackSwitchStateAnalysis?
        var embySignInReceipt: MediaServerSignInReceipt?
    }

    private struct CommandError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let appModel: AppModel
    private let mediaLibrary: MediaLibraryViewModel
    private let mediaLibraryUIState: MediaLibraryUIState
    private let fileBrowser: FileBrowsingViewModel
    private let playbackSession: PlaybackSessionModel
    private let playbackRuntime: PlaybackRuntime
    private let playbackLauncher: PlaybackLaunchCoordinator
    private let settings: SettingsViewModel
    private var playbackSwitchStateRing = PlaybackSwitchStateRing(capacity: 2_048)
    private let embySession: MediaServerSessionViewModel
    private let streaming: StreamingModel
    private let fileManager: FileManager
    private let defaults: UserDefaults
    private let commandURL: URL
    private let commandsURL: URL
    private let responsesURL: URL
    private let responseSessionURL: URL
    private let channelEndpointURL: URL
    private let channelToken = UUID().uuidString
    private let inboxURL: URL
    private let embyRuntimeIdentityURL: URL
    private var pollingTask: Task<Void, Never>?
    private var tcpServer: TestChannelTCPServer?
    private var lastHandledCommandID: String?
    private var lastCommandSignature: (Date, Int)?

    init(
        appModel: AppModel,
        mediaLibrary: MediaLibraryViewModel,
        mediaLibraryUIState: MediaLibraryUIState,
        fileBrowser: FileBrowsingViewModel,
        playbackSession: PlaybackSessionModel,
        playbackRuntime: PlaybackRuntime,
        playbackLauncher: PlaybackLaunchCoordinator,
        settings: SettingsViewModel,
        embySession: MediaServerSessionViewModel,
        streaming: StreamingModel,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard
    ) throws {
        self.appModel = appModel
        self.mediaLibrary = mediaLibrary
        self.mediaLibraryUIState = mediaLibraryUIState
        self.fileBrowser = fileBrowser
        self.playbackSession = playbackSession
        self.playbackRuntime = playbackRuntime
        self.playbackLauncher = playbackLauncher
        self.settings = settings
        self.embySession = embySession
        self.streaming = streaming
        self.fileManager = fileManager
        self.defaults = defaults

        let documentsURL = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        commandURL = documentsURL.appending(path: "test-command.json")
        commandsURL = documentsURL.appending(path: "test-commands", directoryHint: .isDirectory)
        responsesURL = documentsURL.appending(path: "test-responses", directoryHint: .isDirectory)
        responseSessionURL = documentsURL.appending(path: "test-response-session.txt")
        channelEndpointURL = documentsURL.appending(path: "test-channel.json")
        inboxURL = documentsURL.appending(path: "TestMediaInbox", directoryHint: .isDirectory)
        let regressionURL = documentsURL.appending(path: "Regression", directoryHint: .isDirectory)
        embyRuntimeIdentityURL = regressionURL.appending(path: "emby-runtime-identity.json", directoryHint: .notDirectory)

        try ensureDirectory(inboxURL, replacingFile: true)
        try? fileManager.removeItem(at: commandURL)
        try ensureDirectory(commandsURL, replacingFile: false)
        try removeJSONFiles(in: commandsURL)
        try ensureDirectory(responsesURL, replacingFile: false)
        try ensureDirectory(regressionURL, replacingFile: true)
    }

    func start() {
        if tcpServer == nil {
            let server = TestChannelTCPServer(
                token: channelToken,
                endpointURL: channelEndpointURL
            ) { [weak self] data in
                guard let self else { return Data("{\"id\":\"\",\"ok\":false}".utf8) }
                return await self.handleTCPRequest(data)
            }
            tcpServer = server
            server.start()
        }
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while Task.isCancelled == false {
                await self?.processRequestIfPresent()
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    func usePlaybackSwitchStateRing(_ ring: PlaybackSwitchStateRing) {
        playbackSwitchStateRing = ring
    }

    private func ok(_ request: Request, detail: String? = nil, payload: [String]? = nil) -> Response {
        Response(id: request.id, ok: true, detail: detail, payload: payload)
    }

    private func fail(_ request: Request, _ detail: String, payload: [String]? = nil) -> Response {
        Response(id: request.id, ok: false, detail: detail, payload: payload)
    }

    private func recordEvidence(_ message: String) {
        SurfaceInputProbes.record(message, retention: .evidence)
    }

    private func ensureDirectory(_ url: URL, replacingFile: Bool) throws {
        if replacingFile {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue == false {
                try fileManager.removeItem(at: url)
            }
        }
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func removeJSONFiles(in directory: URL, excluding: URL? = nil) throws {
        for url in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.pathExtension == "json" && url != excluding {
            try fileManager.removeItem(at: url)
        }
    }

    private func requireNonEmpty(_ request: Request, _ key: String, _ message: String) throws -> String {
        guard let value = request.args[key], value.isEmpty == false else { throw CommandError(message: message) }
        return value
    }

    private func streamSessionValue() -> String {
        streaming.session?.readableValue ?? "unavailable"
    }

    private func resolveStreamHost(_ token: String) -> HostID? {
        if let exact = streaming.hosts.first(where: { $0.id.rawValue == token }) { return exact.id }
        return streaming.hosts.first { $0.name == token || $0.name.localizedCaseInsensitiveContains(token) }?.id
    }

    private func requireStreamHost(_ request: Request, includeHosts: Bool = true) throws -> HostID {
        guard let host = request.args["host"] else { throw CommandError(message: "\(request.verb) requires host") }
        guard let hostID = resolveStreamHost(host) else {
            let suffix = includeHosts ? "; hosts: \(streaming.hosts.map(\.name).joined(separator: ", "))" : ""
            throw CommandError(message: "\(request.verb) could not resolve host \(host)\(suffix)")
        }
        return hostID
    }

    private func resolveStreamApplication(_ token: String) -> HostApplication? {
        let applications = streaming.applications
        if let exact = applications.first(where: { $0.id.rawValue == token }) { return exact }
        return applications.first {
            $0.name.localizedCaseInsensitiveContains(token) || token.localizedCaseInsensitiveContains($0.name)
        }
    }

    private func clearLibrary() -> (references: Int, folders: Int) {
        let removedReferences = allReferences
        for reference in removedReferences { mediaLibrary.remove(reference) }
        mediaLibrary.navigateToRoot()
        let removedFolders = mediaLibrary.allFolders
        for folder in removedFolders.reversed() { mediaLibrary.remove(folder) }
        return (removedReferences.count, removedFolders.count)
    }

    private func waitForPlaybackStart(before: PlaybackModel.PlaybackPosition, maxSteps: Int) async throws -> Bool {
        for _ in 0 ..< maxSteps {
            try await Task.sleep(for: .milliseconds(100))
            let now = playbackRuntime.playbackPosition
            if now.duration != before.duration || now.seconds < before.seconds { return true }
        }
        return false
    }

    private func verifyMediaImport(before: Set<UUID>, emptyMessage: String) throws {
        if let detail = mediaLibrary.lastErrorMessage { throw CommandError(message: detail) }
        guard allReferences.contains(where: { before.contains($0.id) == false }) else {
            throw CommandError(message: emptyMessage)
        }
    }

    private func handleTCPRequest(_ data: Data) async -> Data {
        let request: Request
        do {
            request = try JSONDecoder().decode(Request.self, from: data)
        } catch {
            let failure = Response(id: "", ok: false, detail: error.localizedDescription, payload: nil)
            return (try? JSONEncoder().encode(failure)) ?? Data("{\"id\":\"\",\"ok\":false}".utf8)
        }
        guard request.token == channelToken else {
            let failure = fail(request, "unauthorized test channel token")
            return (try? JSONEncoder().encode(failure)) ?? Data("{\"id\":\"\",\"ok\":false}".utf8)
        }
        let response = await executeRequest(request)
        return (try? JSONEncoder().encode(response)) ?? Data("{\"id\":\"\",\"ok\":false}".utf8)
    }

    private func executeRequest(_ request: Request) async -> Response {
        if let evidenceSession = request.args["evidenceSession"], evidenceSession.isEmpty == false {
            SurfaceInputProbes.record(
                "reachability evidence session=\(evidenceSession) command=\(request.id) verb=\(request.verb)",
                retention: .evidenceSession(evidenceSession)
            )
        }
        recordEvidence("testcmd \(request.verb) begin")
        let response: Response
        do {
            response = try await execute(request)
        } catch {
            response = fail(request, error.localizedDescription)
        }
        recordEvidence("testcmd \(request.verb) \(response.ok ? "ok" : "failed")")
        return response
    }

    private func fileSignature(for url: URL) -> (Date, Int)? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate,
              let size = values.fileSize else {
            return nil
        }
        return (modified, size)
    }

    private func processRequestIfPresent() async {
        do {
            guard let requestURL = try nextRequestURL() else { return }
            let signature = requestURL == commandURL ? fileSignature(for: requestURL) : nil
            let request: Request
            do {
                request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: requestURL))
            } catch {
                if requestURL != commandURL {
                    try? fileManager.removeItem(at: requestURL)
                    throw error
                }
                return
            }
            if requestURL == commandURL && request.id == lastHandledCommandID {
                lastCommandSignature = signature
                return
            }
            try prepareEvidenceSession(for: request, requestURL: requestURL)
            let responseURL = responsesURL.appending(path: "\(request.id).json")
            if fileManager.fileExists(atPath: responseURL.path) {
                if requestURL == commandURL {
                    lastHandledCommandID = request.id
                    lastCommandSignature = signature
                }
                return
            }
            let response = await executeRequest(request)
            try JSONEncoder().encode(response).write(to: responseURL, options: .atomic)
            if requestURL == commandURL {
                lastHandledCommandID = request.id
                lastCommandSignature = signature
            }
        } catch {
            recordEvidence("testcmd channel failed error=\(error.localizedDescription)")
        }
    }

    private func nextRequestURL() throws -> URL? {
        if fileManager.fileExists(atPath: commandURL.path) {
            let signature = fileSignature(for: commandURL)
            let alreadyHandled = lastHandledCommandID != nil
                && signature != nil
                && lastCommandSignature != nil
                && signature?.0 == lastCommandSignature?.0
                && signature?.1 == lastCommandSignature?.1
            if alreadyHandled == false {
                return commandURL
            }
        }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        return try fileManager.contentsOfDirectory(at: commandsURL, includingPropertiesForKeys: Array(keys))
            .filter { url in
                guard url.pathExtension == "json" else { return false }
                let responseURL = responsesURL.appending(path: "\(url.deletingPathExtension().lastPathComponent).json")
                return fileManager.fileExists(atPath: responseURL.path) == false
            }
            .sorted {
                ((try? $0.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast)
                    < ((try? $1.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast)
            }
            .first
    }

    nonisolated private static func switchCounters(_ counters: MediaByteStreamDebugCounters?) -> PlaybackSwitchByteStreamCounters? {
        counters.map { PlaybackSwitchByteStreamCounters(scope: $0.scope, acceptedConnectionCount: $0.acceptedConnectionCount, requestCount: $0.requestCount) }
    }

    private func prepareEvidenceSession(for request: Request, requestURL: URL) throws {
        guard let evidenceSession = request.args["evidenceSession"], evidenceSession.isEmpty == false else { return }
        guard (try? String(contentsOf: responseSessionURL, encoding: .utf8)) != evidenceSession else { return }
        try removeJSONFiles(in: responsesURL)
        try removeJSONFiles(in: commandsURL, excluding: requestURL)
        try evidenceSession.write(to: responseSessionURL, atomically: true, encoding: .utf8)
    }

    private static func makeSelfTestPlayer(frequency: Double, seconds: Double) -> AVAudioPlayer? {
        let sampleRate = 48_000
        let frameCount = max(1, Int(Double(sampleRate) * seconds))
        let amplitude = 0.6 * Double(Int16.max)
        var samples = Data(capacity: frameCount * 4)
        for index in 0..<frameCount {
            let value = Int16(amplitude * sin(2 * .pi * frequency * Double(index) / Double(sampleRate)))
            let lo = UInt8(truncatingIfNeeded: value)
            let hi = UInt8(truncatingIfNeeded: value >> 8)
            samples.append(contentsOf: [lo, hi, lo, hi])
        }
        var wav = Data()
        func put32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: "RIFF".utf8); put32(UInt32(36 + samples.count))
        wav.append(contentsOf: "WAVEfmt ".utf8); put32(16); put16(1); put16(2)
        put32(UInt32(sampleRate)); put32(UInt32(sampleRate * 4)); put16(4); put16(16)
        wav.append(contentsOf: "data".utf8); put32(UInt32(samples.count))
        wav.append(samples)
        return try? AVAudioPlayer(data: wav)
    }

    private func execute(_ request: Request) async throws -> Response {
        switch request.verb {
        case "ping":
            return ok(request)
        case "audioSelfTest":
            return await audioSelfTest(request)
        case "setRendererLeadFrames":
            let frames = request.args["frames"].flatMap(Int.init)
            RendererLeadBudget.setFixedFramesOverride(frames)
            recordEvidence("testcmd setRendererLeadFrames frames=\(frames.map(String.init) ?? "auto")")
            return ok(request, payload: [RendererLeadBudget.currentFixedFramesOverride.map(String.init) ?? "auto"])
        case "setStallLimit":
            let ms = request.args["ms"].flatMap(Int.init)
            PlaybackDebugTuning.stallLimitOverride = ms.map { Duration.milliseconds($0) }
            recordEvidence("testcmd setStallLimit ms=\(ms.map(String.init) ?? "none")")
            return ok(request, payload: [String(describing: PlaybackDebugTuning.stallLimitOverride)])
        case "setSourceReadDelay":
            let ms = request.args["ms"].flatMap(Int.init)
            MediaByteStreamServer.setDebugSourceReadDelay(milliseconds: ms)
            recordEvidence("testcmd setSourceReadDelay ms=\(ms.map(String.init) ?? "none")")
            return ok(request, payload: [MediaByteStreamServer.debugSourceReadDelayMilliseconds().map(String.init) ?? "none"])
        case "streamAddHost", "streamPair", "streamLaunch", "streamResume", "streamDisconnect",
             "streamReconnect", "streamWakeHost", "streamReleaseInput", "streamSnapshot",
             "streamSendPointer", "streamSendKey", "streamQuitApp", "streamSetOptions",
             "streamPinHost", "streamStartDiscovery", "streamStopDiscovery", "streamDiscoveredHosts",
             "streamInjectQuality", "streamSendController", "streamInjectProfile",
             "streamInjectProfileRemove", "streamInjectFeedback", "streamInjectTouchpad",
             "streamInjectMotion", "streamInjectBattery", "streamSendMouse",
             "streamSendHighResScroll", "streamSetSettings", "streamReadSettings":
            return try await executeStreamCommand(request)
        case "probeStatus":
            return probeStatus(request)
        case "armTransitionTrace":
            return try await armTransitionTrace(request)
        case "disarmTransitionTrace":
            let requestedGeneration = request.args["generation"].flatMap(UInt64.init) ?? playbackSwitchStateRing.snapshot().generation
            let disarmed = playbackSwitchStateRing.disarm(generation: requestedGeneration)
            if disarmed {
                playbackRuntime.debugSetPlaybackSwitchSampleHandler(nil)
                playbackRuntime.debugClearPresentationSettlementFault()
            }
            return Response(id: request.id, ok: disarmed, detail: disarmed ? nil : "The transition trace generation did not match.", payload: ["generation=\(requestedGeneration)"])
        case "fetchTransitionTraceSnapshot":
            let snapshot = playbackSwitchStateRing.snapshot()
            if let token = request.args["generationToken"], token.isEmpty == false, String(snapshot.generation) != token {
                throw CommandError(message: "transition snapshot generation does not match arm token.")
            }
            return Response(
                id: request.id, ok: true, detail: nil,
                payload: ["generation=\(snapshot.generation)", "records=\(snapshot.records.count)", "overwritten=\(snapshot.overwrittenRecordCount)"],
                transitionTraceSnapshot: snapshot, transitionTraceAnalysis: .derive(from: snapshot)
            )
        case "embyServerIdentityDigest":
            guard let server = embySession.server else { throw CommandError(message: "No authenticated Emby server is configured.") }
            return ok(request, payload: [SHA256.hash(data: Data(server.id.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()])
        case "embySignIn":
            return try await embySignIn(request)
        case "artworkProbe":
            return try artworkProbe(request)
        case "containerIndexProbe":
            return containerIndexProbe(request)
        case "viewingStorageProbe":
            let snapshot = ViewingStorageDiagnosticSnapshot(
                viewingState: await playbackLauncher.debugViewingStateSnapshot(),
                containerIndex: ContainerIndexCache.shared.debugSnapshot(),
                artwork: ArtworkStore.shared.debugSnapshot(),
                mediaLibrary: mediaLibrary, settings: settings, playbackRuntime: playbackRuntime
            )
            return Response(id: request.id, ok: true, detail: nil, payload: nil, viewingStorageSnapshot: snapshot)
        case "certificateTrustProbe":
            return try certificateTrustProbe(request)
        case "trustCertificate":
            let addresses = try requireNonEmpty(request, "addresses", "trustCertificate requires addresses and fingerprint.")
            let fingerprint = try requireNonEmpty(request, "fingerprint", "trustCertificate requires addresses and fingerprint.")
            let trusted = addresses.split(separator: ",").map(String.init)
            for address in trusted { defaults.set(fingerprint, forKey: "server-certificate-fingerprint.\(address)") }
            return ok(request, payload: trusted.map { "trusted=\($0)" })
        case "toggleControls":
            let requestedVisibility = request.args["visible"].flatMap(Bool.init)
            if requestedVisibility == nil || requestedVisibility != playbackSession.showControls {
                playbackSession.toggleControlsFromPlaybackSurface()
            }
            return ok(request, payload: [String(playbackSession.showControls)])
        case "closeMainWindow":
            guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.session.role == .windowApplication && $0.activationState == .foregroundActive }) else {
                throw CommandError(message: "closeMainWindow found no foreground Window scene.")
            }
            recordEvidence("testcmd closeMainWindow session=\(windowScene.session.persistentIdentifier)")
            UIApplication.shared.requestSceneSessionDestruction(windowScene.session, options: nil)
            return ok(request, payload: [])
        case "sceneSessions":
            let payload = UIApplication.shared.openSessions.sorted { $0.persistentIdentifier < $1.persistentIdentifier }.map { session in
                let scene = session.scene
                let destruction = (scene as? UIWindowScene).map { String($0.destructionConditions.contains(.userInitiatedDismissal)) } ?? "-"
                return "session=\(session.persistentIdentifier) role=\(session.role.rawValue) connected=\(scene != nil)"
                    + " activation=\(scene.map { String($0.activationState.rawValue) } ?? "-") destructionConditions=\(destruction)"
            } + ["appState=\(UIApplication.shared.applicationState.rawValue)"]
            return ok(request, payload: payload)
        case "setWindowSize":
            return try setWindowSize(request)
        case "openEnvironmentCard":
            let requested = try playbackSession.requestEnvironmentCard(
                mediaSessionID: playbackRuntime.activeSessionID,
                wasPlaying: playbackRuntime.productLifecycle == .playing
            )
            return Response(
                id: request.id, ok: requested,
                detail: requested ? nil : "The environment card request was already pending.",
                payload: [String(describing: playbackSession.environmentCardResidency)]
            )
        case "dismissEnvironmentCard":
            playbackSession.environmentCardDismissalRequestRevision &+= 1
            return ok(request, payload: [String(playbackSession.environmentCardDismissalRequestRevision)])
        case "playMedia":
            let name = try requireNonEmpty(request, "name", "playMedia requires a name argument.")
            guard let reference = allReferences.first(where: { $0.name == name }) else {
                throw CommandError(message: "playMedia found no library reference named \(name).")
            }
            let before = playbackRuntime.playbackPosition
            mediaLibrary.play(reference)
            let started = try await waitForPlaybackStart(before: before, maxSteps: 120)
            recordEvidence("testcmd playMedia name=\(name) started=\(started)")
            if !started, let issue = playbackRuntime.userVisibleIssue {
                let refusedAs = String(describing: issue)
                return ok(request, detail: "the item was refused and the app showed: \(refusedAs)", payload: [name, refusedAs])
            }
            return Response(id: request.id, ok: started, detail: started ? nil : "the media session did not change within twelve seconds", payload: [name])
        case "enterSpatial":
            return try enterSpatial(request)
        case "exitSpatial":
            guard let target = playbackSession.playbackPresentation.exitImmersiveTarget else {
                throw CommandError(message: "exitSpatial requires immersive playback.")
            }
            let transition = try playbackSession.requestPlaybackPresentation(
                target, mediaSessionID: playbackRuntime.activeSessionID, wasPlaying: playbackRuntime.productLifecycle == .playing
            )
            recordEvidence("testcmd exitSpatial delivered target=\(target) transition=\(transition.id)")
            return ok(request, payload: [String(describing: target), transition.id.uuidString])
        case "connectWebDAV":
            return try await connectWebDAV(request)
        case "selectLocalFolder":
            guard let path = request.args["path"], path.hasPrefix("/") else {
                throw CommandError(message: "selectLocalFolder requires an absolute path argument.")
            }
            let started = Date()
            await fileBrowser.selectLocalFolder(URL(fileURLWithPath: path, isDirectory: true))
            return Response(
                id: request.id, ok: fileBrowser.lastErrorMessage == nil, detail: fileBrowser.lastErrorMessage,
                payload: ["seconds=\(String(format: "%.2f", Date().timeIntervalSince(started)))"] + fileBrowserState()
            )
        case "addLibraryFile":
            guard let path = request.args["path"], path.hasPrefix("/") else {
                throw CommandError(message: "addLibraryFile requires an absolute path argument.")
            }
            mediaLibrary.addFiles([URL(fileURLWithPath: path)])
            return Response(id: request.id, ok: mediaLibrary.lastErrorMessage == nil, detail: mediaLibrary.lastErrorMessage, payload: ["path=\(path)"])
        case "playServerItem":
            return try await playServerItem(request)
        case "openSourceFile":
            return try await openSourceFile(request)
        case "fileBrowserState":
            return Response(id: request.id, ok: fileBrowser.lastErrorMessage == nil, detail: fileBrowser.lastErrorMessage, payload: fileBrowserState())
        case "playDiscTitle":
            return try playDiscTitle(request)
        case "scrollEmby":
            return try scrollEmby(request)
        case "showPlaybackIssue":
            return try showPlaybackIssue(request)
        case "showFileBrowserError":
            return try showFileBrowserError(request)
        case "setFileBrowserAlertField":
            return try setFileBrowserAlertField(request)
        case "resetFirstFrameProbe":
            MediaFirstFrameProbe.reset()
            return ok(request, payload: [])
        case "seekNormalized":
            return try seekNormalized(request)
        case "playbackProbe":
            return playbackProbe(request)
        case "selectAudioTrack":
            return await selectAudioTrack(request)
        case "selectSubtitleTrack":
            return await selectSubtitleTrack(request)
        case "streamStats":
            let stats = MediaByteStreamServer.debugStatisticsSnapshot()
            return ok(request, payload: ["bytes=\(stats.bytes)", "requests=\(stats.requests)", "block=\(stats.block)"])
        case "pipelineStats":
            return ok(request, payload: await MediaByteStreamServer.debugPipelineSnapshots())
        case "probeSamples":
            return ok(request, payload: await MediaByteStreamServer.debugProbeSamples())
        case "probeCapacity":
            let rate = await MediaByteStreamServer.debugMeasureCapacity(blocks: request.args["blocks"].flatMap(Int.init) ?? 4)
            return ok(request, payload: ["mbps=\(rate ?? 0)"])
        case "probeLatency":
            let seconds = await MediaByteStreamServer.debugMeasureLatency()
            return ok(request, payload: ["ms=\(Int((seconds ?? 0) * 1000))"])
        case "throttle":
            let mbps = request.args["mbps"].flatMap(Double.init) ?? 0
            DebugThrottle.shared.set(mbps * 1_000_000)
            return ok(request, payload: ["mbps=\(mbps)"])
        case "answerResumePrompt":
            MediaFirstFrameProbe.markCommand()
            return try answerResumePrompt(request)
        case "libraryReferences":
            return ok(request, payload: allReferences.map { "\($0.name)|\(String(describing: $0.locator))" })
        case "playLibraryTitle":
            guard let raw = request.args["playlist"], let playlist = UInt32(raw) else {
                throw CommandError(message: "playLibraryTitle requires a playlist argument.")
            }
            guard let title = mediaLibrary.currentBluRayTitles.first(where: { $0.playlistID.rawValue == playlist }) else {
                throw CommandError(
                    message: "playLibraryTitle found no title \(playlist); visible=\(mediaLibrary.currentBluRayTitles.map { String($0.playlistID.rawValue) })."
                )
            }
            mediaLibrary.selectBluRayTitle(title)
            return ok(request, payload: ["playlist=\(playlist)"])
        case "frameStep":
            return try frameStep(request)
        case "primaryTransport":
            return try primaryTransport(request)
        case "setDockedPlacement":
            return try setDockedPlacement(request)
        case "listMenuItems":
            return try performMenuSelection(request, operation: .list)
        case "resetMediaNavigation":
            embySession.debugResetNavigation()
            return ok(request, payload: ["destination=home", "pathDepth=0"])
        case "clearSessionState":
            return await clearSessionState(request)
        case "selectMenuItem":
            let target = try requireNonEmpty(request, "target", "selectMenuItem requires a target argument.")
            return try performMenuSelection(request, operation: .select(target: target))
        case "toggleBlackoutProbeWindow":
            playbackSession.showBlackoutProbeWindow.toggle()
            return ok(request, payload: [String(playbackSession.showBlackoutProbeWindow)])
        case "setViewMode":
            let mode = try requireNonEmpty(request, "mode", "setViewMode requires a mode argument.")
            switch mode {
            case "grid": mediaLibraryUIState.viewMode = .grid
            case "list": mediaLibraryUIState.viewMode = .list
            default: throw CommandError(message: "setViewMode mode must be grid or list.")
            }
            return ok(request, detail: "View mode set to \(mode) without a product gesture.")
        case "setDeveloperMode":
            guard let enabled = request.args["enabled"].flatMap(Bool.init) else {
                throw CommandError(message: "setDeveloperMode requires enabled=true or enabled=false.")
            }
            settings.update { $0.developerModeEnabled = enabled }
            return ok(request, detail: "Developer mode set to \(enabled) without a product gesture.")
        case "leavePlayback":
            await playbackLauncher.stopPlaybackAndWait(reason: .backButton)
            return ok(request, detail: "Left playback without a product gesture.")
        case "clearMediaLibrary":
            let cleared = clearLibrary()
            return ok(request, payload: [
                "removedReferences=\(cleared.references)",
                "removedFolders=\(cleared.folders)",
                "remainingReferences=\(allReferences.count)"
            ])
        case "returnHome":
            if playbackRuntime.activeSessionID != nil {
                await playbackLauncher.stopPlaybackAndWait(reason: .backButton)
            }
            appModel.selectedTab = .files
            mediaLibrary.navigateToRoot()
            mediaLibraryUIState.viewMode = .grid
            fileBrowser.searchText = ""
            var summary = ["tab=files", "viewMode=grid"]
            if request.args["clear"] == "true" {
                let cleared = clearLibrary()
                summary.append("removedReferences=\(cleared.references)")
                summary.append("removedFolders=\(cleared.folders)")
            }
            return ok(request, detail: "Returned to the library home without a product gesture.", payload: summary)
        case "setStereoLayout":
            guard let raw = request.args["layout"], let layout = PlaybackModel.StereoLayout(rawValue: raw) else {
                throw CommandError(message: "setStereoLayout requires layout of mono, sideBySide, or topBottom.")
            }
            guard playbackRuntime.activeSessionID != nil else { throw CommandError(message: "setStereoLayout requires an open playback session.") }
            try await playbackLauncher.applyFormat(projection: playbackRuntime.effectiveProjectionType, stereo: layout)
            return ok(request, payload: ["stereoLayout=\(layout.rawValue)"])
        case "resolveResumePrompt":
            let requested = request.args["action"] ?? "resume"
            guard ["resume", "startOver", "cancel"].contains(requested) else {
                throw CommandError(message: "resolveResumePrompt requires action of resume, startOver, or cancel.")
            }
            let pending = playbackLauncher.pendingResumeDecision != nil
            if pending {
                switch requested {
                case "startOver": playbackLauncher.startPendingPlaybackFromBeginning()
                case "cancel": playbackLauncher.cancelPendingResumeDecision()
                default: playbackLauncher.resumePendingPlayback()
                }
            }
            return ok(request, payload: ["action=\(requested)", "pending=\(pending)"])
        case "reapplyFormat":
            guard playbackRuntime.activeSessionID != nil else { throw CommandError(message: "reapplyFormat requires an open playback session.") }
            try await playbackLauncher.applyFormat(projection: playbackRuntime.effectiveProjectionType, stereo: playbackRuntime.effectiveStereoLayout)
            return ok(request, payload: [
                "projection=\(playbackRuntime.effectiveProjectionType.rawValue)",
                "stereo=\(playbackRuntime.effectiveStereoLayout.rawValue)"
            ])
        case "applyFormat":
            guard let rawProjection = request.args["projection"], let projection = PlaybackModel.ProjectionType(rawValue: rawProjection) else {
                throw CommandError(message: "applyFormat requires projection of flat, equirectangular180, equirectangular360, or customAngle.")
            }
            guard let rawStereo = request.args["stereo"], let stereo = PlaybackModel.StereoLayout(rawValue: rawStereo) else {
                throw CommandError(message: "applyFormat requires stereo of mono, sideBySide, or topBottom.")
            }
            guard playbackRuntime.activeSessionID != nil else { throw CommandError(message: "applyFormat requires an open playback session.") }
            try await playbackLauncher.applyFormat(
                projection: projection,
                horizontalFieldOfViewDegrees: request.args["horizontalFieldOfViewDegrees"].flatMap(Int.init),
                stereo: stereo
            )
            return ok(request, payload: ["projection=\(projection.rawValue)", "stereo=\(stereo.rawValue)"])
        case "batch":
            guard let raw = request.args["calls"], let data = raw.data(using: .utf8),
                  let calls = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw CommandError(message: "batch requires calls as a JSON array.")
            }
            var summary: [String] = []
            for call in calls {
                guard let verb = call["verb"] as? String else { continue }
                let arguments = (call["arguments"] as? [String: Any] ?? [:]).mapValues { ($0 as? String) ?? String(describing: $0) }
                let outcome = try await execute(Request(id: request.id, verb: verb, args: arguments))
                guard outcome.ok else { throw CommandError(message: "batch stopped at \(verb): \(outcome.detail ?? "no detail")") }
                summary.append("\(verb)=ok")
            }
            return ok(request, payload: summary)
        case "clearPlaybackIssue":
            let category = playbackRuntime.userVisibleIssue?.category.rawValue ?? "none"
            playbackRuntime.setUserVisibleIssue(nil)
            return ok(request, payload: ["category=\(category)"])
        case "resetState":
            return try await resetState(request)
        case "importMedia", "deleteLibraryFolder", "importStagedFolder", "importStagedFiles", "importMediaDirectory", "listLibrary":
            return try await executeLibraryCommand(request)
        default:
            throw CommandError(message: "Unknown app command verb: \(request.verb).")
        }
    }

    private func audioSelfTest(_ request: Request) async -> Response {
        let seconds = request.args["seconds"].flatMap(Double.init) ?? 5
        let frequency = request.args["frequency"].flatMap(Double.init) ?? 880
        let session = AVAudioSession.sharedInstance()
        var payload: [String] = []
        if let player = Self.makeSelfTestPlayer(frequency: frequency, seconds: seconds) {
            player.volume = 1
            payload.append(contentsOf: ["started=\(player.play())", "duration=\(player.duration)", "frequency=\(frequency)"])
            try? await Task.sleep(for: .seconds(seconds))
            player.stop()
        } else {
            payload.append("player=none")
        }
        payload.append(contentsOf: [
            "sampleRate=\(session.sampleRate)",
            "volumeOut=\(session.outputVolume)",
            "route=\(session.currentRoute.outputs.first?.portType.rawValue ?? "none")"
        ])
        StreamSessionProbes.record("audio self test " + payload.joined(separator: " "), retention: .evidence)
        return ok(request, payload: payload)
    }

    private func executeStreamCommand(_ request: Request) async throws -> Response {
        switch request.verb {
        case "streamAddHost":
            guard let address = request.args["address"] else { throw CommandError(message: "streamAddHost requires address") }
            let hostID = try await streaming.addHost(addressString: address, name: request.args["name"])
            streaming.selectHost(hostID)
            return ok(request, payload: [hostID.rawValue])
        case "streamPair":
            let hostID = try requireStreamHost(request)
            if let current = streaming.pairing(for: hostID), current.state == .unpaired {
                return ok(request, detail: "existing pairing", payload: [current.id.rawValue, current.pin])
            }
            let challenge = try await streaming.beginPairing(hostID: hostID)
            return ok(request, payload: [challenge.id.rawValue, challenge.pin])
        case "streamLaunch":
            guard request.args["host"] != nil, let app = request.args["app"] else {
                throw CommandError(message: "streamLaunch requires host and app")
            }
            let hostID = try requireStreamHost(request)
            streaming.selectHost(hostID)
            for _ in 0..<6 where streaming.applications.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
            guard let resolved = resolveStreamApplication(app) else {
                return fail(request, "streamLaunch could not resolve \(app); available apps: \(streaming.applications.map(\.name).joined(separator: ", "))")
            }
            try await streaming.launch(hostID: hostID, appID: resolved.id, appName: request.args["name"] ?? resolved.name)
            return ok(request, payload: [streamSessionValue()])
        case "streamResume":
            let hostID = try requireStreamHost(request)
            let resolved = request.args["app"].flatMap(resolveStreamApplication)
            try await streaming.resume(hostID: hostID, appID: resolved?.id, appName: request.args["name"] ?? resolved?.name)
            return ok(request, payload: [streamSessionValue()])
        case "streamDisconnect":
            streaming.disconnect()
            return ok(request)
        case "streamReconnect":
            do {
                try await streaming.reconnect()
            } catch {
                return fail(request, "reconnect failed: \(error)", payload: [streamSessionValue()])
            }
            return ok(request, payload: [streamSessionValue()])
        case "streamWakeHost":
            streaming.wake(hostID: try requireStreamHost(request, includeHosts: false))
            return ok(request, payload: ["woke"])
        case "streamReleaseInput":
            streaming.releaseInputs(cause: "control-hit")
            return ok(request)
        case "streamSnapshot":
            return ok(request, payload: [streamSessionValue()])
        case "streamSendPointer":
            guard let x = request.args["x"].flatMap(Float.init), let y = request.args["y"].flatMap(Float.init) else {
                throw CommandError(message: "streamSendPointer requires x and y")
            }
            streaming.sendPointerMove(normalizedX: x, normalizedY: y)
            return ok(request)
        case "streamSendKey":
            guard let hid = request.args["hid"].flatMap(UInt32.init) else { throw CommandError(message: "streamSendKey requires hid") }
            let flags = request.args["flags"].flatMap(UInt32.init) ?? 0
            if request.args["pulse"] == "1" || request.args["pulse"]?.lowercased() == "true" {
                streaming.sendKey(hidUsage: hid, down: true, modifierFlags: flags)
                try? await Task.sleep(for: .milliseconds(40))
                streaming.sendKey(hidUsage: hid, down: false, modifierFlags: flags)
                return ok(request, detail: "pulsed")
            }
            guard let downRaw = request.args["down"] else { throw CommandError(message: "streamSendKey requires down or pulse") }
            streaming.sendKey(hidUsage: hid, down: downRaw == "1" || downRaw.lowercased() == "true", modifierFlags: flags)
            return ok(request)
        case "streamQuitApp":
            guard let host = request.args["host"], let hostID = resolveStreamHost(host) else {
                return fail(request, "streamQuitApp requires a resolvable host")
            }
            do {
                try await streaming.quitApplication(hostID: hostID)
            } catch {
                return fail(request, "\(error)")
            }
            streaming.refreshReachability(hostID: hostID)
            return ok(request)
        case "streamSetOptions":
            streaming.updateSettings { options in
                if let r = request.args["resolution"].flatMap(StreamResolution.parsed) { options.resolution = r }
                if let v = request.args["fps"].flatMap(Int.init) { options.frameRate = v }
                if let v = request.args["bitrate"].flatMap(Int.init) { options.bitrateKbps = v }
                if let v = request.args["codec"].flatMap(StreamCodecPreference.init(rawValue:)) { options.codec = v }
                if let v = flagValue(request.args["hdr"]) { options.hdrEnabled = v }
                if let v = flagValue(request.args["frameBuffer"]) ?? flagValue(request.args["framePacing"]) { options.frameBuffer = v }
                if let v = flagValue(request.args["customBitrate"]) { options.customBitrateEnabled = v }
                if let v = request.args["customWidth"].flatMap(Int.init) { options.customWidth = v }
                if let v = request.args["customHeight"].flatMap(Int.init) { options.customHeight = v }
                if let v = flagValue(request.args["swapABXY"]) { options.swapABXYButtons = v }
                if let v = flagValue(request.args["audioOnPC"]) { options.playAudioOnPC = v }
                if let v = request.args["mouseTracking"].flatMap(StreamMouseTrackingMode.init(rawValue:)) { options.mouseTrackingMode = v }
                if let v = flagValue(request.args["optimizeGameSettings"]) { options.optimizeGameSettings = v }
            }
            return ok(request, payload: [streaming.settings.readableValue])
        case "streamPinHost":
            let host = try requireNonEmpty(request, "host", "streamPinHost requires host")
            let port = UInt16(clamping: Int(request.args["port"] ?? "") ?? Int(HostAddress.defaultPortBase))
            streaming.pinHostAddress(host: host, portBase: port)
            return ok(request, payload: [host])
        case "streamStartDiscovery":
            streaming.startDiscovery()
            return ok(request, payload: ["discovering"])
        case "streamStopDiscovery":
            streaming.stopDiscovery()
            return ok(request, payload: ["stopped"])
        case "streamDiscoveredHosts":
            return ok(request, payload: streaming.discoveredHosts.map { "\($0.address.host):\($0.address.portBase) \($0.instanceName)" })
        case "streamInjectQuality":
            streaming.injectConnectionQuality(Int32(clamping: Int(request.args["value"] ?? "") ?? 0))
            return ok(request, payload: [streamSessionValue()])
        case "streamSendController":
            let buttons = Set((request.args["buttons"] ?? "").split(separator: ",").compactMap {
                StreamGamepadButton(rawValue: $0.trimmingCharacters(in: .whitespaces))
            })
            let state = StreamGamepadState(
                buttons: buttons,
                leftTrigger: UInt8(clamping: Int(request.args["lt"] ?? "") ?? 0),
                rightTrigger: UInt8(clamping: Int(request.args["rt"] ?? "") ?? 0),
                sticks: StreamGamepadSticks(
                    leftX: Int16(clamping: Int(request.args["lx"] ?? "") ?? 0),
                    leftY: Int16(clamping: Int(request.args["ly"] ?? "") ?? 0),
                    rightX: Int16(clamping: Int(request.args["rx"] ?? "") ?? 0),
                    rightY: Int16(clamping: Int(request.args["ry"] ?? "") ?? 0)
                )
            )
            guard let flags = streaming.sendGamepad(state) else { return fail(request, "no active stream session") }
            return ok(request, payload: ["flags=\(flags)"])
        case "streamInjectProfile":
            let arrival = StreamDebugInjection.arrival(
                controllerNumber: UInt8(clamping: Int(request.args["number"] ?? "") ?? 0),
                activeGamepadMask: UInt16(clamping: Int(request.args["mask"] ?? "") ?? 1),
                kind: request.args["kind"] ?? "xbox",
                capabilities: request.args["caps"] ?? "",
                buttons: request.args["buttons"] ?? ""
            )
            streaming.injectControllerProfile(arrival)
            StreamSessionProbes.record(
                "testcmd inject profile kind=\(arrival.kind.rawValue) caps=\(arrival.capabilities.rawValue) buttons=\(arrival.supportedButtons)",
                retention: .evidence
            )
            return ok(request, payload: ["kind=\(arrival.kind.rawValue)", "caps=\(arrival.capabilities.rawValue)", "buttons=\(arrival.supportedButtons)"])
        case "streamInjectProfileRemove":
            streaming.injectControllerProfile(nil)
            return ok(request, payload: ["removed"])
        case "streamInjectFeedback":
            var feedbackArgs = request.args
            guard let type = feedbackArgs.removeValue(forKey: "type"),
                  let feedback = StreamDebugInjection.feedback(type: type, args: feedbackArgs) else {
                return fail(request, "unknown feedback type or missing arguments")
            }
            streaming.injectControllerFeedback(feedback)
            return ok(request, payload: ["injected=\(type)"])
        case "streamInjectTouchpad":
            guard let x = Float(request.args["x"] ?? ""), let y = Float(request.args["y"] ?? "") else {
                return fail(request, "x and y are required")
            }
            streaming.injectTouchpad(index: Int(request.args["index"] ?? "") ?? 0, x: x, y: y)
            return ok(request, payload: ["x=\(x)", "y=\(y)"])
        case "streamInjectMotion":
            let enabled = flagValue(request.args["enable"]) ?? true
            streaming.setSimulatedMotion(enabled)
            return ok(request, payload: ["motion=\(enabled)"])
        case "streamInjectBattery":
            guard let state = UInt8(request.args["state"] ?? ""), let percentage = UInt8(request.args["percentage"] ?? "") else {
                return fail(request, "state and percentage are required")
            }
            streaming.injectBattery(state: state, percentage: percentage)
            return ok(request, payload: ["state=\(state)", "percentage=\(percentage)"])
        case "streamSendMouse":
            guard streaming.session != nil else { return fail(request, "no active stream session") }
            if let dx = request.args["dx"].flatMap(Int32.init), let dy = request.args["dy"].flatMap(Int32.init) {
                streaming.sendPointerDelta(dx: dx, dy: dy)
            }
            if let code = request.args["button"].flatMap(Int32.init) {
                streaming.sendMouseButton(code: code, down: flagValue(request.args["down"]) ?? true)
            }
            if let scroll = request.args["scroll"].flatMap(Int32.init) { streaming.sendScroll(amount: scroll) }
            return ok(request, payload: [streamSessionValue()])
        case "streamSendHighResScroll":
            guard streaming.session != nil else { return fail(request, "no active stream session") }
            streaming.sendHighResScroll(
                vertical: Int32(Int16(clamping: Int(request.args["vertical"] ?? "") ?? 0)),
                horizontal: Int32(Int16(clamping: Int(request.args["horizontal"] ?? "") ?? 0))
            )
            return ok(request, payload: [streamSessionValue()])
        case "streamSetSettings":
            streaming.updateSettings { settings in
                if let layout = request.args["audioLayout"].flatMap(StreamAudioLayout.init(rawValue:)) { settings.audioLayout = layout }
                if let overlay = flagValue(request.args["statsOverlay"]) { settings.showPerformanceOverlay = overlay }
            }
            return ok(request, payload: [streaming.settings.readableValue])
        default:
            return ok(request, payload: [streaming.settings.readableValue])
        }
    }

    private func probeStatus(_ request: Request) -> Response {
        let status = SurfaceInputProbes.status
        let healthy = status.fileBytes <= status.byteLimit && !status.evidenceOverflowed && !status.writeFailed
        let streamStatus = StreamSessionProbes.status
        let streamHealthy = streamStatus.fileBytes <= streamStatus.byteLimit && !streamStatus.evidenceOverflowed && !streamStatus.writeFailed
        return Response(
            id: request.id, ok: healthy, detail: healthy ? nil : "The DEBUG probe journal is unhealthy.",
            payload: [
                "byteLimit=\(status.byteLimit)", "fileBytes=\(status.fileBytes)", "peakFileBytes=\(status.peakFileBytes)",
                "compactionCount=\(status.compactionCount)", "evidenceOverflowed=\(status.evidenceOverflowed)", "writeFailed=\(status.writeFailed)",
                "streamHealthy=\(streamHealthy)", "streamByteLimit=\(streamStatus.byteLimit)", "streamFileBytes=\(streamStatus.fileBytes)",
                "streamPeakFileBytes=\(streamStatus.peakFileBytes)", "streamCompactionCount=\(streamStatus.compactionCount)",
                "streamEvidenceOverflowed=\(streamStatus.evidenceOverflowed)", "streamWriteFailed=\(streamStatus.writeFailed)"
            ]
        )
    }

    private func armTransitionTrace(_ request: Request) async throws -> Response {
        guard let logicalSessionID = playbackRuntime.activeSessionID else {
            throw CommandError(message: "armTransitionTrace requires active playback.")
        }
        let settlementFault = try request.args["fault"].map { raw -> PlaybackRuntime.DebugPresentationSettlementFault in
            guard let fault = PlaybackRuntime.DebugPresentationSettlementFault(rawValue: raw) else {
                throw CommandError(message: "armTransitionTrace received an unsupported fault.")
            }
            return fault
        }
        if settlementFault != nil, playbackSession.presentationTransition != nil {
            let deadline = Date().addingTimeInterval(5)
            while playbackSession.presentationTransition != nil, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        let generation = playbackSwitchStateRing.arm(
            context: PlaybackSwitchTraceContext(
                logicalSessionID: logicalSessionID,
                settledPresentation: playbackSession.playbackPresentation,
                targetPresentation: playbackSession.presentationTransition?.targetPresentation
            ),
            byteStreamCounters: Self.switchCounters(playbackRuntime.debugCurrentByteStreamCounters())
        )
        playbackRuntime.debugSetPlaybackSwitchSampleHandler { [weak playbackSwitchStateRing] sample, counters in
            playbackSwitchStateRing?.record(sample, byteStreamCounters: Self.switchCounters(counters))
        }
        if let settlementFault { playbackRuntime.debugArmPresentationSettlementFault(settlementFault) }
        recordEvidence("testcmd transitionTrace.arm generation=\(generation) fault=\(settlementFault?.rawValue ?? "none")")
        return ok(request, payload: [
            "generation=\(generation)",
            "capacity=\(playbackSwitchStateRing.snapshot().capacity)",
            "fault=\(settlementFault?.rawValue ?? "none")"
        ])
    }

    private func embySignIn(_ request: Request) async throws -> Response {
        try await EmbyRuntimeIdentityCleanup(fileURL: embyRuntimeIdentityURL, fileManager: fileManager).perform {
            guard let identityDigest = request.args["identityDigest"],
                  identityDigest.hasPrefix("sha256:"),
                  identityDigest.count == "sha256:".count + 64,
                  identityDigest.dropFirst("sha256:".count).allSatisfy({ "0123456789abcdef".contains($0) }) else {
                throw CommandError(message: "embySignIn requires a canonical identity digest.")
            }
            guard fileManager.fileExists(atPath: embyRuntimeIdentityURL.path) else {
                throw CommandError(message: "The staged Emby runtime identity is unavailable.")
            }
            let attributes = try fileManager.attributesOfItem(atPath: embyRuntimeIdentityURL.path)
            guard let permissions = attributes[.posixPermissions] as? NSNumber, permissions.intValue & 0o777 == 0o600 else {
                throw CommandError(message: "The staged Emby runtime identity must use mode 0600.")
            }
            let receipt = try await embySession.embySignIn(
                identityData: try Data(contentsOf: embyRuntimeIdentityURL),
                expectedIdentityDigest: identityDigest
            )
            return Response(id: request.id, ok: true, detail: nil, payload: nil, embySignInReceipt: receipt)
        }
    }

    private func certificateTrustProbe(_ request: Request) throws -> Response {
        let address = try requireNonEmpty(request, "address", "certificateTrustProbe requires address and both fingerprints.")
        guard let expectedPrevious = request.args["expectedPrevious"], let expectedCurrent = request.args["expectedCurrent"] else {
            throw CommandError(message: "certificateTrustProbe requires address and both fingerprints.")
        }
        let canonical: (String) -> String? = { value in
            let hex = value.hasPrefix("sha256:") ? String(value.dropFirst("sha256:".count)) : value
            let compact = hex.filter(\.isHexDigit).lowercased()
            return compact.count == 64 ? "sha256:\(compact)" : nil
        }
        guard let previousFingerprint = canonical(expectedPrevious),
              let currentFingerprint = canonical(expectedCurrent),
              previousFingerprint != currentFingerprint else {
            throw CommandError(message: "certificateTrustProbe requires two distinct SHA-256 fingerprints.")
        }
        let stored = defaults.string(forKey: "server-certificate-fingerprint.\(address)")
        let storedFingerprint = stored.flatMap(canonical)
        let storedReport = storedFingerprint ?? (stored == nil ? "none" : "unrecognized")
        return ok(request, payload: [
            "schema=enchron.regression.certificate-trust-probe@1",
            "storedFingerprint=\(storedReport)",
            "previousFingerprint=\(previousFingerprint)",
            "currentFingerprint=\(currentFingerprint)",
            "currentFingerprintTrusted=\(storedFingerprint == currentFingerprint)",
            "storedMatchesPreviousFingerprint=\(storedFingerprint == previousFingerprint)"
        ])
    }

    private func enterSpatial(_ request: Request) throws -> Response {
        guard let target = playbackSession.playbackPresentation.enterImmersiveTarget else {
            throw CommandError(message: "enterSpatial requires window playback.")
        }
        let environment = try request.args["environment"].map { raw -> SpatialSceneDomain.CinemaEnvironment in
            guard let env = SpatialSceneDomain.CinemaEnvironment(rawValue: raw) else {
                throw CommandError(message: "enterSpatial environment= must be a valid environment.")
            }
            return env
        }
        let effect = try request.args["effect"].map { raw -> SpatialSceneDomain.EnvironmentEffect in
            guard let eff = SpatialSceneDomain.EnvironmentEffect(rawValue: raw) else {
                throw CommandError(message: "enterSpatial effect= must be a valid effect.")
            }
            return eff
        }
        let entry = try playbackSession.requestPlaybackPresentation(
            target, environment: environment, effect: effect,
            mediaSessionID: playbackRuntime.activeSessionID, wasPlaying: playbackRuntime.productLifecycle == .playing
        )
        recordEvidence("testcmd enterSpatial delivered target=\(target) transition=\(entry.id)")
        return ok(request, payload: [String(describing: target), entry.id.uuidString])
    }

    private func connectWebDAV(_ request: Request) async throws -> Response {
        let address = try requireNonEmpty(request, "url", "connectWebDAV requires a url argument.")
        let sourceName = request.args["name"].flatMap { $0.isEmpty ? nil : $0 } ?? address
        let connectionInfo = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .webDAV, address: address)
        let dataSource = FileBrowsingDomain.DataSource(name: sourceName, sourceType: .webDAV, connectionInfo: connectionInfo)
        fileBrowser.addDataSource(dataSource)
        let credential: StorageCredential? = if let user = request.args["username"], let secret = request.args["password"],
                                                !user.isEmpty, !secret.isEmpty {
            StorageCredential(username: user, password: secret)
        } else {
            nil
        }
        if let credential {
            try? fileBrowser.saveCredential(for: dataSource, username: credential.username, password: credential.password)
        }
        let result = await fileBrowser.connectToDataSource(dataSource, credential: credential)
        await fileBrowser.useDefaultFolder()
        recordEvidence("testcmd connectWebDAV url=\(address) result=\(String(describing: result))")
        return Response(
            id: request.id, ok: result == .connected,
            detail: result == .connected ? nil : "connectWebDAV returned \(result).",
            payload: ["sourceID=\(dataSource.id.uuidString)", "result=\(result)"] + fileBrowser.files.map(\.name)
        )
    }

    private func playServerItem(_ request: Request) async throws -> Response {
        let name = try requireNonEmpty(request, "name", "playServerItem requires a name argument.")
        guard let server = embySession.server else { throw CommandError(message: "playServerItem needs a signed in media server.") }
        let page = try await embySession.client.search(name, on: server, query: MediaServerItemQuery(limit: 20))
        guard let hit = page.items.first(where: { $0.metadata.name.localizedCaseInsensitiveContains(name) }) ?? page.items.first else {
            throw CommandError(message: "playServerItem found no item for \(name); total=\(page.totalRecordCount).")
        }
        let selection = MediaServerPlaybackSelection(item: hit, startAction: .fromBeginning)
        let beforeServer = playbackRuntime.playbackPosition
        playbackLauncher.requestPlayback { try await self.embySession.playbackRequest(for: selection) }
        let startedServer = try await waitForPlaybackStart(before: beforeServer, maxSteps: 200)
        return Response(
            id: request.id, ok: startedServer,
            detail: startedServer ? nil : "the server item did not start within twenty seconds",
            payload: [hit.metadata.name]
        )
    }

    private func openSourceFile(_ request: Request) async throws -> Response {
        guard let relativePath = request.args["path"] else { throw CommandError(message: "openSourceFile requires a path argument.") }
        let started = Date()
        if let sourceName = request.args["source"], sourceName != "current" {
            guard let source = fileBrowser.savedDataSources.first(where: { $0.name == sourceName }) else {
                throw CommandError(message: "openSourceFile found no saved source named \(sourceName).")
            }
            let connection = await fileBrowser.connectToDataSource(source)
            guard connection == .connected else { throw CommandError(message: "openSourceFile connection returned \(connection).") }
        }
        let components = relativePath.split(separator: "/").map(String.init)
        guard let fileName = components.last else { throw CommandError(message: "openSourceFile requires a non-empty path.") }
        for component in components.dropLast() {
            guard let folder = fileBrowser.folders.first(where: { $0.name == component }) else {
                throw CommandError(
                    message: "openSourceFile found no folder \(component) under \(fileBrowser.currentRootDisplayName); visible=\(fileBrowser.folders.map(\.name))."
                )
            }
            await fileBrowser.navigateToFolder(folder)
            if let error = fileBrowser.lastErrorMessage {
                throw CommandError(message: "openSourceFile navigation failed at \(component): \(error)")
            }
        }
        guard let file = fileBrowser.files.first(where: { $0.name == fileName }) else {
            throw CommandError(message: "openSourceFile found no file \(fileName); visible=\(fileBrowser.files.map(\.name)).")
        }
        fileBrowser.selectFile(file)
        return ok(request, payload: [
            "seconds=\(String(format: "%.2f", Date().timeIntervalSince(started)))",
            "file=\(file.name)",
            "size=\(file.sizeInBytes)"
        ] + fileBrowserState())
    }

    private func playDiscTitle(_ request: Request) throws -> Response {
        guard let raw = request.args["playlist"], let playlist = UInt32(raw) else {
            throw CommandError(message: "playDiscTitle requires a playlist argument.")
        }
        if let group = request.args["group"] {
            guard let kind = BluRayContentGroupKind(rawValue: group) else {
                throw CommandError(message: "playDiscTitle group= must be a group kind.")
            }
            fileBrowser.openBluRayGroup(kind)
        }
        guard let title = fileBrowser.currentBluRayTitles.first(where: { $0.playlistID.rawValue == playlist }) else {
            throw CommandError(
                message: "playDiscTitle found no title \(playlist); visible=\(fileBrowser.currentBluRayTitles.map { String($0.playlistID.rawValue) })."
            )
        }
        MediaFirstFrameProbe.markCommand()
        fileBrowser.selectBluRayTitle(title)
        return ok(request, payload: [
            "playlist=\(playlist)",
            "name=\(title.displayName)",
            "duration=\(String(format: "%.1f", title.durationSeconds))"
        ])
    }

    private func resetState(_ request: Request) async throws -> Response {
        if request.args["keepSession"] != "true" { await embySession.signOut() }
        let cleared = clearLibrary()
        let savedSourceCount = fileBrowser.savedDataSources.count
        for id in fileBrowser.savedDataSources.map(\.id) { fileBrowser.removeDataSource(id: id) }
        let removedSavedSourceCount = savedSourceCount - fileBrowser.savedDataSources.count
        let keys = ProductStateResetReceipt.managedDefaultKeys(in: defaults)
        for key in keys { defaults.removeObject(forKey: key) }
        mediaLibraryUIState.viewMode = .grid
        fileBrowser.searchText = ""
        var createdFolderNames: [String] = []
        if let folderName = request.args["libraryFolder"], folderName.isEmpty == false {
            mediaLibrary.createFolder(named: folderName)
            if let detail = mediaLibrary.lastErrorMessage { throw CommandError(message: detail) }
            createdFolderNames.append(folderName)
        }
        return Response(
            id: request.id, ok: true,
            detail: "Removed \(cleared.references) library references, removed \(cleared.folders) library folders, "
                + "removed \(removedSavedSourceCount) saved remote sources, and deleted \(keys.count) managed defaults keys.",
            payload: libraryState,
            productStateResetReceipt: ProductStateResetReceipt(
                removedReferenceCount: cleared.references, removedFolderCount: cleared.folders, removedManagedDefaultKeys: keys,
                remainingReferenceCount: allReferences.count, remainingFolderCount: mediaLibrary.allFolders.count,
                remainingManagedDefaultKeys: ProductStateResetReceipt.managedDefaultKeys(in: defaults), createdFolderNames: createdFolderNames
            )
        )
    }

    private func executeLibraryCommand(_ request: Request) async throws -> Response {
        switch request.verb {
        case "importMedia":
            guard let fileName = request.args["file"], fileName.isEmpty == false, fileName != ".", fileName != "..",
                  (fileName as NSString).lastPathComponent == fileName else {
                throw CommandError(message: "importMedia requires a direct TestMediaInbox file name.")
            }
            let fileURL = inboxURL.appending(path: fileName, directoryHint: .notDirectory)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory), isDirectory.boolValue == false else {
                throw CommandError(message: "TestMediaInbox does not contain \(fileName).")
            }
            let before = Set(allReferences.map(\.id))
            mediaLibrary.addFiles([fileURL])
            try verifyMediaImport(before: before, emptyMessage: "The production media import pipeline did not add \(fileName).")
            return ok(request, payload: allReferenceNames)
        case "deleteLibraryFolder":
            let name = try requireNonEmpty(request, "name", "deleteLibraryFolder requires a folder name.")
            guard let folder = mediaLibrary.allFolders.first(where: { $0.name == name }) else {
                return ok(request, payload: mediaLibrary.allFolders.map(\.name))
            }
            mediaLibrary.remove(folder)
            if let detail = mediaLibrary.lastErrorMessage { throw CommandError(message: detail) }
            guard mediaLibrary.allFolders.contains(where: { $0.id == folder.id }) == false else {
                throw CommandError(message: "The production folder deletion left \(name) in the library.")
            }
            return ok(request, payload: mediaLibrary.allFolders.map(\.name))
        case "importStagedFolder":
            guard let directory = request.args["directory"],
                  let entry = StagedMediaFolder.Entry(rawValue: request.args["entry"] ?? "root") else {
                throw CommandError(message: "importStagedFolder requires directory and a root or bdmv entry.")
            }
            let folder = try StagedMediaFolder(inbox: inboxURL, directory: directory, entry: entry)
            if let existing = mediaLibrary.allFolders.first(where: { $0.name == directory }) { mediaLibrary.remove(existing) }
            let before = Set(allReferences.map(\.id))
            await mediaLibrary.addFolder(folder.url)
            try verifyMediaImport(before: before, emptyMessage: "The production folder import pipeline added no media.")
            return ok(request, payload: allReferenceNames)
        case "importStagedFiles":
            let directory = try requireNonEmpty(request, "directory", "importStagedFiles requires a directory.")
            let root = inboxURL.appending(path: directory, directoryHint: .isDirectory)
            let candidates = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            let files = candidates.filter { url in
                ((try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false) == false
                    && FileBrowsingDomain.FileFilter.playable.matches(fileURL: url)
            }
            guard files.isEmpty == false else { throw CommandError(message: "importStagedFiles found no playable file in \(directory).") }
            let before = Set(allReferences.map(\.id))
            mediaLibrary.addFiles(files.sorted { $0.lastPathComponent < $1.lastPathComponent })
            try verifyMediaImport(before: before, emptyMessage: "The production file import added no media.")
            return ok(request, payload: allReferenceNames)
        case "importMediaDirectory":
            guard let directoryName = request.args["directory"], let mediaFileName = request.args["media"],
                  let memberFileNamesJSON = request.args["files"], let encoded = memberFileNamesJSON.data(using: .utf8),
                  let memberFileNames = try? JSONDecoder().decode([String].self, from: encoded) else {
                throw CommandError(message: "importMediaDirectory requires directory, media, and a files JSON array.")
            }
            let source = try TestMediaDirectorySource(directoryName: directoryName, mediaFileName: mediaFileName, memberFileNames: memberFileNames)
            let directoryURL = try source.materialize(in: inboxURL, fileManager: fileManager)
            let before = Set(allReferences.map(\.id))
            await mediaLibrary.addFolder(directoryURL)
            if let detail = mediaLibrary.lastErrorMessage { throw CommandError(message: detail) }
            let additions = allReferences.filter { before.contains($0.id) == false }
            guard additions.count == 1, let reference = additions.first, reference.name == mediaFileName else {
                throw CommandError(message: "The production directory import pipeline did not add exactly one requested media reference.")
            }
            let receipt = try DirectoryMediaImportReceipt(source: source, reference: reference, fileManager: fileManager)
            return Response(id: request.id, ok: true, detail: nil, payload: allReferenceNames, directoryMediaImportReceipt: receipt)
        default:
            return Response(
                id: request.id, ok: true, detail: nil, payload: libraryState,
                librarySnapshot: LibraryEvidenceSnapshot(library: mediaLibrary.library, folders: mediaLibrary.allFolders, inboxURL: inboxURL, fileManager: fileManager),
                systemImportDeliverySnapshot: SystemImportDeliveryDiagnostics.latestSnapshot
            )
        }
    }

    private func artworkProbe(_ request: Request) throws -> Response {
        let currentIdentity = playbackRuntime.currentLaunchRequest?.versionedIdentity?.mediaIdentity
        let key: ArtworkKey
        if let requested = request.args["key"] {
            guard let parsed = ArtworkKey(debugStorageKey: requested) else {
                throw CommandError(message: "artworkProbe key must be one exact media artwork key.")
            }
            key = parsed
        } else if let currentIdentity {
            key = ArtworkKey(mediaStorageKey: currentIdentity.storageKey)
        } else {
            throw CommandError(message: "artworkProbe requires active playback or an exact key.")
        }
        let currentKey = currentIdentity.map { ArtworkKey(mediaStorageKey: $0.storageKey) }
        let current: ArtworkDebugIdentity? = if currentKey == key, let image = playbackRuntime.displayedArtworkImage() {
            try ArtworkStore.shared.debugEncodedIdentity(image, for: key)
        } else {
            nil
        }
        let stored = ArtworkStore.shared.debugStoredIdentity(for: key)
        let counters = currentKey == key ? playbackRuntime.debugCurrentByteStreamCounters() : nil
        return ok(request, payload: [
            "schema=enchron.regression.artwork-probe@1",
            "artworkKey=\(key.debugStorageKey)",
            "currentDigest=\(current?.digest ?? "none")",
            "storedDigest=\(stored?.digest ?? "none")",
            "currentWidth=\(current?.width ?? 0)",
            "currentHeight=\(current?.height ?? 0)",
            "storedBytes=\(stored?.bytes ?? 0)",
            "byteStreamScope=\(counters.map { String($0.scope) } ?? "none")",
            "byteStreamRequestCount=\(counters.map { String($0.requestCount) } ?? "none")"
        ])
    }

    private func containerIndexProbe(_ request: Request) -> Response {
        let snapshot = ContainerIndexCache.shared.debugSnapshot()
        let launch = playbackRuntime.currentLaunchRequest
        let addressKind: String = if let launch {
            if launch.source.isRemote == false {
                "local-file"
            } else {
                switch launch.source.url.host?.lowercased() {
                case "127.0.0.1", "::1": "loopback"
                default: "remote-url"
                }
            }
        } else {
            "none"
        }
        let counters = playbackRuntime.debugCurrentByteStreamCounters()
        return ok(request, payload: [
            "schema=enchron.regression.container-index-probe@1",
            "cacheDigest=\(snapshot.digest)",
            "entryKeys=\(snapshot.entries.map(\.contentRevision).joined(separator: ","))",
            "entryCount=\(snapshot.entries.count)",
            "totalBytes=\(snapshot.totalBytes)",
            "playbackAddressKind=\(addressKind)",
            "sourceIdentity=\(launch?.versionedIdentity.map { "sha256:" + $0.mediaIdentity.storageKey } ?? "none")",
            "contentRevision=\(launch?.versionedIdentity.map { "sha256:" + $0.contentRevision.storageKey } ?? "none")",
            "session=\(playbackRuntime.activeSessionID ?? "none")",
            "mediaName=\((launch?.displayName ?? "none").replacingOccurrences(of: ";", with: ","))",
            "byteStreamScope=\(counters.map { String($0.scope) } ?? "none")",
            "byteStreamRequestCount=\(counters.map { String($0.requestCount) } ?? "none")"
        ])
    }

#if os(visionOS)
    private func performMenuSelection(_ request: Request, operation: DebugMenuSelectionRequest.Operation) throws -> Response {
        guard let host = request.args["host"].flatMap(DebugMenuSelectionHost.init(rawValue:)) else {
            throw CommandError(message: "\(request.verb) requires host=\(DebugMenuSelectionHost.allCases.map(\.rawValue).joined(separator: "|")).")
        }
        guard let family = request.args["family"].flatMap(DebugMenuSelectionFamily.init(rawValue:)) else {
            throw CommandError(message: "\(request.verb) requires family=\(DebugMenuSelectionFamily.allCases.map(\.rawValue).joined(separator: "|")).")
        }
        let menuRequest = DebugMenuSelectionRequest(host: host, family: family, operation: operation)
        NotificationCenter.default.post(name: .debugMenuSelection, object: menuRequest)
        let items: [DebugMenuSelectionSnapshot]
        switch operation {
        case .list:
            guard let listed = menuRequest.items else {
                throw CommandError(message: "No visible \(host.rawValue) host accepted family=\(family.rawValue).")
            }
            items = listed
        case .select(let target):
            guard let selected = menuRequest.selectedItem else {
                if let listed = menuRequest.items {
                    throw CommandError(message: "\(host.rawValue).\(family.rawValue) has no target=\(target); available=\(listed.map(\.id).joined(separator: ",")).")
                }
                throw CommandError(message: "No visible \(host.rawValue) host accepted family=\(family.rawValue).")
            }
            items = [selected]
        }
        return Response(
            id: request.id, ok: true, detail: "host=\(host.rawValue) family=\(family.rawValue)",
            payload: items.map(\.id),
            menuItems: items.map { Response.MenuItem(id: $0.id, title: $0.title, isSelected: $0.isSelected) }
        )
    }

    private func playbackProbe(_ request: Request) -> Response {
        let position = playbackRuntime.playbackPosition
        return ok(request, payload: [
            "position=\(String(format: "%.3f", position.seconds))",
            "duration=\(String(format: "%.3f", position.duration))",
            "speed=\(String(describing: playbackRuntime.currentPlaybackSpeed))",
            "lifecycle=\(String(describing: playbackRuntime.productLifecycle))",
            "waiting=\(playbackRuntime.isWaitingForData)",
            "resumePrompt=\(playbackLauncher.pendingResumeDecision != nil)",
            "audio=\(playbackRuntime.availableAudioTracks.map(\.displayName).joined(separator: " | "))",
            "subtitles=\(playbackRuntime.availableSubtitleTracks.map(\.displayName).joined(separator: " | "))"
        ])
    }

    private func selectAudioTrack(_ request: Request) async -> Response {
        guard let stream = request.args["stream"].flatMap(Int.init),
              let track = playbackRuntime.availableAudioTracks.first(where: { $0.id == String(stream) }) else {
            return fail(request, "unknown audio stream", payload: [])
        }
        do {
            try await playbackRuntime.selectAudioTrack(track)
            return ok(request, payload: ["track=\(track.displayName)"])
        } catch {
            return fail(request, String(describing: error), payload: [])
        }
    }

    private func selectSubtitleTrack(_ request: Request) async -> Response {
        guard let raw = request.args["stream"] else { return fail(request, "stream required", payload: []) }
        let track = raw == "off" ? nil : playbackRuntime.availableSubtitleTracks.first { $0.id.contains("\(raw)") }
        do {
            try await playbackRuntime.selectSubtitleTrack(track)
            return ok(request, payload: ["track=\(track?.displayName ?? "off")"])
        } catch {
            return fail(request, String(describing: error), payload: [])
        }
    }

    private func answerResumePrompt(_ request: Request) throws -> Response {
        let choice = request.args["choice"] ?? "start"
        guard playbackLauncher.pendingResumeDecision != nil else {
            return ok(request, detail: "no pending resume prompt", payload: [])
        }
        if choice == "resume" { playbackLauncher.resumePendingPlayback() } else { playbackLauncher.startPendingPlaybackFromBeginning() }
        return ok(request, payload: ["choice=\(choice)"])
    }

    private func seekNormalized(_ request: Request) throws -> Response {
        guard let position = request.args["position"].flatMap(Double.init), position.isFinite, (0...1).contains(position) else {
            throw CommandError(message: "seekNormalized requires position between 0 and 1.")
        }
        let duration = playbackRuntime.playbackPosition.duration
        guard duration > 0 else { throw CommandError(message: "seekNormalized requires active playback.") }
        let seconds = position * duration
        playbackRuntime.seek(to: seconds, event: .progressBar)
        recordEvidence("testcmd seekNormalized delivered position=\(position) seconds=\(seconds)")
        return ok(request, payload: [String(position), String(seconds)])
    }

    private func primaryTransport(_ request: Request) throws -> Response {
        let transport = PlaybackTransportAvailability(lifecycle: playbackRuntime.productLifecycle, endedAffordance: playbackLauncher.endedAffordance)
        if request.args["perform"].flatMap(Bool.init) == true {
            switch transport.primaryAction {
            case .replay: playbackRuntime.replay()
            case .playNext: playbackLauncher.playEndedContinuation()
            case .pause: playbackRuntime.pause()
            case .play: playbackRuntime.resume()
            }
        }
        return ok(request, payload: [
            "primaryAction=\(transport.primaryAction.rawValue)",
            "enabled=\(transport.primaryActionEnabled)",
            "lifecycle=\(playbackRuntime.productLifecycle.rawValue)",
            "loadingVisibility=\(playbackRuntime.loadingState.visibility.rawValue)",
            "loadingStage=\(playbackRuntime.loadingState.stage?.rawValue ?? "none")"
        ])
    }

    private func frameStep(_ request: Request) throws -> Response {
        let direction = request.args["direction"] ?? "forward"
        guard direction == "forward" || direction == "backward" else {
            throw CommandError(message: "frameStep requires direction=forward or direction=backward.")
        }
        guard let count = Int(request.args["count"] ?? "1"), count >= 1,
              let intervalMillis = Int(request.args["intervalMillis"] ?? "0"), intervalMillis >= 0 else {
            throw CommandError(message: "frameStep requires count >= 1 and intervalMillis >= 0.")
        }
        guard playbackRuntime.playbackPosition.duration > 0 else { throw CommandError(message: "frameStep requires active playback.") }
        let runtime = playbackRuntime
        Task { @MainActor in
            for index in 0..<count {
                if direction == "forward" { runtime.frameStepForward() } else { runtime.frameStepBackward() }
                if index + 1 < count, intervalMillis > 0 { try? await Task.sleep(for: .milliseconds(intervalMillis)) }
            }
        }
        recordEvidence("testcmd frameStep delivered direction=\(direction) count=\(count) intervalMillis=\(intervalMillis)")
        return ok(request, payload: [direction, String(count), String(intervalMillis)])
    }

    private func setDockedPlacement(_ request: Request) throws -> Response {
        guard playbackSession.playbackPresentation == .docked else { throw CommandError(message: "setDockedPlacement requires Docked playback.") }
        guard let axis = request.args["axis"], let value = request.args["value"].flatMap(Double.init), value.isFinite else {
            throw CommandError(message: "setDockedPlacement requires axis and finite value arguments.")
        }
        let applied: Double
        switch axis {
        case "screenSize":
            guard playbackSession.dockedPlacementLimits.screenHeightRange.contains(value) else { throw CommandError(message: "screenSize is outside its product range.") }
            playbackSession.setScreenScale(value); applied = playbackSession.screenScale
        case "distance":
            guard playbackSession.dockedPlacementLimits.distanceRange.contains(value) else { throw CommandError(message: "distance is outside its product range.") }
            playbackSession.setScreenDistance(value); applied = playbackSession.screenDepthOffset
        case "elevation":
            guard playbackSession.dockedPlacementLimits.elevationRange.contains(value) else { throw CommandError(message: "elevation is outside its product range.") }
            playbackSession.setScreenElevation(value); applied = playbackSession.screenViewAngle
        default:
            throw CommandError(message: "setDockedPlacement axis must be screenSize|distance|elevation.")
        }
        recordEvidence("testcmd setDockedPlacement delivered axis=\(axis) value=\(applied)")
        return ok(request, payload: [axis, String(applied)])
    }

    private func showPlaybackIssue(_ request: Request) throws -> Response {
        guard let category = request.args["category"] else { throw CommandError(message: "showPlaybackIssue requires a category argument.") }
        let issue: PlaybackUserVisibleIssue
        if let cause = PlaybackActiveFailure.Cause(rawValue: category) {
            guard let requestID = playbackRuntime.currentLaunchRequest?.id, let mediaSessionID = playbackRuntime.activeSessionID else {
                throw CommandError(message: "showPlaybackIssue active failures require an active media session.")
            }
            issue = .activePlaybackFailure(PlaybackActiveFailure(
                cause: cause, causalPosition: playbackRuntime.playbackPosition,
                runtimeGeneration: playbackRuntime.observationGeneration, requestID: requestID, mediaSessionID: mediaSessionID
            ))
        } else {
            issue = switch category {
            case "mediaOpeningFailed": .mediaOpeningFailed
            case "playbackControlFailed": .playbackControlFailed
            case "presentationConversionFailed": .presentationConversionFailed
            case "surfaceAttachmentFailed": .surfaceAttachmentFailed
            case "environmentLoadingFailed": .environmentLoadingFailed
            case "capabilityUnavailable": .capabilityUnavailable(.videoDecoderUnavailable)
            default: throw CommandError(message: "showPlaybackIssue does not support category \(category).")
            }
        }
        playbackRuntime.setUserVisibleIssue(issue)
        recordEvidence("testcmd showPlaybackIssue delivered category=\(category)")
        return ok(request, payload: [category])
    }

    private func scrollEmby(_ request: Request) throws -> Response {
        guard let page = request.args["page"], ["home", "library", "search", "detail"].contains(page) else {
            throw CommandError(message: "scrollEmby requires page=home|library|search|detail.")
        }
        guard let direction = request.args["direction"].flatMap(MediaServerReachabilityScrollRequest.Direction.init(rawValue:)) else {
            throw CommandError(message: "scrollEmby requires direction=forward|backward.")
        }
        let scrollRequest = MediaServerReachabilityScrollRequest(page: page, direction: direction) { deliveredPage in
            SurfaceInputProbes.record("testcmd scrollEmby delivered page=\(deliveredPage) direction=\(direction.rawValue)", retention: .evidence)
        }
        NotificationCenter.default.post(name: .embyReachabilityScroll, object: scrollRequest)
        guard let handledPage = scrollRequest.handledPage else {
            throw CommandError(message: "No visible Emby page accepted scrollEmby page=\(page).")
        }
        return ok(request, payload: [handledPage, direction.rawValue])
    }

    private func showFileBrowserError(_ request: Request) throws -> Response {
        let message = request.args["message"] ?? "Reachability verification error"
        let errorRequest = FileBrowserReachabilityErrorRequest(message: message)
        NotificationCenter.default.post(name: .fileBrowserReachabilityError, object: errorRequest)
        guard errorRequest.wasHandled else { throw CommandError(message: "No visible Files screen accepted showFileBrowserError.") }
        return ok(request, payload: [message])
    }

    private func setFileBrowserAlertField(_ request: Request) throws -> Response {
        guard let field = request.args["field"].flatMap(FileBrowserAlertFieldRequest.Field.init(rawValue:)),
              let value = request.args["value"] else {
            throw CommandError(message: "setFileBrowserAlertField requires field=newFolderName|renameFolderName and value.")
        }
        let fieldRequest = FileBrowserAlertFieldRequest(field: field, value: value)
        NotificationCenter.default.post(name: .fileBrowserAlertField, object: fieldRequest)
        guard fieldRequest.wasHandled else { throw CommandError(message: "No visible Files alert accepted field=\(field.rawValue).") }
        return ok(request, payload: [field.rawValue])
    }

    private func setWindowSize(_ request: Request) throws -> Response {
        guard playbackSession.playbackPresentation == .portal else { throw CommandError(message: "setWindowSize requires Portal playback.") }
        guard let width = request.args["width"].flatMap(Double.init),
              let height = request.args["height"].flatMap(Double.init),
              width.isFinite, height.isFinite else {
            throw CommandError(message: "setWindowSize requires finite width and height arguments.")
        }
        let size = CGSize(width: width, height: height)
        let bounds = WindowPlaybackLayout.fallback
        guard bounds.contains(size) else {
            throw CommandError(message: "setWindowSize must stay within playback window bounds \(bounds.minimumSize.width)x\(bounds.minimumSize.height) and above.")
        }
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw CommandError(message: "setWindowSize found no foreground Window scene.")
        }
        playbackSession.recordSurfaceInputProbe("setWindowSize requested=\(size.width)x\(size.height)")
        windowScene.requestGeometryUpdate(
            UIWindowScene.GeometryPreferences.Vision(size: size, minimumSize: bounds.minimumSize, maximumSize: nil, resizingRestrictions: .freeform)
        ) { [weak playbackSession] error in
            Task { @MainActor in playbackSession?.recordSurfaceInputProbe("setWindowSize failed error=\(error.localizedDescription)") }
        }
        Task { @MainActor [weak playbackSession, weak windowScene] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let windowScene else { return }
            let applied = windowScene.effectiveGeometry.coordinateSpace.bounds.size
            playbackSession?.recordSurfaceInputProbe("setWindowSize observed=\(applied.width)x\(applied.height)", retention: .evidence)
        }
        return ok(request, payload: ["\(size.width)x\(size.height)"])
    }
#else
    private func setWindowSize(_ request: Request) throws -> Response {
        _ = request
        throw CommandError(message: "setWindowSize requires visionOS.")
    }
#endif

    private var allReferences: [FileBrowsingDomain.MediaReference] {
        let library = mediaLibrary.library
        return library.references(in: nil) + mediaLibrary.allFolders.flatMap { library.references(in: $0.id) }
    }

    private var allReferenceNames: [String] { allReferences.map(\.name) }

    private var libraryState: [String] {
        mediaLibrary.allFolders.map { "folder=\($0.name)" } + allReferenceNames.map { "reference=\($0)" }
    }

    private func clearSessionState(_ request: Request) async -> Response {
        var exitedSpatial = false
        if let target = playbackSession.playbackPresentation.exitImmersiveTarget {
            _ = try? playbackSession.requestPlaybackPresentation(
                target,
                mediaSessionID: playbackRuntime.activeSessionID,
                wasPlaying: playbackRuntime.productLifecycle == .playing
            )
            exitedSpatial = true
        }
        var leftPlayback = false
        if playbackRuntime.activeSessionID != nil || playbackLauncher.pendingResumeDecision != nil {
            await playbackLauncher.stopPlaybackAndWait(reason: .backButton)
            leftPlayback = true
        }
        embySession.debugResetNavigation()
        let state = sessionModalAndSceneState()
        return ok(request, payload: [
            "exitedSpatial=\(exitedSpatial)",
            "leftPlayback=\(leftPlayback)",
            "hasModal=\(state.hasModal)",
            "sceneCount=\(state.sceneCount)"
        ])
    }

#if os(visionOS)
    private func sessionModalAndSceneState() -> (hasModal: Bool, sceneCount: Int) {
        let windowScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication && $0.activationState == .foregroundActive }
        let hasModal = windowScenes.contains { scene in
            scene.windows.contains { window in
                hasPresentedModal(window.rootViewController)
            }
        }
        return (hasModal, windowScenes.count)
    }

    private func hasPresentedModal(_ controller: UIViewController?) -> Bool {
        guard let controller else { return false }
        if controller.presentedViewController != nil { return true }
        return controller.children.contains { hasPresentedModal($0) }
    }
#else
    private func sessionModalAndSceneState() -> (hasModal: Bool, sceneCount: Int) {
        (false, 1)
    }
#endif

    private func fileBrowserState() -> [String] {
        [
            "loading=\(fileBrowser.isLoading)",
            "root=\(fileBrowser.currentRootDisplayName)",
            "source=\(fileBrowser.activeDataSource?.name ?? "local")",
            "files=\(fileBrowser.files.count)",
            "folders=\(fileBrowser.folders.count)",
            "titles=\(fileBrowser.currentBluRayTitles.count)"
        ]
            + fileBrowser.folders.prefix(40).map { "folder=\($0.name)" }
            + fileBrowser.files.prefix(40).map { "file=\($0.name)|\($0.sizeInBytes)" }
            + fileBrowser.currentBluRayGroups.map { "group=\($0.kind.rawValue)|\($0.titles.count)" }
            + fileBrowser.currentBluRayTitles.prefix(60).map {
                "title=\($0.playlistID.rawValue)|\($0.displayName)|\(Int($0.durationSeconds.rounded()))|\($0.isMain ? "main" : "extra")"
            }
    }
}

@MainActor
private enum TestCommandChannelBootstrap {
    static var activeChannel: TestCommandChannel?

    static func installIfEnabled(environment: [String: String], application: EnchronApplication) {
        guard environment["ENCHRON_TEST_CHANNEL"] == "1" else { return }
        UIView.setAnimationsEnabled(false)
        do {
            let channel = try TestCommandChannel(
                appModel: application.appModel,
                mediaLibrary: application.mediaLibraryViewModel,
                mediaLibraryUIState: application.mediaLibraryUIState,
                fileBrowser: application.fileBrowsingViewModel,
                playbackSession: application.playbackSessionModel,
                playbackRuntime: application.playbackRuntime,
                playbackLauncher: application.playbackLauncher,
                settings: application.settingsViewModel,
                embySession: application.embySessionViewModel,
                streaming: application.streamingModel
            )
            channel.usePlaybackSwitchStateRing(application.playbackSwitchStateRing)
            activeChannel = channel
            channel.start()
        } catch {
            SurfaceInputProbes.record("testcmd channel failed error=\(error.localizedDescription)", retention: .evidence)
        }
    }
}

extension EnchronApplication {
    func installTestCommandChannelIfEnabled(environment: [String: String]) {
        TestCommandChannelBootstrap.installIfEnabled(environment: environment, application: self)
    }
}

private func flagValue(_ raw: String?) -> Bool? {
    guard let raw, !raw.isEmpty else { return nil }
    if let value = Int(raw) { return value != 0 }
    switch raw.lowercased() {
    case "true", "yes", "on": return true
    case "false", "no", "off": return false
    default: return nil
    }
}

private nonisolated final class TestChannelTCPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.enchron.test-command-channel.tcp")
    private let token: String
    private let endpointURL: URL
    private let handler: @Sendable (Data) async -> Data
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(token: String, endpointURL: URL, handler: @escaping @Sendable (Data) async -> Data) {
        self.token = token
        self.endpointURL = endpointURL
        self.handler = handler
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    private func startOnQueue() {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        if let tcpOptions = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
        }
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let created = try? NWListener(using: parameters, on: .any) else { return }
        created.stateUpdateHandler = { [weak self, weak created] state in
            guard let self, let created else { return }
            self.handleListenerState(state, listener: created)
        }
        created.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener = created
        created.start(queue: queue)
    }

    private func handleListenerState(_ state: NWListener.State, listener: NWListener) {
        guard self.listener === listener else { return }
        switch state {
        case .ready:
            guard let port = listener.port?.rawValue else { return }
            let payload: [String: Any] = [
                "port": Int(port),
                "token": token,
                "pid": Int(ProcessInfo.processInfo.processIdentifier)
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                try? data.write(to: endpointURL, options: .atomic)
            }
        case .failed, .cancelled:
            self.listener = nil
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.connections.removeValue(forKey: ObjectIdentifier(connection))
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var pending = buffer
            if let data, data.isEmpty == false {
                pending.append(data)
            }
            var lines: [Data] = []
            while let newlineIndex = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<newlineIndex])
                pending.removeSubrange(...newlineIndex)
                if line.isEmpty == false {
                    lines.append(line)
                }
            }
            if lines.isEmpty == false {
                let remaining = pending
                let shouldClose = isComplete || error != nil
                Task { [weak self] in
                    guard let self else { return }
                    for line in lines {
                        var reply = await self.handler(line)
                        reply.append(0x0A)
                        let sent = await self.send(reply, on: connection)
                        if sent == false {
                            self.queue.async { self.close(connection) }
                            return
                        }
                    }
                    self.queue.async {
                        if shouldClose {
                            self.close(connection)
                        } else {
                            self.receiveLoop(connection: connection, buffer: remaining)
                        }
                    }
                }
                return
            }
            if isComplete || error != nil {
                self.close(connection)
                return
            }
            self.receiveLoop(connection: connection, buffer: pending)
        }
    }

    private func send(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }
}

#endif
