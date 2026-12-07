import GameStreaming
import XCTest

nonisolated final class StreamGamepadMappingTests: XCTestCase {
    private static let wireFlags: [(StreamGamepadButton, Int32)] = [
        (.a, 0x1000), (.b, 0x2000), (.x, 0x4000), (.y, 0x8000),
        (.dpadUp, 0x0001), (.dpadDown, 0x0002), (.dpadLeft, 0x0004), (.dpadRight, 0x0008),
        (.leftShoulder, 0x0100), (.rightShoulder, 0x0200), (.menu, 0x0010), (.options, 0x0020),
        (.leftThumbstickButton, 0x0040), (.rightThumbstickButton, 0x0080), (.special, 0x0400)
    ]

    func testButtonFlagsSwapAxesAndEmulatedCombos() {
        for (button, flag) in Self.wireFlags {
            XCTAssertEqual(StreamGamepadMapping.buttonFlags([button], swapABXYButtons: false), flag)
        }
        let swapped: [StreamGamepadButton: Int32] = [.a: 0x2000, .b: 0x1000, .x: 0x8000, .y: 0x4000]
        for (button, flag) in Self.wireFlags {
            XCTAssertEqual(StreamGamepadMapping.buttonFlags([button], swapABXYButtons: true), swapped[button] ?? flag)
        }
        XCTAssertEqual(StreamGamepadMapping.buttonFlags([.a, .y, .dpadUp, .menu], swapABXYButtons: false), 0x1000 | 0x8000 | 0x0001 | 0x0010)
        XCTAssertEqual(StreamGamepadMapping.buttonFlags([], swapABXYButtons: false), 0)
        XCTAssertEqual(StreamGamepadMapping.buttonFlags([], swapABXYButtons: true), 0)

        XCTAssertEqual([StreamGamepadMapping.axisValue(1), StreamGamepadMapping.axisValue(-1), StreamGamepadMapping.axisValue(0)], [32_766, -32_766, 0])
        XCTAssertEqual([StreamGamepadMapping.triggerByte(1), StreamGamepadMapping.triggerByte(0.5), StreamGamepadMapping.triggerByte(0)], [255, 127, 0])

        XCTAssertEqual(StreamGamepadMapping.combinedButtons([.menu, .leftShoulder], hasPhysicalOptions: false, hasPhysicalHome: false), [.options])
        XCTAssertEqual(StreamGamepadMapping.combinedButtons([.menu, .rightShoulder], hasPhysicalOptions: false, hasPhysicalHome: false), [.special])
        XCTAssertEqual(StreamGamepadMapping.combinedButtons([.menu, .options], hasPhysicalOptions: true, hasPhysicalHome: false), [.special])
        let held: Set<StreamGamepadButton> = [.menu, .options, .leftShoulder, .rightShoulder]
        XCTAssertEqual(StreamGamepadMapping.combinedButtons(held, hasPhysicalOptions: true, hasPhysicalHome: true), held)
        XCTAssertEqual(StreamGamepadMapping.combinedButtons([.menu], hasPhysicalOptions: false, hasPhysicalHome: false), [.menu])
    }
}
