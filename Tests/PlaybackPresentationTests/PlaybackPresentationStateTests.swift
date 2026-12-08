import EnvironmentSceneContract
import Foundation
import PlaybackCore
@testable import Playback
import RealityKit
import Testing
@testable import Enchron

@MainActor
@Suite("Playback presentation")
struct PlaybackPresentationStateTests {
    @Test("Environment scene toggle opens, closes, and reopens the selected appearance")
    func environmentSceneToggleRoundTrip() throws {
        let suite = "PlaybackPresentationStateTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = PlaybackSessionModel(playbackPresentationModel: PlaybackPresentationModel(environmentDefaults: defaults))
        session.setActiveEnvironmentEffect(.dark)
        session.cardEnvironment = .ocean
        try session.toggleEnvironmentPreview()
        #expect(session.pendingSpatialPlatformEffect?.effect == .presentEnvironmentPreview)
        _ = try completePendingEffect(session)
        #expect(session.environmentContext.environment == .ocean && session.currentEnvironmentEffect == .dark)

        try session.toggleEnvironmentPreview()
        #expect(session.pendingSpatialPlatformEffect?.effect == .dismissEnvironmentPreview)
        _ = try completePendingEffect(session)
        #expect(session.environmentContext.environment == nil)

        try session.toggleEnvironmentPreview()
        _ = try completePendingEffect(session)
        #expect(session.environmentContext.environment == .ocean && session.currentEnvironmentEffect == .dark)
    }

    @Test("delivery accessibility exposes dynamic range and audio facts")
    func deliveryAccessibilityFacts() {
        var d = PlaybackDiagnostics()
        d.sourcePixelFormat = "420v"; d.destinationPixelFormat = "x420"
        d.dolbyVisionProfile = 8; d.dolbyVisionCrossCompatibilityID = 1; d.dolbyVisionHasEnhancementLayer = false
        var snapshot = PlaybackDebugSnapshotV1()
        snapshot.lastAudioSample = AudioSampleRecord(
            mediaSessionID: "session-1", audioTrackID: "session-1.audio.2", streamEpoch: 3,
            presentationTimeSeconds: 1, durationSeconds: 0.1, sampleRate: 48_000, channelCount: 2, sampleCount: 4_800,
            deliveryObservation: AudioDeliveryObservation(
                providerKind: "FFmpegDecodedPCM", sourceCodecName: "truehd", mediaSubtype: "lpcm", formatID: "lpcm",
                formatFlags: 41, sourceSampleRate: 48_000, deliveredSampleRate: 48_000, sourceChannelCount: 2,
                deliveredChannelCount: 2, bitsPerChannel: 32, bytesPerFrame: 8, framesPerPacket: 1, isFloatPCM: true,
                isInterleaved: true, channelLayoutTag: nil, presentationTimestampsMonotonic: true,
                timestampObservationCount: 12, trueHDDecoderInputPacketCount: 120, trueHDDecoderBatchCount: 2,
                trueHDAggregatedDecoderBatchCount: 2, trueHDOutputSampleBufferCount: 1, trueHDLastDecoderBatchInputPacketCount: 60
            )
        )
        let fields = Set(PlaybackStateAccessibility.deliveryAccessibilityFields(diagnostics: d, debugSnapshot: snapshot))
        for expected in [
            "sourcePixelFormat=420v", "destinationPixelFormat=x420", "dolbyVisionProfile=8",
            "dolbyVisionCrossCompatibilityID=1", "audioProviderKind=FFmpegDecodedPCM", "audioSourceCodec=truehd",
            "audioDeliveryIsFloatPCM=true", "audioDeliveryIsInterleaved=true", "audioDeliverySampleCount=4800",
            "audioDeliveryTimestampsMonotonic=true", "audioDeliveryTimestampObservationCount=12",
            "audioTrueHDDecoderInputPacketCount=120", "audioTrueHDDecoderBatchCount=2",
            "audioTrueHDAggregatedDecoderBatchCount=2", "audioTrueHDOutputSampleBufferCount=1",
            "audioTrueHDLastDecoderBatchInputPacketCount=60"
        ] {
            #expect(fields.contains(expected))
        }
    }

    @Test("spatial platform window, browser visibility, pushed window, and transition policies")
    func spatialPlatformWindowAndResidencyPolicies() {
        typealias WP = SpatialPlatformPlaybackWindowPolicy
        typealias BP = SpatialPlatformBrowserWindowVisibilityPolicy
        for absent: SpatialPlatformPlayerWindowState in [.absent, .closing] {
            #expect(WP.actions(for: .startWindowPlayback, playerWindowState: absent) == [.pushPlayerWindow])
        }
        for present: SpatialPlatformPlayerWindowState in [.opening, .open] {
            #expect(WP.actions(for: .startWindowPlayback, playerWindowState: present) == [])
        }
        #expect(WP.actions(for: .leaveWindowPlayback, playerWindowState: .open) == [.dismissPlayerWindow])
        #expect(WP.actions(for: .leaveWindowPlayback, playerWindowState: .absent) == [])
        for s: SpatialPlatformPlayerWindowState in [.absent, .opening, .open, .closing] {
            #expect(WP.actions(for: .playerWindowClosedByWearer, playerWindowState: s) == [])
        }
        for fam: PresentationContentFamily in [.flat, .panoramic] {
            for present: SpatialPlatformPlayerWindowState in [.opening, .open] {
                #expect(WP.actions(for: .enterImmersivePlayback(fam), playerWindowState: present) == [.openImmersiveSpace, .dismissPlayerWindow])
            }
            for absent: SpatialPlatformPlayerWindowState in [.absent, .closing] {
                #expect(WP.actions(for: .enterImmersivePlayback(fam), playerWindowState: absent) == [.openImmersiveSpace])
            }
        }
        for tr: SpatialPlatformPlaybackWindowTransition in [.exitImmersivePlayback(.flat), .collapseImmersivePlayback(.panoramic), .normalizeSpatialPlayback(returnsToPlayer: true)] {
            for absent: SpatialPlatformPlayerWindowState in [.absent, .closing] {
                #expect(WP.actions(for: tr, playerWindowState: absent) == [.pushPlayerWindow])
            }
            for present: SpatialPlatformPlayerWindowState in [.opening, .open] {
                #expect(WP.actions(for: tr, playerWindowState: present) == [])
            }
        }
        #expect(WP.actions(for: .normalizeSpatialPlayback(returnsToPlayer: false), playerWindowState: .open) == [.dismissPlayerWindow])
        #expect(WP.actions(for: .normalizeSpatialPlayback(returnsToPlayer: false), playerWindowState: .absent) == [])

        for host: PlaybackHost in [.window, .immersiveSpace] {
            #expect(BP.hidesBrowser(window: .main, playbackResidency: .playing(host: host)))
            #expect(!BP.hidesBrowser(window: .player, playbackResidency: .playing(host: host)))
        }
        #expect(BP.hidesBrowser(window: .main, playbackResidency: .closing(since: .now, reason: .backButton)))
        #expect(!BP.hidesBrowser(window: .main, playbackResidency: .browsing))

        #expect(SpatialPlatformPlaybackWindowAction.openImmersiveSpace.issuingWindow == .player)
        #expect(SpatialPlatformPlaybackWindowAction.dismissPlayerWindow.issuingWindow == .player)
        #expect(SpatialPlatformPlaybackWindowAction.pushPlayerWindow.issuingWindow == .main)
        #expect(SpatialPlatformWindowIdentity.allCases == [.main, .player])

        #expect(WP.pushedWindow(for: .browsing) == SpatialPlatformPushedWindow.none)
        #expect(WP.pushedWindow(for: .playing(host: .window)) == .player)
        #expect(WP.pushedWindow(for: .playing(host: .immersiveSpace)) == .immersiveSpace)
        for reason: PlaybackLeaveReason in [.backButton, .windowClosedByWearer, .failure] {
            #expect(WP.pushedWindow(for: .closing(since: .now, reason: reason)) == SpatialPlatformPushedWindow.none)
        }

        let playing = PlaybackResidency.playing(host: .window)
        let immersive = PlaybackResidency.playing(host: .immersiveSpace)
        #expect(WP.windowTransition(for: .swapWindowPlaybackProjection(to: .flat), residency: playing) == nil)
        #expect(WP.windowTransition(for: .presentEnvironmentCard, residency: playing) == nil)
        #expect(WP.windowTransition(for: .presentEnvironmentPreview, residency: .browsing) == nil)
        #expect(WP.windowTransition(for: .dismissEnvironmentPreview, residency: .browsing) == nil)
        #expect(WP.windowTransition(for: .enterImmersivePlayback(.panoramic), residency: playing) == .enterImmersivePlayback(.panoramic))
        #expect(WP.windowTransition(for: .exitImmersivePlayback(.flat, keepsEnvironmentOpen: true), residency: immersive) == .exitImmersivePlayback(.flat))
        #expect(WP.windowTransition(for: .collapseImmersivePlayback(.panoramic), residency: immersive) == .collapseImmersivePlayback(.panoramic))
        #expect(WP.windowTransition(for: .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: false), residency: .browsing) == .normalizeSpatialPlayback(returnsToPlayer: false))
        #expect(WP.windowTransition(for: .normalizeInvalidatedSpatialPlayback(keepsEnvironmentOpen: false), residency: playing) == .normalizeSpatialPlayback(returnsToPlayer: true))
    }

    @Test("window reveal, chrome hosting, portal refresh, RealityView host/topology/scheduling, and overlay policies")
    func revealRefreshRealityViewAndOverlayPolicies() {
        typealias App = PlaybackPresentationTransitionAppearance
        typealias Reveal = SpatialPlatformImmersiveExitWindowRevealPolicy
        let panExit = PlaybackPresentationTransition(previousPresentation: .panorama, targetPresentation: .portal, previousEnvironment: .none, targetEnvironment: .none)
        let dockExit = PlaybackPresentationTransition(previousPresentation: .docked, targetPresentation: .window, previousEnvironment: .none, targetEnvironment: .none)
        let winToDock = PlaybackPresentationTransition(previousPresentation: .window, targetPresentation: .docked, previousEnvironment: .none, targetEnvironment: .none)
        let portToPan = PlaybackPresentationTransition(previousPresentation: .portal, targetPresentation: .panorama, previousEnvironment: .none, targetEnvironment: .none)

        #expect(!App.animatesWindowVideoEntity(transition: panExit) && !App.animatesWindowVideoEntity(transition: dockExit))
        #expect(App.animatesWindowVideoEntity(transition: winToDock) && App.animatesWindowVideoEntity(transition: nil))

        #expect(PlayerWindowChromeHostingPolicy.hostsPlaybackOrnament(settledPresentationUsesMainWindow: true, isRevealingPlayerWindow: false, visualCutoverMayBegin: false))
        #expect(!PlayerWindowChromeHostingPolicy.hostsPlaybackOrnament(settledPresentationUsesMainWindow: false, isRevealingPlayerWindow: true, visualCutoverMayBegin: false))
        #expect(PlayerWindowChromeHostingPolicy.hostsPlaybackOrnament(settledPresentationUsesMainWindow: false, isRevealingPlayerWindow: true, visualCutoverMayBegin: true))
        #expect(!PlayerWindowChromeHostingPolicy.hostsPlaybackOrnament(settledPresentationUsesMainWindow: false, isRevealingPlayerWindow: false, visualCutoverMayBegin: true))

        #expect(!Reveal.shouldRevealMainWindow(sourceRendererIsReleased: false, targetSessionIsActivated: false))
        #expect(!Reveal.shouldRevealMainWindow(sourceRendererIsReleased: true, targetSessionIsActivated: false))
        #expect(Reveal.shouldRevealMainWindow(sourceRendererIsReleased: true, targetSessionIsActivated: true))
        #expect(!Reveal.shouldBeginVisualCutover(transition: nil, surfacePresentation: .portal, targetSurfacePixelIdentityIsCurrent: true))
        #expect(!Reveal.shouldBeginVisualCutover(transition: panExit, surfacePresentation: .portal, targetSurfacePixelIdentityIsCurrent: false))
        #expect(Reveal.shouldBeginVisualCutover(transition: panExit, surfacePresentation: .portal, targetSurfacePixelIdentityIsCurrent: true))
        #expect(Reveal.shouldBeginVisualCutover(transition: dockExit, surfacePresentation: .window, targetSurfacePixelIdentityIsCurrent: true))
        #expect(!Reveal.shouldBeginVisualCutover(transition: dockExit, surfacePresentation: .portal, targetSurfacePixelIdentityIsCurrent: true))
        #expect(Reveal.isRevealingMainWindow(transition: panExit) && Reveal.isRevealingMainWindow(transition: dockExit))
        #expect(!Reveal.isRevealingMainWindow(transition: nil) && !Reveal.isRevealingMainWindow(transition: portToPan))

        #expect(PortalPlaybackViewportRefreshPolicy.requiresRefresh(for: .collapseImmersivePlayback(.panoramic)))
        for t: SpatialPlatformPlaybackWindowTransition in [
            .collapseImmersivePlayback(.flat), .exitImmersivePlayback(.panoramic), .exitImmersivePlayback(.flat), .normalizeSpatialPlayback(returnsToPlayer: true)
        ] {
            #expect(!PortalPlaybackViewportRefreshPolicy.requiresRefresh(for: t))
        }
        var refresh = PortalPlaybackViewportRefreshState()
        let r1 = refresh.request()
        #expect(r1 == 1 && !refresh.hasApplied(r1))
        refresh.recordApplied(r1 + 1); #expect(!refresh.hasApplied(r1))
        refresh.recordApplied(r1); #expect(refresh.hasApplied(r1))
        let r2 = refresh.request(); #expect(r2 == 2 && !refresh.hasApplied(r2))

        let id1 = PlaybackRealityViewHostIdentity(); let id2 = PlaybackRealityViewHostIdentity()
        #expect(id1 != id2 && id1.description == id1.description && id1.description.hasPrefix("EnchronRealityView.spatial#"))

        typealias Topo = PlaybackRealityViewTopologyWritePolicy
        #expect(Topo.decision(currentHostIsActive: false, entityIsActive: false, entityIsInCurrentHost: false) == .inactiveHost)
        #expect(Topo.decision(currentHostIsActive: true, entityIsActive: true, entityIsInCurrentHost: false) == .entityOwnedByAnotherActiveHost)
        #expect(Topo.decision(currentHostIsActive: true, entityIsActive: false, entityIsInCurrentHost: false) == .allowed)
        #expect(Topo.decision(currentHostIsActive: true, entityIsActive: true, entityIsInCurrentHost: true) == .allowed)
        let root = Entity(); let anchor = Entity(); let video = Entity(); let stranger = Entity()
        root.addChild(anchor); anchor.addChild(video)
        #expect(Topo.entity(root, isHostedUnder: root) && Topo.entity(anchor, isHostedUnder: root) && Topo.entity(video, isHostedUnder: root))
        #expect(!Topo.entity(stranger, isHostedUnder: root) && !Topo.entity(root, isHostedUnder: video))

        var sched = PlaybackRealityViewUpdateSchedulingState()
        #expect(sched.submit() == .start && sched.submit() == .queueLatest && sched.submit() == .queueLatest)
        #expect(sched.complete() == .startLatest && sched.complete() == .idle && sched.submit() == .start)
        sched.cancel(); #expect(sched.complete() == .idle)

        #expect(PlayerWindowSystemOverlayPolicy.visibility(showsPlaybackChrome: false) == .hidden)
        #expect(PlayerWindowSystemOverlayPolicy.visibility(showsPlaybackChrome: true) == .automatic)
        #expect(!SpatialPlatformWindowScenePolicy.isOrphaned(ownSessionIdentifier: nil, liveSessionIdentifier: "b"))
        #expect(!SpatialPlatformWindowScenePolicy.isOrphaned(ownSessionIdentifier: "a", liveSessionIdentifier: nil))
        #expect(!SpatialPlatformWindowScenePolicy.isOrphaned(ownSessionIdentifier: "a", liveSessionIdentifier: "a"))
        #expect(SpatialPlatformWindowScenePolicy.isOrphaned(ownSessionIdentifier: "a", liveSessionIdentifier: "b"))
        #expect(SpatialPlatformPlayerWindowDestructionPolicy.conditions == [.userInitiatedDismissal])
    }

    @Test("subtitle surface blending, placement across presentations, and undrawable rejection reporting")
    func subtitleSurfacePlacementAndRejectionContracts() throws {
        let video = Entity()
        let surface = PlaybackSubtitleSurface()
        let frame = Self.subtitleFrame(changeIdentifier: 1)
        let screenSize = SIMD2<Float>(16.0 / 9.0, 1)

        surface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0, frame: frame)
        let model = try #require(surface.entity.components[ModelComponent.self])
        let material = try #require(model.materials.first as? UnlitMaterial)
        #expect(material.writesDepth == false)
        guard case .transparent = material.blending else { Issue.record("expected transparent blending"); return }
        let sortGroup = try #require(surface.entity.components[ModelSortGroupComponent.self])
        #expect(sortGroup.group == .planarUIInline && sortGroup.order > WindowPlaybackSurfaceGeometry.backgroundSortOrder)
        let resting = surface.entity.position

        surface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0.32, frame: frame)
        #expect(try #require(surface.entity.components[ModelComponent.self]).mesh === model.mesh)
        #expect(surface.entity.position.y > resting.y && surface.entity.position.z == resting.z)

        surface.update(on: video, presentation: .panorama, screenSize: screenSize, reservedBottomFraction: 0, frame: frame)
        #expect(surface.entity.isEnabled && surface.entity.components[ModelSortGroupComponent.self] == nil)
        #expect(surface.entity.position.z == PlaybackSubtitlePlacement.panoramaScreenCenter.z && surface.entity.position.y < PlaybackSubtitlePlacement.panoramaScreenCenter.y
            && surface.entity.position.x == 0)

        let offCentre = PlaybackSubtitlePlacement.resolve(frame: Self.subtitleFrame(changeIdentifier: 2, contentX: 1_400), presentation: .portal, screenSize: screenSize, reservedBottomFraction: 0)
        let windowed = PlaybackSubtitlePlacement.resolve(frame: Self.subtitleFrame(changeIdentifier: 2, contentX: 1_400), presentation: .window, screenSize: screenSize, reservedBottomFraction: 0)
        #expect(offCentre.position.x == 0 && windowed.position.x > 0 && offCentre.position.y < 0 && offCentre.position.y > -screenSize.y / 2)

        let controls = Transform(scale: .one, rotation: simd_quatf(angle: 0.3, axis: [0, 1, 0]), translation: [0.2, 1.1, -0.6])
        let dockedRoot = PanoramaSubtitleFollower.dockedRootTransform(controls: controls)
        let panorama = PlaybackSubtitlePlacement.resolve(frame: frame, presentation: .panorama, screenSize: screenSize, reservedBottomFraction: 0)
        let subBottomWorld = dockedRoot.translation + dockedRoot.rotation.act((panorama.position - [0, panorama.size.y / 2, 0]) * dockedRoot.scale)
        let above = controls.rotation.inverse.act(subBottomWorld - controls.translation)
        #expect(abs(above.x) < 0.001 && abs(above.z) < 0.001 && abs(above.y - PanoramaSubtitleFollower.dockedSubtitleBottomAboveControlsMeters) < 0.001)

        let ratios: [SIMD2<Float>] = [[3_840.0 / 1_604.0, 1], [21.0 / 9.0, 1], [4.0 / 3.0, 1]]
        let squareFrame = Self.subtitleFrame(changeIdentifier: 1, contentX: 910, contentY: 980, contentWidth: 100, contentHeight: 100)
        for p: PlaybackPresentation in [.window, .docked] {
            for sz in ratios {
                let l = PlaybackSubtitlePlacement.resolve(frame: squareFrame, presentation: p, screenSize: sz, reservedBottomFraction: 0)
                #expect(abs(l.size.x / l.size.y - 1) < 0.0001)
            }
            let h = PlaybackSubtitlePlacement.resolve(frame: squareFrame, presentation: p, screenSize: ratios[0], reservedBottomFraction: 0)
            let v = PlaybackSubtitlePlacement.resolve(frame: squareFrame, presentation: p, screenSize: ratios[0], reservedBottomFraction: 0.32)
            let f = PlaybackSubtitlePlacement.resolve(frame: squareFrame, presentation: p, screenSize: ratios[0], reservedBottomFraction: 1)
            #expect(h.size == v.size && h.size == f.size && abs(h.position.y - h.size.y / 2 - (-0.5)) < 0.0001)
            #expect(abs(v.position.y - v.size.y / 2 - (-0.18)) < 0.0001 && abs(f.position.y - f.size.y / 2) < 0.0001 && abs(v.position.z - 0.015) < 0.0001)
        }

        let pf = Self.subtitleFrame(changeIdentifier: 1, contentX: 1_400)
        let ph = PlaybackSubtitlePlacement.resolve(frame: pf, presentation: .portal, screenSize: ratios[0], reservedBottomFraction: 0)
        let pv = PlaybackSubtitlePlacement.resolve(frame: pf, presentation: .portal, screenSize: ratios[0], reservedBottomFraction: 0.32)
        #expect(ph.position.x == 0 && pv.position.x == 0 && ph.size == pv.size)
        #expect(abs(ph.position.y - ph.size.y / 2 - (-0.42)) < 0.0001 && abs(pv.position.y - pv.size.y / 2 - (-0.18)) < 0.0001 && abs(pv.position.z - 0.015) < 0.0001)

        let panFrame = Self.subtitleFrame(changeIdentifier: 1, contentX: 1_400, contentY: 980, contentWidth: 100, contentHeight: 100)
        for sz in ratios {
            let h = PlaybackSubtitlePlacement.resolve(frame: panFrame, presentation: .panorama, screenSize: sz, reservedBottomFraction: 0)
            let v = PlaybackSubtitlePlacement.resolve(frame: panFrame, presentation: .panorama, screenSize: sz, reservedBottomFraction: 0.32)
            #expect(abs(h.size.x - 0.083333333) < 0.0001 && abs(h.size.y - 0.083333333) < 0.0001 && h.size == v.size && h.position.x == 0)
            #expect(abs(h.position.y - h.size.y / 2 - (-0.928)) < 0.0001 && abs(v.position.y - v.size.y / 2 - (-0.712)) < 0.0001 && abs(h.position.z - (-2.2)) < 0.0001)
            let bWorld = dockedRoot.translation + dockedRoot.rotation.act((h.position - [0, h.size.y / 2, 0]) * dockedRoot.scale)
            let bAbove = controls.rotation.inverse.act(bWorld - controls.translation)
            #expect(abs(bAbove.x) < 0.001 && abs(bAbove.y - 0.10) < 0.001 && abs(bAbove.z) < 0.001)
        }

        let rejSurface = PlaybackSubtitleSurface()
        var facts: [String] = []
        for id in UInt64(1)...3 {
            rejSurface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0, frame: Self.undrawableSubtitleFrame(changeIdentifier: id),
                emitEnablementWrite: { facts.append($0) })
        }
        #expect(!rejSurface.entity.isEnabled)
        let rejections = facts.filter { $0.hasPrefix("subtitleFrameRejected") }
        #expect(rejections.count == 1)
        let rej = try #require(rejections.first)
        #expect(rej.contains("reason=imageFailure") && rej.contains("kind=bitmap") && rej.contains("content=64x16") && rej.contains("bytesPerRow=256"))
        rejSurface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0, frame: Self.subtitleFrame(changeIdentifier: 4),
            emitEnablementWrite: { facts.append($0) })
        #expect(rejSurface.entity.isEnabled)
        rejSurface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0, frame: Self.undrawableSubtitleFrame(changeIdentifier: 5),
            emitEnablementWrite: { facts.append($0) })
        #expect(facts.filter { $0.hasPrefix("subtitleFrameRejected") }.count == 2)

        let reuseSurface = PlaybackSubtitleSurface()
        let firstCue = Self.subtitleFrame(changeIdentifier: 100, contentWidth: 64, contentHeight: 16)
        reuseSurface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0, frame: firstCue)
        let initialMesh = try #require(reuseSurface.entity.components[ModelComponent.self]).mesh
        #expect(reuseSurface.modelComponentWriteCount == 1)

        for id in UInt64(101)...150 {
            let sameSizeCue = Self.subtitleFrame(changeIdentifier: id, contentWidth: 64, contentHeight: 16)
            reuseSurface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0, frame: sameSizeCue)
        }
        #expect(reuseSurface.modelComponentWriteCount == 1)
        #expect(try #require(reuseSurface.entity.components[ModelComponent.self]).mesh === initialMesh)

        let benchStart = ContinuousClock.now
        for offset in 0..<100 {
            let width = 64 + (offset % 5) * 32
            let height = 16 + (offset % 3) * 8
            let cue = Self.subtitleFrame(changeIdentifier: UInt64(200 + offset), contentWidth: width, contentHeight: height)
            reuseSurface.update(on: video, presentation: .window, screenSize: screenSize, reservedBottomFraction: 0, frame: cue)
            #expect(try #require(reuseSurface.entity.components[ModelComponent.self]).mesh === initialMesh)
        }
        let elapsed = ContinuousClock.now - benchStart
        let finalModel = try #require(reuseSurface.entity.components[ModelComponent.self])
        let finalMaterial = try #require(finalModel.materials.first as? UnlitMaterial)
        #expect(finalMaterial.writesDepth == false)
        #expect(elapsed < .seconds(2))
    }

    @Test("lazy gaze follow, interaction region, chrome occlusion, panorama tap shell, and docked surface placement")
    func gazeFollowChromeOcclusionPanoramaShellAndDockPlacement() throws {
        var follow = LazyGazeFollow()
        follow.advance(towardYaw: 0, pitch: 0, deltaTime: 1 / 90)
        follow.advance(towardYaw: LazyGazeFollow.deadZoneRadians * 0.5, pitch: 0, deltaTime: 1 / 90)
        #expect(follow.yaw == 0 && !follow.isChasing)
        let turn = LazyGazeFollow.deadZoneRadians * 4
        follow.advance(towardYaw: turn, pitch: 0, deltaTime: 1 / 90)
        #expect(follow.isChasing && follow.yaw > 0 && follow.yaw < turn * 0.1)
        for _ in 0..<270 { follow.advance(towardYaw: turn, pitch: 0, deltaTime: 1 / 90) }
        #expect(abs(follow.yaw - turn) < LazyGazeFollow.settleRadians && !follow.isChasing)
        let g0 = LazyGazeFollow.gaze(of: [0, 0, -1])
        #expect(g0.yaw == 0 && g0.pitch == 0 && abs(LazyGazeFollow.gaze(of: [-1, 0, 0]).yaw - .pi / 2) < 0.0001)

        typealias Gaze = LazyGazeFollow.Gaze
        let dock = Gaze(yaw: 10 * .pi / 180, pitch: -0.2)
        var df = LazyGazeFollow(); df.advance(head: Gaze(yaw: 0, pitch: 0), dock: nil, deltaTime: 1 / 90)
        var up = LazyGazeFollow(); up.advance(head: Gaze(yaw: 0, pitch: 0.5), dock: nil, deltaTime: 1 / 90); up.advance(head: Gaze(yaw: 0, pitch: 0.5), dock: dock, deltaTime: 1 / 90)
        #expect(up.isDocked)
        for _ in 0..<270 { df.advance(head: Gaze(yaw: 0, pitch: 0), dock: dock, deltaTime: 1 / 90) }
        #expect(df.isDocked && abs(df.yaw - dock.yaw) < LazyGazeFollow.settleRadians && abs(df.pitch - dock.pitch) < LazyGazeFollow.settleRadians)
        df.advance(head: Gaze(yaw: dock.yaw + LazyGazeFollow.dockReleaseRadians * 0.8, pitch: dock.pitch), dock: dock, deltaTime: 1 / 90)
        #expect(df.isDocked && abs(df.yaw - dock.yaw) < LazyGazeFollow.settleRadians)
        let away = Gaze(yaw: dock.yaw + LazyGazeFollow.dockReleaseRadians * 2, pitch: dock.pitch)
        for _ in 0..<270 { df.advance(head: away, dock: dock, deltaTime: 1 / 90) }
        #expect(!df.isDocked && abs(df.yaw - away.yaw) < LazyGazeFollow.settleRadians)
        let back = Gaze(yaw: dock.yaw + LazyGazeFollow.dockCaptureRadians * 0.5, pitch: dock.pitch)
        for _ in 0..<270 { df.advance(head: back, dock: dock, deltaTime: 1 / 90) }
        #expect(df.isDocked && abs(df.yaw - dock.yaw) < LazyGazeFollow.settleRadians)

        let sz = SIMD2<Float>(16.0 / 9.0, 1)
        let open = try #require(WindowPlaybackSurfaceGeometry.interactionRegion(screenSize: sz, verticalFill: 1, occlusion: .none, thickness: 0.01, frontOffset: 0.01))
        #expect(open.size.y == 1 && open.center.y == 0)
        let framed = try #require(WindowPlaybackSurfaceGeometry.interactionRegion(screenSize: sz, verticalFill: 1, occlusion: .init(topFraction: 0.1, bottomFraction: 0.3), thickness: 0.01,
            frontOffset: 0.01))
        #expect(abs(framed.size.y - 0.6) < 0.0001 && abs(framed.center.y - 0.1) < 0.0001)
        #expect(abs((framed.center.y - framed.size.y / 2) - (-0.2)) < 0.0001 && abs((framed.center.y + framed.size.y / 2) - 0.4) < 0.0001)
        #expect(PlaybackWindowChromeOcclusion.bottomFraction(ornamentHeight: 0, surfaceHeight: 800) == 0)
        #expect(PlaybackWindowChromeOcclusion.bottomFraction(ornamentHeight: 120, surfaceHeight: 0) == 0)
        #expect(abs(PlaybackWindowChromeOcclusion.bottomFraction(ornamentHeight: 120, surfaceHeight: 600) - Float((60 + 12) / 600.0)) < 0.0001)
        #expect(PlaybackWindowChromeOcclusion.bottomFraction(ornamentHeight: 2_000, surfaceHeight: 100) == 0.5)

        let tapSurface = PlaybackPanoramaInteractionSurface.makeEntity()
        PlaybackPanoramaInteractionSurface.configure(tapSurface, projection: .equirectangular180, horizontalFieldOfViewDegrees: 180)
        let frontNames = Set(tapSurface.children.map(\.name))
        #expect(frontNames.count == 5 && frontNames.contains("EnchronPanoramaInput.front") && !frontNames.contains("EnchronPanoramaInput.back"))
        PlaybackPanoramaInteractionSurface.configure(tapSurface, projection: .equirectangular360, horizontalFieldOfViewDegrees: 360)
        let fullNames = Set(tapSurface.children.map(\.name))
        #expect(fullNames.count == 6 && fullNames.contains("EnchronPanoramaInput.back"))

        for proj: PlaybackModel.ProjectionType in [.equirectangular360, .equirectangular180] {
            let s = Entity()
            PlaybackPanoramaInteractionSurface.configure(s, projection: proj, horizontalFieldOfViewDegrees: proj == .equirectangular180 ? 180 : 360)
            let bounds = try s.children.map { panel in
                try #require(panel.components[CollisionComponent.self]?.shapes.first).bounds.transformed(by: panel.transformMatrix(relativeTo: s))
            }
            let shell = bounds.reduce(BoundingBox()) { $0.union($1) }
            for eyeY: Float in [0.9, 1.2, 1.7] {
                let eye = SIMD3<Float>(0, eyeY, 0)
                #expect(shell.contains(eye) && bounds.allSatisfy { !$0.contains(eye) })
            }
        }

        let geo = EnvironmentSceneGeometry()
        let lim = PlaybackDockedPlacementLimits(geometry: geo)
        let restBottom: Float = 0.9296054
        let defRest = Self.restPose(bottomHeight: restBottom, distance: Float(lim.defaultDistance), screenHeight: Float(lim.defaultScreenHeight))
        let anchor = Entity(); anchor.position = defRest.center; let screen = Entity()
        PlaybackSurfacePlacement.dock(screen, to: anchor, transform: .init(distance: lim.defaultDistance, elevationDegrees: lim.defaultElevationDegrees, scale: lim.defaultScreenHeight),
            geometry: geo, restPose: defRest)
        #expect(simd_distance(screen.position(relativeTo: nil), defRest.center) < 0.001)

        let r4 = Self.restPose(bottomHeight: restBottom, distance: 4, screenHeight: 1)
        anchor.position = r4.center
        PlaybackSurfacePlacement.dock(screen, to: anchor, transform: .init(distance: 4, elevationDegrees: 30, scale: 1), geometry: geo, restPose: r4)
        let el = Float.pi / 6
        let upDir = simd_normalize(screen.convert(direction: [0, 1, 0], to: nil))
        let botEdge = screen.position(relativeTo: nil) - 0.5 * upDir
        #expect(abs(botEdge.y - (restBottom + 4 * sin(el))) < 0.001 && abs(botEdge.z - -4 * cos(el)) < 0.001)
        #expect(simd_length(upDir - SIMD3<Float>(0, cos(el), sin(el))) < 0.001)

        for deg in [0.0, 30.0, -20.0] {
            PlaybackSurfacePlacement.dock(screen, to: anchor, transform: .init(distance: 4, elevationDegrees: deg, scale: 1), geometry: geo, restPose: r4)
            let u = simd_normalize(screen.convert(direction: [0, 1, 0], to: nil))
            let face = simd_normalize(screen.convert(direction: [0, 0, 1], to: nil))
            let toward = simd_normalize(SIMD3<Float>(0, restBottom, 0) - (screen.position(relativeTo: nil) - 0.5 * u))
            #expect(simd_dot(face, toward) > 0.999)
        }
    }

    @Test("system/custom menus drive controls focus and session auto-hides controls when unfocused")
    func menuFocusAndControlsAutoHide() async throws {
        let model = PlaybackSessionModel()
        model.showControls = true
        let t0 = Date(timeIntervalSince1970: 1_000)
        model.systemMenuPresentationChanged(.opened, at: t0)
        #expect(model.isControlsFocused && model.windowSecondaryMenuIsPresented && !model.canAutoHideControls)
        model.systemMenuPresentationChanged(.opened, at: t0.addingTimeInterval(1))
        #expect(model.lastControlsInteractionAt == t0)
        model.systemMenuPresentationChanged(.closedAfterSelection, at: t0.addingTimeInterval(2))
        #expect(!model.isControlsFocused && !model.windowSecondaryMenuIsPresented && model.showControls && model.lastControlsInteractionAt == t0.addingTimeInterval(2))
        model.systemMenuPresentationChanged(.opened, at: t0.addingTimeInterval(4))
        model.toggleControlsFromPlaybackSurface(at: t0.addingTimeInterval(6))
        #expect(!model.showControls && !model.windowSecondaryMenuIsPresented && !model.isControlsFocused)
        model.toggleControlsFromPlaybackSurface(at: t0.addingTimeInterval(8))
        #expect(model.showControls)

        let custom = PlaybackSessionModel(); custom.showControls = true
        custom.setWindowSecondaryMenuPresented(true)
        #expect(!custom.isControlsFocused && !custom.canAutoHideControls)
        custom.setWindowSecondaryMenuPresented(false)
        #expect(!custom.isControlsFocused && custom.canAutoHideControls)

        let autoHide = PlaybackSessionModel()
        autoHide.controlsAutoHideSeconds = 1
        autoHide.showControls = true
        #expect(await waitUntil(poll: .milliseconds(50)) { !autoHide.showControls })
        autoHide.showControls = true
        autoHide.setControlsFocused(true)
        try await Task.sleep(for: .milliseconds(1_400))
        #expect(autoHide.showControls)
        autoHide.setControlsFocused(false)
        #expect(await waitUntil(poll: .milliseconds(50)) { !autoHide.showControls })
    }

    @Test("closure, drain, failure, watchdog, host activation, glass, settlement wait, and mode retry policies")
    func platformControlPoliciesAndModeRetry() async {
        typealias Closure = SpatialPlatformPlayerWindowClosurePolicy
        #expect(Closure.awaitsUserDismissalConfirmation(hasActivePlaybackRequest: true, playerWindowStateBeforeDisconnect: .open))
        #expect(Closure.awaitsUserDismissalConfirmation(hasActivePlaybackRequest: true, playerWindowStateBeforeDisconnect: .opening))
        #expect(!Closure.awaitsUserDismissalConfirmation(hasActivePlaybackRequest: true, playerWindowStateBeforeDisconnect: .closing))
        #expect(!Closure.awaitsUserDismissalConfirmation(hasActivePlaybackRequest: false, playerWindowStateBeforeDisconnect: .open))

        let effects: [SpatialPlatformEffect] = [
            .enterImmersivePlayback(.flat), .exitImmersivePlayback(.flat, keepsEnvironmentOpen: false),
            .collapseImmersivePlayback(.flat), .swapWindowPlaybackProjection(to: .panoramic),
            .presentEnvironmentPreview, .dismissEnvironmentPreview, .presentEnvironmentCard,
            .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: false), .normalizeInvalidatedSpatialPlayback(keepsEnvironmentOpen: false)
        ]
        for e in effects {
            #expect(SpatialPlatformEffectDrainPolicy.shouldClaim(effect: e, applicationIsActive: false) == (e == .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: false)))
            #expect(SpatialPlatformEffectDrainPolicy.shouldClaim(effect: e, applicationIsActive: true))
        }

        typealias FailP = SpatialPlatformPresentationFailurePolicy
        #expect(!FailP.showsUserVisibleIssue(effect: .collapseImmersivePlayback(.flat)) && !FailP.showsUserVisibleIssue(effect: .collapseImmersivePlayback(.panoramic)))
        #expect(FailP.showsUserVisibleIssue(effect: .exitImmersivePlayback(.flat, keepsEnvironmentOpen: false)))
        #expect(FailP.showsUserVisibleIssue(effect: .enterImmersivePlayback(.flat)) && FailP.showsUserVisibleIssue(effect: .swapWindowPlaybackProjection(to: .panoramic)))
        #expect(!FailP.shouldStopPlayback(effect: .collapseImmersivePlayback(.flat), recovery: .unavailable))
        #expect(!FailP.shouldStopPlayback(effect: .enterImmersivePlayback(.panoramic), recovery: .previousPresentationRestored))
        #expect(FailP.shouldStopPlayback(effect: .enterImmersivePlayback(.panoramic), recovery: .unavailable))

        #expect(SpatialPlatformActivationWatchdogPolicy.shouldReportMissingExecutor(hasPendingEffect: true, registeredExecutorCount: 0))
        #expect(!SpatialPlatformActivationWatchdogPolicy.shouldReportMissingExecutor(hasPendingEffect: true, registeredExecutorCount: 1))
        #expect(!SpatialPlatformActivationWatchdogPolicy.shouldReportMissingExecutor(hasPendingEffect: false, registeredExecutorCount: 0))

        typealias ActP = SpatialPlatformPlaybackHostActivationPolicy
        for lc: ProductPlaybackLifecycle in [.ready, .playing, .paused, .ended, .failed] {
            #expect(ActP.shouldRestorePlayerWindow(residency: .playing(host: .window), playerWindowState: .absent, lifecycle: lc))
        }
        for lc: ProductPlaybackLifecycle in [.idle, .loading] {
            #expect(!ActP.shouldRestorePlayerWindow(residency: .playing(host: .window), playerWindowState: .absent, lifecycle: lc))
        }
        for st: SpatialPlatformPlayerWindowState in [.opening, .open, .closing] {
            #expect(!ActP.shouldRestorePlayerWindow(residency: .playing(host: .window), playerWindowState: st, lifecycle: .playing))
        }
        #expect(!ActP.shouldRestorePlayerWindow(residency: .playing(host: .immersiveSpace), playerWindowState: .absent, lifecycle: .playing))
        #expect(!ActP.shouldRestorePlayerWindow(residency: .browsing, playerWindowState: .absent, lifecycle: .playing))

        for s: PlaybackRuntime.PresentationState in [.hidden, .placeholder, .audioVisible] {
            #expect(PlayerWindowGlassPolicy.showsGlass(presentationState: s, isRevealingPlayerWindow: false, hasActiveSession: false))
            #expect(!PlayerWindowGlassPolicy.showsGlass(presentationState: s, isRevealingPlayerWindow: true, hasActiveSession: false))
        }
        for s: PlaybackRuntime.PresentationState in [.hidden, .placeholder] {
            #expect(!PlayerWindowGlassPolicy.showsGlass(presentationState: s, isRevealingPlayerWindow: false, hasActiveSession: true))
        }
        #expect(PlayerWindowGlassPolicy.showsGlass(presentationState: .audioVisible, isRevealingPlayerWindow: false, hasActiveSession: true))
        #expect(!PlayerWindowGlassPolicy.showsGlass(presentationState: .videoVisible, isRevealingPlayerWindow: false, hasActiveSession: true))

        let rt = PlaybackRuntime()
        #expect(await rt.waitUntilPresentationSettled(to: .panorama, allowsPendingSessionStart: true, deadline: .milliseconds(120)) == false)
        #if DEBUG
        rt.debugArmPresentationSettlementFault(.timeout)
        #expect(rt.debugPendingPresentationSettlementFault == .timeout)
        #expect(await rt.waitUntilPresentationSettled(to: .panorama, allowsPendingSessionStart: true, deadline: .seconds(10)) == false)
        #expect(rt.debugPendingPresentationSettlementFault == nil)
        #endif

        let r1 = PlaybackModeRequestRetry(); let e = Entity(); let t0 = Date()
        func act(_ retry: PlaybackModeRequestRetry, _ d: String, _ a: String?, _ off: TimeInterval) -> PlaybackModeRecoveryAction {
            retry.recoveryAction(entity: e, presentation: .panorama, desiredImmersiveViewingMode: d, actualImmersiveViewingMode: a, desiredSpatialVideoMode: "stereo",
                actualSpatialVideoMode: "stereo", now: t0.addingTimeInterval(off))
        }
        #expect(act(r1, "progressive", nil, 0) == .none && act(r1, "progressive", nil, 1) == .none)
        #expect(act(r1, "progressive", nil, PlaybackModeRequestRetry.unreportedModeWindow - 0.5) == .none)
        #expect(act(r1, "progressive", nil, PlaybackModeRequestRetry.unreportedModeWindow) == .requestModesAgain)

        let r2 = PlaybackModeRequestRetry()
        #expect(act(r2, "full", "portal", 0) == .requestModesAgain)
        #expect(act(r2, "full", "portal", PlaybackModeRequestRetry.retryWindow + 0.5) == .exhausted)
        #expect(act(r2, "full", "portal", PlaybackModeRequestRetry.retryWindow + 1) == .none)
        #expect(act(r2, "full", "portal", PlaybackModeRequestRetry.retryWindow + 2) == .none)

        let r3 = PlaybackModeRequestRetry()
        #expect(act(r3, "progressive", nil, 0) == .none && act(r3, "progressive", "progressive", 1) == .none && act(r3, "progressive", nil, 1.5) == .none)
    }

    @Test("format discovery, resolution, placement, panel settings, cold launch, settlement, pixel proof, and immersion")
    func formatSettlementPixelProofAndImmersionContracts() throws {
        let rt = PlaybackRuntime()
        rt.publishEffectiveFormatAfterSourceDiscovery(MediaFormat(projection: .equirectangular180, stereoLayout: .sideBySide))
        #expect(rt.activeMediaFormatProvenance == .userOverride && rt.effectiveProjectionType == .equirectangular180 && rt.effectiveStereoLayout == .sideBySide
            && rt.effectiveMediaFormatInterpretation.source.contentKind == .rectilinear)

        let resCases: [(Bool, PlaybackPresentation, EffectiveMediaFormatPresentationResolution)] = [
            (true, .window, .present(.portal)), (true, .portal, .unchanged), (true, .docked, .present(.portal)), (true, .panorama, .unchanged),
            (false, .window, .unchanged), (false, .portal, .present(.window)), (false, .docked, .unchanged), (false, .panorama, .present(.window))
        ]
        for (pan, pres, exp) in resCases {
            let interp = MediaFormatInterpretationResolver.resolve(source: .init(contentKind: pan ? .halfEquirectangular : .rectilinear, projection: pan ? .equirectangular180 : .flat,
                stereoLayout: .mono), override: nil)
            #expect(EffectiveMediaFormatPresentationResolver.resolve(interp, from: pres) == exp)
        }

        let placeCases: [(PlaybackPresentation, PlaybackPresentation, PlaybackPresentation?, EffectiveMediaFormatPresentationPlacement)] = [
            (.portal, .window, nil, .placeDirectly(.panoramic)), (.window, .portal, nil, .placeDirectly(.flat)),
            (.portal, .window, .window, .transition(.portal)), (.window, .portal, .portal, .transition(.window)),
            (.portal, .docked, nil, .transition(.portal)), (.window, .panorama, nil, .transition(.window))
        ]
        for (t, c, a, exp) in placeCases {
            #expect(EffectiveMediaFormatPresentationPlacementPolicy.placement(target: t, current: c, attachedPresentation: a) == exp)
        }

        for (p, exp) in [(PlaybackPresentation.window, true), (.portal, true), (.docked, false), (.panorama, false)] {
            #expect(PlaybackPanelSettingsPolicy.showsVideoFormatEditor(for: p) == exp)
        }
        #expect(PlaybackPanelSettingsPolicy.showsPlacementControls(for: .docked) && PlaybackPanelSettingsPolicy.settingsAreAvailable(for: .docked))
        #expect(!PlaybackPanelSettingsPolicy.showsPlacementControls(for: .panorama) && !PlaybackPanelSettingsPolicy.settingsAreAvailable(for: .panorama))
        #expect(PlaybackPresentationAvailability.presentation(afterApplying: .standard) == .window)
        #expect(PlaybackPresentationAvailability.presentation(afterApplying: .init(projection: .equirectangular180, stereoLayout: .mono)) == .portal)

        let app = EnchronApplication(environment: [:])
        let onEntry = try #require(app.playbackLauncher.onPlaybackModeEntryStarted)
        let delivered = onEntry(.panorama, true)
        #expect(delivered == .panorama && app.playbackSessionModel.playbackPresentation == .portal && app.playbackSessionModel.presentationTransition == nil
            && app.playbackSessionModel.pendingSpatialPlatformEffect == nil)

        let settledRec = PresentationStateRecord(mediaSessionID: "technical-session-b", requestedMode: PlaybackPresentation.panorama.rawValue,
            phase: PlaybackPresentationSettlementPhase.settled.rawValue, platform: "visionOS", displayedPixelBuffer: true)
        #expect(PlaybackRuntime.presentationTransitionCanCommit(record: settledRec, presentation: .panorama, activeTechnicalSessionID: "technical-session-b", lifecycle: .paused))
        #expect(PlaybackRuntime.presentationTransitionCanCommit(record: settledRec, presentation: .panorama, activeTechnicalSessionID: "technical-session-b", lifecycle: .ended))
        #expect(!PlaybackRuntime.presentationTransitionCanCommit(record: settledRec, presentation: .panorama, activeTechnicalSessionID: "logical-session-a", lifecycle: .paused))
        let attRec = PresentationStateRecord(mediaSessionID: "technical-session-b", requestedMode: PlaybackPresentation.portal.rawValue,
            phase: PlaybackPresentationSettlementPhase.surfaceAttached.rawValue, platform: "visionOS")
        #expect(!PlaybackRuntime.presentationTransitionCanCommit(record: attRec, presentation: .portal, activeTechnicalSessionID: "technical-session-b", lifecycle: .ended))
        let noPixRec = PresentationStateRecord(mediaSessionID: "technical-session-b", requestedMode: PlaybackPresentation.panorama.rawValue,
            phase: PlaybackPresentationSettlementPhase.settled.rawValue, platform: "visionOS", displayedPixelBuffer: false)
        #expect(!PlaybackRuntime.presentationTransitionCanCommit(record: noPixRec, presentation: .panorama, activeTechnicalSessionID: "technical-session-b", lifecycle: .ended))

        let portRec = PresentationStateRecord(mediaSessionID: "technical-session-b", requestedMode: PlaybackPresentation.portal.rawValue,
            phase: PlaybackPresentationSettlementPhase.settled.rawValue, platform: "visionOS", displayedPixelBuffer: true)
        let curPix = PlaybackPresentationSurfacePixelIdentity(technicalSessionID: "technical-session-b", videoComponentRevision: 7, streamEpoch: 11)
        func acceptsPix(_ s: String? = "technical-session-b", r: UInt64 = 7, e: UInt64? = 11) -> Bool {
            PlaybackRuntime.presentationSurfacePixelIdentityIsCurrent(record: portRec, presentation: .portal, reported: .init(technicalSessionID: s, videoComponentRevision: r, streamEpoch: e),
                current: curPix, lifecycle: .playing)
        }
        #expect(acceptsPix() && !acceptsPix("technical-session-a") && !acceptsPix(r: 6) && !acceptsPix(e: 10))

        func rd(comp: Bool = true, imm: Bool = true, proj: Bool = true, view: Bool = true, spat: Bool = true, pix: Bool = false) -> SpatialPresentationReadiness {
            .init(componentIsReady: comp, immersiveModeMatches: imm, projectionIsAdopted: proj, viewingModeMatches: view, spatialModeMatches: spat, displayedPixelBuffer: pix)
        }
        let tr = PlaybackPresentationTransition(previousPresentation: .portal, targetPresentation: .panorama, previousEnvironment: .none, targetEnvironment: .none)
        let target = try #require(PortalToPanoramaRevealTarget(transition: tr, technicalSessionID: "technical-session", videoComponentRevision: 7, entityID: "panorama-entity"))
        for bad in [rd(comp: false), rd(imm: false), rd(proj: false), rd(view: false), rd(spat: false)] {
            var st = PortalToPanoramaTargetRevealState()
            let admitted = st.admit(target, when: bad)
            #expect(!bad.isReadyToRevealForPixelProof && !bad.isSettled && !admitted)
        }
        var revealState = PortalToPanoramaTargetRevealState()
        let prepOp = PlaybackPresentationTransitionAppearance.targetPreparationOpacity
        let firstAdmit = revealState.admit(target, when: rd())
        #expect(rd().isReadyToRevealForPixelProof && !rd().isSettled && firstAdmit)
        let secondAdmit = revealState.admit(target, when: rd())
        #expect(revealState.opacity(for: target, otherwise: prepOp) == 1 && !secondAdmit)
        #expect(!rd(pix: true).isReadyToRevealForPixelProof && rd(pix: true).isSettled)
        let otherTr = PlaybackPresentationTransition(previousPresentation: .portal, targetPresentation: .panorama, previousEnvironment: .none, targetEnvironment: .none)
        for changed in [
            try #require(PortalToPanoramaRevealTarget(transition: otherTr, technicalSessionID: "technical-session", videoComponentRevision: 7, entityID: "panorama-entity")),
            try #require(PortalToPanoramaRevealTarget(transition: tr, technicalSessionID: "replacement-technical-session", videoComponentRevision: 7, entityID: "panorama-entity")),
            try #require(PortalToPanoramaRevealTarget(transition: tr, technicalSessionID: "technical-session", videoComponentRevision: 8, entityID: "panorama-entity")),
            try #require(PortalToPanoramaRevealTarget(transition: tr, technicalSessionID: "technical-session", videoComponentRevision: 7, entityID: "replacement-panorama-entity"))
        ] {
            #expect(changed != target && revealState.opacity(for: changed, otherwise: prepOp) == prepOp)
        }
        #expect(PortalToPanoramaRevealTarget(transition: .init(previousPresentation: .window, targetPresentation: .docked, previousEnvironment: .none, targetEnvironment: .none),
            technicalSessionID: "technical-session", videoComponentRevision: 7, entityID: "panorama-entity") == nil)

        #expect(SpatialFirstFrameUpdateDrivePolicy.decide(surfaceCanStillSettle: true, currentRendererHasPixels: false) == .requestUpdate)
        #expect(SpatialFirstFrameUpdateDrivePolicy.decide(surfaceCanStillSettle: true, currentRendererHasPixels: true) == .firstFrameArrived)
        #expect(SpatialFirstFrameUpdateDrivePolicy.decide(surfaceCanStillSettle: false, currentRendererHasPixels: false) == .surfaceNoLongerViable)
        #expect(WindowPlaybackSurfaceGeometry.realityViewDepth(for: .window) == WindowPlaybackSurfaceGeometry.flatWindowDepth)
        #expect(WindowPlaybackSurfaceGeometry.realityViewDepth(for: .portal) == WindowPlaybackSurfaceGeometry.projectedPortalDepth && WindowPlaybackSurfaceGeometry.projectedPortalDepth > 0)
        #expect(EnchronApplication.mediaStateSuiteName(isUITesting: false, environment: ["ENCHRON_SPATIAL_ACCEPTANCE": "1",
            "ENCHRON_TEST_MEDIA_STATE_SUITE": "1"]) == "app.enchron.spatial-acceptance")
        #expect(EnchronApplication.mediaStateSuiteName(isUITesting: false, environment: ["ENCHRON_SPATIAL_ACCEPTANCE": "1"]) == nil)
        #expect(SpatialPlaybackSurfaceObservation.absent.accessibilityFields.contains("surfaceOpacity=0.0000"))

        typealias SP = SpatialPlaybackSurfaceSettlementPolicy
        #expect(SP.contentTypeMatches(projection: .equirectangular360, sourceContentKind: .rectilinear, provenance: .userOverride, observedContentType: "equirectangular"))
        #expect(SP.contentTypeMatches(projection: .equirectangular180, sourceContentKind: .rectilinear, provenance: .userOverride, observedContentType: "halfEquirectangular"))
        #expect(SP.contentTypeMatches(projection: .customAngle, sourceContentKind: .rectilinear, provenance: .userOverride, observedContentType: "equirectangular"))
        for bad in ["invalid", "unobserved", "halfEquirectangular"] {
            #expect(!SP.contentTypeMatches(projection: .equirectangular360, sourceContentKind: .rectilinear, provenance: .userOverride, observedContentType: bad))
        }
        #expect(SP.contentTypeMatches(projection: .flat, sourceContentKind: .parametricImmersive, provenance: .source, observedContentType: "parametricImmersive"))
        #expect(SP.contentTypeMatches(projection: .flat, sourceContentKind: .appleImmersiveVideo, provenance: .source, observedContentType: "immersive"))
        #expect(!SP.contentTypeMatches(projection: .flat, sourceContentKind: .appleImmersiveVideo, provenance: .source, observedContentType: "mono"))
        #expect(SP.explicitOverrideAdoptionIsConfirmed(projection: .equirectangular180, stereoLayout: .sideBySide, provenance: .userOverride, acceptedRendererProjectionKind: "HalfEquirectangular",
            desiredImmersiveViewingMode: "progressive", observedImmersiveViewingMode: "progressive", observedViewingMode: "stereo"))
        #expect(!SP.explicitOverrideAdoptionIsConfirmed(projection: .equirectangular180, stereoLayout: .sideBySide, provenance: .source, acceptedRendererProjectionKind: "HalfEquirectangular",
            desiredImmersiveViewingMode: "progressive", observedImmersiveViewingMode: "progressive", observedViewingMode: "stereo"))
        #expect(!SP.explicitOverrideAdoptionIsConfirmed(projection: .equirectangular180, stereoLayout: .sideBySide, provenance: .userOverride, acceptedRendererProjectionKind: "Equirectangular",
            desiredImmersiveViewingMode: "progressive", observedImmersiveViewingMode: "progressive", observedViewingMode: "stereo"))
        #expect(SpatialPresentationRefreshTrigger.allCases == [.viewingModeDidChange, .immersiveViewingModeDidChange, .immersiveViewingModeDidTransition, .spatialVideoModeDidChange,
            .renderingStatusDidChange, .contentTypeDidChange])
        #expect(!SP.viewingModeMatches(stereoLayout: .mono, observedViewingMode: nil, requiresObservedMode: true))
        #expect(SP.viewingModeMatches(stereoLayout: .mono, observedViewingMode: "mono", requiresObservedMode: true))
        #expect(!SP.viewingModeMatches(stereoLayout: .mono, observedViewingMode: "stereo", requiresObservedMode: true))
        #expect(SP.viewingModeMatches(stereoLayout: .mono, observedViewingMode: nil, requiresObservedMode: false))
        #expect(!SP.viewingModeMatches(stereoLayout: .sideBySide, observedViewingMode: nil))
        #expect(SP.viewingModeMatches(stereoLayout: .topBottom, observedViewingMode: "stereo"))
        #expect(SP.viewingModeMatches(stereoLayout: .multiview, observedViewingMode: "stereo"))
        #expect(!SP.viewingModeMatches(stereoLayout: .multiview, observedViewingMode: "mono"))
        #expect(SP.immersiveViewingModeMatches(contentIsPanoramic: false, requiresTransitionConfirmation: true, desiredImmersiveViewingMode: "portal", observedImmersiveViewingMode: nil))
        #expect(!SP.immersiveViewingModeMatches(contentIsPanoramic: true, requiresTransitionConfirmation: true, desiredImmersiveViewingMode: "portal", observedImmersiveViewingMode: nil))
        #expect(SP.immersiveViewingModeMatches(contentIsPanoramic: true, requiresTransitionConfirmation: true, desiredImmersiveViewingMode: "portal", observedImmersiveViewingMode: "portal"))
        #expect(SP.immersiveViewingModeMatches(contentIsPanoramic: true, requiresTransitionConfirmation: false, desiredImmersiveViewingMode: "portal", observedImmersiveViewingMode: nil))

        #expect(SpatialImmersiveSpacePolicy.progressiveImmersionRange == (0.3...1.0))
        #expect(SpatialImmersiveSpacePolicy.openingInitialAmount(for: .environment, lastObservedAmount: nil) == nil)
        #expect(SpatialImmersiveSpacePolicy.openingInitialAmount(for: .environment, lastObservedAmount: 0.62) == 0.62)
        #expect(SpatialImmersiveSpacePolicy.openingInitialAmount(for: .playback(.docked), lastObservedAmount: 0.62) == 0.62)
        #expect(SpatialImmersiveSpacePolicy.openingInitialAmount(for: .playback(.panorama), lastObservedAmount: 0.62) == 1.0)
        #expect(SpatialImmersiveSpacePolicy.normalized(-1.0) == 0.3 && SpatialImmersiveSpacePolicy.normalized(2.0) == 1.0)

        let sessionModel = PlaybackSessionModel()
        sessionModel.prepareColdPlaybackLaunch(for: .panoramic)
        sessionModel.recordImmersionAmount(0.62)
        try sessionModel.activateEnvironment(.ocean, effect: .dark)
        _ = try sessionModel.requestPlaybackPresentation(.panorama, mediaSessionID: "test-media-session", wasPlaying: true)
        _ = try completePendingEffect(sessionModel)
        sessionModel.recordImmersionAmount(0.41)
        _ = try sessionModel.requestPlaybackPresentation(.portal, mediaSessionID: "test-media-session", wasPlaying: true)
        _ = try completePendingEffect(sessionModel)
        #expect(sessionModel.playbackPresentation == .portal && sessionModel.immersiveSpaceOpeningInitialAmount == 0.62 && sessionModel.immersiveSpaceStyleRevision == 1)
    }

    @Test("renderer binding, transition gates, loading visibility, transition appearance, seek presentation, and observations")
    func bindingAppearanceSeekAndObservationContracts() throws {
        typealias Bind = PlaybackPresentationRendererBindingPolicy
        for (hosted, settled) in [(PlaybackPresentation.portal, PlaybackPresentation.panorama), (.window, .docked)] {
            #expect(!Bind.shouldBindRenderer(for: hosted, settledPresentation: settled, previousPresentation: nil, targetPresentation: nil, sourceRendererMayRelease: false,
                targetRendererMayBind: false))
            #expect(Bind.shouldBindRenderer(for: hosted, settledPresentation: hosted, previousPresentation: nil, targetPresentation: nil, sourceRendererMayRelease: false,
                targetRendererMayBind: false))
        }
        for target: PlaybackPresentation in [.panorama, .docked] {
            #expect(Bind.shouldBindRenderer(for: .window, settledPresentation: .window, previousPresentation: .window, targetPresentation: target, sourceRendererMayRelease: false,
                targetRendererMayBind: false))
            #expect(!Bind.shouldBindRenderer(for: .window, settledPresentation: .window, previousPresentation: .window, targetPresentation: target, sourceRendererMayRelease: true,
                targetRendererMayBind: false))
        }
        #expect(!Bind.shouldBindRenderer(for: .window, settledPresentation: .panorama, previousPresentation: .panorama, targetPresentation: .window, sourceRendererMayRelease: false,
            targetRendererMayBind: false))
        #expect(!Bind.shouldBindRenderer(for: .window, settledPresentation: .panorama, previousPresentation: .panorama, targetPresentation: .window, sourceRendererMayRelease: true,
            targetRendererMayBind: false))
        #expect(Bind.shouldBindRenderer(for: .window, settledPresentation: .panorama, previousPresentation: .panorama, targetPresentation: .window, sourceRendererMayRelease: true,
            targetRendererMayBind: true))
        #expect(Bind.shouldBindRenderer(for: .portal, settledPresentation: .portal, previousPresentation: .portal, targetPresentation: .panorama, sourceRendererMayRelease: false,
            targetRendererMayBind: false))
        #expect(!Bind.shouldBindRenderer(for: .panorama, settledPresentation: .portal, previousPresentation: .portal, targetPresentation: .panorama, sourceRendererMayRelease: false,
            targetRendererMayBind: false))
        #expect(!Bind.shouldBindRenderer(for: .portal, settledPresentation: .portal, previousPresentation: .portal, targetPresentation: .panorama, sourceRendererMayRelease: true,
            targetRendererMayBind: false))
        #expect(Bind.shouldBindRenderer(for: .panorama, settledPresentation: .portal, previousPresentation: .portal, targetPresentation: .panorama, sourceRendererMayRelease: true,
            targetRendererMayBind: true))
        #expect(!Bind.shouldBindRenderer(for: .portal, settledPresentation: .panorama, previousPresentation: .panorama, targetPresentation: .portal, sourceRendererMayRelease: false,
            targetRendererMayBind: false))
        #expect(Bind.shouldBindRenderer(for: .portal, settledPresentation: .panorama, previousPresentation: .panorama, targetPresentation: .portal, sourceRendererMayRelease: true,
            targetRendererMayBind: true))
        for rel in [false, true] {
            #expect(Bind.shouldBindRenderer(for: .window, settledPresentation: .window, previousPresentation: .window, targetPresentation: .portal, sourceRendererMayRelease: rel,
                targetRendererMayBind: false))
            #expect(Bind.shouldBindRenderer(for: .portal, settledPresentation: .window, previousPresentation: .window, targetPresentation: .portal, sourceRendererMayRelease: rel,
                targetRendererMayBind: false))
        }

        let gateModel = PlaybackSessionModel()
        gateModel.prepareColdPlaybackLaunch(for: .panoramic)
        gateModel.showControls = true
        _ = try gateModel.requestPlaybackPresentation(.panorama, mediaSessionID: "test-media-session", wasPlaying: true)
        #expect(gateModel.pendingSpatialPlatformEffect?.effect == .enterImmersivePlayback(.panoramic) && !gateModel.showControls)
        #expect(!gateModel.presentationSourceRendererMayRelease && !gateModel.presentationTargetRendererMayBind && !gateModel.presentationVisualCutoverMayBegin)
        #expect(!gateModel.beginPresentationVisualCutover() && !gateModel.allowPresentationTargetRendererBinding() && gateModel.allowPresentationSourceRendererRelease())
        #expect(!gateModel.presentationTargetRendererMayBind && gateModel.allowPresentationTargetRendererBinding() && !gateModel.presentationVisualCutoverMayBegin && !gateModel.showControls)
        #expect(gateModel.beginPresentationVisualCutover() && gateModel.presentationVisualCutoverMayBegin && !gateModel.showControls)
        gateModel.finishPresentationVisualCutover(); #expect(!gateModel.showControls)

        let cardSession = PlaybackSessionModel(playbackPresentationModel: try settledModel(in: .docked))
        #expect(try cardSession.requestEnvironmentCard(mediaSessionID: "test-media-session", wasPlaying: true))
        #expect(cardSession.presentationTransition?.targetPresentation == .window
            && cardSession.presentationTransitionRemainingTime(until: PlaybackPresentationTransitionAppearance.sourceFadeDuration) != nil)
        #expect(!cardSession.presentationSourceRendererMayRelease && !cardSession.presentationTargetRendererMayBind && !cardSession.presentationVisualCutoverMayBegin)

        #expect(!WindowPlaybackLoadingVisibility.shouldShow(hasPlaybackError: false, loadingVisibility: .loading, isPresentationTransitionActive: true))
        #expect(WindowPlaybackLoadingVisibility.shouldShow(hasPlaybackError: false, loadingVisibility: .loading, isPresentationTransitionActive: false))
        #expect(!WindowPlaybackLoadingVisibility.shouldShow(hasPlaybackError: false, loadingVisibility: .none, isPresentationTransitionActive: false))
        #expect(!WindowPlaybackLoadingVisibility.shouldShow(hasPlaybackError: true, loadingVisibility: .loading, isPresentationTransitionActive: false))
        let visibleStages: [PlaybackLoadingStage] = [.starved, .seeking, .recovering, .opening, .switchingAudioTrack]
        for p in PlaybackPresentation.allCases {
            for st in PlaybackLoadingStage.allCases {
                #expect(ImmersivePlaybackStallIndicatorPlacement.isVisible(loadingStage: st, presentation: p, transitionIsActive: false) == (visibleStages.contains(st) && p.usesImmersiveSpace))
                #expect(!ImmersivePlaybackStallIndicatorPlacement.isVisible(loadingStage: st, presentation: p, transitionIsActive: true))
            }
            #expect(!ImmersivePlaybackStallIndicatorPlacement.isVisible(loadingStage: nil, presentation: p, transitionIsActive: false))
        }

        typealias App = PlaybackPresentationTransitionAppearance
        let wToP = PlaybackPresentationTransition(previousPresentation: .window, targetPresentation: .panorama, previousEnvironment: .none, targetEnvironment: .none)
        let pToW = PlaybackPresentationTransition(previousPresentation: .panorama, targetPresentation: .window, previousEnvironment: .none, targetEnvironment: .none)
        #expect(App.opacity(for: .window, settledPresentation: .window, transition: wToP, visualCutoverMayBegin: false) == 1)
        #expect(App.windowVideoEntityOpacity(for: .window, settledPresentation: .window, transition: wToP, visualCutoverMayBegin: true) == 1)
        #expect(!App.acceptsInput(for: .window, settledPresentation: .window, transition: wToP))
        #expect(App.opacity(for: .panorama, settledPresentation: .window, transition: wToP, visualCutoverMayBegin: false) == App.targetPreparationOpacity)
        #expect(App.opacity(for: .window, settledPresentation: .window, transition: wToP, visualCutoverMayBegin: true) == 0)
        #expect(App.opacity(for: .panorama, settledPresentation: .window, transition: wToP, visualCutoverMayBegin: true) == 1)
        #expect(App.windowSceneHostOpacity(for: .window, settledPresentation: .panorama, transition: pToW) == 1)
        #expect(!App.acceptsInput(for: .panorama, settledPresentation: .window, transition: wToP))
        #expect(App.opacity(for: .panorama, settledPresentation: .panorama, transition: nil) == 1 && App.acceptsInput(for: .panorama, settledPresentation: .panorama, transition: nil))

        typealias Seek = PlaybackSeekPresentation
        #expect(Seek.displayProgress(isDragging: false, isTimelineDragging: false, localProgress: 0.82, pendingTarget: nil, liveProgress: 0.18) == 0.18)
        #expect(Seek.displayProgress(isDragging: false, isTimelineDragging: false, localProgress: 0.82, pendingTarget: nil, liveProgress: nil) == 0.82)
        #expect(Seek.elapsedSeconds(for: 0.5, duration: 100) == 50 && Seek.elapsedSeconds(for: 0.5, duration: 0) == nil)
        let tgt = Seek.pendingTarget(for: 0.62, livePositionAvailable: true)
        #expect(tgt == 0.62 && Seek.pendingTarget(for: 0.62, livePositionAvailable: false) == nil)
        #expect(Seek.displayProgress(isDragging: false, isTimelineDragging: false, localProgress: tgt ?? 0, pendingTarget: tgt, liveProgress: 0.30) == 0.62)
        #expect(!Seek.pendingTargetHasSettled(0.62, observedProgress: 0.30, durationSeconds: 7200))
        #expect(Seek.pendingTargetHasSettled(0.62, observedProgress: 0.62, durationSeconds: 7200))
        #expect(Seek.pendingTargetHasSettled(0.62, observedProgress: 0.62 - (1.0 / 24.0) / 7200, durationSeconds: 7200))
        #expect(Seek.pendingTargetHasSettled(0.62, observedProgress: 0.58, durationSeconds: 5))
        #expect(!Seek.pendingTargetHasSettled(0.62, observedProgress: 0.58, durationSeconds: 30) && !Seek.pendingTargetHasSettled(0.62, observedProgress: nil, durationSeconds: 30))
        let drag = Seek.scrubDrag(beginningAt: 100, displayProgress: 0.10)
        #expect(drag.startProgress == 0.10 && Seek.displayProgress(isDragging: true, isTimelineDragging: false, localProgress: drag.startProgress, pendingTarget: nil, liveProgress: 0.10) == 0.10)
        #expect(Seek.progress(of: drag, at: 400, travelWidth: 600) == 0.60 && Seek.progress(of: drag, at: 250, travelWidth: 600) == 0.35)
        #expect(Seek.progress(of: drag, at: -1_000, travelWidth: 600) == 0 && Seek.progress(of: drag, at: 10_000, travelWidth: 600) == 1 && Seek.progress(of: drag, at: 400, travelWidth: 0) == 0.10)
        #expect(Seek.scrubDrag(beginningAt: 0, displayProgress: 1.4).startProgress == 1)
        for (x, exp): (CGFloat, CGFloat) in [(10, 0), (340, 0.5), (670, 1), (-40, 0), (720, 1)] {
            #expect(Seek.target(at: x, travelWidth: 660, thumbDiameter: 20) == exp)
        }

        #expect(SpatialPlatformEffectCoordinator.invalidatedMediaSessionID(for: .ended(id: "session-a")) == "session-a")
        #expect(SpatialPlatformEffectCoordinator.invalidatedMediaSessionID(for: .replaced(previousID: "session-a", currentID: "session-b")) == "session-a")
        #expect(SpatialPlatformEffectCoordinator.invalidatedMediaSessionID(for: .activated(id: "session-b")) == nil)

        var immObs = SpatialPlatformImmersiveSpaceObservation()
        immObs.record(.open); let rA = immObs.revision
        #expect(!immObs.confirms(.closed, after: rA))
        immObs.record(.closed); #expect(immObs.confirms(.closed, after: rA))
        let rB = immObs.revision; #expect(!immObs.confirms(.open, after: rB))
        immObs.record(.open); #expect(immObs.confirms(.open, after: rB))

        var winObs = SpatialPlatformWindowObservation()
        winObs.record(.open, for: .main)
        #expect(winObs.residency(for: .player) == nil && winObs.revision(for: .player) == 0)
        winObs.record(.open, for: .player)
        #expect(winObs.residency(for: .player) == .open && winObs.revision(for: .player) == 1 && winObs.residency(for: .main) == .open && winObs.revision(for: .main) == 1)
        winObs.record(.closed, for: .player)
        #expect(winObs.residency(for: .player) == .closed && winObs.revision(for: .player) == 2 && winObs.residency(for: .main) == .open && winObs.revision(for: .main) == 1)

        let lcModel = PlaybackSessionModel()
        _ = lcModel.receiveSpatialPlatformResult(.immersiveSpaceAppeared); #expect(lcModel.immersiveSpaceLifecycleRevision == 1)
        _ = lcModel.receiveSpatialPlatformResult(.environmentCardAppeared); #expect(lcModel.immersiveSpaceLifecycleRevision == 1)
        _ = lcModel.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(nil)); #expect(lcModel.immersiveSpaceLifecycleRevision == 2)
    }

    @Test("execution lease registry, transport availability, seek intent matrix, and output verification")
    func executionLeaseTransportSeekAndOutputVerification() throws {
        let model = PlaybackPresentationModel()
        var reg = SpatialPlatformExecutionLeaseRegistry<String>()
        var actions: [String] = []
        reg.register("root", id: UUID())
        model.prepareColdPlaybackLaunch(for: .panoramic)
        _ = try model.requestPresentation(.panorama, playbackContext: playingContext())
        let reqA = try #require(model.pendingSpatialPlatformEffect)
        let claimAOpt = reg.claim(requestID: reqA.id, mediaSessionID: reqA.playbackTransportPlan?.mediaSessionID)
        let claimA = try #require(claimAOpt)
        #expect(model.claimSpatialPlatformEffect(reqA.id, executionID: claimA.lease.executionID))
        if reg.isLive(claimA.lease), model.isSpatialPlatformEffectCurrent(reqA.id, executionID: claimA.lease.executionID) { actions.append("A-before-suspension") }
        model.requestStoppedPlaybackCleanup()
        _ = reg.invalidateActiveExecution()
        let reqB = try #require(model.pendingSpatialPlatformEffect)
        #expect(reqB.id != reqA.id && !reg.isLive(claimA.lease) && !model.isSpatialPlatformEffectCurrent(reqA.id, executionID: claimA.lease.executionID))
        if reg.isLive(claimA.lease) { actions.append("A-after-invalidation") }
        let claimBOpt = reg.claim(requestID: reqB.id, mediaSessionID: nil)
        let claimB = try #require(claimBOpt)
        #expect(model.claimSpatialPlatformEffect(reqB.id, executionID: claimB.lease.executionID) && !model.claimSpatialPlatformEffect(reqB.id, executionID: UUID()))
        actions.append("B")
        #expect(model.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: reqA.id, executionID: claimA.lease.executionID, mediaSessionID: reqA.playbackTransportPlan?.mediaSessionID,
            outcome: .succeeded))) == .ignored)
        #expect(model.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: reqB.id, executionID: claimB.lease.executionID, outcome: .succeeded))) == .effectCompleted)
        #expect(actions == ["A-before-suspension", "B"])

        var r2 = SpatialPlatformExecutionLeaseRegistry<String>()
        let root1 = UUID(); let root2 = UUID(); let rid = UUID()
        r2.register("first-root", id: root1)
        let c1Opt = r2.claim(requestID: rid, mediaSessionID: nil)
        let c1 = try #require(c1Opt)
        let unreg1 = r2.unregister(id: root1)
        #expect(unreg1 == nil && r2.registeredCapabilityCount == 0 && r2.isLive(c1.lease))
        r2.register("second-root", id: root2)
        let dupClaim2 = r2.claim(requestID: rid, mediaSessionID: nil)
        #expect(r2.registeredCapabilityCount == 1 && r2.currentCapability == "second-root" && r2.isLive(c1.lease) && dupClaim2 == nil)
        r2.finish(c1.lease); #expect(!r2.isLive(c1.lease))
        let c2Opt = r2.claim(requestID: rid, mediaSessionID: nil)
        let c2 = try #require(c2Opt)
        #expect(c2.capability == "second-root" && c2.lease.executionID != c1.lease.executionID)

        var r3 = SpatialPlatformExecutionLeaseRegistry<String>()
        let resID = UUID()
        r3.register("before", id: resID, makePreferred: true)
        let ocOpt = r3.claim(requestID: rid, mediaSessionID: nil)
        let oc = try #require(ocOpt)
        let unreg3 = r3.unregister(id: resID)
        let r3Count0 = r3.registeredCapabilityCount
        let regAfter = r3.register("after", id: resID, makePreferred: true)
        let dupClaim3 = r3.claim(requestID: rid, mediaSessionID: nil)
        #expect(unreg3 == nil && r3Count0 == 0 && regAfter == nil && r3.registeredCapabilityCount == 1 && r3.currentCapability == "after" && r3.isLive(oc.lease) && dupClaim3 == nil)
        r3.finish(oc.lease)
        let ncOpt = r3.claim(requestID: UUID(), mediaSessionID: nil)
        let nc = try #require(ncOpt)
        #expect(nc.capability == "after" && nc.lease.executionID != oc.lease.executionID)

        #expect(!SpatialPlatformExecutionDrainPolicy.shouldDrainAfterFinish(executedRequestID: rid, pendingRequestID: rid))
        #expect(!SpatialPlatformExecutionDrainPolicy.shouldDrainAfterFinish(executedRequestID: rid, pendingRequestID: nil))
        #expect(SpatialPlatformExecutionDrainPolicy.shouldDrainAfterFinish(executedRequestID: rid, pendingRequestID: UUID()))

        var r4 = SpatialPlatformExecutionLeaseRegistry<String>()
        let mID = UUID(); let iID = UUID(); let pID = UUID()
        r4.register("main-root", id: mID)
        let mcOpt = r4.claim(requestID: rid, mediaSessionID: nil)
        let mc = try #require(mcOpt)
        r4.register("immersive-root", id: iID)
        r4.register("resident-root", id: pID, makePreferred: true)
        #expect(r4.currentCapability == "resident-root" && r4.isLive(mc.lease))
        r4.unregister(id: pID, preferredFallbackID: mID)
        #expect(r4.currentCapability == "main-root" && r4.isLive(mc.lease))

        let repT = PlaybackTransportAvailability(lifecycle: .ended)
        #expect(repT.primaryAction == .replay && repT.primaryActionEnabled && !repT.canSkipForward && !repT.canStepForward)
        let nextT = PlaybackTransportAvailability(lifecycle: .ended, endedAffordance: .playNext(available: true))
        #expect(nextT.primaryAction == .playNext && nextT.primaryActionEnabled && !nextT.canSkipForward && !nextT.canStepForward)
        let noNextT = PlaybackTransportAvailability(lifecycle: .ended, endedAffordance: .playNext(available: false))
        #expect(noNextT.primaryAction == .playNext && !noNextT.primaryActionEnabled)
        let waitT = PlaybackTransportAvailability(lifecycle: .playing, dataIsReady: false)
        let rdyT = PlaybackTransportAvailability(lifecycle: .playing)
        #expect(waitT.primaryAction == .pause && !waitT.primaryActionEnabled && waitT.isWaitingForData && rdyT.primaryAction == .pause && rdyT.primaryActionEnabled && !rdyT.isWaitingForData)

        let seekCases: [(PlaybackSeekEvent, ProductPlaybackLifecycle, PlaybackAfterSeekIntent)] = [
            (.progressBar, .playing, .preserveCurrentPlaybackIntent), (.progressBar, .paused, .preserveCurrentPlaybackIntent),
            (.skip, .playing, .preserveCurrentPlaybackIntent), (.skip, .paused, .preserveCurrentPlaybackIntent),
            (.precisionTimeline, .playing, .pause), (.precisionTimeline, .paused, .pause), (.frameStep, .playing, .pause), (.frameStep, .paused, .pause),
            (.progressBar, .ended, .pause), (.skip, .ended, .pause), (.precisionTimeline, .ended, .pause), (.frameStep, .ended, .pause)
        ]
        for (ev, lc, exp) in seekCases { #expect(PlaybackSeekPolicy.intent(for: ev, lifecycle: lc, targetBoundary: .beforeEnd) == exp) }
        for ev in PlaybackSeekEvent.allCases {
            for lc: ProductPlaybackLifecycle in [.playing, .paused, .ended] {
                #expect(PlaybackSeekPolicy.intent(for: ev, lifecycle: lc, targetBoundary: .end) == .ended)
            }
        }

        var obs = completeOutputObservation()
        obs.decoderBootstrapComplete = false; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .decoderBootstrap)
        obs.decoderBootstrapComplete = true; obs.actualTimebaseRate = 0; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .timelineRate)
        obs.actualTimebaseRate = 1; obs.displayedPixelBuffer = false; obs.audioSessionActive = false; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .displayedVideo)
        obs.displayedPixelBuffer = true; obs.audioRendererStatus = "unknown"; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .audioRenderer)
        obs.audioRendererStatus = "rendering"; obs.audioRendererMuted = true; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .audioRenderer)
        obs.audioRendererMuted = false; obs.audioRendererVolume = 0; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .audioRenderer)
        obs.audioRendererVolume = 1; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .audioSession)
        obs.audioSessionActive = true; obs.audioSessionOutputPortTypes = []; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .audioRoute)
        obs.audioSessionOutputPortTypes = ["BuiltInSpeaker"]; obs.systemOutputVolume = 0; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .audioRoute)
        obs.lifecycle = .paused; obs.actualTimebaseRate = 0; #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: obs) == .ready)

        let prev = completeOutputObservation(capturedAt: Date(timeIntervalSince1970: 100), position: 10, videoSamples: 100, audioSamples: 200)
        let curr = completeOutputObservation(capturedAt: Date(timeIntervalSince1970: 101), position: 11, videoSamples: 130, audioSamples: 240)
        #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: curr) == .secondObservation)
        #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: curr, previous: prev) == .ready)

        var endedObs = completeOutputObservation()
        endedObs.lifecycle = .ended; endedObs.displayedPixelBuffer = false; endedObs.audioSessionActive = false
        #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: endedObs) == .ready)
        endedObs.displayedPixelBuffer = true
        #expect(PlaybackOutputVerification.firstIncompleteBoundary(current: endedObs) == .endedImageClearance)
    }

    @Test("Every ordered presentation pair produces its exact effect or rejection, and paused legal requests carry no resume")
    func orderedPresentationPairMatrix() throws {
        let matrix: [(PlaybackPresentation, PlaybackPresentation, SpatialPlatformEffect?, PlaybackPresentationTransitionError?)] = [
            (.window, .window, nil, .alreadyPresented),
            (.window, .docked, .enterImmersivePlayback(.flat), nil),
            (.window, .portal, .swapWindowPlaybackProjection(to: .panoramic), nil),
            (.window, .panorama, nil, .illegalEdge(source: .window, target: .panorama)),
            (.docked, .window, .exitImmersivePlayback(.flat, keepsEnvironmentOpen: false), nil),
            (.docked, .docked, nil, .alreadyPresented),
            (.docked, .portal, .exitImmersivePlayback(.panoramic, keepsEnvironmentOpen: false), nil),
            (.docked, .panorama, nil, .illegalEdge(source: .docked, target: .panorama)),
            (.portal, .window, .swapWindowPlaybackProjection(to: .flat), nil),
            (.portal, .docked, nil, .illegalEdge(source: .portal, target: .docked)),
            (.portal, .portal, nil, .alreadyPresented),
            (.portal, .panorama, .enterImmersivePlayback(.panoramic), nil),
            (.panorama, .window, .exitImmersivePlayback(.flat, keepsEnvironmentOpen: false), nil),
            (.panorama, .docked, nil, .illegalEdge(source: .panorama, target: .docked)),
            (.panorama, .portal, .exitImmersivePlayback(.panoramic, keepsEnvironmentOpen: false), nil),
            (.panorama, .panorama, nil, .alreadyPresented)
        ]
        for (src, dst, expEffect, expErr) in matrix {
            let sid = "\(src.rawValue)-to-\(dst.rawValue)"
            let m = try settledModel(in: src)
            do {
                let tr = try m.requestPresentation(dst, environment: dst == .docked ? .quietRoom : nil, playbackContext: playingContext(mediaSessionID: sid))
                #expect(expErr == nil && tr.previousPresentation == src && tr.targetPresentation == dst && m.pendingSpatialPlatformEffect?.effect == expEffect)
                #expect(m.pendingSpatialPlatformEffect?.playbackTransportPlan?.beforeEffect == nil
                    && m.pendingSpatialPlatformEffect?.playbackTransportPlan?.afterSuccess == .resume(mediaSessionID: sid)
                        && m.pendingSpatialPlatformEffect?.playbackTransportPlan?.afterFailure == nil)
            } catch let error as PlaybackPresentationTransitionError {
                #expect(error == expErr && expEffect == nil && m.presentation == src && m.transition == nil && m.pendingSpatialPlatformEffect == nil)
            }
        }
        for (src, dst): (PlaybackPresentation, PlaybackPresentation) in [(.window, .docked), (.docked, .window), (.window, .portal), (.portal, .window), (.portal, .panorama), (.panorama, .portal)] {
            let m = try settledModel(in: src)
            _ = try m.requestPresentation(dst, environment: dst == .docked ? .quietRoom : nil, playbackContext: .init(mediaSessionID: "paused-\(src.rawValue)-\(dst.rawValue)", wasPlaying: false))
            #expect(m.pendingSpatialPlatformEffect?.playbackTransportPlan?.beforeEffect == nil && m.pendingSpatialPlatformEffect?.playbackTransportPlan?.afterSuccess == nil
                && m.pendingSpatialPlatformEffect?.playbackTransportPlan?.afterFailure == nil)
        }
    }

    @Test("Docked, Panorama, Portal, stop cleanup, invalidation, system collapse, and Environment Card state machine")
    func presentationModelStateMachineContracts() throws {
        let m1 = PlaybackPresentationModel()
        try m1.activateEnvironment(.ocean, effect: .dark)
        _ = try m1.requestPresentation(.docked, environment: .tidal, effect: .light, playbackContext: playingContext())
        let req1 = try #require(m1.pendingSpatialPlatformEffect)
        #expect(try completePendingEffect(m1) == .presentationCommitted(.docked))
        #expect(m1.snapshot.presentation == .docked && m1.snapshot.environmentContext == .active(environment: .tidal, effect: .light))
        #expect(m1.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: req1.id, executionID: UUID(), mediaSessionID: req1.playbackTransportPlan?.mediaSessionID,
            outcome: .succeeded))) == .ignored)
        #expect(throws: PlaybackPresentationTransitionError.dockedPresentationRequiresEnvironment) { try m1.deactivateEnvironment() }
        _ = try m1.requestPresentation(.window, playbackContext: playingContext())
        #expect(try completePendingEffect(m1, outcome: .failed(.mainWindowUnavailable)) == .presentationRolledBack(.mainWindowUnavailable))
        #expect(m1.presentation == .docked && m1.environmentContext == .active(environment: .tidal, effect: .light))
        _ = try m1.requestPresentation(.window, playbackContext: playingContext())
        _ = try completePendingEffect(m1)
        #expect(m1.presentation == .window && m1.environmentContext == .active(environment: .ocean, effect: .dark))

        let m2 = PlaybackPresentationModel()
        #expect(throws: PlaybackPresentationTransitionError.dockedPresentationRequiresEnvironment) {
            _ = try m2.requestPresentation(.docked, effect: .dark, playbackContext: playingContext())
        }
        #expect(m2.presentation == .window && m2.environmentContext == .none)
        _ = try m2.requestPresentation(.docked, environment: .quietRoom, effect: .dark, playbackContext: playingContext())
        _ = try completePendingEffect(m2, outcome: .failed(.playbackPauseFailed))
        #expect(m2.presentation == .window && m2.environmentContext == .none)
        _ = try m2.requestPresentation(.docked, environment: .quietRoom, playbackContext: playingContext())
        _ = try completePendingEffect(m2)
        #expect(m2.presentation == .docked && m2.environmentContext == .active(environment: .quietRoom, effect: nil))
        _ = try m2.requestPresentation(.window, playbackContext: playingContext())
        #expect(m2.pendingSpatialPlatformEffect?.effect == .exitImmersivePlayback(.flat, keepsEnvironmentOpen: false))
        _ = try completePendingEffect(m2)
        #expect(m2.presentation == .window && m2.environmentContext == .none)

        let m3 = PlaybackPresentationModel()
        let ocean = EnvironmentContext.active(environment: .ocean, effect: .dark)
        try m3.activateEnvironment(.ocean, effect: .dark)
        _ = try m3.requestPresentation(.portal, playbackContext: playingContext()); _ = try completePendingEffect(m3)
        _ = try m3.requestPresentation(.panorama, playbackContext: playingContext())
        let staleReq = try #require(m3.pendingSpatialPlatformEffect)
        #expect(try completePendingEffect(m3, outcome: .failed(.spatialPlaybackSurfaceUnavailable)) == .presentationRolledBack(.spatialPlaybackSurfaceUnavailable))
        #expect(m3.presentation == .portal && m3.environmentContext == ocean && m3.transition == nil)
        let enterPan = try m3.requestPresentation(.panorama, playbackContext: playingContext())
        #expect(enterPan.previousEnvironment == ocean && enterPan.targetEnvironment == .none)
        let curReq = try #require(m3.pendingSpatialPlatformEffect)
        #expect(m3.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: staleReq.id, executionID: UUID(), mediaSessionID: staleReq.playbackTransportPlan?.mediaSessionID,
            outcome: .succeeded))) == .ignored)
        #expect(m3.pendingSpatialPlatformEffect?.id == curReq.id)
        #expect(throws: PlaybackPresentationTransitionError.transitionInFlight) { try m3.requestPresentation(.docked, playbackContext: playingContext()) }
        _ = try completePendingEffect(m3)
        #expect(m3.presentation == .panorama && m3.environmentContext == .none)
        #expect(throws: PlaybackPresentationTransitionError.environmentCardUnavailableInPanorama) { try m3.requestEnvironmentCard() }
        let leavePan = try m3.requestPresentation(.portal, playbackContext: playingContext())
        #expect(leavePan.previousEnvironment == .none && leavePan.targetEnvironment == ocean)
        #expect(m3.pendingSpatialPlatformEffect?.effect == .exitImmersivePlayback(.panoramic, keepsEnvironmentOpen: true))
        _ = try completePendingEffect(m3)
        #expect(m3.presentation == .portal && m3.environmentContext == ocean)

        let m4 = PlaybackPresentationModel()
        try m4.activateEnvironment(.ocean, effect: .dark)
        _ = try m4.requestPresentation(.docked, environment: .ocean, effect: .dark, playbackContext: playingContext())
        _ = try completePendingEffect(m4)
        m4.requestStoppedPlaybackCleanup()
        #expect(m4.pendingSpatialPlatformEffect?.effect == .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: true))
        _ = try completePendingEffect(m4)
        #expect(m4.presentation == .window && m4.environmentContext == ocean && m4.transition == nil)

        for inFlight in [false, true] {
            let m = PlaybackPresentationModel()
            try m.activateEnvironment(.ocean, effect: .dark)
            _ = try m.requestPresentation(.docked, environment: .quietRoom, playbackContext: playingContext())
            if !inFlight { _ = try completePendingEffect(m) }
            m.requestStoppedPlaybackCleanup(closesEnvironment: true)
            #expect(m.presentation == .window && m.environmentContext == .none && m.transition == nil
                && m.pendingSpatialPlatformEffect?.effect == .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: false))
            _ = try completePendingEffect(m)
            #expect(m.presentation == .window && m.environmentContext == .none)
        }

        let m5 = PlaybackPresentationModel()
        _ = try m5.requestPresentation(.docked, environment: .quietRoom, effect: .dark, playbackContext: playingContext())
        _ = try completePendingEffect(m5)
        m5.requestStoppedPlaybackCleanup()
        #expect(m5.pendingSpatialPlatformEffect?.effect == .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: false))
        _ = try completePendingEffect(m5)
        #expect(m5.presentation == .window && m5.environmentContext == .none)

        let m6 = PlaybackPresentationModel()
        try m6.activateEnvironment(.ocean, effect: .dark)
        _ = try m6.requestPresentation(.docked, environment: .quietRoom, playbackContext: playingContext())
        let stale6 = try #require(m6.pendingSpatialPlatformEffect)
        m6.requestStoppedPlaybackCleanup()
        let clean6 = try #require(m6.pendingSpatialPlatformEffect)
        #expect(m6.presentation == .window && m6.environmentContext == ocean && m6.transition == nil && clean6.id != stale6.id)
        #expect(m6.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: stale6.id, executionID: UUID(), mediaSessionID: stale6.playbackTransportPlan?.mediaSessionID,
            outcome: .succeeded))) == .ignored)
        _ = try completePendingEffect(m6)

        for needsNorm in [true, false] {
            let m = PlaybackPresentationModel()
            m.prepareColdPlaybackLaunch(for: .panoramic)
            _ = try m.requestPresentation(.panorama, playbackContext: playingContext(mediaSessionID: "session-a"))
            let req = try #require(m.pendingSpatialPlatformEffect)
            let execID = UUID()
            #expect(m.claimSpatialPlatformEffect(req.id, executionID: execID))
            #expect(m.receiveSpatialPlatformResult(.mediaSessionInvalidated(requestID: req.id, executionID: execID,
                requiresPlatformNormalization: needsNorm)) == .presentationRolledBack(.mediaSessionChanged))
            #expect(m.presentation == .window)
            if needsNorm {
                let norm = try #require(m.pendingSpatialPlatformEffect)
                #expect(norm.effect == .normalizeInvalidatedSpatialPlayback(keepsEnvironmentOpen: false) && norm.playbackTransportPlan == nil)
                #expect(m.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: req.id, executionID: execID, mediaSessionID: "session-a", outcome: .succeeded))) == .ignored)
                #expect(try completePendingEffect(m) == .effectCompleted && m.pendingSpatialPlatformEffect == nil)
            } else {
                #expect(m.pendingSpatialPlatformEffect == nil)
            }
        }

        let pc = playingContext(mediaSessionID: "panorama-collapse-session")
        let mp = PlaybackPresentationModel()
        try mp.activateEnvironment(.ocean, effect: .dark)
        _ = try mp.requestPresentation(.portal, playbackContext: pc); _ = try completePendingEffect(mp)
        _ = try mp.requestPresentation(.panorama, playbackContext: pc); _ = try completePendingEffect(mp)
        #expect(mp.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(pc)) == .platformFactRecorded)
        let trp = try #require(mp.transition)
        let reqp = try #require(mp.pendingSpatialPlatformEffect)
        #expect(trp.previousPresentation == .panorama && trp.targetPresentation == .portal && trp.previousEnvironment == .none && trp.targetEnvironment == .none
            && mp.environmentContext == .none && mp.panoramaReturnEnvironmentContext == nil)
        #expect(reqp.effect == .collapseImmersivePlayback(.panoramic) && reqp.playbackTransportPlan?.mediaSessionID == pc.mediaSessionID && reqp.playbackTransportPlan?.beforeEffect == nil
            && reqp.playbackTransportPlan?.afterSuccess == .resume(mediaSessionID: pc.mediaSessionID) && reqp.playbackTransportPlan?.afterFailure == nil)
        #expect(try completePendingEffect(mp) == .presentationCommitted(.portal) && mp.presentation == .portal && mp.environmentContext == .none && mp.immersiveSpaceResidency == .closed)

        let dc = playingContext(mediaSessionID: "docked-collapse-session")
        let md = PlaybackPresentationModel()
        _ = try md.requestPresentation(.docked, environment: .quietRoom, effect: .light, playbackContext: dc); _ = try completePendingEffect(md)
        #expect(md.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(dc)) == .platformFactRecorded)
        let dupReq = try #require(md.pendingSpatialPlatformEffect)
        #expect(md.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(dc)) == .platformFactRecorded && md.pendingSpatialPlatformEffect?.id == dupReq.id
            && dupReq.effect == .collapseImmersivePlayback(.flat))
        #expect(try completePendingEffect(md) == .presentationCommitted(.window) && md.presentation == .window && md.environmentContext == .none && md.immersiveSpaceResidency == .closed)

        let mf = PlaybackPresentationModel()
        _ = try mf.requestPresentation(.docked, environment: .quietRoom, effect: .light, playbackContext: dc); _ = try completePendingEffect(mf)
        _ = mf.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(dc))
        #expect(try completePendingEffect(mf,
            outcome: .failed(.windowPlaybackSurfaceUnavailable)) == .presentationCommitted(.window) && mf.presentation == .window && mf.immersiveSpaceResidency == .closed
                && mf.pendingSpatialPlatformEffect == nil && mf.transition == nil)

        let mPaused = PlaybackPresentationModel(); mPaused.prepareColdPlaybackLaunch(for: .panoramic)
        let pausedCtx = SpatialPlaybackTransitionContext(mediaSessionID: "paused-session", wasPlaying: false)
        _ = try mPaused.requestPresentation(.panorama, playbackContext: pausedCtx); _ = try completePendingEffect(mPaused)
        _ = mPaused.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(pausedCtx))
        let pr = try #require(mPaused.pendingSpatialPlatformEffect)
        #expect(pr.effect == .collapseImmersivePlayback(.panoramic) && pr.playbackTransportPlan?.beforeEffect == nil && pr.playbackTransportPlan?.afterSuccess == nil
            && pr.playbackTransportPlan?.afterFailure == nil)
        #expect(try completePendingEffect(mPaused) == .presentationCommitted(.portal))

        let mAppExit = PlaybackPresentationModel()
        try mAppExit.activateEnvironment(.ocean, effect: .dark)
        _ = try mAppExit.requestPresentation(.docked, environment: .quietRoom, playbackContext: dc); _ = try completePendingEffect(mAppExit)
        _ = try mAppExit.requestPresentation(.window, playbackContext: dc)
        let exitReq = try #require(mAppExit.pendingSpatialPlatformEffect)
        #expect(exitReq.effect == .exitImmersivePlayback(.flat, keepsEnvironmentOpen: true))
        #expect(mAppExit.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(dc)) == .platformFactRecorded && mAppExit.pendingSpatialPlatformEffect?.id == exitReq.id)
        #expect(mAppExit.transition?.previousEnvironment == EnvironmentContext.none && mAppExit.transition?.targetEnvironment == EnvironmentContext.none)
        #expect(try completePendingEffect(mAppExit) == .presentationCommitted(.window) && mAppExit.environmentContext == .none && mAppExit.immersiveSpaceResidency == .closed)

        let mStopDisp = PlaybackPresentationModel()
        _ = try mStopDisp.requestPresentation(.docked, environment: .quietRoom, effect: .dark, playbackContext: dc); _ = try completePendingEffect(mStopDisp)
        mStopDisp.requestStoppedPlaybackCleanup()
        let stopReq = try #require(mStopDisp.pendingSpatialPlatformEffect)
        #expect(mStopDisp.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(dc)) == .platformFactRecorded && mStopDisp.pendingSpatialPlatformEffect?.id == stopReq.id
            && stopReq.effect == .normalizeStoppedSpatialPlayback(keepsEnvironmentOpen: false))

        let mNil = PlaybackPresentationModel(); mNil.prepareColdPlaybackLaunch(for: .panoramic)
        _ = try mNil.requestPresentation(.panorama, playbackContext: playingContext()); _ = try completePendingEffect(mNil)
        #expect(mNil.receiveSpatialPlatformResult(.immersiveSpaceDisappeared(nil)) == .platformFactRecorded && mNil.presentation == .window && mNil.environmentContext == .none
            && mNil.transition == nil && mNil.pendingSpatialPlatformEffect == nil)

        let mCard = PlaybackPresentationModel()
        #expect(try mCard.requestEnvironmentCard())
        let c1 = try #require(mCard.pendingSpatialPlatformEffect)
        let dupCardReq = try mCard.requestEnvironmentCard()
        #expect(c1.effect == .presentEnvironmentCard && mCard.environmentCardResidency == .opening && !dupCardReq)
        _ = try completePendingEffect(mCard)
        #expect(mCard.receiveSpatialPlatformResult(.environmentCardAppeared) == .platformFactRecorded && mCard.environmentCardResidency == .open)
        #expect(try mCard.requestEnvironmentCard())
        let c2 = try #require(mCard.pendingSpatialPlatformEffect)
        #expect(c2.effect == .presentEnvironmentCard && c2.id != c1.id && mCard.environmentCardResidency == .open)
        _ = try completePendingEffect(mCard)
        #expect(mCard.receiveSpatialPlatformResult(.environmentCardDisappeared) == .platformFactRecorded
            && mCard.receiveSpatialPlatformResult(.environmentCardDisappeared) == .platformFactRecorded && mCard.environmentCardResidency == .closed)

        let mDockCard = PlaybackPresentationModel()
        _ = try mDockCard.requestPresentation(.docked, environment: .quietRoom, effect: .dark, playbackContext: dc); _ = try completePendingEffect(mDockCard)
        #expect(try mDockCard.requestEnvironmentCard(playbackContext: dc))
        let wReq = try #require(mDockCard.pendingSpatialPlatformEffect)
        #expect(wReq.effect == .exitImmersivePlayback(.flat,
            keepsEnvironmentOpen: false) && wReq.playbackTransportPlan?.beforeEffect == nil && wReq.playbackTransportPlan?.afterSuccess == .resume(mediaSessionID: dc.mediaSessionID))
        #expect(try completePendingEffect(mDockCard) == .presentationCommitted(.window))
        let cr = try #require(mDockCard.pendingSpatialPlatformEffect)
        #expect(cr.effect == .presentEnvironmentCard && cr.playbackTransportPlan?.beforeEffect == nil && cr.playbackTransportPlan?.afterSuccess == nil
            && cr.playbackTransportPlan?.afterFailure == nil && mDockCard.presentation == .window && mDockCard.environmentContext == .none)
        _ = try completePendingEffect(mDockCard)
        #expect(!mDockCard.environmentCardEntryPending && mDockCard.environmentCardResidency == .opening)

        let mPauseFail = PlaybackPresentationModel(); mPauseFail.prepareColdPlaybackLaunch(for: .panoramic)
        _ = try mPauseFail.requestPresentation(.panorama, playbackContext: playingContext())
        #expect(try completePendingEffect(mPauseFail,
            outcome: .failed(.playbackPauseFailed)) == .presentationRolledBack(.playbackPauseFailed) && mPauseFail.presentation == .portal && mPauseFail.transition == nil
                && mPauseFail.pendingSpatialPlatformEffect == nil)

        let mUnsched = PlaybackPresentationModel(); mUnsched.prepareColdPlaybackLaunch(for: .panoramic)
        _ = try mUnsched.requestPresentation(.panorama, playbackContext: dc)
        let uReq = try #require(mUnsched.pendingSpatialPlatformEffect); let uExec = UUID()
        _ = try completePendingEffect(mUnsched, executionID: uExec)
        let tf = SpatialPlaybackTransportFailure(requestID: uReq.id, executionID: uExec, mediaSessionID: dc.mediaSessionID, intent: .resume(mediaSessionID: dc.mediaSessionID),
            reason: .operationRejected)
        #expect(mUnsched.receiveSpatialPlatformResult(.playbackTransportFailed(tf)) == .ignored && mUnsched.presentation == .panorama && mUnsched.lastPlaybackTransportFailure == nil
            && mUnsched.receiveSpatialPlatformResult(.playbackTransportFailed(tf)) == .ignored)

        for target: PlaybackPresentation in [.docked, .panorama] {
            let m = PlaybackPresentationModel(); let ctx = playingContext(mediaSessionID: "\(target.rawValue)-session")
            if target == .panorama { m.prepareColdPlaybackLaunch(for: .panoramic) }
            _ = try m.requestPresentation(target, environment: target == .docked ? .quietRoom : nil, effect: target == .docked ? .light : nil, playbackContext: ctx)
            let entry = try #require(m.pendingSpatialPlatformEffect)
            #expect(entry.playbackTransportPlan?.beforeEffect == nil && entry.playbackTransportPlan?.afterSuccess == .resume(mediaSessionID: ctx.mediaSessionID)
                && entry.playbackTransportPlan?.afterFailure == nil)
            #expect(try completePendingEffect(m) == .presentationCommitted(target))
            let ret = try #require(target.exitImmersiveTarget)
            _ = try m.requestPresentation(ret, playbackContext: .init(mediaSessionID: ctx.mediaSessionID, wasPlaying: false))
            let rr = try #require(m.pendingSpatialPlatformEffect)
            let completedRet = try completePendingEffect(m)
            #expect(rr.playbackTransportPlan?.beforeEffect == nil && rr.playbackTransportPlan?.afterSuccess == nil
                && rr.playbackTransportPlan?.afterFailure == nil && completedRet == .presentationCommitted(ret))
        }
    }

    private static func restPose(bottomHeight: Float, distance: Float, screenHeight: Float) -> EnvironmentScreenRestPose {
        EnvironmentScreenRestPose(center: [0, bottomHeight + screenHeight / 2, -distance], right: [1, 0, 0], up: [0, 1, 0], normal: [0, 0, 1], halfWidth: screenHeight / 2 * 16 / 9,
            halfHeight: screenHeight / 2)
    }

    private static func undrawableSubtitleFrame(changeIdentifier: UInt64) -> PlaybackSubtitleFrame {
        PlaybackSubtitleFrame(kind: .bitmap, canvasWidth: 1_920, canvasHeight: 1_080, contentX: 928, contentY: 1_000, contentWidth: 64, contentHeight: 16, bytesPerRow: 64 * 4,
            premultipliedBGRA: Data(count: 64 * 4 * 15), changeIdentifier: changeIdentifier)
    }

    private static func subtitleFrame(changeIdentifier: UInt64, contentX: Int = 928, contentY: Int = 1_000, contentWidth: Int = 64, contentHeight: Int = 16) -> PlaybackSubtitleFrame {
        var pixels = Data(count: contentWidth * 4 * contentHeight)
        for y in 4..<12 {
            for x in 8..<56 {
                let offset = (y * contentWidth + x) * 4
                pixels[offset] = 255; pixels[offset + 1] = 255; pixels[offset + 2] = 255; pixels[offset + 3] = 255
            }
        }
        return PlaybackSubtitleFrame(kind: .coreText, canvasWidth: 1_920, canvasHeight: 1_080, contentX: contentX, contentY: contentY, contentWidth: contentWidth, contentHeight: contentHeight,
            bytesPerRow: contentWidth * 4, premultipliedBGRA: pixels, changeIdentifier: changeIdentifier)
    }

    private func completeOutputObservation(
        capturedAt: Date = Date(timeIntervalSince1970: 101), position: Double = 11,
        videoSamples: UInt64 = 130, audioSamples: UInt64 = 240
    ) -> PlaybackOutputObservation {
        PlaybackOutputObservation(
            capturedAt: capturedAt, mediaSessionID: "session-a", streamEpoch: 3, lifecycle: .playing, positionSeconds: position,
            videoSampleCount: videoSamples, acceptedRendererInputCount: videoSamples, decoderBootstrapComplete: true,
            requestedPlaybackRate: 1, actualTimebaseRate: 1, realityKitRendererBound: true, videoComponentReady: true,
            displayedPixelBuffer: true, hasAudio: true, audioSampleBufferCount: audioSamples, audioRendererSampleBufferCount: audioSamples,
            audioRendererStreamEpoch: 3, audioRendererStatus: "rendering", audioRendererVolume: 1, audioRendererMuted: false,
            audioRendererError: nil, audioSessionActive: true, audioSessionCategory: "AVAudioSessionCategoryPlayback",
            audioSessionMode: "AVAudioSessionModeMoviePlayback", audioSessionOutputPortTypes: ["BuiltInSpeaker"], systemOutputVolume: 1
        )
    }

    private func completePendingEffect(_ model: PlaybackPresentationModel, executionID: UUID = UUID(), outcome: SpatialPlatformEffectOutcome = .succeeded) throws -> SpatialPlatformEffectResolution {
        let req = try #require(model.pendingSpatialPlatformEffect)
        #expect(model.claimSpatialPlatformEffect(req.id, executionID: executionID) && !model.claimSpatialPlatformEffect(req.id, executionID: UUID()))
        return model.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: req.id, executionID: executionID, mediaSessionID: req.playbackTransportPlan?.mediaSessionID, outcome: outcome)))
    }

    private func completePendingEffect(_ appModel: PlaybackSessionModel, executionID: UUID = UUID(), outcome: SpatialPlatformEffectOutcome = .succeeded) throws -> SpatialPlatformEffectResolution {
        let req = try #require(appModel.playbackPresentationModel.pendingSpatialPlatformEffect)
        #expect(appModel.claimSpatialPlatformEffect(req.id, executionID: executionID))
        return appModel.receiveSpatialPlatformResult(.effectCompleted(.init(requestID: req.id, executionID: executionID, mediaSessionID: req.playbackTransportPlan?.mediaSessionID,
            outcome: outcome)))
    }

    private func settledModel(in presentation: PlaybackPresentation) throws -> PlaybackPresentationModel {
        let model = PlaybackPresentationModel()
        switch presentation {
        case .window: break
        case .portal: model.prepareColdPlaybackLaunch(for: .panoramic)
        case .docked:
            _ = try model.requestPresentation(.docked, environment: .quietRoom, playbackContext: playingContext())
            _ = try completePendingEffect(model)
        case .panorama:
            model.prepareColdPlaybackLaunch(for: .panoramic)
            _ = try model.requestPresentation(.panorama, playbackContext: playingContext())
            _ = try completePendingEffect(model)
        }
        return model
    }

    private func playingContext(mediaSessionID: String = "test-media-session") -> SpatialPlaybackTransitionContext {
        SpatialPlaybackTransitionContext(mediaSessionID: mediaSessionID, wasPlaying: true)
    }
}
