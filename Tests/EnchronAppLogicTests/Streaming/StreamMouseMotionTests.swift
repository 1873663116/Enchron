import Foundation
@testable import GameStreaming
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

    func testPendingVideoRingBufferCorrectnessAndThroughput() {
        var ring = PendingVideoRingBuffer<Int>(minimumCapacity: 4)
        XCTAssertTrue(ring.isEmpty)
        XCTAssertNil(ring.first)

        for value in 1...3 { ring.append(value) }
        XCTAssertEqual(ring.count, 3)
        XCTAssertEqual(ring.first, 1)
        XCTAssertEqual(ring.popFirst(), 1)
        XCTAssertEqual(ring.popFirst(), 2)

        for value in 4...20 { ring.append(value) }
        XCTAssertEqual(ring.count, 18)
        XCTAssertEqual(ring.first, 3)

        ring.removeFirst(16)
        XCTAssertEqual(ring.count, 2)
        XCTAssertEqual(ring.first, 19)
        XCTAssertEqual(ring.removeMatching { $0 == 20 }, 20)
        XCTAssertEqual(ring.count, 1)
        XCTAssertEqual(ring.removeMatching { $0 == 19 }, 19)
        XCTAssertTrue(ring.isEmpty)

        ring.append(100)
        ring.append(200)
        ring.removeAll()
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.count, 0)
        XCTAssertNil(ring.first)

        let started = DispatchTime.now().uptimeNanoseconds
        var checksum = 0
        for index in 0..<200_000 {
            ring.append(index)
            if ring.count > 8 {
                ring.removeFirst(ring.count - 2)
            }
            if let head = ring.popFirst() {
                checksum &+= head
            }
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000
        XCTAssertTrue(ring.isEmpty)
        XCTAssertNotEqual(checksum, 0)
        XCTAssertLessThan(elapsedMs, 500)
    }

    func testHostStoreInMemoryCacheAndDirtyOnlyPersistence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-store-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("streaming-hosts.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = HostStore(fileURL: fileURL)
        XCTAssertEqual(store.load(), [])
        XCTAssertEqual(store.diskWriteCount, 0)

        let initial = StoredHost(
            id: "host-1",
            name: "Gaming PC",
            address: HostAddress(host: "192.168.1.50", portBase: HostAddress.defaultPortBase),
            serverCert: nil,
            preferredAppID: nil,
            hiddenAppIDs: nil,
            hasPairingRecord: true,
            nameIsUserProvided: false,
            alternateAddresses: nil,
            localAddress: HostAddress(host: "192.168.1.50", portBase: HostAddress.defaultPortBase),
            externalAddress: nil,
            macAddress: "AA:BB:CC:DD:EE:FF",
            lastReachability: .online,
            lastRemoteState: "SUNSHINE_SERVER_FREE",
            lastCurrentGame: "0",
            lastSeenAt: nil,
            serverCodecModeSupport: 1
        )
        let afterUpsert = store.upsert(initial)
        XCTAssertEqual(afterUpsert, [initial])
        store.flush()
        XCTAssertEqual(store.diskWriteCount, 1)

        for _ in 0..<50 {
            XCTAssertEqual(store.load(), [initial])
        }
        _ = store.upsert(initial)
        _ = store.update(id: initial.id) { record in
            record.lastReachability = .online
        }
        store.save([initial])
        store.flush()
        XCTAssertEqual(store.diskWriteCount, 1)

        let reloadedBeforeMutation = HostStore(fileURL: fileURL).load()
        XCTAssertEqual(reloadedBeforeMutation, [initial])

        let afterMutation = store.update(id: initial.id) { record in
            record.lastReachability = .offline
        }
        XCTAssertEqual(afterMutation.first?.lastReachability, .offline)
        store.flush()
        XCTAssertEqual(store.diskWriteCount, 2)

        let reloadedAfterMutation = HostStore(fileURL: fileURL).load()
        XCTAssertEqual(reloadedAfterMutation.first?.lastReachability, .offline)

        _ = store.remove(id: initial.id)
        store.flush()
        XCTAssertEqual(store.diskWriteCount, 3)

        _ = store.remove(id: initial.id)
        store.flush()
        XCTAssertEqual(store.diskWriteCount, 3)
        XCTAssertEqual(HostStore(fileURL: fileURL).load(), [])
    }
}
