import GameStreaming
import XCTest

nonisolated final class StreamMouseMotionTests: XCTestCase {
    func testDirectionAccumulationRemainderAndZero() {
        var right = StreamMouseMotion()
        let r = right.screenDelta(rawX: 25, rawY: 0)
        XCTAssertEqual([r.x, r.y], [20, 0])
        var down = StreamMouseMotion()
        let d = down.screenDelta(rawX: 0, rawY: 25)
        XCTAssertEqual([d.x, d.y], [0, -20])

        var sub = StreamMouseMotion()
        XCTAssertEqual([sub.screenDelta(rawX: 0.5, rawY: 0).x, sub.screenDelta(rawX: 0.5, rawY: 0).x, sub.screenDelta(rawX: 0.5, rawY: 0).x], [0, 0, 1])

        var rem = StreamMouseMotion()
        XCTAssertEqual([rem.screenDelta(rawX: 0, rawY: 10).y, rem.screenDelta(rawX: 0, rawY: 10).y, rem.screenDelta(rawX: 0, rawY: 1).y, rem.screenDelta(rawX: 0, rawY: 4).y], [-8, -8, 0, -4])

        var zero = StreamMouseMotion()
        let z = zero.screenDelta(rawX: 0, rawY: 0)
        XCTAssertEqual([z.x, z.y], [0, 0])
    }
}
