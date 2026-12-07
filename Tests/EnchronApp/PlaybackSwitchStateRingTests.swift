import Playback
import PlaybackCore
import XCTest
@testable import Enchron

#if DEBUG
nonisolated final class PlaybackSwitchStateRingTests: XCTestCase {
    func testRingCapacityOverwriteAndGenerationFencing() {
        let ring = PlaybackSwitchStateRing(capacity: 3)
        let firstGen = ring.arm(context: context())
        for ts: UInt64 in [10, 20, 30] { ring.record(sample(at: ts)) }
        XCTAssertEqual(ring.snapshot().records.map(\.monotonicNanoseconds), [10, 20, 30])
        XCTAssertEqual(ring.snapshot().overwrittenRecordCount, 0)

        ring.record(sample(at: 40))
        XCTAssertEqual(ring.snapshot().records.map(\.monotonicNanoseconds), [20, 30, 40])
        XCTAssertEqual(ring.snapshot().overwrittenRecordCount, 1)

        XCTAssertFalse(ring.disarm(generation: firstGen + 1))
        ring.record(sample(at: 50))
        XCTAssertTrue(ring.disarm(generation: firstGen))
        ring.record(sample(at: 60))
        XCTAssertEqual(ring.snapshot().records.map(\.monotonicNanoseconds), [30, 40, 50])

        let secondGen = ring.arm(context: context(settled: .portal))
        XCTAssertGreaterThan(secondGen, firstGen)
        XCTAssertTrue(ring.snapshot().records.isEmpty && ring.snapshot().isArmed)
    }

    func testDerivedSwitchMetricsAndCensoring() throws {
        let ring = PlaybackSwitchStateRing(capacity: 16)
        let gen = ring.arm(context: context(), byteStreamCounters: .init(scope: 7, acceptedConnectionCount: 3, requestCount: 8))
        ring.record(sample(at: 0, displayed: 10))
        _ = ring.beginSwitch(kind: .presentation, targetPresentation: .portal, at: 10)
        ring.record(sample(at: 20, displayed: 11))
        ring.record(sample(at: 30, tech: "technical-new", renderer: 200, graph: 1, displayed: 0, rate: 0))
        ring.updateByteStreamCounters(.init(scope: 7, acceptedConnectionCount: 4, requestCount: 10))
        ring.record(sample(at: 50, tech: "technical-new", renderer: 200, graph: 1, displayed: 1))
        _ = ring.disarm(generation: gen)
        let metrics = try XCTUnwrap(PlaybackSwitchStateAnalysis.derive(from: ring.snapshot()).switches.first)
        XCTAssertEqual(metrics.switchDurationNanoseconds, 40)
        XCTAssertEqual(metrics.longestDisplayProgressStallNanoseconds, 30)
        XCTAssertTrue(metrics.timebaseRateReachedZero)
        XCTAssertEqual(metrics.timebaseRateZeroDurationNanoseconds, 20)
        XCTAssertEqual(metrics.graphChangeCount, 1)
        XCTAssertEqual(metrics.byteStreamAcceptedConnectionDelta, 1)
        XCTAssertEqual(metrics.byteStreamRequestDelta, 2)

        let leftRing = PlaybackSwitchStateRing(capacity: 4)
        _ = leftRing.arm(context: context())
        leftRing.record(sample(at: 0))
        _ = leftRing.beginSwitch(kind: .presentation, targetPresentation: .portal, at: 10)
        leftRing.record(sample(at: 20))
        leftRing.record(sample(at: 30, tech: "technical-new", renderer: 200, graph: 1, displayed: 1))
        leftRing.record(sample(at: 40, tech: "technical-new", renderer: 200, graph: 1, displayed: 2))
        let left = try XCTUnwrap(PlaybackSwitchStateAnalysis.derive(from: leftRing.snapshot()).switches.first)
        XCTAssertTrue(left.isLeftCensored && !left.isRightCensored)

        let rightRing = PlaybackSwitchStateRing(capacity: 4)
        _ = rightRing.arm(context: context())
        rightRing.record(sample(at: 0))
        _ = rightRing.beginSwitch(kind: .presentation, targetPresentation: .portal, at: 10)
        rightRing.record(sample(at: 20))
        let right = try XCTUnwrap(PlaybackSwitchStateAnalysis.derive(from: rightRing.snapshot()).switches.first)
        XCTAssertTrue(!right.isLeftCensored && right.isRightCensored)
    }

    private func context(settled: PlaybackPresentation = .window) -> PlaybackSwitchTraceContext {
        .init(logicalSessionID: "logical-session", settledPresentation: settled, targetPresentation: nil)
    }

    private func sample(at time: UInt64, tech: String = "technical-old", renderer: UInt64 = 100, graph: UInt64 = 9, displayed: UInt64 = 0, rate: Float = 1) -> PlaybackSwitchRendererSample {
        .init(
            monotonicNanoseconds: time, trigger: .periodic, technicalSessionID: tech, rendererIdentity: renderer, graphRevision: graph, lifecycle: .playing,
            acceptedInputCount: time, displayedFrameObservationCount: displayed, requestedRate: 1, actualTimebaseRate: rate, effectiveTimebaseRate: rate, streamEpoch: 1, flushCount: 0
        )
    }
}
#endif
