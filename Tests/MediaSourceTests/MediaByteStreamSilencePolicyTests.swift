import Foundation
@testable import MediaSource
import Synchronization
import Testing

#if DEBUG
@Suite(.serialized)
struct MediaByteStreamSilencePolicyTests {
    @Test("retryable stalls, transient failures, and HTTP 500s succeed on retry while slow reads need no retry", arguments: [
        (delayNs: UInt64(100_000_000), stallNext: 0, failNext: 0, httpFailure: Optional<Int>.none, expectedReads: 1),
        (delayNs: 0, stallNext: 1, failNext: 0, httpFailure: nil, expectedReads: 2),
        (delayNs: 0, stallNext: 0, failNext: 1, httpFailure: nil, expectedReads: 2),
        (delayNs: 0, stallNext: 0, failNext: 1, httpFailure: 500, expectedReads: 2)
    ])
    func recoverableReadsSucceed(delayNs: UInt64, stallNext: Int, failNext: Int, httpFailure: Int?, expectedReads: Int) async throws {
        let source = GatedByteRangeSource()
        source.configure { state in
            state.responseDelayNanoseconds = delayNs
            state.stallRemainingCalls = stallNext
            state.failRemainingCalls = failNext
            state.httpFailure = httpFailure
        }
        try await withStream(source) { url in
            let response = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(response.statusCode == 206 && response.body == Data("0123".utf8) && source.readCount == expectedReads)
        }
    }

    @Test("dead source exhausts retry, degraded mode fails fast, and recovery restores retry budget")
    func stallExhaustionDegradedAndRecovery() async throws {
        let dead = GatedByteRangeSource()
        dead.configure { $0.stallAll = true }
        try await withStream(dead) { url in
            let first = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(first.statusCode == 502 && dead.readCount == 2)
            let started = ContinuousClock.now
            let second = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(second.statusCode == 502 && dead.readCount == 3 && ContinuousClock.now - started < .milliseconds(400))
        }

        let flaky = GatedByteRangeSource()
        flaky.configure { $0.stallAll = true }
        try await withStream(flaky) { url in
            let initial = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(initial.statusCode == 502 && flaky.readCount == 2)
            flaky.configure { $0.stallAll = false }
            let recovered = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(recovered.statusCode == 206 && recovered.body == Data("0123".utf8) && flaky.readCount == 3)
            flaky.configure { $0.stallAll = true }
            let cached = try await fetchByteRange("bytes=4-7", from: url, timeout: 5)
            #expect(cached.statusCode == 206 && cached.body == Data("4567".utf8) && flaky.readCount == 3)
        }
    }

    @Test("repeated failure opens the breaker and recovers after cooldown")
    func breakerOpensAndRecoversAfterCooldown() async throws {
        let source = GatedByteRangeSource()
        source.configure { $0.failAllReads = true }
        try await withStream(source) { url in
            let first = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(first.statusCode >= 500)
            let afterFirst = source.readCount
            let second = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(second.statusCode >= 500 && source.readCount == afterFirst)
            source.configure { $0.failAllReads = false }
            try await Task.sleep(nanoseconds: 1_200_000_000)
            let recovered = try await fetchByteRange("bytes=0-3", from: url, timeout: 5)
            #expect(recovered.statusCode == 206 && recovered.body == Data("0123".utf8))
        }
    }

    @Test("clearing the throttle releases a waiting consumer")
    func throttleReleasesConsumer() async throws {
        let throttle = MediaByteStreamServer.SourceThrottle()
        throttle.configure(bytesPerSecond: 1)
        let waiting = Task { await throttle.consume(100_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let startedAt = Date()
        throttle.configure(bytesPerSecond: 0)
        await waiting.value
        #expect(Date().timeIntervalSince(startedAt) < 0.5)
    }

    private func withStream(_ source: GatedByteRangeSource, body: (URL) async throws -> Void) async throws {
        let server = MediaByteStreamServer(readChunkSize: 4, silentReadTimeout: .milliseconds(250), silentReadRetryLimit: 1, degradedReadTimeout: .milliseconds(60))
        let stream = try await server.register(source: source, filename: "test.bin")
        defer { stream.release() }
        try await body(stream.url)
        await server.stopAndWait()
    }
}

private final class GatedByteRangeSource: MediaByteRangeSource, Sendable {
    struct State: Sendable {
        var readCount = 0
        var stallRemainingCalls = 0
        var stallAll = false
        var failRemainingCalls = 0
        var failAllReads = false
        var httpFailure: Int?
        var responseDelayNanoseconds: UInt64 = 0
    }

    let byteStreamAttributes = MediaByteStreamAttributes(contentLength: 10, supportsSeeking: true, isLive: false)
    private let payload = Data("0123456789".utf8)
    private let state = Mutex(State())
    var readCount: Int { state.withLock(\.readCount) }
    func configure(_ mutate: (inout State) -> Void) { state.withLock { mutate(&$0) } }

    func read(in range: Range<Int64>) async throws -> MediaByteRangeRead {
        let decision = state.withLock { state -> (failStatus: Int?, fail: Bool, stall: Bool, delay: UInt64) in
            state.readCount += 1
            if state.failAllReads || state.failRemainingCalls > 0 {
                if !state.failAllReads { state.failRemainingCalls -= 1 }
                return (state.httpFailure, true, false, 0)
            }
            let stall = state.stallAll || state.stallRemainingCalls > 0
            if state.stallRemainingCalls > 0 { state.stallRemainingCalls -= 1 }
            return (nil, false, stall, state.responseDelayNanoseconds)
        }
        if decision.fail {
            if let status = decision.failStatus, let failure = MediaSourceReadFailure(httpStatusCode: status) { throw failure }
            throw MediaSourceReadFailure.transportInterrupted
        }
        if decision.stall { try await Task.sleep(nanoseconds: 600_000_000_000) }
        if decision.delay > 0 { try await Task.sleep(nanoseconds: decision.delay) }
        let count = Int64(payload.count)
        let lower = min(max(0, range.lowerBound), count)
        let upper = min(max(lower, range.upperBound), count)
        return MediaByteRangeRead(data: Data(payload[Int(lower)..<Int(upper)]), contentLength: count, supportsSeeking: true)
    }
}
#endif
