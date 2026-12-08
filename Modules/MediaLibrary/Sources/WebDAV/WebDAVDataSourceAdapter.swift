import BluRayDisc
import Foundation
import MediaSource

public nonisolated enum WebDAVError: LocalizedError, Sendable {
    case invalidConnectionInfo, notConnected, invalidResponse, malformedResponse
    case requestFailed(Int)
    case streamingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConnectionInfo: "Invalid WebDAV connection information."
        case .notConnected: "WebDAV data source is not connected."
        case .invalidResponse: "WebDAV server returned an invalid response."
        case .requestFailed(let statusCode): "WebDAV request failed with HTTP status \(statusCode)."
        case .malformedResponse: "WebDAV server returned malformed XML."
        case .streamingFailed(let reason): "WebDAV playback stream failed: \(reason)"
        }
    }
}

nonisolated final class WebDAVDataSourceAdapter: DataSourceConnecting, FileProviding, @unchecked Sendable {
    public var ownerDataSourceID = UUID()
    private var baseURL: URL?
    private var authHeader: String?
    private var connectionInfo: FileBrowsingDomain.ConnectionInfo?
    private(set) public var connectionStatus: FileBrowsingDomain.ConnectionStatus = .disconnected
    private let session: URLSession
    private let credentialStore: CredentialStoring?
    private let failureDiagnoser: RemoteConnectionFailureDiagnoser
    private let filter = FileBrowsingDomain.FileFilter.playable
    private let stateLock = NSLock()
    private var initialRootListing: (url: URL, responses: [PROPFINDParserDelegate.ResponseItem])?

    init(credentialStore: CredentialStoring? = nil, session: URLSession? = nil, failureDiagnoser: RemoteConnectionFailureDiagnoser = .live) {
        self.credentialStore = credentialStore
        self.session = session ?? MediaSourceNetwork.shared.session
        self.failureDiagnoser = failureDiagnoser
    }

    public func connect(with info: FileBrowsingDomain.ConnectionInfo) async throws {
        connectionStatus = .connecting
        var attemptedURL: URL?
        do {
            let rootURL = try buildBaseURL(from: info)
            attemptedURL = rootURL
            authHeader = try buildAuthHeader(info: info)
            baseURL = try await MediaSourceNetwork.shared.withConnectionApproval(to: rootURL) { [self] in
                try await validateConnection(startingAt: rootURL)
            }
            connectionInfo = info
            connectionStatus = .connected
        } catch {
            let failure = await connectionFailure(for: error, attemptedURL: attemptedURL)
            connectionStatus = .failed(failure)
            throw failure
        }
    }

    private func connectionFailure(for error: any Error, attemptedURL: URL?) async -> RemoteConnectionFailure {
        if let failure = error as? RemoteConnectionFailure { return failure }
        if let webDAVError = error as? WebDAVError {
            switch webDAVError {
            case .requestFailed(let code) where code == 401 || code == 403: return .credentialsRejected
            case .requestFailed(let code) where code == 404 || code == 410: return .invalidAddress
            case .invalidConnectionInfo: return .invalidAddress
            case .notConnected, .invalidResponse, .requestFailed, .malformedResponse, .streamingFailed: return .serverUnreachable
            }
        }
        if let attemptedURL { return await failureDiagnoser.diagnose(error, attemptedURL: attemptedURL) }
        return .serverUnreachable
    }

    public func disconnect() {
        baseURL = nil
        authHeader = nil
        connectionInfo = nil
        stateLock.withLock { initialRootListing = nil }
        connectionStatus = .disconnected
    }

    public func listDirectory(at path: String) async throws -> (files: [FileBrowsingDomain.MediaFile], folders: [FileBrowsingDomain.MediaFolder]) {
        guard let baseURL else { throw WebDAVError.notConnected }
        let targetURL = try buildRequestURL(baseURL: baseURL, path: path, asCollection: true)
        let cachedResponses: [PROPFINDParserDelegate.ResponseItem]? = stateLock.withLock {
            guard let cached = initialRootListing, cached.url == targetURL else { return nil }
            initialRootListing = nil
            return cached.responses
        }
        let responses: [PROPFINDParserDelegate.ResponseItem]
        if let cachedResponses {
            responses = cachedResponses
        } else {
            responses = try await performPROPFIND(url: targetURL)
        }
        let targetPath = Self.normalizedComparablePath(targetURL.path)
        var files: [FileBrowsingDomain.MediaFile] = []
        var folders: [FileBrowsingDomain.MediaFolder] = []
        for responseItem in responses {
            guard let href = responseItem.href,
                  let resolvedURL = Self.resolveFileURL(from: href, requestURL: targetURL),
                  Self.normalizedComparablePath(resolvedURL.path) != targetPath else { continue }
            let name = resolvedURL.lastPathComponent.removingPercentEncoding ?? resolvedURL.lastPathComponent
            if isDirectory(responseItem) {
                folders.append(FileBrowsingDomain.MediaFolder(
                    name: name, dataSourceID: ownerDataSourceID, path: resolvedURL.path, url: resolvedURL,
                    modifiedAt: parseHTTPDate(responseItem.lastModified)
                ))
            } else if filter.matches(fileURL: resolvedURL) {
                files.append(FileBrowsingDomain.MediaFile(
                    name: name,
                    sizeInBytes: Int64(responseItem.contentLength ?? "") ?? 0,
                    modifiedAt: parseHTTPDate(responseItem.lastModified) ?? .distantPast,
                    fileExtension: resolvedURL.pathExtension,
                    url: resolvedURL,
                    remoteEntityTag: responseItem.entityTag
                ))
            }
        }
        return (files: files, folders: folders)
    }

    public func listContents(at path: String) async throws -> [FileBrowsingDomain.MediaFile] { try await listFiles(at: path, matching: filter) }
    public func listSubtitleFiles(at path: String) async throws -> [FileBrowsingDomain.MediaFile] { try await listFiles(at: path, matching: .externalSubtitles) }

    public func listFolders(at path: String) async throws -> [FileBrowsingDomain.MediaFolder] {
        guard let baseURL else { throw WebDAVError.notConnected }
        let targetURL = try buildRequestURL(baseURL: baseURL, path: path, asCollection: true)
        let responses = try await performPROPFIND(url: targetURL)
        let targetPath = Self.normalizedComparablePath(targetURL.path)
        return responses.compactMap { responseItem in
            guard isDirectory(responseItem),
                  let href = responseItem.href,
                  let folderURL = Self.resolveFileURL(from: href, requestURL: targetURL),
                  Self.normalizedComparablePath(folderURL.path) != targetPath else { return nil }
            let name = folderURL.lastPathComponent.removingPercentEncoding ?? folderURL.lastPathComponent
            return FileBrowsingDomain.MediaFolder(
                name: name, dataSourceID: ownerDataSourceID, path: folderURL.path, url: folderURL,
                modifiedAt: parseHTTPDate(responseItem.lastModified)
            )
        }
    }

    public func listFiles(in folder: FileBrowsingDomain.MediaFolder, sortBy: FileBrowsingDomain.SortCriteria) async throws -> [FileBrowsingDomain.MediaFile] {
        sortBy.sorted(try await listContents(at: folder.path))
    }

    private func listFiles(at path: String, matching fileFilter: FileBrowsingDomain.FileFilter) async throws -> [FileBrowsingDomain.MediaFile] {
        guard let baseURL else { throw WebDAVError.notConnected }
        let targetURL = try buildRequestURL(baseURL: baseURL, path: path, asCollection: true)
        let responses = try await performPROPFIND(url: targetURL)
        let targetPath = Self.normalizedComparablePath(targetURL.path)
        return responses.compactMap { item in
            guard !isDirectory(item),
                  let href = item.href,
                  let fileURL = Self.resolveFileURL(from: href, requestURL: targetURL),
                  Self.normalizedComparablePath(fileURL.path) != targetPath,
                  fileFilter.matches(fileURL: fileURL) else { return nil }
            let name = fileURL.lastPathComponent.removingPercentEncoding ?? fileURL.lastPathComponent
            return FileBrowsingDomain.MediaFile(
                name: name,
                sizeInBytes: Int64(item.contentLength ?? "") ?? 0,
                modifiedAt: parseHTTPDate(item.lastModified) ?? .distantPast,
                fileExtension: fileURL.pathExtension,
                url: fileURL,
                remoteEntityTag: item.entityTag
            )
        }
    }

    public func resolveURL(for item: FileBrowsingDomain.MediaFile) async throws -> URL {
        guard let baseURL else { throw WebDAVError.notConnected }
        return item.url.scheme == "http" || item.url.scheme == "https" ? item.url : try buildRequestURL(baseURL: baseURL, path: item.url.path)
    }

    public func resolvePlayableSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource {
        guard connectionInfo != nil, let baseURL else { throw WebDAVError.notConnected }
        let url = file.url.scheme == "http" || file.url.scheme == "https" ? file.url : try buildRequestURL(baseURL: baseURL, path: file.url.path)
        let source = WebDAVByteRangeSource(url: url, reportedContentLength: file.sizeInBytes, authorizationHeader: authHeader, session: session)
        do {
            let handle = try await MediaByteStreamServer().register(source: source, filename: file.name, preferredBufferDepth: .automatic)
            return ResolvedMediaSource(byteStreamHandle: handle)
        } catch {
            throw WebDAVError.streamingFailed(error.localizedDescription)
        }
    }

    public func bluRayDiscSource(for folder: FileBrowsingDomain.MediaFolder) async throws -> BluRayDiscSource? {
        guard connectionInfo != nil, let baseURL else { throw WebDAVError.notConnected }
        let selectedURL = folder.url.scheme == "http" || folder.url.scheme == "https" ? folder.url : try buildRequestURL(baseURL: baseURL, path: folder.path)
        let isBDMV = (folder.path as NSString).lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame
        let rootURL = isBDMV ? selectedURL.deletingLastPathComponent() : selectedURL
        let fileSystem = WebDAVBluRayDiscFileSystem(rootURL: rootURL, authorizationHeader: authHeader, session: session)
        guard try await fileSystem.isBluRayRoot(rootLastComponent: rootURL.lastPathComponent) else { return nil }
        return .fileSystem(rootURL: rootURL, fileSystem)
    }

    private func performPROPFIND(url: URL) async throws -> [PROPFINDParserDelegate.ResponseItem] {
        let primaryResult = try await Self.executePROPFIND(url: url, authHeader: authHeader, session: session)
        logPROPFINDResult(url: url, result: primaryResult)
        if isSelfOnlyResponse(primaryResult.responses, requestURL: url) {
            let retryURL = directoryURL(for: url)
            if retryURL != url {
                let retryResult = try await Self.executePROPFIND(url: retryURL, authHeader: authHeader, session: session)
                logPROPFINDResult(url: retryURL, result: retryResult)
                if isSelfOnlyResponse(retryResult.responses, requestURL: retryURL) == false {
                    return retryResult.responses
                }
            }
            return []
        }
        return primaryResult.responses
    }

    fileprivate static func executePROPFIND(
        url: URL,
        authHeader: String?,
        session: URLSession,
        timeout: TimeInterval? = nil
    ) async throws -> (responses: [PROPFINDParserDelegate.ResponseItem], xml: String) {
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let authHeader { request.setValue(authHeader, forHTTPHeaderField: "Authorization") }
        if let timeout { request.timeoutInterval = timeout }
        request.httpBody = propfindBody.data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.invalidResponse }
        guard (200...299).contains(http.statusCode) else { throw WebDAVError.requestFailed(http.statusCode) }
        let parser = XMLParser(data: data)
        let delegate = PROPFINDParserDelegate()
        parser.delegate = delegate
        guard parser.parse() else { throw WebDAVError.malformedResponse }
        return (delegate.responses, String(decoding: data, as: UTF8.self))
    }

    private func validateConnection(startingAt rootURL: URL) async throws -> URL {
        let preferred = directoryURL(for: rootURL)
        var lastError: Error = WebDAVError.invalidConnectionInfo
        for candidate in (preferred == rootURL ? [rootURL] : [preferred, rootURL]) {
            do {
                let result = try await Self.executePROPFIND(url: candidate, authHeader: authHeader, session: session)
                logPROPFINDResult(url: candidate, result: result)
                if candidate == directoryURL(for: candidate) {
                    let cached = isSelfOnlyResponse(result.responses, requestURL: candidate) ? [] : result.responses
                    stateLock.withLock { initialRootListing = (candidate, cached) }
                } else {
                    stateLock.withLock { initialRootListing = nil }
                }
                return candidate
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func buildBaseURL(from info: FileBrowsingDomain.ConnectionInfo) throws -> URL {
        guard let host = info.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { throw WebDAVError.invalidConnectionInfo }
        var components = URLComponents()
        components.scheme = info.scheme ?? (info.port == 443 ? "https" : "http")
        components.host = host
        components.port = info.port
        components.path = Self.normalizedPath(info.rootPath)
        guard let url = components.url else { throw WebDAVError.invalidConnectionInfo }
        return url
    }

    private func buildAuthHeader(info: FileBrowsingDomain.ConnectionInfo) throws -> String? {
        if let credentialStore, let cred = try credentialStore.loadCredential(for: info), !cred.username.isEmpty {
            return "Basic \(Data("\(cred.username):\(cred.password)".utf8).base64EncodedString())"
        }
        guard let username = info.username, !username.isEmpty else { return nil }
        return "Basic \(Data("\(username):".utf8).base64EncodedString())"
    }

    private func buildRequestURL(baseURL: URL, path: String, asCollection: Bool = false) throws -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? baseURL.path
        let requestedPath = Self.normalizedPath(path)
        let baseComparable = Self.normalizedComparablePath(basePath)
        let requestedComparable = Self.normalizedComparablePath(requestedPath)
        if requestedPath == "/" || requestedComparable == baseComparable {
            components?.path = Self.normalizedPath(basePath)
        } else if baseComparable == "/" || requestedComparable.hasPrefix(baseComparable + "/") {
            components?.path = requestedPath
        } else {
            components?.path = baseComparable == "/" ? requestedPath : baseComparable + requestedPath
        }
        if asCollection, let col = components?.path, !col.hasSuffix("/") { components?.path = col + "/" }
        guard let resolved = components?.url else { throw WebDAVError.invalidConnectionInfo }
        return resolved
    }

    fileprivate static func normalizedPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }

    fileprivate static func normalizedComparablePath(_ path: String) -> String {
        let normalized = normalizedPath(path)
        return normalized.count > 1 && normalized.hasSuffix("/") ? String(normalized.dropLast()) : normalized
    }

    fileprivate static func resolveFileURL(from href: String, requestURL: URL) -> URL? {
        if let absolute = URL(string: href), absolute.scheme != nil { return absolute }
        return URL(string: href, relativeTo: requestURL)?.absoluteURL
    }

    private func parseHTTPDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        return Self.httpDateFormatterLock.withLock { Self.httpDateFormatter.date(from: value) }
    }

    private func isDirectory(_ item: PROPFINDParserDelegate.ResponseItem) -> Bool {
        item.isCollection || (item.href?.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/") == true)
    }

    private func isSelfOnlyResponse(_ responses: [PROPFINDParserDelegate.ResponseItem], requestURL: URL) -> Bool {
        guard responses.count == 1, let href = responses.first?.href, let resolved = Self.resolveFileURL(from: href, requestURL: requestURL) else { return false }
        return Self.normalizedComparablePath(resolved.path) == Self.normalizedComparablePath(requestURL.path)
    }

    fileprivate static func appendTrailingSlash(to url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let path = normalizedPath(components.path)
        guard !path.hasSuffix("/") else { return url }
        components.path = path + "/"
        return components.url ?? url
    }

    private func directoryURL(for url: URL) -> URL { Self.appendTrailingSlash(to: url) }

    private func logPROPFINDResult(url: URL, result: (responses: [PROPFINDParserDelegate.ResponseItem], xml: String)) {
        #if DEBUG
        print("[WebDAV] PROPFIND url=\(url.absoluteString)")
        print("[WebDAV] PROPFIND responses=\(result.responses.count) hrefs=[\(result.responses.compactMap(\.href).joined(separator: ", "))]")
        if result.responses.count <= 1 { print("[WebDAV] PROPFIND xml=\(result.xml)") }
        #endif
    }

    private static let propfindBody = """
    <?xml version="1.0"?>
    <d:propfind xmlns:d="DAV:">
      <d:prop>
        <d:href/><d:getcontentlength/><d:getlastmodified/><d:getetag/><d:resourcetype/>
      </d:prop>
    </d:propfind>
    """

    private static let httpDateFormatterLock = NSLock()
    private static let httpDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
}

private nonisolated final class WebDAVByteRangeSource: MediaByteRangeSource, @unchecked Sendable {
    let byteStreamAttributes: MediaByteStreamAttributes
    private let url: URL
    private let authorizationHeader: String?
    private let session: URLSession

    init(url: URL, reportedContentLength: Int64, authorizationHeader: String?, session: URLSession) {
        self.url = url
        byteStreamAttributes = MediaByteStreamAttributes(contentLength: reportedContentLength > 0 ? reportedContentLength : nil, supportsSeeking: true, isLive: false)
        self.authorizationHeader = authorizationHeader
        self.session = session
    }

    func read(in range: Range<Int64>) async throws -> MediaByteRangeRead {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let authorizationHeader { request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw MediaSourceReadFailure.invalidData }
        if response.statusCode == 200 {
            return MediaByteRangeRead(data: data, contentLength: response.expectedContentLength >= 0 ? response.expectedContentLength : nil, supportsSeeking: false)
        }
        guard response.statusCode == 206 else {
            if let failure = MediaSourceReadFailure(httpStatusCode: response.statusCode) { throw failure }
            throw WebDAVError.requestFailed(response.statusCode)
        }
        guard response.value(forHTTPHeaderField: "Content-Range")?.lowercased().hasPrefix("bytes \(range.lowerBound)-") == true else {
            throw MediaSourceReadFailure.invalidData
        }
        let contentLength = response.value(forHTTPHeaderField: "Content-Range").flatMap { val in
            val.lastIndex(of: "/").flatMap { Int64(val[val.index(after: $0)...]) }
        }
        return MediaByteRangeRead(data: data, contentLength: contentLength, supportsSeeking: true)
    }
}

private nonisolated final class WebDAVBluRayDiscFileSystem: BluRayDiscFileSystem, @unchecked Sendable {
    private let rootURL: URL
    private let authorizationHeader: String?
    private let session: URLSession
    private var listingSeconds: Double = 0.5

    init(rootURL: URL, authorizationHeader: String?, session: URLSession) {
        self.rootURL = rootURL
        self.authorizationHeader = authorizationHeader
        self.session = session
    }

    func contents(of relativePath: String) async throws -> [String] {
        let dirURL = url(for: relativePath, isDirectory: true)
        let startedAt = Date()
        let result = try await WebDAVDataSourceAdapter.executePROPFIND(
            url: dirURL, authHeader: authorizationHeader, session: session, timeout: min(30, max(2, listingSeconds * 6))
        )
        listingSeconds = Date().timeIntervalSince(startedAt)
        let targetPath = Self.decodedPath(dirURL.path)
        return result.responses.compactMap { item in
            guard let href = item.href,
                  let itemURL = URL(string: href, relativeTo: dirURL)?.absoluteURL,
                  Self.decodedPath(itemURL.path) != targetPath else { return nil }
            return itemURL.lastPathComponent.removingPercentEncoding ?? itemURL.lastPathComponent
        }
    }

    func openFile(at relativePath: String) async throws -> any BluRayDiscRandomAccessFile {
        WebDAVBluRayDiscFile(source: WebDAVByteRangeSource(url: url(for: relativePath, isDirectory: false), reportedContentLength: 0, authorizationHeader: authorizationHeader, session: session))
    }

    private func url(for relativePath: String, isDirectory: Bool) -> URL {
        let built = relativePath.split(separator: "/", omittingEmptySubsequences: true).reduce(rootURL) {
            $0.appending(path: String($1), directoryHint: isDirectory ? .isDirectory : .notDirectory)
        }
        return isDirectory ? WebDAVDataSourceAdapter.appendTrailingSlash(to: built) : built
    }

    private static func decodedPath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        return decoded.count > 1 && decoded.hasSuffix("/") ? String(decoded.dropLast()) : decoded
    }
}

private nonisolated final class WebDAVBluRayDiscFile: BluRayDiscRandomAccessFile, @unchecked Sendable {
    private let source: WebDAVByteRangeSource
    private let lock = NSLock()
    private var knownSize: Int64?

    init(source: WebDAVByteRangeSource) { self.source = source }

    var size: Int64 {
        get async throws {
            if let knownSize = lock.withLock({ knownSize }) { return knownSize }
            guard let size = try await source.read(in: 0..<1).contentLength else { throw MediaSourceReadFailure.invalidData }
            lock.withLock { knownSize = size }
            return size
        }
    }

    func read(at offset: Int64, count: Int) async throws -> Data {
        guard offset >= 0, count >= 0, offset <= Int64.max - Int64(count) else { throw MediaSourceReadFailure.invalidData }
        guard count > 0 else { return Data() }
        return try await source.read(in: offset..<(offset + Int64(count))).data
    }
}

private nonisolated final class PROPFINDParserDelegate: NSObject, XMLParserDelegate {
    nonisolated struct ResponseItem: Sendable {
        var href: String?
        var contentLength: String?
        var lastModified: String?
        var entityTag: String?
        var isCollection = false
    }

    private nonisolated struct Propstat: Sendable {
        var statusCode: Int?
        var contentLength: String?
        var lastModified: String?
        var entityTag: String?
        var isCollection = false
    }

    private static let textElements: Set<String> = ["href", "getcontentlength", "getlastmodified", "getetag", "status"]
    private(set) var responses: [ResponseItem] = []
    private var elementStack: [String] = []
    private var currentResponse: ResponseItem?
    private var currentPropstat: Propstat?
    private var buffer = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        elementStack.append(name)
        if name == "response" { currentResponse = ResponseItem() }
        if name == "propstat" { currentPropstat = Propstat() }
        if name == "collection", currentPropstat != nil, elementStack.contains("resourcetype") { currentPropstat?.isCollection = true }
        if Self.textElements.contains(name) { buffer = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard currentResponse != nil, let el = elementStack.last, Self.textElements.contains(el) else { return }
        buffer.append(string)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if currentResponse != nil {
            switch name {
            case "href": if currentPropstat == nil { currentResponse?.href = text }
            case "getcontentlength": currentPropstat?.contentLength = text
            case "getlastmodified": currentPropstat?.lastModified = text
            case "getetag": currentPropstat?.entityTag = text
            case "status":
                let parts = buffer.split(separator: " ")
                currentPropstat?.statusCode = parts.count >= 2 ? Int(parts[1]) : nil
            case "propstat":
                if let p = currentPropstat, let code = p.statusCode, (200...299).contains(code) {
                    if let v = p.contentLength { currentResponse?.contentLength = v }
                    if let v = p.lastModified { currentResponse?.lastModified = v }
                    if let v = p.entityTag { currentResponse?.entityTag = v }
                    if p.isCollection { currentResponse?.isCollection = true }
                }
                currentPropstat = nil
            case "response":
                if let response = currentResponse { responses.append(response) }
                currentResponse = nil
            default: break
            }
        }
        if !elementStack.isEmpty { elementStack.removeLast() }
        buffer = ""
    }
}
