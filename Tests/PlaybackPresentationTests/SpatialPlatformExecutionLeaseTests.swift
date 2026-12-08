import Foundation
@testable import Playback
import Testing

@MainActor
private final class ControlledSuspension {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { self.continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

@MainActor
@Suite("Spatial platform execution lease")
struct SpatialPlatformExecutionLeaseTests {
    @Test("serialized lane orders stale completion before replacement and reuses already-open spaces")
    func serializedLaneOrderingAndRetryReuse() async {
        let lane1 = SpatialPlatformSerializedActionLane()
        let s1 = ControlledSuspension()
        var aLive = true; var actions: [String] = []
        let tA = Task { @MainActor in
            let res: Bool? = await lane1.perform(isLive: { aLive }, operation: {
                actions.append("A-system-started"); await s1.wait(); actions.append("A-system-returned"); return true
            })
            if res != nil { actions.append("A-post-invalidation") }
        }
        while !s1.isWaiting { await Task.yield() }
        aLive = false
        let tB = Task { @MainActor in
            _ = await lane1.perform(isLive: { true }, operation: {
                actions.append(contentsOf: ["B-open-window", "B-mixed-immersion", "B-dismiss-immersive"])
            })
        }
        await Task.yield()
        #expect(actions == ["A-system-started"])
        s1.resume(); await tA.value; await tB.value
        #expect(actions == ["A-system-started", "A-system-returned", "B-open-window", "B-mixed-immersion", "B-dismiss-immersive"])

        let lane2 = SpatialPlatformSerializedActionLane()
        let s2 = ControlledSuspension()
        var firstLive = true; var open = false; var openCount = 0; var dismissCount = 0
        var prov = SpatialPlatformImmersiveRequestProvenanceRegistry()
        let rid = UUID()
        let t1 = Task { @MainActor in
            _ = await lane2.perform(isLive: { firstLive }, operation: {
                openCount += 1; await s2.wait(); open = true; prov.recordOpenedSpace(for: rid)
            })
        }
        while !s2.isWaiting { await Task.yield() }
        firstLive = false
        let t2 = Task { @MainActor in
            _ = await lane2.perform(isLive: { true }, operation: {
                if !open { openCount += 1; open = true; prov.recordOpenedSpace(for: rid) }
            })
        }
        s2.resume(); await t1.value; await t2.value
        #expect(open && openCount == 1 && prov.provenance(for: rid, observingOpenSpace: open) == .openedByRequest)
        _ = await lane2.perform(isLive: { true }, operation: { dismissCount += 1; open = false })
        #expect(openCount == 1 && dismissCount == 1 && !open)
        prov.clear(requestID: rid)
        #expect(prov.provenance(for: rid, observingOpenSpace: false) == nil)
    }

    @Test("provenance registry and immersive space open-wait outcomes")
    func provenanceAndOpenWaitOutcomes() {
        var prov = SpatialPlatformImmersiveRequestProvenanceRegistry()
        let preexisting = UUID()
        #expect(prov.provenance(for: preexisting, observingOpenSpace: true) != .openedByRequest)
        prov.recordOpenedSpace(for: preexisting); prov.retainOnly(requestID: UUID())
        #expect(prov.provenance(for: preexisting, observingOpenSpace: false) == nil)
        prov.clear(requestID: preexisting); #expect(prov.provenance(for: UUID(), observingOpenSpace: false) == nil)

        var obs1 = SpatialPlatformImmersiveSpaceObservation()
        let b1 = obs1.revision; #expect(obs1.openWaitOutcome(after: b1) == .pending)
        obs1.record(.open); #expect(obs1.openWaitOutcome(after: b1) == .confirmed)
        obs1.record(.closed); #expect(obs1.openWaitOutcome(after: b1) == .revoked)
        let b2 = obs1.revision; #expect(obs1.openWaitOutcome(after: b2) == .pending)
    }
}
