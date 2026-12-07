import GameStreaming
import XCTest

nonisolated final class StreamAddressPlanTests: XCTestCase {
    func testAddressPlanOrderingAndWakeOnLanMagicPacket() {
        let local = HostAddress(host: "192.168.1.20")
        let primary = HostAddress(host: "10.0.0.20")
        let alternate = HostAddress(host: "enchron-host.local")
        let external = HostAddress(host: "203.0.113.7")
        XCTAssertEqual(StreamAddressPlan.candidates(primary: primary, local: local, alternates: nil, external: nil), [local, primary])
        XCTAssertEqual(StreamAddressPlan.candidates(primary: primary, local: local, alternates: [alternate], external: external), [local, primary, alternate, external])
        XCTAssertEqual(StreamAddressPlan.candidates(primary: local, local: local, alternates: [primary, local], external: primary), [local, primary])

        let packet = StreamWakeOnLan.magicPacket(mac: "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(packet?.count, 102)
        let bytes = [UInt8](packet ?? Data())
        XCTAssertEqual(Array(bytes.prefix(6)), [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        let mac: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        for idx in 0..<16 { XCTAssertEqual(Array(bytes[(6 + idx * 6)..<(12 + idx * 6)]), mac) }
        XCTAssertEqual(StreamWakeOnLan.magicPacket(mac: "aa-bb-cc-dd-ee-ff"), packet)
        for bad in ["", "AA:BB:CC", "ZZ:BB:CC:DD:EE:FF"] { XCTAssertNil(StreamWakeOnLan.magicPacket(mac: bad)) }
    }
}
