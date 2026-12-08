#if DEBUG
import Foundation
import Testing
@testable import MediaSource

@Suite(.serialized)
struct CapacityProbeLatestTests {
    @Test("planning follows the latest probe instead of the smallest")
    func planningFollowsLatestProbe() async throws {
        let clock = SimulatedTestClock(step: 0.5)
        let pipeline = makeSimulatedPipeline(clock: clock)
        _ = await pipeline.measureLatency()
        let slow = try #require(await pipeline.measureCapacity(blocks: 2))
        clock.setStep(0.05)
        let fast = try #require(await pipeline.measureCapacity(blocks: 2))
        let planned = await pipeline.snapshot().throughputBytesPerSecond
        #expect(fast > slow, "fast \(fast) slow \(slow)")
        #expect(abs(planned - fast) / fast < 0.05, "planned \(planned) fast \(fast) slow \(slow)")
    }
}
#endif
