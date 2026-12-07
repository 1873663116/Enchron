import Foundation
import MediaSource
import Synchronization
@testable import MediaLibrary
import Testing

struct RemoteConnectionFailureTests {
    @Test("connection results expose one success and exactly four typed failures")
    func finiteResultDomain() {
        #expect(RemoteConnectionFailure.allCases == [.credentialsRejected, .serverUnreachable, .invalidAddress, .requiresHTTPS])
        #expect(([RemoteConnectionResult.connected] + RemoteConnectionFailure.allCases.map(RemoteConnectionResult.failed)).count == 5)
    }

    @Test("URL connection failures retain their causal domain classification")
    func urlFailureClassification() async throws {
        let diagnoser = RemoteConnectionFailureDiagnoser { _ in
            Issue.record("HTTPS URLs must not trigger the plaintext TLS probe")
            return false
        }
        let url = try #require(URL(string: "https://media.example.test"))
        #expect(await diagnoser.diagnose(URLError(.userAuthenticationRequired), attemptedURL: url) == .credentialsRejected)
        #expect(await diagnoser.diagnose(URLError(.timedOut), attemptedURL: url) == .serverUnreachable)
        #expect(await diagnoser.diagnose(URLError(.badURL), attemptedURL: url) == .invalidAddress)
    }

    @MainActor
    @Test("MediaLibrary maps adapter errors without inspecting presentation copy")
    func adapterFailureMapping() {
        #expect(FileBrowsingViewModel.connectionFailure(for: SMBError.authenticationFailed) == .credentialsRejected)
        #expect(FileBrowsingViewModel.connectionFailure(for: SMBError.invalidConnectionInfo) == .invalidAddress)
        #expect(FileBrowsingViewModel.connectionFailure(for: SMBError.networkFailed("offline")) == .serverUnreachable)
        #expect(FileBrowsingViewModel.connectionFailure(for: WebDAVError.requestFailed(403)) == .credentialsRejected)
        #expect(FileBrowsingViewModel.connectionFailure(for: URLError(.cannotFindHost)) == .serverUnreachable)
    }

    @MainActor
    @Test("FileBrowsingViewModel returns the typed result without a message side channel")
    func viewModelReturnsTypedResult() async {
        let source = makeRemoteSource()
        let failingVM = makeViewModel(adapter: StubRemoteAdapter(onConnect: { _ in throw RemoteConnectionFailure.credentialsRejected }))
        #expect(await failingVM.connectToDataSource(source) == .failed(.credentialsRejected))
        #expect(failingVM.lastErrorMessage == nil)

        let successVM = makeViewModel(adapter: StubRemoteAdapter())
        #expect(await successVM.connectToDataSource(source) == .connected)
        #expect(successVM.lastErrorMessage == nil)
    }

    @MainActor
    @Test("automatic WebDAV and SMB reconnect failures remain visible through retry", arguments: [FileBrowsingDomain.SourceType.webDAV, .smb])
    func automaticReconnectFailuresRemainVisible(sourceType: FileBrowsingDomain.SourceType) async {
        let counts = Mutex((connect: 0, list: 0))
        let adapter = StubRemoteAdapter(
            onConnect: { _ in
                let call = counts.withLock { $0.connect += 1; return $0.connect }
                if call > 1 { throw RemoteConnectionFailure.credentialsRejected }
            },
            onListContents: { _ in
                let call = counts.withLock { $0.list += 1; return $0.list }
                if call > 1 {
                    if sourceType == .smb { throw SMBError.notConnected }
                    throw WebDAVError.notConnected
                }
                return []
            }
        )
        let viewModel = makeViewModel(adapter: adapter)
        #expect(await viewModel.connectToDataSource(makeRemoteSource(sourceType: sourceType)) == .connected)
        await viewModel.loadFiles()
        #expect(counts.withLock(\.connect) == 2 && viewModel.lastErrorMessage == RemoteConnectionFailure.credentialsRejected.sourceConnectionMessage)
        viewModel.dismissCurrentError()
        await viewModel.loadFiles()
        #expect(counts.withLock(\.connect) == 3 && viewModel.lastErrorMessage == RemoteConnectionFailure.credentialsRejected.sourceConnectionMessage)
    }

    @MainActor
    private func makeViewModel(adapter: any DataSourceConnecting & FileProviding) -> FileBrowsingViewModel {
        FileBrowsingViewModel(
            localDataSource: FakeFileDataSource(), credentialStore: StubCredentialStore(),
            savedDataSourceStore: EmptySavedDataSourceStore(), makeRemoteAdapter: { _, _ in adapter }, onPlayFile: { _ in }
        )
    }

    private func makeRemoteSource(sourceType: FileBrowsingDomain.SourceType = .webDAV) -> FileBrowsingDomain.DataSource {
        let scheme = sourceType == .smb ? "smb" : "https"
        return .init(
            name: "Test \(sourceType.title)", sourceType: sourceType,
            connectionInfo: .init(sourceType: sourceType, address: "\(scheme)://media.example.test", scheme: scheme, host: "media.example.test")
        )
    }
}

nonisolated final class StubRemoteAdapter: LocalFileSource, @unchecked Sendable {
    var ownerDataSourceID = UUID()
    private(set) var connectionStatus: FileBrowsingDomain.ConnectionStatus
    private let files: [FileBrowsingDomain.MediaFile]
    private let onConnect: (@Sendable (FileBrowsingDomain.ConnectionInfo) async throws -> Void)?
    private let onListContents: (@Sendable (String) async throws -> [FileBrowsingDomain.MediaFile])?

    init(
        initialStatus: FileBrowsingDomain.ConnectionStatus = .disconnected,
        files: [FileBrowsingDomain.MediaFile] = [],
        onConnect: (@Sendable (FileBrowsingDomain.ConnectionInfo) async throws -> Void)? = nil,
        onListContents: (@Sendable (String) async throws -> [FileBrowsingDomain.MediaFile])? = nil
    ) {
        connectionStatus = initialStatus
        self.files = files
        self.onConnect = onConnect
        self.onListContents = onListContents
    }

    func connect(with info: FileBrowsingDomain.ConnectionInfo) async throws {
        do {
            try await onConnect?(info)
            connectionStatus = .connected
        } catch let failure as RemoteConnectionFailure {
            connectionStatus = .failed(failure)
            throw failure
        }
    }

    func disconnect() { connectionStatus = .disconnected }
    func listContents(at path: String) async throws -> [FileBrowsingDomain.MediaFile] { try await onListContents?(path) ?? files }
    func listFolders(at path: String) async throws -> [FileBrowsingDomain.MediaFolder] { [] }
    func listSubtitleFiles(at path: String) async throws -> [FileBrowsingDomain.MediaFile] { [] }
    func listFiles(in folder: FileBrowsingDomain.MediaFolder, sortBy: FileBrowsingDomain.SortCriteria) async throws -> [FileBrowsingDomain.MediaFile] { [] }
    func resolveURL(for item: FileBrowsingDomain.MediaFile) async throws -> URL { item.url }
    func resolvePlayableSource(for file: FileBrowsingDomain.MediaFile) async throws -> ResolvedMediaSource { ResolvedMediaSource(url: file.url) }
}

nonisolated struct EmptySavedDataSourceStore: SavedDataSourceRecordStoring {
    func loadSavedDataSourceRecords() -> Data? { nil }
    func saveSavedDataSourceRecords(_ data: Data?) {}
}
