import Foundation
import MediaSource
import Synchronization
import Testing
@testable import MediaLibrary

@Suite(.serialized)
struct SMBDataSourceAdapterTests {
    @Test("SMB paths remove only the connected share prefix")
    func shareRelativePaths() {
        #expect(SMBDataSourceAdapter.shareRelativePath(for: "/Media/Movies/Feature.mkv", rootPath: "/Media/Movies") == "/Movies/Feature.mkv")
        #expect(SMBDataSourceAdapter.shareRelativePath(for: "/Media", rootPath: "/Media") == "/")
        #expect(SMBDataSourceAdapter.shareRelativePath(for: "Other/Feature.mkv/", rootPath: "/Media") == "/Other/Feature.mkv")
        #expect(SMBDataSourceAdapter.childPath(named: "Season 1", in: "/Media/") == "/Media/Season 1")
    }

    @Test("SMB session identity separates credentials, rotated secrets, and reuses matching ones")
    func sessionIdentities() throws {
        let alice = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "192.168.1.20", username: "alice")
        let bob = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "192.168.1.20", username: "bob")
        let adapter = SMBDataSourceAdapter(credentialStore: StubCredentialStore(credentials: [
            alice.credentialSourceID: .init(username: "alice", password: "alice-secret"),
            bob.credentialSourceID: .init(username: "bob", password: "bob-secret")
        ]))
        let first = try adapter.resolveSession(for: alice).identity
        let second = try adapter.resolveSession(for: bob).identity
        #expect(first != second && first.host == second.host && first.port == second.port)
        #expect(first.secretFingerprint != "alice-secret")
        #expect(first.secretFingerprint == SMBSessionIdentity.fingerprint(of: "alice-secret"))
        #expect(first.secretFingerprint.count == 64)

        let rotated = SMBDataSourceAdapter(credentialStore: StubCredentialStore(credentials: [
            alice.credentialSourceID: .init(username: "alice", password: "new")
        ]))
        #expect(try first != rotated.resolveSession(for: alice).identity)

        let byAddress = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "smb://192.168.1.20", username: "alice")
        #expect(byAddress.credentialSourceID == alice.credentialSourceID)
        let sharedAdapter = SMBDataSourceAdapter(credentialStore: StubCredentialStore(credentials: [
            byAddress.credentialSourceID: .init(username: "alice", password: "shared")
        ]))
        #expect(try sharedAdapter.resolveSession(for: byAddress).identity == sharedAdapter.resolveSession(for: alice).identity)
    }

    @Test("The identity is the pool key, so equal identities collapse and unequal ones do not")
    func sessionIdentityIsAStableDictionaryKey() {
        let fp = SMBSessionIdentity.fingerprint(of: "alice-secret")
        let alice = SMBSessionIdentity(host: "192.168.1.20", port: 445, username: "alice", secretFingerprint: fp)
        var pool: [SMBSessionIdentity: String] = [
            alice: "first",
            .init(host: "192.168.1.20", port: 445, username: "bob", secretFingerprint: SMBSessionIdentity.fingerprint(of: "bob-secret")): "bob",
            .init(host: "192.168.1.20", port: 4450, username: "alice", secretFingerprint: fp): "port",
            .init(host: "192.168.1.21", port: 445, username: "alice", secretFingerprint: fp): "host"
        ]
        pool[.init(host: "192.168.1.20", port: 445, username: "alice", secretFingerprint: fp)] = "second"
        #expect(pool[alice] == "second")
        #expect(pool.count == 4)
    }

    @Test("SMB credentials and share paths scope to server and account without leaking secrets")
    func credentialAndShareContracts() throws {
        let host = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "192.168.1.20", username: "viewer")
        let other = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "192.168.1.20", username: "other-viewer")
        #expect(host.credentialSourceID == "smb:192.168.1.20:0:viewer")
        #expect(host.rootPath == "/")
        #expect(host.credentialSourceID != other.credentialSourceID)
        let dataSource = FileBrowsingDomain.DataSource(name: "Living Room NAS", sourceType: .smb, connectionInfo: host)
        let persisted = try #require(String(bytes: try JSONEncoder().encode(dataSource), encoding: .utf8))
        #expect(!persisted.localizedCaseInsensitiveContains("password"))

        let server = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "smb://nas.local:445", username: "viewer")
        #expect(server.host == "nas.local" && server.port == 445 && server.rootPath == "/")
        #expect(SMBDataSourceAdapter.shareAndRelativePath(for: "/Media/Movies/Feature.mkv")?.share == "Media")
        #expect(SMBDataSourceAdapter.shareAndRelativePath(for: "/Media/Movies/Feature.mkv")?.relativePath == "/Movies/Feature.mkv")
    }

    @Test("SMB playback bridge serves closed, suffix, and open-ended byte ranges", arguments: [
        ("bytes=3-6", "bytes 3-6/10", "3456"),
        ("bytes=-2", "bytes 8-9/10", "89"),
        ("bytes=7-", "bytes 7-9/10", "789")
    ])
    func requestedByteRanges(range: String, expectedContentRange: String, expectedBody: String) async throws {
        let source = DomainByteRangeSource(data: Data("0123456789".utf8))
        let handle = try await MediaByteStreamServer().register(source: source, filename: "feature.mp4")
        defer { handle.release() }
        var request = URLRequest(url: handle.url)
        request.setValue(range, forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 206)
        #expect(http.value(forHTTPHeaderField: "Content-Range") == expectedContentRange)
        #expect(data == Data(expectedBody.utf8))
    }

    @Test("SMB playback bridge reads known-length sources within bounds and avoids reads on HEAD")
    func boundedReadsAndHead() async throws {
        let payload = Data("0123456789a".utf8)
        let source = DomainByteRangeSource(data: payload)
        let handle = try await MediaByteStreamServer().register(source: source, filename: "feature.mkv")
        defer { handle.release() }

        var headRequest = URLRequest(url: handle.url)
        headRequest.httpMethod = "HEAD"
        let (_, headResponse) = try await URLSession.shared.data(for: headRequest)
        let headHTTP = try #require(headResponse as? HTTPURLResponse)
        #expect(headHTTP.statusCode == 200)
        #expect(headHTTP.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(headHTTP.value(forHTTPHeaderField: "Content-Length") == nil)
        #expect(source.requestedRanges.isEmpty)

        let (data, response) = try await URLSession.shared.data(from: handle.url)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Length") == "11")
        #expect(data == payload)
        #expect(!source.requestedRanges.isEmpty)
        #expect(source.requestedRanges.allSatisfy { !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= Int64(payload.count) })
    }

    @Test("successive requests reuse one loopback connection")
    func successiveRequestsReuseConnection() async throws {
        let server = MediaByteStreamServer()
        let handle = try await server.register(source: DomainByteRangeSource(data: Data("0123456789".utf8)), filename: "feature.mp4")
        let session = URLSession(configuration: .ephemeral)
        defer {
            session.invalidateAndCancel()
            handle.release()
        }
        for bounds in ["bytes=0-1", "bytes=2-3"] {
            var request = URLRequest(url: handle.url)
            request.setValue(bounds, forHTTPHeaderField: "Range")
            let (_, response) = try await session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 206)
        }
        let stats = server.snapshot()
        #expect(stats.requestCount == 2 && stats.acceptedConnectionCount == 1)
    }

    @Test("unknown-length sources handle chunked transfer, seek discovery, and zero-based fallback")
    func unknownLengthBehavior() async throws {
        let liveSource = DomainByteRangeSource(data: Data("0123456789".utf8), announcedLength: nil, supportsSeeking: false, isLive: true, readReportsLength: false)
        let liveHandle = try await MediaByteStreamServer(readChunkSize: 4).register(source: liveSource, filename: "live.mkv")
        defer { liveHandle.release() }
        let (data, response) = try await URLSession.shared.data(from: liveHandle.url)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200 && http.value(forHTTPHeaderField: "Accept-Ranges") == "none" && http.value(forHTTPHeaderField: "Content-Length") == nil)
        #expect(data == Data("0123456789".utf8))
        let rangesBeforeSeek = liveSource.requestedRanges
        var seekReq = URLRequest(url: liveHandle.url)
        seekReq.setValue("bytes=7-", forHTTPHeaderField: "Range")
        let (_, seekResp) = try await URLSession.shared.data(for: seekReq)
        #expect((seekResp as? HTTPURLResponse)?.statusCode == 416)
        #expect(liveSource.requestedRanges == rangesBeforeSeek)

        var zeroReq = URLRequest(url: liveHandle.url)
        zeroReq.setValue("bytes=0-", forHTTPHeaderField: "Range")
        let (zeroData, zeroResp) = try await URLSession.shared.data(for: zeroReq)
        let zeroHTTP = try #require(zeroResp as? HTTPURLResponse)
        #expect(zeroHTTP.statusCode == 200 && zeroHTTP.value(forHTTPHeaderField: "Accept-Ranges") == "none" && zeroData == Data("0123456789".utf8))

        let seekableSource = DomainByteRangeSource(data: Data("0123456789".utf8), announcedLength: nil, supportsSeeking: true, isLive: false, readReportsLength: true)
        let seekableHandle = try await MediaByteStreamServer(readChunkSize: 4).register(source: seekableSource, filename: "feature.mkv")
        defer { seekableHandle.release() }
        var req = URLRequest(url: seekableHandle.url)
        req.setValue("bytes=3-6", forHTTPHeaderField: "Range")
        let (seekData, rangeResp) = try await URLSession.shared.data(for: req)
        let rangeHTTP = try #require(rangeResp as? HTTPURLResponse)
        #expect(rangeHTTP.statusCode == 206 && rangeHTTP.value(forHTTPHeaderField: "Content-Range") == "bytes 3-6/10" && seekData == Data("3456".utf8))
        #expect(seekableSource.requestedRanges == [3..<7])
    }

    @Test("container index cache reuses bytes for the same content revision")
    func containerIndexCacheReusesRevisionBytes() async throws {
        let revision = ContentRevision.remote(entityTag: UUID().uuidString, sizeInBytes: 10)
        let firstSource = DomainByteRangeSource(data: Data("0123456789".utf8))
        let firstHandle = try await MediaByteStreamServer().register(source: firstSource, filename: "feature.mkv")
        firstHandle.useContainerIndex(for: revision)
        var firstReq = URLRequest(url: firstHandle.url)
        firstReq.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        let (firstData, _) = try await URLSession.shared.data(for: firstReq)
        firstHandle.finishContainerIndex()
        firstHandle.release()

        let secondSource = DomainByteRangeSource(data: Data("abcdefghij".utf8))
        let secondHandle = try await MediaByteStreamServer().register(source: secondSource, filename: "feature.mkv")
        defer { secondHandle.release() }
        secondHandle.useContainerIndex(for: revision)
        var secondReq = URLRequest(url: secondHandle.url)
        secondReq.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        let (secondData, _) = try await URLSession.shared.data(for: secondReq)
        #expect(firstData == Data("0123".utf8) && secondData == firstData)
        #expect(!firstSource.requestedRanges.isEmpty && secondSource.requestedRanges.isEmpty)
    }

    @Test("stopping the playback bridge cancels accepted connections and in-flight reads")
    func stopCancelsInFlightRead() async throws {
        let state = Mutex((started: false, cancelled: false))
        let source = DomainByteRangeSource(data: Data(repeating: 0, count: 1_024)) { range in
            state.withLock { $0.started = true }
            do {
                try await Task.sleep(for: .seconds(30))
                return MediaByteRangeRead(data: Data(repeating: 0, count: range.count), contentLength: 1_024, supportsSeeking: true)
            } catch {
                state.withLock { $0.cancelled = true }
                throw error
            }
        }
        let server = MediaByteStreamServer()
        let handle = try await server.register(source: source, filename: "feature.mkv")
        let url = handle.url
        let request = Task { try await URLSession.shared.data(from: url) }
        let deadline = ContinuousClock.now + .seconds(10)
        while state.withLock(\.started) == false, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.withLock(\.started) == true)
        await server.stopAndWait()
        _ = try? await request.value
        #expect(state.withLock(\.cancelled) == true)
    }

    @Test("SMB single-pass directory listing uses one directoryItems call and matches separate listings")
    func singlePassDirectoryListing() async throws {
        let modified = Date(timeIntervalSince1970: 1_794_693_600)
        let connection = StubSMBConnection(
            shares: [(name: "Media", comment: ""), (name: "IPC$", comment: ""), (name: "Archive", comment: "")],
            itemsByPath: [
                "/Movies": [
                    .init(name: ".", isDirectory: true, sizeInBytes: 0, modifiedAt: modified),
                    .init(name: "..", isDirectory: true, sizeInBytes: 0, modifiedAt: modified),
                    .init(name: "Season 1", isDirectory: true, sizeInBytes: 0, modifiedAt: modified),
                    .init(name: "Feature.mkv", isDirectory: false, sizeInBytes: 4_096, modifiedAt: modified),
                    .init(name: "notes.txt", isDirectory: false, sizeInBytes: 128, modifiedAt: modified)
                ]
            ]
        )
        let adapter = SMBDataSourceAdapter(connectionFactory: { _ in connection })
        let ownerID = UUID()
        adapter.ownerDataSourceID = ownerID
        try await adapter.connect(with: try .remote(sourceType: .smb, address: "smb://nas.local:445", username: "viewer"))
        #expect(connection.listSharesCallCount == 1)

        let rootListing = try await adapter.listDirectory(at: "/")
        #expect(connection.listSharesCallCount == 1)
        #expect(rootListing.files.isEmpty)
        #expect(rootListing.folders.map(\.name) == ["Archive", "Media"])

        let movieListing = try await adapter.listDirectory(at: "/Media/Movies")
        #expect(connection.directoryItemsCallCount == 1)
        #expect(movieListing.files.map(\.name) == ["Feature.mkv"])
        #expect(movieListing.files.first?.sizeInBytes == 4_096)
        #expect(movieListing.folders.map(\.name) == ["Season 1"])
        #expect(movieListing.folders.first?.modifiedAt == modified)
        #expect(movieListing.folders.first?.dataSourceID == ownerID)

        let separateFiles = try await adapter.listContents(at: "/Media/Movies")
        let separateFolders = try await adapter.listFolders(at: "/Media/Movies")
        #expect(connection.directoryItemsCallCount == 3)
        #expect(movieListing.files.map(\.name) == separateFiles.map(\.name))
        #expect(movieListing.files.map(\.sizeInBytes) == separateFiles.map(\.sizeInBytes))
        #expect(movieListing.folders == separateFolders)
    }
}

private nonisolated final class StubSMBConnection: SMBConnectionProviding, @unchecked Sendable {
    private struct Counts {
        var listShares = 0
        var directoryItems = 0
    }

    private let shares: [(name: String, comment: String)]
    private let itemsByPath: [String: [SMBServerConnection.DirectoryItem]]
    private let counts = Mutex(Counts())

    init(shares: [(name: String, comment: String)], itemsByPath: [String: [SMBServerConnection.DirectoryItem]]) {
        self.shares = shares
        self.itemsByPath = itemsByPath
    }

    var listSharesCallCount: Int { counts.withLock(\.listShares) }
    var directoryItemsCallCount: Int { counts.withLock(\.directoryItems) }

    func listShares() async throws -> [(name: String, comment: String)] {
        counts.withLock { $0.listShares += 1 }
        return shares
    }

    func connectShare(name: String) async throws {}

    func directoryItems(atPath path: String) async throws -> [SMBServerConnection.DirectoryItem] {
        counts.withLock { $0.directoryItems += 1 }
        return itemsByPath[path] ?? []
    }

    func directoryItems(shareName: String, atPath path: String) async throws -> [SMBServerConnection.DirectoryItem] {
        try await directoryItems(atPath: path)
    }

    func contentLength(shareName: String, path: String) async throws -> Int64 { 0 }
    func contents(shareName: String, atPath path: String, range: Range<UInt64>) async throws -> Data { Data() }
}

final class DomainByteRangeSource: MediaByteRangeSource, @unchecked Sendable {
    let byteStreamAttributes: MediaByteStreamAttributes
    private let data: Data
    private let readReportsLength: Bool
    private let customRead: (@Sendable (Range<Int64>) async throws -> MediaByteRangeRead)?
    private let ranges = Mutex<[Range<Int64>]>([])

    var requestedRanges: [Range<Int64>] { ranges.withLock { $0 } }

    init(
        data: Data,
        announcedLength: Int64? = -1,
        supportsSeeking: Bool = true,
        isLive: Bool = false,
        readReportsLength: Bool = true,
        customRead: (@Sendable (Range<Int64>) async throws -> MediaByteRangeRead)? = nil
    ) {
        self.data = data
        self.readReportsLength = readReportsLength
        self.customRead = customRead
        let length = announcedLength == -1 ? Int64(data.count) : announcedLength
        byteStreamAttributes = MediaByteStreamAttributes(contentLength: length, supportsSeeking: supportsSeeking, isLive: isLive)
    }

    func read(in range: Range<Int64>) async throws -> MediaByteRangeRead {
        ranges.withLock { $0.append(range) }
        if let customRead { return try await customRead(range) }
        let lower = min(Int(range.lowerBound), data.count)
        let upper = min(Int(range.upperBound), data.count)
        return MediaByteRangeRead(
            data: data[lower..<upper],
            contentLength: readReportsLength ? Int64(data.count) : nil,
            supportsSeeking: byteStreamAttributes.supportsSeeking
        )
    }
}

final class StubCredentialStore: CredentialStoring, Sendable {
    private let credentials: [String: StorageCredential]
    private let defaultCredential: StorageCredential?
    private let loaded = Mutex<[String]>([])

    var loadedSourceIDs: [String] { loaded.withLock { $0 } }

    init(credentials: [String: StorageCredential] = [:], defaultCredential: StorageCredential? = nil) {
        self.credentials = credentials
        self.defaultCredential = defaultCredential
    }

    func saveCredential(for sourceID: String, credential: StorageCredential) throws {}
    func loadCredential(for sourceID: String) throws -> StorageCredential? {
        loaded.withLock { $0.append(sourceID) }
        return credentials[sourceID] ?? defaultCredential
    }
    func deleteCredential(for sourceID: String) throws {}
}
