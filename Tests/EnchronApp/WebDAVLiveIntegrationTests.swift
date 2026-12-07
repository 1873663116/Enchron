import Foundation
import MediaSource
@testable import MediaLibrary
import XCTest
@testable import Enchron

nonisolated final class WebDAVLiveIntegrationTests: XCTestCase {
    func testAuthenticatedServerListsAndReadsMedia() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["ENCHRON_WEBDAV_TEST_URL"], let username = env["ENCHRON_WEBDAV_TEST_USERNAME"], let password = env["ENCHRON_WEBDAV_TEST_PASSWORD"] else {
            throw XCTSkip("Set the ENCHRON_WEBDAV_TEST_* environment variables to run the live WebDAV test.")
        }
        let info = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .webDAV, address: address, username: username)
        let credentials = LiveTestCredentialStore()
        try credentials.saveCredential(for: info.credentialSourceID, credential: StorageCredential(username: username, password: password))
        let adapter = WebDAVDataSourceAdapter(credentialStore: credentials)
        try await adapter.connect(with: info)
        let contents = try await adapter.listContents(at: "/")
        let media = try XCTUnwrap(contents.first)
        let playable = try await adapter.resolvePlayableSource(for: media)
        defer { playable.accessLease?.release() }
        guard case .connected = adapter.connectionStatus else {
            return XCTFail("WebDAV adapter did not remain connected after listing.")
        }
        XCTAssertFalse(media.name.isEmpty)
        XCTAssertNil(playable.url.user)
        XCTAssertNil(playable.url.password)
        var request = URLRequest(url: playable.url)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual(try XCTUnwrap(response as? HTTPURLResponse).statusCode, 206)
        XCTAssertEqual(data.count, 1024)
    }
}

private final class LiveTestCredentialStore: CredentialStoring, @unchecked Sendable {
    private var credentials: [String: StorageCredential] = [:]
    func saveCredential(for sourceID: String, credential: StorageCredential) throws { credentials[sourceID] = credential }
    func loadCredential(for sourceID: String) throws -> StorageCredential? { credentials[sourceID] }
    func deleteCredential(for sourceID: String) throws { credentials[sourceID] = nil }
}
