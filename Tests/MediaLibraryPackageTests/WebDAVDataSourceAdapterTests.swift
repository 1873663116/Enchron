import Foundation
import MediaSource
@testable import MediaLibrary
import Testing

@Suite(.serialized)
struct WebDAVDataSourceAdapterTests {
    private static func rangeBounds(for request: URLRequest) -> Range<Int> {
        let header = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-9"
        let parts = header.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
        let start = Int(parts.first ?? "0") ?? 0
        let end = Int(parts.last ?? "9") ?? 9
        return start..<min(end + 1, 10)
    }

    private static func rangeResponse(_ request: URLRequest, listing: String = directoryListing) throws -> (HTTPURLResponse, Data) {
        if request.httpMethod == "PROPFIND" {
            return try domainHTTPResponse(request, status: 207, headers: ["Content-Type": "application/xml"], data: Data(listing.utf8))
        }
        let bounds = rangeBounds(for: request)
        return try domainHTTPResponse(
            request, status: 206,
            headers: ["Accept-Ranges": "bytes", "Content-Range": "bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/10", "Content-Length": "\(bounds.count)"],
            data: Data("0123456789".utf8).subdata(in: bounds)
        )
    }

    @Test("WebDAV exposes a BDMV root as a random-access disc filesystem")
    func bluRayDirectoryFileSystem() async throws {
        let bytes = Data("INDX0200".utf8)
        let recorder = DomainRequestRecorder()
        WebDAVStubProtocol.setHandler { request in
            recorder.record(request)
            let url = try #require(request.url)
            if request.httpMethod == "PROPFIND" {
                let path = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path)
                let listing = path.hasSuffix("/Feature/BDMV/") ? Self.bdmvIndexListing : path.hasSuffix("/Feature/") ? Self.bluRayRootListing : Self.directoryListing
                return try domainHTTPResponse(request, status: 207, headers: ["Content-Type": "application/xml"], data: Data(listing.utf8))
            }
            let bounds = (request.value(forHTTPHeaderField: "Range") ?? "bytes=0-0").dropFirst("bytes=".count).split(separator: "-")
            let lower = Int(bounds.first ?? "0") ?? 0
            let upper = Int(bounds.last ?? "0") ?? 0
            return try domainHTTPResponse(
                request, status: 206,
                headers: ["Content-Range": "bytes \(lower)-\(upper)/\(bytes.count)", "Content-Length": String(upper - lower + 1)],
                data: bytes.subdata(in: lower..<(upper + 1))
            )
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(session: WebDAVStubProtocol.session())
        try await adapter.connect(with: .init(sourceType: .webDAV, address: "https://media.example.test/dav/library", scheme: "https", host: "media.example.test", rootPath: "/dav/library"))
        let sourceID = UUID()
        let folder = FileBrowsingDomain.MediaFolder(
            name: "Feature", dataSourceID: sourceID, path: "/dav/library/Feature",
            url: try #require(URL(string: "https://media.example.test/dav/library/Feature/"))
        )
        let source = try #require(try await adapter.bluRayDiscSource(for: folder))
        guard case .fileSystem(_, let fileSystem) = source else {
            Issue.record("A BDMV directory must resolve to a filesystem source")
            return
        }
        #expect(try await fileSystem.contents(of: "BDMV") == ["index.bdmv"])
        let index = try await fileSystem.openFile(at: "BDMV/index.bdmv")
        #expect(try await index.size == 8)
        #expect(try await index.read(at: 0, count: 4) == Data("INDX".utf8))

        let bdmvFolder = FileBrowsingDomain.MediaFolder(
            name: "BDMV", dataSourceID: sourceID, path: "/dav/library/Feature/BDMV",
            url: try #require(URL(string: "https://media.example.test/dav/library/Feature/BDMV/"))
        )
        #expect(try #require(try await adapter.bluRayDiscSource(for: bdmvFolder)).rootURL.path == "/dav/library/Feature")

        let persistedFolder = FileBrowsingDomain.MediaFolder(name: "Feature", dataSourceID: sourceID, path: "/dav/library/Feature", url: URL(fileURLWithPath: "/dav/library/Feature"))
        #expect(try #require(try await adapter.bluRayDiscSource(for: persistedFolder)).rootURL.absoluteString == "https://media.example.test/dav/library/Feature")

        let propfindPaths = recorder.requests.filter { $0.httpMethod == "PROPFIND" }.compactMap { $0.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path } }
        #expect(propfindPaths.contains("/dav/library/Feature/"))
        #expect(propfindPaths.contains("/dav/library/Feature/BDMV/"))
    }

    @Test("WebDAV sends authenticated depth-one PROPFIND and parses files and folders")
    func authenticatedPROPFIND() async throws {
        let recorder = DomainRequestRecorder()
        WebDAVStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainHTTPResponse(request, status: 207, headers: ["Content-Type": "application/xml"], data: Data(Self.directoryListing.utf8))
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let credentials = StubCredentialStore(defaultCredential: .init(username: "viewer", password: "secret"))
        let adapter = WebDAVDataSourceAdapter(credentialStore: credentials, session: WebDAVStubProtocol.session())
        let ownerID = UUID()
        adapter.ownerDataSourceID = ownerID
        let info = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .webDAV, address: "https://media.example.test/dav/library", username: "fallback")
        try await adapter.connect(with: info)
        let files = try await adapter.listContents(at: "/")
        let subtitleFiles = try await adapter.listSubtitleFiles(at: "/")
        let folders = try await adapter.listFolders(at: "/")
        let movie = try #require(files.first)
        #expect(files.map(\.name) == ["Movie One.mkv"])
        #expect(movie.sizeInBytes == 12_345)
        #expect(movie.remoteEntityTag == "\"movie-one-v3\"")
        #expect(subtitleFiles.map(\.name) == ["Movie One.zh-CN.srt"])
        #expect(subtitleFiles.first?.remoteEntityTag == "\"movie-one-subtitle-v1\"")
        #expect(folders.map(\.name) == ["Season 1"])
        #expect(folders.first?.dataSourceID == ownerID)
        let token = Data("viewer:secret".utf8).base64EncodedString()
        #expect(recorder.requests.count == 4)
        #expect(recorder.requests.allSatisfy { $0.httpMethod == "PROPFIND" && $0.value(forHTTPHeaderField: "Depth") == "1" })
        #expect(recorder.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Basic \(token)" })
        #expect(recorder.requests.allSatisfy { $0.value(forHTTPHeaderField: "Content-Type") == "application/xml; charset=utf-8" })
        let playable = try await adapter.resolvePlayableSource(for: movie)
        defer { playable.accessLease?.release() }
        #expect(playable.url.scheme == "http" && playable.url.host == "127.0.0.1")
        #expect(playable.url.user == nil && playable.url.password == nil)
        #expect(!playable.url.absoluteString.contains("viewer") && !playable.url.absoluteString.contains("secret") && !playable.url.absoluteString.contains("media.example.test"))
        #expect(credentials.loadedSourceIDs == [info.credentialSourceID])
    }

    @Test("listing the source root asks for the validated collection with its trailing slash")
    func rootListingKeepsTheCollectionSlash() async throws {
        let recorder = DomainRequestRecorder()
        WebDAVStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainHTTPResponse(request, status: 207, headers: ["Content-Type": "application/xml"], data: Data(Self.directoryListing.utf8))
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(credentialStore: StubCredentialStore(defaultCredential: .init(username: "viewer", password: "secret")), session: WebDAVStubProtocol.session())
        try await adapter.connect(with: try .remote(sourceType: .webDAV, address: "https://media.example.test/dav/library", username: "viewer"))
        _ = try await adapter.listContents(at: "/")
        _ = try await adapter.listFolders(at: "/")
        let paths = recorder.requests.compactMap { $0.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path } }
        #expect(paths.count == 3)
        #expect(paths.allSatisfy { $0 == "/dav/library/" }, "\(paths)")
    }

    @Test("WebDAV preserves byte-range requests and survives adapter disconnect", arguments: [
        ("range.example.test", false, "bytes=3-6", "bytes 3-6/10", "3456"),
        ("lease.example.test", true, "bytes=2-5", "bytes 2-5/10", "2345")
    ])
    func rangeRequestAndLeaseSurvival(host: String, disconnectBeforeRead: Bool, rangeHeader: String, expectedContentRange: String, expectedBody: String) async throws {
        let recorder = DomainRequestRecorder()
        WebDAVStubProtocol.setHandler { request in
            recorder.record(request)
            return try Self.rangeResponse(request)
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(credentialStore: StubCredentialStore(defaultCredential: .init(username: "viewer", password: "secret")), session: WebDAVStubProtocol.session())
        try await adapter.connect(with: try .remote(sourceType: .webDAV, address: "https://\(host)/library", username: "fallback"))
        let file = FileBrowsingDomain.MediaFile(
            name: "Feature.mp4", sizeInBytes: 10, modifiedAt: .distantPast, fileExtension: "mp4",
            url: try #require(URL(string: "https://\(host)/library/Feature.mp4"))
        )
        let playable = try await adapter.resolvePlayableSource(for: file)
        defer { playable.accessLease?.release() }
        if disconnectBeforeRead { adapter.disconnect() }
        var request = URLRequest(url: playable.url)
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 206)
        #expect(http.value(forHTTPHeaderField: "Content-Range") == expectedContentRange)
        #expect(data == Data(expectedBody.utf8))
        #expect(recorder.requests.last?.value(forHTTPHeaderField: "Range") == "bytes=0-9")
        #expect(recorder.requests.last?.value(forHTTPHeaderField: "Authorization") == "Basic \(Data("viewer:secret".utf8).base64EncodedString())")
        #expect(playable.url.user == nil && playable.url.password == nil)
    }

    @Test("WebDAV range status records one typed source failure on the active handle", arguments: [
        (404, MediaSourceReadFailure.resourceMissing),
        (403, .accessDenied),
        (416, .invalidData),
        (503, .transportInterrupted)
    ])
    func rangeFailureIdentity(status: Int, expected: MediaSourceReadFailure) async throws {
        WebDAVStubProtocol.setHandler { request in
            request.httpMethod == "PROPFIND"
                ? try domainHTTPResponse(request, status: 207, headers: ["Content-Type": "application/xml"], data: Data(Self.directoryListing.utf8))
                : try domainHTTPResponse(request, status: status)
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(session: WebDAVStubProtocol.session())
        try await adapter.connect(with: try .remote(sourceType: .webDAV, address: "https://media.example.test/library", username: ""))
        let movie = try #require(try await adapter.listContents(at: "/").first)
        let source = try await adapter.resolvePlayableSource(for: movie)
        let handle = try #require(source.byteStreamHandle)
        defer { handle.release() }
        var request = URLRequest(url: source.url)
        request.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        _ = try? await URLSession.shared.data(for: request)
        for _ in 0..<20 where handle.latestReadFailure() == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(handle.latestReadFailure() == MediaSourceReadFailureObservation(sequence: 1, failure: expected))
    }

    @Test("WebDAV surfaces authentication rejection and HTTPS upgrade requirements", arguments: [false, true])
    func connectionFailures(requiresHTTPS: Bool) async throws {
        WebDAVStubProtocol.setHandler { request in
            if requiresHTTPS { throw URLError(.cannotConnectToHost) }
            return try domainHTTPResponse(request, status: 401)
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(session: WebDAVStubProtocol.session(), failureDiagnoser: RemoteConnectionFailureDiagnoser { _ in requiresHTTPS })
        let address = requiresHTTPS ? "media.local:5006" : "https://media.example.test/library"
        let expected: RemoteConnectionFailure = requiresHTTPS ? .requiresHTTPS : .credentialsRejected
        await #expect(throws: expected) {
            try await adapter.connect(with: try .remote(sourceType: .webDAV, address: address, username: "viewer"))
        }
        guard case .failed(let failure) = adapter.connectionStatus else {
            Issue.record("WebDAV adapter should remain failed")
            return
        }
        #expect(failure == expected)
    }

    @Test("an empty WebDAV collection lists as empty instead of failing the level")
    func emptyCollectionListsAsEmpty() async throws {
        WebDAVStubProtocol.setHandler { request in
            let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path } ?? ""
            let xml = (path.hasPrefix("/dav/library/Season 1") || path.hasPrefix("/dav/library/Season%201")) ? Self.emptyCollectionListing : Self.directoryListing
            return try domainHTTPResponse(request, status: 207, headers: ["Content-Type": "application/xml"], data: Data(xml.utf8))
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(credentialStore: StubCredentialStore(defaultCredential: .init(username: "viewer", password: "secret")), session: WebDAVStubProtocol.session())
        try await adapter.connect(with: try .remote(sourceType: .webDAV, address: "https://media.example.test/dav/library", username: "viewer"))
        #expect(try await adapter.listContents(at: "/Season 1/").isEmpty)
        #expect(try await adapter.listFolders(at: "/Season 1/").isEmpty)
    }

    @Test("WebDAV folders carry the collection modification time the server reports")
    func folderModificationTime() async throws {
        WebDAVStubProtocol.setHandler { try domainHTTPResponse($0, status: 207, headers: ["Content-Type": "application/xml"], data: Data(Self.datedCollectionListing.utf8)) }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(credentialStore: StubCredentialStore(defaultCredential: .init(username: "viewer", password: "secret")), session: WebDAVStubProtocol.session())
        try await adapter.connect(with: try .remote(sourceType: .webDAV, address: "https://media.example.test/dav/library", username: "viewer"))
        let folders = try await adapter.listFolders(at: "/")
        #expect(try #require(folders.first { $0.name == "Season 1" }).modifiedAt == Date(timeIntervalSince1970: 1_794_693_600))
        #expect(try #require(folders.first { $0.name == "Season 2" }).modifiedAt == nil)
    }

    @Test("WebDAV single-pass directory listing reuses connect PROPFIND and issues one request per folder")
    func singlePassDirectoryListing() async throws {
        let recorder = DomainRequestRecorder()
        WebDAVStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainHTTPResponse(request, status: 207, headers: ["Content-Type": "application/xml"], data: Data(Self.directoryListing.utf8))
        }
        defer { WebDAVStubProtocol.setHandler(nil) }
        let adapter = WebDAVDataSourceAdapter(credentialStore: StubCredentialStore(defaultCredential: .init(username: "viewer", password: "secret")), session: WebDAVStubProtocol.session())
        let ownerID = UUID()
        adapter.ownerDataSourceID = ownerID
        try await adapter.connect(with: try .remote(sourceType: .webDAV, address: "https://media.example.test/dav/library", username: "viewer"))
        #expect(recorder.requests.count == 1)

        let initial = try await adapter.listDirectory(at: "/")
        #expect(recorder.requests.count == 1)
        #expect(initial.files.map(\.name) == ["Movie One.mkv"])
        #expect(initial.folders.map(\.name) == ["Season 1"])
        #expect(initial.folders.first?.dataSourceID == ownerID)

        let refreshed = try await adapter.listDirectory(at: "/")
        #expect(recorder.requests.count == 2)
        let separateFiles = try await adapter.listContents(at: "/")
        let separateFolders = try await adapter.listFolders(at: "/")
        #expect(recorder.requests.count == 4)
        #expect(refreshed.files.map(\.name) == separateFiles.map(\.name))
        #expect(refreshed.files.map(\.sizeInBytes) == separateFiles.map(\.sizeInBytes))
        #expect(refreshed.files.map(\.remoteEntityTag) == separateFiles.map(\.remoteEntityTag))
        #expect(refreshed.folders == separateFolders)
    }

    private static func davMultistatus(_ items: [(href: String, isCollection: Bool, length: Int?, modified: String?, etag: String?)]) -> String {
        let body = items.map { item in
            let len = item.length.map { "<d:getcontentlength>\($0)</d:getcontentlength>" } ?? ""
            let mod = item.modified.map { "<d:getlastmodified>\($0)</d:getlastmodified>" } ?? ""
            let tag = item.etag.map { "<d:getetag>\($0)</d:getetag>" } ?? ""
            let rt = item.isCollection ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/>"
            return "<d:response><d:href>\(item.href)</d:href><d:propstat><d:prop>\(len)\(mod)\(tag)\(rt)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }.joined()
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?><d:multistatus xmlns:d=\"DAV:\">\(body)</d:multistatus>"
    }

    nonisolated private static let datedCollectionListing = davMultistatus([
        ("/dav/library/", true, nil, nil, nil),
        ("/dav/library/Season%201/", true, nil, "Sat, 14 Nov 2026 22:00:00 GMT", nil),
        ("/dav/library/Season%202/", true, nil, nil, nil)
    ])
    nonisolated private static let emptyCollectionListing = davMultistatus([("/dav/library/Season%201/", true, nil, nil, nil)])
    nonisolated private static let directoryListing = davMultistatus([
        ("/dav/library/", true, nil, nil, nil),
        ("/dav/library/Movie%20One.zh-CN.srt", false, 456, "Wed, 15 Jul 2026 10:05:00 GMT", "\"movie-one-subtitle-v1\""),
        ("/dav/library/Movie%20One.mkv", false, 12345, "Wed, 15 Jul 2026 10:00:00 GMT", "\"movie-one-v3\""),
        ("/dav/library/Season%201/", true, nil, nil, nil)
    ])
    nonisolated private static let bluRayRootListing = davMultistatus([
        ("/dav/library/Feature/", true, nil, nil, nil),
        ("/dav/library/Feature/BDMV/", true, nil, nil, nil)
    ])
    nonisolated private static let bdmvIndexListing = davMultistatus([
        ("/dav/library/Feature/BDMV/", true, nil, nil, nil),
        ("/dav/library/Feature/BDMV/index.bdmv", false, 8, nil, nil)
    ])
}

private final class WebDAVStubProtocol: DomainStubURLProtocol {}
