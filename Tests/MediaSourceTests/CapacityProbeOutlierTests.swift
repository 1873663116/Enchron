#if DEBUG
import Foundation
import Testing
@testable import MediaSource

@Suite(.serialized)
struct CapacityProbeOutlierTests {
    @Test("a faster second round does not raise the measured capacity")
    func hotRoundIsDiscarded() async throws {
        let clock = SimulatedTestClock(step: 0.5) { calls, step in calls < 5 ? step : step / 3 }
        let pipeline = makeSimulatedPipeline(clock: clock, configuration: .init(blockSize: 4 * 1_024 * 1_024))
        _ = await pipeline.measureLatency()
        let measuredBlock = await pipeline.snapshot().blockSize
        let rate = try #require(await pipeline.measureCapacity(blocks: 4))
        let coldRate = Double(measuredBlock) * 4 / (0.5 * 4)
        #expect(abs(rate - coldRate) / coldRate < 0.05, "rate \(rate) cold \(coldRate)")
    }
}
#endif
