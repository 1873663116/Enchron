import GameStreaming
import XCTest

nonisolated final class StreamScrollAccumulatorTests: XCTestCase {
    func testScrollAccumulationDirectionsWholeAndCancellation() {
        var pos = StreamScrollAccumulator()
        XCTAssertEqual([0.5, 0.25, 0.5, 0.5, 0.25].map { pos.clicks(for: $0) }, [0, 0, 1, 0, 1])
        var neg = StreamScrollAccumulator()
        XCTAssertEqual([-0.75, -0.75, -0.5].map { neg.clicks(for: $0) }, [0, -1, -1])
        var whole = StreamScrollAccumulator()
        XCTAssertEqual([3.0, -2.0].map { whole.clicks(for: $0) }, [3, -2])
        var cancel = StreamScrollAccumulator()
        XCTAssertEqual([0.75, -0.75, 1.0].map { cancel.clicks(for: $0) }, [0, 0, 1])
    }
}
