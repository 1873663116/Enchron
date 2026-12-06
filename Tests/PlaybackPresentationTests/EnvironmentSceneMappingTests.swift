import DesignSystem
import EnvironmentSceneContract
import Foundation
import AVFoundation
import RealityKit
import OceanEnvironment
import QuietRoomEnvironment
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

    @Test("the catalog exposes the scene-backed card environments")
    func catalogUsesAuthoredScenes() {
        #expect(FeaturedEnvironment.catalog.map(\.environment) == [.ocean, .tidal])
        #expect(FeaturedEnvironment.catalog.map(\.id) == ["ocean", "tidal"])
        #expect(SpatialSceneDomain.CinemaEnvironment.cardEnvironments == [.ocean, .tidal])
        #expect(SpatialSceneDomain.EnvironmentEffect.allCases == [.light, .dark])
    }

    @Test("Quiet Room is the only environment without dark appearance")
    func quietRoomHasNoDarkAppearance() {
        for environment in SpatialSceneDomain.CinemaEnvironment.allCases {
            #expect(
                environment.supportsDarkAppearance == (environment != .quietRoom),
                "\(environment) must support dark appearance unless it is Quiet Room"
            )
            #expect(
                environment.isCardEnvironment == (environment != .quietRoom),
                "\(environment) must be a card environment unless it is Quiet Room"
            )
        }
    }

    @Test("each environment identity resolves to the geometry authored for its scene")
    func descriptorGeometryMatchesEachEnvironment() {
        let ocean = EnvironmentSceneMapping.geometry(for: .ocean)
        #expect(ocean.distanceRangeMeters == 12...47)
        #expect(ocean.defaultDistanceMeters == 30)
        #expect(ocean.viewerHeightRangeMeters == -3...5)
        #expect(ocean.defaultViewerHeightMeters == 1)
        #expect(ocean.elevationRangeDegrees == 0...90)
        #expect(ocean.screenHeightRangeMeters == 20...20)
        #expect(ocean.defaultScreenHeightMeters == 20)
        #expect(ocean.distanceStrategy == .movesViewer)
        #expect(ocean.ceilingHeightMeters == nil)

        let tidal = EnvironmentSceneMapping.geometry(for: .tidal)
        #expect(tidal.distanceRangeMeters == 14.450059...14.450059)
        #expect(tidal.defaultDistanceMeters == 14.450059)
        #expect(tidal.elevationRangeDegrees == 0...90)
        #expect(tidal.screenHeightRangeMeters == 8...8)
        #expect(tidal.defaultScreenHeightMeters == 8)

        let quietRoom = EnvironmentSceneMapping.geometry(for: .quietRoom)
        #expect(quietRoom.distanceRangeMeters == 5...18)
        #expect(quietRoom.defaultDistanceMeters == 12)
        #expect(quietRoom.defaultViewerHeightMeters == 0.5)
        #expect(quietRoom.viewerHeightRangeMeters == -1...3)
        #expect(quietRoom.elevationRangeDegrees == 0...90)
        #expect(quietRoom.screenHeightRangeMeters == 8...8)
        #expect(quietRoom.defaultScreenHeightMeters == 8)
        #expect(quietRoom.distanceStrategy == .movesViewer)
        #expect(quietRoom.ceilingHeightMeters == 7.75)

        #expect(EnvironmentSceneMapping.descriptor(for: .quietRoom).supportsDarkAppearance == false)
        #expect(EnvironmentSceneMapping.descriptor(for: .ocean).supportsDarkAppearance == true)
        #expect(EnvironmentSceneMapping.descriptor(for: .tidal).supportsDarkAppearance == true)
    }

    @Test("every environment declares calibrated surroundings lighting for hands and passthrough")
    func environmentsDeclareSurroundingsLighting() throws {
        for environment in SpatialSceneDomain.CinemaEnvironment.allCases {
            let descriptor = EnvironmentSceneMapping.descriptor(for: environment)
            let lighting = try #require(descriptor.surroundingsLighting)
            #expect(lighting.playbackDimmingFactor > 0 && lighting.playbackDimmingFactor < 1)
            #expect(lighting.lightTint.red > 0 && lighting.lightTint.green > 0 && lighting.lightTint.blue > 0)
            #expect(lighting.darkTint.red > 0 && lighting.darkTint.green > 0 && lighting.darkTint.blue > 0)
            if descriptor.supportsDarkAppearance {
                #expect(lighting.darkTint.red < lighting.lightTint.red)
                #expect(lighting.darkTint.green < lighting.lightTint.green)
                #expect(lighting.darkTint.blue < lighting.lightTint.blue)
            } else {
                #expect(lighting.darkTint == lighting.lightTint)
            }
        }
    }

    @Test("immersive surroundings policy tints preview, dims playback, and preserves tint when dimming is off")
    func immersiveSurroundingsPolicyCoversAllScenesAndModes() throws {
        for environment in SpatialSceneDomain.CinemaEnvironment.allCases {
            let descriptor = EnvironmentSceneMapping.descriptor(for: environment)
            let lighting = try #require(descriptor.surroundingsLighting)
            let effects: [SpatialSceneDomain.EnvironmentEffect] = descriptor.supportsDarkAppearance
                ? [.light, .dark]
                : [.light]

            for effect in effects {
                let expectedAmbient = lighting.tint(for: effect.appearance, dimmedForPlayback: false)
                let expectedDimmed = lighting.tint(for: effect.appearance, dimmedForPlayback: true)

                #expect(
                    ImmersiveSurroundingsEffectPolicy.resolve(
                        presentation: .window,
                        environmentContext: .active(environment: environment, effect: effect),
                        playbackDimmingEnabled: true
                    ) == .colorMultiply(expectedAmbient)
                )
                #expect(
                    ImmersiveSurroundingsEffectPolicy.resolve(
                        presentation: .window,
                        environmentContext: .active(environment: environment, effect: effect),
                        playbackDimmingEnabled: false
                    ) == .colorMultiply(expectedAmbient)
                )
                #expect(
                    ImmersiveSurroundingsEffectPolicy.resolve(
                        presentation: .docked,
                        environmentContext: .active(environment: environment, effect: effect),
                        playbackDimmingEnabled: true
                    ) == .colorMultiply(expectedDimmed)
                )
                #expect(
                    ImmersiveSurroundingsEffectPolicy.resolve(
                        presentation: .docked,
                        environmentContext: .active(environment: environment, effect: effect),
                        playbackDimmingEnabled: false
                    ) == .colorMultiply(expectedAmbient)
                )
            }
        }

        #expect(
            ImmersiveSurroundingsEffectPolicy.resolve(
                presentation: .panorama,
                environmentContext: .none,
                playbackDimmingEnabled: true
            ) == .ultraDark
        )
        #expect(
            ImmersiveSurroundingsEffectPolicy.resolve(
                presentation: .panorama,
                environmentContext: .none,
                playbackDimmingEnabled: false
            ) == .none
        )
        #expect(
            ImmersiveSurroundingsEffectPolicy.resolve(
                presentation: .window,
                environmentContext: .none,
                playbackDimmingEnabled: true
            ) == .none
        )
    }

    @Test("immersive surroundings policy follows enter and exit transitions without premature reset")
    func immersiveSurroundingsPolicyHandlesTransitions() throws {
        let tidalLighting = try #require(EnvironmentSceneMapping.descriptor(for: .tidal).surroundingsLighting)
        let enteringDocked = PlaybackPresentationTransition(
            previousPresentation: .window,
            targetPresentation: .docked,
            previousEnvironment: .none,
            targetEnvironment: .active(environment: .tidal, effect: .dark)
        )
        #expect(
            ImmersiveSurroundingsEffectPolicy.resolve(
                presentation: .window,
                environmentContext: .none,
                transition: enteringDocked,
                sourceRendererMayRelease: false,
                playbackDimmingEnabled: true
            ) == .colorMultiply(tidalLighting.tint(for: .dark, dimmedForPlayback: true))
        )

        let exitingDocked = PlaybackPresentationTransition(
            previousPresentation: .docked,
            targetPresentation: .window,
            previousEnvironment: .active(environment: .tidal, effect: .dark),
            targetEnvironment: .active(environment: .tidal, effect: .dark)
        )
        #expect(
            ImmersiveSurroundingsEffectPolicy.resolve(
                presentation: .docked,
                environmentContext: .active(environment: .tidal, effect: .dark),
                transition: exitingDocked,
                sourceRendererMayRelease: false,
                playbackDimmingEnabled: true
            ) == .colorMultiply(tidalLighting.tint(for: .dark, dimmedForPlayback: true))
        )
        #expect(
            ImmersiveSurroundingsEffectPolicy.resolve(
                presentation: .docked,
                environmentContext: .active(environment: .tidal, effect: .dark),
                transition: exitingDocked,
                sourceRendererMayRelease: true,
                playbackDimmingEnabled: true
            ) == .colorMultiply(tidalLighting.tint(for: .dark, dimmedForPlayback: false))
        )
    }

    @Test("ocean, quiet room, and tidal scene assets expose LightSpillGamma")
    func immersiveSceneAssetsExposeLightSpillGamma() async throws {
        func gammaMaterialCount(in entity: Entity) -> Int {
            let local = entity.components[ModelComponent.self]?.materials.compactMap {
                $0 as? ShaderGraphMaterial
            }.filter { $0.parameterNames.contains("LightSpillGamma") }.count ?? 0
            return local + entity.children.reduce(0) { $0 + gammaMaterialCount(in: $1) }
        }

        for environment in [SpatialSceneDomain.CinemaEnvironment.ocean, .quietRoom, .tidal] {
            EnvironmentSceneMapping.prefetch([environment], owner: EnvironmentPrefetchOwner("light-spill-test"))
            try await EnvironmentSceneMapping.waitForPrefetch(for: environment)
            let prepared = try #require(EnvironmentSceneMapping.takeReadyPrepared(for: environment))
            #expect(gammaMaterialCount(in: prepared.entity) > 0, "\(environment) must expose LightSpillGamma")
            EnvironmentSceneMapping.returnPrepared(
                prepared.entity,
                scene: prepared.scene,
                for: environment,
                owner: EnvironmentPrefetchOwner("light-spill-test")
            )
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

    @Test("environment IDs resolve their screen heights with the fallback")
    func environmentIDsResolveScreenHeights() {
        for environment in SpatialSceneDomain.CinemaEnvironment.allCases {
            #expect(
                EnvironmentSceneMapping.defaultScreenHeightMeters(
                    forEnvironmentID: environment.rawValue
                ) == (environment == .ocean ? 20 : 8)
            )
        }
        #expect(
            EnvironmentSceneMapping.defaultScreenHeightMeters(forEnvironmentID: "not-a-real-environment")
                == 8
        )
    }

    @Test("environment preview auto-collapse fires once strictly after armed scene finishes loading")
    func environmentPreviewAutoCollapseGate() {
        var gate = EnvironmentPreviewAutoCollapseGate()
        #expect(
            gate.consumeIfReady(
                loadedEnvironment: .tidal,
                activeEnvironment: .tidal,
                isCompact: false
            ) == false
        )

        gate.arm(for: .ocean)
        #expect(
            gate.consumeIfReady(
                loadedEnvironment: nil,
                activeEnvironment: .ocean,
                isCompact: false
            ) == false
        )
        #expect(
            gate.consumeIfReady(
                loadedEnvironment: .tidal,
                activeEnvironment: .ocean,
                isCompact: false
            ) == false
        )
        #expect(
            gate.consumeIfReady(
                loadedEnvironment: .ocean,
                activeEnvironment: .ocean,
                isCompact: false
            ) == true
        )
        #expect(gate.pendingEnvironment == nil)
        #expect(
            gate.consumeIfReady(
                loadedEnvironment: .ocean,
                activeEnvironment: .ocean,
                isCompact: false
            ) == false
        )

        gate.arm(for: .tidal)
        #expect(
            gate.consumeIfReady(
                loadedEnvironment: .tidal,
                activeEnvironment: .tidal,
                isCompact: true
            ) == false
        )
        #expect(gate.pendingEnvironment == nil)

        gate.arm(for: .tidal)
        gate.cancel()
        #expect(
            gate.consumeIfReady(
                loadedEnvironment: .tidal,
                activeEnvironment: .tidal,
                isCompact: false
            ) == false
        )
    }

    @Test("Tidal clamps saved and requested translations while preserving pitch control")
    func tidalLocksTranslation() async throws {
        let suite = "EnvironmentSceneMappingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaybackPresentationStorage.makeScreenPositionStore(suiteName: suite)
        await store.savePosition(
            for: "tidal", distanceMeters: 20, elevationDegrees: 25,
            screenScale: 8, viewerHeightMeters: 1
        )
        let model = PlaybackPresentationModel(screenPositionStore: store, environmentDefaults: defaults)
        try model.activateEnvironment(.tidal, effect: .light)
        await model.loadDockedPlacement()
        #expect(model.dockedPlacement.distanceMeters == 14.450059)
        #expect(model.dockedPlacement.viewerHeightMeters == 0)
        #expect(model.dockedPlacement.elevationDegrees == 25)
        #expect(model.dockedPlacement.limits.distanceRange == 14.450059...14.450059)
        #expect(model.dockedPlacement.limits.viewerHeightRange == 0...0)

        model.setScreenDistance(6)
        model.setViewerHeight(-2)
        model.setScreenElevation(35)
        #expect(model.dockedPlacement.distanceMeters == 14.450059)
        #expect(model.dockedPlacement.viewerHeightMeters == 0)
        #expect(model.dockedPlacement.elevationDegrees == 35)

        model.resetDockedPlacement()
        #expect(model.dockedPlacement.distanceMeters == 14.450059)
        #expect(model.dockedPlacement.viewerHeightMeters == 0)
        #expect(model.dockedPlacement.elevationDegrees == 0)
    }

    @Test(
        "fresh placement and reset use the environment's displayed defaults",
        arguments: [SpatialSceneDomain.CinemaEnvironment.quietRoom, .ocean]
    )
    func freshPlacementAndResetUseEnvironmentDefaults(
        environment: SpatialSceneDomain.CinemaEnvironment
    ) async throws {
        let suite = "EnvironmentSceneMappingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PlaybackPresentationModel(
            screenPositionStore: PlaybackPresentationStorage.makeScreenPositionStore(suiteName: suite),
            environmentDefaults: defaults
        )
        try model.activateEnvironment(environment, effect: .light)
        await model.loadDockedPlacement()
        let initial = model.dockedPlacement
        let expectedDistance: Double = environment == .quietRoom ? 12 : 30
        let expectedViewerHeight: Double = environment == .quietRoom ? 0.5 : 1
        let expectedDisplayedDistance: Double = environment == .quietRoom ? 7 : 18
        let expectedDisplayedViewerHeight: Double = environment == .quietRoom ? 1.5 : 4

        model.setScreenDistance(15)
        model.setViewerHeight(2)
        #expect(model.dockedPlacement.distanceMeters == 15)
        #expect(model.dockedPlacement.viewerHeightMeters == 2)
        model.resetDockedPlacement()

        for placement in [initial, model.dockedPlacement] {
            let distanceDisplay = placement.distanceMeters - placement.limits.distanceRange.lowerBound
            let heightDisplay = placement.viewerHeightMeters - placement.limits.viewerHeightRange.lowerBound
            #expect(placement.distanceMeters == expectedDistance)
            #expect(placement.viewerHeightMeters == expectedViewerHeight)
            #expect(distanceDisplay == expectedDisplayedDistance)
            #expect(heightDisplay == expectedDisplayedViewerHeight)
            let pose = PlaybackDockedPoseSolver.solve(
                transform: PlaybackSurfaceTransform(
                    distance: placement.distanceMeters,
                    elevationDegrees: placement.elevationDegrees,
                    scale: placement.screenScale,
                    viewerHeight: placement.viewerHeightMeters
                ),
                geometry: EnvironmentSceneMapping.geometry(for: environment),
                restPose: EnvironmentScreenRestPose(
                    center: [0, 4, -8],
                    right: [1, 0, 0],
                    up: [0, 1, 0],
                    normal: [0, 0, 1],
                    halfWidth: 4,
                    halfHeight: 4
                ),
                meshSize: [16, 9]
            )
            #expect(pose.effectiveDistance == Float(expectedDistance))
            #expect(pose.roomPosition.y == (environment == .quietRoom ? -0.5 : -1))
        }
    }
}

@MainActor
struct DefaultCardEnvironmentTests {
    @Test("fresh preferences default to Tidal and center it on first render")
    func freshDefaultIsTidal() throws {
        let suite = "DefaultCardEnvironmentTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PlaybackPresentationModel(environmentDefaults: defaults)
        #expect(model.defaultCardEnvironment == .tidal)
        let position = EnvironmentCarouselLayout.initialPosition(
            environments: FeaturedEnvironment.catalog,
            cardDefaultEnvironment: model.defaultCardEnvironment
        )
        let centered = EnvironmentCarouselLayout.renderSlots(
            environmentCount: FeaturedEnvironment.catalog.count,
            scrollPosition: position,
            maximumDistance: 2
        ).filter { $0.visualPosition == 0 }
        #expect(centered.map(\.environmentIndex) == [1])
    }

    @Test("carousel detail visibility is strictly symmetric, smooth, and mutually exclusive across adjacent cards")
    func carouselDetailVisibilityIsSymmetricAndExclusive() {
        let complete = DesignTokens.EnvironmentCarousel.detailRevealComplete
        let start = DesignTokens.EnvironmentCarousel.detailRevealStart
        let midpoint = (complete + start) / 2

        #expect(EnvironmentCarouselMotion.detailVisibility(for: 0) == 1)
        #expect(EnvironmentCarouselMotion.detailVisibility(for: complete) == 1)
        #expect(EnvironmentCarouselMotion.detailVisibility(for: -complete) == 1)
        #expect(abs(EnvironmentCarouselMotion.detailVisibility(for: midpoint) - 0.5) < 1e-9)
        #expect(abs(EnvironmentCarouselMotion.detailVisibility(for: -midpoint) - 0.5) < 1e-9)
        #expect(EnvironmentCarouselMotion.detailVisibility(for: start) == 0)
        #expect(EnvironmentCarouselMotion.detailVisibility(for: -start) == 0)
        #expect(EnvironmentCarouselMotion.detailVisibility(for: 1) == 0)

        var previous = CGFloat(1)
        for step in 1...40 {
            let d = complete + (start - complete) * CGFloat(step) / 40
            let left = EnvironmentCarouselMotion.detailVisibility(for: -d)
            let right = EnvironmentCarouselMotion.detailVisibility(for: d)
            #expect(left == right)
            #expect(right < previous)
            previous = right

            #expect(
                EnvironmentCarouselMotion.atmosphericFade(for: -d)
                    == EnvironmentCarouselMotion.atmosphericFade(for: d)
            )
        }

        for step in 0...100 {
            let p = CGFloat(step) / 100
            let current = EnvironmentCarouselMotion.detailVisibility(for: -p)
            let next = EnvironmentCarouselMotion.detailVisibility(for: 1 - p)
            #expect(!(current > 0 && next > 0))
        }
    }

    @Test("default card persists without changing the active environment or opening a space")
    func persistsWithoutPresentationSideEffects() throws {
        let suite = "DefaultCardEnvironmentTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PlaybackPresentationModel(environmentDefaults: defaults)
        try model.activateEnvironment(.tidal, effect: .dark)
        let before = model.snapshot
        model.setDefaultCardEnvironment(.ocean)
        #expect(model.defaultCardEnvironment == .ocean)
        #expect(model.environmentContext == before.environmentContext)
        #expect(model.presentation == before.presentation)
        #expect(model.pendingSpatialPlatformEffect == nil)
        let reopened = PlaybackPresentationModel(environmentDefaults: defaults)
        #expect(reopened.defaultCardEnvironment == .ocean)
        try model.activateEnvironment(.tidal, effect: .light)
        #expect(model.defaultCardEnvironment == .ocean)
        #expect(PlaybackPresentationModel(environmentDefaults: defaults).defaultCardEnvironment == .ocean)
        let position = EnvironmentCarouselLayout.initialPosition(
            environments: FeaturedEnvironment.catalog,
            cardDefaultEnvironment: reopened.defaultCardEnvironment
        )
        let centered = EnvironmentCarouselLayout.renderSlots(
            environmentCount: FeaturedEnvironment.catalog.count,
            scrollPosition: position,
            maximumDistance: 2
        ).filter { $0.visualPosition == 0 }
        #expect(centered.map(\.environmentIndex) == [0])
    }

    @Test("unsupported saved card preferences use Tidal")

    func invalidSavedPreference() throws {
        let suite = "DefaultCardEnvironmentTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for value in ["removed-environment", "quiet-room"] {
            defaults.set(value, forKey: "defaultCardEnvironment")
            #expect(PlaybackPresentationModel(environmentDefaults: defaults).defaultCardEnvironment == .tidal)
        }
    }

    @Test("warm cache returns prepared scenes immediately and evicts cleanly")
    func warmCacheRoundTripAndEviction() async throws {
        EnvironmentSceneMapping.evict(.ocean)
        defer { EnvironmentSceneMapping.evict(.ocean) }

        EnvironmentSceneMapping.prefetch([.ocean], owner: .app)
        try await EnvironmentSceneMapping.waitForPrefetch(for: .ocean)
        #expect(EnvironmentSceneMapping.isPrepared(for: .ocean))

        let first = try #require(EnvironmentSceneMapping.takeReadyPrepared(for: .ocean))
        #expect(EnvironmentSceneMapping.isPrepared(for: .ocean) == false)

        let surface = Entity()
        surface.name = "OceanProbeSurface"
        first.entity.addChild(surface)
        let light = Entity()
        light.name = "OceanEnvironmentLight"
        first.entity.addChild(light)

        EnvironmentSceneMapping.returnPrepared(
            first.entity,
            scene: first.scene,
            for: .ocean,
            owner: .app
        )
        #expect(EnvironmentSceneMapping.isPrepared(for: .ocean))
        #expect(first.entity.findEntity(named: "OceanProbeSurface") == nil)
        #expect(first.entity.findEntity(named: "OceanEnvironmentLight") == nil)

        let reopenStarted = ContinuousClock.now
        try await EnvironmentSceneMapping.waitForPrefetch(for: .ocean)
        let second = try #require(EnvironmentSceneMapping.takeReadyPrepared(for: .ocean))
        let reopenElapsed = reopenStarted.duration(to: .now)
        #expect(second.entity === first.entity)
        #expect(reopenElapsed < .milliseconds(50))

        EnvironmentSceneMapping.returnPrepared(
            second.entity,
            scene: second.scene,
            for: .ocean,
            owner: .app
        )
        EnvironmentSceneMapping.evict(.ocean)
        #expect(EnvironmentSceneMapping.isPrepared(for: .ocean) == false)
    }
}

@MainActor
struct PlaybackRefreshRateTests {
    @Test("video cadence chooses a supported integer-multiple preference")
    func frameRateMapping() {
        let cases: [(Double, Float)] = [
            (25.00073007621996, 100), (25.00083117228539, 100),
            (24, 96), (48, 96), (25, 100), (50, 100), (100, 100),
            (30, 90), (45, 90), (90, 90), (60, 120), (120, 120),
            (240, 120), (360, 120), (23.976, 96), (24000.0 / 1001, 96),
            (29.97, 90), (59.94, 120), (119.88, 120), (47.952, 96),
            (0, 90), (-1, 90), (.nan, 90), (.infinity, 90), (27, 90)
        ]
        for (frameRate, expected) in cases {
            #expect(PlaybackRefreshRatePolicy.requestedHz(for: frameRate) == expected)
        }
    }

    @Test("overlay separates requested rate from fractional display-link cadence")
    func overlayReportsIndependentRates() {
        let text = DeveloperStatsLine.text(
            metrics: .init(refreshHz: 95.904), sceneUpdatesPerSecond: 90,
            enqueuedSamplesPerSecond: nil, playback: nil, sessionIsActive: false,
            requestedRefreshHz: 96
        )
        #expect(text.contains("DisplayLink 95.904Hz"))
        #expect(text.contains("Requested 96Hz"))
        #expect(text.contains("Scene updates 90Hz"))
    }
}

#if os(visionOS) && !targetEnvironment(simulator)
@MainActor
struct PlaybackDisplayCriteriaLifecycleTests {
    @Test("display preference follows host handoff, opt-out, and playback exit")
    func requestsAndReleasesOnRealDisplayManagers() throws {
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264, width: 1920, height: 1080,
            extensions: nil, formatDescriptionOut: &description
        )
        #expect(status == noErr)
        let format = try #require(description)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let immersiveHost = UIWindow(windowScene: scene)
        let windowID = UUID()
        let immersiveID = UUID()
        let criteria = PlaybackDisplayCriteria()
        criteria.update(frameRate: 23.976, format: format)
        #expect(criteria.requestedHz == nil)
        #expect(criteria.statusText == "Waiting for window")
        criteria.setWindow(window, id: windowID, immersive: false)
        #expect(criteria.requestedHz == 96)
        #expect(window.avDisplayManager.preferredDisplayCriteria != nil)
        let submitted = window.avDisplayManager.preferredDisplayCriteria
        criteria.update(frameRate: 23.976, format: format)
        #expect(window.avDisplayManager.preferredDisplayCriteria === submitted)
        criteria.setWindow(immersiveHost, id: immersiveID, immersive: true)
        #expect(window.avDisplayManager.preferredDisplayCriteria === submitted)
        criteria.update(frameRate: 23.976, format: format, host: .immersiveSpace)
        #expect(criteria.requestedHz == 96)
        #expect(immersiveHost.avDisplayManager.preferredDisplayCriteria != nil)
        criteria.isEnabled = false
        #expect(criteria.statusText == "Off")
        #expect(criteria.requestedHz == nil)
        #expect(immersiveHost.avDisplayManager.preferredDisplayCriteria == nil)
        criteria.update(frameRate: 59.94, format: format, host: .immersiveSpace)
        criteria.isEnabled = true
        #expect(criteria.requestedHz == 120)
        #expect(immersiveHost.avDisplayManager.preferredDisplayCriteria != nil)
        criteria.update(frameRate: 59.94, format: format, host: .window)
        let windowRequest = window.avDisplayManager.preferredDisplayCriteria
        criteria.setWindow(nil, id: immersiveID, immersive: true)
        #expect(window.avDisplayManager.preferredDisplayCriteria === windowRequest)
        #expect(criteria.requestedHz == 120)
        #expect(window.avDisplayManager.preferredDisplayCriteria != nil)
        criteria.clear()
        #expect(criteria.statusText == "Not requested")
        #expect(criteria.requestedHz == nil)
        #expect(window.avDisplayManager.preferredDisplayCriteria == nil)
        #expect(immersiveHost.avDisplayManager.preferredDisplayCriteria == nil)
        criteria.isEnabled = false
        criteria.isEnabled = true
        #expect(criteria.requestedHz == nil)
    }
}
#endif

#if os(visionOS)
@MainActor
struct PlaybackDisplayCriteriaUnavailableWindowTests {
    private final class WindowWithoutDisplayManager: UIWindow {
        override func responds(to selector: Selector!) -> Bool {
            if selector != nil, NSStringFromSelector(selector) == "avDisplayManager" {
                return false
            }
            return super.responds(to: selector)
        }
    }

    @Test("a window without a display manager keeps the criteria unrequested")
    func missingDisplayManagerDegrades() throws {
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264, width: 1920, height: 1080,
            extensions: nil, formatDescriptionOut: &description
        )
        #expect(status == noErr)
        let format = try #require(description)
        let scene = try #require(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )
        let window = WindowWithoutDisplayManager(windowScene: scene)
        let criteria = PlaybackDisplayCriteria()
        criteria.update(frameRate: 23.976, format: format)
        #expect(criteria.statusText == "Waiting for window")
        criteria.setWindow(window, id: UUID(), immersive: false)
        #expect(criteria.statusText == "Unavailable")
        #expect(criteria.requestedHz == nil)
        criteria.update(frameRate: 59.94, format: format)
        #expect(criteria.statusText == "Unavailable")
        #expect(criteria.requestedHz == nil)
    }
}
#endif
