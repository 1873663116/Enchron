import Foundation
import MediaSource
import Testing

#if DEBUG
@Suite(.serialized)
struct MediaByteStreamListenerTests {
    @Test("a registration after the listener died serves from a new listener")
    func aRegistrationAfterTheListenerDiedServesFromANewListener() async throws {
        let source = ConformanceByteRangeSource()
        let server = MediaByteStreamServer(readChunkSize: 4)
        let before = try await server.register(source: source, filename: "before.bin")
        let served = try await sendConformanceRequest(.range("bytes=2-6"), to: before.url)
        #expect(served.statusCode == 206 && served.body == Data("23456".utf8))
        await server.debugCancelListener()
        do {
            let after = try await server.register(source: source, filename: "after.bin")
            let reserved = try await sendConformanceRequest(.range("bytes=2-6"), to: after.url)
            #expect(reserved.statusCode == 206 && reserved.body == Data("23456".utf8))
            after.release()
        } catch {
            Issue.record("a registration made after the listener died is unreachable at \(error)")
        }
        before.release()
        await server.stopAndWait()
    }
}
#endif
