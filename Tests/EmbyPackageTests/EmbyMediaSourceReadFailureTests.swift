import Foundation
import MediaSource
import Testing
@testable import MediaServer

@Suite(.serialized)
struct EmbyMediaSourceReadFailureTests {
    @Test("HTTP read causes map to the shared typed failure contract", arguments: [
        (401, MediaSourceReadFailure.accessDenied),
        (404, .resourceMissing),
        (503, .transportInterrupted)
    ])
    func httpFailures(status: Int, expected: MediaSourceReadFailure) async throws {
        EmbyReadFailureStubProtocol.setHandler { try domainHTTPResponse($0, status: status) }
        defer { EmbyReadFailureStubProtocol.setHandler(nil) }
        let source = try makeSource()
        await #expect(throws: expected) { try await source.read(in: 0..<1) }
    }

    @Test("TLS transport causes map without localized text inspection")
    func tlsFailure() async throws {
        EmbyReadFailureStubProtocol.setHandler { _ in throw URLError(.secureConnectionFailed) }
        defer { EmbyReadFailureStubProtocol.setHandler(nil) }
        let source = try makeSource()
        await #expect(throws: MediaSourceReadFailure.transportInterrupted) { try await source.read(in: 0..<1) }
    }

    @Test("malformed byte responses map to invalid data")
    func malformedResponse() async throws {
        EmbyReadFailureStubProtocol.setHandler { try domainHTTPResponse($0, status: 206, data: Data([0])) }
        defer { EmbyReadFailureStubProtocol.setHandler(nil) }
        let source = try makeSource()
        await #expect(throws: MediaSourceReadFailure.invalidData) { try await source.read(in: 0..<1) }
    }

    private func makeSource() throws -> MediaServerByteSource {
        MediaServerByteSource(
            streamURL: try #require(URL(string: "https://emby.example.test/video.mkv")),
            accessToken: "test-token", contentLength: 1, session: EmbyReadFailureStubProtocol.session()
        )
    }
}

private final class EmbyReadFailureStubProtocol: DomainStubURLProtocol {}
