import Foundation
import Testing
@testable import MediaServer

struct EmbyDecodingTests {
    @Test("live public system info fixture decodes into the domain model")
    func publicSystemInfoFixture() throws {
        let data = try Data(contentsOf: #require(Bundle.module.url(forResource: "PublicSystemInfo", withExtension: "json")))
        let info = try JSONDecoder().decode(EmbyPublicSystemInfo.self, from: data)
        #expect(info.version == "4.9.5.0")
        #expect(info.serverName == "Mac-mini")
    }

    @Test("live public users fixture decodes without an access token")
    func publicUsersFixture() throws {
        let data = try Data(contentsOf: #require(Bundle.module.url(forResource: "PublicUsers", withExtension: "json")))
        let users = try JSONDecoder().decode([EmbyPublicUser].self, from: data)
        #expect(users.map(\.name) == ["TestUser"])
        #expect(try #require(String(bytes: data, encoding: .utf8)).localizedCaseInsensitiveContains("token") == false)
    }
}
