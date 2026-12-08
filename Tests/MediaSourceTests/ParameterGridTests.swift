#if DEBUG
import Foundation
import Testing
@testable import MediaSource

@Suite(.serialized)
struct ParameterGridTests {
    @Test("derived parameters follow the model across the grid")
    func derivedParametersFollowGrid() async {
        let cache = 64 * 1_024 * 1_024
        let initialThroughput = 10_000_000.0
        for bandwidth in [1, 2, 8, 20, 50].map({ Double($0) * 1_000_000 }) {
            for latency in [0.005, 0.05, 0.3] {
                let block = min(max(initialThroughput * latency, 64 * 1_024), Double(cache) / 8)
                let clock = SimulatedTestClock(step: latency)
                let pipeline = makeSimulatedPipeline(clock: clock)
                _ = await pipeline.measureLatency()
                clock.setStep(block / bandwidth)
                _ = await pipeline.measureCapacity(blocks: 1)
                let snapshot = await pipeline.snapshot()
                let concurrency = min(max(Int((1 + latency / (block / bandwidth)).rounded(.up)), 2), 8)
                #expect(snapshot.blockSize == Int64(block), "block at B=\(bandwidth) L=\(latency)")
                #expect(snapshot.concurrency >= concurrency, "concurrency at B=\(bandwidth) L=\(latency)")
                #expect(snapshot.prefetchBlocks >= snapshot.concurrency, "depth below concurrency at B=\(bandwidth) L=\(latency)")
            }
        }
    }
}
#endif
