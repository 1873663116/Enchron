import MediaServer
import Testing

@Suite("Emby navigation")
@MainActor
struct EmbyNavigationModelTests {
    @Test("Navigation position survives unmount, sidebar selection clears detail, and sign-out resets to home")
    func navigationLifecycle() async {
        let appNav = MediaServerNavigationModel()
        var mounted: MediaServerNavigationModel? = appNav
        let libraryID = MediaServerItemID(rawValue: "movies")
        let item = MediaServerLibraryItem.movie(.init(metadata: .init(
            id: .init(rawValue: "selected-movie"), name: "selected-movie", imageTags: .init(),
            overview: nil, runTimeTicks: nil, userData: nil, entityTag: nil, sizeInBytes: nil
        )))

        mounted?.select(.library(libraryID))
        mounted?.open(item)
        mounted = nil
        #expect(appNav.destination == .library(libraryID) && appNav.path == [item])

        appNav.select(.library(libraryID))
        #expect(appNav.destination == .library(libraryID) && appNav.path.isEmpty)

        appNav.open(item)
        let session = MediaServerSessionViewModel(
            client: MediaBrowserClient(clientIdentity: .init(name: "Enchron tests", version: "1", deviceName: "Test", deviceID: "test")),
            store: EmptyServerStore(), navigation: appNav
        )
        await session.signOut()
        #expect(appNav.destination == .home && appNav.path.isEmpty)
    }
}

private struct EmptyServerStore: MediaServerServerStoring {
    func loadServer() throws -> MediaServerAuthenticatedServer? { nil }
    func saveServer(_ server: MediaServerAuthenticatedServer) throws {}
    func deleteServer() throws {}
}
