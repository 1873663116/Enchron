import Foundation
import MediaSource
@testable import MediaServer
import XCTest

nonisolated final class EmbySelfSignedPlaybackIntegrationTests: XCTestCase {
    func testApprovedSelfSignedCertificateAlsoCarriesTheMediaBytes() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rawAddress = env["ENCHRON_EMBY_TLS_TEST_URL"], let username = env["ENCHRON_EMBY_TEST_USERNAME"], let password = env["ENCHRON_EMBY_TEST_PASSWORD"] else {
            throw XCTSkip("Set ENCHRON_EMBY_TLS_TEST_URL and the ENCHRON_EMBY_TEST_* credentials to run the self-signed playback test.")
        }
        let address = try XCTUnwrap(URL(string: rawAddress))
        XCTAssertEqual(address.scheme, "https", "ENCHRON_EMBY_TLS_TEST_URL must be an https address for the certificate path to run.")
        ServerTrustPolicy.shared.approvalHandler = { _ in true }
        defer { ServerTrustPolicy.shared.approvalHandler = nil }
        let client = MediaBrowserClient(clientIdentity: .init(name: "Enchron", version: "1", deviceName: "Self Signed Playback Tests", deviceID: "enchron-self-signed-playback-tests"))
        let server = try await client.authenticate(.password(address: address, username: username, password: password))
        var playable: MediaServerPlaybackSession?
        for view in try await client.views(on: server) where playable == nil {
            for item in try await client.items(in: view.id, on: server, query: .init(limit: 50)).items where item.isPlayable {
                playable = try? await client.playbackInfo(for: item, on: server)
                if playable != nil { break }
            }
        }
        let source = try XCTUnwrap(try XCTUnwrap(playable, "The server exposed no directly playable title.").mediaSources.first)
        let read = try await MediaServerByteSource(streamURL: source.directPlayURL, accessToken: server.accessToken, contentLength: source.sizeInBytes).read(in: 0..<1_024)
        XCTAssertEqual(read.data.count, 1_024)
    }
}
