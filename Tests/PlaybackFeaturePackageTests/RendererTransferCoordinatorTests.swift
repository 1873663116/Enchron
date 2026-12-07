import AVFoundation
import CoreMedia
import Foundation
import Testing

@testable import Playback

@MainActor
struct RendererTransferCoordinatorTests {
    @Test("successful handoff changes ownership only after cutover")
    func successfulHandoffOrdering() async throws {
        let coordinator = RendererTransferCoordinator()
        let source = try await Self.openedDriver("handoff-source")
        let replacement = try await Self.openedDriver("handoff-replacement")
        defer { [source.url, replacement.url].forEach { try? FileManager.default.removeItem(at: $0) } }
        let key = RendererTransferCoordinator.TransferKey(generation: 7, logicalSessionID: "logical", sourceTechnicalSessionID: source.resource.sessionID)
        try coordinator.installActive(source.resource)
        #expect(coordinator.claimConsumer(presentation: .portal, entityID: "source-entity") == .granted(discarded: nil))
        #expect(coordinator.recordRendererTargetBinding(revision: 4, currentRevision: 4, entityID: "source-entity") != nil)
        try coordinator.beginTransfer(key: key, mode: .technicalSession)
        try coordinator.finishTechnicalSessionPreparation(key: key, replacement: .init(resource: replacement.resource, speed: .default, selectedAudioTrackID: "1",
            selectedSubtitleTrackID: "subtitle"))
        var cutoverObs: [RendererTransferCoordinator.Phase] = []

        let activation = try coordinator.activateTechnicalSession(
            key: key, cutoverTime: CMTime(seconds: 12, preferredTimescale: 600), endedContinuity: nil,
            sourcePresentation: .portal, naturalEndNotificationWasPublished: false,
            beforeCutover: {
                cutoverObs.append(coordinator.phase)
                #expect(coordinator.activeDriver === source.driver && coordinator.activeRenderer === source.resource.renderer && coordinator.consumerSnapshot.presentation == .portal)
            }
        )
        #expect(cutoverObs == [.prepared] && coordinator.phase == .cutover && coordinator.activeDriver === replacement.driver && coordinator.activeRenderer === replacement.resource.renderer)
        #expect(coordinator.consumerSnapshot.presentation == nil && coordinator.consumerSnapshot.entityID == nil && coordinator.consumerSnapshot.boundVideoComponentRevision == nil)
        #expect(activation.activeResource.driver === replacement.driver && coordinator.completeCutover(activation.token) && coordinator.phase == .settled)
        #expect(await coordinator.retireDepartingAfterSceneDisappearance() == .technicalSession && coordinator.phase == .active)
        await coordinator.beginClose()?.value
    }

    @Test("replacement cancel, stale graph callback, repeated close, and double-ownership guards")
    func transferSafetyAndCleanupGuards() async throws {
        let c1 = RendererTransferCoordinator()
        let s1 = try await Self.openedDriver("failure-source")
        let r1 = try await Self.openedDriver("failure-replacement")
        defer { [s1.url, r1.url].forEach { try? FileManager.default.removeItem(at: $0) } }
        let k1 = RendererTransferCoordinator.TransferKey(generation: 2, logicalSessionID: "logical", sourceTechnicalSessionID: s1.resource.sessionID)
        try c1.installActive(s1.resource)
        try c1.beginTransfer(key: k1, mode: .technicalSession)
        try c1.finishTechnicalSessionPreparation(key: k1, replacement: .init(resource: r1.resource, speed: .default, selectedAudioTrackID: nil, selectedSubtitleTrackID: nil))
        #expect(await c1.cancelPreparedTransfer() && c1.phase == .active && c1.activeDriver === s1.driver && c1.activeRenderer === s1.resource.renderer)
        await c1.beginClose()?.value

        let c2 = RendererTransferCoordinator()
        let s2 = try await Self.openedDriver("stale-source")
        defer { try? FileManager.default.removeItem(at: s2.url) }
        let curK = RendererTransferCoordinator.TransferKey(generation: 11, logicalSessionID: "logical", sourceTechnicalSessionID: s2.resource.sessionID)
        let staleK = RendererTransferCoordinator.TransferKey(generation: 10, logicalSessionID: "logical", sourceTechnicalSessionID: s2.resource.sessionID)
        try c2.installActive(s2.resource)
        try c2.beginTransfer(key: curK, mode: .rendererGraph)
        try c2.finishRendererGraphPreparation(key: curK)
        let repGraph = try await s2.driver.replaceVideoRendererGraph()
        #expect(throws: RendererTransferCoordinator.TransferError.staleTransfer) {
            try c2.activateRendererGraph(
                key: staleK, replacement: repGraph, cutoverTime: .zero, endedContinuity: nil,
                sourcePresentation: .window, naturalEndNotificationWasPublished: false, beforeCutover: {}
            )
        }
        #expect(c2.phase == .prepared && c2.activeDriver === s2.driver && c2.activeRenderer === s2.resource.renderer)
        let firstCancel = await c2.cancelPreparedTransfer()
        let secondCancel = await c2.cancelPreparedTransfer()
        #expect(firstCancel && c2.activeRenderer === repGraph.renderer && !secondCancel)
        await c2.beginClose()?.value

        let c3 = RendererTransferCoordinator()
        let s3 = try await Self.openedDriver("cleanup-source")
        defer { try? FileManager.default.removeItem(at: s3.url) }
        try c3.installActive(s3.resource)
        let close1 = c3.beginClose(); let close2 = c3.beginClose()
        #expect(c3.phase == .closing)
        await close1?.value; await close2?.value
        #expect(c3.phase == .empty && c3.activeDriver == nil && c3.activeRenderer == nil && c3.beginClose() == nil)

        let c4 = RendererTransferCoordinator()
        let s4 = try await Self.openedDriver("single-owner")
        defer { try? FileManager.default.removeItem(at: s4.url) }
        let k4 = RendererTransferCoordinator.TransferKey(generation: 3, logicalSessionID: "logical", sourceTechnicalSessionID: s4.resource.sessionID)
        try c4.installActive(s4.resource)
        try c4.beginTransfer(key: k4, mode: .technicalSession)
        #expect(throws: RendererTransferCoordinator.TransferError.staleTransfer) {
            try c4.finishTechnicalSessionPreparation(key: k4, replacement: .init(resource: s4.resource, speed: .default, selectedAudioTrackID: nil, selectedSubtitleTrackID: nil))
        }
        #expect(c4.phase == .preparing && c4.activeDriver === s4.driver)
        let cancelled = await c4.cancelPreparedTransfer()
        #expect(cancelled)
        await c4.beginClose()?.value
    }

    @Test("cancelling a prepared renderer graph transfer restarts video delivery")
    func cancelledRendererGraphTransferRestartsDelivery() async throws {
        let c = RendererTransferCoordinator()
        let s = try await Self.openedDriver("cancel-delivery")
        defer { try? FileManager.default.removeItem(at: s.url) }
        let k = RendererTransferCoordinator.TransferKey(generation: 4, logicalSessionID: "logical", sourceTechnicalSessionID: s.resource.sessionID)
        try c.installActive(s.resource)
        try c.beginTransfer(key: k, mode: .rendererGraph)
        try c.finishRendererGraphPreparation(key: k)
        _ = try await c.replaceActiveVideoRendererGraph()
        #expect(c.phase == .prepared && c.videoDeliveryRecoveryCount == 0)
        #expect(await c.cancelPreparedTransfer() && c.phase == .active && c.transferIsInFlight == false)
        #expect(c.videoDeliveryRecoveryCount == 1 && c.activeDriver === s.driver)
        await c.beginClose()?.value
    }

    @Test("abandoning an installed renderer graph restarts video delivery")
    func abandonedInstalledRendererGraphRestartsDelivery() async throws {
        let c = RendererTransferCoordinator()
        let s = try await Self.openedDriver("abandon-delivery")
        defer { try? FileManager.default.removeItem(at: s.url) }
        let k = RendererTransferCoordinator.TransferKey(generation: 5, logicalSessionID: "logical", sourceTechnicalSessionID: s.resource.sessionID)
        try c.installActive(s.resource)
        try c.beginTransfer(key: k, mode: .rendererGraph)
        try c.finishRendererGraphPreparation(key: k)
        let replacement = try await c.replaceActiveVideoRendererGraph()
        #expect(await c.abandonInstalledRendererGraph(key: k, replacement: replacement))
        #expect(c.phase == .active && c.activeRenderer === replacement.renderer && c.transferIsInFlight == false)
        #expect(c.videoDeliveryRecoveryCount == 1)
        await c.beginClose()?.value
    }

    @Test("recovering an aborted cutover retires the departing graph and restarts delivery")
    func abortedCutoverRecoveryRestartsDelivery() async throws {
        let c = RendererTransferCoordinator()
        let s = try await Self.openedDriver("cutover-recovery")
        defer { try? FileManager.default.removeItem(at: s.url) }
        let k = RendererTransferCoordinator.TransferKey(generation: 6, logicalSessionID: "logical", sourceTechnicalSessionID: s.resource.sessionID)
        try c.installActive(s.resource)
        try c.beginTransfer(key: k, mode: .rendererGraph)
        try c.finishRendererGraphPreparation(key: k)
        let replacement = try await c.replaceActiveVideoRendererGraph()
        let activation = try c.activateRendererGraph(
            key: k, replacement: replacement, cutoverTime: CMTime(seconds: 3, preferredTimescale: 600), endedContinuity: nil,
            sourcePresentation: .window, naturalEndNotificationWasPublished: false, beforeCutover: {}
        )
        let pendingSnapshot = c.cutoverSnapshot(generation: 6, logicalSessionID: "logical", activeTechnicalSessionID: s.resource.sessionID)
        #expect(c.phase == .cutover && c.transferIsInFlight && pendingSnapshot?.delivery == .pending(activation.continuity))
        #expect(await c.recoverAbortedCutover())
        #expect(c.phase == .active && c.transferIsInFlight == false && c.activeRenderer === replacement.renderer)
        #expect(c.videoDeliveryRecoveryCount == 1 && c.cutoverIsCurrent(activation.token, generation: 6, logicalSessionID: "logical", activeTechnicalSessionID: s.resource.sessionID) == false)
        #expect(await c.recoverAbortedCutover() == false)
        await c.beginClose()?.value
    }

    private struct OpenedDriver {
        let driver: PlaybackMediaSessionDriver
        let resource: PlaybackMediaSessionDriver.SessionResource
        let url: URL
    }

    private static func openedDriver(_ name: String) async throws -> OpenedDriver {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name)-\(UUID().uuidString)").appendingPathExtension("wav")
        try makePCMWaveData(sampleCount: 800).write(to: url, options: .atomic)
        let driver = PlaybackMediaSessionDriver()
        let result = try await driver.open(.init(url: url, startsPaused: true))
        return OpenedDriver(driver: driver, resource: result.resource, url: url)
    }
}
