import Foundation
import MediaSource
@testable import MediaLibrary
import Testing

struct BrowsingLevelSettlingTests {
    @MainActor
    @Test("root connection and in-place refresh keep the level settled")
    func rootSettlesAndRefreshStaysSettled() async {
        let viewModel = makeViewModel(gate: ListingGate(isOpen: true))
        #expect(await viewModel.connectToDataSource(remoteSource) == .connected)
        #expect(viewModel.currentLevelHasSettled && !viewModel.files.isEmpty)
        await viewModel.loadFiles()
        #expect(viewModel.currentLevelHasSettled && !viewModel.files.isEmpty)
    }

    @MainActor
    @Test("entering and leaving a level drops stale items until the destination listing lands", arguments: [false, true])
    func levelTransitionDropsPreviousListing(navigatingUp: Bool) async {
        let gate = ListingGate(isOpen: true)
        let viewModel = makeViewModel(gate: gate)
        #expect(await viewModel.connectToDataSource(remoteSource) == .connected)
        if navigatingUp {
            await viewModel.navigateToFolder(folder(path: "/child"))
            #expect(viewModel.files.map(\.name) == ["/child.mkv"])
        }
        await gate.close()
        let nav = Task { navigatingUp ? await viewModel.navigateUp() : await viewModel.navigateToFolder(folder(path: "/child")) }
        await gate.waitForEntry()
        #expect(viewModel.currentLevelHasSettled == false && viewModel.files.isEmpty && viewModel.folders.isEmpty)
        await gate.open()
        await nav.value
        #expect(viewModel.currentLevelHasSettled)
        #expect(navigatingUp ? !viewModel.files.isEmpty : viewModel.files.map(\.name) == ["/child.mkv"])
    }

    @MainActor
    @Test("a listing that fails still settles the level it was entering")
    func aFailedListingSettlesTheLevel() async {
        let viewModel = makeViewModel(gate: ListingGate(isOpen: true), failingPaths: ["/child"])
        #expect(await viewModel.connectToDataSource(remoteSource) == .connected)
        await viewModel.navigateToFolder(folder(path: "/child"))
        #expect(viewModel.currentLevelHasSettled && viewModel.lastErrorMessage != nil && viewModel.files.isEmpty)
    }

    @MainActor
    private func makeViewModel(gate: ListingGate, failingPaths: Set<String> = []) -> FileBrowsingViewModel {
        let adapter = StubRemoteAdapter(onListContents: { path in
            await gate.enter()
            if failingPaths.contains(path) { throw WebDAVError.requestFailed(404) }
            return [.init(name: "\(path).mkv", sizeInBytes: 1, modifiedAt: Date(timeIntervalSince1970: 0), fileExtension: "mkv", url: URL(fileURLWithPath: "\(path)/one.mkv"))]
        })
        return FileBrowsingViewModel(
            localDataSource: FakeFileDataSource(), credentialStore: StubCredentialStore(),
            savedDataSourceStore: EmptySavedDataSourceStore(), makeRemoteAdapter: { _, _ in adapter }, onPlayFile: { _ in }
        )
    }

    private var remoteSource: FileBrowsingDomain.DataSource {
        .init(name: "Test WebDAV", sourceType: .webDAV, connectionInfo: .init(sourceType: .webDAV, address: "https://media.example.test", scheme: "https", host: "media.example.test"))
    }

    private func folder(path: String) -> FileBrowsingDomain.MediaFolder {
        .init(name: (path as NSString).lastPathComponent, dataSourceID: UUID(), path: path, url: URL(fileURLWithPath: path))
    }
}

private actor ListingGate {
    private var isOpen: Bool
    private var hasEntered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    init(isOpen: Bool) { self.isOpen = isOpen }

    func enter() async {
        hasEntered = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        guard !isOpen else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitForEntry() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func open() {
        isOpen = true
        openWaiters.forEach { $0.resume() }
        openWaiters.removeAll()
    }

    func close() {
        isOpen = false
        hasEntered = false
    }
}
