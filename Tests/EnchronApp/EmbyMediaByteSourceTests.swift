import Foundation
import MediaSource
import Synchronization
import Testing
@testable import MediaServer

@Suite(.serialized)
struct EmbyMediaByteSourceTests {
    @Test("Emby playback routes offset, suffix, and tail reads with its token")
    func routedRangesCarryToken() async throws {
        let requests = Mutex<[URLRequest]>([])
        EmbyByteURLProtocol.setHandler { request in
            requests.withLock { $0.append(request) }
            return try Self.byteResponse(for: request)
        }
        defer { EmbyByteURLProtocol.setHandler(nil) }
        let streamURL = try #require(URL(string: "https://emby.example.test/Videos/movie/stream.mkv?Static=true&api_key=stale"))
        let source = MediaServerByteSource(streamURL: streamURL, accessToken: "fresh-token", contentLength: 10, session: EmbyByteURLProtocol.session())
        #expect(source.byteStreamAttributes == MediaByteStreamAttributes(contentLength: 10, supportsSeeking: true, isLive: false))
        let server = MediaByteStreamServer()
        let handle = try await server.register(source: source, filename: "stream.mkv", preferredBufferDepth: .automatic)
        defer { handle.release() }
        #expect(handle.preferredBufferDepth == .automatic)
        for (range, expected) in [("bytes=2-5", "2345"), ("bytes=-3", "789"), ("bytes=6-", "6789")] {
            var req = URLRequest(url: handle.url)
            req.setValue(range, forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: req)
            #expect((try #require(response as? HTTPURLResponse)).statusCode == 206 && data == Data(expected.utf8))
        }
        let recorded = requests.withLock { $0 }
        #expect(recorded.map { $0.value(forHTTPHeaderField: "Range") } == ["bytes=2-5", "bytes=7-9", "bytes=6-9"])
        #expect(recorded.allSatisfy { $0.value(forHTTPHeaderField: "X-Emby-Token") == "fresh-token" })
        #expect(recorded.allSatisfy { req in
            req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "api_key" }?.value } == "fresh-token"
        })
        #expect(source.currentContentLength == 10)
        await server.stopAndWait()
    }

    @Test("Emby byte reads recover true length from unsatisfiable and stale range responses", arguments: [
        (Int64(10)..<11, ""),
        (Int64(8)..<12, "89")
    ])
    func lengthRecovery(range: Range<Int64>, expectedBody: String) async throws {
        EmbyByteURLProtocol.setHandler(Self.byteResponse)
        defer { EmbyByteURLProtocol.setHandler(nil) }
        let source = MediaServerByteSource(
            streamURL: try #require(URL(string: "https://emby.example.test/Videos/movie/stream.mkv")),
            accessToken: "token", contentLength: 12, session: EmbyByteURLProtocol.session()
        )
        let read = try await source.read(in: range)
        #expect(read.data == Data(expectedBody.utf8) && read.contentLength == 10 && read.supportsSeeking && source.currentContentLength == 10)
    }

    nonisolated private static func byteResponse(for request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let bytes = Data("0123456789".utf8)
        let url = try #require(request.url)
        let header = try #require(request.value(forHTTPHeaderField: "Range"))
        guard header.hasPrefix("bytes=") else { throw URLError(.badURL) }
        let parts = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int64(parts[0]), let inclusiveEnd = Int64(parts[1]), inclusiveEnd >= start else { throw URLError(.badURL) }
        guard start < Int64(bytes.count) else {
            return (try #require(HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: ["Content-Range": "bytes */\(bytes.count)"])), Data())
        }
        let end = min(inclusiveEnd, Int64(bytes.count - 1))
        let body = Data(bytes[Int(start)...Int(end)])
        let resp = try #require(HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes \(start)-\(end)/\(bytes.count)", "Content-Length": "\(body.count)"]
        ))
        return (resp, body)
    }
}

nonisolated private class EmbyByteURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let store = Mutex<Handler?>(nil)
    static func setHandler(_ handler: Handler?) { store.withLock { $0 = handler } }
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [self]
        return URLSession(configuration: config)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.store.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: MediaServerByteSourceError.invalidResponse)
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
