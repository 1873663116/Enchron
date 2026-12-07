#if DEBUG
import Foundation
import Synchronization
import Testing
@testable import MediaSource

@Suite(.serialized)
struct PipelineRobustnessTests {
    @Test("cache eviction keeps memory under cap, length change invalidates cache, and cancel releases in-flight reads")
    func cacheCapInvalidationAndCancellation() async throws {
        let cap = 1_024 * 1_024
        let capped = MediaReadPipeline(
            configuration: .init(blockSize: 256 * 1_024, cacheCapacityBytes: cap), contentLength: 64 * 1_024 * 1_024,
            backendRead: { MediaByteRangeRead(data: Data(count: Int($0.count)), contentLength: nil, supportsSeeking: true) }
        )
        for index in 0..<16 {
            let start = Int64(index) * 256 * 1_024
            _ = try await capped.read(start..<(start + 256 * 1_024))
        }
        #expect(await capped.snapshot().cachedBytes <= cap)

        let state = Mutex<(length: Int64, calls: Int)>((10, 0))
        let invalidating = MediaReadPipeline(
            configuration: .init(blockSize: 4, cacheCapacityBytes: 1_024), contentLength: 10,
            backendRead: { range in
                let length = state.withLock {
                    $0.calls += 1
                    return $0.length
                }
                return MediaByteRangeRead(data: Data(repeating: 7, count: Int(range.count)), contentLength: length, supportsSeeking: true)
            }
        )
        _ = try await invalidating.read(0..<2)
        state.withLock { $0.length = 20 }
        _ = try await invalidating.read(4..<6)
        let before = state.withLock(\.calls)
        _ = try await invalidating.read(0..<2)
        #expect(state.withLock(\.calls) > before)

        let cancelling = MediaReadPipeline(
            configuration: .init(blockSize: 256 * 1_024, cacheCapacityBytes: 4 * 1_024 * 1_024), contentLength: 64 * 1_024 * 1_024,
            backendRead: { range in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return MediaByteRangeRead(data: Data(count: Int(range.count)), contentLength: nil, supportsSeeking: true)
            }
        )
        let task = Task { try await cancelling.read(0..<(256 * 1_024)) }
        try await Task.sleep(nanoseconds: 100_000_000)
        await cancelling.cancelAll()
        _ = try? await task.value
        #expect(await cancelling.snapshot().activeReads == 0)
    }
}
#endif
