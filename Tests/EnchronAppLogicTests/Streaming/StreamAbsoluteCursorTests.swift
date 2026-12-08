import GameStreaming
import XCTest

nonisolated final class StreamAbsoluteCursorTests: XCTestCase {
    func testCursorOriginMotionAccumulationClampingResetAndEmptyPicture() {
        var cursor = StreamAbsoluteCursor()
        XCTAssertNil(cursor.position(rawDeltaX: 0, rawDeltaY: 0, width: 1920, height: 1080))
        let moved = cursor.position(rawDeltaX: 1.25, rawDeltaY: 0, width: 1920, height: 1080)
        XCTAssertEqual(moved?.x ?? 0, 0.5 + 1.0 / 1920, accuracy: 0.000_001)
        XCTAssertEqual(moved?.y ?? 0, 0.5, accuracy: 0.000_001)

        var down = StreamAbsoluteCursor()
        XCTAssertEqual(down.position(rawDeltaX: 0, rawDeltaY: 135, width: 1920, height: 1080)?.y ?? 0, 0.6, accuracy: 0.01)

        var sub = StreamAbsoluteCursor()
        XCTAssertNil(sub.position(rawDeltaX: 0.7, rawDeltaY: 0, width: 1920, height: 1080))
        XCTAssertEqual(sub.position(rawDeltaX: 0.7, rawDeltaY: 0, width: 1920, height: 1080)?.x ?? 0, 0.5 + 1.0 / 1920, accuracy: 0.000_001)

        var clamped = StreamAbsoluteCursor()
        let right = clamped.position(rawDeltaX: 1_000_000, rawDeltaY: 1_000_000, width: 1920, height: 1080)
        XCTAssertEqual([right?.x, right?.y], [1, 1])
        let left = clamped.position(rawDeltaX: -2_000_000, rawDeltaY: -2_000_000, width: 1920, height: 1080)
        XCTAssertEqual([left?.x, left?.y], [0, 0])

        clamped.reset()
        XCTAssertNil(clamped.position(rawDeltaX: 0, rawDeltaY: 0, width: 1920, height: 1080))
        XCTAssertEqual(clamped.position(rawDeltaX: 1.25, rawDeltaY: 0, width: 1920, height: 1080)?.x ?? 0, 0.5 + 1.0 / 1920, accuracy: 0.000_001)
        XCTAssertNil(clamped.position(rawDeltaX: 100, rawDeltaY: 100, width: 0, height: 0))
    }
}
