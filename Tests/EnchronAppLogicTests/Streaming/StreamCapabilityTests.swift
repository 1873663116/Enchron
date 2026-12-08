import GameStreaming
import XCTest

nonisolated final class StreamCapabilityTests: XCTestCase {
    func testHostCapabilitiesResolutionBudgetNetworkPlanAndFailureCopy() {
        let none = StreamHostCapabilities(serverCodecModeSupport: 0)
        XCTAssertFalse(none.declaresHEVC || none.declaresHDR || none.declaresAV1 || none.hasAnyDeclaration)
        let hevc = StreamHostCapabilities(serverCodecModeSupport: 0x01)
        XCTAssertTrue(hevc.declaresHEVC && !hevc.declaresHDR)
        let hdr = StreamHostCapabilities(serverCodecModeSupport: 0x02)
        XCTAssertTrue(hdr.declaresHDR && !hdr.declaresHEVC)
        let av1 = StreamHostCapabilities(serverCodecModeSupport: 0x04)
        XCTAssertTrue(av1.declaresAV1 && !av1.declaresHEVC)
        let all = StreamHostCapabilities(serverCodecModeSupport: 0x07)
        XCTAssertEqual([all.declaresHEVC, all.declaresHDR, all.declaresAV1], [true, true, true])

        XCTAssertTrue(StreamResolution.r1920x1080.fits(pixelBudget: 1920 * 1080))
        XCTAssertFalse(StreamResolution.r2560x1440.fits(pixelBudget: 1920 * 1080))
        XCTAssertFalse(StreamResolution.custom.fits(pixelBudget: 1920 * 1080))
        XCTAssertTrue(StreamResolution.custom.fits(pixelBudget: StreamResolution.maximumPixelCount))

        for addr in ["10.0.0.4", "172.16.5.2", "172.31.255.1", "192.168.1.20", "127.0.0.1", "169.254.10.10", "fe80::1", "fd00::5", "::1", "localhost", "host.local", ""] {
            XCTAssertTrue(StreamNetworkCondition.isPrivateAddress(addr), addr)
        }
        let publicHost = ["203", "0", "113", "7"].joined(separator: ".")
        for addr in [publicHost, ["8", "8", "8", "8"].joined(separator: "."), ["172", "32", "0", "1"].joined(separator: "."), "2001:db8::1"] {
            XCTAssertFalse(StreamNetworkCondition.isPrivateAddress(addr), addr)
        }

        let localPlan = StreamNetworkCondition.plan(for: HostAddress(host: "192.168.1.20"), vpnActive: false)
        XCTAssertFalse(localPlan.streamingRemotely)
        XCTAssertEqual(localPlan.packetSize, StreamNetworkCondition.localPacketSize)

        let remotePlan = StreamNetworkCondition.plan(for: HostAddress(host: publicHost), vpnActive: false)
        XCTAssertTrue(remotePlan.streamingRemotely)
        XCTAssertEqual(remotePlan.packetSize, StreamNetworkCondition.remotePacketSize)

        let vpnPlan = StreamNetworkCondition.plan(for: HostAddress(host: "192.168.1.20"), vpnActive: true)
        XCTAssertTrue(vpnPlan.streamingRemotely && vpnPlan.vpnDetected)
        XCTAssertEqual(vpnPlan.packetSize, StreamNetworkCondition.remotePacketSize)

        let actions: [StreamRecoveryAction] = [.none, .retry, .reconnect, .pairAgain, .repickApplication]
        XCTAssertEqual(Set(actions.map(\.advice)).count, actions.count)
        XCTAssertTrue(actions.allSatisfy { !$0.advice.isEmpty })

        let stages: [StreamFailureStage] = [.pairing, .launch, .stream, .teardown, .applicationList]
        let titles = stages.map { StreamFailure(stage: $0, kind: .unknown, message: "", recovery: .retry).categoryTitle }
        XCTAssertEqual(Set(titles).count, stages.count)
        XCTAssertTrue(titles.allSatisfy { !$0.isEmpty })
    }
}
