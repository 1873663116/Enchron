#if DEBUG
import Foundation
import Synchronization
import Testing
@testable import MediaSource

@Suite(.serialized)
struct ThroughputModelTests {
    @Test("demand throughput reaches ninety-five percent of bandwidth")
    func demandThroughputReachesBound() async throws {
        for bandwidth in [1, 2, 8, 20, 50].map({ Double($0) * 1_000_000 }) {
            for latency in [0.005, 0.05, 0.3] {
                let clock = SimulatedTestClock(step: latency)
                let demandEnd = Mutex<Int64>(0)
                let pipeline = makeSimulatedPipeline(clock: clock) { range in
                    demandEnd.withLock { range.lowerBound < $0 }
                }
                _ = await pipeline.measureLatency()
                let block = await pipeline.snapshot().blockSize
                let metadataEnd = block * 4
                demandEnd.withLock { $0 = metadataEnd }
                clock.setStep(Double(block) / bandwidth)
                let startedAt = clock.now()
                _ = try await pipeline.read(0..<metadataEnd)
                let elapsed = clock.now() - startedAt
                #expect(elapsed > 0, "B=\(bandwidth)")
                guard elapsed > 0 else { continue }
                let rate = Double(metadataEnd) / elapsed
                #expect(rate >= bandwidth * 0.95, "B=\(bandwidth) L=\(latency): rate \(rate)")
                let openBound = 1.25 * (latency + Double(metadataEnd) / bandwidth)
                #expect(elapsed <= openBound, "B=\(bandwidth) L=\(latency): open \(elapsed) bound \(openBound)")
            }
        }
    }
}
#endif
