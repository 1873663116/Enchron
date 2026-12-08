import Foundation
import MediaSource
@testable import MediaServer
import Testing

struct EmbyMediaByteSessionTests {
    @Test("media byte reads default to the trusted session carrying ServerTrustPolicy")
    func byteSourceUsesTheTrustedSession() throws {
        let source = MediaServerByteSource(streamURL: try #require(URL(string: "https://192.168.5.28:8920/emby/Videos/1/stream.mkv")), accessToken: "token", contentLength: 1_024)
        #expect(source.session === MediaSourceNetwork.shared.session)
        #expect(MediaSourceNetwork.shared.session.delegate is ServerTrustPolicy)
        #expect((URLSession.shared.delegate is ServerTrustPolicy) == false)
    }
}
