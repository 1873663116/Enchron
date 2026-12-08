#if DEBUG
import Foundation
import Testing
@testable import MediaSource

@Suite(.serialized)
struct BlockSizeStabilityTests {
    @Test("block size never changes while the cache holds data")
    func blockSizeIsStableWithCachedData() async throws {
        let clock = SimulatedTestClock(step: 0.4)
        let pipeline = makeSimulatedPipeline(clock: clock)
        _ = await pipeline.measureLatency()
        let block = await pipeline.snapshot().blockSize
        _ = try await pipeline.read(0..<block)
        #expect(await pipeline.snapshot().cachedBytes > 0)
        clock.setStep(0.05)
        _ = await pipeline.measureLatency()
        #expect(await pipeline.snapshot().blockSize == block)
    }
}
#endif
