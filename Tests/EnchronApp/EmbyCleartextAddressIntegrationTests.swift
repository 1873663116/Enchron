import Foundation
@testable import MediaServer
import XCTest

nonisolated final class EmbyCleartextAddressIntegrationTests: XCTestCase {
    func testAuthenticatesOverCleartextHTTPToARoutableIPAddress() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rawAddress = env["ENCHRON_EMBY_TEST_URL"], let username = env["ENCHRON_EMBY_TEST_USERNAME"], let password = env["ENCHRON_EMBY_TEST_PASSWORD"] else {
            throw XCTSkip("Set the ENCHRON_EMBY_TEST_* environment variables to run the live cleartext Emby test.")
        }
        let address = try XCTUnwrap(URL(string: rawAddress))
        XCTAssertEqual(address.scheme, "http", "ENCHRON_EMBY_TEST_URL must be cleartext; an https address exercises no transport policy.")
        let host = try XCTUnwrap(address.host)
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        XCTAssertEqual(octets.count, 4, "ENCHRON_EMBY_TEST_URL must name an IP address; a hostname is exempt for other reasons.")
        let isLocalExempt = switch (octets[0], octets[1]) {
        case (127, _), (10, _), (172, 16...31), (192, 168), (169, 254):
            true
        default:
            false
        }
        XCTAssertFalse(isLocalExempt, "\(host) loads even under NSAllowsLocalNetworking, so it cannot show whether cleartext is permitted.")
        let client = MediaBrowserClient(clientIdentity: .init(name: "Enchron", version: "1", deviceName: "Cleartext Address Tests", deviceID: "enchron-cleartext-address-tests"))
        let server = try await client.authenticate(.password(address: address, username: username, password: password))
        XCTAssertFalse(server.accessToken.isEmpty)
        XCTAssertEqual(server.baseAddress.scheme, "http")
    }
}
