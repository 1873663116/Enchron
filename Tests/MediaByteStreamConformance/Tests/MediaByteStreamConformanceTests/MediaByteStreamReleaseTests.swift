import Foundation
import MediaSource
import Testing

@Suite(.serialized)
struct MediaByteStreamReleaseTests {
    @Test("releasing the handle cancels a read the source has not answered")
    func releasingTheHandleCancelsAnUnansweredRead() async throws {
        let box = ReleaseBox()
        let source = ConformanceByteRangeSource(payload: "", announcedLength: 4_194_304) { range in
            box.markStarted()
            do {
                try await Task.sleep(for: .seconds(30))
                box.setOutcome("completed")
            } catch {
                box.setOutcome("cancelled")
                throw error
            }
            return MediaByteRangeRead(data: Data(count: range.count), contentLength: 4_194_304, supportsSeeking: true)
        }
        let server = MediaByteStreamServer(readChunkSize: 1_048_576)
        let handle = try await server.register(source: source, filename: "hang.bin")
        let client = Task { try await sendConformanceRequest(.range("bytes=0-"), to: handle.url, timeout: 10).body.count }
        let startDeadline = ContinuousClock.now + .seconds(3)
        while !box.started, ContinuousClock.now < startDeadline { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(box.started)
        handle.release()
        let outcomeDeadline = ContinuousClock.now + .seconds(2)
        while box.outcome == nil, ContinuousClock.now < outcomeDeadline { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(box.outcome == "cancelled", "the source read outlived the released handle: \(String(describing: box.outcome))")
        client.cancel()
        _ = try? await client.value
        await server.stopAndWait()
    }
}

private final class ReleaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var readStarted = false
    private var readOutcome: String?
    var started: Bool { lock.withLock { readStarted } }
    var outcome: String? { lock.withLock { readOutcome } }
    func markStarted() { lock.withLock { readStarted = true } }
    func setOutcome(_ value: String) { lock.withLock { readOutcome = value } }
}
