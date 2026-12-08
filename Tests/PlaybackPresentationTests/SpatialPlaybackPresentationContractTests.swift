import Foundation
import Testing
@testable import Playback

@MainActor
private enum PresentationContract {
    static let playing = SpatialPlaybackTransitionContext(mediaSessionID: "domain-playing-session", wasPlaying: true)
    static let paused = SpatialPlaybackTransitionContext(mediaSessionID: "domain-paused-session", wasPlaying: false)

    static func pendingRequest(_ model: PlaybackPresentationModel) throws -> SpatialPlatformEffectRequest {
        try #require(model.pendingSpatialPlatformEffect)
    }

    @discardableResult
    static func complete(_ model: PlaybackPresentationModel, executionID: UUID = UUID(), outcome: SpatialPlatformEffectOutcome = .succeeded) throws -> SpatialPlatformEffectResolution {
        let req = try pendingRequest(model)
        #expect(model.claimSpatialPlatformEffect(req.id, executionID: executionID) && !model.claimSpatialPlatformEffect(req.id, executionID: UUID()))
        return model.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: req.id, executionID: executionID, mediaSessionID: req.playbackTransportPlan?.mediaSessionID, outcome: outcome)))
    }
}

@MainActor
struct SpatialPlaybackPresentationContractTests {
    @Test("presentation availability, docked placement defaults, capability abandonment, and stop cleanup replacement")
    func availabilityDefaultsAbandonmentAndStopReplacement() throws {
        #expect(PlaybackPresentationAvailability.presentation(afterApplying: .init(projection: .equirectangular360, stereoLayout: .mono)) == .portal)
        #expect(PlaybackPresentation.portal.enterImmersiveTarget == .panorama && PlaybackPresentation.window.enterImmersiveTarget == .docked)
        #expect(PlaybackPresentation.docked.exitImmersiveTarget == .window && PlaybackPresentation.panorama.exitImmersiveTarget == .portal)
        #expect(PlaybackDockedPlacementLimits.fallback.defaultDistance == 12 && PlaybackDockedPlacement().distanceMeters == 12)
        #expect(PlaybackDockedPlacementLimits.screenHeightStep == 0.25 && PlaybackDockedPlacementLimits.distanceStep == 0.5 && PlaybackDockedPlacementLimits.elevationStep == 5.0)

        let m1 = PlaybackPresentationModel()
        try m1.requestEnvironmentPreview(environment: .ocean, effect: .light)
        let r1 = try PresentationContract.pendingRequest(m1)
        let execA = UUID(); let execB = UUID()
        #expect(m1.claimSpatialPlatformEffect(r1.id, executionID: execA))
        #expect(m1.receiveSpatialPlatformResult(.effectExecutionAbandoned(requestID: r1.id, executionID: execA)) == .platformFactRecorded && m1.pendingSpatialPlatformEffect?.id == r1.id)
        #expect(m1.claimSpatialPlatformEffect(r1.id, executionID: execB))
        #expect(m1.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: r1.id, executionID: execA, outcome: .succeeded))) == .ignored && m1.pendingSpatialPlatformEffect?.id == r1.id)
        #expect(m1.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: r1.id, executionID: execB, outcome: .succeeded))) == .effectCompleted)

        let m2 = PlaybackPresentationModel(); m2.prepareColdPlaybackLaunch(for: .panoramic)
        _ = try m2.requestPresentation(.panorama, playbackContext: PresentationContract.playing)
        let r2 = try PresentationContract.pendingRequest(m2); let exec2 = UUID()
        #expect(m2.claimSpatialPlatformEffect(r2.id, executionID: exec2))
        m2.requestStoppedPlaybackCleanup()
        let clean2 = try PresentationContract.pendingRequest(m2)
        #expect(clean2.id != r2.id && !m2.isSpatialPlatformEffectCurrent(r2.id, executionID: exec2))
        #expect(m2.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: r2.id, executionID: exec2, mediaSessionID: r2.playbackTransportPlan?.mediaSessionID,
            outcome: .succeeded))) == .ignored)
        #expect(try PresentationContract.complete(m2) == .effectCompleted)
    }

    @Test("full presentation lifecycle covers Docking rollback, Quiet Room, active Environment survival, Panorama, preview, Card, and collapse")
    func fullSpatialPresentationLifecycleContracts() throws {
        let suite = "SpatialPlaybackPresentationContractTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = PlaybackPresentationModel(environmentDefaults: defaults)
        #expect(m.environmentContext == .none && m.currentEnvironmentEffect == .inactiveFallback && m.currentEnvironmentEffect == .light)

        let reqDock = try m.requestPresentation(.docked, environment: .quietRoom, effect: .dark, playbackContext: PresentationContract.playing)
        #expect(reqDock.targetEnvironment.environment == .quietRoom && reqDock.targetEnvironment.effect == nil)
        let firstReq = try PresentationContract.pendingRequest(m)
        #expect(firstReq.effect == .enterImmersivePlayback(.flat) && firstReq.playbackTransportPlan?.beforeEffect == nil
            && firstReq.playbackTransportPlan?.afterSuccess == .resume(mediaSessionID: PresentationContract.playing.mediaSessionID) && firstReq.playbackTransportPlan?.afterFailure == nil)
        #expect(throws: PlaybackPresentationTransitionError.transitionInFlight) { _ = try m.requestPresentation(.panorama, playbackContext: PresentationContract.playing) }
        #expect(try PresentationContract.complete(m, outcome: .failed(.spatialPlaybackSurfaceUnavailable)) == .presentationRolledBack(.spatialPlaybackSurfaceUnavailable))
        #expect(m.presentation == .window && m.environmentContext == .none && m.transition == nil && m.pendingSpatialPlatformEffect == nil)

        let qm = PlaybackPresentationModel()
        _ = try qm.requestPresentation(.docked, environment: .quietRoom, effect: .dark, playbackContext: PresentationContract.playing)
        try PresentationContract.complete(qm)
        _ = try qm.requestPresentation(.window, playbackContext: PresentationContract.playing)
        #expect(try PresentationContract.pendingRequest(qm).effect == .exitImmersivePlayback(.flat, keepsEnvironmentOpen: false))
        try PresentationContract.complete(qm)
        #expect(qm.presentation == .window && qm.environmentContext == .none)
        _ = try qm.requestPresentation(.docked, environment: .quietRoom, effect: .light, playbackContext: PresentationContract.playing)
        try PresentationContract.complete(qm)
        qm.requestStoppedPlaybackCleanup()
        #expect(try PresentationContract.pendingRequest(qm).effect == .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: false))
        try PresentationContract.complete(qm)
        #expect(qm.environmentContext == .none)

        let ocean = EnvironmentContext.active(environment: .ocean, effect: .dark)
        try m.activateEnvironment(.ocean, effect: .dark)
        #expect(m.snapshot.environmentContext == ocean)
        let pendingDock = try m.requestPresentation(.docked, environment: .tidal, effect: .light, playbackContext: PresentationContract.playing)
        #expect(pendingDock.targetEnvironment == .active(environment: .tidal, effect: .light))
        #expect(m.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: firstReq.id, executionID: UUID(), mediaSessionID: firstReq.playbackTransportPlan?.mediaSessionID,
            outcome: .succeeded))) == .ignored)
        let dockReq = try PresentationContract.pendingRequest(m)
        #expect(try PresentationContract.complete(m) == .presentationCommitted(.docked))
        #expect(m.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: dockReq.id, executionID: UUID(), mediaSessionID: dockReq.playbackTransportPlan?.mediaSessionID,
            outcome: .succeeded))) == .ignored)
        #expect(m.presentation == .docked && m.environmentContext.environment == .tidal)
        #expect(throws: PlaybackPresentationTransitionError.illegalEdge(source: .docked, target: .panorama)) { _ = try m.requestPresentation(.panorama,
            playbackContext: PresentationContract.playing) }
        _ = try m.requestPresentation(.window, playbackContext: PresentationContract.playing)
        #expect(try PresentationContract.pendingRequest(m).effect == .exitImmersivePlayback(.flat, keepsEnvironmentOpen: true))
        #expect(try PresentationContract.complete(m) == .presentationCommitted(.window))
        m.requestStoppedPlaybackCleanup()
        #expect(try PresentationContract.pendingRequest(m).effect == .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: true))
        try PresentationContract.complete(m)
        #expect(m.environmentContext == ocean)

        _ = try m.requestPresentation(.portal, playbackContext: PresentationContract.playing); try PresentationContract.complete(m)
        _ = try m.requestPresentation(.panorama, playbackContext: PresentationContract.playing)
        try PresentationContract.complete(m, outcome: .failed(.spatialPlaybackSurfaceUnavailable))
        #expect(m.presentation == .portal && m.transition == nil)
        _ = try m.requestPresentation(.panorama, playbackContext: PresentationContract.playing); try PresentationContract.complete(m)
        #expect(throws: PlaybackPresentationTransitionError.illegalEdge(source: .panorama, target: .docked)) { _ = try m.requestPresentation(.docked, playbackContext: PresentationContract.playing) }
        #expect(throws: PlaybackPresentationTransitionError.environmentCardUnavailableInPanorama) { _ = try m.requestEnvironmentCard() }
        _ = try m.requestPresentation(.portal, playbackContext: PresentationContract.playing); try PresentationContract.complete(m)
        _ = try m.requestPresentation(.window, playbackContext: PresentationContract.playing); try PresentationContract.complete(m)

        try m.deactivateEnvironment()
        m.setActiveEnvironmentEffect(.dark)
        #expect(m.environmentContext == .none && m.currentEnvironmentEffect == .dark)
        try m.requestEnvironmentPreview(environment: .ocean, effect: .dark)
        #expect(try PresentationContract.pendingRequest(m).effect == .presentEnvironmentPreview)
        try PresentationContract.complete(m)
        #expect(m.environmentContext == ocean && m.immersiveSpaceResidency == .open)
        try m.requestEnvironmentPreviewDismissal(); try PresentationContract.complete(m)
        #expect(m.environmentContext == .none && m.immersiveSpaceResidency == .closed && m.currentEnvironmentEffect == .dark)

        #expect(try m.requestEnvironmentCard())
        let cReq1 = try PresentationContract.pendingRequest(m)
        let secondReq = try m.requestEnvironmentCard()
        #expect(cReq1.effect == .presentEnvironmentCard && m.environmentCardResidency == .opening && !secondReq)
        #expect(throws: PlaybackPresentationTransitionError.platformEffectInFlight) { try m.requestEnvironmentPreview(environment: .ocean, effect: .light) }
        try PresentationContract.complete(m)
        #expect(m.receiveSpatialPlatformResult(.environmentCardAppeared) == .platformFactRecorded && m.environmentCardResidency == .open)
        #expect(try m.requestEnvironmentCard())
        let cReq2 = try PresentationContract.pendingRequest(m)
        #expect(cReq2.effect == .presentEnvironmentCard && cReq2.id != cReq1.id)
        try PresentationContract.complete(m)
        m.receiveSpatialPlatformResult(.environmentCardDisappeared); m.receiveSpatialPlatformResult(.environmentCardDisappeared)
        #expect(m.environmentCardResidency == .closed)
        #expect(m.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(PresentationContract.playing)) == .platformFactRecorded && m.pendingSpatialPlatformEffect == nil)

        let dcModel = PlaybackPresentationModel()
        _ = try dcModel.requestPresentation(.docked, environment: .quietRoom, effect: .dark, playbackContext: PresentationContract.playing); try PresentationContract.complete(dcModel)
        #expect(try dcModel.requestEnvironmentCard(playbackContext: PresentationContract.playing))
        let dcWinReq = try PresentationContract.pendingRequest(dcModel)
        #expect(dcWinReq.effect == .exitImmersivePlayback(.flat,
            keepsEnvironmentOpen: false) && dcWinReq.playbackTransportPlan?.afterSuccess == .resume(mediaSessionID: PresentationContract.playing.mediaSessionID))
        try PresentationContract.complete(dcModel)
        let dcCardReq = try PresentationContract.pendingRequest(dcModel)
        #expect(dcModel.presentation == .window && dcModel.environmentContext == .none && dcCardReq.effect == .presentEnvironmentCard && dcCardReq.playbackTransportPlan?.afterSuccess == nil)
        try PresentationContract.complete(dcModel)

        let dCol = PlaybackPresentationModel()
        _ = try dCol.requestPresentation(.docked, environment: .quietRoom, effect: .light, playbackContext: PresentationContract.playing); try PresentationContract.complete(dCol)
        #expect(dCol.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(PresentationContract.playing)) == .platformFactRecorded)
        let colReq = try PresentationContract.pendingRequest(dCol); let colExec = UUID()
        #expect(colReq.effect == .collapseImmersivePlayback(.flat) && colReq.playbackTransportPlan?.afterSuccess == .resume(mediaSessionID: PresentationContract.playing.mediaSessionID))
        #expect(dCol.transition?.previousPresentation == .docked && dCol.transition?.targetPresentation == .window && dCol.claimSpatialPlatformEffect(colReq.id, executionID: colExec))
        #expect(dCol.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: colReq.id, executionID: colExec, mediaSessionID: "replacement-session",
            outcome: .succeeded))) == .ignored && dCol.pendingSpatialPlatformEffect?.id == colReq.id)
        #expect(dCol.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: colReq.id, executionID: colExec, mediaSessionID: PresentationContract.playing.mediaSessionID,
            outcome: .succeeded))) == .presentationCommitted(.window))
        #expect(dCol.presentation == .window && dCol.environmentContext == .none && dCol.immersiveSpaceResidency == .closed)
        #expect(dCol.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: colReq.id, executionID: colExec, mediaSessionID: PresentationContract.playing.mediaSessionID,
            outcome: .succeeded))) == .ignored)

        let pCol = PlaybackPresentationModel(); pCol.prepareColdPlaybackLaunch(for: .panoramic)
        _ = try pCol.requestPresentation(.panorama, playbackContext: PresentationContract.paused); try PresentationContract.complete(pCol)
        #expect(pCol.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(PresentationContract.paused)) == .platformFactRecorded)
        let pColReq = try PresentationContract.pendingRequest(pCol)
        #expect(pColReq.effect == .collapseImmersivePlayback(.panoramic) && pColReq.playbackTransportPlan?.beforeEffect == nil && pColReq.playbackTransportPlan?.afterSuccess == nil
            && pColReq.playbackTransportPlan?.afterFailure == nil)
        #expect(try PresentationContract.complete(pCol) == .presentationCommitted(.portal) && pCol.presentation == .portal && pCol.environmentContext == .none
            && pCol.immersiveSpaceResidency == .closed)
        #expect(pCol.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(PresentationContract.paused)) == .platformFactRecorded && pCol.pendingSpatialPlatformEffect == nil)

        let appExit = PlaybackPresentationModel()
        _ = try appExit.requestPresentation(.docked, environment: .quietRoom, effect: .light, playbackContext: PresentationContract.playing); try PresentationContract.complete(appExit)
        _ = try appExit.requestPresentation(.window, playbackContext: PresentationContract.playing)
        let exitReq = try PresentationContract.pendingRequest(appExit)
        #expect(appExit.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(PresentationContract.playing)) == .platformFactRecorded && appExit.pendingSpatialPlatformEffect?.id == exitReq.id)
    }
}
