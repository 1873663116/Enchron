import DesignSystem
import EnvironmentSceneContract
import Foundation
import AVFoundation
import RealityKit
import OceanEnvironment
@testable import QuietRoomEnvironment
import TidalEnvironment
#if os(visionOS)
import AVKit
import UIKit
#endif
@testable import Playback
import Testing
@testable import Enchron

@MainActor
struct EnvironmentSceneMappingTests {
    @Test("catalog, geometry, surroundings lighting, dimming policy, screen heights, and preview auto-collapse")
    func environmentCatalogGeometryLightingAndCollapse() throws {
        #expect(FeaturedEnvironment.catalog.map(\.environment) == [.ocean, .tidal] && FeaturedEnvironment.catalog.map(\.id) == ["ocean", "tidal"])
        #expect(SpatialSceneDomain.CinemaEnvironment.cardEnvironments == [.ocean, .tidal] && SpatialSceneDomain.EnvironmentEffect.allCases == [.light, .dark])
        for env in SpatialSceneDomain.CinemaEnvironment.allCases {
            #expect(env.supportsDarkAppearance == (env != .quietRoom) && env.isCardEnvironment == (env != .quietRoom))
            #expect(EnvironmentSceneMapping.defaultScreenHeightMeters(forEnvironmentID: env.rawValue) == (env == .ocean ? 20 : 8))
        }
        #expect(EnvironmentSceneMapping.defaultScreenHeightMeters(forEnvironmentID: "not-a-real-environment") == 8)

        let ocean = EnvironmentSceneMapping.geometry(for: .ocean)
        #expect(ocean.distanceRangeMeters == 12...47 && ocean.defaultDistanceMeters == 30 && ocean.viewerHeightRangeMeters == -3...5 && ocean.defaultViewerHeightMeters == 1)
        #expect(ocean.elevationRangeDegrees == 0...90 && ocean.screenHeightRangeMeters == 20...20 && ocean.defaultScreenHeightMeters == 20 && ocean.distanceStrategy == .movesViewer
            && ocean.ceilingHeightMeters == nil)
        let tidal = EnvironmentSceneMapping.geometry(for: .tidal)
        #expect(tidal.distanceRangeMeters == 14.450059...14.450059 && tidal.defaultDistanceMeters == 14.450059 && tidal.elevationRangeDegrees == 0...90
            && tidal.screenHeightRangeMeters == 8...8 && tidal.defaultScreenHeightMeters == 8)
        let qr = EnvironmentSceneMapping.geometry(for: .quietRoom)
        #expect(qr.distanceRangeMeters == 5...18 && qr.defaultDistanceMeters == 12 && qr.defaultViewerHeightMeters == 0.5 && qr.viewerHeightRangeMeters == -1...3)
        #expect(qr.elevationRangeDegrees == 0...90 && qr.screenHeightRangeMeters == 8...8 && qr.defaultScreenHeightMeters == 8 && qr.distanceStrategy == .movesViewer
            && qr.ceilingHeightMeters == 7.75)
        #expect(!EnvironmentSceneMapping.descriptor(for: .quietRoom).supportsDarkAppearance && EnvironmentSceneMapping.descriptor(for: .ocean).supportsDarkAppearance
            && EnvironmentSceneMapping.descriptor(for: .tidal).supportsDarkAppearance)

        for env in SpatialSceneDomain.CinemaEnvironment.allCases {
            let desc = EnvironmentSceneMapping.descriptor(for: env)
            let lighting = try #require(desc.surroundingsLighting)
            #expect(lighting.playbackDimmingFactor > 0 && lighting.playbackDimmingFactor < 1)
            #expect(lighting.lightTint.red > 0 && lighting.lightTint.green > 0 && lighting.lightTint.blue > 0)
            #expect(lighting.darkTint.red > 0 && lighting.darkTint.green > 0 && lighting.darkTint.blue > 0)
            if desc.supportsDarkAppearance {
                #expect(lighting.darkTint.red < lighting.lightTint.red && lighting.darkTint.green < lighting.lightTint.green && lighting.darkTint.blue < lighting.lightTint.blue)
            } else {
                #expect(lighting.darkTint == lighting.lightTint)
            }
            let effects: [SpatialSceneDomain.EnvironmentEffect] = desc.supportsDarkAppearance ? [.light, .dark] : [.light]
            for effect in effects {
                let amb = lighting.tint(for: effect.appearance, dimmedForPlayback: false)
                let dim = lighting.tint(for: effect.appearance, dimmedForPlayback: true)
                let ctx = EnvironmentContext.active(environment: env, effect: effect)
                #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .window, environmentContext: ctx, playbackDimmingEnabled: true) == .colorMultiply(amb))
                #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .window, environmentContext: ctx, playbackDimmingEnabled: false) == .colorMultiply(amb))
                #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .docked, environmentContext: ctx, playbackDimmingEnabled: true) == .colorMultiply(dim))
                #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .docked, environmentContext: ctx, playbackDimmingEnabled: false) == .colorMultiply(amb))
            }
        }
        #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .panorama, environmentContext: .none, playbackDimmingEnabled: true) == .ultraDark)
        #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .panorama, environmentContext: .none, playbackDimmingEnabled: false) == .none)
        #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .window, environmentContext: .none, playbackDimmingEnabled: true) == .none)

        let tLight = try #require(EnvironmentSceneMapping.descriptor(for: .tidal).surroundingsLighting)
        let tDark = EnvironmentContext.active(environment: .tidal, effect: .dark)
        let enter = PlaybackPresentationTransition(previousPresentation: .window, targetPresentation: .docked, previousEnvironment: .none, targetEnvironment: tDark)
        let exit = PlaybackPresentationTransition(previousPresentation: .docked, targetPresentation: .window, previousEnvironment: tDark, targetEnvironment: tDark)
        #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .window, environmentContext: .none, transition: enter, sourceRendererMayRelease: false,
            playbackDimmingEnabled: true) == .colorMultiply(tLight.tint(for: .dark, dimmedForPlayback: true)))
        #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .docked, environmentContext: tDark, transition: exit, sourceRendererMayRelease: false,
            playbackDimmingEnabled: true) == .colorMultiply(tLight.tint(for: .dark, dimmedForPlayback: true)))
        #expect(ImmersiveSurroundingsEffectPolicy.resolve(presentation: .docked, environmentContext: tDark, transition: exit, sourceRendererMayRelease: true,
            playbackDimmingEnabled: true) == .colorMultiply(tLight.tint(for: .dark, dimmedForPlayback: false)))

        var gate = EnvironmentPreviewAutoCollapseGate()
        let r1 = gate.consumeIfReady(loadedEnvironment: .tidal, activeEnvironment: .tidal, isCompact: false)
        #expect(!r1)
        gate.arm(for: .ocean)
        let r2 = gate.consumeIfReady(loadedEnvironment: nil, activeEnvironment: .ocean, isCompact: false)
        let r3 = gate.consumeIfReady(loadedEnvironment: .tidal, activeEnvironment: .ocean, isCompact: false)
        let r4 = gate.consumeIfReady(loadedEnvironment: .ocean, activeEnvironment: .ocean, isCompact: false)
        #expect(!r2 && !r3 && r4 && gate.pendingEnvironment == nil)
        let r5 = gate.consumeIfReady(loadedEnvironment: .ocean, activeEnvironment: .ocean, isCompact: false)
        #expect(!r5)
        gate.arm(for: .tidal)
        let r6 = gate.consumeIfReady(loadedEnvironment: .tidal, activeEnvironment: .tidal, isCompact: true)
        #expect(!r6 && gate.pendingEnvironment == nil)
        gate.arm(for: .tidal); gate.cancel()
        let r7 = gate.consumeIfReady(loadedEnvironment: .tidal, activeEnvironment: .tidal, isCompact: false)
        #expect(!r7)
    }

    @Test("ocean, quiet room, and tidal scene assets expose LightSpillGamma")
    func immersiveSceneAssetsExposeLightSpillGamma() async throws {
        func gammaMaterialCount(in entity: Entity) -> Int {
            let local = entity.components[ModelComponent.self]?.materials.compactMap {
                $0 as? ShaderGraphMaterial
            }.filter { $0.parameterNames.contains("LightSpillGamma") }.count ?? 0
            return local + entity.children.reduce(0) { $0 + gammaMaterialCount(in: $1) }
        }

        func scene(for environment: SpatialSceneDomain.CinemaEnvironment) -> any EnvironmentScene {
            switch environment {
            case .ocean: OceanEnvironmentScene()
            case .quietRoom: QuietRoomEnvironmentScene()
            case .tidal: TidalEnvironmentScene()
            }
        }

        for environment in [SpatialSceneDomain.CinemaEnvironment.ocean, .quietRoom, .tidal] {
            let root = try await scene(for: environment).load()
            #expect(gammaMaterialCount(in: root) > 0, "\(environment) must expose LightSpillGamma")
        }
    }

    @Test("10-bit SDR LightSpillGamma compensation excludes HDR formats")
    func lightSpillGammaPolicy() {
        #expect(EnvironmentLightSpillGammaPolicy.resolve(hdrType: .sdr, videoBitDepth: 10, displayedPixelFormat: nil) == 2.2)
        #expect(EnvironmentLightSpillGammaPolicy.resolve(hdrType: .sdr, videoBitDepth: 8, displayedPixelFormat: nil) == 1.0)
        #expect(
            EnvironmentLightSpillGammaPolicy.resolve(
                hdrType: .sdr,
                videoBitDepth: 0,
                displayedPixelFormat: kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange
            ) == 2.2
        )
        for hdrType: PlaybackModel.HDRType in [.hdr10, .hlg, .dolbyVision] {
            #expect(EnvironmentLightSpillGammaPolicy.resolve(hdrType: hdrType, videoBitDepth: 10, displayedPixelFormat: nil) == 1.0)
        }
    }

    @Test("immersive scenes write and reset LightSpillGamma across updates and reuse")
    func immersiveScenesUpdateAndResetLightSpillGamma() async throws {
        let screen = EnvironmentScreenState(
            center: .zero,
            right: [1, 0, 0],
            up: [0, 1, 0],
            halfWidth: 1,
            halfHeight: 1,
            lightSpillGamma: 2.2
        )

        func gammaValues(in root: Entity) -> [Float] {
            func values(in entity: Entity) -> [Float] {
                let local = entity.components[ModelComponent.self]?.materials.compactMap { material -> Float? in
                    guard let graph = material as? ShaderGraphMaterial,
                          graph.parameterNames.contains("LightSpillGamma"),
                          case .float(let value)? = graph.getParameter(name: "LightSpillGamma") else {
                        return nil
                    }
                    return value
                } ?? []
                return local + entity.children.flatMap(values)
            }
            return values(in: root)
        }

        func verify(_ scene: any EnvironmentScene, root: Entity) {
            scene.update(screen, in: root)
            let activeValues = gammaValues(in: root)
            #expect(!activeValues.isEmpty)
            #expect(activeValues.allSatisfy { $0 == 2.2 })

            scene.update(nil, in: root)
            let clearedValues = gammaValues(in: root)
            #expect(!clearedValues.isEmpty)
            #expect(clearedValues.allSatisfy { $0 == 1.0 })

            scene.update(screen, in: root)
            scene.prepareForReuse(in: root)
            let reusedValues = gammaValues(in: root)
            #expect(!reusedValues.isEmpty)
            #expect(reusedValues.allSatisfy { $0 == 1.0 })
        }

        let ocean = OceanEnvironmentScene()
        verify(ocean, root: try await ocean.load())
        let quietRoom = QuietRoomEnvironmentScene()
        verify(quietRoom, root: try await quietRoom.load())
        let tidal = TidalEnvironmentScene()
        verify(tidal, root: try await tidal.load())
    }

    @Test("Quiet Room dirty check skips unchanged updates and writes on change or reuse")
    func quietRoomDirtyCheckSkipsUnchangedUpdates() async throws {
        let scene = QuietRoomEnvironmentScene()
        let root = try await scene.load()
        let pose = try #require(scene.restPose)
        let screen = EnvironmentScreenState(
            center: pose.center,
            right: pose.right,
            up: pose.up,
            halfWidth: pose.halfWidth,
            halfHeight: pose.halfHeight,
            lightSpillGamma: 1.0
        )

        scene.update(screen, in: root)
        #expect(scene.materialWriteCount > 0 && scene.dockingAlignmentCount == 1)

        scene.resetWriteCounters()
        let started = ContinuousClock.now
        for _ in 0..<900 {
            scene.update(screen, in: root)
        }
        let elapsed = started.duration(to: .now)
        let msPerTick = (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * 1000.0 / 900.0
        #expect(scene.materialWriteCount == 0 && scene.dockingAlignmentCount == 0)
        #expect(msPerTick < 1.0)

        var gammaScreen = screen
        gammaScreen.lightSpillGamma = 2.2
        scene.update(gammaScreen, in: root)
        #expect(scene.materialWriteCount > 0 && scene.dockingAlignmentCount == 0)

        scene.resetWriteCounters()
        var movedScreen = gammaScreen
        movedScreen.center.x += 0.25
        scene.update(movedScreen, in: root)
        #expect(scene.materialWriteCount > 0 && scene.dockingAlignmentCount == 1)

        scene.resetWriteCounters()
        scene.update(nil, in: root)
        #expect(scene.materialWriteCount > 0)

        scene.resetWriteCounters()
        for _ in 0..<100 {
            scene.update(nil, in: root)
        }
        #expect(scene.materialWriteCount == 0)

        scene.prepareForReuse(in: root)
        #expect(scene.materialWriteCount > 0)
    }

    @Test("Tidal locks translation while Quiet Room and Ocean use their displayed defaults and reset cleanly")
    func environmentPlacementLocksAndDefaults() async throws {
        let suite = "EnvironmentSceneMappingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaybackPresentationStorage.makeScreenPositionStore(suiteName: suite)
        await store.savePosition(for: "tidal", distanceMeters: 20, elevationDegrees: 25, screenScale: 8, viewerHeightMeters: 1)
        let tidalModel = PlaybackPresentationModel(screenPositionStore: store, environmentDefaults: defaults)
        try tidalModel.activateEnvironment(.tidal, effect: .light)
        await tidalModel.loadDockedPlacement()
        #expect(tidalModel.dockedPlacement.distanceMeters == 14.450059 && tidalModel.dockedPlacement.viewerHeightMeters == 0 && tidalModel.dockedPlacement.elevationDegrees == 25)
        #expect(tidalModel.dockedPlacement.limits.distanceRange == 14.450059...14.450059 && tidalModel.dockedPlacement.limits.viewerHeightRange == 0...0)
        tidalModel.setScreenDistance(6); tidalModel.setViewerHeight(-2); tidalModel.setScreenElevation(35)
        #expect(tidalModel.dockedPlacement.distanceMeters == 14.450059 && tidalModel.dockedPlacement.viewerHeightMeters == 0 && tidalModel.dockedPlacement.elevationDegrees == 35)
        tidalModel.resetDockedPlacement()
        #expect(tidalModel.dockedPlacement.distanceMeters == 14.450059 && tidalModel.dockedPlacement.viewerHeightMeters == 0 && tidalModel.dockedPlacement.elevationDegrees == 0)

        for env: SpatialSceneDomain.CinemaEnvironment in [.quietRoom, .ocean] {
            let s2 = "EnvironmentSceneMappingTests.\(UUID().uuidString)"
            let d2 = try #require(UserDefaults(suiteName: s2))
            defer { d2.removePersistentDomain(forName: s2) }
            let m = PlaybackPresentationModel(screenPositionStore: PlaybackPresentationStorage.makeScreenPositionStore(suiteName: s2), environmentDefaults: d2)
            try m.activateEnvironment(env, effect: .light); await m.loadDockedPlacement()
            let initial = m.dockedPlacement
            let expDist: Double = env == .quietRoom ? 12 : 30
            let expHeight: Double = env == .quietRoom ? 0.5 : 1
            m.setScreenDistance(15); m.setViewerHeight(2)
            #expect(m.dockedPlacement.distanceMeters == 15 && m.dockedPlacement.viewerHeightMeters == 2)
            m.resetDockedPlacement()
            for pl in [initial, m.dockedPlacement] {
                #expect(pl.distanceMeters == expDist && pl.viewerHeightMeters == expHeight)
                #expect(pl.distanceMeters - pl.limits.distanceRange.lowerBound == (env == .quietRoom ? 7 : 18))
                #expect(pl.viewerHeightMeters - pl.limits.viewerHeightRange.lowerBound == (env == .quietRoom ? 1.5 : 4))
                let pose = PlaybackDockedPoseSolver.solve(
                    transform: .init(distance: pl.distanceMeters, elevationDegrees: pl.elevationDegrees, scale: pl.screenScale, viewerHeight: pl.viewerHeightMeters),
                    geometry: EnvironmentSceneMapping.geometry(for: env),
                    restPose: .init(center: [0, 4, -8], right: [1, 0, 0], up: [0, 1, 0], normal: [0, 0, 1], halfWidth: 4, halfHeight: 4),
                    meshSize: [16, 9]
                )
                #expect(pose.effectiveDistance == Float(expDist) && pose.roomPosition.y == (env == .quietRoom ? -0.5 : -1))
            }
        }
    }
}

@MainActor
struct DefaultCardEnvironmentTests {
    @Test("default card preference, carousel motion symmetry, persistence, invalid fallback, and warm cache eviction")
    func defaultCardCarouselAndWarmCache() async throws {
        let suite = "DefaultCardEnvironmentTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = PlaybackPresentationModel(environmentDefaults: defaults)
        #expect(m.defaultCardEnvironment == .tidal)
        let pos0 = EnvironmentCarouselLayout.initialPosition(environments: FeaturedEnvironment.catalog, cardDefaultEnvironment: m.defaultCardEnvironment)
        #expect(EnvironmentCarouselLayout.renderSlots(environmentCount: FeaturedEnvironment.catalog.count, scrollPosition: pos0,
            maximumDistance: 2).filter { $0.visualPosition == 0 }.map(\.environmentIndex) == [1])

        let complete = DesignTokens.EnvironmentCarousel.detailRevealComplete
        let start = DesignTokens.EnvironmentCarousel.detailRevealStart
        let mid = (complete + start) / 2
        #expect(EnvironmentCarouselMotion.detailVisibility(for: 0) == 1 && EnvironmentCarouselMotion.detailVisibility(for: complete) == 1
            && EnvironmentCarouselMotion.detailVisibility(for: -complete) == 1)
        #expect(abs(EnvironmentCarouselMotion.detailVisibility(for: mid) - 0.5) < 1e-9 && abs(EnvironmentCarouselMotion.detailVisibility(for: -mid) - 0.5) < 1e-9)
        #expect(EnvironmentCarouselMotion.detailVisibility(for: start) == 0 && EnvironmentCarouselMotion.detailVisibility(for: -start) == 0
            && EnvironmentCarouselMotion.detailVisibility(for: 1) == 0)
        var prev = CGFloat(1)
        for step in 1...40 {
            let d = complete + (start - complete) * CGFloat(step) / 40
            let l = EnvironmentCarouselMotion.detailVisibility(for: -d); let r = EnvironmentCarouselMotion.detailVisibility(for: d)
            #expect(l == r && r < prev && EnvironmentCarouselMotion.atmosphericFade(for: -d) == EnvironmentCarouselMotion.atmosphericFade(for: d))
            prev = r
        }
        for step in 0...100 {
            let p = CGFloat(step) / 100
            #expect(!(EnvironmentCarouselMotion.detailVisibility(for: -p) > 0 && EnvironmentCarouselMotion.detailVisibility(for: 1 - p) > 0))
        }

        try m.activateEnvironment(.tidal, effect: .dark)
        let before = m.snapshot
        m.setDefaultCardEnvironment(.ocean)
        #expect(m.defaultCardEnvironment == .ocean && m.environmentContext == before.environmentContext && m.presentation == before.presentation && m.pendingSpatialPlatformEffect == nil)
        let reopened = PlaybackPresentationModel(environmentDefaults: defaults)
        #expect(reopened.defaultCardEnvironment == .ocean)
        try m.activateEnvironment(.tidal, effect: .light)
        #expect(m.defaultCardEnvironment == .ocean && PlaybackPresentationModel(environmentDefaults: defaults).defaultCardEnvironment == .ocean)
        let pos1 = EnvironmentCarouselLayout.initialPosition(environments: FeaturedEnvironment.catalog, cardDefaultEnvironment: reopened.defaultCardEnvironment)
        #expect(EnvironmentCarouselLayout.renderSlots(environmentCount: FeaturedEnvironment.catalog.count, scrollPosition: pos1,
            maximumDistance: 2).filter { $0.visualPosition == 0 }.map(\.environmentIndex) == [0])

        for bad in ["removed-environment", "quiet-room"] {
            defaults.set(bad, forKey: "defaultCardEnvironment")
            #expect(PlaybackPresentationModel(environmentDefaults: defaults).defaultCardEnvironment == .tidal)
        }

        EnvironmentSceneMapping.evict(.ocean); defer { EnvironmentSceneMapping.evict(.ocean) }
        EnvironmentSceneMapping.prefetch([.ocean], owner: .app)
        try await EnvironmentSceneMapping.waitForPrefetch(for: .ocean)
        #expect(EnvironmentSceneMapping.isPrepared(for: .ocean))
        let first = try #require(EnvironmentSceneMapping.takeReadyPrepared(for: .ocean))
        #expect(!EnvironmentSceneMapping.isPrepared(for: .ocean))
        let surf = Entity(); surf.name = "OceanProbeSurface"; first.entity.addChild(surf)
        let light = Entity(); light.name = "OceanEnvironmentLight"; first.entity.addChild(light)
        EnvironmentSceneMapping.returnPrepared(first.entity, scene: first.scene, for: .ocean, owner: .app)
        #expect(EnvironmentSceneMapping.isPrepared(for: .ocean) && first.entity.findEntity(named: "OceanProbeSurface") == nil && first.entity.findEntity(named: "OceanEnvironmentLight") == nil)
        let reopenStart = ContinuousClock.now
        try await EnvironmentSceneMapping.waitForPrefetch(for: .ocean)
        let second = try #require(EnvironmentSceneMapping.takeReadyPrepared(for: .ocean))
        #expect(second.entity === first.entity && reopenStart.duration(to: .now) < .milliseconds(50))
        EnvironmentSceneMapping.returnPrepared(second.entity, scene: second.scene, for: .ocean, owner: .app)
        EnvironmentSceneMapping.evict(.ocean)
        #expect(!EnvironmentSceneMapping.isPrepared(for: .ocean))
    }
}

@MainActor
struct PlaybackRefreshRateTests {
    @Test("video cadence maps to supported refresh rates and overlay reports independent rates")
    func frameRateMappingAndOverlay() {
        let cases: [(Double, Float)] = [
            (25.00073007621996, 100), (25.00083117228539, 100), (24, 96), (48, 96), (25, 100), (50, 100), (100, 100),
            (30, 90), (45, 90), (90, 90), (60, 120), (120, 120), (240, 120), (360, 120), (23.976, 96), (24000.0 / 1001, 96),
            (29.97, 90), (59.94, 120), (119.88, 120), (47.952, 96), (0, 90), (-1, 90), (.nan, 90), (.infinity, 90), (27, 90)
        ]
        for (fps, expected) in cases { #expect(PlaybackRefreshRatePolicy.requestedHz(for: fps) == expected) }
        let text = DeveloperStatsLine.text(metrics: .init(refreshHz: 95.904), sceneUpdatesPerSecond: 90, enqueuedSamplesPerSecond: nil, playback: nil, sessionIsActive: false, requestedRefreshHz: 96)
        #expect(text.contains("DisplayLink 95.904Hz") && text.contains("Requested 96Hz") && text.contains("Scene updates 90Hz"))
    }
}

#if os(visionOS) && !targetEnvironment(simulator)
@MainActor
struct PlaybackDisplayCriteriaLifecycleTests {
    @Test("display preference follows host handoff, opt-out, and playback exit")
    func requestsAndReleasesOnRealDisplayManagers() throws {
        var desc: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264, width: 1920, height: 1080, extensions: nil, formatDescriptionOut: &desc) == noErr)
        let format = try #require(desc)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene); let immersive = UIWindow(windowScene: scene)
        let wID = UUID(); let iID = UUID()
        let criteria = PlaybackDisplayCriteria()
        criteria.update(frameRate: 23.976, format: format)
        #expect(criteria.requestedHz == nil && criteria.statusText == "Waiting for window")
        criteria.setWindow(window, id: wID, immersive: false)
        #expect(criteria.requestedHz == 96 && window.avDisplayManager.preferredDisplayCriteria != nil)
        let submitted = window.avDisplayManager.preferredDisplayCriteria
        criteria.update(frameRate: 23.976, format: format)
        #expect(window.avDisplayManager.preferredDisplayCriteria === submitted)
        criteria.setWindow(immersive, id: iID, immersive: true)
        #expect(window.avDisplayManager.preferredDisplayCriteria === submitted)
        criteria.update(frameRate: 23.976, format: format, host: .immersiveSpace)
        #expect(criteria.requestedHz == 96 && immersive.avDisplayManager.preferredDisplayCriteria != nil)
        criteria.isEnabled = false
        #expect(criteria.statusText == "Off" && criteria.requestedHz == nil && immersive.avDisplayManager.preferredDisplayCriteria == nil)
        criteria.update(frameRate: 59.94, format: format, host: .immersiveSpace); criteria.isEnabled = true
        #expect(criteria.requestedHz == 120 && immersive.avDisplayManager.preferredDisplayCriteria != nil)
        criteria.update(frameRate: 59.94, format: format, host: .window)
        let wReq = window.avDisplayManager.preferredDisplayCriteria
        criteria.setWindow(nil, id: iID, immersive: true)
        #expect(window.avDisplayManager.preferredDisplayCriteria === wReq && criteria.requestedHz == 120 && window.avDisplayManager.preferredDisplayCriteria != nil)
        criteria.clear()
        #expect(criteria.statusText == "Not requested" && criteria.requestedHz == nil && window.avDisplayManager.preferredDisplayCriteria == nil
            && immersive.avDisplayManager.preferredDisplayCriteria == nil)
        criteria.isEnabled = false; criteria.isEnabled = true; #expect(criteria.requestedHz == nil)
    }
}
#endif

#if os(visionOS)
@MainActor
struct PlaybackDisplayCriteriaUnavailableWindowTests {
    private final class WindowWithoutDisplayManager: UIWindow {
        override func responds(to selector: Selector!) -> Bool {
            if selector != nil, NSStringFromSelector(selector) == "avDisplayManager" { return false }
            return super.responds(to: selector)
        }
    }

    @Test("a window without a display manager keeps the criteria unrequested")
    func missingDisplayManagerDegrades() throws {
        var desc: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264, width: 1920, height: 1080, extensions: nil, formatDescriptionOut: &desc) == noErr)
        let format = try #require(desc)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = WindowWithoutDisplayManager(windowScene: scene)
        let criteria = PlaybackDisplayCriteria()
        criteria.update(frameRate: 23.976, format: format); #expect(criteria.statusText == "Waiting for window")
        criteria.setWindow(window, id: UUID(), immersive: false)
        #expect(criteria.statusText == "Unavailable" && criteria.requestedHz == nil)
        criteria.update(frameRate: 59.94, format: format); #expect(criteria.statusText == "Unavailable" && criteria.requestedHz == nil)
        _ = window
    }
}
#endif
