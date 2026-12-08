import Foundation
import MediaLibrary
import MediaSource
import Synchronization
import XCTest

nonisolated final class RemoteConnectionFailureDiagnoserTests: XCTestCase {
    func testDiagnoserProbeRoutingAndPresentationCopy() async throws {
        let cases: [(error: any Error, url: String, probeResult: Bool, expected: MediaSource.RemoteConnectionFailure, endpoints: [MediaSource.RemoteConnectionEndpoint])] = [
            (URLError(.appTransportSecurityRequiresSecureConnection), "http://100.100.100.100:8096", false, .serverUnreachable, [.init(host: "100.100.100.100", port: 8_096)]),
            (URLError(.cannotConnectToHost), "http://media.local:5006/library", true, .requiresHTTPS, [.init(host: "media.local", port: 5_006)]),
            (URLError(.timedOut), "http://offline.local:8080", false, .serverUnreachable, [.init(host: "offline.local", port: 8_080)]),
            (URLError(.cannotConnectToHost), "https://offline.local:8443", true, .serverUnreachable, []),
            (URLError(.userAuthenticationRequired), "https://media.example.test", false, .credentialsRejected, []),
            (URLError(.badURL), "https://media.example.test", false, .invalidAddress, []),
            (CocoaError(.fileReadCorruptFile), "https://media.example.test", true, .serverUnreachable, [])
        ]
        for item in cases {
            let probed = Mutex<[MediaSource.RemoteConnectionEndpoint]>([])
            let diagnoser = MediaSource.RemoteConnectionFailureDiagnoser { endpoint in
                probed.withLock { $0.append(endpoint) }
                return item.probeResult
            }
            let result = await diagnoser.diagnose(item.error, attemptedURL: try XCTUnwrap(URL(string: item.url)))
            XCTAssertEqual(result, item.expected)
            XCTAssertEqual(probed.withLock { $0 }, item.endpoints)
        }
        XCTAssertEqual(MediaSource.RemoteConnectionFailure.credentialsRejected.sourceConnectionMessage, "Credentials rejected. Check your username and password.")
        XCTAssertEqual(MediaSource.RemoteConnectionFailure.serverUnreachable.sourceConnectionMessage, "Server unreachable. Check the address and your network connection.")
        XCTAssertEqual(MediaSource.RemoteConnectionFailure.invalidAddress.sourceConnectionMessage, "Invalid address. Check the server address and try again.")
        XCTAssertEqual(MediaSource.RemoteConnectionFailure.requiresHTTPS.sourceConnectionMessage, "This server requires HTTPS. Add https:// to the address and try again.")
    }
}
